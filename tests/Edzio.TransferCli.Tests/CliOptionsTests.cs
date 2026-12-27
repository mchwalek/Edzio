using System.Text.RegularExpressions;
using Edzio.Core.Transfer;
using FluentAssertions;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Edzio.TransferCli.Tests;

public class CliOptionsTests
{
    private static readonly string Parent = Path.Combine(Path.GetTempPath(), "edzio-cli-tests");

    private static string P(string name) => Path.Combine(Parent, name);

    [Fact]
    public void Parse_ValidReceive_ReturnsOptionsWithDefaults()
    {
        var result = CliParser.Parse(new[] { "receive", "--out", P("in") });

        result.Error.Should().BeNull();
        var o = result.Options!;
        o.Command.Should().Be(CliCommand.Receive);
        o.OutDirectory.Should().Be(Path.GetFullPath(P("in")));
        o.Server.Should().Be(CliDefaults.SignalingUrl);
        o.Transport.Should().Be(TransferPathOptions.Default);
        o.Timeout.Should().Be(TimeSpan.FromSeconds(300));
        o.CodeFile.Should().BeNull();
    }

    [Fact]
    public void Parse_ReceiveWithAllOptions_ReadsEveryValue()
    {
        var result = CliParser.Parse(new[]
        {
            "receive", "--out", P("in"), "--server", "http://localhost:5000",
            "--transport", "lan", "--code-file", P("code.txt"), "--timeout", "45"
        });

        result.Error.Should().BeNull();
        var o = result.Options!;
        o.Server.Should().Be("http://localhost:5000");
        o.Transport.Should().Be(TransferPathOptions.LanDirectOnly);
        o.CodeFile.Should().Be(Path.GetFullPath(P("code.txt")));
        o.Timeout.Should().Be(TimeSpan.FromSeconds(45));
    }

    [Fact]
    public void Parse_ValidSend_UppercasesCodeAndKeepsPaths()
    {
        var result = CliParser.Parse(new[] { "send", P("a.bin"), P("folder"), "--code", "abc234" });

        result.Error.Should().BeNull();
        var o = result.Options!;
        o.Command.Should().Be(CliCommand.Send);
        o.Code.Should().Be("ABC234");
        o.Paths.Should().Equal(Path.GetFullPath(P("a.bin")), Path.GetFullPath(P("folder")));
    }

    [Fact]
    public void Parse_SendWithoutCode_ReturnsError()
    {
        var result = CliParser.Parse(new[] { "send", P("a.bin") });

        result.Options.Should().BeNull();
        result.Error.Should().Contain("--code");
    }

    [Fact]
    public void Parse_SendWithoutPaths_ReturnsError()
    {
        var result = CliParser.Parse(new[] { "send", "--code", "ABC234" });

        result.Options.Should().BeNull();
        result.Error.Should().Contain("path");
    }

    [Fact]
    public void Parse_SendPathsInDifferentFolders_ReturnsError()
    {
        var other = Path.Combine(Path.GetTempPath(), "edzio-cli-other", "b.bin");

        var result = CliParser.Parse(new[] { "send", P("a.bin"), other, "--code", "ABC234" });

        result.Options.Should().BeNull();
        result.Error.Should().Contain("same parent folder");
    }

    [Fact]
    public void Parse_UnknownTransport_ReturnsError()
    {
        var result = CliParser.Parse(new[] { "receive", "--out", P("in"), "--transport", "carrier-pigeon" });

        result.Options.Should().BeNull();
        result.Error.Should().Contain("carrier-pigeon");
    }

    [Theory]
    [InlineData("0")]
    [InlineData("-5")]
    [InlineData("abc")]
    public void Parse_BadTimeout_ReturnsError(string value)
    {
        var result = CliParser.Parse(new[] { "receive", "--out", P("in"), "--timeout", value });

        result.Options.Should().BeNull();
        result.Error.Should().Contain("--timeout");
    }

