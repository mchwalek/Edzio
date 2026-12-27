namespace Edzio.TransferCli;

/// <summary>Process exit codes. The harness scripts read these values.</summary>
public static class ExitCodes
{
    /// <summary>The command finished.</summary>
    public const int Ok = 0;

    /// <summary>An unexpected failure (for example the temporary database), or a Ctrl+C.</summary>
    public const int Unexpected = 1;

    /// <summary>The arguments are not valid, or the <c>--out</c> folder cannot be created.</summary>
    public const int BadArguments = 2;

    /// <summary>The signaling server is not reachable or failed.</summary>
    public const int SignalingFailed = 3;

    /// <summary>The server refused the code (invalid or expired).</summary>
    public const int JoinFailed = 4;

    /// <summary>The transfer channel did not open.</summary>
    public const int ChannelFailed = 5;

    /// <summary>The transfer failed after the channel opened.</summary>
    public const int TransferFailed = 6;

    /// <summary>The <c>--timeout</c> deadline passed.</summary>
    public const int Timeout = 7;
}
