import Foundation
import IOKit.pwr_mgt

/// Thin wrapper over IOPMAssertion.
///
/// `PreventUserIdleSystemSleep` blocks *idle* sleep only. It does nothing about a
/// lid close, which the kernel treats as demand sleep and which skips assertion
/// checks entirely. That gap is what phase 4's pmset override exists for.
///
/// The saving grace of an assertion: it dies with the process, so a crash cannot
/// strand the machine awake.
public final class PowerAssertion: SleepAsserting {
    private var assertionID: IOPMAssertionID = IOPMAssertionID(0)
    public private(set) var isHeld = false

    public init() {}

    public func hold(reason: String) {
        guard !isHeld else { return }
        var newID = IOPMAssertionID(0)
        // kIOPMAssert* import as String, not CFString — the cast is required.
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &newID)
        guard result == kIOReturnSuccess else { return }
        assertionID = newID
        isHeld = true
    }

    public func release() {
        guard isHeld else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = IOPMAssertionID(0)
        isHeld = false
    }

    deinit {
        if isHeld { IOPMAssertionRelease(assertionID) }
    }
}
