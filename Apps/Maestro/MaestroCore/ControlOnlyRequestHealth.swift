import Foundation

/// A bounded, lock-protected request ledger for one control-only attachment.
/// The hot path updates fixed storage and does not allocate per request.
public final class ControlOnlyRequestHealth: @unchecked Sendable {
    public struct OpcodeSnapshot: Sendable {
        public let opcode: UInt8
        public let successes: UInt64
        public let failures: UInt64
        public let slowestSeconds: TimeInterval
        public init(opcode: UInt8, successes: UInt64, failures: UInt64, slowestSeconds: TimeInterval) {
            self.opcode = opcode
            self.successes = successes
            self.failures = failures
            self.slowestSeconds = slowestSeconds
        }
    }

    public struct Snapshot: Sendable {
        public let connectedAt: TimeInterval
        public let firstSuccessAt: TimeInterval?
        public let lastSuccessAt: TimeInterval?
        public let firstFailureOpcode: UInt8?
        public let firstFailureError: String?
        public let firstFailureAfterConnect: TimeInterval?
        public let failuresSinceSuccess: UInt64
        public let consecutiveFailures: UInt64
        public let consecutiveFailedPolls: UInt64
        public let failureOpcodeCount: Int
        public let lastSentOpcode: UInt8?
        public let inFlightOpcodes: [UInt8]
        public let entries: [OpcodeSnapshot]
        public init(connectedAt: TimeInterval, firstSuccessAt: TimeInterval?, lastSuccessAt: TimeInterval?,
                    firstFailureOpcode: UInt8?, firstFailureError: String?, firstFailureAfterConnect: TimeInterval?,
                    failuresSinceSuccess: UInt64, consecutiveFailures: UInt64, consecutiveFailedPolls: UInt64,
                    failureOpcodeCount: Int,
                    lastSentOpcode: UInt8?, inFlightOpcodes: [UInt8], entries: [OpcodeSnapshot]) {
            self.connectedAt = connectedAt
            self.firstSuccessAt = firstSuccessAt
            self.lastSuccessAt = lastSuccessAt
            self.firstFailureOpcode = firstFailureOpcode
            self.firstFailureError = firstFailureError
            self.firstFailureAfterConnect = firstFailureAfterConnect
            self.failuresSinceSuccess = failuresSinceSuccess
            self.consecutiveFailures = consecutiveFailures
            self.consecutiveFailedPolls = consecutiveFailedPolls
            self.failureOpcodeCount = failureOpcodeCount
            self.lastSentOpcode = lastSentOpcode
            self.inFlightOpcodes = inFlightOpcodes
            self.entries = entries
        }
    }

    private struct Entry {
        var successes: UInt64 = 0
        var failures: UInt64 = 0
        var slowest: TimeInterval = 0
        var inFlight: UInt16 = 0
    }

    private let lock = NSLock()
    private var entries = [Entry](repeating: Entry(), count: 256)
    private let connectedAt: TimeInterval
    private var firstSuccess: TimeInterval?
    private var lastSuccess: TimeInterval?
    private var firstFailureOpcode: UInt8?
    private var firstFailureError: String?
    private var firstFailureAfterConnect: TimeInterval?
    private var failuresSinceSuccess: UInt64 = 0
    private var consecutiveFailures: UInt64 = 0
    private var consecutiveFailedPolls: UInt64 = 0
    /// The first and latest failure since the last success.
    private var failureStartedAt: TimeInterval?
    private var lastFailureAt: TimeInterval?
    private var failureOpcodeMask: UInt64 = 0
    private var failureOpcodeOverflow = Set<UInt8>()
    private var lastSent: UInt8?

    public init(connectedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.connectedAt = connectedAt
    }

