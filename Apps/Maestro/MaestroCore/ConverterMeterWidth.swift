import Foundation

/// How many meter strips the output bank needs for a converter chain.
///
/// Maestro sizes its meter arrays from the audio device's streams when it
/// connects, which gives 32. A converter chain on both ThunderBridge ports
/// plays up to 64 host outputs, and 32 can become 64 (and back) without a
/// reconnect, so the bank follows the host outputs in use.
public enum ConverterMeterWidth {
    /// The card meters 64 host channels each way at most.
    public static let maximum = 64

    /// The strip count to use: `base` (what the device's streams give), or
    /// the converter host channels in use when that is more. Nil host
    /// channels (the layout does not follow converters) leaves `base`.
    public static func strips(base: Int, hostChannels: Int?) -> Int {
        guard let hostChannels else { return base }
        return max(base, min(hostChannels, maximum))
    }

    /// `levels` cut or padded with silence to `count`; unchanged when it
    /// already has that many.
    public static func resized(_ levels: [Double], to count: Int) -> [Double] {
        if levels.count == count { return levels }
        if levels.count > count { return Array(levels.prefix(max(0, count))) }
        return levels + [Double](repeating: -60.0, count: count - levels.count)
    }
}
