import Foundation
import Testing
@testable import MaestroApp
import MaestroCore

extension StandardDefaultsSuites {
    /// View › Meter Fall Speed.
    @Suite("Meter fall speed", .serialized)
    @MainActor
    struct MeterFallSpeedTests {
        @Test("Fast unless chosen otherwise, and the choice is kept")
        func kept() {
            let key = "meterFallSpeed", before = UserDefaults.standard.object(forKey: key)
            defer { UserDefaults.standard.set(before, forKey: key) }
            UserDefaults.standard.removeObject(forKey: key)
            #expect(AppState().meterFallSpeed == .fast && MeterFallSpeed.standard.rate == 80)
            UserDefaults.standard.set("something else", forKey: key)
            #expect(AppState().meterFallSpeed == .fast)
            let state = AppState()
            state.meterFallSpeed = .slow
            #expect(state.cardMeterFrames.fallRate == 40 && AppState().meterFallSpeed == .slow)

            var now = 10.0
            state.controlOnlyNow = { now }
            for speed in MeterFallSpeed.allCases {
                state.meterFallSpeed = speed
                state.mixerMeterLevels = state.smoothMeterLevels(\.mixerMeterLevels, raw: [0])
                now += 0.1
                let fallen = state.smoothMeterLevels(\.mixerMeterLevels, raw: [-60])
                #expect(abs(fallen[0] + speed.rate / 10) < 0.001, "\(speed)")
            }
        }
    }
}
