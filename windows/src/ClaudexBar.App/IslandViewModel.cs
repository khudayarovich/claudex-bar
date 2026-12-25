using ClaudexBar.Core;

namespace ClaudexBar.App;

/// <summary>A note is a plain "label … value" line without a bar (Codex credits).</summary>
internal sealed record UsageRowModel(string Id, string Label, string PercentText, double? Fraction, UsageLevel Level, string? ResetText,
    string Help, bool IsNote = false, bool IsOld = false);

internal sealed record ProviderSummary(
    Provider Provider,
    LampTriple Lamps,
    AgentLamps Counts,
    double? Ring,
    UsageLevel RingLevel,
    string? Plan,
    IReadOnlyList<UsageRowModel> Usage,
    string? UsageNote)
{
    /// <summary>"5h runs out around 15:40 at this pace", when that may come before the reset.</summary>
    public string? Forecast { get; init; }
    public string? ForecastHelp { get; init; }
    /// <summary>How to get current numbers, when these are old.</summary>
    public UsageHint? Hint { get; init; }
    public LoginState Login { get; init; }
    public int Lines => Math.Max(1, Usage.Count) + (Forecast is null && Hint is null ? 0 : 1);

    public bool SameAs(ProviderSummary? o) =>
        o is not null && o.Provider == Provider && o.Lamps == Lamps && o.Counts == Counts && o.Ring == Ring &&
        o.RingLevel == RingLevel && o.Plan == Plan && o.UsageNote == UsageNote && o.Forecast == Forecast && o.Hint == Hint && o.Login == Login && o.Usage.SequenceEqual(Usage);
}

internal sealed record ContextModel(string Text, double Fraction, bool IsHigh, string Help)
{
    public static ContextModel From(ContextUsage c, Provider p) => new(Formatters.Context(c, p), Math.Round(c.UsedPercent) / 100, c.UsedPercent >= 80,
        $"{Formatters.Tokens(c.Tokens)} of {Formatters.Tokens(c.Window)} tokens in context"
            + (c.Compacts ? " · Claude Code compacts it when it's nearly full" : ""));
}

internal sealed record SessionRowModel(string Id, Provider Provider, LampTriple Lamps, string Title, string Activity,
    DateTimeOffset Since, string Badge, bool IsAttention, ContextModel? Context);

/// <summary>Display-ready state derived from the engine's snapshots.</summary>
internal sealed class IslandViewModel
{
    public event Action? Changed;
    public event Action<List<PeekEvent>>? Peek;

    public ProviderSummary Claude { get; private set; } = Empty(Provider.Claude);
    public ProviderSummary Codex { get; private set; } = Empty(Provider.Codex);
    public IReadOnlyList<SessionRowModel> Rows { get; private set; } = [];
    public int HiddenRows { get; private set; }
    public DateTimeOffset? LastUpdate { get; private set; }
    /// <summary>A newer release of ClaudexBar.</summary>
    public AppVersion? Update { get; private set; }
    public LampPolicy Policy { get; set; } = LampPolicy.Default;
    /// <summary>Whether a tool's sign-in page is open in the browser.</summary>
    public Func<Provider, bool> IsSigningIn { get; set; } = _ => false;

    private SessionSnapshot _sessions = SessionSnapshot.Empty;
    private UsageSnapshot _usage = UsageSnapshot.Empty;
    private readonly PeekEventDetector _detector = new();
    private Dictionary<string, AgentSession> _byId = [];
    public const int MaxRows = 6;
    public const int MaxUsageRows = 5;

    private static ProviderSummary Empty(Provider p) =>
        new(p, LampTriple.AllOff, new AgentLamps(p), null, UsageLevel.Normal, null, [], null);

    public ProviderSummary Summary(Provider p) => p == Provider.Claude ? Claude : Codex;
    public AgentSession? Session(string id) => _byId.GetValueOrDefault(id);

    public int UsageRowCount => Math.Max(Claude.Lines, Codex.Lines);

    public void Apply(SessionSnapshot s)
    {
        _sessions = s;
        _byId = s.Sessions.DistinctBy(x => x.Id).ToDictionary(x => x.Id);
        Recompute(DateTimeOffset.UtcNow);
        var events = _detector.Diff(s.Sessions, DateTimeOffset.UtcNow, s.Reporting);
        if (events.Count > 0) Peek?.Invoke(events);
    }

    public void Apply(UsageSnapshot u)
    {
        _usage = u;
        Recompute(DateTimeOffset.UtcNow);
        var events = _detector.Diff(u, DateTimeOffset.UtcNow);
        if (events.Count > 0) Peek?.Invoke(events);
    }

    public void SetUpdate(AppVersion? version)
    {
        Update = version;
        Changed?.Invoke();
    }

    public void Tick() => Recompute(DateTimeOffset.UtcNow);

