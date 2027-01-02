import Foundation
import MaestroCore

/// Symphony I/O card and per-unit recall. The host owns write-only channel and mixer
/// settings, as in og_source/maestrolink/Software/SymphonyIO.cpp:1395-1412.
/// This is deliberately separate from the legacy daemon's plist format.
public struct ThunderboltPreset: Codable, Sendable, Equatable {
    public static let fileName = "ThunderBridge.plist"
    public var version = 1
    public var boards: [UInt8]
    public var metadata: MaestroPreset
    public var globals: [UInt32: UInt32] = [:]
    public var inputRoutes: [UInt8] = []
    /// Per-route read validity for partial captures; absent/false routes are omitted on recall.
    public var inputRouteMask: [Bool]?
    /// Optional for older B4a bundles: absence leaves card inputs alone.
    public var cardInputRoutes: [Int]?
    public var outputRoutes: [UInt8] = []
    public var mixers: [Mixer] = []
    /// The removed Input Monitoring setting (0 = DAW, 1 = Direct Monitor).
    /// Still read and written so presets move between versions, and ignored:
    /// a strip is muted only when the preset saved it muted.
    public var routingMode: Int = 1
    public var frontPanelSelection: UInt8?
    public var unitID: Data?
    /// Version 2 adds the second peripheral; absent in single-unit bundles.
    public var unitB: Peripheral?
    /// Saved by a version whose faders above 0 dB play above 0 (0.9.23, driver
    /// 144). Absent in older files: their faders above 0 played at 0, and are
    /// loaded at 0 (`headroomClamped`).
    public var fadersAboveZeroPlay: Bool?
    /// The host channel order the routing in this file was saved in
    /// (`ThunderboltChannelOrder`): "analogFirst" from 0.9.25 with a
    /// ThunderBridge driver of build 150 or later serving, "cardByCard"
    /// before. Absent in older files, which are card by card. The input
    /// routes are indexed by Mac input, the output routes by XLink channel
    /// (Mac output n plays XLink n), so a file of the other order means
    /// other channels where the cards move (`routingApplies`).
    public var channelOrder: String?
    /// The converters on port 2 behind this Symphony I/O: their routes and
    /// mixer strips (1.0.17). Absent without converters and in older files,
    /// which leave the converters as they are. Older versions ignore it.
    public var converters: ConverterPreset.Chain?

    public static func channelOrderTag(_ order: ThunderboltChannelOrder) -> String {
        order == .analogFirst ? "analogFirst" : "cardByCard"
    }

    /// The order this file's routing was saved in.
    public var savedChannelOrder: ThunderboltChannelOrder {
        channelOrder == "analogFirst" ? .analogFirst : .cardByCard
    }

    /// Whether this file's routing (input routes, card input routes, output
    /// routes) means the same channels under `current`: the same order, or
    /// cards (both units') that the order does not move. Everything else in
    /// the file is restored either way.
    ///
    /// Unit B's half is judged by unit B's own order: the one it was saved
    /// in (`Peripheral.channelOrder`; the file's own tag in a file saved
    /// before that was kept) against `currentB` (unit A's `current` when not
    /// given).
    public func routingApplies(current: ThunderboltChannelOrder, currentB: ThunderboltChannelOrder? = nil) -> Bool {
        func moves(_ boards: [UInt8]) -> Bool {
            guard boards.count == 2 else { return true }
            return ThunderboltChannelOrder.differs(slot1: IOCardType(rawValue: boards[0]),
                                                   slot2: IOCardType(rawValue: boards[1]))
        }
        let aApplies = savedChannelOrder == current || !moves(boards)
        guard let unitB else { return aApplies }
        let savedB: ThunderboltChannelOrder = (unitB.channelOrder ?? channelOrder) == "analogFirst" ? .analogFirst : .cardByCard
        return aApplies && (savedB == (currentB ?? current) || !moves(unitB.boards))
    }

    /// What a restore says when it skips the file's routing.
    public static func routingSkippedNote(current: ThunderboltChannelOrder) -> String {
        current == .analogFirst
            ? "Routing not restored: this file was saved before Mac channels were in Apogee's order "
                + "(all analog first, then digital). Set the routing again and save the file again."
            : "Routing not restored: this file was saved with Mac channels in Apogee's order (all analog "
                + "first, then digital), which the ThunderBridge driver now running does not use. Unplug and "
                + "replug the ThunderBridge, or restart the Mac, so the updated driver runs."
    }

