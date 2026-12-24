namespace Edzio.Core.Transfer;

/// <summary>
/// Selects the transport legs that <see cref="TransferChannelNegotiator"/> can use.
/// The default allows both legs.
/// </summary>
/// <param name="AllowLanDirect">When true, the negotiator can use a LAN-direct TLS connection.</param>
/// <param name="AllowWebRtc">When true, the negotiator can use a WebRTC data channel.</param>
public sealed record TransferPathOptions(bool AllowLanDirect = true, bool AllowWebRtc = true)
{
    /// <summary>Allows LAN-direct and WebRTC. The app uses this behavior.</summary>
    public static TransferPathOptions Default { get; } = new();

    /// <summary>Allows only LAN-direct. The negotiator does not use WebRTC.</summary>
    public static TransferPathOptions LanDirectOnly { get; } = new(AllowLanDirect: true, AllowWebRtc: false);

    /// <summary>Allows only WebRTC. The negotiator does not use LAN-direct.</summary>
    public static TransferPathOptions WebRtcOnly { get; } = new(AllowLanDirect: false, AllowWebRtc: true);
}
