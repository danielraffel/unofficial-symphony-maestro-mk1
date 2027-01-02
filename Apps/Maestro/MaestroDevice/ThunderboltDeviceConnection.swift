/// Thunderbolt device connection for Symphony IO via ThunderBridge.
///
/// Uses two communication paths:
/// 1. CoreAudio HAL properties (sample rate, converter trim) — direct to dext
/// 2. IOUserClient (mic gain, phantom, routing, clock, mixer, etc.) — via DextUserClient
///
/// The IOUserClient path sends vendor commands through the dext's XLink control
/// pipe, matching the same protocol the USB proxy uses for EP0 transfers.

import MaestroCore
import CoreAudio
import Foundation
import os

// MARK: - ThunderboltDeviceConnection

public final class ThunderboltDeviceConnection: DeviceConnection, @unchecked Sendable {

    /// DriverKit-local command handled by the card FPGA, not sent over XLink.
    private static let mixerSoftwareReturnSourceCommand: UInt8 = 0xB4

    public let identifier: USBDeviceIdentifier
    public private(set) var isConnected: Bool = true

    /// CoreAudio device ID for the ThunderBridge dext audio device.
    private let audioDeviceID: AudioDeviceID

    /// Whether Core Audio currently has an active I/O cycle for this device.
    /// ThunderBridge can remain enumerated over PCIe after the Symphony is
    /// powered down, so enumeration alone is not evidence that meter DMA is
    /// producing fresh audio data.
    public var isAudioRunning: Bool? {
        CoreAudioDeviceConnection.isDeviceRunning(audioDeviceID)
    }

    /// IOUserClient connection for vendor commands (mic gain, phantom, etc.)
    /// The real `DextUserClient`, or an in-memory driver in tests.
    private let dextClient: any ThunderboltDriverClient
    public var hardwareWriteGate: HardwareWriteGate? { dextClient.hardwareWriteGate }

    /// Listener storage (NSLock-protected, same pattern as XPCDeviceConnection).
    private let listenerLock = NSLock()
    private let presetLock = NSRecursiveLock()
    /// Mixer writes from page recall, edits, and lifecycle restoration share
    /// one async tail so awaited restores cannot interleave commands.
    private let mixerWriteQueue = ThunderboltMixerWriteQueue()
    private var presetOutputRoutes: [UInt8: UInt8] = [:]
    private var presetCardInputRoutes: [Int: Int] = [:]
    /// Where the clock source answer comes from; see `ThunderboltClockState`.
    let clockState = ThunderboltClockState()
    /// The unit's "external clock locked" flag from the front panel poller's
    /// last reading; nil before the first one.
    public var lastExternalClockLocked: Bool? { clockState.lastExternalClockLocked }
    /// The driver's Clock Source selector as Core Audio holds it (1-5); nil
    /// when it cannot be read. For the diagnostics report.
    public var clockSelectorValue: UInt32? { try? readClockSource() }
    private var listeners: [AudioPropertySelector: [WeakListener]] = [:]

    /// Property selectors handled via CoreAudio HAL (more efficient path).
    private static let coreAudioSelectors: Set<AudioPropertySelector> = [
        .sampleRate,        // → kAudioDevicePropertyNominalSampleRate
    ]

    /// Property selectors routed through vendor commands via dext custom property.
    /// This covers the full XMOS command surface — matches SymphonyIOPropertyMapper.buildWriteRequest.
    private static let dextSelectors: Set<AudioPropertySelector> = [
        // Mic preamp
        .micGain, .instrumentGain, .phantom, .phaseReverse, .highPassFilter, .softLimit,
        // MicPre8 group / insert (0xC7 / 0xC8 / 0xC9). Inert on a unit with no
        // MicPre module — the Input page never offers the controls, so nothing
        // is ever written for them.
        .groupID, .insertID, .insertReturnEnable,
        // Front-panel identify lights (0x33), as unit B already allows.
        .identify,
        // Analog / digital input
        .analogIOType, .digitalRefLevel,
        // Physical unit A output monitoring
        .outputLevel, .outputMute,
        .outputDim, .outputSumToMono,
        .headphone1Level, .headphone2Level,
        .headphone1Mute, .headphone2Mute,
        .headphone1Dim, .headphone2Dim,
        .headphone1SumToMono, .headphone2SumToMono,
        .headphone1RoutingID, .headphone2RoutingID,
        .activeSpeakerSet,
        // Routing
        .routing,
        // Card-mixer software-return source. ThunderBridge handles this in the
        // card FPGA, rather than through the USB-only Symphony IO crosspoint.
        .mixerSoftwareReturnID,
        // Clock
        .clockSource,
        // Mixer
        .mixerChannelLevel, .mixerChannelPan, .mixerChannelMute, .mixerChannelSolo,
        // Metering / status
        .frontPanelMeterBank, .metersShowInput,
        .peakHoldMode, .oversHoldMode, .peaksClear, .prefix,
        // Optical / SPDIF
        .opticalInFormat, .opticalOutFormat,
        .spdifReplaceID, .spdifMirrorID,
        // Speaker
        .speakerOutputMode,
    ]

    /// Settings this transport can write but has no way to read back. They are
    /// kept in `settingsStore`: recorded when a write succeeds, returned by
    /// `getProperty`, and written back to the hardware by
    /// `reapplyStoredSettings()` on connect. See ``DeviceSettingsStore`` for why
    /// the Mac, not the unit, owns them.
    ///
    /// Without this every such read threw `unsupportedProperty`, so a view that
    /// re-reads the device each time it appears (Device Settings,
    /// the Output tab's monitor section) fell back to its hard-coded defaults:
    /// the user set Peak Hold or Line output mode, switched tabs, and came back
    /// to the default on screen while the hardware kept what they had chosen.
    ///
    /// A value is only ever returned after it was written through the app, so
    /// nothing is invented: until then the read still throws and the caller
    /// keeps showing its default, exactly as before.
    ///
    /// Deliberately a short list, not all of `dextSelectors`: per-channel input,
    /// mixer and routing state has its own stores and restore paths, and
    /// answering those reads here would put a second source of truth under them.
    /// The list itself is ``DeviceSettingsStore/ownedSettings``, shared with USB.
    static let storedSelectors = Set(DeviceSettingsStore.ownedSettings)

    /// In-memory unless the app hands in a persistent one.
    public let settingsStore: DeviceSettingsStore

    private nonisolated func remember(_ value: PropertyValue, for address: PropertyAddress) {
        guard Self.storedSelectors.contains(address.selector) else { return }
        settingsStore.record(value, for: address)
    }

    private nonisolated func rememberedValue(for address: PropertyAddress) -> PropertyValue? {
        guard Self.storedSelectors.contains(address.selector) else { return nil }
        return settingsStore.value(for: address)
    }

    /// Write every stored setting to the hardware. Called once per connect, as
    /// the original daemon did, so a unit that was power-cycled or whose driver
    /// restarted is put back to what the app is showing.
    ///
    /// A setting the hardware refuses stays stored and is reported in `failed`.
    /// `excluding` leaves settings out (a saved Line mode the connect writes
    /// after the routing restore); `only` writes just those.
    public func reapplyStoredSettings(excluding: Set<AudioPropertySelector> = [],
                                      only: Set<AudioPropertySelector>? = nil) async -> DeviceSettingsReplay {
        var replay = DeviceSettingsReplay()
        for entry in settingsStore.entries() where Self.storedSelectors.contains(entry.address.selector)
            && !excluding.contains(entry.address.selector)
            && only.map({ $0.contains(entry.address.selector) }) ?? true {
            do {
                try await setProperty(entry.address, value: entry.value)
                replay.applied += 1
            } catch {
                replay.failed.append(entry.address.selector)
            }
        }
        return replay
    }

    /// The saved monitor mode is Line: the speakers at full level, the
    /// monitor level out of their path.
    public var storedSpeakerModeIsLine: Bool {
        settingsStore.value(for: PropertyAddress(selector: .speakerOutputMode))?.asUInt32
            == SpeakerOutputLogic.line
    }

    // MARK: - Levels at connect (A4)

    /// Where each output's saved level lives in `settingsStore`. These are
    /// not in ``DeviceSettingsStore/ownedSettings``: they are never replayed
    /// as they are, nor answered for reads; `applySavedMonitorLevels()` is
    /// their only reader.
    public static func savedLevelAddress(_ output: MonitorLevelsAtConnect.Output) -> PropertyAddress {
        switch output {
        case .speakers: PropertyAddress(selector: .outputLevel)
        case .headphone1: PropertyAddress(selector: .headphone1Level)
        case .headphone2: PropertyAddress(selector: .headphone2Level)
        }
    }

    /// What the connect step found and did.
    public struct MonitorLevelsResult: Sendable, Equatable {
        /// The unit's speaker mode is Line, or could not be read: the
        /// speakers were not read, written or saved.
        public var speakersInLine: Bool
        /// The unit's speaker mode as read, nil when it could not be.
        public var speakerMode: UInt32?
        /// Each output whose level is known now, as attenuation (0 loudest).
        public var settled: [MonitorLevelsAtConnect.Output: UInt32]
        /// The outputs turned down to the saved level.
        public var written: [MonitorLevelsAtConnect.Output]
        /// Mute values known after the same connect step.
        public var mutesSettled: [MonitorMutesAtConnect.Output: Bool]
        /// Mutes restored towards the saved, quieter state.
        public var mutesWritten: [MonitorMutesAtConnect.Output]
        /// A mute write or its read could not complete and must be retried.
        public var mutesOwed: Bool

        public init(speakersInLine: Bool, speakerMode: UInt32?,
                    settled: [MonitorLevelsAtConnect.Output: UInt32],
                    written: [MonitorLevelsAtConnect.Output],
                    mutesSettled: [MonitorMutesAtConnect.Output: Bool] = [:],
                    mutesWritten: [MonitorMutesAtConnect.Output] = [],
                    mutesOwed: Bool = false) {
            self.speakersInLine = speakersInLine
            self.speakerMode = speakerMode
            self.settled = settled
            self.written = written
            self.mutesSettled = mutesSettled
            self.mutesWritten = mutesWritten
            self.mutesOwed = mutesOwed
        }
    }

    /// The level this Mac last saw on an output, as attenuation.
    public func savedMonitorLevel(_ output: MonitorLevelsAtConnect.Output) -> UInt32? {
        settingsStore.value(for: Self.savedLevelAddress(output))?.asUInt32
    }

    /// Save the level an output is at now. Unchanged values are not written
    /// again (a knob drag sets the level many times a second).
    public func recordSavedMonitorLevel(_ output: MonitorLevelsAtConnect.Output, attenuation: UInt32) {
        guard attenuation <= MonitorLevelsAtConnect.maximumAttenuation,
              savedMonitorLevel(output) != attenuation else { return }
        settingsStore.record(.uint32(attenuation), for: Self.savedLevelAddress(output))
    }

    public static func savedMuteAddress(_ output: MonitorMutesAtConnect.Output) -> PropertyAddress {
        switch output {
        case .speakers: PropertyAddress(selector: .outputMute)
        case .headphone1: PropertyAddress(selector: .headphone1Mute)
        case .headphone2: PropertyAddress(selector: .headphone2Mute)
        }
    }

    public func savedMonitorMute(_ output: MonitorMutesAtConnect.Output) -> Bool? {
        settingsStore.value(for: Self.savedMuteAddress(output))?.asBool
    }

    public func recordSavedMonitorMute(_ output: MonitorMutesAtConnect.Output, muted: Bool) {
        guard savedMonitorMute(output) != muted else { return }
        settingsStore.record(.bool(muted), for: Self.savedMuteAddress(output))
    }

