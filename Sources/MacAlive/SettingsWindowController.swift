import AppKit
import MacAliveCore
import SwiftUI

/// Owns the Settings window's lifecycle. Built by hand with a plain
/// `NSWindow` -- **not** SwiftUI's `Settings` scene, `SettingsLink`, or
/// `openSettings`. The project's research found those break differently on
/// every OS version when opened from an `LSUIElement` `MenuBarExtra` app,
/// and `openSettings` fails outright on macOS 26. `AppDelegate.showSettings()`
/// is the only call site.
@MainActor
final class SettingsWindowController: NSWindowController {
    convenience init(coordinator: Coordinator) {
        let viewModel = SettingsViewModel(coordinator: coordinator)
        let hosting = NSHostingController(rootView: SettingsView(viewModel: viewModel))
        let window = NSWindow(contentViewController: hosting)
        window.title = "MacAlive Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 480, height: 580))
        window.center()
        // Closing the window (the red traffic-light button) must not
        // deallocate it. This is an LSUIElement app with no Dock icon and no
        // other window to hold focus -- AppDelegate's own reference to this
        // controller is the only thing keeping it around, and the whole
        // point of reusing it on a second "Settings…" click is that it
        // still exists. Without this, `isReleasedWhenClosed`'s default
        // (`true`) would free the window on close, and AppDelegate's stale
        // reference would build a second, indistinguishable window next
        // time -- not "focus the existing one."
        window.isReleasedWhenClosed = false
        self.init(window: window)
    }

    /// Brings the window to front and gives it focus. `NSApp.activate` is
    /// what actually matters here: an `LSUIElement` (accessory) app's
    /// windows do not reliably become key on their own the way a regular
    /// app's would -- see this file's own header comment on why this
    /// project builds its own window rather than trusting a Settings scene
    /// to handle activation for it. Verified on real hardware, not by
    /// reasoning about `LSUIElement` activation.
    func show() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
