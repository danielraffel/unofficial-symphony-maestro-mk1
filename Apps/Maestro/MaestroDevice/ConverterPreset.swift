import Foundation
import MaestroCore

/// A whole-unit preset for converters (AD-16X, DA-16X, DD-16X, Rosetta): the
/// routes both ways, both card mixers, the channel names and the meter hold
/// times. Apogee's Maestro saved the same card settings through the same menu
/// (`kmAEstroPropertyStorePreferenceFile`,
/// og_source/maestrolink/Software/SymphonyController.cpp:659-705, 3303-3340;
/// SymphonyPCIeRoutingController.cpp:539; SymphonyPCIeCardMixer.cpp:1608). It
/// left out the number of channels and loop sync
/// (`m_fStoreAndRecallInProgress`) and never saved the clock; so does this.
///
/// The names are in this file and not in `MaestroApp.plist`, which a USB
/// connection would apply to whatever unit is connected.
public struct ConverterPreset: Codable, Sendable, Equatable {
    public static let fileName = "Converters.plist"

    /// The part that belongs to the converters themselves. Also kept in a
    /// Symphony I/O preset when converters are on port 2 behind it
    /// (`ThunderboltPreset.converters`).
    public struct Chain: Codable, Sendable, Equatable {
        /// `ConverterSystem.routingSignature`: units, order, Device Type and
        /// channel count. A file is only loaded on the same chain.
        public var signature: String
        /// "AD-16X", "DA-16X": what the file says it was made for.
        public var units: [String]
        /// Converter output bus position → source TDM slot, -1 for none.
        /// Complete: every output of the chain.
        public var outputs: [Int: Int]
        /// DAW input → converter input bus position, -1 for none. Complete.
        public var inputs: [Int: Int]
        /// The port-2 strips of each mixer.
        public var port2Strips: [[MixerChannelState]]

        public init(system: ConverterSystem, layout: ConverterRoutingLayout, edits: ConverterRoutingEdits,
                    port2Strips: [[MixerChannelState]]) {
            signature = system.routingSignature
            units = system.countedUnits.map(\.modelName)
            let out = layout.outputSources(edits), into = layout.inputSources(edits)
            outputs = Dictionary(uniqueKeysWithValues: layout.outputs.map { ($0.bus, out[$0.bus] ?? -1) })
            inputs = Dictionary(uniqueKeysWithValues: Self.hosts(layout).map { ($0, into[$0] ?? -1) })
            self.port2Strips = port2Strips.map { $0.map(\.inMixerRange) }
        }

        static func hosts(_ layout: ConverterRoutingLayout) -> Range<Int> {
            layout.hostOffset..<layout.hostOffset + layout.inputPairCount * 2
        }

        /// The routes as the app keeps them: what differs from the default.
        public func edits(_ layout: ConverterRoutingLayout) -> ConverterRoutingEdits {
            ConverterRoutingEdits(
                outputs: outputs.filter { $0.value != layout.defaultOutputSources[$0.key] ?? -1 },
                inputs: inputs.filter { $0.value != layout.defaultInputSources[$0.key] ?? -1 })
        }

        /// Why this part cannot be used on the connected chain, nil when it can.
        public func problem(system: ConverterSystem, layout: ConverterRoutingLayout, port2Count: Int) -> String? {
            guard signature == system.routingSignature else {
                return "it was saved with other converters (\(Self.list(units))). Connected now: "
                    + "\(Self.list(system.countedUnits.map(\.modelName))). The units, their order, their "
                    + "Device Type and the 32 or 64 channel setting must be the same."
            }
            let hosts = Self.hosts(layout), buses = Set(layout.inputs.map(\.bus))
            let playback = ConverterRouting.pciOutBase
            let sources = Set(playback + layout.hostOffset..<playback + layout.hostChannels)
                .union(ConverterRouting.mixerOutBase..<ConverterRouting.mixerOutBase + 4)
            guard Set(outputs.keys) == Set(layout.outputs.map(\.bus)), Set(inputs.keys) == Set(hosts),
                  outputs.values.allSatisfy({ $0 == -1 || sources.contains($0) }),
                  inputs.values.allSatisfy({ $0 == -1 || buses.contains($0) }) else {
                return "its converter routing is not valid."
            }
            guard port2Strips.count == 2, port2Strips.allSatisfy({ $0.count == port2Count }),
                  port2Strips.allSatisfy({ $0.allSatisfy(\.isInMixerRange) }) else {
                return "its converter mixer settings are not valid."
            }
            return nil
        }

        static func list(_ units: [String]) -> String { units.isEmpty ? "none" : units.joined(separator: ", ") }
    }

    public var version = 1
    public var chain: Chain
    /// Both mixers: the port-1 strips, Software Return and Master.
    public var mixers: [ThunderboltPreset.Mixer]
    public var channelNames: [String]
    public var peakHoldMode: UInt32?
    public var overHoldMode: UInt32?

    public init(chain: Chain, mixers: [ThunderboltPreset.Mixer], channelNames: [String],
                peakHoldMode: UInt32? = nil, overHoldMode: UInt32? = nil) {
        self.chain = chain
        self.mixers = mixers.map {
            var mixer = $0
            mixer.channels = mixer.channels.map(\.inMixerRange)
            mixer.softwareReturn = mixer.softwareReturn.inMixerRange
            mixer.master = MixerChannelState.levelInRange(mixer.master)
            return mixer
        }
        self.channelNames = channelNames
        self.peakHoldMode = peakHoldMode
        self.overHoldMode = overHoldMode
    }

