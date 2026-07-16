import Foundation

public protocol ProcessScanning: Sendable {
    func scan() -> [DetectedAgent]
}

public protocol SleepAsserting: AnyObject {
    var isHeld: Bool { get }
    func hold(reason: String)
    func release()
}

/// Glues scanning, policy, and the power assertion together on a fixed poll.
@MainActor
public final class Coordinator: ObservableObject {
    @Published public private(set) var decision: SleepDecision = .idle
    @Published public private(set) var agents: [DetectedAgent] = []
    @Published public var lidProtectionOn: Bool = false

    /// Wired up in phase 4, when SudoersInstaller lands.
    public var sudoersInstalled: Bool = false

    private let scanner: any ProcessScanning
    private let assertion: any SleepAsserting
    private var pollTask: Task<Void, Never>?

    public init(scanner: any ProcessScanning, assertion: any SleepAsserting) {
        self.scanner = scanner
        self.assertion = assertion
    }

    public func start(interval: Duration = .seconds(5)) {
        stop()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        assertion.release()
        decision = .idle
    }

    public func tick() async {
        // Scanning walks every pid and sysctls the candidates; keep it off the
        // main actor so the menu stays responsive.
        let scanner = self.scanner
        let found = await Task.detached(priority: .utility) { scanner.scan() }.value
        apply(found)
    }

    private func apply(_ found: [DetectedAgent]) {
        agents = found
        decision = SleepPolicy.decide(
            agentsRunning: !found.isEmpty,
            lidProtectionOn: lidProtectionOn,
            sudoersInstalled: sudoersInstalled)

        if decision.holdsAssertion {
            assertion.hold(reason: Self.assertionReason(for: found))
        } else {
            assertion.release()
        }
    }

    /// Shows up verbatim in `pmset -g assertions`, so it names both the app and
    /// what it is holding the machine awake for.
    private static func assertionReason(for agents: [DetectedAgent]) -> String {
        let names = Set(agents.map(\.name)).sorted()
        let detail = names.isEmpty ? "agent running" : names.joined(separator: ", ")
        return "MacAlive: \(detail)"
    }
}
