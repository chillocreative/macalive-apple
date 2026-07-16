import Foundation
import MacAliveCore
import SwiftUI

struct MenuBarView: View {
    @ObservedObject var coordinator: Coordinator

    /// Non-Claude agents (aider, codex, …) have no `.claude/projects`
    /// transcript to read, so unlike Claude they can only be shown by name —
    /// there is no richer fact available for them.
    private var nonClaudeAgents: [DetectedAgent] {
        coordinator.agents.filter { !$0.isClaudeCodeFamily }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MacAlive")
                .font(.headline)

            // Name the mechanism, not a vague "awake" — an assertion and a pmset
            // override protect against very different things.
            Label(coordinator.decision.statusText, systemImage: coordinator.decision.symbolName)
                .font(.subheadline)
                .foregroundStyle(coordinator.decision == .idle ? .secondary : .primary)
                // The status text can run to "Awake — idle sleep blocked (lid
                // must stay open)"; without this it silently truncates inside
                // the fixed-width frame below instead of wrapping.
                .fixedSize(horizontal: false, vertical: true)

            // On battery, every IOPM assertion fails immediately
            // (kAssertionTypeNotValidOnBatt) — only `pmset disablesleep`
            // (phase 4) can hold the machine awake in that state. The user
            // needs to see which power state they're in now to make sense of
            // whether the status line above can actually be trusted.
            Text(coordinator.powerSource.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)

            if !coordinator.sessions.isEmpty {
                Divider()
                // "Recent", not "running": these come from transcript mtimes in
                // ~/.claude/projects, which say nothing about whether a process
                // is alive. Linking a session to a pid would need each process's
                // cwd, which we don't read. Claiming liveness we can't prove is
                // exactly the dishonesty this app exists to avoid.
                Text("Recent sessions")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                ForEach(coordinator.sessions) { session in
                    Text(sessionLine(session))
                        .font(.caption)
                        .lineLimit(1)
                }
            }

            if !nonClaudeAgents.isEmpty {
                Divider()
                ForEach(nonClaudeAgents) { agent in
                    Text(agent.name)
                        .font(.caption)
                }
            }

            Divider()

            Button("Quit MacAlive") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
    }

    private func sessionLine(_ session: ClaudeSession) -> String {
        let relativeTime = Self.relativeTimeFormatter.localizedString(
            for: session.lastActive, relativeTo: Date())
        return "\(session.displayPath(home: NSHomeDirectory())) — active \(relativeTime)"
    }

    // A Foundation formatter, not hand-rolled arithmetic: it already knows
    // how to phrase "2 minutes ago" vs "yesterday" vs "3 days ago" correctly
    // across locales.
    private static let relativeTimeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()
}

extension SleepDecision {
    var statusText: String {
        switch self {
        case .idle:
            "Idle — no agents detected"
        case .assertionOnly:
            "Awake — idle sleep blocked (lid must stay open)"
        case .assertionPlusOverride:
            "Awake — idle sleep blocked, lid close overridden"
        case .needsSudoers:
            "Awake — idle sleep blocked; lid protection needs setup"
        }
    }
}

extension PowerSource {
    var statusText: String {
        switch self {
        case .ac:
            "On AC power"
        case .battery:
            "On battery power"
        case .unknown:
            "Power source unknown"
        }
    }
}
