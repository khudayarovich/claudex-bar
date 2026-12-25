import ClaudexCore
import Foundation
import Observation

/// Derived, display-ready state. Assigns properties only when values change, so views that
/// read them don't re-render on every poll.
@Observable
final class IslandViewModel {
    struct UsageRowModel: Equatable, Identifiable {
        var id: String
        var label: String
        var percentText: String
        var fraction: Double?
        var level: UsageLevel
        var resetText: String?
        var resetHelp: String?
        /// A plain "label … value" line without a bar (Codex credits).
        var isNote = false
        /// An old reading, shown in grey.
        var isOld = false
    }

    struct ContextModel: Equatable {
        var text: String
        var fraction: Double
        var isHigh: Bool
        var help: String
    }

    struct ProviderSummary: Equatable {
        var provider: Provider
        var lamps = LampTriple.allOff
        var counts: AgentLamps
        var ring: Double?
        var ringLevel = UsageLevel.normal
        var plan: String?
        var usage: [UsageRowModel] = []
        var usageNote: String?
        /// "5h runs out around 15:40 at this pace", when that may come before the reset.
        var forecast: String?
        var forecastHelp: String?
        /// How to get current numbers, when these are old.
        var hint: UsageHint?
        var login = LoginState.unknown
        var accessibility = ""

        init(provider: Provider) {
            self.provider = provider
            counts = AgentLamps(provider: provider)
        }
    }

    struct SessionRowModel: Equatable, Identifiable {
        var id: String
        var provider: Provider
        var lamps: LampTriple
        var title: String
        var activity: String
        var since: Date
        var badge: String
        var appBundleID: String?
        var pid: Int32?
        var isAttention: Bool
        var context: ContextModel?
    }

    private(set) var claude = ProviderSummary(provider: .claude)
    private(set) var codex = ProviderSummary(provider: .codex)
    private(set) var rows: [SessionRowModel] = []
    private(set) var hiddenRowCount = 0
    private(set) var lastUpdate: Date?
    /// A newer release of ClaudexBar.
    var update: AppVersion?

    /// Tools whose sign-in page is open in the browser.
    var signingIn: Set<Provider> = [] {
        didSet { if signingIn != oldValue { recompute(now: Date()) } }
    }

    var policy = LampPolicy()
    var maxVisibleRows = 6
    var maxUsageRows = 5
    /// Receives peek events detected in snapshot changes.
    var onPeek: (([PeekEvent]) -> Void)?

    @ObservationIgnored private var sessions = SessionSnapshot.empty
    @ObservationIgnored private var usage = UsageSnapshot.empty
    @ObservationIgnored private var detector = PeekEventDetector()
    @ObservationIgnored private var sessionsByID: [String: AgentSession] = [:]

    func summary(_ p: Provider) -> ProviderSummary { p == .claude ? claude : codex }

    func session(id: String) -> AgentSession? { sessionsByID[id] }

    var contentMetrics: ExpandedContentMetrics {
        func lines(_ s: ProviderSummary) -> Int { max(1, s.usage.count) + (s.forecast == nil && s.hint == nil ? 0 : 1) }
        let usageRows = max(lines(claude), lines(codex))
        return ExpandedContentMetrics(usageRows: usageRows, sessionRows: rows.count, hasMoreRow: hiddenRowCount > 0)
    }

