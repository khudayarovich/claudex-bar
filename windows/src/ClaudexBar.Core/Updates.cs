using System.Text.Json.Nodes;

namespace ClaudexBar.Core;

/// <summary>A dotted version number: "0.3.0" or "v0.3.0". Anything else is refused.</summary>
public sealed class AppVersion(params int[] parts) : IComparable<AppVersion>
{
    private readonly int[] _parts = parts;

    public static AppVersion? Parse(string? text)
    {
        if (text is null) return null;
        var numbers = (text.StartsWith('v') ? text[1..] : text).Split('.');
        if (numbers.Length is < 2 or > 4 || !numbers.All(n => n.Length is >= 1 and <= 6 && n.All(char.IsAsciiDigit))) return null;
        return new AppVersion(numbers.Select(int.Parse).ToArray());
    }

    public int CompareTo(AppVersion? other)
    {
        if (other is null) return 1;
        for (int i = 0; i < Math.Max(_parts.Length, other._parts.Length); i++)
        {
            int c = _parts.ElementAtOrDefault(i).CompareTo(other._parts.ElementAtOrDefault(i));
            if (c != 0) return c;
        }
        return 0;
    }

    public override string ToString() => string.Join('.', _parts);
}

/// <summary>Asks GitHub which release is the latest. Sends nothing but the app's name and version.</summary>
public static class UpdateCheck
{
    private const string Repository = "khudayarovich/claudex-bar";
    /// <summary>How often to ask, and how soon to ask again after a failure.</summary>
    public static readonly TimeSpan Interval = TimeSpan.FromDays(1), RetryInterval = TimeSpan.FromHours(4);

    public static async Task<AppVersion?> LatestAsync(IHttp http, string current)
    {
        var headers = new Dictionary<string, string> { ["Accept"] = "application/vnd.github+json", ["User-Agent"] = $"ClaudexBar/{current}" };
        var result = await http.GetAsync(new Uri($"https://api.github.com/repos/{Repository}/releases/latest"), headers, TimeSpan.FromSeconds(15)).ConfigureAwait(false);
        if (result is not { Status: 200 } || Json.Parse(result.Body) is not JsonObject root) return null;
        return root.Bool("draft") == true || root.Bool("prerelease") == true ? null : AppVersion.Parse(root.Str("tag_name"));
    }

    /// <summary>Built here rather than taken from the reply, so it can only lead to this project's releases.</summary>
    public static string Page(AppVersion version) => $"https://github.com/{Repository}/releases/tag/v{version}";

    public static bool IsDue(DateTimeOffset? lastCheck, DateTimeOffset? lastAttempt, DateTimeOffset now)
    {
        // A date in the future means the clock was changed.
        bool Passed(DateTimeOffset? d, TimeSpan gap) => d is not { } at || now - at >= gap || at > now;
        return Passed(lastCheck, Interval) && Passed(lastAttempt, RetryInterval);
    }
}
