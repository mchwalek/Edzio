---
name: developing-edzio
description: Use when adding features, modifying transfer logic, working on the desktop app or signaling server, or navigating the Edzio codebase for the first time. Covers project structure, key types, DI patterns, and build commands.
metadata:
  internal: true
---

# Developing Edzio

## Architecture in One Paragraph

Edzio has three parts: **Edzio.Core** (shared .NET 8 library — no UI, no platform code), **Edzio.SignalingServer** (ASP.NET Core + SignalR, matches peers via 6-char codes, never sees file data), and **Edzio.Desktop** (MAUI Windows app). The transfer goes in this order. First, mDNS (nearby devices) or a pairing code finds the peer. Then `TransferChannelNegotiator` picks a channel: TLS over TCP on the same LAN, WebRTC otherwise. Then a chunked manifest and SHA-256-verified chunks follow. Resume works when the same session ID reconnects. The database marks each received chunk. Before Resume, the receiver hashes each marked chunk in the `.part` file (`ChunkEngine.VerifyChunksOnDisk`). Resume lists only the chunks that match. The sender sends all other chunks again. Nearby-device sends skip signaling and connect with `LanDirect.TryConnectAsync`. WebRTC uses 8 striped SCTP associations (`MultiWebRtcChannel`). The desktop app creates a new session ID for each send, so a manual retry does not resume yet. All transfer logic lives in Core so future platforms (Android, Web) reuse it unchanged.

## Key Types

| Type | Location | Purpose |
| ---- | -------- | ------- |
| `ITransferChannel` | `Core/Transfer/` | Abstraction over P2P transport. Implementations: `WebRtcChannel`, `MultiWebRtcChannel`, `TcpTransferChannel` (LAN). |
| `TransferChannelNegotiator` | `Core/Transfer/` | Sender: waits up to 2.5 s for the receiver's LAN advertisement, tries `LanDirect.TryConnectAsync` (2 s), falls back to `MultiWebRtcChannel`. Receiver: listens on LAN and answers WebRTC at the same time, keeps the first that connects. |
| `LanDirect` / `LanDirectListener` | `Core/Lan/` | TLS over TCP. Ephemeral self-signed certificate pinned by SHA-256, one-time token, 4-byte length-prefixed frames (`TcpTransferChannel`). |
| `TransferPathOptions` | `Core/Transfer/` | Record with `AllowLanDirect` and `AllowWebRtc`. Presets: `Default` (both, the app), `LanDirectOnly`, `WebRtcOnly`. A `TransferChannelNegotiator` overload takes it. `tools/Edzio.TransferCli` sets it from `--transport`. The desktop app always uses `Default`. |
| `TransferSession` | `Core/Transfer/` | Static class. `SendAsync` + `ReceiveAsync` implement the full wire protocol. |
| `ChunkEngine` | `Core/Transfer/` | Splits files into 256 KB chunks (262,135-byte payload plus a 9-byte header = 262,144 bytes), computes SHA-256, writes/assembles on receive. |
| `TransferManifestBuilder` | `Core/Transfer/` | Builds `TransferManifest` from a list of file and folder paths. Use `BuildSourceAsync`. It returns a `TransferSource` (the manifest and the full source path of each file and folder), so the items can have different parent folders. It throws `TransferException` when two items have the same name. It compares names with `PathComparison`, which ignores case on Windows and macOS only. |
| `TransferManifest.Directories` | `Core/Models/` | List of all folder paths in the tree, empty folders included. It is never null. It is empty when the send has no folders. The receiver makes each folder. |
| `TransferSource` | `Core/Transfer/` | A manifest and the local path of each file and folder in it. The constructor refuses unsafe manifest paths. Examples are a rooted path, `..` and an invalid file name character. On Windows, device names and segments that end in a dot or a space are also unsafe. `TransferSource.InFolder(root, manifest)` puts each path under `root` and checks that it stays there. `TransferSession.ReceiveAsync` calls `InFolder` before it writes to disk or to the database. On an unsafe path it sends an `Error` message and throws. The sender gets a `TransferSource` from `TransferManifestBuilder.BuildSourceAsync`. |
| `SendItemText` | `Core/Transfer/` | The text of one row in the Send list. A file row is its path. A folder row is `📁 <name> (<n> files, <size>)`. It reads the full tree, so do not call it on the UI thread. |
| `TransferRepository` | `Core/Persistence/` | SQLite via EF Core. Tracks session state and which chunks have been received. |
| `ISignalingClient` | `Core/Signaling/` | WebRTC handshake via SignalR. Real impl: `SignalingClient`. Test double: `FakeSignalingClient`. |
| `ILocalDiscovery` | `Core/Discovery/` | mDNS via Makaretu.Dns. Real impl: `MdnsDiscovery`. Test double: `FakeLocalDiscovery`. |
| `InstantReceiveService` | `Core/Transfer/` | Always-on `LanDirectListener` accept loop. Runs the Offer/OfferResponse handshake (`InstantSendHandshake`), raises `IncomingOffer`. One inbound transfer at a time; other offers are auto-declined. |
| `IncomingTransferCoordinator` | `Desktop/Services/` | Singleton started from `AppShell`. Shows the Accept/Decline prompt and runs `TransferSession.ReceiveAsync`. |
| `IEdzioLogger` | `Core/Logging/` | `Info`/`Warn` logging seam for Core. Desktop adapter: `EdzioComponentLogger(component)` → `EdzioLog`. `LanDirect`/`LanDirectListener` still take `Action<string>`. |
| `SignalingHub` | `SignalingServer/Hubs/` | SignalR hub. Manages pairing codes and ICE relay. Stateless (no DB). `JoinAsSender` asks `JoinAttemptLimiter` first. After 10 wrong codes from one client IP in 1 minute, it throws `HubException(TooManyAttemptsMessage)` and does not check the code. `ClientKeyResolver` makes the IP key. |
| `PairingCodeService` | `SignalingServer/Services/` | Thread-safe 6-char code generation + matching. Codes expire after 10 minutes. |
| `JoinAttemptLimiter` | `SignalingServer/Services/` | Per-IP sliding window of wrong `JoinAsSender` attempts. Defaults: 10 per 60 s, set in the `PairingRateLimit` config section. One method: `Attempt(clientKey, tryJoin)` runs the code check and returns `Refused`, `Wrong` or `Joined` (`JoinAttemptOutcome`). Only `Wrong` counts. A running attempt also counts. |
| `TrustedProxies` | `SignalingServer/` | Reads `ForwardedHeaders:KnownProxies` (IPs) and `ForwardedHeaders:KnownNetworks` (CIDRs), both comma-separated. When one is set, `Program.cs` uses the rightmost `X-Forwarded-For` entry for requests from those peers only. Both are empty by default, so the server ignores the header. Behind Azure Container Apps ingress the deployment must set the ingress range, or all clients share one rate limit. |
| `SignalingConnectionManager` | `Core/Signaling/` | Connects `ISignalingClient` eagerly and retries every 10 s while down. Desktop wrapper: `ConnectionStatusViewModel` drives the connection status bar. |

