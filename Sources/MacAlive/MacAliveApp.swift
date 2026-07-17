import MacAliveCore
import SwiftUI

@main
struct MacAliveApp: App {
    // Runs eagerly at process launch (unlike MenuBarExtra(.window)'s lazily
    // built content) and is what actually owns startup/termination now --
    // see AppDelegate's own doc comment.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // .window, not .menu: the .menu style blocks the runloop and ignores isPresented.
        MenuBarExtra {
            MenuBarView(coordinator: appDelegate.coordinator)
        } label: {
            MenuBarLabel(coordinator: appDelegate.coordinator)
        }
        .menuBarExtraStyle(.window)
    }
}

/// A genuine View, not a bare `Image(...)` built inline in the scene
/// closure above -- `@ObservedObject` here is what actually subscribes to
/// `coordinator`'s published changes. `AppDelegate` is a plain
/// `NSApplicationDelegate`, not an `ObservableObject`, so without this
/// SwiftUI would have no way to know the menu bar icon needs to update
/// when `decision` changes.
///
/// This label still builds eagerly, exactly as it did before phase 4 -- the
/// laziness this project has worked around belongs to
/// `MenuBarExtra(.window)`'s CONTENT (the popover), never its label.
/// Startup itself has moved to `AppDelegate.applicationDidFinishLaunching`,
/// not here; nothing about this view starts or stops the poll.
private struct MenuBarLabel: View {
    @ObservedObject var coordinator: Coordinator

    var body: some View {
        Image(systemName: coordinator.decision.symbolName(overrideStatus: coordinator.overrideStatus))
    }
}

extension SleepDecision {
    /// `.stranded` overrides whatever this decision would otherwise show,
    /// for the same reason `MenuBarView`'s `statusText(overrideStatus:)`
    /// checks it first and unconditionally -- see that doc comment and
    /// `SleepOverrideStatus.stranded`'s own for why this can't wait for
    /// `decision` to happen to be one that already looks at override
    /// status.
    func symbolName(overrideStatus: SleepOverrideStatus) -> String {
        guard overrideStatus != .stranded else { return "exclamationmark.triangle.fill" }
        return self == .idle ? "cup.and.saucer" : "cup.and.saucer.fill"
    }
}
