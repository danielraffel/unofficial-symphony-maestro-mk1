import Foundation
import MaestroCore

extension ChannelStateStore {
    /// Bundle recall commits to the same physical owner as page edits/replay.
    /// Called only after the existing hardware transaction and commit fences.
    public func saveMixerPreset(_ mixers: [ThunderboltPreset.Mixer], sourceCount: Int) throws {
        let preferences = mixerPreferences
        for (index, mixer) in mixers.enumerated() {
            save(mixer.channels, for: Self.mixerKey(index))
            if mixer.source < sourceCount {
                preferences.set(mixer.source, forKey: "mixerSoftwareReturnSource_\(index)")
            }
            preferences.set(mixer.master, forKey: "mixerMasterLevel_\(index)")
            MixerStateSnapshot.saveSoftwareReturn(mixer.softwareReturn, mixer: index, preferences: preferences)
            // The levels the Mixer page and every restore read first. Without
            // them the level from before the load came back (before 1.0.17).
            for side in ["Left", "Right"] {
                preferences.set(mixer.master, forKey: "mixerMaster\(side)Level_\(index)")
                preferences.set(mixer.softwareReturn.level, forKey: "mixerSWReturn\(side)Level_\(index)")
            }
        }
    }
}
