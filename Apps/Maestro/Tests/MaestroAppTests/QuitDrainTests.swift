import AppKit
import Foundation
import Testing
@testable import MaestroApp
@testable import MaestroDevice

/// p150 finding 2: on quit the app admits no new hardware write and waits,
/// for a bounded time, for those already in the driver, before the process
/// ends and the kernel releases the hardware owner lock to the restore agent.
@MainActor
struct QuitDrainTests {
    private func connectedState(_ driver: FakeThunderboltDriver) -> AppState {
        driver.connect(audioDeviceID: 0)
        let state = AppState()
        state.device = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                                   audioDeviceID: 0, driver: driver)
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        return state
    }

    @Test("nothing in flight: drained at once, and no write is admitted afterwards")
    func idleQuit() async throws {
        let driver = FakeThunderboltDriver()
        let state = connectedState(driver)
        let clock = ContinuousClock()
        let start = clock.now
        #expect(state.retireHardwareWritesForQuit().isEmpty, "nothing to wait for: the quit is immediate")
        #expect(await state.retireAndDrainHardwareWritesForQuit(timeout: .seconds(5)))
        #expect(clock.now - start < .seconds(2))
        #expect(throws: DeviceConnectionError.self) {
            try driver.sendVendorCommand(command: 0xB3, value: 0, payload: Data([0]), port: 0)
        }
    }

    @Test("a write blocked in the transport: the quit waits for it, and only up to the bound")
    func blockedWriteQuit() async throws {
        let driver = FakeThunderboltDriver()
        let state = connectedState(driver)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blockOnce = QuitTestFlag()
        driver.beforeCommand = { _ in
            if blockOnce.take() {
                entered.signal()
                release.wait()
            }
        }
        let finished = QuitTestFlag()
        Thread.detachNewThread {
            try? driver.sendVendorCommand(command: 0xB3, value: 0, payload: Data([0]), port: 0)
            finished.set()
        }
        #expect(await Task.detached { quitTestWait(entered) }.value)
        let gate = try #require(driver.hardwareWriteGate as HardwareWriteGate?)
        #expect(gate.inFlightWrites == 1)
        #expect(state.retireHardwareWritesForQuit().count == 1, "the quit must wait: a write is in the driver")

        // Bounded: the stuck write does not hold the quit beyond the timeout.
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await state.retireAndDrainHardwareWritesForQuit(timeout: .milliseconds(150)) == false)
        let waited = clock.now - start
        #expect(waited >= .milliseconds(150))
        #expect(waited < .seconds(2))
        #expect(!finished.value)
        // Nothing new is admitted while it drains.
        #expect(throws: DeviceConnectionError.self) {
            try driver.sendVendorCommand(command: 0xB3, value: 0, payload: Data([0]), port: 0)
        }

        // The write returns within the bound: the quit waits for exactly that.
        let draining = Task { @MainActor in await state.retireAndDrainHardwareWritesForQuit(timeout: .seconds(2)) }
        try await Task.sleep(for: .milliseconds(50))
        release.signal()
        #expect(await draining.value)
        #expect(gate.inFlightWrites == 0)
        for _ in 0..<200 where !finished.value { try await Task.sleep(for: .milliseconds(5)) }
        #expect(finished.value)
    }

    @Test("an immediate Quit still decides the stamp and retires the writes")
    func immediateQuitRetires() throws {
        let driver = FakeThunderboltDriver()
        let state = connectedState(driver)
        let delegate = MaestroAppDelegate()
        delegate.appState = state
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
        #expect(state.ownerStampAtQuit != nil)
        #expect(state.device?.hardwareWriteGate?.allowsWrites == false)
    }

    @Test("Identify that never answers holds up Quit for 1.5 seconds, not longer")
    func identifyBound() async throws {
        let device = IdentifyStateTests.RecordingDevice()
        let state = AppState(defaults: try #require(ScratchUserDefaults(suiteName: "quit-identify-\(UUID())")))
        state.device = device
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        await state.identifyA.toggle(device: device).value
        let delegate = MaestroAppDelegate()
        delegate.appState = state
        device.suspendWrite = true
        try #require(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        // The next step of the quit starts although the reply never came.
        for _ in 0..<1000 where state.ownerStampAtQuit == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.ownerStampAtQuit != nil && device.hold != nil && device.writes == [true, false])
        device.hold?.resume()
        device.hold = nil
    }

    @Test("format writes share one real quit deadline and wait for both when they finish")
    func formatWriteDeadline() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let first = Task { try await Task.sleep(for: .milliseconds(80)) }
        let second = Task { try await Task.sleep(for: .milliseconds(220)) }
        await QuitDeadline.wait(for: [first, second], timeout: .seconds(20))
        let elapsed = clock.now - start
        #expect(elapsed >= .milliseconds(180))
        #expect(elapsed < .seconds(20))

        let stuck = Task<Void, Error> {
            try await Task.sleep(for: .seconds(60))
        }
        let boundedStart = clock.now
        await QuitDeadline.wait(for: [stuck], timeout: .milliseconds(120))
        let bounded = clock.now - boundedStart
        #expect(bounded >= .milliseconds(120))
        #expect(bounded < .seconds(20))
        stuck.cancel()
    }
}

final class QuitTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var taken = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
    /// True the first time only.
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}

/// Blocking wait off the test's actor.
func quitTestWait(_ semaphore: DispatchSemaphore) -> Bool { semaphore.wait(timeout: .now() + 10) == .success }
