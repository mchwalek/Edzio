using System.Text.Json;
using Edzio.Core.Logging;
using Edzio.Core.Models;

namespace Edzio.Core.Persistence;

/// <summary>The counts from one run of <see cref="ExpiredSessionCleanup"/>.</summary>
/// <param name="SessionsDeleted">The number of session rows that the run deleted.</param>
/// <param name="PartFilesDeleted">The number of <c>.part</c> files that the run deleted.</param>
public sealed record ExpiredSessionCleanupResult(int SessionsDeleted, int PartFilesDeleted);

/// <summary>
/// Deletes transfer sessions with no activity in the retention period.
/// Also deletes the <c>.part</c> files that an incomplete receive of such a session left in its output folder.
/// </summary>
/// <remarks>
/// The class does not delete folders, final files, or a <c>.part</c> file that a remaining incomplete receive also uses.
/// A retry of the same files gets a new session ID but writes to the same <c>.part</c> path.
/// </remarks>
public sealed class ExpiredSessionCleanup
{
    /// <summary>The retention period from the design spec: 7 days of inactivity.</summary>
    public static readonly TimeSpan DefaultMaxInactivity = TimeSpan.FromDays(7);

    // Windows file names are not case-sensitive.
    private static readonly StringComparison PathComparison =
        OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

    private static readonly StringComparer PathComparer = StringComparer.FromComparison(PathComparison);

    private readonly TransferRepository _repository;
    private readonly IEdzioLogger? _logger;

    /// <summary>Creates a cleanup on the given repository.</summary>
    /// <param name="repository">The repository of the transfer database.</param>
    /// <param name="logger">Gets a warning for each file or manifest that the cleanup cannot process. Can be null.</param>
    public ExpiredSessionCleanup(TransferRepository repository, IEdzioLogger? logger = null)
    {
        _repository = repository;
        _logger = logger;
    }

    /// <summary>
    /// Deletes each session with no activity for longer than <paramref name="maxInactivity"/>, then its <c>.part</c> files.
    /// </summary>
    /// <param name="maxInactivity">The retention period. Use <see cref="DefaultMaxInactivity"/> in the app.</param>
    /// <param name="ct">Stops the file deletion between two files. The database delete is not cancellable.</param>
    /// <returns>The number of deleted sessions and deleted files.</returns>
    /// <remarks>A file that the cleanup cannot delete gives a warning. The cleanup then continues with the next file.</remarks>
    public async Task<ExpiredSessionCleanupResult> RunAsync(TimeSpan maxInactivity, CancellationToken ct = default)
    {
        var deleted = await _repository.DeleteExpiredSessionsAsync(maxInactivity);
        if (deleted.Count == 0)
            return new ExpiredSessionCleanupResult(0, 0);

        var expiredReceives = deleted
            .Where(s => s.Direction == TransferDirection.Receive && s.Status != TransferStatus.Completed)
            .ToList();
        if (expiredReceives.Count == 0)
            return new ExpiredSessionCleanupResult(deleted.Count, 0);

        var pathsInUse = new HashSet<string>(PathComparer);
        foreach (var live in await _repository.GetIncompleteReceiveSessionsAsync())
            pathsInUse.UnionWith(GetPartFilePaths(live, warn: false));

        var filesDeleted = 0;
        foreach (var session in expiredReceives)
        {
            foreach (var path in GetPartFilePaths(session, warn: true))
            {
                ct.ThrowIfCancellationRequested();
                if (pathsInUse.Contains(path) || !File.Exists(path))
                    continue;
                try
                {
                    File.Delete(path);
                    filesDeleted++;
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
                {
                    _logger?.Warn($"Cannot delete {path} of expired session {session.SessionId}: {ex.Message}");
                }
            }
        }

        return new ExpiredSessionCleanupResult(deleted.Count, filesDeleted);
    }

    // Returns the full path of the .part file of each manifest entry that resolves to a location in the output folder.
    // A session with no output folder (saved before the column existed) gives no paths.
    private IEnumerable<string> GetPartFilePaths(TransferSessionEntity session, bool warn)
    {
        if (string.IsNullOrEmpty(session.OutputRoot))
            return Array.Empty<string>();

        TransferManifest? manifest;
        try
        {
            manifest = JsonSerializer.Deserialize<TransferManifest>(session.ManifestJson);
        }
        catch (JsonException ex)
        {
            if (warn)
                _logger?.Warn($"Cannot read the manifest of expired session {session.SessionId}: {ex.Message}");
            return Array.Empty<string>();
        }
        if (manifest?.Files == null)
            return Array.Empty<string>();

        var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(session.OutputRoot)) + Path.DirectorySeparatorChar;
        var paths = new List<string>();
        foreach (var file in manifest.Files)
        {
            var full = Path.GetFullPath(Path.Combine(root,
                file.RelativePath.Replace('/', Path.DirectorySeparatorChar) + ".part"));
            if (full.StartsWith(root, PathComparison))
            {
                paths.Add(full);
            }
            else if (warn)
            {
                _logger?.Warn($"Skipped a path outside the output folder in expired session {session.SessionId}.");
            }
        }
        return paths;
    }
}
