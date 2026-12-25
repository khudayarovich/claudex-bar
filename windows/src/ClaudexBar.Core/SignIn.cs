using System.Diagnostics;
using System.Text;
using System.Text.Json.Nodes;

namespace ClaudexBar.Core;

/// <summary>Finds the official command-line tools. They are run as they are, never changed.</summary>
public static class ToolLocator
{
    private static string Exe(string name) => OperatingSystem.IsWindows() ? name + ".exe" : name;

    /// <summary>The newest Claude Code: the Claude app brings its own, and there may be one for the terminal.</summary>
    public static string? FindClaude(ClaudePaths paths, string? userFolder = null, string? searchPath = null)
    {
        var found = new List<(AppVersion Version, string Path)>();
        foreach (var support in paths.AlternateDesktopSupport.Prepend(paths.DesktopSupport))
        {
            var bundled = Path.Combine(support, "claude-code");
            foreach (var name in FileReading.List(bundled))
            {
                if (AppVersion.Parse(name) is not { } version) continue;
                var folder = Path.Combine(bundled, name);
                // "...\2.1.300\claude.exe", or one folder further down.
                foreach (var parent in FileReading.List(folder).Select(n => Path.Combine(folder, n)).Prepend(folder))
                    if (File.Exists(Path.Combine(parent, Exe("claude")))) found.Add((version, Path.Combine(parent, Exe("claude"))));
            }
        }
        if (found.Count > 0) return found.MaxBy(f => f.Version).Path;
        var user = userFolder ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return FirstFile([Path.Combine(user, ".local", "bin", Exe("claude")), .. OnPath("claude", searchPath),
            Path.Combine(NpmModules, "@anthropic-ai", "claude-code", "bin", Exe("claude"))]);
    }

    public static string? FindCodex(string? userFolder = null, string? searchPath = null)
    {
        var user = userFolder ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return FirstFile([Path.Combine(user, ".local", "bin", Exe("codex")), .. OnPath("codex", searchPath)]) ?? InNpm() ?? Running();
    }

    private static string? FirstFile(IEnumerable<string> paths) => paths.FirstOrDefault(File.Exists);

    private static IEnumerable<string> OnPath(string tool, string? searchPath) =>
        (searchPath ?? Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
            .Where(Path.IsPathFullyQualified).Select(d => Path.Combine(d, Exe(tool)));

    private static string NpmModules =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "npm", "node_modules");

    /// <summary>npm puts a script on the PATH; the program itself is deeper in the package.</summary>
    private static string? InNpm()
    {
        var package = Path.Combine(NpmModules, "@openai", "codex");
        if (!OperatingSystem.IsWindows() || !Directory.Exists(package)) return null;
        try
        {
            return Directory.EnumerateFiles(package, "codex.exe",
                new EnumerationOptions { RecurseSubdirectories = true, MaxRecursionDepth = 8, IgnoreInaccessible = true }).FirstOrDefault();
        }
        catch (IOException) { return null; }
    }

    /// <summary>The Codex app keeps its program in a package folder; while it runs, Windows says where.</summary>
    private static string? Running()
    {
        if (!OperatingSystem.IsWindows()) return null;
        foreach (var p in Process.GetProcessesByName("codex"))
            using (p)
            {
                try { if (p.MainModule?.FileName is { } path && File.Exists(path)) return path; }
                catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException) { }
            }
        return null;
    }
}

/// <summary>Runs a tool without a window, in one folder of its own (Claude Code remembers every folder it was started in).</summary>
internal static class ToolProcess
{
    internal sealed record Output(int Status, byte[] Text, bool TimedOut);

