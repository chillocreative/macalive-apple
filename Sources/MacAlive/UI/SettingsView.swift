import MacAliveCore
import SwiftUI

/// A thin binding over `SettingsViewModel` -- all the logic (uninstall
/// safety, allowlist loading/saving, launch-at-login state mapping) lives in
/// `MacAliveCore` where it's unit tested. This view only lays it out. See
/// `SettingsViewModel`'s own doc comment for why: the `MacAlive` target has
/// no test target, which is exactly how two earlier UI bugs shipped past a
/// green suite.
struct SettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel

    /// Marks which rows in `editableRules` came from `AgentRegistry.builtIn`
    /// -- pure display information (Part C: "show the built-in rules and
    /// the user's own"), not the kind of decoration ("icons, animation")
    /// this window is asked to avoid.
    private static let builtInRuleIDs: Set<String> = Set(AgentRegistry.builtIn.map(\.id))

    var body: some View {
        Form {
            lidCloseProtectionSection
            launchAtLoginSection
            allowlistSection
        }
        .padding()
        .frame(width: 480, height: 580)
        // Deliberately no `.onAppear` refresh here (Finding 5):
        // `SettingsWindowController` sets `isReleasedWhenClosed = false`, so
        // closing this window (the red traffic-light button) leaves this
        // hosting view in the view hierarchy rather than tearing it down --
        // `.onAppear` then fires once per app launch, not once per time the
        // window is (re)shown, silently defeating the "re-read every time
        // this window becomes visible" doc comment on
        // `refreshLaunchAtLoginState()`/`refreshSudoersInstalled()`.
        // `SettingsWindowController.show()` -- the one call site that
        // actually runs every time this window is (re)opened -- is what
        // calls both instead.
    }

    // MARK: - Part B: sudoers install / uninstall

    private var lidCloseProtectionSection: some View {
        Section("Lid-close protection") {
            Label(
                viewModel.sudoersInstalled ? "Sudoers rule installed" : "Sudoers rule not installed",
                systemImage: viewModel.sudoersInstalled ? "checkmark.circle" : "xmark.circle"
            )
            .foregroundStyle(viewModel.sudoersInstalled ? .primary : .secondary)

            if let reason = viewModel.uninstallRefusalReason, viewModel.sudoersInstalled {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Install") {
                    Task { await viewModel.install() }
                }
                .disabled(viewModel.sudoersInstalled)

                Button("Uninstall") {
                    Task { await viewModel.uninstall() }
                }
                .disabled(!viewModel.sudoersInstalled || !viewModel.canUninstall)
            }

            if let result = viewModel.lastInstallResult {
                Text(installResultText(result))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let outcome = viewModel.lastUninstallOutcome {
                Text(uninstallOutcomeText(outcome))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func uninstallOutcomeText(_ outcome: SettingsViewModel.UninstallOutcome) -> String {
        switch outcome {
        case .succeeded:
            return "Sudoers rule removed."
        case .cancelled:
            return "Uninstall cancelled."
        case .failed:
            return "Uninstall failed. Try again."
        case .refusedOverrideActive:
            return viewModel.uninstallRefusalReason ?? "Uninstall is currently disabled."
        }
    }

    // A cancelled install auth prompt is a normal outcome, same principle as
    // uninstall's own -- reported plainly, not as an error.
    private func installResultText(_ result: SudoersOperationResult) -> String {
        switch result {
        case .succeeded:
            return "Sudoers rule installed."
        case .cancelled:
            return "Install cancelled."
        case .failed:
            return "Install failed. Try again."
        case .unsafeUsername:
            return "Install refused: your username can't be safely used in a sudoers rule."
        }
    }

    // MARK: - Part D: launch at login

    private var launchAtLoginSection: some View {
        Section("Launch at Login") {
            Toggle(
                "Launch MacAlive at login",
                isOn: Binding(
                    get: { viewModel.launchAtLoginIsOn },
                    set: { viewModel.setLaunchAtLogin($0) }
                ))

            // Finding 4: `.unavailable` used to render as a plain OFF
            // toggle with no explanation at all, indistinguishable from the
            // user having simply chosen off -- see
            // `LaunchAtLoginState.loginItemCaption`'s own doc comment for
            // why that's a lie. Reading the caption through that single
            // pure function (rather than special-casing `.requiresApproval`
            // here directly, as this used to) is what makes `.unavailable`
            // get the same treatment for free.
            if let caption = viewModel.launchAtLoginState.loginItemCaption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = viewModel.launchAtLoginError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - Part C: the allowlist editor

    private var allowlistSection: some View {
        Section("Agent Allowlist") {
            // Tells the truth about the file: a typo'd agents.json must not
            // look identical to "everything is fine" -- this is the only
            // place a user will ever find out.
            Text(viewModel.rulesLoadOutcome.displayText)
                .font(.caption)
                .foregroundStyle(.secondary)

            // Finding 2(a): "everything off" must not look identical to
            // "MacAlive is broken" -- this is the only place a user would
            // otherwise ever find out no agent will be detected at all.
            if viewModel.allRulesDisabled {
                Text(
                    "No agents are enabled. MacAlive will not detect any agent running, and your Mac may sleep during a run."
                )
                .font(.caption)
                .foregroundStyle(.red)
            }

            List {
                ForEach($viewModel.editableRules) { $rule in
                    HStack {
                        Toggle("", isOn: $rule.enabled)
                            .labelsHidden()
                        TextField("Name", text: $rule.name)
                        TextField("Command", text: $rule.command)
                        Text(Self.builtInRuleIDs.contains(rule.id) ? "built-in" : "custom")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        // Finding 2(b): a built-in can never actually be
                        // deleted (see `SettingsViewModel.removeRule`'s own
                        // doc comment) -- disabling its toggle above is the
                        // supported way to suppress one, so Remove is not
                        // even offered for a built-in row rather than
                        // silently refusing a tap.
                        if !Self.builtInRuleIDs.contains(rule.id) {
                            Button(role: .destructive) {
                                viewModel.removeRule(id: rule.id)
                            } label: {
                                Text("Remove")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(minHeight: 220)

            HStack {
                Button("Add Rule") { viewModel.addRule() }
                Spacer()
                if viewModel.lastSaveSucceeded == false {
                    Text("Save failed.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Button("Save") { viewModel.saveRules() }
            }
        }
    }
}
