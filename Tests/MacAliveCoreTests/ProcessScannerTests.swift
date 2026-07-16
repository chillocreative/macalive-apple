import Foundation
import Testing

@testable import MacAliveCore

private struct FakeProcess {
    var pid: pid_t
    var uid: uid_t
    var executablePath: String
    var argv: [String]
    var argvReadable: Bool = true
}

private struct FakeProcessSource: ProcessSource {
    var processes: [FakeProcess]

    func pids() -> [pid_t] { processes.map(\.pid) }

    func uid(of pid: pid_t) -> uid_t? {
        processes.first { $0.pid == pid }?.uid
    }

    func arguments(of pid: pid_t) -> ProcessArguments? {
        guard let process = processes.first(where: { $0.pid == pid }), process.argvReadable else {
            return nil
        }
        return ProcessArguments(executablePath: process.executablePath, arguments: process.argv)
    }
}

private let me: uid_t = 501

@Suite("ProcessScanner")
struct ProcessScannerTests {
    // The regression that broke the phase 2 gate on real hardware: Claude Code's
    // p_comm is its version number ("2.1.210"), because ~/.local/bin/claude execs
    // a version-named binary. Only argv still says "claude". Any scanner that
    // gates on the command name never sees it.
    @Test("detects an agent whose kernel command name is unrelated to its argv")
    func detectsAgentBehindVersionNamedLauncher() {
        let source = FakeProcessSource(processes: [
            FakeProcess(
                pid: 30393, uid: me, executablePath: "/Users/m4/.local/bin/claude",
                argv: ["claude", "--dangerously-skip-permissions"])
        ])
        let scanner = ProcessScanner(registry: AgentRegistry(), source: source, uid: me, selfPID: 1)

        let found = scanner.scan()

        #expect(found.map(\.ruleID) == ["claude-code"])
        #expect(found.first?.name == "Claude Code")
    }

    @Test("reports the command basename rather than a path")
    func reportsCommandBasename() {
        let source = FakeProcessSource(processes: [
            FakeProcess(
                pid: 30393, uid: me, executablePath: "/Users/m4/.local/bin/claude",
                argv: ["claude"])
        ])
        let scanner = ProcessScanner(registry: AgentRegistry(), source: source, uid: me, selfPID: 1)

        #expect(scanner.scan().first?.command == "claude")
    }

    @Test("ignores processes owned by another user")
    func ignoresOtherUsersProcesses() {
        let source = FakeProcessSource(processes: [
            FakeProcess(pid: 42, uid: 0, executablePath: "/usr/bin/claude", argv: ["claude"])
        ])
        let scanner = ProcessScanner(registry: AgentRegistry(), source: source, uid: me, selfPID: 1)

        #expect(scanner.scan().isEmpty)
    }

    @Test("never counts itself as an agent")
    func ignoresSelf() {
        let source = FakeProcessSource(processes: [
            FakeProcess(pid: 99, uid: me, executablePath: "/usr/bin/claude", argv: ["claude"])
        ])
        let scanner = ProcessScanner(registry: AgentRegistry(), source: source, uid: me, selfPID: 99)

        #expect(scanner.scan().isEmpty)
    }

    @Test("skips a process that exited before its argv could be read")
    func toleratesUnreadableArgv() {
        let source = FakeProcessSource(processes: [
            FakeProcess(
                pid: 30393, uid: me, executablePath: "/usr/bin/claude", argv: ["claude"],
                argvReadable: false)
        ])
        let scanner = ProcessScanner(registry: AgentRegistry(), source: source, uid: me, selfPID: 1)

        #expect(scanner.scan().isEmpty)
    }

    @Test("ignores ordinary processes that are not agents")
    func ignoresNonAgents() {
        let source = FakeProcessSource(processes: [
            FakeProcess(
                pid: 1, uid: me, executablePath: "/usr/local/bin/node",
                argv: ["node", "/srv/webpack/build.js"]),
            FakeProcess(pid: 2, uid: me, executablePath: "/usr/bin/vim", argv: ["vim", "a.txt"]),
        ])
        let scanner = ProcessScanner(registry: AgentRegistry(), source: source, uid: me, selfPID: 99)

        #expect(scanner.scan().isEmpty)
    }

    @Test("finds every concurrent agent session")
    func findsAllSessions() {
        let source = FakeProcessSource(processes: [
            FakeProcess(pid: 1, uid: me, executablePath: "/Users/m4/.local/bin/claude", argv: ["claude"]),
            FakeProcess(pid: 2, uid: me, executablePath: "/Users/m4/.local/bin/claude", argv: ["claude"]),
            FakeProcess(pid: 3, uid: me, executablePath: "/opt/bin/aider", argv: ["aider"]),
        ])
        let scanner = ProcessScanner(registry: AgentRegistry(), source: source, uid: me, selfPID: 99)

        #expect(scanner.scan().map(\.pid).sorted() == [1, 2, 3])
    }
}
