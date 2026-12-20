using Edzio.Core.Models;
using Edzio.Core.Persistence;
using Edzio.Core.Signaling;
using Edzio.Core.Transfer;
using Edzio.Core.WebRtc;
using Microsoft.Data.Sqlite;
using Microsoft.EntityFrameworkCore;
using SIPSorcery.Net;

namespace Edzio.TransferCli;

/// <summary>Runs one send or receive command and maps every failure to an exit code.</summary>
public sealed class TransferRunner
{
    private const string Component = "TransferCli";
    private readonly CliOptions _options;
    private readonly CliLog _log;
    private readonly string _databasePath;
    private readonly TextWriter _stdout;
    private readonly TextWriter _stderr;
    private string _stage = "starting";

    /// <summary>Creates a runner.</summary>
    /// <param name="options">The parsed command line.</param>
    /// <param name="log">The log file.</param>
    /// <param name="stdout">Receives the CODE and DONE lines. Null means the console.</param>
    /// <param name="stderr">Receives the ERROR line. Null means the console.</param>
    /// <param name="databasePath">The temporary SQLite file. Null means a file in the temp folder.</param>
    public TransferRunner(CliOptions options, CliLog log, TextWriter? stdout = null, TextWriter? stderr = null, string? databasePath = null)
    {
        _options = options;
        _log = log;
        _stdout = stdout ?? Console.Out;
        _stderr = stderr ?? Console.Error;
        _databasePath = databasePath
            ?? Path.Combine(Path.GetTempPath(), "Edzio.TransferCli", $"transfers-{Environment.ProcessId}.db");
    }

    /// <summary>Returns the exit code to report. A failure after the deadline is a timeout.</summary>
    /// <param name="exitCode">The exit code of the failed step.</param>
    /// <param name="deadlineExpired">True when the <c>--timeout</c> deadline has passed.</param>
    public static int ResolveExitCode(int exitCode, bool deadlineExpired)
        => deadlineExpired && exitCode != ExitCodes.Ok && exitCode != ExitCodes.BadArguments
            ? ExitCodes.Timeout
            : exitCode;

    /// <summary>Runs the command and returns the exit code.</summary>
    /// <param name="cancel">Stops the command, for example on Ctrl+C.</param>
    public async Task<int> RunAsync(CancellationToken cancel = default)
    {
        try
        {
            using var deadline = new CancellationTokenSource(_options.Timeout);
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(deadline.Token, cancel);
            try
            {
                return await RunCoreAsync(_databasePath, linked.Token);
            }
            catch (OperationCanceledException) when (deadline.IsCancellationRequested)
            {
                return Fail(ExitCodes.Timeout, $"timed out after {_options.Timeout.TotalSeconds:0} s while {_stage}");
            }
            catch (OperationCanceledException) when (cancel.IsCancellationRequested)
            {
                return Fail(ExitCodes.Unexpected, $"cancelled while {_stage}");
            }
            catch (CliFailure failure)
            {
                var code = ResolveExitCode(failure.ExitCode, deadline.IsCancellationRequested);
                var message = code == failure.ExitCode
                    ? failure.Message
                    : $"timed out after {_options.Timeout.TotalSeconds:0} s while {_stage}";
                return Fail(code, message, failure.InnerException ?? failure);
            }
        }
        finally
        {
            DeleteDatabase(_databasePath);
        }
    }

    private async Task<int> RunCoreAsync(string dbPath, CancellationToken ct)
    {
        if (_options.Command == CliCommand.Receive)
            PrepareOutDirectory();

        var dbOptions = new DbContextOptionsBuilder<TransferDbContext>().UseSqlite($"DataSource={dbPath}").Options;
        await using var db = new TransferDbContext(dbOptions);
        var repo = await Stage(ExitCodes.Unexpected, "creating the temporary database", async () =>
        {
            Directory.CreateDirectory(Path.GetDirectoryName(dbPath)!);
            await db.Database.EnsureCreatedAsync(ct);
            return new TransferRepository(db);
        });

        var signaling = new SignalingClient(new CliLogger<SignalingClient>(_log));
        var manager = new SignalingConnectionManager(signaling);
        try
        {
            return _options.Command == CliCommand.Receive
                ? await ReceiveAsync(signaling, manager, repo, ct)
                : await SendAsync(signaling, manager, repo, ct);
        }
        finally
        {
            await DisposeQuietlyAsync(manager);
            await DisposeQuietlyAsync(signaling);
        }
    }

    private async Task<int> ReceiveAsync(
        SignalingClient signaling, SignalingConnectionManager manager, TransferRepository repo, CancellationToken ct)
    {
        string code;
        var peerJoined = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        EventHandler onPeerJoined = (_, _) => peerJoined.TrySetResult();
        signaling.PeerJoined += onPeerJoined;
        try
        {
            code = await Stage(ExitCodes.SignalingFailed, "connecting to the signaling server", async () =>
            {
                manager.Start(_options.Server);
                await manager.WaitForConnectedAsync(ct);
                _log.Info(Component, "Signaling connection ready");
                return await signaling.RegisterAsReceiverAsync(ct);
            });
            _log.Info(Component, $"Registered as receiver, code: {code}");
            PublishCode(code);

            await Stage(ExitCodes.SignalingFailed, "waiting for the sender to join", () => peerJoined.Task.WaitAsync(ct));
            _log.Info(Component, "PeerJoined received - sender has connected to the signaling server");

            await using var channel = await Stage(ExitCodes.ChannelFailed, "opening the transfer channel", () =>
                TransferChannelNegotiator.ConnectAsReceiverAsync(
                    RtcConfig(), signaling, new CliLogger<WebRtcChannel>(_log), _options.Transport, ct));
            var type = channel.GetType().Name;
            _log.Info(Component, $"Channel established: {type}");

            var manifest = await Stage(ExitCodes.TransferFailed, "receiving files", () =>
                TransferSession.ReceiveAsync(_options.OutDirectory!, "Sender", channel, repo, null, ct));
            Done(type, manifest.Files.Count, manifest.TotalBytes);
            return ExitCodes.Ok;
        }
        finally
        {
            signaling.PeerJoined -= onPeerJoined;
        }
    }

