import Testing

@testable import MacAliveCore

@Suite("SleepPolicy")
struct SleepPolicyTests {
    @Test("no agents running releases everything, whatever the settings say")
    func noAgentsIsAlwaysIdle() {
        for lid in [true, false] {
            for sudoers in [true, false] {
                let decision = SleepPolicy.decide(
                    agentsRunning: false, lidProtectionOn: lid, sudoersInstalled: sudoers)
                #expect(decision == .idle, "lid=\(lid) sudoers=\(sudoers)")
            }
        }
    }

    @Test("agents running with lid protection off holds only an assertion")
    func agentsWithoutLidProtection() {
        for sudoers in [true, false] {
            let decision = SleepPolicy.decide(
                agentsRunning: true, lidProtectionOn: false, sudoersInstalled: sudoers)
            #expect(decision == .assertionOnly, "sudoers=\(sudoers)")
        }
    }

    @Test("agents running with lid protection on and sudoers installed adds the override")
    func agentsWithLidProtectionAndSudoers() {
        let decision = SleepPolicy.decide(
            agentsRunning: true, lidProtectionOn: true, sudoersInstalled: true)
        #expect(decision == .assertionPlusOverride)
    }

    @Test("agents running with lid protection on but no sudoers asks for sudoers")
    func agentsWithLidProtectionWithoutSudoers() {
        let decision = SleepPolicy.decide(
            agentsRunning: true, lidProtectionOn: true, sudoersInstalled: false)
        #expect(decision == .needsSudoers)
    }

    @Test("needsSudoers still holds the assertion rather than giving up")
    func needsSudoersDegradesRatherThanFailing() {
        #expect(SleepDecision.needsSudoers.holdsAssertion)
    }

    @Test("every non-idle decision holds an assertion")
    func nonIdleAlwaysAsserts() {
        #expect(!SleepDecision.idle.holdsAssertion)
        #expect(SleepDecision.assertionOnly.holdsAssertion)
        #expect(SleepDecision.assertionPlusOverride.holdsAssertion)
        #expect(SleepDecision.needsSudoers.holdsAssertion)
    }

    @Test("only assertionPlusOverride ever touches pmset disablesleep")
    func onlyOverrideDecisionTouchesPmset() {
        #expect(!SleepDecision.idle.holdsOverride)
        #expect(!SleepDecision.assertionOnly.holdsOverride)
        #expect(!SleepDecision.needsSudoers.holdsOverride)
        #expect(SleepDecision.assertionPlusOverride.holdsOverride)
    }
}
