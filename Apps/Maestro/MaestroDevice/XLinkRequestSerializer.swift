import Foundation

/// Serializes synchronous XLink requests with priority for user writes.
///
/// A meter read can take the link for a few milliseconds. Once a user write
/// is waiting, later meter reads stay out of the queue until that write lands.
/// This keeps one request in flight and preserves the edit-before-meter order
/// without making callers know about the transport's implementation.
public final class XLinkRequestSerializer: @unchecked Sendable {
    private let condition = NSCondition()
    private var active = false
    private var pendingWrites = 0

    public init() {}

    public func withRead<T>(_ body: () throws -> T) rethrows -> T {
        condition.lock()
        while active || pendingWrites > 0 { condition.wait() }
        active = true
        condition.unlock()
        defer {
            condition.lock()
            active = false
            condition.broadcast()
            condition.unlock()
        }
        return try body()
    }

    public func withWrite<T>(_ body: () throws -> T) rethrows -> T {
        condition.lock()
        pendingWrites += 1
        while active { condition.wait() }
        pendingWrites -= 1
        active = true
        condition.unlock()
        defer {
            condition.lock()
            active = false
            condition.broadcast()
            condition.unlock()
        }
        return try body()
    }
}
