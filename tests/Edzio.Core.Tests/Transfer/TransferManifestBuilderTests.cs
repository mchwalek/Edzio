using Edzio.Core.Transfer;
using FluentAssertions;
using Xunit;

namespace Edzio.Core.Tests.Transfer;

public class TransferManifestBuilderTests : IDisposable
{
    private readonly string _tempDir = Path.Combine(Path.GetTempPath(), Path.GetRandomFileName());
    public TransferManifestBuilderTests() => Directory.CreateDirectory(_tempDir);
    public void Dispose() => Directory.Delete(_tempDir, recursive: true);

    [Fact]
    public async Task Build_SingleFile_ProducesManifestWithOneEntry()
    {
        var file = Path.Combine(_tempDir, "a.txt");
        await File.WriteAllTextAsync(file, "hello");

        var manifest = (await TransferManifestBuilder.BuildSourceAsync("ses1", new[] { file })).Manifest;

        manifest.SessionId.Should().Be("ses1");
        manifest.Files.Should().HaveCount(1);
        manifest.Files[0].RelativePath.Should().Be("a.txt");
        manifest.TotalBytes.Should().Be(5);
    }

    [Fact]
    public async Task Build_Directory_IncludesAllFilesWithRelativePaths()
    {
        var sub = Path.Combine(_tempDir, "sub");
        Directory.CreateDirectory(sub);
        await File.WriteAllTextAsync(Path.Combine(_tempDir, "root.txt"), "r");
        await File.WriteAllTextAsync(Path.Combine(sub, "child.txt"), "c");

        var manifest = (await TransferManifestBuilder.BuildSourceAsync("ses2", new[] { _tempDir })).Manifest;

        manifest.Files.Should().HaveCount(2);
        manifest.Files.Select(f => f.RelativePath).Should().Contain(p => p.Contains("root.txt"));
        manifest.Files.Select(f => f.RelativePath).Should().Contain(p => p.Contains("child.txt"));
        manifest.Files.All(f => !f.RelativePath.Contains("\\")).Should().BeTrue();
    }

    private string MakeNestedTree(string parent, string name)
    {
        var root = Path.Combine(parent, name);
        Directory.CreateDirectory(Path.Combine(root, "sub", "deeper"));
        Directory.CreateDirectory(Path.Combine(root, "empty"));
        Directory.CreateDirectory(Path.Combine(root, "sub", "empty-too"));
        File.WriteAllText(Path.Combine(root, "top.txt"), "t");
        File.WriteAllText(Path.Combine(root, "sub", "mid.txt"), "m");
        File.WriteAllText(Path.Combine(root, "sub", "deeper", "low.txt"), "l");
        return root;
    }

    [Fact]
    public async Task Build_NestedFolder_UsesPathsUnderTheFolderName()
    {
        var folder = MakeNestedTree(_tempDir, "Photos");

        var manifest = (await TransferManifestBuilder.BuildSourceAsync("s", new[] { folder })).Manifest;

        manifest.Files.Select(f => f.RelativePath).Should().BeEquivalentTo(
            "Photos/top.txt", "Photos/sub/mid.txt", "Photos/sub/deeper/low.txt");
    }

    [Fact]
    public async Task Build_NestedFolder_ListsEveryFolderIncludingEmptyOnes()
    {
        var folder = MakeNestedTree(_tempDir, "Photos");

        var manifest = (await TransferManifestBuilder.BuildSourceAsync("s", new[] { folder })).Manifest;

        manifest.Directories.Should().BeEquivalentTo(
            "Photos", "Photos/empty", "Photos/sub", "Photos/sub/deeper", "Photos/sub/empty-too");
    }

    [Fact]
    public async Task Build_EmptyFolder_ListsTheFolderAndNoFiles()
    {
        var folder = Path.Combine(_tempDir, "Nothing");
        Directory.CreateDirectory(folder);

        var manifest = (await TransferManifestBuilder.BuildSourceAsync("s", new[] { folder })).Manifest;

        manifest.Files.Should().BeEmpty();
        manifest.Directories.Should().Equal("Nothing");
    }

    [Fact]
    public async Task Build_FilesOnly_HasAnEmptyDirectoriesList()
    {
        var file = Path.Combine(_tempDir, "a.txt");
        await File.WriteAllTextAsync(file, "a");

        var manifest = (await TransferManifestBuilder.BuildSourceAsync("s", new[] { file })).Manifest;

        manifest.Directories.Should().BeEmpty();
    }

