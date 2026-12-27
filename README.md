# Edzio

Peer-to-peer file sharing for people who do not want to set anything up. Files and folders go straight from one device to another. There are no accounts and no cloud storage. A small signaling server pairs two devices. File data never touches it.

Status: early development. Only the Windows desktop app (.NET MAUI) and the signaling server exist. Android, macOS, iOS and a web client are planned, not started. Expect rough edges.

## How a transfer works

There are two ways to start one:

- **Nearby devices (same network).** Each running app advertises itself over mDNS (`_edzio._tcp`). The sender picks a device from the list, the receiver gets an Accept/Decline prompt, and the files go over a direct TLS connection. No code and no signaling server.
- **Pairing code (any network).** The receiver shows a 6-character code, the sender types it in. The signaling server matches the two and relays connection setup messages. The code is single-use and expires after 10 minutes.

With a pairing code, the sender then picks a transport (see below). Either way, file data is split into chunks, each with a SHA-256 hash in the manifest. The receiver checks every chunk, writes it at its final offset in a `.part` file, and records it in SQLite.

## Transports

`TransferChannelNegotiator` chooses between two implementations of `ITransferChannel`:

1. **LAN-direct** (`src/Edzio.Core/Lan`). The receiver opens a TLS listener on a random port with an ephemeral self-signed certificate and a one-time token. It sends the addresses, port, certificate SHA-256 and token to the sender through the signaling relay. The sender races a TCP connect to every advertised address, pins the certificate by its fingerprint, and sends the token. Messages are framed with a 4-byte length prefix.
2. **WebRTC** (`src/Edzio.Core/WebRtc`, SIPSorcery). Used when the LAN path is not available.

The sender waits up to 2.5 s for the LAN advertisement and gives the LAN connection 2 s. If either step fails, it falls back to WebRTC. The receiver listens for the LAN connection and answers WebRTC at the same time. Whichever connects first is used and the other is torn down.

### Striped WebRTC

One SCTP association in SIPSorcery is limited by a congestion window that stays near 4380 bytes, so throughput is roughly that window divided by the round-trip time. `MultiWebRtcChannel` opens 8 data channels, each with its own SCTP association, and spreads messages across them. This works because chunks carry their own file and chunk index and are verified one by one, so arrival order does not matter. The one ordering rule, that `Done` arrives after every chunk, is enforced by a flush barrier (`FlushMarker` / `FlushAck` messages on each lane). The 8-lane default is a constant, not a setting.

NAT traversal uses Google's public STUN server (`stun.l.google.com:19302`). A TURN server can be set in Settings; none is configured by default.

## Wire protocol

Every message starts with a 1-byte type tag (`0x01` to `0x0B`). `TransferMessageType` is the definitive list: manifest, resume, chunk, done, error, fragmented manifest and resume, the two flush messages, and the offer and offer-response used by nearby-device sends. A chunk message is `[type][4-byte file index][4-byte chunk index][data]` and is 262,144 bytes at most, which is the SCTP message limit.

Resume: the receiver replies to the manifest with the chunks it already has for that session ID, and the sender skips them. The Core library and the tests cover this. The desktop app currently creates a new session ID for every send, so a manual retry does not resume yet. A chunk that fails its hash check aborts the transfer.

## Repository layout

```
src/
  Edzio.Core/             .NET 8 library, no UI dependencies
    Models/               TransferManifest, FileEntry, ChunkInfo
    Transfer/             ChunkEngine, TransferSession, TransferChannelNegotiator,
                          InstantReceiveService, ITransferChannel
    Lan/                  LanDirect, LanDirectListener, TcpTransferChannel
    WebRtc/               WebRtcChannel, MultiWebRtcChannel
    Signaling/            ISignalingClient, SignalingClient (SignalR)
    Discovery/            MdnsDiscovery
    Persistence/          EF Core + SQLite transfer state
  Edzio.SignalingServer/  ASP.NET Core 10 + SignalR hub, pairing codes
  Edzio.Desktop/          .NET MAUI 10 Windows app
tests/
  Edzio.Core.Tests/
  Edzio.SignalingServer.Tests/
  Edzio.TransferCli.Tests/
tools/
  Edzio.TransferCli/      Headless transfer CLI for the VM harness (not shipped)
benchmarks/
  Edzio.Benchmarks/       BenchmarkDotNet
infra/                    Bicep templates and OIDC setup script
.github/workflows/        deploy-signaling-server.yml
scripts/                  publish-desktop.ps1
  vm-harness/             Real transfers and UI smoke tests on host + VirtualBox VM
```

