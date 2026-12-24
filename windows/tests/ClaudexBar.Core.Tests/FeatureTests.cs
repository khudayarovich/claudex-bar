using System.Text;
using ClaudexBar.Core;
using Xunit;

namespace ClaudexBar.Core.Tests;

public class ForecastTests
{
    private readonly DateTimeOffset _t0 = Fx.T("2026-09-24T12:00:00Z");
    private const double Week = 7 * 86_400;

    private static ProviderUsage Usage(double used, DateTimeOffset at, DateTimeOffset? reset, double duration = 18_000, string? account = null,
        bool extra = false, Provider provider = Provider.Claude) =>
        new(provider, null, [new UsageWindow("w", WindowKind.Session5h, "5h", used, reset, TimeSpan.FromSeconds(duration), UsageSource.Demo, at) { IsExtra = extra }],
            false, UsageStatus.Ok, at) { AccountTag = account };

    /// <summary>Feeds (minute, used) readings and returns the last forecast.</summary>
    private UsageForecast? Run(IEnumerable<(double Minute, double Used)> points, double? resetMinute, double duration = 18_000)
    {
        var h = new UsageHistory();
        UsageForecast? last = null;
        foreach (var (m, v) in points)
            last = h.Record(Usage(v, _t0.AddMinutes(m), resetMinute is { } r ? _t0.AddMinutes(r) : null, duration)).Windows[0].Forecast;
        return last;
    }

    private static IEnumerable<(double, double)> Points(int count, Func<int, (double, double)> f) => Enumerable.Range(0, count).Select(f);

    [Fact]
    public void SteadyPaceGivesATimeBeforeTheReset() =>
        Assert.Equal(new UsageForecast(_t0.AddMinutes(70), true), Run(Points(7, i => (i * 5, 30 + i * 5)), 180));

    [Fact]
    public void SlowPaceLastsUntilTheReset() => Assert.False(Run(Points(7, i => (i * 10, 44 + i)), 120)!.BeforeReset);

    [Fact]
    public void APauseEndsTheForecast()
    {
        var busy = Points(7, i => (i * 5, 30 + i * 5)).ToList();
        Assert.NotNull(Run(busy, 280));
        Assert.Null(Run([.. busy, (60, 60), (95, 60)], 280));
    }

    [Fact]
    public void SaysNothingTooEarlyOrAtTheLimit()
    {
        Assert.Null(Run([(0, 20)], 290));
        Assert.Null(Run([(0, 90), (30, 100)], 180));
        Assert.Null(Run([(0, 2), (30, 6)], 180));
        Assert.Null(Run([(0, 50)], null));
    }

    [Fact]
    public void FirstReadingUsesTheAverageSinceTheWindowStarted() =>
        Assert.Equal(new UsageForecast(_t0.AddMinutes(80), true), Run([(0, 60)], 180));

    [Fact]
    public void WeeklyPaceCountsAWholeDay()
    {
        var f = Run(Points(25, h => (h * 60, 40 + h * 10 / 24.0)), 7 * 1440, Week)!;
        Assert.True((f.RunsOutAt - _t0.AddDays(6)).Duration() <= TimeSpan.FromMinutes(30));
        Assert.True(f.BeforeReset);
        Assert.Null(Run([(0, 10), (20, 14)], 6.8 * 1440, Week));
    }

    [Fact]
    public void AResetOrAnotherAccountStartsOver()
    {
        var h = new UsageHistory();
        for (int m = 0; m <= 30; m += 5) h.Record(Usage(60 + m, _t0.AddMinutes(m), _t0.AddMinutes(40)));
        Assert.Equal(7, h.Series["Claude.w"].Samples.Count);
        var next = _t0.AddMinutes(45);
        Assert.Null(h.Record(Usage(12, next, next.AddSeconds(17_700))).Windows[0].Forecast);
        Assert.Single(h.Series["Claude.w"].Samples);

        h = new UsageHistory();
        var reset = _t0.AddSeconds(9000);
        h.Record(Usage(30, _t0, reset, account: "a"));
        h.Record(Usage(20, _t0, reset, account: "x", provider: Provider.Codex));
        h.Record(Usage(31, _t0.AddMinutes(5), reset, account: "b"));
        Assert.Equal([31], h.Series["Claude.w"].Samples.Select(s => s.V));
        Assert.Equal([20], h.Series["Codex.w"].Samples.Select(s => s.V));
    }

