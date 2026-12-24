using System.Globalization;
using System.Security;
using Microsoft.Win32;

namespace ClaudexBar.Core;

public enum LampMode { Off, Dim, Steady, Breathing, Blinking }

public readonly record struct LampTriple(LampMode Red, LampMode Yellow, LampMode Green)
{
    public static readonly LampTriple AllOff = new(LampMode.Off, LampMode.Off, LampMode.Off);

    public static LampTriple From(AgentLamps l) => new(
        l.Red ? LampMode.Blinking : LampMode.Off,
        l.Yellow == YellowLamp.Fresh ? LampMode.Steady : l.Yellow == YellowLamp.Parked ? LampMode.Dim : LampMode.Off,
        l.Green ? LampMode.Breathing : LampMode.Off);

    public static LampTriple Single(SessionState state, bool fresh) => state.Kind switch
    {
        StateKind.NeedsAttention => new(LampMode.Blinking, LampMode.Off, LampMode.Off),
        StateKind.WaitingForUser => new(LampMode.Off, fresh ? LampMode.Steady : LampMode.Dim, LampMode.Off),
        _ => new(LampMode.Off, LampMode.Off, LampMode.Breathing),
    };

    public bool IsAllOff => Red == LampMode.Off && Yellow == LampMode.Off && Green == LampMode.Off;
}

public enum UsageLevel { Normal, Elevated, High, Critical }

public static class Formatters
{
    public static UsageLevel Level(double? percent) =>
        (percent ?? 0) >= 100 ? UsageLevel.Critical : (percent ?? 0) >= 80 ? UsageLevel.High
        : (percent ?? 0) >= 50 ? UsageLevel.Elevated : UsageLevel.Normal;

    public static string Elapsed(DateTimeOffset since, DateTimeOffset now) =>
        now - since < TimeSpan.FromSeconds(5) ? "now" : Durations.Short(now - since);

    public static string Countdown(TimeSpan interval)
    {
        long s = Math.Max(0, (long)interval.TotalSeconds);
        if (s < 60) return "<1m";
        long d = s / 86_400, h = s % 86_400 / 3600, m = s % 3600 / 60;
        if (d > 0) return h > 0 ? $"{d}d {h}h" : $"{d}d";
        if (h > 0) return m > 0 ? $"{h}h {m}m" : $"{h}h";
        return $"{m}m";
    }

    public static string? Reset(UsageWindow w, DateTimeOffset now)
    {
        if (w.IsReset) return "reset";
        if (w.ResetsAt is not { } r || r <= now) return null;
        return (w.ResetIsEstimate ? "≈ " : "") + "resets in " + Countdown(r - now);
    }

    public static string? ShortReset(UsageWindow w, DateTimeOffset now)
    {
        if (w.IsReset) return "reset";
        if (w.ResetsAt is not { } r || r <= now) return null;
        return (w.ResetIsEstimate ? "≈" : "") + "↻ " + Countdown(r - now);
    }

    public static string Percent(double? v) => v is { } p ? $"{(int)Math.Round(p)}%" : "—";

    /// <summary>"950", "152K", "1M", "1.2M".</summary>
    public static string Tokens(int n)
    {
        if (n < 1000) return n.ToString(CultureInfo.InvariantCulture);
        if (n < 999_500) return $"{(int)Math.Round(n / 1000.0, MidpointRounding.AwayFromZero)}K";
        return (Math.Round(n / 100_000.0, MidpointRounding.AwayFromZero) / 10).ToString("0.#", CultureInfo.InvariantCulture) + "M";
    }

    /// <summary>"38% context" for Claude; "72% context left" for Codex.</summary>
    public static string Context(ContextUsage c, Provider p) => p.ShowsRemainingUsage()
        ? $"{(int)Math.Round(100 - c.UsedPercent, MidpointRounding.AwayFromZero)}% context left"
        : $"{(int)Math.Round(c.UsedPercent, MidpointRounding.AwayFromZero)}% context";

    /// <summary>"5h runs out around 15:40 at this pace".</summary>
    public static string? Forecast(UsageWindow w, DateTimeOffset now, ClockStyle? clock = null) =>
        w.Forecast is { } f ? $"{w.Label} runs out around {(clock ?? ClockStyle.System).Text(f.RunsOutAt, now)} at this pace" : null;

