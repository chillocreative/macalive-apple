import Foundation
import Testing

@testable import MacAliveCore

/// Mirrors `FakeProcessSource` in ProcessScannerTests.swift, duplicated per
/// this project's one-fake-per-file convention.
private struct FakeProcess {
    var pid: pid_t
    var uid: uid_t
    var executablePath: String
    var argv: [String]
}

private struct FakeProcessSource: ProcessSource {
    var processes: [FakeProcess]

    func pids() -> [pid_t] { processes.map(\.pid) }
    func uid(of pid: pid_t) -> uid_t? { processes.first { $0.pid == pid }?.uid }
    func arguments(of pid: pid_t) -> ProcessArguments? {
        guard let process = processes.first(where: { $0.pid == pid }) else { return nil }
        return ProcessArguments(executablePath: process.executablePath, arguments: process.argv)
    }
}

private let me: uid_t = 501

/// `ReloadableProcessScanner` is what lets Task 5c's Settings allowlist editor
/// reach the running scanner without a relaunch (see `Coordinator.updateAgentRules`).
@Suite("ReloadableProcessScanner")
struct ReloadableProcessScannerTests {
    @Test("scans using the rules it was constructed with")
    func scansWithInitialRules() {
        let source = FakeProcessSource(processes: [
            FakeProcess(pid: 10, uid: me, executablePath: "/opt/bin/aider", argv: ["aider"])
        ])
        let scanner = ReloadableProcessScanner(
            rules: AgentRegistry.builtIn, source: source, uid: me, selfPID: 1)

        #expect(scanner.scan().map(\.ruleID) == ["aider"])
    }

    @Test("a rule an agent was matching stops matching once updateRules drops it")
    func updateRulesDropsAnAgent() {
        let source = FakeProcessSource(processes: [
            FakeProcess(pid: 10, uid: me, executablePath: "/opt/bin/aider", argv: ["aider"])
        ])
        let scanner = ReloadableProcessScanner(
            rules: AgentRegistry.builtIn, source: source, uid: me, selfPID: 1)
        #expect(!scanner.scan().isEmpty)

        let withoutAider = AgentRegistry.builtIn.filter { $0.id != "aider" }
        scanner.updateRules(withoutAider)

        #expect(scanner.scan().isEmpty)
    }

    @Test("a brand-new user rule starts matching once updateRules adds it")
    func updateRulesAddsANewAgent() {
        let source = FakeProcessSource(processes: [
            FakeProcess(pid: 10, uid: me, executablePath: "/opt/bin/mytool", argv: ["mytool"])
        ])
        let scanner = ReloadableProcessScanner(
            rules: AgentRegistry.builtIn, source: source, uid: me, selfPID: 1)
        #expect(scanner.scan().isEmpty)

        scanner.updateRules(
            AgentRegistry.builtIn + [AgentRule(id: "mytool", name: "My Tool", command: "mytool")])

        #expect(scanner.scan().map(\.ruleID) == ["mytool"])
    }

    @Test("updateRules does not affect uid/self-pid filtering -- still ignores other users and itself")
    func updateRulesPreservesIdentityFiltering() {
        let source = FakeProcessSource(processes: [
            FakeProcess(pid: 10, uid: 0, executablePath: "/opt/bin/mytool", argv: ["mytool"]),
            FakeProcess(pid: 20, uid: me, executablePath: "/opt/bin/mytool", argv: ["mytool"]),
        ])
        let scanner = ReloadableProcessScanner(
            rules: AgentRegistry.builtIn, source: source, uid: me, selfPID: 20)

        scanner.updateRules(
            AgentRegistry.builtIn + [AgentRule(id: "mytool", name: "My Tool", command: "mytool")])

        #expect(scanner.scan().isEmpty, "other-uid pid 10 and self pid 20 must both stay excluded")
    }
}