    [Fact]
    public void FrequentReadingsStayFewAndExtrasAreLeftOut()
    {
        var h = new UsageHistory();
        for (int s = 0; s <= 7200; s += 5) h.Record(Usage(20 + s / 200.0, _t0.AddSeconds(s), _t0.AddSeconds(14_400)));
        Assert.InRange(h.Series["Claude.w"].Samples.Count, 60, 95);
        Assert.Equal(56, h.Series["Claude.w"].Samples[^1].V);

        h = new UsageHistory();
        h.Record(Usage(50, _t0, _t0.AddSeconds(9000), extra: true));
        Assert.Empty(h.Series);
        h.Record(Usage(50, _t0, _t0.AddSeconds(9000)));
        h.Record(Usage(40, _t0.AddMinutes(-10), _t0.AddSeconds(9000)));
        Assert.Equal([50], h.Series["Claude.w"].Samples.Select(s => s.V));
    }

    [Fact]
    public void HistorySurvivesARestart()
    {
        using var dir = new TempDir();
        var store = new UsageHistoryStore(Path.Combine(dir.Path, "ClaudexBar", "usage-history.json"));
        Assert.Empty(store.Load().Series);
        var h = new UsageHistory();
        h.Record(Usage(50, _t0, _t0.AddSeconds(9000), account: UsageHistory.TagFor("fake-org")));
        store.Save(h);
        var loaded = store.Load();
        Assert.Equal(h.Series["Claude.w"].Samples, loaded.Series["Claude.w"].Samples);
        Assert.Equal(h.Series["Claude.w"].ResetsAt, loaded.Series["Claude.w"].ResetsAt);
        Assert.Equal(h.Accounts, loaded.Accounts);
        Assert.DoesNotContain("fake-org", File.ReadAllText(store.Path));
        foreach (var bad in new[] { "not json", "null", "{\"Version\":1,\"Series\":{\"Claude.w\":null}}" })
        {
            File.WriteAllText(store.Path, bad);
            Assert.Empty(store.Load().Series);
        }
    }

    [Fact]
    public void WarnsOncePerWindowAfterTwoReadings()
    {
        var d = new PeekEventDetector();
        var reset = _t0.AddSeconds(9000);
        var f = new UsageForecast(_t0.AddSeconds(5400), true);
        PeekKind[] At(PeekEventDetector detector, int minute, double used, UsageForecast? forecast)
        {
            var now = _t0.AddMinutes(minute);
            var u = Usage(used, now, reset);
            u = u with { Windows = [u.Windows[0] with { Forecast = forecast }] };
            return detector.Diff(new UsageSnapshot(u, ProviderUsage.Empty(Provider.Codex), now), now).Select(e => e.Kind).ToArray();
        }
        Assert.Empty(At(d, 0, 40, null));
        Assert.Empty(At(d, 5, 45, f));
        Assert.Equal([PeekKind.Forecast], At(d, 10, 50, f));
        Assert.Empty(At(d, 15, 55, null));
        Assert.Empty(At(d, 20, 60, f));
        Assert.Empty(At(d, 25, 65, f));
        Assert.Equal([PeekKind.Usage], At(d, 30, 82, f));

        // Already heading there at launch, or lasting until the reset: no pop-out.
        var launch = new PeekEventDetector();
        for (int m = 0; m <= 20; m += 5) Assert.Empty(At(launch, m, 50, f));
        var lasts = new PeekEventDetector();
        for (int m = 0; m <= 20; m += 5) Assert.Empty(At(lasts, m, 50, m == 0 ? null : f with { BeforeReset = false }));
    }

