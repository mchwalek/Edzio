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
///
/// Transport options: the overloads with a <see cref="TransferPathOptions"/> parameter
/// can disable one leg. The app uses the overloads without it, which allow both legs.
/// With LAN-direct disabled, the sender does not connect to the advertised endpoint.
/// It still waits up to <see cref="AdvertisementWait"/> for the advertisement, because
/// the receiver sends it only after it subscribes to WebRTC offers. Signaling drops an
/// offer that nobody is subscribed to. If no advertisement arrives (for example, from
/// a WebRTC-only receiver), the sender offers when the wait ends.
/// With WebRTC disabled, a failed LAN-direct attempt throws <see cref="TransferException"/>.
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
    /// <param name="rtcConfig">The WebRTC configuration (ICE servers).</param>
    /// <param name="signaling">The connected signaling client.</param>
    /// <param name="logger">An optional logger.</param>
    /// <param name="ct">A token that cancels the negotiation.</param>
    public static Task<ITransferChannel> ConnectAsSenderAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger = null,
        CancellationToken ct = default)
        => ConnectAsSenderAsync(rtcConfig, signaling, logger, paths: null, earlyAdvertisement: null, ct);

    /// <summary>
    /// Sender side, with a choice of transport legs. With <paramref name="paths"/> null,
    /// this method does the same as the overload without <paramref name="paths"/>.
    /// </summary>
    /// <param name="rtcConfig">The WebRTC configuration (ICE servers).</param>
    /// <param name="signaling">The connected signaling client.</param>
    /// <param name="logger">An optional logger. Can be null.</param>
    /// <param name="paths">
    /// The transport legs to use. Null means <see cref="TransferPathOptions.Default"/>.
    /// When LAN-direct is disabled, the sender does not connect to the advertised LAN endpoint.
    /// It still waits up to 2.5 s for the advertisement as a signal that the receiver is ready,
    /// then sends the WebRTC offer. If no advertisement arrives, it sends the offer after the wait.
    /// When WebRTC is disabled and LAN-direct fails, the sender throws <see cref="TransferException"/>.
    /// </param>
    /// <param name="ct">A token that cancels the negotiation.</param>
    /// <exception cref="ArgumentException">Both legs in <paramref name="paths"/> are disabled.</exception>
    public static Task<ITransferChannel> ConnectAsSenderAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger,
        TransferPathOptions? paths,
        CancellationToken ct = default)
        => ConnectAsSenderAsync(rtcConfig, signaling, logger, paths, earlyAdvertisement: null, ct);

    /// <summary>
    /// Sender side, with a choice of transport legs and a catcher that was created before
    /// JoinAsSender. The catcher keeps an advertisement that arrives before this method
    /// subscribes. Without it, a slow start of the sender (for example a cold JIT) can miss
    /// the advertisement and the sender falls back to WebRTC.
    /// </summary>
    /// <param name="rtcConfig">The WebRTC configuration (ICE servers).</param>
    /// <param name="signaling">The connected signaling client.</param>
    /// <param name="logger">An optional logger. Can be null.</param>
    /// <param name="paths">The transport legs to use. Null means <see cref="TransferPathOptions.Default"/>.</param>
    /// <param name="earlyAdvertisement">A catcher on <paramref name="signaling"/>. Can be null.</param>
    /// <param name="ct">A token that cancels the negotiation.</param>
    /// <exception cref="ArgumentException">Both legs in <paramref name="paths"/> are disabled.</exception>
    public static async Task<ITransferChannel> ConnectAsSenderAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger,
        TransferPathOptions? paths,
        LanAdvertisementCatcher? earlyAdvertisement,
        CancellationToken ct = default)
    {
        paths = ValidatePaths(paths);

        if (paths.AllowLanDirect)
        {
            var lanChannel = await TryLanDirectAsSenderAsync(signaling, logger, paths.AllowWebRtc, earlyAdvertisement, ct);
            if (lanChannel is not null)
                return lanChannel;
        }
        else
        {
            // No check for AllowWebRtc here: ValidatePaths throws when both legs are off, so it is true.
            logger?.LogInformation("[Negotiator] LAN-direct disabled by options — using WebRTC.");
            await WaitForReceiverReadyAsync(signaling, logger, earlyAdvertisement, ct);
        }

        if (!paths.AllowWebRtc)
            throw new TransferException("LAN-direct connection failed and WebRTC is disabled by options.");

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
    /// Waits up to <see cref="AdvertisementWait"/> for the receiver's LAN endpoint advertisement
    /// and ignores its content. The receiver sends the advertisement after it subscribes to
    /// WebRTC offers, so the advertisement shows that the receiver is ready.
    /// An offer sent before the receiver subscribes is lost.
    /// </summary>
    private static async Task WaitForReceiverReadyAsync(
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger,
        LanAdvertisementCatcher? early,
        CancellationToken ct)
    {
        var readyTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        EventHandler<string> handler = (_, json) =>
        {
            if (LanDirect.TryParseAdvertisement(json) is not null)
                readyTcs.TrySetResult();
        };
        signaling.IceCandidateReceived += handler;
        early?.Advertisement.ContinueWith(_ => readyTcs.TrySetResult(), TaskContinuationOptions.OnlyOnRanToCompletion);

        try
        {
            await readyTcs.Task.WaitAsync(AdvertisementWait, ct);
            logger?.LogInformation("[Negotiator] Receiver readiness signal arrived — ignoring its LAN endpoint and offering WebRTC.");
        }
        catch (TimeoutException)
        {
            logger?.LogInformation("[Negotiator] No receiver readiness signal within {Wait}s — offering WebRTC anyway.",
                AdvertisementWait.TotalSeconds);
        }
        finally
        {
            signaling.IceCandidateReceived -= handler;
        }
    }

    /// <summary>
    /// Waits for the receiver's LAN endpoint advertisement and tries a LAN-direct connection.
    /// Returns null when no advertisement arrives or the connection fails.
    /// <paramref name="webRtcAllowed"/> selects the log text for a failure. It does not change what the method does.
    /// </summary>
    private static async Task<ITransferChannel?> TryLanDirectAsSenderAsync(
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger,
        bool webRtcAllowed,
        LanAdvertisementCatcher? early,
        CancellationToken ct)
    {
        var advertisementTcs = new TaskCompletionSource<LanEndpointAdvertisement>(
            TaskCreationOptions.RunContinuationsAsynchronously);

        EventHandler<string> handler = (_, json) =>
        {
            if (LanDirect.TryParseAdvertisement(json) is { } ad)
                advertisementTcs.TrySetResult(ad);
        };
        signaling.IceCandidateReceived += handler;
        early?.Advertisement.ContinueWith(
            task => advertisementTcs.TrySetResult(task.Result), TaskContinuationOptions.OnlyOnRanToCompletion);

        try
        {
            LanEndpointAdvertisement? ad = null;
            try
            {
                ad = await advertisementTcs.Task.WaitAsync(AdvertisementWait, ct);
            }
            catch (TimeoutException)
            {
                if (webRtcAllowed)
                    logger?.LogInformation("[Negotiator] No LAN endpoint advertised within {Wait}s — using WebRTC.",
                        AdvertisementWait.TotalSeconds);
                else
                    logger?.LogInformation("[Negotiator] No LAN endpoint advertised within {Wait}s — WebRTC is disabled by options, so the connection fails.",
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

                if (webRtcAllowed)
                    logger?.LogInformation("[Negotiator] LAN-direct connection failed — falling back to WebRTC.");
                else
                    logger?.LogInformation("[Negotiator] LAN-direct connection failed — WebRTC is disabled by options, so the connection fails.");
            }
        }
        finally
        {
            signaling.IceCandidateReceived -= handler;
        }

        return null;
    }

    /// <summary>
    /// Receiver side: starts a LAN listener, advertises it via signaling, and
    /// simultaneously answers WebRTC — whichever path the sender chooses wins;
    /// the loser is torn down. Must be called after PeerJoined.
    /// </summary>
    /// <param name="rtcConfig">The WebRTC configuration (ICE servers).</param>
    /// <param name="signaling">The connected signaling client.</param>
    /// <param name="logger">An optional logger.</param>
    /// <param name="ct">A token that cancels the negotiation.</param>
    public static Task<ITransferChannel> ConnectAsReceiverAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger = null,
        CancellationToken ct = default)
        => ConnectAsReceiverAsync(rtcConfig, signaling, logger, paths: null, ct);

    /// <summary>
    /// Receiver side, with a choice of transport legs. With <paramref name="paths"/> null,
    /// this method does the same as the overload without <paramref name="paths"/>.
    /// </summary>
    /// <param name="rtcConfig">The WebRTC configuration (ICE servers).</param>
    /// <param name="signaling">The connected signaling client.</param>
    /// <param name="logger">An optional logger. Can be null.</param>
    /// <param name="paths">
    /// The transport legs to use. Null means <see cref="TransferPathOptions.Default"/>.
    /// When LAN-direct is disabled, the receiver does not start a listener and does not advertise.
    /// When WebRTC is disabled, the receiver only accepts a LAN-direct connection.
    /// It has no timeout of its own: it waits until a sender connects or <paramref name="ct"/> is cancelled.
    /// Pass a token with a deadline.
    /// </param>
    /// <param name="ct">A token that cancels the negotiation.</param>
    /// <exception cref="ArgumentException">Both legs in <paramref name="paths"/> are disabled.</exception>
    public static async Task<ITransferChannel> ConnectAsReceiverAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger,
        TransferPathOptions? paths,
        CancellationToken ct = default)
    {
        paths = ValidatePaths(paths);
        Action<string> log = msg => logger?.LogInformation("{Msg}", msg);

        if (!paths.AllowLanDirect)
        {
            logger?.LogInformation("[Negotiator] LAN-direct disabled by options — answering WebRTC only.");
            return await ConnectWebRtcOnlyAsReceiverAsync(rtcConfig, signaling, logger, ct);
        }

        if (!paths.AllowWebRtc)
        {
            logger?.LogInformation("[Negotiator] WebRTC disabled by options — accepting LAN-direct only.");
            return await AcceptLanDirectOnlyAsync(signaling, log, logger, ct);
        }

        return await RaceLanDirectAndWebRtcAsync(rtcConfig, signaling, logger, log, ct);
    }

    /// <summary>
    /// Starts a LAN listener and a WebRTC answerer, and returns the channel that opens first.
    /// This is the default receiver behavior.
    /// </summary>
    private static async Task<ITransferChannel> RaceLanDirectAndWebRtcAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger,
        Action<string> log,
        CancellationToken ct)
    {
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

    /// <summary>Answers WebRTC only. Starts no LAN listener and sends no advertisement.</summary>
    private static async Task<ITransferChannel> ConnectWebRtcOnlyAsReceiverAsync(
        RTCConfiguration rtcConfig,
        ISignalingClient signaling,
        ILogger<WebRtcChannel>? logger,
        CancellationToken ct)
    {
        var webRtcChannel = new MultiWebRtcChannel(rtcConfig, signaling, WebRtcRole.Answerer, logger);
        try
        {
            await ConnectAndOpenAsync(webRtcChannel, ct);
        }
        catch
        {
            await webRtcChannel.DisposeAsync();
            throw;
        }

        logger?.LogInformation("[Negotiator] Sender chose WebRTC.");
        return webRtcChannel;
    }

    /// <summary>Starts a LAN listener, advertises it, and accepts only a LAN-direct connection.</summary>
    private static async Task<ITransferChannel> AcceptLanDirectOnlyAsync(
        ISignalingClient signaling,
        Action<string> log,
        ILogger<WebRtcChannel>? logger,
        CancellationToken ct)
    {
        using var listener = LanDirectListener.Start(log: log);
        await signaling.SendIceCandidateAsync(LanDirect.SerializeAdvertisement(listener.Advertisement), ct);

        var channel = await listener.AcceptAsync(ct, log);
        logger?.LogInformation("[Negotiator] Sender connected via LAN-direct TCP.");
        return channel;
    }

    /// <summary>Returns <see cref="TransferPathOptions.Default"/> for null. Throws when both legs are disabled.</summary>
    private static TransferPathOptions ValidatePaths(TransferPathOptions? paths)
    {
        paths ??= TransferPathOptions.Default;
        if (!paths.AllowLanDirect && !paths.AllowWebRtc)
            throw new ArgumentException("At least one transport leg must be allowed.", nameof(paths));
        return paths;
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