    private async Task<int> SendAsync(
        SignalingClient signaling, SignalingConnectionManager manager, TransferRepository repo, CancellationToken ct)
    {
        foreach (var path in _options.Paths)
        {
            if (!File.Exists(path) && !Directory.Exists(path))
                throw new CliFailure(ExitCodes.BadArguments, $"path does not exist: {path}");
        }

        var manifest = await Stage(ExitCodes.TransferFailed, "building the manifest", () =>
            TransferManifestBuilder.BuildAsync(Guid.NewGuid().ToString(), _options.Paths));
        _log.Info(Component, $"Manifest built: {manifest.Files.Count} file(s), {manifest.TotalBytes:N0} bytes");

        await Stage(ExitCodes.SignalingFailed, "connecting to the signaling server", async () =>
        {
            manager.Start(_options.Server);
            await manager.WaitForConnectedAsync(ct);
        });
        _log.Info(Component, "Signaling connection ready");

        // The receiver sends its LAN endpoint right after the join. Subscribe first so a slow start here cannot miss it.
        using var lanAdvertisement = new LanAdvertisementCatcher(signaling);
        var joined = await Stage(ExitCodes.SignalingFailed, "joining the receiver", () => signaling.JoinAsSenderAsync(_options.Code!, ct));
        if (!joined)
            throw new CliFailure(ExitCodes.JoinFailed, "invalid or expired code");
        _log.Info(Component, "JoinAsSender succeeded - receiver is connected");

        await using var channel = await Stage(ExitCodes.ChannelFailed, "opening the transfer channel", () =>
            TransferChannelNegotiator.ConnectAsSenderAsync(
                RtcConfig(), signaling, new CliLogger<WebRtcChannel>(_log), _options.Transport, lanAdvertisement, ct));
        var type = channel.GetType().Name;
        _log.Info(Component, $"Channel established: {type}");

        // Same rule as SendViewModel: the parent folder of the first path. The parser
        // checks that every path has the same parent.
        var sourceRoot = CliParser.ParentOf(_options.Paths[0])!;
        await Stage(ExitCodes.TransferFailed, "sending files", () =>
            TransferSession.SendAsync(sourceRoot, manifest, channel, repo, null, ct));
        Done(type, manifest.Files.Count, manifest.TotalBytes);
        return ExitCodes.Ok;
    }

    private void PrepareOutDirectory()
    {
        try
        {
            Directory.CreateDirectory(_options.OutDirectory!);
        }
        catch (Exception ex)
        {
            throw new CliFailure(ExitCodes.BadArguments, $"cannot create --out folder {_options.OutDirectory}: {ex.Message}", ex);
        }
    }

    private static RTCConfiguration RtcConfig() => new()
    {
        iceServers = new List<RTCIceServer> { new() { urls = CliDefaults.StunUrl } }
    };

    private void PublishCode(string code)
    {
        _stdout.WriteLine($"CODE {code}");
        _stdout.Flush();
        if (_options.CodeFile is null) return;
        try
        {
            var directory = Path.GetDirectoryName(_options.CodeFile);
            if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);
            var temp = _options.CodeFile + ".tmp";
            File.WriteAllText(temp, code);
            File.Move(temp, _options.CodeFile, overwrite: true);
        }
        catch (Exception ex)
        {
            throw new CliFailure(ExitCodes.BadArguments, $"cannot write --code-file: {ex.Message}", ex);
        }
    }

    private void Done(string channelType, int files, long bytes)
    {
        _log.Info(Component, $"Transfer complete: {files} file(s), {bytes:N0} bytes");
        _stdout.WriteLine($"DONE {channelType} {files} {bytes}");
        _stdout.Flush();
    }

    private int Fail(int exitCode, string message, Exception? ex = null)
    {
        var line = $"ERROR {exitCode} {message}".ReplaceLineEndings(" ");
        _log.Error(Component, line, ex);
        _stderr.WriteLine(line);
        return exitCode;
    }

    /// <summary>Runs one step. A failure becomes a <see cref="CliFailure"/> with the exit code of the step.</summary>
    private async Task<T> Stage<T>(int exitCode, string description, Func<Task<T>> step)
    {
        _stage = description;
        try
        {
            return await step();
        }
        catch (Exception ex) when (ex is not OperationCanceledException and not CliFailure)
        {
            throw new CliFailure(exitCode, $"failed while {description}: {ex.Message}", ex);
        }
    }

    private Task Stage(int exitCode, string description, Func<Task> step)
        => Stage<bool>(exitCode, description, async () => { await step(); return true; });

    private static async ValueTask DisposeQuietlyAsync(IAsyncDisposable disposable)
    {
        try { await disposable.DisposeAsync(); }
        catch { /* the command result is already decided */ }
    }

    private static void DeleteDatabase(string dbPath)
    {
        try
        {
            SqliteConnection.ClearAllPools();
            foreach (var file in new[] { dbPath, dbPath + "-wal", dbPath + "-shm", dbPath + "-journal" })
                if (File.Exists(file)) File.Delete(file);
        }
        catch { /* a leftover temp file is harmless */ }
    }
}
