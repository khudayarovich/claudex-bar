import Foundation

public enum UsageSource: String, Sendable, Hashable {
    case claudeOAuthAPI, claudeCode, claudeDesktopCache, codexWham, codexAppServer, codexRollout, demo

    public var displayName: String {
        switch self {
        case .claudeOAuthAPI: return "Anthropic API"
        case .claudeCode: return "Claude Code"
        case .claudeDesktopCache: return "Claude app"
        case .codexWham: return "ChatGPT API"
        case .codexAppServer: return "Codex app-server"
        case .codexRollout: return "Codex logs"
        case .demo: return "Demo"
        }
    }
}

public enum WindowKind: Sendable, Hashable {
    case session5h
    case weekly
    case weeklyScoped(String)
    case other(String)
}

public struct UsageWindow: Sendable, Hashable, Identifiable {
    public var id: String
    public var kind: WindowKind
    /// Short label: "5h", "Weekly", "Weekly · Opus".
    public var label: String
    /// 0…100; nil when the source has no value for this window.
    public var usedPercent: Double?
    public var resetsAt: Date?
    public var windowDuration: TimeInterval?
    public var source: UsageSource
    /// When the value was observed (sample time, response time, or log record time).
    public var fetchedAt: Date
    /// The window has reset since the value was observed (value shown as 0 %).
    public var isReset: Bool
    /// `resetsAt` was estimated from sampled history rather than reported.
    public var resetIsEstimate: Bool
    /// Extra text for tooltips, e.g. "1,250 of 5,000 credits used".
    public var detail: String? = nil
    /// Something is left, but it rounds to 0 % ("<1% left").
    public var hasSliverLeft = false
    /// Applies only to one model or feature, so it never drives the ring or the pop-outs.
    public var isExtra = false
    /// Where the window is heading at the current pace, once there are enough readings.
    public var forecast: UsageForecast? = nil
    /// The latest moment the window can reset, for sources that don't say when it does.
    public var resetsBy: Date? = nil
    /// The reading is old and usage only grows until the reset: "17%+". Too vague for the ring.
    public var isAtLeast = false

    public init(
        id: String, kind: WindowKind, label: String, usedPercent: Double?, resetsAt: Date?,
        windowDuration: TimeInterval?, source: UsageSource, fetchedAt: Date, isReset: Bool = false,
        resetIsEstimate: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.windowDuration = windowDuration
        self.source = source
        self.fetchedAt = fetchedAt
        self.isReset = isReset
        self.resetIsEstimate = resetIsEstimate
    }

    /// Applies the reset rule: if the window has already reset, report 0 %.
    public func resolved(now: Date) -> UsageWindow {
        guard let r = resetsAt ?? resetsBy, r <= now, fetchedAt < r else { return self }
        var copy = self
        copy.usedPercent = 0
        copy.isReset = true
        copy.resetsAt = nil
        copy.resetsBy = nil
        copy.resetIsEstimate = false
        copy.detail = nil
        copy.hasSliverLeft = false
        copy.forecast = nil
        return copy
    }

    /// What a reading still says once it's old and work may have gone on since: at least that much,
    /// or nothing at all if it was 0 % or the window has started over.
    public func outdated() -> UsageWindow {
        var copy = self
        copy.forecast = nil
        guard let used = usedPercent, used > 0, !isReset else {
            copy.usedPercent = nil
            copy.isReset = false
            return copy
        }
        copy.isAtLeast = used < 100
        return copy
    }

    /// Used fraction, 0…1. The rings fill with it on both sides, so a longer ring always means more used.
    public var fraction: Double? { usedPercent.map { min(max($0 / 100, 0), 1) } }

    /// What a bar in the panel shows, like the number next to it: the used part for Claude, the part
    /// that's left for Codex. The Codex bar starts full and drains, as in the Codex app.
    public func barFraction(_ provider: Provider) -> Double? {
        provider.showsRemainingUsage ? remainingPercent.map { $0 / 100 } : fraction
    }
    /// 100 − used, 0…100.
    public var remainingPercent: Double? { usedPercent.map { min(max(100 - $0, 0), 100) } }
}

extension Provider {
    /// The numbers read the way each app writes them: what's used for Claude, what's left for Codex.
    public var showsRemainingUsage: Bool { self == .codex }
}

/// A usage line without a percentage, such as Codex's credit balance.
public struct UsageNote: Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var value: String

    public init(id: String, label: String, value: String) {
        self.id = id
        self.label = label
        self.value = value
    }
}

