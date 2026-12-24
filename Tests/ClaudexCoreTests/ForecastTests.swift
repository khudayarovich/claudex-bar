import Foundation
import Testing
@testable import ClaudexCore

@Suite("Limit forecast")
struct ForecastTests {
    let t0 = TimeParsing.iso8601("2026-09-24T12:00:00Z")!

    func usage(_ used: Double, at: Date, reset: Date?, duration: TimeInterval = 18_000, account: String? = nil,
               extra: Bool = false, estimate: Bool = false, provider: Provider = .claude) -> ProviderUsage {
        var w = UsageWindow(id: "\(provider.rawValue).w", kind: .session5h, label: "5h", usedPercent: used, resetsAt: reset,
                            windowDuration: duration, source: .claudeOAuthAPI, fetchedAt: at)
        w.isExtra = extra
        w.resetIsEstimate = estimate
        var u = ProviderUsage(provider: provider, plan: nil, windows: [w], limitReached: false, status: .ok, lastSuccessAt: at)
        u.accountTag = account
        return u
    }

    /// Feeds (minute, used) readings and returns the last forecast.
    func run(_ points: [(Double, Double)], resetMinute: Double?, duration: TimeInterval = 18_000) -> UsageForecast? {
        var h = UsageHistory()
        var last: UsageForecast?
        for (m, v) in points {
            let u = h.record(usage(v, at: t0.addingTimeInterval(m * 60), reset: resetMinute.map { t0.addingTimeInterval($0 * 60) },
                                   duration: duration))
            last = u.windows[0].forecast
        }
        return last
    }

    @Test func steadyPaceGivesATimeBeforeTheReset() throws {
        // 1 % a minute, 60 % used at 12:30 → full at 13:10; the window resets at 15:00.
        let f = try #require(run((0...6).map { (Double($0) * 5, 30 + Double($0) * 5) }, resetMinute: 180))
        #expect(f.runsOutAt == t0.addingTimeInterval(70 * 60))
        #expect(f.beforeReset == true)
    }

    @Test func slowPaceLastsUntilTheReset() throws {
        // 0.1 % a minute, 50 % used: full in 500 minutes, reset in 60.
        let f = try #require(run((0...6).map { (Double($0) * 10, 44 + Double($0)) }, resetMinute: 120))
        #expect(f.beforeReset == false)
    }

    @Test func aPauseEndsTheForecast() {
        let busy = (0...6).map { (Double($0) * 5, 30 + Double($0) * 5) }
        #expect(run(busy, resetMinute: 280) != nil)
        #expect(run(busy + [(60, 60), (95, 60)], resetMinute: 280) == nil)
    }

    @Test func saysNothingTooEarlyOrAtTheLimit() {
        // One reading 10 minutes into the window is not a pace.
        #expect(run([(0, 20)], resetMinute: 290) == nil)
        #expect(run([(0, 90), (30, 100)], resetMinute: 180) == nil)
        #expect(run([(0, 2), (30, 6)], resetMinute: 180) == nil)
        #expect(run([(0, 50)], resetMinute: nil) == nil)
    }

    @Test func firstReadingUsesTheAverageSinceTheWindowStarted() throws {
        // 2 h into the window, 60 % used: 0.5 % a minute → 80 more minutes.
        let f = try #require(run([(0, 60)], resetMinute: 180))
        #expect(f.runsOutAt == t0.addingTimeInterval(80 * 60))
        #expect(f.beforeReset == true)
    }

    @Test func weeklyPaceCountsAWholeDay() throws {
        let week: TimeInterval = 7 * 86_400
        // 10 % a day measured over 24 h, 50 % used → 5 more days, 6 days before the reset.
        let day: [(Double, Double)] = (0...24).map { hour in
            let h = Double(hour)
            return (h * 60, 40 + h * 10 / 24)
        }
        let f = try #require(run(day, resetMinute: 7 * 1440, duration: week))
        #expect(abs(f.runsOutAt.timeIntervalSince(t0.addingTimeInterval(6 * 86_400))) <= 1800)
        #expect(f.beforeReset == true)
        // A burst of 20 minutes on the first day of the window says nothing about the week.
        #expect(run([(0, 10), (20, 14)], resetMinute: 6.8 * 1440, duration: week) == nil)
    }

    @Test func aResetStartsOver() {
        var h = UsageHistory()
        for m in stride(from: 0.0, through: 30, by: 5) {
            _ = h.record(usage(60 + m, at: t0.addingTimeInterval(m * 60), reset: t0.addingTimeInterval(2400)))
        }
        #expect(h.series["claude.w"]?.samples.count == 7)
        let next = t0.addingTimeInterval(2700)
        #expect(h.record(usage(12, at: next, reset: next.addingTimeInterval(17_700))).windows[0].forecast == nil)
        #expect(h.series["claude.w"]?.samples.count == 1)
    }

