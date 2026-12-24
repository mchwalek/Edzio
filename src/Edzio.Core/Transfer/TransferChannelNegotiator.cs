using Edzio.Core.Lan;
using Edzio.Core.Signaling;
using Edzio.Core.WebRtc;
using Microsoft.Extensions.Logging;
using SIPSorcery.Net;

namespace Edzio.Core.Transfer;

/// <summary>
/// Chooses the best available <see cref="ITransferChannel"/> between two peers:
/// a LAN-direct TLS connection when both are on the same network (wire speed),
/// falling back to a WebRTC data channel otherwise.
/// </summary>
/// <remarks>
/// Negotiation rides on the existing signaling relay — the receiver advertises
/// its LAN endpoint through the ICE-candidate relay (the deployed signaling
/// server forwards strings blindly, so no server changes are needed), and the
/// sender decides the path: try TCP first, offer WebRTC only if that fails.
/// Ordering assumption: the receiver only advertises after PeerJoined, which
/// the server sends while the sender's JoinAsSender call is completing — so the
/// sender is always subscribed before the advertisement can arrive (verified
/// against SignalingHub.JoinAsSender; the relay round-trip through the server
/// dwarfs the sender's in-process subscribe).
/// </remarks>
public static class TransferChannelNegotiator
{
    /// <summary>How long the sender waits for a LAN endpoint advertisement before going straight to WebRTC.</summary>
    internal static readonly TimeSpan AdvertisementWait = TimeSpan.FromSeconds(2.5);

    /// <summary>How long the sender gives the LAN TCP connect + TLS + auth before falling back to WebRTC.</summary>
    internal static readonly TimeSpan LanConnectTimeout = TimeSpan.FromSeconds(2);

