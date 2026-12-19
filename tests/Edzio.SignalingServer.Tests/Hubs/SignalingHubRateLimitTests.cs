using Edzio.SignalingServer.Hubs;
using FluentAssertions;
using Microsoft.AspNetCore.Http.Connections;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.SignalR;
using Microsoft.AspNetCore.SignalR.Client;
using Xunit;

namespace Edzio.SignalingServer.Tests.Hubs;

/// <summary>
/// Runs the real hub in a test server with forwarded headers on.
/// xUnit makes a new instance for each test, so each test gets a new server and a new limiter.
/// </summary>
public sealed class SignalingHubRateLimitTests : IAsyncLifetime
{
    private const string BlockedIp = "203.0.113.5";
    private const string OtherIp = "198.51.100.7";
    private const int MaxWrongAttempts = 10;

    private readonly WebApplicationFactory<Program> _factory;
    private readonly List<HubConnection> _connections = new();

    public SignalingHubRateLimitTests()
    {
        _factory = new WebApplicationFactory<Program>()
            .WithWebHostBuilder(builder => builder.UseSetting("FORWARDEDHEADERS_ENABLED", "true"));
    }

    public Task InitializeAsync() => Task.CompletedTask;

    public async Task DisposeAsync()
    {
        try
        {
            foreach (var connection in _connections)
            {
                await connection.DisposeAsync();
            }
        }
        finally
        {
            await _factory.DisposeAsync();
        }
    }

    [Fact]
    public async Task JoinAsSender_EleventhWrongCodeFromOneIp_IsRefused()
    {
        var sender = await ConnectAsync(BlockedIp);

        for (var i = 0; i < MaxWrongAttempts; i++)
        {
            (await sender.InvokeAsync<bool>("JoinAsSender", "ZZZZZZ")).Should().BeFalse();
        }

        var act = () => sender.InvokeAsync<bool>("JoinAsSender", "ZZZZZZ");

        (await act.Should().ThrowAsync<HubException>())
            .Which.Message.Should().Contain(SignalingHub.TooManyAttemptsMessage);
    }

    [Fact]
    public async Task JoinAsSender_CorrectCodeFromAnotherIp_StillWorks()
    {
        var receiver = await ConnectAsync(null);
        var code = await receiver.InvokeAsync<string>("RegisterReceiver");
        await BlockAsync(BlockedIp, code);

        var sender = await ConnectAsync(OtherIp);

        (await sender.InvokeAsync<bool>("JoinAsSender", code)).Should().BeTrue();
    }

    [Fact]
    public async Task JoinAsSender_CorrectCodeFromBlockedIp_IsRefusedAndCodeStaysValid()
    {
        var receiver = await ConnectAsync(null);
        var code = await receiver.InvokeAsync<string>("RegisterReceiver");
        var blocked = await BlockAsync(BlockedIp, code);

        var act = () => blocked.InvokeAsync<bool>("JoinAsSender", code);
        (await act.Should().ThrowAsync<HubException>())
            .Which.Message.Should().Contain(SignalingHub.TooManyAttemptsMessage);

        var sender = await ConnectAsync(OtherIp);
        (await sender.InvokeAsync<bool>("JoinAsSender", code)).Should().BeTrue();
    }

    [Fact]
    public async Task JoinAsSender_CorrectCodeDoesNotCountAgainstIp()
    {
        var receiver = await ConnectAsync(null);
        var code = await receiver.InvokeAsync<string>("RegisterReceiver");
        var wrongCode = code == "ZZZZZZ" ? "YYYYYY" : "ZZZZZZ";
        var sender = await ConnectAsync(BlockedIp);

        for (var i = 0; i < MaxWrongAttempts - 1; i++)
        {
            (await sender.InvokeAsync<bool>("JoinAsSender", wrongCode)).Should().BeFalse();
        }

        (await sender.InvokeAsync<bool>("JoinAsSender", code)).Should().BeTrue();

        // The correct code is not counted, so this is the 10th wrong attempt and is still allowed.
        (await sender.InvokeAsync<bool>("JoinAsSender", wrongCode)).Should().BeFalse();
    }

    [Fact]
    public async Task JoinAsSender_ForgedLeftmostForwardedFor_DoesNotResetLimit()
    {
        await BlockAsync(BlockedIp, realCode: null);

        var forged = await ConnectAsync($"192.0.2.1, {BlockedIp}");
        var act = () => forged.InvokeAsync<bool>("JoinAsSender", "ZZZZZZ");

        (await act.Should().ThrowAsync<HubException>())
            .Which.Message.Should().Contain(SignalingHub.TooManyAttemptsMessage);
    }

    /// <summary>
    /// Sends the maximum number of wrong codes from <paramref name="ip"/> and returns that connection.
    /// </summary>
    private async Task<HubConnection> BlockAsync(string ip, string? realCode)
    {
        var wrongCode = realCode == "ZZZZZZ" ? "YYYYYY" : "ZZZZZZ";
        var connection = await ConnectAsync(ip);

        for (var i = 0; i < MaxWrongAttempts; i++)
        {
            (await connection.InvokeAsync<bool>("JoinAsSender", wrongCode)).Should().BeFalse();
        }

        return connection;
    }

    private async Task<HubConnection> ConnectAsync(string? forwardedFor)
    {
        var server = _factory.Server;
        var connection = new HubConnectionBuilder()
            .WithUrl(new Uri(server.BaseAddress, "/signaling"), options =>
            {
                options.Transports = HttpTransportType.LongPolling;
                options.HttpMessageHandlerFactory = _ => server.CreateHandler();
                if (forwardedFor is not null)
                {
                    options.Headers["X-Forwarded-For"] = forwardedFor;
                }
            })
            .Build();

        _connections.Add(connection);
        await connection.StartAsync();
        return connection;
    }
}
