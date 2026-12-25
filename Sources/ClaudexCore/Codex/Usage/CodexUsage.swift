import Darwin
import Foundation

// MARK: - Auth

public struct CodexAuth: Sendable, Equatable {
    public var mode: String?
    public var accessToken: SecretToken?
    public var accountID: String?
    public var expiresAt: Date?

    /// Reads `~/.codex/auth.json` (read-only; never refreshed or written).
    public static func load(path: String, fs: FileSystemReading) -> CodexAuth? {
        guard let data = fs.readAll(path, maxBytes: 64 * 1024),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        let token = root["tokens"]?["access_token"]?.string
        return CodexAuth(
            mode: root["auth_mode"]?.string,
            accessToken: token.map(SecretToken.init),
            accountID: root["tokens"]?["account_id"]?.string,
            expiresAt: token.flatMap(jwtExpiry)
        )
    }

    /// `exp` of a JWT, decoded without verification.
    public static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let payload = try? JSONDecoder().decode(JSONValue.self, from: data),
              let exp = payload["exp"]?.double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    public var usesChatGPT: Bool { (mode ?? "chatgpt").lowercased() == "chatgpt" }
}

// MARK: - Parsing

public enum CodexUsageParser {
    /// Row id of the monthly spend limit.
    public static let spendID = "codex.spend"

