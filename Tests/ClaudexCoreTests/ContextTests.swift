import Foundation
import Testing
@testable import ClaudexCore

@Suite("Context meter")
struct ContextTests {
    func settings(_ json: String...) -> ClaudeContextSettings { ClaudeContextSettings(files: json.map { Data($0.utf8) }) }

    @Test func claudeWindowDefaults() {
        let s = ClaudeContextSettings()
        #expect(s.window(model: "claude-opus-5-6", version: "2.1.355", tokens: 100_000) == 400_000)
        #expect(s.window(model: "claude-fable-5-2", version: nil, tokens: 1) == 400_000)
        #expect(s.window(model: "claude-opus-4-7", version: "2.1.334", tokens: 1) == 400_000)
        #expect(s.window(model: "claude-opus-5-6", version: "2.1.333", tokens: 1) == 1_000_000)
        // Resumed past the default: the whole window until it compacts.
        #expect(s.window(model: "claude-opus-5-6", version: "2.1.355", tokens: 500_000) == 1_000_000)
        #expect(s.window(model: "claude-opus-4-6", version: "2.1.355", tokens: 1) == 200_000)
        #expect(s.window(model: "claude-opus-4-6[1m]", version: "2.1.355", tokens: 1) == 1_000_000)
        #expect(s.window(model: "claude-sonnet-4-6", version: "2.1.355", tokens: 250_000) == 1_000_000)
        #expect(s.window(model: "claude-haiku-4-5-20251001", version: "2.1.355", tokens: 1) == 200_000)
        #expect(s.window(model: "claude-opus-4-20250514", version: "2.1.355", tokens: 1) == 200_000)
        #expect(s.window(model: "claude-3-5-sonnet-20241022", version: "2.1.355", tokens: 1) == 200_000)
        #expect(s.window(model: "us.anthropic.claude-opus-5-6-v1", version: "2.1.355", tokens: 1) == 400_000)
        #expect(s.window(model: "claude-newfamily-7", version: "2.1.355", tokens: 1) == 400_000)
        #expect(s.window(model: "some-other-model", version: "2.1.355", tokens: 1) == nil)
    }

    @Test func claudeWindowSettings() {
        func w(_ s: ClaudeContextSettings, _ model: String = "claude-opus-5-6") -> Int? { s.window(model: model, version: "2.1.355", tokens: 1) }
        let perModel = #"{"autoCompactWindow":300000,"modelSettings":{"claude-opus-5-6":{"autoCompactWindow":1000000},"claude-opus-5-5":{"effortLevel":"high"}}}"#
        #expect(w(settings(perModel)) == 1_000_000)
        #expect(w(settings(perModel), "claude-opus-5-5") == 300_000)
        #expect(w(settings(#"{"autoCompactWindow":250000}"#, perModel)) == 250_000)
        #expect(w(settings(#"{"modelSettings":{"claude-opus-5-6":{"autoCompactWindow":"auto"}},"autoCompactWindow":300000}"#)) == 400_000)
        #expect(w(settings(#"{"autoCompactWindow":20000}"#)) == 100_000)
        #expect(w(settings(#"{"autoCompactWindow":900000}"#), "claude-haiku-4-5") == 200_000)
        #expect(w(settings(#"{"env":{"CLAUDE_CODE_AUTO_COMPACT_WINDOW":"500k"}}"#, perModel)) == 500_000)
        #expect(w(settings(#"{"env":{"CLAUDE_CODE_DISABLE_1M_CONTEXT":"1"}}"#)) == 200_000)
        #expect(w(settings(#"{"autoCompactEnabled":false}"#)) == 1_000_000)
        #expect(w(settings(#"{"env":{"DISABLE_AUTO_COMPACT":"1"}}"#)) == 1_000_000)
        #expect(w(settings("not json", #"{"autoCompactWindow":"nonsense"}"#)) == 400_000)
        #expect(settings(#"{"autoCompactEnabled":false}"#).usage(tokens: 10, model: "claude-opus-5-6", version: nil)?.compacts == false)
        #expect(settings().usage(tokens: 10, model: "claude-opus-5-6", version: nil)?.compacts == true)
    }

