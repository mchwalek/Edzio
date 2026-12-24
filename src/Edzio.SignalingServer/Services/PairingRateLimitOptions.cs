namespace Edzio.SignalingServer.Services;

/// <summary>
/// Settings for the limit on pairing join attempts from one client.
/// </summary>
public sealed class PairingRateLimitOptions
{
    /// <summary>
    /// The name of the configuration section that holds these settings.
    /// </summary>
    public const string SectionName = "PairingRateLimit";

    /// <summary>
    /// The maximum number of wrong join attempts that one client can make in one window.
    /// </summary>
    public int MaxWrongAttempts { get; set; } = 10;

    /// <summary>
    /// The length of the sliding window. An attempt stops counting when it is this old.
    /// </summary>
    public TimeSpan Window { get; set; } = TimeSpan.FromMinutes(1);
}
