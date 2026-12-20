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
internal sealed class TransferRunner
{
    private const string Component = "TransferCli";
    private readonly CliOptions _options;
    private readonly CliLog _log;
    private string _stage = "starting";

    public TransferRunner(CliOptions options, CliLog log)
    {
        _options = options;
        _log = log;
    }

    public async Task<int> RunAsync()
    {
        var dbPath = Path.Combine(Path.GetTempPath(), "Edzio.TransferCli", $"transfers-{Environment.ProcessId}.db");
        try
        {
            using var deadline = new CancellationTokenSource(_options.Timeout);
            try
            {
                return await RunCoreAsync(dbPath, deadline.Token);
            }
            catch (OperationCanceledException) when (deadline.IsCancellationRequested)
            {
                return Fail(ExitCodes.Timeout, $"timed out after {_options.Timeout.TotalSeconds:0} s while {_stage}");
            }
            catch (CliFailure failure)
            {
                return Fail(failure.ExitCode, failure.Message, failure.InnerException ?? failure);
            }
        }
        finally
        {
            DeleteDatabase(dbPath);
        }
    }

    private async Task<int> RunCoreAsync(string dbPath, CancellationToken ct)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(dbPath)!);
        var dbOptions = new DbContextOptionsBuilder<TransferDbContext>().UseSqlite($"DataSource={dbPath}").Options;
        await using var db = new TransferDbContext(dbOptions);
        await db.Database.EnsureCreatedAsync(ct);
        var repo = new TransferRepository(db);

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

            Directory.CreateDirectory(_options.OutDirectory!);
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

        var joined = await Stage(ExitCodes.SignalingFailed, "joining the receiver", () => signaling.JoinAsSenderAsync(_options.Code!, ct));
        if (!joined)
            throw new CliFailure(ExitCodes.JoinFailed, "invalid or expired code");
        _log.Info(Component, "JoinAsSender succeeded - receiver is connected");

        await using var channel = await Stage(ExitCodes.ChannelFailed, "opening the transfer channel", () =>
            TransferChannelNegotiator.ConnectAsSenderAsync(
                RtcConfig(), signaling, new CliLogger<WebRtcChannel>(_log), _options.Transport, ct));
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

    private static RTCConfiguration RtcConfig() => new()
    {
        iceServers = new List<RTCIceServer> { new() { urls = CliDefaults.StunUrl } }
    };

    private void PublishCode(string code)
    {
        Console.Out.WriteLine($"CODE {code}");
        Console.Out.Flush();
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
        Console.Out.WriteLine($"DONE {channelType} {files} {bytes}");
        Console.Out.Flush();
    }

    private int Fail(int exitCode, string message, Exception? ex = null)
    {
        var line = $"ERROR {exitCode} {message}".ReplaceLineEndings(" ");
        _log.Error(Component, line, ex);
        Console.Error.WriteLine(line);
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
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (CliFailure)
        {
            throw;
        }
        catch (Exception ex)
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