    [Fact]
    public void ForecastText()
    {
        var clock = new ClockStyle(TimeZoneInfo.Utc, true);
        var w = Usage(50, _t0, null).Windows[0];
        Assert.Null(Formatters.Forecast(w, _t0, clock));
        w = w with { Forecast = new UsageForecast(_t0.AddMinutes(220), true) };
        Assert.Equal("5h runs out around 15:40 at this pace", Formatters.Forecast(w, _t0, clock));
        Assert.Equal("5h runs out around 15:40 at this pace", Formatters.ShortForecast(w, _t0, clock));
        w = w with { Forecast = new UsageForecast(_t0.AddDays(1), true) };
        Assert.Equal("5h runs out around 12:00 on 25 Sep", Formatters.ShortForecast(w, _t0, clock));
    }
}

public class ContextTests
{
    private static ClaudeContextSettings Settings(params string[] json) => new(json.Select(Encoding.UTF8.GetBytes));

    [Theory]
    [InlineData("claude-opus-5-6", "2.1.355", 100_000, 400_000)]
    [InlineData("claude-fable-5-2", null, 1, 400_000)]
    [InlineData("claude-opus-4-7", "2.1.334", 1, 400_000)]
    [InlineData("claude-opus-5-6", "2.1.333", 1, 1_000_000)]
    [InlineData("claude-opus-5-6", "2.1.355", 500_000, 1_000_000)]
    [InlineData("claude-opus-4-6", "2.1.355", 1, 200_000)]
    [InlineData("claude-opus-4-6[1m]", "2.1.355", 1, 1_000_000)]
    [InlineData("claude-sonnet-4-6", "2.1.355", 250_000, 1_000_000)]
    [InlineData("claude-haiku-4-5-20251001", "2.1.355", 1, 200_000)]
    [InlineData("claude-opus-4-20250514", "2.1.355", 1, 200_000)]
    [InlineData("claude-3-5-sonnet-20241022", "2.1.355", 1, 200_000)]
    [InlineData("us.anthropic.claude-opus-5-6-v1", "2.1.355", 1, 400_000)]
    [InlineData("claude-newfamily-7", "2.1.355", 1, 400_000)]
    [InlineData("some-other-model", "2.1.355", 1, null)]
    public void ClaudeWindowDefaults(string model, string? version, int tokens, int? window) =>
        Assert.Equal(window, Settings().Window(model, version, tokens));

    [Fact]
    public void ClaudeWindowSettings()
    {
        static int? W(ClaudeContextSettings s, string model = "claude-opus-5-6") => s.Window(model, "2.1.355", 1);
        const string perModel = """{"autoCompactWindow":300000,"modelSettings":{"claude-opus-5-6":{"autoCompactWindow":1000000},"claude-opus-5-5":{"effortLevel":"high"}}}""";
        Assert.Equal(1_000_000, W(Settings(perModel)));
        Assert.Equal(300_000, W(Settings(perModel), "claude-opus-5-5"));
        Assert.Equal(250_000, W(Settings("""{"autoCompactWindow":250000}""", perModel)));
        Assert.Equal(400_000, W(Settings("""{"modelSettings":{"claude-opus-5-6":{"autoCompactWindow":"auto"}},"autoCompactWindow":300000}""")));
        Assert.Equal(100_000, W(Settings("""{"autoCompactWindow":20000}""")));
        Assert.Equal(200_000, W(Settings("""{"autoCompactWindow":900000}"""), "claude-haiku-4-5"));
        Assert.Equal(500_000, W(Settings("""{"env":{"CLAUDE_CODE_AUTO_COMPACT_WINDOW":"500k"}}""", perModel)));
        Assert.Equal(200_000, W(Settings("""{"env":{"CLAUDE_CODE_DISABLE_1M_CONTEXT":"1"}}""")));
        Assert.Equal(1_000_000, W(Settings("""{"autoCompactEnabled":false}""")));
        Assert.Equal(1_000_000, W(Settings("""{"env":{"DISABLE_AUTO_COMPACT":"1"}}""")));
        Assert.Equal(400_000, W(Settings("not json", """{"autoCompactWindow":"nonsense"}""")));
        Assert.False(Settings("""{"autoCompactEnabled":false}""").Usage(10, "claude-opus-5-6", null)!.Compacts);
        Assert.True(Settings().Usage(10, "claude-opus-5-6", null)!.Compacts);
    }

