import Foundation

/// The privileged command this file may run, behind a protocol so tests never
/// shell out to real `pmset` and never require sudo. Mirrors `ProcessSource`
/// in ProcessScanner.swift and `ClaudeSessionFileSource` in ClaudeSessions.swift.
public protocol PMSetRunning {
    /// Runs one of the only two argument vectors this file ever produces:
    /// `sudo /usr/bin/pmset -a disablesleep 1` when `enable` is true, or
    /// `... disablesleep 0` when false. Task 4b's sudoers rule whitelists
    /// exactly these two literal vectors -- nothing here may ever
    /// interpolate anything else into them; that would turn the rule into a
    /// privilege-escalation hole. Returns whether the command exited zero.
    func run(enable: Bool) -> Bool
}

/// The filesystem facts SleepOverride needs, behind a protocol so the
/// write-before-enable ordering and crash-recovery logic can be tested
/// without ever touching the real state file. Mirrors `ClaudeSessionFileSource`.
public protocol SleepOverrideFileSource {
    func stateFileExists() -> Bool
    /// False on any write failure (disk full, permissions, an
    /// Application Support directory that couldn't be created, ...).
    /// `SleepOverride.enable()` must treat that exactly like a failed enable
    /// and never call `pmset` at all -- see its doc comment for why.
    @discardableResult
    func writeStateFile() -> Bool
    /// False on any delete failure. `SleepOverride` must not then also
    /// believe the kernel state is off -- see `disable()`/`recoverIfNeeded()`.
    @discardableResult
    func removeStateFile() -> Bool
}

/// What `SleepOverride` currently believes the kernel's `disablesleep` state
/// is. A plain `Bool` cannot distinguish "definitely off" from "we tried to
/// turn it on and the command failed" -- and per this file's whole reason
/// for existing, code that cannot tell those apart could report to a user
/// that they have lid-close protection when they do not.
public enum SleepOverrideStatus: Equatable {
    case off
    case on
    /// The most recent `enable()`/`disable()` call failed. Whatever the
    /// kernel's actual state is now, this process's own bookkeeping can no
    /// longer vouch for it -- callers must not read this as `.on`.
    case failed
    /// `recoverIfNeeded()` found a previous run's marker on disk -- proof
    /// that run enabled the override and never got to clean up -- and
    /// could not clear the kernel's `disablesleep` state either (e.g. the
    /// sudoers rule was removed between runs). This is deliberately a
    /// different case from `.failed`: `.failed` means THIS session's own
    /// enable()/disable() attempt didn't take, with no particular reason
    /// to think the kernel disagrees with what this process currently
    /// wants. `.stranded` means the kernel may ALREADY be refusing to
    /// sleep this instant, independent of whatever the current `decision`
    /// says, and this process could not fix it -- the one situation this
    /// whole file exists to make loud rather than silent. The marker is
    /// deliberately kept (`recoverIfNeeded()`'s own next run, and every
    /// `disable()` call this process makes meanwhile, will keep retrying
    /// it -- see `disable()`'s guard, which `.stranded` is written to
    /// avoid short-circuiting). The UI must surface this unconditionally,
    /// not only when the current decision happens to want the override
    /// held.
    case stranded
}

