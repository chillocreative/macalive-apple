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

    /// Whether the sudoers rule `SudoersInstaller` needs is currently on
    /// disk. Only re-checked by `refreshSudoersInstalled()` and at init --
    /// deliberately NOT part of the 5s `tick()` poll. This only ever changes
    /// in response to an explicit install/remove action, so stat-ing it on
    /// a timer would be exactly the always-on polling this project has
    /// avoided since phase 1 for everything else.
    @Published public private(set) var sudoersInstalled: Bool

    /// What `SleepOverride.status` actually is, refreshed every time
    /// `apply()` calls `enable()`/`disable()` and again by `stop()`. Exists
    /// alongside `decision` (rather than folded into it) because `decision`
    /// is SleepPolicy's pure statement of what SHOULD be held, and must stay
    /// that regardless of whether the privileged command underneath it
    /// actually succeeded. A `decision` of `.assertionPlusOverride` paired
    /// with `overrideStatus != .on` is precisely the case the UI must catch
    /// -- see MenuBarView, which reads both rather than trusting `decision`
    /// alone to mean the user has lid-close protection.
    @Published public private(set) var overrideStatus: SleepOverrideStatus = .off

    private let scanner: any ProcessScanning
    private let assertion: any SleepAsserting
    private let powerMonitor: any PowerSourceMonitoring
    private let sessionScanner: ClaudeSessionScanner
    private let sleepOverride: SleepOverride
    private let sudoersInstaller: SudoersInstaller
    private var pollTask: Task<Void, Never>?
    /// Guards against a second `setLidProtectionOn(true)` call spawning a
    /// second `SudoersInstaller.install()` -- and therefore a second
    /// administrator-privileges dialog -- while one is already in flight.
    /// Without this, a user re-tapping the toggle while the first `osascript`
    /// prompt is still up (it visually reads as "off" the whole time the
    /// install is pending, since `lidProtectionOn` isn't set until it
    /// resolves) would stack a second dialog on top of the first.
    private var isInstallingSudoers = false

    /// Set for the duration of `SettingsViewModel.uninstall()`'s own
    /// `installer.remove()` await -- which can sit open for up to a minute
    /// behind the `osascript` administrator-privileges prompt, with the
    /// poll loop free to keep running the whole time. Without this,
    /// `SettingsViewModel.uninstall()`'s own pre-await `canUninstall` check
    /// (necessarily a snapshot, not something that can be re-verified
    /// mid-`await`) is a TOCTOU: the user can flip lid-close protection on
    /// via the menu bar while the prompt is up, a `tick()` lands, `apply()`
    /// decides `.assertionPlusOverride`, and `enable()` writes the marker
    /// and sets `disablesleep 1` -- all before the prompt resolves and the
    /// sudoers rule (the only thing that can ever turn that back off) is
    /// removed out from under it. That is precisely the stranding this
    /// whole file exists to prevent, and it is Uninstall itself, not a
    /// crash, that would have caused it. `apply()` checks this flag right
    /// before calling `enable()` (see there) so a decision that wants the
    /// override held is simply not acted on while it's set; `overrideStatus`
    /// is still read back honestly afterward, so the UI shows the truth
    /// (override wanted but not actually on) rather than a stale `.on`.
    private var isUninstalling = false

    /// Marks the start of an in-flight `SettingsViewModel.uninstall()`
    /// removal -- see `isUninstalling`'s own doc comment. Called by
    /// `SettingsViewModel.uninstall()` before its `await` begins and
    /// cleared via `endUninstall()` once that await returns, success or
    /// failure alike.
    public func beginUninstall() {
        isUninstalling = true
    }

    /// Pairs with `beginUninstall()`. Always called, via `defer`, regardless
    /// of how `uninstall()`'s privileged call resolved.
    public func endUninstall() {
        isUninstalling = false
    }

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
        sessionScanner: ClaudeSessionScanner = ClaudeSessionScanner(),
        sleepOverride: SleepOverride = SleepOverride(),
        sudoersInstaller: SudoersInstaller = SudoersInstaller()
    ) {
        self.scanner = scanner
        self.assertion = assertion
        self.powerMonitor = powerMonitor
        self.sessionScanner = sessionScanner
        self.sleepOverride = sleepOverride
        self.sudoersInstaller = sudoersInstaller
        // Read once at construction, not on every poll -- see this
        // property's own doc comment for why.
        self.sudoersInstalled = sudoersInstaller.isInstalled()
        self.powerSource = powerMonitor.current

        // The OS (or the fake, in tests) pushes changes; this is not polled,
        // matching PowerSourceMonitoring's own doc comment on why it's
        // event-driven. `self` is fully initialized by this point, so the
        // weak capture below is safe.
        self.powerMonitor.onChange { [weak self] newSource in
            self?.powerSource = newSource
        }
    }

    /// Recovers a stranded override left by a previous run's unclean exit
    /// (crash, force-quit, `kill -9`), then starts the poll loop. Callers
    /// (`AppDelegate.applicationDidFinishLaunching`) must call this exactly
    /// once, at process launch -- never call this again after a `stop()`
    /// within the same run; that would incorrectly undo an override THIS
    /// process itself just turned on, because `recoverIfNeeded()` cannot
    /// distinguish "stranded by a previous run" from "on right now, on
    /// purpose" (see `start()`, which is what an in-process restart should
    /// call instead).
    ///
    /// Recovery must complete before anything in this process can call
    /// `sleepOverride.enable()`. Calling it here as a plain, non-`async`
    /// statement ahead of `await start(...)` guarantees that ordering
    /// structurally: `recoverIfNeeded()` runs synchronously to completion
    /// (it holds `SleepOverride`'s own lock and touches only the filesystem
    /// and, at most, one `pmset` invocation) before `start()`'s body -- and
    /// therefore the poll loop that could call `enable()` -- ever begins.
    ///
    /// Load-bearing and easy to miss: `sleepOverride.recoverIfNeeded()` is a
    /// genuinely *blocking* call on the `@MainActor` -- it bottoms out in
    /// `LivePMSetRunner.run()`'s `Process.waitUntilExit()`, which can stall
    /// the main actor (and with it, all of `MacAlive`'s UI) for however long
    /// `pmset` takes. That hitch is exactly what makes the window between
    /// "process launched" and "the first `tick()` has run" structurally
    /// unreachable: nothing else on the main actor -- including a user
    /// opening Settings and reading `canUninstall` -- can interleave with
    /// this call, so recovery is always fully resolved (`overrideStatus`
    /// already set below) before anything downstream can act on stale
    /// state. A future change that "fixes" this hitch by detaching
    /// `recoverIfNeeded()` off the main actor (e.g. wrapping it in
    /// `Task.detached`) would silently reopen that window: `launch()` could
    /// then return, or `canUninstall` could be read, before recovery has
    /// actually finished. Don't do that without re-deriving this guarantee
    /// some other way first.
    public func launch(interval: Duration = .seconds(5)) async {
        sleepOverride.recoverIfNeeded()
        // Read back immediately rather than waiting for the first tick's
        // own apply() to do it: a failed recovery means the Mac may
        // already be unable to sleep, right now, and the UI must not go on
        // showing a stale `.off` for however long it takes the poll's
        // first iteration to run (up to `interval`, 5s in production).
        overrideStatus = sleepOverride.status
        await start(interval: interval)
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

    /// Cancels the poll loop without waiting for an in-flight `tick()` to
    /// finish -- unlike `stop()`, which awaits it (see `stop()`'s own doc
    /// comment for why that await matters there). Exists for
    /// `AppDelegate.applicationWillTerminate`, an ordinary (non-`async`)
    /// `NSApplicationDelegate` method that cannot safely await a
    /// MainActor `Task` itself: blocking that call synchronously while
    /// already on the MainActor would deadlock, since the awaited work
    /// needs this same actor free to run.
    ///
    /// Calling this immediately before `sleepOverride.release()` is what
    /// keeps a stray `tick()` from calling `enable()` again right after
    /// `release()` just turned the override off: once cancelled, the poll
    /// loop will not schedule another `tick()`. This does not fully close
    /// the race -- a `tick()` already past its decision check when this
    /// runs is not preempted and can still complete its own `enable()`
    /// call afterward -- but the marker-first ordering in `enable()`
    /// keeps that recoverable rather than catastrophic, and this at least
    /// closes the window for every *subsequent* tick.
    public func cancelPoll() {
        pollTask?.cancel()
        pollTask = nil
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
        // Mirrors the assertion release right above: whatever the override
        // was doing, it must not outlive a stopped coordinator either.
        sleepOverride.release()
        overrideStatus = sleepOverride.status
        decision = .idle
        // Otherwise the menu would keep listing agents/sessions from the
        // last poll even though nothing is being scanned anymore.
        agents = []
        sessions = []
    }

    /// Called by the UI toggle. Turning protection on when sudoers isn't
    /// installed offers the one-time install prompt (a single `osascript`
    /// administrator-privileges dialog, via `SudoersInstaller.install()`);
    /// the user cancelling that is a normal outcome, the same as dismissing
    /// any other macOS auth prompt -- `lidProtectionOn` is left off rather
    /// than the toggle silently reporting success for something that never
    /// actually happened. Turning protection off never needs a privileged
    /// operation, so it always takes effect immediately.
    public func setLidProtectionOn(_ on: Bool) async {
        guard on else {
            lidProtectionOn = false
            return
        }
        if !sudoersInstalled {
            // Refuse to stack a second install prompt on top of one
            // already in flight -- see `isInstallingSudoers`'s own doc
            // comment. The in-flight call is the one that will eventually
            // set `lidProtectionOn` once it resolves; this one has nothing
            // useful left to do.
            guard !isInstallingSudoers else { return }
            isInstallingSudoers = true
            defer { isInstallingSudoers = false }
            // `install()` shells out to `osascript` and blocks on the auth
            // prompt -- run it off the main actor so the menu stays
            // responsive while it's up, same as scanning does in `tick()`.
            let installer = sudoersInstaller
            _ = await Task.detached(priority: .userInitiated) { installer.install() }.value
            refreshSudoersInstalled()
        }
        // Only actually on if sudoers is confirmed installed -- covers both
        // "already was" and "the install above just succeeded"; a
        // cancelled or failed install leaves `sudoersInstalled` false here,
        // so this correctly leaves protection off too.
        lidProtectionOn = sudoersInstalled
    }

    /// Re-reads whether the sudoers rule is on disk. Called after an
    /// install/remove flow completes -- deliberately not part of `tick()`'s
    /// poll; see `sudoersInstalled`'s own doc comment for why.
    public func refreshSudoersInstalled() {
        sudoersInstalled = sudoersInstaller.isInstalled()
    }

    /// Lets Task 5c's Settings allowlist editor reach the running scanner
    /// without a relaunch. Only takes effect if `scanner` happens to
    /// implement `AgentRuleUpdating` -- true for `ReloadableProcessScanner`,
    /// the type `AppDelegate` actually constructs, and silently a no-op for
    /// a bare `ProcessScanner` or a test's fake scanner that doesn't, rather
    /// than crashing on a capability a caller doesn't have.
    public func updateAgentRules(_ rules: [AgentRule]) {
        (scanner as? AgentRuleUpdating)?.updateRules(rules)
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
        await apply(agents: await scannedAgents, sessions: await scannedSessions)
    }

    private func apply(agents: [DetectedAgent], sessions: [ClaudeSession]) async {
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

        // Mirrors the assertion handling immediately above: only
        // `.assertionPlusOverride` holds the override; every other decision
        // -- including `.needsSudoers`, which still holds the assertion --
        // takes the `disable()` branch below instead. `.needsSudoers` must
        // never reach `enable()`: sudoers isn't installed, so the
        // privileged command would just fail. `disable()` is still called
        // in that branch (matching `assertion.release()` above), but it is
        // a safe no-op whenever the override is already `.off`, and only
        // actually invokes `pmset` if this instance still believes it's on
        // from an earlier tick -- e.g. the rule was removed out from under
        // an already-enabled override.
        //
        // Both branches run the actual call off the MainActor: `enable()`/
        // `disable()` bottom out in `LivePMSetRunner.run()`, which spawns
        // `sudo` and blocks on `waitUntilExit()` -- exactly the blocking
        // work `scanner.scan()`/`sessionScanner.scan()` above are already
        // kept off this actor for. `sleepOverride` is `@unchecked Sendable`
        // by its own design (see its class doc comment), so capturing it in
        // a detached task is legitimate, not a workaround.
        let sleepOverride = self.sleepOverride
        if decision.holdsOverride {
            // Deliberately asymmetric with `disable()` below: once
            // `enable()` has already failed this session (`.failed`),
            // retrying it every 5s forever would repeat the identical
            // blocking spawn with nothing having changed -- see Finding 3.
            // This does not apply to `.stranded`, which is never produced
            // by this session's own failed `enable()` call and represents
            // a DIFFERENT situation this method should still try to fix
            // (a previous run's leftover state) -- nor does it apply to
            // `disable()`, which must keep retrying so a `.stranded`
            // override left by a failed `recoverIfNeeded()` can still heal
            // itself once the underlying problem (e.g. a missing sudoers
            // rule) is fixed, without requiring a relaunch.
            if sleepOverride.status != .failed && !isUninstalling {
                _ = await Task.detached(priority: .utility) { sleepOverride.enable() }.value
            }
        } else {
            _ = await Task.detached(priority: .utility) { sleepOverride.disable() }.value
        }
        // Read back the override's own bookkeeping rather than trusting
        // holdsOverride alone -- if enable() failed, `status` is `.failed`,
        // and this is how the UI finds out instead of the (unchanged)
        // `decision` alone implying protection that was never actually
        // achieved.
        overrideStatus = sleepOverride.status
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
