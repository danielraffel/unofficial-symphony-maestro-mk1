import Foundation
import Testing
@testable import MaestroDevice

/// A tester's Software Return came back at an old level after every launch
/// (2026-12-17) though Maestro had saved the new one. Diagnostics must say
/// when the saved mixer levels were missing at launch and an older copy
/// replaced them, and whether macOS accepted each save.
@Suite("Mixer state: a lost save is noted for Diagnostics")
struct MixerStateLossNoteTests {
    @Test("levels refilled from the first-seen copy leave a note, a normal launch leaves none")
    func refillIsNoted() {
        let d = ScratchUserDefaults(suiteName: "maestro.tests.mixerLoss.\(UUID().uuidString)")!
        defer { d.cleanup() }
        let scope = "unit:v3:\(UUID().uuidString)"
        let missing = "Mixer state mixerWideState.\(scope) was missing"
        func notes() -> Int { MixerPreferences.launchLog.filter { $0.contains(missing) }.count }

        d.set(-19.0, forKey: "mixerSWReturnLeftLevel_0")
        var preferences = MixerPreferences(defaults: d, scope: scope, migrate: true)
        #expect(preferences.object(forKey: "mixerSWReturnLeftLevel_0") as? Double == -19)
        #expect(notes() == 1)

        preferences.set(0.0, forKey: "mixerSWReturnLeftLevel_0")
        preferences.logMixerSave(mixer: 0)
        #expect(MixerPreferences.launchLog.contains { $0.contains(scope) && $0.contains("Software Return 0 dB (stored)") })
        preferences = MixerPreferences(defaults: d, scope: scope, migrate: true)
        #expect(preferences.object(forKey: "mixerSWReturnLeftLevel_0") as? Double == 0)
        #expect(notes() == 1)

        d.removeObject(forKey: "mixerWideState.\(scope)")
        preferences = MixerPreferences(defaults: d, scope: scope, migrate: true)
        #expect(preferences.object(forKey: "mixerSWReturnLeftLevel_0") as? Double == -19)
        #expect(notes() == 2)
        #expect(MixerPreferences.launchLog.contains { $0.contains(missing) && $0.contains("Mix 1 Software Return -19 dB") })
    }
}
