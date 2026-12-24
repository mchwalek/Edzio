using System.Collections.Concurrent;
using Edzio.SignalingServer.Services;
using Microsoft.AspNetCore.SignalR;

namespace Edzio.SignalingServer.Hubs;

/// <summary>
/// Pairs a sender with a receiver by a code, and relays WebRTC signaling messages between them.
/// </summary>
public class SignalingHub : Hub
{
    /// <summary>
    /// The error text that a sender gets when it sends too many wrong codes.
    /// </summary>
    public const string TooManyAttemptsMessage = "Too many wrong codes. Try again later.";

    // connectionId -> partnerConnectionId, stored in both directions
    private static readonly ConcurrentDictionary<string, string> _partners = new();

    private readonly IPairingCodeService _pairingCodeService;
    private readonly IJoinAttemptLimiter _joinAttemptLimiter;

    /// <summary>
    /// Creates the hub.
    /// </summary>
    /// <param name="pairingCodeService">The store of pairing codes.</param>
    /// <param name="joinAttemptLimiter">The limit on wrong codes from one client IP.</param>
    public SignalingHub(IPairingCodeService pairingCodeService, IJoinAttemptLimiter joinAttemptLimiter)
    {
        _pairingCodeService = pairingCodeService;
        _joinAttemptLimiter = joinAttemptLimiter;
    }

    public string RegisterReceiver()
    {
        return _pairingCodeService.GenerateCode(Context.ConnectionId);
    }

    /// <summary>
    /// Pairs the caller as the sender with the receiver that owns <paramref name="code"/>.
    /// </summary>
    /// <param name="code">The pairing code that the receiver shows.</param>
    /// <returns><c>true</c> if the code is valid. <c>false</c> if the code is wrong or expired.</returns>
    /// <exception cref="HubException">
    /// The client IP has too many wrong codes in the window. The hub does not check the code.
    /// </exception>
    public async Task<bool> JoinAsSender(string code)
    {
        var clientKey = ClientKeyResolver.Resolve(Context.GetHttpContext()?.Connection.RemoteIpAddress);
        var senderConnectionId = Context.ConnectionId;
        string? receiverConnectionId = null;

        var outcome = _joinAttemptLimiter.Attempt(
            clientKey,
            () => _pairingCodeService.TryJoin(code, senderConnectionId, out receiverConnectionId)
                && receiverConnectionId is not null);

        if (outcome == JoinAttemptOutcome.Refused)
        {
            throw new HubException(TooManyAttemptsMessage);
        }

        if (outcome != JoinAttemptOutcome.Joined || receiverConnectionId is null)
        {
            return false;
        }

        // Register partner mapping both ways
        _partners[senderConnectionId] = receiverConnectionId;
        _partners[receiverConnectionId] = senderConnectionId;

        await Clients.Client(receiverConnectionId).SendAsync("PeerJoined");
        return true;
    }

    public async Task SendOffer(string sdp)
    {
        if (_partners.TryGetValue(Context.ConnectionId, out var partner))
        {
            await Clients.Client(partner).SendAsync("OfferReceived", sdp);
        }
    }

    public async Task SendAnswer(string sdp)
    {
        if (_partners.TryGetValue(Context.ConnectionId, out var partner))
        {
            await Clients.Client(partner).SendAsync("AnswerReceived", sdp);
        }
    }

    public async Task SendIceCandidate(string candidateJson)
    {
        if (_partners.TryGetValue(Context.ConnectionId, out var partner))
        {
            await Clients.Client(partner).SendAsync("IceCandidateReceived", candidateJson);
        }
    }

    public override async Task OnDisconnectedAsync(Exception? exception)
    {
        _pairingCodeService.RemoveConnection(Context.ConnectionId);

        if (_partners.TryRemove(Context.ConnectionId, out var partner))
        {
            // Remove the reverse mapping too
            _partners.TryRemove(partner, out _);
            await Clients.Client(partner).SendAsync("PeerDisconnected");
        }

        await base.OnDisconnectedAsync(exception);
    }
}
