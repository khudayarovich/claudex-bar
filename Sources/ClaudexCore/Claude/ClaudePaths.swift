import CryptoKit
import Foundation

public struct ClaudePaths: Sendable, Equatable {
    /// `~/.claude` (or `CLAUDE_CONFIG_DIR`).
    public var home: String
    /// `~/Library/Application Support/Claude` (desktop app).
    public var desktopSupport: String
    /// `~/.claude.json` (account metadata; used to pick the org's usage samples).
    public var accountFile: String
    /// Keychain item holding Claude Code's login.
    public var keychainService = "Claude Code-credentials"

    public init(home: String, desktopSupport: String, accountFile: String) {
        self.home = home
        self.desktopSupport = desktopSupport
        self.accountFile = accountFile
    }

    public static func standard(homeDirectory: String = NSHomeDirectory(),
                                environment: [String: String] = ProcessInfo.processInfo.environment) -> ClaudePaths {
        let custom = Paths.folder(environment["CLAUDE_CONFIG_DIR"], home: homeDirectory)
        var paths = ClaudePaths(
            home: custom ?? Paths.join(homeDirectory, ".claude"),
            desktopSupport: Paths.join(homeDirectory, "Library/Application Support/Claude"),
            accountFile: Paths.join(custom ?? homeDirectory, ".claude.json")
        )
        if let custom {
            // Claude Code keeps a separate login per custom folder, named after the folder's hash.
            let digest = SHA256.hash(data: Data(custom.precomposedStringWithCanonicalMapping.utf8))
            paths.keychainService += "-" + digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        }
        return paths
    }

    public var sessionsDir: String { Paths.join(home, "sessions") }
    /// Claude Code's settings, highest precedence first. Project settings are left out: reading
    /// them could make macOS ask for access to the folder the project is in.
    public var settingsFiles: [String] {
        ["/Library/Application Support/ClaudeCode/managed-settings.json", Paths.join(home, "settings.json")]
    }
    public var projectsDir: String { Paths.join(home, "projects") }
    public var planUsageHistory: String { Paths.join(desktopSupport, "plan-usage-history.json") }
}
