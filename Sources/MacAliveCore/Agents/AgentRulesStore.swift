import Foundation

/// The filesystem facts `AgentRulesStore` needs, behind a protocol so tests
/// never touch the real `~/Library/Application Support/MacAlive/agents.json`.
/// Mirrors `ClaudeSessionFileSource` and `SleepOverrideFileSource`.
public protocol AgentRulesFileSource: Sendable {
    /// Whether the file is present at all -- the ordinary state for most
    /// users, who never write one.
    func fileExists() -> Bool
    /// The file's raw bytes, or nil on any read failure (permissions, the
    /// file vanishing mid-read, ...). Deliberately distinct from
    /// `fileExists() == false`: a present-but-unreadable file is an error
    /// `AgentRulesStore` must report, not a quiet "no user rules".
    func readFile() -> Data?
    /// Writes `data`, creating the containing directory if needed. Returns
    /// whether the write actually landed.
    @discardableResult
    func writeFile(_ data: Data) -> Bool
}

/// What happened the last time `AgentRulesStore` tried to load user rules,
/// carried back so Settings can tell the user the truth -- including when
/// they typo'd their own JSON -- instead of quietly doing nothing.
public enum AgentRulesLoadOutcome: Equatable, Sendable {
    /// No file at the path. The common case: most users never write one.
    case fileAbsent
    /// The file parsed. `userRuleCount` is how many rules it contained
    /// (some of which may have overridden a built-in id) -- not the size of
    /// the merged result, which Settings can get from `rules.count`.
    case loaded(userRuleCount: Int)
    /// Malformed JSON, the wrong top-level shape, a rule missing a required
    /// field, or a file that exists but couldn't be read. `reason` is for
    /// display to a human, never parsed programmatically.
    case failed(reason: String)
}

/// The result of a load: the built-ins layered with any user overrides and
/// additions, ready to hand straight to `AgentRegistry(rules:)`, plus what
/// happened while producing it.
public struct AgentRulesLoadResult: Equatable, Sendable {
    public var rules: [AgentRule]
    public var outcome: AgentRulesLoadOutcome

    public init(rules: [AgentRule], outcome: AgentRulesLoadOutcome) {
        self.rules = rules
        self.outcome = outcome
    }
}

/// Loads, merges, and saves the user-editable agent allowlist layered on top
/// of `AgentRegistry.builtIn`.
///
/// `AgentRegistry.builtIn` is compiled into the binary precisely because a
/// missing or malformed resource file must never mean silently detecting
/// nothing -- silent non-detection is this app's worst failure mode (see
/// that property's doc comment). This type exists to add user edits *on top
/// of* that guarantee, not to weaken it: every failure path here falls back
/// to the built-ins untouched, and callers get an `AgentRulesLoadOutcome` to
/// surface instead of a swallowed error.
public struct AgentRulesStore: Sendable {
    private let source: any AgentRulesFileSource

    public init(source: any AgentRulesFileSource = LiveAgentRulesFileSource()) {
        self.source = source
    }

    /// Loads user rules and layers them onto the built-ins. Never throws and
    /// never returns fewer rules than `AgentRegistry.builtIn` alone would --
    /// every error path below falls back to exactly that.
    public func load() -> AgentRulesLoadResult {
        guard source.fileExists() else {
            return AgentRulesLoadResult(rules: AgentRegistry.builtIn, outcome: .fileAbsent)
        }
        guard let data = source.readFile() else {
            return AgentRulesLoadResult(
                rules: AgentRegistry.builtIn,
                outcome: .failed(reason: "agents.json exists but could not be read"))
        }
        do {
            let userRules = try JSONDecoder().decode([AgentRule].self, from: data)
            return AgentRulesLoadResult(
                rules: Self.layer(builtIn: AgentRegistry.builtIn, user: userRules),
                outcome: .loaded(userRuleCount: userRules.count))
        } catch {
            // Any decode failure -- garbage bytes, `{}` instead of an array,
            // a rule missing `command` -- lands here. Whatever the shape of
            // the mistake, the response is the same: built-ins intact, and
            // an honest reason a human can read.
            return AgentRulesLoadResult(
                rules: AgentRegistry.builtIn,
                outcome: .failed(reason: String(describing: error)))
        }
    }

    /// Saves the user's own rules (not the merged result of `load()`) back
    /// to disk. Returns whether the write actually landed.
    @discardableResult
    public func save(_ rules: [AgentRule]) -> Bool {
        guard let data = try? Self.encoder.encode(rules) else { return false }
        return source.writeFile(data)
    }

    /// The built-ins as JSON, so a user opening agents.json for the first
    /// time starts from a correct, complete example instead of a blank page
    /// (requirement 6). Decoding this output reproduces
    /// `AgentRegistry.builtIn` exactly -- see the round-trip test.
    public static func exportBuiltIn() throws -> Data {
        try encoder.encode(AgentRegistry.builtIn)
    }

    /// Layers user rules onto the built-ins: a user rule whose `id` matches
    /// a built-in replaces it in place (how a user disables a noisy default
    /// or retunes its match); everything else is appended in the order
    /// given. Never mutates `AgentRegistry.builtIn` itself, and an empty
    /// `user` array is a no-op -- the built-ins pass through unchanged
    /// rather than something that could read as "everything disabled".
    static func layer(builtIn: [AgentRule], user: [AgentRule]) -> [AgentRule] {
        // Built-in ids are unique (enforced by AgentRegistryBuiltInTests),
        // so seeding the dictionary from them can't collide.
        var byID = Dictionary(uniqueKeysWithValues: builtIn.map { ($0.id, $0) })
        var order = builtIn.map(\.id)
        for rule in user {
            if byID[rule.id] == nil {
                order.append(rule.id)
            }
            byID[rule.id] = rule
        }
        return order.compactMap { byID[$0] }
    }

    /// Pretty-printed and key-sorted: this file is meant to be hand-edited,
    /// not just machine-round-tripped.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

/// The real filesystem, via `FileManager`. Thin by design: verified by hand,
/// not unit tested, per project convention (see `LiveClaudeSessionFileSource`,
/// `LiveSleepOverrideFileSource`).
public struct LiveAgentRulesFileSource: AgentRulesFileSource {
    private let path: String

    public init(
        path: String = NSHomeDirectory() + "/Library/Application Support/MacAlive/agents.json"
    ) {
        self.path = path
    }

    public func fileExists() -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func readFile() -> Data? {
        try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    public func writeFile(_ data: Data) -> Bool {
        do {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
