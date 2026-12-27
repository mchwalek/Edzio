using Edzio.Core.Transfer;

namespace Edzio.TransferCli;

/// <summary>The command to run.</summary>
public enum CliCommand
{
    /// <summary>Register, print the code, and receive files.</summary>
    Receive,

    /// <summary>Join with a code and send files and folders.</summary>
    Send
}

/// <summary>Constants that the CLI copies from the desktop app.</summary>
public static class CliDefaults
{
    /// <summary>Same value as <c>SettingsViewModel.DefaultSignalingUrl</c> (src/Edzio.Desktop/ViewModels/SettingsViewModel.cs:14).</summary>
    public const string SignalingUrl = "https://edzio-signaling.kindmeadow-5769cf71.westeurope.azurecontainerapps.io";

    /// <summary>Same value as the STUN server in <c>SendViewModel</c> (src/Edzio.Desktop/ViewModels/SendViewModel.cs:181).</summary>
    public const string StunUrl = "stun:stun.l.google.com:19302";

    /// <summary>Default value of <c>--timeout</c>, in seconds.</summary>
    public const int TimeoutSeconds = 300;
}

/// <summary>The parsed command line.</summary>
/// <param name="Command">The command to run.</param>
/// <param name="OutDirectory">The folder for received files. Set for receive only.</param>
/// <param name="Paths">The files and folders to send. Full paths. Empty for receive.</param>
/// <param name="Code">The pairing code, uppercase. Set for send only.</param>
/// <param name="Server">The signaling server URL.</param>
/// <param name="Transport">The transport legs that the negotiator can use.</param>
/// <param name="CodeFile">A file that receives the code. Set for receive only.</param>
/// <param name="Timeout">The limit for the whole command.</param>
public sealed record CliOptions(
    CliCommand Command,
    string? OutDirectory,
    IReadOnlyList<string> Paths,
    string? Code,
    string Server,
    TransferPathOptions Transport,
    string? CodeFile,
    TimeSpan Timeout);

/// <summary>
/// The result of <see cref="CliParser.Parse"/>. Exactly one of three cases holds.
/// On success, <c>Options</c> is set and <c>Error</c> is null.
/// When the parse fails, <c>Error</c> is set and <c>Options</c> is null.
/// When the user asked for help, <c>HelpRequested</c> is true and both <c>Options</c> and <c>Error</c> are null.
/// </summary>
/// <param name="Options">The options. Set only when the parse succeeded.</param>
/// <param name="Error">The reason that the parse failed. Set only when the parse failed.</param>
/// <param name="HelpRequested">True when the user asked for help. Then <c>Options</c> and <c>Error</c> are both null.</param>
public sealed record CliParseResult(CliOptions? Options, string? Error, bool HelpRequested = false);
