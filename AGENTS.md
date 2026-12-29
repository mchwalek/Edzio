# AGENTS.md

## Project Overview

**Edzio** — cross-platform P2P file sharing for non-technical users. Files transfer directly between devices. There is no cloud storage and there are no accounts. Two transports exist: TLS over TCP on the same LAN (`Core/Lan`), and WebRTC otherwise (`Core/WebRtc`). `TransferChannelNegotiator` chooses between them. A lightweight signaling server handles peer discovery only — file data never touches it.

**Stack:** .NET 8 (Core library), .NET 10 MAUI (Windows desktop), ASP.NET Core 10 + SignalR (signaling server). Solution file: `Edzio.slnx`.

## Project Skills

| Skill | When to use |
| ----- | ----------- |
| **developing-edzio** | Adding features, modifying transfer logic, working on the desktop app or signaling server. Covers project structure, key types, conventions, build commands, and log-based debugging. |
| **testing-edzio** | Running tests, adding test coverage, debugging failures. Covers xUnit patterns, available fakes/stubs, and test file conventions. |
| **publishing-edzio** | Publishing or distributing the desktop app or signaling server. Covers publish commands, output locations, and runtime requirements. |
| **debugging-edzio** | Investigating any bug, hang, crash, or unexpected behavior. Creates and maintains a `docs/debug/<slug>/PROGRESS.md` so investigations survive session boundaries and already-verified theories are never re-examined. |

## Tech Stack

| Component | Technology |
| --------- | ---------- |
| Core library | .NET 8 class library (`net8.0`) |
| Signaling server | ASP.NET Core 10, SignalR hub (`net10.0`) |
| Desktop app | .NET MAUI 10 Windows (`net10.0-windows10.0.19041.0`) |
| LAN transport | TLS over TCP (`System.Net.Security`), ephemeral self-signed certificate |
| WebRTC transport | SIPSorcery 10.0.16 |
| Local discovery | mDNS via Makaretu.Dns.Multicast 0.27.0 |
| Signaling client | Microsoft.AspNetCore.SignalR.Client 8.0 |
| Persistence | EF Core 8.0 + SQLite |
| Unit tests | xUnit 2.9, NSubstitute 5, FluentAssertions 6, Microsoft.Extensions.TimeProvider.Testing (Core tests) |
| Benchmarks | BenchmarkDotNet 0.15.8 (`net10.0`) |
| Infrastructure | Bicep, Azure Container Apps, GitHub Actions (OIDC login to Azure) |

## Project Structure

