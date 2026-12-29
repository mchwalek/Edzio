using Edzio.Core.Persistence;
using FluentAssertions;
using Microsoft.Data.Sqlite;
using Microsoft.EntityFrameworkCore;
using Xunit;

namespace Edzio.Core.Tests.Persistence;

public class TransferDbSchemaTests : IAsyncDisposable
{
    // The schema that EnsureCreated made before issue #16 added LastActivityAt and OutputRoot.
    private const string OldSchemaSql = """
        CREATE TABLE "Sessions" (
            "SessionId" TEXT NOT NULL CONSTRAINT "PK_Sessions" PRIMARY KEY,
            "PeerName" TEXT NOT NULL,
            "Direction" INTEGER NOT NULL,
            "ManifestJson" TEXT NOT NULL,
            "Status" INTEGER NOT NULL,
            "CreatedAt" TEXT NOT NULL);
        CREATE TABLE "ReceivedChunks" (
            "Id" INTEGER NOT NULL CONSTRAINT "PK_ReceivedChunks" PRIMARY KEY AUTOINCREMENT,
            "SessionId" TEXT NOT NULL,
            "FileIndex" INTEGER NOT NULL,
            "ChunkIndex" INTEGER NOT NULL,
            CONSTRAINT "FK_ReceivedChunks_Sessions_SessionId" FOREIGN KEY ("SessionId")
                REFERENCES "Sessions" ("SessionId") ON DELETE CASCADE);
        CREATE UNIQUE INDEX "IX_ReceivedChunks_SessionId_FileIndex_ChunkIndex"
            ON "ReceivedChunks" ("SessionId", "FileIndex", "ChunkIndex");
        INSERT INTO "Sessions" VALUES ('old', 'Dan', 1, '{}', 0, '2026-12-01 10:00:00+00:00');
        INSERT INTO "ReceivedChunks" ("SessionId", "FileIndex", "ChunkIndex") VALUES ('old', 0, 3);
        """;

    private readonly SqliteConnection _connection = new("DataSource=:memory:");

    public TransferDbSchemaTests() => _connection.Open();

    public async ValueTask DisposeAsync() => await _connection.DisposeAsync();

    private TransferDbContext NewContext() =>
        new(new DbContextOptionsBuilder<TransferDbContext>().UseSqlite(_connection).Options);

    [Fact]
    public async Task EnsureCreated_OnOldSchema_AddsColumnsAndKeepsRows()
    {
        using (var cmd = _connection.CreateCommand())
        {
            cmd.CommandText = OldSchemaSql;
            cmd.ExecuteNonQuery();
        }

        await using (var db = NewContext())
            TransferDbSchema.EnsureCreated(db);

        await using var check = NewContext();
        var session = await check.Sessions.SingleAsync();
        session.SessionId.Should().Be("old");
        session.CreatedAt.Should().Be(new DateTimeOffset(2026, 12, 1, 10, 0, 0, TimeSpan.Zero));
        session.LastActivityAt.Should().Be(session.CreatedAt);
        session.OutputRoot.Should().BeNull();
        (await check.ReceivedChunks.CountAsync()).Should().Be(1);
    }

    [Fact]
    public async Task EnsureCreated_OnNewDatabase_CreatesUsableSchema()
    {
        await using (var db = NewContext())
            TransferDbSchema.EnsureCreated(db);

        await using var check = NewContext();
        var repo = new TransferRepository(check);
        await repo.SaveSessionAsync("s", "Eve", TransferDirection.Receive, "{}", TransferStatus.InProgress, outputRoot: "C:/out");

        (await repo.GetSessionAsync("s"))!.OutputRoot.Should().Be("C:/out");
    }

    [Fact]
    public async Task EnsureCreated_RunTwiceOnOldSchema_IsNoOpTheSecondTime()
    {
        using (var cmd = _connection.CreateCommand())
        {
            cmd.CommandText = OldSchemaSql;
            cmd.ExecuteNonQuery();
        }

        await using (var db = NewContext())
            TransferDbSchema.EnsureCreated(db);
        var act = async () =>
        {
            await using var db = NewContext();
            TransferDbSchema.EnsureCreated(db);
        };

        await act.Should().NotThrowAsync();
        await using var check = NewContext();
        (await check.Sessions.CountAsync()).Should().Be(1);
    }
}