    [Theory]
    [InlineData("webrtc", true)]
    [InlineData("lan", false)]
    [InlineData("auto", false)]
    public void Parse_TransportWebRtc_MapsToWebRtcOnly(string value, bool expectWebRtcOnly)
    {
        var result = CliParser.Parse(new[] { "receive", "--out", P("in"), "--transport", value });

        result.Error.Should().BeNull();
        (result.Options!.Transport == TransferPathOptions.WebRtcOnly).Should().Be(expectWebRtcOnly);
    }

    [Fact]
    public void Parse_ReceiveWithoutOut_ReturnsError()
    {
        var result = CliParser.Parse(new[] { "receive" });

        result.Error.Should().Contain("--out");
    }

    [Fact]
    public void Parse_UnknownOptionOrCommand_ReturnsError()
    {
        // The library words these errors, and the text depends on the OS language. Assert only that the parse fails.
        foreach (var args in new[]
        {
            new[] { "receive", "--out", P("in"), "--bogus", "1" },
            new[] { "fly" },
            new[] { "--bogus" },
            Array.Empty<string>(),
        })
        {
            var result = CliParser.Parse(args);
            result.Error.Should().NotBeNullOrWhiteSpace(string.Join(' ', args));
            result.Options.Should().BeNull();
            result.HelpRequested.Should().BeFalse();
        }
    }

    [Fact]
    public void Parse_OptionWithoutValue_ReturnsError()
    {
        var result = CliParser.Parse(new[] { "receive", "--out" });

        result.Error.Should().Contain("--out");
    }

    [Fact]
    public void Parse_Help_SetsHelpRequested()
    {
        CliParser.Parse(new[] { "--help" }).HelpRequested.Should().BeTrue();
    }

    [Fact]
    public void DescribeArguments_DropsTheValueOfCode()
    {
        var text = CliParser.DescribeArguments(new[] { "send", "a.bin", "--code", "ABC234", "--timeout", "9" });

        text.Should().Be("send a.bin --code --timeout 9");
        text.Should().NotContain("ABC234");
    }

    [Fact]
    public void Usage_MentionsThatAWebRtcReceiverMustStartFirst()
    {
        CliParser.Usage.Should().Contain("start first");
    }
}

public class CliLogTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), "edzio-cli-log-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        if (Directory.Exists(_dir)) Directory.Delete(_dir, recursive: true);
    }

    [Fact]
    public void Lines_MatchTheRegexesOfTheHarnessScripts()
    {
        var path = Path.Combine(_dir, "edzio-test.log");
        var log = new CliLog(path);
        log.WriteHeader("send a.bin --code");
        log.Info("TransferCli", "Channel established: MultiWebRtcChannel");

        var text = File.ReadAllText(path);

        // HarnessCore.psm1 Get-LaunchSection and Get-ChannelType.
        Regex.IsMatch(text, @"(?m)^Edzio started at (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})").Should().BeTrue();
        Regex.Match(text, @"Channel established: (\w+)").Groups[1].Value.Should().Be("MultiWebRtcChannel");
        Regex.IsMatch(text, @"(?m)^\d{2}:\d{2}:\d{2}\.\d{3} \[INF\] \[TransferCli\] Channel established: ").Should().BeTrue();
        text.Should().Contain("Edzio.TransferCli send a.bin --code");
    }

    [Fact]
    public void Write_AppendsWhileAnotherHandleHasTheFileOpen()
    {
        var path = Path.Combine(_dir, "edzio-test.log");
        var log = new CliLog(path);
        log.Info("A", "first");
        using var reader = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);

        log.Warn("A", "second");

        File.ReadAllText(path).Should().Contain("[WRN] [A] second");
    }

    [Fact]
    public void Logger_WritesLevelAndShortenedCategory()
    {
        var path = Path.Combine(_dir, "edzio-test.log");
        var logger = new CliLogger<Edzio.Core.WebRtc.WebRtcChannel>(new CliLog(path));

        logger.LogInformation("hello {Name}", "world");

        File.ReadAllText(path).Should().MatchRegex(@"\[INF\] \[WebRtc\.WebRtcChannel\] hello world");
    }
}