    /// <summary>The same for a narrow column: a time on another day leaves no room for "at this pace".</summary>
    public static string? ShortForecast(UsageWindow w, DateTimeOffset now, ClockStyle? clock = null)
    {
        clock ??= ClockStyle.System;
        if (w.Forecast is not { } f) return null;
        return clock.IsSameDay(f.RunsOutAt, now) ? Forecast(w, now, clock) : $"{w.Label} runs out around {clock.Text(f.RunsOutAt, now)}";
    }

    // MARK: Per provider

    /// <summary>"32%" for Claude; "68% left" for Codex.</summary>
    public static string Usage(UsageWindow w, Provider p)
    {
        if (!p.ShowsRemainingUsage()) return Percent(w.UsedPercent) + (w.IsAtLeast ? "+" : "");
        if (w.RemainingPercent is not { } left) return "—";
        return w.HasSliverLeft ? "<1% left" : $"{(int)Math.Round(left, MidpointRounding.ToEven)}% left";
    }

    /// <summary>"resets in 2h 13m" for Claude; "resets 12:44 on 28 Dec" for Codex.</summary>
    public static string? Reset(UsageWindow w, Provider p, DateTimeOffset now, ClockStyle? clock = null)
    {
        if (!p.ShowsRemainingUsage() || w.IsReset) return Reset(w, now);
        return w.ResetsAt is { } r && r > now ? "resets " + (clock ?? ClockStyle.System).Text(r, now) : null;
    }

    /// <summary>The same for tight columns: "↻ 2h 13m", "↻ 12:44 on 28 Dec".</summary>
    public static string? ShortReset(UsageWindow w, Provider p, DateTimeOffset now, ClockStyle? clock = null)
    {
        if (!p.ShowsRemainingUsage() || w.IsReset) return ShortReset(w, now);
        return w.ResetsAt is { } r && r > now ? "↻ " + (clock ?? ClockStyle.System).Text(r, now) : null;
    }
}

/// <summary>Reset times the way Codex writes them: "14:05" today, "14:05 on 28 Dec" on other days,
/// or "2:05 PM" when the system uses a 12-hour clock.</summary>
public sealed record ClockStyle(TimeZoneInfo Zone, bool Uses24Hour)
{
    public static ClockStyle System => new(TimeZoneInfo.Local, SystemUses24Hour());

    public string Text(DateTimeOffset date, DateTimeOffset now)
    {
        var d = TimeZoneInfo.ConvertTime(date, Zone);
        var time = d.ToString(Uses24Hour ? "HH:mm" : "h:mm tt", CultureInfo.InvariantCulture);
        return IsSameDay(date, now) ? time : $"{time} on {d.ToString("d MMM", CultureInfo.InvariantCulture)}";
    }

    public bool IsSameDay(DateTimeOffset a, DateTimeOffset b) =>
        TimeZoneInfo.ConvertTime(a, Zone).Date == TimeZoneInfo.ConvertTime(b, Zone).Date;

    /// <summary>The app runs without culture data, so the user's time format comes from the registry.</summary>
    private static bool SystemUses24Hour()
    {
        if (!OperatingSystem.IsWindows()) return true;
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Control Panel\International");
            return key?.GetValue("sShortTime") is not string format || !format.Contains('t');
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or SecurityException) { return true; }
    }
}

public enum PeekKind { Attention, Usage, Forecast, Finished }

public sealed record PeekEvent(string Key, PeekKind Kind, Provider Provider, LampColor Lamp, string Title, string Detail,
    string? SessionId, DateTimeOffset CreatedAt)
{
    public Guid Id { get; init; } = Guid.NewGuid();
    public int Priority => Kind switch { PeekKind.Attention => 3, PeekKind.Finished => 1, _ => 2 };
    public TimeSpan Duration => Kind switch
    {
        PeekKind.Attention => TimeSpan.FromSeconds(5),
        PeekKind.Usage or PeekKind.Forecast => TimeSpan.FromSeconds(4),
        _ => TimeSpan.FromSeconds(3),
    };
}