public struct UsageHint: Sendable, Hashable {
    public var text: String
    public var help: String
    /// Clicking the hint starts the tool's own sign-in.
    public var signsIn: Bool

    public init(text: String, help: String, signsIn: Bool = false) {
        self.text = text
        self.help = help
        self.signsIn = signsIn
    }

    public static func signIn(_ provider: Provider) -> UsageHint {
        let tool = provider.toolName
        return UsageHint(text: "Sign in to \(tool) to see your limits",
                         help: "Opens \(tool)'s own sign-in page in your browser. ClaudexBar never sees your password", signsIn: true)
    }

    public static func signingIn(_ provider: Provider) -> UsageHint {
        UsageHint(text: "Finish signing in in your browser",
                  help: "\(provider.toolName) is waiting for you to sign in. You can cancel it in Settings, under Accounts")
    }
}

/// Whether the tool's saved login can be used to read the limits.
public enum LoginState: Sendable, Hashable {
    case unknown, signedIn, signInNeeded
}

public enum UsageStatus: Sendable, Hashable {
    case loading
    case ok
    case stale(since: Date)
    case unavailable(String)
}

public struct ProviderUsage: Sendable, Hashable {
    public var provider: Provider
    public var plan: String?
    public var windows: [UsageWindow]
    public var limitReached: Bool
    public var status: UsageStatus
    public var lastSuccessAt: Date?
    public var notes: [UsageNote] = []
    /// What the user can do to get current numbers, when the ones here are old or missing.
    public var hint: UsageHint? = nil
    public var login = LoginState.unknown
    /// Tells accounts apart without naming them, so one account's pace isn't applied to another.
    public var accountTag: String?

    public init(provider: Provider, plan: String? = nil, windows: [UsageWindow] = [], limitReached: Bool = false,
                status: UsageStatus = .loading, lastSuccessAt: Date? = nil) {
        self.provider = provider
        self.plan = plan
        self.windows = windows
        self.limitReached = limitReached
        self.status = status
        self.lastSuccessAt = lastSuccessAt
    }

    /// The window closest to its limit (drives the ring around the glyph).
    public var mostConstrained: UsageWindow? {
        windows.filter { $0.usedPercent != nil && !$0.isExtra && !$0.isAtLeast }.max { ($0.usedPercent ?? 0) < ($1.usedPercent ?? 0) }
    }

    public var isAtLimit: Bool { limitReached || (mostConstrained?.usedPercent ?? 0) >= 100 }
}

public struct UsageSnapshot: Sendable, Equatable {
    public var claude: ProviderUsage
    public var codex: ProviderUsage
    public var generatedAt: Date

    public init(claude: ProviderUsage, codex: ProviderUsage, generatedAt: Date) {
        self.claude = claude
        self.codex = codex
        self.generatedAt = generatedAt
    }

    public static let empty = UsageSnapshot(
        claude: ProviderUsage(provider: .claude), codex: ProviderUsage(provider: .codex), generatedAt: .distantPast)

    public subscript(provider: Provider) -> ProviderUsage {
        provider == .claude ? claude : codex
    }
}

public enum WindowLabeler {
    private static let named: [(minutes: Double, label: String)] = [
        (300, "5h"), (1440, "Daily"), (10_080, "Weekly"), (43_200, "Monthly"), (525_600, "Annual"),
    ]

    /// Snaps a reported length to the standard window within 5 % of it (services report
    /// 10,079 minutes for a week, or 31 days for a month).
    public static func canonical(minutes: Double) -> Double {
        named.first { abs(minutes - $0.minutes) <= $0.minutes * 0.05 }?.minutes ?? minutes.rounded()
    }

    public static func kind(minutes: Double) -> WindowKind {
        switch canonical(minutes: minutes) {
        case 300: return .session5h
        case 10_080: return .weekly
        default: return .other(label(minutes: minutes))
        }
    }

    public static func label(minutes: Double) -> String {
        let m = canonical(minutes: minutes)
        if let known = named.first(where: { $0.minutes == m }) { return known.label }
        if m >= 1440, m.truncatingRemainder(dividingBy: 1440) < 1 { return "\(Int(m / 1440))d" }
        if m >= 60 { return "\(Int((m / 60).rounded()))h" }
        return "\(Int(m))m"
    }

    /// Sort order for display: 5h, weekly, weekly-scoped, others.
    public static func order(_ kind: WindowKind) -> Int {
        switch kind {
        case .session5h: return 0
        case .weekly: return 1
        case .weeklyScoped: return 2
        case .other: return 3
        }
    }
}
