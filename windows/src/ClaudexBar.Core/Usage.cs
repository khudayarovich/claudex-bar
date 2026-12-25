using System.Globalization;
using System.Net;
using System.Text.Json.Nodes;

namespace ClaudexBar.Core;

public sealed record HttpResult(int Status, Dictionary<string, string> Headers, byte[] Body);

public interface IHttp
{
    Task<HttpResult?> GetAsync(Uri url, IReadOnlyDictionary<string, string> headers, TimeSpan timeout, CancellationToken ct = default);
}

/// <summary>No cookies, no cache, redirects refused (an Authorization header never follows a redirect).</summary>
public sealed class LiveHttp : IHttp
{
    private readonly HttpClient _client = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false,
        UseCookies = false,
        AutomaticDecompression = DecompressionMethods.All,
    });

    public async Task<HttpResult?> GetAsync(Uri url, IReadOnlyDictionary<string, string> headers, TimeSpan timeout, CancellationToken ct = default)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(timeout);
        using var req = new HttpRequestMessage(HttpMethod.Get, url);
        foreach (var (k, v) in headers) req.Headers.TryAddWithoutValidation(k, v);
        try
        {
            using var resp = await _client.SendAsync(req, cts.Token).ConfigureAwait(false);
            var body = await resp.Content.ReadAsByteArrayAsync(cts.Token).ConfigureAwait(false);
            var h = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var (k, v) in resp.Headers) h[k.ToLowerInvariant()] = string.Join(",", v);
            return new HttpResult((int)resp.StatusCode, h, body);
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException or OperationCanceledException) { return null; }
    }
}

public static class RetryAfter
{
    public static TimeSpan? Parse(string? value, DateTimeOffset now)
    {
        if (string.IsNullOrWhiteSpace(value)) return null;
        if (double.TryParse(value.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out var s) && s >= 0) return TimeSpan.FromSeconds(s);
        if (DateTimeOffset.TryParseExact(value.Trim(), "r", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var d))
            return d > now ? d - now : TimeSpan.Zero;
        return null;
    }
}

public sealed class BackoffPolicy
{
    public int ConsecutiveFailures { get; private set; }
    public void Succeeded() => ConsecutiveFailures = 0;

    public TimeSpan RateLimited(TimeSpan? retryAfter, double jitter)
    {
        ConsecutiveFailures++;
        double b = retryAfter is { } r ? Math.Max(r.TotalSeconds, 60) : Math.Min(300 * Math.Pow(2, ConsecutiveFailures - 1), 3600);
        return TimeSpan.FromSeconds(b * (1 + 0.2 * jitter));
    }

    public TimeSpan Failed(double jitter)
    {
        ConsecutiveFailures++;
        return TimeSpan.FromSeconds(Math.Min(30 * Math.Pow(2, ConsecutiveFailures - 1), 1800) * (1 + 0.2 * jitter));
    }
}

// MARK: - Claude usage

public sealed record ClaudeCredential(SecretToken Token, DateTimeOffset? ExpiresAt, List<string> Scopes, string? SubscriptionType, string? RateLimitTier)
{
    public bool IsUsable(DateTimeOffset now) =>
        !Token.IsEmpty && !(ExpiresAt is { } e && e <= now.AddSeconds(60)) && (Scopes.Count == 0 || Scopes.Contains("user:profile"));

    /// <summary>`{"claudeAiOauth":{accessToken, expiresAt, scopes, …}}`, possibly hex-encoded.</summary>
    public static ClaudeCredential? Parse(byte[] raw)
    {
        var text = System.Text.Encoding.UTF8.GetString(raw).Trim();
        if (!text.StartsWith('{') && text.Length % 2 == 0 && text.All(Uri.IsHexDigit))
        {
            try { text = System.Text.Encoding.UTF8.GetString(Convert.FromHexString(text)); }
            catch (FormatException) { return null; }
        }
        var oauth = Json.Parse(text).Get("claudeAiOauth");
        if (oauth is not JsonObject) return null;
        var expires = oauth.Num("expiresAt") is { } ms ? (ms > 0 ? TimeParsing.Epoch(ms) : DateTimeOffset.MinValue) : null;
        var scopes = oauth.Arr("scopes")?.Select(s => s.AsStr()).OfType<string>().ToList()
                     ?? oauth.Str("scopes")?.Split(' ', StringSplitOptions.RemoveEmptyEntries).ToList() ?? [];
        return new ClaudeCredential(new SecretToken(oauth.Str("accessToken") ?? ""), expires, scopes,
            oauth.Str("subscriptionType"), oauth.Str("rateLimitTier"));
    }
}

