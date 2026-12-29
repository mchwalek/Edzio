using Edzio.Core.Persistence;
using FluentAssertions;
using Microsoft.Data.Sqlite;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Time.Testing;
using Xunit;

namespace Edzio.Core.Tests.Persistence;

public class TransferRepositoryTests : IAsyncDisposable
{
    private readonly SqliteConnection _connection;
    private readonly TransferDbContext _db;
    private readonly TransferRepository _repo;
    private readonly FakeTimeProvider _time = new(new DateTimeOffset(2026, 12, 1, 12, 0, 0, TimeSpan.Zero));

    public TransferRepositoryTests()
    {
        // Keep connection open so the in-memory database persists for the test lifetime
        _connection = new SqliteConnection("DataSource=:memory:");
        _connection.Open();

        var options = new DbContextOptionsBuilder<TransferDbContext>()
            .UseSqlite(_connection)
            .Options;
        _db = new TransferDbContext(options);
        _db.Database.EnsureCreated();
        _repo = new TransferRepository(_db, _time);
    }

    public async ValueTask DisposeAsync()
    {
        await _db.DisposeAsync();
        await _connection.DisposeAsync();
    }

    [Fact]
    public async Task SaveAndGetSession_RoundTrips()
    {
        await _repo.SaveSessionAsync("ses1", "Alice", TransferDirection.Send, "{}", TransferStatus.InProgress);
        var loaded = await _repo.GetSessionAsync("ses1");

        loaded.Should().NotBeNull();
        loaded!.SessionId.Should().Be("ses1");
        loaded.PeerName.Should().Be("Alice");
        loaded.Direction.Should().Be(TransferDirection.Send);
    }

    [Fact]
    public async Task MarkChunkReceived_ThenGetReceivedChunks_ReturnsIt()
    {
        await _repo.SaveSessionAsync("ses2", "Bob", TransferDirection.Receive, "{}", TransferStatus.InProgress);
        await _repo.MarkChunkReceivedAsync("ses2", 0, 5);
        await _repo.MarkChunkReceivedAsync("ses2", 1, 0);

        var chunks = await _repo.GetReceivedChunksAsync("ses2");

        chunks.Should().HaveCount(2);
        chunks.Should().Contain((0, 5));
        chunks.Should().Contain((1, 0));
    }

    [Fact]
    public async Task MarkChunkReceived_Idempotent_DoesNotDuplicate()
    {
        await _repo.SaveSessionAsync("ses3", "Carol", TransferDirection.Receive, "{}", TransferStatus.InProgress);
        await _repo.MarkChunkReceivedAsync("ses3", 0, 0);
        await _repo.MarkChunkReceivedAsync("ses3", 0, 0); // duplicate

        var chunks = await _repo.GetReceivedChunksAsync("ses3");
        chunks.Should().HaveCount(1);
    }

    [Fact]
    public async Task DeleteExpiredSessions_EightDaysIdleIsDeleted_SixDaysIdleStays()
    {
        await _repo.SaveSessionAsync("old", "Dan", TransferDirection.Send, "{}", TransferStatus.InProgress);
        _time.Advance(TimeSpan.FromDays(2));
        await _repo.SaveSessionAsync("recent", "Erin", TransferDirection.Receive, "{}", TransferStatus.Failed);
        _time.Advance(TimeSpan.FromDays(6));

        var deleted = await _repo.DeleteExpiredSessionsAsync(TimeSpan.FromDays(7));

        deleted.Select(s => s.SessionId).Should().Equal("old");
        (await FreshContext().Sessions.Select(s => s.SessionId).ToListAsync()).Should().Equal("recent");
    }

    [Fact]
    public async Task DeleteExpiredSessions_OldSessionWithRecentChunkActivity_Stays()
    {
        await _repo.SaveSessionAsync("resumed", "Fay", TransferDirection.Receive, "{}", TransferStatus.InProgress);
        _time.Advance(TimeSpan.FromDays(6));
        await _repo.MarkChunksReceivedAsync("resumed", new[] { (0, 0) });
        _time.Advance(TimeSpan.FromDays(2));

        var deleted = await _repo.DeleteExpiredSessionsAsync(TimeSpan.FromDays(7));

        deleted.Should().BeEmpty();
        (await FreshContext().Sessions.FindAsync("resumed")).Should().NotBeNull();
    }