    public struct Peripheral: Codable, Sendable, Equatable {
        public var boards: [UInt8]
        public var metadata: MaestroPreset
        public var globals: [UInt32: UInt32]
        public var inputRoutes: [UInt8]
        public var inputRouteMask: [Bool]?
        public var frontPanelSelection: UInt8?
        public var unitID: Data?
        public var mixers: [Mixer]
        public var routingMode: Int
        /// The order unit B's routing was saved in (`ThunderboltPreset.channelOrderTag`);
        /// absent in older files, which go by the file's `channelOrder`.
        public var channelOrder: String?

        public init(_ preset: ThunderboltPreset) {
            boards = preset.boards; metadata = preset.metadata; globals = preset.globals
            inputRoutes = preset.inputRoutes; inputRouteMask = preset.inputRouteMask; frontPanelSelection = preset.frontPanelSelection
            unitID = preset.unitID; mixers = preset.mixers; routingMode = preset.routingMode
            channelOrder = preset.channelOrder
        }

        public func preset(layout: CardLayout) -> ThunderboltPreset {
            var value = ThunderboltPreset(layout: layout, metadata: metadata)
            value.boards = boards; value.globals = globals; value.inputRoutes = inputRoutes; value.inputRouteMask = inputRouteMask
            value.frontPanelSelection = frontPanelSelection; value.unitID = unitID
            value.mixers = mixers; value.routingMode = routingMode
            value.outputRoutes = Array(0..<32)
            return value
        }
    }

    /// Original card layer identity-extends when a second port appears.
    /// og_source/maestrolink/Software/SymphonyPCIeRoutingController.cpp:1817-1860.
    public static func cardTable(_ saved: [Int], channels: Int) throws -> [Int] {
        guard [32, 64].contains(saved.count), [32, 64].contains(channels) else {
            throw RecallError.unsupported("incomplete card table.")
        }
        return (0..<channels).map { $0 < saved.count ? saved[$0] : $0 }
    }

    public func unitBSkipReason(layout: CardLayout?, configured: Bool) -> String? {
        guard let unitB else { return nil }
        guard configured, let layout, layout.isKnown else { return "Unit B skipped: not configured at 64 channels." }
        guard unitB.boards == [layout.slot1.rawValue, layout.slot2.rawValue] else {
            return "Unit B skipped: the installed cards differ from the saved cards."
        }
        return nil
    }

    public struct Mixer: Codable, Sendable, Equatable {
        public var channels: [MixerChannelState]
        public var softwareReturn: MixerChannelState
        public var source: UInt32
        public var master: Double

        public init(snapshot: MixerStateSnapshot) {
            channels = snapshot.channels
            softwareReturn = snapshot.swReturnChannel
            source = snapshot.softwareReturnSource
            master = snapshot.masterLevel
        }
    }

    /// `fadersAboveZeroPlay` says whether the serving driver plays faders
    /// above 0 dB (build 144 or later: `fadersPlayAboveZero(serving:)`). A
    /// file saved while 143 or an unknown build serves holds levels heard at
    /// 0 dB, so it is not marked.
    public init(layout: CardLayout, metadata: MaestroPreset, fadersAboveZeroPlay: Bool = true) {
        boards = [layout.slot1.rawValue, layout.slot2.rawValue]
        self.metadata = metadata
        self.fadersAboveZeroPlay = fadersAboveZeroPlay
    }

    public static func fadersPlayAboveZero(serving build: ServingDextBuild?) -> Bool {
        MixerHeadroomMigration.applies(to: build)
    }

