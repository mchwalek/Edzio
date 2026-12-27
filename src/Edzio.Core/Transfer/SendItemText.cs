namespace Edzio.Core.Transfer;

/// <summary>Makes the text of one selected item in the Send list.</summary>
public static class SendItemText
{
    /// <summary>Returns true when <paramref name="path"/> is a folder that exists.</summary>
    /// <param name="path">The full path of the selected item.</param>
    /// <returns>True for a folder.</returns>
    public static bool IsFolder(string path) => Directory.Exists(path);

    /// <summary>
    /// Returns the text for <paramref name="path"/>. A file gives its path. A folder gives its
    /// name, the number of files in its tree and their total size, for example
    /// <c>📁 Photos (12 files, 34.0 MB)</c>. This reads the whole tree, so do not call it on the UI thread.
    /// </summary>
    /// <param name="path">The full path of the selected item.</param>
    /// <returns>The text for the Send list.</returns>
    public static string Describe(string path)
    {
        if (!IsFolder(path))
            return path;

        var name = Path.GetFileName(Path.TrimEndingDirectorySeparator(path));
        int count = 0;
        long bytes = 0;
        foreach (var file in new DirectoryInfo(path).EnumerateFiles("*", SearchOption.AllDirectories))
        {
            count++;
            bytes += file.Length;
        }

        if (count == 0)
            return $"📁 {name} (empty)";
        return $"📁 {name} ({count} {(count == 1 ? "file" : "files")}, {ByteFormatter.Format(bytes)})";
    }
}