/// <summary>Turns snapshot changes into peek events. What a provider first reports after launch never peeks.</summary>
public sealed class PeekEventDetector
{
    public TimeSpan FinishedMinimumTurn { get; init; } = TimeSpan.FromSeconds(20);
    private Dictionary<string, AgentSession> _previous = [];
    private readonly HashSet<Provider> _reported = [];
    /// <summary>Highest threshold already announced per window (0 = none).</summary>
    private readonly Dictionary<string, double> _announced = [];
    private static readonly double[] Thresholds = [80, 100];
    /// <summary>Per window: the reset its early-limit warning belongs to, and the reading that first called for one.</summary>
    private readonly Dictionary<string, DateTimeOffset> _warned = [], _warningSince = [];

    /// <summary><paramref name="reporting"/> lists the providers whose first scan is done; null means every
    /// provider with sessions.</summary>
    public List<PeekEvent> Diff(IReadOnlyList<AgentSession> sessions, DateTimeOffset now, IReadOnlyCollection<Provider>? reporting = null)
    {
        var events = new List<PeekEvent>();
        foreach (var s in sessions)
        {
            if (!_reported.Contains(s.Provider)) continue;
            _previous.TryGetValue(s.Id, out var prev);
            var name = $"{s.Provider.DisplayName()} · {s.Project ?? s.Title}";
            if (s.State.Kind == StateKind.NeedsAttention && prev?.State != s.State)
                events.Add(new PeekEvent($"attn:{s.Id}", PeekKind.Attention, s.Provider, LampColor.Red, name,
                    AttentionDetail(s.State.Reason!, s.Activity), s.Id, now));
            else if (s.State.Kind == StateKind.WaitingForUser && prev is { State.Kind: StateKind.Working }
                     && now - prev.StateSince >= FinishedMinimumTurn)
                events.Add(new PeekEvent($"done:{s.Id}", PeekKind.Finished, s.Provider, LampColor.Yellow,
                    $"Done · {s.Project ?? s.Title}", s.Provider.DisplayName(), s.Id, now));
        }
        _previous = sessions.DistinctBy(s => s.Id).ToDictionary(s => s.Id);
        _reported.UnionWith(reporting ?? []);
        _reported.UnionWith(sessions.Select(s => s.Provider));
        return events;
    }

    private static string AttentionDetail(AttentionReason r, string activity) => r.Kind switch
    {
        AttentionKind.Approval => "needs approval" + (r.Tool is null ? "" : $" — {r.Tool}"),
        AttentionKind.Question => "has a question" + (r.Detail is null ? "" : $" — {r.Detail}"),
        AttentionKind.UsageLimit => "hit the usage limit",
        _ => activity,
    };

    public List<PeekEvent> Diff(UsageSnapshot usage, DateTimeOffset now)
    {
        var events = new List<PeekEvent>();
        foreach (var p in ProviderInfo.All)
            foreach (var w in usage[p].Windows)
            {
                if (w.IsExtra || w.UsedPercent is not { } v) continue;
                var key = $"{p}:{w.Id}";
                double crossed = Thresholds.LastOrDefault(t => v >= t);
                if (ForecastWarning(w, key, p, v, now) is { } warning) events.Add(warning);
                if (!_announced.TryGetValue(key, out var before)) _announced[key] = crossed;
                else if (crossed > before)
                {
                    _announced[key] = crossed;
                    var name = $"{p.DisplayName()} {w.Label}";
                    var reset = Formatters.Reset(w, p, now) is { } r ? $" · {r}" : "";
                    events.Add(new PeekEvent($"usage:{key}", PeekKind.Usage, p, crossed >= 100 ? LampColor.Red : LampColor.Yellow,
                        p.ShowsRemainingUsage() ? $"{name}: {Formatters.Usage(w, p)}" : $"{name} at {(int)crossed}%",
                        (crossed >= 100 ? "limit reached" : "usage is high") + reset, null, now));
                }
                // Clearly back below, not just two sources rounding differently.
                else if (v < before - 5) _announced[key] = crossed;
            }
        return events;
    }

