using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace ClaudexBar.Core;

/// <summary>Where a limit is heading at the current pace.</summary>
/// <param name="RunsOutAt">When the limit would be reached, rounded so it doesn't jump with every reading.</param>
/// <param name="BeforeReset">Whether that is before the window resets; null when the reset time isn't known.</param>
public sealed record UsageForecast(DateTimeOffset RunsOutAt, bool? BeforeReset);

/// <summary>ClaudexBar's own record of usage readings, kept to work out the pace. Percentages and times only.</summary>
public sealed class UsageHistory
{
    /// <summary>One reading: seconds since 1970, percent used.</summary>
    public readonly record struct Sample(double T, double V);

    public sealed class Window
    {
        /// <summary>First reading of the current window: it can't have started later.</summary>
        public double Since { get; set; }
        public double? ResetsAt { get; set; }
        public List<Sample> Samples { get; set; } = [];
    }

    public int Version { get; set; } = 1;
    public Dictionary<string, string> Accounts { get; set; } = [];
    public Dictionary<string, Window> Series { get; set; } = [];

    private static double Seconds(DateTimeOffset d) => d.ToUnixTimeMilliseconds() / 1000.0;
    private static DateTimeOffset Date(double seconds) => DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(seconds * 1000));

    /// <summary>Adds a provider's readings and returns the usage with a forecast on each window that has one.</summary>
    public ProviderUsage Record(ProviderUsage usage)
    {
        var provider = usage.Provider.ToString();
        if (usage.AccountTag is { } account)
        {
            // Another account's readings say nothing about this one's pace.
            if (Accounts.TryGetValue(provider, out var known) && known != account)
                foreach (var key in Series.Keys.Where(k => k.StartsWith(provider + ".", StringComparison.Ordinal)).ToList()) Series.Remove(key);
            Accounts[provider] = account;
        }
        return usage with { Windows = usage.Windows.Select(w => w with { Forecast = Add(provider + "." + w.Id, w) }).ToList() };
    }

    private UsageForecast? Add(string key, UsageWindow w)
    {
        if (w.IsExtra || w.UsedPercent is not { } used || w.WindowDuration is not { TotalHours: >= 1 } length) return null;
        if (w.IsReset)
        {
            Series.Remove(key);
            return null;
        }
        double duration = length.TotalSeconds;
        var sample = new Sample(Seconds(w.FetchedAt), used);
        double? reset = w is { ResetIsEstimate: false, ResetsAt: { } r } ? Seconds(r) : null;
        if (!Series.TryGetValue(key, out var s) || s.Samples.Count == 0)
            Series[key] = s = new Window { Since = sample.T, ResetsAt = reset, Samples = [sample] };
        else if (sample.T > s.Samples[^1].T)
        {
            var last = s.Samples[^1];
            bool dropped = used < last.V - 5 || (used <= 0 && last.V > 0);
            bool moved = reset - s.ResetsAt > duration * 0.1;
            if (dropped || moved || sample.T - last.T > duration)
                Series[key] = s = new Window { Since = sample.T, ResetsAt = reset, Samples = [sample] };
            else
            {
                double lookback = Lookback(duration);
                // Codex logs a reading every few seconds while it works; a point per minute is plenty.
                if (s.Samples.Count >= 2 && last.T - s.Samples[^2].T < lookback / 60) s.Samples.RemoveAt(s.Samples.Count - 1);
                s.Samples.Add(sample);
                // Keep one older reading, to know the value where the lookback starts.
                int first = s.Samples.FindIndex(x => x.T >= sample.T - lookback * 1.5);
                if (first > 1) s.Samples.RemoveRange(0, first - 1);
                s.ResetsAt = reset ?? s.ResetsAt;
            }
        }
        return Forecast(s, w, duration);
    }

    /// <summary>How far back the pace is measured: the last hour of a 5-hour window; a full day for a
    /// weekly one, so nights count too.</summary>
    private static double Lookback(double duration) => duration switch
    {
        <= 6 * 3600 => 3600,
        <= 2 * 86_400 => 4 * 3600,
        <= 8 * 86_400 => 86_400,
        _ => 3 * 86_400,
    };

    private static UsageForecast? Forecast(Window s, UsageWindow w, double duration)
    {
        Sample first = s.Samples[0], last = s.Samples[^1], start = first;
        if (last.V is < 10 or >= 100) return null;
        double lookback = Lookback(duration), from = last.T - lookback;
        if (first.T <= from && s.Samples.FindIndex(x => x.T > from) is > 0 and var j)
        {
            Sample a = s.Samples[j - 1], b = s.Samples[j];
            start = new Sample(from, a.V + (b.V - a.V) * (from - a.T) / (b.T - a.T));
        }
        double span = last.T - start.T, perSecond;
        if (span >= (duration <= 6 * 3600 ? lookback / 3 : lookback * 0.85))
        {
            if (last.V - start.V < 2) return null;   // barely moving
            perSecond = (last.V - start.V) / span;
        }
        else if (w is { ResetIsEstimate: false, ResetsAt: { } reset })
        {
            // Not enough readings yet: use the average since the window started.
            double elapsed = last.T - (Seconds(reset) - duration);
            if (elapsed < Math.Max(duration * 0.1, lookback / 2)) return null;
            perSecond = last.V / elapsed;
        }
        else return null;
        double left = (100 - last.V) / perSecond, runsOut = last.T + left;
        double step = duration <= 86_400 ? 300 : left < 12 * 3600 ? 900 : 3600;
        // A small margin, so it doesn't flip back and forth around the reset.
        bool? beforeReset = w.ResetsAt is { } at ? runsOut < Seconds(at) - duration * 0.02 : runsOut >= s.Since + duration ? false : null;
        return new UsageForecast(Date(Math.Round(runsOut / step, MidpointRounding.AwayFromZero) * step), beforeReset);
    }

    /// <summary>A short tag that tells accounts apart without storing their id.</summary>
    public static string? TagFor(string? accountId) =>
        accountId is null ? null : Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(accountId)).AsSpan(0, 6));
}

/// <summary>Keeps the history in ClaudexBar's own folder.</summary>
public sealed class UsageHistoryStore(string path)
{
    public static UsageHistoryStore Standard() => new(System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "ClaudexBar", "usage-history.json"));

    public string Path { get; } = path;

    public UsageHistory Load()
    {
        try
        {
            if (new FileInfo(Path) is { Exists: true, Length: < 4 << 20 }
                && JsonSerializer.Deserialize<UsageHistory>(File.ReadAllText(Path)) is { Version: 1, Accounts: not null, Series: not null } h
                && h.Series.Values.All(s => s?.Samples is not null)) return h;
        }
        catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { }
        return new UsageHistory();
    }

    public void Save(UsageHistory history)
    {
        try
        {
            Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path)!);
            var draft = Path + ".new";
            File.WriteAllText(draft, JsonSerializer.Serialize(history));
            File.Move(draft, Path, overwrite: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}