/// Enables and disables `pmset -a disablesleep`, the only mechanism that
/// survives a lid close (an `IOPMAssertion` does not -- see `PowerAssertion`'s
/// own doc comment on why). Unlike an assertion, `disablesleep` is kernel
/// state that outlives this process entirely: if MacAlive enables it and then
/// crashes, is force-quit, or is killed, the machine cannot sleep at all --
/// lid closed, menu, battery critical, nothing -- until the user reboots,
/// with MacAlive no longer running to explain why. That is the single worst
/// thing this app could do to someone, and every method below exists to make
/// it unlikely and, failing that, recoverable:
///
///  - `enable()` writes a marker to disk BEFORE running the privileged
///    command. A crash between those two steps then leaves evidence on disk
///    instead of a stranded Mac with no record of what did it.
///  - `recoverIfNeeded()`, meant to run at the very start of every launch
///    before anything else can call `enable()`, is what reads that evidence
///    and undoes a previous run that never got to clean up.
///  - `release()` is the safe path a `DispatchSourceSignal` handler or
///    `applicationWillTerminate` (wired up in Task 4c) can call on the way
///    out -- but NOT a bare, `signal()`-installed C handler; see its own doc
///    comment for exactly why.
///  - Failing all of that: `disablesleep` is kernel state that resets to
///    `false` on boot, so a reboot always saves the user. That is the floor
///    this design falls back to, not the plan.
///
/// Thread-safe by design, not by accident: Task 4c calls `enable()`/
/// `disable()` from the `@MainActor` `Coordinator` and `release()` from a
/// `DispatchSourceSignal` handler on a separate GCD queue, so this type must
/// tolerate genuinely concurrent callers. See `lock` below for exactly what
/// invariant that enforces.
public final class SleepOverride: @unchecked Sendable {
    private let pmset: any PMSetRunning
    private let fileSource: any SleepOverrideFileSource

    /// Guards `_status` AND serializes the full body of every method below,
    /// not just field access. Each of `enable()`/`disable()`/
    /// `recoverIfNeeded()` is a check-then-act sequence spanning the marker
    /// file and the kernel's `disablesleep` state; if two of those could
    /// interleave (e.g. one thread's `disable()` deleting the marker while
    /// another thread's `enable()` is mid-write) the marker and the kernel
    /// state could disagree with each other -- which, per this whole file's
    /// reason for existing, is how a Mac ends up stranded with no evidence
    /// left to recover from. Holding `lock` across each entire method body
    /// makes "read status, decide, act" atomic as one unit and is also why
    /// `@unchecked Sendable` above is an honest claim rather than a
    /// workaround: `pmset` and `fileSource` are private and reachable only
    /// through these methods, so this lock is the sole gate on every access
    /// to this instance's mutable state, full stop.
    private let lock = NSLock()
    private var _status: SleepOverrideStatus = .off
    public var status: SleepOverrideStatus {
        lock.withLock { _status }
    }

    public init(
        pmset: any PMSetRunning = LivePMSetRunner(),
        fileSource: any SleepOverrideFileSource = LiveSleepOverrideFileSource()
    ) {
        self.pmset = pmset
        self.fileSource = fileSource
    }

    /// Must run before anything else in the process calls `enable()`. If the
    /// state file exists, some previous launch enabled the override and
    /// never got to clean up -- a crash, a force-quit, `kill -9` -- so the
    /// kernel may still be refusing to sleep with nothing left running to
    /// explain why. Undo it: disable, then remove the marker.
    public func recoverIfNeeded() {
        lock.withLock {
            guard fileSource.stateFileExists() else { return }
            guard pmset.run(enable: false) else {
                // The Mac may already be unable to sleep, right now, with
                // this the only launch left to have known that. Silently
                // leaving `_status` at its untouched initial `.off` here
                // would make a confident-looking but false claim that
                // nothing is wrong -- `.stranded` is what lets a caller
                // (Coordinator, then the UI) tell the difference. Leave the
                // marker in place on purpose: this must not silently
                // forget. The NEXT launch's recovery will see the same
                // marker and try again -- and so will every `disable()`
                // call this process makes meanwhile, since `.stranded`,
                // like `.failed`, is not `.off` and so cannot trip
                // `disable()`'s own early-return guard.
                _status = .stranded
                return
            }
            _ = fileSource.removeStateFile()
        }
    }

