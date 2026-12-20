using Edzio.TransferCli;

var log = new CliLog(CliLog.DefaultPath());
log.WriteHeader(CliParser.DescribeArguments(args));

try
{
    var parsed = CliParser.Parse(args);
    if (parsed.HelpRequested)
    {
        Console.Out.WriteLine(CliParser.Usage);
        return ExitCodes.Ok;
    }

    if (parsed.Options is null)
    {
        var line = $"ERROR {ExitCodes.BadArguments} {parsed.Error}";
        log.Error("TransferCli", line);
        Console.Error.WriteLine(line);
        Console.Error.WriteLine(CliParser.Usage);
        return ExitCodes.BadArguments;
    }

    using var cancel = new CancellationTokenSource();
    Console.CancelKeyPress += (_, e) =>
    {
        e.Cancel = true; // The runner cleans up the temporary database, then exits.
        cancel.Cancel();
    };
    return await new TransferRunner(parsed.Options, log).RunAsync(cancel.Token);
}
catch (Exception ex)
{
    var line = $"ERROR {ExitCodes.Unexpected} unexpected failure: {ex.GetType().Name}: {ex.Message}".ReplaceLineEndings(" ");
    log.Error("TransferCli", line, ex);
    Console.Error.WriteLine(line);
    return ExitCodes.Unexpected;
}
