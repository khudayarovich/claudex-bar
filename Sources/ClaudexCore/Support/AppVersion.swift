import Foundation

/// A dotted version number: "0.3.0" or "v0.3.0". Anything else is refused.
public struct AppVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let parts: [Int]

    public init(_ parts: [Int]) { self.parts = parts }

    public init?(_ text: String) {
        let numbers = (text.hasPrefix("v") ? text.dropFirst() : Substring(text)).split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(numbers.count), numbers.allSatisfy({ (1...6).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isNumber } })
        else { return nil }
        parts = numbers.compactMap { Int($0) }
    }

    public var description: String { parts.map(String.init).joined(separator: ".") }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<max(a.parts.count, b.parts.count) {
            let x = i < a.parts.count ? a.parts[i] : 0, y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x < y }
        }
        return false
    }
}

/// Asks GitHub which release is the latest. Sends nothing but the app's name and version.
public enum UpdateCheck {
    static let repository = "khudayarovich/claudex-bar"
    /// How often to ask, and how soon to ask again after a failure.
    public static let interval: TimeInterval = 86_400
    public static let retryInterval: TimeInterval = 4 * 3600

    public static func latest(http: HTTPClient, current: String) async -> AppVersion? {
        let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        let headers = ["Accept": "application/vnd.github+json", "User-Agent": "ClaudexBar/\(current)"]
        guard case let .success(r) = await http.get(url, headers: headers, timeout: 15), r.status == 200 else { return nil }
        return parse(r.body)
    }

    static func parse(_ body: Data) -> AppVersion? {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: body), root["draft"]?.bool != true,
              root["prerelease"]?.bool != true else { return nil }
        return root["tag_name"]?.string.flatMap(AppVersion.init)
    }

    /// Built here rather than taken from the reply, so it can only lead to this project's releases.
    public static func page(_ version: AppVersion) -> URL {
        URL(string: "https://github.com/\(repository)/releases/tag/v\(version)")!
    }

    public static func isDue(lastCheck: Date?, lastAttempt: Date?, now: Date) -> Bool {
        // A date in the future means the clock was changed.
        func passed(_ d: Date?, _ gap: TimeInterval) -> Bool { d.map { now.timeIntervalSince($0) >= gap || $0 > now } ?? true }
        return passed(lastCheck, interval) && passed(lastAttempt, retryInterval)
    }
}
