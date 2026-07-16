import Foundation
import Testing

@testable import MacAliveCore

/// End-to-end over the real stack: real proc_listpids/KERN_PROCARGS2, real
/// IOPMAssertion, real Coordinator. The registry holds a single throwaway rule so
/// the test can actually reach zero agents — impossible against the built-in list
/// while a Claude Code session is what is running the test.
@MainActor
@Suite("Live assertion round-trip", .serialized)
struct LiveAssertionTests {
    /// Copies /bin/sleep to a rule-matching name so the scanner sees a genuine
    /// process with a genuine argv, without depending on any agent being installed.
    private func spawnFakeAgent(named name: String) throws -> Process {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macalive-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let binary = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: binary)

        let process = Process()
        process.executableURL = binary
        process.arguments = ["300"]
        try process.run()
        return process
    }

    private func pmsetShowsMacAliveAssertion() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "assertions"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).contains("MacAlive-livetest")
    }

    @Test("assertion is taken while an agent runs and released once it exits")
    func assertionFollowsAgentLifetime() async throws {
        let ruleName = "macalive-fake-agent"
        let registry = AgentRegistry(
            rules: [AgentRule(id: "fake", name: "MacAlive-livetest", command: ruleName)])
        let coordinator = Coordinator(
            scanner: ProcessScanner(registry: registry), assertion: PowerAssertion())

        // No agent yet.
        await coordinator.tick()
        #expect(coordinator.decision == .idle)
        #expect(!pmsetShowsMacAliveAssertion())

        let agent = try spawnFakeAgent(named: ruleName)
        defer { if agent.isRunning { agent.terminate() } }

        await coordinator.tick()
        #expect(coordinator.decision == .assertionOnly)
        #expect(coordinator.agents.map(\.pid) == [agent.processIdentifier])
        #expect(pmsetShowsMacAliveAssertion(), "assertion should be visible in pmset")

        agent.terminate()
        agent.waitUntilExit()

        await coordinator.tick()
        #expect(coordinator.decision == .idle)
        #expect(!pmsetShowsMacAliveAssertion(), "assertion should be gone once the agent exits")
    }
}
