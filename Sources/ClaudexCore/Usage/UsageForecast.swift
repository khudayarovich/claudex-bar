import CryptoKit
import Foundation

/// Where a limit is heading at the current pace.
public struct UsageForecast: Sendable, Hashable {
    /// When the limit would be reached, rounded so it doesn't jump with every reading.
    public var runsOutAt: Date
    /// Whether that is before the window resets; nil when the reset time isn't known.
    public var beforeReset: Bool?

    public init(runsOutAt: Date, beforeReset: Bool?) {
        self.runsOutAt = runsOutAt
        self.beforeReset = beforeReset
    }
}

/// ClaudexBar's own record of usage readings, kept to work out the pace. Percentages and times only.
public struct UsageHistory: Sendable, Equatable, Codable {
    public struct Sample: Sendable, Equatable, Codable {
        public var t: Double
        public var v: Double
        var date: Date { Date(timeIntervalSince1970: t) }

        public init(_ date: Date, _ v: Double) {
            t = date.timeIntervalSince1970
            self.v = v
        }
    }

    public struct Series: Sendable, Equatable, Codable {
        /// First reading of the current window: it can't have started later.
        public var since: Double
        public var resetsAt: Double?
        public var samples: [Sample]
    }

    public var version = 1
    public var accounts: [String: String] = [:]
    public var series: [String: Series] = [:]

    public init() {}

    /// Adds a provider's readings and returns the usage with a forecast on each window that has one.
    public mutating func record(_ usage: ProviderUsage) -> ProviderUsage {
        let provider = usage.provider.rawValue
        if let account = usage.accountTag {
            // Another account's readings say nothing about this one's pace.
            if let known = accounts[provider], known != account {
                series = series.filter { !$0.key.hasPrefix(provider + ".") }
            }
            accounts[provider] = account
        }
        var out = usage
        for i in out.windows.indices {
            let w = out.windows[i]
            out.windows[i].forecast = nil
            guard !w.isExtra, let used = w.usedPercent, let duration = w.windowDuration, duration >= 3600 else { continue }
            guard !w.isReset else {
                series[w.id] = nil
                continue
            }
            add(used, at: w.fetchedAt, to: w, duration: duration)
            if let s = series[w.id] { out.windows[i].forecast = Self.forecast(s, window: w, duration: duration) }
        }
        return out
    }

    private mutating func add(_ used: Double, at: Date, to w: UsageWindow, duration: TimeInterval) {
        let sample = Sample(at, used)
        let reset = w.resetIsEstimate ? nil : w.resetsAt?.timeIntervalSince1970
        guard var s = series[w.id], let last = s.samples.last else {
            series[w.id] = Series(since: sample.t, resetsAt: reset, samples: [sample])
            return
        }
        guard sample.t > last.t else { return }
        let dropped = used < last.v - 5 || (used <= 0 && last.v > 0)
        let moved = reset.map { r in s.resetsAt.map { r - $0 > duration * 0.1 } ?? false } ?? false
        if dropped || moved || sample.t - last.t > duration {
            series[w.id] = Series(since: sample.t, resetsAt: reset, samples: [sample])
            return
        }
        let lookback = Self.lookback(duration)
        // Codex logs a reading every few seconds while it works; a point per minute is plenty.
        if s.samples.count >= 2, last.t - s.samples[s.samples.count - 2].t < lookback / 60 { s.samples.removeLast() }
        s.samples.append(sample)
        let oldest = sample.t - lookback * 1.5
        // Keep one older reading, to know the value where the lookback starts.
        if let first = s.samples.firstIndex(where: { $0.t >= oldest }), first > 1 { s.samples.removeFirst(first - 1) }
        s.resetsAt = reset ?? s.resetsAt
        series[w.id] = s
    }

    /// How far back the pace is measured: the last hour of a 5-hour window; a full day for a
    /// weekly one, so nights count too.
    static func lookback(_ duration: TimeInterval) -> TimeInterval {
        switch duration {
        case ...(6 * 3600): return 3600
        case ...(2 * 86_400): return 4 * 3600
        case ...(8 * 86_400): return 86_400
        default: return 3 * 86_400
        }
    }

    static func forecast(_ s: Series, window w: UsageWindow, duration: TimeInterval) -> UsageForecast? {
        guard let last = s.samples.last, last.v >= 10, last.v < 100, let first = s.samples.first else { return nil }
        let lookback = lookback(duration)
        let from = last.t - lookback
        let start: Sample
        if first.t <= from, let j = s.samples.firstIndex(where: { $0.t > from }), j > 0 {
            let a = s.samples[j - 1], b = s.samples[j]
            start = Sample(Date(timeIntervalSince1970: from), a.v + (b.v - a.v) * (from - a.t) / (b.t - a.t))
        } else {
            start = first
        }
        let span = last.t - start.t
        let perSecond: Double
        if span >= (duration <= 6 * 3600 ? lookback / 3 : lookback * 0.85) {
            guard last.v - start.v >= 2 else { return nil }   // barely moving
            perSecond = (last.v - start.v) / span
        } else if let reset = w.resetsAt, !w.resetIsEstimate {
            // Not enough readings yet: use the average since the window started.
            let elapsed = last.t - (reset.timeIntervalSince1970 - duration)
            guard elapsed >= max(duration * 0.1, lookback / 2) else { return nil }
            perSecond = last.v / elapsed
        } else {
            return nil
        }
        let left = (100 - last.v) / perSecond
        let runsOut = last.t + left
        let step: Double = duration <= 86_400 ? 300 : (left < 12 * 3600 ? 900 : 3600)
        let beforeReset: Bool?
        if let reset = w.resetsAt?.timeIntervalSince1970 {
            // A small margin, so it doesn't flip back and forth around the reset.
            beforeReset = runsOut < reset - duration * 0.02
        } else {
            beforeReset = runsOut >= s.since + duration ? false : nil
        }
        return UsageForecast(runsOutAt: Date(timeIntervalSince1970: (runsOut / step).rounded() * step), beforeReset: beforeReset)
    }

    /// A short tag that tells accounts apart without storing their id.
    static func accountTag(_ id: String?) -> String? {
        id.map { SHA256.hash(data: Data($0.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined() }
    }
}

/// Keeps the history in ClaudexBar's own folder.
public struct UsageHistoryStore: Sendable {
    public var path: String

    public init(path: String) { self.path = path }

    public static func standard(homeDirectory: String = NSHomeDirectory()) -> UsageHistoryStore {
        UsageHistoryStore(path: Paths.join(homeDirectory, "Library/Application Support/ClaudexBar/usage-history.json"))
    }

    public func load() -> UsageHistory {
        guard let data = FileManager.default.contents(atPath: path), data.count < 4 << 20,
              let h = try? JSONDecoder().decode(UsageHistory.self, from: data), h.version == 1 else { return UsageHistory() }
        return h
    }

    public func save(_ history: UsageHistory) {
        guard let data = try? JSONEncoder().encode(history) else { return }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? data.write(to: url, options: .atomic)
    }
}
