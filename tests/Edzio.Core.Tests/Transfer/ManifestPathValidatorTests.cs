using Edzio.Core.Models;
using Edzio.Core.Transfer;
using FluentAssertions;
using Xunit;

namespace Edzio.Core.Tests.Transfer;

public class ManifestPathValidatorTests
{
    [Theory]
    [InlineData("a.txt")]
    [InlineData("Photos/2024/a.jpg")]
    [InlineData("Photos/empty")]
    [InlineData("name with spaces/file.v2.txt")]
    [InlineData("zażółć/plik.txt")]
    [InlineData(".hidden/.config")]
    public void IsSafeRelativePath_AcceptsNormalPaths(string path)
        => ManifestPathValidator.IsSafeRelativePath(path).Should().BeTrue();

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
    public void IsSafeRelativePath_RejectsUnsafePaths(string path)
        => ManifestPathValidator.IsSafeRelativePath(path).Should().BeFalse();

    [Fact]
    public void Validate_UnsafeFilePath_ThrowsTransferException()
    {
        var manifest = new TransferManifest("s", 0, new[] { new FileEntry("../evil.txt", 0, Array.Empty<ChunkInfo>()) }, Array.Empty<string>());

        var act = () => ManifestPathValidator.Validate(manifest);

        act.Should().Throw<TransferException>().WithMessage("*../evil.txt*");
    }

    [Fact]
    public void Validate_UnsafeDirectory_ThrowsTransferException()
    {
        var manifest = new TransferManifest("s", 0, Array.Empty<FileEntry>(), new[] { "ok", "C:/evil" });

        var act = () => ManifestPathValidator.Validate(manifest);

        act.Should().Throw<TransferException>().WithMessage("*C:/evil*");
    }

    [Fact]
    public void Validate_SafeManifest_DoesNotThrow()
    {
        var manifest = new TransferManifest("s", 0,
            new[] { new FileEntry("Photos/a.jpg", 0, Array.Empty<ChunkInfo>()) },
            new[] { "Photos", "Photos/empty" });

        var act = () => ManifestPathValidator.Validate(manifest);

        act.Should().NotThrow();
    }

    [Fact]
    public void ResolveUnderRoot_SafePath_ReturnsPathInsideRoot()
    {
        var root = Path.Combine(Path.GetTempPath(), "edzio-root");

        var full = ManifestPathValidator.ResolveUnderRoot(root, "Photos/a.jpg");

        full.Should().Be(Path.Combine(Path.GetFullPath(root), "Photos", "a.jpg"));
    }

    [Fact]
    public void ResolveUnderRoot_EscapingPath_Throws()
    {
        var root = Path.Combine(Path.GetTempPath(), "edzio-root");

        var act = () => ManifestPathValidator.ResolveUnderRoot(root, "../edzio-root-sibling/x.txt");

        act.Should().Throw<TransferException>();
    }

    [Fact]
    public void GetFinalFilePath_EscapingPath_Throws()
    {
        var manifest = new TransferManifest("s", 0, new[] { new FileEntry("../../x.txt", 0, Array.Empty<ChunkInfo>()) }, Array.Empty<string>());

        var act = () => ChunkEngine.GetFinalFilePath(Path.GetTempPath(), manifest, 0);

        act.Should().Throw<TransferException>();
    }
}
