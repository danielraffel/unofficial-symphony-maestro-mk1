/// MaestroPreset — complete snapshot of device-writeable settings.
///
/// Saved as an XML property list to `.mst2` files. The file name comes from
/// the legacy Maestro 2 document format (`.mst2` = Maestro Setup 2). Our format
/// is a flat plist rather than the legacy Core Data bundle, but uses the same
/// file extension for workflow familiarity.
///
/// Property selector mapping documented in:
///   `og_source/maestro2/App/Model/CoreAudioPropertyKeys.plist` (selector → name)
///   `og_source/maestro2/App/Model/audioObjectModelPropertyKeys.plist` (name → selector)
///
/// Evidence: `og_source/maestro2/App/APDocument.m` — storeMaestroPreferenceFile:
/// Evidence: `og_source/maestro2/App/Views/APMaestroFullViewWindow.m` lines 444-570

import Foundation

// MARK: - MaestroPreset

/// A complete snapshot of device settings that can be saved to and loaded from disk.
///
/// Fields use dB-domain values (negative = attenuation) to match AppState/view conventions.
/// Conversion to the wire format (UInt32 attenuation, 0=max volume) happens in
/// `AppState.applyPreset(_:)`.
public struct MaestroPreset: Codable, Sendable, Equatable {

    // MARK: - Metadata

    /// Format version for compatibility checking. Increment when adding required fields.
    public var version: Int = 1

    /// When the preset was captured (informational only; not applied on load).
    public var createdAt: Date = Date()

    // MARK: - Main Output / Monitor

    /// Main output level in dB (range −64..0). Maps to 'AEl3' (outputLevel).
    /// Wire format: UInt32 attenuation = UInt32(max(0, -outputLevel)).
    public var outputLevel: Double = -20

    /// Main output mute. Maps to 'AEm3' (outputMute).
    public var outputMuted: Bool = false

    /// Main output dim. Maps to 'AEm4' (outputDim).
    public var outputDimmed: Bool = false

    /// Main output sum to mono. Maps to 'AEm5' (outputSumToMono).
    public var outputSumToMono: Bool = false

    // MARK: - Headphone 1

    /// HP1 level in dB (range −64..0). Maps to 'AEl1' (headphone1Level).
    public var hp1Level: Double = -20

    /// HP1 mute. Maps to 'AEm1' (headphone1Mute).
    public var hp1Muted: Bool = false

    /// HP1 routing source ID. Maps to 'AEsB' (headphone1RoutingID).
    public var hp1RoutingID: UInt32 = 0

    // MARK: - Headphone 2

    /// HP2 level in dB (range −64..0). Maps to 'AEl2' (headphone2Level).
    public var hp2Level: Double = -20

    /// HP2 mute. Maps to 'AEm2' (headphone2Mute).
    public var hp2Muted: Bool = false

    /// HP2 routing source ID. Maps to 'AEsE' (headphone2RoutingID).
    public var hp2RoutingID: UInt32 = 0

    // MARK: - Input Channels

    /// Per-channel input settings (gain, phantom, phase, HPF, soft limit, type).
    /// Per-channel device reads are blocked on Symphony IO MKI (see P3G-31).
    /// Sourced from UserDefaults on save; written to UserDefaults on load.
    public var inputChannelStates: [InputChannelState] = []

    // MARK: - Output Channels

    /// Per-channel output settings (analog ref, digital ref, trim).
    /// Per-channel device reads are blocked on Symphony IO MKI (see P3G-31).
    /// Sourced from UserDefaults on save; written to UserDefaults on load.
    public var outputChannelStates: [OutputChannelState] = []

    // MARK: - Mixer Channel Names (P3F-39)

    /// User-assigned display names for each mixer channel strip.
    ///
    /// An empty string means "use default" (e.g., "Ch 1"). The array is indexed by
    /// zero-based channel position in the mixer view. Stored in UserDefaults on the
    /// app side; this field syncs them to/from `.mst2` preset files.
    ///
    /// Evidence: `og_source/maestro2/App/APDocument.m` — documents save all UI state.
    public var channelNames: [String] = []

    // MARK: - Device Settings (optical, S/PDIF, meters)

    /// Optical input format: 0=ADAT, 1=S/PDIF. Maps to 'AEoi' (opticalInFormat).
    public var opticalInFormat: UInt32 = 0