    /// Turns the override on. Returns whether it actually is on afterward.
    @discardableResult
    public func enable() -> Bool {
        lock.withLock {
            guard _status != .on else {
                // Already on, as far as this instance's own bookkeeping
                // goes -- but that bookkeeping is worthless without the
                // marker on disk, and this class is not the only thing that
                // could have removed it (accidental deletion, a disk
                // problem). If it's gone while we're genuinely still on,
                // silently trusting `_status` here would mean the next
                // launch's `recoverIfNeeded()` finds nothing and never
                // fires -- exactly how a Mac stays stranded forever. Re-
                // assert the marker is still there and restore it if not.
                if !fileSource.stateFileExists() {
                    guard fileSource.writeStateFile() else {
                        // A marker we cannot write means the override must
                        // not be held -- the same principle the main path
                        // below already enforces structurally. Unlike that
                        // path, the kernel is already on here, so "not
                        // held" must be made true rather than merely
                        // assumed: turn it off.
                        if pmset.run(enable: false) {
                            _status = .failed
                        } else {
                            // Both the marker rewrite AND turning the
                            // kernel off just failed: it very likely still
                            // has disablesleep=1, there is nothing on disk
                            // for the next launch to recover from, and we
                            // cannot even leave a note. This is the single
                            // worst state this file exists to avoid --
                            // `.stranded` says so honestly instead of the
                            // `.failed` this branch used to return with the
                            // kernel silently left on.
                            _status = .stranded
                        }
                        return false
                    }
                }
                return true
            }

            // Write BEFORE running the privileged command -- never reorder
            // this for elegance. If the write fails, stop here and never
            // touch kernel state: an enabled override with no marker on
            // disk is exactly the one scenario recoverIfNeeded() cannot
            // recover from, because there would be nothing on disk telling
            // the next launch to look.
            guard fileSource.writeStateFile() else {
                _status = .failed
                return false
            }

            guard pmset.run(enable: true) else {
                // Leave the marker rather than removing it: harmless if the
                // command genuinely did nothing (the next recoverIfNeeded()
                // just runs a redundant, no-op `disablesleep 0`), and safer
                // than deleting it on the chance the command partially took
                // effect despite the nonzero exit.
                _status = .failed
                return false
            }

            _status = .on
            return true
        }
    }

    /// Turns the override off. Returns whether it actually is off afterward.
    @discardableResult
    public func disable() -> Bool {
        lock.withLock {
            // Deliberately not `guard _status == .on`: after a *failed*
            // disable, status is `.failed`, not `.on`, and a caller must be
            // able to retry -- short-circuiting here would silently report
            // success without ever calling pmset again or touching the
            // still-present marker.
            guard _status != .off else { return true }

            guard pmset.run(enable: false) else {
                // The state model this branch used to get wrong: it always
                // set `.failed`, even when `_status` arrived here as
                // `.stranded` (recoverIfNeeded() found a previous run's
                // marker and could not clear it) -- silently downgrading an
                // honest "the Mac may not be able to sleep" to a status that
                // reads as "sleep probably still works", the first chance
                // Coordinator's poll loop got to retry. That is precisely
                // the bug found on hardware: within one tick of every
                // relaunch, a genuinely stranded Mac stopped being reported
                // as one.
                //
                // The honest fix is not "don't downgrade an existing
                // .stranded" -- it's a uniform rule that doesn't need to
                // remember what `_status` was on the way in: whenever this
                // call fails while the marker is still on disk, this
                // process cannot vouch that the kernel's `disablesleep` bit
                // is off, full stop. It does not matter whether that marker
                // was written by this session's own `enable()` or inherited
                // from a previous life via `recoverIfNeeded()` -- either
                // way, a failed `disable()` leaves the same user-visible
                // fact: the machine may refuse to sleep and this process
                // could not clear it. `.stranded` is the status that says
                // so; `.failed` (`"this session's own attempt didn't take;
                // sleep probably still works"`) would be too reassuring.
                //
                // The one case that should still report `.failed`: the
                // marker is ALREADY gone (e.g. `enable()`'s own
                // vanished-marker branch already ran a confirmed, successful
                // `pmset disablesleep 0` and only failed to rewrite the
                // marker afterward). There, positive evidence already says
                // the kernel is off, so a redundant disable() failing again
                // is noise, not a stranding -- and there is no marker left
                // for a future `recoverIfNeeded()` to act on regardless.
                _status = fileSource.stateFileExists() ? .stranded : .failed
                return false
            }

            // Only remove the marker once the kernel is confirmed off. If
            // this delete fails, the marker survives and the next launch's
            // recoverIfNeeded() runs a redundant (harmless) disable instead
            // of forgetting one was ever needed -- losing this marker here
            // is exactly how a Mac gets stranded.
            //
            // A single immediate retry on failure (Finding 6): most real
            // delete failures here are transient (a momentary I/O hiccup),
            // and an orphaned marker left behind by one has a real cost --
            // if the user then legitimately uninstalls (removing the
            // sudoers rule, with the kernel genuinely already off), a
            // future launch's recoverIfNeeded() finds the stale marker,
            // tries its own redundant disable, and now fails for a
            // different reason (no sudoers rule left to run it with),
            // reporting a permanent false `.stranded` for a Mac that can
            // actually sleep fine. This retry narrows that window; it does
            // not close it outright (a persistently failing delete, e.g. a
            // read-only filesystem, still leaves the marker behind), and
            // closing it for real would mean querying the kernel's actual
            // `disablesleep` bit directly rather than inferring it from
            // whether a privileged toggle command happened to succeed --
            // more than this fix is worth. That residual case is a false
            // alarm, not a false safety claim, so it stays the lower
            // priority the finding calls it.
            if !fileSource.removeStateFile() {
                _ = fileSource.removeStateFile()
            }
            _status = .off
            return true
        }
    }

