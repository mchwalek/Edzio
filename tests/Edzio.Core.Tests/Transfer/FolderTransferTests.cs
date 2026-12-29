using System.Security.Cryptography;
using System.Threading.Channels;
using Edzio.Core.Models;
using Edzio.Core.Persistence;
using Edzio.Core.Transfer;
using FluentAssertions;
using Xunit;

namespace Edzio.Core.Tests.Transfer;

/// <summary>
/// An in-memory <see cref="ITransferChannel"/> pair. It records each message that it sends.
/// When <see cref="FailAfterChunks"/> is set, <see cref="ReceiveAsync"/> throws when it
/// gets the Chunk message after that count. This simulates a connection that stops.
/// </summary>
file sealed class PipeChannel : ITransferChannel
{
    private readonly ChannelWriter<byte[]> _outbound;
    private readonly ChannelReader<byte[]> _inbound;
    private int _chunksReceived;

    public List<byte[]> SentMessages { get; } = new();

    public int? FailAfterChunks { get; set; }

    private PipeChannel(ChannelWriter<byte[]> outbound, ChannelReader<byte[]> inbound)
    {
        _outbound = outbound;
        _inbound = inbound;
    }

    public Task WaitForOpenAsync(CancellationToken ct = default) => Task.CompletedTask;

    public async Task SendAsync(byte[] data, CancellationToken ct = default)
    {
        lock (SentMessages) SentMessages.Add(data);
        await _outbound.WriteAsync(data, ct);
    }

    public async Task<byte[]> ReceiveAsync(CancellationToken ct = default)
    {
        var message = await _inbound.ReadAsync(ct);
        if (message.Length > 0 && message[0] == (byte)TransferMessageType.Chunk && FailAfterChunks is int limit)
        {
            if (_chunksReceived >= limit)
                throw new IOException("Simulated connection loss.");
            _chunksReceived++;
        }
        return message;
    }

    public ValueTask DisposeAsync()
    {
        _outbound.TryComplete();
        return ValueTask.CompletedTask;
    }

    public static (PipeChannel Sender, PipeChannel Receiver) CreatePair()
    {
        var senderToReceiver = Channel.CreateUnbounded<byte[]>();
        var receiverToSender = Channel.CreateUnbounded<byte[]>();
        return (new PipeChannel(senderToReceiver.Writer, receiverToSender.Reader),
                new PipeChannel(receiverToSender.Writer, senderToReceiver.Reader));
    }
}

public sealed class FolderTransferTests : IDisposable
{
    private readonly string _testDir = Path.Combine(Path.GetTempPath(), $"edzio_folder_test_{Guid.NewGuid():N}");

    public FolderTransferTests() => Directory.CreateDirectory(_testDir);

    public void Dispose() => Directory.Delete(_testDir, recursive: true);

    /// <summary>
    /// Makes a tree under <paramref name="parent"/>/<paramref name="name"/> with 3 files of
    /// <paramref name="fileSize"/> random bytes and 2 empty folders.
    /// </summary>
    private static string MakeTree(string parent, string name, int fileSize)
    {
        var root = Path.Combine(parent, name);
        Directory.CreateDirectory(Path.Combine(root, "sub", "deeper"));
        Directory.CreateDirectory(Path.Combine(root, "empty"));
        Directory.CreateDirectory(Path.Combine(root, "sub", "empty-too"));
        var random = new Random(name.GetHashCode());
        foreach (var relative in new[] { "top.bin", Path.Combine("sub", "mid.bin"), Path.Combine("sub", "deeper", "low.bin") })
        {
            var bytes = new byte[fileSize];
            random.NextBytes(bytes);
            File.WriteAllBytes(Path.Combine(root, relative), bytes);
        }
        return root;
    }

