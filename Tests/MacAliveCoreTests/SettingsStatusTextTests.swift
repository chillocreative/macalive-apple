import Testing

@testable import MacAliveCore

/// Pure presentation logic for the Settings window, mirroring
/// `SleepStatusTextTests.swift`'s own reasoning: the app target has no test
/// target, so any string composed there is unverifiable by the suite. These
/// are total, side-effect-free functions of their inputs, tested directly.
@Suite("AgentRulesLoadOutcome display text")
struct AgentRulesLoadOutcomeDisplayTextTests {
    @Test("fileAbsent reads as the ordinary, no-error case")
    func fileAbsentText() {
        let text = AgentRulesLoadOutcome.fileAbsent.displayText
        #expect(!text.isEmpty)
        #expect(!text.lowercased().contains("error"))
    }

    @Test("loaded reports the count of user rules")
    func loadedTextReportsCount() {
        #expect(AgentRulesLoadOutcome.loaded(userRuleCount: 3).displayText.contains("3"))
        #expect(AgentRulesLoadOutcome.loaded(userRuleCount: 0).displayText.contains("0"))
    }

    // The single most important property of this text: a typo'd agents.json
    // must not look identical to "everything is fine" -- per the brief, this
    // window is the only place a user will ever find out their file is broken.
    @Test("failed surfaces the reason text verbatim, not a generic message")
    func failedTextSurfacesReason() {
        let text = AgentRulesLoadOutcome.failed(reason: "unterminated JSON string").displayText
        #expect(text.contains("unterminated JSON string"))
    }

    @Test("failed text is visibly distinct from the loaded/absent cases")
    func failedTextIsDistinctFromSuccess() {
        let failedText = AgentRulesLoadOutcome.failed(reason: "boom").displayText
        let loadedText = AgentRulesLoadOutcome.loaded(userRuleCount: 1).displayText
        let absentText = AgentRulesLoadOutcome.fileAbsent.displayText
        #expect(failedText != loadedText)
        #expect(failedText != absentText)
    }
}

@Suite("LaunchAtLoginState caption")
struct LaunchAtLoginStateCaptionTests {
    @Test("enabled and disabled render honestly on their own and need no caption")
    func noCaptionNeeded() {
        #expect(LaunchAtLoginState.enabled.loginItemCaption == nil)
        #expect(LaunchAtLoginState.disabled.loginItemCaption == nil)
    }

    @Test("requiresApproval explains why the toggle reads on but isn't yet actually running")
    func requiresApprovalExplains() {
        #expect(LaunchAtLoginState.requiresApproval.loginItemCaption?.isEmpty == false)
    }

    // Finding 4: `.unavailable` used to render as a plain off toggle with no
    // caption at all -- indistinguishable from the user having simply
    // chosen off, even though `LaunchAtLoginState`'s own doc comment says
    // the two are deliberately different values.
    @Test(".unavailable gets its own caption, not a silent plain-off toggle")
    func unavailableExplains() {
        let caption = LaunchAtLoginState.unavailable.loginItemCaption
        #expect(caption?.isEmpty == false)
        #expect(caption != LaunchAtLoginState.requiresApproval.loginItemCaption)
    }

    // Found on hardware, not by the suite: the caption above satisfied every
    // assertion in `unavailableExplains` while making two claims that are not
    // true. `.unavailable` is `SMAppService.Status.notFound`, which says only
    // that the service cannot be resolved right now -- it is not a report that
    // a registration was attempted and failed. Nothing had tried. And the
    // caption's own explanation for the state ("expected when running from a
    // dev build") was empirically refuted: `register()` from this very
    // `.build` bundle succeeded when the toggle was clicked, putting a real
    // login item on the user's machine.
    //
    // The mapping in `LaunchAtLogin.swift` is correct; the text is what lied.
    // These two assertions are the ones with teeth -- `unavailableExplains`
    // passed throughout.
    @Test(".unavailable does not assert a registration attempt that never happened")
    func unavailableDoesNotInventAFailedAttempt() {
        let caption = LaunchAtLoginState.unavailable.loginItemCaption ?? ""
        #expect(!caption.localizedCaseInsensitiveContains("could not register"))
        #expect(!caption.localizedCaseInsensitiveContains("failed to register"))
    }

    @Test(".unavailable does not explain itself with the refuted dev-build story")
    func unavailableDoesNotBlameTheDevBuild() {
        let caption = LaunchAtLoginState.unavailable.loginItemCaption ?? ""
        #expect(!caption.localizedCaseInsensitiveContains("expected"))
    }
}

@Suite("SleepOverrideStatus uninstall refusal text")
struct SleepOverrideStatusUninstallRefusalTextTests {
    @Test("off has no refusal reason -- uninstall is safe")
    func offHasNoReason() {
        #expect(SleepOverrideStatus.off.uninstallRefusalReason == nil)
    }

    // `SleepOverrideStatus` is not `Sendable` (it lives in SleepOverride.swift,
    // which this task must not modify), so this can't use `@Test(arguments:)`
    // -- written as one test over all three cases instead.
    @Test("on, stranded, and failed all give a non-empty refusal reason")
    func unsafeStatusesGiveAReason() {
        for status: SleepOverrideStatus in [.on, .stranded, .failed] {
            #expect(status.uninstallRefusalReason?.isEmpty == false)
        }
    }

    @Test("stranded's reason is actionable, not just a generic refusal")
    func strandedReasonIsActionable() {
        let text = SleepOverrideStatus.stranded.uninstallRefusalReason ?? ""
        #expect(text.lowercased().contains("reboot") || text.lowercased().contains("sleep"))
    }
}