    /// Checked in full before the first write.
    public func validate(system: ConverterSystem, layout: ConverterRoutingLayout,
                         port1Count: Int, port2Count: Int) throws {
        guard version == 1 else {
            throw ThunderboltPreset.RecallError.unsupported("it was saved by a newer version of Maestro.")
        }
        if let problem = chain.problem(system: system, layout: layout, port2Count: port2Count) {
            throw ThunderboltPreset.RecallError.unsupported(problem)
        }
        guard mixers.count == 2, mixers.allSatisfy({ mixer in
            mixer.channels.count == port1Count && mixer.channels.allSatisfy(\.isInMixerRange)
                && mixer.softwareReturn.isInMixerRange && MixerChannelState.isLevelInRange(mixer.master)
                && mixer.source < 32
        }), (peakHoldMode ?? 0) <= 2, (overHoldMode ?? 0) <= 3 else {
            throw ThunderboltPreset.RecallError.unsupported("its mixer settings are not valid.")
        }
    }

    // MARK: Writes

    public enum Write: Sendable, Equatable {
        case route(ConverterRouting.Command)
        case mixer(PropertyAddress, PropertyValue)
    }

    /// Everything, in the order that keeps a mixer off every output while it
    /// is being written: the output routes with the mixer-fed ones silent, the
    /// input routes, both mixers in full, then the mixer-fed outputs.
    /// `strips` is each mixer strip's card input, port 1's then port 2's.
    public func writes(layout: ConverterRoutingLayout, port1Inputs: [Int?], port2Inputs: [Int],
                       softwareReturnPairs: Int) -> [Write] {
        let edits = chain.edits(layout)
        let outputs = layout.fullOutputCommands(edits)
        func feedsFromMixer(_ command: ConverterRouting.Command) -> Bool {
            command.payload[2] != 0 && Int(command.payload[1]) >= ConverterRouting.mixerOutBase
        }
        var writes = outputs.map { command -> Write in
            .route(feedsFromMixer(command)
                ? ConverterRouting.outputCommand(bus: Int(command.payload[0]), source: nil) : command)
        }
        writes += layout.fullInputCommands(edits).map(Write.route)
        for (index, mixer) in mixers.enumerated() {
            let base = UInt32(index + 1) << 16
            func put(_ selector: AudioPropertySelector, _ value: PropertyValue, _ id: Int = 0) {
                writes.append(.mixer(PropertyAddress(selector: selector, element: base | UInt32(id)), value))
            }
            func strip(_ state: MixerChannelState, _ id: Int) {
                put(.mixerChannelLevel, .float64(state.level), id)
                put(.mixerChannelPan, .float64(state.pan), id)
                put(.mixerChannelMute, .bool(state.isMuted), id)
                put(.mixerChannelSolo, .bool(state.isSoloed), id)
            }
            put(.mixerChannelLevel, .float64(mixer.master), 2000)
            // A Software Return pair outside the card's present width is kept
            // and not sent, as on a Symphony I/O.
            if mixer.source < softwareReturnPairs { put(.mixerSoftwareReturnID, .uint32(mixer.source)) }
            var softwareReturn = mixer.softwareReturn
            softwareReturn.pan = 0
            strip(softwareReturn, 1000)
            for (state, id) in zip(mixer.channels, port1Inputs) { if let id { strip(state, id) } }
            for (state, id) in zip(chain.port2Strips[index], port2Inputs) { strip(state, id) }
        }
        return writes + outputs.filter(feedsFromMixer).map(Write.route)
    }

    // MARK: File

    public func writeBundle(to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".maestro-\(UUID().uuidString).mst2")
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        try data.write(to: temporary.appendingPathComponent(Self.fileName), options: .atomic)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: url)
        }
    }

    /// Whether `url` is a preset saved with converters only.
    public static func isBundle(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(fileName).path)
    }

    public static func loadBundle(from url: URL) throws -> ConverterPreset {
        guard isBundle(url) else {
            throw ThunderboltPreset.RecallError.unsupported("it was not saved with converters. "
                + "Converters need a preset saved with the same converters connected.")
        }
        do {
            return try PropertyListDecoder().decode(ConverterPreset.self,
                                                    from: Data(contentsOf: url.appendingPathComponent(fileName)))
        } catch {
            throw ThunderboltPreset.RecallError.unsupported("the file could not be read.")
        }
    }
}

extension MixerChannelState {
    static func isLevelInRange(_ level: Double) -> Bool { level.isFinite && (-48...6).contains(level) }
    static func levelInRange(_ level: Double) -> Double { level.isNaN ? 0 : min(6, max(-48, level)) }
    var isInMixerRange: Bool { Self.isLevelInRange(level) && pan.isFinite && (-1...1).contains(pan) }
    var inMixerRange: MixerChannelState {
        var state = self
        state.level = Self.levelInRange(level)
        state.pan = pan.isNaN ? 0 : min(1, max(-1, pan))
        return state
    }
}
