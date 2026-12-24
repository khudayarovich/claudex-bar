import Foundation
import Testing
@testable import ClaudexCore

private func limits(id: String? = "codex", plan: String? = "plus", reached: String? = nil,
                    _ windows: [(Double, Double, Date?)]) -> CodexRateLimits {
    CodexRateLimits(limitID: id, planType: plan,
                    windows: windows.map { RateWindowObservation(minutes: $0.0, usedPercent: $0.1, resetsAt: $0.2) },
                    reachedType: reached)
}

@Suite("Codex usage regressions")
struct CodexUsageRegressionTests {
    let now = TimeParsing.iso8601("2026-09-24T23:00:00Z")!

    @Test func newerLogReadingBeatsAnOlderAPIReading() {
        let api = CodexRateLimitObservation(limits: limits([(300, 20, now.addingTimeInterval(7200)), (10_080, 30, nil)]),
                                            observedAt: now.addingTimeInterval(-240), source: .codexWham)
        let log = CodexRateLimitObservation(limits: limits([(300, 35, now.addingTimeInterval(7200))]),
                                            observedAt: now.addingTimeInterval(-5), source: .codexRollout)
        let merged = CodexUsageParser.merge([api, log], now: now)
        #expect(merged.windows.map(\.usedPercent) == [35, 30])
        #expect(merged.newest == log.observedAt)
    }

    @Test func readingWithoutWindowsDoesNotMakeOldNumbersLookFresh() {
        let old = CodexRateLimitObservation(limits: limits([(10_080, 30, nil)]),
                                            observedAt: now.addingTimeInterval(-7200), source: .codexWham)
        let empty = CodexRateLimitObservation(limits: limits([]), observedAt: now, source: .codexRollout)
        let merged = CodexUsageParser.merge([old, empty], now: now)
        #expect(merged.windows.map(\.usedPercent) == [30])
        #expect(merged.newest == old.observedAt)
    }

    @Test func emptyRateLimitsDoNotEraseTheLastKnownOnes() {
        var s = CodexThreadState()
        s.apply(.tokenCount(limits([(300, 12, nil)]), at: now))
        s.apply(.tokenCount(limits([]), at: now.addingTimeInterval(1)))
        s.apply(.tokenCount(limits(id: "codex_bengalfox", [(10_080, 3, nil)]), at: now.addingTimeInterval(2)))
        #expect(s.rateLimits?.windows.map(\.usedPercent) == [12])
        #expect(s.rateLimitsAt == now)
    }

