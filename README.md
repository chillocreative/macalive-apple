# MacAlive

macOS menu bar app that stops your Mac sleeping while Claude Code, Cursor, or Aider are running, and lets it sleep the instant they're done. Optional lid-close protection through a tightly-scoped `pmset` rule, with crash-safe recovery.

The problem it solves: a long agent session dies when the Mac sleeps — especially when you close the lid.

## The finding that shaped this app

**No `IOPMAssertion` can keep a Mac awake when the lid closes.** Not one. Apps that claim otherwise are wrong, and this was worth establishing before writing any code, because it decides the entire design.

The evidence is in xnu's `iokit/Kernel/IOPMrootDomain.cpp`: closing the lid triggers a *demand sleep* (`kIOPMSleepReasonClamshell`), not an *idle sleep*. Its gate, `checkSystemSleepAllowed(0, 0)`, checks only `gSleepDisabledFlag` and `userDisabledAllSleep` — that is, `pmset disablesleep` — and then hits `if (options == 0) break;`, **skipping the assertion check entirely**. Apple's own header agrees: *"The system may still sleep for lid close, Apple menu, low battery, or other sleep reasons."*

The real lid-close lever (`kIOPMAssertionAppliesOnLidClose`) is gated behind the private entitlement `com.apple.private.iokit.assertonlidclose`. Apple only.

So here is the honest matrix:

| Situation | Mechanism | Works? |
|---|---|---|
| Lid open, AC or battery | `PreventUserIdleSystemSleep` | Yes — no root needed |
| Lid closed + external display + AC | Apple's own clamshell mode | Yes — nothing to do |
| Lid closed, no external display | `PreventSystemSleep` (AC only) | Partially — dark wake only, no guarantee |
| **Lid closed, no display, guaranteed** | `pmset -a disablesleep 1` | Yes — **requires root** |
| Lid closed on battery | every assertion fails (`kAssertionTypeNotValidOnBatt`) | Only `disablesleep` |

That is why lid-close protection needs a sudoers rule. It isn't a shortcut or a battery-mode nicety — it is the only mechanism that works at all, even on AC.

`pmset -a disablesleep 1` is undocumented (absent from the man page; visible in `strings /usr/bin/pmset`) and some write-ups claim it stopped working on Apple Silicon. It was verified directly on macOS 26.5.2 arm64: the `SleepDisabled` flag really does flip both ways. The xnu reading was right; those write-ups are wrong.

## What it does

- Scans processes every 5s and holds a `PreventUserIdleSystemSleep` assertion while any known agent runs, releasing it when the last one exits.
- Ships **41 built-in rules** covering Claude Code, Codex, Cursor Agent, Aider, Gemini CLI, Goose, Amp, OpenCode, Crush, Cline, Copilot CLI, Windsurf, Devin, Factory Droid, Amazon Q, and the rest — including the same agents when a package manager leaves them running under `node` or `python`, where the bare host process name tells you nothing. Long-running servers like `ollama serve` are deliberately excluded: they'd pin the machine awake forever.
- Custom rules via an editable allowlist (`~/Library/Application Support/MacAlive/agents.json`).
- Shows live Claude Code sessions and the current power source (AC/battery).
- Optional lid-close protection, off by default.

Agents are matched on their **argv**, never on `p_comm`. Claude Code's `p_comm` is its version number (e.g. `2.1.210`), because `~/.local/bin/claude` execs a version-named binary — so gating on the command name silently fails.

## Requirements

- A Swift 6 toolchain.
- **Only ever built and run on macOS 26.5.2, Apple Silicon.** `Package.swift` sets a deployment target of macOS 13, but nothing below 26 and nothing on Intel has been tested. That is a deployment target, not a support claim — treat everything else as unknown. In particular, `pmset disablesleep` is undocumented and was only confirmed to work on macOS 26; whether older versions behave the same is exactly the kind of thing this project won't assert without checking.

## Build

```bash
./Scripts/build.sh && open .build/MacAlive.app
```

That produces an ad-hoc signed `.app`, which is all you need to run it on your own machine. Run the tests with `swift test`.

## Lid-close protection, and the root it needs

Off by default. Turning it on installs a single line at `/etc/sudoers.d/macalive`, via the standard macOS admin prompt, so the app can toggle the flag without asking for your password on every agent start.

The rule is scoped to `pmset -a disablesleep` **and nothing else**. That narrowness is verified live, not asserted:

```
sudo -n /usr/bin/pmset -a disablesleep 1   # works, no password
sudo -n /usr/bin/pmset -a hibernatemode 0  # still demands a password
sudo -n whoami                             # still demands a password
```

Every other `pmset` subcommand, and every other binary, is untouched — the grant is one command with one argument, not "pmset" and not "root".

