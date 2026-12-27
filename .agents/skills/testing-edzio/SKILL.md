---
name: testing-edzio
description: Use when running tests, adding test coverage, debugging test failures, or understanding the test structure for Edzio. Covers xUnit patterns, available fakes and stubs, in-memory SQLite setup, and how to test Core vs SignalingServer.
metadata:
  internal: true
---

# Testing Edzio

## Test Suite Overview

| Suite | Command | Files | What it tests |
| ----- | ------- | ----- | ------------- |
| Core unit tests | `dotnet test tests/Edzio.Core.Tests/` | `tests/Edzio.Core.Tests/**/*.cs` | Transfer engine, chunking, persistence, signaling client, discovery |
| Server unit tests | `dotnet test tests/Edzio.SignalingServer.Tests/` | `tests/Edzio.SignalingServer.Tests/**/*.cs` | PairingCodeService code generation and matching, ServerPortResolver, ClientKeyResolver, JoinAttemptLimiter (with `FakeTimeProvider`), startup validation of the `PairingRateLimit` options, TrustedProxies config parsing, and hub rate-limit integration tests (`WebApplicationFactory<Program>` with one trusted proxy) |
| CLI unit tests | `dotnet test tests/Edzio.TransferCli.Tests/` | `tests/Edzio.TransferCli.Tests/**/*.cs` | Command-line parsing and options of `tools/Edzio.TransferCli` |
| Full suite | `dotnet test Edzio.slnx` | all three | 296 tests: 210 Core (4 skipped) + 32 CLI + 54 Server. Counts from the last verified run. Run the command for current numbers. |
| VM harness scripts | `powershell.exe -NoProfile -Command "Invoke-Pester -Path scripts/vm-harness/tests"` | `scripts/vm-harness/tests/*.Tests.ps1` | Pure logic of the harness (Pester 3.4) |

Expect 4 skipped tests. Each has `Skip = "..."` in the source:

| Test | Skip reason |
| ---- | ----------- |
| `WebRtcChannelLoopbackTest.TwoChannels_ExchangeData_Bidirectionally` | Integration: needs loopback ICE negotiation. |
| `WebRtcChannelLoopbackTest.ConnectAsync_PairedChannels_ExchangeSdp` | Integration: needs real network interfaces. |
| `WebRtcChannelLoopbackTest.Benchmark_RawChannelThroughput_18MB` | Diagnostic timing benchmark. |
| `FullPipelineBenchmarkTests.Benchmark_FullPipeline_18MB_RealSqliteAndDisk` | Diagnostic timing benchmark. |

Run a skipped test by hand: remove its `Skip` argument, run it, then restore the argument.

`BothSides_OnSameHost_EstablishLanDirectChannel` is a known flake. It fails about 10% of runs on its own, before any harness change. If it is the only failure, run it alone again before you look for a cause.

`benchmarks/Edzio.Benchmarks` is a BenchmarkDotNet console project, not a test project. `dotnet test` does not run it.

## Running Tests

```powershell
# All tests
dotnet test Edzio.slnx

# Core only, with output
dotnet test tests/Edzio.Core.Tests/Edzio.Core.Tests.csproj --logger "console;verbosity=normal"

# Filter by name
dotnet test Edzio.slnx --filter "FullyQualifiedName~ChunkEngine"

# Single test class
dotnet test Edzio.slnx --filter "FullyQualifiedName~TransferSessionSendTests"
```

## Real transfers on the VM harness

Unit tests do not open the desktop app and do not use a real network path. `scripts/vm-harness/` does both, with the host and the VirtualBox VM `Win10`. The full guide is `scripts/vm-harness/README.md`.

