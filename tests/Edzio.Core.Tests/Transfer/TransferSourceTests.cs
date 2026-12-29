using Edzio.Core.Models;
using Edzio.Core.Transfer;
using FluentAssertions;
using Xunit;

namespace Edzio.Core.Tests.Transfer;

public class TransferSourceTests
{
    private static readonly string Root = Path.Combine(Path.GetTempPath(), "edzio-root");

    private static TransferManifest WithFile(string path)
        => new("s", 0, new[] { new FileEntry(path, 0, Array.Empty<ChunkInfo>()) }, Array.Empty<string>());

    private static TransferManifest WithFolder(string path)
        => new("s", 0, Array.Empty<FileEntry>(), new[] { path });

    [Theory]
    [InlineData("a.txt")]
    [InlineData("Photos/2024/a.jpg")]
    [InlineData("Photos/empty")]
    [InlineData("name with spaces/file.v2.txt")]
    [InlineData("zażółć/plik.txt")]
    [InlineData(".hidden/.config")]
    public void InFolder_NormalPath_PutsItUnderTheFolder(string path)
    {
        var fileSource = TransferSource.InFolder(Root, WithFile(path));
        var folderSource = TransferSource.InFolder(Root, WithFolder(path));

        var expected = Path.Combine(Path.GetFullPath(Root), path.Replace('/', Path.DirectorySeparatorChar));
        fileSource.LocalFiles.Should().Equal(expected);
        folderSource.LocalDirectories.Should().Equal(expected);
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("../x.txt")]
    [InlineData("a/../../x.txt")]
    [InlineData("a/..")]
    [InlineData("./a.txt")]
    [InlineData("a//b.txt")]
    [InlineData("a/")]
    [InlineData("/etc/passwd")]
    [InlineData("C:/Windows/x.dll")]
    [InlineData("C:x.dll")]
    [InlineData("a.txt:stream")]
    [InlineData("a\\..\\..\\x.txt")]
    [InlineData("\\\\server\\share\\x")]
    [InlineData("a/.. /x.txt")]
    [InlineData("a/... /x.txt")]
    [InlineData("a./x.txt")]
    [InlineData("CON")]
    [InlineData("dir/nul.txt")]
    [InlineData("dir/COM1")]
    [InlineData("a?.txt")]
    [InlineData("a*.txt")]
    [InlineData("a<b.txt")]
    [InlineData("a|b.txt")]
    [InlineData("a\"b.txt")]
    [InlineData("a\u0001b.txt")]
    public void InFolder_UnsafePath_ThrowsForAFileAndForAFolder(string path)
    {
        var file = () => TransferSource.InFolder(Root, WithFile(path));
        var folder = () => TransferSource.InFolder(Root, WithFolder(path));

        file.Should().Throw<TransferException>().WithMessage("*unsafe file path*");
        folder.Should().Throw<TransferException>().WithMessage("*unsafe folder path*");
    }

    [Fact]
    public void Constructor_UnsafePath_Throws()
    {
        var act = () => new TransferSource(WithFile("../evil.txt"), new[] { "C:\\x\\evil.txt" }, Array.Empty<string>());

        act.Should().Throw<TransferException>().WithMessage("*../evil.txt*");
    }

    [Fact]
    public void Constructor_FileCountMismatch_Throws()
    {
        var act = () => new TransferSource(WithFile("a.txt"), Array.Empty<string>(), Array.Empty<string>());

        act.Should().Throw<ArgumentException>().WithParameterName("localFiles");
    }

    [Fact]
    public void Constructor_FolderCountMismatch_Throws()
    {
        var act = () => new TransferSource(WithFolder("Photos"), Array.Empty<string>(), Array.Empty<string>());

        act.Should().Throw<ArgumentException>().WithParameterName("localDirectories");
    }

    [Fact]
    public void InFolder_NullFileListFromTheWire_Throws()
    {
        var manifest = new TransferManifest("s", 0, null!, Array.Empty<string>());

        var act = () => TransferSource.InFolder(Root, manifest);

        act.Should().Throw<TransferException>().WithMessage("*no file list*");
    }

    [Fact]
    public void InFolder_SafeManifest_KeepsTheManifestOrder()
    {
        var manifest = new TransferManifest("s", 0,
            new[]
            {
                new FileEntry("Photos/b.jpg", 0, Array.Empty<ChunkInfo>()),
                new FileEntry("Photos/a.jpg", 0, Array.Empty<ChunkInfo>()),
            },
            new[] { "Photos", "Photos/empty" });

        var source = TransferSource.InFolder(Root, manifest);

        var root = Path.GetFullPath(Root);
        source.Manifest.Should().BeSameAs(manifest);
        source.LocalFiles.Should().Equal(
            Path.Combine(root, "Photos", "b.jpg"),
            Path.Combine(root, "Photos", "a.jpg"));
        source.LocalDirectories.Should().Equal(
            Path.Combine(root, "Photos"),
            Path.Combine(root, "Photos", "empty"));
    }
}
