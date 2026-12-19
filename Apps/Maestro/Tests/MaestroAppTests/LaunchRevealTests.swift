import Foundation
import Testing
@testable import MaestroApp
import MaestroCore
import MaestroDevice

/// The window holds back what depends on the Symphony until the launch has
/// settled, then shows it in one fade (owner, 2026-12-18).
@Suite("Launch reveal", .serialized)
@MainActor
struct LaunchRevealTests {
    private func waitUntil(_ condition: () -> Bool, limit: Duration = .seconds(3)) async {
        let deadline = ContinuousClock.now + limit
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("While looking, the badge says Connecting and the bar keeps looking; nothing says Disconnected")
    func lookingIsNeutral() {
        let state = AppState()
        state.launchRevealed = false
        state.connectionMode = .hardware
        state.statusMessage = "Connected via USB"
        #expect(state.endpointStatusMessage == "Looking for your Symphony…")
        state.launchRevealed = true
        #expect(state.endpointStatusMessage == "Connected via USB")
    }

    @Test("Nothing found: the window is shown at once, as it is")
    func noSymphonyRevealsAtOnce() async {
        let state = AppState()
        state.launchRevealed = false
        state.launchDiscoveryPending = false
        state.connectionMode = .disconnected
        state.beginLaunchReveal()
        await waitUntil { state.launchRevealed }
        #expect(state.launchRevealed)
    }

    @Test("Connected: shown once nothing is being restored, not before")
    func waitsForRestoreToSettle() async {
        let state = AppState()
        state.launchRevealed = false
        state.launchDiscoveryPending = false
        state.connectionMode = .hardware
        state.restoreStatusNote = PortStatusMessage.restoringMixerAndRouting
        state.beginLaunchReveal()
        try? await Task.sleep(for: .milliseconds(400))
        #expect(!state.launchRevealed)
        state.restoreStatusNote = nil
        await waitUntil { state.launchRevealed }
        #expect(state.launchRevealed)
    }

    @Test("A restore that never settles does not hold the window back past the limit")
    func limitRevealsAnyway() async {
        let state = AppState()
        state.launchRevealed = false
        state.launchDiscoveryPending = false
        state.connectionMode = .hardware
        state.restoreStatusNote = PortStatusMessage.restoringMixerAndRouting
        state.beginLaunchReveal()
        await waitUntil({ state.launchRevealed }, limit: AppState.launchRevealLimit + .seconds(1))
        #expect(state.launchRevealed)
    }
}
