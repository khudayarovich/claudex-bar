import Foundation

// MARK: - Lamps

public enum LampMode: Sendable, Equatable {
    case off, dim, steady, breathing, blinking
}

/// The three lamps of one traffic light.
public struct LampTriple: Sendable, Equatable {
    public var red: LampMode
    public var yellow: LampMode
    public var green: LampMode

    public init(red: LampMode = .off, yellow: LampMode = .off, green: LampMode = .off) {
        self.red = red
        self.yellow = yellow
        self.green = green
    }

    public static let allOff = LampTriple()

    public init(_ lamps: AgentLamps) {
        self.init(
            red: lamps.red ? .blinking : .off,
            yellow: lamps.yellow == .fresh ? .steady : (lamps.yellow == .parked ? .dim : .off),
            green: lamps.green ? .breathing : .off
        )
    }

    /// The single lamp shown next to one session.
    public static func single(_ state: SessionState, fresh: Bool) -> LampTriple {
        switch state {
        case .needsAttention: return LampTriple(red: .blinking)
        case .waitingForUser: return LampTriple(yellow: fresh ? .steady : .dim)
        case .working: return LampTriple(green: .breathing)
        }
    }

    public var isAllOff: Bool { red == .off && yellow == .off && green == .off }
}

// MARK: - Formatting

public enum Formatters {
    /// "now", "45s", "12m", "3h", "2d".
    public static func elapsed(since: Date, now: Date) -> String {
        let s = max(0, now.timeIntervalSince(since))
        if s < 5 { return "now" }
        return Durations.short(s)
    }

    /// "2h 13m", "45m", "3d 4h".
    public static func countdown(_ interval: TimeInterval) -> String {
        let s = max(0, Int(interval))
        if s < 60 { return "<1m" }
        let d = s / 86_400, h = (s % 86_400) / 3600, m = (s % 3600) / 60
        if d > 0 { return h > 0 ? "\(d)d \(h)h" : "\(d)d" }
        if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
        return "\(m)m"
    }

    /// "resets in 2h 13m", "≈ resets in 40m", "reset", or nil when unknown.
    public static func reset(_ window: UsageWindow, now: Date) -> String? {
        if window.isReset { return "reset" }
        guard let r = window.resetsAt, r > now else { return nil }
        return (window.resetIsEstimate ? "≈ " : "") + "resets in " + countdown(r.timeIntervalSince(now))
    }

    /// Compact form for tight columns: "↻ 2h 13m", "≈↻ 40m", "reset".
    public static func shortReset(_ window: UsageWindow, now: Date) -> String? {
        if window.isReset { return "reset" }
        guard let r = window.resetsAt, r > now else { return nil }
        return (window.resetIsEstimate ? "≈" : "") + "↻ " + countdown(r.timeIntervalSince(now))
    }

    public static func percent(_ v: Double?) -> String {
        guard let v else { return "—" }
        return "\(Int(v.rounded()))%"
    }

    /// "950", "152K", "1M", "1.2M".
    public static func tokens(_ n: Int) -> String {
        if n < 1000 { return "\(n)" }
        if n < 999_500 { return "\(Int((Double(n) / 1000).rounded()))K" }
        let m = (Double(n) / 100_000).rounded() / 10
        return m == m.rounded() ? "\(Int(m))M" : "\(m)M"
    }

    /// "38% context" for Claude; "72% context left" for Codex.
    public static func context(_ c: ContextUsage, _ provider: Provider) -> String {
        provider.showsRemainingUsage ? "\(Int((100 - c.usedPercent).rounded()))% context left" : "\(Int(c.usedPercent.rounded()))% context"
    }

    /// "5h runs out around 15:40 at this pace".
    public static func forecast(_ w: UsageWindow, now: Date, clock: ClockStyle = .system) -> String? {
        w.forecast.map { "\(w.label) runs out around \(clock.text($0.runsOutAt, now: now)) at this pace" }
    }

