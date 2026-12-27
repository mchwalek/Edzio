using Edzio.Core.Models;

namespace Edzio.Core.Transfer;

/// <summary>A manifest to send, and the local path of each file in it.</summary>
/// <param name="Manifest">The manifest that goes to the receiver.</param>
/// <param name="SourceFiles">
/// The full local path of each file. Item <c>i</c> is the source of <c>Manifest.Files[i]</c>.
/// These paths stay on the sender. They do not go on the wire.
/// </param>
public sealed record TransferSource(TransferManifest Manifest, IReadOnlyList<string> SourceFiles);