    /// A4: put unit A's speaker and headphone levels at the quieter of what
    /// is saved on this Mac and what the unit reports
    /// (``MonitorLevelsAtConnect`` and ``MonitorMutesAtConnect``), and save
    /// the result. Nothing is sent to converters; nil then, and when the
    /// connection is gone.
    ///
    /// The speaker mode and every level are read from the unit itself
    /// (`.speakerOutputMode` reads answer from the store on this transport).
    /// The writes go through the driver's vendor path, which keeps its
    /// per-output levels and the Mac's volume control in step with them.
    ///
    /// `adoptUnit`: the driver instance and recovery count are the ones the
    /// levels were last settled at (`DeviceSettingsStore.levelsSettledAt`):
    /// the unit has not power-cycled and its driver has not restarted since,
    /// so whatever it is at now was set by the user (the keys, Sound
    /// settings, the front-panel knob, with or without Maestro watching).
    /// Its levels and mutes are saved as they are and nothing is written.
    public func applySavedMonitorLevels(adoptUnit: Bool = false) async -> MonitorLevelsResult? {
        await Task.detached { self.applySavedMonitorLevelsNow(adoptUnit: adoptUnit) }.value
    }

    private func readUnitByte(_ address: PropertyAddress) -> UInt32? {
        guard let request = try? SymphonyIOPropertyMapper.buildReadRequest(for: address),
              let data = try? dextClient.readVendorCommand(command: request.request,
                                                           value: DextUserClient.nValue(for: request),
                                                           responseLength: 1),
              data.count == 1 else { return nil }
        return UInt32(data[0])
    }

    /// The levels-at-connect step in the unified log (window and restore
    /// agent): `log show --predicate 'subsystem == "com.danielraffel.maestro" && category == "levels"'`.
    static let levelsLog = Logger(subsystem: "com.danielraffel.maestro", category: "levels")

    private func applySavedMonitorLevelsNow(adoptUnit: Bool) -> MonitorLevelsResult? {
        presetLock.lock()
        defer { presetLock.unlock() }
        guard isConnected,
              let converters = converterState(), converters.flags & ConverterState.flagPort1Converters == 0
        else { return nil }
        let mode = readUnitByte(PropertyAddress(selector: .speakerOutputMode))
            .flatMap { raw in SymphonyIOSpeakerMode(rawValue: UInt8(truncatingIfNeeded: raw)).map { _ in raw } }
        let inLine = mode.map { $0 == SpeakerOutputLogic.line } ?? true
        var result = MonitorLevelsResult(speakersInLine: inLine, speakerMode: mode, settled: [:], written: [])
        var speakerAtMinimum = false
        for output in MonitorLevelsAtConnect.Output.allCases {
            if output == .speakers && inLine {
                Self.levelsLog.info("levels at connect: speakers left alone (Line, or the mode could not be read: \(mode.map(String.init) ?? "unread", privacy: .public))")
                continue
            }
            let address = Self.savedLevelAddress(output)
            let saved = savedMonitorLevel(output)
            let unit = readUnitByte(address)
            if output == .speakers { speakerAtMinimum = unit == UInt32(MonitorLevelsAtConnect.maximumAttenuation) }
            if adoptUnit {
                Self.levelsLog.info("levels at connect: \(String(describing: output), privacy: .public) saved=\(saved.map { "-\($0) dB" } ?? "none", privacy: .public) unit=\(unit.map { "-\($0) dB" } ?? "unread", privacy: .public) wrote=nothing (same driver, no power cycle since last settled: the unit's level is kept and saved)")
                if let unit, unit <= UInt32(MonitorLevelsAtConnect.maximumAttenuation) {
                    result.settled[output] = unit
                    recordSavedMonitorLevel(output, attenuation: unit)
                }
                continue
            }
            var written = false
            if let level = MonitorLevelsAtConnect.write(output: output, saved: saved, unit: unit,
                                                        speakersInLine: inLine) {
                do {
                    try writeProperty(address, value: .uint32(level))
                    written = true
                    result.written.append(output)
                } catch {
                    print("[Maestro] Levels at connect: \(output) could not be set to -\(level) dB: \(error)")
                }
            }
            let wroteLevel = written ? MonitorLevelsAtConnect.write(output: output, saved: saved, unit: unit,
                                                                    speakersInLine: inLine) : nil
            Self.levelsLog.info("levels at connect: \(String(describing: output), privacy: .public) saved=\(saved.map { "-\($0) dB" } ?? "none", privacy: .public) unit=\(unit.map { "-\($0) dB" } ?? "unread", privacy: .public) wrote=\(wroteLevel.map { "-\($0) dB" } ?? "nothing", privacy: .public)")
            if let settled = MonitorLevelsAtConnect.settled(output: output, saved: saved, unit: unit,
                                                            speakersInLine: inLine, written: written) {
                result.settled[output] = settled
                if output == .speakers, settled == MonitorLevelsAtConnect.maximumAttenuation { speakerAtMinimum = true }
                recordSavedMonitorLevel(output, attenuation: settled)
            }
        }
        for output in MonitorMutesAtConnect.Output.allCases {
            // 0x27 cannot distinguish the speaker's minimum-volume mute
            // from user mute. Evidence: og_source SymphonyIOCore3MainController.cpp:1725-1737.
            if output == .speakers && inLine { continue }
            let speakerMuteReadAmbiguous = output == .speakers && speakerAtMinimum
            let address = Self.savedMuteAddress(output)
            let saved = savedMonitorMute(output)
            let unit: Bool? = (speakerMuteReadAmbiguous ? nil : readUnitByte(address)).flatMap { raw in
                if output == .speakers { return raw <= 1 ? raw != 0 : nil }
                return SymphonyIOPropertyMapper.headphoneUserMute(UInt8(raw))
            }
            if adoptUnit {
                // Kept as it is, muted or not; never written.
                Self.levelsLog.info("mutes at connect: \(String(describing: output), privacy: .public) saved=\(saved.map { $0 ? "muted" : "unmuted" } ?? "none", privacy: .public) unit=\(speakerMuteReadAmbiguous ? "ambiguous (at minimum)" : (unit.map { $0 ? "muted" : "unmuted" } ?? "unread"), privacy: .public) wrote=nothing (same driver, no power cycle)")
                if speakerMuteReadAmbiguous {
                    result.mutesSettled[output] = saved ?? false
                } else if let unit {
                    result.mutesSettled[output] = unit
                    recordSavedMonitorMute(output, muted: unit)
                }
                continue
            }
            var written = false
            let wanted = speakerMuteReadAmbiguous ? saved == true
                : MonitorMutesAtConnect.write(output: output, saved: saved, unit: unit,
                                              speakersInLine: inLine) != nil
            if wanted {
                do {
                    try writeProperty(address, value: .bool(true))
                    result.mutesWritten.append(output)
                    written = true
                } catch {
                    print("[Maestro] Mutes at connect: \(output) could not be set muted: \(error)")
                    result.mutesOwed = true
                }
            }
            Self.levelsLog.info("mutes at connect: \(String(describing: output), privacy: .public) saved=\(saved.map { $0 ? "muted" : "unmuted" } ?? "none", privacy: .public) unit=\(speakerMuteReadAmbiguous ? "ambiguous (at minimum)" : (unit.map { $0 ? "muted" : "unmuted" } ?? "unread"), privacy: .public) wrote=\(written ? "muted" : (wanted ? "failed" : "nothing"), privacy: .public)")
            if wanted && !written { continue }
            if speakerMuteReadAmbiguous {
                // Open recording for later user changes without saving the
                // unit's effective mute as a user mute.
                result.mutesSettled[output] = saved ?? false
                continue
            }
            if saved == true && unit == nil { result.mutesOwed = true; continue }
            if let settled = MonitorMutesAtConnect.settled(output: output, unit: unit,
                                                            speakersInLine: inLine, written: written) {
                result.mutesSettled[output] = settled
                // A mute found on the unit is saved also when nothing was
                // saved before; an unmuted one is not, so a speaker muted
                // earlier in this session is still muted again
                // (`SpeakerMuteAdoption`).
                if saved != nil || settled { recordSavedMonitorMute(output, muted: settled) }
            }
        }
        return result
    }

    /// All supported selectors (union of CoreAudio + dext paths).
    private static let supportedSelectors: Set<AudioPropertySelector> = {
        var s = coreAudioSelectors
        s.formUnion(dextSelectors)
        s.insert(.outputLevelRange)
        s.formUnion(readOnlyDextSelectors)
        return s
    }()

    /// Read-only selectors served by an IOUserClient READ selector rather than a
    /// vendor write. Kept out of `dextSelectors` so they never join
    /// `settableSelectors` — writing a board type is meaningless.
    private static let readOnlyDextSelectors: Set<AudioPropertySelector> = [
        .primaryBoardType, .secondaryBoardType,
    ]

    /// Property selectors that are settable.
    private static let settableSelectors: Set<AudioPropertySelector> = {
        var s: Set<AudioPropertySelector> = [.outputLevel, .outputMute, .sampleRate]
        s.formUnion(dextSelectors.subtracting(SymphonyIOPropertyMapper.readOnlySelectors))
        return s
    }()

    public init(identifier: USBDeviceIdentifier, audioDeviceID: AudioDeviceID,
                settingsStore: DeviceSettingsStore = DeviceSettingsStore(),
                driver: any ThunderboltDriverClient = DextUserClient()) {
        self.identifier = identifier
        self.audioDeviceID = audioDeviceID
        self.settingsStore = settingsStore
        self.dextClient = driver

        // Connect vendor command transport to the dext's custom property
        dextClient.connect(audioDeviceID: audioDeviceID)
    }

    /// Capture the readable state under the same lock used by recall and UI
    /// writes. Write-only fields in `seed` come from the app's existing stores.
    public func capturePreset(_ seed: ThunderboltPreset, layout: CardLayout, port2Signature: String? = nil,
                              onSkipped: @Sendable @escaping (String) -> Void = { _ in }) throws -> ThunderboltPreset {
        presetLock.lock()
        defer { presetLock.unlock() }
        try checkPresetLayout(layout, port2Signature: port2Signature)
        var preset = seed
        for (channel, source) in presetOutputRoutes where Int(channel) < preset.outputRoutes.count {
            preset.outputRoutes[Int(channel)] = source
        }
        if let count = preset.cardInputRoutes?.count {
            for (host, source) in presetCardInputRoutes where host < count {
                preset.cardInputRoutes?[host] = source
            }
        }
        return try ThunderboltPreset.capture(preset, layout: layout, hostChannels: presetChannelCount(),
            readProperty: { address in
                if address.selector == .clockSource { return try self.readProperty(address) }
                return try self.readPresetProperty(address)
            }, readRaw: { try self.dextClient.readVendorCommand(command: $0, value: $1, responseLength: $2) },
            onSkipped: onSkipped)
    }

    private func readPresetUnitID() throws -> Data {
        // og_source/maestrolink/Software/SymphonyIO/SymphonyIOControl.cpp:1186-1204.
        let data = try dextClient.readVendorCommand(command: 0xC0, value: 0, responseLength: 8)
        guard data.count == 8, data.contains(where: { $0 != 0 }), data.contains(where: { $0 != 0xFF }) else {
            throw ThunderboltPreset.RecallError.unsupported("the unit identity could not be read.")
        }
        return data
    }

    /// `port2Signature`: the converters on port 2 behind this Symphony I/O,
    /// which must still be those. Without it no converter may be connected.
    private func checkPresetLayout(_ layout: CardLayout, recoveryCount: UInt32? = nil,
                                   port2Signature: String? = nil) throws {
        func sameConverters(_ state: ConverterState) -> Bool {
            guard let port2Signature else { return state.flags & 3 == 0 }
            return !state.port1Converters && ConverterSystem(state: state)?.routingSignature == port2Signature
        }
        guard isConnected, let converters = dextClient.readConverterState(), sameConverters(converters),
              [32, 64].contains(presetChannelCount()),
              layout.isKnown, layout.converter == nil, layout.converterLayout == nil,
              recoveryCount.map({ linkState()?.recoveryCount == $0 }) ?? true,
              try readProperty(PropertyAddress(selector: .primaryBoardType)).asUInt32 == UInt32(layout.slot1.rawValue),
              try readProperty(PropertyAddress(selector: .secondaryBoardType)).asUInt32 == UInt32(layout.slot2.rawValue) else {
            throw ThunderboltPreset.RecallError.unsupported("the live card layout could not be verified.")
        }
    }

