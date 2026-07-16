import MacAliveCore
import SwiftUI

struct MenuBarView: View {
    @ObservedObject var coordinator: Coordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MacAlive")
                .font(.headline)

            // Name the mechanism, not a vague "awake" — an assertion and a pmset
            // override protect against very different things.
            Label(coordinator.decision.statusText, systemImage: coordinator.decision.symbolName)
                .font(.subheadline)
                .foregroundStyle(coordinator.decision == .idle ? .secondary : .primary)

            if !coordinator.agents.isEmpty {
                Divider()
                ForEach(coordinator.agents) { agent in
                    HStack {
                        Text(agent.name)
                        Spacer()
                        Text("pid \(agent.pid)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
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
        .frame(width: 260, alignment: .leading)
    }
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
