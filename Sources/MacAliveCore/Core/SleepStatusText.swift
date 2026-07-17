import Foundation

/// Pure presentation logic for `(SleepDecision, SleepOverrideStatus)`.
///
/// Lives in `MacAliveCore`, not the `MacAlive` app target, on purpose:
/// `MacAlive` has no test target, so anything defined there is unverifiable
/// by a unit test -- and that is exactly how a UI bug shipped past a green
/// 129-test suite twice (this file's own hardware bug, and phase 3's clipped
/// session line before it). `statusText(overrideStatus:)` and
/// `symbolName(overrideStatus:)` are total, side-effect-free functions of
/// their two enum inputs, so there is no reason they can't be tested
/// directly -- see SleepStatusTextTests.swift, which now covers every
/// `SleepDecision` case crossed with `.stranded`. `MenuBarView` and
/// `MacAliveApp`'s `MenuBarLabel` are left as thin bindings that just call
/// these.
extension SleepDecision {
    /// `overrideStatus` is `Coordinator.overrideStatus` -- the override's
    /// OWN bookkeeping, not this decision. For `.assertionPlusOverride`,
    /// SleepPolicy has already decided the override SHOULD be held, but
    /// that says nothing about whether the privileged `pmset` command
    /// underneath it actually succeeded; only `overrideStatus` knows that.
    public func statusText(overrideStatus: SleepOverrideStatus) -> String {
        // Checked before the switch below, unconditionally: `.stranded`
        // means this process could not confirm the kernel's `disablesleep`
        // state is clear -- true regardless of whatever THIS session's
        // `decision` currently is, and regardless of whether the override
        // that produced it was enabled by this run or inherited from a
        // previous one (see `SleepOverride.disable()`'s own comment on why
        // that distinction stopped mattering). A Mac that cannot sleep
        // because of us, while this label says "Idle" or anything else that
        // implies nothing is wrong, is exactly the dishonesty this app
        // exists to avoid -- see `SleepOverrideStatus.stranded`'s own doc
        // comment.
        guard overrideStatus != .stranded else {
            return
                "Mac may be unable to sleep — MacAlive tried to clear a lid-close override and the command failed, so the kernel may still be refusing to sleep. Reboot to force sleep now, or turn Lid-close protection on to reinstall the required permission — MacAlive will keep retrying automatically."
        }
        switch self {
        case .idle:
            return "Idle — no agents detected"
        case .assertionOnly:
            return "Awake — idle sleep blocked (lid must stay open)"
        case .assertionPlusOverride:
            return overrideStatus == .on
                ? "Awake — idle sleep blocked, lid close overridden"
                : "Awake — idle sleep blocked; lid-close override failed (lid must stay open)"
        case .needsSudoers:
            return "Awake — idle sleep blocked; lid protection needs setup"
        }
    }

    /// `.stranded` overrides whatever this decision would otherwise show,
    /// for the same reason `statusText(overrideStatus:)` above checks it
    /// first and unconditionally.
    public func symbolName(overrideStatus: SleepOverrideStatus) -> String {
        guard overrideStatus != .stranded else { return "exclamationmark.triangle.fill" }
        return self == .idle ? "cup.and.saucer" : "cup.and.saucer.fill"
    }
}
