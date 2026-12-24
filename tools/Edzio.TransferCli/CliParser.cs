using Edzio.Core.Transfer;

namespace Edzio.TransferCli;

/// <summary>Reads the command line by hand. The CLI has no argument-parsing package.</summary>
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

    private static readonly string[] ValueOptions = { "--out", "--server", "--transport", "--code-file", "--timeout", "--code" };

    /// <summary>Parses the command line.</summary>
    /// <param name="args">The arguments without the program name.</param>
    /// <returns>The options, or the reason that the line is not valid.</returns>
    public static CliParseResult Parse(IReadOnlyList<string> args)
    {
        if (args.Count == 0)
            return Fail("missing command (receive or send)");
        if (IsHelpRequested(args))
            return new CliParseResult(null, null, HelpRequested: true);

        CliCommand command;
        switch (args[0])
        {
            case "receive": command = CliCommand.Receive; break;
            case "send": command = CliCommand.Send; break;
            default: return Fail($"unknown command '{args[0]}' (use receive or send)");
        }

        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        var paths = new List<string>();
        for (var i = 1; i < args.Count; i++)
        {
            var arg = args[i];
            if (!arg.StartsWith("--", StringComparison.Ordinal))
            {
                paths.Add(arg);
                continue;
            }
            if (!ValueOptions.Contains(arg))
                return Fail($"unknown option '{arg}'");
            if (i + 1 >= args.Count)
                return Fail($"option {arg} needs a value");
            if (!values.TryAdd(arg, args[++i]))
                return Fail($"option {arg} appears twice");
        }

        var server = values.GetValueOrDefault("--server", CliDefaults.SignalingUrl);
        if (string.IsNullOrWhiteSpace(server))
            return Fail("--server must not be empty");

        var transport = ParseTransport(values.GetValueOrDefault("--transport", "auto"));
        if (transport is null)
            return Fail($"unknown --transport '{values["--transport"]}' (use auto, lan or webrtc)");

        var timeoutSeconds = CliDefaults.TimeoutSeconds;
        if (values.TryGetValue("--timeout", out var timeoutText)
            && (!int.TryParse(timeoutText, out timeoutSeconds) || timeoutSeconds < 1 || timeoutSeconds > 86400))
            return Fail($"--timeout must be a whole number of seconds from 1 to 86400, not '{timeoutText}'");
        var timeout = TimeSpan.FromSeconds(timeoutSeconds);

        if (command == CliCommand.Receive)
        {
            if (paths.Count > 0)
                return Fail($"receive takes no paths (found '{paths[0]}')");
            if (values.ContainsKey("--code"))
                return Fail("--code applies to send only");
            if (!values.TryGetValue("--out", out var outDir) || string.IsNullOrWhiteSpace(outDir))
                return Fail("receive needs --out <dir>");
            var codeFile = values.TryGetValue("--code-file", out var cf) ? Path.GetFullPath(cf) : null;
            return new CliParseResult(
                new CliOptions(command, Path.GetFullPath(outDir), Array.Empty<string>(), null, server, transport, codeFile, timeout),
                null);
        }

        if (values.ContainsKey("--out") || values.ContainsKey("--code-file"))
            return Fail("--out and --code-file apply to receive only");
        if (paths.Count == 0)
            return Fail("send needs at least one path");
        if (!values.TryGetValue("--code", out var code) || string.IsNullOrWhiteSpace(code))
            return Fail("send needs --code <CODE>");

        var fullPaths = paths.Select(Path.GetFullPath).ToArray();
        var parents = fullPaths.Select(ParentOf).ToArray();
        if (parents.Any(p => p is null))
            return Fail("a send path must not be a drive root");
        if (parents.Distinct(StringComparer.OrdinalIgnoreCase).Count() > 1)
            return Fail("all send paths must be in the same parent folder");

        return new CliParseResult(
            new CliOptions(command, null, fullPaths, code.Trim().ToUpperInvariant(), server, transport, null, timeout),
            null);
    }

    private static bool IsHelpRequested(IReadOnlyList<string> args)
    {
        for (var i = 0; i < args.Count; i++)
        {
            if (args[i] is "--help" or "-h" or "/?") return true;
            if (ValueOptions.Contains(args[i])) i++;
        }
        return false;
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
