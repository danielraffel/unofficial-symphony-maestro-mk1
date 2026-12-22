import Combine
import Foundation
import Testing
@testable import MaestroApp

extension StandardDefaultsSuites {
/// The first launch turns scheduled checks on right after the updater reports
/// them off. The two reports arrive later, and writing them back flipped the
/// setting for ever, which rebuilt every view about 40 times a second
/// (2026-12-22).
@Suite("Automatic update setting settles")
@MainActor
struct UpdateSettingLoopTests {
    @Test func quickChangesSettle() async throws {
        let updates = UpdateController(startsUpdater: false)
        let original = updates.automaticallyChecksForUpdates
        defer { updates.automaticallyChecksForUpdates = original }
        try await Task.sleep(for: .milliseconds(100))
        updates.automaticallyChecksForUpdates = false
        updates.automaticallyChecksForUpdates = true
        var changes = 0
        let watch = updates.$automaticallyChecksForUpdates.dropFirst().sink { _ in changes += 1 }
        defer { watch.cancel() }
        try await Task.sleep(for: .milliseconds(500))
        #expect(changes <= 2, "the setting kept flipping: \(changes)")
        #expect(updates.automaticallyChecksForUpdates)
    }
}
}
