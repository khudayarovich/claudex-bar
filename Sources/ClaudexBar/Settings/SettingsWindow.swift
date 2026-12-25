import AppKit
import ClaudexCore
import ServiceManagement
import SwiftUI

enum LaunchAtLogin {
    static var isInstalledLocation: Bool {
        let path = Bundle.main.bundlePath
        return path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/")
    }

    static var status: SMAppService.Status { SMAppService.mainApp.status }

    static func set(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("ClaudexBar: launch at login change failed: \(error.localizedDescription)")
        }
    }
}

final class SettingsWindowController {
    private var window: NSWindow?
    private let prefs: Preferences
    private let updates: UpdateMonitor
    private let vm: IslandViewModel
    private let signIns: SignInMonitor

    init(prefs: Preferences, updates: UpdateMonitor, vm: IslandViewModel, signIns: SignInMonitor) {
        self.prefs = prefs
        self.updates = updates
        self.vm = vm
        self.signIns = signIns
    }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(prefs: prefs, updates: updates, vm: vm, signIns: signIns))
            host.sizingOptions = [.preferredContentSize]
            let w = NSWindow(contentViewController: host)
            w.title = "ClaudexBar Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.tabbingMode = .disallowed
            w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

/// One tool's login: how it stands, and the button for the tool's own sign-in.
struct AccountRow: View {
    let provider: Provider
    let summary: IslandViewModel.ProviderSummary
    let signIns: SignInMonitor
    var isInstalled = true

    private var status: String {
        switch signIns.state(provider) {
        case .waiting: return "Finish signing in in your browser"
        case let .failed(message): return message
        case .idle: break
        }
        guard isInstalled else { return "\(provider.toolName) isn't installed on this Mac" }
        switch summary.login {
        case .signedIn: return ["Signed in", summary.plan].compactMap { $0 }.joined(separator: " · ")
        case .signInNeeded: return "Not signed in, or the login has ended"
        case .unknown: return "Not checked yet"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ProviderGlyph(provider: provider, size: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.toolName)
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if signIns.state(provider) == .waiting {
                ProgressView().controlSize(.small)
                Button("Cancel") { signIns.cancel(provider) }
            } else {
                Button(summary.login == .signedIn ? "Sign In Again…" : "Sign In…") { signIns.signIn(provider) }
                    .disabled(!isInstalled)
            }
        }
        .padding(.vertical, 2)
    }
}

struct SettingsView: View {
    @Bindable var prefs: Preferences
    let updates: UpdateMonitor
    let vm: IslandViewModel
    let signIns: SignInMonitor
    @State private var installed = Set(Provider.allCases.filter { SignIn.program($0) != nil })
    @State private var loginStatus = LaunchAtLogin.status

    /// Registered but not yet approved still counts as on.
    private var launchAtLogin: Binding<Bool> {
        Binding(get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                set: { LaunchAtLogin.set($0); loginStatus = LaunchAtLogin.status })
    }

    private var updateButton: some View {
        Button("Get version \(updates.available?.description ?? "")…") { updates.openPage() }
    }

    var body: some View {
        TabView {
            Form {
                Section("Startup") {
                    Toggle("Launch at login", isOn: launchAtLogin)
                        .disabled(!LaunchAtLogin.isInstalledLocation)
                    if !LaunchAtLogin.isInstalledLocation {
                        Text("Install ClaudexBar in Applications (make install) to enable this.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if loginStatus == .requiresApproval {
                        Button("Approve in System Settings…") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
                Section("Updates") {
                    Toggle("Check for a new version once a day", isOn: $prefs.checkForUpdates)
                    Text("Asks GitHub for the latest release number. Nothing is downloaded or installed.")
                        .font(.caption).foregroundStyle(.secondary)
                    if updates.available != nil { updateButton }
                }
                Section("Traffic lights") {
                    Stepper("Finished turns stay bright for \(prefs.freshMinutes) min",
                            value: $prefs.freshMinutes, in: 5...240, step: 5)
                    Text("🟢 working · 🟡 finished, waiting for you · 🔴 needs approval or blocked")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }

            Form {
                Section("Where") {
                    Picker("Show the island on", selection: $prefs.displayChoice) {
                        ForEach(Preferences.DisplayChoice.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Hide over full-screen apps", isOn: $prefs.hideInFullScreen)
                }
                Section("Look") {
                    Picker("Ear width", selection: $prefs.earSize) {
                        Text("Regular").tag(Preferences.EarSize.regular)
                        Text("Compact").tag(Preferences.EarSize.compact)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Show usage ring around each logo", isOn: $prefs.showUsageRing)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Display", systemImage: "rectangle.topthird.inset.filled") }

            Form {
                Section("Pop out the island when") {
                    Toggle("A session needs approval or an answer", isOn: $prefs.peekAttention)
                    Toggle("A turn longer than 20 s finishes", isOn: $prefs.peekFinished)
                    Toggle("Usage crosses 80 % or 100 %", isOn: $prefs.peekUsage)
                    Toggle("A limit looks set to run out before it resets", isOn: $prefs.peekForecast)
                    Toggle("Play a sound when a session needs you", isOn: $prefs.sound)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Alerts", systemImage: "bell") }

            Form {
                Section("Accounts") {
                    AccountRow(provider: .claude, summary: vm.claude, signIns: signIns, isInstalled: installed.contains(.claude))
                    AccountRow(provider: .codex, summary: vm.codex, signIns: signIns, isInstalled: installed.contains(.codex))
                    Text("Opens Claude Code's or Codex's own sign-in page in your browser. The login is saved by that tool, for "
                        + "that tool, and replaces the one it had. ClaudexBar never sees your password.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Accounts", systemImage: "person.crop.circle") }

            Form {
                Section("Usage limits") {
                    Toggle("Claude: ask Anthropic's usage API with Claude Code's login", isOn: $prefs.claudeUsageAPI)
                    Text("When that login has expired, Claude Code itself is asked, which renews it. Otherwise uses the numbers the Claude app already saved.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Codex: ask ChatGPT's usage API with Codex's login", isOn: $prefs.codexUsageAPI)
                    Text("Otherwise uses the limits Codex writes to its session logs.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Sources (read-only)") {
                    LabeledContent("Claude sessions", value: "~/.claude/sessions, ~/.claude/projects")
                    LabeledContent("Codex sessions", value: "~/.codex/sessions, state_*.sqlite")
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Data", systemImage: "chart.bar") }

            VStack(spacing: 10) {
                HStack(spacing: 14) {
                    ProviderGlyph(provider: .claude, size: 28)
                    ProviderGlyph(provider: .codex, size: 28)
                }
                Text("ClaudexBar").font(.title2.weight(.semibold))
                Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
                    .foregroundStyle(.secondary)
                if updates.available != nil { updateButton }
                Text("by Farrukh Yuldashev")
                    .font(.body.weight(.medium))
                Text("Live status and usage limits for Claude Code and Codex, around your notch.")
                    .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Text("Not affiliated with Anthropic or OpenAI.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 500, height: 380)
        // It can be approved or removed in System Settings meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = LaunchAtLogin.status
            installed = Set(Provider.allCases.filter { SignIn.program($0) != nil })
        }
    }
}
