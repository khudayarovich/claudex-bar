using System.Text;
using ClaudexBar.Core;
using Xunit;

namespace ClaudexBar.Core.Tests;

public class CodexUsageRegressionTests
{
    private readonly DateTimeOffset _now = Fx.T("2026-09-24T23:00:00Z");

    private static CodexRateLimits Limits(params (double Minutes, double Used, DateTimeOffset? Resets)[] windows) =>
        new("codex", "plus", windows.Select(w => new RateWindowObservation(w.Minutes, w.Used, w.Resets)).ToList(), null);

    private CodexRateLimitObservation Api(CodexRateLimits l, double secondsAgo = 0) => new(l, _now.AddSeconds(-secondsAgo), UsageSource.CodexWham);
    private CodexRateLimitObservation Log(CodexRateLimits l, double secondsAgo = 0) => new(l, _now.AddSeconds(-secondsAgo), UsageSource.CodexRollout);

    [Fact]
    public void NewerLogReadingBeatsAnOlderApiReading()
    {
        var merged = CodexUsageParser.Merge([
            Api(Limits((300, 20, _now.AddHours(2)), (10_080, 30, null)), 240),
            Log(Limits((300, 35, _now.AddHours(2))), 5)], _now);
        Assert.Equal([35, 30], merged.Windows.Select(w => w.UsedPercent));
        Assert.Equal(_now.AddSeconds(-5), merged.Newest);
    }

    [Fact]
    public void LogReadingFromAnEndedWindowIsIgnored()
    {
        var merged = CodexUsageParser.Merge([
            Api(Limits((300, 2, _now.AddHours(5))), 60),
            Log(Limits((300, 90, _now.AddMinutes(1))), 5)], _now);
        Assert.Equal([2], merged.Windows.Select(w => w.UsedPercent));
    }

    [Fact]
    public void ReadingWithoutWindowsDoesNotMakeOldNumbersLookFresh()
    {
        var merged = CodexUsageParser.Merge([Api(Limits((10_080, 30, null)), 7200), Log(Limits())], _now);
        Assert.Equal([30], merged.Windows.Select(w => w.UsedPercent));
        Assert.Equal(_now.AddSeconds(-7200), merged.Newest);
    }

    [Fact]
    public void EmptyOrOtherLimitsDoNotEraseTheLastKnownOnes()
    {
        var s = new CodexThreadState();
        s.Apply(new CodexRecord.TokenCount(Limits((300, 12, null)), _now));
        s.Apply(new CodexRecord.TokenCount(Limits(), _now.AddSeconds(1)));
        s.Apply(new CodexRecord.TokenCount(Limits((10_080, 3, null)) with { LimitId = "codex_bengalfox" }, _now.AddSeconds(2)));
        Assert.Equal([12], s.RateLimits!.Windows.Select(w => w.UsedPercent));
        Assert.Equal(_now, s.RateLimitsAt);
    }

    [Fact]
    public void LimitReachedEndsWhenTheWindowResets()
    {
        var o = Api(Limits((300, 100, _now.AddMinutes(10)), (10_080, 40, null)) with { ReachedType = "primary" });
        Assert.True(CodexUsageParser.Merge([o], _now).LimitReached);
        Assert.False(CodexUsageParser.Merge([o], _now.AddMinutes(11)).LimitReached);
    }

    [Fact]
    public void NullRateLimitIsAValidAnswer() =>
        Assert.Equal("free", CodexUsageParser.ParseWham("{\"plan_type\":\"free\",\"rate_limit\":null}"u8.ToArray(), _now)?.Limits.PlanType);

    [Fact]
    public void RoundedDownWindowLengthsAreTheSameWindow()
    {
        var merged = CodexUsageParser.Merge([Log(Limits((10_080, 30, null)), 1), Log(Limits((10_079, 31, null)))], _now);
        Assert.Equal(["Weekly"], merged.Windows.Select(w => w.Label));
    }

