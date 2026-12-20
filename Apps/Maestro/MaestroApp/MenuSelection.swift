import Foundation
import SwiftUI

extension Binding {
    /// This selection, applied once the pop-up menu that chose it has closed.
    ///
    /// SwiftUI applies a menu Picker's selection from inside AppKit's
    /// menu-selection callback, while the menu is still fading out. On a page
    /// as large as Device Settings, the update that follows (every section's
    /// body and layout) held the main thread for about 0.2 s, and the menu sat
    /// half-faded until it finished (sampled 2026-12-20 on the Sample Rate
    /// menu). A block queued for the main run loop's default mode runs only
    /// after the menu's own tracking loop has ended, so the menu closes first
    /// and the page updates right after. Nothing else changes: the value, the
    /// `onChange` handlers and what they send are the same, one turn later.
    @MainActor
    func appliedAfterMenuCloses() -> Binding<Value> {
        Binding(
            get: { self.wrappedValue },
            set: { newValue in
                let apply = MenuSelectionApply(binding: self, value: newValue)
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated { apply.run() }
                }
            })
    }
}

/// Carries a selection to the main run loop. Created, run and discarded on the
/// main thread only.
private struct MenuSelectionApply<Value>: @unchecked Sendable {
    let binding: Binding<Value>
    let value: Value
    @MainActor func run() { binding.wrappedValue = value }
}
