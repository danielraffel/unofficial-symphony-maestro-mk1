import Testing
import MaestroCore
@testable import MaestroApp

@MainActor
@Suite("Restore note in the status bar")
struct RestoreNoteDelayTests {
    private func state() -> AppState {
        let state = AppState()
        state.launchRevealed = true
        state.connectionMode = .hardware
        state.restoreNoteDelay = .milliseconds(150)
        return state
    }

    @Test("A restore that ends within the delay never shows its note")
    func short() async {
        let state = state()
        let before = state.endpointStatusMessage
        state.restoreStatusNote = PortStatusMessage.restoringMixerAndRouting
        state.scheduleRestoreNote()
        #expect(state.endpointStatusMessage == before)
        try? await Task.sleep(for: .milliseconds(50))
        state.restoreStatusNote = nil
        state.scheduleRestoreNote()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!state.restoreNoteShown)
        #expect(state.endpointStatusMessage == before)
    }

    @Test("A restore that lasts longer shows its note, and it goes at once when done")
    func long() async {
        let state = state()
        state.restoreStatusNote = PortStatusMessage.restoringMixerAndRouting
        state.scheduleRestoreNote()
        #expect(!state.restoreNoteShown)
        // Under a loaded test run the task can be late: wait for it, bounded.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !state.restoreNoteShown, clock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(state.endpointStatusMessage == PortStatusMessage.restoringMixerAndRouting)
        state.restoreStatusNote = nil
        state.scheduleRestoreNote()
        #expect(!state.restoreNoteShown)
        #expect(state.endpointStatusMessage != PortStatusMessage.restoringMixerAndRouting)
    }
}
