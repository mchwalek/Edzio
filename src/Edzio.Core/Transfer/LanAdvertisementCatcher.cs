using Edzio.Core.Lan;
using Edzio.Core.Signaling;

namespace Edzio.Core.Transfer;

/// <summary>
/// Keeps the first LAN endpoint advertisement that the receiver sends over signaling.
/// Create it before <see cref="ISignalingClient.JoinAsSenderAsync"/>. The receiver can
/// send its advertisement a few milliseconds after the join, before the sender calls
/// <see cref="TransferChannelNegotiator"/>. A late subscriber would miss it and use WebRTC.
/// </summary>
public sealed class LanAdvertisementCatcher : IDisposable
{
    private readonly ISignalingClient _signaling;
    private readonly EventHandler<string> _handler;
    private readonly TaskCompletionSource<LanEndpointAdvertisement> _advertisement =
        new(TaskCreationOptions.RunContinuationsAsynchronously);

    /// <summary>Subscribes to the ICE candidate events of <paramref name="signaling"/>.</summary>
    /// <param name="signaling">The signaling client of the sender.</param>
    public LanAdvertisementCatcher(ISignalingClient signaling)
    {
        _signaling = signaling ?? throw new ArgumentNullException(nameof(signaling));
        _handler = (_, json) =>
        {
            if (LanDirect.TryParseAdvertisement(json) is { } ad)
                _advertisement.TrySetResult(ad);
        };
        _signaling.IceCandidateReceived += _handler;
    }

    /// <summary>Completes when the first advertisement arrives. Completed already when it arrived before this call.</summary>
    public Task<LanEndpointAdvertisement> Advertisement => _advertisement.Task;

    /// <summary>Unsubscribes from the signaling client.</summary>
    public void Dispose() => _signaling.IceCandidateReceived -= _handler;
}