    [Fact]
    public async Task TurningTheApiOffRemovesItsNumbers()
    {
        using var dir = new TempDir();
        dir.Write("auth.json", "{\"auth_mode\":\"chatgpt\",\"tokens\":{\"access_token\":\"fake\"}}");
        var http = new StubHttp("{\"plan_type\":\"plus\",\"rate_limit\":{\"primary_window\":{\"used_percent\":10,\"limit_window_seconds\":18000}}}");
        using var provider = new CodexUsageProvider(new CodexPaths(dir.Path), http, () => _now);
        ProviderUsage? last = null;
        provider.Changed += u => last = u;
        await provider.TickAsync(false);
        Assert.Single(last!.Windows);
        provider.UseApi = false;
        await provider.TickAsync(false);
        Assert.Empty(last!.Windows);
    }
}

public class ClaudeUsageRegressionTests
{
    private readonly DateTimeOffset _now = Fx.T("2026-09-24T23:00:00Z");

    [Fact]
    public async Task FollowsAChangeOfAccount()
    {
        using var dir = new TempDir();
        long t = _now.AddMinutes(-1).ToUnixTimeMilliseconds();
        dir.Write("desktop/plan-usage-history.json",
            $"{{\"samples\":[{{\"t\":{t},\"org\":\"a\",\"u\":{{\"fh\":11}}}},{{\"t\":{t},\"org\":\"b\",\"u\":{{\"fh\":77}}}}]}}");
        string Account(string org, string tier) =>
            $"{{\"oauthAccount\":{{\"organizationUuid\":\"{org}\",\"organizationType\":\"claude_max\",\"organizationRateLimitTier\":\"{tier}\"}}}}";
        var file = dir.Write(".claude.json", Account("a", "max_5x"));
        using var provider = new ClaudeUsageProvider(new ClaudePaths(dir.Path, Path.Combine(dir.Path, "desktop"), file), new StubHttp("{}"), () => _now);
        ProviderUsage? last = null;
        provider.Changed += u => last = u;
        await provider.TickAsync(false);
        Assert.Equal(("Max 5×", 11d), (last!.Plan, last.Windows[0].UsedPercent));
        File.WriteAllText(file, Account("b", "max_20x_"));
        await provider.TickAsync(false);
        Assert.Equal(("Max 20×", 77d), (last!.Plan, last.Windows[0].UsedPercent));
    }

    /// <summary>The Claude app stops saving its numbers unless its tray icon is right-clicked, so an old one is not the current one.</summary>
    [Theory]
    [InlineData(10, "22%", "17%", true)]
    [InlineData(60, "22%+", "17%+", false)]
    [InlineData(186, "—", "17%+", false)]   // the 5h window ended 136 min after the last sample at the latest
    public async Task OldClaudeNumbersAreNotShownAsCurrent(int minutesLater, string five, string week, bool fresh)
    {
        using var dir = new TempDir();
        string Row(int minutes, int fh, int sd) =>
            $"{{\"t\":{_now.AddMinutes(minutes).ToUnixTimeMilliseconds()},\"u\":{{\"fh\":{fh},\"sd\":{sd}}}}}";
        dir.Write("desktop/plan-usage-history.json", $"{{\"samples\":[{Row(-217, 0, 14)},{Row(-164, 22, 17)},{Row(0, 22, 17)}]}}");
        using var provider = new ClaudeUsageProvider(new ClaudePaths(dir.Path, Path.Combine(dir.Path, "desktop"), Path.Combine(dir.Path, "none.json")),
            new StubHttp("{}"), () => _now.AddMinutes(minutesLater)) { UseApi = false };
        ProviderUsage? last = null;
        provider.Changed += u => last = u;
        await provider.TickAsync(false);
        Assert.Equal([five, week], last!.Windows.Select(w => Formatters.Usage(w, Provider.Claude)));
        Assert.Equal(fresh ? UsageStatusKind.Ok : UsageStatusKind.Stale, last.Status.Kind);
        Assert.Equal(fresh ? 22 : null, last.MostConstrained?.UsedPercent);
        Assert.Equal(fresh ? null : ClaudeUsageProvider.OpenClaudeApp, last.Hint);
    }

