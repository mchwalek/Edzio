using Edzio.Core.Lan;
using Edzio.Core.Tests.WebRtc;
using Edzio.Core.Transfer;
using Edzio.Core.WebRtc;
using FluentAssertions;
using SIPSorcery.Net;
using Xunit;

namespace Edzio.Core.Tests.Transfer;

public class TransferChannelNegotiatorTests
{
    // Timeout raised from 30000: the receiver now races 8 loopback WebRTC lanes
    // against the LAN accept instead of 1, which needs more wall-clock headroom
    // on slower/busier CI hosts. Do not reduce MultiWebRtcChannel's lane count to
    // make this pass faster.
    // On multi-NIC machines this test can also intermittently hang for an unrelated,
    // pre-existing reason: a race in LanDirect.ConnectFirstAsync/LanDirectListener.AcceptAsync
    // where the sender's chosen "winning" address can differ from whichever connection
    // the receiver's serial accept loop dequeues first. Out of scope here; tracked for follow-up.
    [Fact(Timeout = 120000)]
    public async Task BothSides_OnSameHost_EstablishLanDirectChannel()
    {
        var paired = new PairedFakeSignaling();
        var config = new RTCConfiguration();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(110));

        // Sender first: with the synchronous fakes, the receiver's advertisement
        // fires during its own startup, so the sender must already be subscribed.
        // (In production, ordering is guaranteed by the signaling round-trip —
        // see the remarks on TransferChannelNegotiator.)
        var senderTask = TransferChannelNegotiator.ConnectAsSenderAsync(
            config, paired.Offerer, ct: cts.Token);
        await Task.Delay(100, cts.Token);
        var receiverTask = TransferChannelNegotiator.ConnectAsReceiverAsync(
            config, paired.Answerer, ct: cts.Token);

        await using var sender = await senderTask;
        await using var receiver = await receiverTask;

        sender.Should().BeOfType<TcpTransferChannel>();
        receiver.Should().BeOfType<TcpTransferChannel>();