public sealed record ClaudeUsageReading(List<UsageWindow> Windows, DateTimeOffset ObservedAt, UsageSource Source);

public static class ClaudeUsageParser
{
    public static ClaudeUsageReading? ParseOAuth(byte[] data, DateTimeOffset observedAt)
    {
        return Json.Parse(data) is JsonObject root ? Parse(root, observedAt, UsageSource.ClaudeOAuthApi) : null;
    }

    internal static ClaudeUsageReading Parse(JsonObject root, DateTimeOffset observedAt, UsageSource source)
    {
        var windows = new List<UsageWindow>();
        UsageWindow W(string id, WindowKind kind, string label, double pct, DateTimeOffset? resets, TimeSpan? duration) =>
            new(id, kind, label, pct, resets, duration, source, observedAt);
        foreach (var row in root.Arr("limits") ?? [])
        {
            if ((row.Num("percent") ?? row.Num("utilization")) is not { } pct) continue;
            var resets = TimeParsing.Flexible(row.Get("resets_at"));
            var kind = row.Str("kind") ?? "";
            var model = row.Get("scope").Get("model").Str("display_name") ?? row.Get("scope").Get("surface").Str("display_name");
            switch (kind)
            {
                case "session": windows.Add(W("claude.five_hour", WindowKind.Session5h, "5h", pct, resets, TimeSpan.FromHours(5))); break;
                case "weekly_all": windows.Add(W("claude.seven_day", WindowKind.Weekly, "Weekly", pct, resets, TimeSpan.FromDays(7))); break;
                case "weekly_scoped":
                    var name = model ?? "Scoped";
                    windows.Add(W($"claude.weekly.{name.ToLowerInvariant()}", WindowKind.Scoped(name), $"Weekly · {name}", pct, resets, TimeSpan.FromDays(7)));
                    break;
                default:
                    var group = row.Str("group") ?? kind;
                    if (group.Length == 0) break;
                    windows.Add(W($"claude.{(kind.Length == 0 ? group : kind)}", WindowKind.Other(group),
                        CultureInfo.InvariantCulture.TextInfo.ToTitleCase(group), pct, resets, null));
                    break;
            }
        }
        if (windows.Count == 0)
        {
            (string Key, WindowKind Kind, string Label, TimeSpan Dur)[] legacy =
            [
                ("five_hour", WindowKind.Session5h, "5h", TimeSpan.FromHours(5)),
                ("seven_day", WindowKind.Weekly, "Weekly", TimeSpan.FromDays(7)),
                ("seven_day_opus", WindowKind.Scoped("Opus"), "Weekly · Opus", TimeSpan.FromDays(7)),
                ("seven_day_sonnet", WindowKind.Scoped("Sonnet"), "Weekly · Sonnet", TimeSpan.FromDays(7)),
            ];
            foreach (var (key, kind, label, dur) in legacy)
            {
                if (root.Get(key).Num("utilization") is not { } u) continue;
                var id = kind.Tag == WindowKindTag.WeeklyScoped ? $"claude.weekly.{kind.Name!.ToLowerInvariant()}" : $"claude.{key}";
                windows.Add(W(id, kind, label, u, TimeParsing.Flexible(root.Get(key).Get("resets_at")), dur));
            }
        }
        return new ClaudeUsageReading(windows, observedAt, source);
    }

