using ClaudexBar.Core;

namespace ClaudexBar.App;

/// <summary>Scripted sessions and usage for demos, snapshots and visual checks.</summary>
internal static class DemoScenarios
{
    public static AgentSession Session(string id, Provider p, SessionState state, string title, string activity, double agoSeconds,
        DateTimeOffset now, SessionOrigin? origin = null, double? context = null) =>
        new($"{p}:demo-{id}", p, state, now.AddSeconds(-agoSeconds), activity, title, title, null, origin ?? SessionOrigin.Desktop, null,
            null, now, Confidence.Reported)
        {
            Context = context is { } used ? new ContextUsage((int)(ContextWindow(p) * used / 100), ContextWindow(p), used) : null,
        };

    private static int ContextWindow(Provider p) => p == Provider.Claude ? 400_000 : 258_400;

    private static UsageWindow W(Provider p, double minutes, double pct, TimeSpan? resetIn, DateTimeOffset now) =>
        new($"{p}.{(int)minutes}", WindowLabeler.Kind(minutes), WindowLabeler.Label(minutes), pct, resetIn is { } r ? now + r : null,
            TimeSpan.FromMinutes(minutes), UsageSource.Demo, now);

    public static UsageSnapshot Usage(string? scenario, DateTimeOffset now) => scenario switch
    {
        "limits" => Usage(now, claude5h: 100, claudeWeek: 86, codex5h: 100, codexWeek: 97),
        "all-lit" => Usage(now, claude5h: 64, claudeWeek: 81, codexWeek: 44),
        "forecast" => Forecasts(now),
        "old" => Old(now),
        "sign-in" => SignedOut(now),
        "extras" => Extras(now),
        _ => Usage(now),
    };

    private static UsageSnapshot Forecasts(DateTimeOffset now)
    {
        var u = Usage(now, claude5h: 62, codexWeek: 71);
        static ProviderUsage With(ProviderUsage p, int window, DateTimeOffset runsOutAt) => p with
        {
            Windows = p.Windows.Select((w, i) => i == window ? w with { Forecast = new UsageForecast(runsOutAt, true) } : w).ToList(),
        };
        return u with { Claude = With(u.Claude, 0, now.AddMinutes(65)), Codex = With(u.Codex, 1, now.AddHours(30)) };
    }

    /// <summary>Hours after the Claude app last saved its numbers: the 5h window has started over since.</summary>
    private static UsageSnapshot Old(DateTimeOffset now)
    {
        var u = Usage(now, claudeWeek: 17);
        return u with
        {
            Claude = u.Claude with
            {
                Windows = u.Claude.Windows.Select((w, i) => (w with { ResetsAt = null, IsReset = i == 0 }).Outdated()).ToList(),
                Status = new UsageStatus(UsageStatusKind.Stale, now.AddHours(-3)), Hint = ClaudeUsageProvider.OpenClaudeApp,
            },
        };
    }

    /// <summary>Claude's saved numbers are old and its login has ended; Codex was never signed in.</summary>
    private static UsageSnapshot SignedOut(DateTimeOffset now)
    {
        var u = Old(now);
        return u with
        {
            Claude = u.Claude with { Hint = UsageHint.SignIn(Provider.Claude), Login = LoginState.SignInNeeded },
            Codex = ProviderUsage.Empty(Provider.Codex) with
            {
                Status = new UsageStatus(UsageStatusKind.Unavailable, Reason: "Codex login not found"),
                Hint = UsageHint.SignIn(Provider.Codex), Login = LoginState.SignInNeeded,
            },
        };
    }

    /// <summary>Every kind of usage row: scoped Claude windows, Codex credits, a spend limit and a model's own limit.</summary>
    private static UsageSnapshot Extras(DateTimeOffset now)
    {
        var u = Usage(now);
        UsageWindow Extra(string id, string label, double pct, int days) =>
            new(id, WindowKind.Other(label), label, pct, now.AddDays(days), null, UsageSource.Demo, now);
        return u with
        {
            Claude = u.Claude with { Windows = [.. u.Claude.Windows, Extra("claude.opus", "Weekly · Opus", 58, 4), Extra("claude.monthly", "Monthly", 12, 4)] },
            Codex = u.Codex with
            {
                Windows =
                [
                    .. u.Codex.Windows,
                    Extra(CodexUsageParser.SpendId, "Monthly credit limit", 25, 9) with { Detail = "1,250 of 5,000 credits used" },
                    Extra("codex.spark", "GPT-5.3-Codex-Spark Weekly", 4, 6) with { IsExtra = true },
                ],
                Notes = [new UsageNote("codex.credits", "Credits", "120 credits")],
            },
        };
    }

    public static UsageSnapshot Usage(DateTimeOffset now, double claude5h = 24, double claudeWeek = 41, double codex5h = 18, double codexWeek = 63) => new(
        new ProviderUsage(Provider.Claude, "Max 20×",
            [W(Provider.Claude, 300, claude5h, TimeSpan.FromMinutes(133), now), W(Provider.Claude, 10_080, claudeWeek, TimeSpan.FromHours(76), now)],
            claude5h >= 100, UsageStatus.Ok, now),
        new ProviderUsage(Provider.Codex, "Pro 100",
            [W(Provider.Codex, 300, codex5h, TimeSpan.FromMinutes(205), now), W(Provider.Codex, 10_080, codexWeek, TimeSpan.FromHours(40), now)],
            Math.Max(codex5h, codexWeek) >= 100, UsageStatus.Ok, now),
        now);

