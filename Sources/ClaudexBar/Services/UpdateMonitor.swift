import AppKit
import ClaudexCore
import Observation

/// Looks for a newer release about once a day and remembers the answer between launches.
@Observable
final class UpdateMonitor {
    /// A release newer than the running app.
    private(set) var available: AppVersion?
    @ObservationIgnored var onChange: (AppVersion?) -> Void = { _ in }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let http: HTTPClient
    @ObservationIgnored private let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    @ObservationIgnored private var enabled = false
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, http: HTTPClient = URLSessionHTTPClient()) {
        self.defaults = defaults
        self.http = http
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled, AppVersion(current) != nil else { return }
        enabled = on
        loop?.cancel()
        loop = nil
        guard on else {
            offer(nil)
            return
        }
        offer(defaults.string(forKey: "latestVersion").flatMap(AppVersion.init))
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                await self?.checkIfDue()
                try? await Task.sleep(for: .seconds(1800), tolerance: .seconds(120))
            }
        }
    }

    func stop() { loop?.cancel() }

    func openPage() {
        if let available { NSWorkspace.shared.open(UpdateCheck.page(available)) }
    }

    private func checkIfDue() async {
        let now = Date()
        guard UpdateCheck.isDue(lastCheck: defaults.object(forKey: "lastUpdateCheck") as? Date, lastAttempt: lastAttempt, now: now)
        else { return }
        lastAttempt = now
        guard let latest = await UpdateCheck.latest(http: http, current: current), enabled else { return }
        defaults.set(now, forKey: "lastUpdateCheck")
        defaults.set(latest.description, forKey: "latestVersion")
        offer(latest)
    }

    private func offer(_ latest: AppVersion?) {
        let newer = latest.flatMap { l in AppVersion(current).flatMap { l > $0 ? l : nil } }
        guard available != newer else { return }
        available = newer
        onChange(newer)
    }
}
