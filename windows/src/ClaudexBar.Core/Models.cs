namespace ClaudexBar.Core;

public enum Provider { Claude, Codex }

public static class ProviderInfo
{
    public static readonly Provider[] All = [Provider.Claude, Provider.Codex];

    public static string DisplayName(this Provider p) => p == Provider.Claude ? "Claude" : "Codex";

    /// <summary>The tool that holds the login.</summary>
    public static string ToolName(this Provider p) => p == Provider.Claude ? "Claude Code" : "Codex";

    /// <summary>The numbers read the way each app writes them: what's used for Claude, what's left for Codex.</summary>
    public static bool ShowsRemainingUsage(this Provider p) => p == Provider.Codex;
}

public enum OriginKind { Desktop, Terminal, Ide, Background, Sdk, Other }

public readonly record struct SessionOrigin(OriginKind Kind, string? Raw = null)
{
    public static readonly SessionOrigin Desktop = new(OriginKind.Desktop);
    public static readonly SessionOrigin Terminal = new(OriginKind.Terminal);
    public static readonly SessionOrigin Ide = new(OriginKind.Ide);
    public static readonly SessionOrigin Background = new(OriginKind.Background);
    public static readonly SessionOrigin Sdk = new(OriginKind.Sdk);

    public string Badge => Kind switch
    {
        OriginKind.Desktop => "Desktop",
        OriginKind.Terminal => "Terminal",
        OriginKind.Ide => "IDE",
        OriginKind.Background => "Background",
        OriginKind.Sdk => "SDK",
        _ => string.IsNullOrEmpty(Raw) ? "Other" : Raw!,
    };
}

public enum AttentionKind { Approval, Question, Input, Error, UsageLimit }

/// <summary>Why a session is red. Lower <see cref="Rank"/> is more urgent.</summary>
public sealed record AttentionReason(AttentionKind Kind, string? Tool = null, string? Detail = null)
{
    public static AttentionReason Approval(string? tool, string? detail) => new(AttentionKind.Approval, tool, detail);
    public static AttentionReason Question(string? header) => new(AttentionKind.Question, Detail: header);
    public static AttentionReason Input(string? text) => new(AttentionKind.Input, Detail: text);
    public static AttentionReason Error(string? text) => new(AttentionKind.Error, Detail: text);
    public static readonly AttentionReason UsageLimit = new(AttentionKind.UsageLimit);

    public int Rank => (int)Kind;
}

public enum LampColor { Red, Yellow, Green }

public enum StateKind { Working, WaitingForUser, NeedsAttention }

public sealed record SessionState(StateKind Kind, AttentionReason? Reason = null)
{
    public static readonly SessionState Working = new(StateKind.Working);
    public static readonly SessionState WaitingForUser = new(StateKind.WaitingForUser);
    public static SessionState Attention(AttentionReason reason) => new(StateKind.NeedsAttention, reason);

    public LampColor Lamp => Kind switch
    {
        StateKind.Working => LampColor.Green,
        StateKind.WaitingForUser => LampColor.Yellow,
        _ => LampColor.Red,
    };
}

public enum Confidence { Reported, Inferred }

public sealed record AgentSession(
    string Id,
    Provider Provider,
    SessionState State,
    DateTimeOffset StateSince,
    string Activity,
    string Title,
    string? Project,
    string? Cwd,
    SessionOrigin Origin,
    int? Pid,
    /// <summary>Process name of the desktop app to bring forward (e.g. "Claude"), when known.</summary>
    string? AppHint,
    DateTimeOffset? LastEventAt,
    Confidence Confidence)
{
    /// <summary>How full the context is; null until the session has a reply, or when it can't be known.</summary>
    public ContextUsage? Context { get; init; }

    public bool IsFresh(DateTimeOffset now, TimeSpan window) =>
        State.Kind == StateKind.WaitingForUser && now - StateSince < window;
}

public enum SourceHealth { Ok, NotInstalled, Degraded }

public sealed record ProviderSessions(Provider Provider, IReadOnlyList<AgentSession> Sessions, SourceHealth Health)
{
    public bool SameAs(ProviderSessions? other) =>
        other is not null && other.Provider == Provider && other.Health == Health && other.Sessions.SequenceEqual(Sessions);
}

