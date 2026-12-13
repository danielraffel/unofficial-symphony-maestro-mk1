import Foundation
import Testing
@testable import MaestroApp

/// The one-owner rule between the app and the headless restore
/// (`RestoreOwnershipLock`): flock conflicts between two opens of the file,
/// in one process as between two.
@MainActor
struct RestoreOwnershipTests {
    private func scratchURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("maestro-restore-owner-\(UUID().uuidString)")
            .appendingPathComponent("restore-owner.lock")
    }

    @Test("a second taker fails while the first holds the lock, and succeeds once it is gone")
    func secondTakerFails() throws {
        let url = scratchURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var first = RestoreOwnershipLock.tryAcquire(at: url)
        #expect(first != nil)
        #expect(RestoreOwnershipLock.tryAcquire(at: url) == nil)
        first = nil
        #expect(RestoreOwnershipLock.tryAcquire(at: url) != nil)
    }

    @Test("the app takes a free lock without asking anyone to stop")
    func appTakesFreeLock() async {
        let url = scratchURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var asked = 0
        let lock = await RestoreOwnershipLock.acquireForApp(at: url, requestYield: { asked += 1 })
        #expect(lock != nil)
        #expect(asked == 0)
    }

    @Test("the app asks the headless run to stop and gets the lock when it has gone")
    func appTakesOverFromHeadless() async {
        let url = scratchURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var headless = RestoreOwnershipLock.tryAcquire(at: url)
        #expect(headless != nil)
        var asked = 0
        let lock = await RestoreOwnershipLock.acquireForApp(at: url, timeout: .seconds(2), requestYield: {
            asked += 1
            // The headless run exits; the kernel releases its lock.
            headless = nil
        })
        #expect(asked == 1)
        #expect(lock != nil)
        #expect(headless == nil)
    }

    @Test("a headless run that does not go does not keep the app from starting")
    func appGivesUpAfterTimeout() async {
        let url = scratchURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let headless = RestoreOwnershipLock.tryAcquire(at: url)
        #expect(headless != nil)
        let started = ContinuousClock.now
        let lock = await RestoreOwnershipLock.acquireForApp(at: url, timeout: .milliseconds(200),
                                                            poll: .milliseconds(20), requestYield: {})
        #expect(lock == nil)
        #expect(ContinuousClock.now - started < .seconds(2))
        withExtendedLifetime(headless) {}
    }

    @Test("a lock file that cannot be opened never delays the app")
    func unusableLockDoesNotWait() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("maestro-restore-owner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the folder should be: nothing under it can be opened.
        try Data().write(to: folder)
        let url = folder.appendingPathComponent("restore-owner.lock")
        var asked = 0
        let started = ContinuousClock.now
        let lock = await RestoreOwnershipLock.acquireForApp(at: url, timeout: .seconds(2), requestYield: { asked += 1 })
        #expect(lock == nil)
        #expect(asked == 0)
        #expect(ContinuousClock.now - started < .milliseconds(500))
    }

    @Test("the stop request is scoped to this user")
    func yieldNameIsPerUser() {
        #expect(RestoreOwnershipLock.yieldNotificationName(uid: 501) == "com.danielraffel.maestro.restore.yield.501")
        #expect(RestoreOwnershipLock.yieldNotificationName(uid: 502) != RestoreOwnershipLock.yieldNotificationName(uid: 501))
    }
}