    /// A file saved before 0.9.23 with its mixer faders above 0 dB set to 0,
    /// what they played when it was saved (`MixerHeadroomMigration`).
    public func headroomClamped() -> ThunderboltPreset {
        guard fadersAboveZeroPlay != true else { return self }
        func clamp(_ m: [Mixer]) -> [Mixer] {
            m.map { var x = $0
                x.channels = x.channels.map { var c = $0; c.level = min(c.level, 0); return c }
                x.softwareReturn.level = min(x.softwareReturn.level, 0)
                x.master = min(x.master, 0)
                return x }
        }
        var value = self
        value.mixers = clamp(mixers)
        if var b = unitB { b.mixers = clamp(b.mixers); value.unitB = b }
        value.fadersAboveZeroPlay = true
        return value
    }

    public enum RecallError: LocalizedError {
        case unsupported(String)
        case failed(String)
        /// Nothing was saved.
        case cannotSave(String)
        public var errorDescription: String? {
            switch self {
            case .cannotSave(let why): return "Cannot save this preset: \(why)"
            case .unsupported(let why): return "Cannot recall this preset: \(why)"
            case .failed(let why): return "Preset recall failed: \(why)"
            }
        }
    }

    public static let monitorOrder: [AudioPropertySelector] = [
        .speakerOutputMode, .outputLevel, .outputMute, .outputDim, .outputSumToMono, .activeSpeakerSet,
        .headphone1Level, .headphone1Mute, .headphone1Dim, .headphone1SumToMono,
        .headphone2Level, .headphone2Mute, .headphone2Dim, .headphone2SumToMono,
    ]
    /// Monitor controls that launch recall must leave alone when level recall is disabled.
    public static let monitorLevelSelectors: Set<AudioPropertySelector> = [
        .outputLevel, .outputMute, .headphone1Level, .headphone1Mute, .headphone2Level, .headphone2Mute,
        .speakerOutputMode, .outputDim, .headphone1Dim, .headphone2Dim, .activeSpeakerSet,
    ]
    public static let booleanSelectors: Set<AudioPropertySelector> = [
        .outputMute, .outputDim, .outputSumToMono,
        .headphone1Mute, .headphone1Dim, .headphone1SumToMono,
        .headphone2Mute, .headphone2Dim, .headphone2SumToMono,
    ]

    public enum Write: Sendable, Equatable {
        case property(PropertyAddress, PropertyValue)
        case output(ThunderboltCardRouting.Route)
        case cardInput(ConverterRouting.Command)
        case frontPanel(UInt8)

        public var isCardRoute: Bool {
            switch self { case .cardInput, .output: return true; default: return false }
        }
    }

