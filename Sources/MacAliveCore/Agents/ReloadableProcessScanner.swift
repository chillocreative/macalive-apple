import Foundation

/// Lets a running `Coordinator` pick up allowlist edits without a relaunch.
/// `Coordinator.updateAgentRules` looks for this capability on whatever
/// `scanner` it was constructed with -- see that method's own doc comment.
/// A plain `ProcessScanner` or a test's fake scanner simply doesn't conform,
/// which is intentional: not every scanner needs to be reloadable.
public protocol AgentRuleUpdating: AnyObject, Sendable {
    func updateRules(_ rules: [AgentRule])
}

/// The live scanner `AppDelegate` constructs, wrapping `ProcessScanner`
/// behind a lock so Task 5c's Settings allowlist editor can swap in a
/// freshly-saved rule set while `Coordinator`'s poll loop keeps calling
/// `scan()` from whatever `Task.detached` thread it happens to run on -- see
/// `ProcessScanner.scan()`'s own doc comment on why that's off the main
/// actor.
///
/// `ProcessScanner` itself stays untouched: its `registry` is a `let`, by
/// original design. This wraps a fresh `ProcessScanner` instance on every
/// update rather than trying to mutate one in place.
public final class ReloadableProcessScanner: ProcessScanning, AgentRuleUpdating, @unchecked Sendable
{
    /// Guards `_scanner` -- the only mutable state here. `scan()` is called
    /// from a background `Task.detached` (see `Coordinator.tick()`) while
    /// `updateRules()` is called from the Settings window on the main actor,
    /// so these two must be genuinely thread-safe with respect to each
    /// other, matching `SleepOverride`'s own `@unchecked Sendable` reasoning.
    private let lock = NSLock()
    private var _scanner: ProcessScanner
    private let source: any ProcessSource
    private let uid: uid_t
    private let selfPID: pid_t

    public init(
        rules: [AgentRule] = AgentRegistry.builtIn,
        source: any ProcessSource = DarwinProcessSource(),
        uid: uid_t = getuid(),
        selfPID: pid_t = getpid()
    ) {
        self.source = source
        self.uid = uid
        self.selfPID = selfPID
        self._scanner = ProcessScanner(
            registry: AgentRegistry(rules: rules), source: source, uid: uid, selfPID: selfPID)
    }

    public func scan() -> [DetectedAgent] {
        lock.withLock { _scanner }.scan()
    }

    public func updateRules(_ rules: [AgentRule]) {
        let updated = ProcessScanner(
            registry: AgentRegistry(rules: rules), source: source, uid: uid, selfPID: selfPID)
        lock.withLock { _scanner = updated }
    }
}
