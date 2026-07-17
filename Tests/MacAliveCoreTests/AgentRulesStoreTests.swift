import Foundation
import Testing

@testable import MacAliveCore

/// In-memory stand-in for the real agents.json file, mirroring
/// `FakeLiveOverrideFileSource` in LiveAssertionTests.swift. `@unchecked
/// Sendable` is an honest claim here (not a workaround): each test builds
/// its own instance and drives it from a single thread, so there is never
/// concurrent access to `data` for a lock to guard.
private final class FakeAgentRulesFileSource: AgentRulesFileSource, @unchecked Sendable {
    private var data: Data?
    /// Simulates a file that exists but can't be read (permissions, a race
    /// with deletion, ...) -- distinct from `data == nil`, which is the
    /// ordinary "never written" case.
    var forceReadFailure = false
    var writeShouldFail = false
    private(set) var writeCallCount = 0

    init(data: Data? = nil) {
        self.data = data
    }

    func fileExists() -> Bool { data != nil }

    func readFile() -> Data? {
        forceReadFailure ? nil : data
    }

    func writeFile(_ newData: Data) -> Bool {
        writeCallCount += 1
        guard !writeShouldFail else { return false }
        data = newData
        return true
    }
}

private func jsonData(_ json: String) -> Data {
    Data(json.utf8)
}

@Suite("AgentRulesStore loading")
struct AgentRulesStoreLoadTests {
    @Test("an absent file yields the built-ins with no error")
    func absentFileYieldsBuiltIns() {
        let store = AgentRulesStore(source: FakeAgentRulesFileSource())

        let result = store.load()

        #expect(result.rules == AgentRegistry.builtIn)
        #expect(result.outcome == .fileAbsent)
    }

    @Test("valid user rules are layered on top of the built-ins")
    func validUserRulesAreLayered() {
        let source = FakeAgentRulesFileSource(
            data: jsonData(
                """
                [{ "id": "my-agent", "name": "My Agent", "command": "myagent" }]
                """))
        let store = AgentRulesStore(source: source)

        let result = store.load()

        #expect(result.rules.count == AgentRegistry.builtIn.count + 1)
        #expect(result.rules.contains(.init(id: "my-agent", name: "My Agent", command: "myagent")))
        // Every built-in must still be present, untouched.
        for builtIn in AgentRegistry.builtIn {
            #expect(result.rules.contains(builtIn))
        }
        #expect(result.outcome == .loaded(userRuleCount: 1))
    }

    @Test("a user rule sharing a built-in's id replaces it instead of duplicating it")
    func userRuleOverridesBuiltInByID() {
        let source = FakeAgentRulesFileSource(
            data: jsonData(
                """
                [{ "id": "llm", "name": "Renamed LLM", "command": "llm2" }]
                """))
        let store = AgentRulesStore(source: source)

        let result = store.load()

        #expect(result.rules.count == AgentRegistry.builtIn.count)
        let llmRules = result.rules.filter { $0.id == "llm" }
        #expect(llmRules.count == 1)
        #expect(llmRules[0].command == "llm2")
        #expect(llmRules[0].name == "Renamed LLM")
    }

    @Test("disabling a built-in by id removes it from matching")
    func disablingBuiltInByIDStopsItMatching() {
        let source = FakeAgentRulesFileSource(
            data: jsonData(
                """
                [{ "id": "llm", "name": "llm", "command": "llm", "enabled": false }]
                """))
        let store = AgentRulesStore(source: source)

        let result = store.load()
        let registry = AgentRegistry(rules: result.rules)

        #expect(registry.match(executablePath: "/usr/local/bin/llm", argv: ["llm"]) == nil)
        // Nothing else in the built-ins was collaterally disabled.
        #expect(registry.match(executablePath: "/usr/local/bin/claude", argv: ["claude"]) != nil)
    }

    // The single most important test in this file: a typo'd or corrupted
    // agents.json must never blind the app by silently detecting nothing.
    @Test("malformed JSON falls back to the built-ins intact and reports an error")
    func malformedJSONFallsBackAndReportsError() {
        let source = FakeAgentRulesFileSource(data: jsonData("{ this is not valid json"))
        let store = AgentRulesStore(source: source)

        let result = store.load()

        #expect(result.rules == AgentRegistry.builtIn)
        guard case .failed = result.outcome else {
            Issue.record("expected .failed, got \(result.outcome)")
            return
        }
    }

