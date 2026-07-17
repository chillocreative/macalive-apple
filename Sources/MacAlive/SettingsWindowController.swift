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
    /// Set at the end of `init(coordinator:)`, after delegating to
    /// `NSWindowController`'s own designated `init(window:)` -- see that
    /// call site for why this can't just be a `let` set beforehand: adding
    /// a *new* designated initializer here would also require overriding
    /// `NSWindowController`'s `required init?(coder:)`, which is more
    /// machinery than this one extra property is worth. `show()` is the
    /// only thing that reads it, and it is always called well after
    /// `init(coordinator:)` has returned, so this is never read as `nil` in
    /// practice.
    private var viewModel: SettingsViewModel?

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
        self.viewModel = viewModel
    }

    /// Brings the window to front and gives it focus, after refreshing the
    /// two pieces of state Settings has no other way to learn about
    /// changing behind the app's back: whether the sudoers rule is still on
    /// disk (Finding 3 -- `rm /etc/sudoers.d/macalive` by hand, or any time
    /// since the last time this window was shown, would otherwise leave
    /// `sudoersInstalled` stale indefinitely) and the login-item state
    /// (Finding 5 -- the user flipping it in System Settings > General >
    /// Login Items). Both used to be refreshed only via `SettingsView`'s own
    /// `.onAppear`, which -- because `isReleasedWhenClosed = false` above
    /// keeps the hosting view alive across a close -- fires once per app
    /// launch, not once per time this window is reopened. `show()` is the
    /// call site that actually runs every time, so the refresh belongs
    /// here instead. `NSApp.activate` is what actually matters for
    /// activation: an `LSUIElement` (accessory) app's windows do not
    /// reliably become key on their own the way a regular app's would --
    /// see this file's own header comment on why this project builds its
    /// own window rather than trusting a Settings scene to handle
    /// activation for it. Verified on real hardware, not by reasoning about
    /// `LSUIElement` activation.
    func show() {
        viewModel?.refreshSudoersInstalled()
        viewModel?.refreshLaunchAtLoginState()
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
