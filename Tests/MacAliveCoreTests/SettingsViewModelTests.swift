import Combine
import Dispatch
import Foundation
import Testing

@testable import MacAliveCore

// MARK: - Fakes (one set per file, per this project's convention -- see
// CoordinatorTests.swift's own fakes, which these mirror rather than share).

private final class FakeSettingsScanner: ProcessScanning, AgentRuleUpdating, @unchecked Sendable {
    private let lock = NSLock()
    private var _agents: [DetectedAgent] = []
    private var _lastUpdatedRules: [AgentRule]?
    private var _updateCallCount = 0

    var agents: [DetectedAgent] {
        get { lock.withLock { _agents } }
        set { lock.withLock { _agents = newValue } }
    }
    var lastUpdatedRules: [AgentRule]? { lock.withLock { _lastUpdatedRules } }
    var updateCallCount: Int { lock.withLock { _updateCallCount } }

    func scan() -> [DetectedAgent] { agents }
    func updateRules(_ rules: [AgentRule]) {
        lock.withLock {
            _lastUpdatedRules = rules
            _updateCallCount += 1
        }
    }
}

private final class FakeSettingsAssertion: SleepAsserting {
    private(set) var isHeld = false
    func hold(reason: String) { isHeld = true }
    func release() { isHeld = false }
}

private final class FakeSettingsPMSetRunner: PMSetRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _enableSucceeds = true
    private var _disableSucceeds = true
    private var _calls: [Bool] = []
    var enableSucceeds: Bool {
        get { lock.withLock { _enableSucceeds } }
        set { lock.withLock { _enableSucceeds = newValue } }
    }
    var disableSucceeds: Bool {
        get { lock.withLock { _disableSucceeds } }
        set { lock.withLock { _disableSucceeds = newValue } }
    }
    /// Every real call this fake received, in order -- lets a test prove
    /// `enable()` (Finding 1's TOCTOU) never ran at all, not merely that it
    /// didn't succeed.
    var calls: [Bool] { lock.withLock { _calls } }
    func run(enable: Bool) -> Bool {
        lock.withLock { _calls.append(enable) }
        return enable ? enableSucceeds : disableSucceeds
    }
}

private final class FakeSettingsOverrideFileSource: SleepOverrideFileSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _exists = false
    var exists: Bool { lock.withLock { _exists } }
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

/// Shared between a `Coordinator`'s own `SudoersInstaller` and a
/// `SettingsViewModel`'s -- exactly what lets a test prove `uninstall()`
/// calling `coordinator.refreshSudoersInstalled()` actually observes the
/// same file the removal touched, the way two real `SudoersInstaller`
/// instances agree with each other only through the real filesystem.
private final class FakeSettingsSudoersFileSource: SudoersFileSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _ruleExists: Bool
    private var _ruleFileExistsCallCount = 0
    init(ruleExists: Bool) { _ruleExists = ruleExists }
    var ruleExists: Bool {
        get { lock.withLock { _ruleExists } }
        set { lock.withLock { _ruleExists = newValue } }
    }
    /// How many times `ruleFileExists()` has actually been called -- lets a
    /// test prove `Coordinator.refreshSudoersInstalled()` genuinely re-read
    /// this (Finding 3), not merely that the boolean it already held
    /// happened to still match.
    var ruleFileExistsCallCount: Int { lock.withLock { _ruleFileExistsCallCount } }
    func writeTemporaryFile(contents: String) -> String? { "/fake/tmp/settings-viewmodel-test" }
    func removeTemporaryFile(atPath path: String) {}
    func ruleFileExists() -> Bool {
        lock.withLock { _ruleFileExistsCallCount += 1 }
        return ruleExists
    }
}

