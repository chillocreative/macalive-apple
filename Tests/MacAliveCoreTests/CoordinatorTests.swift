import Dispatch
import Foundation
import Testing

@testable import MacAliveCore

private final class FakeScanner: ProcessScanning, AgentRuleUpdating, @unchecked Sendable {
    private let lock = NSLock()
    private var _agents: [DetectedAgent] = []
    private var _scanCount = 0
    private var _isGateArmed = false
    private var _lastUpdatedRules: [AgentRule]?
    private var _updateRulesCallCount = 0
    private let gate = DispatchSemaphore(value: 0)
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
    var lastUpdatedRules: [AgentRule]? { lock.withLock { _lastUpdatedRules } }
    var updateRulesCallCount: Int { lock.withLock { _updateRulesCallCount } }

    /// Conformance to `AgentRuleUpdating`, exercised by
    /// `updateAgentRulesReachesAnUpdatingScanner` below -- Task 5c's Settings
    /// allowlist editor calls this indirectly via `Coordinator.updateAgentRules`.
    func updateRules(_ rules: [AgentRule]) {
        lock.withLock {
            _lastUpdatedRules = rules
            _updateRulesCallCount += 1
        }
    }

    /// Arms a one-shot gate: the *next* `scan()` call still records itself
    /// (increments `scanCount`, yields to `scans`) but then blocks until
    /// `openGate()` is called before returning. This lets a test suspend a
    /// scan that is genuinely in flight -- not merely "about to run" --
    /// and control exactly when it completes. `scan()` is always invoked
    /// from `tick()`'s `Task.detached`, never the main actor, so blocking
    /// the calling thread here can never block the coordinator itself.
    func armGate() {
        lock.withLock { _isGateArmed = true }
    }

    /// Releases a scan blocked by the armed gate.
    func openGate() {
        gate.signal()
    }

    func scan() -> [DetectedAgent] {
        let shouldWait = lock.withLock { () -> Bool in
            _scanCount += 1
            continuation.yield(_scanCount)
            guard _isGateArmed else { return false }
            _isGateArmed = false
            return true
        }
        if shouldWait {
            gate.wait()
        }
        return lock.withLock { _agents }
    }
}

private final class FakeAssertion: SleepAsserting {
    private(set) var isHeld = false
    private(set) var holdCount = 0
    private(set) var releaseCount = 0
    private(set) var lastReason: String?
    private let continuation: AsyncStream<Void>.Continuation
    /// Fires once per actual hold/release transition (mirroring the guards
    /// below, so re-holding an already-held assertion stays silent). Lets a
    /// test await "the held state just changed" instead of polling
    /// `isHeld` or sleeping and hoping. Both this fake and `Coordinator`
    /// only ever touch it from the main actor, so no locking is needed here
    /// beyond that.
    let transitions: AsyncStream<Void>

