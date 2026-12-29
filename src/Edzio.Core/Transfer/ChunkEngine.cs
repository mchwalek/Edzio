using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using Edzio.Core.Models;

namespace Edzio.Core.Transfer;

public static class ChunkEngine
{
    /// <summary>
    /// Maximum number of file-data bytes per chunk (~256 KB).
    /// </summary>
    /// <remarks>
    /// Kept <see cref="TransferSession.ChunkHeaderSize"/> bytes below 262144 — SIPSorcery's
    /// fixed, non-configurable SCTP data channel maximum message size
    /// (<c>RTCSctpTransport.SCTP_DEFAULT_MAX_MESSAGE_SIZE</c>) — so that a full-size Chunk
    /// message (header + data) never exceeds the transport's hard limit. Raising this constant
    /// without also accounting for the header will cause sends to fail with
    /// "exceeded the maximum allowed message size".
    /// </remarks>
    public const int ChunkSize = 262144 - TransferSession.ChunkHeaderSize; // 262135 bytes

    public static async Task<FileEntry> BuildFileEntryAsync(string fullPath, string relativePath)
    {
        relativePath = relativePath.Replace('\\', '/');
        var fileInfo = new FileInfo(fullPath);
        var sizeBytes = fileInfo.Length;
        var chunks = new List<ChunkInfo>();

        await using var fs = File.OpenRead(fullPath);
        var buffer = new byte[ChunkSize];
        int chunkIndex = 0;

        while (true)
        {
            int bytesRead = await fs.ReadAsync(buffer, 0, ChunkSize);
            if (bytesRead == 0) break;

            var chunkBytes = buffer[..bytesRead];
            var hash = SHA256.HashData(chunkBytes);
            var sha256 = Convert.ToHexString(hash).ToLowerInvariant();

            chunks.Add(new ChunkInfo(chunkIndex, bytesRead, sha256));
            chunkIndex++;
        }

        return new FileEntry(relativePath, sizeBytes, chunks);
    }

    /// <summary>
    /// Reads the chunks of each file in <paramref name="source"/> from its local path, in manifest order.
    /// </summary>
    /// <param name="source">The manifest and the local path of each file.</param>
    /// <param name="skipChunks">Chunks that the receiver already has. They are read but not returned.</param>
    /// <param name="ct">Cancels the read.</param>
    /// <returns>The file index, the chunk index and the bytes of each chunk to send.</returns>
    public static async IAsyncEnumerable<(int FileIndex, int ChunkIndex, byte[] Data)> ReadChunksAsync(
        TransferSource source, HashSet<(int FileIndex, int ChunkIndex)> skipChunks,
        [EnumeratorCancellation] CancellationToken ct = default)
    {
        var manifest = source.Manifest;
        for (int fi = 0; fi < manifest.Files.Count; fi++)
        {
            var file = manifest.Files[fi];

            await using var fs = File.OpenRead(source.LocalFiles[fi]);
            var buffer = new byte[ChunkSize];

            for (int ci = 0; ci < file.Chunks.Count; ci++)
            {
                ct.ThrowIfCancellationRequested();
                int bytesRead = await fs.ReadAsync(buffer, 0, ChunkSize, ct);

                if (skipChunks.Contains((fi, ci)))
                    continue;

                var data = buffer[..bytesRead];
                yield return (fi, ci, data);
            }
        }
    }

    /// <summary>
    /// Opens (or creates) the in-progress <c>.part</c> file for
    /// <paramref name="fileIndex"/>. Chunks are written directly into this single
    /// stream at their final offsets, so no per-chunk temp files
    /// and no final assembly copy pass are needed. The file persists across
    /// sessions, which is what makes resume work: already-received chunks are
    /// already at their final offsets.
    /// </summary>
    /// <remarks>
    /// Performance: the previous implementation wrote one temp file per chunk
    /// (create/write/close + <c>Directory.CreateDirectory</c> per chunk) and then
    /// re-read and re-wrote the entire payload during assembly. On the serial
    /// receive loop this per-chunk file churn backpressured the whole SCTP pipe
    /// (see docs/debug/slow-webrtc-transfer-throughput).
    /// </remarks>
    /// <param name="target">The manifest and the local path of each file to write.</param>
    /// <param name="fileIndex">The index of the file in the manifest.</param>
    /// <returns>The open <c>.part</c> stream.</returns>
    public static FileStream OpenPartStream(TransferSource target, int fileIndex)
    {
        var manifest = target.Manifest;
        var finalPath = target.LocalFiles[fileIndex];
        var finalDir = Path.GetDirectoryName(finalPath);
        if (finalDir != null)
            Directory.CreateDirectory(finalDir);

        var stream = new FileStream(finalPath + ".part", FileMode.OpenOrCreate, FileAccess.Write,
            FileShare.None, bufferSize: 0, useAsync: true);

        // Truncate/extend to this manifest's expected size for this file. Guards
        // against a stale .part left over from an earlier, larger/different
        // transfer that reused the same relative path — without this, trailing
        // bytes beyond what this session ever writes would survive FileMode.OpenOrCreate
        // and get silently promoted into the final file by FinalizeFile. Safe for
        // resumed sessions too: every already-written chunk lies within
        // [0, expectedSize) since its offset is derived from this same manifest.
        long expectedSize = manifest.Files[fileIndex].Chunks.Sum(c => (long)c.SizeBytes);
        stream.SetLength(expectedSize);

        return stream;
    }

