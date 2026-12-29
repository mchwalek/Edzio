namespace Edzio.Core.Transfer;

/// <summary>
/// Compares local paths and file names in the same way as the default file system of this OS.
/// Windows and macOS ignore case. Linux does not ignore case.
/// </summary>
/// <remarks>
/// The comparison is for the local OS only. A send from Linux to Windows can contain
/// <c>Photos</c> and <c>photos</c>, and on Windows the two names are the same folder.
/// Examine this again before the app runs on an OS other than Windows.
/// </remarks>
public static class PathComparison
{
    private static readonly bool IgnoreCase = OperatingSystem.IsWindows() || OperatingSystem.IsMacOS();

    /// <summary>The comparison for <see cref="string.Equals(string, string, StringComparison)"/> and similar calls.</summary>
    public static StringComparison Comparison { get; } =
        IgnoreCase ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

    /// <summary>The comparer for dictionaries and sets of paths or names.</summary>
    public static StringComparer Comparer { get; } =
        IgnoreCase ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
}
