using System.Text;
using ClaudexBar.Core;
using Xunit;

namespace ClaudexBar.Core.Tests;

public class SignInTests
{
    private readonly DateTimeOffset _now = DateTimeOffset.Parse("2026-12-24T22:00:00Z");

    /// <summary>What Claude Code prints for <c>-p /usage --output-format stream-json</c>, with made-up numbers.</summary>
    private static byte[] Report(string limits) => Encoding.UTF8.GetBytes(
        """{"type":"system","subtype":"init"}""" + "\n"
        + """{"type":"assistant","message":{"role":"assistant"},"usage_report":{"session":{"total_cost_usd":0},"rate_limits":""" + limits + "}}\r\n"
        + """{"type":"result","subtype":"success","num_turns":0}""" + "\n");

    private const string TwoLimits = """
        {"limits":[{"kind":"session","group":"session","percent":74,"resets_at":"2026-12-25T01:00:00Z"},{"kind":"weekly_all","group":"weekly","percent":29,"resets_at":"2026-12-31T08:00:00Z"}]}
        """;

    [Fact]
    public void ReadsClaudeCodesReport()
    {
        var reading = ClaudeCodeTool.Parse(Report(TwoLimits.Trim()), _now).Limits;
        Assert.NotNull(reading);
        Assert.Equal(UsageSource.ClaudeCode, reading.Source);
        Assert.Equal([74, 29], reading.Windows.Select(w => w.UsedPercent!.Value));
        Assert.Equal(DateTimeOffset.Parse("2026-12-25T01:00:00Z"), reading.Windows[0].ResetsAt);
    }

    [Fact]
    public void SignedOutHasNoLimits()
    {
        Assert.Equal(new ClaudeCodeAnswer(true), ClaudeCodeTool.Parse(Report("null"), _now));
        Assert.Equal(new ClaudeCodeAnswer(true), ClaudeCodeTool.Parse(Report("""{"limits":null}"""), _now));
        Assert.Equal(new ClaudeCodeAnswer(false), ClaudeCodeTool.Parse(Encoding.UTF8.GetBytes("error: unknown option\n"), _now));
        Assert.Equal(new ClaudeCodeAnswer(false), ClaudeCodeTool.Parse([], _now));
    }

    /// <summary>A login that ended an hour ago (or none), and a Claude Code that gives <paramref name="answer"/>.</summary>
    private async Task<(List<ProviderUsage> Seen, int Calls)> Claude(ClaudeCodeAnswer answer, bool hasLogin = true, bool installed = true, bool thenSignIn = false)
    {
        using var dir = new TempDir();
        if (hasLogin)
            dir.Write(".credentials.json", $$$"""{"claudeAiOauth":{"accessToken":"fake-token","expiresAt":{{{_now.AddHours(-1).ToUnixTimeMilliseconds()}}},"scopes":["user:profile"]}}""");
        int calls = 0;
        var seen = new List<ProviderUsage>();
        using var provider = new ClaudeUsageProvider(new ClaudePaths(dir.Path, Path.Combine(dir.Path, "desktop"), Path.Combine(dir.Path, "none.json")),
            new StubHttp("{}"), () => _now, new ClaudeCodeTool(() => installed, () => { calls++; return Task.FromResult(answer); }));
        provider.Changed += seen.Add;
        await provider.RefreshAsync(true);
        await provider.RefreshAsync(true);
        if (thenSignIn) await provider.DidSignInAsync();
        return (seen, calls);
    }

    [Fact]
    public async Task AnEndedLoginAsksClaudeCode()
    {
        var (seen, calls) = await Claude(ClaudeCodeTool.Parse(Report(TwoLimits.Trim()), _now));
        Assert.Equal(1, calls);
        Assert.Equal(LoginState.SignedIn, seen[^1].Login);
        Assert.Null(seen[^1].Hint);
        Assert.Equal(["74%", "29%"], seen[^1].Windows.Select(w => Formatters.Usage(w, Provider.Claude)));
    }