    func apply(sessions snapshot: SessionSnapshot, now: Date = Date()) {
        sessions = snapshot
        sessionsByID = Dictionary(snapshot.sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        recompute(now: now)
        var reporting = Set<Provider>()
        if snapshot.health[.claudeSessions] != nil { reporting.insert(.claude) }
        if snapshot.health[.codexSessions] != nil { reporting.insert(.codex) }
        let events = detector.diff(sessions: snapshot.sessions, reporting: reporting, now: now)
        if !events.isEmpty { onPeek?(events) }
    }

    func apply(usage snapshot: UsageSnapshot, now: Date = Date()) {
        usage = snapshot
        recompute(now: now)
        let events = detector.diff(usage: snapshot, now: now)
        if !events.isEmpty { onPeek?(events) }
    }

    /// Time-dependent parts (fresh → parked yellow, reset countdowns).
    func tick(now: Date = Date()) { recompute(now: now) }

    private func recompute(now: Date) {
        let lamps = Aggregator.lamps(sessions.sessions, now: now, policy: policy)
        set(\.claude, makeSummary(.claude, lamps: lamps[.claude] ?? AgentLamps(provider: .claude), now: now))
        set(\.codex, makeSummary(.codex, lamps: lamps[.codex] ?? AgentLamps(provider: .codex), now: now))

        let ordered = Aggregator.ordered(sessions.sessions, now: now, policy: policy)
        let visible = ordered.prefix(maxVisibleRows).map { s in
            SessionRowModel(
                id: s.id, provider: s.provider,
                lamps: .single(s.state, fresh: s.freshness(now: now, window: policy.freshWindow) != .parked),
                title: s.title,
                activity: s.activity, since: s.stateSince, badge: s.origin.badge,
                appBundleID: s.appBundleID, pid: s.pid,
                isAttention: s.state.lamp == .red,
                context: s.context.map { Self.contextModel($0, s.provider) }
            )
        }
        set(\.rows, Array(visible))
        set(\.hiddenRowCount, max(0, ordered.count - visible.count))
        let newest = [sessions.generatedAt, usage.generatedAt].filter { $0 != .distantPast }.max()
        set(\.lastUpdate, newest)
    }

    private static func contextModel(_ c: ContextUsage, _ p: Provider) -> ContextModel {
        ContextModel(text: Formatters.context(c, p), fraction: (c.usedPercent).rounded() / 100, isHigh: c.usedPercent >= 80,
                     help: "\(Formatters.tokens(c.tokens)) of \(Formatters.tokens(c.window)) tokens in context"
                         + (c.compacts ? " · Claude Code compacts it when it's nearly full" : ""))
    }

    private func makeSummary(_ p: Provider, lamps: AgentLamps, now: Date) -> ProviderSummary {
        var s = ProviderSummary(provider: p)
        s.lamps = LampTriple(lamps)
        s.counts = lamps
        let u = usage[p]
        s.plan = u.plan
        let constrained = u.mostConstrained
        s.ring = constrained?.fraction
        s.ringLevel = UsageLevel(percent: constrained?.usedPercent)
        s.usage = Array(Self.usageRows(u, provider: p, now: now).prefix(maxUsageRows))
        let soonest = Self.soonestForecast(u, now: now)
        s.forecast = soonest.flatMap { Formatters.shortForecast($0, now: now) }
        s.forecastHelp = soonest.flatMap { Formatters.forecast($0, now: now) }
        s.hint = s.forecast == nil ? u.hint : nil
        if s.hint != nil, signingIn.contains(p) { s.hint = .signingIn(p) }
        s.login = u.login
        switch u.status {
        case .loading: s.usageNote = "Loading usage…"
        case .ok: s.usageNote = nil
        case let .stale(since): s.usageNote = "As of \(Formatters.elapsed(since: since, now: now)) ago"
        case let .unavailable(reason): s.usageNote = reason
        }
        var parts: [String] = []
        if lamps.attention > 0 { parts.append("\(lamps.attention) need attention") }
        if lamps.working > 0 { parts.append("\(lamps.working) working") }
        let waiting = lamps.waitingFresh + lamps.waitingParked
        if waiting > 0 { parts.append("\(waiting) waiting for you") }
        if parts.isEmpty { parts.append("no sessions") }
        if let c = constrained, c.usedPercent != nil {
            parts.append("\(c.label) usage \(Formatters.usage(c, p))" + (p.showsRemainingUsage ? "" : " used"))
        }
        if let forecast = s.forecastHelp { parts.append(forecast) }
        s.accessibility = "\(p.displayName): " + parts.joined(separator: ", ")
        return s
    }

    /// The first limit that may run out before it resets. Old readings say nothing about the pace now.
    private static func soonestForecast(_ u: ProviderUsage, now: Date) -> UsageWindow? {
        guard case .ok = u.status, !u.isAtLimit else { return nil }
        return u.windows.filter { w in w.forecast.map { $0.beforeReset != false && $0.runsOutAt > now } ?? false }
            .min { $0.forecast!.runsOutAt < $1.forecast!.runsOutAt }
    }

    /// The plan's windows, then notes, then limits for single models: Codex's own order.
    private static func usageRows(_ u: ProviderUsage, provider p: Provider, now: Date) -> [UsageRowModel] {
        func row(_ w: UsageWindow) -> UsageRowModel {
            let pace = w.forecast.flatMap { $0.beforeReset == false ? "lasts until it resets at this pace" : nil }
            let isOld = w.isAtLeast || (w.usedPercent == nil && u.hint != nil)
            let old = w.isAtLeast ? "at least \(Formatters.percent(w.usedPercent)) used" : isOld ? "current usage not known" : nil
            let help = [w.label, old, w.detail, Formatters.reset(w, p, now: now), pace, "from \(w.source.displayName)"]
            return UsageRowModel(id: w.id, label: w.label, percentText: Formatters.usage(w, p),
                                 fraction: w.barFraction(p), level: UsageLevel(percent: w.usedPercent),
                                 resetText: Formatters.shortReset(w, p, now: now),
                                 resetHelp: help.compactMap { $0 }.joined(separator: " · "), isOld: isOld)
        }
        let isSpend = { (w: UsageWindow) in w.id == CodexUsageParser.spendID }
        return u.windows.filter { !$0.isExtra && !isSpend($0) }.map(row)
            + u.notes.map { UsageRowModel(id: $0.id, label: $0.label, percentText: $0.value, level: .normal,
                                          resetHelp: "\($0.label) · \($0.value)", isNote: true) }
            + u.windows.filter(isSpend).map(row)
            + u.windows.filter(\.isExtra).map(row)
    }

    private func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<IslandViewModel, T>, _ value: T) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}