The scripts need `$env:VM_PASS`. The OpenChamber secret runner provides it. Never print it. Run each script as:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/vm-harness/<script>.ps1 <args>
```

### UI smoke suite (required)

`Invoke-UiSmoke.ps1` is the UI smoke suite. `Test-HostUia.ps1 -ExePath <full path of Edzio.Desktop.exe>` runs the same page checks on the host alone. `-ExePath` is mandatory, and the script stops the app at that path. Use the harness copy, `%LOCALAPPDATA%\EdzioHarness\app\Edzio.Desktop.exe`. The suite:

- uses the real interface on the host and in the VM,
- checks Home, Send, Receive and Settings on the host, and only Receive in the VM,
- adds files through the real file picker on the host,
- adds a nested folder through the real folder picker on the host, and empties the list with Clear,
- runs one transfer that starts in the UI, from the host to the VM over LAN. The transfer sends 4 files and a nested folder with 2 empty folders.

The suite requires every check. No switch skips a check. The headless CLI is for fast loops and does not replace the suite.

Rule: after #13 merges, every PR that changes `src/Edzio.Desktop/` or user-visible Core behavior must run `Invoke-UiSmoke.ps1`. Put the `UI SMOKE: PASS` or `FAIL` line and the failed checks in the PR.

If the picker step is not reliable, fix the script. Never skip or remove the check.

If the app exits after the picker closes, this is bug #28 (https://github.com/mchwalek/Edzio/issues/28). Do not fix it in unrelated work. Keep the evidence folder that the script prints (`host-crash` or `vm-crash` in `-OutDir`). Report the occurrence to the owner. Do not open an issue.

### Other scripts

| Need | Command |
| ---- | ------- |
| Publish the app, the CLI and the guest scripts | `Publish-Harness.ps1` (run again after each change) |
| Done-when round trip: CLI sends, desktop app receives, LAN then WebRTC, both directions | `Invoke-RoundTrip.ps1 -OutDir <dir> -Redact` |
| One scenario | `Invoke-TransferTest.ps1 -Transport Lan\|WebRtc -Direction HostToVm\|VmToHost -SourceFolder <dir> -FileNames <names> -OutDir <dir>` (`-UiSender` sends from the Send page. `-SendFolder <name>` also sends a folder of `-SourceFolder` and checks its tree.) |
| Fast loop, Core-only change (CLI on both ends) | `Invoke-HeadlessTransfer.ps1 -Direction <d> -Transport auto\|lan\|webrtc -Source <path> -OutDir <dir>` |
| Logs and screenshots | `Get-EdzioLogs.ps1 -OutDir <dir> -Since <time>`, `Get-Screenshots.ps1 -OutDir <dir>` |

With `-Redact`, the smoke, round-trip and headless scripts mask public IP addresses in all text files under `-OutDir` (`*.txt`, `*.log`, `*.json`, `*.md`, `*.csv`, `*.xml`). They do not mask images: look at the screenshots before you share them.

### Expected result

Every scenario folder has a `result.json`. A passing scenario shows four things:
- `ok` is true and `problems` is empty.
- The file hashes match. With `-SendFolder`, all source folders, empty folders included, are in the received tree.
- Both run logs show the channel type: `TcpTransferChannel` for LAN, `MultiWebRtcChannel` for WebRTC.
- The CLI printed a `DONE` line.

 The scripts print one `PASS` or `FAIL` line for each scenario and exit with code 0 or 1. The round trip writes `summary.json` and ends with `RESULT: PASS`. The smoke suite writes `ui-smoke-summary.json` and ends with `UI SMOKE: PASS`.

### Limits and recovery

- The guest has a Polish UI. The harness never matches English window names.
- A WebRTC run switches the VM NIC to NAT. If a run dies before it restores the NIC, run `Set-VmNetworkMode.ps1 -Mode Bridged`.
- A LAN run can fail with CLI exit code 5 on a host with several NICs. This is a known problem.

## Test Doubles Available

These live in the test project and can be reused in new tests:

| Type | Location | Use for |
| ---- | -------- | ------- |
| `FakeSignalingClient` | `Core.Tests/Signaling/FakeSignalingClient.cs` | Testing anything that depends on `ISignalingClient`. Has `SimulateOfferReceived(sdp)`, `SimulatePeerJoined()`, etc. Tracks `SentOffers`, `SentAnswers`, `SentIceCandidates`. |
| `FakeLocalDiscovery` | `Core.Tests/Discovery/FakeLocalDiscovery.cs` | Testing anything that depends on `ILocalDiscovery`. Has `SimulateDiscovery(peer)` and `SimulateRemoval(peer)`. |
| `StubChannel` (inline) | Defined locally in each test file | Testing `TransferSession` send/receive. No shared reusable class exists — define it inline in the test file. See `TransferSessionReceiveTests.cs` for the pattern (uses `EnqueueInbound(byte[])` + `SentMessages`). |

## In-Memory SQLite Pattern

`TransferRepository` requires `TransferDbContext`. Use an open `SqliteConnection` to keep the in-memory database alive across multiple DbContext instances:

```csharp
private SqliteConnection CreateDb(out TransferRepository repo)
{
    var conn = new SqliteConnection("Data Source=:memory:");
    conn.Open();
    var opts = new DbContextOptionsBuilder<TransferDbContext>()
        .UseSqlite(conn).Options;
    var db = new TransferDbContext(opts);
    db.Database.EnsureCreated();
    repo = new TransferRepository(db);
    return conn; // dispose in test cleanup
}
```

Do NOT use `"DataSource=:memory:"` with a fresh DbContext per call — each call gets a separate empty database.

## Progress<T> Gotcha

`new Progress<T>(callback)` dispatches callbacks asynchronously on the thread pool. This makes timing assertions flaky. Use a synchronous wrapper instead:

```csharp
private class SyncProgress<T> : IProgress<T>
{
    private readonly Action<T> _handler;
    public SyncProgress(Action<T> handler) => _handler = handler;
    public void Report(T value) => _handler(value);
}
```

## Unit Test Patterns

### xUnit + NSubstitute + FluentAssertions

```csharp
using FluentAssertions;
using NSubstitute;
using Xunit;

