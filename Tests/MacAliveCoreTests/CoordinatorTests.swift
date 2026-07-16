import Foundation
import Testing

@testable import MacAliveCore

private final class FakeScanner: ProcessScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var _agents: [DetectedAgent] = []
    private var _scanCount = 0
    private let continuation: AsyncStream<Int>.Continuation
    /// Yields the running scan count once per `scan()` call, so a test can
    /// await a specific number of real scans instead of guessing how long
    /// that takes on whatever machine happens to be running it.
    let scans: AsyncStream<Int>

    init() {
        var continuation: AsyncStream<Int>.Continuation!
        scans = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    var agents: [DetectedAgent] {
        get { lock.withLock { _agents } }
        set { lock.withLock { _agents = newValue } }
    }
    var scanCount: Int { lock.withLock { _scanCount } }

    func scan() -> [DetectedAgent] {
        lock.withLock {
            _scanCount += 1
            continuation.yield(_scanCount)
            return _agents
        }
    }
}

private final class FakeAssertion: SleepAsserting {
    private(set) var isHeld = false
    private(set) var holdCount = 0
    private(set) var releaseCount = 0
    private(set) var lastReason: String?

    func hold(reason: String) {
        lastReason = reason
        guard !isHeld else { return }
        isHeld = true
        holdCount += 1
    }

    func release() {
        guard isHeld else { return }
        isHeld = false
        releaseCount += 1
    }
}

private func agent(_ pid: pid_t, _ name: String = "Claude Code") -> DetectedAgent {
    // "claude-code" is a real built-in rule id (AgentRegistry.builtIn), unlike
    // the bare "claude" this used to use — keeps the fixture honest against
    // production data instead of a string that merely happens to satisfy
    // `hasPrefix("claude")`.
    DetectedAgent(pid: pid, ruleID: "claude-code", name: name, command: "claude")
}

/// Drives `PowerSourceMonitoring` without IOKit, mirroring the fake of the
/// same shape in PowerSourceTests.swift — duplicated rather than shared
/// because it's `private` there and this project's convention is a small
/// fake per test file (see `FakeScanner`/`FakeAssertion` above).
private final class FakePowerSourceMonitor: PowerSourceMonitoring {
    private(set) var current: PowerSource
    private var handler: ((PowerSource) -> Void)?

    init(current: PowerSource) { self.current = current }

    func onChange(_ handler: @escaping (PowerSource) -> Void) {
        self.handler = handler
    }

    func simulateChange(to newValue: PowerSource) {
        current = newValue
        handler?(newValue)
    }
}

/// Drives `ClaudeSessionScanner` through its real filesystem-source protocol,
/// mirroring `FakeClaudeSessionFileSource` in ClaudeSessionsTests.swift.
/// `ClaudeSessionScanner` is a concrete struct (not injected behind its own
/// protocol), so tests configure it by handing it this fake source directly.
/// `directoryExists` always answers false: paired with the single-token
/// mangled names `makeSessionScanner` below builds, that just makes
/// `ClaudeProjectPathResolver` take its no-disk-evidence fallback, which for
/// a single token is identical to the resolved case ("/<name>" either way) —
/// sidestepping the resolver's own dash-disambiguation behavior entirely
/// since these tests care about session recency, not path reconstruction.
private struct FakeSessionFileSource: ClaudeSessionFileSource {
    var subdirectoriesByPath: [String: [String]] = [:]
    var sessionFilesByPath: [String: [ClaudeSessionFile]] = [:]

    func directoryExists(atPath path: String) -> Bool { false }

    func subdirectories(ofPath path: String) -> [String] {
        subdirectoriesByPath[path] ?? []
    }

    func sessionFiles(inPath path: String) -> [ClaudeSessionFile] {
        sessionFilesByPath[path] ?? []
    }
}

