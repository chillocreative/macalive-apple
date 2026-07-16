import Foundation

/// One entry in the allowlist.
///
/// Two shapes, deliberately:
///  - A *direct* rule (no `argvContains`) names an agent's own binary and matches
///    its command name exactly. Exact, because nothing else disambiguates it.
///  - An *interpreter* rule (with `argvContains`) names a host like `node` or
///    `python` and additionally requires markers in argv. Its command match is a
///    prefix, so `python3.13` still matches `python`; the markers are what keep
///    it honest.
public struct AgentRule: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// Command name to match (see the two shapes above).
    public var command: String
    /// Every string here must appear somewhere in argv for the rule to match.
    public var argvContains: [String]?
    public var enabled: Bool

    public init(
        id: String, name: String, command: String, argvContains: [String]? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.argvContains = argvContains
        self.enabled = enabled
    }

    /// Hand-rolled so user-authored JSON can omit `enabled` and `argvContains`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        command = try c.decode(String.self, forKey: .command)
        argvContains = try c.decodeIfPresent([String].self, forKey: .argvContains)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    var isInterpreterRule: Bool { !(argvContains ?? []).isEmpty }
}

public struct DetectedAgent: Equatable, Sendable, Identifiable {
    public var pid: pid_t
    public var ruleID: String
    public var name: String
    public var command: String

    public var id: pid_t { pid }

    public init(pid: pid_t, ruleID: String, name: String, command: String) {
        self.pid = pid
        self.ruleID = ruleID
        self.name = name
        self.command = command
    }

    /// True for the Claude Code family of built-in rules (`claude-code`,
    /// `claude-code-node`, and any future `claude-code-*` variant) — the only
    /// agents with a `~/.claude/projects` transcript to read, so the menu
    /// shows them via that richer session data instead of by bare name.
    ///
    /// Anchored on the `claude-code` id itself, not a loose `"claude"`
    /// substring: a bare `hasPrefix("claude")` would also (mis)match some
    /// unrelated future rule id that merely starts with those letters, and
    /// conversely gives no real guarantee a future `claude-code-*` variant
    /// stays covered — this makes that guarantee explicit and enforced in
    /// one place.
    public var isClaudeCodeFamily: Bool {
        ruleID == "claude-code" || ruleID.hasPrefix("claude-code-")
    }
}

public struct AgentRegistry: Sendable {
    private let rules: [AgentRule]

    public init(rules: [AgentRule] = AgentRegistry.builtIn) {
        // Specific rules first, so a marker-bearing rule wins over a bare one
        // no matter how the user ordered their JSON.
        self.rules =
            rules
            .filter(\.enabled)
            .sorted { ($0.argvContains?.count ?? 0) > ($1.argvContains?.count ?? 0) }
    }

    /// Identifies a process from its argv. There is deliberately no cheaper
    /// pre-filter on the kernel's command name: see ProcessScanner.
    public func match(executablePath: String, argv: [String]) -> AgentRule? {
        let names = [argv.first, executablePath]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .map { (($0 as NSString).lastPathComponent).lowercased() }
        guard !names.isEmpty else { return nil }
        let joinedArgv = argv.joined(separator: " ")

        return rules.first { rule in
            let command = rule.command.lowercased()
            let commandMatches = names.contains { name in
                rule.isInterpreterRule ? name.hasPrefix(command) : name == command
            }
            guard commandMatches else { return false }
            return (rule.argvContains ?? []).allSatisfy {
                joinedArgv.range(of: $0, options: .caseInsensitive) != nil
            }
        }
    }
}

