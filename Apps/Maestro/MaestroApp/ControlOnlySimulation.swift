import Foundation
import MaestroCore
import MaestroDevice

struct ControlOnlySimulation {
    static let argument = "--simulate-control-only"
    static let pairArgument = "--simulate-control-only-pair"
    static var isRequested: Bool { CommandLine.arguments.contains(argument) }
    let pairEnabled: Bool
    let mode: USBMode
    let cards: CardConfiguration

    let second: (mode: USBMode, cards: CardConfiguration)?

    static func request(in arguments: [String]) throws -> Self? {
        let secondMode = "--simulate-control-only-second"
        let secondCards = "--simulate-cards-second"
        guard arguments.contains(argument) else {
            if arguments.contains(secondMode) || arguments.contains(secondCards) || arguments.contains(pairArgument) { throw invalidArguments }
            return nil
        }
        func operand(_ option: String) throws -> String {
            guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count,
                  arguments.lastIndex(of: option) == index else { throw invalidArguments }
            return arguments[index + 1]
        }
        func mode(_ option: String) throws -> USBMode {
            switch try operand(option) {
            case "hd": return .proToolsHD
            case "standalone": return .standalone
            default: throw invalidArguments
            }
        }
        func cards(_ option: String, fallback: String) throws -> CardConfiguration {
            let pair = arguments.contains(option) ? try operand(option) : fallback
            let slots = pair.split(separator: ",", omittingEmptySubsequences: false)
            guard slots.count == 2, let first = UInt8(slots[0]).flatMap(IOCardType.init(rawValue:)),
                  let second = UInt8(slots[1]).flatMap(IOCardType.init(rawValue:)) else { throw invalidArguments }
            let cards = CardConfiguration(slot1: first, slot2: second)
            try cards.validate()
            return cards
        }
        if arguments.contains(secondCards) && !arguments.contains(secondMode) { throw invalidArguments }
        let second = arguments.contains(secondMode) ? try (mode(secondMode), cards(secondCards, fallback: "6,3")) : nil
        let pairEnabled = arguments.contains(pairArgument)
        if pairEnabled && second == nil { throw invalidArguments }
        return try Self(pairEnabled: pairEnabled, mode: mode(argument), cards: cards("--simulate-cards", fallback: "3,4"), second: second)
    }

    private static var invalidArguments: DeviceConnectionError {
        .transportError("Expected --simulate-control-only hd|standalone [--simulate-cards 3,4] [--simulate-control-only-second hd|standalone [--simulate-cards-second 6,3] [--simulate-control-only-pair]].")
    }
}

/// Each simulated peer binds once, just like a Mach peer. All peers see the
/// same helper and its current attachment, even after their own token expires.
actor SimulatedControlOnlyTransport: ControlOnlyPairDiscovery {
    private let helper: SimulatedControlOnlyHelper
    private var token: UInt64
    let isConnected = true
    nonisolated let initialReport: XPCHelperVersionReply

    init(_ simulation: ControlOnlySimulation) {
        helper = SimulatedControlOnlyHelper(simulation)
        initialReport = helper.initialReport
        token = initialReport.token
    }

    private init(helper: SimulatedControlOnlyHelper, token: UInt64 = 0) {
        self.helper = helper
        initialReport = helper.initialReport
        self.token = token
    }

    func requestSessions(for info: XPCHelperVersionReply, epoch: UInt64) async -> ControlOnlySelectionResult {
        guard epoch == helperEpoch, let set = info.eligiblePair else { return .refused }
        return await helper.requestPair(set)
    }

    @MainActor
    func connection(for row: ControlOnlyUnitInfo, in info: XPCHelperVersionReply, epoch: UInt64) -> ControlOnlyConnection? {
        guard epoch == helperEpoch, info.controlOnlyPairActive, info.controlOnlyUnits.contains(row),
              let details = row.session, details.state == .ready else { return nil }
        let peer = SimulatedControlOnlyTransport(helper: helper, token: details.sessionToken)
        return ControlOnlyConnection(info: info.sessionReport(row, details), transport: peer)
    }

    nonisolated func newPeer() -> SimulatedControlOnlyTransport {
        SimulatedControlOnlyTransport(helper: helper)
    }

    func helperVersionInfo() async -> XPCHelperVersionReply? {
        let report = await helper.report
        if token == 0 { token = report.token }
        return report
    }

    func selectControlOnlyUnit(registryID: UInt64) async -> Bool {
        await helper.select(registryID)
    }

    var lastWrite: USBControlRequest? { get async { await helper.lastWrite(token) } }
    var headphoneRoutes: [UInt8: UInt8] { get async { await helper.headphoneRoutes(token) } }

    func sendControlOnlyGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        try await helper.read(token, bRequest, wValue, wIndex, dataLength)
    }

    func sendControlOnlySetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        try await helper.write(token, bRequest, wValue, wIndex, data)
    }

    // Audio-mode entry points have no backing device.
    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws { throw DeviceConnectionError.notConnected }
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply { throw DeviceConnectionError.notConnected }
    func getSoftwareMeterLevels() async -> (Float, Float)? { nil }
    nonisolated func setSwReturnMute(_ muted: Bool) {}
    nonisolated func setSwReturnLevel(_ dB: Double) {}
    nonisolated func setSwReturnProcessing(_ enabled: Bool) {}
    nonisolated func resetAudioOutput() {}
    nonisolated func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {}
}