## Wire Protocol

Every `ITransferChannel` message starts with a 1-byte type prefix:

| Byte | Name | Payload |
| ---- | ---- | ------- |
| `0x01` | Manifest | UTF-8 JSON of `TransferManifest`. The `Directories` field lists folder paths. |
| `0x02` | Resume | UTF-8 JSON array of `{fileIndex,chunkIndex}` |
| `0x03` | Chunk | `[4-byte LE fileIndex][4-byte LE chunkIndex][data]` |
| `0x04` | Done | empty |
| `0x05` | Error | UTF-8 message |
| `0x06` | ManifestChunk | `[4-byte LE totalParts][4-byte LE partIndex]` + UTF-8 JSON slice of `TransferManifest` |
| `0x07` | ResumeChunk | `[4-byte LE totalParts][4-byte LE partIndex]` + UTF-8 JSON slice of the received-chunk array |
| `0x08` | FlushMarker | 4-byte LE lane index — end-to-end drain barrier, `MultiWebRtcChannel` only |
| `0x09` | FlushAck | 4-byte LE lane index — receiver's echo of a `FlushMarker`, `MultiWebRtcChannel` only |
| `0x0A` | Offer | UTF-8 JSON `TransferOffer` (sender name + file list) — instant LAN send, sent before any manifest |
| `0x0B` | OfferResponse | 1 byte: 1 = accept, 0 = decline |

## Project Layout Outside `src/`

| Path | Purpose |
| ---- | ------- |
| `tools/Edzio.TransferCli/` | Headless `receive` and `send` console tool for the VM harness. Not shipped. It uses Core and `TransferPathOptions`. Exit codes are in `ExitCodes.cs`. |
| `tests/Edzio.TransferCli.Tests/` | Unit tests for the CLI parser and options. |
| `scripts/vm-harness/` | PowerShell scripts that run real transfers and the UI smoke suite on the host and the VirtualBox VM `Win10`. See its `README.md` and the `testing-edzio` skill. |

