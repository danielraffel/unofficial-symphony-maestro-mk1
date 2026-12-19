import Foundation
import Testing
@testable import MaestroDevice

/// Issue 70: the counted write drain a process uses before it hands the unit
/// to another (`HardwareWriteGate.retireAndDrain`). A flag is not enough: a
/// write admitted just before the flag flipped can still be in the driver.
struct HardwareWriteDrainTests {
    @Test("an admitted write is counted until it returns; a retired gate admits nothing")
    func countsAndRefuses() throws {
        let gate = HardwareWriteGate()
        try gate.admitted {
            #expect(gate.inFlightWrites == 1)
        }
        #expect(gate.inFlightWrites == 0)
        #expect(gate.beginWrite())
        #expect(gate.inFlightWrites == 1)
        gate.endWrite()
        gate.retire()
        #expect(!gate.beginWrite())
        #expect(throws: DeviceConnectionError.self) { try gate.admitted { Issue.record("ran after retire") } }
        #expect(gate.inFlightWrites == 0)
    }

    @Test("a write blocked in the transport holds the drain; writes after the drain began are refused")
    func blockedWriteHoldsDrain() async throws {
        let driver = FakeThunderboltDriver()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blockOnce = ManagedFlag()
        driver.beforeCommand = { _ in
            if blockOnce.take() {
                entered.signal()
                release.wait()
            }
        }
        let finished = ManagedFlag()
        Thread.detachNewThread {
            try? driver.sendVendorCommand(command: 0xB3, value: 0, payload: Data([0]), port: 0)
            _ = finished.set()
        }
        let blocked = await Task.detached { drainTestWait(entered) }.value
        #expect(blocked)
        let gate = driver.hardwareWriteGate
        #expect(gate.inFlightWrites == 1)
        // Not drained while the write is in the transport.
        #expect(await gate.retireAndDrain(timeout: .milliseconds(100)) == false)
        #expect(gate.inFlightWrites == 1)
        #expect(!finished.value)
        // A write after the drain began never starts.
        #expect(throws: DeviceConnectionError.self) {
            try driver.sendVendorCommand(command: 0xB3, value: 0, payload: Data([0]), port: 0)
        }
        release.signal()
        #expect(await gate.retireAndDrain(timeout: .seconds(5)))
        #expect(gate.inFlightWrites == 0)
        for _ in 0..<200 where !finished.value { try await Task.sleep(for: .milliseconds(5)) }
        #expect(finished.value)
    }

    @Test("a closing gate admits only clean-up writes (a stopped replay's unlock); retired, nothing")
    func closingAdmitsOnlyCleanup() throws {
        let gate = HardwareWriteGate()
        gate.close()
        #expect(!gate.allowsWrites)
        #expect(!gate.beginWrite())
        #expect(throws: DeviceConnectionError.self) { try gate.admitted { Issue.record("ran while closing") } }
        HardwareWriteGate.$isCleanup.withValue(true) {
            #expect(gate.allowsWrites)
            #expect(gate.beginWrite())
            gate.endWrite()
        }
        // Validation after sleep never reopens a closing gate.
        gate.openAfterValidation()
        #expect(!gate.allowsWrites)
        gate.retire()
        HardwareWriteGate.$isCleanup.withValue(true) {
            #expect(!gate.allowsWrites)
            #expect(!gate.beginWrite())
        }
        #expect(gate.inFlightWrites == 0)
    }
}

/// A thread-safe one-shot flag for the tests above.
final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var taken = false
    var value: Bool { lock.withLock { flag } }
    @discardableResult func set() -> Bool { lock.withLock { flag = true; return true } }
    /// True the first time only.
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}

/// Blocking wait off the test's actor (not callable from async code directly).
func drainTestWait(_ semaphore: DispatchSemaphore) -> Bool { semaphore.wait(timeout: .now() + 10) == .success }
