using Edzio.SignalingServer.Services;
using FluentAssertions;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Options;
using Xunit;

namespace Edzio.SignalingServer.Tests;

public class PairingRateLimitStartupTests
{
    [Theory]
    [InlineData("MaxWrongAttempts", "0")]
    [InlineData("MaxWrongAttempts", "-1")]
    [InlineData("Window", "00:00:00")]
    public void Startup_WithInvalidRateLimitSetting_Fails(string setting, string value)
    {
        using var factory = new WebApplicationFactory<Program>()
            .WithWebHostBuilder(builder =>
                builder.UseSetting($"{PairingRateLimitOptions.SectionName}:{setting}", value));

        var act = () => factory.Server;

        act.Should().Throw<OptionsValidationException>();
    }

    [Fact]
    public void Startup_WithDefaultSettings_Succeeds()
    {
        using var factory = new WebApplicationFactory<Program>();

        var act = () => factory.Server;

        act.Should().NotThrow();
    }
}
