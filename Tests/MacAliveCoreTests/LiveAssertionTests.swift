import Foundation
import Testing

@testable import MacAliveCore

/// A hermetic stand-in for `SleepOverride`'s live defaults. Mirrors
/// `fakeSleepOverride` in CoordinatorTests.swift, duplicated here rather than
/// shared per this project's one-small-fake-per-test-file convention (see
/// `FakePowerSourceMonitor`'s doc comment there). `SleepOverride()`'s default
/// runs real `sudo pmset -a disablesleep` and writes a real state file under
/// `~/Library/Application Support/MacAlive`; this test never sets
/// `lidProtectionOn`, so `Coordinator.apply()` never reaches `enable()`, but
/// it calls `disable()` on every tick regardless -- today a no-op because
/// `disable()` short-circuits on `status == .off`, but nothing about that
/// guard is this file's to rely on, so the fake underneath must be genuinely
/// inert rather than merely "not called today".
private final class FakeLiveOverridePMSetRunner: PMSetRunning {
    private(set) var calls: [Bool] = []
    func run(enable: Bool) -> Bool {
        calls.append(enable)
        return true
    }
}

/// Mirrors `FakeCoordinatorOverrideFileSource` in CoordinatorTests.swift --
/// an in-memory stand-in for the real state file at
/// `~/Library/Application Support/MacAlive/override.json`.
private final class FakeLiveOverrideFileSource: SleepOverrideFileSource {
    private(set) var exists = false
    func stateFileExists() -> Bool { exists }
    func writeStateFile() -> Bool {
        exists = true
        return true
    }
    func removeStateFile() -> Bool {
        exists = false
        return true
    }
}

/// A hermetic stand-in for `SudoersInstaller`'s live defaults. Mirrors
/// `fakeSudoersInstaller` in CoordinatorTests.swift. `SudoersInstaller()`'s
/// default reads the real `/etc/sudoers.d`, and `Coordinator.init` calls
/// `isInstalled()` unconditionally (to seed `sudoersInstalled`) even though
/// this test never installs or removes the rule -- so this still has to be
/// faked to keep the test's outcome independent of what happens to already
/// be on the machine running it. `ruleFileExists` always answers `false`,
/// matching `fakeSudoersInstaller`'s own default.
private struct FakeLiveSudoersFileSource: SudoersFileSource {
    func writeTemporaryFile(contents: String) -> String? { nil }
    func removeTemporaryFile(atPath path: String) {}
    func ruleFileExists() -> Bool { false }
}

/// Never actually invoked by this test (it never calls
/// `setLidProtectionOn`), but `SudoersInstaller`'s init requires one -- kept
/// as a real, harmless implementation rather than a `fatalError` stub so a
/// future change to this test that does call it fails with a normal
/// assertion instead of a crash.
private struct FakeLiveSudoersPrivilegedRunner: SudoersPrivilegedRunning {
    func run(command: String) -> SudoersPrivilegedResult { .cancelled }
}

/// End-to-end over the real stack: real proc_listpids/KERN_PROCARGS2, real
/// IOPMAssertion, real Coordinator. The registry holds a single throwaway rule so
/// the test can actually reach zero agents — impossible against the built-in list
/// while a Claude Code session is what is running the test.
///
/// `sleepOverride` and `sudoersInstaller` are the two exceptions to "real
/// stack" above: unlike the scanner and assertion, their live defaults can
/// irreversibly strand the machine running the test (see
/// `FakeLiveOverridePMSetRunner`'s doc comment), so those two are faked while
/// everything else stays real.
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
        let sleepOverride = SleepOverride(
            pmset: FakeLiveOverridePMSetRunner(), fileSource: FakeLiveOverrideFileSource())
        let sudoersInstaller = SudoersInstaller(
            username: "alice", privileged: FakeLiveSudoersPrivilegedRunner(),
            fileSource: FakeLiveSudoersFileSource())
        let coordinator = Coordinator(
            scanner: ProcessScanner(registry: registry), assertion: PowerAssertion(),
            sleepOverride: sleepOverride, sudoersInstaller: sudoersInstaller)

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
