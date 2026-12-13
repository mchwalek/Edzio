namespace Edzio.Core.Logging;

/// <summary>
/// Minimal logging abstraction for Edzio.Core. The Desktop app provides an adapter to its file log.
/// A later Serilog adapter can implement this interface without changing Core.
/// </summary>
public interface IEdzioLogger
{
    /// <summary>Writes an informational message.</summary>
    /// <param name="message">The text to write.</param>
    void Info(string message);

    /// <summary>Writes a warning message.</summary>
    /// <param name="message">The text to write.</param>
    void Warn(string message);
}