    /// `GET /backend-api/wham/usage`. A null `rate_limit` is a valid answer: the account has
    /// no such limit.
    public static func parseWham(_ data: Data, observedAt: Date) -> CodexRateLimitObservation? {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data), let obj = root.object,
              obj["rate_limit"] != nil || obj["plan_type"] != nil else { return nil }
        func window(_ w: JSONValue?) -> RateWindowObservation? {
            guard let w, w.object != nil else { return nil }
            let seconds = w["limit_window_seconds"]?.double
            let resets = TimeParsing.flexible(w["reset_at"])
                ?? w["reset_after_seconds"]?.double.map { observedAt.addingTimeInterval($0) }
            return RateWindowObservation(minutes: seconds.map { $0 / 60 }, usedPercent: w["used_percent"]?.double, resetsAt: resets)
        }
        func windows(_ rl: JSONValue?) -> [RateWindowObservation] {
            [window(rl?["primary_window"]), window(rl?["secondary_window"])].compactMap { $0 }
        }
        let rl = root["rate_limit"]
        var reached = root["rate_limit_reached_type"]?.string ?? root["rate_limit_reached_type"]?["type"]?.string
        if reached == nil, rl?["limit_reached"]?.bool == true { reached = "limit_reached" }
        let spend = root["spend_control"]
        let limits = CodexRateLimits(
            limitID: "codex", planType: root["plan_type"]?.string, windows: windows(rl), reachedType: reached,
            credits: CodexRecordDecoder.credits(root["credits"]),
            spend: CodexRecordDecoder.spend(spend?["individual_limit"], reached: spend?["reached"]?.bool))
        let additional = (root["additional_rate_limits"]?.array ?? []).compactMap { row -> CodexRateLimits? in
            guard let id = row["metered_feature"]?.string ?? row["limit_name"]?.string else { return nil }
            let extra = CodexRateLimits(limitID: id, windows: windows(row["rate_limit"]), limitName: row["limit_name"]?.string)
            return extra.hasValues ? extra : nil
        }
        return CodexRateLimitObservation(limits: limits, observedAt: observedAt, source: .codexWham, additional: additional)
    }

    /// `account/rateLimits/read` result: prefers `rateLimitsByLimitId.codex`.
    public static func parseAppServer(result: JSONValue, observedAt: Date) -> CodexRateLimitObservation? {
        let byID = result["rateLimitsByLimitId"]?.object ?? [:]
        let snapshot: JSONValue?
        if let main = byID["codex"], main.object != nil {
            snapshot = main
        } else if let single = result["rateLimits"], single.object != nil {
            let id = single["limitId"]?.string
            snapshot = (id == nil || id == "codex") ? single : nil
        } else {
            snapshot = nil
        }
        guard let snapshot, let limits = CodexRecordDecoder.rateLimits(snapshot) else { return nil }
        let additional = byID.filter { $0.key != "codex" }.sorted { $0.key < $1.key }.compactMap { id, value -> CodexRateLimits? in
            guard var extra = CodexRecordDecoder.rateLimits(value), extra.hasValues else { return nil }
            extra.limitID = id
            return extra
        }
        return CodexRateLimitObservation(limits: limits, observedAt: observedAt, source: .codexAppServer, additional: additional)
    }

    /// Plan names as Codex's own status screen writes them.
    public static func planLabel(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "free": return "Free"
        case "go": return "Go"
        case "plus": return "Plus"
        case "pro": return "Pro 200"
        case "prolite", "pro_lite": return "Pro 100"
        case "promax", "pro_max": return "Pro 500"
        case "team", "self_serve_business_usage_based": return "Business"
        case "self_serve_business_prolite": return "Business Premium"
        case "business", "enterprise", "ent26", "enterprise_cbp_usage_based": return "Enterprise"
        case "enterprise_cbp_automation": return "Enterprise (Automation)"
        case "edu", "education": return "Edu"
        case "edu_plus": return "Edu Plus"
        case "edu_pro": return "Edu Pro"
        case "unknown": return nil
        default: return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    public struct Merged: Sendable, Equatable {
        public var windows: [UsageWindow] = []
        public var notes: [UsageNote] = []
        public var plan: String?
        public var limitReached = false
        /// Time of the newest reading that carried usage values.
        public var newest: Date?
    }

    /// Merges observations by window length. A fresh authoritative reading (API or
    /// app-server) decides which windows exist, and newer log readings update their values.
    /// Without one the newest value per length wins, and lengths not seen for 8 days are
    /// dropped (the plan changed).
    public static func merge(_ observations: [CodexRateLimitObservation], now: Date) -> Merged {
        let codex = observations.filter(\.limits.isMain).sorted { $0.observedAt > $1.observedAt }
        var out = Merged()
        out.plan = planLabel(codex.lazy.compactMap(\.limits.planType).first)

        let authoritative = codex.first { $0.source != .codexRollout && now.timeIntervalSince($0.observedAt) < 3600 }
        let valued = codex.filter { $0.limits.hasValues || !$0.additional.isEmpty }
        out.newest = valued.first?.observedAt

        // Newest first, so the first value seen for a length is the one to show.
        var byLength: [Int: (window: RateWindowObservation, from: CodexRateLimitObservation)] = [:]
        func key(_ w: RateWindowObservation) -> Int { w.minutes.map { Int(WindowLabeler.canonical(minutes: $0)) } ?? 0 }
        for o in valued {
            for w in o.limits.windows where w.usedPercent != nil && byLength[key(w)] == nil { byLength[key(w)] = (w, o) }
        }
        if let a = authoritative {
            var complete: [Int: (window: RateWindowObservation, from: CodexRateLimitObservation)] = [:]
            for w in a.limits.windows where w.usedPercent != nil && complete[key(w)] == nil {
                let newer = byLength[key(w)]
                // A log line can repeat numbers from a window that has since ended.
                let outdated = newer?.window.resetsAt.flatMap { n in w.resetsAt.map { n < $0.addingTimeInterval(-120) } } ?? false
                complete[key(w)] = outdated ? (w, a) : (newer ?? (w, a))
            }
            byLength = complete
        }
        for (minutes, entry) in byLength.sorted(by: { $0.key < $1.key })
        where now.timeIntervalSince(entry.from.observedAt) <= 8 * 86_400 {
            out.windows.append(usageWindow(entry.window, minutes: minutes, from: entry.from).resolved(now: now))
        }

        let account = authoritative.map { a in codex.filter { $0.observedAt >= a.observedAt } } ?? codex
        if let credits = account.lazy.compactMap(\.limits.credits).first, let text = creditText(credits) {
            out.notes.append(UsageNote(id: "codex.credits", label: "Credits", value: text))
        }
        var spendReached = false
        if let o = account.first(where: { $0.limits.spend != nil }), let spend = o.limits.spend {
            let (window, note) = spendRow(spend, from: o)
            if let window = window?.resolved(now: now) {
                out.windows.append(window)
                spendReached = spend.reached == true && !window.isReset
            }
            if let note { out.notes.append(note) }
        }
        if let a = authoritative {
            for extra in a.additional {
                let name = extra.limitName ?? extra.limitID ?? "Other"
                for w in extra.windows where w.usedPercent != nil {
                    var row = usageWindow(w, minutes: key(w), from: a)
                    row.id = "codex.\(extra.limitID ?? name).\(key(w))"
                    row.kind = .other(name)
                    row.label = "\(name) \(row.label)"
                    row.isExtra = true
                    out.windows.append(row.resolved(now: now))
                }
            }
        }

        out.limitReached = spendReached || isReached(codex.first, now: now)
            || out.windows.contains { !$0.isExtra && ($0.usedPercent ?? 0) >= 100 }
        return out
    }

    /// Codex's own "limit reached" flag, until the window that ran out resets.
    private static func isReached(_ o: CodexRateLimitObservation?, now: Date) -> Bool {
        guard let o, o.limits.reachedType != nil, now.timeIntervalSince(o.observedAt) < 3600 else { return false }
        let full = o.limits.windows.filter { ($0.usedPercent ?? 0) >= 99.5 }
        return full.isEmpty || full.contains { ($0.resetsAt ?? .distantFuture) > now }
    }

    private static func usageWindow(_ w: RateWindowObservation, minutes: Int, from o: CodexRateLimitObservation) -> UsageWindow {
        let m = Double(minutes)
        return UsageWindow(id: minutes == 0 ? "codex.usage" : "codex.\(minutes)",
                           kind: minutes == 0 ? .other("Usage") : WindowLabeler.kind(minutes: m),
                           label: minutes == 0 ? "Usage" : WindowLabeler.label(minutes: m),
                           usedPercent: w.usedPercent, resetsAt: w.resetsAt, windowDuration: minutes == 0 ? nil : m * 60,
                           source: o.source, fetchedAt: o.observedAt)
    }

    static func creditText(_ c: CodexCredits) -> String? {
        if c.unlimited { return "Unlimited" }
        guard c.hasCredits else { return nil }
        guard let balance = c.balance.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
              balance.isFinite, balance > 0, balance < 1e15 else { return "Available" }
        return "\(Int64(balance.rounded())) credits"
    }

    private static func spendRow(_ s: CodexSpendLimit, from o: CodexRateLimitObservation) -> (UsageWindow?, UsageNote?) {
        let label = s.unit == .usd ? "Monthly spend" : "Monthly credit limit"
        let suffix = s.unit == .usd ? "" : " credits"
        guard let used = amount(s.used, s.unit) else { return (nil, nil) }
        if s.limit == "unlimited" {
            return (nil, UsageNote(id: spendID, label: label, value: "\(used)\(suffix) used · No limit"))
        }
        guard let limit = amount(s.limit, s.unit) else { return (nil, nil) }
        // Codex rounds down: "0 % left" while the limit isn't reached means a little is left.
        let hasSliverLeft = s.remainingPercent <= 0 && s.reached == false
        var row = UsageWindow(id: spendID, kind: .other(label), label: label,
                              usedPercent: hasSliverLeft ? 99.5 : min(max(100 - s.remainingPercent, 0), 100), resetsAt: s.resetsAt,
                              windowDuration: nil, source: o.source, fetchedAt: o.observedAt)
        row.detail = "\(used) of \(limit)\(suffix) used"
        row.hasSliverLeft = hasSliverLeft
        return (row, nil)
    }

    static func amount(_ raw: String, _ unit: CodexSpendLimit.Unit) -> String? {
        guard let v = Decimal(string: raw.trimmingCharacters(in: .whitespaces), locale: Locale(identifier: "en_US_POSIX")),
              v.isFinite, v >= 0 else { return nil }
        switch unit {
        case .usd:
            if v > 0, v < Decimal(string: "0.01")! { return "<$0.01" }
            return "$" + v.formatted(.number.precision(.fractionLength(2)).grouping(.never)
                .rounded(rule: .toNearestOrAwayFromZero).locale(Locale(identifier: "en_US")))
        case .credits:
            return v.formatted(.number.precision(.fractionLength(0)).rounded(rule: .toNearestOrAwayFromZero)
                .locale(Locale(identifier: "en_US")))
        }
    }
}

