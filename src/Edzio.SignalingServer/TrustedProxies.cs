using System.Net;
using Microsoft.AspNetCore.HttpOverrides;

namespace Edzio.SignalingServer;

/// <summary>
/// Reads the reverse proxies that the server trusts to set <c>X-Forwarded-For</c>.
/// </summary>
/// <remarks>
/// The server uses the header only when the TCP peer is a configured proxy.
/// Then the client address is the rightmost header entry, which the proxy adds.
/// With no proxy configured, the server ignores the header and uses the TCP peer address.
/// A direct caller then cannot select its own address for the pairing rate limit.
/// </remarks>
public static class TrustedProxies
{
    /// <summary>
    /// The configuration section that holds the proxy settings.
    /// </summary>
    public const string SectionName = "ForwardedHeaders";

    /// <summary>
    /// The key for a comma-separated list of proxy IP addresses, for example <c>10.0.0.1,10.0.0.2</c>.
    /// </summary>
    public const string KnownProxiesKey = "KnownProxies";

    /// <summary>
    /// The key for a comma-separated list of proxy networks in CIDR notation, for example <c>100.100.0.0/17</c>.
    /// </summary>
    public const string KnownNetworksKey = "KnownNetworks";

    /// <summary>
    /// Makes the forwarded headers options from configuration.
    /// </summary>
    /// <param name="configuration">The application configuration.</param>
    /// <returns>
    /// Options that trust only the configured proxies and networks, or <c>null</c> when none are configured.
    /// </returns>
    /// <exception cref="InvalidOperationException">An entry is not a valid IP address or CIDR network.</exception>
    public static ForwardedHeadersOptions? CreateOptions(IConfiguration configuration)
    {
        var section = configuration.GetSection(SectionName);
        var proxies = Split(section[KnownProxiesKey])
            .Select(entry => IPAddress.TryParse(entry, out var address)
                ? address
                : throw Invalid(KnownProxiesKey, entry, "an IP address"))
            .ToList();
        var networks = Split(section[KnownNetworksKey])
            .Select(entry => System.Net.IPNetwork.TryParse(entry, out var network)
                ? network
                : throw Invalid(KnownNetworksKey, entry, "a CIDR network"))
            .ToList();

        if (proxies.Count == 0 && networks.Count == 0)
        {
            return null;
        }

        var options = new ForwardedHeadersOptions
        {
            ForwardedHeaders = ForwardedHeaders.XForwardedFor,
            ForwardLimit = 1,
        };

        // Remove the default loopback entries. Trust only the configured proxies.
        options.KnownProxies.Clear();
        options.KnownIPNetworks.Clear();
        proxies.ForEach(options.KnownProxies.Add);
        networks.ForEach(options.KnownIPNetworks.Add);
        return options;
    }

    private static IEnumerable<string> Split(string? value) =>
        (value ?? string.Empty).Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

    private static InvalidOperationException Invalid(string key, string entry, string expected) =>
        new($"{SectionName}:{key}: '{entry}' is not {expected}.");
}
