using Edzio.SignalingServer.Services;
using FluentAssertions;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using Microsoft.Extensions.Time.Testing;
using Xunit;

namespace Edzio.SignalingServer.Tests.Services;

public class JoinAttemptLimiterTests
{
    private readonly FakeTimeProvider _time = new();

    private JoinAttemptLimiter CreateSut(PairingRateLimitOptions? options = null) =>
        new(Options.Create(options ?? new PairingRateLimitOptions()), _time, NullLogger<JoinAttemptLimiter>.Instance);

    private static void BeginTimes(JoinAttemptLimiter sut, string key, int count)
    {
        for (var i = 0; i < count; i++)
        {
            sut.TryBeginAttempt(key).Should().BeTrue(because: $"attempt {i + 1} of {count} is within the limit");
        }
    }

    [Fact]
    public void TryBeginAttempt_AllowsTenThenRefusesEleventh()
    {
        var sut = CreateSut();

        BeginTimes(sut, "1.2.3.4", 10);

        sut.TryBeginAttempt("1.2.3.4").Should().BeFalse();
    }

    [Fact]
    public void TryBeginAttempt_KeysAreIndependent()
    {
        var sut = CreateSut();
        BeginTimes(sut, "a", 10);

        sut.TryBeginAttempt("b").Should().BeTrue();
    }

    [Fact]
    public void TryBeginAttempt_AfterWindowPasses_AllowsAgain()
    {
        var sut = CreateSut();
        BeginTimes(sut, "a", 10);

        _time.Advance(TimeSpan.FromSeconds(60) + TimeSpan.FromTicks(1));

        sut.TryBeginAttempt("a").Should().BeTrue();
    }

    [Fact]
    public void TryBeginAttempt_SlidingWindow_OnlyOldAttemptsExpire()
    {
        var sut = CreateSut();
        BeginTimes(sut, "a", 5);
        _time.Advance(TimeSpan.FromSeconds(30));
        BeginTimes(sut, "a", 5);
        sut.TryBeginAttempt("a").Should().BeFalse();

        // The first 5 attempts are now exactly one window old, so they expire.
        _time.Advance(TimeSpan.FromSeconds(30));

        BeginTimes(sut, "a", 5);
        sut.TryBeginAttempt("a").Should().BeFalse();
    }

    [Fact]
    public void RecordSuccess_FreesOneSlot()
    {
        var sut = CreateSut();
        BeginTimes(sut, "a", 9);
        sut.TryBeginAttempt("a").Should().BeTrue();
        sut.RecordSuccess("a");

        sut.TryBeginAttempt("a").Should().BeTrue();
        sut.TryBeginAttempt("a").Should().BeFalse();
    }

    [Fact]
    public void RecordSuccess_UnknownKey_DoesNotThrow()
    {
        var sut = CreateSut();

        var act = () => sut.RecordSuccess("unknown");

        act.Should().NotThrow();
    }

    [Fact]
    public void UsesConfiguredValues()
    {
        var sut = CreateSut(new PairingRateLimitOptions
        {
            MaxWrongAttempts = 3,
            Window = TimeSpan.FromSeconds(10),
        });
        BeginTimes(sut, "a", 3);
        sut.TryBeginAttempt("a").Should().BeFalse();

        _time.Advance(TimeSpan.FromSeconds(10) + TimeSpan.FromTicks(1));

        sut.TryBeginAttempt("a").Should().BeTrue();
    }

    [Fact]
    public void TryBeginAttempt_ConcurrentCalls_NeverExceedsLimit()
    {
        var sut = CreateSut();
        var allowed = 0;

        Parallel.For(0, 20, _ =>
        {
            if (sut.TryBeginAttempt("a"))
            {
                Interlocked.Increment(ref allowed);
            }
        });

        allowed.Should().Be(10);
    }

    [Fact]
    public void StaleKeys_AreRemovedAfterWindow()
    {
        var sut = CreateSut();
        for (var i = 0; i < 50; i++)
        {
            sut.TryBeginAttempt($"key-{i}").Should().BeTrue();
        }

        _time.Advance(TimeSpan.FromSeconds(61));
        sut.TryBeginAttempt("x");

        sut.TrackedKeyCount.Should().Be(1);
    }

    [Fact]
    public void TryBeginAttempt_LogsOneWarningPerLimitHit()
    {
        var logger = new CapturingLogger();
        var sut = new JoinAttemptLimiter(Options.Create(new PairingRateLimitOptions()), _time, logger);

        for (var i = 0; i < 15; i++)
        {
            sut.TryBeginAttempt("a");
        }

        logger.Levels.Should().ContainSingle().Which.Should().Be(LogLevel.Warning);
    }

    /// <summary>
    /// Keeps the level of each log entry.
    /// </summary>
    private sealed class CapturingLogger : ILogger<JoinAttemptLimiter>
    {
        public List<LogLevel> Levels { get; } = new();

        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(
            LogLevel logLevel,
            EventId eventId,
            TState state,
            Exception? exception,
            Func<TState, Exception?, string> formatter) => Levels.Add(logLevel);
    }
}
