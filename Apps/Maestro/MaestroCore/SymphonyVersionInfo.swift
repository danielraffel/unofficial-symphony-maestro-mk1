import Foundation

/// The seven components a Symphony I/O reports with `SymphonyIOVersion` (0xA0),
/// as nValue. Same numbering as the original's `SymphonyIOVersionType`
/// (og_source/maestrolink/Software/SymphonyIO/SymphonyIOVendorSpecific.h:792-801).
///
/// Named apart from MaestroDevice's older `SymphonyIOVersionType`, which the USB
/// `.version` property uses for type 0 only.
public enum SymphonyVersionComponent: UInt32, CaseIterable, Sendable, Hashable {
    case overall = 0
    case mainFPGA = 1
    case primaryFPGA = 2
    case secondaryFPGA = 3
    case mainBoardHardware = 4
    case primaryBoardHardware = 5
    case secondaryBoardHardware = 6

    /// The FPGA component of an option-board slot (0 or 1).
    public static func fpga(slot: Int) -> SymphonyVersionComponent {
        slot == 0 ? .primaryFPGA : .secondaryFPGA
    }

    /// The hardware component of an option-board slot (0 or 1).
    public static func hardware(slot: Int) -> SymphonyVersionComponent {
        slot == 0 ? .primaryBoardHardware : .secondaryBoardHardware
    }

    /// The text the original's version dictionary showed for this reply.
    ///
    /// - Overall is the unit's (XMOS) firmware, one BCD byte per field, shown
    ///   `%d.%d.%d` (og_source/maestrolink/Software/SymphonyIO.cpp:1436-1442).
    /// - An FPGA is its major byte, `v%X` (SymphonyIO.cpp:1445 for the main FPGA,
    ///   :1483-1487 and :1532-1537 for the boards). The original's "b" suffix
    ///   (:1484) needs an SPI-flash page probe Maestro does not make, so it is
    ///   never added.
    /// - A hardware version is the major byte only; the firmware leaves the
    ///   other two zero (og_source/symphonymk1/ext/SymphonyIO/Software/XMOS/
    ///   SymphonyIO/src/Bulldog/MAL/MainController/SymphonyIOMainController.cpp:459-481).
    public func displayText(_ reply: SymphonyVersionReply) -> String {
        switch self {
        case .overall:
            func bcd(_ byte: UInt8) -> Int { Int(byte >> 4) * 10 + Int(byte & 0x0F) }
            return "\(bcd(reply.major)).\(bcd(reply.minor)).\(bcd(reply.build))"
        case .mainFPGA, .primaryFPGA, .secondaryFPGA:
            return "v" + String(reply.major, radix: 16, uppercase: true)
        case .mainBoardHardware, .primaryBoardHardware, .secondaryBoardHardware:
            return "\(reply.major)"
        }
    }
}

/// One 0xA0 reply: three bytes, major, minor, build
/// (og_source/maestrolink/Software/SymphonyIO/SymphonyIOControl.cpp:1120-1142).
public struct SymphonyVersionReply: Sendable, Equatable {
    public static let byteCount = 3
    public let major: UInt8
    public let minor: UInt8
    public let build: UInt8

    public init(major: UInt8, minor: UInt8, build: UInt8) {
        self.major = major; self.minor = minor; self.build = build
    }

    /// Nil unless exactly three bytes came back. Zero bytes are a valid reading.
    public init?(data: Data) {
        guard data.count == Self.byteCount else { return nil }
        let bytes = Array(data)
        self.init(major: bytes[0], minor: bytes[1], build: bytes[2])
    }
}

/// The versions one Device Settings load read from a ThunderBridge unit.
/// A component that was not read, or whose read failed, is absent and shows
/// "Unknown".
public struct SymphonyVersions: Sendable, Equatable {
    public var replies: [SymphonyVersionComponent: SymphonyVersionReply] = [:]

    public init(replies: [SymphonyVersionComponent: SymphonyVersionReply] = [:]) {
        self.replies = replies
    }

    public func text(_ component: SymphonyVersionComponent) -> String? {
        replies[component].map(component.displayText)
    }

    /// What one load asks for: the firmware and main FPGA, then each slot's FPGA
    /// when that slot holds a board with one. The original read a board's FPGA
    /// only for an installed board (SymphonyIO.cpp:974-996) and never showed one
    /// for an 8MicPre (:1472-1473). Board hardware versions are not here: they are
    /// read once at connect already (AppState, `readBoardHardwareMajor`).
    public static func componentsToRead(slot1: IOCardType?, slot2: IOCardType?) -> [SymphonyVersionComponent] {
        var result: [SymphonyVersionComponent] = [.overall, .mainFPGA]
        for (slot, card) in [slot1, slot2].enumerated() {
            guard let card, card != .none, card != .micPre8 else { continue }
            result.append(.fpga(slot: slot))
        }
        return result
    }