    /// Identical to `disable()`, named for its call site: Task 4c wires this
    /// into `applicationWillTerminate` and into a `DispatchSourceSignal`
    /// handler for SIGTERM/SIGINT.
    ///
    /// It must NEVER be wired into a bare, `signal()`-installed C signal
    /// handler. `disable()` eventually calls `Process.run()`
    /// (`posix_spawn`, GCD, ARC retain/release, allocator locks under the
    /// hood) plus this instance's own `NSLock` -- none of that is
    /// async-signal-safe. A true signal handler can interrupt code that is
    /// already holding one of those same locks; calling back into it from
    /// the handler can then deadlock the entire process. Being synchronous
    /// (no `async`, no `Task`) only means this doesn't depend on the Swift
    /// concurrency runtime scheduling something first -- that is a
    /// *concurrency-scheduling* guarantee, not a *POSIX signal-context*
    /// one, and it says nothing about signal-safety.
    ///
    /// `DispatchSourceSignal`'s handler runs as an ordinary closure on a GCD
    /// queue, not in true signal context, so none of the above applies
    /// there; `applicationWillTerminate` is ordinary app code and not a
    /// signal handler at all. Those two are the only supported call sites.
    public func release() {
        _ = disable()
    }
}

/// The real privileged command, via `sudo`. Thin by design: verified by hand,
/// not unit tested, per project convention for OS wrappers (see
/// `DarwinProcessSource`).
public struct LivePMSetRunner: PMSetRunning {
    public init() {}

    public func run(enable: Bool) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        // Literal argument vectors only -- see PMSetRunning's doc comment on
        // why nothing here may ever be interpolated.
        process.arguments =
            enable
            ? ["/usr/bin/pmset", "-a", "disablesleep", "1"]
            : ["/usr/bin/pmset", "-a", "disablesleep", "0"]
        // Without Task 4b's sudoers rule installed, `sudo` would otherwise
        // try to prompt for a password on a terminal. Pinning stdin to
        // /dev/null makes it fail fast (nonzero exit, no tty to read from)
        // instead of this call blocking forever -- which on the calling
        // thread would be its own kind of stranding.
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}

/// The real filesystem, via `FileManager`. Thin by design: verified by hand,
/// not unit tested, per project convention (see `LiveClaudeSessionFileSource`).
public struct LiveSleepOverrideFileSource: SleepOverrideFileSource {
    private let path: String

    public init(
        path: String = NSHomeDirectory() + "/Library/Application Support/MacAlive/override.json"
    ) {
        self.path = path
    }

    public func stateFileExists() -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func writeStateFile() -> Bool {
        do {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            // Content is a courtesy to a human who finds this file later --
            // recovery only ever checks whether it exists, never what's in it.
            let record = ["enabledAt": ISO8601DateFormatter().string(from: Date())]
            let data = try JSONEncoder().encode(record)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public func removeStateFile() -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return true }
        do {
            try FileManager.default.removeItem(atPath: path)
            return true
        } catch {
            return false
        }
    }
}