    [Fact]
    public void CodexCountsLikeCodex()
    {
        Assert.Equal("85% context left", Formatters.Context(ContextUsage.ForCodex(50_000, 258_400)!, Provider.Codex));
        Assert.Equal(0, ContextUsage.ForCodex(5000, 258_400)!.UsedPercent);
        Assert.Equal(100, ContextUsage.ForCodex(400_000, 258_400)!.UsedPercent);
        Assert.Null(ContextUsage.ForCodex(10, 12_000));
        Assert.Equal("38% context", Formatters.Context(new ContextUsage(152_000, 400_000, 38), Provider.Claude));
        Assert.Equal(["950", "152K", "1M", "1M", "1.2M"], new[] { 950, 152_400, 999_600, 1_000_000, 1_240_000 }.Select(Formatters.Tokens));
    }

    private static string Reply(string at, int input, int cached, bool sidechain = false) =>
        $$$$"""{"type":"assistant","timestamp":"{{{{at}}}}","isSidechain":{{{{(sidechain ? "true" : "false")}}}},"message":{"id":"m{{{{at}}}}","role":"assistant","model":"claude-opus-5-6","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":{{{{input}}}},"cache_read_input_tokens":{{{{cached}}}},"cache_creation_input_tokens":3,"output_tokens":900}}}""" + "\n";

    private const string Compaction =
        """{"type":"system","subtype":"compact_boundary","timestamp":"2026-09-24T12:05:00Z","isSidechain":false,"compactMetadata":{"trigger":"auto","preTokens":367000,"postTokens":51000}}""" + "\n";

    private static ClaudeTranscriptState State(string text)
    {
        var state = new ClaudeTranscriptState();
        foreach (var line in new LineFramer(ClaudeRecordDecoder.MaxLineBytes).Push(Encoding.UTF8.GetBytes(text))) state.Apply(ClaudeRecordDecoder.Decode(line));
        return state;
    }

    [Fact]
    public void ClaudeContextIsTheLatestMainReply()
    {
        var s = State(Reply("2026-09-24T12:00:00Z", 5, 90_000) + Reply("2026-09-24T12:01:00Z", 7, 120_000) + Reply("2026-09-24T12:02:00Z", 9, 4000, sidechain: true)
            + """{"type":"assistant","timestamp":"2026-09-24T12:03:00Z","isApiErrorMessage":true,"message":{"role":"assistant","model":"<synthetic>","content":[{"type":"text","text":"API Error"}],"usage":{"input_tokens":0}}}""" + "\n");
        Assert.Equal(120_010, s.ContextTokens);
        Assert.Equal("claude-opus-5-6", s.Model);
    }

    [Fact]
    public void CompactionClearsTheSizeUntilTheNextReply()
    {
        var before = Reply("2026-09-24T12:00:00Z", 5, 360_000) + Compaction;
        Assert.Null(State(before).ContextTokens);
        Assert.Null(State(before + Reply("2026-09-24T12:04:00Z", 5, 360_000)).ContextTokens);
        Assert.Equal(140_008, State(before + Reply("2026-09-24T12:06:00Z", 5, 140_000)).ContextTokens);
    }

    [Fact]
    public void CodexContextIsTheLastReading()
    {
        using var dir = new TempDir();
        var path = dir.Write("r.jsonl",
            """{"timestamp":"2026-09-24T12:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":900000},"last_token_usage":{"total_tokens":135200},"model_context_window":258400},"rate_limits":null}}""" + "\n"
            + """{"timestamp":"2026-09-24T12:01:00Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}""" + "\n"
            + """{"timestamp":"2026-09-24T12:02:00Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":null}}""" + "\n");
        // The new turn has no reading yet: the size comes from the turn before it.
        Assert.Equal(new ContextUsage(135_200, 258_400, 50), CodexRolloutScanner.Bootstrap(path)!.Value.State.Context);
    }

