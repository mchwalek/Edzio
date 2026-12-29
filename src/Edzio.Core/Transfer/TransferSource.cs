using Edzio.Core.Models;

namespace Edzio.Core.Transfer;

/// <summary>
/// A manifest and the local path of each file and each folder in it. The sender reads the files
/// from these paths. The receiver writes the files and makes the folders at these paths.
/// </summary>
/// <remarks>
/// The constructor checks the invariants, so each instance is safe to use:
/// <list type="bullet">
/// <item>Each manifest path is a safe relative path (see below).</item>
/// <item><see cref="LocalFiles"/> has one path for each manifest file, in the same order.</item>
/// <item><see cref="LocalDirectories"/> has one path for each manifest folder, in the same order.</item>
/// </list>
/// </remarks>
public sealed class TransferSource
{
    private static readonly char[] InvalidNameChars = Path.GetInvalidFileNameChars();

    // The framework has no API that tells if a name is a Windows device name.
    private static readonly HashSet<string> WindowsDeviceNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL",
        "COM0", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT0", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    };

    /// <summary>Makes a source from a manifest and the local path of each item in it.</summary>
    /// <param name="manifest">The manifest.</param>
    /// <param name="localFiles">The full local path of each file. Item <c>i</c> is <c>manifest.Files[i]</c>.</param>
    /// <param name="localDirectories">
    /// The full local path of each folder. Item <c>i</c> is <c>manifest.Directories[i]</c>.
    /// </param>
    /// <exception cref="TransferException">The manifest has no file list or no folder list, or a path in it is not safe.</exception>
    /// <exception cref="ArgumentException">A local path list does not have one item for each manifest item.</exception>
    public TransferSource(TransferManifest manifest, IReadOnlyList<string> localFiles, IReadOnlyList<string> localDirectories)
    {
        ThrowIfUnsafe(manifest);
        if (localFiles.Count != manifest.Files.Count)
            throw new ArgumentException("There must be one local path for each manifest file.", nameof(localFiles));
        if (localDirectories.Count != manifest.Directories.Count)
            throw new ArgumentException("There must be one local path for each manifest folder.", nameof(localDirectories));

        Manifest = manifest;
        LocalFiles = localFiles;
        LocalDirectories = localDirectories;
    }

    /// <summary>The manifest that goes on the wire.</summary>
    public TransferManifest Manifest { get; }

    /// <summary>The full local path of each file. These paths do not go on the wire.</summary>
    public IReadOnlyList<string> LocalFiles { get; }

    /// <summary>The full local path of each folder. These paths do not go on the wire.</summary>
    public IReadOnlyList<string> LocalDirectories { get; }

    /// <summary>
    /// Makes a source that puts each manifest path under <paramref name="folder"/>. The receiver uses
    /// this for a manifest from a peer. Tests use it to send the files of one folder.
    /// </summary>
    /// <param name="folder">The folder that contains all items, for example the download folder.</param>
    /// <param name="manifest">The manifest.</param>
    /// <returns>The source.</returns>
    /// <exception cref="TransferException">
    /// The manifest has no file list or no folder list, or a path in it is not safe or is not in <paramref name="folder"/>.
    /// </exception>
    public static TransferSource InFolder(string folder, TransferManifest manifest)
    {
        ThrowIfUnsafe(manifest);
        var root = Path.GetFullPath(folder);
        return new TransferSource(
            manifest,
            manifest.Files.Select(f => ResolveUnder(root, f.RelativePath)).ToList(),
            manifest.Directories.Select(d => ResolveUnder(root, d)).ToList());
    }

    // A safe path is not empty and is not rooted (Path.IsPathRooted). No segment is empty, "."
    // or "..". No segment has a character from Path.GetInvalidFileNameChars. The framework has
    // no API for the Windows-only rules in IsValidWindowsName.
    private static bool IsSafeRelativePath(string? relativePath)
    {
        if (string.IsNullOrWhiteSpace(relativePath) || Path.IsPathRooted(relativePath))
            return false;

        foreach (var segment in relativePath.Split('/'))
        {
            if (segment is "" or "." or "..")
                return false;
            if (segment.IndexOfAny(InvalidNameChars) >= 0)
                return false;
            if (OperatingSystem.IsWindows() && !IsValidWindowsName(segment))
                return false;
        }

        return true;
    }

    // Windows removes a dot or a space at the end of a name, so "a." and "a" are the same file.
    // A device name such as CON or nul.txt opens a device, not a file.
    private static bool IsValidWindowsName(string segment)

    {
        if (segment[^1] is '.' or ' ')
            return false;

        var dot = segment.IndexOf('.');
        var baseName = (dot < 0 ? segment : segment[..dot]).TrimEnd(' ');
        return !WindowsDeviceNames.Contains(baseName);
    }

    private static void ThrowIfUnsafe(TransferManifest manifest)
    {
        // A manifest from the wire can have a null list, although the type does not allow it.
        if (manifest.Files is null || manifest.Directories is null)
            throw new TransferException("The manifest has no file list or no folder list.");

        foreach (var file in manifest.Files)
        {
            if (!IsSafeRelativePath(file.RelativePath))
                throw new TransferException($"Manifest has an unsafe file path \"{file.RelativePath}\".");
        }

        foreach (var directory in manifest.Directories)
        {
            if (!IsSafeRelativePath(directory))
                throw new TransferException($"Manifest has an unsafe folder path \"{directory}\".");
        }
    }

    private static string ResolveUnder(string root, string relativePath)
    {
        var full = Path.GetFullPath(relativePath.Replace('/', Path.DirectorySeparatorChar), root);

        // A second check after IsSafeRelativePath: the full path must be below the root.
        var fromRoot = Path.GetRelativePath(root, full);
        if (fromRoot == "." || fromRoot == ".." || Path.IsPathRooted(fromRoot)
            || fromRoot.StartsWith(".." + Path.DirectorySeparatorChar, StringComparison.Ordinal))
            throw new TransferException($"Path \"{relativePath}\" is outside the download folder.");

        return full;
    }
}
