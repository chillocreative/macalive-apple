import ServiceManagement

/// Whether MacAlive is registered to launch at login, as `SMAppService`
/// reports it. Maps `SMAppService.Status`'s four raw cases 1:1, renaming
/// `notRegistered`→`disabled` and `notFound`→`unavailable` so the meaning is
/// explicit rather than borrowing the OS's own vocabulary.
public enum LaunchAtLoginState: Sendable, Equatable {
    /// Registered and will run at the next login.
    case enabled
    /// Not registered. The default, and what `unregister()` produces.
    case disabled
    /// Registered, but macOS is withholding it until the user approves it in
    /// System Settings > General > Login Items. This is reached two ways:
    /// right after a fresh `register()`, before first approval, and — the
    /// one the UI most needs to get right — when a user who previously
    /// approved it later flips the toggle off in System Settings.
    /// `SMAppService` does not report that second case as `.disabled`; the
    /// service is still registered, just unapproved. Showing a plain "off"
    /// toggle here would be a lie: MacAlive did not turn itself off, the OS
    /// is blocking it, and the fix is in System Settings, not this app.
    case requiresApproval
    /// `SMAppService` could not resolve the service at all (`.notFound`), or
    /// returned a status this code does not recognise. Deliberately not the
    /// same value as `.disabled`: that case means "the user chose off", this
    /// one means "something is wrong."
    case unavailable

    /// Pure mapping from the OS type, so it is testable without `SMAppService`.
    public init(status: SMAppService.Status) {
        switch status {
        case .notRegistered: self = .disabled
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .unavailable
        @unknown default: self = .unavailable
        }
    }
}

/// Lets Settings be tested without touching the real login-item database.
/// Mirrors `PowerSourceMonitoring`'s shape (see `Power/PowerSource.swift`):
/// same "protocol + live wrapper + pure mapping" split.
public protocol LaunchAtLoginManaging: AnyObject {
    /// Current state, read fresh from the OS on every access. There is no
    /// push notification for a user flipping this in System Settings, so a
    /// caller that wants up-to-date UI must re-read rather than cache.
    var state: LaunchAtLoginState { get }

    /// Registers MacAlive as a login item. Throws rather than silently
    /// no-op'ing on failure, so the caller can tell "on", "off", and "we
    /// tried and it didn't work" apart instead of just guessing from `state`
    /// afterward.
    func register() throws

    /// Unregisters MacAlive as a login item.
    func unregister() throws
}

/// Thin wrapper over `SMAppService.mainApp`. Verified by hand, not unit
/// tested, per project convention for OS wrappers (see
/// `LivePowerSourceMonitor`).
///
/// `SMAppService.mainApp` registers the running app bundle itself and needs
/// no entitlement — that's distinct from the login-item-*helper*-app and
/// SMLoginItemSetEnabled-style APIs, which do. If a future change to this
/// file starts requiring an entitlement, that's a sign it's calling the
/// wrong API, not a missing Info.plist entry.
///
/// MacAlive never registers itself: nothing in this type's `init` calls
/// `register()`. That omission is the "default off" requirement — the user
/// must opt in via Settings (Task 5c) — not an oversight.
///
/// Dev-build note: `swift run`/`swift test` launch from `.build/...`, not
/// from an installed `/Applications` bundle. `SMAppService.register()` from
/// a `.build` path is expected to either fail outright or register a login
/// item pointed at a path that stops existing the next time `.build` is
/// cleaned. A failure seen only from a dev build is not evidence this code
/// is wrong; verify against a Release build actually installed in
/// `/Applications`.
public final class LiveLaunchAtLoginManager: LaunchAtLoginManaging {
    public init() {}

    public var state: LaunchAtLoginState {
        LaunchAtLoginState(status: SMAppService.mainApp.status)
    }

    public func register() throws {
        try SMAppService.mainApp.register()
    }

    public func unregister() throws {
        try SMAppService.mainApp.unregister()
    }
}
