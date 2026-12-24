using System.Text;
using ClaudexBar.Core;
using Xunit;

namespace ClaudexBar.Core.Tests;

public class CodexDisplayTests
{
    private readonly DateTimeOffset _now = Fx.T("2026-09-24T23:00:00Z");
    private static readonly ClockStyle Utc24 = new(TimeZoneInfo.Utc, true), Utc12 = new(TimeZoneInfo.Utc, false);

    private UsageWindow Window(double? used, double? resetIn = null) => new("codex.300", WindowKind.Session5h, "5h", used,
        resetIn is { } s ? _now.AddSeconds(s) : null, TimeSpan.FromHours(5), UsageSource.CodexWham, _now);

    private CodexMergedUsage Merged(string json) =>
        CodexUsageParser.Merge([CodexUsageParser.ParseWham(Encoding.UTF8.GetBytes(json), _now)!], _now);

    [Fact]
    public void CodexShowsWhatIsLeftAndClaudeWhatIsUsed()
    {
        Assert.Equal("68% left", Formatters.Usage(Window(32), Provider.Codex));
        Assert.Equal("32%", Formatters.Usage(Window(32), Provider.Claude));
        Assert.Equal("0% left", Formatters.Usage(Window(130), Provider.Codex));
        Assert.Equal("—", Formatters.Usage(Window(null), Provider.Codex));
        Assert.Equal(0.32, Window(32).Fraction);   // the rings fill with usage on both sides
        Assert.Equal(0.68, Window(32).BarFraction(Provider.Codex));
        Assert.Equal(0.32, Window(32).BarFraction(Provider.Claude));
        Assert.Equal(1, Window(0).BarFraction(Provider.Codex));
        Assert.Equal(0, Window(130).BarFraction(Provider.Codex));
        Assert.Null(Window(null).BarFraction(Provider.Codex));
    }

    [Fact]
    public void CodexResetIsAClockTime()
    {
        Assert.Equal("resets 23:30", Formatters.Reset(Window(1, 1800), Provider.Codex, _now, Utc24));
        Assert.Equal("resets 01:00 on 25 Sep", Formatters.Reset(Window(1, 7200), Provider.Codex, _now, Utc24));
        Assert.Equal("↻ 11:30 PM", Formatters.ShortReset(Window(1, 1800), Provider.Codex, _now, Utc12));
        Assert.Equal("12:00 AM on 25 Sep", Utc12.Text(_now.AddHours(1), _now));
        Assert.Equal("resets in 30m", Formatters.Reset(Window(1, 1800), Provider.Claude, _now));
        Assert.Null(Formatters.Reset(Window(1, -5), Provider.Codex, _now, Utc24));
    }

    [Theory]
    [InlineData("{\"has_credits\":true,\"unlimited\":false,\"balance\":\"119.6\"}", "120 credits")]
    [InlineData("{\"has_credits\":true,\"unlimited\":true,\"balance\":null}", "Unlimited")]
    [InlineData("{\"has_credits\":true,\"unlimited\":false,\"balance\":\"0\"}", "Available")]
    [InlineData("{\"has_credits\":false,\"unlimited\":false,\"balance\":\"5\"}", null)]
    [InlineData("null", null)]
    public void CreditsRow(string credits, string? expected) =>
        Assert.Equal(expected, Merged($"{{\"plan_type\":\"plus\",\"rate_limit\":null,\"credits\":{credits}}}").Notes.SingleOrDefault()?.Value);

    private CodexMergedUsage Spend(string unit, string limit, string used, int left, bool reached) => Merged(
        $"{{\"plan_type\":\"team\",\"rate_limit\":null,\"spend_control\":{{\"reached\":{(reached ? "true" : "false")},\"individual_limit\":"
        + $"{{\"unit\":\"{unit}\",\"limit\":\"{limit}\",\"used\":\"{used}\",\"remaining_percent\":{left},\"reset_at\":1790431976}}}}}}");