    /// <summary>Claude desktop's plan-usage-history.json (percentages only, with reset estimates).</summary>
    public static ClaudeUsageReading? ParseDesktopCache(byte[] data, string? organization)
    {
        var samples = Json.Parse(data).Arr("samples");
        if (samples is null || samples.Count == 0) return null;
        double T(JsonNode? s) => s.Num("t") ?? 0;
        var matching = organization is null ? [] : samples.Where(s => s.Str("org") == organization).ToList();
        var pool = (matching.Count > 0 ? matching : samples.ToList()).OrderBy(T).ToList();
        var sample = pool[^1];
        if (TimeParsing.Epoch(T(sample)) is not { } at) return null;
        var values = sample.Get("u") ?? sample;
        (string Key, string Id, WindowKind Kind, string Label, TimeSpan Dur)[] keys =
        [
            ("fh", "claude.five_hour", WindowKind.Session5h, "5h", TimeSpan.FromHours(5)),
            ("sd", "claude.seven_day", WindowKind.Weekly, "Weekly", TimeSpan.FromDays(7)),
            ("so", "claude.weekly.opus", WindowKind.Scoped("Opus"), "Weekly · Opus", TimeSpan.FromDays(7)),
            ("sn", "claude.weekly.sonnet", WindowKind.Scoped("Sonnet"), "Weekly · Sonnet", TimeSpan.FromDays(7)),
        ];
        var windows = new List<UsageWindow>();
        foreach (var (key, id, kind, label, dur) in keys)
        {
            if (values.Num(key) is not { } v) continue;
            var series = pool.Select(s => (T: TimeParsing.Epoch(T(s)), V: (s.Get("u") ?? s).Num(key)))
                .Where(x => x.T is not null && x.V is not null).Select(x => new ResetEstimator.Sample(x.T!.Value, x.V!.Value)).ToList();
            DateTimeOffset? estimate = kind.Tag switch
            {
                WindowKindTag.Session5h => ResetEstimator.SessionReset(series, at),
                WindowKindTag.Weekly => ResetEstimator.WeeklyReset(series, at),
                _ => null,
            };
            windows.Add(new UsageWindow(id, kind, label, v, estimate, dur, UsageSource.ClaudeDesktopCache, at, ResetIsEstimate: estimate is not null)
                { ResetsBy = ResetEstimator.LatestReset(series, dur) });
        }
        return windows.Count == 0 ? null : new ClaudeUsageReading(windows, at, UsageSource.ClaudeDesktopCache);
    }

    public static List<UsageWindow> Merge(ClaudeUsageReading? api, ClaudeUsageReading? cache, DateTimeOffset now)
    {
        var ids = new List<string>();
        foreach (var w in (api?.Windows ?? []).Concat(cache?.Windows ?? []))
            if (!ids.Contains(w.Id)) ids.Add(w.Id);
        var output = new List<UsageWindow>();
        foreach (var id in ids)
        {
            var a = api?.Windows.FirstOrDefault(w => w.Id == id);
            var c = cache?.Windows.FirstOrDefault(w => w.Id == id);
            UsageWindow pick;
            if (a is not null && c is not null)
            {
                if ((c.FetchedAt - a.FetchedAt).TotalSeconds > 1)
                {
                    pick = c;
                    if (a.ResetsAt is { } r && r > c.FetchedAt) pick = pick with { ResetsAt = r, ResetIsEstimate = false };
                }
                else pick = a;
            }
            else pick = (a ?? c)!;
            output.Add(pick.Resolved(now));
        }
        return output.OrderBy(w => WindowLabeler.Order(w.Kind)).ToList();
    }

    public static string? PlanLabel(string? subscriptionType, string? tier)
    {
        var t = (tier ?? "").ToLowerInvariant();
        var s = (subscriptionType ?? "").ToLowerInvariant();
        if (t.Contains("20x")) return "Max 20×";
        if (t.Contains("5x")) return "Max 5×";
        if (s.Contains("max")) return "Max";
        if (s.Contains("pro")) return "Pro";
        if (s.Contains("team")) return "Team";
        if (s.Contains("enterprise")) return "Enterprise";
        return subscriptionType is null ? null : CultureInfo.InvariantCulture.TextInfo.ToTitleCase(subscriptionType);
    }
}

/// <summary>Estimates reset times from sampled history; only when the sampling gap is small.</summary>
public static class ResetEstimator
{
    public readonly record struct Sample(DateTimeOffset T, double V);

    private static readonly TimeSpan FiveHours = TimeSpan.FromHours(5);
    private static readonly TimeSpan Week = TimeSpan.FromDays(7);

    public static DateTimeOffset? SessionReset(List<Sample> s, DateTimeOffset observedAt, TimeSpan? maxUncertainty = null)
    {
        var max = maxUncertainty ?? TimeSpan.FromMinutes(30);
        if (s.Count == 0 || s[^1].V <= 0) return null;
        int k = s.Count - 1;
        while (k > 0)
        {
            var prev = s[k - 1];
            var cur = s[k];
            if (prev.V <= 0 || cur.V < prev.V - 1 || cur.T - prev.T >= FiveHours) break;
            k--;
        }
        var hi = s[k].T;
        var lo = k > 0 ? s[k - 1].T : hi - FiveHours;
        if (lo < observedAt - FiveHours) lo = observedAt - FiveHours;
        if (hi < lo || hi - lo > max) return null;
        var reset = lo + (hi - lo) / 2 + FiveHours;
        return reset > observedAt ? reset : null;
    }