    /// Validate everything before the first write, including data that the wire
    /// mapper would otherwise truncate. Old app-only presets have no routes,
    /// mixer, or extra monitor fields; absence means leave that setting alone.
    public func writes(layout: CardLayout, legacy: Bool = false, currentUnitID: Data? = nil, hostChannels: Int = 32, peripheralB: Bool = false,
                       oneUnitSoftwareReturnPairs: Int = 8,
                       currentInputRoutes: [ThunderboltInputMeterMap.Route]? = nil,
                       cardInputSupported: Bool = true, recallsMonitorLevels: Bool = true,
                       restoresRouting: Bool = true,
                       channelOrder order: ThunderboltUnitChannelOrder? = nil,
                       onSkipped: ((String) -> Void)? = nil) throws -> [Write] {
        func require(_ condition: Bool, _ reason: String) throws {
            if !condition { throw RecallError.unsupported(reason) }
        }
        try require([1, 2].contains(version) && metadata.version == 1 && (version == 2 || unitB == nil), "unknown format version.")
        try require(version == 2 || (outputRoutes.count <= 32 && (cardInputRoutes?.count ?? 0) <= 32),
                    "two-port card tables require format version 2.")
        try require(layout.isKnown && layout.converter == nil && layout.converterLayout == nil,
                    "the Symphony I/O card layout is not known.")
        try require(boards == [layout.slot1.rawValue, layout.slot2.rawValue], "the installed cards differ from the saved cards.")
        let inputs = metadata.inputChannelStates
        let outputs = metadata.outputChannelStates
        try require(inputs.count == layout.analogInputStripCount || (legacy && inputs.isEmpty), "input channel count differs.")
        try require(outputs.count == layout.analogOutputStripCount || (legacy && outputs.isEmpty), "output channel count differs.")
        try require((inputRoutes.count == 32 && [32, 64].contains(outputRoutes.count) && mixers.count == 2)
                    || (legacy && inputRoutes.isEmpty && outputRoutes.isEmpty && mixers.isEmpty), "incomplete routing or mixer state.")
        try require(routingMode == 0 || routingMode == 1, "unsupported mixer routing mode.")
        try require([32, 64].contains(hostChannels), "unsupported channel count.")
        let allowedGlobals = Set((Self.monitorOrder + (peripheralB ? [] : [.clockSource]) + [.headphone1RoutingID, .headphone2RoutingID]).map(\.rawValue))
        try require(Set(globals.keys).isSubset(of: allowedGlobals), "unknown device settings.")
        // A save may contain the readable subset when one vendor read was
        // unavailable. Missing fields are intentionally left unchanged on
        // recall (the write loop already skips absent globals).
        if let selection = frontPanelSelection { try require(selection <= (layout.slot2 == .micPre8 ? 10 : 2), "invalid front panel selection.") }
        for (selector, value) in globals {
            let s = AudioPropertySelector(rawValue: selector)
            if Self.booleanSelectors.contains(s) { try require(value <= 1, "invalid monitor switch.") }
            else if [.outputLevel, .headphone1Level, .headphone2Level].contains(s) { try require(value <= 64, "invalid monitor level.") }
            else if s == .speakerOutputMode { try require(value <= 255 && SymphonyIOSpeakerMode(rawValue: UInt8(value)) != nil, "invalid speaker mode.") }
            else if s == .activeSpeakerSet { try require(value <= 7, "invalid speaker set.") }
            else if s == .clockSource { try require(ClockSourceMenu.decode(value) != nil, "invalid clock source.") }
            else { try require(value <= 15, "invalid headphone source.") }
        }
        for (index, state) in inputs.enumerated() {
            try require(AnalogInputLevel(rawValue: state.inputType) != nil && state.trim.isFinite && (state.inputType == AnalogInputLevel.variable.rawValue ? (0...25).contains(state.trim) : abs(state.trim) <= 2)
                        && state.digitalRefLevel <= 5 && state.softLimit <= 4, "invalid input settings.")
            try require(state.micGain.isFinite && (0...85).contains(state.micGain)
                        && state.instrumentGain.isFinite && (0...65).contains(state.instrumentGain)
                        && state.group <= 8 && state.insert <= 8, "invalid preamp settings.")
            if AnalogInputLevel(rawValue: state.inputType)?.isPreampLevel == true {
                try require(layout.slot2 == .micPre8 && index < 8, "a preamp setting requires an 8MicPre channel.")
            }
        }
        for state in outputs {
            try require((1...2).contains(state.analogRefLevel) && state.digitalRefLevel <= 5
                        && state.trim.isFinite && abs(state.trim) <= 2, "invalid output settings.")
        }
        try require(metadata.peakHoldMode <= 2 && metadata.overHoldMode <= 3, "invalid meter settings.")
        if metadata.meterBank1SourceCaptured { try require(metadata.meterBank1Source <= 15, "invalid meter settings.") }
        if metadata.meterBank2SourceCaptured { try require(metadata.meterBank2Source <= 15, "invalid meter settings.") }
        let digitalSettings = PresetDigitalWrites.settings(of: metadata)
        for slot in 0..<2 {
            let card = layout.card(atSlot: slot)
            if card.hasOpticalPorts {
                let format = digitalSettings.opticalFormat[slot]
                try require((legacy && format == nil) || (format != nil && format! <= 1), "invalid or missing optical format.")
            }
            if card.hasSPDIFCoax {
                let replace = digitalSettings.spdifReplace[slot], mirror = digitalSettings.spdifMirror[slot]
                try require((legacy && replace == nil) || (replace != nil && replace! <= 8), "invalid or missing coax replacement.")
                try require((legacy && (mirror == nil || mirror == 0)) || (mirror != nil && (0...8).contains(mirror!)), "invalid or missing coax mirror.")
            }
        }
        if mixers.count == 2 {
        }
        for mixer in mixers {
            try require(mixer.channels.count == layout.mixerChannelCount && mixer.source < (hostChannels == 64 || outputRoutes.count == 64 ? 32 : UInt32(oneUnitSoftwareReturnPairs)),
                        "unsupported mixer channels or software return source.")
            for channel in mixer.channels + [mixer.softwareReturn] {
                try require(channel.level.isFinite && (-48...6).contains(channel.level)
                            && channel.pan.isFinite && (-1...1).contains(channel.pan), "invalid mixer setting.")
            }
            try require(mixer.master.isFinite && (-48...6).contains(mixer.master), "invalid master level.")
        }
        var result: [Write] = []
        func put(_ selector: AudioPropertySelector, _ value: PropertyValue,
                 scope: PropertyScope = .global, element: UInt32 = 0) {
            result.append(.property(PropertyAddress(selector: selector, scope: scope, element: element), value))
        }
        // Card routing precedes peripheral recall: og_source/maestrolink/Software/
        // SymphonyController.cpp:696-704; SymphonyCard.cpp:412-415.
        // `restoresRouting` false (a file of the other channel order): its
        // input routes, card input routes and output routes would land on
        // other channels; they are checked above and not written.
        if !restoresRouting {
            // Nothing.
        } else if let cardInputRoutes, cardInputSupported {
            let table = try Self.cardTable(cardInputRoutes, channels: hostChannels)
            try require(cardInputRoutes.allSatisfy { $0 >= -1 && $0 < cardInputRoutes.count }, "invalid card input source.")
            let routing = SymphonyCardInputRouting(model: .init(topology: .symphonyOnly, hostChannels: hostChannels, unitBConfigured: hostChannels == 64))
            for (host, saved) in table.enumerated() {
                let source = saved >= hostChannels ? -1 : saved
                try require(source >= -1, "invalid card input source.")
                guard let command = routing.command(host: host, source: source == -1 ? nil : source) else {
                    throw RecallError.unsupported("unsupported card input route.")
                }
                result.append(.cardInput(command))
            }
        } else if cardInputRoutes != nil {
            onSkipped?("card input routing not restored: serving driver does not support it")
        }
        let effectiveInputRoutes: [UInt8] = inputRoutes.enumerated().map { index, source in
            if !restoresRouting || inputRouteMask.map({ index >= $0.count || !$0[index] }) == true,
               let current = currentInputRoutes?.first(where: { $0.destination == SymphonyIORoutingAddress.p2pBase + UInt8(index) }) {
                return current.source
            }
            return source
        }
        for (index, source) in inputRoutes.enumerated() where restoresRouting {
            if let mask = inputRouteMask, (index >= mask.count || !mask[index]) { continue }
            try require((32...63).contains(source) || source == SymphonyIORoutingAddress.none,
                        "unsupported input route.")
            put(.routing, .uint32(UInt32(source)), scope: .input,
                element: UInt32(SymphonyIORoutingAddress.p2pBase) + UInt32(index))
        }
        for source in outputRoutes {
            try require(ThunderboltCardRouting.route(destination: 32, source: source, unitBActive: outputRoutes.count == 64 || hostChannels == 64) != nil,
                        "unsupported output route.")
        }
        // Indexed by XLink channel: the card layer the file records.
        let outputsOnCard = legacy || !restoresRouting ? [] : try Self.cardTable(outputRoutes.map(Int.init), channels: hostChannels)
        for (index, saved) in outputsOnCard.enumerated() {
            let source = UInt8(saved >= hostChannels && saved < 64 ? Int(SymphonyIORoutingAddress.none) : saved)
            let local = ThunderboltCardRouting.route(destination: UInt8(index % 32 + 32), source: source, unitBActive: hostChannels == 64)!
            result.append(.output(.init(channel: UInt8(index), slot: local.enabled ? local.slot : UInt8(64 + index), enabled: local.enabled)))
        }
        // og_source/maestrolink/Software/SymphonyIO.cpp:4660-4708.
        for selector in Self.monitorOrder {
            guard let value = globals[selector.rawValue] else { continue }
            // The launch recall leaves speaker and headphone level and mute
            // as they are (it must not raise a level or unmute).
            if !recallsMonitorLevels && Self.monitorLevelSelectors.contains(selector) { continue }
            put(selector, Self.booleanSelectors.contains(selector) ? .bool(value != 0) : .uint32(value))
        }
        if metadata.meterBank1SourceCaptured {
            put(.metersShowInput, .uint32(metadata.meterBank1Source), element: 1)
        }
        if metadata.meterBank2SourceCaptured {
            put(.metersShowInput, .uint32(metadata.meterBank2Source), element: 2)
        }
        if let selection = frontPanelSelection { result.append(.frontPanel(selection)) }
        put(.peakHoldMode, .uint32(metadata.peakHoldMode))
        put(.oversHoldMode, .uint32(metadata.overHoldMode))
        if let clock = globals[AudioPropertySelector.clockSource.rawValue] { put(.clockSource, .uint32(clock)) }
        // Board children: coax first, then each analog stream and optical format.
        // og_source/maestrolink/Software/SymphonyIO_IOBoard.cpp:527-565;
        // AnalogIn_SymphonyIO_Stream.cpp:51-110; AnalogOut_SymphonyIO_Stream.cpp:50-108.
        var inputOffset = 0, outputOffset = 0
        for slot in 0..<2 {
            let card = layout.card(atSlot: slot)
            let digital = PresetDigitalWrites.writes(for: metadata, layout: layout).filter { $0.address.element == UInt32(slot) }
            for d in digital where d.address.selector != .opticalInFormat && d.address.selector != .opticalOutFormat {
                result.append(.property(d.address, .uint32(d.value)))
            }
            for index in min(inputOffset, inputs.count)..<min(inputs.count, inputOffset + card.analogInputChannels) {
                let s = inputs[index]
                let level = AnalogInputLevel(rawValue: s.inputType)!
                if !level.isPreampLevel {
                    if layout.slot2 == .micPre8 && index < 8 { put(.phantom, .bool(false), element: UInt32(index)) }
                    put(.analogIOType, .uint32(InputChannelLogic.analogIOTypeWithTrim(level: level, trim: s.trim)), scope: .input, element: UInt32(index))
                }
                put(.digitalRefLevel, .uint32(s.digitalRefLevel), scope: .input, element: UInt32(index))
                put(.softLimit, .uint32(s.softLimit), scope: .input, element: UInt32(index))
            }
            for index in min(outputOffset, outputs.count)..<min(outputs.count, outputOffset + card.analogOutputChannels) {
                let s = outputs[index]
                let trim = UInt32(UInt8(bitPattern: Int8((s.trim * 10).rounded())))
                put(.analogIOType, .uint32((trim << 8) | s.analogRefLevel), scope: .output, element: UInt32(index))
                put(.digitalRefLevel, .uint32(s.digitalRefLevel), scope: .output, element: UInt32(index))
            }
            for d in digital where d.address.selector == .opticalInFormat || d.address.selector == .opticalOutFormat {
                result.append(.property(d.address, .uint32(d.value)))
            }
            inputOffset += card.analogInputChannels
            outputOffset += card.analogOutputChannels
        }
        let identity = legacy ? nil : currentUnitID.flatMap(SymphonyIdentityReader.decode)
        if inputs.enumerated().contains(where: { index, state in
            state.phantom && !state.restoresPhantom(identity: identity, boardSlot: 1, channel: index)
        }) { onSkipped?("phantom power not restored from a bundle") }
        result += MicPreSettingsReplay.writes(inputs: inputs, layout: layout, identity: identity,
                                              includeLineChannels: true, restoresLineType: false)
        // Headphone crosspoints follow restored board output routes, not card
        // source bytes: og_source/maestrolink/Software/SymphonyIO.cpp:2716-2737.
        for (hp, selector) in [AudioPropertySelector.headphone1RoutingID, .headphone2RoutingID].enumerated() {
            guard let id = globals[selector.rawValue] else { continue }
            put(selector, .uint32(id))
            let pair = SymphonyIOHeadphoneRouting.outputPairDestinations(sourceID: id)!
            let dest = SymphonyIOHeadphoneRouting.Headphone(rawValue: hp)!.destinations
            // The XLink channels the unit's playback table plays on that
            // pair, in its channel order (by position card by card).
            let left = SymphonyIOHeadphoneRouting.thunderboltBootTableSource(forDestination: pair.left, order: order)
                ?? SymphonyIORoutingAddress.none
            let right = SymphonyIOHeadphoneRouting.thunderboltBootTableSource(forDestination: pair.right, order: order)
                ?? SymphonyIORoutingAddress.none
            put(.routing, .uint32(UInt32(left)), scope: .output, element: UInt32(dest.left))
            put(.routing, .uint32(UInt32(right)), scope: .output, element: UInt32(dest.right))
        }
        // The mixer numbers in a recall follow the capture table this same
        // preset writes, rather than the table that was active before recall.
        let presetRoutes: [ThunderboltInputMeterMap.Route] = effectiveInputRoutes.enumerated().map {
            (destination: SymphonyIORoutingAddress.p2pBase + UInt8($0.offset), source: $0.element)
        }
        let presetMixerInputs = ThunderboltInputMeterMap.mixerInputs(layout: layout, routes: presetRoutes)
        // og_source/maestrolink/Software/SymphonyPCIeCardMixer.cpp:1750-1754.
        for (index, mixer) in mixers.enumerated() {
            let base = UInt32(index + 1) << 16
            // A return pair outside the live card width stays unchanged.
            if mixer.source < (hostChannels == 64 ? 32 : 8) {
                put(.mixerSoftwareReturnID, .uint32(mixer.source), element: base)
            }
            var mappedInputs = Set<Int>()
            for (channel, s) in (mixer.channels + [mixer.softwareReturn]).enumerated() {
                let id = channel == mixer.channels.count ? 1000 : (presetMixerInputs[channel] ?? -1)
                if id < 0 { continue }
                if id < 32 { mappedInputs.insert(id) }
                let element = base | UInt32(id)
                put(.mixerChannelLevel, .float64(s.level), element: element)
                // Software Return has no pan: a preset's saved one is not applied.
                put(.mixerChannelPan, .float64(id == 1000 ? 0 : s.pan), element: element)
                put(.mixerChannelMute, .bool(s.isMuted), element: element)
                put(.mixerChannelSolo, .bool(s.isSoloed), element: element)
            }
            for id in 0..<32 where !mappedInputs.contains(id) {
                put(.mixerChannelMute, .bool(true), element: base | UInt32(id))
                put(.mixerChannelSolo, .bool(false), element: base | UInt32(id))
            }
            put(.mixerChannelLevel, .float64(mixer.master), element: base | 2000)
        }
        if peripheralB {
            // Card masters/returns belong to A; only B input strips use 32-63.
            return result.compactMap { write in
                switch write {
                case .cardInput, .output: return nil
                case .property(let address, let value):
                    if address.selector == .clockSource || address.selector == .mixerSoftwareReturnID { return nil }
                    if [.mixerChannelLevel, .mixerChannelPan, .mixerChannelMute, .mixerChannelSolo].contains(address.selector) {
                        let channel = address.element & 0xFFFF
                        guard channel < 32 else { return nil }
                        return .property(PropertyAddress(selector: address.selector, scope: address.scope,
                                                         element: address.element + 32), value)
                    }
                    return write
                default: return write
                }
            }
        }
        // The card is routed before any peripheral's ApplySettingsToHardware.
        // og_source/maestrolink/Software/SymphonyController.cpp:696-704.
        // When the list is sent (`ThunderboltDeviceConnection.applyPresetWrites`)
        // a route fed by a card mixer goes out disabled here and is sent again
        // after the mixers, so no mixer plays before it is written.
        return result.filter(\.isCardRoute) + result.filter { !$0.isCardRoute }
    }