    [Fact]
    public async Task DeleteExpiredSessions_OldSessionWithRecentSingleChunkMark_Stays()
    {
        await _repo.SaveSessionAsync("resumed", "Fay", TransferDirection.Receive, "{}", TransferStatus.InProgress);
        _time.Advance(TimeSpan.FromDays(6));
        await _repo.MarkChunkReceivedAsync("resumed", 0, 0);
        _time.Advance(TimeSpan.FromDays(2));

        (await _repo.DeleteExpiredSessionsAsync(TimeSpan.FromDays(7))).Should().BeEmpty();
    }

    [Fact]
    public async Task DeleteExpiredSessions_OldSessionWithRecentStatusChange_Stays()
    {
        await _repo.SaveSessionAsync("s", "Gil", TransferDirection.Send, "{}", TransferStatus.InProgress);
        _time.Advance(TimeSpan.FromDays(6));
        await _repo.UpdateStatusAsync("s", TransferStatus.Failed);
        _time.Advance(TimeSpan.FromDays(2));

        (await _repo.DeleteExpiredSessionsAsync(TimeSpan.FromDays(7))).Should().BeEmpty();
    }

    [Fact]
    public async Task DeleteExpiredSessions_AlsoDeletesTheSessionsChunkRows()
    {
        await _repo.SaveSessionAsync("old", "Dan", TransferDirection.Receive, "{}", TransferStatus.InProgress);
        await _repo.MarkChunksReceivedAsync("old", new[] { (0, 0), (0, 1) });
        await _repo.SaveSessionAsync("keep", "Erin", TransferDirection.Receive, "{}", TransferStatus.InProgress);
        await _repo.MarkChunkReceivedAsync("keep", 0, 0);
        _time.Advance(TimeSpan.FromDays(8));
        await _repo.UpdateStatusAsync("keep", TransferStatus.Failed);

        await _repo.DeleteExpiredSessionsAsync(TimeSpan.FromDays(7));

        var rows = await FreshContext().ReceivedChunks.Select(c => c.SessionId).ToListAsync();
        rows.Should().Equal("keep");
    }

    [Fact]
    public async Task SaveSession_StoresOutputRoot_AndKeepsItWhenAnUpdatePassesNull()
    {
        await _repo.SaveSessionAsync("r", "Hal", TransferDirection.Receive, "{}", TransferStatus.InProgress, outputRoot: "C:/in");
        await _repo.SaveSessionAsync("r", "Hal", TransferDirection.Receive, "{}", TransferStatus.Failed);

        (await FreshContext().Sessions.FindAsync("r"))!.OutputRoot.Should().Be("C:/in");
    }

    [Fact]
    public async Task GetIncompleteReceiveSessions_ReturnsOnlyReceivesThatDidNotComplete()
    {
        await _repo.SaveSessionAsync("r-prog", "A", TransferDirection.Receive, "{}", TransferStatus.InProgress);
        await _repo.SaveSessionAsync("r-fail", "A", TransferDirection.Receive, "{}", TransferStatus.Failed);
        await _repo.SaveSessionAsync("r-done", "A", TransferDirection.Receive, "{}", TransferStatus.Completed);
        await _repo.SaveSessionAsync("s-prog", "A", TransferDirection.Send, "{}", TransferStatus.InProgress);

        var sessions = await _repo.GetIncompleteReceiveSessionsAsync();

        sessions.Select(s => s.SessionId).Should().BeEquivalentTo("r-prog", "r-fail");
    }

    // A second context on the same connection reads what the database holds, not the first context's cache.
    private TransferDbContext FreshContext() =>
        new(new DbContextOptionsBuilder<TransferDbContext>().UseSqlite(_connection).Options);
}