// MARK: - App-server fallback

/// Spawns `codex -s read-only -a never app-server` and asks it for the account's rate
/// limits over stdio JSON-RPC. Codex refreshes its own login here, which is why this runs
/// only when no other codex process is alive (avoids refresh-token races).
public enum CodexAppServerClient {
    public enum Failure: Error, Sendable, Equatable {
        case spawn(String), timeout, protocolError(String), exited
    }

    public static func readRateLimits(binary: String, codexHome: String?, timeout: TimeInterval = 25)
        async -> Result<CodexRateLimitObservation, Failure> {
        await withCheckedContinuation { (cont: CheckedContinuation<Result<CodexRateLimitObservation, Failure>, Never>) in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: run(binary: binary, codexHome: codexHome, timeout: timeout))
            }
        }
    }

    static func run(binary: String, codexHome: String?, timeout: TimeInterval) -> Result<CodexRateLimitObservation, Failure> {
        let tmp = NSTemporaryDirectory() + "claudexbar-codex-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmp) }

        var toChild: [Int32] = [0, 0]
        var fromChild: [Int32] = [0, 0]
        guard pipe(&toChild) == 0 else { return .failure(.spawn("pipe")) }
        guard pipe(&fromChild) == 0 else {
            toChild.forEach { close($0) }
            return .failure(.spawn("pipe"))
        }
        // Writing to a child that already quit must fail with EPIPE, not kill us with SIGPIPE.
        _ = fcntl(toChild[1], F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir_np(&actions, tmp)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let env = ProcessInfo.processInfo.environment
        var environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", "RUST_LOG=error"]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR"] { if let v = env[key] { environment.append("\(key)=\(v)") } }
        if let codexHome { environment.append("CODEX_HOME=\(codexHome)") }
        let args = [binary, "-s", "read-only", "-a", "never", "app-server"]

        var pid: pid_t = 0
        let argv = args.map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        let rc = posix_spawn(&pid, binary, &actions, &attr, argv, envp)
        argv.forEach { free($0) }
        envp.forEach { free($0) }
        close(toChild[0])
        close(fromChild[1])
        guard rc == 0 else {
            close(toChild[1])
            close(fromChild[0])
            return .failure(.spawn(String(cString: strerror(rc))))
        }
        defer {
            close(toChild[1])
            close(fromChild[0])
            terminate(group: pid)
        }

        let deadline = Date().addingTimeInterval(timeout)
        var framer = LineFramer(maxLineBytes: 4 << 20)
        func send(_ object: [String: Any]) -> Bool {
            guard var data = try? JSONSerialization.data(withJSONObject: object) else { return false }
            data.append(0x0A)
            return data.withUnsafeBytes { raw in write(toChild[1], raw.baseAddress, raw.count) == raw.count }
        }
        func awaitResponse(id: Int) -> Result<JSONValue, Failure> {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return .failure(.timeout) }
                var pfd = pollfd(fd: fromChild[0], events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, Int32(min(remaining, 5) * 1000))
                if ready < 0 { if errno == EINTR { continue }; return .failure(.protocolError("poll")) }
                if ready == 0 { continue }
                let n = read(fromChild[0], &buffer, buffer.count)
                if n <= 0 { return .failure(.exited) }
                for line in framer.push(Data(buffer[0..<n])) {
                    guard case let .complete(bytes) = line,
                          let message = try? JSONDecoder().decode(JSONValue.self, from: bytes) else { continue }
                    let messageID = message["id"]?.int
                    if message["method"] != nil {
                        // Server → client request: decline so the server never waits on us.
                        if let rid = message["id"] {
                            var reply: [String: Any] = ["error": ["code": -32601, "message": "unsupported"]]
                            reply["id"] = rid.int.map { $0 as Any } ?? (rid.string as Any)
                            _ = send(reply)
                        }
                        continue
                    }
                    guard messageID == id else { continue }
                    if let error = message["error"] {
                        return .failure(.protocolError(error["message"]?.string ?? "error"))
                    }
                    return .success(message["result"] ?? .null)
                }
            }
        }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let initParams: [String: Any] = [
            "clientInfo": ["name": "claudexbar", "title": "ClaudexBar", "version": version],
            "capabilities": NSNull(),
        ]
        guard send(["id": 1, "method": "initialize", "params": initParams]) else { return .failure(.exited) }
        if case let .failure(f) = awaitResponse(id: 1) { return .failure(f) }
        guard send(["method": "initialized"]),
              send(["id": 2, "method": "account/rateLimits/read", "params": ["excludeResetCreditDetails": true]])
        else { return .failure(.exited) }
        switch awaitResponse(id: 2) {
        case let .success(result):
            guard let obs = CodexUsageParser.parseAppServer(result: result, observedAt: Date()) else {
                return .failure(.protocolError("no codex limits"))
            }
            return .success(obs)
        case let .failure(f):
            return .failure(f)
        }
    }

    /// SIGTERM the whole process group, then SIGKILL, and always reap.
    static func terminate(group pid: pid_t) {
        guard pid > 0 else { return }
        kill(-pid, SIGTERM)
        var status: Int32 = 0
        for _ in 0..<20 {
            if waitpid(pid, &status, WNOHANG) == pid { kill(-pid, SIGKILL); return }
            usleep(100_000)
        }
        kill(-pid, SIGKILL)
        waitpid(pid, &status, 0)
    }
}

