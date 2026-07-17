import Combine
import Foundation

/// The testable logic behind the Settings window (Task 5c). `SettingsView`
/// in the `MacAlive` app target is left as a thin binding to this -- the
/// `MacAlive` target has no test target, which is exactly how two UI bugs
/// already shipped past a green suite (see `SleepStatusText.swift`'s own
/// doc comment). Everything here is plain Swift over injected protocols, so
/// it can be driven by fakes with no real window, no real `/etc`, and no
/// real login-item database -- see `SettingsViewModelTests.swift`.
@MainActor
public final class SettingsViewModel: ObservableObject {
    /// Outcome of the most recent uninstall attempt. Kept for the UI to
    /// display; callers checking whether uninstall is currently *possible*
    /// should read `canUninstall` instead.
    public enum UninstallOutcome: Equatable, Sendable {
        case succeeded
        /// The user dismissed the administrator-privileges prompt -- a
        /// normal outcome, not an error. See `uninstall()`'s own doc comment.
        case cancelled
        case failed
        /// Refused before ever reaching the privileged runner: see
        /// `canUninstall`.
        case refusedOverrideActive
    }

    private let coordinator: Coordinator
    private let sudoersInstaller: SudoersInstaller
    private let rulesStore: AgentRulesStore
    private let launchAtLoginManager: any LaunchAtLoginManaging

    @Published public private(set) var lastUninstallOutcome: UninstallOutcome?
    @Published public private(set) var lastInstallResult: SudoersOperationResult?

    /// The full effective rule set -- built-ins plus any user overrides and
    /// additions, exactly what Settings shows and what `saveRules()` writes
    /// back. Directly mutable (not `private(set)`) so the SwiftUI view can
    /// bind `$viewModel.editableRules[index]` straight to a row's fields
    /// (name, command, enabled, ...) without a method per field.
    @Published public var editableRules: [AgentRule] = []
    @Published public private(set) var rulesLoadOutcome: AgentRulesLoadOutcome = .fileAbsent
    @Published public private(set) var lastSaveSucceeded: Bool?

    @Published public private(set) var launchAtLoginState: LaunchAtLoginState = .disabled
    @Published public private(set) var launchAtLoginError: String?

    /// Keeps the `objectWillChange` forwarding subscription below alive for
    /// this instance's lifetime.
    private var cancellables: Set<AnyCancellable> = []

