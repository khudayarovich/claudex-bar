import Foundation

/// How full a session's context is.
public struct ContextUsage: Sendable, Hashable {
    /// Tokens in the context after the latest reply.
    public var tokens: Int
    /// What the tool counts as full: where Claude Code compacts, or Codex's context window.
    public var window: Int
    /// 0…100, the way the tool itself counts.
    public var usedPercent: Double
    /// Whether the session is compacted when the window is nearly full.
    public var compacts = false

    public init(tokens: Int, window: Int, usedPercent: Double) {
        self.tokens = tokens
        self.window = window
        self.usedPercent = min(max(usedPercent, 0), 100)
    }

    /// Codex leaves its fixed instructions (12,000 tokens) out of the percentage.
    public static func codex(tokens: Int, window: Int) -> ContextUsage? {
        let baseline = 12_000
        guard tokens >= 0, window > baseline else { return nil }
        return ContextUsage(tokens: tokens, window: window,
                            usedPercent: Double(max(tokens - baseline, 0)) / Double(window - baseline) * 100)
    }
}

/// The parts of Claude Code's settings that decide when a session compacts. Claude Code shows
/// context as a share of that size, not of the model's full window. A size set for one launch
/// (`--autocompact`, a shell variable) or in a project's settings can't be seen from here.
public struct ClaudeContextSettings: Sendable, Equatable {
    /// One settings file: sizes per model and for every model. 0 stands for "auto".
    struct Layer: Sendable, Equatable {
        var models: [String: Int] = [:]
        var all: Int?
    }

    /// Highest precedence first.
    var layers: [Layer] = []
    var override: Int?
    var autoCompact = true
    var only200K = false

    public init() {}

    /// `files`: contents of the settings files, highest precedence first.
    public init(files: [Data]) {
        var sawAutoCompact = false
        for data in files {
            guard let root = try? JSONDecoder().decode(JSONValue.self, from: data) else { continue }
            var layer = Layer()
            for (model, entry) in root["modelSettings"]?.object ?? [:] {
                if let size = Self.size(entry["autoCompactWindow"]) { layer.models[model] = size }
            }
            layer.all = Self.size(root["autoCompactWindow"])
            layers.append(layer)
            if !sawAutoCompact, let on = root["autoCompactEnabled"]?.bool {
                autoCompact = on
                sawAutoCompact = true
            }
            let env = root["env"]
            func isOn(_ key: String) -> Bool { ["1", "true"].contains(env?[key]?.string?.lowercased() ?? "") || env?[key]?.double == 1 }
            if isOn("DISABLE_AUTO_COMPACT") || isOn("DISABLE_COMPACT") { autoCompact = false; sawAutoCompact = true }
            if isOn("CLAUDE_CODE_DISABLE_1M_CONTEXT") { only200K = true }
            if override == nil, let size = Self.size(env?["CLAUDE_CODE_AUTO_COMPACT_WINDOW"]), size > 0 { override = size }
        }
    }

    /// 500000, "500000", "500k", "1M", or 0 for "auto".
    static func size(_ v: JSONValue?) -> Int? {
        if let n = v?.double { return n >= 1 && n < 1e9 ? Int(n) : nil }
        guard var s = v?.string?.trimmingCharacters(in: .whitespaces).lowercased(), !s.isEmpty else { return nil }
        if s == "auto" { return 0 }
        var scale = 1.0
        if s.hasSuffix("k") { scale = 1e3 } else if s.hasSuffix("m") { scale = 1e6 }
        if scale > 1 { s.removeLast() }
        guard let n = Double(s), n > 0, n * scale < 1e9 else { return nil }
        return Int(n * scale)
    }

    public func usage(tokens: Int, model: String, version: String?) -> ContextUsage? {
        guard tokens > 0, let window = window(model: model, version: version, tokens: tokens) else { return nil }
        var c = ContextUsage(tokens: tokens, window: window, usedPercent: Double(tokens) / Double(window) * 100)
        c.compacts = autoCompact
        return c
    }

    func window(model: String, version: String?, tokens: Int) -> Int? {
        guard let native = Self.hasNative1M(model) else { return nil }
        var limit = model.lowercased().contains("[1m]") || native ? 1_000_000 : 200_000
        if only200K { limit = 200_000 }
        if tokens > limit { limit = 1_000_000 }   // a 1M variant the log doesn't name
        guard autoCompact else { return limit }
        if let size = override ?? configured(model) { return min(max(size, 100_000), limit) }
        // "Auto": near 400K on 1M models since 2.1.334. Resumed past that, it's the full window.
        let hasAuto = version.flatMap(AppVersion.init).map { $0 >= AppVersion([2, 1, 334]) } ?? true
        return limit == 1_000_000 && native && hasAuto && tokens <= 400_000 ? 400_000 : limit
    }

    private func configured(_ model: String) -> Int? {
        let name = Self.canonical(model)
        for layer in layers {
            if let size = layer.models[name] ?? layer.all { return size > 0 ? size : nil }
        }
        return nil
    }

    /// "claude-haiku-4-5-20251001" and "claude-opus-4-6[1m]" → "claude-haiku-4-5", "claude-opus-4-6".
    static func canonical(_ model: String) -> String {
        var s = model.lowercased()
        if let i = s.firstIndex(of: "[") { s = String(s[..<i]) }
        if let i = s.range(of: "claude-") { s = String(s[i.lowerBound...]) }
        return s.replacing(/[-@]\d{8}.*$/, with: "")
    }

    /// Whether the model runs with a 1M window by default; nil for one that isn't Claude's.
    static func hasNative1M(_ model: String) -> Bool? {
        let s = canonical(model)
        guard let m = s.firstMatch(of: /(fable|opus|sonnet|haiku)-(\d{1,2})(?:-(\d{1,2}))?(?!\d)/) else {
            // Claude Code assumes 1M for a Claude model it doesn't know.
            return s.hasPrefix("claude-") && !s.hasPrefix("claude-3") && !s.hasPrefix("claude-2") ? true
                : s.hasPrefix("claude-") ? false : nil
        }
        let version = (Int(m.2) ?? 0, m.3.flatMap { Int($0) } ?? 0)
        switch m.1 {
        case "fable": return true
        case "opus": return version >= (4, 7)
        case "sonnet": return version >= (5, 0)
        default: return version >= (5, 5)
        }
    }
}