    [Fact]
    public void MonthlySpendRow()
    {
        var credits = Spend("credit", "5000", "1250.4", 75, false);
        Assert.Equal(("Monthly credit limit", "1,250 of 5,000 credits used", 25d),
            (credits.Windows.Single().Label, credits.Windows[0].Detail, credits.Windows[0].UsedPercent));
        Assert.False(credits.LimitReached);

        var sliver = Spend("usd", "50", "49.995", 0, false);
        Assert.Equal("$50.00 of $50.00 used", sliver.Windows.Single().Detail);
        Assert.Equal("<1% left", Formatters.Usage(sliver.Windows[0], Provider.Codex));
        Assert.Equal(UsageLevel.High, Formatters.Level(sliver.Windows[0].UsedPercent));
        Assert.False(sliver.LimitReached);

        Assert.True(Spend("usd", "50", "50", 0, true).LimitReached);
        var unlimited = Spend("usd", "unlimited", "12.5", 100, false);
        Assert.Empty(unlimited.Windows);
        Assert.Equal("$12.50 used · No limit", unlimited.Notes.Single().Value);
    }

    [Fact]
    public void ModelLimitsNeverDriveTheRingOrPopOuts()
    {
        UsageSnapshot Usage(int spark)
        {
            var m = Merged("{\"plan_type\":\"pro\",\"rate_limit\":{\"primary_window\":{\"used_percent\":10,\"limit_window_seconds\":18000}},"
                + "\"additional_rate_limits\":[{\"limit_name\":\"Spark\",\"metered_feature\":\"x\",\"rate_limit\":{\"primary_window\":{\"used_percent\":"
                + spark + ",\"limit_window_seconds\":604800}}}]}");
            Assert.False(m.LimitReached);
            Assert.Equal(["5h", "Spark Weekly"], m.Windows.Select(w => w.Label));
            return UsageSnapshot.Empty with { Codex = new ProviderUsage(Provider.Codex, m.Plan, m.Windows, m.LimitReached, UsageStatus.Ok, _now) };
        }
        var d = new PeekEventDetector();
        Assert.Empty(d.Diff(Usage(10), _now));
        var full = Usage(100);
        Assert.Empty(d.Diff(full, _now));
        Assert.Equal("5h", full.Codex.MostConstrained?.Label);
        Assert.Equal("Pro 200", full.Codex.Plan);
    }

    [Fact]
    public void PopOutSaysWhatIsLeft()
    {
        UsageSnapshot Usage(double used) =>
            UsageSnapshot.Empty with { Codex = new ProviderUsage(Provider.Codex, null, [Window(used)], false, UsageStatus.Ok, _now) };
        var d = new PeekEventDetector();
        d.Diff(Usage(50), _now);
        Assert.Equal("Codex 5h: 18% left", d.Diff(Usage(82), _now).Single().Title);
        Assert.Equal("limit reached", d.Diff(Usage(100), _now).Single().Detail);
    }

    [Theory]
    [InlineData(299, "5h")]
    [InlineData(10_079, "Weekly")]
    [InlineData(44_640, "Monthly")]
    [InlineData(527_040, "Annual")]
    [InlineData(180, "3h")]
    public void WindowsAreNamedLikeCodexNamesThem(double minutes, string label) => Assert.Equal(label, WindowLabeler.Label(minutes));

    [Fact]
    public void CreditsWithoutWindowsDoNotEraseTheLastKnownWindows()
    {
        string Line(string body) =>
            $"{{\"timestamp\":\"2026-09-24T22:00:00Z\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"token_count\",\"rate_limits\":{{\"limit_id\":\"codex\",{body}}}}}}}\n";
        var text = Line("\"primary\":{\"used_percent\":12,\"window_minutes\":300}")
            + Line("\"primary\":null,\"credits\":{\"has_credits\":true,\"unlimited\":false,\"balance\":\"5\"}");
        using var dir = new TempDir();
        dir.Write("sessions/2026/09/24/rollout-a.jsonl", text);
        Assert.Equal([12], CodexRolloutScanner.LatestRateLimits(new CodexPaths(dir.Path))!.Limits.Windows.Select(w => w.UsedPercent));

        var s = new CodexThreadState();
        foreach (var line in text.Split('\n', StringSplitOptions.RemoveEmptyEntries))
            s.Apply(CodexRecordDecoder.Decode(JsonLine.Complete(Encoding.UTF8.GetBytes(line))));
        Assert.Equal([12], s.RateLimits!.Windows.Select(w => w.UsedPercent));
    }
}
