import Foundation
import Testing

@testable import MacAliveCore

@Suite("AgentRegistry argv matching")
struct AgentRegistryMatchTests {
    private let registry = AgentRegistry(rules: [
        .init(id: "claude", name: "Claude Code", command: "claude"),
        .init(
            id: "claude-node", name: "Claude Code", command: "node",
            argvContains: ["claude"]),
    ])

    @Test("matches a directly invoked agent binary")
    func matchesDirectBinary() {
        let rule = registry.match(executablePath: "/usr/local/bin/claude", argv: ["claude"])

        #expect(rule?.id == "claude")
    }

    @Test("matches an agent running under node when argv names it")
    func matchesInterpreterWithMarker() {
        let rule = registry.match(
            executablePath: "/usr/local/bin/node",
            argv: ["node", "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"])

        #expect(rule?.id == "claude-node")
    }

    // The whole reason for the second KERN_PROCARGS2 pass: a bare node process
    // must not be mistaken for an agent.
    @Test("does not match an unrelated node process")
    func rejectsUnrelatedInterpreter() {
        let rule = registry.match(
            executablePath: "/usr/local/bin/node", argv: ["node", "/srv/webpack/build.js"])

        #expect(rule == nil)
    }

    @Test("matches on argv[0] basename when the binary was invoked by full path")
    func matchesArgvZeroBasename() {
        let rule = registry.match(
            executablePath: "/opt/homebrew/bin/claude", argv: ["/opt/homebrew/bin/claude", "--resume"])

        #expect(rule?.id == "claude")
    }

    @Test("a rule requiring several argv markers needs all of them present")
    func allArgvMarkersRequired() {
        let registry = AgentRegistry(rules: [
            .init(id: "both", name: "Both", command: "python", argvContains: ["agent", "--serve"])
        ])

        #expect(registry.match(executablePath: "/usr/bin/python", argv: ["python", "agent", "--serve"])?.id == "both")
        #expect(registry.match(executablePath: "/usr/bin/python", argv: ["python", "agent"]) == nil)
    }

    @Test("a more specific rule wins over a looser one regardless of declaration order")
    func specificRuleWinsOverLooseRule() {
        let registry = AgentRegistry(rules: [
            .init(id: "loose", name: "Loose", command: "node"),
            .init(id: "specific", name: "Specific", command: "node", argvContains: ["claude"]),
        ])

        let rule = registry.match(executablePath: "/usr/bin/node", argv: ["node", "claude"])

        #expect(rule?.id == "specific")
    }

    @Test("a disabled rule never matches")
    func disabledRuleNeverMatches() {
        let registry = AgentRegistry(
            rules: [.init(id: "claude", name: "Claude Code", command: "claude", enabled: false)])

        #expect(registry.match(executablePath: "/usr/bin/claude", argv: ["claude"]) == nil)
    }

    @Test("empty argv falls back to the executable path")
    func emptyArgvUsesExecutablePath() {
        let rule = registry.match(executablePath: "/usr/local/bin/claude", argv: [])

        #expect(rule?.id == "claude")
    }
}

@Suite("AgentRegistry built-in rules")
struct AgentRegistryBuiltInTests {
    @Test("ships a usable default allowlist")
    func builtInRulesExist() {
        #expect(AgentRegistry.builtIn.count >= 40)
    }

    @Test("built-in rule ids are unique")
    func builtInIDsAreUnique() {
        let ids = AgentRegistry.builtIn.map(\.id)

        #expect(Set(ids).count == ids.count)
    }

    @Test("Claude Code is detected both directly and under node")
    func builtInDetectsClaudeCode() {
        let registry = AgentRegistry()

        #expect(registry.match(executablePath: "/usr/local/bin/claude", argv: ["claude"]) != nil)
        #expect(
            registry.match(
                executablePath: "/usr/local/bin/node",
                argv: ["node", "/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js"]) != nil)
    }

    @Test("built-in rules ignore an ordinary node build process")
    func builtInIgnoresPlainNode() {
        let registry = AgentRegistry()

        #expect(registry.match(executablePath: "/usr/local/bin/node", argv: ["node", "server.js"]) == nil)
    }
}

@Suite("DetectedAgent Claude family classification")
struct DetectedAgentClaudeFamilyTests {
    private func agent(ruleID: String) -> DetectedAgent {
        DetectedAgent(pid: 1, ruleID: ruleID, name: "n", command: "c")
    }

    @Test("both built-in Claude Code rule ids are recognized")
    func recognizesBuiltInClaudeCodeIDs() {
        #expect(agent(ruleID: "claude-code").isClaudeCodeFamily)
        #expect(agent(ruleID: "claude-code-node").isClaudeCodeFamily)
    }

    @Test("a future claude-code-* variant is recognized without code changes")
    func recognizesFutureClaudeCodeVariant() {
        #expect(agent(ruleID: "claude-code-python").isClaudeCodeFamily)
    }

    @Test("an unrelated rule id that merely starts with \"claude\" is not misclassified")
    func doesNotMatchOnBareClaudePrefix() {
        #expect(!agent(ruleID: "claude-imitator").isClaudeCodeFamily)
    }

    @Test("other agents are not classified as Claude Code")
    func doesNotMatchUnrelatedAgents() {
        #expect(!agent(ruleID: "codex").isClaudeCodeFamily)
    }
}

@Suite("AgentRegistry user overrides")
struct AgentRegistryDecodingTests {
    @Test("rules decode from user JSON and default to enabled")
    func decodesUserJSON() throws {
        let json = """
            [{ "id": "mine", "name": "My Agent", "command": "myagent" }]
            """

        let rules = try JSONDecoder().decode([AgentRule].self, from: Data(json.utf8))

        #expect(rules == [.init(id: "mine", name: "My Agent", command: "myagent")])
        #expect(rules[0].enabled)
    }

    @Test("user JSON can disable a rule and declare argv markers")
    func decodesOptionalFields() throws {
        let json = """
            [{ "id": "x", "name": "X", "command": "node", "argvContains": ["x"], "enabled": false }]
            """

        let rules = try JSONDecoder().decode([AgentRule].self, from: Data(json.utf8))

        #expect(rules[0].argvContains == ["x"])
        #expect(!rules[0].enabled)
    }
}
