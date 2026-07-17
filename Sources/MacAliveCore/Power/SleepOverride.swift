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
///  - `release()` is the synchronous, non-`async` path a terminate/signal
///    handler (wired up in Task 4c) can call unconditionally on the way out.
///  - Failing all of that: `disablesleep` is kernel state that resets to
///    `false` on boot, so a reboot always saves the user. That is the floor
///    this design falls back to, not the plan.
public final class SleepOverride {
    private let pmset: any PMSetRunning
    private let fileSource: any SleepOverrideFileSource
    public private(set) var status: SleepOverrideStatus = .off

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
        guard fileSource.stateFileExists() else { return }
        // If the disable command itself fails, leave the marker in place on
        // purpose: this must not silently forget. The NEXT launch's
        // recovery will see the same marker and try again.
        guard pmset.run(enable: false) else { return }
        _ = fileSource.removeStateFile()
    }

    /// Turns the override on. Returns whether it actually is on afterward.
    @discardableResult
    public func enable() -> Bool {
        guard status != .on else { return true }

        // Write BEFORE running the privileged command -- never reorder this
        // for elegance. If the write fails, stop here and never touch kernel
        // state: an enabled override with no marker on disk is exactly the
        // one scenario recoverIfNeeded() cannot recover from, because there
        // would be nothing on disk telling the next launch to look.
        guard fileSource.writeStateFile() else {
            status = .failed
            return false
        }

        guard pmset.run(enable: true) else {
            // Leave the marker rather than removing it: harmless if the
            // command genuinely did nothing (the next recoverIfNeeded() just
            // runs a redundant, no-op `disablesleep 0`), and safer than
            // deleting it on the chance the command partially took effect
            // despite the nonzero exit.
            status = .failed
            return false
        }

        status = .on
        return true
    }

    /// Turns the override off. Returns whether it actually is off afterward.
    @discardableResult
    public func disable() -> Bool {
        // Deliberately not `guard status == .on`: after a *failed* disable,
        // status is `.failed`, not `.on`, and a caller must be able to retry
        // -- short-circuiting here would silently report success without
        // ever calling pmset again or touching the still-present marker.
        guard status != .off else { return true }

        guard pmset.run(enable: false) else {
            status = .failed
            return false
        }

        // Only remove the marker once the kernel is confirmed off. If this
        // delete fails, the marker survives and the next launch's
        // recoverIfNeeded() runs a redundant (harmless) disable instead of
        // forgetting one was ever needed -- losing this marker here is
        // exactly how a Mac gets stranded.
        _ = fileSource.removeStateFile()
        status = .off
        return true
    }

    /// Identical to `disable()`, named for its call site: Task 4c wires this
    /// into a SIGTERM/SIGINT handler and `applicationWillTerminate`. It is
    /// deliberately synchronous -- no `async`, no `Task` -- so it can run
    /// directly from those contexts without depending on the Swift
    /// concurrency runtime scheduling anything first.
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
