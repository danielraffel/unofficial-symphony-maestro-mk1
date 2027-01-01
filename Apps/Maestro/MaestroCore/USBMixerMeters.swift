/// The Mixer page's Software Return and Master levels over USB, from two
/// sources: the helper's peaks of what the Mac plays, known on every pass
/// without asking the unit, and the unit's own mixer meters, read on every
/// other pass.
///
/// The Mac's peaks lead. The unit reports the same sound again on its next
/// read, and taking the louder of the two would push a falling bar up a second
/// time. So a unit level the Mac's playback explains adds nothing; one it does
/// not is shown: inputs in the Master, and all playback of an app that uses the
/// Symphony's own "USB Audio" device, which the helper never sees.
///
/// Slots: Software Return L/R of mixers 1 and 2, then their Master L/R. dBFS.
public struct USBMixerMeters: Equatable, Sendable {
    public static let slots = 8
    /// The unit may read this much more than the Mac for the same sound.
    static let tolerance = 1.0

    /// Playback since the unit's last read, and between the two before it: the
    /// unit's level can be of a sound that old.
    private var recent = Self.silence, earlier = Self.silence
    private var unitOnly = Self.silence, unitOnlyBefore = Self.silence
    private var passesSincePlayback = Int.max
    private static let silence = [Double](repeating: -60, count: slots)

    public init() {}

    /// In the last two seconds the unit reported playback the helper did not
    /// see: only the unit's reads show it, so they come more often.
    public var unitLeads: Bool { passesSincePlayback < 40 }

    /// One pass. `software` is nil when the helper did not answer, `unit` on a
    /// pass that did not read the unit's mixer meters. `alreadyShown` is the
    /// Mac's playback since the last pass that `between` has put on screen: it
    /// explains what the unit reports, but must not lift the bars again.
    public mutating func levels(software: [Double]?, alreadyShown: [Double]? = nil, unit: [Double]?) -> [Double] {
        let software = Self.sized(software)
        recent = zip(zip(recent, software).map(max), Self.sized(alreadyShown)).map(max)
        if passesSincePlayback < Int.max { passesSincePlayback += 1 }
        guard let unit = unit.map({ Self.sized($0) }) else {
            // Nothing new from the unit: a steady level stays, and one that was
            // in the last read only, such as a click, starts to fall.
            return between(software: software)
        }
        unitOnlyBefore = unitOnly
        for slot in 0..<Self.slots {
            let explained = max(recent[slot], earlier[slot]) + Self.tolerance
            unitOnly[slot] = unit[slot] > explained ? unit[slot] : min(unitOnly[slot], unit[slot])
        }
        if unitOnly.prefix(4).contains(where: { $0 > -60 }) { passesSincePlayback = 0 }
        earlier = recent
        recent = Self.silence
        return zip(software, unitOnly).map(max)
    }

    /// What to show between two passes, when only the Mac's playback is new.
    public func between(software: [Double]) -> [Double] {
        zip(Self.sized(software), zip(unitOnly, unitOnlyBefore).map(min)).map(max)
    }

    private static func sized(_ levels: [Double]?) -> [Double] {
        Array(((levels ?? []) + silence).prefix(slots))
    }
}
