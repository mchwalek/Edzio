using System.Net;
using FluentAssertions;
using Microsoft.AspNetCore.HttpOverrides;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using Xunit;

namespace Edzio.SignalingServer.Tests;

public class TrustedProxiesTests
{
    [Fact]
    public void CreateOptions_NothingConfigured_ReturnsNull()
    {
        var options = TrustedProxies.CreateOptions(Config());

        options.Should().BeNull();
    }

    [Fact]
    public void CreateOptions_OnlyBlankValues_ReturnsNull()
    {
        var options = TrustedProxies.CreateOptions(Config(proxies: " ", networks: ""));

        options.Should().BeNull();
    }

    [Fact]
    public void CreateOptions_KnownProxies_TrustsOnlyThoseAddresses()
    {
        var options = TrustedProxies.CreateOptions(Config(proxies: "10.0.0.1, 10.0.0.2"));

        options.Should().NotBeNull();
        options!.KnownProxies.Should().BeEquivalentTo(new[] { IPAddress.Parse("10.0.0.1"), IPAddress.Parse("10.0.0.2") });
        options.KnownIPNetworks.Should().BeEmpty();
        options.ForwardedHeaders.Should().Be(ForwardedHeaders.XForwardedFor);
        options.ForwardLimit.Should().Be(1);
    }

    [Fact]
    public void CreateOptions_KnownNetworks_TrustsOnlyThoseNetworks()
    {
        var options = TrustedProxies.CreateOptions(Config(networks: "100.100.0.0/17,10.0.0.0/8"));

        options.Should().NotBeNull();
        options!.KnownIPNetworks.Select(n => n.ToString())
            .Should().Equal("100.100.0.0/17", "10.0.0.0/8");
        options.KnownProxies.Should().BeEmpty();
    }

    [Theory]
    [InlineData("not-an-ip", null)]
    [InlineData(null, "10.0.0.0")]
    [InlineData(null, "10.0.0.0/33")]
    [InlineData(null, "not-a-network/8")]
    public void CreateOptions_InvalidEntry_Throws(string? proxies, string? networks)
    {
        var act = () => TrustedProxies.CreateOptions(Config(proxies, networks));

        act.Should().Throw<InvalidOperationException>()
            .Which.Message.Should().Contain(TrustedProxies.SectionName);
    }

    [Fact]
    public void Startup_WithInvalidKnownProxy_Fails()
    {
        using var factory = new WebApplicationFactory<Program>()
            .WithWebHostBuilder(builder =>
                builder.UseSetting($"{TrustedProxies.SectionName}:{TrustedProxies.KnownProxiesKey}", "not-an-ip"));

        var act = () => factory.Server;

        act.Should().Throw<InvalidOperationException>()
            .Which.Message.Should().Contain("not-an-ip");
    }

    private static IConfiguration Config(string? proxies = null, string? networks = null)
    {
        var values = new Dictionary<string, string?>();
        if (proxies is not null)
        {
            values[$"{TrustedProxies.SectionName}:{TrustedProxies.KnownProxiesKey}"] = proxies;
        }

        if (networks is not null)
        {
            values[$"{TrustedProxies.SectionName}:{TrustedProxies.KnownNetworksKey}"] = networks;
        }

        return new ConfigurationBuilder().AddInMemoryCollection(values).Build();
    }
}
