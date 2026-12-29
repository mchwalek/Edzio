using Edzio.Core.Transfer;
using FluentAssertions;
using Xunit;

namespace Edzio.Core.Tests.Transfer;

public sealed class SendItemTextTests : IDisposable
{
    private readonly string _tempDir = Path.Combine(Path.GetTempPath(), Path.GetRandomFileName());

    public SendItemTextTests() => Directory.CreateDirectory(_tempDir);

    public void Dispose() => Directory.Delete(_tempDir, recursive: true);

    [Fact]
    public void Describe_File_ReturnsThePath()
    {
        var file = Path.Combine(_tempDir, "a.txt");
        File.WriteAllText(file, "abc");

        SendItemText.Describe(file).Should().Be(file);
    }

    [Fact]
    public void Describe_Folder_CountsFilesInTheWholeTree()
    {
        var folder = Path.Combine(_tempDir, "Photos");
        Directory.CreateDirectory(Path.Combine(folder, "sub"));
        File.WriteAllBytes(Path.Combine(folder, "a.bin"), new byte[1024]);
        File.WriteAllBytes(Path.Combine(folder, "sub", "b.bin"), new byte[1024]);

        SendItemText.Describe(folder).Should().Be($"📁 Photos (2 files, {ByteFormatter.Format(2048)})");
    }

    [Fact]
    public void Describe_FolderWithOneFile_UsesSingular()
    {
        var folder = Path.Combine(_tempDir, "One");
        Directory.CreateDirectory(folder);
        File.WriteAllBytes(Path.Combine(folder, "a.bin"), new byte[10]);

        SendItemText.Describe(folder).Should().Be($"📁 One (1 file, {ByteFormatter.Format(10)})");
    }

    [Fact]
    public void Describe_EmptyFolder_SaysEmpty()
    {
        var folder = Path.Combine(_tempDir, "Nothing");
        Directory.CreateDirectory(folder);

        SendItemText.Describe(folder).Should().Be("📁 Nothing (empty)");
    }

    [Fact]
    public void Describe_TreeOfOnlyEmptyFolders_SaysEmpty()
    {
        var folder = Path.Combine(_tempDir, "Shell");
        Directory.CreateDirectory(Path.Combine(folder, "a", "b"));
        Directory.CreateDirectory(Path.Combine(folder, "c"));

        SendItemText.Describe(folder).Should().Be("📁 Shell (empty)");
    }
}