    @Test("a JSON object instead of an array falls back to the built-ins and reports an error")
    func wrongTopLevelShapeFallsBackAndReportsError() {
        let source = FakeAgentRulesFileSource(data: jsonData("{}"))
        let store = AgentRulesStore(source: source)

        let result = store.load()

        #expect(result.rules == AgentRegistry.builtIn)
        guard case .failed = result.outcome else {
            Issue.record("expected .failed, got \(result.outcome)")
            return
        }
    }

    @Test("a rule missing a required field falls back to the built-ins and reports an error")
    func missingRequiredFieldFallsBackAndReportsError() {
        let source = FakeAgentRulesFileSource(
            data: jsonData(
                """
                [{ "id": "broken", "name": "Broken" }]
                """))
        let store = AgentRulesStore(source: source)

        let result = store.load()

        #expect(result.rules == AgentRegistry.builtIn)
        guard case .failed = result.outcome else {
            Issue.record("expected .failed, got \(result.outcome)")
            return
        }
    }

    @Test("a file that exists but can't be read falls back to the built-ins and reports an error")
    func unreadableFileFallsBackAndReportsError() {
        let source = FakeAgentRulesFileSource(data: jsonData("[]"))
        source.forceReadFailure = true
        let store = AgentRulesStore(source: source)

        let result = store.load()

        #expect(result.rules == AgentRegistry.builtIn)
        guard case .failed = result.outcome else {
            Issue.record("expected .failed, got \(result.outcome)")
            return
        }
    }

    // Guards against a naive "replace, don't layer" implementation, where an
    // empty user file would leave nothing to match at all.
    @Test("an empty array yields only the built-ins, with no error and nothing disabled")
    func emptyArrayYieldsBuiltInsOnly() {
        let source = FakeAgentRulesFileSource(data: jsonData("[]"))
        let store = AgentRulesStore(source: source)

        let result = store.load()

        #expect(result.rules == AgentRegistry.builtIn)
        #expect(result.outcome == .loaded(userRuleCount: 0))
        let registry = AgentRegistry(rules: result.rules)
        #expect(registry.match(executablePath: "/usr/local/bin/claude", argv: ["claude"]) != nil)
    }
}

@Suite("AgentRulesStore saving")
struct AgentRulesStoreSaveTests {
    @Test("save then load round-trips the exact rules that were saved")
    func saveThenLoadRoundTrips() {
        let source = FakeAgentRulesFileSource()
        let store = AgentRulesStore(source: source)
        let userRules: [AgentRule] = [
            .init(id: "one", name: "One", command: "one-cli"),
            .init(id: "two", name: "Two", command: "node", argvContains: ["two"], enabled: false),
        ]

        let saved = store.save(userRules)
        let result = store.load()

        #expect(saved)
        #expect(result.outcome == .loaded(userRuleCount: 2))
        #expect(result.rules.contains(userRules[0]))
        #expect(result.rules.contains(userRules[1]))
    }

    @Test("a write failure is reported and does not silently claim success")
    func writeFailureIsReported() {
        let source = FakeAgentRulesFileSource()
        source.writeShouldFail = true
        let store = AgentRulesStore(source: source)

        let saved = store.save([.init(id: "x", name: "X", command: "x")])

        #expect(!saved)
    }
}

@Suite("AgentRulesStore built-in export")
struct AgentRulesStoreExportTests {
    @Test("the exported built-ins parse back into exactly the same rules")
    func exportedBuiltInsRoundTrip() throws {
        let data = try AgentRulesStore.exportBuiltIn()

        let decoded = try JSONDecoder().decode([AgentRule].self, from: data)

        #expect(decoded == AgentRegistry.builtIn)
    }

    @Test("the exported built-ins load back through the store with no error")
    func exportedBuiltInsLoadCleanly() throws {
        let source = FakeAgentRulesFileSource(data: try AgentRulesStore.exportBuiltIn())
        let store = AgentRulesStore(source: source)

        let result = store.load()

        #expect(result.rules == AgentRegistry.builtIn)
        #expect(result.outcome == .loaded(userRuleCount: AgentRegistry.builtIn.count))
    }
}