    /// The same for a narrow column: a time on another day leaves no room for "at this pace".
    public static func shortForecast(_ w: UsageWindow, now: Date, clock: ClockStyle = .system) -> String? {
        guard let f = w.forecast else { return nil }
        if clock.calendar.isDate(f.runsOutAt, inSameDayAs: now) { return forecast(w, now: now, clock: clock) }
        return "\(w.label) runs out around \(clock.text(f.runsOutAt, now: now))"
    }

    // MARK: Per provider

    /// "32%" for Claude; "68% left" for Codex.
    public static func usage(_ w: UsageWindow, _ provider: Provider) -> String {
        guard provider.showsRemainingUsage else { return percent(w.usedPercent) + (w.isAtLeast ? "+" : "") }
        guard let left = w.remainingPercent else { return "—" }
        return w.hasSliverLeft ? "<1% left" : "\(Int(left.rounded(.toNearestOrEven)))% left"
    }

    /// "resets in 2h 13m" for Claude; "resets 12:44 on 28 Dec" for Codex.
    public static func reset(_ w: UsageWindow, _ provider: Provider, now: Date, clock: ClockStyle = .system) -> String? {
        guard provider.showsRemainingUsage, !w.isReset else { return reset(w, now: now) }
        guard let r = w.resetsAt, r > now else { return nil }
        return "resets " + clock.text(r, now: now)
    }

    /// The same for tight columns: "↻ 2h 13m", "↻ 12:44 on 28 Dec".
    public static func shortReset(_ w: UsageWindow, _ provider: Provider, now: Date, clock: ClockStyle = .system) -> String? {
        guard provider.showsRemainingUsage, !w.isReset else { return shortReset(w, now: now) }
        guard let r = w.resetsAt, r > now else { return nil }
        return "↻ " + clock.text(r, now: now)
    }
}

/// Reset times the way Codex writes them: "14:05" today, "14:05 on 28 Dec" on other days,
/// or "2:05 PM" when the system uses a 12-hour clock.
public struct ClockStyle: Sendable {
    public var calendar: Calendar
    public var uses24Hour: Bool

    public init(calendar: Calendar, uses24Hour: Bool) {
        self.calendar = calendar
        self.uses24Hour = uses24Hour
    }

    public static var system: ClockStyle {
        let hour = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .autoupdatingCurrent) ?? "HH"
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return ClockStyle(calendar: calendar, uses24Hour: !hour.contains("a"))
    }

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    public func text(_ date: Date, now: Date) -> String {
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let hour = c.hour ?? 0, minute = String(format: "%02d", c.minute ?? 0)
        let time = uses24Hour ? String(format: "%02d", hour) + ":" + minute
            : "\(hour % 12 == 0 ? 12 : hour % 12):\(minute) \(hour < 12 ? "AM" : "PM")"
        if calendar.isDate(date, inSameDayAs: now) { return time }
        return "\(time) on \(c.day ?? 1) \(Self.months[((c.month ?? 1) - 1) % 12])"
    }
}

public enum UsageLevel: Sendable, Equatable {
    case normal, elevated, high, critical

    public init(percent: Double?) {
        let p = percent ?? 0
        if p >= 100 { self = .critical } else if p >= 80 { self = .high } else if p >= 50 { self = .elevated } else { self = .normal }
    }
}

// MARK: - Peek events

public struct PeekEvent: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case attention, usage, forecast, finished

        public var priority: Int {
            switch self {
            case .attention: return 3
            case .usage, .forecast: return 2
            case .finished: return 1
            }
        }

        public var duration: TimeInterval {
            switch self {
            case .attention: return 5
            case .usage, .forecast: return 4
            case .finished: return 3
            }
        }
    }

    public var id: UUID
    /// Coalescing key, e.g. `attn:<session>`, `done:<session>`, `usage:<window>`.
    public var key: String
    public var kind: Kind
    public var provider: Provider
    public var lamp: LampColor
    public var title: String
    public var detail: String
    public var sessionID: String?
    public var createdAt: Date

    public init(key: String, kind: Kind, provider: Provider, lamp: LampColor, title: String, detail: String,
                sessionID: String?, createdAt: Date, id: UUID = UUID()) {
        self.id = id
        self.key = key
        self.kind = kind
        self.provider = provider
        self.lamp = lamp
        self.title = title
        self.detail = detail
        self.sessionID = sessionID
        self.createdAt = createdAt
    }
}