private actor SimulatedControlOnlyHelper {
    private var units: [SimulatedRegisters]
    private var current = 0
    nonisolated let initialReport: XPCHelperVersionReply
    private(set) var report: XPCHelperVersionReply

    init(_ simulation: ControlOnlySimulation) {
        var devices = [SimulatedRegisters(mode: simulation.mode, pair: simulation.cards)]
        if let second = simulation.second {
            devices.append(SimulatedRegisters(mode: second.mode, pair: second.cards, alternate: simulation.pairEnabled))
        }
        units = devices
        initialReport = Self.status(devices, index: 0, token: 1, selected: nil, pair: simulation.pairEnabled)
        report = initialReport
    }

    private static func status(_ devices: [SimulatedRegisters], index: Int, token: UInt64,
                               selected: UInt64?, pair: Bool = false, active: Bool = false) -> XPCHelperVersionReply {
        let list = devices.enumerated().map { i, device in
            ControlOnlyUnitInfo(registryID: UInt64(0x1001 + i), locationID: UInt32(0x2000 + i),
                                productID: device.mode.productID, mode: device.mode, isCurrent: i == index,
                                session: pair ? .init(state: .ready, attachment: UInt64(i + 1),
                                    sessionToken: UInt64(i + 1), identity: 0x1234 + UInt64(i), firmware: "4.5.6") : nil)
        }
        let unit = list[index]
        return XPCHelperVersionReply(version: pair ? 17 : 16, followFrontPanel: false,
            controlOnlyProductID: unit.productID, controlOnlyMode: unit.mode,
            controlOnlyIdentity: 0x1234 + UInt64(index), controlOnlyHeadphonesAndInserts: true,
            controlOnlyMainOutputFormat: true, controlOnlyMainOutputClears: true,
            controlOnlyMonitor: true, controlOnlyMeters: true, token: token, firmware: "4.5.6",
            controlOnlyUnits: list, controlOnlyCurrentRegistryID: unit.registryID,
            controlOnlySelectedRegistryID: selected, controlOnlyPairSupported: pair, controlOnlyPairActive: active)
    }

    func requestPair(_ set: [UInt64: UInt16]) -> ControlOnlySelectionResult {
        guard report.eligiblePair == set else { return .refused }
        report = Self.status(units, index: 0, token: 1, selected: nil, pair: true, active: true)
        return .accepted
    }

    func select(_ registryID: UInt64) -> Bool {
        guard !report.controlOnlyPairSupported, let index = report.controlOnlyUnits.firstIndex(where: { $0.registryID == registryID }) else { return false }
        let token = current == index ? report.token : report.token + 1
        current = index
        report = Self.status(units, index: index, token: token, selected: registryID)
        return true
    }

    private func endpoint(_ token: UInt64) throws -> Int {
        if report.controlOnlyPairActive, let i = report.controlOnlyUnits.firstIndex(where: { $0.session?.sessionToken == token }) {
            return i
        }
        guard token == report.token else { throw DeviceConnectionError.notConnected }
        return current
    }

    // The v16 picker fixtures inspect the helper's current unit even
    // through a retired peer. Pair fixtures inspect the peer's own unit.
    func lastWrite(_ token: UInt64) -> USBControlRequest? {
        guard report.controlOnlyPairActive else { return units[current].lastWrite }
        return try? units[endpoint(token)].lastWrite
    }

    func headphoneRoutes(_ token: UInt64) -> [UInt8: UInt8] {
        guard report.controlOnlyPairActive else { return units[current].headphoneRoutes }
        return (try? units[endpoint(token)].headphoneRoutes) ?? [:]
    }

    func read(_ token: UInt64, _ op: UInt8, _ value: UInt16, _ index: UInt16, _ length: UInt16) throws -> XPCPropertyReply {
        let i = try endpoint(token)
        return try units[i].read(bRequest: op, wValue: value, wIndex: index, dataLength: length)
    }

    func write(_ token: UInt64, _ op: UInt8, _ value: UInt16, _ index: UInt16, _ data: Data) throws {
        let i = try endpoint(token)
        try units[i].write(bRequest: op, wValue: value, wIndex: index, data: data)
    }
}

