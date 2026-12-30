import Foundation
import Testing
@testable import MaestroCore

@Suite("Control-only request health")
struct ControlOnlyRequestHealthTests {
    @Test("counts requests and retains bounded failure context")
    func accounting() {
        let health = ControlOnlyRequestHealth(connectedAt: 100)
        health.finish(opcode: 0x28, started: 100, success: true, at: 101)
        health.finish(opcode: 0x51, started: 101, success: false,
                      error: String(repeating: "x", count: 500), at: 102)
        let snapshot = health.snapshot(now: 102)
        #expect(snapshot.entries.map(\.opcode) == [0x28, 0x51])
        #expect(snapshot.entries.first?.successes == 1)
        #expect(snapshot.entries.last?.failures == 1)
        #expect(snapshot.firstFailureOpcode == 0x51)
        #expect(snapshot.firstFailureAfterConnect == 2)
        #expect(snapshot.firstFailureError?.count == 256)
        #expect(snapshot.failuresSinceSuccess == 1)
    }

    private func answered() -> ControlOnlyRequestHealth {
        let health = ControlOnlyRequestHealth(connectedAt: 100)
        health.finish(opcode: 0x28, started: 100, success: true, at: 101)
        return health
    }

    @Test("two different requests failing for five seconds, until the next answer")
    func notAnsweringEntryAndExit() {
        let health = answered()
        health.finish(opcode: 0x30, started: 101, success: false, at: 102)
        health.finish(opcode: 0x28, started: 102, success: false, at: 106)
        #expect(!health.qualifiesAsNotAnswering())
        health.finish(opcode: 0x30, started: 106, success: false, at: 107)
        #expect(health.qualifiesAsNotAnswering())
        health.finish(opcode: 0x28, started: 107, success: true, at: 108)
        #expect(!health.qualifiesAsNotAnswering() && health.snapshot().failuresSinceSuccess == 0)
    }

    @Test("three whole polls of one request")
    func failedPollThreshold() {
        let health = answered()
        for time in [110.0, 120, 130] {
            #expect(!health.qualifiesAsNotAnswering())
            health.finish(opcode: 0x28, started: time, success: false, at: time)
            health.recordPoll(success: false)
        }
        #expect(health.qualifiesAsNotAnswering())
    }

    /// A working unit that lacks one or two settings fails those requests in
    /// every pass. The answers around them mean it is answering.
    @Test("settings a unit does not have never count")
    func partialPasses() {
        let health = answered()
        for time in stride(from: 110.0, to: 200, by: 10) {
            health.finish(opcode: 0x28, started: time, success: true, at: time)
            health.finish(opcode: 0x34, started: time, success: false, at: time)
            health.finish(opcode: 0x35, started: time, success: false, at: time + 0.1)
            health.recordPoll(success: false)
            #expect(!health.qualifiesAsNotAnswering())
        }
    }

    @Test("a unit that never answered, and requests the app gave up on")
    func neverAnsweredAndAbandoned() {
        let silent = ControlOnlyRequestHealth(connectedAt: 100)
        for time in [101.0, 110] {
            silent.finish(opcode: 0x28, started: time, success: false, at: time)
            silent.finish(opcode: 0x30, started: time, success: false, at: time)
        }
        #expect(!silent.qualifiesAsNotAnswering())
        let health = answered()
        _ = health.begin(opcode: 0x30)
        #expect(health.snapshot().inFlightOpcodes == [0x30])
        health.abandon(opcode: 0x30)
        #expect(health.snapshot().inFlightOpcodes.isEmpty && health.snapshot().failuresSinceSuccess == 0)
    }
}