    /// Records the beginning of an operation. The returned uptime is passed to finish.
    @inline(__always) public func begin(opcode: UInt8) -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        entries[Int(opcode)].inFlight = min(UInt16.max, entries[Int(opcode)].inFlight &+ 1)
        lastSent = opcode
        lock.unlock()
        return now
    }

    @inline(__always) public func finish(opcode: UInt8, started: TimeInterval, success: Bool, error: String? = nil,
                                         at now: TimeInterval? = nil) {
        let now = now ?? ProcessInfo.processInfo.systemUptime
        lock.lock(); defer { lock.unlock() }
        let slot = Int(opcode)
        if entries[slot].inFlight > 0 { entries[slot].inFlight -= 1 }
        let elapsed = max(0, now - started)
        entries[slot].slowest = max(entries[slot].slowest, elapsed)
        if success {
            entries[slot].successes &+= 1
            if firstSuccess == nil { firstSuccess = now }
            lastSuccess = now
            failuresSinceSuccess = 0
            consecutiveFailures = 0
            consecutiveFailedPolls = 0
            failureOpcodeMask = 0
            failureOpcodeOverflow.removeAll(keepingCapacity: true)
            failureStartedAt = nil
            lastFailureAt = nil
        } else {
            entries[slot].failures &+= 1
            failuresSinceSuccess &+= 1
            consecutiveFailures &+= 1
            if failureStartedAt == nil { failureStartedAt = now }
            lastFailureAt = now
            if firstFailureOpcode == nil {
                firstFailureOpcode = opcode
                firstFailureError = Self.safeError(error)
                firstFailureAfterConnect = max(0, now - connectedAt)
            }
            if opcode < 64 { failureOpcodeMask |= UInt64(1) << UInt64(opcode) }
            else { failureOpcodeOverflow.insert(opcode) }
        }
    }

    /// A request the app itself gave up on: neither a success nor a failure.
    public func abandon(opcode: UInt8) {
        lock.lock(); defer { lock.unlock() }
        if entries[Int(opcode)].inFlight > 0 { entries[Int(opcode)].inFlight -= 1 }
    }

    /// Records one app-level poll without changing the per-opcode counters.
    public func recordPoll(success: Bool) {
        lock.lock(); defer { lock.unlock() }
        if success { consecutiveFailedPolls = 0 } else { consecutiveFailedPolls &+= 1 }
    }

    public func snapshot(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        var values: [OpcodeSnapshot] = []
        values.reserveCapacity(256)
        var inFlight: [UInt8] = []
        for i in 0..<entries.count {
            let entry = entries[i]
            if entry.successes != 0 || entry.failures != 0 {
                values.append(OpcodeSnapshot(opcode: UInt8(i), successes: entry.successes,
                                             failures: entry.failures, slowestSeconds: entry.slowest))
            }
            if entry.inFlight != 0 { inFlight.append(UInt8(i)) }
        }
        let opcodeCount = failureOpcodeOverflow.count + failureOpcodeMask.nonzeroBitCount
        return Snapshot(connectedAt: connectedAt, firstSuccessAt: firstSuccess, lastSuccessAt: lastSuccess,
                        firstFailureOpcode: firstFailureOpcode, firstFailureError: firstFailureError,
                        firstFailureAfterConnect: firstFailureAfterConnect, failuresSinceSuccess: failuresSinceSuccess,
                        consecutiveFailures: consecutiveFailures, consecutiveFailedPolls: consecutiveFailedPolls,
                        failureOpcodeCount: opcodeCount,
                        lastSentOpcode: lastSent, inFlightOpcodes: inFlight, entries: values)
    }

    /// True when this attachment has answered before, and since its last answer
    /// has failed requests at least five seconds apart: two different ones, or
    /// three whole polls. One setting a unit does not support never counts,
    /// because the requests around it are answered.
    public func qualifiesAsNotAnswering() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard firstSuccess != nil, let failureStartedAt, let lastFailureAt,
              lastFailureAt - failureStartedAt >= 5 else { return false }
        return failureOpcodeOverflow.count + failureOpcodeMask.nonzeroBitCount >= 2 || consecutiveFailedPolls >= 3
    }

    /// Transport errors can contain implementation paths or other details
    /// that do not belong in a diagnostics report. Keep the useful generic
    /// message while refusing to retain those details in the session ledger.
    private static func safeError(_ error: String?) -> String? {
        guard let error else { return nil }
        let text = error.replacingOccurrences(of: "\n", with: " ")
        let lower = text.lowercased()
        if text.contains("/") || lower.contains("serial") || lower.contains("hardware")
            || lower.contains("registry") || lower.contains("token") || lower.contains("uuid") {
            return "request failed"
        }
        return String(text.prefix(256))
    }
}