    @Test func anotherAccountStartsOver() {
        var h = UsageHistory()
        let reset = t0.addingTimeInterval(9000)
        _ = h.record(usage(30, at: t0, reset: reset, account: "a"))
        _ = h.record(usage(20, at: t0, reset: reset, account: "x", provider: .codex))
        _ = h.record(usage(31, at: t0.addingTimeInterval(300), reset: reset, account: "b"))
        #expect(h.series["claude.w"]?.samples.map(\.v) == [31])
        #expect(h.series["codex.w"]?.samples.map(\.v) == [20])
    }

    @Test func frequentReadingsStayFew() throws {
        var h = UsageHistory()
        for s in stride(from: 0.0, through: 7200, by: 5) {
            _ = h.record(usage(20 + s / 200, at: t0.addingTimeInterval(s), reset: t0.addingTimeInterval(14_400)))
        }
        let samples = try #require(h.series["claude.w"]).samples
        #expect(samples.count <= 95)
        #expect(samples.last?.v == 56)
    }

    @Test func extrasAndOldReadingsAreLeftOut() {
        var h = UsageHistory()
        _ = h.record(usage(50, at: t0, reset: t0.addingTimeInterval(9000), extra: true))
        #expect(h.series.isEmpty)
        _ = h.record(usage(50, at: t0, reset: t0.addingTimeInterval(9000)))
        _ = h.record(usage(40, at: t0.addingTimeInterval(-600), reset: t0.addingTimeInterval(9000)))
        #expect(h.series["claude.w"]?.samples.map(\.v) == [50])
    }

    @Test func historySurvivesARestart() {
        let dir = TempDir()
        let store = UsageHistoryStore(path: dir.url("ClaudexBar/usage-history.json"))
        #expect(store.load() == UsageHistory())
        var h = UsageHistory()
        _ = h.record(usage(50, at: t0, reset: t0.addingTimeInterval(9000), account: UsageHistory.accountTag("fake-org")))
        store.save(h)
        #expect(store.load() == h)
        #expect(FileManager.default.contents(atPath: store.path).map { !String(decoding: $0, as: UTF8.self).contains("fake-org") } == true)
        dir.write("ClaudexBar/usage-history.json", "not json")
        #expect(store.load() == UsageHistory())
    }

    // MARK: Warning

    func snapshot(_ used: Double, at: Date, forecast: UsageForecast?, reset: Date) -> UsageSnapshot {
        var u = usage(used, at: at, reset: reset)
        u.windows[0].forecast = forecast
        return UsageSnapshot(claude: u, codex: ProviderUsage(provider: .codex), generatedAt: at)
    }

    @Test func warnsOncePerWindowAfterTwoReadings() {
        var d = PeekEventDetector()
        let reset = t0.addingTimeInterval(9000)
        let f = UsageForecast(runsOutAt: t0.addingTimeInterval(5400), beforeReset: true)
        func at(_ s: Double, _ used: Double, _ f: UsageForecast?, _ reset: Date) -> [PeekEvent.Kind] {
            let now = t0.addingTimeInterval(s)
            return d.diff(usage: snapshot(used, at: now, forecast: f, reset: reset), now: now).map(\.kind)
        }
        #expect(at(0, 40, nil, reset).isEmpty)
        #expect(at(300, 45, f, reset).isEmpty)
        #expect(at(600, 50, f, reset) == [.forecast])
        #expect(at(900, 55, nil, reset).isEmpty)
        #expect(at(1200, 60, f, reset).isEmpty)
        #expect(at(1500, 65, f, reset).isEmpty)
        #expect(at(1800, 82, f, reset) == [.usage])
    }

    @Test func noWarningAtLaunchOrWhenItLasts() {
        let reset = t0.addingTimeInterval(9000)
        let later = t0.addingTimeInterval(600)
        var d = PeekEventDetector()
        let f = UsageForecast(runsOutAt: t0.addingTimeInterval(5400), beforeReset: true)
        #expect(d.diff(usage: snapshot(50, at: t0, forecast: f, reset: reset), now: t0).isEmpty)
        #expect(d.diff(usage: snapshot(55, at: later, forecast: f, reset: reset), now: later).isEmpty)
        var e = PeekEventDetector()
        let lasts = UsageForecast(runsOutAt: t0.addingTimeInterval(20_000), beforeReset: false)
        for s in [0.0, 300, 600, 900] {
            let now = t0.addingTimeInterval(s)
            #expect(e.diff(usage: snapshot(50, at: now, forecast: s == 0 ? nil : lasts, reset: reset), now: now).isEmpty)
        }
    }

    @Test func forecastText() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let clock = ClockStyle(calendar: calendar, uses24Hour: true)
        var w = usage(50, at: t0, reset: nil).windows[0]
        #expect(Formatters.forecast(w, now: t0, clock: clock) == nil)
        w.forecast = UsageForecast(runsOutAt: t0.addingTimeInterval(13_200), beforeReset: true)
        #expect(Formatters.forecast(w, now: t0, clock: clock) == "5h runs out around 15:40 at this pace")
        #expect(Formatters.shortForecast(w, now: t0, clock: clock) == "5h runs out around 15:40 at this pace")
        w.forecast?.runsOutAt = t0.addingTimeInterval(86_400)
        #expect(Formatters.shortForecast(w, now: t0, clock: clock) == "5h runs out around 12:00 on 25 Sep")
    }
}
