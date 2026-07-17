import AppKit
import Darwin
import Dispatch
import MacAliveCore

/// Owns the app's lifecycle: constructs the shared `Coordinator` and
/// `SleepOverride`, and is what actually calls launch-time recovery,
/// `applicationWillTerminate`, and the SIGTERM/SIGINT handlers that keep a
/// crash or `kill` from stranding the Mac awake.
///
/// `@NSApplicationDelegateAdaptor`, not the `MenuBarExtra` label's `.task`
/// (the phase-2 workaround): the delegate's `applicationDidFinishLaunching`
/// runs eagerly at process launch, giving phase 4 a real lifecycle hook
/// both for launch recovery (which must run before anything else can call
/// `enable()`) and for `applicationWillTerminate` -- neither of which the
/// label trick could ever provide.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Shared with `coordinator` (passed into its initializer below) so
    /// that releasing it here -- from `applicationWillTerminate` or a
    /// signal handler -- actually undoes what the SAME instance's
    /// `enable()` (called from the coordinator's poll) turned on. Two
    /// separate `SleepOverride` instances would each keep their own,
    /// disagreeing idea of whether the kernel override is currently on.
    private let sleepOverride = SleepOverride()

    /// Read once at startup to seed the scanner -- Task 5c's Settings window
    /// re-reads and re-saves through its own `AgentRulesStore` instance
    /// (both are stateless wrappers over the same `agents.json`, so two
    /// instances agree with each other the same way two `SudoersInstaller`s
    /// do: through the real filesystem).
    private let rulesStore = AgentRulesStore()
    let coordinator: Coordinator

    /// Retained for as long as the app runs -- a `DispatchSourceSignal`
    /// cancels itself once deallocated, which would silently stop
    /// delivering the signal it was installed for.
    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?

    /// Created lazily on the first "Settings…" click and then reused --
    /// see `showSettings()`. Nil until then, never torn down while the app
    /// runs (closing the window hides it; see `SettingsWindowController`'s
    /// own `isReleasedWhenClosed` comment on why).
    private var settingsWindowController: SettingsWindowController?

    override init() {
        // ReloadableProcessScanner, not a bare ProcessScanner: Task 5c's
        // Settings allowlist editor needs to push edits into the running
        // scanner without a relaunch -- see Coordinator.updateAgentRules.
        // Seeded from AgentRulesStore.load() here so a user's saved
        // agents.json rules are already active on the very first scan.
        let scanner = ReloadableProcessScanner(rules: rulesStore.load().rules)
        coordinator = Coordinator(
            scanner: scanner, assertion: PowerAssertion(), sleepOverride: sleepOverride)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        // `coordinator.launch()`, not `.start()`: this must run recovery
        // before the poll loop's first tick gets any chance to call
        // `enable()`. See `Coordinator.launch()`'s own doc comment for why
        // that ordering is structural here, not incidental.
        Task { await coordinator.launch() }
    }

    /// Opens the Settings window, or focuses it if it's already open --
    /// never a second window. See `SettingsWindowController`'s own header
    /// comment for why this is a hand-built `NSWindow` rather than a
    /// SwiftUI `Settings` scene.
    func showSettings() {
        let controller = settingsWindowController ?? SettingsWindowController(coordinator: coordinator)
        settingsWindowController = controller
        controller.show()
    }

    /// The normal-quit path (menu Quit, Dock quit, `osascript ... quit`, a
    /// session logout). Ordinary app code, not a signal handler -- safe to
    /// call `release()` directly and synchronously here.
    ///
    /// Cancels the poll BEFORE releasing: without this, a `tick()` already
    /// in flight on the poll loop could call `enable()` again right after
    /// `release()` just turned the override off, re-enabling it with
    /// nothing left running afterward to ever release it again. This
    /// method can't instead be `await coordinator.stop()` -- there is no
    /// async `NSApplicationDelegate.applicationWillTerminate`, and blocking
    /// synchronously here for a MainActor `Task` to finish would deadlock
    /// this same actor. `coordinator.cancelPoll()` is the synchronous,
    /// non-awaited alternative built for exactly this call site -- see its
    /// own doc comment for the (narrower, but real) guarantee it actually
    /// gives.
    func applicationWillTerminate(_ notification: Notification) {
        coordinator.cancelPoll()
        sleepOverride.release()
    }

    /// Installs SIGTERM/SIGINT handling via `DispatchSourceSignal` rather
    /// than a bare `signal()` C handler. `sleepOverride.release()` spawns
    /// `pmset` through `Process` (posix_spawn, GCD, ARC retain/release,
    /// allocator locks under the hood), none of which is async-signal-safe;
    /// see `SleepOverride.release()`'s own doc comment for exactly why a
    /// real signal handler calling back into that can deadlock the whole
    /// process at the moment it most needs to work.
    /// `DispatchSourceSignal`'s handler runs as an ordinary closure on
    /// `queue`, not in true signal context, so none of that applies here.
    ///
    /// The trap this method exists to avoid: `DispatchSourceSignal` does
    /// NOT replace a signal's default disposition. Without
    /// `signal(sig, SIG_IGN)` first, the process is simply killed by the
    /// kernel's default handling of SIGTERM/SIGINT before the dispatch
    /// handler below ever gets a chance to run -- `SIG_IGN` is what
    /// neutralizes that default so this handler becomes the only thing
    /// left to act on the signal. Verified by hand outside the test suite
    /// (see the phase 4 report) since this can't be exercised through
    /// `swift test` without sending real signals to the test process.
    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm.setEventHandler { [sleepOverride] in
            sleepOverride.release()
            // The default disposition was replaced with SIG_IGN above
            // specifically so this handler would get to run instead of the
            // kernel just killing the process outright -- nothing else is
            // left to actually end it, so this must.
            exit(0)
        }
        sigterm.resume()
        sigtermSource = sigterm

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler { [sleepOverride] in
            sleepOverride.release()
            exit(0)
        }
        sigint.resume()
        sigintSource = sigint
    }
}
