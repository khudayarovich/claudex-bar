import Foundation

/// How the official command-line tools are started: their own programs, unmodified, with a minimal
/// environment and in one folder of their own (Claude Code remembers every folder it was started in).
enum ToolProcess {
    static var folder: String {
        let path = Paths.join(NSTemporaryDirectory(), "claudexbar-tools")
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// The variables that point the tools at another settings folder.
    static func environment(_ all: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        all.filter { ["CLAUDE_CONFIG_DIR", "CODEX_HOME"].contains($0.key) && !$0.value.isEmpty }
    }

    /// The program itself, not a shell or JavaScript wrapper that needs more than the minimal environment.
    static func program(_ path: String, fs: FileSystemReading) -> String? {
        let real = fs.realpath(path)
        guard let st = fs.stat(real), st.isRegular, access(real, X_OK) == 0,
              let head = fs.read(real, offset: 0, length: 4), head.count == 4 else { return nil }
        let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return [0xFEEDFACF, 0xCFFAEDFE, 0xCAFEBABE, 0xBEBAFECA].contains(magic) ? real : nil
    }
}

public enum ClaudeBinaryLocator {
    /// The newest Claude Code: the Claude app brings its own, and there may be one for the terminal.
    public static func find(paths: ClaudePaths = .standard(), homeDirectory: String = NSHomeDirectory(),
                            fs: FileSystemReading = LiveFileSystem()) -> String? {
        var found: [(version: AppVersion, path: String)] = []
        func add(_ path: String, _ version: AppVersion?) {
            guard let program = ToolProcess.program(path, fs: fs) else { return }
            // Terminal installs link to ".../versions/2.1.300".
            found.append((version ?? AppVersion(Paths.basename(program)) ?? AppVersion([0]), program))
        }
        let bundled = Paths.join(paths.desktopSupport, "claude-code")
        for name in fs.contentsOfDirectory(bundled) ?? [] {
            guard let version = AppVersion(name) else { continue }
            let folder = Paths.join(bundled, name)
            // ".../2.1.300/claude.app", or one folder further down.
            for parent in [folder] + (fs.contentsOfDirectory(folder) ?? []).map({ Paths.join(folder, $0) }) {
                add(Paths.join(parent, "claude.app/Contents/MacOS/claude"), version)
            }
        }
        for path in [Paths.join(homeDirectory, ".local/bin/claude"), "/opt/homebrew/bin/claude", "/usr/local/bin/claude"] {
            add(path, nil)
        }
        return found.max { $0.version < $1.version }?.path
    }
}

/// Asks Claude Code for the plan's limits with its own `/usage` command. No model is called. Claude
/// Code uses its own login for this and renews it when it has expired.
public struct ClaudeCodeTool: Sendable {
    public enum Answer: Sendable, Equatable {
        case limits(ClaudeUsageReading)
        /// It ran, but has no limits to report: signed out, or the login can't be renewed.
        case none
        case failed
    }

    public var isInstalled: @Sendable () -> Bool
    public var readUsage: @Sendable () async -> Answer

    public init(isInstalled: @escaping @Sendable () -> Bool, readUsage: @escaping @Sendable () async -> Answer) {
        self.isInstalled = isInstalled
        self.readUsage = readUsage
    }

    public static let none = ClaudeCodeTool(isInstalled: { false }, readUsage: { .failed })

    /// Prints one report and quits: nothing is saved as a session, and no hooks, settings or MCP servers are loaded.
    static let arguments = ["-p", "/usage", "--output-format", "stream-json", "--verbose",
                            "--no-session-persistence", "--strict-mcp-config", "--setting-sources", ""]

    public static func live(paths: ClaudePaths, fs: FileSystemReading = LiveFileSystem()) -> ClaudeCodeTool {
        ClaudeCodeTool(isInstalled: { ClaudeBinaryLocator.find(paths: paths, fs: fs) != nil }, readUsage: {
            guard let binary = ClaudeBinaryLocator.find(paths: paths, fs: fs),
                  let output = await CommandRunner.run(binary, arguments, timeout: 40, maxOutput: 1 << 20,
                                                       environment: ToolProcess.environment(), directory: ToolProcess.folder),
                  !output.timedOut else { return .failed }
            return parse(output.stdout, observedAt: Date())
        })
    }

    /// One JSON message per line. The one that answers `/usage` carries a `usage_report`.
    static func parse(_ output: Data, observedAt: Date) -> Answer {
        var answered = false
        for line in output.split(separator: 0x0A) {
            guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line)) else { continue }
            if message["type"]?.string == "result" { answered = true }
            guard let limits = message["usage_report"]?["rate_limits"], limits.object != nil else { continue }
            let reading = ClaudeUsageParser.parse(limits, observedAt: observedAt, source: .claudeCode)
            if !reading.windows.isEmpty { return .limits(reading) }
        }
        return answered ? .none : .failed
    }
}

/// Signs in to Claude Code or Codex with that tool's own command, which opens its own page in the
/// browser and keeps the login itself. ClaudexBar sees neither the password nor the new login.
public enum SignIn {
    public enum Outcome: Sendable, Equatable { case signedIn, cancelled, timedOut, notInstalled, failed }

    public static func arguments(_ provider: Provider) -> [String] {
        switch provider {
        case .claude: return ["auth", "login"]
        case .codex: return ["login"]
        }
    }

    public static func program(_ provider: Provider) -> String? {
        switch provider {
        case .claude: return ClaudeBinaryLocator.find()
        case .codex: return CodexBinaryLocator.find()
        }
    }

    /// Waits until the user is done in the browser. Cancelling the task stops the tool.
    public static func run(_ provider: Provider, program: String? = nil, timeout: TimeInterval = 600) async -> Outcome {
        guard let program = program ?? Self.program(provider) else { return .notInstalled }
        let output = await CommandRunner.run(program, arguments(provider), timeout: timeout,
                                             environment: ToolProcess.environment(), directory: ToolProcess.folder)
        if Task.isCancelled { return .cancelled }
        guard let output else { return .failed }
        if output.timedOut { return .timedOut }
        return output.status == 0 ? .signedIn : .failed
    }
}