    private func readPresetProperty(_ address: PropertyAddress) throws -> PropertyValue {
        let request = try SymphonyIOPropertyMapper.buildReadRequest(for: address)
        let data = try dextClient.readVendorCommand(command: request.request, value: DextUserClient.nValue(for: request),
                                                  responseLength: max(1, request.data.count))
        guard data.count == max(1, request.data.count) else {
            throw DeviceConnectionError.transportError("Short preset read for \(address.selector)")
        }
        if ThunderboltPreset.monitorOrder.contains(address.selector) {
            return .uint32(UInt32(data[0]))
        }
        return try SymphonyIOPropertyMapper.decodeResponse(USBControlResponse(data: data, bytesTransferred: data.count), for: address)
    }

    public func recallPreset(_ preset: ThunderboltPreset, layout: CardLayout, legacy: Bool = false) throws {
        presetLock.lock()
        defer { presetLock.unlock() }
        try checkPresetLayout(layout)
        let writes = try presetWrites(preset, layout: layout, legacy: legacy)
        try applyPresetWrites(writes, layout: layout)
    }

    public func routingResetWrites(layout: CardLayout, input: Bool,
                                   order: ThunderboltUnitChannelOrder? = nil) throws -> [ThunderboltPreset.Write] {
        try checkPresetLayout(layout)
        return try ThunderboltPreset.peripheralReset(layout: layout, input: input, order: order) { selector in
            try self.readPresetProperty(PropertyAddress(selector: selector)).asUInt32
        }
    }

    public func presetWrites(_ preset: ThunderboltPreset, layout: CardLayout, legacy: Bool = false,
                             channels: Int? = nil, recallsMonitorLevels: Bool = true,
                             restoresRouting: Bool = true, channelOrder: ThunderboltUnitChannelOrder? = nil,
                             port2Signature: String? = nil,
                             onSkipped: ((String) -> Void)? = nil) throws -> [ThunderboltPreset.Write] {
        try checkPresetLayout(layout, port2Signature: port2Signature)
        let servingBuild = servingDriverBuild()
        let cardInputSupported = if case .build(let build) = servingBuild { build >= 132 } else { false }
        let currentRoutes = (0..<32).compactMap { index -> ThunderboltInputMeterMap.Route? in
            let address = PropertyAddress(selector: .routing, scope: .input,
                                           element: UInt32(SymphonyIORoutingAddress.p2pBase) + UInt32(index))
            guard let source = try? readProperty(address).asUInt32 else { return nil }
            return (destination: address.element <= UInt32(UInt8.max) ? UInt8(address.element) : 0,
                    source: UInt8(clamping: source))
        }
        return try preset.writes(layout: layout, legacy: legacy, currentUnitID: layout.slot2 == .micPre8 ? try? dextClient.readVendorCommand(command: 0xC0, value: 0, responseLength: 8) : nil,
                                 hostChannels: channels ?? presetChannelCount(),
                                 oneUnitSoftwareReturnPairs: TwoUnitMixer.oneUnitPairs(card: true, build: servingBuild),
                                 currentInputRoutes: currentRoutes,
                                 cardInputSupported: cardInputSupported,
                                 recallsMonitorLevels: recallsMonitorLevels,
                                 restoresRouting: restoresRouting, channelOrder: channelOrder,
                                 onSkipped: onSkipped)
    }

    public func writePresetMixer(_ address: PropertyAddress, value: PropertyValue) throws {
        guard [.mixerChannelLevel, .mixerChannelPan, .mixerChannelMute, .mixerChannelSolo].contains(address.selector),
              (32..<64).contains(address.element & 0xFFFF), presetChannelCount() == 64 else {
            throw DeviceConnectionError.unsupportedProperty(address.selector)
        }
        // A deferred write is owed (the ledger has recorded it) and is not a
        // failure of unit B's recall.
        do { try writeProperty(address, value: value) } catch is CardMixerWriteDeferred {}
    }

    public func withPresetLock<T>(_ body: () throws -> T) rethrows -> T {
        try presetLock.withLock(body)
    }

    private func presetChannelCount() -> Int {
        portSelectionID().flatMap(PortSelection.init(rawValue:))?.channelCount ?? 0
    }

    public func applyPresetWrites(_ writes: [ThunderboltPreset.Write], layout: CardLayout) throws {
        try applyPresetWrites(writes, layout: layout, recoveryCount: nil)
    }

    /// Recall order (the same rule as the restore): every output route first,
    /// with each mixer-fed one sent disabled; then everything that is neither
    /// a route nor a mixer write; then the mixers; then the mixer-fed routes.
    /// All of it through the chokepoint, so a mixer that is not marked
    /// written is not routed here: its routes are deferred and the restore
    /// sends them from the saved state once the recall has been saved.
    ///
    /// A recall that fails partway leaves no output on a mixer it touched
    /// (`quarantineCardMixers`) and the restore owed.
    public func applyPresetWrites(_ writes: [ThunderboltPreset.Write], layout: CardLayout,
                                  recoveryCount: UInt32?, port2Signature: String? = nil) throws {
        presetLock.lock()
        defer { presetLock.unlock() }
        try checkPresetLayout(layout, recoveryCount: recoveryCount, port2Signature: port2Signature)
        var touched: Set<Int> = []
        var routed = false
        for write in writes {
            switch write {
            case .property(let address, _) where Self.mixerEditSelectors.contains(address.selector):
                if let mixer = Self.cardMixer(of: address) { touched.insert(mixer) }
            case .output: routed = true
            default: break
            }
        }
        do {
            try ThunderboltPreset.recall(CardOutputTableOrder.ordered(writes), send: { write in
                try self.checkPresetLayout(layout, recoveryCount: recoveryCount, port2Signature: port2Signature)
                switch write {
                case .property(let address, let value):
                    // In Line mode the HAL volume belongs to HP1. A preset's speaker
                    // attenuation must still address the speaker, as the original did.
                    if address.selector == .outputLevel || address.selector == .outputMute {
                        try self.sendViaDext(SymphonyIOPropertyMapper.buildWriteRequest(for: address, value: value))
                    } else {
                        // Deferred: owed, sent by the restore from the saved state.
                        do { try self.writeProperty(address, value: value) } catch is CardMixerWriteDeferred {}
                    }
                case .output(let route): _ = try self.setCardOutputRoute(route)
                case .cardInput(let command): try self.sendConverterRouting(command)
                case .frontPanel(let selection):
                    try self.dextClient.sendVendorCommand(command: 0x2A, value: 0, payload: Data([selection]))
                }
            }, unlock: {
                // Preserve the original unlock/read-back even when the recovery
                // fence changed; topology and connection are still required.
                try self.checkPresetLayout(layout, port2Signature: port2Signature)
                try self.dextClient.sendVendorCommand(command: 0xDD, value: 0, payload: Data([0]))
                let reply = try self.dextClient.readVendorCommand(command: 0xDD, value: 0, responseLength: 1)
                return reply == Data([0])
            })
        } catch {
            if !touched.isEmpty || routed { quarantineCardMixers(touched) }
            throw error
        }
        // What was recalled is saved by the caller after this returns; the
        // restore then writes both mixers in full from what was saved (a
        // recall does not carry every control) and any route deferred above.
        if !touched.isEmpty { cardMixers.noteOwed() }
    }

    /// A recall or replay failed partway: these mixers are no longer known to
    /// hold the saved state. Every output known to play one of them is
    /// disabled (best effort: the connection may be the thing that failed),
    /// their marks are dropped, and the restore is owed.
    public func quarantineCardMixers(_ mixers: Set<Int> = [0, 1]) {
        presetLock.lock()
        defer { presetLock.unlock() }
        for channel in cardMixers.channelsFed(by: mixers) {
            if channel >= 32 {
                let report = converterState()
                if report?.port2Converters == true, report?.port1Converters == false {
                    try? sendConverterRouting(ConverterRouting.outputCommand(bus: Int(channel), source: nil), port2Group: true)
                    continue
                }
                // Without a report, only a confirmed second Symphony can
                // identify this destination for an unflagged write.
                if report == nil && !cardMixers.isBypassed && !unitBStripsOnCard() { continue }
            }
            let off = ThunderboltCardRouting.Route(channel: channel,
                                                   slot: ThunderboltCardRouting.pciOutBase &+ channel, enabled: false)
            _ = try? setCardOutputRoute(off)
        }
        cardMixers.clear(mixers: mixers)
    }

    /// A card channel playing nothing (its slot left at the straight
    /// `PCI_OUT` default, as a cleared route).
    static func disabledRoute(_ channel: UInt8) -> ThunderboltCardRouting.Route {
        ThunderboltCardRouting.Route(channel: channel, slot: ThunderboltCardRouting.pciOutBase &+ channel, enabled: false)
    }

    /// Every card channel 0..<`channels` on its direct default: channel n
    /// plays software output n (`PCI_OUT n`), as the driver starts every
    /// channel but the main pair. No mixer is on an output afterwards, and
    /// the ledger knows it. Used while the saved table cannot be read
    /// (`AppState.cardRestoreStillBlocked`). Returns the channels the driver
    /// refused.
    public func writeCardDirectDefaults(channels: UInt8) -> [UInt8] {
        presetLock.lock()
        defer { presetLock.unlock() }
        var failed: [UInt8] = []
        for channel in 0..<channels {
            let route = ThunderboltCardRouting.Route(channel: channel,
                                                     slot: ThunderboltCardRouting.pciOutBase &+ channel, enabled: true)
            do { _ = try setCardOutputRoute(route) } catch { failed.append(channel) }
        }
        cardMixers.declareTable(channels: Set(0..<channels))
        return failed
    }

    /// The card mixer (0 or 1) a mixer control address belongs to.
    public static func cardMixer(of address: PropertyAddress) -> Int? {
        let id = Int(address.element >> 16)
        return (1...2).contains(id) ? id - 1 : nil
    }

    /// Let the ledger see the driver state now serving, so a recovery, a card
    /// re-init or a restarted driver drops the marks before the next write is
    /// admitted. Costs no bus traffic.
    private func observeDriverState() {
        cardMixers.observe(dextClient.readLinkState())
        cardMixers.setConvertersOnPort1(
            dextClient.readConverterState().map { $0.flags & ConverterState.flagPort1Converters != 0 } ?? false)
    }

    /// D5: restores saved card mixer state on a driver instance that reported
    /// none. Each write takes the serial owner on its own and re-checks the
    /// live fences inside it; the pacing sleep runs outside it, so UI writes,
    /// reads and recalls are never queued behind the restore. Card registers
    /// only (0xB0-0xB4); nothing is sent to the unit.
    public func replayCardMixer(_ groups: [[ThunderboltPreset.Write]], layout: CardLayout,
                                recoveryCount: UInt32,
                                nonce: UInt64? = nil,
                                shouldContinue: @escaping @Sendable () -> Bool,
                                progress: CardMixerReplay.Progress = .init(),
                                gap: Duration = CardMixerReplay.commandGap) async throws {
        func validate() throws {
            guard shouldContinue(), isConnected,
                  converterState().map({ CardMixerReplay.supportsSingleUnit(channelCount: presetChannelCount(), converterFlags: $0.flags) }) == true,
                  let boards = dextClient.readBoardTypes(),
                  boards.primary == layout.slot1.rawValue, boards.secondary == layout.slot2.rawValue,
                  let link = linkState(), CardMixerReplay.isUsable(link),
                  link.recoveryCount == recoveryCount,
                  nonce == nil || link.mixerInstance?.nonce == nonce else { throw DeviceConnectionError.notConnected }
        }
        try await CardMixerReplay.run(groups,
            validateMixer: {
                try withPresetLock {
                    try validate()
                    try checkPresetLayout(layout, recoveryCount: recoveryCount)
                }
            },
            send: { write in
                try withPresetLock {
                    try validate()
                    guard case .property(let address, let value) = write,
                          Self.mixerEditSelectors.contains(address.selector) else {
                        throw DeviceConnectionError.notConnected
                    }
                    try writeProperty(address, value: value)
                    progress.sent(address)
                }
            },
            pace: { try await Task.sleep(for: gap) })
    }

