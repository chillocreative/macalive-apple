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
