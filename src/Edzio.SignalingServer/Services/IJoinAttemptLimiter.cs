namespace Edzio.SignalingServer.Services;

/// <summary>
/// Limits the number of wrong pairing join attempts from one client.
/// </summary>
public interface IJoinAttemptLimiter
{
    /// <summary>
    /// Counts one join attempt for the client.
    /// </summary>
    /// <param name="clientKey">The key that identifies the client, for example its IP address.</param>
    /// <returns>
    /// <see langword="true"/> when the client can try to join.
    /// <see langword="false"/> when the client reached the limit. The attempt does not count then.
    /// </returns>
    bool TryBeginAttempt(string clientKey);

    /// <summary>
    /// Removes the last counted attempt of the client. Call this method when the join succeeds.
    /// </summary>
    /// <param name="clientKey">The key that identifies the client.</param>
    void RecordSuccess(string clientKey);
}