    /// Send a small card-mixer repair through the same serialized write path
    /// as a full mixer replay. Used when Input Routing removes a receive slot.
    public func writeCardMixerEdits(_ writes: [ThunderboltPreset.Write],
                                    shouldContinue: @escaping @Sendable () -> Bool,
                                    gap: Duration = CardMixerReplay.commandGap) async throws {
        guard !writes.isEmpty else { return }
        try await mixerWriteQueue.run { [self] in
            try await writeCardMixerEditsUnqueued(writes, shouldContinue: shouldContinue, gap: gap)
        }
    }

    private func writeCardMixerEditsUnqueued(_ writes: [ThunderboltPreset.Write],
                                             shouldContinue: @escaping @Sendable () -> Bool,
                                             gap: Duration) async throws {
        try await CardMixerReplay.run([writes],
            validateMixer: {
                try self.withPresetLock {
                    guard shouldContinue(), self.isConnected else { throw DeviceConnectionError.notConnected }
                }
            },
            send: { write in
                try self.withPresetLock {
                    guard shouldContinue(), self.isConnected,
                          case .property(let address, let value) = write,
                          Self.mixerEditSelectors.contains(address.selector) else {
                        throw DeviceConnectionError.notConnected
                    }
                    try self.writeProperty(address, value: value)
                }
            },
            pace: { try await Task.sleep(for: gap) })
    }

    /// One whole card mixer, paced like D5, each write under the serial owner
    /// on its own and through the chokepoint. The order (`CardMixerReplay.writes`)
    /// is Master, Software Return, then each strip's level and pan before its
    /// mute and solo.
    ///
    /// This is the only thing that marks a mixer written, and it does so from
    /// what it saw itself: every control of the live card layout (both units'
    /// strips at 64 channels), Software Return and Master landed, in the
    /// driver state the write started in, with no edit in between
    /// (`shouldContinue`). `.deferred` when the mixer may be on an output and
    /// is not marked: nothing was sent. Card registers only (0xB0-0xB4).
    public func writeCompleteCardMixer(_ mixer: Int, writes: [ThunderboltPreset.Write], layout: CardLayout,
                                       second: CardLayout? = nil,
                                       routes: [CardMixerReplay.InputRoute]? = nil,
                                       secondRoutes: [CardMixerReplay.InputRoute]? = nil,
                                       shouldContinue: @escaping @Sendable () -> Bool,
                                       gap: Duration = CardMixerReplay.commandGap) async throws -> CardWriteResult {
        var required = CardMixerReplay.requiredAddresses(mixer: mixer, layout: layout, second: second,
                                                         routes: routes, secondRoutes: secondRoutes)
        // The Software Return source is left out of a plan only when the card
        // cannot take the saved one (a 64-channel pair at 32 channels).
        let source = PropertyAddress(selector: .mixerSoftwareReturnID, element: UInt32(mixer + 1) << 16)
        if writes.contains(where: { if case .property(source, _) = $0 { true } else { false } }) {
            required.insert(source)
        }
        func validate() throws {
            guard shouldContinue(), isConnected, let boards = dextClient.readBoardTypes(),
                  boards.primary == layout.slot1.rawValue, boards.secondary == layout.slot2.rawValue,
                  (second != nil) == unitBStripsOnCard() else { throw DeviceConnectionError.notConnected }
        }
        let epoch: UInt64 = try withPresetLock {
            try validate()
            observeDriverState()
            return cardMixers.epoch
        }
        guard cardMixers.admitMixerWrite(mixer) else { return .deferred }
        let sent = CardMixerReplay.Progress()
        try await CardMixerReplay.run([writes],
            validateMixer: { try withPresetLock { try validate() } },
            send: { write in
                try withPresetLock {
                    try validate()
                    guard case .property(let address, let value) = write,
                          Self.mixerEditSelectors.contains(address.selector),
                          Self.cardMixer(of: address) == mixer else {
                        throw DeviceConnectionError.notConnected
                    }
                    try writeProperty(address, value: value)
                    sent.sent(address)
                }
            },
            pace: { try await Task.sleep(for: gap) })
        return try withPresetLock {
            try validate()
            guard cardMixers.markWritten(mixer, sent: sent.addresses, required: required, epoch: epoch) else {
                guard cardMixers.epoch == epoch, required.isSubset(of: sent.addresses) else {
                    throw DeviceConnectionError.transportError("card mixer \(mixer + 1) was not written in full")
                }
                cardMixers.noteOwed()
                return .deferred
            }
            return .written
        }
    }

    /// Whether unit B's input strips (32-63) are part of the card mixers:
    /// 64 channels with a configured unit B.
    private func unitBStripsOnCard() -> Bool {
        presetChannelCount() == 64 && dextClient.readUnitBState()?.info?.setupComplete == true
    }

    /// Both connections share this recursive serial owner, also used by UI
    /// writes and preset recall. Never hold it across an async suspension.
    public func replayTwoUnits(_ plan: TwoUnitReplay, unitB: ThunderboltUnitBConnection,
                               recoveryCount: UInt32,
                               unitBGeneration: UInt32,
                               shouldContinue: @Sendable @escaping () -> Bool = { true },
                               progress: TwoUnitReplay.Progress? = nil) throws {
        presetLock.lock()
        defer { presetLock.unlock() }
        progress?.begin(plan)
        // The card's part in the restore order, for the mixers this driver
        // state has not seen written; a written mixer keeps its routes.
        observeDriverState()
        let epoch = cardMixers.epoch
        var plan = plan
        var cardWrites: [ThunderboltPreset.Write] = plan.card.compactMap {
            if case .card(let write) = $0 { write } else { nil }
        }
        // The table is every card channel of both units (0-63), not only the
        // ones the plan routes: a channel past a card's outputs or in an
        // empty slot is written disabled, so "this mixer feeds nothing" is
        // true of the card and not only of the plan.
        // A plan for the units alone (the agent's recovery of unit B) leaves
        // the card's table and mixers as they are.
        if plan.units == nil {
            let planned = Set(cardWrites.compactMap {
                if case .output(let route) = $0 { route.channel } else { nil }
            })
            let all = Set(UInt8(0)..<(2 * ThunderboltCardRouting.channelCount))
            cardWrites += all.subtracting(planned).sorted().map { .output(Self.disabledRoute($0)) }
            cardMixers.declareTable(channels: all)
            plan.card = CardOutputTableOrder.ordered(cardWrites, written: cardMixers.writtenMixers).map { .card($0) }
        } else {
            plan.card = []
        }
        var required: [Int: Set<PropertyAddress>] = [:]
        if let layouts = plan.mixerLayouts {
            for mixer in 0..<2 {
                let routes = plan.mixerRoutes
                var needed = CardMixerReplay.requiredAddresses(mixer: mixer, layout: layouts.a, second: layouts.b,
                                                               routes: routes?.a, secondRoutes: routes?.b)
                let source = PropertyAddress(selector: .mixerSoftwareReturnID, element: UInt32(mixer + 1) << 16)
                if cardWrites.contains(where: { if case .property(source, _) = $0 { true } else { false } }) {
                    needed.insert(source)
                }
                required[mixer] = needed
            }
        }
        var sent: [Int: Set<PropertyAddress>] = [:]
        func validate() throws {
            guard shouldContinue() else { throw DeviceConnectionError.notConnected }
            try validateTarget()
        }
        // The same units on the same driver state: also checked before the
        // clean-up and the unlock, which run after the writes were stopped.
        func validateTarget() throws {
            let link = linkState()
            let stateB = readUnitBState()
            let channels = portSelectionID().flatMap(PortSelection.init(rawValue:))?.channelCount ?? 0
            let converters = converterState()
            let model = SymphonyRoutingModel(
                topology: converters.map { $0.flags & 3 == 0 } == true ? .symphonyOnly : .unknown,
                hostChannels: channels, unitBConfigured: stateB?.info?.setupComplete == true)
            guard DeviceUnit.allCases.allSatisfy({ unit in
                let port: SymphonyRoutingModel.Port = unit == .a ? .one : .two
                return model.allows(.unitRouting, at: .peripheral(.init(port: port)!))
                    && model.allows(.monitor, at: .peripheral(.init(port: port)!))
            }), isConnected, unitB.isConnected, link?.recoveryCount == recoveryCount,
                  stateB?.boardType == plan.unitBBoards, stateB?.boardValid == [1, 1],
                  stateB?.generation == unitBGeneration,
                  TwoUnitReplay.ready(channels: channels, link: link, unitB: stateB,
                                      port2Locked: (secondPortState()?.flags ?? 0) & SecondPortState.flagLocked != 0) else {
                throw DeviceConnectionError.notConnected
            }
        }
        func sendOne(_ write: TwoUnitReplay.Write) throws {
            switch write {
            case .unit(let unit, let address, let value):
                if address.selector == .prefix {
                    guard let byte = CardLayout.peripheralPrefixByte(value.asString) else {
                        throw DeviceConnectionError.typeMismatch(expected: "letter A-Z", got: "\(value)")
                    }
                    try self.dextClient.sendVendorCommand(command: Self.prefixCommand, value: 0,
                                                           payload: Data([byte]), port: unit.portByte)
                } else if unit == .a { try self.writeProperty(address, value: value) }
                else { try unitB.writeProperty(address, value: value) }
            case .card(let write):
                switch write {
                case .property(let address, let value):
                    try self.writeProperty(address, value: value)
                    // A mixer is marked once every control of it has landed
                    // in this run; its routes follow in the plan.
                    if Self.mixerEditSelectors.contains(address.selector),
                       let mixer = Self.cardMixer(of: address), let needed = required[mixer] {
                        sent[mixer, default: []].insert(address)
                        if needed.isSubset(of: sent[mixer] ?? []) {
                            self.cardMixers.markWritten(mixer, sent: sent[mixer] ?? [], required: needed, epoch: epoch)
                        }
                    }
                case .output(let route):
                    guard try self.setCardOutputRoute(route) == .written else {
                        throw CardMixerWriteDeferred(mixer: CardOutputTableOrder.mixer(of: route) ?? 0)
                    }
                case .cardInput(let command): try self.sendConverterRouting(command)
                case .frontPanel: throw DeviceConnectionError.notConnected
                }
            case .headphones(.b): try unitB.replayRecoveryHeadphones()
            case .headphones(.a):
                for (hp, selector) in [AudioPropertySelector.headphone1RoutingID, .headphone2RoutingID].enumerated() {
                    guard let id = self.settingsStore.value(for: PropertyAddress(selector: selector))?.asUInt32,
                          let pair = SymphonyIOHeadphoneRouting.outputPairDestinations(sourceID: id),
                          let headphone = SymphonyIOHeadphoneRouting.Headphone(rawValue: hp) else { continue }
                    try self.sendViaDext(SymphonyIORequestBuilder.setHeadphoneCrosspoint(
                        headphone: headphone, leftSource: pair.left - 32, rightSource: pair.right - 32))
                }
            }
        }
        try plan.run(validate: validate, send: { write in
            guard shouldContinue() else { progress?.failed(); throw DeviceConnectionError.notConnected }
            do { try sendOne(write) } catch { progress?.failed(); throw error }
            progress?.landed(write)
        }, unlock: { unit in
            // The original unlock/read-back always runs, even after a recall
            // epoch change stopped the remaining writes.
            if unit == .b { return try unitB.finishRecovery() }
            try self.dextClient.sendVendorCommand(command: 0xDD, value: 0, payload: Data([0]))
            return try self.dextClient.readVendorCommand(command: 0xDD, value: 0, responseLength: 1) == Data([0])
        }, validateCleanup: validateTarget)
    }

    // MARK: - DeviceConnection Protocol

    public func getProperty(_ address: PropertyAddress) async throws -> PropertyValue {
        try await Task.detached { try self.readProperty(address) }.value
    }

    public let mixerEdits = MixerEditGeneration()