A PR that changes `src/Edzio.Desktop/` or user-visible Core behavior must run `scripts/vm-harness/Invoke-UiSmoke.ps1` and report the result in the PR. Desktop controls that the harness uses have `AutomationId` values. Keep them when you change a page.

## Adding a Feature to Core

1. Write the test first (`tests/Edzio.Core.Tests/`)
2. Add production code under `src/Edzio.Core/`
3. Run `dotnet test tests/Edzio.Core.Tests/Edzio.Core.Tests.csproj`
4. If you add a new interface, add a fake/stub in the test project (mirrors the `FakeSignalingClient` / `FakeLocalDiscovery` pattern)

## Adding a Page to Desktop

MAUI pages **must** be resolved from DI — never `new Page()`. The `AppShell.xaml.cs` pattern:

```csharp
// AppShell constructor
HomeContent.Content = services.GetRequiredService<Pages.HomePage>();
// Navigation targets use Routing.RegisterRoute
Routing.RegisterRoute("send", typeof(Pages.SendPage));
```

Steps:
1. Create `Pages/MyPage.xaml` + `.xaml.cs` (constructor takes a ViewModel)
2. Create `ViewModels/MyViewModel.cs` (inherits `BaseViewModel`)
3. Register both in `MauiProgram.cs` — `AddTransient<MyViewModel>()`, `AddTransient<MyPage>()`
4. Register route in `AppShell.xaml.cs` — `Routing.RegisterRoute("mypage", typeof(Pages.MyPage))`
5. Navigate with `await Shell.Current.GoToAsync("mypage")`

## MAUI DI Gotcha

`ContentTemplate="{DataTemplate pages:Foo}"` in XAML bypasses DI and calls the parameterless constructor. If your page requires injected services this will throw `MissingMethodException` at runtime with no compile error. Always set `ShellContent.Content` from DI in code-behind instead.

## Instant Receive UI

Tapping a nearby peer in `SendViewModel` connects with `LanDirect.TryConnectAsync` (no pairing code, no signaling). On the receiving side `IncomingTransferCoordinator` drives the existing Receive page. `ReceiveViewModel` is a **DI singleton** for this reason: the coordinator calls `BeginInstantReceive`, `CreateInstantReceiveProgress`, `CompleteInstantReceive` and `FailInstantReceive`. `ReceivePage.OnAppearing` skips the signaling flow when `IsInstantMode` is true. `ResetState()` runs at the start of every receive so a previous transfer's state does not leak. Do not make `ReceiveViewModel` transient.

## Gotchas

- On Windows PowerShell, do not edit a PR body by concatenating `gh pr view --json body -q .body`. It returns a line array and `+` joins it with spaces, which destroys the markdown. Write the body to a file and run `gh pr edit --body-file`.

## Signaling Server Changes

The server is stateless — all session state lives in in-memory singletons (`PairingCodeService`, `JoinAttemptLimiter`). If you add a new hub method:
- Client → server: add method to `SignalingHub`
- Server → client: use `Clients.Client(id).SendAsync("EventName", payload)` and add a corresponding `.On<T>` handler in `SignalingClient`
- Add constants to `SignalingMessages.cs` to avoid magic strings

## Pairing Code Alphabet

`ABCDEFGHJKMNPQRSTUVWXYZ23456789` — excludes 0, 1, I, O, L to avoid visual ambiguity. Codes are 6 characters, single-use, expire after 10 minutes. Generation uses `RandomNumberGenerator.GetInt32`.

## Build Commands

```powershell
dotnet build Edzio.slnx                        # build everything
dotnet build src/Edzio.Desktop/... -f net10.0-windows10.0.19041.0  # desktop only
dotnet run --project src/Edzio.SignalingServer  # run server locally
dotnet publish src/Edzio.Desktop/... -f net10.0-windows10.0.19041.0 -r win-x64 -c Release /p:PublishSingleFile=true --self-contained false
```

## Debugging

For any bug, hang, crash, or unexpected behavior use the **`debugging-edzio`** skill. It covers log file locations, the WebRTC/ICE diagnostic checklist, and the persistent `docs/debug/<slug>/PROGRESS.md` workflow that lets investigations survive session boundaries.

## Code Conventions

- Nullable reference types enabled everywhere
- XML doc comments on all public members
- File paths in manifests/SQLite always use forward slashes (`/`), never backslashes
- `TransferMessageType` enum values are the canonical byte prefixes — use them, never raw literals
- ViewModels: use `SetProperty<T>(ref field, value)` for property change notification
