using Edzio.Core.Models;

namespace Edzio.Core.Transfer;

/// <summary>
/// Checks the paths in a manifest from a peer before the receiver writes to the disk.
/// A safe path stays in the download folder and is a valid Windows file name.
/// </summary>
public static class ManifestPathValidator
{
    private static readonly char[] ForbiddenChars = { '\\', ':', '<', '>', '"', '|', '?', '*' };

    private static readonly HashSet<string> ReservedNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL",
        "COM0", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT0", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    };

    /// <summary>
    /// Returns true when <paramref name="relativePath"/> is a safe forward-slash relative path.
    /// </summary>
    /// <remarks>
    /// The path must not be empty and must not start with a slash. Each segment must not be
    /// empty, must not end in a dot or a space (this also stops <c>.</c> and <c>..</c>), must not
    /// contain a backslash, a colon, <c>&lt;&gt;"|?*</c> or a control character, and must not be
    /// a reserved device name such as <c>CON</c> or <c>nul.txt</c>.
    /// </remarks>
    /// <param name="relativePath">The path from the manifest.</param>
    /// <returns>True when the path is safe.</returns>
    public static bool IsSafeRelativePath(string? relativePath)
    {
        if (string.IsNullOrEmpty(relativePath))
            return false;

        foreach (var segment in relativePath.Split('/'))
        {
            if (segment.Length == 0)
                return false;
            if (segment[^1] is '.' or ' ')
                return false;
            if (segment.IndexOfAny(ForbiddenChars) >= 0 || segment.Any(char.IsControl))
                return false;

            var dot = segment.IndexOf('.');
            var baseName = (dot < 0 ? segment : segment[..dot]).TrimEnd(' ');
            if (ReservedNames.Contains(baseName))
                return false;
        }

        return true;
    }

    /// <summary>
    /// Checks every file path and every folder path in <paramref name="manifest"/>.
    /// </summary>
    /// <param name="manifest">The manifest from the peer.</param>
    /// <exception cref="TransferException">A path is not safe. The message contains the path.</exception>
    public static void Validate(TransferManifest manifest)
    {
        foreach (var file in manifest.Files)
        {
            if (!IsSafeRelativePath(file.RelativePath))
                throw new TransferException($"Manifest has an unsafe file path \"{file.RelativePath}\".");
        }

        foreach (var directory in manifest.Directories ?? Array.Empty<string>())
        {
            if (!IsSafeRelativePath(directory))
                throw new TransferException($"Manifest has an unsafe folder path \"{directory}\".");
        }
    }

    /// <summary>
    /// Returns the full path of <paramref name="relativePath"/> under <paramref name="root"/>.
    /// </summary>
    /// <param name="root">The download folder.</param>
    /// <param name="relativePath">A forward-slash relative path from the manifest.</param>
    /// <returns>The full path.</returns>
    /// <exception cref="TransferException">The full path is not in <paramref name="root"/>.</exception>
    public static string ResolveUnderRoot(string root, string relativePath)
    {
        var fullRoot = Path.GetFullPath(root);
        var full = Path.GetFullPath(
            Path.Combine(fullRoot, relativePath.Replace('/', Path.DirectorySeparatorChar)));

        var prefix = Path.EndsInDirectorySeparator(fullRoot) ? fullRoot : fullRoot + Path.DirectorySeparatorChar;
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        if (!full.StartsWith(prefix, comparison))
            throw new TransferException($"Path \"{relativePath}\" is outside the download folder.");

        return full;
    }
}