    /// S/PDIF replace assignment ID. Maps to 'AEs0' (spdifReplaceID).
    public var spdifReplaceID: UInt32 = 0

    /// S/PDIF mirror assignment ID. Maps to 'AEs7' (spdifMirrorID).
    public var spdifMirrorID: UInt32 = 0

    // Slot 2 (module 2). The daemon saved the optical format, Replaces and
    // Mirrors per board (`SymphonyIO_IOBoard.cpp:327-340`,
    // `OpticalIn_SymphonyIO_Stream.cpp:431-437`); the three fields above are
    // slot 1's. Optional so presets saved before these existed still load;
    // nil means "not saved", and nothing is written for it.

    /// Slot 2 optical format: 0 = ADAT/SMUX, 1 = S/PDIF.
    public var slot2OpticalFormat: UInt32?

    /// Slot 2 S/PDIF Coax Replaces wire value (0 Off, 1-8).
    public var slot2SPDIFReplaceID: UInt32?

    /// Slot 2 S/PDIF Coax Mirrors wire value (1-8).
    public var slot2SPDIFMirrorID: UInt32?

    /// Peak hold mode. Maps to 'AEs6' (peakHoldMode).
    /// Wire values are `eSymphonyIOMeteringLEDPeakHold`
    /// (`SymphonyIOVendorSpecific.h:698-703`): 0=Off, 1=2 Seconds, 2=Infinite.
    /// The previous comment here read "1=hold, 2=2s", which had 1 and 2 swapped.
    public var peakHoldMode: UInt32 = 1

    /// Over hold mode. Maps to 'AEs5' (oversHoldMode).
    /// Wire values are `eSymphonyIOMeteringLEDOverHold`
    /// (`SymphonyIOVendorSpecific.h:706-712`): 0=Off, 1=2 Seconds, 2=Infinite,
    /// 3=Auto Clear -- one more mode than the peak enum carries.
    public var overHoldMode: UInt32 = 1

    /// Front panel meter bank 1 source. Maps to 'AEmi' element=1 (metersShowInput).
    /// The default matches firmware for a card with analog inputs. It is written
    /// only after a hardware read or an explicit assignment.
    public var meterBank1Source: UInt32 = 1 {
        didSet { meterBank1SourceCaptured = true }
    }

    /// Front panel meter bank 2 source. Maps to 'AEmi' element=2 (metersShowInput).
    /// The default matches firmware for a card with analog outputs. It is written
    /// only after a hardware read or an explicit assignment.
    public var meterBank2Source: UInt32 = 0 {
        didSet { meterBank2SourceCaptured = true }
    }