    public static func legacy(_ metadata: MaestroPreset, layout: CardLayout) throws -> ThunderboltPreset {
        var preset = ThunderboltPreset(layout: layout, metadata: metadata)
        for level in [metadata.outputLevel, metadata.hp1Level, metadata.hp2Level] {
            guard level.isFinite && (-64...0).contains(level) else {
                throw RecallError.unsupported("invalid monitor level.")
            }
        }
        // App-only bundles historically restored app metadata and names. They
        // never changed monitor state on the ThunderBridge transport.
        preset.globals = [
            AudioPropertySelector.headphone1RoutingID.rawValue: metadata.hp1RoutingID,
            AudioPropertySelector.headphone2RoutingID.rawValue: metadata.hp2RoutingID,
        ]
        _ = try preset.writes(layout: layout, legacy: true)
        return preset
    }

    /// Caller holds the connection's serial lock for this entire synchronous
    /// transaction. Always finish with SetPeripheralReady, including failures.
    /// No mute-first or load-lock write: the original recall had neither.
    /// og_source/maestrolink/Software/SymphonyIO.cpp:4712-4735.
    public static func recall(_ writes: [Write], send: (Write) throws -> Void,
                              unlock: () throws -> Bool, retryDelay: () -> Void = { Thread.sleep(forTimeInterval: 0.005) }) throws {
        var failure: String?
        for (index, write) in writes.enumerated() {
            do { try send(write) } catch {
                failure = "write \(index + 1) (\(write)): \(error)"
                break
            }
        }
        if failure != nil {
            for off in MicPreSettingsReplay.phantomOffWrites(writes) {
                do { try send(off) } catch { failure = "\(failure ?? ""); phantom OFF failed: \(error)" }
            }
        }
        var ready = false
        for attempt in 0..<10 {
            if attempt == 9 && failure == nil {
                let offWrites = MicPreSettingsReplay.phantomOffWrites(writes)
                if !offWrites.isEmpty {
                    failure = "preference unlock timed out; phantom power cleared"
                    for off in offWrites {
                        do { try send(off) } catch { failure = "phantom OFF failed: \(error)" }
                    }
                }
            }
            do { ready = try unlock() } catch { ready = false }
            if ready { break }
            if attempt < 9 { retryDelay() }
        }
        if !ready { throw RecallError.failed("\(failure.map { "\($0); " } ?? "")the unit did not confirm the preference unlock.") }
        if let failure { throw RecallError.failed(failure) }
    }
}