    private func readProperty(_ address: PropertyAddress) throws -> PropertyValue {
        presetLock.lock()
        defer { presetLock.unlock() }
        guard isConnected else { throw DeviceConnectionError.notConnected }

        // CoreAudio HAL path (volume, mute, sample rate)
        switch address.selector {
        case .outputLevel, .outputMute:
            // This connection owns physical A. The card HAL control may own B
            // or HP1. Converter-only volume remains the card's mixer trim.
            if converterState().map({ $0.flags & ConverterState.flagPort1Converters != 0 }) == true {
                return address.selector == .outputLevel
                    ? try .float64(Float64(readVolumeDecibels()))
                    : try .uint32(readMute() ? 1 : 0)
            }
            let request = try SymphonyIOPropertyMapper.buildReadRequest(for: address)
            let data = try dextClient.readVendorCommand(command: request.request,
                value: DextUserClient.nValue(for: request), responseLength: 1)
            guard let byte = data.first else { throw DeviceConnectionError.notConnected }
            return .uint32(UInt32(byte))
        case .sampleRate:
            return try .float64(readNominalSampleRate())
        case .outputLevelRange:
            return .range(min: -64.0, max: 0.0)
        case .primaryBoardType, .secondaryBoardType:
            // The dext read OptionBoardType (0xA1) for both slots at Start and kept
            // the bytes; there is no EP0 on this transport for us to read ourselves.
            // A slot whose read failed comes back nil and MUST throw rather than
            // report 0: AppState treats a live 0 as "nothing reported" only because
            // it can tell the two apart, and a fabricated "empty" unlocks writes
            // that silence real outputs.
            guard let types = dextClient.readBoardTypes() else {
                throw DeviceConnectionError.unsupportedProperty(address.selector)
            }
            let raw = (address.selector == .primaryBoardType) ? types.primary : types.secondary
            guard let raw else {
                throw DeviceConnectionError.unsupportedProperty(address.selector)
            }
            return .uint32(UInt32(raw))
        case .clockSource:
            // No vendor read of its own: 0x28 clears the unit's front panel
            // flags on every read, and the front panel poller depends on them.
            // `clockState` holds what the poller last saw and what this
            // connection last wrote; the driver's 'clck' control cannot hold a
            // board input and is the fallback.
            let control = try? readClockSource()
            if let key = clockState.current(control: control, now: Date()) {
                return .uint32(key)
            }
            guard let control else { return try .uint32(readClockSource()) }
            return .uint32(control)
        case .opticalInFormat:
            // Read the current selected value of the dext's DataSource control for this board
            // (element = board+1). Entitlement-free; mirrors the write path. Returns 0=ADAT/SMUX,
            // 1=S/PDIF. Throws if the board has no optical control published (non-optical board).
            return try .uint32(readOpticalFormat(board: address.element))
        case .opticalOutFormat:
            return try .uint32(readOpticalFormat(board: address.element))
        case .spdifReplaceID, .spdifMirrorID:
            // S/PDIF Coax Replaces (0x35) and Mirrors (0x36) are read back from
            // the unit, as the daemon did (`SymphonyIO_IOBoard.cpp:440-484`).
            // Without this the Input and Output tabs fell back to Off / the
            // first pair every time they appeared.
            let read = try Self.vendorRead(for: address)
            let data = try dextClient.readVendorCommand(
                command: read.command, value: read.value, responseLength: 1)
            guard let byte = data.first else {
                throw DeviceConnectionError.transportError("ThunderBridge S/PDIF coax read returned no data")
            }
            return .uint32(UInt32(byte))
        case .prefix:
            // The Mac's own choice first (it is written to the unit at
            // connect); otherwise the letter the unit keeps (0x37), which is
            // what the driver names channels with. A unit with no letter yet
            // answers 0xFF, and the read keeps throwing as before.
            if let value = rememberedValue(for: address) { return value }
            let data = try? dextClient.readVendorCommand(
                command: Self.prefixCommand, value: 0, responseLength: 1)
            guard let byte = data?.first, (0x41...0x5A).contains(byte) else {
                throw DeviceConnectionError.unsupportedProperty(address.selector)
            }
            return .string(String(UnicodeScalar(byte)))
        case .routing:
            let data = try dextClient.readVendorCommand(
                command: SymphonyIOCommand.audioRouting.rawValue,
                value: address.element,
                responseLength: 1)
            guard let byte = data.first else {
                throw DeviceConnectionError.transportError("ThunderBridge routing read returned no data")
            }
            return .uint32(UInt32(byte))
        default:
            break
        }

        // No hardware read for the remaining vendor commands on this transport.
        // Settings the Mac owns are answered from the settings store (see
        // `storedSelectors`); everything else still throws.
        if let value = rememberedValue(for: address) { return value }
        throw DeviceConnectionError.unsupportedProperty(address.selector)
    }

    /// Card mixer controls. A write of one of these from anywhere but D5 is a
    /// mixer edit and makes D5 rebuild its plan from the store. Routing is not
    /// mixer state and leaves a restore alone.
    public static let mixerEditSelectors: Set<AudioPropertySelector> = [
        .mixerChannelLevel, .mixerChannelPan, .mixerChannelMute, .mixerChannelSolo, .mixerSoftwareReturnID,
    ]

    /// Which card mixers are written for the serving driver state, and the
    /// one rule every card route and card mixer write of this connection
    /// passes (`CardMixerLedger`).
    public let cardMixers = CardMixerLedger()

    public func setProperty(_ address: PropertyAddress, value: PropertyValue) async throws {
        if Self.mixerEditSelectors.contains(address.selector) {
            // Fence a whole-mixer write that is already running: it stops at
            // its next command instead of making this edit wait behind it.
            mixerEdits.invalidate()
            try await mixerWriteQueue.run { [self] in
                try await setPropertyUnqueued(address, value: value)
            }
            return
        }
        if address.selector == .routing, address.scope == .input {
            // An input route moves inputs between strips: a whole-mixer write
            // still running was planned for the old ones, and its next unmute
            // would open a strip the driver has just silenced. Stopped before
            // the route goes out; it starts again from the saved state.
            mixerEdits.invalidate()
        }
        try await setPropertyUnqueued(address, value: value)
    }

    private func setPropertyUnqueued(_ address: PropertyAddress, value: PropertyValue) async throws {
        if Self.mixerEditSelectors.contains(address.selector) {
            // An edit: a whole-mixer write in progress starts again from the
            // saved state.
            mixerEdits.invalidate()
        }
        try await Task.detached { try self.writeProperty(address, value: value) }.value
    }

    /// Every property write of this connection. A card mixer control (0xB0-
    /// 0xB4) is admitted by the ledger first: sent when its mixer cannot be
    /// heard or is marked written, otherwise deferred (`CardMixerWriteDeferred`,
    /// recorded as owed). A write that fails on a marked mixer is owed too.
    private func writeProperty(_ address: PropertyAddress, value: PropertyValue) throws {
        guard Self.mixerEditSelectors.contains(address.selector) else {
            return try writeAdmittedProperty(address, value: value)
        }
        guard let mixer = Self.cardMixer(of: address) else {
            throw DeviceConnectionError.transportError("Invalid ThunderBridge mixer element \(address.element)")
        }
        try dextClient.hardwareWriteGate.check()
        presetLock.lock()
        defer { presetLock.unlock() }
        guard isConnected else { throw DeviceConnectionError.notConnected }
        observeDriverState()
        guard cardMixers.admitMixerWrite(mixer) else { throw CardMixerWriteDeferred(mixer: mixer) }
        do {
            try writeAdmittedProperty(address, value: value)
        } catch {
            cardMixers.noteOwed()
            throw error
        }
    }

    private func writeAdmittedProperty(_ address: PropertyAddress, value: PropertyValue) throws {
        try dextClient.hardwareWriteGate.check()
        presetLock.lock()
        defer { presetLock.unlock() }
        try dextClient.hardwareWriteGate.check()
        guard isConnected else { throw DeviceConnectionError.notConnected }

        // Physical monitor writes use A's port; HAL is only the converter trim.
        switch address.selector {
        case .outputLevel:
            // The UI sends .outputLevel as a UInt32 ATTENUATION (0..64, where 0 = loudest),
            // matching the USB path (SymphonyIOPropertyMapper). The dext's VolumeControl is in
            // decibels (-64..0), so attenuation N maps to -N dB. Accept both forms (a Float64 dB
            // value from any other caller too) — previously this only accepted Float64, so the
            // app's UInt32 knob writes threw typeMismatch and were silently swallowed (mute worked
            // because it accepts UInt32/Bool; the volume knob did nothing).
            let db: Float32
            if let d = value.asFloat64 {
                db = Float32(d)                     // already dB (negative)
            } else if let atten = value.asUInt32 {
                db = -Float32(atten)                // attenuation 0..64 → -atten dB
            } else {
                throw DeviceConnectionError.typeMismatch(expected: "Float64 or UInt32", got: "\(value)")
            }
            if converterState().map({ $0.flags & ConverterState.flagPort1Converters != 0 }) == true {
                try writeVolumeDecibels(db)
            } else {
                let attenuation = UInt32(max(0, min(64, -db)))
                try sendViaDext(SymphonyIOPropertyMapper.buildWriteRequest(
                    for: address, value: .uint32(attenuation)))
            }
            notifyListeners(for: address.selector, value: value)
            return

        case .outputMute:
            let muted: Bool
            if let u = value.asUInt32 { muted = u != 0 }
            else if let b = value.asBool { muted = b }
            else { throw DeviceConnectionError.typeMismatch(expected: "UInt32/Bool", got: "\(value)") }
            if converterState().map({ $0.flags & ConverterState.flagPort1Converters != 0 }) == true {
                try writeMute(muted)
            } else {
                try sendViaDext(SymphonyIOPropertyMapper.buildWriteRequest(for: address, value: .bool(muted)))
            }
            notifyListeners(for: address.selector, value: value)
            return

        case .sampleRate:
            guard let rate = value.asFloat64 else {
                throw DeviceConnectionError.typeMismatch(expected: "Float64", got: "\(value)")
            }
            try writeNominalSampleRate(rate)
            notifyListeners(for: address.selector, value: value)
            return

        case .clockSource:
            // Entitlement-free path: the dext publishes a Clock Source AudioDriverKit control
            // object ('clck', Global scope), so we drive it via the standard CoreAudio clock-source
            // property rather than the (Apple-blocked) IOUserClient. The control's selector IDs are
            // the legacy eSymphonyIOClockSource enum values (1..5), so the value maps 1:1.
            guard let key = value.asUInt32, let decoded = ClockSourceMenu.decode(key) else {
                throw DeviceConnectionError.typeMismatch(expected: "clock source key", got: "\(value)")
            }
            if let input = decoded.boardInput {
                let control = try? readClockSource()
                try writeBoardInputClockSource(source: decoded.source, boardInput: input)
                clockState.wroteBoardInput(key, control: control, now: Date())
            } else {
                // The control may still hold this value from before a board
                // input was chosen through the vendor path, and a write that
                // does not change it may never reach the driver. Send the same
                // ClockMode the driver would, directly, in that case only.
                let current = try? readClockSource()
                try writeClockSource(key)
                if current == key {
                    try sendViaDext(Self.clockModeRequest(source: decoded.source, boardInput: 0))
                }
                clockState.wrotePlain()
            }
            notifyListeners(for: address.selector, value: value)
            return

        case .opticalInFormat:
            // Entitlement-free path: the dext publishes a per-optical-board DataSource control
            // object ('dest', Output scope, element = board+1) that drives vendor cmd 0x34. We route
            // the legacy 'AEoi' write through the standard CoreAudio DataSource property rather
            // than the (Apple-blocked) IOUserClient. `address.element` is the 0-based board index;
            // the control lives on element board+1 (element 0/Main holds output volume+mute).
            // Value: 0=ADAT/SMUX, 1=S/PDIF. Only published for boards the dext detected as Optical,
            // so a write to a non-optical board is a no-op OSStatus (safe).
            guard let fmt = value.asUInt32 else {
                throw DeviceConnectionError.typeMismatch(expected: "UInt32", got: "\(value)")
            }
            try writeOpticalFormat(board: address.element, format: fmt)
            notifyListeners(for: address.selector, value: value)
            return

        case .opticalOutFormat:
            guard let fmt = value.asUInt32 else {
                throw DeviceConnectionError.typeMismatch(expected: "UInt32", got: "\(value)")
            }
            try writeOpticalFormat(board: address.element, format: fmt)
            notifyListeners(for: address.selector, value: value)
            return

        default:
            break
        }

        // IOUserClient path — route through DextUserClient
        guard Self.dextSelectors.contains(address.selector) else {
            throw DeviceConnectionError.unsupportedProperty(address.selector)
        }

        // The USB mapper's AEsR implementation writes Symphony IO destinations
        // (0xE4/0xE5). ThunderBridge's original PCIe mixer instead selects a
        // host-playback pair by changing the card FPGA mixer return route.
        if address.selector == .mixerSoftwareReturnID {
            // 0-7 with one unit; 0-31 (the 64 playback channels) while 64
            // channels run with a Symphony I/O on port 2. The driver refuses
            // 8-31 otherwise, and the Mixer offers them only then.
            guard let source = value.asUInt32, source <= 31 else {
                throw DeviceConnectionError.typeMismatch(
                    expected: "UInt32 software return source 0...31", got: "\(value)")
            }
            guard address.element & 0xFFFF == 0,
                  (1...2).contains(address.element >> 16) else {
                throw DeviceConnectionError.transportError(
                    "Invalid ThunderBridge mixer element \(address.element)")
            }
            try dextClient.sendVendorCommand(
                command: Self.mixerSoftwareReturnSourceCommand,
                value: address.element,
                payload: Data([UInt8(source)]))
            notifyListeners(for: address.selector, value: value)
            return
        }

        // Peripheral Prefix: the daemon kept the letter in the unit (0x37,
        // `SymphonyIOControl.cpp:1568-1600`, firmware
        // `SymphonyIOCore3MainController.cpp:1005-1025`) and named every
        // channel with it; the ThunderBridge driver reads it there and follows
        // this write. The Mac's copy is what the app shows, so it is kept even
        // when the send fails (no driver, an older one): the next connect
        // sends it again from the store.
        if address.selector == .prefix {
            guard let byte = CardLayout.peripheralPrefixByte(value.asString) else {
                throw DeviceConnectionError.typeMismatch(expected: "a letter A-Z", got: "\(value)")
            }
            remember(value, for: address)
            do {
                try dextClient.sendVendorCommand(command: Self.prefixCommand, value: 0, payload: Data([byte]))
            } catch {
                print("[Maestro] ThunderBridge prefix 0x37 write not sent: \(error)")
            }
            notifyListeners(for: address.selector, value: value)
            return
        }

        do {
            let request = try SymphonyIOPropertyMapper.buildWriteRequest(for: address, value: value)
            try sendViaDext(request)
        } catch DeviceConnectionError.cacheOnly {
            // No XMOS opcode (or an unsafe one, e.g. front-panel meter config) —
            // skip the send. Never emit the 0xFF sentinel to the dext (S3).
        }
        // Reached only when the send did not throw, so a failed write is never
        // stored as though it had landed.
        remember(value, for: address)
        notifyListeners(for: address.selector, value: value)
    }