```
Edzio/
├── src/
│   ├── Edzio.Core/                  # Shared .NET 8 library — no UI dependencies
│   │   ├── Models/                  # TransferManifest, FileEntry, ChunkInfo (records)
│   │   ├── Transfer/                # ChunkEngine, TransferSession, ITransferChannel,
│   │   │                            # TransferMessageType, TransferProgress, TransferException,
│   │   │                            # TransferChannelNegotiator (LAN-direct first, WebRTC fallback),
│   │   │                            # InstantReceiveService, InstantSendHandshake, TransferOffer,
│   │   │                            # TransferPathOptions (selects LAN-direct, WebRTC or both)
│   │   ├── Persistence/             # TransferDbContext, TransferRepository, EF entities
│   │   ├── Signaling/               # ISignalingClient, SignalingClient, SignalingMessages,
│   │   │                            # SignalingConnectionManager (retries every 10 s),
│   │   │                            # IndexedSignalingClient (per-lane demux for MultiWebRtcChannel)
│   │   ├── Lan/                     # TcpTransferChannel, LanDirect, LanDirectListener —
│   │   │                            # the same-LAN fast path (TLS over TCP)
│   │   ├── WebRtc/                  # WebRtcChannel (fallback ITransferChannel impl), WebRtcRole,
│   │   │                            # MultiWebRtcChannel (stripes across 8 parallel SCTP
│   │   │                            # associations for cross-network peers)
│   │   ├── Logging/                 # IEdzioLogger
│   │   └── Discovery/               # ILocalDiscovery, MdnsDiscovery, LocalPeer
│   ├── Edzio.SignalingServer/       # ASP.NET Core minimal API + SignalR
│   │   ├── Hubs/SignalingHub.cs     # SignalR hub: RegisterReceiver, JoinAsSender, relay methods
│   │   ├── Services/PairingCodeService.cs  # Thread-safe 6-char code generation
│   │   └── Dockerfile               # Image built by the deploy workflow
│   └── Edzio.Desktop/              # .NET MAUI Windows app
│       ├── Pages/                   # HomePage, SendPage, ReceivePage, SettingsPage
│       ├── ViewModels/              # MVVM — BaseViewModel, Home/Send/Receive/Settings/ConnectionStatusViewModel
│       ├── Services/                # IncomingTransferCoordinator, EdzioLog, EdzioComponentLogger
│       ├── Controls/                # TransferProgressView
│       └── Converters/              # InverseBoolConverter
├── tests/
│   ├── Edzio.Core.Tests/            # Core unit tests (mirrors src/Edzio.Core layout)
│   ├── Edzio.SignalingServer.Tests/ # Server unit tests
│   └── Edzio.TransferCli.Tests/     # CLI parser and option tests
├── tools/
│   └── Edzio.TransferCli/           # Headless transfer CLI (receive/send) for the VM harness. Not shipped.
├── benchmarks/
│   └── Edzio.Benchmarks/            # BenchmarkDotNet: MultiWebRtcChannel throughput, 1/2/4/8 lanes
├── infra/                           # main.bicep, container-apps.bicep, setup-oidc.ps1
├── scripts/                         # publish-desktop.ps1 (build, test, publish)
│   └── vm-harness/                  # Real transfers and UI smoke tests on the host and the VirtualBox VM `Win10`. See its README.md.
└── .github/workflows/               # deploy-signaling-server.yml
```

## Development Commands

```powershell
# Build everything
dotnet build Edzio.slnx

# Build just the desktop app (Windows)
dotnet build src/Edzio.Desktop/Edzio.Desktop.csproj -f net10.0-windows10.0.19041.0

# Run all tests
dotnet test Edzio.slnx

# Run only Core tests
dotnet test tests/Edzio.Core.Tests/Edzio.Core.Tests.csproj

# VM harness (needs $env:VM_PASS from the OpenChamber secret runner; see scripts/vm-harness/README.md)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Publish-Harness.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Invoke-UiSmoke.ps1 -OutDir C:\run\smoke
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/Invoke-RoundTrip.ps1 -OutDir C:\run\roundtrip

# Headless CLI (receiver first, then sender with the printed code)
dotnet run --project tools/Edzio.TransferCli -- receive --out C:\recv --transport lan
dotnet run --project tools/Edzio.TransferCli -- send C:\files\a.bin --code <CODE> --transport lan

# Run the MultiWebRtcChannel throughput benchmarks
dotnet run -c Release --project benchmarks/Edzio.Benchmarks -- --filter "*"

# Run signaling server locally (listens on http://localhost:5000)
dotnet run --project src/Edzio.SignalingServer

# Publish single-file Windows exe (framework-dependent — requires .NET 10 on target)
dotnet publish src/Edzio.Desktop/Edzio.Desktop.csproj `
  -f net10.0-windows10.0.19041.0 -r win-x64 -c Release `
  /p:PublishSingleFile=true --self-contained false
```

## Code Conventions

- Nullable reference types enabled everywhere (`<Nullable>enable</Nullable>`)
- Implicit usings enabled (`<ImplicitUsings>enable</ImplicitUsings>`)
- All public types and members have XML doc comments
- File paths in manifests always use forward slashes regardless of OS
- Desktop pages are created from DI (never `new Page()`) — see AppShell.xaml.cs
- ViewModels inherit `BaseViewModel : INotifyPropertyChanged` with `SetProperty<T>` helper
- `TransferMessageType` byte prefix on every ITransferChannel message (0x01–0x0B)

## Key Interfaces

