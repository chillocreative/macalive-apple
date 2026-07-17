import Foundation
import Testing

@testable import MacAliveCore

/// Shared timeline both fakes append to, so a test can assert *ordering*
/// across the state file and the privileged command -- not just that each
/// happened, which is the property that actually keeps this file safe.
///
/// Locked internally (not just handed a `NSLock` by convention like
/// `CoordinatorTests`' `FakeScanner`) because the concurrency test below
/// drives `SleepOverride` from multiple threads at once, and this log is
/// shared by both fakes -- an unsynchronized `[String]` would itself race
/// and corrupt/crash under that, which would prove nothing about whether
/// `SleepOverride`'s own lock works.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }
    func record(_ event: String) { lock.withLock { _events.append(event) } }
}

private final class FakePMSetRunner: PMSetRunning, @unchecked Sendable {
    private let log: EventLog
    private let lock = NSLock()
    private var _enableSucceeds = true
    private var _disableSucceeds = true
    var enableSucceeds: Bool {
        get { lock.withLock { _enableSucceeds } }
        set { lock.withLock { _enableSucceeds = newValue } }
    }
    var disableSucceeds: Bool {
        get { lock.withLock { _disableSucceeds } }
        set { lock.withLock { _disableSucceeds = newValue } }
    }

    init(log: EventLog) { self.log = log }

    func run(enable: Bool) -> Bool {
        log.record(enable ? "pmset enable" : "pmset disable")
        return lock.withLock { enable ? _enableSucceeds : _disableSucceeds }
    }
}

private final class FakeFileSource: SleepOverrideFileSource, @unchecked Sendable {
    private let log: EventLog
    private let lock = NSLock()
    private var _exists = false
    private var _writeSucceeds = true
    private var _removeSucceeds = true
    private var _removeFailuresRemaining = 0
    var exists: Bool {
        get { lock.withLock { _exists } }
        set { lock.withLock { _exists = newValue } }
    }
    var writeSucceeds: Bool {
        get { lock.withLock { _writeSucceeds } }
        set { lock.withLock { _writeSucceeds = newValue } }
    }
    var removeSucceeds: Bool {
        get { lock.withLock { _removeSucceeds } }
        set { lock.withLock { _removeSucceeds = newValue } }
    }
    /// The next `N` calls to `removeStateFile()` fail (a transient failure),
    /// after which it behaves per `removeSucceeds` again -- lets a test
    /// prove `disable()`'s single retry (Finding 6) actually clears the
    /// marker once the SECOND attempt succeeds, not just that the first one
    /// was made.
    var removeFailuresRemaining: Int {
        get { lock.withLock { _removeFailuresRemaining } }
        set { lock.withLock { _removeFailuresRemaining = newValue } }
    }

    init(log: EventLog) { self.log = log }

    func stateFileExists() -> Bool { exists }

    func writeStateFile() -> Bool {
        log.record("write state file")
        return lock.withLock {
            guard _writeSucceeds else { return false }
            _exists = true
            return true
        }
    }

    func removeStateFile() -> Bool {
        log.record("remove state file")
        return lock.withLock {
            if _removeFailuresRemaining > 0 {
                _removeFailuresRemaining -= 1
                return false
            }
            guard _removeSucceeds else { return false }
            _exists = false
            return true
        }
    }
}

@Suite("SleepOverride")
struct SleepOverrideTests {
    private func makeOverride(log: EventLog) -> (SleepOverride, FakePMSetRunner, FakeFileSource) {
        let pmset = FakePMSetRunner(log: log)
        let fileSource = FakeFileSource(log: log)
        return (SleepOverride(pmset: pmset, fileSource: fileSource), pmset, fileSource)
    }

    // The safety property this whole file exists for: if MacAlive crashes
    // between these two steps, the state file must already be on disk so
    // the NEXT launch's recovery finds it. Asserting the raw event order
    // (not merely "both eventually happened") is what actually proves that.
    @Test("writes the state file before running the enable command")
    func writesStateFileBeforeEnabling() {
        let log = EventLog()
        let (override, _, _) = makeOverride(log: log)

        #expect(override.enable())

        #expect(log.events == ["write state file", "pmset enable"])
    }