    /// <summary>The latest moment the window seen in the last sample can reset: a full length after the first
    /// sample that surely belongs to it. Null while nothing is used, since no window is running then.</summary>
    public static DateTimeOffset? LatestReset(List<Sample> s, TimeSpan duration)
    {
        if (s.Count == 0 || s[^1].V <= 0) return null;
        int k = s.Count - 1;
        while (k > 0 && s[k - 1].V > 0 && s[k].V >= s[k - 1].V - 1) k--;
        // The window began after sample k-1. If it can't have ended before the last sample, it's one window.
        bool oneWindow = k > 0 && s[k - 1].T + duration >= s[^1].T;
        return (oneWindow ? s[k].T : s[^1].T) + duration;
    }

    public static DateTimeOffset? WeeklyReset(List<Sample> s, DateTimeOffset observedAt, TimeSpan? maxUncertainty = null)
    {
        var max = maxUncertainty ?? TimeSpan.FromHours(2);
        for (int j = s.Count - 1; j >= 1; j--)
        {
            if (!(s[j].V < s[j - 1].V - 5)) continue;
            var width = s[j].T - s[j - 1].T;
            if (width > max) return null;
            var reset = s[j - 1].T + width / 2 + Week;
            return reset > observedAt ? reset : null;
        }
        return null;
    }
}

// MARK: - Codex usage

public sealed record CodexAuth(string? Mode, SecretToken? AccessToken, string? AccountId, DateTimeOffset? ExpiresAt)
{
    public bool UsesChatGpt => (Mode ?? "chatgpt").Equals("chatgpt", StringComparison.OrdinalIgnoreCase);

    public static CodexAuth? Load(string path)
    {
        var data = FileReading.ReadAll(path, 64 * 1024);
        if (data is null || Json.Parse(data) is not JsonObject root) return null;
        var token = root.Get("tokens").Str("access_token");
        return new CodexAuth(root.Str("auth_mode"), token is null ? null : new SecretToken(token),
            root.Get("tokens").Str("account_id"), token is null ? null : JwtExpiry(token));
    }

    public static DateTimeOffset? JwtExpiry(string token)
    {
        var parts = token.Split('.');
        if (parts.Length < 2) return null;
        var b64 = parts[1].Replace('-', '+').Replace('_', '/');
        while (b64.Length % 4 != 0) b64 += "=";
        try
        {
            var exp = Json.Parse(Convert.FromBase64String(b64)).Num("exp");
            return exp is { } e ? DateTimeOffset.FromUnixTimeSeconds((long)e) : null;
        }
        catch (FormatException) { return null; }
    }
}

/// <summary><c>Newest</c> is the time of the newest reading that carried usage values.</summary>
public sealed record CodexMergedUsage(IReadOnlyList<UsageWindow> Windows, IReadOnlyList<UsageNote> Notes, string? Plan, bool LimitReached,
    DateTimeOffset? Newest);

public static class CodexUsageParser
{
    /// <summary>Row id of the monthly spend limit.</summary>
    public const string SpendId = "codex.spend";