private final class FakeSettingsSudoersPrivilegedRunner: SudoersPrivilegedRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _result: SudoersPrivilegedResult = .succeeded
    private var _commands: [String] = []
    private var _isGateArmed = false
    private let gate = DispatchSemaphore(value: 0)
    private let continuation: AsyncStream<String>.Continuation
    /// Flipped by a `.succeeded` `run()`, standing in for what a real
    /// `install()`/`remove()` actually writing/removing
    /// `/etc/sudoers.d/macalive` would have done.
    weak var installsInto: FakeSettingsSudoersFileSource?
    var result: SudoersPrivilegedResult {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }
    var commands: [String] { lock.withLock { _commands } }
    /// Yields each command as `run()` records it -- lets a test await "the
    /// removal prompt has genuinely been reached" instead of polling
    /// `commands`, mirroring `FakeCoordinatorSudoersPrivilegedRunner` in
    /// CoordinatorTests.swift.
    let commandEvents: AsyncStream<String>

    init() {
        var continuation: AsyncStream<String>.Continuation!
        commandEvents = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    /// Arms a one-shot gate: the *next* `run()` call still records itself
    /// and yields to `commandEvents`, but then blocks until `openGate()` is
    /// called before returning -- lets a test hold an `uninstall()` call
    /// genuinely in flight (mirroring the real `osascript` admin prompt
    /// sitting open), which is exactly the window Finding 1's TOCTOU test
    /// needs to drive a `tick()` through.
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
        if result == .succeeded {
            // A command starting with "/bin/rm" is remove(); anything else
            // (the visudo-gated install command) is install().
            installsInto?.ruleExists = !command.hasPrefix("/bin/rm")
        }
        return result
    }
}

private final class FakeSettingsAgentRulesFileSource: AgentRulesFileSource, @unchecked Sendable {
    private var data: Data?
    var forceReadFailure = false
    var writeShouldFail = false
    init(data: Data? = nil) { self.data = data }
    func fileExists() -> Bool { data != nil }
    func readFile() -> Data? { forceReadFailure ? nil : data }
    func writeFile(_ newData: Data) -> Bool {
        guard !writeShouldFail else { return false }
        data = newData
        return true
    }
}

private final class FakeSettingsLaunchAtLoginManager: LaunchAtLoginManaging {
    private(set) var state: LaunchAtLoginState
    private(set) var registerCallCount = 0
    private(set) var unregisterCallCount = 0
    var registerError: Error?
    var unregisterError: Error?
    init(state: LaunchAtLoginState) { self.state = state }
    func register() throws {
        registerCallCount += 1
        if let registerError { throw registerError }
        state = .enabled
    }
    func unregister() throws {
        unregisterCallCount += 1
        if let unregisterError { throw unregisterError }
        state = .disabled
    }
}

private struct FakeSettingsError: Error, Equatable { let message: String }

private func agent(_ pid: pid_t) -> DetectedAgent {
    DetectedAgent(pid: pid, ruleID: "claude-code", name: "Claude Code", command: "claude")
}

// MARK: - Coordinator construction helpers

@MainActor
private func makeCoordinator(
    scanner: FakeSettingsScanner = FakeSettingsScanner(),
    pmset: FakeSettingsPMSetRunner = FakeSettingsPMSetRunner(),
    overrideFileSource: FakeSettingsOverrideFileSource = FakeSettingsOverrideFileSource(),
    sudoersFileSource: FakeSettingsSudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: false),
    sudoersPrivileged: FakeSettingsSudoersPrivilegedRunner = FakeSettingsSudoersPrivilegedRunner()
) -> Coordinator {
    let sleepOverride = SleepOverride(pmset: pmset, fileSource: overrideFileSource)
    let sudoersInstaller = SudoersInstaller(
        username: "alice", privileged: sudoersPrivileged, fileSource: sudoersFileSource)
    return Coordinator(
        scanner: scanner, assertion: FakeSettingsAssertion(),
        sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)
}

@MainActor
@Suite("SettingsViewModel: Uninstall safety (Part B -- the most important tests in this task)")
struct SettingsViewModelUninstallSafetyTests {
    // Drives a real Coordinator + SleepOverride into `.on`.
    private func coordinatorWithOverrideOn(
        sudoersFileSource: FakeSettingsSudoersFileSource
    ) async -> Coordinator {
        let scanner = FakeSettingsScanner()
        scanner.agents = [agent(101)]
        let coordinator = makeCoordinator(
            scanner: scanner, sudoersFileSource: sudoersFileSource)
        coordinator.lidProtectionOn = true
        await coordinator.tick()
        #expect(coordinator.overrideStatus == .on)
        return coordinator
    }

    private func coordinatorWithOverrideStranded(
        sudoersFileSource: FakeSettingsSudoersFileSource
    ) async -> Coordinator {
        let pmset = FakeSettingsPMSetRunner()
        pmset.disableSucceeds = false
        let fileSource = FakeSettingsOverrideFileSource()  // a prior enable() left this true...
        // Simulate a previous run's marker being present at launch, mirroring
        // CoordinatorTests' own stranded-recovery fixtures.
        _ = fileSource.writeStateFile()
        let coordinator = makeCoordinator(
            pmset: pmset, overrideFileSource: fileSource, sudoersFileSource: sudoersFileSource)
        await coordinator.launch(interval: .seconds(60))
        #expect(coordinator.overrideStatus == .stranded)
        return coordinator
    }

