import Foundation
import Testing

@testable import MacAliveCore

private final class FakeScanner: ProcessScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var _agents: [DetectedAgent] = []
    private var _scanCount = 0

    var agents: [DetectedAgent] {
        get { lock.withLock { _agents } }
        set { lock.withLock { _agents = newValue } }
    }
    var scanCount: Int { lock.withLock { _scanCount } }

    func scan() -> [DetectedAgent] {
        lock.withLock {
            _scanCount += 1
            return _agents
        }
    }
}

private final class FakeAssertion: SleepAsserting {
    private(set) var isHeld = false
    private(set) var holdCount = 0
    private(set) var releaseCount = 0
    private(set) var lastReason: String?

    func hold(reason: String) {
        lastReason = reason
        guard !isHeld else { return }
        isHeld = true
        holdCount += 1
    }

    func release() {
        guard isHeld else { return }
        isHeld = false
        releaseCount += 1
    }
}

private func agent(_ pid: pid_t, _ name: String = "Claude Code") -> DetectedAgent {
    DetectedAgent(pid: pid, ruleID: "claude", name: name, command: "claude")
}

@MainActor
@Suite("Coordinator")
struct CoordinatorTests {
    @Test("takes an assertion once an agent appears")
    func holdsAssertionWhenAgentAppears() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]

        await coordinator.tick()

        #expect(assertion.isHeld)
        #expect(coordinator.decision == .assertionOnly)
        #expect(coordinator.agents.map(\.pid) == [101])
    }

    @Test("holds nothing while no agent is running")
    func staysIdleWithoutAgents() async {
        let coordinator = Coordinator(scanner: FakeScanner(), assertion: FakeAssertion())

        await coordinator.tick()

        #expect(coordinator.decision == .idle)
    }

    @Test("releases the assertion once the last agent exits")
    func releasesAssertionWhenAgentExits() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]
        await coordinator.tick()

        scanner.agents = []
        await coordinator.tick()

        #expect(!assertion.isHeld)
        #expect(coordinator.decision == .idle)
        #expect(assertion.releaseCount == 1)
    }

    @Test("does not re-take an assertion it already holds")
    func assertionIsNotRetakenOnEveryTick() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]

        await coordinator.tick()
        await coordinator.tick()
        await coordinator.tick()

        #expect(assertion.holdCount == 1)
    }

    @Test("turning on lid protection without sudoers reports needsSudoers but keeps asserting")
    func lidProtectionWithoutSudoersDegradesGracefully() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]
        coordinator.lidProtectionOn = true

        await coordinator.tick()

        #expect(coordinator.decision == .needsSudoers)
        #expect(assertion.isHeld)
    }

    @Test("the assertion reason names MacAlive so it is identifiable in pmset")
    func assertionReasonMentionsMacAlive() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]

        await coordinator.tick()

        #expect(assertion.lastReason?.contains("MacAlive") == true)
    }

    @Test("the polling loop keeps scanning until it is stopped")
    func startPollsRepeatedly() async throws {
        let scanner = FakeScanner()
        let coordinator = Coordinator(scanner: scanner, assertion: FakeAssertion())

        coordinator.start(interval: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(120))
        coordinator.stop()
        let countAtStop = scanner.scanCount
        try await Task.sleep(for: .milliseconds(60))

        #expect(countAtStop > 1)
        #expect(scanner.scanCount == countAtStop)
    }

    @Test("stopping releases any assertion still held")
    func stopReleasesAssertion() async {
        let scanner = FakeScanner()
        let assertion = FakeAssertion()
        let coordinator = Coordinator(scanner: scanner, assertion: assertion)
        scanner.agents = [agent(101)]
        await coordinator.tick()

        coordinator.stop()

        #expect(!assertion.isHeld)
    }
}