    @Test func codexCountsLikeCodex() throws {
        let c = try #require(ContextUsage.codex(tokens: 50_000, window: 258_400))
        #expect(Formatters.context(c, .codex) == "85% context left")
        #expect(ContextUsage.codex(tokens: 5000, window: 258_400)?.usedPercent == 0)
        #expect(ContextUsage.codex(tokens: 400_000, window: 258_400)?.usedPercent == 100)
        #expect(ContextUsage.codex(tokens: 10, window: 12_000) == nil)
        #expect(Formatters.context(ContextUsage(tokens: 152_000, window: 400_000, usedPercent: 38), .claude) == "38% context")
        #expect([950, 152_400, 999_600, 1_000_000, 1_240_000].map(Formatters.tokens) == ["950", "152K", "1M", "1M", "1.2M"])
    }

    // MARK: Logs

    static func reply(_ at: String, _ input: Int, cached: Int = 0, model: String = "claude-opus-5-6", sidechain: Bool = false) -> String {
        #"{"type":"assistant","timestamp":"\#(at)","isSidechain":\#(sidechain),"message":{"id":"m\#(at)","role":"assistant","model":"\#(model)","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":\#(input),"cache_read_input_tokens":\#(cached),"cache_creation_input_tokens":3,"output_tokens":900}}}"# + "\n"
    }

    static func compacted(_ at: String) -> String {
        #"{"type":"system","subtype":"compact_boundary","timestamp":"\#(at)","isSidechain":false,"compactMetadata":{"trigger":"auto","preTokens":367000,"postTokens":51000}}"# + "\n"
    }

    func state(_ text: String) -> ClaudeTranscriptState {
        var framer = LineFramer(maxLineBytes: ClaudeRecordDecoder.maxLineBytes)
        var state = ClaudeTranscriptState()
        for line in framer.push(Data(text.utf8)) { state.apply(ClaudeRecordDecoder.decode(line)) }
        return state
    }