    private func coordinatorWithOverrideFailed(
        sudoersFileSource: FakeSettingsSudoersFileSource
    ) async -> Coordinator {
        let scanner = FakeSettingsScanner()
        scanner.agents = [agent(101)]
        let pmset = FakeSettingsPMSetRunner()
        pmset.enableSucceeds = false
        let coordinator = makeCoordinator(
            scanner: scanner, pmset: pmset, sudoersFileSource: sudoersFileSource)
        coordinator.lidProtectionOn = true
        await coordinator.tick()
        #expect(coordinator.overrideStatus == .failed)
        return coordinator
    }

    @Test("uninstall refuses outright while the override is .on, without ever reaching the privileged runner")
    func refusesWhileOn() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = await coordinatorWithOverrideOn(sudoersFileSource: sudoersFileSource)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.installsInto = sudoersFileSource
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let outcome = await viewModel.uninstall()

        #expect(outcome == .refusedOverrideActive)
        #expect(privileged.commands.isEmpty, "must never reach the privileged runner while unsafe")
        #expect(coordinator.sudoersInstalled, "the rule must still be reported installed")
        #expect(sudoersFileSource.ruleExists, "and the real file must be untouched")
    }

    @Test("uninstall refuses outright while the override is .stranded")
    func refusesWhileStranded() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = await coordinatorWithOverrideStranded(sudoersFileSource: sudoersFileSource)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.installsInto = sudoersFileSource
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let outcome = await viewModel.uninstall()

        #expect(outcome == .refusedOverrideActive)
        #expect(privileged.commands.isEmpty)
        #expect(sudoersFileSource.ruleExists)

        await coordinator.stop()
    }

    // Not explicitly named in the brief's "at minimum .on/.stranded" list, but
    // SleepOverride.enable()'s own failure path deliberately LEAVES the marker
    // in place on a failed pmset call ("Leave the marker rather than removing
    // it" -- see that method's doc comment), so `.failed` can also mean the
    // marker is still on disk. Since SleepOverride exposes no way to query the
    // marker independent of `status` (and this task must not modify
    // SleepOverride), refusing on anything other than the confirmed-safe
    // `.off` is the conservative, honest choice -- see SettingsViewModel's own
    // doc comment on `canUninstall`.
    @Test("uninstall also refuses while the override is merely .failed, because the marker may still be on disk")
    func refusesWhileFailed() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = await coordinatorWithOverrideFailed(sudoersFileSource: sudoersFileSource)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.installsInto = sudoersFileSource
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let outcome = await viewModel.uninstall()

        #expect(outcome == .refusedOverrideActive)
        #expect(privileged.commands.isEmpty)
    }

    @Test("uninstall is permitted, and succeeds, once the override is confirmed .off")
    func succeedsWhenOff() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
        #expect(coordinator.overrideStatus == .off)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.installsInto = sudoersFileSource
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let outcome = await viewModel.uninstall()

        #expect(outcome == .succeeded)
        #expect(privileged.commands == ["/bin/rm -f '/etc/sudoers.d/macalive'"])
    }

    @Test("a successful uninstall refreshes the Coordinator's sudoersInstalled, so decision stops claiming a permission that no longer exists")
    func successfulUninstallRefreshesCoordinator() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
        #expect(coordinator.sudoersInstalled)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.installsInto = sudoersFileSource
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        _ = await viewModel.uninstall()

        #expect(!coordinator.sudoersInstalled, "must be refreshed, not stale")
    }

    @Test("cancelling the uninstall auth prompt leaves state truthful -- the rule is still reported installed, no error nagging")
    func cancelledUninstallLeavesStateTruthful() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.result = .cancelled
        privileged.installsInto = sudoersFileSource
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let outcome = await viewModel.uninstall()

        #expect(outcome == .cancelled)
        #expect(outcome != .failed, "a normal cancel must be reported distinctly from a genuine failure")
        #expect(coordinator.sudoersInstalled, "cancelling must not silently claim the rule is gone")
        #expect(sudoersFileSource.ruleExists)
    }

    @Test("a genuine remove failure is reported as failed, distinct from a cancel")
    func genuineFailureIsDistinctFromCancel() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.result = .failed
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let outcome = await viewModel.uninstall()

        #expect(outcome == .failed)
        #expect(coordinator.sudoersInstalled, "a failed removal must not claim the rule is gone")
    }

    @Test("every uninstall outcome refreshes Coordinator.sudoersInstalled, not only .succeeded (Finding 3)")
    func everyUninstallOutcomeRefreshesSudoersInstalled() async {
        for result: SudoersPrivilegedResult in [.succeeded, .cancelled, .failed] {
            let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
            let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
            let countBeforeUninstall = sudoersFileSource.ruleFileExistsCallCount
            let privileged = FakeSettingsSudoersPrivilegedRunner()
            privileged.result = result
            privileged.installsInto = sudoersFileSource
            let viewModel = SettingsViewModel(
                coordinator: coordinator,
                sudoersInstaller: SudoersInstaller(
                    username: "alice", privileged: privileged, fileSource: sudoersFileSource),
                rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
                launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

            _ = await viewModel.uninstall()

            #expect(
                sudoersFileSource.ruleFileExistsCallCount > countBeforeUninstall,
                "isInstalled() must be re-read after every outcome, including \(result)")
        }
    }

    @Test("refreshSudoersInstalled() re-reads the Coordinator's sudoersInstalled -- what SettingsWindowController.show() must call on every reopen (Finding 3)")
    func refreshSudoersInstalledReReadsCoordinator() {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        #expect(viewModel.sudoersInstalled)

        // Simulate the rule being removed by hand, behind the app's back --
        // or by another process entirely -- while Settings sat open.
        sudoersFileSource.ruleExists = false

        viewModel.refreshSudoersInstalled()

        #expect(!viewModel.sudoersInstalled, "must re-read reality, not stay stale")
    }

    @Test("uninstall refuses while coordinator.lidProtectionOn is true, even though overrideStatus hasn't caught up to .on yet (Finding 1)")
    func refusesWhileLidProtectionOnEvenIfOverrideStatusStillOff() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
        #expect(coordinator.overrideStatus == .off, "no tick has run yet, so overrideStatus hasn't caught up")
        // The user just flipped the menu-bar toggle; overrideStatus only
        // updates once a tick() actually runs apply().
        coordinator.lidProtectionOn = true
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.installsInto = sudoersFileSource
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let outcome = await viewModel.uninstall()

        #expect(outcome == .refusedOverrideActive)
        #expect(
            privileged.commands.isEmpty,
            "must never reach the privileged runner while lid protection is on")
        #expect(sudoersFileSource.ruleExists)
    }

    @Test("an enable() attempted during an in-flight uninstall does not take, even though the outer guard passed before lid protection was toggled on (Finding 1: the TOCTOU)")
    func enableDuringInFlightUninstallDoesNotTake() async {
        let scanner = FakeSettingsScanner()
        scanner.agents = [agent(101)]
        let pmset = FakeSettingsPMSetRunner()
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = makeCoordinator(
            scanner: scanner, pmset: pmset, sudoersFileSource: sudoersFileSource)
        #expect(coordinator.overrideStatus == .off)

        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.installsInto = sudoersFileSource
        // Blocks remove() mid-flight, mirroring the real osascript
        // administrator-privileges prompt sitting open for up to a minute.
        privileged.armGate()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        #expect(viewModel.canUninstall)

        var commands = privileged.commandEvents.makeAsyncIterator()
        async let uninstalling: SettingsViewModel.UninstallOutcome = viewModel.uninstall()
        _ = await commands.next()  // the removal prompt has genuinely been reached and is now blocked

        // The user clicks the menu bar and toggles lid-close protection on
        // while the prompt is still up, and a poll tick lands -- exactly
        // the sequence in the finding.
        coordinator.lidProtectionOn = true
        await coordinator.tick()

        #expect(
            pmset.calls.isEmpty,
            "enable() must never run while the uninstall prompt is still open -- this is the exact TOCTOU stranding scenario")
        #expect(coordinator.overrideStatus != .on)

        privileged.openGate()
        let outcome = await uninstalling
        #expect(outcome == .succeeded)
    }

    // A SettingsView observes ONLY `viewModel`, never `coordinator` directly
    // -- there's no reason it should have to. `canUninstall`/`sudoersInstalled`
    // read straight through to `coordinator`'s own state rather than a
    // cached copy, so without forwarding its objectWillChange, a change to
    // `coordinator.overrideStatus` that happens while Settings is already
    // open (e.g. the poll loop turning the override on) would never trigger
    // a re-render -- the Uninstall button could visually look stale. The
    // underlying safety check inside `uninstall()` is unaffected (it reads
    // `coordinator.overrideStatus` fresh, not through any view state), but a
    // stale render is still the exact class of bug this project has shipped
    // twice already.
    @Test("SettingsViewModel republishes when the Coordinator's own state changes on its own, so Settings never renders stale safety state")
    func republishesOnCoordinatorChange() async {
        let scanner = FakeSettingsScanner()
        scanner.agents = [agent(101)]
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinator = makeCoordinator(scanner: scanner, sudoersFileSource: sudoersFileSource)
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        #expect(viewModel.canUninstall)
        var fired = false
        let cancellable = viewModel.objectWillChange.sink { fired = true }

        // Nothing on `viewModel` itself is touched here -- only `coordinator`,
        // independently, exactly as the poll loop would.
        coordinator.lidProtectionOn = true
        await coordinator.tick()
        #expect(!viewModel.canUninstall, "the override really did just turn on")

        #expect(fired, "SettingsViewModel must republish so a view observing only it still re-renders")
        cancellable.cancel()
    }

    @Test("canUninstall reflects the same safety rule used by uninstall() itself")
    func canUninstallReflectsSafety() async {
        let sudoersFileSourceOff = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinatorOff = makeCoordinator(sudoersFileSource: sudoersFileSourceOff)
        let viewModelOff = SettingsViewModel(
            coordinator: coordinatorOff,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        #expect(viewModelOff.canUninstall)

        let sudoersFileSourceOn = FakeSettingsSudoersFileSource(ruleExists: true)
        let coordinatorOn = await coordinatorWithOverrideOn(sudoersFileSource: sudoersFileSourceOn)
        let viewModelOn = SettingsViewModel(
            coordinator: coordinatorOn,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        #expect(!viewModelOn.canUninstall)
    }
}

@MainActor
@Suite("SettingsViewModel: sudoers install")
struct SettingsViewModelInstallTests {
    @Test("a successful install refreshes the Coordinator's sudoersInstalled")
    func installSucceedsAndRefreshes() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: false)
        let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
        #expect(!coordinator.sudoersInstalled)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.installsInto = sudoersFileSource
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let result = await viewModel.install()

        #expect(result == .succeeded)
        #expect(coordinator.sudoersInstalled)
    }

    @Test("cancelling the install auth prompt leaves protection truthfully not installed")
    func installCancelledLeavesStateTruthful() async {
        let sudoersFileSource = FakeSettingsSudoersFileSource(ruleExists: false)
        let coordinator = makeCoordinator(sudoersFileSource: sudoersFileSource)
        let privileged = FakeSettingsSudoersPrivilegedRunner()
        privileged.result = .cancelled
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            sudoersInstaller: SudoersInstaller(
                username: "alice", privileged: privileged, fileSource: sudoersFileSource),
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let result = await viewModel.install()

        #expect(result == .cancelled)
        #expect(!coordinator.sudoersInstalled)
    }
}

