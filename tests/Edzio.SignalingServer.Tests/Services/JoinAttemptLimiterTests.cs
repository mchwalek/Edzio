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

    private JoinAttemptLimiter CreateSut(PairingRateLimitOptions? options = null, ILogger<JoinAttemptLimiter>? logger = null) =>
        new(Options.Create(options ?? new PairingRateLimitOptions()), _time, logger ?? NullLogger<JoinAttemptLimiter>.Instance);

    private static void SendWrongCodes(JoinAttemptLimiter sut, string key, int count)
    {
        for (var i = 0; i < count; i++)
        {
            sut.Attempt(key, () => false)
                .Should().Be(JoinAttemptOutcome.Wrong, because: $"attempt {i + 1} of {count} is within the limit");
        }
    }

    [Fact]
    public void Attempt_AllowsTenWrongCodesThenRefusesEleventhWithoutCheckingIt()
    {
        var sut = CreateSut();
        SendWrongCodes(sut, "1.2.3.4", 10);
        var checkedCode = false;

        var outcome = sut.Attempt("1.2.3.4", () => checkedCode = true);

        outcome.Should().Be(JoinAttemptOutcome.Refused);
        checkedCode.Should().BeFalse();
    }

    [Fact]
    public void Attempt_WhenTryJoinReturnsTrue_ReturnsJoined()
    {
        var sut = CreateSut();

        sut.Attempt("a", () => true).Should().Be(JoinAttemptOutcome.Joined);
    }

    [Fact]
    public void Attempt_KeysAreIndependent()
    {
        var sut = CreateSut();
        SendWrongCodes(sut, "a", 10);

        sut.Attempt("b", () => false).Should().Be(JoinAttemptOutcome.Wrong);
    }

    [Fact]
    public void Attempt_AfterWindowPasses_AllowsAgain()
    {
        var sut = CreateSut();
        SendWrongCodes(sut, "a", 10);

        _time.Advance(TimeSpan.FromSeconds(60) + TimeSpan.FromTicks(1));

        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Wrong);
    }

    [Fact]
    public void Attempt_SlidingWindow_OnlyOldAttemptsExpire()
    {
        var sut = CreateSut();
        SendWrongCodes(sut, "a", 5);
        _time.Advance(TimeSpan.FromSeconds(30));
        SendWrongCodes(sut, "a", 5);
        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Refused);

        // The first 5 attempts are now exactly one window old, so they expire.
        _time.Advance(TimeSpan.FromSeconds(30));

        SendWrongCodes(sut, "a", 5);
        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Refused);
    }

    [Fact]
    public void Attempt_CorrectCode_DoesNotCount()
    {
        var sut = CreateSut();
        SendWrongCodes(sut, "a", 9);
        sut.Attempt("a", () => true).Should().Be(JoinAttemptOutcome.Joined);

        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Wrong);
        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Refused);
    }

    [Fact]
    public void Attempt_InProgressAttemptCountsAgainstLimit()
    {
        var sut = CreateSut();
        SendWrongCodes(sut, "a", 9);
        JoinAttemptOutcome? nested = null;

        sut.Attempt("a", () =>
        {
            // The 10th attempt is still running, so no slot is free for another one.
            nested = sut.Attempt("a", () => false);
            return true;
        });

        nested.Should().Be(JoinAttemptOutcome.Refused);
        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Wrong);
    }

    [Fact]
    public void Attempt_WhenTryJoinThrows_RethrowsAndCountsAsWrong()
    {
        var sut = CreateSut();
        SendWrongCodes(sut, "a", 9);

        var act = () => sut.Attempt("a", () => throw new ArgumentNullException("code"));

        act.Should().Throw<ArgumentNullException>();
        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Refused);
    }

    [Fact]
    public void UsesConfiguredValues()
    {
        var sut = CreateSut(new PairingRateLimitOptions
        {
            MaxWrongAttempts = 3,
            Window = TimeSpan.FromSeconds(10),
        });
        SendWrongCodes(sut, "a", 3);
        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Refused);

        _time.Advance(TimeSpan.FromSeconds(10) + TimeSpan.FromTicks(1));

        sut.Attempt("a", () => false).Should().Be(JoinAttemptOutcome.Wrong);
    }

    [Fact]
    public void Attempt_ConcurrentCalls_NeverExceedsLimit()
    {
        var sut = CreateSut();
        var wrong = 0;

        Parallel.For(0, 20, _ =>
        {
            if (sut.Attempt("a", () => false) == JoinAttemptOutcome.Wrong)
            {
                Interlocked.Increment(ref wrong);
            }
        });

        wrong.Should().Be(10);
    }

    [Fact]
    public void StaleKeys_AreRemovedAfterWindow()
    {
        var sut = CreateSut();
        for (var i = 0; i < 50; i++)
        {
            sut.Attempt($"key-{i}", () => false).Should().Be(JoinAttemptOutcome.Wrong);
        }

        _time.Advance(TimeSpan.FromSeconds(61));
        sut.Attempt("x", () => false);

        sut.TrackedKeyCount.Should().Be(1);
    }

    [Fact]
    public void CorrectCodes_AreNotTracked()
    {
        var sut = CreateSut();

        sut.Attempt("a", () => true);

        sut.TrackedKeyCount.Should().Be(0);
    }

    [Fact]
    public void Attempt_LogsOneWarningPerLimitHit()
    {
        var logger = new CapturingLogger();
        var sut = CreateSut(logger: logger);

        for (var i = 0; i < 15; i++)
        {
            sut.Attempt("a", () => false);
        }

        logger.Levels.Should().ContainSingle().Which.Should().Be(LogLevel.Warning);
    }

    [Fact]
    public void Attempt_ConcurrentWrongCodes_LogOneWarning()
    {
        var logger = new CapturingLogger();
        var sut = CreateSut(logger: logger);

        Parallel.For(0, 20, _ => sut.Attempt("a", () => false));

        logger.Levels.Should().ContainSingle().Which.Should().Be(LogLevel.Warning);
    }

    [Fact]
    public void Attempt_LimitHitAgainAfterWindow_LogsSecondWarning()
    {
        var logger = new CapturingLogger();
        var sut = CreateSut(logger: logger);
        SendWrongCodes(sut, "a", 10);

        _time.Advance(TimeSpan.FromSeconds(60));
        SendWrongCodes(sut, "a", 10);

        logger.Levels.Should().HaveCount(2);
    }

    [Fact]
    public void Attempt_CheckThatOutlivesWindow_DoesNotLogSecondWarning()
    {
        var logger = new CapturingLogger();
        var sut = CreateSut(logger: logger);

        sut.Attempt("a", () =>
        {
            // This check runs for a full window. Its pending entry expires, and the next
            // attempt prunes it. Then 10 other wrong codes reach the limit and log the warning.
            _time.Advance(TimeSpan.FromSeconds(60));
            SendWrongCodes(sut, "a", 10);
            return false;
        }).Should().Be(JoinAttemptOutcome.Wrong);

        // The expired attempt is not in the window, so it does not log the warning again.
        logger.Levels.Should().ContainSingle();
    }

    [Fact]
    public void TenthAttemptThatSucceeds_LogsNoWarning()
    {
        var logger = new CapturingLogger();
        var sut = CreateSut(logger: logger);
        SendWrongCodes(sut, "a", 9);

        sut.Attempt("a", () => true).Should().Be(JoinAttemptOutcome.Joined);

        logger.Levels.Should().BeEmpty();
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
