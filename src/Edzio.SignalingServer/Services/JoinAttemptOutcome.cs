namespace Edzio.SignalingServer.Services;

/// <summary>
/// The result of one join attempt that goes through <see cref="IJoinAttemptLimiter"/>.
/// </summary>
public enum JoinAttemptOutcome
{
    /// <summary>
    /// The client has too many wrong codes in the window. The limiter did not check the code.
    /// </summary>
    Refused,

    /// <summary>
    /// The code was wrong or expired. The attempt counts against the client.
    /// </summary>
    Wrong,

    /// <summary>
    /// The code was correct and the client joined. The attempt does not count against the client.
    /// </summary>
    Joined,
}
