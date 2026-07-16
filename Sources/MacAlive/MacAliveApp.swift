import MacAliveCore
import SwiftUI

@main
struct MacAliveApp: App {
    @StateObject private var coordinator = Coordinator(
        scanner: ProcessScanner(), assertion: PowerAssertion())

    var body: some Scene {
        // .window, not .menu: the .menu style blocks the runloop and ignores isPresented.
        MenuBarExtra {
            MenuBarView(coordinator: coordinator)
        } label: {
            // The poll starts from the label, not the popover contents: with
            // .window style the contents are built lazily on first click, so
            // starting there left the app doing nothing until the user opened it.
            Image(systemName: coordinator.decision.symbolName)
                .task { await coordinator.start() }
        }
        .menuBarExtraStyle(.window)
    }
}

extension SleepDecision {
    var symbolName: String {
        self == .idle ? "cup.and.saucer" : "cup.and.saucer.fill"
    }
}