public class MyTests : IDisposable
{
    private readonly ISignalingClient _signaling = Substitute.For<ISignalingClient>();

    [Fact]
    public async Task DoSomething_WhenCondition_ProducesResult()
    {
        _signaling.RegisterAsReceiverAsync().Returns("ABC123");

        var result = await _signaling.RegisterAsReceiverAsync();

        result.Should().Be("ABC123");
    }

    public void Dispose() { /* cleanup */ }
}
```

### Temp directory for file tests

```csharp
public class MyFileTests : IDisposable
{
    private readonly string _tempDir = Path.Combine(Path.GetTempPath(), Path.GetRandomFileName());

    public MyFileTests() => Directory.CreateDirectory(_tempDir);
    public void Dispose() => Directory.Delete(_tempDir, recursive: true);
}
```

### Testing TransferSession

Define a `StubChannel` inline in your test file (see `TransferSessionReceiveTests.cs` for the full implementation). The receive side uses `EnqueueInbound(byte[])` to pre-queue messages; the send side stores outbound messages in a `SentMessages` list. Build framed messages manually:

```csharp
// 0x01 Manifest message
var json = JsonSerializer.Serialize(manifest);
var manifestMsg = new byte[] { 0x01 }.Concat(Encoding.UTF8.GetBytes(json)).ToArray();
stub.EnqueueInbound(manifestMsg);

// 0x02 Resume message (empty — no chunks received yet)
var resumeMsg = new byte[] { 0x02 }.Concat(Encoding.UTF8.GetBytes("[]")).ToArray();
stub.EnqueueInbound(resumeMsg);

// 0x03 Chunk message
var chunkMsg = new byte[1 + 4 + 4 + data.Length];
chunkMsg[0] = 0x03;
BinaryPrimitives.WriteInt32LittleEndian(chunkMsg.AsSpan(1), fileIndex);
BinaryPrimitives.WriteInt32LittleEndian(chunkMsg.AsSpan(5), chunkIndex);
data.CopyTo(chunkMsg, 9);
stub.EnqueueInbound(chunkMsg);

// 0x04 Done
stub.EnqueueInbound(new byte[] { 0x04 });
```

## Adding New Tests

### New Core unit test

1. Create file in the matching subfolder under `tests/Edzio.Core.Tests/`
2. Use `FakeSignalingClient` or `FakeLocalDiscovery` as needed. For a channel, define a `StubChannel` inline in the test file
3. For file-touching tests: use a temp directory pattern
4. For persistence tests: use in-memory SQLite pattern
5. Run: `dotnet test tests/Edzio.Core.Tests/Edzio.Core.Tests.csproj`

### New SignalingServer test

1. Create file under `tests/Edzio.SignalingServer.Tests/`
2. `PairingCodeService` is a pure class — test it directly with `new PairingCodeService()`
3. To test the hub, start the server with `WebApplicationFactory<Program>`. Connect with `HttpTransportType.LongPolling` and `HttpMessageHandlerFactory = _ => server.CreateHandler()`. `Hubs/SignalingHubRateLimitTests.cs` shows the pattern. `TestServer` has no socket address, so that file adds a test-only `IStartupFilter` that sets `Connection.RemoteIpAddress` from an `X-Test-Socket-Ip` header. It sets `ForwardedHeaders:KnownProxies` with `UseSetting` and sends `X-Forwarded-For` to set the client IP behind that proxy.
4. Run: `dotnet test tests/Edzio.SignalingServer.Tests/`

## Test File Naming Conventions

| What you're testing | File name pattern |
| ------------------- | ----------------- |
| A class or static class | `{ClassName}Tests.cs` |
| A fake/stub for use by others | `Fake{InterfaceName}.cs` |
| A stub channel | Define `StubChannel` inline in the test file. No shared file exists. |

Test files mirror the `src/` structure under `tests/Edzio.Core.Tests/`.