Removing it has an ordering hazard that costs you a reboot if you get it wrong — see [Uninstall](#uninstall).

**Crash safety.** A marker file is written *before* the flag is set and deleted only *after* a confirmed-successful clear, so a `kill -9` can't leave your Mac permanently unable to sleep — the next launch sees the marker and recovers. If recovery ever fails, the app says so in the menu with a warning icon rather than reporting a comfortable lie. Verified by actually killing it.

**Uninstall refuses while protection is on.** Removing the sudoers rule would remove the only means of turning the flag back off — stranding the Mac awake until a reboot. Settings greys the button and explains why.

## Uninstall

**Order matters, and getting it wrong costs you a reboot.** `/etc/sudoers.d/macalive` is the only thing that can run `pmset -a disablesleep 0` without a password. Remove it while the flag is still set and nothing can clear it — not the app, not a relaunch's recovery, not you without an admin password — and your Mac cannot sleep at all (lid close, Apple menu, critical battery, nothing) until you reboot. **Clear the flag first, remove the rule second.**

```bash
./Scripts/uninstall.sh                  # keeps agents.json
./Scripts/uninstall.sh --purge-config   # removes it too
./Scripts/uninstall.sh --dry-run        # show the plan, change nothing
```

The script quits MacAlive with SIGTERM — which is what triggers the app's own cleanup — then clears `SleepDisabled` *through the rule while the rule still exists*, verifies it reads 0, and only then removes the rule, the marker, and the bundle. If it cannot get the flag to 0 it removes **nothing** and tells you why. It never force-kills the app: `SIGKILL` skips the cleanup and causes the exact stranding the script exists to prevent.

### What MacAlive leaves on your Mac

| | Path | Removed by |
|---|---|---|
| sudoers rule | `/etc/sudoers.d/macalive` — 0440 root:wheel, one line, names your username (no app path, so moving the app doesn't affect it) | Settings → Uninstall, or the script |
| recovery marker | `~/Library/Application Support/MacAlive/override.json` — present only while lid protection is on | a clean quit, or the script |
| your allowlist | `~/Library/Application Support/MacAlive/agents.json` | the script, with `--purge-config` |
| kernel flag | `SleepDisabled` — machine-wide, **not a file**, **not** removed by deleting the app; resets on reboot | a clean quit, or the script |
| login item | `SMAppService` (`com.macalive.app`) — off unless you enabled it | **only** the app itself, or System Settings |
| the app | `/Applications/MacAlive.app` | you, or the script |

The IOKit assertion needs no cleanup — it lives in the process and dies with it.

### What Settings → Uninstall does *not* do

It removes the sudoers rule **and nothing else**. It does not delete `override.json`, `agents.json`, the login item, or the app bundle. It is a permission revoke, not an uninstaller.

The **login item cannot be removed by any script**, including this one. `SMAppService` state lives in a private macOS database with no supported command-line interface (`sfltool resetbtm` would reset *every* app's login item on the machine). Only MacAlive can unregister itself cleanly — so if you enabled Launch at Login, turn it off **before** you delete the app.

### By hand

1. **System Settings → General → Login Items & Extensions** — turn MacAlive off. Do this first; only the app can unregister cleanly, and deleting it takes that route away.
2. **Quit MacAlive from its menu bar icon.** That clears the flag and deletes the marker. Do not force-quit.
3. **Verify the flag is actually clear** — do not skip this, it is the whole hazard:
   ```bash
   pmset -g | grep -i SleepDisabled      # want 0, or no such line
   ```
   If it still says `1`: `sudo /usr/bin/pmset -a disablesleep 0`
4. **Only now** remove the rule: `sudo rm /etc/sudoers.d/macalive`
5. `rm -rf /Applications/MacAlive.app`
6. `rm -rf ~/Library/Application\ Support/MacAlive` — note this is your `agents.json` too.

If you ever do strip the rule with the flag still set: **reboot**. `SleepDisabled` is kernel state and does not survive a boot. That is the floor this whole design falls back to, not the plan.

## What it will not do

- **Run sandboxed.** The App Sandbox blocks process scanning and `pmset` outright, so a Mac App Store build cannot exist. Sandboxing would also relocate `NSHomeDirectory()`, orphaning the recovery marker and stranding a Mac that depended on it.
- **Keep a Mac awake on a closed lid without root.** See above. Nothing can.
- **Claim a state it hasn't verified.** The design rule throughout is that the app must never say sleep is blocked when it isn't. Status strings are pure functions in `MacAliveCore` and unit tested, because two early bugs shipped past a green suite by living in the untested UI layer.

## Status

Feature-complete for its own author's use. Distribution is deliberately unfinished: `Scripts/notarize.sh` is written but **has never been run** — notarization needs a paid Developer ID. Its assumptions (notably that no hardened-runtime entitlement is required, since the app spawns `osascript` as a subprocess rather than sending Apple events itself) are reasoning, not evidence, and are marked as such in the script.

218 tests, zero warnings.

## Prior art

An independent reimplementation of what [Agent Caffeine](https://caffeinagent.com) sells, written from primary sources — Apple's SDK headers, xnu, and powerd — rather than from its behaviour. That research is what turned up the lid-close claim above.

## License

[MIT](LICENSE).