public sealed record SessionSnapshot(DateTimeOffset GeneratedAt, IReadOnlyList<AgentSession> Sessions)
{
    public static readonly SessionSnapshot Empty = new(DateTimeOffset.MinValue, []);

    /// <summary>Providers whose first scan is done.</summary>
    public IReadOnlyCollection<Provider> Reporting { get; init; } = [];
}

// MARK: - Usage

public enum UsageSource { ClaudeOAuthApi, ClaudeCode, ClaudeDesktopCache, CodexWham, CodexRollout, Demo }

public static class UsageSourceInfo
{
    public static string DisplayName(this UsageSource s) => s switch
    {
        UsageSource.ClaudeOAuthApi => "Anthropic API",
        UsageSource.ClaudeCode => "Claude Code",
        UsageSource.ClaudeDesktopCache => "Claude app",
        UsageSource.CodexWham => "ChatGPT API",
        UsageSource.CodexRollout => "Codex logs",
        _ => "Demo",
    };
}

public enum WindowKindTag { Session5h, Weekly, WeeklyScoped, Other }

public readonly record struct WindowKind(WindowKindTag Tag, string? Name = null)
{
    public static readonly WindowKind Session5h = new(WindowKindTag.Session5h);
    public static readonly WindowKind Weekly = new(WindowKindTag.Weekly);
    public static WindowKind Scoped(string name) => new(WindowKindTag.WeeklyScoped, name);
    public static WindowKind Other(string name) => new(WindowKindTag.Other, name);
}

public sealed record UsageWindow(
    string Id,
    WindowKind Kind,
    string Label,
    double? UsedPercent,
    DateTimeOffset? ResetsAt,
    TimeSpan? WindowDuration,
    UsageSource Source,
    DateTimeOffset FetchedAt,
    bool IsReset = false,
    bool ResetIsEstimate = false)
{
    /// <summary>Extra text for tooltips, e.g. "1,250 of 5,000 credits used".</summary>
    public string? Detail { get; init; }
    /// <summary>Something is left, but it rounds to 0 % ("&lt;1% left").</summary>
    public bool HasSliverLeft { get; init; }
    /// <summary>Applies only to one model or feature, so it never drives the ring or the pop-outs.</summary>
    public bool IsExtra { get; init; }
    /// <summary>Where the window is heading at the current pace, once there are enough readings.</summary>
    public UsageForecast? Forecast { get; init; }
    /// <summary>The latest moment the window can reset, for sources that don't say when it does.</summary>
    public DateTimeOffset? ResetsBy { get; init; }
    /// <summary>The reading is old and usage only grows until the reset: "17%+". Too vague for the ring.</summary>
    public bool IsAtLeast { get; init; }

    /// <summary>If the window has reset since the value was observed, report 0 %.</summary>
    public UsageWindow Resolved(DateTimeOffset now)
    {
        if ((ResetsAt ?? ResetsBy) is { } r && r <= now && FetchedAt < r)
            return this with { UsedPercent = 0, IsReset = true, ResetsAt = null, ResetsBy = null, ResetIsEstimate = false, Detail = null, HasSliverLeft = false, Forecast = null };
        return this;
    }

    /// <summary>What a reading still says once it's old and work may have gone on since: at least that much,
    /// or nothing at all if it was 0 % or the window has started over.</summary>
    public UsageWindow Outdated() => UsedPercent is > 0 and var used && !IsReset
        ? this with { IsAtLeast = used < 100, Forecast = null }
        : this with { UsedPercent = null, IsReset = false, Forecast = null };

    /// <summary>Used fraction, 0…1. The rings fill with it on both sides, so a longer ring always means more used.</summary>
    public double? Fraction => UsedPercent is { } v ? Math.Clamp(v / 100, 0, 1) : null;
    public double? RemainingPercent => UsedPercent is { } v ? Math.Clamp(100 - v, 0, 100) : null;

    /// <summary>What a bar in the panel shows, like the number next to it: the used part for Claude, the part
    /// that's left for Codex. The Codex bar starts full and drains, as in the Codex app.</summary>
    public double? BarFraction(Provider p) => p.ShowsRemainingUsage() ? RemainingPercent / 100 : Fraction;
}

/// <summary>A usage line without a percentage, such as Codex's credit balance.</summary>
public sealed record UsageNote(string Id, string Label, string Value);

