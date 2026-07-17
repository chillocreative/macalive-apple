import Testing

@testable import MacAliveCore

/// Shared timeline both fakes append to, so a test can assert *ordering*
/// across the state file and the privileged command -- not just that each
/// happened, which is the property that actually keeps this file safe.
private final class EventLog {
    private(set) var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

private final class FakePMSetRunner: PMSetRunning {
    private let log: EventLog
    var enableSucceeds = true
    var disableSucceeds = true

    init(log: EventLog) { self.log = log }

    func run(enable: Bool) -> Bool {
        log.record(enable ? "pmset enable" : "pmset disable")
        return enable ? enableSucceeds : disableSucceeds
    }
}

private final class FakeFileSource: SleepOverrideFileSource {
    private let log: EventLog
    var exists = false
    var writeSucceeds = true
    var removeSucceeds = true

    init(log: EventLog) { self.log = log }

    func stateFileExists() -> Bool { exists }

    func writeStateFile() -> Bool {
        log.record("write state file")
        guard writeSucceeds else { return false }
        exists = true
        return true
    }

    func removeStateFile() -> Bool {
        log.record("remove state file")
        guard removeSucceeds else { return false }
        exists = false
        return true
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
    // the next launch would have no evidence to recover from.
    @Test("the disable command failing does NOT delete the state file")
    func disableFailureKeepsStateFile() {
        let log = EventLog()
        let (override, pmset, fileSource) = makeOverride(log: log)
        #expect(override.enable())
        pmset.disableSucceeds = false

        #expect(!override.disable())

        #expect(fileSource.exists, "losing the marker here is how a Mac gets stranded")
        #expect(override.status == .failed)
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
    // previous *failed* disable (status == .failed) the same as "already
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
        #expect(override.status == .failed)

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
}
