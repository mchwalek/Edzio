using Edzio.Core.Lan;
using Edzio.Core.Tests.WebRtc;
using Edzio.Core.Transfer;
using Edzio.Core.WebRtc;
using FluentAssertions;
using Microsoft.Extensions.Logging;
using SIPSorcery.Net;
using Xunit;

namespace Edzio.Core.Tests.Transfer;

public class LanAdvertisementCatcherTests
{
    // A closed loopback port: the LAN connect fails fast, so the test needs no real receiver.
    private static string ClosedPortAdvertisementJson() => LanDirect.SerializeAdvertisement(
        new LanEndpointAdvertisement(new[] { "127.0.0.1" }, 1, Convert.ToBase64String(new byte[32]), new string('0', 64)));

    private sealed class CapturingLogger : ILogger<WebRtcChannel>
    {
        public List<string> Messages { get; } = new();
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => true;
        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception,
            Func<TState, Exception?, string> formatter) => Messages.Add(formatter(state, exception));
    }

    [Fact]
    public async Task Advertisement_ArrivingBeforeTheNegotiatorStarts_IsKept()
    {
        var paired = new PairedFakeSignaling();
        using var catcher = new LanAdvertisementCatcher(paired.Offerer);

        paired.Offerer.SimulateIceCandidateReceived(ClosedPortAdvertisementJson());

        catcher.Advertisement.IsCompletedSuccessfully.Should().BeTrue();
        (await catcher.Advertisement).Port.Should().Be(1);
    }

    [Fact]
    public void Dispose_StopsListening()
    {
        // Checks that Dispose unsubscribes from the signaling event, so a late advertisement is ignored.
        var paired = new PairedFakeSignaling();
        var catcher = new LanAdvertisementCatcher(paired.Offerer);
        catcher.Dispose();

        paired.Offerer.SimulateIceCandidateReceived(ClosedPortAdvertisementJson());

        catcher.Advertisement.IsCompleted.Should().BeFalse();
    }

    [Fact(Timeout = 30000)]
    public async Task Negotiator_WithCatcher_TriesLanForAnAdvertisementThatArrivedEarly()
    {
        var paired = new PairedFakeSignaling();
        var logger = new CapturingLogger();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(25));
        using var catcher = new LanAdvertisementCatcher(paired.Offerer);
        paired.Offerer.SimulateIceCandidateReceived(ClosedPortAdvertisementJson());

        var act = () => TransferChannelNegotiator.ConnectAsSenderAsync(
            new RTCConfiguration(), paired.Offerer, logger, TransferPathOptions.LanDirectOnly, catcher, cts.Token);

        await act.Should().ThrowAsync<TransferException>();
        logger.Messages.Should().Contain(m => m.Contains("attempting direct TCP"));
        logger.Messages.Should().NotContain(m => m.Contains("No LAN endpoint advertised"));
    }

    [Fact(Timeout = 30000)]
    public async Task Negotiator_WithoutCatcher_MissesAnAdvertisementThatArrivedEarly()
    {
        var paired = new PairedFakeSignaling();
        var logger = new CapturingLogger();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(25));
        paired.Offerer.SimulateIceCandidateReceived(ClosedPortAdvertisementJson());

        var act = () => TransferChannelNegotiator.ConnectAsSenderAsync(
            new RTCConfiguration(), paired.Offerer, logger, TransferPathOptions.LanDirectOnly, ct: cts.Token);

        await act.Should().ThrowAsync<TransferException>();
        logger.Messages.Should().Contain(m => m.Contains("No LAN endpoint advertised"));
    }
}
