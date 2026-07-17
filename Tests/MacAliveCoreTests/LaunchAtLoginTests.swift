import ServiceManagement
import Testing

@testable import MacAliveCore

/// Drives `LaunchAtLoginManaging` without touching the real login-item
/// database. Mirrors `FakePowerSourceMonitor` in PowerSourceTests.swift: a
/// hand-set fixture, plus enough behavior (call counts, injectable errors) to
/// be the fixture Task 5c's Settings tests will build on.
private final class FakeLaunchAtLoginManager: LaunchAtLoginManaging {
    private(set) var state: LaunchAtLoginState
    private(set) var registerCallCount = 0
    private(set) var unregisterCallCount = 0
    var registerError: Error?
    var unregisterError: Error?

    init(state: LaunchAtLoginState) {
        self.state = state
    }

    func register() throws {
        registerCallCount += 1
        if let registerError {
            throw registerError
        }
        state = .enabled
    }

    func unregister() throws {
        unregisterCallCount += 1
        if let unregisterError {
            throw unregisterError
        }
        state = .disabled
    }
}

private struct FakeError: Error, Equatable {
    let message: String
}

@Suite("LaunchAtLogin")
struct LaunchAtLoginTests {
    // The status mapping is the only pure logic here; SMAppService itself is
    // a thin wrapper verified by hand, per project convention.
    @Test("maps notRegistered to disabled")
    func mapsNotRegisteredToDisabled() {
        #expect(LaunchAtLoginState(status: .notRegistered) == .disabled)
    }

    @Test("maps enabled to enabled")
    func mapsEnabledToEnabled() {
        #expect(LaunchAtLoginState(status: .enabled) == .enabled)
    }

    @Test("maps requiresApproval to requiresApproval, distinct from disabled")
    func mapsRequiresApprovalDistinctly() {
        #expect(LaunchAtLoginState(status: .requiresApproval) == .requiresApproval)
        #expect(LaunchAtLoginState(status: .requiresApproval) != .disabled)
    }

    @Test("maps notFound to unavailable, distinct from disabled")
    func mapsNotFoundToUnavailable() {
        #expect(LaunchAtLoginState(status: .notFound) == .unavailable)
        #expect(LaunchAtLoginState(status: .notFound) != .disabled)
    }

    @Test("a successful register() transitions to enabled and records the call")
    func registerSucceeds() throws {
        let manager = FakeLaunchAtLoginManager(state: .disabled)

        try manager.register()

        #expect(manager.state == .enabled)
        #expect(manager.registerCallCount == 1)
    }

    @Test("a failing register() is reported honestly: the caller sees the error and state does not silently flip to enabled")
    func registerFailureIsHonest() {
        let manager = FakeLaunchAtLoginManager(state: .disabled)
        manager.registerError = FakeError(message: "boom")

        #expect(throws: FakeError(message: "boom")) {
            try manager.register()
        }
        #expect(manager.state == .disabled)
        #expect(manager.registerCallCount == 1)
    }

    @Test("a successful unregister() transitions to disabled and records the call")
    func unregisterSucceeds() throws {
        let manager = FakeLaunchAtLoginManager(state: .enabled)

        try manager.unregister()

        #expect(manager.state == .disabled)
        #expect(manager.unregisterCallCount == 1)
    }

    @Test("a failing unregister() is reported honestly: state stays put rather than silently flipping to disabled")
    func unregisterFailureIsHonest() {
        let manager = FakeLaunchAtLoginManager(state: .enabled)
        manager.unregisterError = FakeError(message: "boom")

        #expect(throws: FakeError(message: "boom")) {
            try manager.unregister()
        }
        #expect(manager.state == .enabled)
        #expect(manager.unregisterCallCount == 1)
    }
}
