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
