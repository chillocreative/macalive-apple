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
            // override protect against very different things. Also takes
            // overrideStatus, not just decision: decision is SleepPolicy's
            // pure statement of what SHOULD be held, and would keep claiming
            // "lid close overridden" even if the privileged pmset command
            // underneath it just failed. Silently claiming protection the
            // user does not have is exactly the dishonesty this app exists
            // to avoid.
            Label(
                coordinator.decision.statusText(overrideStatus: coordinator.overrideStatus),
                systemImage: coordinator.decision.symbolName(overrideStatus: coordinator.overrideStatus)
            )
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

            // Default off, per this toggle's own brief: turning it on can
            // leave the Mac unable to sleep at all if the app later dies
            // badly, so it must never be silently defaulted on. Turning it
            // on when sudoers isn't installed yet routes through
            // `setLidProtectionOn`, which offers the one-time install
            // prompt; cancelling it is a normal outcome and leaves this
            // toggle truthfully back at off, not stuck claiming success.
            Toggle(
                "Lid-close protection",
                isOn: Binding(
                    get: { coordinator.lidProtectionOn },
                    set: { newValue in
                        Task { await coordinator.setLidProtectionOn(newValue) }
                    }
                )
            )
            .font(.subheadline)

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
                        // Truncate the head, not the tail: a path's leading
                        // directories are the throwaway part, while the project
                        // name and the "active N ago" at the end are the whole
                        // reason the line exists. Tail truncation clipped
                        // exactly the information the user came for.
                        .truncationMode(.head)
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
        // .abbreviated ("13 sec. ago"), not .full ("13 seconds ago"): the full
        // style pushed the line past the menu's width and got clipped.
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}

extension SleepDecision {
    /// `overrideStatus` is `Coordinator.overrideStatus` -- the override's
    /// OWN bookkeeping, not this decision. For `.assertionPlusOverride`,
    /// SleepPolicy has already decided the override SHOULD be held, but
    /// that says nothing about whether the privileged `pmset` command
    /// underneath it actually succeeded; only `overrideStatus` knows that.
    func statusText(overrideStatus: SleepOverrideStatus) -> String {
        // Checked before the switch below, unconditionally: `.stranded`
        // means launch-time recovery already found (and failed to clear) a
        // previous run's leftover kernel state -- true regardless of
        // whatever THIS session's `decision` currently is. A Mac that
        // cannot sleep because of us, while this label says "Idle" or
        // anything else that implies nothing is wrong, is exactly the
        // dishonesty this app exists to avoid -- see
        // `SleepOverrideStatus.stranded`'s own doc comment.
        guard overrideStatus != .stranded else {
            return
                "Mac may be unable to sleep — a lid-close override from a previous run could not be cleared. Reboot to force sleep, or reinstall the sudoers rule and relaunch MacAlive."
        }
        switch self {
        case .idle:
            return "Idle — no agents detected"
        case .assertionOnly:
            return "Awake — idle sleep blocked (lid must stay open)"
        case .assertionPlusOverride:
            return overrideStatus == .on
                ? "Awake — idle sleep blocked, lid close overridden"
                : "Awake — idle sleep blocked; lid-close override failed (lid must stay open)"
        case .needsSudoers:
            return "Awake — idle sleep blocked; lid protection needs setup"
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
