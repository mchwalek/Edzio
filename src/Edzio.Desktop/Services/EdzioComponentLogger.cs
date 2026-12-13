using Edzio.Core.Logging;

namespace Edzio.Desktop.Services;

/// <summary>
/// Adapts <see cref="IEdzioLogger"/> to <see cref="EdzioLog"/>, tagging every message with a fixed component name.
/// </summary>
public sealed class EdzioComponentLogger : IEdzioLogger
{
    private readonly string _component;

    /// <summary>Creates a logger that writes under the given component name.</summary>
    /// <param name="component">The component name shown in the log file, for example "Mdns".</param>
    public EdzioComponentLogger(string component) => _component = component;

    /// <inheritdoc />
    public void Info(string message) => EdzioLog.Info(_component, message);

    /// <inheritdoc />
    public void Warn(string message) => EdzioLog.Warn(_component, message);
}