@MainActor
@Suite("SettingsViewModel: allowlist editor (Part C)")
struct SettingsViewModelAllowlistTests {
    @Test("when agents.json is absent, the editor seeds from exportBuiltIn() rather than a blank page")
    func seedsFromExportBuiltInWhenAbsent() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        #expect(viewModel.rulesLoadOutcome == .fileAbsent)
        let expected = try! JSONDecoder().decode(
            [AgentRule].self, from: AgentRulesStore.exportBuiltIn())
        #expect(viewModel.editableRules == expected)
    }

    @Test("when agents.json holds valid user rules, the editor seeds from the merged, effective list")
    func seedsFromMergedRulesWhenLoaded() {
        let data = Data(
            """
            [{ "id": "my-agent", "name": "My Agent", "command": "myagent" }]
            """.utf8)
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource(data: data)),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        #expect(viewModel.rulesLoadOutcome == .loaded(userRuleCount: 1))
        #expect(viewModel.editableRules.contains(.init(id: "my-agent", name: "My Agent", command: "myagent")))
        #expect(viewModel.editableRules.count == AgentRegistry.builtIn.count + 1)
    }

    // Per the brief: "if someone typo'd their JSON, this window is the only
    // place they will ever find out." The outcome must carry the exact
    // reason, not a generic "something went wrong."
    @Test("a malformed agents.json surfaces the failure reason and still falls back to the built-ins intact")
    func surfacesFailureReasonOnMalformedFile() {
        let data = Data("{ this is not valid json".utf8)
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource(data: data)),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        guard case .failed(let reason) = viewModel.rulesLoadOutcome else {
            Issue.record("expected .failed, got \(viewModel.rulesLoadOutcome)")
            return
        }
        #expect(!reason.isEmpty)
        #expect(viewModel.editableRules == AgentRegistry.builtIn)
    }

    @Test("saving persists the edited list to the store")
    func savingPersistsToStore() {
        let source = FakeSettingsAgentRulesFileSource()
        let store = AgentRulesStore(source: source)
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator, rulesStore: store,
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        viewModel.editableRules.append(AgentRule(id: "custom", name: "Custom", command: "custom-cli"))

        let succeeded = viewModel.saveRules()

        #expect(succeeded)
        let reloaded = store.load()
        #expect(reloaded.rules.contains(AgentRule(id: "custom", name: "Custom", command: "custom-cli")))
    }

    // The requirement this whole part exists for: an edit made in this window
    // must reach the running scanner without a relaunch.
    @Test("saving reaches the running scanner via Coordinator.updateAgentRules")
    func savingReachesTheRunningScanner() {
        let scanner = FakeSettingsScanner()
        let coordinator = makeCoordinator(scanner: scanner)
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        viewModel.editableRules.append(AgentRule(id: "custom", name: "Custom", command: "custom-cli"))

        _ = viewModel.saveRules()

        #expect(scanner.updateCallCount == 1)
        #expect(scanner.lastUpdatedRules == viewModel.editableRules)
    }

    @Test("a save failure does not reach the running scanner")
    func saveFailureDoesNotReachScanner() {
        let scanner = FakeSettingsScanner()
        let coordinator = makeCoordinator(scanner: scanner)
        let source = FakeSettingsAgentRulesFileSource()
        source.writeShouldFail = true
        let viewModel = SettingsViewModel(
            coordinator: coordinator, rulesStore: AgentRulesStore(source: source),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        let succeeded = viewModel.saveRules()

        #expect(!succeeded)
        #expect(scanner.updateCallCount == 0)
    }

    @Test("addRule appends a new, editable row")
    func addRuleAppendsARow() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource(data: Data("[]".utf8))),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        let countBefore = viewModel.editableRules.count

        viewModel.addRule()

        #expect(viewModel.editableRules.count == countBefore + 1)
    }

    @Test("removeRule removes exactly the row with the given id")
    func removeRuleRemovesByID() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource(data: Data("[]".utf8))),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        viewModel.addRule()
        let addedID = viewModel.editableRules.last!.id

        viewModel.removeRule(id: addedID)

        #expect(!viewModel.editableRules.contains { $0.id == addedID })
    }

    @Test("removeRule cannot delete a built-in rule -- disabling is the only supported way to suppress one (Finding 2b)")
    func removeRuleCannotDeleteABuiltIn() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        let builtInID = AgentRegistry.builtIn.first!.id
        let countBefore = viewModel.editableRules.count

        viewModel.removeRule(id: builtInID)

        #expect(viewModel.editableRules.count == countBefore, "a built-in row must survive removeRule")
        #expect(viewModel.editableRules.contains { $0.id == builtInID })
    }

    @Test("removing a custom rule still round-trips through save then load -- it does not come back (Finding 2b)")
    func removingACustomRuleRoundTripsThroughSaveAndLoad() {
        let source = FakeSettingsAgentRulesFileSource()
        let store = AgentRulesStore(source: source)
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator, rulesStore: store,
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        viewModel.addRule()
        let addedID = viewModel.editableRules.last!.id
        #expect(viewModel.saveRules())
        #expect(store.load().rules.contains { $0.id == addedID })

        viewModel.removeRule(id: addedID)
        #expect(viewModel.saveRules())

        let reloaded = store.load()
        #expect(
            !reloaded.rules.contains { $0.id == addedID },
            "a removed custom rule must not reappear after save -> load")
    }

    @Test("allRulesDisabled is false while the built-ins are freshly loaded")
    func allRulesDisabledIsFalseInitially() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        #expect(!viewModel.allRulesDisabled)
    }

    @Test("disabling every rule produces a visible allRulesDisabled state, reaches the live scanner honestly, and round-trips through save then load (Finding 2a)")
    func disablingEveryRuleIsVisibleAndRoundTrips() {
        let scanner = FakeSettingsScanner()
        let source = FakeSettingsAgentRulesFileSource()
        let store = AgentRulesStore(source: source)
        let coordinator = makeCoordinator(scanner: scanner)
        let viewModel = SettingsViewModel(
            coordinator: coordinator, rulesStore: store,
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))
        #expect(!viewModel.allRulesDisabled, "built-ins start enabled")

        for index in viewModel.editableRules.indices {
            viewModel.editableRules[index].enabled = false
        }
        #expect(viewModel.allRulesDisabled)

        #expect(viewModel.saveRules())
        #expect(
            scanner.lastUpdatedRules?.allSatisfy { !$0.enabled } == true,
            "the live scanner must actually receive the all-disabled set")

        // Reopen: a fresh load must agree everything is still disabled --
        // not silently resurrect the built-ins as enabled, the way deleting
        // every row used to (Finding 2a).
        let reloaded = store.load()
        #expect(
            reloaded.rules.allSatisfy { !$0.enabled },
            "a fresh load must agree everything is still disabled")
    }
}