    /// <summary>
    /// Verifies the chunk's SHA-256 against the manifest and writes it at its
    /// final offset in the file's <c>.part</c> stream. Throws
    /// <see cref="InvalidDataException"/> on hash mismatch (verification now
    /// happens on receipt instead of during a separate assembly pass).
    /// </summary>
    public static async Task WriteChunkAsync(FileStream partStream, TransferManifest manifest,
        int fileIndex, int chunkIndex, ReadOnlyMemory<byte> data, CancellationToken ct = default)
    {
        var chunks = manifest.Files[fileIndex].Chunks;
        var expected = chunks[chunkIndex].Sha256;
        var actual = Convert.ToHexString(SHA256.HashData(data.Span)).ToLowerInvariant();
        if (actual != expected)
            throw new InvalidDataException($"Chunk hash mismatch for file {fileIndex}, chunk {chunkIndex}");

        // Offset is derived from the manifest's per-chunk sizes rather than
        // assuming every chunk is ChunkSize bytes — correct for any manifest.
        long offset = 0;
        for (int i = 0; i < chunkIndex; i++)
            offset += chunks[i].SizeBytes;

        partStream.Seek(offset, SeekOrigin.Begin);
        await partStream.WriteAsync(data, ct);
    }

    /// <summary>
    /// Returns the chunks from <paramref name="chunks"/> whose bytes in the <c>.part</c> file
    /// have the SHA-256 from the manifest. A chunk is not returned when its <c>.part</c> file
    /// is missing, is too short or has different bytes at the chunk offset.
    /// </summary>
    /// <remarks>
    /// The receiver calls this before it sends Resume. The database tells which chunks were
    /// written, but the file can change after that. For example, a user can delete it.
    /// </remarks>
    /// <param name="target">The manifest and the local path of each file to write.</param>
    /// <param name="chunks">The chunks that the database marks as received.</param>
    /// <returns>The chunks that are correct on the disk.</returns>
    public static HashSet<(int FileIndex, int ChunkIndex)> VerifyChunksOnDisk(
        TransferSource target, IEnumerable<(int FileIndex, int ChunkIndex)> chunks)
    {
        var verified = new HashSet<(int FileIndex, int ChunkIndex)>();
        var buffer = new byte[ChunkSize];

        foreach (var fileGroup in chunks.GroupBy(c => c.FileIndex))
        {
            int fileIndex = fileGroup.Key;
            if (fileIndex < 0 || fileIndex >= target.Manifest.Files.Count)
                continue;

            var partPath = target.LocalFiles[fileIndex] + ".part";
            if (!File.Exists(partPath))
                continue;

            var fileChunks = target.Manifest.Files[fileIndex].Chunks;
            var offsets = new long[fileChunks.Count];
            for (int i = 1; i < fileChunks.Count; i++)
                offsets[i] = offsets[i - 1] + fileChunks[i - 1].SizeBytes;

            using var stream = new FileStream(partPath, FileMode.Open, FileAccess.Read, FileShare.Read);
            foreach (var (_, chunkIndex) in fileGroup)
            {
                if (chunkIndex < 0 || chunkIndex >= fileChunks.Count)
                    continue;

                long offset = offsets[chunkIndex];
                int size = fileChunks[chunkIndex].SizeBytes;
                if (size < 0 || size > ChunkSize || stream.Length < offset + size)
                    continue;

                stream.Position = offset;
                stream.ReadExactly(buffer, 0, size);
                var actual = Convert.ToHexString(SHA256.HashData(buffer.AsSpan(0, size))).ToLowerInvariant();
                if (actual == fileChunks[chunkIndex].Sha256)
                    verified.Add((fileIndex, chunkIndex));
            }
        }

        return verified;
    }

    /// <summary>
    /// Promotes a completed <c>.part</c> file to its final name. The caller must
    /// have disposed the part stream first.
    /// </summary>
    /// <param name="target">The manifest and the local path of each file to write.</param>
    /// <param name="fileIndex">The index of the file in the manifest.</param>
    public static void FinalizeFile(TransferSource target, int fileIndex)
    {
        var finalPath = target.LocalFiles[fileIndex];
        File.Move(finalPath + ".part", finalPath, overwrite: true);
    }
}