    /// <summary>`GET /backend-api/wham/usage`. A null `rate_limit` is a valid answer: the account has no such limit.</summary>
    public static CodexRateLimitObservation? ParseWham(byte[] data, DateTimeOffset observedAt)
    {
        if (Json.Parse(data) is not JsonObject root || !(root.ContainsKey("rate_limit") || root.ContainsKey("plan_type"))) return null;
        RateWindowObservation? Window(JsonNode? w)
        {
            if (w is not JsonObject) return null;
            var seconds = w.Num("limit_window_seconds");
            var resets = TimeParsing.Flexible(w.Get("reset_at"))
                         ?? (w.Num("reset_after_seconds") is { } after ? observedAt.AddSeconds(after) : null);
            return new RateWindowObservation(seconds / 60, w.Num("used_percent"), resets);
        }
        List<RateWindowObservation> Windows(JsonNode? rl) =>
            new[] { Window(rl.Get("primary_window")), Window(rl.Get("secondary_window")) }.OfType<RateWindowObservation>().ToList();

        var rl = root.Get("rate_limit");
        var reached = root.Str("rate_limit_reached_type") ?? root.Get("rate_limit_reached_type").Str("type");
        if (reached is null && rl.Bool("limit_reached") == true) reached = "limit_reached";
        var spend = root.Get("spend_control");
        var limits = new CodexRateLimits("codex", root.Str("plan_type"), Windows(rl), reached)
        {
            Credits = CodexRecordDecoder.Credits(root.Get("credits")),
            Spend = CodexRecordDecoder.Spend(spend.Get("individual_limit"), spend.Bool("reached")),
        };
        var additional = new List<CodexRateLimits>();
        foreach (var row in root.Arr("additional_rate_limits") ?? [])
        {
            if ((row.Str("metered_feature") ?? row.Str("limit_name")) is not { } id) continue;
            var extra = new CodexRateLimits(id, null, Windows(row.Get("rate_limit")), null) { LimitName = row.Str("limit_name") };
            if (extra.HasWindows) additional.Add(extra);
        }
        return new CodexRateLimitObservation(limits, observedAt, UsageSource.CodexWham) { Additional = additional };
    }

    /// <summary>Plan names as Codex's own status screen writes them.</summary>
    public static string? PlanLabel(string? raw) => raw?.ToLowerInvariant() switch
    {
        null or "" or "unknown" => null,
        "free" => "Free",
        "go" => "Go",
        "plus" => "Plus",
        "pro" => "Pro 200",
        "prolite" or "pro_lite" => "Pro 100",
        "promax" or "pro_max" => "Pro 500",
        "team" or "self_serve_business_usage_based" => "Business",
        "self_serve_business_prolite" => "Business Premium",
        "business" or "enterprise" or "ent26" or "enterprise_cbp_usage_based" => "Enterprise",
        "enterprise_cbp_automation" => "Enterprise (Automation)",
        "edu" or "education" => "Edu",
        "edu_plus" => "Edu Plus",
        "edu_pro" => "Edu Pro",
        var other => CultureInfo.InvariantCulture.TextInfo.ToTitleCase(other.Replace('_', ' ')),
    };

    /// <summary>Merges observations by window length. A fresh API reading decides which windows exist, and newer
    /// log readings update their values. Without one the newest value per length wins, and lengths not seen for
    /// 8 days are dropped (the plan changed).</summary>
    public static CodexMergedUsage Merge(IEnumerable<CodexRateLimitObservation> observations, DateTimeOffset now)
    {
        var codex = observations.Where(o => o.Limits.IsMain).OrderByDescending(o => o.ObservedAt).ToList();
        var plan = PlanLabel(codex.Select(o => o.Limits.PlanType).FirstOrDefault(p => p is not null));
        var api = codex.FirstOrDefault(o => o.Source != UsageSource.CodexRollout && now - o.ObservedAt < TimeSpan.FromHours(1));
        var valued = codex.Where(o => o.Limits.HasValues || o.Additional.Count > 0).ToList();

        // Newest first, so the first value seen for a length is the one to show.
        static int Key(RateWindowObservation w) => w.Minutes is { } m ? (int)WindowLabeler.Canonical(m) : 0;
        var byLength = new SortedDictionary<int, (RateWindowObservation W, CodexRateLimitObservation From)>();
        foreach (var o in valued)
            foreach (var w in o.Limits.Windows.Where(w => w.UsedPercent is not null))
                byLength.TryAdd(Key(w), (w, o));
        if (api is not null)
        {
            var complete = new SortedDictionary<int, (RateWindowObservation W, CodexRateLimitObservation From)>();
            foreach (var w in api.Limits.Windows.Where(w => w.UsedPercent is not null))
            {
                // A log line can repeat numbers from a window that has since ended.
                var newer = byLength[Key(w)];
                bool outdated = newer.W.ResetsAt is { } n && w.ResetsAt is { } r && n < r.AddMinutes(-2);
                complete.TryAdd(Key(w), outdated ? (w, api) : newer);
            }
            byLength = complete;
        }
        var windows = byLength.Where(e => now - e.Value.From.ObservedAt <= TimeSpan.FromDays(8))
            .Select(e => Row(e.Value.W, e.Key, e.Value.From).Resolved(now)).ToList();

        var notes = new List<UsageNote>();
        var account = api is null ? codex : codex.Where(o => o.ObservedAt >= api.ObservedAt).ToList();
        if (account.Select(o => o.Limits.Credits).FirstOrDefault(c => c is not null) is { } credits && CreditText(credits) is { } text)
            notes.Add(new UsageNote("codex.credits", "Credits", text));
        bool spendReached = false;
        if (account.FirstOrDefault(o => o.Limits.Spend is not null) is { Limits.Spend: { } spend } from)
        {
            var (window, note) = SpendRow(spend, from);
            if (window?.Resolved(now) is { } row)
            {
                windows.Add(row);
                spendReached = spend.Reached == true && !row.IsReset;
            }
            if (note is not null) notes.Add(note);
        }
        foreach (var extra in api?.Additional ?? [])
        {
            var name = extra.LimitName ?? extra.LimitId ?? "Other";
            foreach (var w in extra.Windows.Where(w => w.UsedPercent is not null))
            {
                var row = Row(w, Key(w), api!);
                windows.Add((row with
                {
                    Id = $"codex.{extra.LimitId ?? name}.{Key(w)}", Kind = WindowKind.Other(name), Label = $"{name} {row.Label}", IsExtra = true,
                }).Resolved(now));
            }
        }
        bool reached = spendReached || IsReached(codex.FirstOrDefault(), now)
            || windows.Any(w => !w.IsExtra && (w.UsedPercent ?? 0) >= 100);
        return new CodexMergedUsage(windows, notes, plan, reached, valued.FirstOrDefault()?.ObservedAt);
    }