private func makeSessionScanner(
    root: String = "/home/.claude/projects", mangled: String, files: [ClaudeSessionFile]
) -> ClaudeSessionScanner {
    let source = FakeSessionFileSource(
        subdirectoriesByPath: [root: [mangled]],
        sessionFilesByPath: ["\(root)/\(mangled)": files])
    return ClaudeSessionScanner(source: source, projectsRoot: root)
}

@MainActor
@Suite("Coordinator")
struct CoordinatorTests {
    @Test("takes an assertion once an agent appears")
    func holdsAssertionWhenAgentAppears() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]

        await coordinator.tick()

        #expect(assertion.isHeld)
        #expect(coordinator.decision == .assertionOnly)
        #expect(coordinator.agents.map(\.pid) == [101])
    }

    @Test("holds nothing while no agent is running")
    func staysIdleWithoutAgents() async {
        let coordinator = Coordinator(scanner: FakeScanner(), assertion: FakeAssertion())

        await coordinator.tick()

        #expect(coordinator.decision == .idle)
    }

    @Test("releases the assertion once the last agent exits")
    func releasesAssertionWhenAgentExits() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]
        await coordinator.tick()

        scanner.agents = []
        await coordinator.tick()

        #expect(!assertion.isHeld)
        #expect(coordinator.decision == .idle)
        #expect(assertion.releaseCount == 1)
    }

    @Test("does not re-take an assertion it already holds")
    func assertionIsNotRetakenOnEveryTick() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]

        await coordinator.tick()
        await coordinator.tick()
        await coordinator.tick()

        #expect(assertion.holdCount == 1)
    }

    @Test("turning on lid protection without sudoers reports needsSudoers but keeps asserting")
    func lidProtectionWithoutSudoersDegradesGracefully() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true

        await coordinator.tick()

        #expect(coordinator.decision == .needsSudoers)
        #expect(assertion.isHeld)
    }

    @Test("the assertion reason names MacAlive so it is identifiable in pmset")
    func assertionReasonMentionsMacAlive() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]

        await coordinator.tick()

        #expect(assertion.lastReason?.contains("MacAlive") == true)
    }

    @Test("the polling loop keeps scanning until it is stopped")
    func startPollsRepeatedly() async throws {
        let scanner = FakeScanner()
        let coordinator = Coordinator(scanner: scanner, assertion: FakeAssertion())
        var scans = scanner.scans.makeAsyncIterator()

        await coordinator.start(interval: .milliseconds(1))

        // Proves the loop scans repeatedly on its own, driven by the fake's
        // own event stream rather than a fixed sleep: this suspends only
        // until the real signal arrives, so it can neither flake on a slow
        // CI runner nor race ahead of a fast one.
        let firstThreeCounts = await [scans.next(), scans.next(), scans.next()]
        #expect(firstThreeCounts == [1, 2, 3])

        // `stop()` awaits the in-flight loop iteration until it genuinely
        // exits (see Coordinator.stop) before returning. That is what makes
        // the check below safe from the flake this test used to have: a
        // scan already in flight when stop() is called can legitimately
        // complete afterward (Task.detached inside tick() isn't cancelled
        // just because the polling loop is), but stop() doesn't return
        // until that has already happened — so there is nothing left to
        // race against once this line completes, and no further sleep is
        // needed to "wait and see".
        await coordinator.stop()
        let countAtStop = scanner.scanCount

        // Prove scanning has genuinely ceased rather than reading scanCount
        // twice in a row with no intervening suspension (which trivially
        // agrees with itself and can never fail). `stop()` only returns once
        // the loop's own Task has actually exited, so a regression back to
        // fire-and-forget cancellation would leave the loop polling at its
        // 1ms interval — this wait is bounded and generous (200x the poll
        // interval), so it can only false-negative on an implausibly starved
        // runner, never flake on a passing implementation.
        try await Task.sleep(for: .milliseconds(200))
        #expect(scanner.scanCount == countAtStop)
    }

    @Test("two concurrent start() calls leave exactly one live poll loop, and stop() then genuinely halts it")
    func concurrentStartsDoNotOrphanAPollLoop() async throws {
        let scanner = FakeScanner()
        let coordinator = Coordinator(scanner: scanner, assertion: FakeAssertion())
        var scans = scanner.scans.makeAsyncIterator()

        // Get a real loop running first, so the two concurrent start() calls
        // below race against an actual in-flight task inside start()'s
        // internal stop-the-previous-loop step — the precondition for the
        // orphaning bug this test guards against (a start() racing against
        // an already-nil pollTask has nothing real to suspend on).
        await coordinator.start(interval: .milliseconds(1))
        _ = await scans.next()

        async let first: Void = coordinator.start(interval: .milliseconds(1))
        async let second: Void = coordinator.start(interval: .milliseconds(1))
        _ = await (first, second)

        // Drain a few more scans so whichever loop survived is confirmed
        // running (and to give an orphaned second loop, if the bug is
        // present, a chance to be scanning independently too).
        _ = await [scans.next(), scans.next()]

        await coordinator.stop()
        let countAtStop = scanner.scanCount

        // stop() only ever cancels-and-awaits the single Task referenced by
        // `pollTask`. If start() orphaned a second loop, that loop is still
        // polling at its own 1ms interval regardless of this stop() call, so
        // scanCount would keep climbing during this bounded wait.
        try await Task.sleep(for: .milliseconds(200))
        #expect(scanner.scanCount == countAtStop)
    }

    @Test("stop() clears published agents and sessions so a stale menu doesn't linger")
    func stopClearsAgentsAndSessions() async {
        let scanner = FakeScanner()
        let sessionScanner = makeSessionScanner(
            mangled: "-project",
            files: [ClaudeSessionFile(id: "session-a", modified: Date())])
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(), sessionScanner: sessionScanner)
        scanner.agents = [agent(101)]
        await coordinator.tick()
        #expect(!coordinator.agents.isEmpty)
        #expect(!coordinator.sessions.isEmpty)

        await coordinator.stop()

        #expect(coordinator.agents.isEmpty)
        #expect(coordinator.sessions.isEmpty)
    }

    @Test("stopping releases any assertion still held")
    func stopReleasesAssertion() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]
        await coordinator.tick()

        await coordinator.stop()

        #expect(!assertion.isHeld)
    }

    @Test("publishes the power source from its injected monitor")
    func publishesPowerSourceFromMonitor() async {
        let monitor = FakePowerSourceMonitor(current: .battery)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(), powerMonitor: monitor)

        #expect(coordinator.powerSource == .battery)
    }

    @Test("updates the published power source when the monitor reports a change")
    func updatesPowerSourceOnMonitorChange() async {
        let monitor = FakePowerSourceMonitor(current: .ac)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(), powerMonitor: monitor)

        monitor.simulateChange(to: .battery)

        #expect(coordinator.powerSource == .battery)
    }

    @Test("publishes sessions from its injected scanner")
    func publishesSessionsFromScanner() async {
        let now = Date()
        let sessionScanner = makeSessionScanner(
            mangled: "-project",
            files: [ClaudeSessionFile(id: "session-a", modified: now)])
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(), sessionScanner: sessionScanner)

        await coordinator.tick()

        #expect(coordinator.sessions.map(\.id) == ["session-a"])
    }

    @Test("keeps sessions inside the recency window and filters out sessions outside it")
    func filtersSessionsByRecency() async {
        let recent = Date()
        let stale = Date(timeIntervalSinceNow: -60 * 60 * 24)  // a day ago
        let sessionScanner = makeSessionScanner(
            mangled: "-project",
            files: [
                ClaudeSessionFile(id: "recent-session", modified: recent),
                ClaudeSessionFile(id: "stale-session", modified: stale),
            ])
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(), sessionScanner: sessionScanner)

        await coordinator.tick()

        #expect(coordinator.sessions.map(\.id) == ["recent-session"])
    }
}