    public func hasProperty(_ address: PropertyAddress) async -> Bool {
        Self.supportedSelectors.contains(address.selector)
    }

    public func isPropertySettable(_ address: PropertyAddress) async -> Bool {
        Self.settableSelectors.contains(address.selector)
    }

    public func addListener(_ listener: PropertyListener, for address: PropertyAddress) async {
        addListenerSync(listener, for: address.selector)
    }

    public func removeListener(_ listener: PropertyListener, for address: PropertyAddress) async {
        removeListenerSync(listener, for: address.selector)
    }

    // NSLock wrappers — called synchronously to avoid Swift 6 async restriction
    private nonisolated func addListenerSync(_ listener: PropertyListener, for selector: AudioPropertySelector) {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        listeners[selector, default: []].append(WeakListener(listener))
    }

    private nonisolated func removeListenerSync(_ listener: PropertyListener, for selector: AudioPropertySelector) {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        listeners[selector]?.removeAll { $0.ref === listener }
    }

    public func disconnect() async {
        closeDextClient()
    }

    // MARK: - Dext Vendor Command

    /// Send a vendor command to the Symphony IO via the dext's custom property.
    /// Program one XLink TX channel of the card's output routing stage. This is
    /// where host playback routing lives on ThunderBridge — see
    /// ``ThunderboltCardRouting``. Handled by the dext (build 111+), never sent
    /// to the Symphony.
    ///
    /// The one place a card output route is sent. A route that plays a card
    /// mixer is sent only when that mixer is marked written for the serving
    /// driver state; otherwise nothing is sent, the route is recorded as
    /// owed and `.deferred` is returned (the destination keeps what it had,
    /// which is never an unwritten mixer). The restore sends it from the
    /// saved table once the mixer is written.
    public func setCardOutputRoute(_ route: ThunderboltCardRouting.Route) throws -> CardWriteResult {
        presetLock.lock()
        defer { presetLock.unlock() }
        guard isConnected, dextClient.isConnected else { throw DeviceConnectionError.notConnected }
        observeDriverState()
        let mixer = CardOutputTableOrder.mixer(of: route)
        guard cardMixers.admitRoute(mixer: mixer) else { return .deferred }
        try dextClient.sendVendorCommand(
            command: ThunderboltCardRouting.outputRouteCommand,
            value: 0,
            payload: route.payload)
        cardMixers.recordRoute(channel: route.channel, mixer: mixer)
        if route.channel < 64,
           !route.enabled || (64..<128).contains(route.slot) || (128..<132).contains(route.slot) {
            let source: UInt8
            if !route.enabled { source = SymphonyIORoutingAddress.none }
            else if route.slot >= ThunderboltCardRouting.mixerOutBase {
                let offset = route.slot - ThunderboltCardRouting.mixerOutBase
                source = (offset < 2 ? SymphonyIORoutingAddress.mixer0Base : SymphonyIORoutingAddress.mixer1Base) + offset % 2
            } else { source = route.slot - ThunderboltCardRouting.pciOutBase }
            presetOutputRoutes[route.channel] = source
        }
        return .written
    }

    /// Send one converter routing command (0xB5 / 0xB6 / 0xB7, see
    /// ``ConverterRouting``). Handled by the dext (build 131+) when converters
    /// are on the cable. B1b also accepts 0xB6/0xB7 for Symphony inputs.
    public func sendConverterRouting(_ command: ConverterRouting.Command, port2Group: Bool = false, stripsReady: Bool = false) throws {
        presetLock.lock()
        defer { presetLock.unlock() }
        guard isConnected, dextClient.isConnected else { throw DeviceConnectionError.notConnected }
        let target: UInt32 = port2Group ? ConverterRouting.port2GroupValue : 0
        // A card output route (0xB5) in a converter command is the same
        // register as `setCardOutputRoute` and takes the same rule.
        if command.command == ThunderboltCardRouting.outputRouteCommand, command.payload.count == 3 {
            let route = ThunderboltCardRouting.Route(channel: command.payload[0], slot: command.payload[1],
                                                     enabled: command.payload[2] != 0)
            let mixer = CardOutputTableOrder.mixer(of: route)
            observeDriverState()
            guard cardMixers.admitRoute(mixer: mixer), !port2Group || mixer == nil || stripsReady else {
                if port2Group {
                    try dextClient.sendVendorCommand(command: command.command, value: target,
                        payload: Data([route.channel, 0, 0]))
                    cardMixers.recordRoute(channel: route.channel, mixer: nil)
                }
                throw CardMixerWriteDeferred(mixer: mixer ?? 0)
            }
            try dextClient.sendVendorCommand(command: command.command, value: target, payload: Data(command.payload))
            cardMixers.recordRoute(channel: route.channel, mixer: mixer)
            return
        }
        try dextClient.sendVendorCommand(command: command.command, value: target, payload: Data(command.payload))
        if port2Group {
            if command == ConverterRouting.resetRoutingCommand {
                for channel in cardMixers.channelsFed(by: [0, 1]) where channel >= 32 {
                    cardMixers.recordRoute(channel: channel, mixer: nil)
                }
            }
            return
        }
        if command == ConverterRouting.resetRoutingCommand {
            presetCardInputRoutes = Dictionary(uniqueKeysWithValues: (0..<32).map { ($0, $0) })
        } else {
            presetCardInputRoutes = SymphonyCardInputRouting.applying([command], to: presetCardInputRoutes)
        }
    }

    /// Write a converter preset under the lock every other write takes. The
    /// chain and the driver state are checked before each write, so nothing
    /// lands on other units. Converters only: the rule that waits for a card
    /// mixer to be written is off for them, and the order of `writes` keeps
    /// the mixers off the outputs instead.
    public func applyConverterPreset(_ writes: [ConverterPreset.Write], signature: String,
                                     recoveryCount: UInt32?) throws {
        try withPresetLock {
            for (index, write) in writes.enumerated() {
                guard isConnected, let state = converterState(), state.port1Converters,
                      ConverterSystem(state: state)?.routingSignature == signature,
                      linkState()?.recoveryCount == recoveryCount else {
                    throw ThunderboltPreset.RecallError.failed("the converters changed while the preset was loading")
                }
                cardMixers.isBypassed = true
                do {
                    switch write {
                    case .route(let command): try sendConverterRouting(command)
                    case .mixer(let address, let value): try writeProperty(address, value: value)
                    }
                } catch {
                    throw ThunderboltPreset.RecallError.failed("write \(index + 1) of \(writes.count): \(error)")
                }
            }
        }
    }

    private func sendViaDext(_ request: USBControlRequest) throws {
        guard dextClient.isConnected else {
            throw DeviceConnectionError.notConnected
        }
        try dextClient.sendUSBRequest(request)
    }

    /// Read the card FPGA hardware meter buffer (256 raw words), or nil if unavailable.
    /// Word layout: 0-31 = hardware inputs, 64-95 = host playback, 128-131 = mixer0/1 out.
    public func readMeters() -> [UInt32]? {
        dextClient.readMeters()
    }

    /// The unit's own output meters (`UnitOutputMeters`): one vendor read of
    /// `0x30`, group Output, as Apogee's software polled it on the card
    /// (`SymphonyIO.cpp:6921-6946`). Blocks for the transaction (a few ms; up
    /// to 200 ms if the unit does not answer), so call it off the main thread.
    public func readUnitOutputMeters() throws -> Data {
        try readUnitMeters(group: .output)
    }

    /// Read one 64-byte TDM bank from the Symphony I/O over XLink.
    public func readUnitMeters(group: SymphonyIOMeterGroup) throws -> Data {
        try dextClient.readVendorCommand(
            command: SymphonyIOCommand.tdmMeterData.rawValue,
            value: UInt32(group.rawValue),
            responseLength: UnitOutputMeters.payloadLength)
    }

    /// Read the dext's timing/register snapshot through the same signed
    /// user-client connection Maestro uses for vendor controls. This keeps
    /// latency validation inside the production entitlement boundary; a
    /// standalone unsigned probe cannot open this production user client.
    public func readTimingHealth() -> TimingHealth? {
        dextClient.readTimingHealth()
    }

    /// One serialized liveness probe: the dext's live XLink read plus the
    /// app-side current-link-fault check (see `ThunderboltEndpointHealth`).
    /// This is the only question lifecycle code should ask about the Symphony.
    public func probeEndpoint() -> ThunderboltEndpointVerdict {
        // dext 113: the driver owns the link watch; this read costs no bus traffic.
        // A dext older than 113 rejects selector 5, which reads as `.unavailable`,
        // so fall back to the 0x51 message probe in that one case.
        if let ls = dextClient.readLinkState() {
            cardMixers.observe(ls)
            lastLinkState = ls
            return ThunderboltEndpointHealth.evaluate(linkState: ls)
        }
        lastLinkState = nil
        return ThunderboltEndpointHealth.evaluate(dextClient.readTimingHealth())
    }

    /// The original round-trip probe (0x51 ClockRateAndLock over XLink). On demand
    /// only — diagnostics and one-off confirmations — never on a timer.
    public func probeEndpointDeep() -> ThunderboltEndpointVerdict {
        ThunderboltEndpointHealth.evaluate(dextClient.readTimingHealth())
    }

    /// Raw link-watch state for diagnostics panels.
    public func linkState() -> LinkState? {
        let link = dextClient.readLinkState()
        cardMixers.observe(link)
        return link
    }

