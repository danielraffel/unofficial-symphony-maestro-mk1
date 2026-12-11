import Foundation

/// Serializes synchronous XLink requests with priority for user writes.
///
/// A meter read can take the link for a few milliseconds. Once a user write
/// is waiting, later meter reads stay out of the queue until that write lands.
/// This keeps one request in flight and preserves the edit-before-meter order
/// without making callers know about the transport's implementation.
public final class XLinkRequestSerializer: @unchecked Sendable {
    private enum Operation {
        case read(Int)
        case write(Int)

        var id: Int {
            switch self {
            case .read(let id), .write(let id): return id
            }
        }

        var isWrite: Bool {
            if case .write = self { return true }
            return false
        }
    }

    private let condition = NSCondition()
    private var active = false
    private var nextID = 0
    private var waiting: [Operation] = []

    private func begin(write: Bool) {
        let operation: Operation
        if write {
            operation = .write(nextID)
        } else {
            operation = .read(nextID)
        }
        nextID += 1
        waiting.append(operation)
        while active || !isNext(operation.id) { condition.wait() }
        waiting.removeAll { $0.id == operation.id }
        active = true
    }

    private func isNext(_ id: Int) -> Bool {
        if let write = waiting.first(where: { $0.isWrite }) {
            return write.id == id
        }
        return waiting.first?.id == id
    }

    private func finish() {
        condition.lock()
        active = false
        condition.broadcast()
        condition.unlock()
    }

    public init() {}

    public func withRead<T>(_ body: () throws -> T) rethrows -> T {
        condition.lock()
        begin(write: false)
        condition.unlock()
        defer { finish() }
        return try body()
    }

    public func withWrite<T>(_ body: () throws -> T) rethrows -> T {
        condition.lock()
        begin(write: true)
        condition.unlock()
        defer { finish() }
        return try body()
    }
}
