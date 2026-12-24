namespace Edzio.SignalingServer.Services;

/// <summary>
/// Limits the number of wrong pairing join attempts from one client.
/// </summary>
public interface IJoinAttemptLimiter
{
    /// <summary>
    /// Runs one join attempt for the client if the client is below the limit.
    /// </summary>
    /// <param name="clientKey">The key that identifies the client, for example its IP address.</param>
    /// <param name="tryJoin">
    /// Checks the code and joins. Returns <see langword="true"/> when the code is correct.
    /// The limiter does not call it when it refuses the attempt.
    /// </param>
    /// <returns>
    /// <see cref="JoinAttemptOutcome.Refused"/> when the client is at the limit.
    /// <see cref="JoinAttemptOutcome.Wrong"/> when <paramref name="tryJoin"/> returns <see langword="false"/>.
    /// <see cref="JoinAttemptOutcome.Joined"/> when <paramref name="tryJoin"/> returns <see langword="true"/>.
    /// </returns>
    /// <remarks>
    /// Only wrong attempts count against the limit. An attempt that is still running also counts,
    /// so parallel attempts from one client cannot get past the limit.
    /// When <paramref name="tryJoin"/> throws, the attempt counts as wrong and the exception goes to the caller.
    /// </remarks>
    JoinAttemptOutcome Attempt(string clientKey, Func<bool> tryJoin);
}