    init() {
        var continuation: AsyncStream<Void>.Continuation!
        transitions = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    func hold(reason: String) {
        lastReason = reason
        guard !isHeld else { return }
        isHeld = true
        holdCount += 1
        continuation.yield()
    }

    func release() {
        guard isHeld else { return }
        isHeld = false
        releaseCount += 1
        continuation.yield()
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

/// Records every `pmset` call this fake receives, in order, so tests can
/// assert not just that recovery/enable/disable happened but that they
/// happened in the right sequence relative to each other. Mirrors
/// `FakePMSetRunner` in SleepOverrideTests.swift, duplicated per this
/// project's one-small-fake-per-test-file convention (see
/// `FakePowerSourceMonitor`'s doc comment above).
private final class FakeCoordinatorPMSetRunner: PMSetRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [Bool] = []
    private var _enableSucceeds = true
    private var _disableSucceeds = true
    private let continuation: AsyncStream<Bool>.Continuation
    /// Yields the `enable` argument of every real call, in order, mirroring
    /// `FakeScanner.scans` in this same file. Lets a test await "the next
    /// real pmset call just happened" instead of racing a scan-loop signal
    /// (which fires before `apply()` on the MainActor has actually reached
    /// `enable()`/`disable()`) or a fixed sleep.
    let callEvents: AsyncStream<Bool>

    init() {
        var continuation: AsyncStream<Bool>.Continuation!
        callEvents = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    var calls: [Bool] { lock.withLock { _calls } }
    var enableSucceeds: Bool {
        get { lock.withLock { _enableSucceeds } }
        set { lock.withLock { _enableSucceeds = newValue } }
    }
    var disableSucceeds: Bool {
        get { lock.withLock { _disableSucceeds } }
        set { lock.withLock { _disableSucceeds = newValue } }
    }

    func run(enable: Bool) -> Bool {
        lock.withLock { _calls.append(enable) }
        continuation.yield(enable)
        return enable ? enableSucceeds : disableSucceeds
    }
}

/// Mirrors `FakeFileSource` in SleepOverrideTests.swift -- duplicated per
/// this file's own fake-per-file convention rather than shared.
private final class FakeCoordinatorOverrideFileSource: SleepOverrideFileSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _exists: Bool
    init(exists: Bool = false) { _exists = exists }
    var exists: Bool {
        get { lock.withLock { _exists } }
        set { lock.withLock { _exists = newValue } }
    }
    func stateFileExists() -> Bool { exists }
    func writeStateFile() -> Bool {
        lock.withLock { _exists = true }
        return true
    }
    func removeStateFile() -> Bool {
        lock.withLock { _exists = false }
        return true
    }
}

/// Mirrors `FakeSudoersFileSource` in SudoersInstallerTests.swift, with one
/// addition: a successful `run()` here flips `installsInto`'s `ruleExists`
/// to true, standing in for what a real install() actually writing
/// `/etc/sudoers.d/macalive` would have done -- the two live counterparts
/// only agree with each other through the real filesystem, so this fake
/// pair needs its own explicit wiring to reproduce that.
private final class FakeCoordinatorSudoersFileSource: SudoersFileSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _ruleExists: Bool
    init(ruleExists: Bool = false) { _ruleExists = ruleExists }
    var ruleExists: Bool {
        get { lock.withLock { _ruleExists } }
        set { lock.withLock { _ruleExists = newValue } }
    }
    func writeTemporaryFile(contents: String) -> String? {
        "/fake/tmp/macalive-sudoers-coordinator-test"
    }
    func removeTemporaryFile(atPath path: String) {}
    func ruleFileExists() -> Bool { ruleExists }
}

private final class FakeCoordinatorSudoersPrivilegedRunner: SudoersPrivilegedRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _result: SudoersPrivilegedResult = .succeeded
    private var _commands: [String] = []
    private var _isGateArmed = false
    private let gate = DispatchSemaphore(value: 0)
    private let continuation: AsyncStream<String>.Continuation
    /// See FakeCoordinatorSudoersFileSource's doc comment on why this link
    /// exists. Behind `lock` like every other mutable field here -- `run()`
    /// is invoked from inside `Coordinator.setLidProtectionOn`'s
    /// `Task.detached`, off the main actor, so this must be genuinely
    /// thread-safe rather than merely "written once before install() could
    /// possibly be called," which is true today but not a guarantee this
    /// type should rely on.
    private weak var _installsInto: FakeCoordinatorSudoersFileSource?
    /// Yields each command as `run()` records it, mirroring
    /// `FakeCoordinatorPMSetRunner.callEvents` -- lets a test await "the
    /// install prompt has genuinely been reached" instead of polling
    /// `commands`.
    let commandEvents: AsyncStream<String>

    init() {
        var continuation: AsyncStream<String>.Continuation!
        commandEvents = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    var result: SudoersPrivilegedResult {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }
    var commands: [String] { lock.withLock { _commands } }
    var installsInto: FakeCoordinatorSudoersFileSource? {
        get { lock.withLock { _installsInto } }
        set { lock.withLock { _installsInto = newValue } }
    }

    /// Arms a one-shot gate: the *next* `run()` call still records itself
    /// and yields to `commandEvents`, but then blocks until `openGate()` is
    /// called before returning -- lets a test hold a `setLidProtectionOn`
    /// install() call genuinely in flight, mirroring `FakeScanner`'s gate in
    /// this same file.
    func armGate() {
        lock.withLock { _isGateArmed = true }
    }
    func openGate() {
        gate.signal()
    }

    func run(command: String) -> SudoersPrivilegedResult {
        let shouldWait = lock.withLock { () -> Bool in
            _commands.append(command)
            guard _isGateArmed else { return false }
            _isGateArmed = false
            return true
        }
        continuation.yield(command)
        if shouldWait { gate.wait() }
        return lock.withLock {
            if _result == .succeeded {
                _installsInto?.ruleExists = true
            }
            return _result
        }
    }
}

/// A hermetic `SleepOverride` backed entirely by fakes -- every test in this
/// file must go through this (or `fakeSudoersInstaller` below) rather than
/// `Coordinator`'s own live defaults. `SleepOverride()`'s default runs real
/// `sudo pmset -a disablesleep` and writes a real state file; unlike
/// `powerMonitor`'s live default (a harmless read), reaching that default
/// from a test that also happens to set `lidProtectionOn = true` on a
/// machine where Task 4b's sudoers rule is already installed would actually
/// flip the kernel's `disablesleep` bit for real, with nothing left running
/// afterward to undo it -- exactly the stranding this whole phase exists to
/// prevent. See `SudoersInstallerTests`-style hermeticity: no test may ever
/// depend on what happens to be installed on the machine running it.
private func fakeSleepOverride(
    pmset: FakeCoordinatorPMSetRunner = FakeCoordinatorPMSetRunner()
) -> SleepOverride {
    SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
}

/// A hermetic `SudoersInstaller`, for the same reason as `fakeSleepOverride`
/// above -- `SudoersInstaller()`'s default reads (and, via `install()`,
/// writes to, behind a real admin prompt) the real `/etc/sudoers.d`.
/// `ruleExists` defaults to `false`, matching `sudoersInstalled`'s
/// pre-Task-4c hardcoded `false` and keeping every test that doesn't care
/// about sudoers state exactly as hermetic as it was before this file
/// started reading `SudoersInstaller.isInstalled()` for real.
private func fakeSudoersInstaller(ruleExists: Bool = false) -> SudoersInstaller {
    SudoersInstaller(
        username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
        fileSource: FakeCoordinatorSudoersFileSource(ruleExists: ruleExists))
}

@MainActor
@Suite("Coordinator")
struct CoordinatorTests {
    @Test("takes an assertion once an agent appears")
    func holdsAssertionWhenAgentAppears() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(
            scanner: scanner, assertion: assertion,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
        scanner.agents = [agent(101)]

        await coordinator.tick()

        #expect(assertion.isHeld)
        #expect(coordinator.decision == .assertionOnly)
        #expect(coordinator.agents.map(\.pid) == [101])
    }

