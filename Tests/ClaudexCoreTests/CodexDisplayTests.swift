import Foundation
import Testing
@testable import ClaudexCore

@Suite("Codex usage display")
struct CodexDisplayTests {
    /// 2026-09-24 23:00 UTC.
    let now = TimeParsing.iso8601("2026-09-24T23:00:00Z")!

    var utc24: ClockStyle { clock(uses24Hour: true) }

    func clock(uses24Hour: Bool) -> ClockStyle {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return ClockStyle(calendar: calendar, uses24Hour: uses24Hour)
    }

    func window(_ used: Double?, resetIn: TimeInterval? = nil) -> UsageWindow {
        UsageWindow(id: "codex.300", kind: .session5h, label: "5h", usedPercent: used,
                    resetsAt: resetIn.map { now.addingTimeInterval($0) }, windowDuration: 18_000, source: .codexWham, fetchedAt: now)
    }

    func merged(_ json: String) throws -> CodexUsageParser.Merged {
        CodexUsageParser.merge([try #require(CodexUsageParser.parseWham(Data(json.utf8), observedAt: now))], now: now)
    }

    @Test func codexShowsWhatIsLeftAndClaudeWhatIsUsed() {
        #expect(Formatters.usage(window(32), .codex) == "68% left")
        #expect(Formatters.usage(window(32), .claude) == "32%")
        #expect(Formatters.usage(window(130), .codex) == "0% left")
        #expect(Formatters.usage(window(nil), .codex) == "—")
        #expect(window(32).fraction == 0.32)   // the rings fill with usage on both sides
        #expect(window(32).barFraction(.codex) == 0.68)
        #expect(window(32).barFraction(.claude) == 0.32)
        #expect(window(0).barFraction(.codex) == 1)
        #expect(window(130).barFraction(.codex) == 0)
        #expect(window(nil).barFraction(.codex) == nil)
    }

    @Test func codexResetIsAClockTime() {
        #expect(Formatters.reset(window(1, resetIn: 1800), .codex, now: now, clock: utc24) == "resets 23:30")
        #expect(Formatters.reset(window(1, resetIn: 2 * 3600), .codex, now: now, clock: utc24) == "resets 01:00 on 25 Sep")
        #expect(Formatters.shortReset(window(1, resetIn: 1800), .codex, now: now, clock: clock(uses24Hour: false)) == "↻ 11:30 PM")
        #expect(clock(uses24Hour: false).text(now.addingTimeInterval(3600), now: now) == "12:00 AM on 25 Sep")
        #expect(Formatters.reset(window(1, resetIn: 1800), .claude, now: now) == "resets in 30m")
        #expect(Formatters.reset(window(1, resetIn: -5), .codex, now: now, clock: utc24) == nil)
    }

    @Test func creditsRow() throws {
        func credits(_ json: String) throws -> [String] {
            try merged(#"{"plan_type":"plus","rate_limit":null,"credits":\#(json)}"#).notes.map(\.value)
        }
        #expect(try credits(#"{"has_credits":true,"unlimited":false,"balance":"119.6"}"#) == ["120 credits"])
        #expect(try credits(#"{"has_credits":true,"unlimited":true,"balance":null}"#) == ["Unlimited"])
        #expect(try credits(#"{"has_credits":true,"unlimited":false,"balance":"0"}"#) == ["Available"])
        #expect(try credits(#"{"has_credits":false,"unlimited":false,"balance":"5"}"#).isEmpty)
        #expect(try credits("null").isEmpty)
    }

    @Test func monthlySpendRow() throws {
        func json(_ unit: String, limit: String, used: String, left: Int, reached: Bool) -> String {
            #"{"plan_type":"team","rate_limit":null,"spend_control":{"reached":\#(reached),"individual_limit":{"unit":"\#(unit)","limit":"\#(limit)","used":"\#(used)","remaining_percent":\#(left),"reset_at":1790431976}}}"#
        }
        let credits = try merged(json("credit", limit: "5000", used: "1250.4", left: 75, reached: false))
        #expect(credits.windows.map(\.label) == ["Monthly credit limit"])
        #expect(credits.windows.first?.detail == "1,250 of 5,000 credits used")
        #expect(credits.windows.first?.usedPercent == 25)
        #expect(!credits.limitReached)

        let sliver = try merged(json("usd", limit: "50", used: "49.995", left: 0, reached: false))
        #expect(sliver.windows.first?.detail == "$50.00 of $50.00 used")
        #expect(sliver.windows.first.map { Formatters.usage($0, .codex) } == "<1% left")
        #expect(!sliver.limitReached)
        #expect(sliver.windows.first.map { UsageLevel(percent: $0.usedPercent) } == .high)

        #expect(try merged(json("usd", limit: "50", used: "50", left: 0, reached: true)).limitReached)
        let unlimited = try merged(json("usd", limit: "unlimited", used: "12.5", left: 100, reached: false))
        #expect(unlimited.windows.isEmpty)
        #expect(unlimited.notes.map(\.value) == ["$12.50 used · No limit"])
    }

    @Test func modelLimitsNeverDriveTheRingOrPopOuts() throws {
        func usage(_ spark: Int) throws -> UsageSnapshot {
            let m = try merged(#"{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":10,"limit_window_seconds":18000}},"additional_rate_limits":[{"limit_name":"Spark","metered_feature":"x","rate_limit":{"primary_window":{"used_percent":\#(spark),"limit_window_seconds":604800}}}]}"#)
            #expect(!m.limitReached)
            var u = UsageSnapshot.empty
            u.codex.windows = m.windows
            u.codex.plan = m.plan
            return u
        }
        var d = PeekEventDetector()
        #expect(d.diff(usage: try usage(10), now: now).isEmpty)
        let full = try usage(100)
        #expect(d.diff(usage: full, now: now).isEmpty)
        #expect(full.codex.mostConstrained?.label == "5h")
        #expect(full.codex.plan == "Pro 200")
    }

    @Test func popOutSaysWhatIsLeft() {
        var d = PeekEventDetector()
        func usage(_ used: Double) -> UsageSnapshot {
            var u = UsageSnapshot.empty
            u.codex.windows = [window(used)]
            return u
        }
        _ = d.diff(usage: usage(50), now: now)
        #expect(d.diff(usage: usage(82), now: now).map(\.title) == ["Codex 5h: 18% left"])
        #expect(d.diff(usage: usage(100), now: now).map(\.detail) == ["limit reached"])
    }

    @Test func windowsAreNamedLikeCodexNamesThem() {
        #expect(WindowLabeler.label(minutes: 299) == "5h")
        #expect(WindowLabeler.label(minutes: 10_079) == "Weekly")
        #expect(WindowLabeler.label(minutes: 44_640) == "Monthly")
        #expect(WindowLabeler.label(minutes: 527_040) == "Annual")
        #expect(WindowLabeler.kind(minutes: 10_000) == .weekly)
    }

    @Test func appServerAndLogFieldsParseToo() throws {
        let log = #"{"limit_id":"codex","primary":null,"credits":{"has_credits":true,"unlimited":false,"balance":"7"},"individual_limit":{"limit":"10","used":"9","remaining_percent":10,"resets_at":1790431976},"spend_control_reached":false}"#
        let server = #"{"limitId":"codex","credits":{"hasCredits":true,"unlimited":false,"balance":"7"},"individualLimit":{"unit":"credit","limit":"10","used":"9","remainingPercent":10,"resetsAt":1790431976},"spendControlReached":false}"#
        let parsed = try [log, server].map {
            try #require(CodexRecordDecoder.rateLimits(try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))))
        }
        #expect(parsed[0].credits == parsed[1].credits)
        #expect(parsed[0].spend == parsed[1].spend)
        #expect(parsed[0].spend?.remainingPercent == 10)
    }
}
