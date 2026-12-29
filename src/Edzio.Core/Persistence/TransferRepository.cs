using Microsoft.EntityFrameworkCore;

namespace Edzio.Core.Persistence;

public class TransferRepository
{
    private readonly TransferDbContext _db;
    private readonly TimeProvider _time;

    /// <summary>Creates a repository on the given context.</summary>
    /// <param name="db">The context for the transfer database.</param>
    /// <param name="timeProvider">The clock for <see cref="TransferSessionEntity.LastActivityAt"/>. The default is <see cref="TimeProvider.System"/>.</param>
    public TransferRepository(TransferDbContext db, TimeProvider? timeProvider = null)
    {
        _db = db;
        _time = timeProvider ?? TimeProvider.System;
    }

    /// <summary>Adds a session or updates the session with the same ID.</summary>
    /// <param name="outputRoot">
    /// The folder that a receive writes to. When the value is <c>null</c>, an update keeps the stored folder.
    /// </param>
    public async Task SaveSessionAsync(string sessionId, string peerName, TransferDirection direction,
        string manifestJson, TransferStatus status, string? outputRoot = null)
    {
        var now = _time.GetUtcNow();
        var existing = await _db.Sessions.FindAsync(sessionId);
        if (existing != null)
        {
            existing.PeerName = peerName;
            existing.Direction = direction;
            existing.ManifestJson = manifestJson;
            existing.Status = status;
            existing.LastActivityAt = now;
            if (outputRoot != null)
                existing.OutputRoot = outputRoot;
        }
        else
        {
            _db.Sessions.Add(new TransferSessionEntity
            {
                SessionId = sessionId,
                PeerName = peerName,
                Direction = direction,
                ManifestJson = manifestJson,
                Status = status,
                CreatedAt = now,
                LastActivityAt = now,
                OutputRoot = outputRoot
            });
        }
        await _db.SaveChangesAsync();
    }

    public async Task<TransferSessionEntity?> GetSessionAsync(string sessionId)
    {
        return await _db.Sessions.FindAsync(sessionId);
    }

    public async Task MarkChunkReceivedAsync(string sessionId, int fileIndex, int chunkIndex)
    {
        var exists = await _db.ReceivedChunks
            .AnyAsync(c => c.SessionId == sessionId && c.FileIndex == fileIndex && c.ChunkIndex == chunkIndex);
        if (!exists)
        {
            _db.ReceivedChunks.Add(new ReceivedChunkEntity
            {
                SessionId = sessionId,
                FileIndex = fileIndex,
                ChunkIndex = chunkIndex
            });
            await TouchAsync(sessionId);
            await _db.SaveChangesAsync();
        }
    }

    /// <summary>
    /// Marks a batch of chunks as received in a single INSERT + commit. The caller
    /// is responsible for not passing chunks that are already marked (a duplicate
    /// violates the unique index). Batching exists because a per-chunk
    /// SELECT + INSERT + commit (with SQLite journal fsync) stalls the serial
    /// receive loop enough to throttle transfer throughput.
    /// </summary>
    public async Task MarkChunksReceivedAsync(
        string sessionId, IReadOnlyCollection<(int FileIndex, int ChunkIndex)> chunks)
    {
        if (chunks.Count == 0)
            return;

        foreach (var (fileIndex, chunkIndex) in chunks)
        {
            _db.ReceivedChunks.Add(new ReceivedChunkEntity
            {
                SessionId = sessionId,
                FileIndex = fileIndex,
                ChunkIndex = chunkIndex
            });
        }
        await TouchAsync(sessionId);
        await _db.SaveChangesAsync();
    }

    public async Task<IReadOnlyList<(int FileIndex, int ChunkIndex)>> GetReceivedChunksAsync(string sessionId)
    {
        return await _db.ReceivedChunks
            .Where(c => c.SessionId == sessionId)
            .Select(c => new { c.FileIndex, c.ChunkIndex })
            .ToListAsync()
            .ContinueWith(t => (IReadOnlyList<(int, int)>)t.Result
                .Select(c => (c.FileIndex, c.ChunkIndex))
                .ToList());
    }

    /// <summary>
    /// Deletes each session with no activity for longer than <paramref name="maxAge"/>, and its received-chunk rows.
    /// </summary>
    /// <param name="maxAge">The longest time since <see cref="TransferSessionEntity.LastActivityAt"/> that a session can stay.</param>
    /// <returns>The deleted sessions. The caller uses them to find files that the sessions left on disk.</returns>
    /// <remarks>
    /// The query and the delete run in one SQLite transaction. SQLite gives the transaction the write lock at the start,
    /// so no other connection can make a session active between the query and the delete.
    /// </remarks>
    public async Task<IReadOnlyList<TransferSessionEntity>> DeleteExpiredSessionsAsync(TimeSpan maxAge)
    {
        var cutoff = _time.GetUtcNow() - maxAge;

        await using var transaction = await _db.Database.BeginTransactionAsync();
        var expired = await _db.Sessions
            .AsNoTracking()
            .Where(s => s.LastActivityAt < cutoff)
            .ToListAsync();
        if (expired.Count == 0)
            return expired;

        var ids = expired.Select(s => s.SessionId).ToList();
        // Delete the chunk rows explicitly. SQLite applies ON DELETE CASCADE only when the connection has foreign keys on.
        await _db.ReceivedChunks.Where(c => ids.Contains(c.SessionId)).ExecuteDeleteAsync();
        await _db.Sessions.Where(s => ids.Contains(s.SessionId)).ExecuteDeleteAsync();
        await transaction.CommitAsync();

        // ExecuteDelete does not update the change tracker. Stop tracking the deleted rows, so that a later
        // FindAsync on this context does not return a session that the database no longer has.
        foreach (var entry in _db.ChangeTracker.Entries<TransferSessionEntity>()
                     .Where(e => ids.Contains(e.Entity.SessionId)).ToList())
            entry.State = EntityState.Detached;

        return expired;
    }

    /// <summary>Returns each receive session that did not complete. Such a session can have <c>.part</c> files on disk.</summary>
    public async Task<IReadOnlyList<TransferSessionEntity>> GetIncompleteReceiveSessionsAsync()
    {
        return await _db.Sessions
            .AsNoTracking()
            .Where(s => s.Direction == TransferDirection.Receive && s.Status != TransferStatus.Completed)
            .ToListAsync();
    }

    public async Task UpdateStatusAsync(string sessionId, TransferStatus status)
    {
        var entity = await _db.Sessions.FindAsync(sessionId);
        if (entity != null)
        {
            entity.Status = status;
            entity.LastActivityAt = _time.GetUtcNow();
            await _db.SaveChangesAsync();
        }
    }

    // Sets LastActivityAt on the session. The caller saves the change.
    private async Task TouchAsync(string sessionId)
    {
        var entity = await _db.Sessions.FindAsync(sessionId);
        if (entity != null)
            entity.LastActivityAt = _time.GetUtcNow();
    }
}