/// One register file per unit, initialized identically for either slot in the picker.
private struct SimulatedRegisters {
    let mode: USBMode
    private struct Register: Hashable {
        let command: SymphonyIOCommand
        let value, index: UInt16
        init(_ command: SymphonyIOCommand, _ value: UInt16 = 0, _ index: UInt16 = 0) {
            self.command = command
            self.value = value
            self.index = index
        }
    }

    private let cards: [UInt8]
    private var settings: [Register: UInt8] = [:]
    private var meterFrame = 0
    private var types: [Register: UInt8] = [:]
    private var trims: [Register: UInt8] = [:]
    private var preferences: [UInt8]
    private(set) var lastWrite: USBControlRequest?
    private(set) var headphoneRoutes: [UInt8: UInt8] = [:]

    init(mode: USBMode, pair: CardConfiguration, alternate: Bool = false) {
        self.mode = mode
        let layout = CardLayout(slot1: pair.slot1, slot2: pair.slot2)
        let inputBank = SymphonyIOMonitorDefaults.meterSourceBank1(hasAnalogInputs: pair.analogInputChannels > 0)
        let outputBank = SymphonyIOMonitorDefaults.meterSourceBank2(hasAnalogOutputs: pair.analogOutputChannels > 0)
        preferences = [inputBank.rawValue, outputBank.rawValue, 2, 1]
        if alternate {
            meterFrame = 29
            preferences = [outputBank.rawValue, inputBank.rawValue, 0, 2]
        }
        cards = [pair.slot1.rawValue, pair.slot2.rawValue]
        if mode == .proToolsHD { settings[Register(.proToolsStarSync)] = 1 }
        if mode == .proToolsHD || alternate {
            let sources = layout.headphoneSources
            let source = UInt8((alternate ? sources.last : sources.first)?.id ?? 0)
            let packed = source | (source << 4)
            if mode == .proToolsHD { settings[Register(.headphoneAssignments)] = packed }
            else { types[Register(.headphoneAssignments)] = packed } // Stored routing, read only.
        }
        settings[Register(.speakerOutputMode)] = SymphonyIOMonitorDefaults.speakerMode(analogOutputChannels: pair.analogOutputChannels).rawValue
        settings[Register(.speakerOutputVolume)] = SymphonyIOMonitorDefaults.levelAttenuationDB
        settings[Register(.speakerOutputMute)] = 0
        settings[Register(.activeSpeakerSet)] = 1
        for index: UInt16 in 0...2 {
            settings[Register(.monitorOutputDim, 0, index)] = index == 2 ? 1 : 0
            settings[Register(.monitorSumToMono, 0, index)] = 0
            if index < 2 {
                settings[Register(.headphoneVolume, 0, index)] = 24 + UInt8(index)
                settings[Register(.headphoneMute, 0, index)] = 0
            }
        }
        for (slot, card) in [pair.slot1, pair.slot2].enumerated() {
            let index = UInt16(slot)
            if card.hasOpticalPorts { settings[Register(.opticalFormat, 0, index)] = 0 }
            if card.hasSPDIFCoax {
                settings[Register(.spdifCoaxReplaceInput, 0, index)] = 0
                settings[Register(.spdifCoaxMirrorOutput, 0, index)] = 1
            }
        }
        for input in [true, false] {
            let count = input ? pair.analogInputChannels : pair.analogOutputChannels
            for channel in 0..<count {
                let index = UInt16(channel)
                let direction = USBValueEncoding.split(USBValueEncoding.channelValue(channel: index, isOutput: !input)).wValue
                let preamp = input && pair.hasMicPre && channel < 8
                let level: AnalogInputLevel = switch (preamp, channel) {
                case (true, 0): .mic
                case (true, 1): .instrument
                default: .plus4dBu
                }
                types[Register(.currentAnalogInputType, direction, index)] = UInt8(level.rawValue)
                settings[Register(.digitalReferenceLevel, direction, index)] = 2
                if input { settings[Register(.softLimit, 0, index)] = 0 }
                if preamp {
                    for command: SymphonyIOCommand in [.phaseInverse, .highPassFilter, .phantomPower, .channelGroup, .insert, .insertEnable] {
                        settings[Register(command, 0, index)] = 0
                    }
                    if channel == 0 {
                        settings[Register(.insert, 0, index)] = 1 // insert 1 assigned to mic 1
                        settings[Register(.insertEnable, 0, index)] = 1
                    }
                    settings[Register(.micGain, 0, index)] = 37
                    settings[Register(.instrumentGain, 0, index)] = 18
                }
            }
        }
    }

