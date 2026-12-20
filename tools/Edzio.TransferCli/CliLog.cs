using System.Text;
using Microsoft.Extensions.Logging;

namespace Edzio.TransferCli;

/// <summary>
/// Appends to the same daily log file as the desktop app, in the same line format.
/// The file is <c>%LOCALAPPDATA%\Edzio\logs\edzio-yyyy-MM-dd.log</c>
/// (see src/Edzio.Desktop/Services/EdzioLog.cs). The harness scripts read it.
/// </summary>
public sealed class CliLog
{
    private static readonly object Gate = new();
    private readonly string _path;

    /// <summary>Creates a log that writes to a file.</summary>
    /// <param name="path">The log file. Its folder is created when needed.</param>
    public CliLog(string path) => _path = path;

    /// <summary>Returns the path of today's log file of the app.</summary>
    public static string DefaultPath() => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "Edzio", "logs", $"edzio-{DateTime.Now:yyyy-MM-dd}.log");

    /// <summary>Writes the start header, then one line with the command line.</summary>
    /// <param name="arguments">The command line without the value of <c>--code</c>.</param>
    public void WriteHeader(string arguments)
    {
        var bar = new string('=', 80);
        Append($"\n{bar}\nEdzio started at {DateTime.Now:yyyy-MM-dd HH:mm:ss}\nLog file: {_path}\n{bar}\nEdzio.TransferCli {arguments}\n");
    }

    /// <summary>Writes an informational line.</summary>
    public void Info(string component, string message) => Write("INF", component, message);

    /// <summary>Writes a warning line.</summary>
    public void Warn(string component, string message) => Write("WRN", component, message);

    /// <summary>Writes an error line.</summary>
    public void Error(string component, string message, Exception? ex = null)
        => Write("ERR", component, ex is null ? message : $"{message} - {ex.GetType().Name}: {ex.Message}");

    internal void Write(string level, string component, string message)
        => Append($"{DateTime.Now:HH:mm:ss.fff} [{level}] [{component}] {message}\n");

    private void Append(string text)
    {
        lock (Gate)
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
                using var stream = new FileStream(_path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite);
                var bytes = new UTF8Encoding(false).GetBytes(text);
                stream.Write(bytes, 0, bytes.Length);
            }
            catch
            {
                // A log failure must not stop a transfer.
            }
        }
    }
}

/// <summary>Feeds Core's <see cref="ILogger{TCategoryName}"/> output into <see cref="CliLog"/>.</summary>
/// <typeparam name="T">The category type, for example <c>WebRtcChannel</c>.</typeparam>
public sealed class CliLogger<T> : ILogger<T>
{
    private readonly CliLog _log;
    private readonly string _label;
    private readonly bool _isOwnCode;

    /// <summary>Creates a logger for one category.</summary>
    public CliLogger(CliLog log)
    {
        _log = log;
        var category = typeof(T).FullName ?? typeof(T).Name;
        var parts = category.Split('.');
        _label = parts.Length > 2 ? string.Join('.', parts[^2..]) : category;
        _isOwnCode = category.StartsWith("Edzio", StringComparison.Ordinal);
    }

    /// <inheritdoc />
    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

    /// <inheritdoc />
    public bool IsEnabled(LogLevel logLevel)
        => _isOwnCode ? logLevel >= LogLevel.Debug : logLevel >= LogLevel.Information;

    /// <inheritdoc />
    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
    {
        if (!IsEnabled(logLevel)) return;
        var level = logLevel switch
        {
            LogLevel.Trace => "TRC",
            LogLevel.Debug => "DBG",
            LogLevel.Information => "INF",
            LogLevel.Warning => "WRN",
            LogLevel.Error => "ERR",
            LogLevel.Critical => "CRT",
            _ => "???"
        };
        var message = formatter(state, exception);
        if (exception is not null) message += $"\n  {exception.GetType().Name}: {exception.Message}";
        _log.Write(level, _label, message);
    }
}
