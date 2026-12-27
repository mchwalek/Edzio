namespace Edzio.TransferCli;

/// <summary>A failure with an exit code. The runner turns it into an ERROR line.</summary>
internal sealed class CliFailure : Exception
{
    public CliFailure(int exitCode, string message, Exception? inner = null) : base(message, inner)
        => ExitCode = exitCode;

    public int ExitCode { get; }
}