    /// <summary>Codex's own "limit reached" flag, until the window that ran out resets.</summary>
    private static bool IsReached(CodexRateLimitObservation? o, DateTimeOffset now)
    {
        if (o?.Limits.ReachedType is null || now - o.ObservedAt >= TimeSpan.FromHours(1)) return false;
        var full = o.Limits.Windows.Where(w => (w.UsedPercent ?? 0) >= 99.5).ToList();
        return full.Count == 0 || full.Any(w => w.ResetsAt is not { } r || r > now);
    }

    private static UsageWindow Row(RateWindowObservation w, int minutes, CodexRateLimitObservation from) => new(
        minutes == 0 ? "codex.usage" : $"codex.{minutes}", minutes == 0 ? WindowKind.Other("Usage") : WindowLabeler.Kind(minutes),
        minutes == 0 ? "Usage" : WindowLabeler.Label(minutes), w.UsedPercent, w.ResetsAt,
        minutes == 0 ? null : TimeSpan.FromMinutes(minutes), from.Source, from.ObservedAt);

    private static string? CreditText(CodexCredits c)
    {
        if (c.Unlimited) return "Unlimited";
        if (!c.HasCredits) return null;
        return Number(c.Balance) is { } balance and > 0
            ? Math.Round(balance, MidpointRounding.AwayFromZero).ToString("0", CultureInfo.InvariantCulture) + " credits"
            : "Available";
    }

    private static (UsageWindow? Window, UsageNote? Note) SpendRow(CodexSpendLimit s, CodexRateLimitObservation from)
    {
        var label = s.InDollars ? "Monthly spend" : "Monthly credit limit";
        var suffix = s.InDollars ? "" : " credits";
        if (Amount(s.Used, s.InDollars) is not { } used) return (null, null);
        if (s.Limit == "unlimited") return (null, new UsageNote(SpendId, label, $"{used}{suffix} used · No limit"));
        if (Amount(s.Limit, s.InDollars) is not { } limit) return (null, null);
        // Codex rounds down: "0 % left" while the limit isn't reached means a little is left.
        bool sliver = s.RemainingPercent <= 0 && s.Reached == false;
        return (new UsageWindow(SpendId, WindowKind.Other(label), label, sliver ? 99.5 : Math.Clamp(100 - s.RemainingPercent, 0, 100),
            s.ResetsAt, null, from.Source, from.ObservedAt) { Detail = $"{used} of {limit}{suffix} used", HasSliverLeft = sliver }, null);
    }

    private static string? Amount(string raw, bool dollars)
    {
        if (Number(raw) is not { } v || v < 0) return null;
        if (!dollars) return v.ToString("N0", CultureInfo.InvariantCulture);
        return v is > 0 and < 0.01m ? "<$0.01" : "$" + v.ToString("0.00", CultureInfo.InvariantCulture);
    }

    private static decimal? Number(string? raw) =>
        decimal.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out var v) ? v : null;
}
