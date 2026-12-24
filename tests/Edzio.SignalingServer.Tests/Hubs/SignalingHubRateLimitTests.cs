using System.Net;
using Edzio.SignalingServer.Hubs;
using FluentAssertions;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http.Connections;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.SignalR;
using Microsoft.AspNetCore.SignalR.Client;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Edzio.SignalingServer.Tests.Hubs;

/// <summary>
/// Runs the real hub in a test server that trusts one proxy address (<see cref="ProxyIp"/>).
/// A test-only middleware sets the socket address of each request.
/// xUnit makes a new instance for each test, so each test gets a new server and a new limiter.
/// </summary>
public sealed class SignalingHubRateLimitTests : IAsyncLifetime
{
    private const string BlockedIp = "203.0.113.5";
    private const string OtherIp = "198.51.100.7";
    private const string ProxyIp = "10.0.0.1";
    private const string UntrustedSocketIp = "192.0.2.50";
    private const string SocketIpHeader = "X-Test-Socket-Ip";
    private const int MaxWrongAttempts = 10;

    private readonly WebApplicationFactory<Program> _factory;
    private readonly List<HubConnection> _connections = new();

    public SignalingHubRateLimitTests()
    {
        _factory = new WebApplicationFactory<Program>()
            .WithWebHostBuilder(builder =>
            {
                builder.UseSetting($"{TrustedProxies.SectionName}:{TrustedProxies.KnownProxiesKey}", ProxyIp);
                builder.ConfigureServices(services =>
                    services.AddSingleton<IStartupFilter, SocketIpStartupFilter>());
            });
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

        // The text gives no hint about the window, so it stays true when the window changes.
        (await act.Should().ThrowAsync<HubException>())
            .Which.Message.Should().EndWith("Too many wrong codes. Try again later.");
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

    [Fact]
    public async Task JoinAsSender_ForwardedForFromTrustedProxy_IsLimitedByHeaderIp()
    {
        await BlockAsync(BlockedIp, realCode: null);

        var other = await ConnectAsync(OtherIp);

        (await other.InvokeAsync<bool>("JoinAsSender", "ZZZZZZ")).Should().BeFalse();
    }

    [Fact]
    public async Task JoinAsSender_ForwardedForFromIpv4MappedProxyAddress_IsLimitedByHeaderIp()
    {
        await BlockAsync(BlockedIp, realCode: null);

        var other = await ConnectAsync(OtherIp, socketIp: $"::ffff:{ProxyIp}");

        (await other.InvokeAsync<bool>("JoinAsSender", "ZZZZZZ")).Should().BeFalse();
    }

    [Fact]
    public async Task JoinAsSender_ForwardedForFromUntrustedSocket_IsLimitedBySocketIp()
    {
        var first = await ConnectAsync(BlockedIp, UntrustedSocketIp);
        for (var i = 0; i < MaxWrongAttempts; i++)
        {
            (await first.InvokeAsync<bool>("JoinAsSender", "ZZZZZZ")).Should().BeFalse();
        }

        // A new header value does not give a direct caller a new limit.
        var second = await ConnectAsync(OtherIp, UntrustedSocketIp);
        var act = () => second.InvokeAsync<bool>("JoinAsSender", "ZZZZZZ");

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

    /// <summary>
    /// Connects to the hub. Each request comes from <paramref name="socketIp"/> and carries
    /// <paramref name="forwardedFor"/> as <c>X-Forwarded-For</c> when it is not <c>null</c>.
    /// </summary>
    private async Task<HubConnection> ConnectAsync(string? forwardedFor, string socketIp = ProxyIp)
    {
        var server = _factory.Server;
        var connection = new HubConnectionBuilder()
            .WithUrl(new Uri(server.BaseAddress, "/signaling"), options =>
            {
                options.Transports = HttpTransportType.LongPolling;
                options.HttpMessageHandlerFactory = _ => server.CreateHandler();
                options.Headers[SocketIpHeader] = socketIp;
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

    /// <summary>
    /// Sets the socket address of each request from the <see cref="SocketIpHeader"/> header.
    /// The test server has no real socket, so this stands in for the TCP peer address.
    /// It runs before the application pipeline, so before the forwarded headers middleware.
    /// </summary>
    private sealed class SocketIpStartupFilter : IStartupFilter
    {
        public Action<IApplicationBuilder> Configure(Action<IApplicationBuilder> next) => app =>
        {
            app.Use((context, nextMiddleware) =>
            {
                if (context.Request.Headers.TryGetValue(SocketIpHeader, out var value))
                {
                    context.Connection.RemoteIpAddress = IPAddress.Parse(value.ToString());
                }

                return nextMiddleware(context);
            });
            next(app);
        };
    }
}
