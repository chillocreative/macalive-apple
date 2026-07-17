import Testing

@testable import MacAliveCore

/// `MenuBarView.statusText(overrideStatus:)` and `MacAliveApp.symbolName` used
/// to live in the `MacAlive` app target, which has no test target -- every
/// string and precedence rule the UI computed was unverifiable. That is how
/// a UI bug shipped past a green 129-test suite not once but twice (this
/// file's own hardware bug, and phase 3's clipped session line before it).
/// `SleepDecision.statusText(overrideStatus:)`/`.symbolName(overrideStatus:)`
/// are pure functions of `(SleepDecision, SleepOverrideStatus)` -- moved here
/// so they can be tested directly, with the SwiftUI views left as thin
/// bindings that just call them.
@Suite("SleepDecision status presentation")
struct SleepStatusTextTests {
    private static let allDecisions: [SleepDecision] = [
        .idle, .assertionOnly, .assertionPlusOverride, .needsSudoers,
    ]

    // The exact property this whole task exists to guarantee: a Mac that
    // cannot sleep because of us must never be described by a status line
    // that implies otherwise, no matter what SleepPolicy's own decision
    // happens to be this tick.
    @Test("stranded takes precedence over every SleepDecision's status text", arguments: allDecisions)
    func strandedTextTakesPrecedenceOverEveryDecision(decision: SleepDecision) {
        let text = decision.statusText(overrideStatus: .stranded)
        #expect(text.contains("may be unable to sleep"))
    }

    @Test("stranded takes precedence over every SleepDecision's icon", arguments: allDecisions)
    func strandedIconTakesPrecedenceOverEveryDecision(decision: SleepDecision) {
        #expect(decision.symbolName(overrideStatus: .stranded) == "exclamationmark.triangle.fill")
    }

    @Test("the stranded text names the actual risk and gives the user something to do about it")
    func strandedTextIsActionable() {
        let text = SleepDecision.idle.statusText(overrideStatus: .stranded)
        #expect(text.contains("Mac"))
        #expect(text.lowercased().contains("reboot"))
    }

    @Test("idle with no override problem reads as plainly idle")
    func idleText() {
        #expect(SleepDecision.idle.statusText(overrideStatus: .off) == "Idle — no agents detected")
    }

    @Test("assertionOnly names the lid-open requirement")
    func assertionOnlyText() {
        #expect(
            SleepDecision.assertionOnly.statusText(overrideStatus: .off)
                == "Awake — idle sleep blocked (lid must stay open)")
    }

    @Test("assertionPlusOverride reports success once the override is confirmed on")
    func overrideOnText() {
        #expect(
            SleepDecision.assertionPlusOverride.statusText(overrideStatus: .on)
                == "Awake — idle sleep blocked, lid close overridden")
    }

    @Test("assertionPlusOverride reports a merely-.failed override honestly, distinct from .stranded")
    func overrideFailedText() {
        #expect(
            SleepDecision.assertionPlusOverride.statusText(overrideStatus: .failed)
                == "Awake — idle sleep blocked; lid-close override failed (lid must stay open)")
    }

    @Test("needsSudoers explains setup is required")
    func needsSudoersText() {
        #expect(
            SleepDecision.needsSudoers.statusText(overrideStatus: .off)
                == "Awake — idle sleep blocked; lid protection needs setup")
    }

    @Test("icons: idle uses an empty cup, everything else a full one, unless stranded")
    func iconsForNonStrandedCases() {
        #expect(SleepDecision.idle.symbolName(overrideStatus: .off) == "cup.and.saucer")
        #expect(SleepDecision.assertionOnly.symbolName(overrideStatus: .off) == "cup.and.saucer.fill")
        #expect(SleepDecision.assertionPlusOverride.symbolName(overrideStatus: .on) == "cup.and.saucer.fill")
        #expect(SleepDecision.needsSudoers.symbolName(overrideStatus: .off) == "cup.and.saucer.fill")
    }
}