extension AgentRegistry {
    /// Compiled in rather than shipped as a resource: a missing or malformed
    /// file would mean silently detecting nothing. User edits layer on top.
    ///
    /// Long-running servers (ollama serve and friends) are deliberately absent —
    /// they would pin the machine awake forever.
    public static let builtIn: [AgentRule] = [
        // Coding agents invoked as their own binary.
        AgentRule(id: "claude-code", name: "Claude Code", command: "claude"),
        AgentRule(id: "codex", name: "Codex CLI", command: "codex"),
        AgentRule(id: "cursor-agent", name: "Cursor Agent", command: "cursor-agent"),
        AgentRule(id: "aider", name: "Aider", command: "aider"),
        AgentRule(id: "gemini", name: "Gemini CLI", command: "gemini"),
        AgentRule(id: "goose", name: "Goose", command: "goose"),
        AgentRule(id: "amp", name: "Amp", command: "amp"),
        AgentRule(id: "opencode", name: "OpenCode", command: "opencode"),
        AgentRule(id: "crush", name: "Crush", command: "crush"),
        AgentRule(id: "cline", name: "Cline", command: "cline"),
        AgentRule(id: "amazon-q", name: "Amazon Q", command: "q"),
        AgentRule(id: "openhands", name: "OpenHands", command: "openhands"),
        AgentRule(id: "plandex", name: "Plandex", command: "plandex"),
        AgentRule(id: "open-interpreter", name: "Open Interpreter", command: "interpreter"),
        AgentRule(id: "gptme", name: "gptme", command: "gptme"),
        AgentRule(id: "shell-gpt", name: "ShellGPT", command: "sgpt"),
        AgentRule(id: "aichat", name: "aichat", command: "aichat"),
        AgentRule(id: "llm", name: "llm", command: "llm"),
        AgentRule(id: "mentat", name: "Mentat", command: "mentat"),
        AgentRule(id: "gpt-engineer", name: "GPT Engineer", command: "gpt-engineer"),
        AgentRule(id: "droid", name: "Factory Droid", command: "droid"),
        AgentRule(id: "copilot", name: "GitHub Copilot CLI", command: "copilot"),
        AgentRule(id: "windsurf", name: "Windsurf", command: "windsurf"),
        AgentRule(id: "kilocode", name: "Kilo Code", command: "kilocode"),
        AgentRule(id: "roo", name: "Roo Code", command: "roo"),
        AgentRule(id: "augment", name: "Augment", command: "auggie"),
        AgentRule(id: "continue", name: "Continue", command: "continue"),
        AgentRule(id: "tabby", name: "Tabby", command: "tabby"),
        AgentRule(id: "refact", name: "Refact", command: "refact"),
        AgentRule(id: "jules", name: "Jules", command: "jules"),
        AgentRule(id: "devin", name: "Devin", command: "devin"),
        AgentRule(id: "smol-dev", name: "Smol Developer", command: "smol-dev"),
        AgentRule(id: "autogpt", name: "AutoGPT", command: "autogpt"),
        AgentRule(id: "babyagi", name: "BabyAGI", command: "babyagi"),
        AgentRule(id: "agentgpt", name: "AgentGPT", command: "agentgpt"),
        AgentRule(id: "sweep", name: "Sweep", command: "sweep"),
        AgentRule(id: "blitzy", name: "Blitzy", command: "blitzy"),

        // The same agents when a package manager left them running under an
        // interpreter, where the bare host name tells us nothing.
        AgentRule(
            id: "claude-code-node", name: "Claude Code", command: "node",
            argvContains: ["claude-code"]),
        AgentRule(id: "codex-node", name: "Codex CLI", command: "node", argvContains: ["codex"]),
        AgentRule(id: "gemini-node", name: "Gemini CLI", command: "node", argvContains: ["gemini"]),
        AgentRule(id: "cline-node", name: "Cline", command: "node", argvContains: ["cline"]),
        AgentRule(id: "aider-python", name: "Aider", command: "python", argvContains: ["aider"]),
        AgentRule(
            id: "openhands-python", name: "OpenHands", command: "python",
            argvContains: ["openhands"]),
        AgentRule(
            id: "open-interpreter-python", name: "Open Interpreter", command: "python",
            argvContains: ["interpreter"]),
        AgentRule(
            id: "gptme-python", name: "gptme", command: "python", argvContains: ["gptme"]),
        AgentRule(
            id: "autogpt-python", name: "AutoGPT", command: "python", argvContains: ["autogpt"]),
    ]
}
