using Edzio.TransferCli;

var log = new CliLog(CliLog.DefaultPath());
log.WriteHeader(CliParser.DescribeArguments(args));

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

return await new TransferRunner(parsed.Options, log).RunAsync();