public enum CodexBinaryLocator {
    public static func find(fs: FileSystemReading = LiveFileSystem()) -> String? {
        let home = NSHomeDirectory()
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            Paths.join(home, ".local/bin/codex"),
        ]
        return candidates.lazy.compactMap { ToolProcess.program($0, fs: fs) }.first
    }
}

// MARK: - Provider

public actor CodexUsageProvider {
    public nonisolated let updates: AsyncStream<ProviderUsage>
    private nonisolated let continuation: AsyncStream<ProviderUsage>.Continuation

    public struct Options: Sendable {
        public var useAPI = true
        public var useAppServerFallback = true
        public var activeInterval: TimeInterval = 300
        public var idleInterval: TimeInterval = 600
        public var minimumInterval: TimeInterval = 60
        public var userAgent = "ClaudexBar/0.1"
        public init() {}
    }

    private let paths: CodexPaths
    private let fs: FileSystemReading
    private let http: HTTPClient
    private let inspector: ProcessInspector
    private let clock: @Sendable () -> Date
    private var options: Options

    private var observations: [UsageSource: CodexRateLimitObservation] = [:]
    private var backoff = BackoffPolicy()
    private var nextAttempt: Date = .distantPast
    private var lastAttempt: Date = .distantPast
    private var rejectedAuthStamp: Date?
    private var appServerLastAttempt: Date = .distantPast
    private var appServerFailures = 0
    private var appServerDisabledUntil: Date = .distantPast
    private var problem: String?
    private var login = LoginState.unknown
    private var accountID: String?
    private var active = true
    private var loop: Task<Void, Never>?
    private var lastEmitted: ProviderUsage?

    public init(paths: CodexPaths = .standard(), fs: FileSystemReading = LiveFileSystem(),
                http: HTTPClient = URLSessionHTTPClient(), inspector: ProcessInspector = LibprocInspector(),
                options: Options = Options(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.paths = paths
        self.fs = fs
        self.http = http
        self.inspector = inspector
        self.options = options
        self.clock = clock
        (updates, continuation) = AsyncStream.makeStream(of: ProviderUsage.self, bufferingPolicy: .bufferingNewest(1))
    }

    public func start() {
        guard loop == nil else { return }
        if let rollout = CodexRolloutScanner.latestRateLimits(paths: paths, fs: fs) { observations[.codexRollout] = rollout }
        // The first emit happens after the first API attempt, so a stale log value never flashes.
        loop = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            while !Task.isCancelled {
                await self?.tick(force: false)
                try? await Task.sleep(for: .seconds(60), tolerance: .seconds(5))
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
        continuation.finish()
    }

    public func setActive(_ value: Bool) { active = value }

    /// Takes effect at once: the numbers from the API disappear, or are fetched.
    public func setUseAPI(_ value: Bool) async {
        guard value != options.useAPI else { return }
        options.useAPI = value
        if value {
            lastAttempt = .distantPast
            await tick(force: true)
        } else {
            observations[.codexWham] = nil
            observations[.codexAppServer] = nil
            problem = nil
            emit()
        }
    }

    /// Rate limits Codex logged in a rollout (arrives instantly while a turn runs).
    public func ingest(_ observation: CodexRateLimitObservation) {
        let current = observations[observation.source]
        guard observation.limits.replaces(current?.limits) else { return }
        if current == nil || observation.observedAt > current!.observedAt {
            observations[observation.source] = observation
            emit()
        }
    }

    public func refresh(force: Bool) async { await tick(force: force) }

    /// The user signed in: ask again at once, whatever went wrong before.
    public func didSignIn() async {
        rejectedAuthStamp = nil
        nextAttempt = .distantPast
        lastAttempt = .distantPast
        appServerLastAttempt = .distantPast
        appServerDisabledUntil = .distantPast
        backoff.succeeded()
        login = .unknown
        await tick(force: true)
    }

    private func tick(force: Bool) async {
        let now = clock()
        let interval = active ? options.activeInterval : options.idleInterval
        let due = now >= nextAttempt && now.timeIntervalSince(lastAttempt) >= (force ? options.minimumInterval : interval)
        if options.useAPI, due { await fetch(now: now) }
        emit()
    }

    private func fetch(now: Date) async {
        lastAttempt = now
        let auth = CodexAuth.load(path: paths.authFile, fs: fs)
        let authStamp = fs.stat(paths.authFile)?.modified
        var whamUsable = false
        if auth == nil {
            login = .signInNeeded
            problem = "Codex login not found"
        }
        if let auth, auth.usesChatGPT, let token = auth.accessToken, !token.isEmpty,
           (auth.expiresAt.map { $0 > now.addingTimeInterval(60) } ?? true),
           rejectedAuthStamp == nil || rejectedAuthStamp != authStamp {
            whamUsable = true
            var headers = token.withValue { ["Authorization": "Bearer \($0)"] }
            headers["Accept"] = "application/json"
            headers["User-Agent"] = options.userAgent
            if let id = auth.accountID { headers["ChatGPT-Account-Id"] = id }
            let url = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
            let result = await http.get(url, headers: headers, timeout: 15)
            guard options.useAPI else { return }   // switched off while the request was running
            let jitter = Double.random(in: 0...1)
            switch result {
            case let .success(r) where r.status == 200:
                if let obs = CodexUsageParser.parseWham(r.body, observedAt: clock()) {
                    observations[.codexWham] = obs
                    accountID = auth.accountID
                    login = .signedIn
                    backoff.succeeded()
                    problem = nil
                    return
                }
                problem = "Unexpected usage response"
                nextAttempt = now.addingTimeInterval(1800)
            case let .success(r) where r.status == 401 || r.status == 403:
                rejectedAuthStamp = authStamp
                whamUsable = false
                login = .signInNeeded
                problem = "Codex login rejected"
            case let .success(r) where r.status == 429:
                nextAttempt = now.addingTimeInterval(backoff.rateLimited(
                    retryAfter: RetryAfter.parse(r.headers["retry-after"], now: now), jitter: jitter))
                problem = "Rate limited"
                return
            case .success:
                nextAttempt = now.addingTimeInterval(backoff.failed(jitter: jitter))
                problem = "Usage service error"
                return
            case .failure:
                nextAttempt = now.addingTimeInterval(backoff.failed(jitter: jitter))
                problem = "Offline"
                return
            }
        }
        if !whamUsable { await appServerFallback(now: now) }
    }

    /// Guarded: only when no other codex process is alive, at most every 30 min,
    /// disabled for 24 h after 3 consecutive failures.
    private func appServerFallback(now: Date) async {
        guard options.useAppServerFallback, now >= appServerDisabledUntil,
              now.timeIntervalSince(appServerLastAttempt) >= 1800 else { return }
        let codexRunning = inspector.allPIDs().contains { pid in
            inspector.executablePath(pid).map(LoadedThreadDetector.isCodexExecutable) ?? false
        }
        guard !codexRunning, let binary = CodexBinaryLocator.find(fs: fs) else { return }
        appServerLastAttempt = now
        let result = await CodexAppServerClient.readRateLimits(binary: binary, codexHome: paths.home)
        guard options.useAPI else { return }
        switch result {
        case let .success(obs):
            observations[.codexAppServer] = obs
            appServerFailures = 0
            login = .signedIn
            problem = nil
        case let .failure(failure):
            // Codex answered, but without limits: its login can't be used or renewed.
            if case .protocolError = failure { login = .signInNeeded }
            appServerFailures += 1
            if appServerFailures >= 3 {
                appServerDisabledUntil = now.addingTimeInterval(86_400)
                appServerFailures = 0
            }
        }
    }

    private func emit() {
        let now = clock()
        let merged = CodexUsageParser.merge(Array(observations.values), now: now)
        let status: UsageStatus
        if merged.windows.isEmpty, merged.notes.isEmpty {
            let answered = observations[.codexWham] != nil || observations[.codexAppServer] != nil
            status = .unavailable(problem ?? (answered ? "No limits for this account" : "No usage data yet"))
        } else if let newest = merged.newest {
            let freshSource = observations.values.contains { $0.source != .codexRollout && $0.observedAt == newest }
            status = now.timeIntervalSince(newest) > (freshSource ? 15 * 60 : 30 * 60) ? .stale(since: newest) : .ok
        } else {
            status = .ok
        }
        var usage = ProviderUsage(provider: .codex, plan: merged.plan, windows: merged.windows,
                                  limitReached: merged.limitReached, status: status, lastSuccessAt: merged.newest)
        usage.notes = merged.notes
        usage.accountTag = UsageHistory.accountTag(accountID)
        usage.login = login
        if status != .ok, options.useAPI, login == .signInNeeded, CodexBinaryLocator.find(fs: fs) != nil {
            usage.hint = .signIn(.codex)
        }
        if usage != lastEmitted {
            lastEmitted = usage
            continuation.yield(usage)
        }
    }
}