    [Fact]
    public void LatestResetIsAFullLengthAfterTheWindowWasFirstSeen()
    {
        DateTimeOffset? Latest(params (int Minutes, double V)[] s) =>
            Core.ResetEstimator.LatestReset(s.Select(x => new Core.ResetEstimator.Sample(_now.AddMinutes(x.Minutes), x.V)).ToList(), TimeSpan.FromHours(5));
        Assert.Equal(_now.AddMinutes(53 + 300), Latest((0, 0), (53, 22), (217, 22)));
        Assert.Equal(_now.AddMinutes(60 + 300), Latest((0, 80), (60, 5), (120, 9)));
        Assert.Equal(_now.AddMinutes(320 + 300), Latest((0, 0), (60, 10), (320, 22)));   // may be a later window
        Assert.Null(Latest((0, 9), (10, 0)));
    }

    /// <summary>While no session runs the API is asked every 10 minutes, so 8 minutes is not stale.</summary>
    [Fact]
    public async Task IdlePollingDoesNotLookStale()
    {
        using var dir = new TempDir();
        dir.Write(".credentials.json", "{\"claudeAiOauth\":{\"accessToken\":\"fake\",\"expiresAt\":4000000000000,\"scopes\":[\"user:profile\"]}}");
        var now = _now;
        var http = new StubHttp("{\"five_hour\":{\"utilization\":24}}");
        using var provider = new ClaudeUsageProvider(new ClaudePaths(dir.Path, Path.Combine(dir.Path, "none"), Path.Combine(dir.Path, "none.json")),
            http, () => now) { Active = false };
        ProviderUsage? last = null;
        provider.Changed += u => last = u;
        await provider.TickAsync(false);
        now = _now.AddMinutes(8);
        await provider.TickAsync(false);
        Assert.Equal(UsageStatus.Ok, last!.Status);
    }
}

public class SessionRegressionTests
{
    private readonly DateTimeOffset _t0 = DateTimeOffset.FromUnixTimeSeconds(1_790_000_000);

    private static CodexRecord Decode(string json) => CodexRecordDecoder.Decode(JsonLine.Complete(Encoding.UTF8.GetBytes(json)));

    [Fact]
    public void StreamErrorIsARetryNotAFailure()
    {
        var s = new CodexThreadState();
        s.Apply(new CodexRecord.TaskStarted("t", _t0));
        s.Apply(Decode("{\"timestamp\":\"2026-09-19T06:02:00.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"stream_error\",\"message\":\"Reconnecting... 1/5\"}}"));
        Assert.True(s.IsActive);
    }

    [Fact]
    public void ErrorSurvivesATaskCompleteWithoutOne()
    {
        var s = new CodexThreadState();
        s.Apply(new CodexRecord.TaskStarted("t", _t0));
        s.Apply(new CodexRecord.LegacyError("boom", _t0.AddSeconds(1)));
        s.Apply(new CodexRecord.TaskComplete("t", _t0.AddSeconds(2), null));
        Assert.Equal("boom", s.TurnError?.Message);
        // The next turn's end has nothing to do with it.
        s.Apply(new CodexRecord.TaskStarted("t2", _t0.AddSeconds(3)));
        s.Apply(new CodexRecord.TaskComplete("t2", _t0.AddSeconds(4), null));
        Assert.Null(s.TurnError);
    }

    [Fact]
    public void BootstrapKeepsTheSessionMetaOfALongLog()
    {
        using var dir = new TempDir();
        var path = dir.Write("r.jsonl", Fx.Text("codex/rollouts/complete.jsonl")
            + "{\"timestamp\":\"2026-09-19T07:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"t2\"}}\n");
        Assert.Equal("Codex Desktop", CodexRolloutScanner.Bootstrap(path)!.Value.State.Meta?.Originator);
    }

    [Fact]
    public void SurrogatePairsDecode()
    {
        Assert.Equal("hi 😀", JsonSniff.String("a", "{\"a\":\"hi \\ud83d\\ude00\"}"u8));
        Assert.Equal("x \uFFFD y", JsonSniff.String("a", "{\"a\":\"x \\ud83d y\"}"u8));
    }

    [Theory]
    [InlineData("{\"type\":\"event_msg\",\"payload\":{\"type\":\"error\",\"type\":\"error\",\"message\":\"x\"}}")]
    [InlineData("{\"type\":\"event_msg\",\"payload\":{\"type\":\"error\",\"message\":\"cut \\ud83d\"}}")]
    [InlineData("{\"type\":\"session_meta\",\"payload\":\"text\"}")]
    public void OddLogLinesNeverThrow(string json) => Assert.NotNull(Decode(json));

