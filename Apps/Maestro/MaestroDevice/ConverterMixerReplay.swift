import Foundation
import MaestroCore

/// Card-mixer writes for the additional receive slots owned by a counted
/// port-2 converter chain. The chain's state is kept by the app, while the
/// driver accepts the same 0xB0-0xB3 property path as the other card inputs.
public enum ConverterMixerReplay {
    public static func writes(mixer: Int, channels: [CardLayout.MixerChannel],
                              states: [MixerChannelState]) -> [ThunderboltPreset.Write] {
        guard mixer >= 0, mixer < 2 else { return [] }
        let base = UInt32(mixer + 1) << 16
        var writes: [ThunderboltPreset.Write] = []
        for index in channels.indices {
            guard index < states.count else { continue }
            let channel = channels[index]
            guard channel.hardwareIndex >= 32, channel.hardwareIndex < 64 else { continue }
            let state = states[index]
            let element = base | UInt32(channel.hardwareIndex)
            writes += [
                .property(PropertyAddress(selector: .mixerChannelLevel, element: element), .float64(state.level)),
                .property(PropertyAddress(selector: .mixerChannelPan, element: element), .float64(state.pan)),
                .property(PropertyAddress(selector: .mixerChannelMute, element: element), .bool(state.isMuted)),
                .property(PropertyAddress(selector: .mixerChannelSolo, element: element), .bool(state.isSoloed)),
            ]
        }
        return writes
    }
}