    private static Dictionary<string, string> HashTree(string root)
        => Directory.GetFiles(root, "*", SearchOption.AllDirectories)
            .ToDictionary(
                f => Path.GetRelativePath(root, f).Replace('\\', '/'),
                f => Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(f))));

    private static int CountChunks(IEnumerable<byte[]> sentMessages)
        => sentMessages.Count(m => m[0] == (byte)TransferMessageType.Chunk);

    [Fact(Timeout = 30000)]
    public async Task NestedFolderAndFileFromAnotherParent_ArriveWithTheSameTree()
    {
        var folderParent = Path.Combine(_testDir, "src", "deep");
        var fileParent = Path.Combine(_testDir, "other");
        Directory.CreateDirectory(fileParent);
        var folder = MakeTree(folderParent, "Photos", 1000);
        var file = Path.Combine(fileParent, "note.txt");
        await File.WriteAllTextAsync(file, "hello");
        var outputRoot = Path.Combine(_testDir, "out");
        Directory.CreateDirectory(outputRoot);

        var source = await TransferManifestBuilder.BuildSourceAsync(Guid.NewGuid().ToString("N"), new[] { folder, file });
        var (senderChannel, receiverChannel) = PipeChannel.CreatePair();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(25));

        var sendTask = TransferSession.SendAsync(source, senderChannel, RepositoryFactory.Create(), ct: cts.Token);
        var receiveTask = TransferSession.ReceiveAsync(outputRoot, "PeerA", receiverChannel, RepositoryFactory.Create(), ct: cts.Token);
        await Task.WhenAll(sendTask, receiveTask);

        HashTree(Path.Combine(outputRoot, "Photos")).Should().BeEquivalentTo(HashTree(folder));
        File.ReadAllText(Path.Combine(outputRoot, "note.txt")).Should().Be("hello");
        Directory.Exists(Path.Combine(outputRoot, "Photos", "empty")).Should().BeTrue();
        Directory.Exists(Path.Combine(outputRoot, "Photos", "sub", "empty-too")).Should().BeTrue();
    }

    [Fact(Timeout = 30000)]
    public async Task TwoFoldersWithTheSameInnerTree_ArriveAsTwoTrees()
    {
        var src = Path.Combine(_testDir, "src");
        foreach (var top in new[] { "one", "two" })
        {
            Directory.CreateDirectory(Path.Combine(src, top, "a", "b"));
            await File.WriteAllTextAsync(Path.Combine(src, top, "a", "b", "x.txt"), top);
        }
        var outputRoot = Path.Combine(_testDir, "out");
        Directory.CreateDirectory(outputRoot);

        var source = await TransferManifestBuilder.BuildSourceAsync(Guid.NewGuid().ToString("N"),
            new[] { Path.Combine(src, "one"), Path.Combine(src, "two") });
        var (senderChannel, receiverChannel) = PipeChannel.CreatePair();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(25));

        await Task.WhenAll(
            TransferSession.SendAsync(source, senderChannel, RepositoryFactory.Create(), ct: cts.Token),
            TransferSession.ReceiveAsync(outputRoot, "PeerA", receiverChannel, RepositoryFactory.Create(), ct: cts.Token));

        File.ReadAllText(Path.Combine(outputRoot, "one", "a", "b", "x.txt")).Should().Be("one");
        File.ReadAllText(Path.Combine(outputRoot, "two", "a", "b", "x.txt")).Should().Be("two");
    }

    [Fact(Timeout = 30000)]
    public async Task OnlyAnEmptyFolder_ArrivesAsAnEmptyFolder()
    {
        var folder = Path.Combine(_testDir, "src", "Nothing");
        Directory.CreateDirectory(folder);
        var outputRoot = Path.Combine(_testDir, "out");
        Directory.CreateDirectory(outputRoot);

        var source = await TransferManifestBuilder.BuildSourceAsync(Guid.NewGuid().ToString("N"), new[] { folder });
        var (senderChannel, receiverChannel) = PipeChannel.CreatePair();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(25));

        await Task.WhenAll(
            TransferSession.SendAsync(source, senderChannel, RepositoryFactory.Create(), ct: cts.Token),
            TransferSession.ReceiveAsync(outputRoot, "PeerA", receiverChannel, RepositoryFactory.Create(), ct: cts.Token));

        Directory.Exists(Path.Combine(outputRoot, "Nothing")).Should().BeTrue();
    }

    [Fact(Timeout = 60000)]
    public async Task InterruptedNestedFolderTransfer_ResumesAndSkipsReceivedChunks()
    {
        // 600,000 bytes give 3 chunks per file, so the tree has 9 chunks.
        var folder = MakeTree(Path.Combine(_testDir, "src"), "Photos", 600_000);
        var outputRoot = Path.Combine(_testDir, "out");
        Directory.CreateDirectory(outputRoot);
        var source = await TransferManifestBuilder.BuildSourceAsync(Guid.NewGuid().ToString("N"), new[] { folder });
        int totalChunks = source.Manifest.Files.Sum(f => f.Chunks.Count);
        totalChunks.Should().Be(9);
        const int receivedBeforeLoss = 4;
        var receiverRepo = RepositoryFactory.Create();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(50));

        var (firstSender, firstReceiver) = PipeChannel.CreatePair();
        firstReceiver.FailAfterChunks = receivedBeforeLoss;
        var firstSend = TransferSession.SendAsync(source, firstSender, RepositoryFactory.Create(), ct: cts.Token);
        var firstReceive = () => TransferSession.ReceiveAsync(outputRoot, "PeerA", firstReceiver, receiverRepo, ct: cts.Token);
        await firstReceive.Should().ThrowAsync<IOException>();
        await firstSend;
        (await receiverRepo.GetReceivedChunksAsync(source.Manifest.SessionId)).Should().HaveCount(receivedBeforeLoss);

        var (secondSender, secondReceiver) = PipeChannel.CreatePair();
        await Task.WhenAll(
            TransferSession.SendAsync(source, secondSender, RepositoryFactory.Create(), ct: cts.Token),
            TransferSession.ReceiveAsync(outputRoot, "PeerA", secondReceiver, receiverRepo, ct: cts.Token));

        CountChunks(secondSender.SentMessages).Should().Be(totalChunks - receivedBeforeLoss);
        HashTree(Path.Combine(outputRoot, "Photos")).Should().BeEquivalentTo(HashTree(folder));
        Directory.Exists(Path.Combine(outputRoot, "Photos", "empty")).Should().BeTrue();
    }

    [Theory(Timeout = 60000)]
    [InlineData("delete", 8)]
    [InlineData("truncate", 8)]
    [InlineData("corrupt", 6)]
    public async Task ResumeAfterPartFileDamage_ResendsTheLostChunks(string damage, int expectedResent)
    {
        // 600,000 bytes give 3 chunks per file. The first 4 chunks are all of file 0
        // (sub/deeper/low.bin) and chunk 0 of file 1 (sub/mid.bin).
        var folder = MakeTree(Path.Combine(_testDir, "src"), "Photos", 600_000);
        var outputRoot = Path.Combine(_testDir, "out");
        Directory.CreateDirectory(outputRoot);
        var source = await TransferManifestBuilder.BuildSourceAsync(Guid.NewGuid().ToString("N"), new[] { folder });
        source.Manifest.Files[0].RelativePath.Should().Be("Photos/sub/deeper/low.bin");
        var receiverRepo = RepositoryFactory.Create();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(50));

        var (firstSender, firstReceiver) = PipeChannel.CreatePair();
        firstReceiver.FailAfterChunks = 4;
        var firstSend = TransferSession.SendAsync(source, firstSender, RepositoryFactory.Create(), ct: cts.Token);
        var firstReceive = () => TransferSession.ReceiveAsync(outputRoot, "PeerA", firstReceiver, receiverRepo, ct: cts.Token);
        await firstReceive.Should().ThrowAsync<IOException>();
        await firstSend;

        var part = Path.Combine(outputRoot, "Photos", "sub", "deeper", "low.bin.part");
        switch (damage)
        {
            case "delete":
                File.Delete(part);
                break;
            case "truncate":
                using (var stream = new FileStream(part, FileMode.Open)) stream.SetLength(100_000);
                break;
            case "corrupt":
                using (var stream = new FileStream(part, FileMode.Open)) { stream.Position = 10; stream.WriteByte(0xFF); stream.WriteByte(0x00); }
                break;
        }

        var (secondSender, secondReceiver) = PipeChannel.CreatePair();
        await Task.WhenAll(
            TransferSession.SendAsync(source, secondSender, RepositoryFactory.Create(), ct: cts.Token),
            TransferSession.ReceiveAsync(outputRoot, "PeerA", secondReceiver, receiverRepo, ct: cts.Token));

        // 9 chunks less the 4 received. "delete" and "truncate" lose the 3 chunks of file 0.
        // "corrupt" changes bytes in chunk 0 of file 0 only.
        CountChunks(secondSender.SentMessages).Should().Be(expectedResent);
        HashTree(Path.Combine(outputRoot, "Photos")).Should().BeEquivalentTo(HashTree(folder));
    }

    /// <summary>
    /// Makes a ManifestChunk message with one fragment: the type byte, totalParts = 1 and
    /// partIndex = 0 (little-endian), then the JSON. A hostile peer can send any JSON, so the
    /// test does not use <see cref="TransferSource"/>, which refuses unsafe paths.
    /// </summary>
    private static byte[] RawManifestMessage(string json)
    {
        var payload = System.Text.Encoding.UTF8.GetBytes(json);
        var message = new byte[9 + payload.Length];
        message[0] = (byte)TransferMessageType.ManifestChunk;
        BitConverter.TryWriteBytes(message.AsSpan(1, 4), 1);
        BitConverter.TryWriteBytes(message.AsSpan(5, 4), 0);
        payload.CopyTo(message, 9);
        return message;
    }

    [Theory(Timeout = 30000)]
    [InlineData("../escape.txt", "ok")]
    [InlineData("sub/../../escape.txt", "ok")]
    [InlineData("ok.txt", "../escape")]
    [InlineData("ok.txt", "C:/escape")]
    public async Task ReceiveAsync_HostileManifestPath_SendsErrorAndWritesNothing(string filePath, string folderPath)
    {
        var sessionId = Guid.NewGuid().ToString("N");
        var json = $$"""
            {"SessionId":"{{sessionId}}","TotalBytes":3,
             "Files":[{"RelativePath":"{{filePath}}","SizeBytes":3,"Chunks":[{"Index":0,"SizeBytes":3,"Sha256":"ab"}]}],
             "Directories":["{{folderPath}}"]}
            """;
        var outputRoot = Path.Combine(_testDir, "out", "inner");
        Directory.CreateDirectory(outputRoot);
        var receiverRepo = RepositoryFactory.Create();
        var (senderChannel, receiverChannel) = PipeChannel.CreatePair();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(25));

        await senderChannel.SendAsync(RawManifestMessage(json), cts.Token);
        var receive = () => TransferSession.ReceiveAsync(outputRoot, "PeerA", receiverChannel, receiverRepo, ct: cts.Token);

        var unsafePath = filePath.Contains("..") ? filePath : folderPath;
        await receive.Should().ThrowAsync<TransferException>().WithMessage($"*{unsafePath}*");
        receiverChannel.SentMessages.Should().ContainSingle()
            .Which[0].Should().Be((byte)TransferMessageType.Error);
        Directory.GetFileSystemEntries(Path.Combine(_testDir, "out"), "*", SearchOption.AllDirectories)
            .Should().Equal(outputRoot);
        Directory.Exists(Path.Combine(_testDir, "escape")).Should().BeFalse();
        (await receiverRepo.GetSessionAsync(sessionId)).Should().BeNull();
    }
}
