import Foundation

/// App-side admission only: never holds a transport/sequence lock or performs I/O.
/// The current connection is held closed at sleep and reopens only after
/// wake validation. A replaced connection is held by the app before use.
/// Evidence: og_source/maestrolink/Software/SymphonyIOSymphonyPeripheralDevice.cpp:247-325.
///
/// Issue 70: it also counts the writes it has admitted and not yet finished,
/// so a process handing the unit to another (the restore agent yielding to the
/// app) can wait until no write of its own is still in the driver
/// (`retireAndDrain`). Admission and the count change in one locked step:
/// once `retire` has returned, no new write starts.
///
/// Closing (the restore agent letting go while a two-unit replay it stopped
/// still owes the units their unlock): only a write made inside
/// `isCleanup` is admitted, so the unlock goes out and nothing else does.
public final class HardwareWriteGate: @unchecked Sendable {
    private enum State { case open, validating, closing, retired }
    private let lock = NSLock()
    private var state: State = .open
    private var inFlight = 0

    /// Set (with `$isCleanup.withValue(true)`) around a clean-up write that
    /// a closing gate still admits: a stopped replay's unlock.
    @TaskLocal public static var isCleanup = false

    public init() {}
    /// Called with `lock` held.
    private func admitsLocked() -> Bool {
        state == .open || (state == .closing && Self.isCleanup)
    }
    public var allowsWrites: Bool { lock.withLock { admitsLocked() } }
    public func holdForValidation() { lock.withLock { if state == .open { state = .validating } } }
    /// Admit only clean-up writes from here on (`isCleanup`); `retire` ends
    /// those too.
    public func close() { lock.withLock { if state == .open { state = .closing } } }
    public func retire() { lock.withLock { state = .retired } }
    public func openAfterValidation() { lock.withLock { if state == .validating { state = .open } } }
    public func check() throws {
        guard allowsWrites else { throw DeviceConnectionError.notConnected }
    }

    /// Writes admitted and not yet returned.
    public var inFlightWrites: Int { lock.withLock { inFlight } }

    /// Admit one write and count it, in one locked step; false (nothing
    /// counted) when writes are not allowed. Pair every true with `endWrite()`.
    public func beginWrite() -> Bool {
        lock.withLock {
            guard admitsLocked() else { return false }
            inFlight += 1
            return true
        }
    }

    public func endWrite() { lock.withLock { inFlight -= 1 } }

    /// Run `body` as one admitted write, or throw `notConnected` without
    /// running it when writes are not allowed.
    public func admitted<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard admitsLocked() else { throw DeviceConnectionError.notConnected }
            inFlight += 1
        }
        defer { lock.withLock { inFlight -= 1 } }
        return try body()
    }

    /// Stop admitting writes and wait until every admitted write has returned.
    /// True when drained, false when `timeout` passed first (a write stuck in
    /// the transport). Polls without blocking the caller's actor.
    public func retireAndDrain(timeout: Duration, poll: Duration = .milliseconds(5)) async -> Bool {
        retire()
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while inFlightWrites > 0 {
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: poll)
        }
        return true
    }
}
