using System.Text.Json;
using Edzio.Core.Logging;
using Edzio.Core.Models;
using Edzio.Core.Persistence;
using Edzio.Core.Tests.Transfer;
using Edzio.Core.Transfer;
using FluentAssertions;
using Microsoft.Data.Sqlite;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Time.Testing;
using Xunit;

namespace Edzio.Core.Tests.Persistence;

public class ExpiredSessionCleanupTests : IAsyncDisposable
{
    private static readonly TimeSpan Retention = TimeSpan.FromDays(7);

    private readonly SqliteConnection _connection = new("DataSource=:memory:");
    private readonly TransferDbContext _db;
    private readonly FakeTimeProvider _time = new(new DateTimeOffset(2026, 12, 1, 12, 0, 0, TimeSpan.Zero));
    private readonly TransferRepository _repo;
    private readonly RecordingLogger _log = new();
    private readonly string _root = Path.Combine(Path.GetTempPath(), "edzio-cleanup-" + Path.GetRandomFileName());

    public ExpiredSessionCleanupTests()
    {
        _connection.Open();
        _db = new TransferDbContext(new DbContextOptionsBuilder<TransferDbContext>().UseSqlite(_connection).Options);
        TransferDbSchema.EnsureCreated(_db);
        _repo = new TransferRepository(_db, _time);
        Directory.CreateDirectory(_root);
    }

    public async ValueTask DisposeAsync()
    {
        await _db.DisposeAsync();
        await _connection.DisposeAsync();
        if (Directory.Exists(_root))
            Directory.Delete(_root, recursive: true);
    }

    private ExpiredSessionCleanup NewCleanup() => new(_repo, _log);

    private static string ManifestJson(string sessionId, params string[] relativePaths) =>
        JsonSerializer.Serialize(new TransferManifest(sessionId, 0,
            relativePaths.Select(p => new FileEntry(p, 0, Array.Empty<ChunkInfo>())).ToList()));