/// Turns snapshot changes into peek events. What a provider first reports after launch never peeks.
public struct PeekEventDetector: Sendable {
    public var finishedMinimumTurn: TimeInterval = 20
    public var thresholds: [Double] = [80, 100]
    private var previous: [String: AgentSession] = [:]
    private var reported: Set<Provider> = []
    /// Highest threshold already announced per window (0 = none).
    private var announced: [String: Double] = [:]
    /// Per window: the reset its early-limit warning belongs to, and the reading that first called for one.
    private var warned: [String: Date] = [:]
    private var warningSince: [String: Date] = [:]

    public init() {}

    /// `reporting` lists the providers whose first scan is done; nil means every provider with sessions.
    public mutating func diff(sessions: [AgentSession], reporting: Set<Provider>? = nil, now: Date) -> [PeekEvent] {
        defer {
            previous = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            reported.formUnion(reporting ?? [])
            reported.formUnion(sessions.map(\.provider))
        }
        var events: [PeekEvent] = []
        for s in sessions where reported.contains(s.provider) {
            let prev = previous[s.id]
            let name = "\(s.provider.displayName) · \(s.project ?? s.title)"
            switch s.state {
            case let .needsAttention(reason):
                if prev?.state != s.state {
                    events.append(PeekEvent(key: "attn:\(s.id)", kind: .attention, provider: s.provider, lamp: .red,
                                            title: name, detail: Self.attentionDetail(reason, activity: s.activity),
                                            sessionID: s.id, createdAt: now))
                }
            case .waitingForUser:
                if let prev, prev.state == .working, now.timeIntervalSince(prev.stateSince) >= finishedMinimumTurn {
                    events.append(PeekEvent(key: "done:\(s.id)", kind: .finished, provider: s.provider, lamp: .yellow,
                                            title: "Done · \(s.project ?? s.title)", detail: s.provider.displayName,
                                            sessionID: s.id, createdAt: now))
                }
            case .working:
                break
            }
        }
        return events
    }

    static func attentionDetail(_ reason: AttentionReason, activity: String) -> String {
        switch reason {
        case let .approval(tool, _): return "needs approval" + (tool.map { " — \($0)" } ?? "")
        case let .question(h): return "has a question" + (h.map { " — \($0)" } ?? "")
        case .input: return activity
        case .error: return activity
        case .usageLimit: return "hit the usage limit"
        }
    }

    public mutating func diff(usage: UsageSnapshot, now: Date) -> [PeekEvent] {
        var events: [PeekEvent] = []
        for provider in Provider.allCases {
            for w in usage[provider].windows where !w.isExtra {
                guard let v = w.usedPercent else { continue }
                let key = "\(provider.rawValue):\(w.id)"
                let crossed = thresholds.last { v >= $0 } ?? 0
                if let e = forecastWarning(w, key: key, provider: provider, used: v, now: now) { events.append(e) }
                guard let before = announced[key] else {
                    announced[key] = crossed
                    continue
                }
                if crossed > before {
                    announced[key] = crossed
                    let reset = Formatters.reset(w, provider, now: now).map { " · \($0)" } ?? ""
                    let name = "\(provider.displayName) \(w.label)"
                    events.append(PeekEvent(
                        key: "usage:\(key)", kind: .usage, provider: provider, lamp: crossed >= 100 ? .red : .yellow,
                        title: provider.showsRemainingUsage ? "\(name): \(Formatters.usage(w, provider))" : "\(name) at \(Int(crossed))%",
                        detail: (crossed >= 100 ? "limit reached" : "usage is high") + reset, sessionID: nil, createdAt: now))
                } else if v < before - 5 {
                    // Clearly back below, not just two sources rounding differently.
                    announced[key] = crossed
                }
            }
        }
        return events
    }
}