    @Test func creditsWithoutWindowsDoNotEraseTheLastKnownWindows() throws {
        var creditsOnly = limits([])
        creditsOnly.credits = CodexCredits(hasCredits: true, unlimited: false, balance: "5")
        var s = CodexThreadState()
        s.apply(.tokenCount(creditsOnly, at: now))
        #expect(s.rateLimits?.credits != nil)
        s.apply(.tokenCount(limits([(300, 12, nil)]), at: now.addingTimeInterval(1)))
        s.apply(.tokenCount(creditsOnly, at: now.addingTimeInterval(2)))
        #expect(s.rateLimits?.windows.map(\.usedPercent) == [12])

        let dir = TempDir()
        let line = { (body: String) in
            #"{"timestamp":"2026-09-24T22:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex",\#(body)}}}"# + "\n"
        }
        _ = dir.write("sessions/2026/09/24/rollout-a.jsonl",
                      line(#""primary":{"used_percent":12,"window_minutes":300}"#)
                          + line(#""primary":null,"credits":{"has_credits":true,"unlimited":false,"balance":"5"}"#))
        let found = CodexRolloutScanner.latestRateLimits(paths: CodexPaths(home: dir.path), fs: LiveFileSystem())
        #expect(found?.limits.windows.map(\.usedPercent) == [12])
    }

    @Test func limitReachedEndsWhenTheWindowResets() {
        let o = CodexRateLimitObservation(limits: limits(reached: "primary", [(300, 100, now.addingTimeInterval(600)), (10_080, 40, nil)]),
                                          observedAt: now, source: .codexWham)
        #expect(CodexUsageParser.merge([o], now: now).limitReached)
        #expect(!CodexUsageParser.merge([o], now: now.addingTimeInterval(601)).limitReached)
    }

    @Test func nullRateLimitIsAValidAnswer() {
        let body = Data(#"{"plan_type":"free","rate_limit":null}"#.utf8)
        #expect(CodexUsageParser.parseWham(body, observedAt: now)?.limits.planType == "free")
    }

    @Test func roundedDownWindowLengthsAreTheSameWindow() {
        let api = CodexRateLimitObservation(limits: limits([(10_080, 30, nil)]), observedAt: now, source: .codexWham)
        let log = CodexRateLimitObservation(limits: limits([(10_079, 31, nil)]), observedAt: now.addingTimeInterval(1), source: .codexRollout)
        #expect(CodexUsageParser.merge([api, log], now: now.addingTimeInterval(2)).windows.count == 1)
    }

    /// The child stops reading before we write: a plain write would raise SIGPIPE and kill the app.
    @Test func appServerThatStopsReadingDoesNotKillUs() throws {
        let dir = TempDir()
        let script = dir.write("codex", "#!/bin/sh\nread line\nexec 0<&-\necho '{\"id\":1,\"result\":{}}'\nsleep 1\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        #expect(CodexAppServerClient.run(binary: script, codexHome: nil, timeout: 5) == .failure(.exited))
    }
}

@Suite("Session and peek regressions")
struct SessionRegressionTests {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func streamErrorIsARetryNotAFailure() {
        let line = #"{"timestamp":"2026-09-19T06:02:00.000Z","type":"event_msg","payload":{"type":"stream_error","message":"Reconnecting... 1/5"}}"#
        var s = CodexThreadState()
        s.apply(.taskStarted(turnID: "t", at: t0))
        s.apply(CodexRecordDecoder.decode(.complete(Data(line.utf8))))
        #expect(s.isActive)
    }

    @Test func errorSurvivesATaskCompleteWithoutOne() {
        var s = CodexThreadState()
        s.apply(.taskStarted(turnID: "t", at: t0))
        s.apply(.legacyError(message: "boom", at: t0.addingTimeInterval(1)))
        s.apply(.taskComplete(turnID: "t", at: t0.addingTimeInterval(2), error: nil))
        guard case .completed(_, _, let e?) = s.turn else { Issue.record("error lost"); return }
        #expect(e.message == "boom")
    }

    @Test func bootstrapKeepsTheSessionMetaOfALongLog() throws {
        let dir = TempDir()
        var text = Fixture.text("codex/rollouts/complete.jsonl")
        text += #"{"timestamp":"2026-09-19T07:00:00Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"# + "\n"
        let path = dir.write("r.jsonl", text)
        let state = try #require(CodexRolloutScanner.bootstrap(path: path, fs: LiveFileSystem())).state
        #expect(state.meta?.originator == "Codex Desktop")
    }

    @Test func surrogatePairsDecode() {
        #expect(JSONSniff.string("a", in: Data(#"{"a":"hi \ud83d\ude00"}"#.utf8)) == "hi 😀")
        #expect(JSONSniff.string("a", in: Data(#"{"a":"x \ud83d y"}"#.utf8)) == "x \u{FFFD} y")
    }

    @Test func jumpPastBothThresholdsIsOneRedPeek() {
        var d = PeekEventDetector()
        func snapshot(_ v: Double) -> UsageSnapshot {
            var u = UsageSnapshot.empty
            u.claude.windows = [UsageWindow(id: "w", kind: .session5h, label: "5h", usedPercent: v, resetsAt: nil,
                                            windowDuration: nil, source: .claudeOAuthAPI, fetchedAt: t0)]
            return u
        }
        _ = d.diff(usage: snapshot(10), now: t0)
        let e = d.diff(usage: snapshot(100), now: t0)
        #expect(e.map(\.lamp) == [.red])
        // Two sources that round differently must not announce the same threshold again.
        _ = d.diff(usage: snapshot(20), now: t0)
        #expect(d.diff(usage: snapshot(80), now: t0).count == 1)
        _ = d.diff(usage: snapshot(79.6), now: t0)
        #expect(d.diff(usage: snapshot(80), now: t0).isEmpty)
    }

    @Test func updatedPeekTakesTheNewLamp() {
        var q = PeekQueue()
        func e(_ lamp: LampColor) -> PeekEvent {
            PeekEvent(key: "k", kind: .usage, provider: .codex, lamp: lamp, title: "", detail: "", sessionID: nil, createdAt: t0)
        }
        _ = q.enqueue(e(.yellow), now: t0)
        _ = q.enqueue(e(.red), now: t0)
        #expect(q.current?.lamp == .red)
    }

    @Test func sessionsAlreadyRedWhenAProviderFirstReportsDoNotPeek() {
        func s(_ id: String, _ p: Provider) -> AgentSession {
            AgentSession(id: id, provider: p, state: .needsAttention(.usageLimit), stateSince: t0, activity: "", title: id,
                         project: nil, cwd: nil, origin: .desktop, pid: nil, appBundleID: nil, lastEventAt: nil, confidence: .reported)
        }
        var d = PeekEventDetector()
        _ = d.diff(sessions: [s("a", .claude)], now: t0)
        #expect(d.diff(sessions: [s("a", .claude), s("b", .codex)], now: t0).isEmpty)
    }

    @Test func configFoldersFollowTheEnvironment() {
        let claude = ClaudePaths.standard(homeDirectory: "/Users/t", environment: ["CLAUDE_CONFIG_DIR": "/c"])
        #expect(claude.sessionsDir == "/c/sessions")
        #expect(CodexPaths.standard(homeDirectory: "/Users/t", environment: ["CODEX_HOME": "/x"]).authFile == "/x/auth.json")
        #expect(CodexPaths.standard(homeDirectory: "/Users/t", environment: ["CODEX_HOME": ""]).home == "/Users/t/.codex")
    }
}