```csharp
// The P2P transport abstraction — implemented by TcpTransferChannel (LAN),
// WebRtcChannel and MultiWebRtcChannel (WebRTC)
interface ITransferChannel : IAsyncDisposable {
    Task SendAsync(byte[] data, CancellationToken ct = default);
    Task<byte[]> ReceiveAsync(CancellationToken ct = default);
    Task WaitForOpenAsync(CancellationToken ct = default);
    Task FlushAsync(CancellationToken ct = default); // default: completes immediately
}

// Signaling (cloud or local) — implemented by SignalingClient
interface ISignalingClient : IAsyncDisposable {
    Task ConnectAsync(string serverUrl, CancellationToken ct = default);
    Task<string> RegisterAsReceiverAsync(CancellationToken ct = default);
    Task<bool> JoinAsSenderAsync(string code, CancellationToken ct = default);
    Task SendOfferAsync(string sdp, CancellationToken ct = default);
    Task SendAnswerAsync(string sdp, CancellationToken ct = default);
    Task SendIceCandidateAsync(string candidateJson, CancellationToken ct = default);
    SignalingConnectionState ConnectionState { get; }
    event EventHandler<SignalingConnectionState> ConnectionStateChanged;
    Task WaitForConnectedAsync(CancellationToken ct = default);
    event EventHandler<string> OfferReceived;
    event EventHandler<string> AnswerReceived;
    event EventHandler<string> IceCandidateReceived;
    event EventHandler PeerJoined;
    event EventHandler PeerDisconnected;
}

// Local network discovery — implemented by MdnsDiscovery
interface ILocalDiscovery : IAsyncDisposable {
    Task StartAsync(CancellationToken ct = default);
    Task StopAsync();
    IReadOnlyList<LocalPeer> DiscoveredPeers { get; }
    event EventHandler<IReadOnlyList<LocalPeer>> PeersChanged;
}
```

## Transfer Protocol (wire format)

Every `ITransferChannel` message starts with a 1-byte type tag (`0x01`–`0x0B`). The message table is in the **developing-edzio** skill, "Wire Protocol". `TransferMessageType` is the canonical source.

Wire compatibility with older app versions is not necessary until the end of Phase 1. You can modify the wire format and the manifest shape. Do not add optional fields or old-shape tests only for compatibility.

## Signaling Server Endpoints

- `GET /health` → `"ok"` (the deploy workflow checks it after each deploy. The desktop app does not poll it)
- `WS /signaling` → SignalR hub

Hub methods (client → server): `RegisterReceiver()→string`, `JoinAsSender(code)→bool` (throws `HubException` when the caller's IP has too many wrong codes; limit in the `PairingRateLimit` config section), `SendOffer(sdp)`, `SendAnswer(sdp)`, `SendIceCandidate(json)`

Client IP for the limit: the socket address, or the rightmost `X-Forwarded-For` entry when the peer is listed in `ForwardedHeaders:KnownProxies` or `ForwardedHeaders:KnownNetworks` (both empty by default).

Client callbacks (server → client): `OfferReceived(sdp)`, `AnswerReceived(sdp)`, `IceCandidateReceived(json)`, `PeerJoined()`, `PeerDisconnected()`

## Pre-Commit Checklist

Before committing, verify:

1. `dotnet build Edzio.slnx` — 0 errors
2. `dotnet test Edzio.slnx` - all tests pass. Last verified run: Core 218 total, 214 passed, 4 skipped. CLI 32 total, 32 passed. Server 54 total, 54 passed. Expect 4 skipped tests: 2 WebRTC integration tests and 2 diagnostic timing benchmarks. Each has `Skip` in the source. `BothSides_OnSameHost_EstablishLanDirectChannel` is a known flake that fails about 10% of runs. Rerun it alone before you doubt your edit.
3. If the edit touches `src/Edzio.Desktop/` or user-visible Core behavior, run `scripts/vm-harness/Invoke-UiSmoke.ps1` and put the `UI SMOKE: PASS` or `FAIL` line and the failed checks in the PR. See the **testing-edzio** skill.

**Do NOT commit:**
- `docs/superpowers/` except `docs/superpowers/specs/` (plans stay local)
- `docs/debug/` (gitignored). This is the one place for local-only notes, such as debug investigation logs.
- Build output (`bin/`, `obj/`)

Project status and the roadmap are in GitHub issues. Architecture decisions are in `docs/architecture-decisions.md`.