    private void Recompute(DateTimeOffset now)
    {
        var lamps = Aggregator.Lamps(_sessions.Sessions, now, Policy);
        var claude = MakeSummary(Provider.Claude, lamps[Provider.Claude], now);
        var codex = MakeSummary(Provider.Codex, lamps[Provider.Codex], now);
        var ordered = Aggregator.Ordered(_sessions.Sessions, now, Policy);
        var rows = ordered.Take(MaxRows).Select(s => new SessionRowModel(
            s.Id, s.Provider, LampTriple.Single(s.State, s.IsFresh(now, Policy.FreshWindow)),
            s.Title, s.Activity, s.StateSince, s.Origin.Badge,
            s.State.Kind == StateKind.NeedsAttention, s.Context is { } c ? ContextModel.From(c, s.Provider) : null)).ToList();
        var hidden = Math.Max(0, ordered.Count - rows.Count);
        var newest = new[] { _sessions.GeneratedAt, _usage.GeneratedAt }.Where(d => d != DateTimeOffset.MinValue).DefaultIfEmpty().Max();
        DateTimeOffset? lastUpdate = newest == default ? null : newest;
        bool changed = !claude.SameAs(Claude) || !codex.SameAs(Codex) || !rows.SequenceEqual(Rows) || hidden != HiddenRows
            || lastUpdate != LastUpdate;
        Claude = claude;
        Codex = codex;
        Rows = rows;
        HiddenRows = hidden;
        LastUpdate = lastUpdate;
        if (changed) Changed?.Invoke();
    }

    private ProviderSummary MakeSummary(Provider p, AgentLamps lamps, DateTimeOffset now)
    {
        var u = _usage[p];
        var constrained = u.MostConstrained;
        var rows = UsageRows(u, p, now).Take(MaxUsageRows).ToList();
        string? note = u.Status.Kind switch
        {
            UsageStatusKind.Loading => "Loading usage…",
            UsageStatusKind.Stale => $"As of {Formatters.Elapsed(u.Status.Since ?? now, now)} ago",
            UsageStatusKind.Unavailable => u.Status.Reason,
            _ => null,
        };
        var soonest = SoonestForecast(u, now);
        return new ProviderSummary(p, LampTriple.From(lamps), lamps, constrained?.Fraction, Formatters.Level(constrained?.UsedPercent),
            u.Plan, rows, note)
        {
            Forecast = soonest is null ? null : Formatters.ShortForecast(soonest, now),
            ForecastHelp = soonest is null ? null : Formatters.Forecast(soonest, now),
            Hint = soonest is not null || u.Hint is null ? null : IsSigningIn(p) ? UsageHint.SigningIn(p) : u.Hint,
            Login = u.Login,
        };
    }

    /// <summary>The first limit that may run out before it resets. Old readings say nothing about the pace now.</summary>
    private static UsageWindow? SoonestForecast(ProviderUsage u, DateTimeOffset now) =>
        u.Status.Kind != UsageStatusKind.Ok || u.LimitReached ? null
            : u.Windows.Where(w => w.Forecast is { } f && f.BeforeReset != false && f.RunsOutAt > now).MinBy(w => w.Forecast!.RunsOutAt);

    /// <summary>The plan's windows, then notes, then limits for single models: Codex's own order.</summary>
    private static IEnumerable<UsageRowModel> UsageRows(ProviderUsage u, Provider p, DateTimeOffset now)
    {
        UsageRowModel Row(UsageWindow w) => new(w.Id, w.Label, Formatters.Usage(w, p), w.BarFraction(p), Formatters.Level(w.UsedPercent),
            Formatters.ShortReset(w, p, now),
            string.Join(" · ", new[] { w.Label, w.IsAtLeast ? $"at least {Formatters.Percent(w.UsedPercent)} used" : IsOld(w) ? "current usage not known" : null, w.Detail, Formatters.Reset(w, p, now),
                w.Forecast is { BeforeReset: false } ? "lasts until it resets at this pace" : null, $"from {w.Source.DisplayName()}" }.Where(t => t is not null)), IsOld: IsOld(w));
        bool IsOld(UsageWindow w) => w.IsAtLeast || (w.UsedPercent is null && u.Hint is not null);
        static bool IsSpend(UsageWindow w) => w.Id == CodexUsageParser.SpendId;
        return u.Windows.Where(w => !w.IsExtra && !IsSpend(w)).Select(Row)
            .Concat(u.Notes.Select(n => new UsageRowModel(n.Id, n.Label, n.Value, null, UsageLevel.Normal, null, $"{n.Label} · {n.Value}", IsNote: true)))
            .Concat(u.Windows.Where(IsSpend).Select(Row))
            .Concat(u.Windows.Where(w => w.IsExtra).Select(Row));
    }
}
