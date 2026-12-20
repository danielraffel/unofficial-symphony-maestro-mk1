import Foundation
import Testing
@testable import MaestroApp
import MaestroCore

/// Device Settings at launch lays out the rows of the transport Maestro was
/// on last time, and the status bar never says "Clock Mismatch" before the
/// lock state is read (owner, 2026-12-19).
@MainActor
struct LaunchLayoutTests {
    private func defaults() -> UserDefaults {
        let name = "LaunchLayoutTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func remembersTheLastTransportInItsOwnDefaults() {
        let d = defaults()
        #expect(LaunchLayout.lastTransport(in: d) == nil)
        LaunchLayout.remember(.thunderbolt, in: d)
        #expect(LaunchLayout.lastTransport(in: d) == .thunderbolt)
        LaunchLayout.remember(.usb, in: d)
        #expect(LaunchLayout.lastTransport(in: d) == .usb)
    }

    @Test func testsNeverWriteTheAppsOwnPreference() {
        // The test runner is not the app: the shared preference is left alone.
        #expect(!LaunchLayout.writes)
    }

    @Test func layoutFollowsTheLastTransportOnlyWhileLooking() {
        let d = defaults()
        LaunchLayout.remember(.thunderbolt, in: d)
        let state = AppState(arguments: [], defaults: d)
        #expect(!state.launchRevealed)
        #expect(state.layoutPending)
        #expect(state.layoutTransport == .thunderbolt)
        state.revealLaunch()
        // Found nothing: no reserved rows once the window shows.
        #expect(state.layoutTransport == nil)
        state.transportType = .usb
        #expect(state.layoutTransport == .usb)
        #expect(LaunchLayout.lastTransport(in: d) == .usb)
    }

    @Test func noLayoutWithoutAnEarlierConnection() {
        let state = AppState(arguments: [], defaults: defaults())
        #expect(state.layoutTransport == nil)
    }

    @Test func clockUnreadIsADashNotAMismatch() {
        let state = AppState(arguments: [], defaults: defaults())
        state.connectionMode = .hardware
        state.revealLaunch()
        let unread = StatusBarClock(state: state, observedRate: 48_000, observedSource: "Internal", observedLock: nil)
        #expect(unread.locked == nil)
        let unlocked = StatusBarClock(state: state, observedRate: 48_000, observedSource: "Internal", observedLock: false)
        #expect(unlocked.locked == false)
        let locked = StatusBarClock(state: state, observedRate: 48_000, observedSource: "Internal", observedLock: true)
        #expect(locked.locked == true)
    }
}
