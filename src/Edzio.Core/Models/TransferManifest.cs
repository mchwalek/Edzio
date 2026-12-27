namespace Edzio.Core.Models;

/// <summary>Describes all files in a transfer session, sent from sender to receiver at start.</summary>
/// <param name="SessionId">Stable UUID identifying this transfer (used for resume).</param>
/// <param name="TotalBytes">Sum of all file sizes.</param>
/// <param name="Files">Ordered list of files to transfer.</param>
/// <param name="Directories">
/// Forward-slash relative paths of all folders in the sent folder trees, the top folders included.
/// The receiver creates each folder, also when it is empty. Null when the send has no folders.
/// Optional on the wire: an older receiver ignores this member, and an older sender does not send it.
/// </param>
public record TransferManifest(
    string SessionId,
    long TotalBytes,
    IReadOnlyList<FileEntry> Files,
    IReadOnlyList<string>? Directories = null);
