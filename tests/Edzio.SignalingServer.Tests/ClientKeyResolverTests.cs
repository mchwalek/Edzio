using System.Net;
using Edzio.SignalingServer;
using FluentAssertions;
using Xunit;

namespace Edzio.SignalingServer.Tests;

public class ClientKeyResolverTests
{
    [Fact]
    public void Resolve_WithNull_ReturnsUnknownKey()
    {
        ClientKeyResolver.Resolve(null).Should().Be(ClientKeyResolver.UnknownKey);
        ClientKeyResolver.UnknownKey.Should().Be("unknown");
    }

    [Fact]
    public void Resolve_WithIpv4MappedIpv6_ReturnsIpv4()
    {
        ClientKeyResolver.Resolve(IPAddress.Parse("::ffff:1.2.3.4")).Should().Be("1.2.3.4");
    }

    [Fact]
    public void Resolve_WithIpv4_ReturnsIpv4()
    {
        ClientKeyResolver.Resolve(IPAddress.Parse("1.2.3.4")).Should().Be("1.2.3.4");
    }

    [Fact]
    public void Resolve_WithIpv6_ReturnsIpv6()
    {
        ClientKeyResolver.Resolve(IPAddress.Parse("2001:db8::1")).Should().Be("2001:db8::1");
    }
}