@MainActor
@Suite("SettingsViewModel: launch at login (Part D)")
struct SettingsViewModelLaunchAtLoginTests {
    @Test("does not auto-register at init -- default off is a hard requirement")
    func doesNotAutoRegisterAtInit() {
        let manager = FakeSettingsLaunchAtLoginManager(state: .disabled)
        let coordinator = makeCoordinator()
        _ = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: manager)

        #expect(manager.registerCallCount == 0)
    }

    @Test("launchAtLoginIsOn is true for .enabled")
    func isOnForEnabled() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .enabled))

        #expect(viewModel.launchAtLoginIsOn)
    }

    // The requirement named explicitly in the brief: a user who flipped
    // MacAlive off in System Settings behind the app's back must not see a
    // toggle that looks plainly "off" -- that would misreport the OS's block
    // as MacAlive's own default.
    @Test("launchAtLoginIsOn is true for .requiresApproval, not a lying 'off'")
    func isOnForRequiresApproval() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .requiresApproval))

        #expect(viewModel.launchAtLoginIsOn)
        #expect(viewModel.launchAtLoginState == .requiresApproval, "the distinct state must still be visible to the UI")
    }

    @Test("launchAtLoginIsOn is false for .disabled")
    func isOffForDisabled() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .disabled))

        #expect(!viewModel.launchAtLoginIsOn)
    }

    @Test("launchAtLoginIsOn is false for .unavailable")
    func isOffForUnavailable() {
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: FakeSettingsLaunchAtLoginManager(state: .unavailable))

        #expect(!viewModel.launchAtLoginIsOn)
    }

    @Test("turning the toggle on registers and updates state")
    func settingOnRegisters() {
        let manager = FakeSettingsLaunchAtLoginManager(state: .disabled)
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: manager)

        viewModel.setLaunchAtLogin(true)

        #expect(manager.registerCallCount == 1)
        #expect(viewModel.launchAtLoginState == .enabled)
    }

    @Test("turning the toggle off unregisters and updates state")
    func settingOffUnregisters() {
        let manager = FakeSettingsLaunchAtLoginManager(state: .enabled)
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: manager)

        viewModel.setLaunchAtLogin(false)

        #expect(manager.unregisterCallCount == 1)
        #expect(viewModel.launchAtLoginState == .disabled)
    }

    @Test("a failing register() is reported honestly, not silently reflected as enabled")
    func registerFailureIsHonest() {
        let manager = FakeSettingsLaunchAtLoginManager(state: .disabled)
        manager.registerError = FakeSettingsError(message: "boom")
        let coordinator = makeCoordinator()
        let viewModel = SettingsViewModel(
            coordinator: coordinator,
            rulesStore: AgentRulesStore(source: FakeSettingsAgentRulesFileSource()),
            launchAtLoginManager: manager)

        viewModel.setLaunchAtLogin(true)

        #expect(viewModel.launchAtLoginState == .disabled)
        #expect(viewModel.launchAtLoginError != nil)
    }
}