    public static List<AgentSession> Sessions(string name, DateTimeOffset now) => name switch
    {
        "single-green" => [Session("a", Provider.Claude, SessionState.Working, "claudex-bar", "Running Bash: dotnet build", 95, now)],
        "mixed" or "forecast" or "old" =>
        [
            Session("a", Provider.Claude, SessionState.Working, "claudex-bar", "Editing IslandWindow.cs", 312, now, context: 86),
            Session("b", Provider.Claude, SessionState.Attention(AttentionReason.Approval("Bash", "rm -rf bin")), "api-server",
                "Needs approval · Bash: rm -rf bin", 42, now, SessionOrigin.Terminal, 38),
            Session("c", Provider.Codex, SessionState.WaitingForUser, "report-agent", "Waiting for you", 380, now, context: 28),
            Session("d", Provider.Codex, SessionState.WaitingForUser, "docs-site", "Waiting for you", 3 * 3600, now, context: 7),
        ],
        "all-lit" =>
        [
            Session("a", Provider.Claude, SessionState.Working, "claudex-bar", "Running Bash: npm test", 60, now),
            Session("b", Provider.Claude, SessionState.WaitingForUser, "jev-voice-agent", "Waiting for you", 240, now),
            Session("c", Provider.Claude, SessionState.Attention(AttentionReason.Question("Database")), "api-server", "Question: Database", 30, now),
            Session("d", Provider.Codex, SessionState.Working, "report-agent", "Running: uv run pytest -q", 120, now),
            Session("e", Provider.Codex, SessionState.WaitingForUser, "docs-site", "Waiting for you", 600, now),
            Session("f", Provider.Codex, SessionState.Attention(AttentionReason.Error("stream disconnected")), "infra",
                "Error: stream disconnected", 15, now),
        ],
        "limits" => [Session("a", Provider.Claude, SessionState.Attention(AttentionReason.UsageLimit), "claudex-bar", "Usage limit reached", 75, now)],
        "attention" =>
        [
            Session("a", Provider.Claude, SessionState.Attention(AttentionReason.Approval("Edit", "Program.cs")), "claudex-bar",
                "Needs approval · Edit: Program.cs", 20, now),
            Session("b", Provider.Codex, SessionState.Attention(AttentionReason.Question("Deploy target")), "report-agent",
                "Question: Deploy target", 65, now),
        ],
        _ => [],
    };
}

internal sealed class DemoFeed(string? scenario) : IStatusFeed
{
    public event Action<SessionSnapshot>? SessionsChanged;
    public event Action<UsageSnapshot>? UsageChanged;
    private CancellationTokenSource? _cts;

    public void Start()
    {
        _cts = new CancellationTokenSource();
        var token = _cts.Token;
        if (scenario is { } name)
        {
            var now = DateTimeOffset.UtcNow;
            SessionsChanged?.Invoke(new SessionSnapshot(now, DemoScenarios.Sessions(name, now)));
            UsageChanged?.Invoke(DemoScenarios.Usage(name, now));
            return;
        }
        Task.Run(() => Timeline(token), token);
    }

    private async Task Timeline(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            var t0 = DateTimeOffset.UtcNow;
            AgentSession Claude(SessionState s, string activity, double since) =>
                DemoScenarios.Session("c", Provider.Claude, s, "claudex-bar", activity, 0, t0) with { StateSince = t0.AddSeconds(since) };
            AgentSession Codex(SessionState s, string activity, double since) =>
                DemoScenarios.Session("r", Provider.Codex, s, "report-agent", activity, 0, t0) with { StateSince = t0.AddSeconds(since) };
            void Push(double claude5h, params AgentSession[] sessions)
            {
                SessionsChanged?.Invoke(new SessionSnapshot(DateTimeOffset.UtcNow, sessions));
                UsageChanged?.Invoke(DemoScenarios.Usage(DateTimeOffset.UtcNow, claude5h));
            }
            async Task Wait(double s) => await Task.Delay(TimeSpan.FromSeconds(s), token);

            Push(24);
            await Wait(2);
            Push(24, Claude(SessionState.Working, "Thinking…", 2));
            await Wait(3);
            Push(24, Claude(SessionState.Working, "Running Bash: dotnet build", 2), Codex(SessionState.Working, "Running: uv run pytest -q", 0));
            await Wait(4);
            Push(24, Claude(SessionState.Attention(AttentionReason.Approval("Bash", "rm -rf bin")), "Needs approval · Bash: rm -rf bin", 9),
                Codex(SessionState.Working, "Editing agent.py", 0));
            await Wait(6);
            Push(78, Claude(SessionState.Working, "Editing IslandWindow.cs", 2), Codex(SessionState.Working, "Running: uv run ruff check .", 0));
            await Wait(5);
            Push(82, Claude(SessionState.Working, "Running Bash: dotnet test", 2), Codex(SessionState.WaitingForUser, "Waiting for you", 20));
            await Wait(6);
            Push(83, Claude(SessionState.Working, "Reading App.cs", 2),
                Codex(SessionState.Attention(AttentionReason.Question("Deploy target")), "Question: Deploy target", 26));
            await Wait(6);
            Push(85, Claude(SessionState.WaitingForUser, "Waiting for you", 37), Codex(SessionState.Working, "Running: make deploy", 32));
            await Wait(8);
        }
    }

    public void RefreshNow() { }

    public void Dispose() => _cts?.Cancel();
}