    [Fact]
    public async Task ALoginThatCannotBeRenewedAsksTheUser()
    {
        var (seen, calls) = await Claude(new ClaudeCodeAnswer(true));
        Assert.Equal(1, calls);
        Assert.Equal(UsageHint.SignIn(Provider.Claude), seen[^1].Hint);
        Assert.Equal(2, (await Claude(new ClaudeCodeAnswer(true), thenSignIn: true)).Calls);   // asks again at once
    }

    [Fact]
    public async Task NoLoginAsksTheUserWithoutStartingClaudeCode()
    {
        var (seen, calls) = await Claude(new ClaudeCodeAnswer(true), hasLogin: false);
        Assert.Equal(0, calls);
        Assert.Equal(UsageHint.SignIn(Provider.Claude), seen[^1].Hint);
        Assert.Null((await Claude(new ClaudeCodeAnswer(true), hasLogin: false, installed: false)).Seen[^1].Hint);
    }

    [Fact]
    public async Task CodexWithoutALoginAsksTheUser()
    {
        using var dir = new TempDir();
        var seen = new List<ProviderUsage>();
        using var provider = new CodexUsageProvider(new CodexPaths(dir.Path), new StubHttp("{}"), () => _now, () => true);
        provider.Changed += seen.Add;
        await provider.RefreshAsync(true);
        Assert.Equal(LoginState.SignInNeeded, seen[^1].Login);
        Assert.Equal(UsageHint.SignIn(Provider.Codex), seen[^1].Hint);
    }

    private static string Script(TempDir dir, string body)
    {
        var path = dir.Write(OperatingSystem.IsWindows() ? "tool.cmd" : "tool", (OperatingSystem.IsWindows() ? "@echo off\r\n" : "#!/bin/sh\n") + body + "\n");
        if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        return path;
    }

    [Fact]
    public async Task UsesTheToolsOwnCommand()
    {
        using var dir = new TempDir();
        var tool = Script(dir, OperatingSystem.IsWindows() ? "if \"%1 %2\"==\"auth login\" (exit /b 0) else (exit /b 3)" : "[ \"$1 $2\" = \"auth login\" ] || exit 3");
        Assert.Equal(SignInOutcome.SignedIn, await SignIn.RunAsync(Provider.Claude, default, tool));
        Assert.Equal(SignInOutcome.Failed, await SignIn.RunAsync(Provider.Codex, default, tool));
        Assert.Equal(SignInOutcome.Failed, await SignIn.RunAsync(Provider.Codex, default, Path.Combine(dir.Path, "missing")));
    }

    [Fact]
    public async Task ASignInCanBeCancelledOrTimeOut()
    {
        using var dir = new TempDir();
        var tool = Script(dir, OperatingSystem.IsWindows() ? "ping -n 30 127.0.0.1 >nul" : "exec sleep 30");
        var began = DateTime.UtcNow;
        using var cancel = new CancellationTokenSource(300);
        Assert.Equal(SignInOutcome.Cancelled, await SignIn.RunAsync(Provider.Claude, cancel.Token, tool));
        Assert.Equal(SignInOutcome.TimedOut, await SignIn.RunAsync(Provider.Claude, default, tool, TimeSpan.FromMilliseconds(300)));
        Assert.True(DateTime.UtcNow - began < TimeSpan.FromSeconds(15));
    }

    [Fact]
    public void FindsTheNewestClaudeCode()
    {
        using var dir = new TempDir();
        var exe = OperatingSystem.IsWindows() ? "claude.exe" : "claude";
        dir.Write(Path.Combine("desktop", "claude-code", "2.1.99", exe), "x");
        var newest = dir.Write(Path.Combine("desktop", "claude-code", "2.1.358", "0a1b2c", exe), "x");
        var terminal = dir.Write(Path.Combine("user", ".local", "bin", exe), "x");
        var paths = new ClaudePaths(dir.Path, Path.Combine(dir.Path, "desktop"), Path.Combine(dir.Path, "none.json"));
        Assert.Equal(newest, ToolLocator.FindClaude(paths, Path.Combine(dir.Path, "user"), ""));
        Assert.Equal(terminal, ToolLocator.FindClaude(paths with { DesktopSupport = Path.Combine(dir.Path, "none") }, Path.Combine(dir.Path, "user"), ""));
    }
}
