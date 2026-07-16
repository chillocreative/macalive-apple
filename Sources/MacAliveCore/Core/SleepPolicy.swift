/// What MacAlive should be doing right now, and by which mechanism.
///
/// The distinction matters to the user: an assertion cannot survive a lid close,
/// only the pmset override can. The menu bar names the active mechanism rather
/// than claiming a vague "awake".
public enum SleepDecision: String, Equatable, Sendable {
    /// Nothing to protect; hold nothing.
    case idle
    /// An agent is running; a power assertion is enough for what the user asked for.
    case assertionOnly
    /// An agent is running and lid-close protection is armed and possible.
    case assertionPlusOverride
    /// Lid-close protection was asked for but sudoers is missing. The assertion is
    /// still held, so this degrades rather than failing outright.
    case needsSudoers

    public var holdsAssertion: Bool { self != .idle }

    /// Only this decision touches `pmset disablesleep`, the one mechanism that
    /// outlives a crash and so must never be entered by accident.
    public var holdsOverride: Bool { self == .assertionPlusOverride }
}

/// The policy engine: pure, no I/O, total over its inputs.
public enum SleepPolicy {
    public static func decide(
        agentsRunning: Bool, lidProtectionOn: Bool, sudoersInstalled: Bool
    ) -> SleepDecision {
        guard agentsRunning else { return .idle }
        guard lidProtectionOn else { return .assertionOnly }
        return sudoersInstalled ? .assertionPlusOverride : .needsSudoers
    }
}