    @Test func claudeContextIsTheLatestMainReply() {
        let s = state(Self.reply("2026-09-24T12:00:00Z", 5, cached: 90_000)
            + Self.reply("2026-09-24T12:01:00Z", 7, cached: 120_000)
            + Self.reply("2026-09-24T12:02:00Z", 9, cached: 4000, sidechain: true)
            + #"{"type":"assistant","timestamp":"2026-09-24T12:03:00Z","isApiErrorMessage":true,"message":{"role":"assistant","model":"<synthetic>","content":[{"type":"text","text":"API Error"}],"usage":{"input_tokens":0}}}"# + "\n")
        #expect(s.contextTokens == 120_010)
        #expect(s.model == "claude-opus-5-6")
    }

    @Test func compactionClearsTheSizeUntilTheNextReply() {
        let before = Self.reply("2026-09-24T12:00:00Z", 5, cached: 360_000) + Self.compacted("2026-09-24T12:05:00Z")
        #expect(state(before).contextTokens == nil)
        // Replies copied over from before the compaction don't bring the old size back.
        #expect(state(before + Self.reply("2026-09-24T12:04:00Z", 5, cached: 360_000)).contextTokens == nil)
        #expect(state(before + Self.reply("2026-09-24T12:06:00Z", 5, cached: 140_000)).contextTokens == 140_008)
    }

    @Test func codexContextIsTheLastReading() {
        var framer = LineFramer(maxLineBytes: CodexRecordDecoder.maxLineBytes)
        var s = CodexThreadState()
        let text = #"{"timestamp":"2026-09-24T12:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":900000},"last_token_usage":{"total_tokens":135200},"model_context_window":258400},"rate_limits":null}}"#
            + "\n" + #"{"timestamp":"2026-09-24T12:01:00Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":null}}"# + "\n"
        for line in framer.push(Data(text.utf8)) { s.apply(CodexRecordDecoder.decode(line)) }
        #expect(s.context == ContextUsage(tokens: 135_200, window: 258_400, usedPercent: 50))
    }

    @Test func sessionsCarryTheirContext() async throws {
        let dir = TempDir()
        let paths = ClaudePaths(home: dir.url("claude"), desktopSupport: dir.url("desktop"), accountFile: dir.url(".claude.json"))
        dir.write("claude/settings.json", #"{"modelSettings":{"claude-opus-5-6":{"autoCompactWindow":500000}}}"#)
        dir.write("claude/sessions/1.json", #"{"pid":41001,"sessionId":"s1","cwd":"/tmp/demo","kind":"interactive","entrypoint":"cli","status":"idle","version":"2.1.355","startedAt":1790000000000,"statusUpdatedAt":1790000000000}"#)
        // The last prompt has no reply yet: the size comes from the turn before it.
        dir.write("claude/projects/-tmp-demo/s1.jsonl", Self.reply("2026-09-24T12:00:00Z", 97, cached: 124_900)
            + #"{"type":"user","timestamp":"2026-09-24T12:01:00Z","isSidechain":false,"message":{"role":"user","content":"next"}}"# + "\n")
        let source = ClaudeSessionSource(paths: paths, inspector: FakeProcessInspector(alive: [41001]), pollInterval: .seconds(60))
        await source.start()
        var it = source.updates.makeAsyncIterator()
        let session = try #require(await it.next()?.sessions.first)
        #expect(session.context?.window == 500_000)
        #expect(session.context?.usedPercent == 25)
        await source.stop()
    }
}

@Suite("Update check")
struct UpdateCheckTests {
    func latest(_ status: Int, _ body: String) async -> AppVersion? {
        await UpdateCheck.latest(http: FakeHTTPClient([.success(HTTPResponse(status: status, body: Data(body.utf8)))]), current: "0.3.0")
    }

    @Test func versionsCompareByNumber() throws {
        #expect(try #require(AppVersion("0.10.0")) > #require(AppVersion("v0.9.9")))
        #expect(try #require(AppVersion("1.0")) >= #require(AppVersion("1.0.0")))
        #expect(!(try #require(AppVersion("0.3.0")) < #require(AppVersion("0.3.0"))))
        for bad in ["", "v", "1", "1.x", "1..2", "0.3.0-beta", "0.3.0/../x", "1.2.3.4.5"] { #expect(AppVersion(bad) == nil) }
    }

    @Test func readsTheLatestRelease() async {
        #expect(await latest(200, #"{"tag_name":"v0.4.0","draft":false,"prerelease":false,"html_url":"https://example.com/x"}"#)?.description == "0.4.0")
        #expect(await latest(200, #"{"tag_name":"v0.4.0","prerelease":true}"#) == nil)
        #expect(await latest(200, #"{"tag_name":"nightly"}"#) == nil)
        #expect(await latest(200, "<html>") == nil)
        #expect(await latest(403, #"{"tag_name":"v0.4.0"}"#) == nil)
        #expect(UpdateCheck.page(AppVersion([0, 4, 0])).absoluteString == "https://github.com/khudayarovich/claudex-bar/releases/tag/v0.4.0")
    }

    @Test func asksOnceADay() {
        let now = TimeParsing.iso8601("2026-09-24T12:00:00Z")!
        #expect(UpdateCheck.isDue(lastCheck: nil, lastAttempt: nil, now: now))
        #expect(!UpdateCheck.isDue(lastCheck: now.addingTimeInterval(-3600), lastAttempt: nil, now: now))
        #expect(UpdateCheck.isDue(lastCheck: now.addingTimeInterval(-90_000), lastAttempt: nil, now: now))
        #expect(!UpdateCheck.isDue(lastCheck: nil, lastAttempt: now.addingTimeInterval(-600), now: now))
        #expect(UpdateCheck.isDue(lastCheck: now.addingTimeInterval(90_000), lastAttempt: nil, now: now))
    }
}