    private string CreateFile(string relativePath)
    {
        var path = Path.Combine(_root, relativePath.Replace('/', Path.DirectorySeparatorChar));
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, "x");
        return path;
    }

    private Task SaveReceive(string sessionId, TransferStatus status, params string[] relativePaths) =>
        _repo.SaveSessionAsync(sessionId, "peer", TransferDirection.Receive,
            ManifestJson(sessionId, relativePaths), status, outputRoot: _root);

    [Fact]
    public async Task RunAsync_ExpiredIncompleteReceive_DeletesItsPartFilesOnly()
    {
        var part = CreateFile("a.txt.part");
        var nestedPart = CreateFile("dir/b.bin.part");
        var finalFile = CreateFile("c.txt");
        var unrelated = CreateFile("other.txt.part");
        await SaveReceive("old", TransferStatus.Failed, "a.txt", "dir/b.bin", "c.txt");
        _time.Advance(TimeSpan.FromDays(8));

        var result = await NewCleanup().RunAsync(Retention);

        result.Should().Be(new ExpiredSessionCleanupResult(SessionsDeleted: 1, PartFilesDeleted: 2));
        File.Exists(part).Should().BeFalse();
        File.Exists(nestedPart).Should().BeFalse();
        File.Exists(finalFile).Should().BeTrue();
        File.Exists(unrelated).Should().BeTrue();
        Directory.Exists(Path.Combine(_root, "dir")).Should().BeTrue("cleanup never deletes folders");
    }

    [Fact]
    public async Task RunAsync_SixDaysIdleReceive_KeepsSessionAndPartFile()
    {
        var part = CreateFile("a.txt.part");
        await SaveReceive("recent", TransferStatus.InProgress, "a.txt");
        _time.Advance(TimeSpan.FromDays(6));

        var result = await NewCleanup().RunAsync(Retention);

        result.Should().Be(new ExpiredSessionCleanupResult(0, 0));
        File.Exists(part).Should().BeTrue();
        (await _repo.GetSessionAsync("recent")).Should().NotBeNull();
    }

    [Fact]
    public async Task RunAsync_ExpiredCompletedReceiveOrSend_KeepsFilesWithTheSameName()
    {
        var part = CreateFile("a.txt.part");
        await SaveReceive("done", TransferStatus.Completed, "a.txt");
        await _repo.SaveSessionAsync("send", "peer", TransferDirection.Send,
            ManifestJson("send", "a.txt"), TransferStatus.Failed);
        _time.Advance(TimeSpan.FromDays(8));

        var result = await NewCleanup().RunAsync(Retention);

        result.Should().Be(new ExpiredSessionCleanupResult(2, 0));
        File.Exists(part).Should().BeTrue();
    }

    [Fact]
    public async Task RunAsync_PartFileSharedWithALiveRetry_KeepsIt()
    {
        var part = CreateFile("a.txt.part");
        await SaveReceive("first-try", TransferStatus.Failed, "a.txt");
        _time.Advance(TimeSpan.FromDays(6));
        await SaveReceive("retry", TransferStatus.InProgress, "a.txt");
        _time.Advance(TimeSpan.FromDays(2));

        var result = await NewCleanup().RunAsync(Retention);

        result.Should().Be(new ExpiredSessionCleanupResult(1, 0));
        File.Exists(part).Should().BeTrue();
    }

    [Fact]
    public async Task RunAsync_ManifestPathOutsideTheOutputFolder_IsNotTouched()
    {
        var outside = Path.Combine(Path.GetDirectoryName(_root)!, Path.GetFileName(_root) + "-escape.txt.part");
        File.WriteAllText(outside, "x");
        try
        {
            await SaveReceive("evil", TransferStatus.Failed, "../" + Path.GetFileName(_root) + "-escape.txt");
            _time.Advance(TimeSpan.FromDays(8));

            var result = await NewCleanup().RunAsync(Retention);

            result.Should().Be(new ExpiredSessionCleanupResult(1, 0));
            File.Exists(outside).Should().BeTrue();
            _log.Warnings.Should().Contain(w => w.Contains("evil"));
        }
        finally
        {
            File.Delete(outside);
        }
    }

    [Fact]
    public async Task RunAsync_LockedPartFile_LogsAWarningAndDeletesTheOthers()
    {
        var locked = CreateFile("locked.txt.part");
        var free = CreateFile("free.txt.part");
        await SaveReceive("old", TransferStatus.InProgress, "locked.txt", "free.txt");
        _time.Advance(TimeSpan.FromDays(8));

        ExpiredSessionCleanupResult result;
        using (new FileStream(locked, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            result = await NewCleanup().RunAsync(Retention);

        if (OperatingSystem.IsWindows())
        {
            result.Should().Be(new ExpiredSessionCleanupResult(1, 1));
            File.Exists(locked).Should().BeTrue();
            _log.Warnings.Should().Contain(w => w.Contains("locked.txt.part"));
        }
        File.Exists(free).Should().BeFalse();
    }

    [Fact]
    public async Task RunAsync_SessionWithoutOutputFolder_DeletesTheRowAndNoFiles()
    {
        var part = CreateFile("a.txt.part");
        await _repo.SaveSessionAsync("legacy", "peer", TransferDirection.Receive,
            ManifestJson("legacy", "a.txt"), TransferStatus.Failed);
        _time.Advance(TimeSpan.FromDays(8));

        var result = await NewCleanup().RunAsync(Retention);

        result.Should().Be(new ExpiredSessionCleanupResult(1, 0));
        File.Exists(part).Should().BeTrue();
    }

    [Fact]
    public async Task RunAsync_UnreadableManifest_LogsAWarningAndContinues()
    {
        var part = CreateFile("a.txt.part");
        await _repo.SaveSessionAsync("broken", "peer", TransferDirection.Receive, "not json",
            TransferStatus.Failed, outputRoot: _root);
        await SaveReceive("old", TransferStatus.Failed, "a.txt");
        _time.Advance(TimeSpan.FromDays(8));

        var result = await NewCleanup().RunAsync(Retention);

        result.Should().Be(new ExpiredSessionCleanupResult(2, 1));
        File.Exists(part).Should().BeFalse();
        _log.Warnings.Should().Contain(w => w.Contains("broken"));
    }

    [Fact]
    public async Task RunAsync_AfterAnInterruptedReceive_DeletesThePartFileThatTheReceiveCreated()
    {
        var data = new byte[] { 1, 2, 3 };
        var hash = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(data)).ToLowerInvariant();
        var manifest = new TransferManifest("interrupted", data.Length,
            new[] { new FileEntry("photo.jpg", data.Length, new[] { new ChunkInfo(0, data.Length, hash) }) });
        var channel = new StubChannel();
        channel.EnqueueInbound(MessageBuilder.ManifestMessage(manifest));
        // The stub channel throws when it has no more messages: the sender went away before Done.
        var receive = () => TransferSession.ReceiveAsync(_root, "peer", channel, _repo);
        await receive.Should().ThrowAsync<InvalidOperationException>();
        File.Exists(Path.Combine(_root, "photo.jpg.part")).Should().BeTrue();
        _time.Advance(TimeSpan.FromDays(8));

        var result = await NewCleanup().RunAsync(Retention);

        result.Should().Be(new ExpiredSessionCleanupResult(1, 1));
        File.Exists(Path.Combine(_root, "photo.jpg.part")).Should().BeFalse();
    }

    private sealed class RecordingLogger : IEdzioLogger
    {
        public List<string> Infos { get; } = new();
        public List<string> Warnings { get; } = new();
        public void Info(string message) => Infos.Add(message);
        public void Warn(string message) => Warnings.Add(message);
    }
}