public extension ThunderboltPreset {
    func writeBundle(to url: URL) throws {
        // Read/validate/encode before replacing a previous file. A failed save
        // must not leave an app-only bundle that appears to contain hardware.
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let hardware = try encoder.encode(self)
        let app = try encoder.encode(metadata)
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".maestro-\(UUID().uuidString).mst2")
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        try hardware.write(to: temporary.appendingPathComponent(ThunderboltPreset.fileName), options: .atomic)
        try app.write(to: temporary.appendingPathComponent("MaestroApp.plist"), options: .atomic)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: url)
        }
    }

    static let convertersOnlyReason = "it was saved with converters only. Connect the same converters to load it."

    static func loadBundle(from url: URL, layout: CardLayout) throws -> (preset: ThunderboltPreset, legacy: Bool) {
        if ConverterPreset.isBundle(url) { throw RecallError.unsupported(convertersOnlyReason) }
        var directory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
        let preset: ThunderboltPreset
        let legacy: Bool
        if directory.boolValue {
            let hardwareURL = url.appendingPathComponent(ThunderboltPreset.fileName)
            if FileManager.default.fileExists(atPath: hardwareURL.path) {
                let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                guard !files.contains(where: {
                    $0.pathExtension == "plist" && ![fileName, "MaestroApp.plist"].contains($0.lastPathComponent)
                }) else {
                    throw RecallError.unsupported("the bundle contains additional hardware settings.")
                }
                preset = try PropertyListDecoder().decode(ThunderboltPreset.self, from: Data(contentsOf: hardwareURL))
                    .headroomClamped()
                legacy = false
            } else {
                // Old app-only bundles carry the same payload as a flat preset.
                // A daemon plist cannot be interpreted by the native transport:
                // reject it visibly rather than restore only its display names.
                let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                guard !files.contains(where: { $0.pathExtension == "plist" && $0.lastPathComponent != "MaestroApp.plist" }) else {
                    throw ThunderboltPreset.RecallError.unsupported("this bundle contains legacy daemon hardware settings; recall it through the legacy connection.")
                }
                preset = try ThunderboltPreset.legacy(MaestroPreset.load(from: url.appendingPathComponent("MaestroApp.plist")), layout: layout)
                legacy = true
            }
        } else {
            preset = try ThunderboltPreset.legacy(MaestroPreset.load(from: url), layout: layout)
            legacy = true
        }
        return (preset, legacy)
    }
}
