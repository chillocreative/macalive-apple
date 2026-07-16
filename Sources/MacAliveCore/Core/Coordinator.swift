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
    @Published public private(set) var powerSource: PowerSource
    @Published public private(set) var sessions: [ClaudeSession] = []
    @Published public var lidProtectionOn: Bool = false

    /// Wired up in phase 4, when SudoersInstaller lands.
    public var sudoersInstalled: Bool = false

    private let scanner: any ProcessScanning
    private let assertion: any SleepAsserting
    private let powerMonitor: any PowerSourceMonitoring
    private let sessionScanner: ClaudeSessionScanner
    private var pollTask: Task<Void, Never>?

    /// Sessions whose transcript hasn't been touched within this window are
    /// hidden from the menu. `~/.claude/projects` accumulates every session
    /// ever run, including ones from days ago, so publishing all of them
    /// unfiltered would be misleading. The poll runs every 5s and a session
    /// mid-turn writes to its transcript continuously, but a session sitting
    /// idle at a prompt — the user reading a long response, or stepping away
    /// for a few minutes — does not write at all, so too tight a window
    /// would make a genuinely live session flicker out of the menu. 30
    /// minutes comfortably outlasts ordinary think/read gaps while still
    /// excluding sessions from hours or days ago.
    static let sessionRecencyWindow: TimeInterval = 30 * 60

    public init(
        scanner: any ProcessScanning,
        assertion: any SleepAsserting,
        powerMonitor: any PowerSourceMonitoring = LivePowerSourceMonitor(),
        sessionScanner: ClaudeSessionScanner = ClaudeSessionScanner()
    ) {
        self.scanner = scanner
        self.assertion = assertion
        self.powerMonitor = powerMonitor
        self.sessionScanner = sessionScanner
        self.powerSource = powerMonitor.current

        // The OS (or the fake, in tests) pushes changes; this is not polled,
        // matching PowerSourceMonitoring's own doc comment on why it's
        // event-driven. `self` is fully initialized by this point, so the
        // weak capture below is safe.
        self.powerMonitor.onChange { [weak self] newSource in
            self?.powerSource = newSource
        }
    }

    public func start(interval: Duration = .seconds(5)) async {
        // Read-and-replace `pollTask` with no `await` in between, so the
        // whole read/cancel/assign sequence runs as one atomic chunk on the
        // MainActor: nothing else actor-isolated (including another
        // concurrent start()/stop() call) can observe `pollTask` mid-swap.
        // Whichever call's synchronous prefix runs last "wins" and its Task
        // becomes the one true `pollTask`; every call is individually
        // responsible for cancelling-and-awaiting the task it personally
        // displaced, so no task can ever be created and then silently
        // overwritten before it takes effect — which is what let a
        // concurrent start() orphan a poll loop forever.
        let previous = pollTask
        previous?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: interval)
            }
        }
        await previous?.value
    }

    public func stop() async {
        // Same read-and-clear-with-no-intervening-await pattern as start():
        // grab whatever `pollTask` currently is and clear it synchronously
        // before awaiting anything, so overlapping stop() (or stop()-vs-
        // start()) calls each own a distinct snapshot instead of racing on
        // the shared field.
        let task = pollTask
        pollTask = nil
        task?.cancel()
        // Await the loop's own exit rather than only cancelling: a scan
        // already in flight when this is called (the `Task.detached` work
        // inside `tick()` isn't itself cancelled just because the polling
        // loop is) still runs to completion and could otherwise race with
        // the release/reset below. Awaiting makes stop() genuinely
        // deterministic — once it returns, the loop has actually exited and
        // can never scan again, not merely "probably won't".
        //
        // Hazard for phase 4: this would deadlock if stop() were ever called
        // from within tick() (or anything tick() awaits) — a task cannot
        // await its own completion. Not reachable today; keep it that way.
        await task?.value
        assertion.release()
        decision = .idle
        // Otherwise the menu would keep listing agents/sessions from the
        // last poll even though nothing is being scanned anymore.
        agents = []
        sessions = []
    }

    public func tick() async {
        // Scanning walks every pid and sysctls the candidates; listing
        // sessions reads ~/.claude/projects. Both are filesystem/kernel I/O,
        // so both run off the main actor to keep the menu responsive.
        let scanner = self.scanner
        let sessionScanner = self.sessionScanner
        async let scannedAgents = Task.detached(priority: .utility) { scanner.scan() }.value
        async let scannedSessions = Task.detached(priority: .utility) { sessionScanner.scan() }
            .value
        apply(agents: await scannedAgents, sessions: await scannedSessions)
    }

    private func apply(agents: [DetectedAgent], sessions: [ClaudeSession]) {
        self.agents = agents
        self.sessions = Self.recentSessions(sessions)
        decision = SleepPolicy.decide(
            agentsRunning: !agents.isEmpty,
            lidProtectionOn: lidProtectionOn,
            sudoersInstalled: sudoersInstalled)

        if decision.holdsAssertion {
            assertion.hold(reason: Self.assertionReason(for: agents))
        } else {
            assertion.release()
        }
    }

    private static func recentSessions(_ sessions: [ClaudeSession]) -> [ClaudeSession] {
        let cutoff = Date().addingTimeInterval(-sessionRecencyWindow)
        return sessions.filter { $0.lastActive >= cutoff }
    }

    /// Shows up verbatim in `pmset -g assertions`, so it names both the app and
    /// what it is holding the machine awake for.
    private static func assertionReason(for agents: [DetectedAgent]) -> String {
        let names = Set(agents.map(\.name)).sorted()
        let detail = names.isEmpty ? "agent running" : names.joined(separator: ", ")
        return "MacAlive: \(detail)"
    }
}
