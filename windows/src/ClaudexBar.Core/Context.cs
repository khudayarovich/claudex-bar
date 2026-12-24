using System.Globalization;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace ClaudexBar.Core;

/// <summary>How full a session's context is.</summary>
/// <param name="Tokens">Tokens in the context after the latest reply.</param>
/// <param name="Window">What the tool counts as full: where Claude Code compacts, or Codex's context window.</param>
/// <param name="UsedPercent">0…100, the way the tool itself counts.</param>
/// <param name="Compacts">Whether the session is compacted when the window is nearly full.</param>
public sealed record ContextUsage(int Tokens, int Window, double UsedPercent, bool Compacts = false)
{
    /// <summary>Codex leaves its fixed instructions (12,000 tokens) out of the percentage.</summary>
    public static ContextUsage? ForCodex(int tokens, int window)
    {
        const int baseline = 12_000;
        if (tokens < 0 || window <= baseline) return null;
        return new ContextUsage(tokens, window, Math.Clamp((double)Math.Max(tokens - baseline, 0) / (window - baseline) * 100, 0, 100));
    }
}

/// <summary>The parts of Claude Code's settings that decide when a session compacts. Claude Code shows
/// context as a share of that size, not of the model's full window. A size set for one launch
/// (<c>--autocompact</c>, a shell variable) or in a project's settings can't be seen from here.</summary>
public sealed partial class ClaudeContextSettings
{
    /// <summary>One settings file: sizes per model and for every model. 0 stands for "auto".</summary>
    private sealed record Layer(Dictionary<string, int> Models, int? All);

    private readonly List<Layer> _layers = [];
    private readonly int? _override;
    private readonly bool _autoCompact = true, _only200K;

    /// <param name="files">Contents of the settings files, highest precedence first.</param>
    public ClaudeContextSettings(params IEnumerable<byte[]> files)
    {
        bool sawAutoCompact = false;
        foreach (var data in files)
        {
            if (Json.Parse(data) is not JsonObject root) continue;
            var models = new Dictionary<string, int>();
            if (root["modelSettings"] is JsonObject entries)
                foreach (var (model, entry) in entries)
                    if (Size(entry.Get("autoCompactWindow")) is { } size) models[model] = size;
            _layers.Add(new Layer(models, Size(root["autoCompactWindow"])));
            if (!sawAutoCompact && root.Bool("autoCompactEnabled") is { } on) (_autoCompact, sawAutoCompact) = (on, true);
            var env = root["env"];
            bool IsOn(string key) => env.Str(key)?.ToLowerInvariant() is "1" or "true" || env.Num(key) == 1;
            if (IsOn("DISABLE_AUTO_COMPACT") || IsOn("DISABLE_COMPACT")) (_autoCompact, sawAutoCompact) = (false, true);
            if (IsOn("CLAUDE_CODE_DISABLE_1M_CONTEXT")) _only200K = true;
            if (_override is null && Size(env.Get("CLAUDE_CODE_AUTO_COMPACT_WINDOW")) is > 0 and var o) _override = o;
        }
    }

    /// <summary>500000, "500000", "500k", "1M", or 0 for "auto".</summary>
    private static int? Size(JsonNode? v)
    {
        double scale = 1;
        double n;
        if (v.AsStr() is { } raw)
        {
            var s = raw.Trim().ToLowerInvariant();
            if (s == "auto") return 0;
            if (s.EndsWith('k')) scale = 1e3;
            else if (s.EndsWith('m')) scale = 1e6;
            if (scale > 1) s = s[..^1];
            if (!double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out n)) return null;
        }
        else if (v.AsNum() is { } number) n = number;
        else return null;
        return n * scale is >= 1 and < 1e9 ? (int)(n * scale) : null;
    }

    public ContextUsage? Usage(int tokens, string model, string? version)
    {
        if (tokens <= 0 || Window(model, version, tokens) is not { } window) return null;
        return new ContextUsage(tokens, window, Math.Clamp((double)tokens / window * 100, 0, 100), _autoCompact);
    }

    public int? Window(string model, string? version, int tokens)
    {
        if (HasNative1M(model) is not { } native) return null;
        int limit = model.Contains("[1m]", StringComparison.OrdinalIgnoreCase) || native ? 1_000_000 : 200_000;
        if (_only200K) limit = 200_000;
        if (tokens > limit) limit = 1_000_000;   // a 1M variant the log doesn't name
        if (!_autoCompact) return limit;
        if ((_override ?? Configured(model)) is { } size) return Math.Min(Math.Max(size, 100_000), limit);
        // "Auto": near 400K on 1M models since 2.1.334. Resumed past that, it's the full window.
        bool hasAuto = version is null || AppVersion.Parse(version) is not { } v || v.CompareTo(new AppVersion(2, 1, 334)) >= 0;
        return limit == 1_000_000 && native && hasAuto && tokens <= 400_000 ? 400_000 : limit;
    }

    private int? Configured(string model)
    {
        var name = Canonical(model);
        foreach (var layer in _layers)
            if ((layer.Models.TryGetValue(name, out var own) ? own : layer.All) is { } size) return size > 0 ? size : null;
        return null;
    }

    [GeneratedRegex(@"[-@]\d{8}.*$")] private static partial Regex DateSuffix();
    [GeneratedRegex(@"(fable|opus|sonnet|haiku)-(\d{1,2})(?:-(\d{1,2}))?(?!\d)")] private static partial Regex Family();

    /// <summary>"claude-haiku-4-5-20251001" and "claude-opus-4-6[1m]" → "claude-haiku-4-5", "claude-opus-4-6".</summary>
    private static string Canonical(string model)
    {
        var s = model.ToLowerInvariant().Split('[')[0];
        int i = s.IndexOf("claude-", StringComparison.Ordinal);
        return DateSuffix().Replace(i > 0 ? s[i..] : s, "");
    }

    /// <summary>Whether the model runs with a 1M window by default; null for one that isn't Claude's.</summary>
    private static bool? HasNative1M(string model)
    {
        var s = Canonical(model);
        var m = Family().Match(s);
        if (!m.Success)
        {
            if (!s.StartsWith("claude-", StringComparison.Ordinal)) return null;
            // Claude Code assumes 1M for a Claude model it doesn't know.
            return !s.StartsWith("claude-3", StringComparison.Ordinal) && !s.StartsWith("claude-2", StringComparison.Ordinal);
        }
        int version = int.Parse(m.Groups[2].Value) * 100 + (m.Groups[3].Success ? int.Parse(m.Groups[3].Value) : 0);
        return m.Groups[1].Value switch
        {
            "fable" => true,
            "opus" => version >= 407,
            "sonnet" => version >= 500,
            _ => version >= 505,
        };
    }
}
