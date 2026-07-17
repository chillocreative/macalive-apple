import Foundation

/// Pure presentation logic for the Settings window, mirroring
/// `SleepStatusText.swift`'s own reasoning: the `MacAlive` app target has no
/// test target, so any string composed there is unverifiable by the suite.
/// These are total, side-effect-free functions of their inputs -- see
/// `SettingsStatusTextTests.swift` -- with `SettingsView` left as a thin
/// binding that just calls them.
extension AgentRulesLoadOutcome {
    /// What Settings tells the user about the last time it tried to read
    /// `agents.json`. Per the brief for `AgentRulesStore`: if someone typo'd
    /// their JSON, this text is the only place they will ever find out --
    /// `.failed` surfaces `reason` verbatim rather than a generic message
    /// that would look identical to "nothing is wrong."
    public var displayText: String {
        switch self {
        case .fileAbsent:
            return "Using the built-in agent list only — no agents.json file found."
        case .loaded(let userRuleCount):
            return userRuleCount == 1
                ? "Loaded 1 custom rule from agents.json."
                : "Loaded \(userRuleCount) custom rules from agents.json."
        case .failed(let reason):
            return "Could not read agents.json, so only the built-in agent list is active: \(reason)"
        }
    }
}

extension LaunchAtLoginState {
    /// The explanatory caption Settings shows under the "Launch at Login"
    /// toggle, or `nil` when the toggle needs no further explanation.
    /// `.enabled`/`.disabled` render the toggle plainly and honestly on
    /// their own -- on for on, off for off -- so neither needs one.
    ///
    /// `.requiresApproval` renders the toggle as ON (`launchAtLoginIsOn`'s
    /// own doc comment explains why) with nothing else on screen saying WHY
    /// it isn't actually running yet; this caption is that explanation.
    ///
    /// `.unavailable` (Finding 4) used to render as a plain OFF toggle with
    /// no caption at all -- visually identical to the user having simply
    /// chosen off, even though `LaunchAtLoginState`'s own doc comment says
    /// the two are deliberately different values: `.disabled` means "the
    /// user chose off," `.unavailable` means the OS could not resolve the
    /// service at all. A plain off toggle there silently misreports that as
    /// the user's own unremarkable choice, so the caption stays.
    ///
    /// Its wording, though, is deliberately thin on cause. `.unavailable` is
    /// `SMAppService.Status.notFound`, which proves only that the service
    /// cannot be resolved right now. It is NOT a report of a failed
    /// registration -- so this must not say one was attempted -- and the
    /// earlier text's "expected from a dev build" story was refuted on
    /// hardware: `register()` from a `.build` bundle succeeded and put a real
    /// login item on the machine. All that is honestly known here is the
    /// negative fact, so that is all this claims; the `/Applications` hint is
    /// hedged because it is a possibility, not a diagnosis.
    public var loginItemCaption: String? {
        switch self {
        case .enabled, .disabled:
            return nil
        case .requiresApproval:
            return "Needs approval in System Settings > General > Login Items."
        case .unavailable:
            return
                "macOS can't find a login-item registration for MacAlive — which is not the same as you turning it off. Turning this on will try to create one; if it doesn't stick, MacAlive may need to be in /Applications."
        }
    }
}

extension SleepOverrideStatus {
    /// Why Task 5c's Uninstall button is disabled while this is the
    /// override's current status, or `nil` when uninstalling is safe. See
    /// `SettingsViewModel.canUninstall`'s own doc comment for the full
    /// reasoning on why every case but `.off` refuses.
    public var uninstallRefusalReason: String? {
        switch self {
        case .off:
            return nil
        case .on:
            return
                "Uninstall is disabled while lid-close protection is on — removing the sudoers rule would take away the only way to turn it back off. Turn off lid-close protection first, then try again."
        case .stranded:
            return
                "Uninstall is disabled: MacAlive could not confirm the Mac can sleep again. Reboot to force sleep now, or wait for lid-close protection to recover on its own, before uninstalling."
        case .failed:
            return
                "Uninstall is disabled until MacAlive confirms lid-close protection is fully off. Try again in a moment."
        }
    }
}