    /// Read `components` one at a time. `allowed` is asked before every read;
    /// the first refusal or failed read ends the attempt, because each
    /// unanswered read holds the driver's command path for its timeout. A reply
    /// of the wrong size is not a reading and also ends it.
    public static func read(_ components: [SymphonyVersionComponent],
                            allowed: () -> Bool,
                            read: (SymphonyVersionComponent) throws -> Data) -> SymphonyVersions {
        var result = SymphonyVersions()
        for component in components {
            guard allowed() else { break }
            guard let data = try? read(component), let reply = SymphonyVersionReply(data: data) else { break }
            result.replies[component] = reply
        }
        return result
    }
}

/// The unit identity (0xC0) as the original displayed it: converted from big
/// endian, top byte masked off, `%qX`
/// (og_source/maestrolink/Software/SymphonyIO/SymphonyIOControl.cpp:1203-1207;
/// SymphonyIO.cpp:1434).
public enum SymphonyHardwareID {
    public static let mask: UInt64 = 0x00FF_FFFF_FFFF_FFFF

    public static func text(_ identity: UInt64) -> String {
        String(identity & mask, radix: 16, uppercase: true)
    }
}

/// The versions in Apogee's last firmware release for the Symphony I/O mk1
/// (the 5.4c installer), which the unofficial firmware updater carries
/// (its `VersionRules`, and `UpdateVersionsList.plist` in Apogee's image set).
/// Device Info marks a component that has neither the normal nor the Safe
/// image, so it never flags a unit that is current: which of the two a unit
/// takes depends on its flash, which Maestro does not read.
public enum SymphonyLatestFirmware {
    /// The updater's page, where its README offers the latest download.
    public static let updaterURL = URL(string: "https://github.com/danielraffel/unofficial-symphony-io-mk1-firmware-updater")!

    /// Firmware 1.6.48, one BCD byte per field.
    static let firmware = SymphonyVersionReply(major: 0x01, minor: 0x06, build: 0x48)

    /// The FPGA versions (normal and Safe) for the main board or a card.
    /// Nil when there is no image for it (empty slot, Mic Pre).
    static func fpgaVersions(_ component: SymphonyVersionComponent, card: IOCardType?) -> Set<UInt8>? {
        switch component {
        case .mainFPGA: return [0x73, 0x74]
        case .primaryFPGA, .secondaryFPGA:
            switch card ?? IOCardType.none {
            case .analogAES, .optical: return [0x33, 0x31]
            case .analogAD16: return [0x0F, 0x0E]
            case .analogDA16: return [0x0A, 0x09]
            case .analogADDA16: return [0x0A, 0x08]
            case .twoBySix: return [0x06, 0x05]
            case .none, .micPre8: return nil
            }
        default: return nil
        }
    }

    /// True when the unit reports a version that is not the latest for this
    /// component: firmware other than 1.6.48, or an FPGA with neither image.
    /// `card` is the slot's card, for a card's FPGA.
    public static func isNotLatest(_ component: SymphonyVersionComponent, _ reply: SymphonyVersionReply?,
                                   card: IOCardType? = nil) -> Bool {
        guard let reply else { return false }
        if component == .overall { return reply != firmware }
        guard let versions = fpgaVersions(component, card: card) else { return false }
        return !versions.contains(reply.major)
    }

    /// The latest version as Device Info shows it, for the icon's help text.
    public static func latestText(_ component: SymphonyVersionComponent, card: IOCardType? = nil) -> String? {
        if component == .overall { return component.displayText(firmware) }
        // The normal image is the higher number, except the main FPGA's (73, Safe 74).
        guard let versions = fpgaVersions(component, card: card), let highest = versions.max() else { return nil }
        let major: UInt8 = component == .mainFPGA ? 0x73 : highest
        return component.displayText(SymphonyVersionReply(major: major, minor: 0, build: 0))
    }

    /// The Firmware check line for Device Info's Copy and Diagnostics: which
    /// read versions are not the latest, or that all of them are. Nil when
    /// nothing was read.
    public static func checkLine(_ versions: SymphonyVersions?, card1: IOCardType?, card2: IOCardType?) -> String? {
        guard let versions, !versions.replies.isEmpty else { return nil }
        let parts: [(SymphonyVersionComponent, IOCardType?, String)] = [
            (.overall, nil, "Firmware"), (.mainFPGA, nil, "FPGA"),
            (.primaryFPGA, card1, "IOBoard1"), (.secondaryFPGA, card2, "IOBoard2"),
        ]
        let old = parts.compactMap { component, card, name -> String? in
            guard let reply = versions.replies[component], isNotLatest(component, reply, card: card),
                  let latest = latestText(component, card: card) else { return nil }
            return "\(name) \(component.displayText(reply)) (latest \(latest))"
        }
        return old.isEmpty ? "Firmware check: every version read is the latest"
                           : "Firmware check: not the latest: " + old.joined(separator: ", ")
    }
}