    /// Whether the corresponding source came from hardware or an explicit choice.
    /// These flags are intentionally not persisted. The presence of the source key
    /// in an older file is itself the saved choice.
    public private(set) var meterBank1SourceCaptured = false
    public private(set) var meterBank2SourceCaptured = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case version, createdAt, outputLevel, outputMuted, outputDimmed, outputSumToMono
        case hp1Level, hp1Muted, hp1RoutingID, hp2Level, hp2Muted, hp2RoutingID
        case inputChannelStates, outputChannelStates, channelNames
        case opticalInFormat, spdifReplaceID, spdifMirrorID
        case slot2OpticalFormat, slot2SPDIFReplaceID, slot2SPDIFMirrorID
        case peakHoldMode, overHoldMode, meterBank1Source, meterBank2Source
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        outputLevel = try values.decode(Double.self, forKey: .outputLevel)
        outputMuted = try values.decode(Bool.self, forKey: .outputMuted)
        outputDimmed = try values.decode(Bool.self, forKey: .outputDimmed)
        outputSumToMono = try values.decode(Bool.self, forKey: .outputSumToMono)
        hp1Level = try values.decode(Double.self, forKey: .hp1Level)
        hp1Muted = try values.decode(Bool.self, forKey: .hp1Muted)
        hp1RoutingID = try values.decode(UInt32.self, forKey: .hp1RoutingID)
        hp2Level = try values.decode(Double.self, forKey: .hp2Level)
        hp2Muted = try values.decode(Bool.self, forKey: .hp2Muted)
        hp2RoutingID = try values.decode(UInt32.self, forKey: .hp2RoutingID)
        inputChannelStates = try values.decode([InputChannelState].self, forKey: .inputChannelStates)
        outputChannelStates = try values.decode([OutputChannelState].self, forKey: .outputChannelStates)
        channelNames = try values.decode([String].self, forKey: .channelNames)
        opticalInFormat = try values.decode(UInt32.self, forKey: .opticalInFormat)
        spdifReplaceID = try values.decode(UInt32.self, forKey: .spdifReplaceID)
        spdifMirrorID = try values.decode(UInt32.self, forKey: .spdifMirrorID)
        slot2OpticalFormat = try values.decodeIfPresent(UInt32.self, forKey: .slot2OpticalFormat)
        slot2SPDIFReplaceID = try values.decodeIfPresent(UInt32.self, forKey: .slot2SPDIFReplaceID)
        slot2SPDIFMirrorID = try values.decodeIfPresent(UInt32.self, forKey: .slot2SPDIFMirrorID)
        peakHoldMode = try values.decode(UInt32.self, forKey: .peakHoldMode)
        overHoldMode = try values.decode(UInt32.self, forKey: .overHoldMode)
        if values.contains(.meterBank1Source) {
            meterBank1Source = try values.decode(UInt32.self, forKey: .meterBank1Source)
            meterBank1SourceCaptured = true
        } else {
            meterBank1Source = 1
            meterBank1SourceCaptured = false
        }
        if values.contains(.meterBank2Source) {
            meterBank2Source = try values.decode(UInt32.self, forKey: .meterBank2Source)
            meterBank2SourceCaptured = true
        } else {
            meterBank2Source = 0
            meterBank2SourceCaptured = false
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(outputLevel, forKey: .outputLevel)
        try values.encode(outputMuted, forKey: .outputMuted)
        try values.encode(outputDimmed, forKey: .outputDimmed)
        try values.encode(outputSumToMono, forKey: .outputSumToMono)
        try values.encode(hp1Level, forKey: .hp1Level)
        try values.encode(hp1Muted, forKey: .hp1Muted)
        try values.encode(hp1RoutingID, forKey: .hp1RoutingID)
        try values.encode(hp2Level, forKey: .hp2Level)
        try values.encode(hp2Muted, forKey: .hp2Muted)
        try values.encode(hp2RoutingID, forKey: .hp2RoutingID)
        try values.encode(inputChannelStates, forKey: .inputChannelStates)
        try values.encode(outputChannelStates, forKey: .outputChannelStates)
        try values.encode(channelNames, forKey: .channelNames)
        try values.encode(opticalInFormat, forKey: .opticalInFormat)
        try values.encode(spdifReplaceID, forKey: .spdifReplaceID)
        try values.encode(spdifMirrorID, forKey: .spdifMirrorID)
        try values.encodeIfPresent(slot2OpticalFormat, forKey: .slot2OpticalFormat)
        try values.encodeIfPresent(slot2SPDIFReplaceID, forKey: .slot2SPDIFReplaceID)
        try values.encodeIfPresent(slot2SPDIFMirrorID, forKey: .slot2SPDIFMirrorID)
        try values.encode(peakHoldMode, forKey: .peakHoldMode)
        try values.encode(overHoldMode, forKey: .overHoldMode)
        if meterBank1SourceCaptured { try values.encode(meterBank1Source, forKey: .meterBank1Source) }
        if meterBank2SourceCaptured { try values.encode(meterBank2Source, forKey: .meterBank2Source) }
    }
}

// MARK: - File I/O

public extension MaestroPreset {

    /// Write this preset as an XML property list to a file.
    ///
    /// - Parameter url: Destination file path. Typical extension: `.mst2`.
    /// - Throws: `PropertyListEncoder` encoding errors or file I/O errors.
    func save(to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }

    /// Read a preset from an XML or binary property list file.
    ///
    /// - Parameter url: Source `.mst2` file path.
    /// - Returns: Decoded `MaestroPreset`.
    /// - Throws: `PropertyListDecoder` decoding errors or file I/O errors.
    static func load(from url: URL) throws -> MaestroPreset {
        let data = try Data(contentsOf: url)
        let decoder = PropertyListDecoder()
        return try decoder.decode(MaestroPreset.self, from: data)
    }
}