    [Fact]
    public void SessionsCarryTheirContext()
    {
        using var dir = new TempDir();
        var paths = new ClaudePaths(dir.Path, Path.Combine(dir.Path, "desktop"), Path.Combine(dir.Path, ".claude.json"));
        dir.Write("settings.json", """{"modelSettings":{"claude-opus-5-6":{"autoCompactWindow":500000}}}""");
        dir.Write("sessions/4242.json", """{"pid":4242,"sessionId":"s1","cwd":"/tmp/demo","kind":"interactive","entrypoint":"cli","status":"idle","version":"2.1.355","statusUpdatedAt":1790000000000}""");
        dir.Write("projects/-tmp-demo/s1.jsonl", Reply("2026-09-24T12:00:00Z", 97, 124_900)
            + """{"type":"user","timestamp":"2026-09-24T12:01:00Z","isSidechain":false,"message":{"role":"user","content":"next"}}""" + "\n");
        using var source = new ClaudeSessionSource(paths, new SourceIntegrationTests.FakeInspector { Alive = [4242] });
        ProviderSessions? last = null;
        source.Changed += b => last = b;
        source.Refresh();
        Assert.Equal(new ContextUsage(125_000, 500_000, 25, true), last!.Sessions.Single().Context);
    }
}

public class UpdateCheckTests
{
    private sealed class Reply(int status, string body) : IHttp
    {
        public Task<HttpResult?> GetAsync(Uri url, IReadOnlyDictionary<string, string> headers, TimeSpan timeout, CancellationToken ct = default) =>
            Task.FromResult<HttpResult?>(new HttpResult(status, [], Encoding.UTF8.GetBytes(body)));
    }

    [Fact]
    public void VersionsCompareByNumber()
    {
        Assert.True(AppVersion.Parse("0.10.0")!.CompareTo(AppVersion.Parse("v0.9.9")) > 0);
        Assert.Equal(0, AppVersion.Parse("1.0")!.CompareTo(AppVersion.Parse("1.0.0")));
        foreach (var bad in new[] { null, "", "v", "1", "1.x", "1..2", "0.3.0-beta", "0.3.0/../x", "1.2.3.4.5" }) Assert.Null(AppVersion.Parse(bad));
    }

    [Theory]
    [InlineData(200, """{"tag_name":"v0.4.0","draft":false,"prerelease":false,"html_url":"https://example.com/x"}""", "0.4.0")]
    [InlineData(200, """{"tag_name":"v0.4.0","prerelease":true}""", null)]
    [InlineData(200, """{"tag_name":"nightly"}""", null)]
    [InlineData(200, "<html>", null)]
    [InlineData(403, """{"tag_name":"v0.4.0"}""", null)]
    public async Task ReadsTheLatestRelease(int status, string body, string? version) =>
        Assert.Equal(version, (await UpdateCheck.LatestAsync(new Reply(status, body), "0.3.0"))?.ToString());

    [Fact]
    public void AsksOnceADay()
    {
        var now = Fx.T("2026-09-24T12:00:00Z");
        Assert.Equal("https://github.com/khudayarovich/claudex-bar/releases/tag/v0.4.0", UpdateCheck.Page(new AppVersion(0, 4, 0)));
        Assert.True(UpdateCheck.IsDue(null, null, now));
        Assert.False(UpdateCheck.IsDue(now.AddHours(-1), null, now));
        Assert.True(UpdateCheck.IsDue(now.AddHours(-25), null, now));
        Assert.False(UpdateCheck.IsDue(null, now.AddMinutes(-10), now));
        Assert.True(UpdateCheck.IsDue(now.AddHours(25), null, now));
    }
}
