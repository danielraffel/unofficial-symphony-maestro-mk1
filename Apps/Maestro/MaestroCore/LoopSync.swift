import Foundation

/// Original System Setup clocking controls:
/// og_source/maestro2/App/Controllers/APSystemClockingViewController.m:195-260.
/// Off uses the first unit as master, while retaining the Loop Sync master choice:
/// og_source/maestrolink/Software/SymphonyPeripheralDevice.cpp:340-346.
public struct LoopSyncSettings: Equatable, Sendable {
    public var enabled: Bool
    public var master: DeviceUnit
    public init(enabled: Bool = true, master: DeviceUnit = .a) {
        self.enabled = enabled; self.master = master
    }
    public init?(word: UInt32) {
        guard word <= 3 else { return nil }
        self.init(enabled: word & 1 == 0, master: word & 2 == 0 ? .a : .b)
    }
    public static let defaultsKey = "symphony.loopSync.v1"
    public static func saved(in defaults: UserDefaults) -> Self? {
        guard let number = defaults.object(forKey: defaultsKey) as? NSNumber else { return nil }
        return Self(word: number.uint32Value)
    }
    public func save(in defaults: UserDefaults) { defaults.set(word, forKey: Self.defaultsKey) }
    public var word: UInt32 { (enabled ? 0 : 1) | (master == .a ? 0 : 2) }
    public var effectiveMaster: DeviceUnit { enabled ? master : .a }
    public func role(_ unit: DeviceUnit) -> String {
        if unit == effectiveMaster { return enabled ? "Loop Sync master" : "Master (Loop Sync off)" }
        return enabled ? "Loop Sync (follows \(effectiveMaster.name))" : "Word Clock"
    }
    /// B7: with one Symphony I/O on the card the box is shown too, as the
    /// original showed it whenever every peripheral supported it
    /// (SymphonyController.cpp:1032-1043); there it sets unit A's Loop Sync
    /// output only. Needs driver build 144.
    public static func availableWithOneUnit(symphonyOnCard: Bool, unitBConfigured: Bool,
                                            build: ServingDextBuild?) -> Bool {
        guard symphonyOnCard, !unitBConfigured, case .build(let n)? = build else { return false }
        return n >= 144
    }

    public static func available(in routing: SymphonyRoutingModel) -> Bool {
        guard routing.hostChannels == 64, routing.unitBConfigured else { return false }
        return DeviceUnit.allCases.allSatisfy {
            let port: SymphonyRoutingModel.Port = $0 == .a ? .one : .two
            return routing.allows(.clock, at: .peripheral(.init(port: port)!))
        }
    }
}

/// The info button next to "Use Loop Sync", after Apogee's manual
/// (System Setup, item 6).
public enum LoopSyncInfo {
    public static let paragraphs = [
        "With two Symphony I/Os, the units lock to each other through their **Loop Sync** connection. Turn it off to clock each unit separately (\"star-clocking\", for example from a word clock). Apogee recommends Loop Sync.",
        "With one Symphony I/O, Loop Sync sends the unit's clock out of its **Loop Out** connector and terminates **Loop In**. Nothing else changes, so you can leave it on unless you use those connectors for something else.",
        "As in Apogee's software it is on by default, and Maestro remembers your choice.",
    ]

    public static let hdParagraphs = [
        "With two or more Symphony I/Os, **Loop Sync** keeps them on the same clock, through a cable from each unit's **Loop Out** to the next unit's **Loop In**. Apogee recommends it.",
        "Turn it off to clock each unit separately (\"star clocking\"), for example from a word clock.",
        "With one Symphony I/O, you can leave it as it is.",
    ]

    public static let toggleHelp = "Lock Symphony I/Os to the same clock over their Loop Sync connection."

    public static let availability =
        "**Use Loop Sync** appears in Pro Tools HD mode over USB, and on ThunderBridge or the Symphony 64 PCIe card. It is hidden in USB Audio and Standalone modes and when an AD-16X, DA-16X or Rosetta with an X-Symphony card is on the other port."
}

/// Configuration is never evidence of lock. Selector 13 reports each separately.
public struct LoopSyncState: Equatable, Sendable {
    public let settings: LoopSyncSettings
    public let valid: Bool
    public let lockA: UInt32
    public let lockB: UInt32
    public let sourceA: UInt32
    public let sourceB: UInt32
    public static func decode(_ words: [UInt32]) -> Self? {
        guard words.count == 6, let settings = LoopSyncSettings(word: words[0]),
              words[1] <= 1, words[2] <= 2, words[3] <= 2 else { return nil }
        return Self(settings: settings, valid: words[1] == 1, lockA: words[2], lockB: words[3],
                    sourceA: words[4], sourceB: words[5])
    }
    /// "Ready" or "Clock Mismatch", by the original's rule
    /// (SymphonyIO.cpp:1553-1568): a unit on its Internal clock is always
    /// ready; on any other source, its "external clock locked" flag decides.
    public func lockText(_ unit: DeviceUnit) -> String {
        let flag = unit == .a ? lockA : lockB
        guard flag != 0 else { return "Not read" }
        // A unit following the other through Loop Sync runs on Loop Sync
        // (3), whatever source it has stored.
        let following = settings.enabled && settings.effectiveMaster != unit
        let source = following ? UInt32(3) : sourceKey(unit)
        return ClockSourceMenu.isLocked(sourceKey: source, externalClockLocked: flag == 2)
            ? "Ready" : "Clock Mismatch"
    }
    public func role(_ unit: DeviceUnit) -> String { valid ? settings.role(unit) : "Not confirmed" }
    public func sourceKey(_ unit: DeviceUnit) -> UInt32 {
        let value = unit == .a ? sourceA : sourceB
        let source = UInt8(truncatingIfNeeded: value)
        return source >= 4 ? ClockSourceMenu.key(source: source, boardInput: UInt8(truncatingIfNeeded: value >> 8)) : UInt32(source)
    }
}
