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

Remove it with Settings → Uninstall, or `sudo rm /etc/sudoers.d/macalive`.

**Crash safety.** A marker file is written *before* the flag is set and deleted only *after* a confirmed-successful clear, so a `kill -9` can't leave your Mac permanently unable to sleep — the next launch sees the marker and recovers. If recovery ever fails, the app says so in the menu with a warning icon rather than reporting a comfortable lie. Verified by actually killing it.

**Uninstall refuses while protection is on.** Removing the sudoers rule would remove the only means of turning the flag back off — stranding the Mac awake until a reboot. Settings greys the button and explains why.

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