public class TransferRunnerTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), "edzio-cli-run-" + Guid.NewGuid().ToString("N"));

    public TransferRunnerTests() => Directory.CreateDirectory(_dir);

    public void Dispose()
    {
        if (Directory.Exists(_dir)) Directory.Delete(_dir, recursive: true);
    }

    private CliLog NewLog() => new(Path.Combine(_dir, "log.txt"));

    private CliOptions Receive(string outDir) => CliParser.Parse(new[] { "receive", "--out", outDir, "--timeout", "30" }).Options!;

    [Fact]
    public async Task Run_OutFolderCannotBeCreated_ReturnsBadArgumentsAndWritesErrorLine()
    {
        var blocker = Path.Combine(_dir, "file.txt");
        File.WriteAllText(blocker, "x");
        var stderr = new StringWriter();

        var exit = await new TransferRunner(Receive(Path.Combine(blocker, "sub")), NewLog(), new StringWriter(), stderr,
            Path.Combine(_dir, "t.db")).RunAsync();

        exit.Should().Be(ExitCodes.BadArguments);
        stderr.ToString().Should().MatchRegex(@"(?m)^ERROR 2 cannot create --out folder .+$");
    }

    [Fact]
    public async Task Run_DatabaseCannotBeCreated_ReturnsUnexpectedAndWritesErrorLine()
    {
        var blocker = Path.Combine(_dir, "file.txt");
        File.WriteAllText(blocker, "x");
        var stderr = new StringWriter();

        var exit = await new TransferRunner(Receive(Path.Combine(_dir, "out")), NewLog(), new StringWriter(), stderr,
            Path.Combine(blocker, "t.db")).RunAsync();

        exit.Should().Be(ExitCodes.Unexpected);
        stderr.ToString().Should().MatchRegex(@"(?m)^ERROR 1 failed while creating the temporary database: .+$");
    }

    [Fact]
    public async Task Run_CancelledByCaller_ReturnsUnexpectedAndDeletesTheDatabase()
    {
        var db = Path.Combine(_dir, "t.db");
        using var cts = new CancellationTokenSource();
        cts.Cancel();
        var stderr = new StringWriter();

        var exit = await new TransferRunner(Receive(Path.Combine(_dir, "out")), NewLog(), new StringWriter(), stderr, db)
            .RunAsync(cts.Token);

        exit.Should().Be(ExitCodes.Unexpected);
        stderr.ToString().Should().Contain("ERROR 1 cancelled");
        File.Exists(db).Should().BeFalse();
    }

    [Theory]
    [InlineData(ExitCodes.SignalingFailed)]
    [InlineData(ExitCodes.ChannelFailed)]
    [InlineData(ExitCodes.TransferFailed)]
    [InlineData(ExitCodes.JoinFailed)]
    public void ResolveExitCode_FailureAfterDeadline_IsTimeout(int code)
    {
        TransferRunner.ResolveExitCode(code, deadlineExpired: true).Should().Be(ExitCodes.Timeout);
        TransferRunner.ResolveExitCode(code, deadlineExpired: false).Should().Be(code);
    }

    [Fact]
    public void ResolveExitCode_BadArgumentsStayBadArgumentsAfterDeadline()
    {
        TransferRunner.ResolveExitCode(ExitCodes.BadArguments, deadlineExpired: true).Should().Be(ExitCodes.BadArguments);
    }
}

public class CliHelpTests
{
    [Fact]
    public void Parse_HelpAsOptionValue_IsNotHelp()
    {
        var result = CliParser.Parse(new[] { "receive", "--out", "--help" });

        result.HelpRequested.Should().BeFalse();
    }

    [Fact]
    public void Usage_ListsTheUnexpectedFailureExitCode()
    {
        CliParser.Usage.Should().Contain("1 unexpected failure");
    }
}
