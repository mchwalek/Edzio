using Microsoft.Extensions.Options;

namespace Edzio.SignalingServer.Services;

/// <summary>
/// Keeps a sliding window of join attempts for each client in memory.
/// </summary>
/// <remarks>
/// All members are thread-safe. Keys with no attempts in the window are removed
/// at most once per window.
/// </remarks>
public sealed class JoinAttemptLimiter : IJoinAttemptLimiter
{
    private readonly int _maxWrongAttempts;
    private readonly TimeSpan _window;
    private readonly TimeProvider _timeProvider;
    private readonly ILogger<JoinAttemptLimiter> _logger;
    private readonly object _gate = new();
    private readonly Dictionary<string, List<DateTimeOffset>> _attempts = new();
    private DateTimeOffset _lastSweep;

    /// <summary>
    /// Creates a limiter.
    /// </summary>
    /// <param name="options">The limit and the window length.</param>
    /// <param name="timeProvider">The clock.</param>
    /// <param name="logger">The logger. The limiter logs a warning when a client reaches the limit.</param>
    public JoinAttemptLimiter(
        IOptions<PairingRateLimitOptions> options,
        TimeProvider timeProvider,
        ILogger<JoinAttemptLimiter> logger)
    {
        _maxWrongAttempts = options.Value.MaxWrongAttempts;
        _window = options.Value.Window;
        _timeProvider = timeProvider;
        _logger = logger;
        _lastSweep = timeProvider.GetUtcNow();
    }

    /// <summary>
    /// The number of client keys in memory. Use it for tests and diagnostics.
    /// </summary>
    public int TrackedKeyCount
    {
        get
        {
            lock (_gate)
            {
                return _attempts.Count;
            }
        }
    }

    /// <inheritdoc />
    public bool TryBeginAttempt(string clientKey)
    {
        lock (_gate)
        {
            // Read the clock in the lock, so the times of each key stay in ascending order.
            var now = _timeProvider.GetUtcNow();
            SweepIfDue(now);

            if (_attempts.TryGetValue(clientKey, out var times))
            {
                Prune(times, now);
                if (times.Count == 0)
                    _attempts.Remove(clientKey);
            }
            else
            {
                times = new List<DateTimeOffset>();
            }

            if (times.Count >= _maxWrongAttempts)
                return false;

            if (times.Count == 0)
                _attempts[clientKey] = times;

            times.Add(now);
            if (times.Count == _maxWrongAttempts)
            {
                _logger.LogWarning(
                    "Pairing join limit reached for {ClientKey}; further attempts are refused for up to {Window}",
                    clientKey,
                    _window);
            }

            return true;
        }
    }

    /// <inheritdoc />
    public void RecordSuccess(string clientKey)
    {
        lock (_gate)
        {
            if (!_attempts.TryGetValue(clientKey, out var times))
                return;

            if (times.Count > 0)
                times.RemoveAt(times.Count - 1);

            if (times.Count == 0)
                _attempts.Remove(clientKey);
        }
    }

    private void SweepIfDue(DateTimeOffset now)
    {
        if (now - _lastSweep < _window)
            return;

        List<string>? emptyKeys = null;
        foreach (var (key, times) in _attempts)
        {
            Prune(times, now);
            if (times.Count == 0)
                (emptyKeys ??= new List<string>()).Add(key);
        }

        if (emptyKeys is not null)
        {
            foreach (var key in emptyKeys)
                _attempts.Remove(key);
        }

        _lastSweep = now;
    }

    private void Prune(List<DateTimeOffset> times, DateTimeOffset now)
    {
        // Times are in ascending order, so the expired ones are at the start.
        var expired = 0;
        while (expired < times.Count && now - times[expired] >= _window)
            expired++;

        if (expired > 0)
            times.RemoveRange(0, expired);
    }
}
