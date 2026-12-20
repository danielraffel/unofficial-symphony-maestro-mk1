import Foundation
import SwiftUI
import Testing
@testable import MaestroApp

/// A menu's selection on Device Settings is applied once the menu has closed,
/// so the page's update no longer freezes the menu half-faded (owner,
/// 2026-12-20, Sample Rate menu).
@MainActor
struct MenuSelectionTests {
    final class Box { var value = 0 }

    @Test func theSelectionIsAppliedOnTheNextDefaultModeTurnNotInsideTheMenuCallback() {
        let box = Box()
        let binding = Binding(get: { box.value }, set: { box.value = $0 }).appliedAfterMenuCloses()

        binding.wrappedValue = 48_000
        #expect(box.value == 0, "applied while the menu would still be closing")

        // A menu's tracking loop runs in its own mode: nothing is applied there.
        _ = RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.05))
        #expect(box.value == 0, "applied inside the menu's tracking loop")

        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        #expect(box.value == 48_000)
    }

    @Test func readsPassThroughAndTheLastOfSeveralSelectionsWins() {
        let box = Box()
        let binding = Binding(get: { box.value }, set: { box.value = $0 }).appliedAfterMenuCloses()
        box.value = 7
        #expect(binding.wrappedValue == 7)

        binding.wrappedValue = 1
        binding.wrappedValue = 2
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        #expect(box.value == 2)
    }
}