    @Test("holds nothing while no agent is running")
    func staysIdleWithoutAgents() async {
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())

        await coordinator.tick()

        #expect(coordinator.decision == .idle)
    }

    @Test("releases the assertion once the last agent exits")
    func releasesAssertionWhenAgentExits() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(
            scanner: scanner, assertion: assertion,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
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
        let coordinator = Coordinator(
            scanner: scanner, assertion: assertion,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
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
        // Explicitly hermetic (ruleExists: false), not the production
        // default: this used to be safe by construction, back when
        // `sudoersInstalled` was a hardcoded `false` stored property. Now
        // that it reads `SudoersInstaller.isInstalled()` for real, a
        // Coordinator built with live defaults on a machine that actually
        // has Task 4b's sudoers rule installed would let this test's
        // `lidProtectionOn = true` reach `.assertionPlusOverride` and call
        // the real `SleepOverride`'s `enable()` -- genuinely flipping the
        // kernel's `disablesleep` bit via real `sudo pmset`. Injecting both
        // fakes here is what keeps this test's outcome independent of the
        // machine it happens to run on.
        let coordinator = Coordinator(
            scanner: scanner, assertion: assertion,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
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
        let coordinator = Coordinator(
            scanner: scanner, assertion: assertion,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
        scanner.agents = [agent(101)]

        await coordinator.tick()

        #expect(assertion.lastReason?.contains("MacAlive") == true)
    }

    @Test("the polling loop keeps scanning until it is stopped, and stop() outlasts an in-flight scan")
    func startPollsRepeatedly() async throws {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(
            scanner: scanner, assertion: assertion,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
        var scans = scanner.scans.makeAsyncIterator()
        var assertionTransitions = assertion.transitions.makeAsyncIterator()

        await coordinator.start(interval: .milliseconds(1))

        // Proves the loop scans repeatedly on its own, driven by the fake's
        // own event stream rather than a fixed sleep: this suspends only
        // until the real signal arrives, so it can neither flake on a slow
        // CI runner nor race ahead of a fast one.
        let firstThreeCounts = await [scans.next(), scans.next(), scans.next()]
        #expect(firstThreeCounts == [1, 2, 3])

        await coordinator.stop()
        let countAtStop = scanner.scanCount

        // Prove scanning has genuinely ceased rather than reading scanCount
        // twice in a row with no intervening suspension (which trivially
        // agrees with itself and can never fail). Note this alone does NOT
        // prove `await pollTask?.value` matters: `cancel()` alone already
        // makes the loop exit almost immediately (`Task.sleep` throws on
        // cancellation, `try?` swallows it, `while !Task.isCancelled` then
        // exits), so this check passes with or without that await. It is
        // still a real, useful property in its own right -- a regression to
        // a loop that keeps running after stop() would show up here -- the
        // race below is what actually exercises the await.
        try await Task.sleep(for: .milliseconds(200))
        #expect(scanner.scanCount == countAtStop)

        // --- The part that actually exercises `await pollTask?.value` ---
        //
        // Arm the fake so its *next* scan call blocks partway through
        // (after being recorded, before returning), and give it an agent to
        // find -- reproducing the real hazard `Coordinator.stop()`'s own
        // comment names: a scan already in flight inside tick()'s
        // `Task.detached` when stop() is called, which is not cancelled
        // just because the polling loop is.
        scanner.agents = [agent(101)]
        scanner.armGate()

        // Restarting (rather than racing the gate against the free-running
        // loop above) makes the very next scan call unambiguously the gated
        // one -- nothing else calls scan() in between -- so there is no
        // timing window to lose on a slow runner.
        await coordinator.start(interval: .milliseconds(1))
        _ = await scans.next()  // confirms the gated scan has started and is now blocked

        // A correct stop() awaits the poll task, which is itself awaiting
        // this blocked scan, so sequencing `await coordinator.stop()`
        // before opening the gate would deadlock. Racing them via `async
        // let` instead lets both proceed regardless of which the scheduler
        // runs first: releasing the gate never depends on stop() having
        // returned, and stop() never depends on having been called before
        // the gate opens.
        async let stopping: Void = coordinator.stop()
        scanner.openGate()
        await stopping

        // The gated scan has now returned an agent to `tick()`, which must
        // call `apply()` -- and since an agent is present, `apply()` must
        // call `assertion.hold(reason:)` -- exactly once more, whether that
        // already happened inside the awaited `stop()` above or is still
        // catching up on the coordinator's main-actor queue. Waiting for
        // this transition can therefore never hang, and it is what lets a
        // buggy (await-less) `stop()` genuinely race ahead of that re-hold
        // before the assertion below inspects the outcome.
        _ = await assertionTransitions.next()

        // With `await pollTask?.value` in place, `stop()` does not return
        // until the in-flight tick() above has fully completed -- including
        // its re-hold -- so `stop()`'s own `assertion.release()` (called
        // right after that await) has the last word: held, then released.
        // Delete that await and `stop()` releases (a no-op, since nothing
        // was held yet) and returns immediately while the stale tick() is
        // still suspended on the scan; tick() then resumes, finds an agent,
        // and re-holds the assertion with the loop already gone and nothing
        // left to ever release it again -- the assertion is stuck held
        // forever, which is exactly the bug this guards against.
        #expect(!assertion.isHeld)
    }

    @Test("two concurrent start() calls leave exactly one live poll loop, and stop() then genuinely halts it")
    func concurrentStartsDoNotOrphanAPollLoop() async throws {
        let scanner = FakeScanner()
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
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
            scanner: scanner, assertion: FakeAssertion(), sessionScanner: sessionScanner,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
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
        let coordinator = Coordinator(
            scanner: scanner, assertion: assertion,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
        scanner.agents = [agent(101)]
        await coordinator.tick()

        await coordinator.stop()

        #expect(!assertion.isHeld)
    }

    @Test("publishes the power source from its injected monitor")
    func publishesPowerSourceFromMonitor() async {
        let monitor = FakePowerSourceMonitor(current: .battery)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(), powerMonitor: monitor,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())

        #expect(coordinator.powerSource == .battery)
    }

    @Test("updates the published power source when the monitor reports a change")
    func updatesPowerSourceOnMonitorChange() async {
        let monitor = FakePowerSourceMonitor(current: .ac)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(), powerMonitor: monitor,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())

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
            scanner: FakeScanner(), assertion: FakeAssertion(), sessionScanner: sessionScanner,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())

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
            scanner: FakeScanner(), assertion: FakeAssertion(), sessionScanner: sessionScanner,
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())

        await coordinator.tick()

        #expect(coordinator.sessions.map(\.id) == ["recent-session"])
    }

    // MARK: - Part A: SleepOverride wiring

    @Test("the assertionPlusOverride decision enables the pmset override")
    func holdsOverrideDecisionEnablesOverride() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: true))
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true

        await coordinator.tick()

        #expect(coordinator.decision == .assertionPlusOverride)
        #expect(pmset.calls == [true])
        #expect(sleepOverride.status == .on)
        #expect(coordinator.overrideStatus == .on)
    }

    @Test("turning lid protection off disables an override that was on")
    func turningOffLidProtectionDisablesOverride() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: true))
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true
        await coordinator.tick()
        #expect(sleepOverride.status == .on)

        coordinator.lidProtectionOn = false
        await coordinator.tick()

        #expect(coordinator.decision == .assertionOnly)
        #expect(sleepOverride.status == .off)
        #expect(pmset.calls == [true, false])
    }

    @Test("needsSudoers keeps the assertion but never touches the override")
    func needsSudoersNeverEnablesOverride() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: false))
        let assertion = FakeAssertion()
        let coordinator = Coordinator(
            scanner: scanner, assertion: assertion,
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true

        await coordinator.tick()

        #expect(coordinator.decision == .needsSudoers)
        #expect(assertion.isHeld)
        #expect(pmset.calls.isEmpty, "needsSudoers must never touch pmset")
        #expect(sleepOverride.status == .off)
    }

    @Test("stop() releases the override as well as the assertion")
    func stopReleasesOverride() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: true))
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true
        await coordinator.tick()
        #expect(sleepOverride.status == .on)

        await coordinator.stop()

        #expect(sleepOverride.status == .off)
        #expect(coordinator.overrideStatus == .off)
    }

    @Test("a failed enable() is reflected honestly, not reported as protected")
    func failedEnableIsHonestlyReported() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        pmset.enableSucceeds = false
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: true))
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true

        await coordinator.tick()

        #expect(
            coordinator.decision == .assertionPlusOverride,
            "the policy still says the override should be held")
        #expect(
            coordinator.overrideStatus == .failed,
            "but the actual mechanism state must say it failed, not silently claim protection")
        #expect(coordinator.overrideStatus != .on)
    }

    // Finding 1 (Task 5 review): SettingsViewModel.uninstall() checks
    // canUninstall/lidProtectionOn only once, before its `await` on the
    // removal prompt begins -- a TOCTOU window that can sit open up to a
    // minute with the poll loop free to run. `isUninstalling` is what closes
    // it structurally: apply() must not call enable() while it's set, even
    // if the decision genuinely wants the override held.
    @Test("apply() does not call enable() while an uninstall is in flight, even though the decision wants the override held")
    func applyDoesNotEnableWhileUninstalling() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: true))
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true
        coordinator.beginUninstall()

        await coordinator.tick()

        #expect(
            coordinator.decision == .assertionPlusOverride,
            "the policy still wants the override held")
        #expect(pmset.calls.isEmpty, "enable() must never run while an uninstall is in flight")
        #expect(sleepOverride.status == .off)
        #expect(coordinator.overrideStatus == .off)

        coordinator.endUninstall()
    }

    @Test("once endUninstall() clears the flag, a subsequent tick() enables the override normally again")
    func endUninstallLetsEnableResume() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: true))
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true
        coordinator.beginUninstall()
        await coordinator.tick()
        #expect(sleepOverride.status == .off)

        coordinator.endUninstall()
        await coordinator.tick()

        #expect(sleepOverride.status == .on)
        #expect(pmset.calls == [true])
    }

    // MARK: - Part B: launch-time recovery

    @Test("launch() recovers a stranded override before the poll loop can start")
    func launchRecoversBeforePollStarts() async throws {
        let scanner = FakeScanner()
        // An agent is already present and lid protection is already on, so
        // the poll loop's very FIRST tick decides `.assertionPlusOverride`
        // and calls `enable()` -- without this, the poll loop would never
        // touch pmset at all (an empty scan stays `.idle`, and `disable()`
        // on an override that's already `.off` short-circuits before ever
        // calling `pmset`), and the ordering this test exists to prove
        // could never actually be exercised: a `launch()` reordered to
        // start the poll before recovering would still pass a test that
        // never gives the poll loop anything to call pmset with.
        scanner.agents = [agent(101)]
        let pmset = FakeCoordinatorPMSetRunner()
        // Simulates a previous run that enabled the override and crashed
        // before cleaning up: the marker is already present at launch.
        let fileSource = FakeCoordinatorOverrideFileSource(exists: true)
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: fileSource)
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(), sleepOverride: sleepOverride,
            sudoersInstaller: fakeSudoersInstaller(ruleExists: true))
        coordinator.lidProtectionOn = true
        var pmsetCalls = pmset.callEvents.makeAsyncIterator()

        await coordinator.launch(interval: .milliseconds(1))

        // Recovery's own `pmset disablesleep 0` must be the very first call
        // this fake ever sees. Awaiting the fake's own event (not a scan
        // signal, which fires before `apply()` on the MainActor has had any
        // chance to call `enable()`/`disable()`) is what makes this
        // deterministic rather than racing a coincidence: if `launch()`
        // were reordered to start the poll loop before recovering, the very
        // first call this fake would see is the poll's `enable()` (`true`),
        // not recovery's `disable()` (`false`), and this assertion would
        // catch that.
        let firstCall = await pmsetCalls.next()
        #expect(firstCall == false, "recovery's disable must be the first call this fake ever saw")

        // The poll loop's first tick then genuinely runs and calls
        // `enable()` -- proving the loop actually started (not just that
        // recovery ran) and that it happens strictly after recovery, not
        // interleaved with it.
        let secondCall = await pmsetCalls.next()
        #expect(secondCall == true)

        await coordinator.stop()

        #expect(!fileSource.exists, "recovery must have cleared the stranded marker")
    }

    // Finding 2: a failed recoverIfNeeded() used to leave `overrideStatus`
    // at its untouched initial `.off`, so a stranded Mac (marker present at
    // launch, but this run also couldn't clear the kernel state) reported
    // no problem at all -- and would keep saying so until the poll's first
    // tick happened to run apply(), up to 5s later in production. This
    // checks the fix is visible the instant launch() returns, before any
    // tick has had a chance to run.
    @Test("launch() surfaces a failed recovery in overrideStatus immediately, without waiting for the first tick")
    func launchSurfacesFailedRecoveryImmediately() async {
        let pmset = FakeCoordinatorPMSetRunner()
        pmset.disableSucceeds = false
        let fileSource = FakeCoordinatorOverrideFileSource(exists: true)
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: fileSource)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(), sleepOverride: sleepOverride,
            sudoersInstaller: fakeSudoersInstaller())

        // A long interval keeps the poll loop from getting a chance to run
        // a tick during this test, isolating launch()'s own immediate
        // read-back from apply()'s (already-tested) one.
        await coordinator.launch(interval: .seconds(60))

        #expect(coordinator.overrideStatus == .stranded)
        #expect(fileSource.exists, "the marker must survive an unrecovered stranding")

        await coordinator.stop()
    }

    // Finding 3: once enable() has failed, retrying it every tick would
    // repeat the identical blocking sudo spawn every 5s forever with
    // nothing having changed. tick() must not keep re-invoking pmset for a
    // known-failed enable while the decision and override status are both
    // unchanged.
    @Test("does not retry a known-failed enable() on every tick")
    func doesNotRetryAKnownFailedEnableOnEveryTick() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        pmset.enableSucceeds = false
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: FakeCoordinatorOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(),
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: true))
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true

        await coordinator.tick()
        #expect(pmset.calls == [true])
        #expect(coordinator.overrideStatus == .failed)

        await coordinator.tick()
        await coordinator.tick()

        #expect(pmset.calls == [true], "a known-failed enable must not be retried every tick")
    }

    // Finding 4: applicationWillTerminate released the override but never
    // stopped the poll, so an in-flight tick() could call enable() again
    // right after release() turned it off. The fix is cancelPoll(): a
    // synchronous (non-async) way to halt the loop, since
    // applicationWillTerminate cannot await a MainActor Task without
    // risking deadlock. This proves it actually halts the loop, and that
    // it does so without needing to be awaited.
    @Test("cancelPoll() halts the loop synchronously, without needing to be awaited")
    func cancelPollHaltsTheLoopWithoutAwaiting() async throws {
        let scanner = FakeScanner()
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
        var scans = scanner.scans.makeAsyncIterator()
        await coordinator.start(interval: .milliseconds(1))
        _ = await scans.next()

        coordinator.cancelPoll()  // deliberately not awaited -- see this test's own doc comment
        let countAtCancel = scanner.scanCount

        try await Task.sleep(for: .milliseconds(200))
        #expect(scanner.scanCount == countAtCancel, "the loop must not schedule another tick after cancelPoll()")
    }

    // MARK: - Part C: the lid-protection toggle and its install flow

    @Test("setLidProtectionOn(true) turns protection on directly when sudoers is already installed")
    func setLidProtectionOnSkipsInstallWhenAlreadyInstalled() async {
        let privileged = FakeCoordinatorSudoersPrivilegedRunner()
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: privileged,
            fileSource: FakeCoordinatorSudoersFileSource(ruleExists: true))
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: sudoersInstaller)

        await coordinator.setLidProtectionOn(true)

        #expect(coordinator.lidProtectionOn)
        #expect(privileged.commands.isEmpty, "already installed -- no prompt should be offered")
    }

    @Test("setLidProtectionOn(true) offers the sudoers install when missing, and turns protection on once it succeeds")
    func setLidProtectionOnInstallsSudoersWhenMissing() async {
        let privileged = FakeCoordinatorSudoersPrivilegedRunner()
        let fileSource = FakeCoordinatorSudoersFileSource(ruleExists: false)
        privileged.installsInto = fileSource
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: privileged, fileSource: fileSource)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: sudoersInstaller)

        await coordinator.setLidProtectionOn(true)

        #expect(privileged.commands.count == 1, "the install prompt must have been offered exactly once")
        #expect(coordinator.sudoersInstalled)
        #expect(coordinator.lidProtectionOn)
    }

    @Test("a second setLidProtectionOn(true) call does not stack a second install prompt while one is already in flight")
    func setLidProtectionOnDoesNotStackConcurrentInstalls() async {
        let privileged = FakeCoordinatorSudoersPrivilegedRunner()
        // Blocks the first `run()` call partway through -- after it's
        // recorded, before it returns -- reproducing the real hazard: the
        // real `osascript` auth dialog is up and `install()` genuinely
        // hasn't returned yet.
        privileged.armGate()
        let fileSource = FakeCoordinatorSudoersFileSource(ruleExists: false)
        privileged.installsInto = fileSource
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: privileged, fileSource: fileSource)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: sudoersInstaller)
        var commands = privileged.commandEvents.makeAsyncIterator()

        async let firstCall: Void = coordinator.setLidProtectionOn(true)
        _ = await commands.next()  // the first call's install() has reached the (now-blocked) prompt

        // A second call arriving while the first is still blocked on the
        // "prompt" must not spawn a second one.
        await coordinator.setLidProtectionOn(true)
        #expect(
            privileged.commands.count == 1,
            "a second concurrent call must not stack another install prompt")

        privileged.openGate()
        await firstCall

        #expect(coordinator.sudoersInstalled)
        #expect(coordinator.lidProtectionOn)
    }

    @Test("cancelling the sudoers install prompt leaves protection off, truthfully")
    func setLidProtectionOnLeavesOffWhenInstallIsCancelled() async {
        let privileged = FakeCoordinatorSudoersPrivilegedRunner()
        privileged.result = .cancelled
        let fileSource = FakeCoordinatorSudoersFileSource(ruleExists: false)
        privileged.installsInto = fileSource
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: privileged, fileSource: fileSource)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: sudoersInstaller)

        await coordinator.setLidProtectionOn(true)

        #expect(!coordinator.sudoersInstalled)
        #expect(!coordinator.lidProtectionOn, "cancelling must not silently turn protection on")
    }

    @Test("setLidProtectionOn(false) always turns protection off immediately, no privileged operation needed")
    func setLidProtectionOffNeedsNoInstall() async {
        let privileged = FakeCoordinatorSudoersPrivilegedRunner()
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: privileged, fileSource: FakeCoordinatorSudoersFileSource())
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: sudoersInstaller)
        coordinator.lidProtectionOn = true

        await coordinator.setLidProtectionOn(false)

        #expect(!coordinator.lidProtectionOn)
        #expect(privileged.commands.isEmpty)
    }

    // MARK: - Part D: the hardware bug (Task 4 stranded-fix)
    //
    // Reproduced on real hardware: enable lid-close protection, kill -9 the
    // app (kernel disablesleep=1, marker file present), remove
    // /etc/sudoers.d/macalive, relaunch. Expected: the menu warns the user
    // their Mac cannot sleep. Actual (before this fix): the menu said
    // "Awake — idle sleep blocked (lid must stay open)" with no warning at
    // all, because Coordinator's very first tick() called
    // sleepOverride.disable() (lid protection defaults off after relaunch),
    // which retried pmset, failed (no sudoers), and silently overwrote
    // `.stranded` with `.failed` -- a status the UI never checked.

    @Test(
        "the exact hardware scenario: marker present + pmset always failing survives launch AND the first tick as .stranded, with a status text that warns the user"
    )
    func hardwareScenarioStrandedSurvivesFirstTick() async {
        let scanner = FakeScanner()
        let pmset = FakeCoordinatorPMSetRunner()
        pmset.enableSucceeds = false
        pmset.disableSucceeds = false
        // A previous run enabled the override and never got to clean up --
        // exactly what `kill -9` leaves behind.
        let fileSource = FakeCoordinatorOverrideFileSource(exists: true)
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: fileSource)
        // /etc/sudoers.d/macalive was removed before relaunch.
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(), sleepOverride: sleepOverride,
            sudoersInstaller: fakeSudoersInstaller(ruleExists: false))
        // Lid protection defaults off after every relaunch -- this is what
        // lets the first tick() reach disable() instead of enable().
        #expect(!coordinator.lidProtectionOn)
        var pmsetCalls = pmset.callEvents.makeAsyncIterator()

        await coordinator.launch(interval: .milliseconds(1))

        #expect(
            coordinator.overrideStatus == .stranded,
            "recovery itself must report stranded when it cannot clear the marker")

        // Recovery's own disable() must be the very first call this fake
        // ever sees (mirrors launchRecoversBeforePollStarts's own proof of
        // ordering, above); the poll loop's first real tick()'s disable()
        // retry -- exactly what runs within ~5s of every real relaunch,
        // since lid protection is off by default -- is the second.
        let firstCall = await pmsetCalls.next()
        #expect(firstCall == false, "recovery's own disable must be the first call")
        let secondCall = await pmsetCalls.next()
        #expect(secondCall == false, "the first tick's disable() retry, since lid protection is off")

        // stop() awaits that in-flight tick to fully finish -- including
        // apply()'s final `overrideStatus = sleepOverride.status` readback
        // -- before returning. Checking overrideStatus right after the
        // AsyncStream event above (instead of after this await) would be
        // racy: `callEvents` yields the instant `pmset.run()` is *entered*,
        // before apply() has gotten back around to reading `status`
        // afterward, and would pass even against the unfixed code.
        await coordinator.stop()

        #expect(
            coordinator.overrideStatus == .stranded,
            "a failed retry inside tick() must not overwrite .stranded with .failed -- this is the exact bug found on hardware")
        #expect(fileSource.exists, "the marker must survive so recovery can keep retrying")

        let text = coordinator.decision.statusText(overrideStatus: coordinator.overrideStatus)
        #expect(
            text.contains("may be unable to sleep"),
            "the menu must warn the user outright, not silently show an idle/lid-open status: got \"\(text)\"")
    }

    @Test("once pmset starts succeeding again (sudoers restored), a stranded override heals: status returns to .off and the marker is removed")
    func strandedOverrideHealsOncePmsetSucceedsAgain() async {
        let pmset = FakeCoordinatorPMSetRunner()
        pmset.disableSucceeds = false
        let fileSource = FakeCoordinatorOverrideFileSource(exists: true)
        let sleepOverride = SleepOverride(pmset: pmset, fileSource: fileSource)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(), sleepOverride: sleepOverride,
            sudoersInstaller: fakeSudoersInstaller(ruleExists: false))

        // A long interval keeps the poll loop from racing this test's own
        // manual tick() call below, mirroring
        // launchSurfacesFailedRecoveryImmediately's technique above.
        await coordinator.launch(interval: .seconds(60))
        #expect(coordinator.overrideStatus == .stranded)
        #expect(fileSource.exists)

        // The user reinstalled the sudoers rule; pmset can now succeed.
        pmset.disableSucceeds = true
        await coordinator.tick()

        #expect(coordinator.overrideStatus == .off, "must heal once the underlying problem clears")
        #expect(!fileSource.exists, "the marker must be cleared once the kernel is confirmed off")

        await coordinator.stop()
    }

    @Test("refreshSudoersInstalled() re-reads isInstalled() on demand, not on a poll")
    func refreshSudoersInstalledRereadsFileSource() async {
        let fileSource = FakeCoordinatorSudoersFileSource(ruleExists: false)
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeCoordinatorSudoersPrivilegedRunner(), fileSource: fileSource)
        let coordinator = Coordinator(
            scanner: FakeScanner(), assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: sudoersInstaller)
        #expect(!coordinator.sudoersInstalled)

        fileSource.ruleExists = true
        coordinator.refreshSudoersInstalled()

        #expect(coordinator.sudoersInstalled)
    }

    // MARK: - Task 5c: allowlist edits reaching the running scanner

    @Test("updateAgentRules forwards to a scanner that implements AgentRuleUpdating")
    func updateAgentRulesReachesAnUpdatingScanner() {
        let scanner = FakeScanner()
        let coordinator = Coordinator(
            scanner: scanner, assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())
        let rules = [AgentRule(id: "custom", name: "Custom", command: "custom-cli")]

        coordinator.updateAgentRules(rules)

        #expect(scanner.updateRulesCallCount == 1)
        #expect(scanner.lastUpdatedRules == rules)
    }

    @Test("updateAgentRules is a silent no-op against a scanner that does not implement AgentRuleUpdating")
    func updateAgentRulesNoOpsAgainstAPlainScanner() {
        // ProcessScanner itself does not conform to AgentRuleUpdating -- this
        // proves the cast-based dispatch in updateAgentRules degrades safely
        // instead of crashing when handed a scanner without that capability.
        struct PlainScanner: ProcessScanning {
            func scan() -> [DetectedAgent] { [] }
        }
        let coordinator = Coordinator(
            scanner: PlainScanner(), assertion: FakeAssertion(),
            sleepOverride: fakeSleepOverride(), sudoersInstaller: fakeSudoersInstaller())

        coordinator.updateAgentRules([AgentRule(id: "custom", name: "Custom", command: "custom-cli")])
        // No crash, and nothing to assert beyond that -- the point of this
        // test is that the line above returns normally.
    }
}
