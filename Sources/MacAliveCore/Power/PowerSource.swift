import IOKit.ps

/// AC vs battery. Reported only — this type makes no policy decisions. Later
/// phases use it to decide which sleep-blocking mechanism can work at all: lid
/// closed on battery leaves only `pmset disablesleep`, since every IOPM
/// assertion fails with `kAssertionTypeNotValidOnBatt` in that state.
public enum PowerSource: Sendable, Equatable {
    case ac
    case battery
    case unknown

    /// Maps the raw value from `IOPSGetProvidingPowerSourceType`. Pure, so it is
    /// testable without IOKit. Anything unrecognised, including a nil/failed
    /// read, is `.unknown` rather than a guess.
    ///
    /// `kIOPSACPowerValue`/`kIOPSBatteryPowerValue` import into Swift as
    /// `String`, not `CFString` — the same trap `PowerAssertion` documents for
    /// `kIOPMAssert*`, but here it works in our favor since the value read back
    /// from IOKit bridges to `String` too, so no cast is needed.
    public init(iopsValue: String?) {
        switch iopsValue {
        case kIOPSACPowerValue: self = .ac
        case kIOPSBatteryPowerValue: self = .battery
        default: self = .unknown
        }
    }
}

/// Lets `Coordinator` be tested without IOKit.
public protocol PowerSourceMonitoring: AnyObject {
    var current: PowerSource { get }
    /// Replaces any previously registered handler. Called with the new source
    /// whenever it changes; not called for the initial value (read `current`
    /// for that).
    func onChange(_ handler: @escaping (PowerSource) -> Void)
}

/// Thin wrapper over `IOPSNotificationCreateRunLoopSource`. Verified by hand,
/// not unit tested, per project convention for OS wrappers.
///
/// Deliberately event-driven, not polled: the OS already tells us on every
/// power source change, and polling would just add latency and CPU for no gain.
public final class LivePowerSourceMonitor: PowerSourceMonitoring {
    public private(set) var current: PowerSource
    private var handler: ((PowerSource) -> Void)?
    private var runLoopSource: CFRunLoopSource?

    public init() {
        current = Self.readCurrent()

        // The callback is a bare C function pointer — it cannot capture `self`,
        // so `self` crosses via the opaque context pointer IOKit hands back.
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard
            let source = IOPSNotificationCreateRunLoopSource(
                { context in
                    guard let context else { return }
                    Unmanaged<LivePowerSourceMonitor>.fromOpaque(context)
                        .takeUnretainedValue()
                        .handleNotification()
                }, context
            )?.takeRetainedValue()
        else { return }

        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
    }

    public func onChange(_ handler: @escaping (PowerSource) -> Void) {
        self.handler = handler
    }

    private func handleNotification() {
        current = Self.readCurrent()
        handler?(current)
    }

    private static func readCurrent() -> PowerSource {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return PowerSource(iopsValue: nil)
        }
        guard let typeRef = IOPSGetProvidingPowerSourceType(snapshot) else {
            return PowerSource(iopsValue: nil)
        }
        return PowerSource(iopsValue: typeRef.takeUnretainedValue() as String)
    }
}
