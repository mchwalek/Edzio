using Edzio.Core.Models;

namespace Edzio.Core.Transfer;

/// <summary>Builds the manifest for a send from the files and folders that the user selected.</summary>
public static class TransferManifestBuilder
{
    /// <summary>
    /// Builds the manifest for <paramref name="paths"/>. Use <see cref="BuildSourceAsync"/> to also
    /// get the local path of each file.
    /// </summary>
    /// <param name="sessionId">The session ID for the manifest.</param>
    /// <param name="paths">Full paths of the selected files and folders.</param>
    /// <returns>The manifest.</returns>
    /// <exception cref="TransferException">Two selected items have the same name.</exception>
    public static async Task<TransferManifest> BuildAsync(string sessionId, IEnumerable<string> paths)
        => (await BuildSourceAsync(sessionId, paths)).Manifest;

    /// <summary>
    /// Builds the manifest for <paramref name="paths"/> and the local path of each file in it.
    /// A file goes to the receiver as its file name. A folder goes as its name and the tree below
    /// it. The items can come from different parent folders. Paths that do not exist are ignored.
    /// </summary>
    /// <param name="sessionId">The session ID for the manifest.</param>
    /// <param name="paths">Full paths of the selected files and folders.</param>
    /// <returns>The manifest and the local path of each file in it.</returns>
    /// <exception cref="TransferException">
    /// Two selected items have the same name (case-insensitive), so they would go to the same
    /// path at the receiver.
    /// </exception>
    public static async Task<TransferSource> BuildSourceAsync(string sessionId, IEnumerable<string> paths)
    {
        var fileEntries = new List<FileEntry>();
        var sourceFiles = new List<string>();
        var directories = new List<string>();
        var usedNames = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        foreach (var rawPath in paths)
        {
            var path = Path.TrimEndingDirectorySeparator(rawPath);
            bool isFile = File.Exists(path);
            if (!isFile && !Directory.Exists(path))
                continue;

            var name = Path.GetFileName(path);
            if (string.IsNullOrEmpty(name))
                throw new TransferException($"Cannot send \"{rawPath}\": it has no name. Select a folder in it.");
            if (usedNames.TryGetValue(name, out var earlier))
                throw new TransferException(
                    $"Two selected items have the same name \"{earlier}\". Remove one of them and try again.");
            usedNames[name] = name;

            if (isFile)
            {
                fileEntries.Add(await ChunkEngine.BuildFileEntryAsync(path, name));
                sourceFiles.Add(Path.GetFullPath(path));
                continue;
            }

            var basePath = Path.GetDirectoryName(Path.GetFullPath(path))!;
            directories.Add(name);
            var subfolders = Directory.GetDirectories(path, "*", SearchOption.AllDirectories)
                .Select(d => Path.GetRelativePath(basePath, d).Replace('\\', '/'))
                .OrderBy(d => d, StringComparer.Ordinal);
            directories.AddRange(subfolders);

            var files = Directory.GetFiles(path, "*", SearchOption.AllDirectories);
            Array.Sort(files);
            foreach (var file in files)
            {
                var relativePath = Path.GetRelativePath(basePath, file).Replace('\\', '/');
                fileEntries.Add(await ChunkEngine.BuildFileEntryAsync(file, relativePath));
                sourceFiles.Add(Path.GetFullPath(file));
            }
        }

        var manifest = new TransferManifest(
            sessionId,
            fileEntries.Sum(f => f.SizeBytes),
            fileEntries,
            directories.Count > 0 ? directories : null);
        return new TransferSource(manifest, sourceFiles);
    }
}
