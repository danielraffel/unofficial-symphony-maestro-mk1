import Foundation

/// The read-only port-2 converter channels in the supported mixed topology.
///
/// A Symphony I/O on port 1 keeps the normal Symphony layout. This model only
/// describes the additional converter channels carried by port 2, so its rows
/// never enter the editable channel, mixer, or routing arrays.
public struct Port2ConverterSection: Sendable, Equatable {
    public struct Channel: Sendable, Equatable {
        /// The name published by the ThunderBridge driver for this channel.
        public let name: String
        public let unitIndex: Int
        /// The 1-based Core Audio host channel number.
        public let hostChannel: Int
        /// The card meter word used by the ThunderBridge meter poll.
        public let meterWord: Int

        public init(name: String, hostChannel: Int, meterWord: Int, unitIndex: Int = 0) {
            self.name = name
            self.unitIndex = unitIndex
            self.hostChannel = hostChannel
            self.meterWord = meterWord
        }
    }

    public let units: [String]
    public let inputs: [Channel]
    public let outputs: [Channel]

    public var title: String {
        "Port 2: " + units.joined(separator: ", ")
    }

    /// Creates a section only for a counted, fully known converter chain on
    /// port 2 behind a Symphony I/O on port 1.
    public init?(system: ConverterSystem?, port1IsSymphonyIO: Bool) {
        guard port1IsSymphonyIO, let system,
              system.port2Counted,
              system.ports[0].isEmpty,
              !system.ports[1].isEmpty,
              system.ports[1].allSatisfy({ $0.kind != .unknown && $0.kind != .none }) else {
            return nil
        }

        let chain = ConverterRules.Chain(port1: [], port2: system.ports[1].map(\.kind))
        let inputMap = ConverterRules.hostMap(chain, input: true).map
        let outputMap = ConverterRules.hostMap(chain, input: false).map

        func channels(_ map: [ConverterRules.Channel?], input: Bool) -> [Channel] {
            map.enumerated().compactMap { (localHost, mapped) -> Channel? in
                guard let mapped, mapped.port == 1 else { return nil }
                guard let name = ConverterRules.channelName(
                    system.ports[1][mapped.unit].kind,
                    input: input,
                    prefix: ConverterRules.prefix(unitIndex: mapped.unit + 1),
                    n: mapped.element + 1) else { return nil }
                let hostChannel = ConverterRules.channelsPerPort + localHost + 1
                let meterWord = input
                    ? mapped.meterWord
                    : ConverterRouting.pciOutBase + hostChannel - 1
                return Channel(name: name, hostChannel: hostChannel, meterWord: meterWord,
                               unitIndex: mapped.unit)
            }
        }

        self.units = system.ports[1].map(\.modelName)
        self.inputs = channels(inputMap, input: true)
        self.outputs = channels(outputMap, input: false)
    }
}