    mutating func read(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) throws -> XPCPropertyReply {
        if bRequest == 0x28, mode == .proToolsHD, wValue == 0, wIndex == 1, dataLength == 12 {
            return XPCPropertyReply(status: 0, data: Data([0, 1, 0x77, 0, 0, 1, 0, 0, 0, 20, 0, 0]))
        }
        guard let command = SymphonyIOCommand(rawValue: bRequest) else { throw DeviceConnectionError.notConnected }
        let key = Register(command, wValue, wIndex)
        let bytes: [UInt8]
        switch (command, wValue, wIndex) {
        case (.optionBoardType, 0, 0...1): bytes = [cards[Int(wIndex)]]
        case (.clockRateAndLock, 0, 0): bytes = [1, 0, 1, 0x77, 0] // locked at 96 kHz
        case (.getCurrentPreferenceSettings, 0, 0): bytes = preferences
        case (.tdmMeterData, 0, 0...1):
            meterFrame = (meterFrame + 1) % 1000
            bytes = (0..<32).flatMap { channel -> [UInt8] in
                let phase = Double(meterFrame + 5 * channel + Int(wIndex) * 3) * 0.13
                let level = UInt16(12000 * pow((1 + sin(phase)) / 2, 2))
                let word = level | (level >= 11980 ? 0x8000 : 0)
                return [UInt8(truncatingIfNeeded: word), UInt8(word >> 8)]
            }
        case (.analogReferenceLevel, _, _):
            let direction = wValue & 0x8000
            // As the firmware: any level's stored trim, flagged when it is the current one.
            guard let type = types[Register(.currentAnalogInputType, direction, wIndex)],
                  wValue & 0x7f00 == 0 else { throw DeviceConnectionError.notConnected }
            bytes = [wValue == direction | UInt16(type) ? 1 : 0, trims[key] ?? 0]
        default:
            guard let byte = types[key] ?? settings[key] else { throw DeviceConnectionError.notConnected }
            bytes = [byte]
        }
        guard bytes.count == dataLength else { throw DeviceConnectionError.notConnected }
        return XPCPropertyReply(status: 0, data: Data(bytes))
    }

    mutating func write(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) throws {
        guard let command = SymphonyIOCommand(rawValue: bRequest), let byte = data.first else {
            throw DeviceConnectionError.notConnected
        }
        let key = Register(command, wValue, wIndex)
        switch (command, wValue, wIndex, data.count) {
        case (.frontPanelMeterShow, 0, 0...1, 1): preferences[Int(wIndex)] = byte
        case (.overHold, 0, 0, 1): preferences[2] = byte
        case (.peakHold, 0, 0, 1): preferences[3] = byte
        case (.analogReferenceLevel, _, _, 2):
            let level = Register(.currentAnalogInputType, wValue, wIndex)
            guard types[level] != nil else { throw DeviceConnectionError.notConnected }
            types[level] = byte
            // The firmware stores byte[1] as the trim even when it is 127
            // (SymphonyIOStateData.cpp:341-358).
            trims[Register(command, wValue | UInt16(byte), wIndex)] = data[1]
        case (.audioRouting, 0, 0, 2) where mode == .proToolsHD:
            guard SymphonyIOHeadphoneRouting.Headphone.allCases.contains(where: {
                $0.destinations.left == byte || $0.destinations.right == byte
            }) else { throw DeviceConnectionError.notConnected }
            headphoneRoutes[byte] = data[1]
        case (.clearMeters, 0, 0, 1) where byte == 1: break
        default:
            guard data.count == 1, settings[key] != nil else { throw DeviceConnectionError.notConnected }
            settings[key] = byte
        }
        lastWrite = USBControlRequest(direction: .write, request: bRequest, value: wValue, index: wIndex, data: data)
    }
}