    @Test("a state-file write failure must never reach the privileged command")
    func writeFailureNeverReachesPmset() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)
        fileSource.writeSucceeds = false

        #expect(!override.enable())

        #expect(log.events == ["write state file"])
        #expect(override.status == .failed)
    }

    @Test("enabling successfully reports the override as on")
    func enableReportsOn() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)

        #expect(override.enable())

        #expect(override.status == .on)
        #expect(fileSource.exists)
    }

    @Test("a state file present at launch triggers disablesleep 0 and deletes the file")
    func recoveryCleansUpAStrandedOverride() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)
        fileSource.exists = true  // simulates a previous launch that crashed after enabling

        override.recoverIfNeeded()

        #expect(log.events == ["pmset disable", "remove state file"])
        #expect(!fileSource.exists)
    }

    @Test("no state file at launch means no recovery command runs")
    func noRecoveryWithoutAStateFile() {
        let log = EventLog()
        let (override, _, _) = makeOverride(log: log)

        override.recoverIfNeeded()

        #expect(log.events.isEmpty)
    }

    @Test("recovery is idempotent: safe to call again once already off")
    func recoveryIsIdempotent() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)
        fileSource.exists = true

        override.recoverIfNeeded()
        let eventsAfterFirstCall = log.events
        override.recoverIfNeeded()

        // The second call finds no state file (the first already cleaned up)
        // and so must run no further commands.
        #expect(log.events == eventsAfterFirstCall)
    }

    @Test("recovery leaves the marker in place if the disable command itself fails")
    func recoveryKeepsMarkerWhenDisableFails() {
        let log = EventLog()
        let (override, pmset, fileSource) = makeOverride(log: log)
        fileSource.exists = true
        pmset.disableSucceeds = false

        override.recoverIfNeeded()

        #expect(log.events == ["pmset disable"])
        #expect(fileSource.exists, "the marker must survive so the next launch tries again")
    }

    @Test("disable removes the state file")
    func disableRemovesStateFile() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)
        #expect(override.enable())

        #expect(override.disable())

        #expect(!fileSource.exists)
        #expect(override.status == .off)
    }

    // Finding 6: a transient removeStateFile() failure right after a
    // successful disable() used to be silently discarded, leaving the
    // marker orphaned even though the kernel is genuinely off -- a false
    // alarm waiting to happen for some future launch's recoverIfNeeded(),
    // especially after the user legitimately uninstalls (removes sudoers)
    // in between. A single immediate retry narrows that window.
    @Test("a transient removeStateFile failure during disable() is retried once, so the marker still clears")
    func disableRetriesATransientRemoveFailureOnce() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)
        #expect(override.enable())
        fileSource.removeFailuresRemaining = 1

        #expect(override.disable())

        #expect(!fileSource.exists, "the marker must be cleared once the retry succeeds")
        #expect(override.status == .off)
        #expect(
            log.events.filter { $0 == "remove state file" }.count == 2,
            "the first failed attempt must be retried once")
    }

    @Test("the enable command failing leaves the caller able to see it failed, and does not report the override as on")
    func enableFailureIsHonestlyReported() {
        let log = EventLog()
        let (override, pmset, _) = makeOverride(log: log)
        pmset.enableSucceeds = false

        #expect(!override.enable())

        #expect(override.status == .failed)
        #expect(override.status != .on)
    }

    // The one bullet the whole file exists to guarantee: losing this marker
    // on a failed disable is exactly how a Mac would get stranded, because
    // the next launch would have no evidence to recover from. Status is
    // `.stranded`, not `.failed`: the override was genuinely `.on` and this
    // process just failed to confirm the kernel is off, which is precisely
    // what `.stranded` exists to say honestly -- see the state-model comment
    // on `disable()` itself.
    @Test("the disable command failing does NOT delete the state file")
    func disableFailureKeepsStateFile() {
        let log = EventLog()
        let (override, pmset, fileSource) = makeOverride(log: log)
        #expect(override.enable())
        pmset.disableSucceeds = false

        #expect(!override.disable())

        #expect(fileSource.exists, "losing the marker here is how a Mac gets stranded")
        #expect(override.status == .stranded)
    }

    @Test("release() is a synchronous alias for disable(), safe to call from a terminate/signal handler")
    func releaseDisablesTheOverride() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)
        #expect(override.enable())

        override.release()

        #expect(!fileSource.exists)
        #expect(override.status == .off)
    }

    // Regression: a naive `guard status == .on` in disable() treats a
    // previous *failed* disable (status == .stranded) the same as "already
    // off", short-circuiting a retry and reporting success without ever
    // calling pmset again or touching the still-present marker -- silently
    // claiming the override is off when it may well still be on.
    @Test("disable() can be retried and still calls pmset again after a previous disable attempt failed")
    func disableRetriesAfterAPreviousFailure() {
        let log = EventLog()
        let (override, pmset, fileSource) = makeOverride(log: log)
        #expect(override.enable())
        pmset.disableSucceeds = false
        #expect(!override.disable())
        #expect(override.status == .stranded)

        pmset.disableSucceeds = true
        #expect(override.disable())

        #expect(
            log.events == [
                "write state file", "pmset enable",
                "pmset disable",  // the failed attempt
                "pmset disable", "remove state file",  // the successful retry
            ])
        #expect(!fileSource.exists)
        #expect(override.status == .off)
    }

    @Test("enable is idempotent: does not re-run the command once already on")
    func enableIsIdempotentOnceOn() {
        let log = EventLog()
        let (override, _, _) = makeOverride(log: log)
        #expect(override.enable())

        #expect(override.enable())

        #expect(log.events == ["write state file", "pmset enable"])
    }

    @Test("disable is idempotent: does not re-run the command once already off")
    func disableIsIdempotentOnceOff() {
        let log = EventLog()
        let (override, _, _) = makeOverride(log: log)

        #expect(override.disable())

        #expect(log.events.isEmpty)
    }

    // Finding 3: the entire design's safety rests on the marker file existing
    // whenever the kernel override is on. `enable()`'s early-return for
    // "already on" must not just trust that -- it must re-verify the marker
    // is still there and restore it if something outside this class (a
    // deleted file, a disk problem) made it vanish. Otherwise the next
    // launch's `recoverIfNeeded()` finds nothing and never fires, and the
    // Mac stays stranded forever.
    @Test("enable() restores a vanished marker when the override already believes it's on")
    func enableRestoresVanishedMarkerWhenAlreadyOn() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)
        #expect(override.enable())
        #expect(fileSource.exists)

        // Simulate the marker being lost by something outside this class,
        // without ever calling disable() -- the override's own bookkeeping
        // still says `.on`.
        fileSource.exists = false

        #expect(override.enable())

        #expect(fileSource.exists, "a lost marker while genuinely on must be rewritten, not ignored")
        #expect(override.status == .on)
    }

    @Test("enable() does not rewrite the marker when it is still present")
    func enableLeavesPresentMarkerAlone() {
        let log = EventLog()
        let (override, _, _) = makeOverride(log: log)
        #expect(override.enable())

        #expect(override.enable())

        // Only one write should ever have happened -- the second `enable()`
        // call found the marker already there and had nothing to restore.
        #expect(log.events == ["write state file", "pmset enable"])
    }

    // Finding 2: `status` used to be an unsynchronized `var` on a plain
    // class. Task 4c calls enable()/disable() from the @MainActor
    // Coordinator and release() from a DispatchSourceSignal handler on a
    // different queue -- concurrently, by design. This drives all three
    // from many threads at once and checks that the marker and the status
    // this class reports never disagree, which they could not do if two
    // calls were allowed to interleave their check-then-act steps.
    @Test("concurrent enable()/disable()/release() from multiple threads never corrupts state")
    func concurrentAccessDoesNotCorruptState() async {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<300 {
                group.addTask {
                    switch i % 3 {
                    case 0: override.enable()
                    case 1: override.disable()
                    default: override.release()
                    }
                }
            }
        }

        // Every call in this test succeeds (no injected failures), so the
        // only possible end states are the two "settled" ones -- and
        // whichever it is, the marker must agree with it. If the lock ever
        // let two calls interleave their check-then-act steps, this
        // invariant is exactly what would break: e.g. status == .on with
        // the marker missing, which is how a Mac gets stranded with no
        // evidence left to recover from.
        switch override.status {
        case .on: #expect(fileSource.exists)
        case .off: #expect(!fileSource.exists)
        case .failed: Issue.record("no failure was ever injected in this test")
        case .stranded: Issue.record("no failure was ever injected in this test")
        }
    }

    // Finding 1: enable()'s "already on" branch used to discard
    // writeStateFile()'s result and return `true` with `_status` still
    // `.on` -- if the marker vanished AND the rewrite failed (disk full,
    // Application Support removed/replaced), the process would keep
    // believing disablesleep is on with no marker on disk, which is
    // exactly the one scenario recoverIfNeeded() cannot recover from. The
    // fix must not stay on: it must turn the kernel state off and report
    // failure honestly.
    @Test("enable() turns the kernel override off, and reports failure, if a vanished marker cannot be rewritten")
    func enableTurnsOffWhenVanishedMarkerRewriteFails() {
        let log = EventLog()
        let (override, _, fileSource) = makeOverride(log: log)
        #expect(override.enable())
        fileSource.exists = false
        fileSource.writeSucceeds = false

        #expect(!override.enable())

        #expect(
            log.events == [
                "write state file", "pmset enable",
                "write state file",  // the failed rewrite attempt
                "pmset disable",  // must not be left on with no marker
            ])
        #expect(override.status == .failed)
    }

    // The double-failure case: the rewrite fails AND turning the kernel off
    // ALSO fails. The kernel very likely still has disablesleep=1, there is
    // no marker on disk for the next launch to recover from, and this
    // process cannot even leave a note -- the single worst state this file
    // exists to avoid, and `.failed` alone (a status that pairs with "sleep
    // probably still works fine") would not tell a caller that.
    @Test("enable() reports .stranded when both the marker rewrite and turning the kernel off fail")
    func enableReportsStrandedWhenBothMarkerRewriteAndPmsetOffFail() {
        let log = EventLog()
        let (override, pmset, fileSource) = makeOverride(log: log)
        #expect(override.enable())
        fileSource.exists = false
        fileSource.writeSucceeds = false
        pmset.disableSucceeds = false

        #expect(!override.enable())

        #expect(override.status == .stranded)
    }

    // Finding 2: recoverIfNeeded() used to leave `_status` at its untouched
    // initial `.off` when its own pmset call failed, silently claiming
    // nothing was wrong. It must report the failure so a caller
    // (Coordinator, then the UI) can tell the Mac may already be stranded.
    @Test("recoverIfNeeded() reports .stranded when its own disable command fails")
    func recoveryFailureReportsStrandedStatus() {
        let log = EventLog()
        let (override, pmset, fileSource) = makeOverride(log: log)
        fileSource.exists = true
        pmset.disableSucceeds = false

        override.recoverIfNeeded()

        #expect(override.status == .stranded)
        #expect(fileSource.exists, "the marker must survive an unrecovered stranding")
    }

    // The other half of Finding 2: with status now honestly `.stranded`
    // (not the old, silently-wrong `.off`), disable()'s own early-return
    // guard (`_status != .off`) must not short-circuit -- a later
    // disable() call (e.g. from Coordinator's tick() once the underlying
    // problem is fixed) must still retry pmset rather than trusting a
    // status that was never actually `.off`.
    @Test("disable() retries pmset after a failed recovery, instead of trusting the old (silently wrong) .off")
    func disableRetriesAfterAFailedRecovery() {
        let log = EventLog()
        let (override, pmset, fileSource) = makeOverride(log: log)
        fileSource.exists = true
        pmset.disableSucceeds = false
        override.recoverIfNeeded()
        #expect(override.status == .stranded)

        pmset.disableSucceeds = true
        #expect(override.disable())

        #expect(!fileSource.exists)
        #expect(override.status == .off)
    }

    // THE HARDWARE BUG: recoverIfNeeded() correctly reports .stranded when
    // its own recovery attempt fails (see recoveryFailureReportsStrandedStatus
    // above). But on real hardware, Coordinator's very first tick() calls
    // disable() again right after launch (lid protection defaults off) --
    // and disable()'s failure path used to set `_status = .failed`
    // unconditionally, silently overwriting the honest `.stranded` with a
    // status that reads as "sleep probably still works". Within ~5 seconds
    // of every relaunch the stranded signal was gone for good, even though
    // the kernel's disablesleep bit was still 1. A retry that fails again
    // must not un-report a real problem.
    @Test("a failed disable() retry must not silently downgrade an existing .stranded status back to .failed")
    func failedRetryDoesNotDowngradeStrandedStatus() {
        let log = EventLog()
        let (override, pmset, fileSource) = makeOverride(log: log)
        fileSource.exists = true
        pmset.disableSucceeds = false
        override.recoverIfNeeded()
        #expect(override.status == .stranded)

        // Coordinator's first tick(), sudoers still missing on disk.
        #expect(!override.disable())

        #expect(
            override.status == .stranded,
            "a failed retry must not downgrade .stranded to .failed -- that is exactly how the Mac stopped being reported as stranded on real hardware")
        #expect(fileSource.exists)
    }
}