    [Fact]
    public void ALogThatAppearsAfterItsLockIsFound()
    {
        const string id = "00000000-0000-4000-8000-0000000000aa";
        using var dir = new TempDir();
        using var holder = File.Create(dir.Write($"thread-writer-locks/{id}.lock", ""));
        var inspector = new HolderInspector();
        using var source = new CodexSessionSource(new CodexPaths(dir.Path), inspector);
        ProviderSessions? last = null;
        source.Changed += b => last = b;
        source.Refresh();
        Assert.Empty(last!.Sessions);
        var now = DateTimeOffset.UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ");
        dir.Write($"sessions/2026/09/24/rollout-2026-09-24T10-00-00-{id}.jsonl",
            $"{{\"timestamp\":\"{now}\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"task_started\",\"turn_id\":\"t\"}}}}\n");
        source.Rescan();
        Assert.Single(last!.Sessions);
    }
}

public class PeekRegressionTests
{
    private readonly DateTimeOffset _t0 = DateTimeOffset.FromUnixTimeSeconds(1_790_000_000);

    private UsageSnapshot Claude(double used) => UsageSnapshot.Empty with
    {
        Claude = new ProviderUsage(Provider.Claude, null,
            [new UsageWindow("w", WindowKind.Session5h, "5h", used, null, null, UsageSource.ClaudeOAuthApi, _t0)], false, UsageStatus.Ok, _t0),
    };

    [Fact]
    public void JumpPastBothThresholdsIsOneRedPeek()
    {
        var d = new PeekEventDetector();
        d.Diff(Claude(10), _t0);
        Assert.Equal([LampColor.Red], d.Diff(Claude(100), _t0).Select(e => e.Lamp));
        d.Diff(Claude(20), _t0);
        Assert.Single(d.Diff(Claude(80), _t0));
        // Two sources that round differently must not announce the same threshold again.
        d.Diff(Claude(79.6), _t0);
        Assert.Empty(d.Diff(Claude(80), _t0));
    }

    [Fact]
    public void UpdatedPeekTakesTheNewLamp()
    {
        var q = new PeekQueue();
        PeekEvent E(LampColor lamp) => new("k", PeekKind.Usage, Provider.Codex, lamp, "", "", null, _t0);
        q.Enqueue(E(LampColor.Yellow), _t0);
        q.Enqueue(E(LampColor.Red), _t0);
        Assert.Equal(LampColor.Red, q.Current!.Lamp);
    }

    [Fact]
    public void SessionsAlreadyRedWhenAProviderFirstReportsDoNotPeek()
    {
        AgentSession Red(string id, Provider p) => Fx.Session(id, p, SessionState.Attention(AttentionReason.UsageLimit), _t0);
        var d = new PeekEventDetector();
        d.Diff([Red("a", Provider.Claude)], _t0);
        Assert.Empty(d.Diff([Red("a", Provider.Claude), Red("b", Provider.Codex)], _t0));
    }

    [Fact]
    public void RepeatedSessionIdsDoNotThrow()
    {
        var s = Fx.Session("a", Provider.Claude, SessionState.Working, _t0);
        Assert.Empty(new PeekEventDetector().Diff([s, s], _t0));
    }
}

internal sealed class StubHttp(string body) : IHttp
{
    public Task<HttpResult?> GetAsync(Uri url, IReadOnlyDictionary<string, string> headers, TimeSpan timeout, CancellationToken ct = default) =>
        Task.FromResult<HttpResult?>(new HttpResult(200, [], Encoding.UTF8.GetBytes(body)));
}

/// <summary>One live Codex process that holds every file open.</summary>
internal sealed class HolderInspector : IProcessInspector
{
    public bool IsAlive(int pid) => pid == 7;
    public DateTimeOffset? StartTime(int pid) => null;
    public int? Parent(int pid) => null;
    public string? ProcessName(int pid) => pid == 7 ? "codex" : null;
    public IReadOnlyList<int> FileHolders(string path) => [7];
    public IReadOnlyList<int> PidsNamed(string processName) => [];
}
