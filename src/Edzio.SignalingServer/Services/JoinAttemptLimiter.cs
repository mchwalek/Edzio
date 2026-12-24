using Microsoft.Extensions.Options;

namespace Edzio.SignalingServer.Services;

/// <summary>
/// Keeps a sliding window of wrong join attempts for each client in memory.
/// </summary>
/// <remarks>
/// All members are thread-safe. The limiter does not hold its lock while the code check runs.
/// Keys with no attempts in the window are removed at most once per window.
/// </remarks>
public sealed class JoinAttemptLimiter : IJoinAttemptLimiter
{
    private readonly int _maxWrongAttempts;
    private readonly TimeSpan _window;
    private readonly TimeProvider _timeProvider;
    private readonly ILogger<JoinAttemptLimiter> _logger;
    private readonly object _gate = new();
    private readonly Dictionary<string, List<AttemptEntry>> _attempts = new();
    private DateTimeOffset _lastSweep;

    /// <summary>
    /// Creates a limiter.
    /// </summary>
    /// <param name="options">The limit and the window length.</param>
    /// <param name="timeProvider">The clock.</param>
    /// <param name="logger">The logger. The limiter logs a warning when wrong codes from a client reach the limit.</param>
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
    public JoinAttemptOutcome Attempt(string clientKey, Func<bool> tryJoin)
    {
        ArgumentNullException.ThrowIfNull(tryJoin);

        var entry = TryReserve(clientKey);
        if (entry is null)
            return JoinAttemptOutcome.Refused;

        var joined = false;
        try
        {
            joined = tryJoin();
        }
        finally
        {
            Complete(clientKey, entry, joined);
        }

        return joined ? JoinAttemptOutcome.Joined : JoinAttemptOutcome.Wrong;
    }

    /// <summary>
    /// Adds a pending entry for the client, or returns <c>null</c> when the client is at the limit.
    /// </summary>
    private AttemptEntry? TryReserve(string clientKey)
    {
        lock (_gate)
        {
            // Read the clock in the lock, so the times of each key stay in ascending order.
            var now = _timeProvider.GetUtcNow();
            SweepIfDue(now);

            if (_attempts.TryGetValue(clientKey, out var entries))
            {
                Prune(entries, now);
            }
            else
            {
                entries = new List<AttemptEntry>();
                _attempts[clientKey] = entries;
            }

            // Pending entries count too, so parallel attempts cannot get past the limit.
            if (entries.Count >= _maxWrongAttempts)
                return null;

            var entry = new AttemptEntry(now);
            entries.Add(entry);
            return entry;
        }
    }

    /// <summary>
    /// Removes the entry of a correct code, or keeps the entry of a wrong code.
    /// </summary>
    private void Complete(string clientKey, AttemptEntry entry, bool joined)
    {
        lock (_gate)
        {
            if (!_attempts.TryGetValue(clientKey, out var entries))
                return;

            if (joined)
            {
                entries.Remove(entry);
                if (entries.Count == 0)
                    _attempts.Remove(clientKey);
                return;
            }

            entry.MarkWrong();

            // The entry is not in the list when the check ran for a full window and another
            // attempt pruned the expired entry. That attempt is not in the window, so do not log.
            // The list never has more than the limit, so ">=" logs only when the limit is reached.
            if (entries.Contains(entry) && entries.Count(e => !e.IsPending) >= _maxWrongAttempts)
            {
                _logger.LogWarning(
                    "Pairing join limit reached for {ClientKey}; further attempts are refused for up to {Window}",
                    clientKey,
                    _window);
            }
        }
    }

    private void SweepIfDue(DateTimeOffset now)
    {
        if (now - _lastSweep < _window)
            return;

        List<string>? emptyKeys = null;
        foreach (var (key, entries) in _attempts)
        {
            Prune(entries, now);
            if (entries.Count == 0)
                (emptyKeys ??= new List<string>()).Add(key);
        }

        if (emptyKeys is not null)
        {
            foreach (var key in emptyKeys)
                _attempts.Remove(key);
        }

        _lastSweep = now;
    }

    private void Prune(List<AttemptEntry> entries, DateTimeOffset now)
    {
        // Times are in ascending order, so the expired ones are at the start.
        var expired = 0;
        while (expired < entries.Count && now - entries[expired].Time >= _window)
            expired++;

        if (expired > 0)
            entries.RemoveRange(0, expired);
    }

    /// <summary>
    /// One attempt in the window. It is pending until the code check ends, then it is a wrong code.
    /// The entries of correct codes are removed.
    /// </summary>
    private sealed class AttemptEntry(DateTimeOffset time)
    {
        public DateTimeOffset Time { get; } = time;

        public bool IsPending { get; private set; } = true;

        /// <summary>
        /// Records that the code check ended and the code was wrong.
        /// </summary>
        public void MarkWrong() => IsPending = false;
    }
}
