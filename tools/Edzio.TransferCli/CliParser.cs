using System.CommandLine;
using Edzio.Core.Transfer;

namespace Edzio.TransferCli;

/// <summary>Reads the command line with System.CommandLine, then applies the rules of this CLI.</summary>
public static class CliParser
{
    /// <summary>The text that <c>--help</c> and a bad command line print.</summary>
    public const string Usage = """
        Edzio.TransferCli: headless transfer for test loops. Not part of the app.

        Usage:
          Edzio.TransferCli receive --out <dir> [--server <url>] [--transport auto|lan|webrtc] [--code-file <path>] [--timeout <s>]
          Edzio.TransferCli send <path>... --code <CODE> [--server <url>] [--transport auto|lan|webrtc] [--timeout <s>]

        Options:
          --out <dir>        Folder for received files (receive).
          --code <CODE>      Pairing code that the receiver printed (send).
          --code-file <path> Write the code to this file (receive). The file appears whole.
          --server <url>     Signaling server. Default: the app's server.
          --transport <t>    auto (default): LAN-direct first, WebRTC next, as the app does.
                             lan: LAN-direct only. webrtc: WebRTC only.
          --timeout <s>      Limit for the whole command, in seconds. Default 300.

        Notes:
          All send paths must be in the same parent folder. Folders keep their nested layout.
          With --transport webrtc on both sides, the receiver must start first and the sender
          must join within about 2.5 s of the receiver's CODE line. Otherwise the offers get lost.

        Output: "CODE <code>" (receive), "DONE <channel type> <files> <bytes>" (both), "ERROR <exit code> <message>" on stderr.
        Exit codes: 0 ok, 1 unexpected failure or Ctrl+C, 2 bad arguments (also an --out folder that cannot be created), 3 signaling failed, 4 join failed, 5 channel failed, 6 transfer failed, 7 timeout.
        """;

    /// <summary>Parses the command line.</summary>
    /// <param name="args">The arguments without the program name.</param>
    /// <returns>The options, the reason that the line is not valid, or the help request.</returns>
    public static CliParseResult Parse(IReadOnlyList<string> args)
    {
        // Each command has its own options, so an option of the other command is an unknown option.
        var help = new Option<bool>("--help", "-h", "/?") { Recursive = true };
        var transport = new Option<string>("--transport") { DefaultValueFactory = _ => "auto" };
        transport.AcceptOnlyFromAmong("auto", "lan", "webrtc");
        var server = new Option<string>("--server") { DefaultValueFactory = _ => CliDefaults.SignalingUrl };
        var timeout = new Option<int>("--timeout") { DefaultValueFactory = _ => CliDefaults.TimeoutSeconds };
        timeout.Validators.Add(result =>
        {
            var text = result.Tokens.Count > 0 ? result.Tokens[0].Value : null;
            if (text is not null && (!int.TryParse(text, out var seconds) || seconds < 1 || seconds > 86400))
                result.AddError($"--timeout must be a whole number of seconds from 1 to 86400, not '{text}'");
        });

        var outDir = new Option<string>("--out");
        var codeFile = new Option<string>("--code-file");
        var receive = new Command("receive") { outDir, codeFile, server, transport, timeout };

        var code = new Option<string>("--code");
        var paths = new Argument<string[]>("path") { Arity = ArgumentArity.ZeroOrMore };
        var send = new Command("send") { paths, code, server, transport, timeout };

        var root = new RootCommand();
        root.Options.Clear(); // Drops the built-in help and version options. The help option above replaces them.
        root.Directives.Clear();
        root.Options.Add(help);
        root.Subcommands.Add(receive);
        root.Subcommands.Add(send);

        var parsed = root.Parse(args, new ParserConfiguration { ResponseFileTokenReplacer = null });
        if (parsed.GetValue(help))
            return new CliParseResult(null, null, HelpRequested: true);
        if (args.Count == 0)
            return Fail("missing command (receive or send)");
        if (args[0] is not ("receive" or "send"))
            return Fail($"unknown command '{args[0]}' (use receive or send)");
        if (parsed.Errors.Count > 0)
            return Fail(parsed.Errors[0].Message);

        var command = parsed.CommandResult.Command;
        if (command != receive && command != send)
            return Fail("missing command (receive or send)");

        var serverUrl = parsed.GetValue(server)!;
        if (string.IsNullOrWhiteSpace(serverUrl))
            return Fail("--server must not be empty");
        var transportOptions = ParseTransport(parsed.GetValue(transport)!)!;
        var limit = TimeSpan.FromSeconds(parsed.GetValue(timeout));

        if (command == receive)
        {
            var outText = parsed.GetValue(outDir);
            if (string.IsNullOrWhiteSpace(outText))
                return Fail("receive needs --out <dir>");
            var codeFileText = parsed.GetValue(codeFile);
            return new CliParseResult(
                new CliOptions(CliCommand.Receive, Path.GetFullPath(outText), Array.Empty<string>(), null, serverUrl, transportOptions,
                    codeFileText is null ? null : Path.GetFullPath(codeFileText), limit),
                null);
        }

        var pathValues = parsed.GetValue(paths) ?? Array.Empty<string>();
        if (pathValues.Length == 0)
            return Fail("send needs at least one path");
        var codeText = parsed.GetValue(code);
        if (string.IsNullOrWhiteSpace(codeText))
            return Fail("send needs --code <CODE>");

        var fullPaths = pathValues.Select(Path.GetFullPath).ToArray();
        var parents = fullPaths.Select(ParentOf).ToArray();
        if (parents.Any(p => p is null))
            return Fail("a send path must not be a drive root");
        if (parents.Distinct(StringComparer.OrdinalIgnoreCase).Count() > 1)
            return Fail("all send paths must be in the same parent folder");

        return new CliParseResult(
            new CliOptions(CliCommand.Send, null, fullPaths, codeText.Trim().ToUpperInvariant(), serverUrl, transportOptions, null, limit),
            null);
    }

    /// <summary>Returns the command line for the log, without the value of <c>--code</c>.</summary>
    /// <param name="args">The arguments without the program name.</param>
    public static string DescribeArguments(IReadOnlyList<string> args)
    {
        var parts = new List<string>();
        for (var i = 0; i < args.Count; i++)
        {
            parts.Add(args[i]);
            if (args[i] == "--code" && i + 1 < args.Count) i++;
        }
        return string.Join(' ', parts);
    }

    /// <summary>Returns the folder that holds a full path.</summary>
    /// <param name="fullPath">A full file or folder path.</param>
    public static string? ParentOf(string fullPath)
        => Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(fullPath));

    private static TransferPathOptions? ParseTransport(string value) => value switch
    {
        "auto" => TransferPathOptions.Default,
        "lan" => TransferPathOptions.LanDirectOnly,
        "webrtc" => TransferPathOptions.WebRtcOnly,
        _ => null
    };

    private static CliParseResult Fail(string error) => new(null, error);
}