    /// Which dext build serves the card. A dext that answers the link-state
    /// read but not the build read predates the build selector (123): an
    /// older copy is still running. Nil when the user client answers neither.
    public func servingDriverBuild() -> ServingDextBuild? {
        if let build = dextClient.readDriverBuild() { return .build(build) }
        return dextClient.readLinkState() != nil ? .olderThanBuildReporting : nil
    }

    /// What the serving driver last programmed into each unit's routing
    /// layer (selector 17, dext 150+); nil from an older driver.
    public func appliedChannelOrder() -> ThunderboltAppliedChannelOrder? { dextClient.readChannelOrder() }

    /// EXPERIMENT (64 channels): what the driver found on its second XLink
    /// port. Nil from a driver without that selector (every released one).
    public func secondPortState() -> SecondPortState? { dextClient.readPort2State() }

    /// The second Symphony I/O (unit B) as the driver configured it when 64
    /// channels started (selector 11). Nil from a driver without the selector.
    public func readUnitBState() -> UnitBState? { dextClient.readUnitBState() }

    /// Read unit A's identity through the existing vendor-read path.
    public func readHardwareUniqueID(port: UInt8 = DeviceUnit.a.portByte) async -> UInt64? {
        await SymphonyIdentityReader.readThunderbolt(transport: dextClient, port: port)
    }

    /// Capture this connection, then do bounded driver work away from the main actor.
    public func loopSync(_ settings: LoopSyncSettings? = nil) async throws -> LoopSyncState {
        let client = dextClient
        return try await Task.detached { try client.loopSync(settings) }.value
    }

    public func setUnitBMasterSource(_ key: UInt32) async throws {
        guard let decoded = ClockSourceMenu.decode(key), decoded.source != 3 else {
            throw DeviceConnectionError.transportError("Invalid master clock source")
        }
        let client = dextClient
        try await Task.detached {
            let state = try client.loopSync(nil)
            guard state.valid, state.settings.effectiveMaster == .b else {
                throw DeviceConnectionError.notConnected
            }
            let bytes = Data([decoded.source, 1, 1, decoded.boardInput ?? 0])
            try client.sendVendorCommand(command: 0x50, value: 0, payload: bytes, port: 1)
        }.value
    }

    /// Select which Symphony I/O owns the card's single Core Audio volume/mute
    /// control. The dext refuses unit B unless it is configured at 64 channels.
    @discardableResult
    public func setMonitorDevice(_ unit: DeviceUnit) async -> Bool {
        await Task.detached { self.setMonitorDeviceOffMain(unit) }.value
    }

    private func setMonitorDeviceOffMain(_ unit: DeviceUnit) -> Bool {
        presetLock.lock()
        defer { presetLock.unlock() }
        guard isConnected else { return false }
        return dextClient.setMonitorDevice(unit)
    }

    /// Tell the driver which output of a unit the Mac's volume and mute keys
    /// move (Volume Keys › Audio Output). The driver refuses unit B unless it
    /// is configured at 64 channels, and a driver before build 142 is not
    /// asked at all.
    @discardableResult
    public func setMonitorOutput(_ output: KeyboardVolumeOutput, unit: DeviceUnit) async -> Bool {
        await Task.detached { self.setMonitorOutputOffMain(output, unit: unit) }.value
    }

    private func setMonitorOutputOffMain(_ output: KeyboardVolumeOutput, unit: DeviceUnit) -> Bool {
        presetLock.lock()
        defer { presetLock.unlock() }
        guard isConnected else { return false }
        return dextClient.setMonitorOutput(output, unit: unit)
    }

    /// VBus (dext 143+): ask the driver for `channels` VBus channels, or only
    /// read its state with nil. Nil from an older driver, which is not asked,
    /// and when the request is refused. Off the main thread: a user-client
    /// call waits behind whatever the driver is doing for another one.
    public func vbus(_ channels: VBusChannels?) async -> VBusState? {
        await Task.detached { self.vbusOffMain(channels) }.value
    }

    private func vbusOffMain(_ channels: VBusChannels?) -> VBusState? {
        guard isConnected else { return nil }
        return dextClient.vbus(channels)
    }

    /// A connection to unit B through this connection's driver client: the
    /// same calls with port byte 1. Unit A's bytes are not affected.
    public func makeUnitBConnection(settingsStore: DeviceSettingsStore = DeviceSettingsStore()) -> ThunderboltUnitBConnection {
        let client = dextClient
        return ThunderboltUnitBConnection(identifier: identifier, transport: client,
                                          settingsStore: settingsStore,
                                          sequenceLock: presetLock,
                                          writeGate: dextClient.hardwareWriteGate,
                                          infoRouting: { [weak self] in
                                              guard let self, let converters = client.readConverterState() else {
                                                  return SymphonyRoutingModel(topology: .unknown, hostChannels: 0)
                                              }
                                              return SymphonyRoutingModel(
                                                  topology: converters.flags & 3 == 0 ? .symphonyOnly : .unknown,
                                                  hostChannels: self.portSelectionID().flatMap(PortSelection.init(rawValue:))?.channelCount ?? 0,
                                                  unitBConfigured: client.readUnitBState()?.info?.setupComplete == true)
                                          },
                                          state: { client.readUnitBState() })
    }

    /// The driver's converter report (dext 131+); nil from older drivers.
    public func converterState() -> ConverterState? { dextClient.readConverterState() }

    /// Send the converter config word (dext 131+); false from older drivers.
    @discardableResult
    public func setConverterConfig(_ config: UInt32) -> Bool { dextClient.setConverterConfig(config) }

    /// EXPERIMENT (64 channels, stage 2): the port selector a two-port driver
    /// publishes on the Core Audio device. Nil from every released driver.
    public func portSelectionID() -> UInt32? {
        dextClient.portSelectionOverride ?? PortSelectionProperty.read(deviceID: audioDeviceID)
    }

    /// Ask the device for a port selection, as Audio MIDI Setup does.
    public func setPortSelection(_ selection: PortSelection) throws {
        try dextClient.hardwareWriteGate.admitted {
            try dextClient.writePortSelection(selection, deviceID: audioDeviceID)
        }
    }

    /// Follow the port selector, whoever changes it.
    public func observePortSelection() throws -> PortSelectionObservation {
        try PortSelectionObservation(deviceID: audioDeviceID)
    }

    /// Ask the driver serving the card to retire for `replacementBuild`
    /// (`DextUserClient.retireForUpgrade`). On acceptance the private client
    /// is closed at once: the driver is terminating and nothing more should
    /// be sent to it.
    public func retireServingDriver(replacementBuild: UInt32) -> DextUserClient.RetireReply {
        let reply = dextClient.retireForUpgrade(replacementBuild: replacementBuild)
        if case .accepted = reply { closeDextClient() }
        return reply
    }

    /// Awaited by the one front-panel owner, off the main actor. No bus writes.
    public func publishObservedMicGains(_ gains: [FrontPanelSync.ObservedGain], port: UInt8) async {
        let client = dextClient
        await Task.detached(priority: .utility) {
            for gain in gains {
                _ = client.publishObservedMicGain(port: port, channel: gain.channel,
                                                  lane: gain.lane, gain: gain.gain)
            }
        }.value
    }

    /// One read of the unit's front panel state (vendor read `0x28`), through
    /// the driver's general vendor read. Nil when the unit does not answer or
    /// the reply is not a real reading. Runs off the caller's thread: the driver
    /// waits up to 200 ms for a reply.
    public func readParameterUpdates() async -> SymphonyIOParameterUpdates? {
        guard isConnected, dextClient.isConnected else { return nil }
        let client = dextClient
        let clockState = self.clockState
        let shouldLog = Self.parameterUpdateLogBudget.take()
        return await Task.detached(priority: .utility) {
            do {
                let data = try client.readVendorCommand(
                    command: SymphonyIOParameterUpdates.readRequest.request, value: 1,
                    responseLength: SymphonyIOParameterUpdates.byteCount)
                let update = SymphonyIOParameterUpdates(data: data)
                // Bytes 5 and 6 are the clock source and board input whatever
                // the rate guard decides: an external source with no signal
                // can report a rate of 0.
                if data.count >= SymphonyIOParameterUpdates.byteCount,
                   let key = Self.clockSourceKey(reportedSource: data[data.startIndex + 5],
                                                 boardInput: data[data.startIndex + 6]) {
                    clockState.reported(key, now: Date())
                    // Byte 4 is the unit's "external clock locked" flag, also
                    // meaningful when the rate guard rejects the reading (an
                    // external source with no signal reports a rate of 0).
                    clockState.reportedLock(data[data.startIndex + 4] != 0)
                }
                if shouldLog {
                    let hex = data.map { String(format: "%02x", $0) }.joined(separator: " ")
                    print("[Maestro] TB front panel read: [\(hex)] \(update == nil ? "REJECTED as not a reading" : "ok")")
                }
                return update
            } catch {
                if shouldLog { print("[Maestro] TB front panel read failed: \(error)") }
                return nil
            }
        }.value
    }

    /// A slot's board hardware major version (0xA0, type 5 or 6), through the
    /// driver's general vendor read. Nil when unanswered.
    public func readBoardHardwareMajor(slot: Int) async -> UInt8? {
        guard isConnected, dextClient.isConnected, slot == 0 || slot == 1 else { return nil }
        let client = dextClient
        return await Task.detached(priority: .utility) {
            guard let data = try? client.readVendorCommand(
                command: 0xA0, value: UInt32(5 + slot), responseLength: 3),
                  data.count >= 3 else { return nil }
            return data[0]
        }.value
    }

    /// Unit A's component versions (0xA0, `SymphonyVersionComponent` as nValue),
    /// through the driver's general vendor read, for Device Settings › Info only.
    /// Off the caller's thread, one read at a time; each is bounded by the
    /// driver's vendor-read timeout. Before every read: still connected, the
    /// cable carries Symphony I/Os only (converters get no Symphony vendor
    /// reads), and the link is up with hardware access not suspended (sleep,
    /// recovery). The first refusal or failure ends the attempt.
    public func readSymphonyVersions(_ components: [SymphonyVersionComponent]) async -> SymphonyVersions {
        guard isConnected, dextClient.isConnected, !components.isEmpty else { return SymphonyVersions() }
        let client = dextClient
        return await Task.detached(priority: .utility) { [self] in
            SymphonyVersions.read(components, allowed: {
                guard self.isConnected, client.isConnected,
                      let converters = client.readConverterState(), converters.flags & 3 == 0,
                      let link = client.readLinkState() else { return false }
                return Self.versionReadAllowed(link: link)
            }, read: { component in
                try client.readVendorCommand(command: SymphonyIOCommand.symphonyIOVersion.rawValue,
                                             value: component.rawValue,
                                             responseLength: SymphonyVersionReply.byteCount)
            })
        }.value
    }

    /// A version read waits for a link that is up and not suspended.
    static func versionReadAllowed(link: LinkState) -> Bool {
        link.state == .up && !link.hwSuspended
    }

    /// SymphonyIOCommands_Prefix: the unit's peripheral prefix letter, one byte.
    static let prefixCommand: UInt8 = 0x37

    /// Diagnostic: the unit's 32 capture routes (0x31 read for P2P 192-223),
    /// logged once per connect, so a hardware run shows which hardware input
    /// each Mac input really carries. Reads only. Stops at the first read the
    /// unit does not answer: each unanswered read holds the driver's command
    /// path for its 200 ms timeout, and a unit that ignores one ignores all 32.
    public func logInputRoutes() async {
        guard isConnected, dextClient.isConnected else { return }
        let client = dextClient
        let line: String = await Task.detached(priority: .utility) {
            Self.inputRouteLogLine { dest in
                (try? client.readVendorCommand(
                    command: SymphonyIOCommand.audioRouting.rawValue, value: dest, responseLength: 1))?.first
            }
        }.value
        print("[Maestro] TB input routes (Mac input=source byte; 32-47 slot 1, 48-63 slot 2, 236 none): \(line)")
    }