extension PeekEventDetector {
    /// Once per window, when two readings in a row say the limit comes before the reset. Not at
    /// launch, not early in a window, and not after the 80 % alert, which says the same.
    private mutating func forecastWarning(_ w: UsageWindow, key: String, provider: Provider, used: Double, now: Date) -> PeekEvent? {
        guard let f = w.forecast, f.beforeReset == true, let reset = w.resetsAt, f.runsOutAt > now,
              used >= 25, used < (thresholds.first ?? 80) else {
            warningSince[key] = nil
            return nil
        }
        if let known = warned[key], abs(known.timeIntervalSince(reset)) < (w.windowDuration ?? 0) * 0.1 { return nil }
        guard announced[key] != nil else {
            warned[key] = reset
            return nil
        }
        guard let first = warningSince[key] else {
            warningSince[key] = w.fetchedAt
            return nil
        }
        guard w.fetchedAt.timeIntervalSince(first) >= 120 else { return nil }
        warned[key] = reset
        warningSince[key] = nil
        return PeekEvent(key: "forecast:\(key)", kind: .forecast, provider: provider, lamp: .yellow,
                         title: "\(provider.displayName) \(w.label) runs out around \(ClockStyle.system.text(f.runsOutAt, now: now))",
                         detail: "at this pace", sessionID: nil, createdAt: now)
    }
}

/// Priority queue of peeks with coalescing, preemption and hover-hold.
public struct PeekQueue: Sendable {
    public enum Effect: Sendable, Equatable {
        case none
        case show(PeekEvent)
        case hide
    }

    public private(set) var current: PeekEvent?
    public private(set) var shownAt: Date?
    public private(set) var deadline: Date?
    public private(set) var queued: [PeekEvent] = []
    public private(set) var isHeld = false
    private var heldRemaining: TimeInterval?

    public var maxQueued = 5
    public var maxQueueAge: TimeInterval = 30
    public var minimumShowBeforePreempt: TimeInterval = 1.2

    public init() {}

    public mutating func enqueue(_ e: PeekEvent, now: Date) -> Effect {
        if var cur = current, cur.key == e.key {
            cur.title = e.title
            cur.detail = e.detail
            cur.lamp = e.lamp
            current = cur
            if !isHeld { deadline = max(deadline ?? now, now.addingTimeInterval(2)) }
            return .show(cur)
        }
        queued.removeAll { $0.key == e.key }
        guard let cur = current else {
            return show(e, now: now)
        }
        let canPreempt = !isHeld && now.timeIntervalSince(shownAt ?? now) >= minimumShowBeforePreempt
        if e.kind.priority > cur.kind.priority && canPreempt {
            if cur.kind != .finished { insert(cur) }
            return show(e, now: now)
        }
        insert(e)
        return .none
    }

    /// The current peek's timer fired.
    public mutating func expire(now: Date) -> Effect {
        guard !isHeld, let d = deadline, now >= d.addingTimeInterval(-0.05) else { return .none }
        current = nil
        shownAt = nil
        deadline = nil
        while let next = queued.first {
            queued.removeFirst()
            if now.timeIntervalSince(next.createdAt) <= maxQueueAge { return show(next, now: now) }
        }
        return .hide
    }

    public mutating func hold(now: Date) {
        guard !isHeld, current != nil else { return }
        isHeld = true
        heldRemaining = deadline.map { max(0, $0.timeIntervalSince(now)) }
        deadline = nil
    }

    public mutating func release(now: Date) {
        guard isHeld else { return }
        isHeld = false
        if current != nil { deadline = now.addingTimeInterval(max(1.5, heldRemaining ?? 1.5)) }
        heldRemaining = nil
    }

    public mutating func clear() {
        current = nil
        shownAt = nil
        deadline = nil
        queued.removeAll()
        isHeld = false
        heldRemaining = nil
    }

    private mutating func show(_ e: PeekEvent, now: Date) -> Effect {
        current = e
        shownAt = now
        deadline = now.addingTimeInterval(e.kind.duration)
        return .show(e)
    }

    private mutating func insert(_ e: PeekEvent) {
        queued.append(e)
        queued.sort { a, b in
            a.kind.priority != b.kind.priority ? a.kind.priority > b.kind.priority : a.createdAt < b.createdAt
        }
        if queued.count > maxQueued { queued.removeLast(queued.count - maxQueued) }
    }
}
