import Foundation
import Testing
@testable import MaestroCore

@Suite("ThunderBridge unit meter gating and pacing")
struct MeterPollPacingTests {
    @Test("the 64-byte unit reply is gated by driver build")
    func gate() {
        #expect(!UnitOutputMeters.driverSupports(.build(143)))
        #expect(!UnitOutputMeters.driverSupports(nil))
        #expect(!UnitOutputMeters.driverSupports(.olderThanBuildReporting))
        #expect(!UnitOutputMeters.driverSupports(.build(0)))
        #expect(UnitOutputMeters.driverSupports(.build(144)))
    }

    @Test("next read uses the later timing bound")
    func pacing() {
        #expect(abs(MeterPollPacing.nextStart(now: 10, previousStart: 9.95, previousEnd: 9.96, backoffUntil: 0) - 10.00) < 0.000001)
        #expect(abs(MeterPollPacing.nextStart(now: 10, previousStart: 9.95, previousEnd: 10, backoffUntil: 0) - 10.001) < 0.000001)
        #expect(abs(MeterPollPacing.nextStart(now: 10, previousStart: 9.95, previousEnd: 10.01, backoffUntil: 11) - 10.05) < 0.000001)
        // A failed read keeps retrying at the temporary 10 Hz floor. The
        // backoff window must not suppress every retry until it expires.
        #expect(abs(MeterPollPacing.nextStart(now: 10.05, previousStart: 10, previousEnd: 10.001, backoffUntil: 12) - 10.1) < 0.000001)
        #expect(MeterPollPacing.backoff(consecutiveFailures: 1) == 2)
        #expect(MeterPollPacing.backoff(consecutiveFailures: 2) == 2)
        #expect(MeterPollPacing.backoff(consecutiveFailures: 5) == 2)
        #expect(MeterPollPacing.backoff(consecutiveFailures: 10) == 2)
    }

    @Test("a 90 ms fake transport runs at the link rate")
    func ninetyMillisecondTransportRate() {
        struct InjectedClock {
            var now = 0.0
            mutating func advance(_ duration: TimeInterval) { now += duration }
        }
        struct FakeMeterTransport {
            let duration = 0.09
            mutating func read(start: TimeInterval) -> TimeInterval { start + duration }
        }

        var clock = InjectedClock()
        var transport = FakeMeterTransport()
        var previousStart: TimeInterval?
        var previousEnd: TimeInterval?
        var starts: [TimeInterval] = []
        for _ in 0..<12 {
            let start = MeterPollPacing.nextStart(
                now: clock.now, previousStart: previousStart, previousEnd: previousEnd, backoffUntil: 0)
            starts.append(start)
            previousStart = start
            clock.now = transport.read(start: start)
            previousEnd = clock.now
        }
        let elapsed = starts.last! - starts.first!
        #expect(elapsed > 0)
        #expect(Double(starts.count - 1) / elapsed > 10.0)
        #expect(Double(starts.count - 1) / elapsed < 11.3)
    }

    @Test("a 10 ms fake transport is limited by the 50 ms start floor")
    func tenMillisecondTransportRate() {
        var now = 0.0
        var previousStart: TimeInterval?
        var previousEnd: TimeInterval?
        var starts: [TimeInterval] = []
        for _ in 0..<21 {
            let start = MeterPollPacing.nextStart(
                now: now, previousStart: previousStart, previousEnd: previousEnd, backoffUntil: 0)
            starts.append(start)
            previousStart = start
            now = start + 0.01
            previousEnd = now
        }
        let elapsed = starts.last! - starts.first!
        #expect(abs(Double(starts.count - 1) / elapsed - 20.0) < 0.001)
    }

    @Test("the read rate does not depend on the display loop's period")
    func completionDrivenRate() {
        // A display loop that only looks every 71 ms (measured 2026-12-10)
        // must not stretch a 90 ms read cycle to 142 ms.
        var previousStart: TimeInterval?
        var previousEnd: TimeInterval?
        var now = 0.0
        var starts: [TimeInterval] = []
        for _ in 0..<12 {
            now += MeterPollPacing.delayAfterCompletion(
                now: now, previousStart: previousStart, previousEnd: previousEnd, backoffUntil: 0)
            starts.append(now)
            previousStart = now
            now += 0.09
            previousEnd = now
        }
        let rate = Double(starts.count - 1) / (starts.last! - starts.first!)
        #expect(rate > 10.9)
        #expect(abs(MeterPollPacing.delayAfterCompletion(now: 1.0, previousStart: 0.91, previousEnd: 1.0, backoffUntil: 0) - 0.001) < 1e-9)
        #expect(abs(MeterPollPacing.delayAfterCompletion(now: 1.0, previousStart: 0.99, previousEnd: 1.0, backoffUntil: 0) - 0.04) < 1e-9)
        #expect(abs(MeterPollPacing.delayAfterCompletion(now: 1.0, previousStart: 0.99, previousEnd: 1.0, backoffUntil: 2) - 0.09) < 1e-9)
    }
}