    /// The log line for `logInputRoutes`: "1=32 2=33 ...", from `read`
    /// (destination byte → source byte, nil when the unit does not answer).
    /// The first unanswered read ends it: "... 5=no answer, not read further".
    static func inputRouteLogLine(read: (UInt32) -> UInt8?) -> String {
        var parts: [String] = []
        for n in 0..<32 {
            guard let src = read(UInt32(SymphonyIORoutingAddress.p2pBase) + UInt32(n)) else {
                parts.append("\(n + 1)=no answer, not read further")
                break
            }
            parts.append("\(n + 1)=\(src)")
        }
        return parts.joined(separator: " ")
    }

    /// The first few front panel reads of a session are logged in full: whether
    /// the unit answers this read over the ThunderBridge link, and with what,
    /// had never been observed when this was written.
    private static let parameterUpdateLogBudget = LogBudget(12)

    final class LogBudget: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        init(_ count: Int) { remaining = count }
        func take() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }

    /// The link-watch state behind the most recent `probeEndpoint()` (nil when the
    /// running dext predates selector 5). Read by the lifecycle log.
    public private(set) var lastLinkState: LinkState?

    /// True only when the card FPGA answers a live read. The PCI endpoint and
    /// dext may remain registered after the Symphony loses power.
    public func isHardwareResponsive() -> Bool {
        dextClient.probeHardwareResponse()
    }

    /// Reopen the app's private dext connection after a physical power flap.
    ///
    /// ThunderBridge's PCI service can remain enumerated while the Symphony is
    /// powered off. In that interval the existing IOUserClient may stay alive
    /// but no longer be able to issue XLink transactions. Reopening the client
    /// is deliberately limited to the control path; Core Audio retains the same
    /// device identity and the health loop decides when the hardware is usable.
    public func reconnectDextClient() {
        presetLock.lock()
        defer { presetLock.unlock() }
        presetOutputRoutes.removeAll()
        presetCardInputRoutes.removeAll()
        // A reopened client may be talking to a restarted driver.
        cardMixers.clear()
        dextClient.disconnect()
        dextClient.connect(audioDeviceID: audioDeviceID)
    }

    /// Close the private dext client synchronously (the core of `disconnect()`);
    /// also used by a throwaway connection created only to probe the endpoint.
    public func closeDextClient() {
        presetLock.lock()
        defer { presetLock.unlock() }
        isConnected = false
        dextClient.disconnect()
    }

    // MARK: - CoreAudio HAL Property Access

    private func readVolumeDecibels() throws -> Float32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeDecibels,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(audioDeviceID, &address, 0, nil, &size, &volume)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("VolumeDecibels read failed: \(status)")
        }
        return volume
    }

    private func writeVolumeDecibels(_ db: Float32) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeDecibels,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var volume = db
        let status = AudioObjectSetPropertyData(audioDeviceID, &address, 0, nil,
                                                 UInt32(MemoryLayout<Float32>.size), &volume)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("VolumeDecibels write failed: \(status)")
        }
    }

    /// Write the clock source via the dext's AudioDriverKit control object (no entitlement).
    /// `source` is the legacy eSymphonyIOClockSource value (1=Internal..5=IOBoard2), which is
    /// exactly the selector ID the 'clck' control publishes. Global scope, since the control is
    /// created on kAudioObjectPropertyScopeGlobal.
    private func writeClockSource(_ source: UInt32) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyClockSource,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var src = source
        let status = AudioObjectSetPropertyData(audioDeviceID, &address, 0, nil,
                                                 UInt32(MemoryLayout<UInt32>.size), &src)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("ClockSource write failed: OSStatus \(status)")
        }
    }

    /// ClockMode (0x50) for a source, as the driver's clock control sends it
    /// (`RequestClockSource`): Loop Sync as slave with loop sync on, anything
    /// else as master with loop sync off. The original forced master for every
    /// source but Loop Sync (`og_source/maestrolink/Software/SymphonyIO/
    /// SymphonyIOControl.cpp:966-967`).
    static func clockModeRequest(source: UInt8, boardInput: UInt8) -> USBControlRequest {
        let loop = source == 3
        return SymphonyIORequestBuilder.setClockMode(
            source: SymphonyIOClockSource(rawValue: source) ?? .internal,
            isMaster: !loop, loopSync: loop, boardIndex: boardInput)
    }

    /// Clock to one input of an I/O board: ClockMode with the board as the
    /// source (4 or 5) and the input in `pData[3]`, which the driver's clock
    /// control cannot express (it always sends 0). Goes through the driver's
    /// vendor path, which runs on the same serial XLink queue as the control.
    /// The control is left as it was: writing it too would queue a second
    /// ClockMode with input 0 that could land after this one.
    private func writeBoardInputClockSource(source: UInt8, boardInput: UInt8) throws {
        guard source == 4 || source == 5 else {
            throw DeviceConnectionError.typeMismatch(expected: "IO board source", got: "\(source)")
        }
        try sendViaDext(Self.clockModeRequest(source: source, boardInput: boardInput))
    }

    /// The vendor read (command, logical nValue) the driver's read path takes
    /// for a setting the unit can report, built from the same request the USB
    /// transport sends so the two cannot disagree on where the board index goes.
    static func vendorRead(for address: PropertyAddress) throws -> (command: UInt8, value: UInt32) {
        let request = try SymphonyIOPropertyMapper.buildReadRequest(for: address)
        return (request.request, (UInt32(request.value) << 16) | UInt32(request.index))
    }

    /// The picker key for a clock source the unit reported, nil when it is not
    /// a source. A board source carries its input; the menu maps it back to a
    /// plain "IO Board" row when that board is not shown by input.
    static func clockSourceKey(reportedSource: UInt8, boardInput: UInt8) -> UInt32? {
        guard (1...5).contains(reportedSource) else { return nil }
        if reportedSource == 4 || reportedSource == 5 {
            guard boardInput <= ClockSourceMenu.maxBoardInput else { return nil }
            return ClockSourceMenu.key(source: reportedSource, boardInput: boardInput)
        }
        return UInt32(reportedSource)
    }

    /// The driver's clock control as it reads now (Internal, Word Clock…);
    /// nil when it cannot be read. A card input chosen as the source does not
    /// show here: it is sent beside the control.
    public func clockControlValue() -> UInt32? { try? readClockSource() }

    /// Read the clock source back from the same 'clck' control `writeClockSource` drives.
    /// Throws for anything outside the legacy enum range rather than hand the
    /// caller an ID its picker has no row for.
    private func readClockSource() throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyClockSource,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(audioDeviceID, &address, 0, nil, &size, &value)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("ClockSource read failed: OSStatus \(status)")
        }
        guard (1...5).contains(value) else {
            throw DeviceConnectionError.transportError("ClockSource read returned unknown ID \(value)")
        }
        return value
    }

    /// Write the optical output format via the dext's per-board DataSource control object
    /// (no entitlement). `board` is the 0-based board index (0=primary, 1=secondary); the control
    /// lives on `kAudioObjectPropertyScopeOutput` element `board+1` (element 0/Main holds output
    /// volume+mute). `format` is 0=ADAT/SMUX, 1=S/PDIF — the selector value equals the wire byte
    /// the dext forwards as vendor cmd 0x34.
    private func writeOpticalFormat(board: UInt32, format: UInt32) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: board &+ 1
        )
        var value: UInt32 = (format != 0) ? 1 : 0
        let status = AudioObjectSetPropertyData(audioDeviceID, &address, 0, nil,
                                                 UInt32(MemoryLayout<UInt32>.size), &value)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("OpticalFormat write failed: OSStatus \(status)")
        }
    }

    /// Read the current optical output format from the dext's DataSource control (element
    /// board+1). Returns 0=ADAT/SMUX, 1=S/PDIF. Throws if the board publishes no optical control.
    private func readOpticalFormat(board: UInt32) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: board &+ 1
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(audioDeviceID, &address, 0, nil, &size, &value)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("OpticalFormat read failed: OSStatus \(status)")
        }
        return value
    }

    private func readMute() throws -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(audioDeviceID, &address, 0, nil, &size, &muted)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("Mute read failed: \(status)")
        }
        return muted != 0
    }

    private func writeMute(_ muted: Bool) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = muted ? 1 : 0
        let status = AudioObjectSetPropertyData(audioDeviceID, &address, 0, nil,
                                                 UInt32(MemoryLayout<UInt32>.size), &value)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("Mute write failed: \(status)")
        }
    }

    private func readNominalSampleRate() throws -> Float64 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(audioDeviceID, &address, 0, nil, &size, &rate)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("SampleRate read failed: \(status)")
        }
        return rate
    }

    private func writeNominalSampleRate(_ rate: Float64) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableRate = rate
        let status = AudioObjectSetPropertyData(audioDeviceID, &address, 0, nil,
                                                 UInt32(MemoryLayout<Float64>.size), &mutableRate)
        guard status == noErr else {
            throw DeviceConnectionError.transportError("SampleRate write failed: \(status)")
        }
    }

    // MARK: - Listener Notification

    private func notifyListeners(for selector: AudioPropertySelector, value: PropertyValue) {
        listenerLock.lock()
        let weakListeners = listeners[selector] ?? []
        listenerLock.unlock()

        let change = PropertyChange(
            address: PropertyAddress(selector: selector),
            value: value
        )
        for weak in weakListeners {
            if let listener = weak.ref {
                Task { await listener.propertyDidChange(change) }
            }
        }
    }

    // MARK: - Transport Type Discovery

    /// Check if a CoreAudio device is a Thunderbolt device.
    public static func isThunderboltDevice(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        guard status == noErr else { return false }
        return transportType == kAudioDeviceTransportTypeThunderbolt
    }
}

/// A tiny FIFO for asynchronous card-mixer operations. The operation itself
/// owns the connection's existing recursive lock for each individual command.
private actor ThunderboltMixerWriteQueue {
    private var tail: Task<Void, Never>?

    func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let previous = tail
        let current = Task {
            await previous?.value
            try await operation()
        }
        tail = Task {
            _ = try? await current.value
        }
        try await current.value
    }
}

// MARK: - Weak Listener Wrapper

private struct WeakListener {
    weak var ref: (any PropertyListener)?
    init(_ listener: any PropertyListener) { self.ref = listener }
}

/// The clock source to report on ThunderBridge, in order of trust:
///
/// 1. What the unit reported in the front panel poller's last 0x28 read, if
///    that was recent. It names the board input.
/// 2. A board input this connection wrote, while the driver's 'clck' control
///    still holds the value it had at that write. The write goes through the
///    vendor path and leaves the control alone, so without this the control's
///    older value would show and selecting that row would send nothing.
///    Once the control changes (Audio MIDI Setup, or a plain row here) the
///    control wins.
/// 3. Nothing; the caller reads the control.
final class ThunderboltClockState: @unchecked Sendable {
    static let reportLifetime: TimeInterval = 3

    private let lock = NSLock()
    private var reportedKey: UInt32?
    private var reportedAt: Date?
    private var boardInputKey: UInt32?
    private var externalClockLocked: Bool?
    private var controlAtBoardInputWrite: UInt32?

    func reported(_ key: UInt32, now: Date) {
        lock.lock(); defer { lock.unlock() }
        reportedKey = key
        reportedAt = now
    }

    func reportedLock(_ locked: Bool) {
        lock.lock(); defer { lock.unlock() }
        externalClockLocked = locked
    }

    /// The unit's "external clock locked" flag from its last reading; nil
    /// before the first one.
    var lastExternalClockLocked: Bool? {
        lock.lock(); defer { lock.unlock() }
        return externalClockLocked
    }

    func wroteBoardInput(_ key: UInt32, control: UInt32?, now: Date) {
        lock.lock(); defer { lock.unlock() }
        boardInputKey = key
        controlAtBoardInputWrite = control
        // A report from before this write is out of date.
        reportedKey = nil
        reportedAt = nil
    }

    func wrotePlain() {
        lock.lock(); defer { lock.unlock() }
        boardInputKey = nil
        controlAtBoardInputWrite = nil
        reportedKey = nil
        reportedAt = nil
    }

    func current(control: UInt32?, now: Date) -> UInt32? {
        lock.lock(); defer { lock.unlock() }
        if let key = reportedKey, let at = reportedAt,
           now.timeIntervalSince(at) < Self.reportLifetime {
            return key
        }
        if let key = boardInputKey, control == controlAtBoardInputWrite {
            return key
        }
        return nil
    }
}