    /// <summary>
    /// Sender side: waits briefly for the receiver's LAN endpoint advertisement,
    /// attempts a LAN-direct connection, and falls back to a WebRTC offer if
    /// either step fails. Must be called after JoinAsSender has succeeded.
    /// </summary>
    public static async Task<ITransferChannel> ConnectAsSenderAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger = null,
        CancellationToken ct = default)
    {
        var advertisementTcs = new TaskCompletionSource<LanEndpointAdvertisement>(
            TaskCreationOptions.RunContinuationsAsynchronously);

        EventHandler<string> handler = (_, json) =>
        {
            if (LanDirect.TryParseAdvertisement(json) is { } ad)
                advertisementTcs.TrySetResult(ad);
        };
        signaling.IceCandidateReceived += handler;

        try
        {
            LanEndpointAdvertisement? ad = null;
            try
            {
                ad = await advertisementTcs.Task.WaitAsync(AdvertisementWait, ct);
            }
            catch (TimeoutException)
            {
                logger?.LogInformation("[Negotiator] No LAN endpoint advertised within {Wait}s — using WebRTC.",
                    AdvertisementWait.TotalSeconds);
            }

            if (ad is not null)
            {
                logger?.LogInformation("[Negotiator] LAN endpoint advertised (port {Port}, {Count} address(es)) — attempting direct TCP...",
                    ad.Port, ad.Addresses.Count);

                var lanChannel = await LanDirect.TryConnectAsync(ad, LanConnectTimeout,
                    log: msg => logger?.LogInformation("{Msg}", msg), ct: ct);
                if (lanChannel is not null)
                {
                    logger?.LogInformation("[Negotiator] LAN-direct channel established.");
                    return lanChannel;
                }

                logger?.LogInformation("[Negotiator] LAN-direct connection failed — falling back to WebRTC.");
            }
        }
        finally
        {
            signaling.IceCandidateReceived -= handler;
        }

        // Peers on different networks fall through to WebRTC, where a single SCTP
        // association is capped near 4380 bytes per RTT. Stripe across several.
        var webRtcChannel = new MultiWebRtcChannel(rtcConfig, signaling, WebRtcRole.Offerer, logger);
        try
        {
            await webRtcChannel.ConnectAsync(ct);
        }
        catch
        {
            await webRtcChannel.DisposeAsync();
            throw;
        }
        return webRtcChannel;
    }

    /// <summary>
    /// Receiver side: starts a LAN listener, advertises it via signaling, and
    /// simultaneously answers WebRTC — whichever path the sender chooses wins;
    /// the loser is torn down. Must be called after PeerJoined.
    /// </summary>
    public static async Task<ITransferChannel> ConnectAsReceiverAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger = null,
        CancellationToken ct = default)
    {
        Action<string> log = msg => logger?.LogInformation("{Msg}", msg);
        var listener = LanDirectListener.Start(log: log);
        var webRtcChannel = new MultiWebRtcChannel(rtcConfig, signaling, WebRtcRole.Answerer, logger);

        try
        {
            await signaling.SendIceCandidateAsync(LanDirect.SerializeAdvertisement(listener.Advertisement), ct);

            var channel = await RaceLanAndWebRtcAsync(
                async raceCt => await listener.AcceptAsync(raceCt, log),
                raceCt => ConnectAndOpenAsync(webRtcChannel, raceCt),
                logger,
                ct);

            // This method created webRtcChannel, so it disposes it when LAN won.
            if (!ReferenceEquals(channel, webRtcChannel))
                await webRtcChannel.DisposeAsync();
            return channel;
        }
        catch
        {
            await webRtcChannel.DisposeAsync();
            throw;
        }
        finally
        {
            listener.Dispose();
        }
    }

    /// <summary>
    /// Races the receiver's LAN accept against its WebRTC answer. The LAN leg only
    /// wins by producing an authenticated channel; if it ends any other way the
    /// WebRTC leg keeps running (the sender then falls back to WebRTC).
    /// Returns the opened WebRTC channel (the result of <paramref name="webRtcConnect"/>)
    /// when WebRTC won, otherwise the LAN channel. It disposes nothing: the creator of
    /// the WebRTC channel owns it and disposes it when the LAN channel won.
    /// </summary>
    internal static async Task<ITransferChannel> RaceLanAndWebRtcAsync(
        Func<CancellationToken, Task<ITransferChannel>> lanAccept,
        Func<CancellationToken, Task<ITransferChannel>> webRtcConnect,
        ILogger? logger,
        CancellationToken ct)
    {
        using var raceCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var lanTask = lanAccept(raceCts.Token);
        var webRtcTask = webRtcConnect(raceCts.Token);

        var first = await Task.WhenAny(lanTask, webRtcTask);

        if (first == lanTask)
        {
            if (lanTask.IsCompletedSuccessfully)
            {
                raceCts.Cancel(); // stop the WebRTC leg
                logger?.LogInformation("[Negotiator] Sender connected via LAN-direct TCP.");
                await AwaitIgnoringFailureAsync(webRtcTask);
                return lanTask.Result;
            }

            // A plain caller cancellation also ends the LAN leg; that is not a LAN failure.
            ct.ThrowIfCancellationRequested();

            // The LAN leg ended without an authenticated channel (the sender's LAN
            // attempt timed out or the accept failed). The sender now offers WebRTC,
            // so stay on that leg. The failure is logged, not hidden.
            logger?.LogWarning(lanTask.Exception?.GetBaseException(),
                "[Negotiator] LAN-direct leg ended without a connection ({Status}) - staying on WebRTC.",
                lanTask.Status);
            var opened = await webRtcTask; // propagates any real WebRTC failure
            logger?.LogInformation("[Negotiator] Sender chose WebRTC.");
            return opened;
        }

        raceCts.Cancel(); // stop the LAN leg
        logger?.LogInformation("[Negotiator] Sender chose WebRTC.");
        await AwaitIgnoringFailureAsync(lanTask);
        return await webRtcTask; // propagates any real WebRTC failure
    }

    /// <summary>
    /// Waits for a cancelled race leg to finish without rethrowing its failure, so
    /// disposal never races a still-running connect and no exception goes unobserved.
    /// </summary>
    private static Task AwaitIgnoringFailureAsync(Task task)
        => task.ContinueWith(static _ => { }, TaskScheduler.Default);
    private static async Task<ITransferChannel> ConnectAndOpenAsync(MultiWebRtcChannel channel, CancellationToken ct)
    {
        await channel.ConnectAsync(ct);
        await channel.WaitForOpenAsync(ct);
        return channel;
    }
}
