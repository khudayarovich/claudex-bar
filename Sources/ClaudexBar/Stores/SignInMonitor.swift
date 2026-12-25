import ClaudexCore
import Foundation
import Observation

/// Runs the tools' own sign-ins, one per tool at a time, and says how they went.
@Observable
final class SignInMonitor {
    enum State: Equatable {
        case idle, waiting
        case failed(String)
    }

    private(set) var claude = State.idle
    private(set) var codex = State.idle
    @ObservationIgnored private var tasks: [Provider: Task<Void, Never>] = [:]
    /// Called when a sign-in begins or ends.
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored var onSignedIn: (Provider) -> Void = { _ in }
    /// The tool's sign-in; replaced in demos.
    @ObservationIgnored var run: @Sendable (Provider) async -> SignIn.Outcome = { await SignIn.run($0) }

    func state(_ p: Provider) -> State { p == .claude ? claude : codex }

    var waiting: Set<Provider> { Set(Provider.allCases.filter { state($0) == .waiting }) }

    func signIn(_ p: Provider) {
        guard state(p) != .waiting else { return }
        set(p, .waiting)
        let run = run
        tasks[p] = Task { [weak self] in
            let outcome = await run(p)
            self?.finish(p, outcome)
        }
    }

    func cancel(_ p: Provider) { tasks[p]?.cancel() }
    func cancelAll() { Provider.allCases.forEach(cancel) }

    private func finish(_ p: Provider, _ outcome: SignIn.Outcome) {
        tasks[p] = nil
        switch outcome {
        case .signedIn: set(p, .idle); onSignedIn(p)
        case .cancelled: set(p, .idle)
        case .timedOut: set(p, .failed("The sign-in took too long. Try again."))
        case .notInstalled: set(p, .failed("\(p.toolName) isn't installed on this Mac."))
        case .failed: set(p, .failed("\(p.toolName) couldn't sign in. Try again."))
        }
    }

    private func set(_ p: Provider, _ state: State) {
        if p == .claude { claude = state } else { codex = state }
        onChange()
    }
}