    /// <summary>Null when it can't be started. Cancelling stops the tool.</summary>
    internal static async Task<Output?> RunAsync(string program, IEnumerable<string> arguments, TimeSpan timeout, CancellationToken cancel = default)
    {
        var folder = Path.Combine(Path.GetTempPath(), "claudexbar-tools");
        var start = new ProcessStartInfo(program)
        {
            UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = folder,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        foreach (var a in arguments) start.ArgumentList.Add(a);
        // Only the saved login counts here, not a key or token meant for something else.
        foreach (var name in new[] { "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_SIMPLE", "OPENAI_API_KEY" })
            start.Environment.Remove(name);
        try
        {
            Directory.CreateDirectory(folder);
            using var process = Process.Start(start);
            if (process is null) return null;
            using var limit = CancellationTokenSource.CreateLinkedTokenSource(cancel);
            limit.CancelAfter(timeout);
            process.StandardInput.Close();
            var text = new MemoryStream();
            var reading = Task.WhenAll(CopyAsync(process.StandardOutput.BaseStream, text), CopyAsync(process.StandardError.BaseStream, null));
            try
            {
                await process.WaitForExitAsync(limit.Token).ConfigureAwait(false);
                await reading.WaitAsync(TimeSpan.FromSeconds(5), limit.Token).ConfigureAwait(false);
                return new Output(process.ExitCode, text.ToArray(), false);
            }
            catch (Exception e) when (e is OperationCanceledException or TimeoutException)
            {
                try { process.Kill(entireProcessTree: true); }
                catch (Exception x) when (x is InvalidOperationException or System.ComponentModel.Win32Exception or AggregateException) { }
                return new Output(-1, [], true);
            }
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            return null;
        }
    }

    private static async Task CopyAsync(Stream from, MemoryStream? to)
    {
        var buffer = new byte[16 * 1024];
        try
        {
            for (int n; (n = await from.ReadAsync(buffer).ConfigureAwait(false)) > 0;)
                if (to is not null && to.Length < 1 << 20) to.Write(buffer, 0, n);
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException) { }
    }
}

/// <param name="Limits">Null when Claude Code ran but has no limits to report: signed out, or the login can't be renewed.</param>
public sealed record ClaudeCodeAnswer(bool Answered, ClaudeUsageReading? Limits = null);

/// <summary>Asks Claude Code for the plan's limits with its own <c>/usage</c> command. No model is called. Claude
/// Code uses its own login for this and renews it when it has expired.</summary>
public sealed record ClaudeCodeTool(Func<bool> IsInstalled, Func<Task<ClaudeCodeAnswer>> ReadUsage)
{
    public static readonly ClaudeCodeTool None = new(() => false, () => Task.FromResult(new ClaudeCodeAnswer(false)));

    /// <summary>Prints one report and quits: nothing is saved as a session, and no hooks, settings or MCP servers are loaded.</summary>
    private static readonly string[] Arguments =
        ["-p", "/usage", "--output-format", "stream-json", "--verbose", "--no-session-persistence", "--strict-mcp-config", "--setting-sources", ""];

    public static ClaudeCodeTool Live(ClaudePaths paths) => new(() => ToolLocator.FindClaude(paths) is not null, async () =>
        ToolLocator.FindClaude(paths) is { } program
        && await ToolProcess.RunAsync(program, Arguments, TimeSpan.FromSeconds(40)).ConfigureAwait(false) is { TimedOut: false } output
            ? Parse(output.Text, DateTimeOffset.UtcNow) : new ClaudeCodeAnswer(false));

    /// <summary>One JSON message per line. The one that answers <c>/usage</c> carries a <c>usage_report</c>.</summary>
    public static ClaudeCodeAnswer Parse(byte[] output, DateTimeOffset observedAt)
    {
        bool answered = false;
        foreach (var line in Encoding.UTF8.GetString(output).Split('\n'))
        {
            if (!line.StartsWith('{') || Json.Parse(Encoding.UTF8.GetBytes(line)) is not JsonObject message) continue;
            if (message.Str("type") == "result") answered = true;
            if (message.Get("usage_report").Get("rate_limits") is not JsonObject limits) continue;
            var reading = ClaudeUsageParser.Parse(limits, observedAt, UsageSource.ClaudeCode);
            if (reading.Windows.Count > 0) return new ClaudeCodeAnswer(true, reading);
        }
        return new ClaudeCodeAnswer(answered);
    }
}

public enum SignInOutcome { SignedIn, Cancelled, TimedOut, NotInstalled, Failed }

/// <summary>Signs in to Claude Code or Codex with that tool's own command, which opens its own page in the
/// browser and keeps the login itself. ClaudexBar sees neither the password nor the new login.</summary>
public static class SignIn
{
    public static string[] Arguments(Provider p) => p == Provider.Claude ? ["auth", "login"] : ["login"];

    public static string? Program(Provider p) => p == Provider.Claude ? ToolLocator.FindClaude(ClaudePaths.Standard()) : ToolLocator.FindCodex();

    /// <summary>Waits until the user is done in the browser. Cancelling stops the tool.</summary>
    public static async Task<SignInOutcome> RunAsync(Provider p, CancellationToken cancel, string? program = null, TimeSpan? timeout = null)
    {
        if ((program ?? Program(p)) is not { } path) return SignInOutcome.NotInstalled;
        var output = await ToolProcess.RunAsync(path, Arguments(p), timeout ?? TimeSpan.FromMinutes(10), cancel).ConfigureAwait(false);
        if (cancel.IsCancellationRequested) return SignInOutcome.Cancelled;
        return output switch
        {
            null => SignInOutcome.Failed,
            { TimedOut: true } => SignInOutcome.TimedOut,
            { Status: 0 } => SignInOutcome.SignedIn,
            _ => SignInOutcome.Failed,
        };
    }
}