    public init(
        coordinator: Coordinator,
        sudoersInstaller: SudoersInstaller = SudoersInstaller(),
        rulesStore: AgentRulesStore = AgentRulesStore(),
        launchAtLoginManager: any LaunchAtLoginManaging = LiveLaunchAtLoginManager()
    ) {
        self.coordinator = coordinator
        self.sudoersInstaller = sudoersInstaller
        self.rulesStore = rulesStore
        self.launchAtLoginManager = launchAtLoginManager
        reloadRules()
        // Reads state; never registers -- default off is `LaunchAtLoginManaging`'s
        // own contract (see `LiveLaunchAtLoginManager`'s doc comment), and this
        // must not weaken that by calling register() here.
        refreshLaunchAtLoginState()

        // `canUninstall`/`sudoersInstalled` read straight through to
        // `coordinator`'s own `@Published` properties rather than caching a
        // copy -- deliberately, so they're never stale relative to it. But a
        // `SettingsView` that only observes THIS object (not `coordinator`
        // separately -- there's no reason it should have to) would then only
        // re-render when one of ITS OWN `@Published` properties changed, not
        // when `coordinator.overrideStatus` changes on its own (e.g. the poll
        // loop turning the override on while Settings is already open). That
        // is a stale-UI bug, the exact class this project has already
        // shipped twice (see this file's header comment) -- forwarding
        // `coordinator`'s own `objectWillChange` here is what closes it. The
        // safety guard inside `uninstall()` checks `canUninstall` (and
        // `coordinator.lidProtectionOn`) exactly ONCE, before the `await` on
        // the removal prompt begins -- it does NOT re-check "fresh"
        // throughout that await, which can sit open for up to a minute.
        // That gap is real, not merely theoretical: closing it is what
        // `Coordinator.isUninstalling` (set for the whole span of
        // `uninstall()`'s own await) exists for -- see its own doc comment
        // for the exact scenario. This `objectWillChange` forwarding here is
        // about correct rendering while that window is open; it is not what
        // makes the window safe.
        coordinator.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Part B: sudoers install / uninstall

    public var sudoersInstalled: Bool { coordinator.sudoersInstalled }

    /// Re-reads whether the sudoers rule is on disk, straight through to
    /// `Coordinator.refreshSudoersInstalled()`. `sudoersInstalled` above is
    /// otherwise only ever refreshed at construction and after an
    /// install/remove flow this same window ran itself -- so a rule removed
    /// by hand (`rm /etc/sudoers.d/macalive`) outside the app, or a Settings
    /// window that was already open when that happened, would keep claiming
    /// the rule is installed indefinitely (Finding 3).
    /// `SettingsWindowController.show()` calls this every time the window
    /// is (re)shown, not only the first time it's created.
    public func refreshSudoersInstalled() {
        coordinator.refreshSudoersInstalled()
    }

    /// Whether Uninstall may run right now. Only `true` when the override is
    /// confirmed `.off`.
    ///
    /// The brief asks that Uninstall refuse "while the override marker
    /// exists or `SleepOverrideStatus` is `.on`/`.stranded`." Those two
    /// checks are not actually independent: `SleepOverride.enable()`'s own
    /// failure path deliberately LEAVES the marker on disk when a `pmset`
    /// call fails ("Leave the marker rather than removing it," its own doc
    /// comment says why) -- so a `.failed` status can *also* mean the marker
    /// is still present, not only `.on`/`.stranded`. `SleepOverride` exposes
    /// no way to query the marker independent of `status`, and this task
    /// must not modify `SleepOverride` to add one. Refusing on anything
    /// other than the confirmed-safe `.off` is therefore the conservative,
    /// honest choice available with the existing API: it is a superset of
    /// exactly what the brief requires, never a subset, and it costs nothing
    /// real -- `.failed` already means "this process cannot currently vouch
    /// for the override," which is reason enough to make the user resolve
    /// that before taking away the only tool that can.
    public var canUninstall: Bool { coordinator.overrideStatus == .off }

    /// Explains why `canUninstall` is currently `false`, or `nil` when it's
    /// `true`. Thin binding over `SleepOverrideStatus.uninstallRefusalReason`.
    public var uninstallRefusalReason: String? {
        coordinator.overrideStatus.uninstallRefusalReason
    }

    /// Installs the sudoers rule (Part B: "let the user install it from here
    /// too", not only via the menu's lid-close toggle). Runs the blocking
    /// `osascript` auth prompt off the main actor, mirroring
    /// `Coordinator.setLidProtectionOn`'s own reasoning for doing the same.
    @discardableResult
    public func install() async -> SudoersOperationResult {
        let installer = sudoersInstaller
        let result = await Task.detached(priority: .userInitiated) { installer.install() }.value
        if result == .succeeded {
            coordinator.refreshSudoersInstalled()
        }
        lastInstallResult = result
        return result
    }

    /// Removes the sudoers rule -- refusing outright while `canUninstall` is
    /// `false` (see that property's doc comment for why) OR while
    /// `coordinator.lidProtectionOn` is true. That second check is not
    /// redundant with `canUninstall`: `lidProtectionOn` can flip true (the
    /// user toggling it from the menu bar) before `overrideStatus` has
    /// caught up to reflect it -- `overrideStatus` only updates once a
    /// `tick()` actually runs `apply()`. Refusing on either is the
    /// conservative, honest read of "is it safe to take away the only tool
    /// that can turn this back off," matching the same reasoning
    /// `canUninstall`'s own doc comment gives for refusing on more than the
    /// bare minimum.
    ///
    /// Passing that guard is still only a snapshot, not a guarantee that
    /// stays true for the several-second-to-a-minute `await` below (the
    /// `osascript` administrator-privileges prompt can sit open that long,
    /// with the poll loop free to run the whole time) -- so this also calls
    /// `coordinator.beginUninstall()`/`endUninstall()` around that await.
    /// See `Coordinator.isUninstalling`'s own doc comment for the exact
    /// stranding scenario that closes.
    ///
    /// A successful removal calls `coordinator.refreshSudoersInstalled()` so
    /// `decision` stops claiming a permission that no longer exists -- the
    /// one thing this app exists not to do. That refresh happens for EVERY
    /// outcome, not only `.succeeded`: a `.cancelled` or `.failed` result
    /// might still coincide with the rule having changed underneath this
    /// process (e.g. removed by hand around the same time), and there is no
    /// reason `decision` should ever trust a value this stale when
    /// re-reading it costs nothing (Finding 3). The user cancelling the
    /// administrator prompt is reported as `.cancelled`, not `.failed`: a
    /// normal outcome, not an error to nag about further.
    @discardableResult
    public func uninstall() async -> UninstallOutcome {
        guard canUninstall, !coordinator.lidProtectionOn else {
            lastUninstallOutcome = .refusedOverrideActive
            return .refusedOverrideActive
        }

        coordinator.beginUninstall()
        defer { coordinator.endUninstall() }

        let installer = sudoersInstaller
        let result = await Task.detached(priority: .userInitiated) { installer.remove() }.value
        let outcome: UninstallOutcome
        switch result {
        case .succeeded:
            outcome = .succeeded
        case .cancelled:
            outcome = .cancelled
        case .failed, .unsafeUsername:
            // remove() never actually produces .unsafeUsername (only
            // install() checks isSafeUsername), but the switch must stay
            // exhaustive against SudoersOperationResult's full case set.
            outcome = .failed
        }
        // Every outcome, not just .succeeded -- see this method's own doc
        // comment (Finding 3).
        coordinator.refreshSudoersInstalled()
        lastUninstallOutcome = outcome
        return outcome
    }

    // MARK: - Part C: the allowlist editor

    /// Re-reads `agents.json` and repopulates `editableRules`.
    ///
    /// When the file is absent, seeds from `AgentRulesStore.exportBuiltIn()`
    /// rather than an empty list -- exactly what that function exists for
    /// (see its own doc comment): a user opening this editor for the first
    /// time gets a correct, complete example instead of a blank page. When
    /// the file is present (loaded or failed), `result.rules` is already the
    /// right starting point: the merged effective set on success, or the
    /// built-ins intact on failure -- `AgentRulesStore.load()`'s own
    /// fallback guarantee.
    public func reloadRules() {
        let result = rulesStore.load()
        rulesLoadOutcome = result.outcome
        editableRules = result.outcome == .fileAbsent ? Self.exportedBuiltInRules() : result.rules
    }

    /// Saves the full edited rule list and, on success, pushes it to the
    /// running scanner via `Coordinator.updateAgentRules` -- see that
    /// method's own doc comment for how that reaches
    /// `ReloadableProcessScanner` without a relaunch. Deliberately saves
    /// `editableRules` as a whole (not a diff against the built-ins):
    /// `AgentRulesStore.layer()` is idempotent over a rule whose id and
    /// fields already match a built-in, so writing the full set back is
    /// correct, just more verbose on disk than a minimal diff -- and it
    /// avoids the bug class a hand-rolled diff invites (silently losing an
    /// edit that happens to match a built-in's original values).
    @discardableResult
    public func saveRules() -> Bool {
        let succeeded = rulesStore.save(editableRules)
        lastSaveSucceeded = succeeded
        if succeeded {
            coordinator.updateAgentRules(editableRules)
        }
        return succeeded
    }

    /// Appends a blank, immediately-editable row. The user fills in name and
    /// command via the row's own text fields (bound directly to
    /// `editableRules[index]`, per `editableRules`' own doc comment) --
    /// nothing here validates the content up front; an incomplete or
    /// duplicate-id row simply won't match anything useful once saved,
    /// which is self-correcting rather than something this method needs to
    /// police.
    public func addRule() {
        editableRules.append(
            AgentRule(id: UUID().uuidString, name: "New Rule", command: "", enabled: true))
    }

    /// Removes the row with the given `id` -- but never a built-in one.
    /// `AgentRulesStore.layer()` has no way to represent "the user asked to
    /// delete this built-in": a deleted row is simply absent from what
    /// `saveRules()` writes, which is indistinguishable on disk from "the
    /// user's file never mentioned this id at all," and `layer()` treats
    /// both identically by re-adding the built-in from
    /// `AgentRegistry.builtIn` on the very next `load()`. Silently
    /// undoing a deletion the user just made and saved is exactly the kind
    /// of live/persisted disagreement Finding 2(b) is about, so this method
    /// simply refuses to act on a built-in id (a no-op, mirroring how a
    /// capability that isn't available is usually just not offered) rather
    /// than accept an edit it cannot actually make stick. Disabling a
    /// built-in row's own toggle -- which saves and reloads its `enabled`
    /// value honestly, unlike a deletion -- is the supported way to
    /// suppress one; `SettingsView` also hides the Remove button for
    /// built-in rows so this is not offered in the UI either, not merely
    /// refused quietly if attempted. A non-built-in (user-added) row has no
    /// such ambiguity: its absence from the saved file really does mean
    /// gone, so removal there works exactly as before.
    public func removeRule(id: String) {
        guard !Self.builtInRuleIDs.contains(id) else { return }
        editableRules.removeAll { $0.id == id }
    }

    /// Whether every rule currently in `editableRules` is disabled --
    /// Finding 2(a)'s "the user must be able to tell 'I turned everything
    /// off' apart from 'MacAlive is broken'." Because `removeRule` can no
    /// longer delete a built-in (see its own doc comment), the only way to
    /// reach a state where nothing will ever be detected is to disable
    /// every row -- which, unlike a deletion, saves and reloads honestly
    /// (every rule's own `enabled: false` round-trips through
    /// `AgentRulesStore` intact), so this is a real, self-consistent state
    /// rather than one that would silently disagree with what's on disk.
    /// `SettingsView` shows this as an explicit warning rather than leaving
    /// it looking identical to "everything is fine."
    public var allRulesDisabled: Bool {
        !editableRules.contains { $0.enabled }
    }

    /// The ids of `AgentRegistry.builtIn`, used to keep `removeRule` from
    /// ever deleting one -- see that method's own doc comment.
    private static let builtInRuleIDs: Set<String> = Set(AgentRegistry.builtIn.map(\.id))

    private static func exportedBuiltInRules() -> [AgentRule] {
        // AgentRulesStoreExportTests's own round-trip guarantee is what
        // makes this equivalent to AgentRegistry.builtIn -- decoding here
        // anyway (rather than just returning that constant) is what
        // actually exercises exportBuiltIn(), per the brief's "use it."
        guard let data = try? AgentRulesStore.exportBuiltIn(),
            let decoded = try? JSONDecoder().decode([AgentRule].self, from: data)
        else {
            return AgentRegistry.builtIn
        }
        return decoded
    }

    // MARK: - Part D: launch at login

    /// Re-reads the OS's login-item state. There is no push notification for
    /// a user flipping this in System Settings (see
    /// `LaunchAtLoginManaging.state`'s own doc comment), so the Settings
    /// window should call this whenever it becomes visible again, not only
    /// at construction.
    public func refreshLaunchAtLoginState() {
        launchAtLoginState = launchAtLoginManager.state
    }

    /// Whether the toggle should render as on. `true` for BOTH `.enabled`
    /// and `.requiresApproval` -- per the brief, `.requiresApproval` (the
    /// user switched MacAlive off in System Settings behind the app's back)
    /// "must render as something true," because the user's own choice here
    /// genuinely still is "on"; the OS, not this app, is what's withholding
    /// it. A plain "off" toggle would misreport the OS's block as MacAlive
    /// having silently reset the user's preference.
    public var launchAtLoginIsOn: Bool {
        switch launchAtLoginState {
        case .enabled, .requiresApproval: return true
        case .disabled, .unavailable: return false
        }
    }

    /// Registers or unregisters MacAlive as a login item. A failure is
    /// surfaced via `launchAtLoginError` rather than silently leaving
    /// `launchAtLoginState` claiming the toggle took effect -- mirroring
    /// `LaunchAtLoginManaging.register()`/`unregister()`'s own doc comment on
    /// why they throw instead of no-op'ing.
    public func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try launchAtLoginManager.register()
            } else {
                try launchAtLoginManager.unregister()
            }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = String(describing: error)
        }
        refreshLaunchAtLoginState()
    }
}