## Build and run

Needs the .NET 10 SDK and the MAUI Windows workload (`dotnet workload install maui-windows`).

```powershell
dotnet build Edzio.slnx
dotnet test Edzio.slnx

# Signaling server on http://localhost:5000
dotnet run --project src/Edzio.SignalingServer

# Single-file Windows exe (needs the .NET 10 runtime on the target machine)
dotnet publish src/Edzio.Desktop/Edzio.Desktop.csproj `
  -f net10.0-windows10.0.19041.0 -r win-x64 -c Release `
  /p:PublishSingleFile=true --self-contained false
```

`scripts/publish-desktop.ps1` runs build and tests first, then publishes.

## Tests

`dotnet test Edzio.slnx`, last run on this branch:

| Project | Total | Passed | Failed | Skipped |
|---------|------:|-------:|-------:|--------:|
| Edzio.Core.Tests | 142 | 138 | 0 | 4 |
| Edzio.SignalingServer.Tests | 12 | 12 | 0 | 0 |
| Edzio.TransferCli.Tests | 32 | 32 | 0 | 0 |

The 4 skipped tests are marked `Skip` in the source. Two are WebRTC integration tests that need ICE negotiation over real network interfaces, and two are diagnostic timing benchmarks (`WebRtcChannelLoopbackTest` has 3 of the 4, `FullPipelineBenchmarkTests` has 1). They are meant to be run by hand. The suite uses xUnit, NSubstitute and FluentAssertions. There is no CI workflow that runs tests.

## Real transfers on a VM

`dotnet test` never opens the desktop app or a real network path. `scripts/vm-harness/` does. It drives the app through UI Automation on this PC and in a VirtualBox VM, and runs transfers between the two over LAN and over WebRTC. A UI smoke suite (`Invoke-UiSmoke.ps1`) checks Home, Send, Receive and Settings on this PC (with the real file picker) and the Receive page in the VM, and runs one transfer started in the UI. Every PR that changes `src/Edzio.Desktop/` or user-visible Core behavior runs it and reports the result in the PR. `tools/Edzio.TransferCli` is a headless CLI for fast loops and nested folders. It does not replace the smoke suite. See `scripts/vm-harness/README.md`.

## Benchmarks

`benchmarks/Edzio.Benchmarks` measures `MultiWebRtcChannel` throughput for 1, 2, 4 and 8 lanes. Each run sends about 18.5 MB between two channels in one process over loopback. Loopback has almost no latency, so the results show overhead and regressions, not the gain on a real WAN.

```powershell
dotnet run -c Release --project benchmarks/Edzio.Benchmarks -- --filter "*"
```

## Signaling server and deployment

The server is stateless apart from in-memory pairing codes, so it runs as a single instance. It exposes `GET /health` and the SignalR hub at `/signaling`. It never sees file data.

Infrastructure is in `infra/`:

- `main.bicep` (subscription scope) creates the resource group `rg-edzio-signaling` and calls `container-apps.bicep`.
- `container-apps.bicep` creates an Azure Container Apps environment and one app: external HTTPS ingress on port 8080, 0.25 vCPU, 0.5 GiB, scaling from 0 to 1 replica, in West Europe.
- `setup-oidc.ps1` creates an Entra ID app registration with a federated credential for this repository's `main` branch. Azure login in CI therefore uses no stored password.

`.github/workflows/deploy-signaling-server.yml` runs on a push to `main` that touches `src/Edzio.SignalingServer/**` or the workflow file, and on manual dispatch. It builds the Docker image, pushes it to `ghcr.io/mchwalek/edzio-signaling` tagged with the commit SHA and `latest`, logs in to Azure with OIDC, runs `az containerapp update` with the new image, and then polls `/health` up to 10 times. The workflow does not run tests.

The desktop app uses a default signaling URL (`SettingsViewModel.DefaultSignalingUrl`). It can be changed in Settings to point at a self-hosted server.

## More

`AGENTS.md` has the conventions and a longer description of the code. `docs/architecture-decisions.md` records the design decisions as numbered ADRs. Older entries carry a status note where later work changed them, for example the LAN-direct transport (ADR-019) and the striped WebRTC channel (ADR-020).
