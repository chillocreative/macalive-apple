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
///
/// `@MainActor`: `LivePowerSourceMonitor`'s IOKit callback always lands on the
/// main thread (see its doc comment), and `Coordinator`, the only consumer,
/// is itself `@MainActor`. Isolating the protocol to match is what lets the
/// compiler actually prove there is no data race here, instead of merely
/// failing to see one.
@MainActor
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
///
/// `current` and `handler` are mutated from the IOKit callback, which is a
/// bare C function pointer reaching `self` through `Unmanaged` rather than a
/// normal closure capture — Swift's strict-concurrency checker cannot trace
/// that path, so it would stay silent even if this class were racy. It is
/// not: the run loop source is added to `CFRunLoopGetMain()` below, so IOKit
/// only ever invokes the callback while that run loop is spinning on the main
/// thread. Marking the class `@MainActor` makes that real-world guarantee
/// explicit and machine-checked instead of merely documented, and rules out
/// `@unchecked Sendable`/`nonisolated(unsafe)`, which would just re-hide the
/// same assumption from the checker.
@MainActor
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
                    // `assumeIsolated` is safe, not a checker workaround: this
                    // callback fires only when the main run loop services it
                    // (see `CFRunLoopAddSource` below), which means we are
                    // already executing on the main thread here. That lets us
                    // re-enter `@MainActor` synchronously instead of hopping
                    // through an async `Task`, which would let notifications
                    // reorder or coalesce.
                    MainActor.assumeIsolated {
                        Unmanaged<LivePowerSourceMonitor>.fromOpaque(context)
                            .takeUnretainedValue()
                            .handleNotification()
                    }
                }, context
            )?.takeRetainedValue()
        else { return }
        // If run loop source creation fails, `runLoopSource` stays nil and no
        // source is ever added: this monitor's `current` is still readable
        // once (the value already computed above), but it will never update
        // and `onChange` handlers will never fire. That silent degradation is
        // tolerable because `IOPSNotificationCreateRunLoopSource` failing is
        // an extreme, undocumented-cause condition; there is no recovery
        // available to a reporting-only type like this one, and callers that
        // care can still notice via `current` never changing.

        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    isolated deinit {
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
