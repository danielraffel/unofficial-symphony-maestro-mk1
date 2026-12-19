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

    private func setPreferences(_ state: AppState, writable: Bool) {
        state.cachedMixerPreferences = (state.mixerPreferencesCacheKey,
            MixerPreferences(legacyDefaults: .standard, readOnly: !writable))
    }

    @Test("Connected: shown at once, without waiting for the saved settings")
    func doesNotWaitForSavedSettings() async {
        let state = AppState()
        state.launchRevealed = false
        state.launchDiscoveryPending = false
        state.connectionMode = .hardware
        setPreferences(state, writable: false)
        state.beginLaunchReveal()
        await waitUntil({ state.launchRevealed }, limit: .seconds(1))
        #expect(state.launchRevealed)
    }

    @Test("Still looking: held back until the Symphony is found")
    func waitsForDiscovery() async {
        let state = AppState()
        state.launchRevealed = false
        state.launchDiscoveryPending = true
        state.connectionMode = .disconnected
        state.beginLaunchReveal()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(!state.launchRevealed)
        state.connectionMode = .hardware
        state.launchDiscoveryPending = false
        await waitUntil({ state.launchRevealed }, limit: .seconds(1))
        #expect(state.launchRevealed)
    }

    @Test("A mixer restore still running does not hold the status back")
    func doesNotWaitForRestore() async {
        let state = AppState()
        state.launchRevealed = false
        state.launchDiscoveryPending = false
        state.connectionMode = .hardware
        setPreferences(state, writable: true)
        state.restoreStatusNote = PortStatusMessage.restoringMixerAndRouting
        state.beginLaunchReveal()
        await waitUntil({ state.launchRevealed }, limit: .seconds(1))
        #expect(state.launchRevealed)
    }

    @Test("A search that never ends does not hold the window back past the limit")
    func limitRevealsAnyway() async {
        let state = AppState()
        state.launchRevealed = false
        state.launchDiscoveryPending = true
        state.connectionMode = .disconnected
        state.beginLaunchReveal()
        await waitUntil({ state.launchRevealed }, limit: AppState.launchRevealLimit + .seconds(1))
        #expect(state.launchRevealed)
    }
}