    [Fact]
    public async Task BuildSourceAsync_ItemsFromDifferentParents_MapEachFileToItsSourcePath()
    {
        var left = Path.Combine(_tempDir, "left");
        var right = Path.Combine(_tempDir, "right", "deep");
        Directory.CreateDirectory(left);
        var file = Path.Combine(left, "a.txt");
        await File.WriteAllTextAsync(file, "a");
        var folder = MakeNestedTree(right, "Photos");

        var source = await TransferManifestBuilder.BuildSourceAsync("s", new[] { file, folder });

        source.LocalFiles.Should().HaveCount(source.Manifest.Files.Count);
        for (int i = 0; i < source.Manifest.Files.Count; i++)
        {
            var expectedParent = source.Manifest.Files[i].RelativePath == "a.txt" ? left : right;
            var expected = Path.Combine(expectedParent,
                source.Manifest.Files[i].RelativePath.Replace('/', Path.DirectorySeparatorChar));
            source.LocalFiles[i].Should().Be(expected);
        }
    }

    [Fact]
    public async Task BuildSourceAsync_Folder_MapsEachManifestFolderToItsSourcePath()
    {
        var parent = Path.Combine(_tempDir, "right", "deep");
        var folder = MakeNestedTree(parent, "Photos");

        var source = await TransferManifestBuilder.BuildSourceAsync("s", new[] { folder });

        source.Manifest.Directories.Should().NotBeEmpty();
        source.LocalDirectories.Should().Equal(source.Manifest.Directories
            .Select(d => Path.Combine(parent, d.Replace('/', Path.DirectorySeparatorChar))));
    }

    [Fact]
    public async Task BuildSourceAsync_TwoFoldersWithTheSameName_Throws()
    {
        var first = MakeNestedTree(Path.Combine(_tempDir, "one"), "Photos");
        var second = MakeNestedTree(Path.Combine(_tempDir, "two"), "photos");

        var act = () => TransferManifestBuilder.BuildSourceAsync("s", new[] { first, second });

        await act.Should().ThrowAsync<TransferException>().WithMessage("*Photos*");
    }

    [Fact]
    public async Task BuildSourceAsync_FileAndFolderWithTheSameName_Throws()
    {
        var folder = MakeNestedTree(Path.Combine(_tempDir, "one"), "Photos");
        var otherParent = Path.Combine(_tempDir, "two");
        Directory.CreateDirectory(otherParent);
        var file = Path.Combine(otherParent, "Photos");
        await File.WriteAllTextAsync(file, "x");

        var act = () => TransferManifestBuilder.BuildSourceAsync("s", new[] { folder, file });

        await act.Should().ThrowAsync<TransferException>().WithMessage("*Photos*");
    }

    [Fact]
    public async Task BuildSourceAsync_TwoFoldersWithTheSameInnerTree_KeepsBothTrees()
    {
        foreach (var top in new[] { "one", "two" })
        {
            Directory.CreateDirectory(Path.Combine(_tempDir, "src", top, "a", "b"));
            await File.WriteAllTextAsync(Path.Combine(_tempDir, "src", top, "a", "b", "x.txt"), top);
        }

        var source = await TransferManifestBuilder.BuildSourceAsync("s", new[]
        {
            Path.Combine(_tempDir, "src", "one"),
            Path.Combine(_tempDir, "src", "two"),
        });

        source.Manifest.Files.Select(f => f.RelativePath).Should().Equal("one/a/b/x.txt", "two/a/b/x.txt");
        source.Manifest.Directories.Should().Equal("one", "one/a", "one/a/b", "two", "two/a", "two/a/b");
    }

    [Fact]
    public async Task BuildSourceAsync_TwoFilesWithTheSameNameFromDifferentParents_Throws()
    {
        var first = Path.Combine(_tempDir, "left", "x.txt");
        var second = Path.Combine(_tempDir, "right", "x.txt");
        Directory.CreateDirectory(Path.GetDirectoryName(first)!);
        Directory.CreateDirectory(Path.GetDirectoryName(second)!);
        await File.WriteAllTextAsync(first, "left");
        await File.WriteAllTextAsync(second, "right");

        var act = () => TransferManifestBuilder.BuildSourceAsync("s", new[] { first, second });

        await act.Should().ThrowAsync<TransferException>().WithMessage(
            "Two selected items have the same name \"x.txt\". Remove one of them and try again.");
    }

    [Fact]
    public async Task BuildSourceAsync_SamePathTwice_Throws()
    {
        var file = Path.Combine(_tempDir, "a.txt");
        await File.WriteAllTextAsync(file, "a");

        var act = () => TransferManifestBuilder.BuildSourceAsync("s", new[] { file, file });

        await act.Should().ThrowAsync<TransferException>();
    }
}
