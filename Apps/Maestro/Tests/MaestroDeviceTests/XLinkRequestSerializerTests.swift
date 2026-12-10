import Foundation
import Testing
@testable import MaestroDevice

@Suite("ThunderBridge XLink request ordering")
struct XLinkRequestSerializerTests {
    private final class EventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func record(_ value: String) { lock.withLock { values.append(value) } }
        var events: [String] { lock.withLock { values } }
    }

    @Test("a pending user write runs before a later meter read")
    func writeHasPriorityOverQueuedReads() {
        let serializer = XLinkRequestSerializer()
        let readEntered = DispatchSemaphore(value: 0)
        let releaseRead = DispatchSemaphore(value: 0)
        let writeFinished = DispatchSemaphore(value: 0)
        let secondReadFinished = DispatchSemaphore(value: 0)
        let recorder = EventRecorder()

        DispatchQueue.global().async {
            serializer.withRead {
                recorder.record("read-start")
                readEntered.signal()
                releaseRead.wait()
                recorder.record("read-end")
            }
        }
        #expect(readEntered.wait(timeout: .now() + 1) == .success)
        DispatchQueue.global().async {
            serializer.withWrite {
                recorder.record("write")
            }
            writeFinished.signal()
        }
        DispatchQueue.global().async {
            serializer.withRead {
                recorder.record("read-2")
            }
            secondReadFinished.signal()
        }
        releaseRead.signal()
        #expect(writeFinished.wait(timeout: .now() + 1) == .success)
        #expect(secondReadFinished.wait(timeout: .now() + 1) == .success)
        #expect(recorder.events == ["read-start", "read-end", "write", "read-2"])
    }
}