        var payload = new byte[100_000];
        new Random(3).NextBytes(payload);
        await sender.SendAsync(payload, cts.Token);
        (await receiver.ReceiveAsync(cts.Token)).Should().Equal(payload);
    }

    [Fact(Timeout = 60000)]
    public async Task LanUnavailable_BothSidesFallBackToWebRtc()
    {
        var paired = new PairedFakeSignaling();

        // Drop LAN endpoint advertisements in the relay: the sender never learns
        // the receiver's endpoint and must fall back to a WebRTC offer.
        paired.SuppressIce = json => json.Contains(LanDirect.AdvertisementJsonKey, StringComparison.Ordinal);

        var config = new RTCConfiguration(); // host candidates only — loopback ICE
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(50));

        var senderTask = TransferChannelNegotiator.ConnectAsSenderAsync(
            config, paired.Offerer, ct: cts.Token);
        await Task.Delay(100, cts.Token);
        var receiverTask = TransferChannelNegotiator.ConnectAsReceiverAsync(
            config, paired.Answerer, ct: cts.Token);

        await using var sender = await senderTask;
        await using var receiver = await receiverTask;

        sender.Should().BeOfType<MultiWebRtcChannel>();
        receiver.Should().BeOfType<MultiWebRtcChannel>();

        var payload = new byte[10_000];
        new Random(3).NextBytes(payload);
        await sender.SendAsync(payload, cts.Token);
        (await receiver.ReceiveAsync(cts.Token)).Should().Equal(payload);
    }

    // Regression for #32: a LAN leg that ends without an authenticated channel
    // (here: it faults, as the receiver's accept did in the VM round trip) must
    // not win the race. The receiver has to stay on the WebRTC leg.
    [Theory(Timeout = 10000)]
    [InlineData(false)]
    [InlineData(true)]
    public async Task Race_WhenLanLegFailsBeforeWebRtcOpens_WebRtcWins(bool lanCancelled)
    {
        var webRtc = new StubChannel();
        var lanFailed = new TaskCompletionSource<ITransferChannel>();
        var webRtcOpen = new TaskCompletionSource();
        var raceTask = TransferChannelNegotiator.RaceLanAndWebRtcAsync(
            _ => lanFailed.Task, webRtc, _ => webRtcOpen.Task, logger: null, CancellationToken.None);

        if (lanCancelled) lanFailed.SetCanceled(); else lanFailed.SetException(new IOException("handshake failed"));
        await Task.Delay(200); // the old code decided the race right here
        raceTask.IsCompleted.Should().BeFalse("a failed LAN leg must not end the negotiation");

        webRtcOpen.SetResult();
        var (channel, lanWon) = await raceTask;
        channel.Should().BeSameAs(webRtc);
        lanWon.Should().BeFalse();
        webRtc.Disposed.Should().BeFalse();
    }

    [Fact(Timeout = 10000)]
    public async Task Race_WhenLanLegAuthenticates_ReportsLanWinAndDoesNotDisposeWebRtc()
    {
        var webRtc = new StubChannel();
        var lan = new StubChannel();
        var (channel, lanWon) = await TransferChannelNegotiator.RaceLanAndWebRtcAsync(
            _ => Task.FromResult<ITransferChannel>(lan), webRtc,
            ct => Task.Delay(Timeout.Infinite, ct), logger: null, CancellationToken.None);

        channel.Should().BeSameAs(lan);
        lanWon.Should().BeTrue();
        webRtc.Disposed.Should().BeFalse("the race does not own the WebRTC channel; its creator disposes it");
    }

    [Fact(Timeout = 10000)]
    public async Task Race_WhenBothLegsFail_ThrowsTheWebRtcFailure()
    {
        var webRtc = new StubChannel();
        var act = () => TransferChannelNegotiator.RaceLanAndWebRtcAsync(
            _ => Task.FromException<ITransferChannel>(new IOException("lan")), webRtc,
            _ => Task.FromException(new InvalidOperationException("webrtc")), logger: null, CancellationToken.None);

        await act.Should().ThrowAsync<InvalidOperationException>().WithMessage("webrtc");
        webRtc.Disposed.Should().BeFalse();
    }

    [Fact(Timeout = 10000)]
    public async Task Race_WhenCallerCancels_ThrowsWithoutLanFailureWarning()
    {
        var logger = new CapturingLogger();
        using var callerCts = new CancellationTokenSource();
        var raceTask = TransferChannelNegotiator.RaceLanAndWebRtcAsync(
            ct => Task.Delay(Timeout.Infinite, ct).ContinueWith<ITransferChannel>(_ => null!, TaskContinuationOptions.OnlyOnRanToCompletion),
            new StubChannel(),
            ct => Task.Delay(Timeout.Infinite, ct),
            logger, callerCts.Token);

        callerCts.Cancel();

        await ((Func<Task>)(() => raceTask)).Should().ThrowAsync<OperationCanceledException>();
        logger.Warnings.Should().BeEmpty("a plain caller cancellation is not a LAN failure");
    }

    private sealed class CapturingLogger : Microsoft.Extensions.Logging.ILogger
    {
        public List<string> Warnings { get; } = new();
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(Microsoft.Extensions.Logging.LogLevel logLevel) => true;
        public void Log<TState>(Microsoft.Extensions.Logging.LogLevel logLevel, Microsoft.Extensions.Logging.EventId eventId,
            TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        {
            if (logLevel >= Microsoft.Extensions.Logging.LogLevel.Warning) Warnings.Add(formatter(state, exception));
        }
    }
    private sealed class StubChannel : ITransferChannel
    {
        public bool Disposed { get; private set; }
        public Task SendAsync(byte[] data, CancellationToken ct = default) => Task.CompletedTask;
        public Task<byte[]> ReceiveAsync(CancellationToken ct = default) => Task.FromResult(Array.Empty<byte>());
        public Task WaitForOpenAsync(CancellationToken ct = default) => Task.CompletedTask;
        public Task FlushAsync(CancellationToken ct = default) => Task.CompletedTask;
        public ValueTask DisposeAsync() { Disposed = true; return ValueTask.CompletedTask; }
    }
    [Fact(Timeout = 30000)]
    public async Task SctpBurstPeriodPatch_AppliesOnConnectedPeerConnection()
    {
        // Verifies the reflection walk in WebRtcChannel.TryReduceSctpBurstPeriod
        // still finds SIPSorcery's internals — this test failing after a package
        // bump means the walk needs updating for the new version.
        var paired = new PairedFakeSignaling();
        var config = new RTCConfiguration();
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(25));

        await using var offerer = new WebRtcChannel(config, paired.Offerer, WebRtcRole.Offerer);
        await using var answerer = new WebRtcChannel(config, paired.Answerer, WebRtcRole.Answerer);

        var answererConnect = answerer.ConnectAsync(cts.Token);
        var offererConnect = offerer.ConnectAsync(cts.Token);
        await Task.WhenAll(offererConnect, answererConnect);
        await Task.WhenAll(offerer.WaitForOpenAsync(cts.Token), answerer.WaitForOpenAsync(cts.Token));

        var pcField = typeof(WebRtcChannel).GetField("_pc",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!;
        var pc = (RTCPeerConnection)pcField.GetValue(offerer)!;

        WebRtcChannel.TryReduceSctpBurstPeriod(pc).Should().BeTrue(
            "the reflection walk must locate SctpDataSender._burstPeriodMilliseconds in the current SIPSorcery version");
    }
}
