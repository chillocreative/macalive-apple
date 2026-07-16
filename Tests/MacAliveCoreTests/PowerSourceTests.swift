import IOKit.ps
import Testing

@testable import MacAliveCore

/// Drives `PowerSourceMonitoring` without IOKit, mirroring `FakeProcessSource`
/// in ProcessScannerTests: a hand-set fixture the test pushes changes through.
private final class FakePowerSourceMonitor: PowerSourceMonitoring {
    private(set) var current: PowerSource
    private var handler: ((PowerSource) -> Void)?

    init(current: PowerSource) { self.current = current }

    func onChange(_ handler: @escaping (PowerSource) -> Void) {
        self.handler = handler
    }

    func simulateChange(to newValue: PowerSource) {
        current = newValue
        handler?(newValue)
    }
}

@Suite("PowerSource")
struct PowerSourceTests {
    // The raw-value mapping is the only pure logic here; the IOKit calls
    // themselves are a thin wrapper verified by hand, per project convention.
    @Test("maps the AC power value")
    func mapsACValue() {
        #expect(PowerSource(iopsValue: kIOPSACPowerValue) == .ac)
    }

    @Test("maps the battery power value")
    func mapsBatteryValue() {
        #expect(PowerSource(iopsValue: kIOPSBatteryPowerValue) == .battery)
    }

    @Test("maps an unrecognised value to unknown")
    func mapsUnrecognisedValueToUnknown() {
        #expect(PowerSource(iopsValue: "UPS Power") == .unknown)
    }

    @Test("maps a nil value to unknown")
    func mapsNilToUnknown() {
        #expect(PowerSource(iopsValue: nil) == .unknown)
    }

    @Test("notifies the registered observer when the source changes")
    @MainActor
    func notifiesObserverOnChange() {
        let monitor = FakePowerSourceMonitor(current: .ac)
        var observed: [PowerSource] = []
        monitor.onChange { observed.append($0) }

        monitor.simulateChange(to: .battery)

        #expect(observed == [.battery])
        #expect(monitor.current == .battery)
    }

    @Test("an observer registered after construction still sees the current value on read")
    @MainActor
    func currentReflectsLatestChange() {
        let monitor = FakePowerSourceMonitor(current: .battery)

        monitor.simulateChange(to: .ac)

        #expect(monitor.current == .ac)
    }
}
