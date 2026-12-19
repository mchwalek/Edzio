using System.Net;

namespace Edzio.SignalingServer;

/// <summary>
/// Makes the key that identifies a client for the pairing rate limit.
/// </summary>
public static class ClientKeyResolver
{
    /// <summary>
    /// The key for a client with no known address. All such clients share this key.
    /// </summary>
    public const string UnknownKey = "unknown";

    /// <summary>
    /// Makes the key for a client address.
    /// </summary>
    /// <param name="address">The remote address of the client, or <c>null</c> if it is not known.</param>
    /// <returns>
    /// The address as text. An IPv4-mapped IPv6 address changes to IPv4.
    /// A <c>null</c> address gives <see cref="UnknownKey"/>.
    /// </returns>
    public static string Resolve(IPAddress? address)
    {
        if (address is null)
        {
            return UnknownKey;
        }

        if (address.IsIPv4MappedToIPv6)
        {
            address = address.MapToIPv4();
        }

        return address.ToString();
    }
}