/// <param name="SignsIn">Clicking the hint starts the tool's own sign-in.</param>
public sealed record UsageHint(string Text, string Help, bool SignsIn = false)
{
    public static UsageHint SignIn(Provider p) => new($"Sign in to {p.ToolName()} to see your limits",
        $"Opens {p.ToolName()}'s own sign-in page in your browser. ClaudexBar never sees your password", true);

    public static UsageHint SigningIn(Provider p) => new("Finish signing in in your browser",
        $"{p.ToolName()} is waiting for you to sign in. You can cancel it in Settings, under Accounts");
}

/// <summary>Whether the tool's saved login can be used to read the limits.</summary>
public enum LoginState { Unknown, SignedIn, SignInNeeded }

public enum UsageStatusKind { Loading, Ok, Stale, Unavailable }

public sealed record UsageStatus(UsageStatusKind Kind, DateTimeOffset? Since = null, string? Reason = null)
{
    public static readonly UsageStatus Loading = new(UsageStatusKind.Loading);
    public static readonly UsageStatus Ok = new(UsageStatusKind.Ok);
}

public sealed record ProviderUsage(
    Provider Provider,
    string? Plan,
    IReadOnlyList<UsageWindow> Windows,
    bool LimitReached,
    UsageStatus Status,
    DateTimeOffset? LastSuccessAt)
{
    public static ProviderUsage Empty(Provider p) => new(p, null, [], false, UsageStatus.Loading, null);

    public IReadOnlyList<UsageNote> Notes { get; init; } = [];
    /// <summary>What the user can do to get current numbers, when the ones here are old or missing.</summary>
    public UsageHint? Hint { get; init; }
    public LoginState Login { get; init; }
    /// <summary>Tells accounts apart without naming them, so one account's pace isn't applied to another.</summary>
    public string? AccountTag { get; init; }

    public UsageWindow? MostConstrained =>
        Windows.Where(w => w is { UsedPercent: not null, IsExtra: false, IsAtLeast: false }).OrderByDescending(w => w.UsedPercent!.Value).FirstOrDefault();

    public bool SameAs(ProviderUsage? o) =>
        o is not null && o.Provider == Provider && o.Plan == Plan && o.LimitReached == LimitReached &&
        o.Status == Status && o.LastSuccessAt == LastSuccessAt && o.AccountTag == AccountTag && o.Hint == Hint && o.Login == Login && o.Windows.SequenceEqual(Windows) && o.Notes.SequenceEqual(Notes);
}

public sealed record UsageSnapshot(ProviderUsage Claude, ProviderUsage Codex, DateTimeOffset GeneratedAt)
{
    public static readonly UsageSnapshot Empty =
        new(ProviderUsage.Empty(Provider.Claude), ProviderUsage.Empty(Provider.Codex), DateTimeOffset.MinValue);

    public ProviderUsage this[Provider p] => p == Provider.Claude ? Claude : Codex;
}

public static class WindowLabeler
{
    private static readonly (double Minutes, string Label)[] Named =
        [(300, "5h"), (1440, "Daily"), (10_080, "Weekly"), (43_200, "Monthly"), (525_600, "Annual")];

    /// <summary>Snaps a reported length to the standard window within 5 % of it (services report
    /// 10,079 minutes for a week, or 31 days for a month).</summary>
    public static double Canonical(double minutes)
    {
        foreach (var (m, _) in Named)
            if (Math.Abs(minutes - m) <= m * 0.05) return m;
        return Math.Round(minutes);
    }

    public static WindowKind Kind(double minutes) => Canonical(minutes) switch
    {
        300 => WindowKind.Session5h,
        10_080 => WindowKind.Weekly,
        _ => WindowKind.Other(Label(minutes)),
    };

    public static string Label(double minutes)
    {
        double canonical = Canonical(minutes);
        foreach (var (m, label) in Named)
            if (m == canonical) return label;
        if (canonical >= 1440 && canonical % 1440 < 1) return $"{(int)(canonical / 1440)}d";
        if (canonical >= 60) return $"{(int)Math.Round(canonical / 60)}h";
        return $"{(int)canonical}m";
    }

    public static int Order(WindowKind k) => k.Tag switch
    {
        WindowKindTag.Session5h => 0,
        WindowKindTag.Weekly => 1,
        WindowKindTag.WeeklyScoped => 2,
        _ => 3,
    };
}
