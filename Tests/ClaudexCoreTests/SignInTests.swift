import Foundation
import Testing
@testable import ClaudexCore

/// What Claude Code prints for `-p /usage --output-format stream-json`, with made-up numbers.
private func report(limits: String) -> Data {
    Data(#"""
    {"type":"system","subtype":"init","capabilities":["get_usage_detached_v1"]}
    {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Usage"}]},"usage_report":{"session":{"total_cost_usd":0},"rate_limits":\#(limits)}}
    {"type":"result","subtype":"success","num_turns":0,"total_cost_usd":0}
    """#.utf8)
}

private let twoLimits = #"""
{"limits":[{"kind":"session","group":"session","percent":74,"resets_at":"2026-12-25T01:00:00Z","severity":"normal","is_active":true},{"kind":"weekly_all","group":"weekly","percent":29,"resets_at":"2026-12-31T08:00:00Z","severity":"normal","is_active":true}],"extra_usage":null}
"""#

@Suite("Limits from Claude Code")
struct ClaudeCodeToolTests {
    let now = TimeParsing.iso8601("2026-12-24T22:00:00Z")!

    @Test func readsTheReport() throws {
        guard case let .limits(reading) = ClaudeCodeTool.parse(report(limits: twoLimits), observedAt: now) else {
            Issue.record("no limits"); return
        }
        #expect(reading.source == .claudeCode)
        #expect(reading.windows.map(\.usedPercent) == [74, 29])
        #expect(reading.windows.map(\.source) == [.claudeCode, .claudeCode])
        #expect(reading.windows[0].resetsAt == TimeParsing.iso8601("2026-12-25T01:00:00Z"))
    }

    @Test func signedOutHasNoLimits() {
        #expect(ClaudeCodeTool.parse(report(limits: "null"), observedAt: now) == .none)
        #expect(ClaudeCodeTool.parse(report(limits: #"{"limits":null}"#), observedAt: now) == .none)
        #expect(ClaudeCodeTool.parse(Data(#"{"type":"result","subtype":"success"}"#.utf8), observedAt: now) == .none)
    }

    @Test func anythingElseIsAFailure() {
        #expect(ClaudeCodeTool.parse(Data(), observedAt: now) == .failed)
        #expect(ClaudeCodeTool.parse(Data("error: unknown option\n".utf8), observedAt: now) == .failed)
    }
}

@Suite("Claude login")
struct ClaudeLoginTests {
    let now = TimeParsing.iso8601("2026-12-24T22:00:00Z")!

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    private struct Setup {
        let dir: TempDir
        let provider: ClaudeUsageProvider
        let calls: Calls
        func usage() async throws -> ProviderUsage {
            var updates = provider.updates.makeAsyncIterator()
            return try #require(await updates.next())
        }
    }

    /// A login that ended an hour ago (or none), and a Claude Code that gives `answer`.
    private func setup(_ answer: ClaudeCodeTool.Answer, hasLogin: Bool = true, installed: Bool = true,
                       keychain: Int32 = 44) throws -> Setup {
        let dir = try TempDir()
        if hasLogin {
            let ended = Int64(now.addingTimeInterval(-3600).timeIntervalSince1970 * 1000)
            dir.write("claude/.credentials.json",
                      #"{"claudeAiOauth":{"accessToken":"fake-token","expiresAt":\#(ended),"scopes":["user:profile"]}}"#)
        }
        let paths = ClaudePaths(home: dir.url("claude"), desktopSupport: dir.url("desktop"), accountFile: dir.url(".claude.json"))
        let calls = Calls(), now = now
        let tool = ClaudeCodeTool(isInstalled: { installed }, readUsage: { calls.add(); return answer })
        let provider = ClaudeUsageProvider(paths: paths, http: FakeHTTPClient([]),
                                           credentials: ClaudeCredentialReader(claudeHome: dir.url("claude"), security: { arguments in
                                               // The item is there when asked about, unless the lookup itself fails.
                                               let found = keychain == 0 && !arguments.contains("-w")
                                               return .init(status: found ? 0 : keychain == 0 ? 36 : keychain,
                                                            stdout: Data(#""mdat"<timedate>=0x3230 "20261224100000Z\000""#.utf8), timedOut: false)
                                           }),
                                           claudeCode: tool, clock: { now })
        return Setup(dir: dir, provider: provider, calls: calls)
    }

    @Test func anEndedLoginAsksClaudeCode() async throws {
        let s = try setup(ClaudeCodeTool.parse(report(limits: twoLimits), observedAt: now))
        await s.provider.refresh(force: true)
        let u = try await s.usage()
        #expect(u.status == .ok)
        #expect(u.login == .signedIn)
        #expect(u.hint == nil)
        #expect(u.windows.map { Formatters.usage($0, .claude) } == ["74%", "29%"])
    }

    @Test func aLoginThatCannotBeRenewedAsksTheUser() async throws {
        let s = try setup(.none)
        await s.provider.refresh(force: true)
        await s.provider.refresh(force: true)
        let u = try await s.usage()
        #expect(u.login == .signInNeeded)
        #expect(u.hint == .signIn(.claude))
        #expect(s.calls.count == 1)
        await s.provider.didSignIn()   // asks again at once
        #expect(s.calls.count == 2)
    }

    @Test func noLoginAsksTheUserWithoutStartingClaudeCode() async throws {
        let s = try setup(.none, hasLogin: false)
        await s.provider.refresh(force: true)
        #expect(try await s.usage().hint == .signIn(.claude))
        #expect(s.calls.count == 0)
    }

    /// The Keychain is locked, or the user said no: that isn't "signed out", and Claude Code can still read its own login.
    @Test(arguments: [0, 36] as [Int32])
    func aLoginThatCannotBeReadAsksClaudeCode(keychain: Int32) async throws {
        let s = try setup(ClaudeCodeTool.parse(report(limits: twoLimits), observedAt: now), hasLogin: false, keychain: keychain)
        await s.provider.refresh(force: true)
        let u = try await s.usage()
        #expect(u.login == .signedIn)
        #expect(u.windows.map(\.usedPercent) == [74, 29])
        #expect(s.calls.count == 1)

        let failing = try setup(.failed, hasLogin: false, keychain: keychain)
        await failing.provider.refresh(force: true)
        #expect(try await failing.usage().login != .signInNeeded)
    }

    @Test func withoutClaudeCodeThereIsNothingToSignInWith() async throws {
        let s = try setup(.none, hasLogin: false, installed: false)
        await s.provider.refresh(force: true)
        #expect(try await s.usage().hint == nil)
    }
}

@Suite("Codex login")
struct CodexLoginTests {
    @Test func noLoginIsReported() async throws {
        let dir = try TempDir()
        var options = CodexUsageProvider.Options()
        options.useAppServerFallback = false
        let provider = CodexUsageProvider(paths: CodexPaths.standard(environment: ["CODEX_HOME": dir.url("codex")]),
                                          http: FakeHTTPClient([]), options: options)
        await provider.refresh(force: true)
        var updates = provider.updates.makeAsyncIterator()
        let u = try #require(await updates.next())
        #expect(u.login == .signInNeeded)
        #expect(u.status == .unavailable("Codex login not found"))
    }
}

@Suite("Sign-in")
struct SignInTests {
    private func script(_ dir: TempDir, _ body: String) throws -> String {
        dir.write("tool", "#!/bin/sh\n\(body)\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.url("tool"))
        return dir.url("tool")
    }

    @Test func usesTheToolsOwnCommand() async throws {
        #expect(SignIn.arguments(.claude) == ["auth", "login"])
        #expect(SignIn.arguments(.codex) == ["login"])
        let dir = try TempDir()
        let tool = try script(dir, #"[ "$1 $2" = "auth login" ] || exit 3"#)
        #expect(await SignIn.run(.claude, program: tool) == .signedIn)
        #expect(await SignIn.run(.codex, program: tool) == .failed)
        #expect(await SignIn.run(.codex, program: dir.url("missing")) == .failed)
    }

    @Test func canBeCancelledOrTimeOut() async throws {
        let dir = try TempDir()
        let tool = try script(dir, "echo $$ > '\(dir.url("pid"))'; exec sleep 60")
        let began = Date()
        let task = Task { await SignIn.run(.claude, program: tool) }
        while !FileManager.default.fileExists(atPath: dir.url("pid")), Date().timeIntervalSince(began) < 10 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        #expect(await task.value == .cancelled)
        let pid = try #require(Int32(String(contentsOfFile: dir.url("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) != 0)   // the tool is gone too
        #expect(await SignIn.run(.claude, program: tool, timeout: 0.3) == .timedOut)
        #expect(Date().timeIntervalSince(began) < 30)
    }

    @Test func findsTheNewestClaudeCode() throws {
        let dir = try TempDir()
        func program(_ path: String) throws {
            let url = URL(fileURLWithPath: dir.url(path))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0xCF, 0xFA, 0xED, 0xFE, 0]).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try program("desktop/claude-code/2.1.99/claude.app/Contents/MacOS/claude")
        try program("desktop/claude-code/2.1.358/0a1b2c/claude.app/Contents/MacOS/claude")
        try program("home/versions/2.1.121")
        try FileManager.default.createDirectory(atPath: dir.url("home/.local/bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dir.url("home/.local/bin/claude"), withDestinationPath: dir.url("home/versions/2.1.121"))
        let paths = ClaudePaths(home: dir.url("claude"), desktopSupport: dir.url("desktop"), accountFile: dir.url(".claude.json"))
        let found = ClaudeBinaryLocator.find(paths: paths, homeDirectory: dir.url("home"))
        #expect(found?.contains("/2.1.358/") == true)
    }
}