    /// <summary>Once per window, when two readings in a row say the limit comes before the reset. Not at
    /// launch, not early in a window, and not after the 80 % alert, which says the same.</summary>
    private PeekEvent? ForecastWarning(UsageWindow w, string key, Provider p, double used, DateTimeOffset now)
    {
        if (w is not { Forecast: { BeforeReset: true } f, ResetsAt: { } reset } || f.RunsOutAt <= now || used < 25 || used >= Thresholds[0])
        {
            _warningSince.Remove(key);
            return null;
        }
        if (_warned.TryGetValue(key, out var known) && (known - reset).Duration() < (w.WindowDuration ?? TimeSpan.Zero) * 0.1) return null;
        if (!_announced.ContainsKey(key))
        {
            _warned[key] = reset;
            return null;
        }
        if (!_warningSince.TryGetValue(key, out var first))
        {
            _warningSince[key] = w.FetchedAt;
            return null;
        }
        if (w.FetchedAt - first < TimeSpan.FromMinutes(2)) return null;
        _warned[key] = reset;
        _warningSince.Remove(key);
        return new PeekEvent($"forecast:{key}", PeekKind.Forecast, p, LampColor.Yellow,
            $"{p.DisplayName()} {w.Label} runs out around {ClockStyle.System.Text(f.RunsOutAt, now)}", "at this pace", null, now);
    }
}

/// <summary>Priority queue of peeks with coalescing, preemption and hover-hold.</summary>
public sealed class PeekQueue
{
    public enum EffectKind { None, Show, Hide }

    public readonly record struct Effect(EffectKind Kind, PeekEvent? Event = null)
    {
        public static readonly Effect Nothing = new(EffectKind.None);
        public static readonly Effect HideIsland = new(EffectKind.Hide);
    }

    public PeekEvent? Current { get; private set; }
    public DateTimeOffset? ShownAt { get; private set; }
    public DateTimeOffset? Deadline { get; private set; }
    public List<PeekEvent> Queued { get; } = [];
    public bool IsHeld { get; private set; }
    private TimeSpan? _heldRemaining;

    public Effect Enqueue(PeekEvent e, DateTimeOffset now)
    {
        if (Current is { } cur && cur.Key == e.Key)
        {
            Current = cur with { Title = e.Title, Detail = e.Detail, Lamp = e.Lamp };
            if (!IsHeld) Deadline = Max(Deadline ?? now, now.AddSeconds(2));
            return new Effect(EffectKind.Show, Current);
        }
        Queued.RemoveAll(q => q.Key == e.Key);
        if (Current is null) return Show(e, now);
        bool canPreempt = !IsHeld && now - (ShownAt ?? now) >= TimeSpan.FromSeconds(1.2);
        if (e.Priority > Current.Priority && canPreempt)
        {
            if (Current.Kind != PeekKind.Finished) Insert(Current);
            return Show(e, now);
        }
        Insert(e);
        return Effect.Nothing;
    }

    public Effect Expire(DateTimeOffset now)
    {
        if (IsHeld || Deadline is not { } d || now < d.AddMilliseconds(-50)) return Effect.Nothing;
        Current = null;
        ShownAt = null;
        Deadline = null;
        while (Queued.Count > 0)
        {
            var next = Queued[0];
            Queued.RemoveAt(0);
            if (now - next.CreatedAt <= TimeSpan.FromSeconds(30)) return Show(next, now);
        }
        return Effect.HideIsland;
    }

    public void Hold(DateTimeOffset now)
    {
        if (IsHeld || Current is null) return;
        IsHeld = true;
        _heldRemaining = Deadline is { } d ? Max(d, now) - now : null;
        Deadline = null;
    }

    public void Release(DateTimeOffset now)
    {
        if (!IsHeld) return;
        IsHeld = false;
        if (Current is not null) Deadline = now + TimeSpan.FromSeconds(Math.Max(1.5, _heldRemaining?.TotalSeconds ?? 1.5));
        _heldRemaining = null;
    }

    public void Clear()
    {
        Current = null;
        ShownAt = null;
        Deadline = null;
        Queued.Clear();
        IsHeld = false;
        _heldRemaining = null;
    }

    private Effect Show(PeekEvent e, DateTimeOffset now)
    {
        Current = e;
        ShownAt = now;
        Deadline = now + e.Duration;
        return new Effect(EffectKind.Show, e);
    }

    private void Insert(PeekEvent e)
    {
        Queued.Add(e);
        Queued.Sort((a, b) => a.Priority != b.Priority ? b.Priority.CompareTo(a.Priority) : a.CreatedAt.CompareTo(b.CreatedAt));
        if (Queued.Count > 5) Queued.RemoveRange(5, Queued.Count - 5);
    }

    private static DateTimeOffset Max(DateTimeOffset a, DateTimeOffset b) => a > b ? a : b;
}
