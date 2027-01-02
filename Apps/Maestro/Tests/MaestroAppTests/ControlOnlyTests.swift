import Foundation
import Testing
import os
import Observation
import XPC
import SwiftUI
@testable import MaestroApp
import MaestroCore
@testable import MaestroDevice

struct Transfer: Equatable {
    let op: UInt8, value: UInt16, index: UInt16, bytes: [UInt8]
    init(_ op: UInt8, _ bytes: [UInt8]) { self.init(op, 0, 0, bytes) }
    init(_ op: UInt8, _ value: UInt16, _ index: UInt16, _ bytes: [UInt8]) {
        self.op = op
        self.value = value
        self.index = index
        self.bytes = bytes
    }
}

enum ControlEvent: Equatable {
    case get(Transfer)
    case set(Transfer)
}

private let initialHeadphoneRoutes = [
    Transfer(0x31, [224, 6]), Transfer(0x31, [225, 7]),
    Transfer(0x31, [226, 4]), Transfer(0x31, [227, 5])
]

private func insertWrites(_ masks: [UInt8], channel: UInt16 = 0, enabled: UInt8) -> [Transfer] {
    masks.enumerated().map { Transfer(0xc8, 0, UInt16($0.offset), [$0.element]) }
        + [Transfer(0xc9, 0, channel, [enabled])]
}

/// Models the reported settings of an 8x8 optical module plus a Mic Pre.
final class ControlFixture: XPCTransport, @unchecked Sendable {
    var token: UInt64 = 123, version: UInt64 = 8
    var fpgaFeature = true
    var fpga: [UInt16: [UInt8]] = [1: [0x73, 0, 0], 2: [0x33, 0, 0], 3: [0x32, 0, 0]]
    var versionGets: [Transfer] {
        events.compactMap { if case .get(let t) = $0, t.op == 0xa0 { t } else { nil } }
    }
    let defaults = ScratchUserDefaults(suiteName: "control-only-\(UUID().uuidString)")!
    var identity: UInt64? = 0x1234
    var listed: [ControlOnlyUnitInfo] = []
    var selectedRegistry: UInt64?
    var bankSources: [UInt8] = [1, 2]
    var pid: UInt16 = 15
    var writes: [Transfer] = []
    var events: [ControlEvent] = []
    var failRead: UInt8?, failWrite: UInt8?, failRouteDestination: UInt8?
    var cards: [UInt8] = [3, 1]
    var masks: [UInt8] = [0, 1, 0, 0, 2, 0, 0, 128]
    var returns: [UInt8] = [1, 0, 0, 0, 0, 0, 0, 0]
    var legacy: [String] = []
    var reads = 0
    var headphoneEditReads = 0
    var star: UInt8 = 1, headphones: UInt8 = 0x23
    var phase: UInt8 = 0, hpf: UInt8 = 0, outputLevel: UInt8 = 1
    var format: UInt8 = 2
    var sum: UInt8 = 0, dim: UInt8 = 0, mute: UInt8 = 0, attenuation: UInt8 = 20
    var supportsMonitor = false, supportsMeters = false
    var beforeGainReply: (@MainActor @Sendable () -> Void)?
    var didWriteControl: (@Sendable (Transfer) -> Void)?
    var beforeMeterReply: (@Sendable () async -> Void)?
    var meterBytes: Data = {
        var bytes = Data()
        for channel in 0..<32 {
            bytes.append(UInt8(channel + 1))
            bytes.append(channel == 0 ? 0x90 : 0x10)
        }
        return bytes
    }()
    var hpLevels: [UInt8] = [31, 38], hpMutes: [UInt8] = [0, 1]
    var hpDims: [UInt8] = [1, 0], hpSums: [UInt8] = [0, 1]
    var speakerSet: UInt8 = 3
    var inputTrims: [UInt16: UInt8] = [:], outputTrims: [UInt16: UInt8] = [:]
    var outputDigital: [UInt16: UInt8] = [:]
    /// The trim the firmware stores per channel and level, keyed by
    /// `typeTrimKey`. Like the firmware it keeps whatever byte[1] said, 127 included.
    var typeTrims: [UInt32: UInt8] = [:]
    static func typeTrimKey(_ value: UInt16, _ index: UInt16) -> UInt32 { UInt32(value) << 16 | UInt32(index) }
    func currentType(_ value: UInt16, _ index: UInt16) -> UInt16 {
        guard value & 0x8000 != 0 else { return UInt16(outputLevel) }
        return UInt16(index == 0 ? inputType : index == 1 ? 4 : 1)
    }
    var supportsClears = true
    var supportsFormat = true
    var supportsHeadphonesAndInserts = true
    var refuse = false, failReads = false
    var loseWriteReply = false, keepPhantomOn = false
    var phantom: UInt8 = 0, inputType: UInt8 = 3, gain: UInt8 = 37
    var updatesRate: [UInt8]?
    var clockSource: UInt8 = 2
    var externalLock: UInt8 = 1
    var clockBytes: [UInt8] = [1, 0, 1, 0x77, 0] // locked at 96 kHz
    var clock: TimeInterval = 0
    var probes = 0, slotFailures = 0
    var readOps: [UInt8] = []
    var omitGainOnce = false
    var refusalCount: UInt64 = 0
    var isConnected = true

    func helperVersionInfo() async -> XPCHelperVersionReply? {
        XPCHelperVersionReply(version: version, followFrontPanel: false,
            controlOnlyProductID: pid, controlOnlyMode: USBMode(productID: pid),
            controlOnlyIdentity: identity, controlOnlyHeadphonesAndInserts: supportsHeadphonesAndInserts,
            controlOnlyMainOutputFormat: supportsFormat, controlOnlyMainOutputClears: supportsClears,
            controlOnlyMonitor: supportsMonitor, controlOnlyMeters: supportsMeters,
            controlOnlyRefusedRequests: refusalCount, token: token, firmware: "4.5.6", refusals: refusalCount == 0 ? [:] : ["setProperty 0x53": refusalCount],
            controlOnlyUnits: listed, controlOnlyCurrentRegistryID: listed.first(where: { $0.isCurrent })?.registryID, controlOnlyFPGAVersions: fpgaFeature)
    }

    func readHeadphoneAssignmentForEdit() async throws -> XPCPropertyReply {
        headphoneEditReads += 1
        return try await sendControlOnlyGetProperty(bRequest: 0x54, wValue: 0, wIndex: 0, dataLength: 1)
    }

    func sendControlOnlyGetProperty(bRequest op: UInt8, wValue value: UInt16, wIndex index: UInt16,
                                    dataLength: UInt16) async throws -> XPCPropertyReply {
        let reply = try read(op, value: value, index: index, length: dataLength)
        if op == 0x30 { await beforeMeterReply?() }
        if op == 0xc3 { await beforeGainReply?() }
        return reply
    }

    func read(_ op: UInt8, value: UInt16, index: UInt16, length dataLength: UInt16) throws -> XPCPropertyReply {
        events.append(.get(Transfer(op, value, index, [UInt8(dataLength)])))
        if failRead == op { throw DeviceConnectionError.notConnected }
        reads += 1
        readOps.append(op)
        if op == 0xa1 && index == 0 && slotFailures > 0 {
            slotFailures -= 1
            throw DeviceConnectionError.notConnected
        }
        if omitGainOnce && op == 0xc3 { omitGainOnce = false; throw DeviceConnectionError.notConnected }
        let bytes: [UInt8]
        switch (op, value, index) {
        case (0x20, _, _) where value & 0xff != currentType(value, index) && typeTrims[Self.typeTrimKey(value, index)] != nil:
            bytes = [0, typeTrims[Self.typeTrimKey(value, index)]!]
        case (0xa0, 0, 1...3): bytes = fpga[index] ?? []
        case (0xa1, 0, 0...1): bytes = [cards[Int(index)]]
        case (0x51, 0, 0): bytes = clockBytes
        case (0x28, 0, 1): bytes = (updatesRate ?? Array(clockBytes.suffix(4))) + [externalLock, clockSource, 0, 0, 0, 20, 0, 0]
        case (0xde, 0, 0): bytes = bankSources + [2, 1]
        case (0x30, 0, 0...1): bytes = Array(meterBytes)
        case (0x23, 0, 0...1): bytes = [hpLevels[Int(index)]]
        case (0x24, 0, 0...1): bytes = [hpMutes[Int(index)]]
        case (0xe7, 0, 0...1): bytes = [hpDims[Int(index)]]
        case (0xe8, 0, 0...1): bytes = [hpSums[Int(index)]]
        case (0xe9, 0, 0): bytes = [speakerSet]
        case (0x25, 0, 0): bytes = [format]
        case (0xe8, 0, 2): bytes = [sum]
        case (0xe7, 0, 2): bytes = [dim]
        case (0x27, 0, 0): bytes = [mute]
        case (0x26, 0, 0): bytes = [attenuation]
        case (0x53, 0, 0): bytes = [star]
        case (0x54, 0, 0): bytes = [headphones]
        case (0x60, 0x8000, 0): bytes = [inputType]
        case (0x60, 0x8000, 1): bytes = [4]
        case (0x60, 0x8000, 2..<8): bytes = [1]
        case (0x60, 0, 0..<8): bytes = [outputLevel]
        case (0x20, 0x8001, 2..<8): bytes = [1, inputTrims[index] ?? 0xf7]
        case (0x20, 1...2, 0..<8): bytes = [1, outputTrims[index] ?? 0xf7]
        case (0x21, 0x8000, 2..<8): bytes = [3]
        case (0x21, 0, 0..<8): bytes = [outputDigital[index] ?? 3]
        case (0x20, _, _): bytes = [0, 0] // a level's stored trim, never set
        case (0x22, 0, 0..<8): bytes = [2]
        case (0x34, 0, 0...1): bytes = [1]
        case (0x35, 0, 0...1), (0x36, 0, 0...1): bytes = [2]
        case (0x60, _, 8..<16), (0x21, _, 8..<16), (0x22, _, 8..<16): bytes = [1]
        case (0xc3, 0, 0), (0xc4, 0, 0...1): bytes = [gain]
        case (0xc5, 0, 0...1): bytes = [phase]
        case (0xca, 0, 0...1): bytes = [hpf]
        case (0xc6, 0, 0): bytes = [phantom]
        case (0xc7, 0, 0...1): bytes = [2]
        case (0xc8, 0, 0..<8): bytes = [masks[Int(index)]]
        case (0xc9, 0, 0..<8): bytes = [returns[Int(index)]]
        default: bytes = []
        }
        return XPCPropertyReply(status: !failReads && bytes.count == dataLength ? 0 : -1, data: Data(bytes))
    }

    func sendControlOnlySetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) throws {
        writes.append(Transfer(bRequest, wValue, wIndex, Array(data)))
        events.append(.set(Transfer(bRequest, wValue, wIndex, Array(data))))
        if refuse || failWrite == bRequest || (bRequest == 0x31 && failRouteDestination == data.first) {
            refusalCount += 1
            throw DeviceConnectionError.notConnected
        }
        if bRequest == 0x20, data.count == 2 {
            typeTrims[Self.typeTrimKey(wValue | UInt16(data[0]), wIndex)] = data[1]
        }
        if bRequest == 0x20, data.count == 2, data[1] != 127 {
            if wValue == 0x8000 { inputTrims[wIndex] = data[1] }
            else { outputTrims[wIndex] = data[1] }
        }
        if bRequest == 0x10 { bankSources[Int(wIndex)] = data[0] }
        if bRequest == 0x26 { attenuation = data[0] }
        if bRequest == 0x23 { hpLevels[Int(wIndex)] = data[0] }
        if bRequest == 0x24 { hpMutes[Int(wIndex)] = data[0] }
        if bRequest == 0xe7 && wIndex < 2 { hpDims[Int(wIndex)] = data[0] }
        if bRequest == 0xe8 && wIndex < 2 { hpSums[Int(wIndex)] = data[0] }
        if bRequest == 0xe9 { speakerSet = data[0] }
        if bRequest == 0x25 { format = data[0] }
        if bRequest == 0xe8 && wIndex == 2 { sum = data[0] }
        if bRequest == 0xe7 && wIndex == 2 { dim = data[0] }
        if bRequest == 0x27 { mute = data[0] }
        if bRequest == 0x54 { headphones = data[0] }
        if bRequest == 0xc8 { masks[Int(wIndex)] = data[0] }
        if bRequest == 0xc9 { returns[Int(wIndex)] = data[0] }
        if bRequest == 0x53 { star = data[0] }
        if bRequest == 0xc6 && !keepPhantomOn { phantom = data[0] }
        if bRequest == 0x20 && wValue == 0x8000 && wIndex == 0 { inputType = data[0] }
        didWriteControl?(Transfer(bRequest, wValue, wIndex, Array(data)))
        if loseWriteReply { throw DeviceConnectionError.transportError("timeout") }
    }

    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        legacy.append("set")
    }
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        legacy.append("get")
        throw DeviceConnectionError.notConnected
    }
    func getSoftwareMeterLevels() async -> (Float, Float)? { nil }
    func setSwReturnMute(_ muted: Bool) { legacy.append("mute") }
    func setSwReturnLevel(_ dB: Double) { legacy.append("level") }
    func setSwReturnProcessing(_ enabled: Bool) { legacy.append("processing") }
    func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32) async -> Bool {
        legacy.append("protected pairs")
        return false
    }
    func holdUnlockForRestore(_ enabled: Bool) async -> Bool { legacy.append("hold"); return false }
    func setMonitorOutput(_ output: UInt64, attenuation: UInt64, muted: Bool) async -> Bool {
        legacy.append("volume keys")
        return false
    }
    func resetAudioOutput() { legacy.append("reset") }
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) { legacy.append("mixer") }
}

extension StandardDefaultsSuites {
@MainActor
@Suite("Control-only Symphony I/O", .serialized)
struct ControlOnlyTests {
    private func launch(_ fixture: ControlFixture, transport: (any XPCTransport)? = nil) async -> AppState {
        let state = AppState(defaults: fixture.defaults)
        state.launchDiscoveryOperation = { [] }
        state.controlOnlyNow = { fixture.clock }
        state.controlOnlyDiscovery = { true }
        state.controlOnlyTransport = { fixture.probes += 1; return transport ?? fixture }
        state.launchDiscoveryPending = true
        await state.completeLaunchDiscovery()
        await state.initializeHardwareIfNeeded()
        await state.syncSavedStateToHardware()
        return state
    }

    // An anonymous local peer exercises the shipping XPC encoder and token binding.
    // Only requests that carry the negotiated attachment token reach the fixture.
    private func monitorPeer(_ fixture: ControlFixture) -> (xpc_connection_t, MachXPCTransport) {
        let queue = DispatchQueue(label: "MaestroTests.monitor-peer")
        let listener = xpc_connection_create(nil, .main)
        xpc_connection_set_event_handler(listener) { peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            xpc_connection_set_target_queue(peer, .main)
            xpc_connection_set_event_handler(peer) { message in
                guard xpc_get_type(message) == XPC_TYPE_DICTIONARY,
                      let sender = xpc_dictionary_get_remote_connection(message),
                      let reply = xpc_dictionary_create_reply(message),
                      let name = xpc_dictionary_get_string(message, "command") else { return }
                defer { xpc_connection_send_message(sender, reply) }
                let command = String(cString: name)
                if command == "helperVersion" {
                    xpc_dictionary_set_uint64(reply, "helperVersion", fixture.version >= 17 ? fixture.version : (fixture.listed.isEmpty ? 13 : 16))
                    if fixture.fpgaFeature { xpc_dictionary_set_bool(reply, "controlOnlyFPGAVersions", true) }
                    if !fixture.listed.isEmpty {
                        let units = xpc_array_create(nil, 0)
                        for item in fixture.listed {
                            let entry = xpc_dictionary_create(nil, nil, 0)
                            xpc_dictionary_set_uint64(entry, "registryID", item.registryID)
                            xpc_dictionary_set_uint64(entry, "productID", UInt64(item.productID))
                            xpc_dictionary_set_uint64(entry, "locationID", UInt64(item.locationID))
                            xpc_dictionary_set_string(entry, "mode", item.mode == .standalone ? "standalone" : "proToolsHD")
                            xpc_dictionary_set_bool(entry, "current", item.isCurrent)
                            if item.isCurrent { xpc_dictionary_set_uint64(reply, "controlOnlyCurrentRegistryID", item.registryID) }
                            xpc_array_append_value(units, entry)
                        }
                        xpc_dictionary_set_value(reply, "controlOnlyUnits", units)
                        if let selected = fixture.selectedRegistry {
                            xpc_dictionary_set_uint64(reply, "controlOnlySelectedRegistryID", selected)
                        }
                    }
                    xpc_dictionary_set_uint64(reply, "controlOnlyProductID", UInt64(fixture.pid))
                    xpc_dictionary_set_string(reply, "controlOnlyMode", fixture.pid == 15 ? "proToolsHD" : "standalone")
                    xpc_dictionary_set_uint64(reply, "controlOnlyToken", fixture.token)
                    xpc_dictionary_set_bool(reply, "controlOnlyMonitor", true)
                    xpc_dictionary_set_bool(reply, "controlOnlyMainOutputFormat", true)
                    return
                }
                if command == "selectControlOnlyUnit" {
                    let id = xpc_dictionary_get_uint64(message, "registryID")
                    let known = fixture.listed.contains { $0.registryID == id }
                    if known { fixture.selectedRegistry = id }
                    xpc_dictionary_set_int64(reply, "status", known ? 0 : -1)
                    return
                }
                guard xpc_dictionary_get_bool(message, "controlOnly"),
                      xpc_dictionary_get_uint64(message, "controlOnlyToken") == fixture.token else {
                    Issue.record("Missing control-only flag or wrong attachment token on \(command)")
                    xpc_dictionary_set_int64(reply, "status", -1)
                    return
                }
                let op = UInt8(xpc_dictionary_get_uint64(message, "bRequest"))
                let value = UInt16(xpc_dictionary_get_uint64(message, "wValue"))
                let index = UInt16(xpc_dictionary_get_uint64(message, "wIndex"))
                do {
                    if command == "getProperty" {
                        let length = UInt16(xpc_dictionary_get_uint64(message, "dataLength"))
                        let read = try fixture.read(op, value: value, index: index, length: length)
                        xpc_dictionary_set_int64(reply, "status", read.status)
                        read.data.withUnsafeBytes { xpc_dictionary_set_data(reply, "data", $0.baseAddress, $0.count) }
                    } else {
                        var count = 0
                        guard command == "setProperty", let bytes = xpc_dictionary_get_data(message, "data", &count) else {
                            Issue.record("Unexpected helper command \(command)")
                            xpc_dictionary_set_int64(reply, "status", -1)
                            return
                        }
                        try fixture.sendControlOnlySetProperty(bRequest: op, wValue: value, wIndex: index,
                                                               data: Data(bytes: bytes, count: count))
                    }
                } catch { xpc_dictionary_set_int64(reply, "status", -1) }
            }
            xpc_connection_resume(peer)
        }
        xpc_connection_resume(listener)
        let client = xpc_connection_create_from_endpoint(xpc_endpoint_create(listener))
        return (listener, MachXPCTransport(connection: client, queue: queue))
    }

    @Test func toolbarAndOutputShareMonitorEditsOnTheWire() async throws {
        for pid: UInt16 in [14, 15] {
            let fixture = ControlFixture()
            fixture.pid = pid
            fixture.token = 0x1234_5678_0000 + UInt64(pid)
            let (listener, transport) = monitorPeer(fixture)
            defer { xpc_connection_cancel(listener) }
            let state = await launch(fixture, transport: transport)
            let toolbar = ControlOnlyKnobEdit()
            let outputPage = ControlOnlyKnobEdit()
            let cases: [(KeyboardVolumeOutput, UInt8, UInt8, UInt16)] = [
                (.speakers, 0x26, 0x27, 0), (.headphone1, 0x23, 0x24, 0), (.headphone2, 0x23, 0x24, 1)
            ]
            for (output, levelOp, muteOp, index) in cases {
                let page = try #require(ControlOnlyPage(state))
                let level = try #require(output.levelSelector)
                let mute = try #require(output.muteSelector)
                #expect(page.toolbarOutputs.contains(output))
                for (editor, other, attenuation) in [(toolbar, outputPage, UInt8(43)), (outputPage, toolbar, UInt8(64))] {
                    fixture.events = []
                    editor.begin(level, page: page)
                    let knob = editor.binding(level, page: page)
                    // The other surface may still hold the snapshot from before the last drag.
                    let firstSample: UInt8 = editor === toolbar ? 30 : try #require(page.reading(level))
                    knob.wrappedValue = -Double(firstSample)
                    knob.wrappedValue = -Double(attenuation)
                    knob.wrappedValue = -Double(attenuation)
                    #expect(other.binding(level, page: page).wrappedValue == -Double(attenuation))
                    #expect(!fixture.events.contains(.get(Transfer(levelOp, 0, index, [1]))))
                    await editor.end()?.value
                    #expect(fixture.events == [.set(Transfer(levelOp, 0, index, [attenuation])),
                                               .get(Transfer(levelOp, 0, index, [1]))])
                    #expect(ControlOnlyPage(state)?.reading(level) == attenuation)
                }
                let atFloor = try #require(ControlOnlyPage(state))
                fixture.writes = []
                #expect(atFloor.monitorMuted(mute, level: level))
                await atFloor.toggleToolbarMute(output)?.value
                #expect(fixture.writes.isEmpty)

                let raised = try #require(ControlOnlyPage(state))
                toolbar.begin(level, page: raised)
                toolbar.binding(level, page: raised).wrappedValue = -37
                await toolbar.end()?.value
                let beforeMute = try #require(ControlOnlyPage(state))
                let next: UInt8 = beforeMute.monitorMuted(mute, level: level) ? 0 : 1
                fixture.writes = []
                await beforeMute.toggleToolbarMute(output)?.value
                #expect(fixture.writes == [Transfer(muteOp, 0, index, [next])])
                #expect(ControlOnlyPage(state)?.reading(mute) == next)
            }
        }
    }

    @Test func statusAndToolbarUseOnlyExistingConnectionReads() async throws {
        for pid: UInt16 in [14, 15] {
            let fixture = ControlFixture()
            fixture.pid = pid
            fixture.supportsMonitor = true
            let state = await launch(fixture)
            let unit = try #require(state.controlOnly)
            #expect(!state.controlOnlyUnitPickerVisible)
            let connectTrace = fixture.events
            func status() -> StatusBarClock {
                StatusBarClock(state: state, observedRate: 44_100, observedSource: "Internal", observedLock: false)
            }
            #expect(status().locked == nil && status().rateText == "96 kHz")
            #expect(status().source == (pid == 15 ? "Pro Tools" : nil))
            #expect(state.endpointStatusMessage == "Connected via USB")
            let views = VStack { StatusBarView(); MonitorToolbarView() }.environment(state)
            let (window, host) = offscreenWindow(views, width: 1000, height: 120)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            #expect(fixture.events == connectTrace)
            #expect(fixture.readOps.filter { $0 == 0x51 }.count == 1 && !fixture.readOps.contains(0x50))
            fixture.clockBytes = [0, 0, 0, 0xbb, 0x80]
            await state.refreshControlOnlySettings(unit)
            #expect(status().locked == nil && status().rateText == "48 kHz")
            fixture.failRead = 0x51
            await state.refreshControlOnlySettings(unit)
            #expect(status().locked == nil && status().rateText == "—")
        }
    }

    @Test func monitorEditsUseReportedRegistersInBothModes() async throws {
        for pid: UInt16 in [14, 15] {
            let fixture = ControlFixture()
            fixture.pid = pid
            fixture.supportsMonitor = true
            fixture.format = 10
            let state = await launch(fixture)
            let unit = try #require(state.controlOnly)
            #expect(fixture.writes == (pid == 15 ? initialHeadphoneRoutes : []))
            let cases: [(AudioPropertySelector, UInt8, UInt8, UInt16, UInt8)] = [
                (.outputLevel, 20, 0x26, 0, 47), (.outputMute, 0, 0x27, 0, 1),
                (.outputDim, 0, 0xe7, 2, 1), (.outputSumToMono, 0, 0xe8, 2, 1),
                (.headphone1Level, 31, 0x23, 0, 29), (.headphone2Level, 38, 0x23, 1, 22),
                (.headphone1Mute, 0, 0x24, 0, 1), (.headphone2Mute, 1, 0x24, 1, 0),
                (.headphone1Dim, 1, 0xe7, 0, 0), (.headphone2Dim, 0, 0xe7, 1, 1),
                (.headphone1SumToMono, 0, 0xe8, 0, 1), (.headphone2SumToMono, 1, 0xe8, 1, 0),
                (.activeSpeakerSet, 3, 0xe9, 0, 4)
            ]
            for (selector, initial, op, index, new) in cases {
                let page = try #require(ControlOnlyPage(state))
                let row = try #require(page.settings[ControlOnlyMonitor.key(selector)])
                #expect(row.value == initial && fixture.events.contains(.get(Transfer(op, 0, index, [1]))))
                fixture.writes = []
                await state.editControlOnly(row, to: new, on: unit)
                #expect(fixture.writes == [Transfer(op, 0, index, [new])])
                #expect(ControlOnlyPage(state)?.reading(selector) == new)
            }
            #expect(fixture.legacy.isEmpty)
            fixture.hpLevels = [64, 64]
            fixture.hpMutes = [0, 0]
            await state.refreshControlOnlySettings(unit)
            for (mute, level): (AudioPropertySelector, AudioPropertySelector) in
                [(.headphone1Mute, .headphone1Level), (.headphone2Mute, .headphone2Level)] {
                let page = try #require(ControlOnlyPage(state))
                #expect(page.monitorMuted(mute, level: level))
                let row = try #require(page.settings[.monitor(mute)])
                fixture.writes = []
                await state.editControlOnly(row, to: 1, on: unit)
                #expect(fixture.writes.isEmpty)
            }
            fixture.failWrite = 0xe9
            let selection = try #require(ControlOnlyPage(state)?.settings[.monitor(.activeSpeakerSet)])
            await state.editControlOnly(selection, to: 1, on: unit)
            #expect(ControlOnlyPage(state)?.reading(.activeSpeakerSet) == 4)
        }
    }

    @Test func monitorFormatsGateSpeakerButKeepHeadphones() async throws {
        let fixture = ControlFixture()
        fixture.supportsMonitor = true
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        for format: UInt8 in [0, 2, 6, 8, 9, 10] {
            fixture.format = format
            await state.refreshControlOnlySettings(unit)
            #expect(ControlOnlyPage(state)?.speakerControlsEnabled == (format != 0))
            for (selector, value, allowed): (AudioPropertySelector, UInt8, Bool) in [
                (.outputLevel, 30, format != 0), (.outputMute, 1, format != 0), (.outputDim, 1, format != 0),
                (.outputSumToMono, 1, [2, 9, 10].contains(format)), (.activeSpeakerSet, 2, [9, 10].contains(format)),
                (.activeSpeakerSet, 4, format == 10), (.headphone1Level, 23, true), (.headphone2Dim, 1, true)
            ] {
                let row = try #require(ControlOnlyPage(state)?.settings[ControlOnlyMonitor.key(selector)])
                fixture.writes = []
                await state.editControlOnly(row, to: value, on: unit)
                #expect((fixture.writes.count == 1) == allowed)
            }
        }
        fixture.cards = [4, 0] // 16 analog in, only digital out
        await state.refreshControlOnlySettings(unit)
        let page = try #require(ControlOnlyPage(state))
        #expect(page.toolbarOutputs == [.headphone1, .headphone2])
        #expect(page.layout?.analogOutputStripCount == 0 && page.reading(.outputLevel) == nil)
        #expect(page.reading(.headphone1Level) != nil && page.reading(.headphone2Level) != nil)
    }

    @Test func busyTrimDragResumesAndCoalesces() async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        let strip = try #require(page.strips(for: .input).first { $0.id == 2 })
        let edit = ControlOnlyKnobEdit()
        let binding = edit.binding(.trim, strip: strip)
        fixture.events = []
        state.controlOnlyBusy = true
        edit.begin(.trim, strip: strip)
        binding.wrappedValue = -0.8
        #expect(abs(binding.wrappedValue + 0.8) < 0.001 && fixture.events.isEmpty)
        state.controlOnlyBusy = false
        binding.wrappedValue = -0.7
        try await Task.sleep(for: .milliseconds(30))
        binding.wrappedValue = -0.6
        binding.wrappedValue = -0.5
        await edit.end()?.value
        #expect(fixture.events == [.get(Transfer(0x60, 0x8000, 2, [1])),
                                   .set(Transfer(0x20, 0x8000, 2, [1, 249])),
                                   .set(Transfer(0x20, 0x8000, 2, [1, 251])),
                                   .get(Transfer(0x20, 0x8001, 2, [2]))])
    }

    @Test(arguments: [true, false])
    func releasedTrimSurvivesBusyRefresh(releaseWhileBusy: Bool) async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        let strip = try #require(page.strips(for: .input).first { $0.id == 2 })
        let edit = ControlOnlyKnobEdit()
        let binding = edit.binding(.trim, strip: strip)
        fixture.events = []
        state.controlOnlyBusy = true
        edit.begin(.trim, strip: strip)
        binding.wrappedValue = -0.8
        binding.wrappedValue = -0.5
        if !releaseWhileBusy { state.controlOnlyBusy = false }
        let finish = edit.end()
        #expect(fixture.events.isEmpty)
        if releaseWhileBusy {
            await Task.yield()
            #expect(abs(binding.wrappedValue + 0.5) < 0.001)
            await state.refreshControlOnlySettings(page.unit, recallAtConnect: false)
        }
        state.controlOnlyBusy = false
        await finish?.value
        #expect(fixture.events.filter { if case .set = $0 { true } else { false } }.count == 1)
        #expect(Array(fixture.events.suffix(3)) == [.get(Transfer(0x60, 0x8000, 2, [1])),
                                   .set(Transfer(0x20, 0x8000, 2, [1, 251])),
                                   .get(Transfer(0x20, 0x8001, 2, [2]))])
    }

    enum PendingTrimChange: CaseIterable { case laterEdit, newerDrag, sleep, disconnect, missingRow }

    @Test(arguments: PendingTrimChange.allCases)
    func laterControlEditSupersedesReleasedTrim(_ change: PendingTrimChange) async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        let strip = try #require(page.strips(for: .input).first { $0.id == 2 })
        let row = try #require(strip[.trim])
        let edit = ControlOnlyKnobEdit()
        state.controlOnlyBusy = true
        edit.begin(.trim, strip: strip)
        edit.binding(.trim, strip: strip).wrappedValue = -0.5
        let finish = edit.end()
        await Task.yield()
        switch change {
        case .laterEdit:
            state.controlOnlyBusy = false
            await state.editControlOnly(row, to: 248, on: page.unit)
        case .newerDrag:
            let next = ControlOnlyKnobEdit()
            next.begin(.trim, strip: strip)
            next.binding(.trim, strip: strip).wrappedValue = -0.8
            let newer = next.end()
            state.controlOnlyBusy = false
            await newer?.value
        case .sleep:
            state.suspendTwoUnitReplay()
        case .disconnect:
            state.device = nil
        case .missingRow:
            state.controlOnlyRows.removeAll { $0.key == row.key }
            state.controlOnlyBusy = false
        }
        await finish?.value
        let latest: UInt8? = (change == .laterEdit || change == .newerDrag) ? 248 : nil
        #expect(fixture.inputTrims[2] == latest)
        #expect(!fixture.writes.contains(Transfer(0x20, 0x8000, 2, [1, 251])))
    }

    @Test func sleepClearsMeasuredRateUntilRevalidated() async throws {
        let fixture = ControlFixture()
        fixture.version = 14
        fixture.updatesRate = [0, 0, 0xbb, 0x80]
        let state = await launch(fixture)
        try #require(state.controlOnlyMeasuredRate == 48000)
        state.suspendTwoUnitReplay()
        #expect(state.controlOnlyMeasuredRate == nil)
    }

    @Test func hdMeasuredRateAndClockEvidence() async throws {
        let fixture = ControlFixture()
        fixture.version = 14
        fixture.updatesRate = [0, 0, 0xbb, 0x80]
        let state = await launch(fixture)
        #expect(state.controlOnlyMeasuredRate == 48000)
        let report = state.diagnosticsText
        for item in ["0x28: source 2, external lock 1, measured 48000 Hz",
                     "unit reported at connect:", "last set in Maestro:"] {
            #expect(report.contains(item))
        }
        #expect(!report.contains("0x51"))
    }

    /// The original never sent 0x51, and a real unit in Pro Tools HD mode stopped
    /// answering everything at that request. 0x28 carries the same clock.
    @Test func hdClockUsesOnlyTheOriginalsRequest() async throws {
        let fixture = ControlFixture()
        fixture.version = 17
        fixture.supportsMeters = true
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        state.usbMeterWindowVisible = { true }
        for area in NavigationArea.visible(forControlOnly: true) {
            state.selectedArea = area
            let count = fixture.readOps.filter { $0 == 0x28 }.count
            fixture.clock += 10
            await state.pollControlOnlyPresence()
            #expect(fixture.readOps.filter { $0 == 0x28 }.count == count + 1)
        }
        await state.refreshControlOnlySettings(unit)
        #expect(state.controlOnlyMeasuredRate == 96000)
        #expect(!fixture.events.contains(.get(Transfer(0x51, [5]))) && !fixture.readOps.contains(0x51))
    }

    /// The original's request in Standalone too, once the helper allows it.
    @Test(arguments: [UInt64(17), 18]) func standaloneClockRequest(version: UInt64) async throws {
        let fixture = ControlFixture()
        fixture.pid = 14
        fixture.version = version
        fixture.clockSource = 1 // Internal: locked without an external clock
        fixture.externalLock = 0
        let state = await launch(fixture)
        #expect(fixture.readOps.contains(0x28) == (version >= 18) && fixture.readOps.contains(0x51) == (version < 18))
        #expect(state.controlOnlyMeasuredRate == 96000)
        #expect(state.controlOnlyClock?.locked == (version >= 18 ? true : nil))
        #expect(state.diagnosticsText.contains("0x28: ") == (version >= 18))
    }

    /// A unit that goes silent says so everywhere and recovers by itself.
    @Test func notAnsweringIsShownAndClears() async throws {
        let fixture = ControlFixture()
        fixture.version = 18
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly), session = state.controlOnlySession
        state.usbMeterWindowVisible = { true }
        #expect(session.requestHealth === unit.requestHealth && state.controlOnlyNotAnswering == nil)
        let now = ProcessInfo.processInfo.systemUptime
        unit.requestHealth.finish(opcode: 0x28, started: now, success: false, error: "timeout", at: now)
        unit.requestHealth.finish(opcode: 0x30, started: now, success: false, error: "timeout", at: now + 6)
        state.usbMeterWindowVisible = { false }
        state.updateControlOnlyHealth()
        #expect(state.controlOnlyNotAnswering == nil)
        state.usbMeterWindowVisible = { true }
        state.updateControlOnlyHealth()
        #expect(state.controlOnlyNotAnswering == "Symphony")
        #expect(state.endpointStatusMessage == "Switch the Symphony off and on")
        #expect(state.diagnosticsText.contains("Not answering entered: first failed opcode 0x28"))
        #expect(state.diagnosticsText.contains("now (ongoing)"))
        await state.refreshControlOnlySettings(unit)
        state.updateControlOnlyHealth()
        #expect(state.controlOnlyNotAnswering == nil && state.endpointStatusMessage == "Connected via USB")
        #expect(state.diagnosticsText.contains("Not answering cleared"))
    }

    @Test func versionsFollowSettingsOncePerAttachment() async throws {
        let fixture = ControlFixture()
        fixture.version = 18
        fixture.identity = 0xFE00000000ABCD12
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        let expected = [Transfer(0xa0, 0, 1, [3]), Transfer(0xa0, 0, 2, [3])]
        #expect(fixture.versionGets == expected)
        #expect(Array(fixture.events.suffix(6)) == initialHeadphoneRoutes.map(ControlEvent.set) + expected.map(ControlEvent.get))
        #expect(page.clockSource == "Pro Tools")
        #expect(page.infoText == """
        Audio Interface Mode: Pro Tools HD
        Hardware ID: ABCD12
        Firmware: 4.5.6
        FPGA Version: v73
        IOBoard 1: 8x8 OPT (detected), Version: v33
        IOBoard 2: 8MicPre (detected)
        """)
        let fields = try #require(URLComponents(url: state.reportBugURL, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(fields.first { $0.name == "hardware" }?.value == "Symphony I/O: slot 1 8x8 OPT, slot 2 8MicPre")
        #expect(fields.first { $0.name == "doing" }?.value == "Sample rate 96 kHz. DAW: ")
        #expect(!state.reportBugURL.absoluteString.lowercased().contains("abcd12"))
        #expect(!state.controlOnlyDiagnostics!.lowercased().contains("abcd12"))
        fixture.clockSource = 0
        state.usbMeterWindowVisible = { true }
        for area in [NavigationArea.deviceSettings, .input, .deviceSettings] {
            state.selectedArea = area
            fixture.clock += 11
            await state.pollControlOnlyPresence()
            #expect(ControlOnlyPage(state)?.infoText == page.infoText)
        }
        #expect(page.clockSource == nil)
        await state.reconnectHardware()
        #expect(fixture.versionGets == expected)
        fixture.token += 1
        fixture.pid = 8
        fixture.cards = [3, 3]
        fixture.fpga[1] = [0x74, 0, 0]
        await state.pollControlOnlyPresence()
        let standalone = try #require(ControlOnlyPage(state))
        #expect(standalone.clockSource == nil && standalone.settings[.loopSync] == nil)
        #expect(standalone.infoText.contains("FPGA Version: v74"))
        #expect(standalone.infoText.contains("IOBoard 2: 8x8 OPT (detected), Version: v32"))
        #expect(fixture.versionGets == expected + expected + [Transfer(0xa0, 0, 3, [3])])
        #expect(fixture.legacy.isEmpty)
    }

    @Test func helperMustAdvertiseVersionReads() async throws {
        for (version, feature) in [(17, true), (18, false), (18, true)] {
            let fixture = ControlFixture()
            fixture.version = UInt64(version)
            fixture.fpgaFeature = feature
            let (listener, transport) = monitorPeer(fixture)
            defer { xpc_connection_cancel(listener) }
            let state = await launch(fixture, transport: transport)
            let page = try #require(ControlOnlyPage(state))
            let enabled = version == 18 && feature
            #expect(fixture.versionGets.count == (enabled ? 2 : 0))
            #expect(page.infoText.contains("FPGA Version") == enabled)
            #expect(!page.infoText.contains("Unknown"))
        }
    }

    @Test func failedVersionsNeverRetryOrBlockOtherRows() async throws {
        let fixture = ControlFixture()
        fixture.version = 18
        fixture.slotFailures = 1
        fixture.fpga[1] = [0x73] // short
        fixture.identity = nil
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        #expect(fixture.versionGets.isEmpty && state.controlOnlyRetryDelay > 0)
        #expect(!page.infoText.contains("IOBoard 1"))
        await state.refreshControlOnlySettings(page.unit)
        #expect(!page.infoText.contains("Hardware ID") && !page.infoText.contains("FPGA Version"))
        #expect(page.infoText.contains("Version: v33"))
        #expect(state.controlOnlyRetryAt == .infinity && state.controlOnlyRetryDelay == 0)
        await state.refreshControlOnlySettings(page.unit)
        #expect(fixture.versionGets.count == 2)
        fixture.token += 1
        fixture.failRead = 0xa0
        await state.pollControlOnlyPresence()
        let replacement = try #require(ControlOnlyPage(state))
        #expect(!replacement.infoText.contains("Version") && !replacement.infoText.contains("Unknown"))
        #expect(replacement.infoText.contains("Firmware: 4.5.6") && replacement.infoText.contains("IOBoard 1"))
        #expect(fixture.versionGets.count == 4 && state.controlOnlyRetryAt == .infinity)
    }

    @Test func deviceSettingsHidesHeadingsWithNoRows() async throws {
        let fixture = ControlFixture()
        fixture.version = 17
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        #expect(DeviceSettingsView.showsClock(page) && DeviceSettingsView.showsFrontPanel(page))
        #expect(DeviceSettingsView.showsClock(nil) && DeviceSettingsView.showsFrontPanel(nil))
        fixture.failReads = true
        await state.refreshControlOnlySettings(page.unit)
        await state.refreshControlOnlyFrontPanel(page.unit)
        let silent = try #require(ControlOnlyPage(state))
        #expect(!DeviceSettingsView.showsClock(silent) && !DeviceSettingsView.showsFrontPanel(silent))
    }

    @Test func arrowKeysFollowTheSidebar() async throws {
        let state = await launch(ControlFixture())
        try #require(state.isControlOnlyUnit)
        let pages = NavigationArea.visible(forControlOnly: true)
        state.selectedArea = pages[0]
        #expect(SidebarFocus.moveSelection(in: state, down: false) && state.selectedArea == pages[0])
        for page in pages.dropFirst() {
            #expect(SidebarFocus.moveSelection(in: state, down: true) && state.selectedArea == page)
        }
        #expect(SidebarFocus.moveSelection(in: state, down: true) && state.selectedArea == pages.last)
        for page in pages.reversed().dropFirst() {
            #expect(SidebarFocus.moveSelection(in: state, down: false) && state.selectedArea == page)
        }
    }

    @Test func controlMeterFallUsesElapsedTime() async throws {
        let fixture = ControlFixture()
        fixture.supportsMeters = true
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        let poll = try #require(state.controlOnlyMeterPoll)
        state.selectedArea = .input
        state.usbMeterWindowVisible = { true }
        fixture.clock = 3
        await poll.tick(state, unit: unit, area: .input)
        await poll.tick(state, unit: unit, area: .input)
        let peak = try #require(state.inputMeterLevels.first)
        fixture.meterBytes = Data(count: 64)
        for (time, fall) in [(3.05, 4.0), (3.15, 12.0), (4.15, 32.0)] {
            fixture.clock = time
            await poll.tick(state, unit: unit, area: .input)
            #expect(abs(state.inputMeterLevels[0] - (peak - fall)) < 0.001)
        }
        #expect(ControlOnlyMeterPoll.interval == .milliseconds(50))
    }

    @Test func levelDragCoalescesAndReadsOnceAtRelease() async throws {
        let fixture = ControlFixture()
        fixture.supportsMonitor = true
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        let gesture = try #require(ControlOnlyLevelGesture(page: page, selector: .headphone2Level))
        fixture.events = []
        for sample: UInt8 in [31, 27, 27, 24] { gesture.send(sample) }
        await gesture.finish()
        #expect(fixture.events == [.set(Transfer(0x23, 0, 1, [24])), .get(Transfer(0x23, 0, 1, [1]))])
        #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == 24)
        let updated = try #require(ControlOnlyPage(state))
        let second = try #require(ControlOnlyLevelGesture(page: updated, selector: .headphone2Level))
        fixture.failWrite = 0x23
        fixture.events = []
        second.send(13)
        second.send(12)
        await second.finish()
        #expect(fixture.events == [.set(Transfer(0x23, 0, 1, [12])), .get(Transfer(0x23, 0, 1, [1]))])
        #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == 24)
        fixture.failWrite = nil
        fixture.loseWriteReply = true
        let lastPage = try #require(ControlOnlyPage(state))
        let landed = try #require(ControlOnlyLevelGesture(page: lastPage, selector: .headphone2Level))
        landed.send(35)
        await landed.finish()
        #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == 35)

    }

    @Test func stripKnobsSendDuringDragAndKeepDraftUntilReadback() async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        for (area, channel, field, samples) in [
            (NavigationArea.input, 0, ControlOnlyChannelField.gain, [70.0, 75]),
            (.input, 1, .gain, [60, 65]), (.input, 2, .trim, [-0.5, -0.4]), (.output, 2, .trim, [-0.5, -0.4])
        ] {
            let strip = try #require(page.strips(for: area).first { $0.id == channel })
            let edit = ControlOnlyKnobEdit()
            let binding = edit.binding(field, strip: strip)
            fixture.events = []
            fixture.writes = []
            let (written, signal) = AsyncStream<Transfer>.makeStream()
            fixture.didWriteControl = { signal.yield($0) }
            let deadline = Task {
                try await Task.sleep(for: .seconds(2))
                signal.finish()
            }
            defer { deadline.cancel(); signal.finish(); fixture.didWriteControl = nil }
            edit.begin(field, strip: strip)
            var sent: [Transfer] = []
            var iterator = written.makeAsyncIterator()
            for sample in samples {
                binding.wrappedValue = sample
                #expect(abs(binding.wrappedValue - sample) < 0.001)
                // Space these samples across writes. The busy-drag test also sends a burst.
                if let write = await iterator.next() { sent.append(write) }
            }
            let gainOp: UInt8 = channel == 0 ? 0xc3 : 0xc4
            let address: UInt16 = area == .input ? 0x8000 : 0
            let expected = samples.map { sample in
                field == .gain ? Transfer(gainOp, 0, UInt16(channel), [UInt8(sample)]) :
                    Transfer(0x20, address, UInt16(channel), [1, UInt8(bitPattern: Int8((sample / strip.trimStep).rounded()))])
            }
            #expect(sent == expected)
            // The fake gain register still reads 37, just as when hardware clamps a write.
            if field == .gain && channel == 0 {
                fixture.beforeGainReply = { #expect(binding.wrappedValue == 75) }
            }
            await edit.end()?.value
            fixture.beforeGainReply = nil
            let read = field == .gain ? Transfer(gainOp, 0, UInt16(channel), [1]) :
                Transfer(0x20, address | 1, UInt16(channel), [2])
            #expect(fixture.events.filter { $0 == .get(read) }.count == 1)
            #expect(!fixture.events.contains(.get(Transfer(0xa1, [1]))))
            let refreshed = try #require(ControlOnlyPage(state)?.strips(for: area).first { $0.id == channel })
            #expect(field == .gain ? refreshed.input.gain == 37 : abs(refreshed.trim + 0.4) < 0.001)
        }
    }

    @Test func slowPanelSlotRefreshesLevelsAndMutesOnVisibleIOPages() async throws {
        let fixture = ControlFixture()
        fixture.supportsMonitor = true
        let state = await launch(fixture)
        state.usbMeterWindowVisible = { true }
        fixture.writes = []
        for area in [NavigationArea.input, .output] {
            state.selectedArea = area
            fixture.attenuation += 1
            fixture.hpMutes[1] ^= 1
            fixture.clock += 10
            await state.pollControlOnlyPresence()
            let page = try #require(ControlOnlyPage(state))
            #expect(page.reading(.outputLevel) == fixture.attenuation && page.reading(.headphone2Mute) == fixture.hpMutes[1])
        }
        fixture.events = []
        state.selectedArea = .deviceSettings
        fixture.clock += 12
        await state.pollControlOnlyPresence()
        state.selectedArea = .output
        state.usbMeterWindowVisible = { false }
        await state.pollControlOnlyPresence()
        #expect(fixture.events == [.get(Transfer(0x51, [5]))] && fixture.writes.isEmpty)
    }

    @Test func meterLifecycleMatchesUSBWordsAndRecoversAfterThreeFailures() async throws {
        let fixture = ControlFixture()
        fixture.supportsMeters = true
        fixture.cards = [3, 4]
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        let poll = try #require(state.controlOnlyMeterPoll)
        var visible = true
        state.usbMeterWindowVisible = { visible }
        state.selectedArea = .input
        fixture.events = []
        fixture.writes = []
        fixture.clock = 2.99
        await poll.tick(state, unit: unit, area: .input)
        #expect(fixture.events.isEmpty)
        fixture.clock = 3
        await poll.tick(state, unit: unit, area: .input)
        #expect(fixture.events == [.get(Transfer(0x30, 0, 0, [64]))] && state.inputMeterLevels.isEmpty)
        await poll.tick(state, unit: unit, area: .input)
        #expect(fixture.events.count == 2 && state.inputMeterLevels.count == 24)
        #expect(state.inputMeterLevels[8] == TDMMeterPayload.reading(fixture.meterBytes, word: 16).level)
        #expect(state.digitalInputMeterLevels[0] == TDMMeterPayload.reading(fixture.meterBytes, word: 8).level)
        #expect(state.inputMeterIsOver(0) && state.inputPeakHold[0] == state.inputMeterLevels[0])
        state.selectedArea = .output
        await poll.tick(state, unit: unit, area: .output)
        #expect(fixture.events.last == .get(Transfer(0x30, 0, 1, [64])) && state.outputMeterLevels.isEmpty)
        await poll.tick(state, unit: unit, area: .output)
        #expect(state.outputMeterLevels.first == TDMMeterPayload.reading(fixture.meterBytes, word: 0).level)
        #expect(state.outputMeterIsOver(0))
        fixture.failRead = 0x30
        for _ in 0..<3 { await poll.tick(state, unit: unit, area: .output) }
        let stopped = fixture.events.count
        #expect(stopped == 7 && state.outputMeterLevels.isEmpty && !state.outputMeterIsOver(0))
        #expect(ControlOnlyPage(state)?.strips(for: .output).first?.showsSignalMeter == false)
        fixture.clock = 12.99
        await poll.tick(state, unit: unit, area: .output)
        #expect(fixture.events.count == stopped)
        fixture.clock = 13
        fixture.failRead = nil
        await poll.tick(state, unit: unit, area: .output)
        #expect(fixture.events.count == stopped + 1 && state.outputMeterLevels.isEmpty)
        await poll.tick(state, unit: unit, area: .output)
        #expect(!state.outputMeterLevels.isEmpty && !state.controlOnlyMetersUnavailable)
        fixture.events = []
        visible = false
        await poll.tick(state, unit: unit, area: .output)
        visible = true
        state.selectedArea = .deviceSettings
        await poll.tick(state, unit: unit, area: .deviceSettings)
        state.selectedArea = .input
        state.hardwareSleepState = .sleeping
        await poll.tick(state, unit: unit, area: .input)
        state.hardwareSleepState = .awake
        #expect(fixture.events.isEmpty && state.outputMeterLevels.isEmpty && fixture.writes.isEmpty)
        state.clearMeters()
        for _ in 0..<100 where fixture.writes.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(fixture.writes == [Transfer(0x13, [1]), Transfer(0x13, [1])])
        fixture.events = []
        fixture.isConnected = false
        await poll.tick(state, unit: unit, area: .input)
        #expect(fixture.events.isEmpty)
        state.device = nil
        await poll.tick(state, unit: unit, area: .input)
        #expect(fixture.events.isEmpty)
    }

    /// A tester's report on 1.0.15: in Pro Tools HD mode a switch or menu took
    /// about a second to change, because every setting was read first, and a
    /// second click in that time was lost.
    @Test func aSwitchIsReadBackAloneAndFollowsEveryClick() async throws {
        let fixture = ControlFixture()
        fixture.supportsMonitor = true
        let state = await launch(fixture)
        func page() throws -> ControlOnlyPage { try #require(ControlOnlyPage(state)) }
        let cases: [(ControlOnlyKey, UInt8, UInt16, UInt16, UInt8)] = [
            (.monitor(.headphone1Mute), 0x24, 0, 0, 1), (.monitor(.headphone1Dim), 0xe7, 0, 0, 0),
            (.monitor(.headphone2SumToMono), 0xe8, 0, 1, 0), (.speakerSwitch(.dim), 0xe7, 0, 2, 1),
            (.loopSync, 0x53, 0, 0, 0)
        ]
        for (key, op, value, index, new) in cases {
            let row = try #require(page().settings[key])
            try #require(row.value != new)
            let read = ControlEvent.get(Transfer(op, value, index, [1]))
            fixture.events = []
            await (try page()).edit(row, to: new).value
            #expect(fixture.events.last == read && fixture.events.contains(.set(Transfer(op, value, index, [new]))))
            #expect(fixture.events.count <= 3, "\(key): \(fixture.events)")
            let after = try #require(page().settings[key])
            #expect(after.value == new && after.revision == row.revision && !state.controlOnlyBusy)
            // And back, with the row the page already has.
            await (try page()).edit(row, to: row.value).value
            #expect(try page().settings[key]?.value == row.value)
        }

        // At the lowest level Mute is not sent; the unit's own value stays.
        fixture.hpLevels = [64, 38]
        let mute = try #require(page().settings[.monitor(.headphone1Mute)])
        fixture.writes = []
        await (try page()).edit(mute, to: 1).value
        #expect(fixture.writes.isEmpty && ControlOnlyPage(state)?.reading(.headphone1Mute) == 0)
        fixture.hpLevels = [31, 38]

        // Nothing read back: everything is read, as before.
        let dim = try #require(page().settings[.monitor(.headphone2Dim)])
        fixture.events = []
        fixture.didWriteControl = { [unowned fixture] in if $0.op == 0xe7 { fixture.failRead = 0xe7 } }
        await (try page()).edit(dim, to: 1).value
        #expect(fixture.events.contains(.get(Transfer(0xa1, 0, 0, [1]))))
        fixture.didWriteControl = nil
        fixture.failRead = nil
    }

    /// A level decides which controls a strip has, so everything is still read
    /// after it. Its menu shows the choice meanwhile, and a click waits its turn.
    @Test func aLevelShowsAtOnceAndAClickDuringTheReReadWaits() async throws {
        let fixture = ControlFixture()
        fixture.supportsMonitor = true
        let state = await launch(fixture)
        let session = state.controlOnlySession
        let page = try #require(ControlOnlyPage(state))
        let key = ControlOnlyKey.channel(.input, 0, .level) // Mic, then Instrument
        let level = try #require(page.settings[key]), mute = try #require(page.settings[.monitor(.headphone1Mute)])
        try #require(level.value == 3)
        let edit = page.edit(level, to: 4)
        let deadline = ContinuousClock.now + .seconds(5)
        while !session.readingBack && ContinuousClock.now < deadline { await Task.yield() }
        try #require(session.busy && session.readingBack)
        #expect(page.shownValue(level) == 4 && page.chosen(key) == 4 && page.settings[key]?.value == 3)
        // Two clicks on one switch: the later one counts.
        let first = page.edit(mute, to: 1), last = page.edit(mute, to: 0)
        let dim = page.edit(try #require(page.settings[.monitor(.headphone1Dim)]), to: 0)
        // A gain typed for Mic must not become the Instrument gain.
        let gain = page.edit(try #require(page.settings[.channel(.input, 0, .gain)]), to: 50)
        await edit.value
        await gain.value
        #expect(session.chosen == nil || session.busy)
        await first.value
        await last.value
        await dim.value
        #expect(fixture.writes.filter { $0.op == 0x24 } == [Transfer(0x24, 0, 0, [0])])
        #expect(fixture.writes.filter { $0.op == 0xe7 } == [Transfer(0xe7, 0, 0, [0])])
        #expect(!fixture.writes.contains { $0.bytes.contains(50) } && ControlOnlyPage(state)?.settings[key]?.value == 4)
        #expect(!session.busy && !session.readingBack && session.chosen == nil && session.waitingEdits.isEmpty)
    }

    /// A tester's report on 1.0.14: every meter on the page froze while a trim,
    /// gain or level was held, and for the settings re-read after a switch.
    @Test func metersMoveWhileAControlIsHeldAndSettingsAreReRead() async throws {
        let fixture = ControlFixture()
        fixture.supportsMeters = true
        fixture.supportsMonitor = true
        let state = await launch(fixture)
        let poll = try #require(state.controlOnlyMeterPoll)
        let unit = try #require(state.controlOnly)
        let page = try #require(ControlOnlyPage(state))
        state.usbMeterWindowVisible = { true }
        state.selectedArea = .input
        fixture.clock = 4
        await poll.tick(state, unit: unit, area: .input) // the first frame is discarded
        func meterReads() -> Int { fixture.readOps.filter { $0 == 0x30 }.count }

        let gesture = try #require(ControlOnlyLevelGesture(page: page, selector: .headphone2Level))
        gesture.send(19)
        var before = meterReads()
        await poll.tick(state, unit: unit, area: .input)
        #expect(meterReads() == before + 1 && !state.inputMeterLevels.isEmpty)
        await gesture.finish()
        #expect(fixture.writes.contains(Transfer(0x23, 0, 1, [19])) && state.controlOnlyLevelGesture == nil)

        // An edit's own writes still have the unit to themselves.
        state.controlOnlyBusy = true
        before = meterReads()
        await poll.tick(state, unit: unit, area: .input)
        #expect(meterReads() == before)
        state.controlOnlyBusy = false

        // The re-read after the edit does not hold the meters up.
        let row = try #require(ControlOnlyPage(state)?.settings[.channel(.input, 2, .level)])
        let session = state.controlOnlySession
        let edit = try #require(ControlOnlyPage(state)).edit(row, to: row.value == 1 ? 2 : 1)
        before = meterReads()
        var duringReRead = 0
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if session.busy && session.readingBack {
                await poll.tick(state, unit: unit, area: .input)
                duringReRead += 1
            } else if duringReRead > 0 { break }
            await Task.yield()
        }
        await edit.value
        #expect(duringReRead > 0 && meterReads() >= before + duringReRead)
        #expect(!session.busy && !session.readingBack && session.metersMayRead)
    }

    @Test func meterPollSerializesAndDropsReplyForDepartedPage() async throws {
        let fixture = ControlFixture()
        fixture.supportsMeters = true
        let state = await launch(fixture)
        let poll = try #require(state.controlOnlyMeterPoll)
        let unit = try #require(state.controlOnly)
        state.usbMeterWindowVisible = { true }
        state.selectedArea = .input
        fixture.clock = 4
        await poll.tick(state, unit: unit, area: .input)
        fixture.events = []
        let (entered, signalEntry) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        fixture.beforeMeterReply = {
            signalEntry.yield()
            for await _ in release { break }
        }
        let first = Task { await poll.tick(state, unit: unit, area: .input) }
        let deadline = Task {
            try await Task.sleep(for: .seconds(2))
            signalEntry.finish()
            signalRelease.finish()
        }
        defer { deadline.cancel(); signalRelease.finish() }
        var entries = entered.makeAsyncIterator()
        let firstEntered = await entries.next() != nil
        try #require(firstEntered)
        await poll.tick(state, unit: unit, area: .input)
        fixture.clock += 0.12
        state.selectedArea = .output
        await poll.tick(state, unit: unit, area: .output)
        signalRelease.yield()
        await first.value
        #expect(fixture.events == [.get(Transfer(0x30, 0, 0, [64]))] && state.inputMeterLevels.isEmpty)
        fixture.beforeMeterReply = nil
        fixture.clock += 10
        await poll.tick(state, unit: unit, area: .output)
        let stats = state.usbMeterEvents.last { $0.contains("Control-only meter reads") }
        #expect(stats?.contains("skipped=2") == true && stats?.contains("max=120.0 ms") == true)
        fixture.token = 0
        let absent = await launch(fixture)
        #expect(absent.controlOnly == nil && absent.controlOnlyMeterPoll == nil)
    }

    @Test func singleInputLevelIsPresentedAsItsReadLabel() async throws {
        let state = await launch(ControlFixture())
        let key = ControlOnlyKey.channel(.input, 2, .level)
        let index = try #require(state.controlOnlyRows.firstIndex { $0.key == key })
        let initial = try #require(ControlOnlyPage(state)?.strips(for: .input).first { $0.id == 2 })
        #expect(initial.fixedInputLevelLabel == nil)
        let row = state.controlOnlyRows[index]
        state.controlOnlyRows[index] = ControlOnlySetting(key: key, area: .input,
            choices: [(row.value, row.displayed)], value: row.value, edit: row.edit)
        let single = try #require(ControlOnlyPage(state)?.strips(for: .input).first { $0.id == 2 })
        #expect(single.fixedInputLevelLabel == "+4 dBu")
    }

    @Test func resetTrimsChangesOnlyTheSelectedPage() async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        fixture.writes = []
        await state.resetControlOnlyTrims(.input, on: unit)
        #expect(fixture.writes == (2..<8).map { Transfer(0x20, 0x8000, UInt16($0), [1, 0]) })
        fixture.writes = []
        #expect(ControlOnlyPage(state)?.settings[.channel(.input, 2, .trim)]?.value == 0)
        #expect(ControlOnlyPage(state)?.settings[.channel(.output, 2, .trim)]?.value == 0xf7)
        await state.resetControlOnlyTrims(.output, on: unit)
        #expect(fixture.writes == (0..<8).map { Transfer(0x20, 0, UInt16($0), [1, 0]) })
        #expect(fixture.legacy.isEmpty)
    }

    /// A tester's outputs at -20 dBFS had no trim at 0.0 dB, and inputs that had
    /// been on Mic none either (2027-01-01): the value was not among the choices.
    @Test func everyStoredTrimIsShownAndCanBeReset() async throws {
        let fixture = ControlFixture()
        for (channel, trim) in [(0, 0), (1, -20), (2, 127), (3, 10)] as [(UInt16, Int8)] {
            fixture.outputDigital[channel] = 0
            fixture.outputTrims[channel] = UInt8(bitPattern: trim)
        }
        fixture.inputTrims = [2: 127, 3: 0]
        let state = await launch(fixture)
        func trim(_ area: NavigationArea, _ channel: Int) throws -> ControlOnlySetting {
            try #require(ControlOnlyPage(state)?.settings[.channel(area, channel, .trim)])
        }
        #expect(try (0..<4).map { try trim(.output, $0).displayed } == ["0.0 dB", "-2.0 dB", "12.7 dB", "1.0 dB"])
        #expect(try trim(.output, 0).choices.map(\.0) == (-20...0).map { UInt8(bitPattern: Int8($0)) })
        #expect(try trim(.output, 4).choices.map(\.0) == (-20...20).map { UInt8(bitPattern: Int8($0)) })
        #expect(try trim(.output, 0).unavailable.isEmpty && trim(.output, 2).unavailable == [127])
        #expect(try trim(.input, 2).displayed == "12.7 dB" && trim(.input, 3).displayed == "0.0 dB")
        let unit = try #require(state.controlOnly)
        fixture.writes = []
        await state.resetControlOnlyTrims(.input, on: unit)
        await state.resetControlOnlyTrims(.output, on: unit)
        #expect(fixture.writes.contains(Transfer(0x20, 0x8000, 2, [1, 0])))
        #expect(fixture.writes.contains(Transfer(0x20, 0, 2, [1, 0])) && fixture.writes.contains(Transfer(0x20, 0, 3, [1, 0])))
        #expect(!fixture.writes.contains { $0.index == 0 && $0.value == 0 }, "0 dB needs no write")
        #expect(try trim(.input, 2).displayed == "0.0 dB" && trim(.output, 2).displayed == "0.0 dB")
    }

    /// A tester's Show Trims was off again after a visit to another page (2027-01-01).
    @Test func showTrimsIsKeptForEachPageAndAfterARelaunch() async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        #expect(!state.controlOnlyShowsTrims(.input) && !state.controlOnlyShowsTrims(.output))
        state.toggleControlOnlyTrims(.input)
        for area in [NavigationArea.output, .deviceSettings, .input] { state.selectedArea = area }
        #expect(state.controlOnlyShowsTrims(.input) && !state.controlOnlyShowsTrims(.output))
        let relaunched = await launch(fixture)
        #expect(relaunched.controlOnlyShowsTrims(.input) && !relaunched.controlOnlyShowsTrims(.output))
        relaunched.toggleControlOnlyTrims(.input)
        #expect(!relaunched.controlOnlyShowsTrims(.input))
    }

    /// Show Trims keeps every strip as tall as its neighbours, a Mic input or
    /// an output without a trim included.
    @Test(arguments: [NavigationArea.input, .output], [false, true])
    func stripsAreEquallyTallWithTrims(area: NavigationArea, dark: Bool) async throws {
        let fixture = ControlFixture()
        fixture.supportsMonitor = true
        fixture.supportsMeters = true
        fixture.outputDigital = [0: 0, 1: 0]
        fixture.outputTrims = [0: 0, 1: 127]
        fixture.inputTrims = [2: 127, 3: 0]
        let state = await launch(fixture)
        // An output whose trim never came.
        state.controlOnlyRows.removeAll { $0.key == .channel(.output, 5, .trim) }
        state.selectedArea = area
        state.toggleControlOnlyTrims(area)
        let page = try #require(ControlOnlyPage(state))
        #if DEBUG
        var frames: [String: CGRect] = [:]
        DrawnControls.frame = { frames[$0] = $1 }
        defer { DrawnControls.frame = nil }
        #endif
        let window = try await draw(ControlOnlyRack(page: page, area: area).environment(state),
                                    size: NSSize(width: 1700, height: 520), dark: dark, name: "hd-\(area.rawValue)")
        defer { window.close() }
        #if DEBUG
        #expect(frames.count == 8)
        let heights = Set(frames.values.map { $0.height.rounded() })
        #expect(heights.count == 1, "\(frames)")
        #endif
    }

    @Test(arguments: [false, true]) func drawsTheQuietClockNote(dark: Bool) async throws {
        let fixture = ControlFixture()
        fixture.version = 18
        fixture.clockSource = 1 // as a tester's unit reports under Pro Tools
        let state = await launch(fixture)
        #expect(ControlOnlyPage(state)?.clockSource == "Pro Tools")
        state.selectedArea = .deviceSettings
        try await draw(DeviceSettingsView(appState: state).environment(state),
                       size: NSSize(width: 900, height: 760), dark: dark, name: "hd-settings").close()
    }

    @Test(arguments: [false, true]) func drawsMasterLikeTheOtherMixerNames(dark: Bool) async throws {
        let state = AppState(arguments: ["--simulate-primary-board", "--simulate-cards", "3,1"])
        state.selectedArea = .mixer
        try await draw(MixerView(appState: state).environment(state),
                       size: NSSize(width: 2000, height: 420), dark: dark, name: "mixer").close()
    }

    /// Draws off screen; saves a picture when MAESTRO_HD_PICTURES names a folder.
    @discardableResult
    private func draw(_ view: some View, size: NSSize, dark: Bool, name: String) async throws -> NSWindow {
        let window = OffscreenWindow(contentRect: NSRect(origin: NSPoint(x: -9000, y: 0), size: size),
                                     styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = host
        for _ in 0..<25 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        if let folder = ProcessInfo.processInfo.environment["MAESTRO_HD_PICTURES"] {
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.effectiveAppearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: rep) }
            try #require(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
        return window
    }

    @Test func version13CapabilitiesAreIndependentAndSimulationMetersMove() async throws {
        let fixture = ControlFixture()
        fixture.version = 13
        let old = await launch(fixture)
        #expect(old.controlOnlyMeterPoll == nil && ControlOnlyPage(old)?.reading(.headphone1Level) == nil)
        #expect(!fixture.readOps.contains(0x23) && !fixture.readOps.contains(0x30))
        for mode in ["hd", "standalone"] {
            let state = AppState(arguments: ["--simulate-control-only", mode])
            await state.completeLaunchDiscovery()
            let unit = try #require(state.controlOnly)
            let poll = try #require(state.controlOnlyMeterPoll)
            state.usbMeterWindowVisible = { true }
            state.selectedArea = .input
            state.controlOnlyNow = { ProcessInfo.processInfo.systemUptime + 4 }
            await poll.tick(state, unit: unit, area: .input)
            await poll.tick(state, unit: unit, area: .input)
            let initial = state.inputMeterLevels
            await poll.tick(state, unit: unit, area: .input)
            #expect(!initial.isEmpty && state.inputMeterLevels != initial)
            var time = state.controlOnlyNow()
            state.controlOnlyNow = { time }
            var climbed = false, fell = false
            for _ in 0..<80 {
                let before = try #require(state.inputMeterLevels.first)
                time += 0.05
                await poll.tick(state, unit: unit, area: .input)
                let change = state.inputMeterLevels[0] - before
                climbed = climbed || change > 0.1
                fell = fell || change < -0.1
                #expect(change >= -4.001)
            }
            #expect(climbed && fell)
            let page = try #require(ControlOnlyPage(state))
            let row = try #require(page.settings[.monitor(.headphone2Dim)])
            await state.editControlOnly(row, to: 1, on: unit)
            #expect(ControlOnlyPage(state)?.reading(.headphone2Dim) == 1)
        }
    }

    @Test(arguments: [true, false])
    func savedReportIncludesUSBHistory(connected: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = root.appendingPathComponent("session")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = ControlFixture()
        let state: AppState
        if connected {
            state = AppState(arguments: ["--simulate-control-only", "hd"], defaults: fixture.defaults)
            await state.completeLaunchDiscovery()
            let unit = try #require(state.controlOnly)
            let poll = try #require(state.controlOnlyMeterPoll)
            state.usbMeterWindowVisible = { true }
            state.selectedArea = .input
            fixture.clock = ProcessInfo.processInfo.systemUptime + 4
            state.controlOnlyNow = { fixture.clock }
            for _ in 0..<205 {
                await poll.tick(state, unit: unit, area: .input)
                fixture.clock += 0.05
            }
        } else {
            fixture.token = 0
            state = await launch(fixture)
            state.controlOnlyDiscovery = { false }
            await state.pollControlOnlyPresence()
            #expect(fixture.events.isEmpty)
        }
        let helper = root.appendingPathComponent("helper.log")
        let startup = "01:02:03.000 [proxy] MaestroVolumeProxy starting (pid 10, helper version 14)"
        let log = ["old instance", startup] + (1...420).map { "proxy row \($0)" }
        try log.joined(separator: "\n").write(to: helper, atomically: true, encoding: .utf8)
        try state.diagnosticsText.write(to: work.appendingPathComponent("session.txt"), atomically: true, encoding: .utf8)
        let recorder = DiagnosticsRecorder()
        recorder.appState = state
        recorder.proxyLogOffset = UInt64(log.joined(separator: "\n").utf8.count)
        await recorder.save(work: work, desktop: root, helperPath: helper.path, helperOwner: geteuid()) { path, args, timeout in
            #expect(path == "/usr/bin/log" && timeout > 0 && timeout <= 30)
            #expect(args.contains("--start") || args.contains("boot"))
            return DiagnosticsRecorder.kernelQuery("/usr/bin/printf", ["%s", "enumerated unrelated thing\nenumerated at port 3\nenumerated 0x0c60 Symphony"], timeout)
        }
        let url = try #require(recorder.lastSaved)
        let report = try String(contentsOf: url, encoding: .utf8)
        for item in ["Mac boot time", "Helper start", "01:02:03", "proxy row 99\n", "proxy row 420", "Kernel USB",
                     "enumerated at port 3", "enumerated 0x0c60 Symphony"] { let found = report.contains(item); #expect(found, "\(item)") }
        #expect(!report.contains("enumerated unrelated") && !report.contains("proxy row 100\n"))
        if connected {
            for item in ["Pro Tools HD", "0x0F", "Helper version: 16", "token: non-zero", "first connect",
                         "0x28: source", "unit reported at connect:", "last set in Maestro:",
                         "headphone source re-write: 4 of 4", "Control-only meter reads", "attempted=", "completed=",
                         "failed=", "mean=", "max=", "skipped="] { let found = report.contains(item); #expect(found, "\(item)") }
        } else {
            for item in ["Device: not connected", "registry present, helper token zero",
                         "registry absent", "first connect: none"] { let found = report.contains(item); #expect(found, "\(item)") }
        }
    }

    @Test func helperRestartDuringRecordingKeepsPreRecordingTail() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let before = "01:02:03 [proxy] MaestroVolumeProxy starting (pid 10)\nprior failure\n"
        let after = "01:04:00 [proxy] MaestroVolumeProxy starting (pid 20, helper version 14) at 2026-12-10 01:04:00 -0800\nnew enumeration\n"
        try (before + after).write(to: path, atomically: true, encoding: .utf8)
        let report = DiagnosticsRecorder.restartEvidence(history: DiagnosticsRecorder.helperExcerpts(path: path.path, before: UInt64(before.utf8.count), owner: geteuid()).history) { _,_,_ in "" }
        #expect(report.contains("Helper start: 2026-12-10 01:04:00 -0800") && report.contains("new enumeration"))
        #expect(report.contains("prior failure"))
    }

    @Test func helperExcerptsRequireRegularFileAtPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("fixture")
        try "fixture line".write(to: log, atomically: true, encoding: .utf8)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: log)
        let excerpts = DiagnosticsRecorder.helperExcerpts(path: link.path, before: 0, owner: geteuid())
        #expect(!excerpts.history.contains("fixture line"))
        #expect(!excerpts.session.contains("fixture line"))
        let fifo = root.appendingPathComponent("fifo")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        // A delayed writer releases an accidentally blocking open so the test can fail.
        let rescue = DispatchWorkItem {
            let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: rescue)
        let start = ContinuousClock.now
        let refused = DiagnosticsRecorder.helperExcerpts(path: fifo.path, before: 0, owner: geteuid())
        rescue.cancel()
        #expect(start.duration(to: .now) < .milliseconds(750))
        #expect(refused.session == "not readable or not present")
        let allowed = DiagnosticsRecorder.helperExcerpts(path: log.path, before: 0, owner: geteuid())
        #expect(allowed.session == "fixture line")
    }

    @Test func kernelOutputBoundsLongLinesAndKeepsRecentMatches() {
        let script = #"BEGIN { for(i=0;i<220;i++) print "enumerated at port " i; printf "enumerated 0x0c60 "; for(i=0;i<20000;i++) printf "x"; print ""; print "enumerated at port 999" }"#
        let output = DiagnosticsRecorder.kernelQuery("/usr/bin/awk", [script], 5)
        #expect(output.split(separator: "\n").count == 200)
        #expect(output.utf8.count < 16000)
        #expect(output.contains("enumerated at port 999") && !output.contains("enumerated at port 0\n"))
    }

    @Test func kernelDeadlineReapsChild() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let result = DiagnosticsRecorder.kernelQuery("/bin/sh", ["-c", #"trap '' TERM; echo $$ > "$1"; exec /bin/sleep 2"#, "sh", file.path], 0.3)
        let pid = try #require(Int32(try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(result.contains("took longer"))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func kernelUSBFilterAndDeadline() {
        let log = (0..<205).map { "enumerated at port \($0)" } +
            ["unrelated Symphony notification", "device enumerated without location", "airport 7 enumerated"]
        let report = DiagnosticsRecorder.restartEvidence(history: "") { _,_,_ in
            DiagnosticsRecorder.kernelQuery("/usr/bin/printf", ["%s", log.joined(separator: "\n")], 5)
        }
        #expect(report.contains("enumerated at port 5\n") && report.contains("enumerated at port 204"))
        #expect(!report.contains("enumerated at port 4\n") && !report.contains("airport") && !report.contains("unrelated Symphony"))
        let start = ContinuousClock.now
        let result = DiagnosticsRecorder.run("/bin/sh", ["-c", "exec 1>&- 2>&-; exec /bin/sleep 1"], timeout: 0.1)
        #expect(start.duration(to: .now) < .milliseconds(750) && result.contains("took longer"))
    }

    @Test func restartReportHandlesTimeoutAndOverlappingHelperLines() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try "old entry\n01:02:03.000 [proxy] MaestroVolumeProxy starting (pid 11)\nunique entry".write(to: file, atomically: true, encoding: .utf8)
        let report = DiagnosticsRecorder.restartEvidence(history: DiagnosticsRecorder.helperExcerpts(path: file.path, before: 0, owner: geteuid()).history) { _,_,_ in DiagnosticsRecorder.kernelQuery("/bin/sleep", ["1"], 0.05) }
        #expect(report.contains("not available: timed out"))
        #expect(report.components(separatedBy: "unique entry").count == 2)
        #expect(report.contains("old entry"))
    }

    @Test func simulationRequiresExplicitMode() throws {
        for arguments in [[], ["--simulate-cards", "3,1"]] {
            let state = AppState(arguments: arguments)
            #expect(state.controlOnlySimulation == nil && !state.isControlOnlyUnit)
            #expect(state.launchDiscoveryPending)
        }
        for arguments in [["--simulate-control-only"], ["--simulate-control-only", "usb"],
                          ["--simulate-control-only", "hd", "--simulate-cards", "1,3"],
                          ["--simulate-control-only", "hd", "--simulate-cards", "3,99"]] {
            #expect(throws: (any Error).self) { try ControlOnlySimulation.request(in: arguments) }
        }
    }

    @Test func twoSimulatedUnitsListInPickerOrderAndKeepIndependentState() async throws {
        let state = AppState(arguments: ["--simulate-control-only", "hd",
                                          "--simulate-control-only-second", "standalone",
                                          "--simulate-cards", "3,4",
                                          "--simulate-cards-second", "6,3"])
        await state.completeLaunchDiscovery()
        let first = try #require(state.controlOnly)
        let firstCards = state.controlOnlyCards
        let firstToken = first.token
        #expect(state.controlOnlyUnits.count == 2)
        #expect(state.controlOnlyUnits.map(\.locationID) == [0x2000, 0x2001])
        #expect(state.controlOnlyUnits.map(\.mode) == [.proToolsHD, .standalone])
        #expect(state.controlOnlyUnitPickerVisible)
        #expect(!state.controlOnlyUnits.contains { $0.registryID == 0 || $0.productID == 0xff })

        let second = try #require(state.controlOnlyUnits.last)
        let transport = try #require(first.transport as? SimulatedControlOnlyTransport)
        let headphone = try #require(ControlOnlyPage(state)?.settings[.headphone(1)])
        await state.editControlOnly(headphone, to: 2, on: first)
        #expect(await transport.headphoneRoutes[224] == 4)
        await state.selectControlOnlyUnit(second)?.value
        let switched = try #require(state.controlOnly)
        #expect(switched.token != firstToken)
        #expect(switched.identifier.mode == .standalone)
        #expect(state.controlOnlyUnits.first(where: { $0.isCurrent })?.registryID == second.registryID)
        #expect(state.controlOnlyCards != firstCards)
        #expect((await transport.headphoneRoutes).isEmpty)

        let firstAgain = try #require(state.controlOnlyUnits.first)
        await state.selectControlOnlyUnit(firstAgain)?.value
        #expect(state.controlOnly?.identifier.mode == .proToolsHD)
        #expect(state.controlOnly?.token != switched.token)
        #expect(await transport.headphoneRoutes[224] == 4)
        let currentToken = try #require(state.controlOnly?.token)
        await state.selectControlOnlyUnit(firstAgain)?.value
        #expect(state.controlOnly?.token == currentToken)
    }

    @Test func simulatedRowsUseFlaggedWritesAndStayOffline() async throws {
        for (mode, cards, inputs, outputs) in [("hd", "", 24, 8), ("hd", "3,1", 8, 8), ("standalone", "6,0", 16, 16)] {
            let args = ["--simulate-control-only", mode] + (cards.isEmpty ? [] : ["--simulate-cards", cards])
            let state = AppState(arguments: args)
            state.launchDiscoveryOperation = { Issue.record("Reached Core Audio discovery"); return [] }
            state.controlOnlyDiscovery = { Issue.record("Reached physical USB enumeration"); return false }
            state.controlOnlyTransport = { Issue.record("Requested a real transport"); return ControlFixture() }

            await state.completeLaunchDiscovery()
            await state.reconnectHardware()
            await state.pollControlOnlyPresence()
            await state.initializeHardwareIfNeeded()
            await state.syncSavedStateToHardware()

            let page = try #require(ControlOnlyPage(state))
            let fake = try #require(page.unit.transport as? SimulatedControlOnlyTransport)
            #expect(state.channelStateStore.key(ChannelStateStore.inputKey).contains("sim:"))
            #expect(state.connectionMode == .simulated && state.lastLaunchDiscovered == nil)
            #expect(state.controlOnlyStatusLine == (mode == "hd" ? "Pro Tools HD mode" : "Standalone mode"))
            #expect(state.controlOnlyMeasuredRate == 96_000)
            #expect(page.strips(for: .input).count == inputs && page.strips(for: .output).count == outputs)
            #expect((page.settings[.headphone(1)] != nil) == (mode == "hd"))
            #expect((page.settings[.channel(.input, 0, .gain)] != nil) == (cards == "3,1"))
            let routes: [UInt8: UInt8] = mode == "hd" ? [224: 0, 225: 1, 226: 0, 227: 1] : [:]
            #expect(await fake.headphoneRoutes == routes)
            #expect(page.settings[.peakHold]?.value == 1)
            #expect(state.controlOnlyRetryDelay == 0)

            let row = try #require(page.settings[.channel(.input, inputs - 1, .digital)])
            await state.editControlOnly(row, to: 5, on: page.unit)
            let write = try #require(await fake.lastWrite)
            #expect(write.request == 0x21 && write.value == 0x8000 && write.index == UInt16(inputs - 1))
            #expect(write.data == Data([5]))
            #expect(ControlOnlyPage(state)?.settings[row.key]?.value == 5)

            let updated = try #require(ControlOnlyPage(state))
            let dim = try #require(updated.settings[.speakerSwitch(.dim)])
            #expect(dim.value == 1 && dim.edit != nil)
            let format = try #require(updated.settings[.mainFormat])
            await state.editControlOnly(format, to: 0, on: page.unit)
            #expect(ControlOnlyPage(state)?.settings[dim.key]?.value == 0)
            #expect(ControlOnlyPage(state)?.settings[format.key]?.value == 0)

            let relaunched = AppState(arguments: args)
            await relaunched.completeLaunchDiscovery()
            #expect(ControlOnlyPage(relaunched)?.settings[row.key]?.value == 2)
        }
    }

    private func offscreenWindow<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> (NSWindow, NSHostingView<V>) {
        let host = NSHostingView(rootView: view)
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: width, height: height),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func waitForView(_ window: NSWindow, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(ready())
    }

    private func controlOnlyPicker(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl,
           control.segmentCount == 2,
           control.label(forSegment: 0)?.contains("Symphony") == true {
            return control
        }
        return view.subviews.lazy.compactMap { controlOnlyPicker(in: $0) }.first
    }

    private func overflowingRack(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.hasHorizontalScroller,
           let document = scroll.documentView, document.bounds.width > scroll.contentSize.width + 1 {
            return scroll
        }
        return view.subviews.lazy.compactMap { self.overflowingRack(in: $0) }.first
    }

    private func savePreview(_ view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
    }

    @Test func firstMouseDragOnSimulatedHDGainReachesUnitBeforeMouseUp() async throws {
        let state = AppState(arguments: ["--simulate-control-only", "hd", "--simulate-cards", "6,1"])
        await state.completeLaunchDiscovery()
        let transport = try #require(state.controlOnly?.transport as? SimulatedControlOnlyTransport)
        state.selectedArea = .input
        let page = try #require(ControlOnlyPage(state))
        let host = NSHostingView(rootView: ControlOnlyRack(page: page, area: .input)
            .frame(width: 800, height: 550))
        let window = OffscreenWindow(contentRect: NSRect(x: -4000, y: 0, width: 800, height: 550),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        // Centre of the first gain knob in the fixed-size rack.
        let start = NSPoint(x: 50, y: 550 - 180)
        func send(_ type: NSEvent.EventType, up: CGFloat) throws {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x, y: start.y + up),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try send(.leftMouseDown, up: 0)
        try send(.leftMouseDragged, up: 30)
        let sentBy = ContinuousClock.now + .seconds(2)
        while await transport.lastWrite?.request != 0xc3, ContinuousClock.now < sentBy {
            try await Task.sleep(for: .milliseconds(10))
        }
        let write = await transport.lastWrite
        #expect(write?.request == 0xc3 && write?.data == Data([54]))
        try send(.leftMouseUp, up: 30)
        let finishedBy = ContinuousClock.now + .seconds(2)
        while state.controlOnlyLevelGesture != nil, ContinuousClock.now < finishedBy {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.controlOnlyLevelGesture == nil)
        #expect(ControlOnlyPage(state)?.settings[.channel(.input, 0, .gain)]?.value == 54)
    }

    @Test func simulatedPagesRenderOffscreen() async throws {
        let destination = ProcessInfo.processInfo.environment["MAESTRO_CONTROL_ONLY_SNAPSHOTS"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        if let destination { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true) }
        for (mode, cards) in [("hd", "3,4"), ("hd", "3,1"), ("standalone", "6,0")] {
            let state = AppState(arguments: ["--simulate-control-only", mode, "--simulate-cards", cards])
            await state.completeLaunchDiscovery()
            state.usbMeterWindowVisible = { true }
            state.controlOnlyNow = { ProcessInfo.processInfo.systemUptime + 4 }
            let root = ContentView().environment(state)
                .environmentObject(UpdateController(startsUpdater: false)).environment(DiagnosticsRecorder())
            let (window, host) = offscreenWindow(root, width: 1440, height: 700)
            defer { window.close() }
            for area in [NavigationArea.input, .output, .deviceSettings] {
                state.selectedArea = area
                if area == .input || area == .output {
                    let clock = ContinuousClock()
                    let deadline = clock.now + .seconds(3)
                    while (area == .input ? state.inputMeterLevels : state.outputMeterLevels).isEmpty,
                          clock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
                    #expect((area == .input ? state.inputMeterLevels : state.outputMeterLevels).contains { $0 > -60 })
                }
                if mode == "hd", cards == "3,4", area == .input {
                    // Sample the mounted rack's normal page timer (no manual ticks).
                    // Keep a bright and a dim frame when exporting the simulation.
                    var sawHigh = false, sawFall = false
                    let deadline = ContinuousClock.now + .seconds(5)
                    while ContinuousClock.now < deadline, !sawFall {
                        if let level = state.inputMeterLevels.first {
                            let high = level > -6
                            let low = sawHigh && level < -23
                            if (high && !sawHigh) || low, let destination {
                                try savePreview(host, to: destination.appendingPathComponent(high ? "hd-meter-high.png" : "hd-meter-low.png"))
                            }
                            sawHigh = sawHigh || high
                            sawFall = low
                        }
                        try await Task.sleep(for: .milliseconds(35))
                    }
                    #expect(sawHigh && sawFall)
                }
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
                #expect(window.title == area.rawValue)
                let scroll = area == .deviceSettings ? nil : overflowingRack(in: host)
                if (cards == "3,4" && area == .input) || (cards == "6,0" && area != .deviceSettings) {
                    let rack = try #require(scroll)
                    // A mouse user's non-overlay scrollbar must fit at the bottom of the page.
                    rack.scrollerStyle = .legacy
                    rack.tile()
                    let bar = try #require(rack.horizontalScroller)
                    let frame = host.convert(bar.bounds, from: bar)
                    #expect(!bar.isHidden && frame.height > 0)
                    #expect(abs(host.bounds.maxY - frame.maxY) <= 1)
                }
                if let destination {
                    let page = area == .deviceSettings ? "settings" : area.rawValue.lowercased()
                    let name = "\(mode)-\(cards.replacingOccurrences(of: ",", with: "-"))-\(page)"
                    // The native toolbar is outside the SwiftUI content view.
                    let frame = try #require(window.contentView?.superview)
                    try savePreview(frame, to: destination.appendingPathComponent(name + ".png"))
                    if let scroll, let document = scroll.documentView {
                        let end = document.bounds.maxX - scroll.contentSize.width
                        scroll.contentView.scroll(to: NSPoint(x: end, y: scroll.contentView.bounds.minY))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        try savePreview(frame, to: destination.appendingPathComponent(name + "-right.png"))
                    }
                }
            }
        }
    }

    /// Rescan, a wake or a loose cable drops the connection for a moment. That
    /// opened the page last used in another mode (App Settings, 2026-12-29).
    @Test func aDroppedConnectionKeepsTheOpenPage() async throws {
        let defaults = UserDefaults.standard, key = "MaestroSelectedArea"
        let old = defaults.object(forKey: key)
        defer { defaults.set(old, forKey: key) }
        defaults.set(NavigationArea.appSettings.rawValue, forKey: key)
        let state = await launch(ControlFixture())
        let root = ContentView().environment(state)
            .environmentObject(UpdateController(startsUpdater: false)).environment(DiagnosticsRecorder())
        let (window, _) = offscreenWindow(root, width: 880, height: 700)
        defer { window.close() }
        state.selectedArea = .deviceSettings
        try await waitForView(window) { window.title == "Device Settings" }

        let unit = state.device
        for dropped in [unit, nil] {
            state.connectionMode = .disconnected
            state.device = dropped
            // Checked at once: Maestro's own search for the unit runs as well,
            // and may connect or disconnect it during the wait.
            #expect(!state.isControlOnlyUnit)
            try await Task.sleep(for: .milliseconds(150))
            #expect(state.selectedArea == .deviceSettings,
                    "\(dropped == nil ? "gone" : "disconnected") \(state.isControlOnlyUnit) \(state.selectedArea) \(String(describing: state.connectedControlOnly))")
            state.device = unit
            state.connectionMode = .hardware
            #expect(state.isControlOnlyUnit)
            try await Task.sleep(for: .milliseconds(150))
            #expect(state.selectedArea == .deviceSettings,
                    "\(dropped == nil ? "gone" : "disconnected") \(state.isControlOnlyUnit) \(state.selectedArea) \(String(describing: state.connectedControlOnly))")
        }
        // Back in another mode, its own last page opens.
        state.connectionMode = .disconnected
        state.device = nil
        try await Task.sleep(for: .milliseconds(150))
        state.device = SimulatedDevice(identifier: USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID, productID: 0x12, deviceUID: "test")!)
        state.connectionMode = .hardware
        try await waitForView(window) { state.selectedArea == .appSettings }
        #expect(state.selectedArea == .appSettings)
    }

    @Test(arguments: [NavigationArea.input, .output])
    func rememberedSingleScroll(area: NavigationArea) async throws {
        let defaults = UserDefaults.standard, key = "rememberControlTabScrollPositions"
        let old = defaults.object(forKey: key)
        defer { defaults.set(old, forKey: key) }
        defaults.set(true, forKey: key)

        let state = AppState(arguments: ["--simulate-control-only", "hd", "--simulate-cards", "6,1"])
        await state.completeLaunchDiscovery()
        let root = ContentView().environment(state)
            .environmentObject(UpdateController(startsUpdater: false)).environment(DiagnosticsRecorder())
        let (window, host) = offscreenWindow(root, width: 880, height: 700)
        defer { window.close() }
        // ContentView picks its own first page at launch, so open the page after it.
        state.selectedArea = .deviceSettings
        try await waitForView(window) { window.title == "Device Settings" }
        state.setControlTabScrollOffset(230, for: area)
        state.selectedArea = area

        func scroll(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroll).first
        }
        try await waitForView(window) {
            guard let rack = scroll(host) else { return false }
            return abs(rack.contentView.bounds.minX - 230) <= 1
        }
        let rack = try #require(scroll(host))
        let offset = rack.contentView.bounds.minX
        try await waitForView(window) { abs(state.controlTabScrollOffset(for: area) - offset) <= 1 }
        #expect(state.controlTabScrollOffset(for: area == .input ? .output : .input) == 0)

        state.selectedArea = .deviceSettings
        try await waitForView(window) { window.title == "Device Settings" }
        state.selectedArea = area
        try await waitForView(window) {
            guard let back = scroll(host) else { return false }
            return abs(back.contentView.bounds.minX - offset) <= 1
        }

        defaults.set(false, forKey: key)
        try await waitForView(window) {
            abs(state.controlTabScrollOffset(for: area)) <= 1
                && (scroll(host)?.contentView.bounds.minX ?? 1) <= 1
        }
        #expect(state.controlTabScrollOffset(for: area == .input ? .output : .input) == 0)
    }

    @Test(arguments: [nil, UInt8(1), UInt8(3)])
    func controlOnlyLifecycleWritesOnlyHeadphones(saved: UInt8?) async throws {
        let fixture = ControlFixture()
        if let saved { fixture.defaults.set(Int(saved), forKey: "controlOnlyMeterSource.v1.1234.proToolsHD.1") }
        let expected = initialHeadphoneRoutes
        let state = await launch(fixture)
        #expect(state.controlOnlyStatusLine == "Pro Tools HD mode")
        let destinations: [NavigationArea: NavigationArea] = [
            .input: .input, .output: .output, .deviceSettings: .deviceSettings,
            .appSettings: .appSettings, .inputRouting: .deviceSettings,
            .outputRouting: .deviceSettings, .mixer: .deviceSettings
        ]
        for area in NavigationArea.allCases {
            #expect(DetailView.destination(for: area, state: state) == destinations[area])
        }
        #expect(NavigationArea.visible(forControlOnly: state.isControlOnlyUnit) == [.input, .output, .deviceSettings, .appSettings])
        #expect(state.controlOnlyRows.first { $0.id == "Input 1 gain" }?.value == 37)
        #expect(state.controlOnlyRows.first { $0.id == "Use Loop Sync" }?.displayed == "Off")
        #expect(state.controlOnlyMeasuredRate == 96_000)
        #expect(fixture.writes == expected)
        fixture.star = 0
        await state.reconnectHardware()
        #expect(state.controlOnlyRows.first { $0.id == "Use Loop Sync" }?.displayed == "On")
        fixture.star = 1
        state.suspendTwoUnitReplay()
        state.wakeTwoUnitReplay()
        await state.wakeReconnectTask?.value
        #expect(state.controlOnlyRows.first { $0.id == "Use Loop Sync" }?.displayed == "Off")
        let old = try #require(state.controlOnly)
        let oldRow = try #require(state.controlOnlyRows.first { $0.id == "Use Loop Sync" })
        fixture.token += 1
        fixture.pid = 8
        await state.pollControlOnlyPresence()
        #expect(state.controlOnly !== old)
        #expect(state.controlOnlyStatusLine == "Standalone mode")
        #expect(!state.controlOnlyRows.contains { $0.id == "Use Loop Sync" })
        await state.editControlOnly(oldRow, to: 0, on: old)
        let relaunched = await launch(fixture)
        #expect(relaunched.controlOnly?.identifier.productID == 8)
        #expect(relaunched.controlOnlyRows.first { $0.id == "Headphone 1 source" }?.value == nil)
        fixture.token = 0
        await state.pollControlOnlyPresence()
        #expect(!state.isControlOnlyUnit && state.controlOnlyStatusLine == nil && state.controlOnlyRows.isEmpty)
        #expect(fixture.writes == expected && fixture.legacy.isEmpty)
    }

    @Test func openingNormalPagesSetsWindowTitlesWithoutHardwareWrites() async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        for area in [NavigationArea.input, .output, .deviceSettings] {
            let (window, _) = offscreenWindow(DetailView(area: area).environment(state), width: 1000, height: 600)
            await Task.yield()
            #expect(window.title == area.rawValue)
            window.close()
        }
        #expect(fixture.writes == initialHeadphoneRoutes && fixture.legacy.isEmpty)
    }

    @Test func normalChannelStripModelsFollowReads() async throws {
        let fixture = ControlFixture()
        fixture.phantom = 1
        fixture.phase = 1
        fixture.hpf = 1
        fixture.outputLevel = 2
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        let inputs = page.strips(for: .input), outputs = page.strips(for: .output)
        #expect(inputs.map(\.id) == Array(0..<8) && outputs.map(\.id) == Array(0..<8))
        // Inspect the actual channel strips used by the page, including their edit callbacks.
        let entry = LevelReadoutEntry<Int>(id: 0, editing: .constant(nil),
                                            focus: FocusState<Int?>().projectedValue, neighbour: { _, _ in nil })
        let mic = InputChannelStripView.controlOnly(inputs[0], showTrims: true, entry: entry)
        #expect(mic.channel.inputType == 3 && mic.channel.gain == 37 && mic.channel.phantom)
        #expect(mic.channel.phase && mic.channel.hpf && !mic.showsSignalMeter)
        #expect(mic.channel.group == 2 && mic.channel.insert == 2 && mic.channel.insertReturn)
        #expect(mic.channel.softLimit == 2 && !mic.showTrims && mic.onDigitalRefChange == nil)
        #expect(mic.onGainChange != nil && mic.onGroupChange != nil && mic.onInsertReturnChange != nil)
        let line = InputChannelStripView.controlOnly(inputs[2], showTrims: true, entry: entry)
        #expect(line.showTrims && line.channel.digitalRefLevel == 3 && line.channel.trim == -0.9)
        #expect(line.onGainChange == nil && line.onInsertChange == nil)
        let out = OutputChannelStripView.controlOnly(outputs[1], showTrims: true, entry: entry)
        #expect(out.channel.analogRefLevel == 2 && out.channel.digitalRefLevel == 3 && out.channel.trim == -0.9)
        #expect(!out.showsSignalMeter)
        #expect(page.monitorRows.map(\.key) == [
            .mainFormat, .speakerSwitch(.sum), .speakerSwitch(.dim), .speakerSwitch(.mute), .headphone(1), .headphone(2)
        ])
        let global: [ControlOnlyKey: UInt8] = [.bank(1): 1, .bank(2): 2, .peakHold: 1, .overHold: 2,
                                               .optical(0): 1, .coax(.input, 0): 2, .coax(.output, 0): 2]
        for (key, value) in global { #expect(page.settings[key]?.value == value) }
        #expect(out.showTrims && out.onAnalogRefChange != nil && out.onDigitalRefChange != nil)
        fixture.failRead = 0x21
        await state.refreshControlOnlySettings(page.unit)
        let partial = try #require(ControlOnlyPage(state)?.strips(for: .output).first)
        let partialStrip = OutputChannelStripView.controlOnly(partial, showTrims: true, entry: entry)
        #expect(partialStrip.onDigitalRefChange == nil && !partialStrip.showTrims && partialStrip.onTrimChange == nil)
        #expect(fixture.writes == initialHeadphoneRoutes && fixture.legacy.isEmpty)
    }

    @Test func normalStripActionsUseFlaggedEdits() async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        let entry = LevelReadoutEntry<Int>(id: 0, editing: .constant(nil),
                                            focus: FocusState<Int?>().projectedValue, neighbour: { _, _ in nil })
        func input(_ channel: Int) throws -> InputChannelStripView {
            let strip = try #require(ControlOnlyPage(state)?.strips(for: .input).first { $0.id == channel })
            return InputChannelStripView.controlOnly(strip, showTrims: true, entry: entry)
        }
        func output() throws -> OutputChannelStripView {
            let strip = try #require(ControlOnlyPage(state)?.strips(for: .output).first)
            return OutputChannelStripView.controlOnly(strip, showTrims: true, entry: entry)
        }
        func check(_ expected: Transfer, _ action: () throws -> Void) async throws {
            fixture.writes = []
            try action()
            let limit = ContinuousClock.now + .seconds(2)
            while (fixture.writes.isEmpty || state.controlOnlyBusy) && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(fixture.writes == [expected] && fixture.legacy.isEmpty)
        }
        fixture.refuse = true
        try await check(Transfer(0xc3, [48])) { try input(0).onGainChange?(48) }
        try await check(Transfer(0xc4, 0, 1, [60])) { try input(1).onGainChange?(60) }
        try await check(Transfer(0xc6, [1])) { try input(0).onPhantomChange?(true) }
        try await check(Transfer(0xc5, [1])) { try input(0).onPhaseChange?(true) }
        try await check(Transfer(0xca, [1])) { try input(0).onHPFChange?(true) }
        try await check(Transfer(0xc7, [5])) { try input(0).onGroupChange?(5) }
        try await check(Transfer(0xc8, [0])) { try input(0).onInsertChange?(4) }
        try await check(Transfer(0xc9, [0])) { try input(0).onInsertReturnChange?(false) }
        // Input 3 is on the Mic Pre: the refused insert release ends the level edit.
        try await check(Transfer(0xc8, 0, 0, [0])) { try input(2).onInputTypeChange?(2) }
        try await check(Transfer(0x21, 0x8000, 2, [5])) { try input(2).onDigitalRefChange?(5) }
        try await check(Transfer(0x22, 0, 2, [1])) { try input(2).onSoftLimitChange?(1) }
        try await check(Transfer(0x20, 0x8000, 2, [1, 0xf9])) { try input(2).onTrimChange?(-0.7) }
        try await check(Transfer(0x20, [2, 0xf7])) { try output().onAnalogRefChange?(2) }
        try await check(Transfer(0x21, [4])) { try output().onDigitalRefChange?(4) }
        try await check(Transfer(0x20, [1, 9])) { try output().onTrimChange?(0.9) }
    }

    @Test func mainOutputReadsWritesAndRefusalsInBothModes() async throws {
        for pid: UInt16 in [15, 14] {
            let fixture = ControlFixture()
            fixture.pid = pid
            fixture.format = 9
            let state = await launch(fixture)
            let page = try #require(ControlOnlyPage(state))
            let row = try #require(page.settings[.mainFormat])
            #expect(row.value == 9 && row.choices.map(\.0) == [0, 2, 9, 10, 6, 8])
            #expect(fixture.events.contains(.get(Transfer(0x25, [1]))))
            #expect(fixture.writes == (pid == 15 ? initialHeadphoneRoutes : []))
            let speakerRows: [ControlOnlyKey] = [.mainFormat, .speakerSwitch(.sum), .speakerSwitch(.dim), .speakerSwitch(.mute)]
            #expect(page.monitorRows.map(\.key) == speakerRows + (pid == 15 ? [.headphone(1), .headphone(2)] : []))
            fixture.events = []
            fixture.writes = []
            await state.editControlOnly(row, to: 0, on: page.unit)
            #expect(fixture.writes == [Transfer(0x25, [0])])
            #expect(Array(fixture.events.prefix(5)) == [
                .get(Transfer(0x25, [1])), .get(Transfer(0xe8, 0, 2, [1])), .get(Transfer(0xe7, 0, 2, [1])),
                .get(Transfer(0x27, [1])), .set(Transfer(0x25, [0]))
            ])
            #expect(fixture.events.dropFirst(5).contains(.get(Transfer(0x25, [1]))))
            let line = try #require(ControlOnlyPage(state)?.settings[.mainFormat])
            #expect(line.displayed == "Line")
            fixture.refuse = true
            fixture.format = 6 // the unit changed after the page was drawn
            fixture.writes = []
            await state.editControlOnly(line, to: 2, on: page.unit)
            #expect(fixture.writes == [Transfer(0x25, [2])])
            #expect(ControlOnlyPage(state)?.settings[.mainFormat]?.value == 6 && fixture.legacy.isEmpty)
            fixture.cards = [7, 0] // the first slot's 2x6 excludes 7.1
            await state.refreshControlOnlySettings(page.unit)
            #expect(ControlOnlyPage(state)?.settings[.mainFormat]?.choices.map(\.0) == [0, 2, 9, 10, 6])
            fixture.failRead = 0x25
            fixture.writes = []
            let beforeFailure = try #require(ControlOnlyPage(state)?.settings[.mainFormat])
            await state.editControlOnly(beforeFailure, to: 2, on: page.unit)
            #expect(fixture.writes.isEmpty)
            #expect(ControlOnlyPage(state)?.settings[.mainFormat] == nil)
        }
        let older = ControlFixture()
        older.supportsFormat = false
        let state = await launch(older)
        #expect(ControlOnlyPage(state)?.settings[.mainFormat] == nil && !older.readOps.contains(0x25))
    }

    enum SpeakerScenario: CaseIterable {
        case allOn, onlyMute, sameFormat, muteUnreadable, dimUnreadable, muteAtMinimum
        case attenuationUnreadable, dimWriteFails, formatReplyLost, mutedFormatFails, mutedFormatReplyLost
    }

    @Test(arguments: [UInt16(15), UInt16(14)], SpeakerScenario.allCases)
    func mainFormatUsesLiveSwitchesAndReadsBack(pid: UInt16, scenario: SpeakerScenario) async throws {
        let fixture = ControlFixture()
        fixture.pid = pid
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        let row = try #require(page.settings[.mainFormat])
        // Front-panel changes after the page was drawn must govern this edit.
        fixture.sum = 1
        fixture.dim = 1
        fixture.mute = 1
        let clearSum = Transfer(0xe8, 0, 2, [0]), clearDim = Transfer(0xe7, 0, 2, [0])
        let unmute = Transfer(0x27, [0]), format = Transfer(0x25, [6])
        let expected: [Transfer]
        switch scenario {
        case .allOn:
            fixture.attenuation = 63
            expected = [clearSum, clearDim, unmute, format]
        case .onlyMute:
            fixture.sum = 0
            fixture.dim = 0
            expected = [unmute, format]
        case .sameFormat:
            fixture.format = 6
            expected = []
        case .muteUnreadable:
            fixture.failRead = 0x27
            expected = [clearSum, clearDim, format]
        case .dimUnreadable:
            fixture.failRead = 0xe7
            expected = [clearSum, unmute, format]
        case .muteAtMinimum:
            fixture.attenuation = 64
            expected = [clearSum, clearDim, format]
        case .attenuationUnreadable:
            fixture.failRead = 0x26
            expected = [clearSum, clearDim, format]
        case .dimWriteFails:
            fixture.failWrite = 0xe7
            expected = [clearSum, clearDim]
        case .formatReplyLost:
            fixture.sum = 0
            fixture.dim = 0
            fixture.mute = 0
            fixture.loseWriteReply = true
            expected = [format]
        // Muted before the change: muted again when it fails.
        case .mutedFormatFails:
            fixture.sum = 0
            fixture.dim = 0
            fixture.failWrite = 0x25
            expected = [unmute, format, Transfer(0x27, [1])]
        case .mutedFormatReplyLost:
            fixture.sum = 0
            fixture.dim = 0
            fixture.loseWriteReply = true
            expected = [unmute, Transfer(0x27, [1])]
        }
        fixture.writes = []
        fixture.events = []
        await state.editControlOnly(row, to: 6, on: page.unit)
        #expect(fixture.writes == expected && fixture.legacy.isEmpty)
        if scenario == .mutedFormatFails || scenario == .mutedFormatReplyLost { #expect(fixture.mute == 1) }
        let lastWrite = fixture.events.lastIndex { if case .set = $0 { true } else { false } }
        let readback = fixture.events.dropFirst(lastWrite.map { $0 + 1 } ?? 1)
        for query in [Transfer(0x25, [1]), Transfer(0xe8, 0, 2, [1]), Transfer(0xe7, 0, 2, [1]), Transfer(0x27, [1])] {
            #expect(readback.contains(.get(query)))
        }
        let actual = try #require(ControlOnlyPage(state))
        #expect(actual.monitorRows.first { $0.key == .mainFormat }?.value == fixture.format)
        for (control, value, op): (ControlOnlySpeakerSwitch, UInt8, UInt8) in
            [(.sum, fixture.sum, 0xe8), (.dim, fixture.dim, 0xe7), (.mute, fixture.mute, 0x27)] {
            let status = actual.monitorRows.first { $0.key == .speakerSwitch(control) }
            let displayed = value == 1 ? "On" : "Off"
            #expect(status?.displayed == (fixture.failRead == op ? nil : displayed))
            #expect(status?.edit == nil)
        }
    }

    @Test func formatOnlyHelperKeepsItsExistingEdit() async throws {
        let fixture = ControlFixture()
        fixture.supportsClears = false
        let state = await launch(fixture)
        let page = try #require(ControlOnlyPage(state))
        let row = try #require(page.settings[.mainFormat])
        fixture.writes = []
        await state.editControlOnly(row, to: 0, on: page.unit)
        #expect(fixture.writes == [Transfer(0x25, [0])])
        #expect(!fixture.readOps.contains { [0xe8, 0xe7, 0x27, 0x26].contains($0) })
        #expect(ControlOnlyPage(state)?.monitorRows.map(\.key) == [.mainFormat, .headphone(1), .headphone(2)])
    }

    @Test func bootPresencePollBindsDuringCoreAudioDiscovery() async {
        let fixture = ControlFixture()
        let state = AppState()
        state.launchPCIIsPresent = { false }
        var published = false
        state.controlOnlyDiscovery = { published }
        state.controlOnlyNow = { fixture.clock }
        state.controlOnlyTransport = { fixture.probes += 1; return fixture }
        state.launchDiscoveryOperation = {
            await state.pollControlOnlyPresence()
            #expect(fixture.probes == 0)
            published = true
            fixture.token = 0
            fixture.version = 7
            await state.pollControlOnlyPresence()
            fixture.version = 13
            fixture.clock += 2
            await state.pollControlOnlyPresence()
            #expect(state.controlOnly == nil && fixture.events.isEmpty)
            fixture.token = 123
            fixture.clock += 2
            await state.pollControlOnlyPresence()
            #expect(state.controlOnly?.token == 123 && fixture.probes == 1)
            return []
        }
        await state.completeLaunchDiscovery()
        #expect(state.isControlOnlyUnit && fixture.writes == initialHeadphoneRoutes)
    }

    @Test func coreAudioLaunchReplacesControlOnlyUnitAndRetiresItsWriteGate() async throws {
        let fixture = ControlFixture()
        let state = AppState(defaults: fixture.defaults)
        let audioID = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
                                                        productID: 16,
                                                        deviceUID: "launch-race"))
        state.launchPCIIsPresent = { false }
        state.controlOnlyDiscovery = { true }
        state.controlOnlyTransport = { fixture }
        state.makeUSBConnection = { identifier in
            XPCDeviceConnection(identifier: identifier, transport: fixture,
                                settingsStore: DeviceSettingsStore(defaults: fixture.defaults,
                                                                    productID: identifier.productID))
        }
        var replaced: ControlOnlyConnection?
        state.launchDiscoveryOperation = {
            await state.pollControlOnlyPresence()
            replaced = state.controlOnly
            return [.init(audioDeviceID: 812, identifier: audioID, transportType: .usb,
                          name: "Symphony USB Audio")]
        }
        state.launchDiscoveryPending = true
        await state.completeLaunchDiscovery()
        let old = try #require(replaced)
        #expect(state.device is XPCDeviceConnection)
        #expect(!state.isControlOnlyUnit)
        #expect(old.hardwareWriteGate?.allowsWrites == false)
    }

    @Test func standaloneClockUsesOriginalInternalLockRule() throws {
        let updates = try #require(SymphonyIOParameterUpdates(data: Data([
            0, 0, 0xbb, 0x80, 0, 1, 0, 0, 2, 20, 0, 0
        ])))
        let clock = try #require(ControlOnlyClock(Data([0, 0, 0xbb, 0x80, 0]),
                                                  mode: .standalone, updates: updates))
        #expect(clock.measuredRate == 48_000)
        #expect(clock.locked == true)
    }

    @Test func hdClockFollowsVisiblePagesAndValidatedWake() async throws {
        let fixture = ControlFixture()
        fixture.version = 14
        fixture.clockBytes = [0, 0, 0, 0xac, 0x44]
        fixture.clockSource = 1
        fixture.externalLock = 0
        let state = await launch(fixture)
        state.usbMeterWindowVisible = { true }
        func status() -> StatusBarClock {
            StatusBarClock(state: state, observedRate: nil, observedSource: "", observedLock: false)
        }
        #expect(status().rateText == "44.1 kHz" && status().locked == true)
        fixture.clockBytes = [0, 0, 0, 0xbb, 0x80]
        fixture.writes = []
        for area in NavigationArea.visible(forControlOnly: true) {
            state.selectedArea = area
            fixture.clockSource = 2
            fixture.externalLock ^= 1
            fixture.clock += 10
            fixture.events = []
            await state.pollControlOnlyPresence()
            #expect(fixture.events.contains { if case .get(let t) = $0 { t.op == 0x28 } else { false } })
            #expect(status().rateText == "48 kHz" && status().locked == (fixture.externalLock == 1))
        }
        fixture.failRead = 0x28
        fixture.clock += 10
        await state.pollControlOnlyPresence()
        #expect(status().rateText == "—" && status().locked == nil)
        state.suspendTwoUnitReplay()
        fixture.clockBytes = [1, 0, 1, 0x77, 0]
        fixture.failRead = nil
        fixture.clockSource = 1
        state.wakeTwoUnitReplay()
        await state.wakeReconnectTask?.value
        #expect(status().rateText == "96 kHz" && status().locked == true && fixture.writes.isEmpty)
    }

    @Test func bankEvidenceSurvivesRefreshWithoutConnectWrites() async throws {
        let f = ControlFixture()
        f.pid = 14
        f.token = 0
        f.defaults.set(0, forKey: "controlOnlyMeterSource.v1.1234.standalone.1")
        let state = await launch(f)
        #expect(f.events.isEmpty)
        f.token = 1
        await state.pollControlOnlyPresence()
        #expect(f.writes.isEmpty && ControlOnlyPage(state)?.settings[.bank(1)]?.value == 1)
        let page = try #require(ControlOnlyPage(state))
        await page.edit(try #require(page.settings[.bank(1)]), to: 2).value
        let report = state.diagnosticsText
        #expect(report.contains("unit reported at connect: Analog in 1–8 (raw 1)"))
        #expect(report.contains("last set in Maestro: Digital out 1–8 (raw 2) at "))
        f.bankSources[0] = 1
        f.token += 1
        await state.pollControlOnlyPresence()
        #expect(f.writes == [Transfer(0x10, [2])] && f.bankSources[0] == 1)
    }

    @Test func meterBankEditsRememberOnlySuccessfulChoicesPerUnitAndMode() async throws {
        let f = ControlFixture()
        let audio = DeviceSettingsStore(defaults: f.defaults, productID: 0x10, identity: 0x1234,
                                        allowLegacyMigration: false)
        audio.record(.uint32(0), for: PropertyAddress(selector: .metersShowInput, element: 1))
        let audioKey = DeviceSettingsStore.defaultsKey(productID: 0x10, unit: .a, identity: 0x1234)
        let savedAudio = try #require(f.defaults.data(forKey: audioKey))
        let state = await launch(f)
        func select(_ value: UInt8) async throws {
            let page = try #require(ControlOnlyPage(state))
            let row = try #require(page.settings[.bank(1)])
            await page.edit(row, to: value).value
        }
        #expect(f.writes == initialHeadphoneRoutes && f.bankSources[0] == 1)
        try await select(2)
        f.failWrite = 0x10
        try await select(3)
        #expect(ControlOnlyPage(state)?.settings[.bank(1)]?.value == 2)
        f.failWrite = nil
        f.pid = 14
        f.token += 1
        f.writes = []
        await state.pollControlOnlyPresence()
        #expect(f.writes.isEmpty)
        try await select(0)
        f.pid = 9 // Older HD PID, same mode and unit.
        f.token += 1
        f.writes = []
        await state.pollControlOnlyPresence()
        #expect(f.writes == initialHeadphoneRoutes && state.diagnosticsText.contains("(raw 2) at "))
        f.writes = []
        f.pid = 8
        f.token += 1
        await state.pollControlOnlyPresence()
        #expect(f.writes.isEmpty && state.diagnosticsText.contains("(raw 0) at "))
        f.identity = 0x5678
        f.token += 1
        f.writes = []
        f.bankSources[0] = 1
        await state.pollControlOnlyPresence()
        #expect(f.writes.isEmpty && f.bankSources[0] == 1)
        #expect(f.defaults.data(forKey: audioKey) == savedAudio)
    }

    @Test func meterBankEditWithLateIdentityStaysWithItsAttachment() async throws {
        let f = ControlFixture()
        f.pid = 14
        f.identity = nil
        let key = "controlOnlyMeterSource.v1.1234.standalone.1"
        f.defaults.set(3, forKey: key)
        f.defaults.set(0, forKey: "controlOnlyMeterSource.v1.1234.standalone.2")
        let state = await launch(f)
        #expect(f.writes.isEmpty)
        let page = try #require(ControlOnlyPage(state))
        await page.edit(try #require(page.settings[.bank(1)]), to: 0).value
        #expect(f.defaults.integer(forKey: key) == 3)
        f.writes = []
        f.identity = 0x1234
        f.clock += 20 // Learning the identity after connect must not overwrite the other bank.
        await state.pollControlOnlyPresence()
        #expect(f.writes.isEmpty && f.defaults.object(forKey: key) as? Int == 0)

        f.token += 1
        f.identity = nil
        await state.pollControlOnlyPresence()
        let anonymous = try #require(ControlOnlyPage(state))
        await anonymous.edit(try #require(anonymous.settings[.bank(1)]), to: 2).value
        f.token += 1
        f.identity = 0x5678
        f.writes = []
        await state.pollControlOnlyPresence()
        #expect(f.writes.isEmpty && f.defaults.object(forKey: "controlOnlyMeterSource.v1.5678.standalone.1") == nil)
        #expect(f.defaults.object(forKey: key) as? Int == 0)
    }

    @Test func meterBankPickerLabelsWriteFirmwareSourceBytes() async throws {
        // eMetersShowValues, og_source/symphonymk1/ext/SymphonyIO/generic/mAEstroTypes.h:19-37.
        let expected = ["Analog out 1–8": 0, "Analog in 1–8": 1, "Digital out 1–8": 2, "Digital in 1–8": 3,
                        "Analog out 9–16": 4, "Analog in 9–16": 5, "Digital out 9–16": 6,
                        "Analog in 17–24": 9, "Digital out 17–24": 10]
        for (cards, values): ([UInt8], Set<Int>) in [
            ([6, 1], [0, 1, 4, 5]), ([2, 4], [0, 1, 2, 3, 5, 6, 9, 10]),
            ([3, 4], [0, 1, 2, 3, 5, 6, 9, 10])
        ] {
            let f = ControlFixture()
            f.cards = cards
            f.bankSources = [0, 1]
            let state = await launch(f)
            for bank in 1...2 {
                let first = try #require(ControlOnlyPage(state)?.settings[.bank(bank)])
                let labels = expected.filter { values.contains($0.value) }
                #expect(Set(first.choices.map(\.1)) == Set(labels.keys))
                for (label, byte) in labels {
                    let page = try #require(ControlOnlyPage(state))
                    let row = try #require(page.settings[.bank(bank)])
                    let item = try #require(row.choices.first { $0.1 == label })
                    f.writes = []
                    await page.edit(row, to: item.0).value
                    #expect(f.writes == [Transfer(0x10, 0, UInt16(bank - 1), [UInt8(byte)])])
                    #expect(ControlOnlyPage(state)?.settings[.bank(bank)]?.displayed == label)
                }
            }
        }
    }

    @Test func failedBankReadDropsBothChoicesAndRejectsOldMenuEdit() async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        let original = try #require(ControlOnlyPage(state)?.settings[.bank(1)])
        fixture.writes = []
        fixture.failRead = 0xde
        await state.refreshControlOnlySettings(unit)
        #expect(ControlOnlyPage(state)?.settings[.bank(1)] == nil)
        #expect(ControlOnlyPage(state)?.settings[.bank(2)] == nil)
        await state.editControlOnly(original, to: 0, on: unit)
        fixture.failRead = nil
        fixture.clock += 2
        await state.pollControlOnlyPresence()
        #expect(ControlOnlyPage(state)?.settings[.bank(1)]?.value == 1)
        #expect(fixture.writes.isEmpty)
    }

    @Test func olderHelperAndUnreadableSettings() async {
        let fixture = ControlFixture()
        fixture.version = 7
        let state = await launch(fixture)
        #expect(!state.isControlOnlyUnit && state.controlOnlyRows.isEmpty)
        #expect(fixture.reads == 0 && fixture.writes.isEmpty && fixture.legacy.isEmpty)
        for _ in 0..<5 { await state.pollControlOnlyPresence() }
        #expect(fixture.probes == 1)
        fixture.clock += 30
        fixture.version = 8
        fixture.failReads = true
        await state.pollControlOnlyPresence()
        #expect(state.isControlOnlyUnit && state.controlOnlyRows.isEmpty)
        #expect(state.controlOnlyMeasuredRate == nil && fixture.writes.isEmpty)
    }

    @Test func bootTokenAndMissingReadsRecover() async {
        let fixture = ControlFixture()
        fixture.token = 0
        let state = await launch(fixture)
        #expect(fixture.reads == 0 && fixture.writes.isEmpty && state.controlOnly == nil)
        fixture.token = 10
        fixture.slotFailures = 4
        await state.pollControlOnlyPresence()
        for (delay, next) in [(2, false), (4, false), (8, false), (15, true)] {
            #expect(!state.controlOnlyRows.contains { $0.id == "Input 1 gain" })
            let before = fixture.reads
            fixture.clock += Double(delay) - 0.1
            await state.pollControlOnlyPresence()
            #expect(fixture.reads == before)
            fixture.clock += 0.1
            await state.pollControlOnlyPresence()
            #expect(fixture.reads > before)
            #expect(state.controlOnlyRows.contains { $0.id == "Input 1 gain" } == next)
        }
        #expect(fixture.writes == initialHeadphoneRoutes)
    }

    @Test func frontPanelGainAndLostReply() async throws {
        let fixture = ControlFixture()
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        state.usbMeterWindowVisible = { true }
        state.selectedArea = .output
        fixture.gain = 41
        fixture.clock += 10
        let count = fixture.reads
        await state.pollControlOnlyPresence()
        #expect(fixture.reads == count + 1)
        fixture.clock += 10
        state.selectedArea = .input
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyRows.first { $0.id == "Input 1 gain" }?.value == 41)
        #expect(Array(fixture.readOps.suffix(fixture.reads - count)) == [0x51,0x51,0xc3,0xc4])
        #expect(fixture.writes == initialHeadphoneRoutes)
        fixture.loseWriteReply = true
        let row = try #require(state.controlOnlyRows.first { $0.id == "Use Loop Sync" })
        await state.editControlOnly(row, to: 0, on: unit)
        #expect(state.controlOnlyRows.first { $0.id == row.id }?.value == 0)
    }

    @Test func missingGainRetriesWithBothSlotsKnown() async {
        let fixture = ControlFixture()
        fixture.omitGainOnce = true
        let state = await launch(fixture)
        // An unrelated missing read does not keep the saved headphone source
        // from being put back (the original had no such condition).
        #expect(fixture.writes == initialHeadphoneRoutes)
        #expect(!state.controlOnlyRows.isEmpty && !state.controlOnlyRows.contains { $0.id == "Input 1 gain" })
        fixture.clock += 2
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyRows.first { $0.id == "Input 1 gain" }?.value == 37)
        #expect(fixture.writes == initialHeadphoneRoutes)
    }

    @Test func micDepartureConfirmsPhantomOff() async throws {
        for stuck in [true, false] {
            let fixture = ControlFixture()
            fixture.phantom = 1
            fixture.keepPhantomOn = stuck
            let state = await launch(fixture)
            let unit = try #require(state.controlOnly)
            let row = try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" })
            fixture.events = []
            fixture.writes = []
            await state.editControlOnly(row, to: 1, on: unit)
            let off = Transfer(0xc6, 0, 0, [0])
            let cleanup = insertWrites([0, 0, 0, 0, 2, 0, 0, 128], enabled: 0)
                + [Transfer(0x20, 0x8000, 0, [1, 0])]
            #expect(fixture.writes == (stuck ? [off] : [off] + cleanup))
            // The new level's trim is read first, before anything is written.
            #expect(Array(fixture.events.prefix(3)) == [.get(Transfer(0x20, 0x8001, 0, [2])), .set(off), .get(Transfer(0xc6, [1]))])
            let current = try #require(state.controlOnlyRows.first { $0.id == row.id })
            #expect(current.value == (stuck ? 3 : 1))
            if !stuck { await state.editControlOnly(current, to: 3, on: unit) }
            #expect(state.controlOnlyRows.first { $0.id == "Input 1 phantom power" }?.value == (stuck ? 1 : 0))
        }
    }

    @Test func preampTypeEditWithStaleLineReading() async throws {
        let fixture = ControlFixture()
        fixture.inputType = 1
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        let row = try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" })
        fixture.writes = []
        fixture.inputType = 3
        fixture.phantom = 1
        await state.editControlOnly(row, to: 2, on: unit)
        #expect(fixture.writes == [Transfer(0xc6, [0])] + insertWrites([0, 0, 0, 0, 2, 0, 0, 128], enabled: 0)
                + [Transfer(0x20, 0x8000, 0, [2, 0])])
        #expect(fixture.phantom == 0)
    }

    @Test func hdHeadphoneEditsReadBothNibblesAndRouteOnlyTheEditedPair() async throws {
        let f = ControlFixture()
        f.cards = [3, 7]
        let state = await launch(f)
        let unit = try #require(state.controlOnly)
        for (number, saved, packed, dest) in [(1, UInt8(0xa2), UInt8(0xaf), UInt8(224)), (2, 0x17, 0xf7, 226)] {
            let row = try #require(state.controlOnlyRows.first { $0.id == "Headphone \(number) source" })
            #expect(row.area == .output && row.choices.map(\.0) == Array(0...15))
            f.headphones = saved // sibling changed since the last refresh
            f.events = []
            await state.editControlOnly(row, to: 15, on: unit)
            #expect(f.headphoneEditReads == number)
            // A verified read, then the edit's own read, then the writes.
            #expect(Array(f.events.prefix(5)) == [.get(Transfer(0x54, [1])), .get(Transfer(0x54, [1])),
                .set(Transfer(0x54, [packed])),
                .set(Transfer(0x31, [dest, 30])), .set(Transfer(0x31, [dest + 1, 31]))])
            #expect(f.events.dropFirst(5).allSatisfy { if case .get = $0 { true } else { false } })
            #expect(state.controlOnlyRows.first { $0.id == row.id }?.value == 15)
        }
    }

    @Test func failedHeadphoneEditReadsBackTheStoredAssignment() async throws {
        for op: UInt8 in [0x54, 0x31] {
            let f = ControlFixture()
            let state = await launch(f)
            let row = try #require(state.controlOnlyRows.first { $0.id == "Headphone 1 source" })
            f.headphones = 0x21
            f.failWrite = op
            f.events = []
            await state.editControlOnly(row, to: 7, on: try #require(state.controlOnly))
            #expect(f.events.filter { $0 == .get(Transfer(0x54, [1])) }.count == 3)
            let actual = try #require(state.controlOnlyRows.first { $0.id == row.id })
            #expect(actual.value == (op == 0x54 ? 1 : 7))
            let retry = try #require(state.controlOnlyFailedEdits[actual.id])
            f.failWrite = nil
            f.writes = []
            await state.editControlOnly(actual, to: retry, on: try #require(state.controlOnly))
            #expect(f.writes == [Transfer(0x54, [0x27]), Transfer(0x31, [224, 14]), Transfer(0x31, [225, 15])])
            #expect(state.controlOnlyFailedEdits[row.id] == nil)
        }
    }

    @Test func hdConnectUsesOnlyFittedPairsAndRetriesAnUnreadAssignment() async throws {
        let f = ControlFixture()
        f.failRead = 0x54
        let state = await launch(f)
        #expect(f.writes.isEmpty)
        f.failRead = nil
        f.headphones = 0xf3 // slot two is a Mic Pre and has no output pair 15
        f.clock += 2
        await state.pollControlOnlyPresence()
        #expect(f.writes == Array(initialHeadphoneRoutes.prefix(2)))
        let row = try #require(state.controlOnlyRows.first { $0.id == "Headphone 1 source" })
        #expect(row.choices.map(\.0) == Array(0...7))
        f.token += 1
        f.headphones = 0x23
        state.wakeRetryInterval = .milliseconds(1)
        state.wakeRetryLimit = 2
        state.suspendTwoUnitReplay()
        state.wakeTwoUnitReplay()
        await state.wakeReconnectTask?.value
        #expect(f.writes == Array(initialHeadphoneRoutes.prefix(2)) + initialHeadphoneRoutes)
    }

    @Test func insertsAreReadAndRebuiltOnBothModes() async throws {
        for pid: UInt16 in [14, 15] {
            let f = ControlFixture()
            f.pid = pid
            let state = await launch(f)
            let unit = try #require(state.controlOnly)
            func row(_ id: String) -> ControlOnlySetting? { state.controlOnlyRows.first { $0.id == id } }
            let insert = try #require(row("Input 1 Insert"))
            #expect(insert.value == 2 && row("Input 2 Insert")?.value == 5)
            #expect(row("Input 3 Insert") == nil && row("Input 1 Insert return")?.value == 1)
            #expect(f.events.filter { event in
                if case .get(let r) = event { return r.op == 0xc8 }
                return false
            } == (0..<8).map { .get(Transfer(0xc8, 0, $0, [1])) })
            f.writes = []
            await state.editControlOnly(insert, to: 5, on: unit) // channel two owns this insert
            #expect(f.writes.isEmpty)
            await state.editControlOnly(insert, to: 7, on: unit)
            #expect(f.writes == insertWrites([0, 0, 0, 0, 2, 0, 1, 128], enabled: 1))
            #expect(row(insert.id)?.value == 7)
            f.writes = []
            await state.editControlOnly(try #require(row("Input 1 Insert return")), to: 0, on: unit)
            #expect(f.writes == [Transfer(0xc9, [0])] && row("Input 1 Insert return")?.value == 0)
            f.writes = []
            await state.editControlOnly(try #require(row(insert.id)), to: 0, on: unit)
            #expect(f.writes == insertWrites([0, 0, 0, 0, 2, 0, 0, 128], enabled: 0))
            f.failWrite = 0xc8
            f.masks[3] = 1
            await state.editControlOnly(try #require(row(insert.id)), to: 1, on: unit)
            #expect(row(insert.id)?.value == 4)
            f.failWrite = 0xc9
            await state.editControlOnly(try #require(row(insert.id)), to: 1, on: unit)
            #expect(row(insert.id)?.value == 1 && row("Input 1 Insert return")?.value == 0)
        }
    }

    @Test func headphoneConnectFailureRemainsInReportAfterUserEdit() async throws {
        let f = ControlFixture()
        f.failRouteDestination = 227
        let state = await launch(f)
        let page = try #require(ControlOnlyPage(state))
        f.failRouteDestination = nil
        let row = try #require(page.settings[.headphone(2)])
        await page.edit(row, to: 1).value
        #expect(state.diagnosticsText.contains("headphone source re-write: 3 of 4"))
        #expect(state.diagnosticsText.contains("failed destination 227"))
    }

    @Test func partialHeadphoneRecallRetriesOnlyTheMissingSide() async throws {
        let f = ControlFixture()
        f.failRouteDestination = 225
        let state = await launch(f)
        #expect(f.writes == initialHeadphoneRoutes)
        // An unrelated edit must not replay the routes or discard the owed right side.
        f.failRouteDestination = nil
        let row = try #require(state.controlOnlyRows.first { $0.id == "Use Loop Sync" })
        await state.editControlOnly(row, to: 0, on: try #require(state.controlOnly))
        #expect(f.writes == initialHeadphoneRoutes + [Transfer(0x53, [0])])
        f.clock += 15
        await state.pollControlOnlyPresence()
        #expect(f.writes == initialHeadphoneRoutes + [Transfer(0x53, [0]), Transfer(0x31, [225, 7])])
        await state.reconnectHardware()
        #expect(f.writes.count == 6)
    }

    @Test func earlierVersionEightHelperKeepsItsOriginalControls() async throws {
        let f = ControlFixture()
        f.supportsHeadphonesAndInserts = false
        let state = await launch(f)
        #expect(!state.controlOnlyRows.contains { $0.id.contains("Insert") || $0.id.contains("Headphone") })
        #expect(f.writes.isEmpty && !f.readOps.contains(0x54) && !f.readOps.contains(0xc8) && !f.readOps.contains(0xc9))
        let level = try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" })
        await state.editControlOnly(level, to: 1, on: try #require(state.controlOnly))
        #expect(f.writes == [Transfer(0xc6, [0]), Transfer(0x20, 0x8000, 0, [1, 0])])
    }

    @Test func incompleteInsertTableCannotClearOtherChannels() async throws {
        let f = ControlFixture()
        f.pid = 14
        f.failRead = 0xc8
        let state = await launch(f)
        #expect(!state.controlOnlyRows.contains { $0.id == "Input 1 Insert" })
        let unit = try #require(state.controlOnly)
        let level = try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" })
        await state.editControlOnly(level, to: 1, on: unit)
        #expect(f.writes == [Transfer(0xc6, [0])] && f.inputType == 3)
        f.failRead = nil
        f.cards = [1, 3] // wrong slot
        f.token += 1
        f.events = []
        await state.pollControlOnlyPresence()
        #expect(!state.controlOnlyRows.contains { $0.id.contains("Insert") })
        #expect(!f.events.contains {
            if case .get(let t) = $0 { return [0xc8, 0xc9].contains(t.op) }
            return false
        })
    }

    @Test func instrumentDepartureClearsOnlyItsInsertAndGroup() async throws {
        let f = ControlFixture()
        f.pid = 14
        f.inputType = 4
        let state = await launch(f)
        let level = try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" })
        await state.editControlOnly(level, to: 2, on: try #require(state.controlOnly))
        #expect(f.writes == insertWrites([0, 0, 0, 0, 2, 0, 0, 128], enabled: 0)
                + [Transfer(0x20, 0x8000, 0, [2, 0])])
    }

    /// The original frees the insert on every change to a line level and sends
    /// the trim stored for the new level; the firmware stores a 127 as a trim.
    @Test func lineLevelChangeFreesInsertAndCarriesStoredTrim() async throws {
        let key = ControlFixture.typeTrimKey
        let cases: [(stored: UInt8?, target: UInt8, sent: UInt8)] = [
            (5, 2, 5),        // -10 dBV with +0.5 dB stored keeps it
            (127, 2, 0),      // a 127 an earlier Maestro left becomes 0 dB
            (0xec, 2, 0xec),  // -2.0 dB, the lowest trim, is kept
            (21, 2, 0),       // +2.1 dB is out of range
            (40, 0, 40),      // Variable 20 dB is kept
            (nil, 2, 0),      // nothing stored
        ]
        for c in cases {
            let f = ControlFixture()
            f.inputType = 1 // +4 dBu, with insert 2 still assigned to channel 1
            if let stored = c.stored { f.typeTrims[key(0x8000 | UInt16(c.target), 0)] = stored }
            let state = await launch(f)
            let level = try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" })
            f.writes = []
            await state.editControlOnly(level, to: c.target, on: try #require(state.controlOnly))
            #expect(f.writes == insertWrites([0, 0, 0, 0, 2, 0, 0, 128], enabled: 0)
                    + [Transfer(0x20, 0x8000, 0, [c.target, c.sent])], "\(c)")
        }

        // Mic still sends the do-not-set byte; outputs carry their stored trim.
        let f = ControlFixture()
        f.inputType = 1
        f.typeTrims[key(0x0002, 1)] = 127
        f.typeTrims[key(0x0002, 2)] = 0x14
        let state = await launch(f)
        let unit = try #require(state.controlOnly)
        f.writes = []
        await state.editControlOnly(try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" }), to: 3, on: unit)
        #expect(f.writes == [Transfer(0x20, 0x8000, 0, [3, 127]), Transfer(0xc7, [0])])
        for (number, sent) in [(2, UInt8(0)), (3, 0x14)] {
            f.writes = []
            let row = try #require(state.controlOnlyRows.first { $0.id == "Output \(number) analog level" })
            await state.editControlOnly(row, to: 2, on: unit)
            #expect(f.writes == [Transfer(0x20, 0, UInt16(number - 1), [2, sent])])
        }
    }

    /// As the original, a change to Mic or Instrument from another level takes
    /// the channel out of its gain group after the type write; a change to a
    /// line level does not.
    @Test func preampTargetsLeaveTheGainGroup() async throws {
        for (from, to, expected) in [
            (UInt8(3), UInt8(4), [Transfer(0xc6, [0]), Transfer(0x20, 0x8000, 0, [4, 127]), Transfer(0xc7, [0])]),
            (4, 3, [Transfer(0x20, 0x8000, 0, [3, 127]), Transfer(0xc7, [0])]),
            (4, 1, insertWrites([0, 0, 0, 0, 2, 0, 0, 128], enabled: 0) + [Transfer(0x20, 0x8000, 0, [1, 0])]),
        ] {
            let f = ControlFixture()
            f.inputType = from
            let state = await launch(f)
            f.writes = []
            let level = try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" })
            await state.editControlOnly(level, to: to, on: try #require(state.controlOnly))
            #expect(f.writes == expected, "\(from) to \(to)")
        }
    }

    /// The new level's trim is read before anything is written, so a failed
    /// read leaves 48 V, the insert and the level as they were.
    @Test func failedTrimReadChangesNothing() async throws {
        let f = ControlFixture()
        f.phantom = 1
        let state = await launch(f)
        f.writes = []
        f.failRead = 0x20
        let level = try #require(state.controlOnlyRows.first { $0.id == "Input 1 analog level" })
        await state.editControlOnly(level, to: 2, on: try #require(state.controlOnly))
        #expect(f.writes.isEmpty && f.phantom == 1 && f.inputType == 3)
    }

    @Test func sameIDBridgeReturn() async throws {
        let fixture = ControlFixture()
        let state = AppState()
        let id = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID, productID: 16, deviceUID: "bridge-fixture"))
        state.launchDiscoveryOperation = { [.init(audioDeviceID: 811, identifier: id, transportType: .thunderbolt, name: "Bridge")] }
        state.launchDiscoveryPending = true
        await state.completeLaunchDiscovery()
        state.controlOnlyDiscovery = { true }
        state.controlOnlyTransport = { fixture }
        var switched = false
        state.reconnectOperation = { switched = true }
        state.bridgeWatchProbe = { $0 == 811 }
        await state.pollControlOnlyPresence()
        #expect(state.isControlOnlyUnit)
        let watch = try #require(state.thunderboltWatchTask)
        let deadline = Task { try await Task.sleep(for: .seconds(8)); watch.cancel() }
        defer { deadline.cancel() }
        await watch.value
        for _ in 0..<20 where !switched { await Task.yield() }
        #expect(switched)
    }

    @Test func registrySkipsJAM() async {
        let fixture = ControlFixture()
        let state = AppState()
        var standalone = false
        state.controlOnlyDiscovery = {
            IOUSBHostDiscovery.hasControlOnlyUnit { match in
                let pid = match["idProduct"] as? Int
                if pid == 14, standalone { fixture.pid = 14; return true }
                guard pid == 9 else { return false }
                let properties = match["IOPropertyMatch"] as? [String: String]
                fixture.pid = 9
                return properties?["USB Product Name"].map { $0 == "JAM" } ?? true
            }
        }
        state.controlOnlyTransport = { fixture.probes += 1; return fixture }
        state.launchDiscoveryOperation = { [] }
        state.launchDiscoveryPending = true
        await state.completeLaunchDiscovery()
        #expect(!state.isControlOnlyUnit && fixture.probes == 0 && fixture.reads == 0)
        standalone = true
        await state.pollControlOnlyPresence()
        #expect(state.controlOnly?.identifier.productID == 14)
        #expect(fixture.writes.isEmpty && fixture.legacy.isEmpty)
    }

    @Test func userEditsAndDiagnostics() async throws {
        let fixture = ControlFixture()
        // The same physical unit in USB Audio has different, saved meter settings.
        let defaults = UserDefaults.standard
        let key = DeviceSettingsStore.defaultsKey(productID: 0x10, unit: .a, identity: 0x1234)
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let audioStore = DeviceSettingsStore(defaults: defaults, productID: 0x10,
                                             identity: 0x1234, allowLegacyMigration: false)
        audioStore.record(.uint32(0), for: PropertyAddress(selector: .peakHoldMode))
        let savedAudio = try #require(defaults.data(forKey: key))
        let state = await launch(fixture)
        let unit = try #require(state.controlOnly)
        #expect(state.controlOnlyRows.first { $0.id == "Peak hold" }?.value == 1)
        // Expected bytes are independent of the property mapper and request builders.
        let edits: [(String, UInt8, [Transfer])] = [
            ("Peak hold", 2, [Transfer(0x11, 0, 0, [2])]),
            ("Over hold", 1, [Transfer(0x12, 0, 0, [1])]),
            ("Meter bank 1", 3, [Transfer(0x10, 0, 0, [3])]),
            ("Meter bank 2", 1, [Transfer(0x10, 0, 1, [1])]),
            ("Module 1 optical format", 0, [Transfer(0x34, 0, 0, [0])]),
            ("Module 1 coax replaces", 3, [Transfer(0x35, 0, 0, [3])]),
            ("Module 1 coax mirrors", 3, [Transfer(0x36, 0, 0, [3])]),
            // Input 3 is on the Mic Pre: a line level frees its insert first.
            ("Input 3 analog level", 2, insertWrites([0, 1, 0, 0, 2, 0, 0, 128], channel: 2, enabled: 0)
                + [Transfer(0x20, 0x8000, 2, [2, 0])]),
            ("Output 2 analog level", 2, [Transfer(0x20, 0, 1, [2, 0xf7])]),
            ("Input 3 trim", 0xf6, [Transfer(0x20, 0x8000, 2, [1, 0xf6])]),
            ("Output 2 trim", 5, [Transfer(0x20, 0, 1, [1, 5])]),
            ("Input 3 digital reference", 4, [Transfer(0x21, 0x8000, 2, [4])]),
            ("Output 2 digital reference", 4, [Transfer(0x21, 0, 1, [4])]),
            ("Input 3 soft limit", 1, [Transfer(0x22, 0, 2, [1])]),
            ("Input 1 gain", 42, [Transfer(0xc3, 0, 0, [42])]),
            ("Input 2 gain", 43, [Transfer(0xc4, 0, 1, [43])]),
            ("Input 2 polarity invert", 1, [Transfer(0xc5, 0, 1, [1])]),
            ("Input 1 phantom power", 1, [Transfer(0xc6, 0, 0, [1])]),
            ("Input 1 high-pass filter", 1, [Transfer(0xca, 0, 0, [1])]),
            ("Input 2 gain group", 3, [Transfer(0xc7, 0, 1, [3])]),
            ("Use Loop Sync", 0, [Transfer(0x53, 0, 0, [0])])
        ]
        fixture.refuse = true
        for (name, value, expected) in edits {
            let row = try #require(state.controlOnlyRows.first { $0.id == name })
            let before = fixture.writes.count
            fixture.events = []
            await state.editControlOnly(row, to: value, on: unit)
            let actual = try #require(ControlOnlyPage(state)?.settings[row.key])
            let refused = try #require(expected.first) // the first refusal ends the edit
            #expect(Array(fixture.writes.dropFirst(before)) == [refused], "\(name)")
            #expect(actual.value == row.value && actual.revision != row.revision)
            #expect(fixture.events.contains(.set(refused)) && fixture.events.last != .set(refused))
        }
        fixture.refuse = false
        fixture.refusalCount = 0
        for (name, value, expected) in edits {
            let row = try #require(state.controlOnlyRows.first { $0.id == name }, "\(name)")
            let count = fixture.writes.count
            await state.editControlOnly(row, to: value, on: unit)
            #expect(Array(fixture.writes.dropFirst(count)) == expected, "\(name)")
        }
        #expect(fixture.legacy.isEmpty)
        #expect(defaults.data(forKey: key) == savedAudio)
        fixture.refuse = true
        let row = try #require(state.controlOnlyRows.first { $0.id == "Use Loop Sync" })
        await state.editControlOnly(row, to: 1, on: unit)
        #expect(fixture.writes.last == Transfer(0x53, 0, 0, [1]))
        #expect(state.controlOnlyRows.first { $0.id == row.id }?.displayed == "On")
        await state.pollControlOnlyPresence()
        #expect(!state.diagnosticsText.contains("Hardware ID: 1234"))
        for field in ["Pro Tools HD", "0x0F", "4.5.6", "96000 Hz", "Input 1 gain: 37 dB", "setProperty 0x53: 1"] {
            #expect(state.diagnosticsText.contains(field), "\(field)")
        }
        #expect(!state.diagnosticsText.contains("Units:"))
    }
}
}

// Wait for an actual request and hold its reply until the test releases it.
@MainActor private final class HD2Hold {
    private let entered = AsyncStream<Void>.makeStream()
    private let release = AsyncStream<Void>.makeStream()

    func pause() async {
        entered.continuation.yield()
        for await _ in release.stream { break }
    }

    func waitForEntry() async throws {
        let deadline = Task {
            try await Task.sleep(for: .seconds(3))
            entered.continuation.finish()
            resume()
        }
        defer { deadline.cancel() }
        var iterator = entered.stream.makeAsyncIterator()
        let signal = await iterator.next()
        try #require(signal != nil, "The expected transfer never reached the hold")
    }

    func resume() { release.continuation.finish() }
}

// The scripted helper keeps the registers per device. Each factory call gives
// the app a new peer that latches its first nonzero token, as Mach does.
@MainActor private final class HD2Bus {
    let a = ControlFixture(), b = ControlFixture()
    var ids: [UInt64] = [2, 1]
    var current: UInt64? = 1
    var selected: UInt64?
    var picks: [UInt64] = []
    var token: UInt64 = 401
    // A dead peer is different from one unanswered status request.
    nonisolated let connected = OSAllocatedUnfairLock(initialState: true)
    var online: Bool {
        get { connected.withLock { $0 } }
        set { connected.withLock { $0 = newValue } }
    }
    var refuse = false, slow = false
    var listingFails = false, listingFailureReplies = 0
    var version: UInt64 = 16
    var rejectedTransfers = 0
    var holdWrite: (() async -> Void)?
    var noReply = false
    var heldRead: (UInt8, HD2Hold)?
    var heldWrite: (UInt8, HD2Hold)?
    var heldReceipt: HD2Hold?
    var missStatus = false
    var statusCount = 0

    init() {
        b.identity = 0x5678
        b.headphones = 0x10
        b.hpLevels = [11, 12]
    }

    func launch() async -> AppState {
        let state = AppState(defaults: a.defaults)
        state.launchDiscoveryOperation = { [] }
        state.launchPCIIsPresent = { false }
        state.controlOnlyDiscovery = { true }
        state.controlOnlyNow = { self.a.clock }
        state.controlOnlyTransport = { HD2Peer(self) }
        state.launchDiscoveryPending = true
        await state.completeLaunchDiscovery()
        return state
    }

    func attach(_ id: UInt64?) {
        current = id
        token += 1
    }

    var device: ControlFixture? {
        guard let current else { return nil }
        return current == 1 ? a : b
    }

    func status() -> XPCHelperVersionReply? {
        statusCount += 1
        guard online, !missStatus else { return nil }
        if listingFails { listingFailureReplies += 1 }
        let list = ids.map { id in
            let pid = id == 1 ? a.pid : b.pid
            let location: UInt32 = id == 1 ? 0x1000 : id == 2 ? 0x2000 : 0
            return ControlOnlyUnitInfo(registryID: id, locationID: location, productID: pid,
                                       mode: USBMode(productID: pid)!, isCurrent: current == id)
        }
        return XPCHelperVersionReply(version: version, followFrontPanel: false,
            controlOnlyProductID: device?.pid, controlOnlyMode: device.flatMap { USBMode(productID: $0.pid) },
            controlOnlyIdentity: device?.identity, controlOnlyHeadphonesAndInserts: true,
            controlOnlyMainOutputFormat: true, controlOnlyMainOutputClears: true,
            controlOnlyMonitor: true, controlOnlyMeters: true, token: current == nil ? 0 : token,
            firmware: "4.5.6", controlOnlyUnits: version >= 16 ? list : [],
            controlOnlyCurrentRegistryID: version >= 16 ? current : nil, controlOnlySelectedRegistryID: selected,
            controlOnlyListingFailed: listingFails)
    }
}

@MainActor private final class HD2Peer: XPCTransport {
    private let bus: HD2Bus
    private var token: UInt64 = 0
    nonisolated var isConnected: Bool { bus.connected.withLock { $0 } }
    nonisolated init(_ bus: HD2Bus) { self.bus = bus }

    func helperVersionInfo() async -> XPCHelperVersionReply? {
        let reply = bus.status()
        if token == 0 { token = reply?.token ?? 0 }
        return reply
    }

    func selectControlOnlyUnit(registryID: UInt64) async -> Bool {
        bus.picks.append(registryID)
        guard !bus.refuse, bus.ids.contains(registryID) else { return false }
        bus.selected = registryID
        if !bus.slow, bus.current != registryID { bus.attach(registryID) }
        return true
    }

    func selectControlOnlyUnitResult(registryID: UInt64) async -> ControlOnlySelectionResult {
        await bus.heldReceipt?.pause()
        if bus.noReply {
            bus.picks.append(registryID)
            return .noReply
        }
        return await selectControlOnlyUnit(registryID: registryID) ? .accepted : .refused
    }

    private func endpoint() throws -> ControlFixture {
        guard token != 0, bus.token == token, let device = bus.device else {
            bus.rejectedTransfers += 1
            throw DeviceConnectionError.notConnected
        }
        return device
    }

    func sendControlOnlyGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        let reply = try await endpoint().sendControlOnlyGetProperty(bRequest: bRequest, wValue: wValue, wIndex: wIndex, dataLength: dataLength)
        if let (op, hold) = bus.heldRead, bRequest == op { await hold.pause() }
        return reply
    }

    func sendControlOnlySetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        let write: (UInt8, UInt16, UInt16, Data) throws -> Void = try endpoint().sendControlOnlySetProperty
        try write(bRequest, wValue, wIndex, data)
        if let (op, hold) = bus.heldWrite, bRequest == op { await hold.pause() }
        if bRequest == 0x53 { await bus.holdWrite?() }
    }

    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws { throw DeviceConnectionError.notConnected }
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply { throw DeviceConnectionError.notConnected }
    func getSoftwareMeterLevels() async -> (Float, Float)? { nil }
    nonisolated func setSwReturnMute(_ muted: Bool) {}
    nonisolated func setSwReturnLevel(_ dB: Double) {}
    nonisolated func setSwReturnProcessing(_ enabled: Bool) {}
    nonisolated func resetAudioOutput() {}
    nonisolated func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {}
}

extension StandardDefaultsSuites.ControlOnlyTests {
    @Test func hd2_27_startupPickerWaitsThenBindsFromProbe() async throws {
        let bus = HD2Bus()
        bus.current = nil
        let state = await bus.launch()
        #expect(state.controlOnly == nil && state.controlOnlyUnits.count == 2)
        #expect(!state.controlOnlyUnitPickerVisible && state.controlOnlyPickerSelection == 0)
        let initialStatus = state.statusMessage
        bus.a.clock = 2
        await state.pollControlOnlyPresence()
        #expect(!state.controlOnlyUnitPickerVisible && state.statusMessage == initialStatus)
        // The page must be told: it redraws for an observed change, not for the time.
        let redraw = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = state.controlOnlyUnitPickerVisible } onChange: { redraw.withLock { $0 = true } }
        bus.a.clock = 3
        #expect(!state.controlOnlyUnitPickerVisible, "the time alone shows nothing")
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyUnitPickerVisible && redraw.withLock { $0 })
        // Progress text is checked on the model only. The offscreen view
        // checks the rendered picker and dispatches the second segment.
        #expect(state.statusMessage == "Connecting to a Symphony…")
        #expect(state.controlOnlyPickerSelection == 0 && ControlOnlyPage(state) == nil)

        // This is the actual detail router, so a missing startup branch cannot
        // pass by checking only the model.
        let (window, host) = offscreenWindow(DetailView(area: .input).environment(state), width: 1000, height: 600)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        #expect(DetailView.destination(for: .appSettings, state: state) == .appSettings)
        let picker = try #require(controlOnlyPicker(in: host))
        #expect(picker.isEnabled && picker.isEnabled(forSegment: 0) && picker.isEnabled(forSegment: 1))
        #expect(picker.label(forSegment: 0) == "Symphony 1")
        #expect(picker.label(forSegment: 1) == "Symphony 2")

        let second = try #require(state.controlOnlyUnits.last)
        picker.selectedSegment = 1
        picker.sendAction(picker.action, to: picker.target)
        #expect(state.controlOnlyPickerSelection == second.registryID, "a pick is marked at once")
        for _ in 0..<20 { await Task.yield() }
        #expect(state.controlOnlyPending == nil && state.controlOnly?.token == bus.token)
        #expect(state.controlOnlyPickerSelection == second.registryID)
    }

    @Test func hd2_28_startupOneUnitAndLegacyHelperStayOrigin() async {
        for (count, version) in [(1, UInt64(16)), (2, UInt64(15))] {
            let bus = HD2Bus()
            bus.current = nil
            bus.ids = Array(1...count).map(UInt64.init)
            bus.version = version
            let state = await bus.launch()
            let initialStatus = state.statusMessage
            for time in [1.0, 3.0, 5.0] {
                bus.a.clock = time
                await state.pollControlOnlyPresence()
                #expect(state.controlOnly == nil && state.controlOnlyPending == nil)
                #expect(!state.controlOnlyUnitPickerVisible && state.controlOnlyUnits.isEmpty)
                #expect(state.statusMessage == initialStatus)
            }
            #expect(bus.a.reads == 0 && bus.b.reads == 0)
            state.statusMessage = "unchanged"
            bus.online = false
            await state.pollControlOnlyPresence()
            #expect(state.statusMessage == "unchanged", "no reply changes nothing with one unit")
        }
    }

    @Test func hd2_29_startupEndingStatesClearTransientSelection() async throws {
        // Fewer than two listed units.
        let fewer = HD2Bus(); fewer.current = nil
        let fewerState = await fewer.launch()
        fewer.a.clock = 3
        await fewerState.pollControlOnlyPresence()
        fewer.slow = true
        await fewerState.selectControlOnlyUnit(try #require(fewerState.controlOnlyUnits.last))?.value
        fewer.ids = [1]
        await fewerState.pollControlOnlyPresence()
        #expect(fewerState.controlOnlyPending == nil && fewerState.controlOnlyUnits.isEmpty && !fewerState.controlOnlyUnitPickerVisible)

        // Helper gone.
        let gone = HD2Bus(); gone.current = nil
        let goneState = await gone.launch()
        gone.a.clock = 3
        await goneState.pollControlOnlyPresence()
        #expect(goneState.controlOnlyUnitPickerVisible)
        gone.slow = true
        await goneState.selectControlOnlyUnit(try #require(goneState.controlOnlyUnits.last))?.value
        gone.online = false
        await goneState.pollControlOnlyPresence()
        #expect(goneState.statusMessage == "Symphony disconnected")
        #expect(goneState.controlOnlyPending == nil && goneState.controlOnlyUnits.isEmpty && !goneState.controlOnlyUnitPickerVisible)

        // Core Audio winning discovery uses the same clear path for USB Audio
        // and ThunderBridge. No startup picker may remain above the new unit.
        let audio = HD2Bus(); audio.current = nil
        let audioState = await audio.launch()
        audio.a.clock = 3
        await audioState.pollControlOnlyPresence()
        audio.slow = true
        await audioState.selectControlOnlyUnit(try #require(audioState.controlOnlyUnits.last))?.value
        let audioID = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
                                                        productID: 16, deviceUID: "startup-audio"))
        audioState.makeUSBConnection = { identifier in
            XPCDeviceConnection(identifier: identifier, transport: ControlFixture(),
                                settingsStore: DeviceSettingsStore())
        }
        #expect(audioState.connectAtLaunch([.init(audioDeviceID: 814, identifier: audioID,
                                                  transportType: .usb, name: "Symphony USB Audio")]))
        #expect(audioState.controlOnlyPending == nil && audioState.controlOnlyUnits.isEmpty && !audioState.controlOnlyUnitPickerVisible)

        // Device-list reconnect is another Core Audio ownership route. It must
        // clear a live pending pick before the reconnect callback runs.
        let listedAudio = HD2Bus(); listedAudio.current = nil
        let listedState = await listedAudio.launch()
        listedAudio.a.clock = 3
        await listedState.pollControlOnlyPresence()
        listedAudio.slow = true
        await listedState.selectControlOnlyUnit(try #require(listedState.controlOnlyUnits.last))?.value
        let listedID = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
                                                         productID: 16, deviceUID: "device-list-audio-29"))
        listedState.outputDevices.discover = {
            [.init(audioDeviceID: 915, identifier: listedID, transportType: .usb, name: "USB Audio")]
        }
        listedState.outputDevices.reconnect = { _ in }
        listedState.handleHardwareDeviceListChanged()
        #expect(listedState.controlOnlyPending == nil && listedState.controlOnlyUnits.isEmpty &&
                !listedState.controlOnlyUnitPickerVisible)

        // A startup pick that binds clears the transient state as well.
        let bound = HD2Bus(); bound.current = nil
        let boundState = await bound.launch()
        bound.a.clock = 3
        await boundState.pollControlOnlyPresence()
        await boundState.selectControlOnlyUnit(try #require(boundState.controlOnlyUnits.last))?.value
        #expect(boundState.controlOnlyPending == nil && boundState.controlOnly != nil)
    }

    @Test func hd2_30_boundRestartShowsPickerAndCanPickOther() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        bus.attach(nil)
        bus.a.clock = 0
        await state.pollControlOnlyPresence()
        #expect(state.controlOnly == nil && state.controlOnlyUnits.count == 2 && !state.controlOnlyUnitPickerVisible)
        bus.a.clock = 3
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyUnitPickerVisible && state.controlOnlyPickerSelection == 0)
        await state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))?.value
        #expect(state.controlOnlyPending == nil && state.controlOnly?.token == bus.token)

        // Rescan retires the old control-only object. Discovery must rebuild a
        // usable picker even though the old object was still present at entry.
        let rescanBus = HD2Bus()
        let rescanState = await rescanBus.launch()
        rescanBus.a.clock = 3
        await rescanState.pollControlOnlyPresence()
        rescanState.reconnectOperation = {}
        await rescanState.reconnectHardware()
        rescanState.markHardwareDisconnected()
        rescanBus.current = nil
        rescanBus.a.clock = 10
        await rescanState.pollControlOnlyPresence()
        rescanBus.a.clock = 13
        await rescanState.pollControlOnlyPresence()
        #expect(rescanState.controlOnlyUnitPickerVisible)
        await rescanState.selectControlOnlyUnit(try #require(rescanState.controlOnlyUnits.last))?.value
        #expect(rescanState.controlOnlyPending == nil && rescanState.controlOnly?.identifier.productID == rescanBus.b.pid)

        // A wake validation timeout takes the same reconnect path. The picker
        // must return and remain selectable after the timeout has completed.
        let wakeBus = HD2Bus()
        let wakeState = await wakeBus.launch()
        wakeState.wakeRetryLimit = 0
        wakeState.reconnectOperation = {}
        wakeState.hardwareSleepState = .sleeping
        wakeState.wakeTwoUnitReplay()
        try await Task.sleep(for: .milliseconds(10))
        await wakeState.wakeReconnectTask?.value
        wakeBus.current = nil
        wakeBus.a.clock = 10
        await wakeState.pollControlOnlyPresence()
        wakeBus.a.clock = 13
        await wakeState.pollControlOnlyPresence()
        #expect(wakeState.controlOnlyUnitPickerVisible)
        await wakeState.selectControlOnlyUnit(try #require(wakeState.controlOnlyUnits.last))?.value
        #expect(wakeState.controlOnlyPending == nil && wakeState.controlOnly?.identifier.productID == wakeBus.b.pid)
    }

    @Test func hd2_31_acceptedPickSurvivesFailedListing() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let old = try #require(state.controlOnly)
        bus.slow = true
        await state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))?.value
        #expect(state.controlOnly === old && old.hardwareWriteGate?.allowsWrites == false)
        // The failed reply can predate B's arrival. A is still open, but
        // this snapshot has neither B nor the helper's selection marker.
        bus.listingFails = true
        bus.ids = [1]
        bus.selected = nil
        bus.a.clock = 1
        await state.pollControlOnlyPresence()
        #expect(bus.listingFailureReplies > 0 && state.controlOnlyPending != nil)
        #expect(state.controlOnly === old && old.hardwareWriteGate?.allowsWrites == false)
        #expect(state.controlOnlyPickerSelection == 2)
        bus.listingFails = false
        bus.ids = [1, 2]
        bus.selected = 2
        bus.slow = false
        bus.attach(2)
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyPending == nil && state.controlOnly?.identifier.productID == bus.b.pid)
    }

    @Test func hd2_33_startupFallbackNamesOnlyTheActuallyOpenUnit() async throws {
        let bus = HD2Bus()
        bus.current = nil
        let state = await bus.launch()
        bus.a.clock = 3
        await state.pollControlOnlyPresence()
        let second = try #require(state.controlOnlyUnits.last)
        bus.slow = true
        await state.selectControlOnlyUnit(second)?.value
        bus.ids = [1]
        bus.selected = nil
        bus.attach(nil)
        await state.pollControlOnlyPresence()
        bus.slow = false
        bus.attach(1)
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyPending == nil)
        #expect(state.statusMessage == "Symphony 1 is open.")
    }

    @Test func hd2_34_pickWaitsForHeldFormatUnmute() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let page = try #require(ControlOnlyPage(state))
        let format = try #require(page.settings[.mainFormat])
        bus.a.writes = []
        bus.a.mute = 1
        bus.a.attenuation = 20
        bus.a.format = 2
        let hold = HD2Hold()
        defer { hold.resume() }
        bus.heldWrite = (0x27, hold)
        let edit = page.edit(format, to: 6)
        try await hold.waitForEntry()
        let pick = state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))
        #expect(bus.a.mute == 0 && bus.a.format == 2 && bus.picks.isEmpty)
        #expect(page.unit.hardwareWriteGate?.allowsWrites == true)
        #expect(state.controlOnlyPickerSelection == 2 && state.statusMessage == "Connecting to Symphony 2…")
        #expect(ControlOnlyPage(state) == nil)
        hold.resume()
        await edit.value
        await pick?.value
        #expect(bus.a.writes == [Transfer(0x27, [0]), Transfer(0x25, [6])])
        #expect(bus.a.format == 6 && bus.picks == [2])
        #expect(state.controlOnly?.token == bus.token && state.controlOnlyPickerSelection == 2)
        #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == 12)
    }

    @Test func hd2_35_refusedStartupPickRestoresPickerWithReason() async throws {
        let bus = HD2Bus()
        bus.current = nil
        let state = await bus.launch()
        bus.a.clock = 3
        await state.pollControlOnlyPresence()
        bus.refuse = true
        await state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))?.value
        #expect(state.controlOnly == nil && state.controlOnlyUnitPickerVisible)
        #expect(state.statusMessage.contains("did not work"))
    }

    @Test func hd2_36_diagnosticsKeepsTwoUnitListWhileWaitingOrPending() async throws {
        let bus = HD2Bus()
        bus.current = nil
        let state = await bus.launch()
        bus.a.clock = 3
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyDiagnostics == "Units: Symphony 1: Pro Tools HD; Symphony 2: Pro Tools HD\nSelected: none")
        bus.slow = true
        await state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))?.value
        try #require(state.controlOnlyPending != nil)
        #expect(state.controlOnlyDiagnostics == "Units: Symphony 1: Pro Tools HD; Symphony 2: Pro Tools HD (selected)\nSelected: Symphony 2")

        let bound = HD2Bus()
        let live = await bound.launch()
        bound.slow = true
        await live.selectControlOnlyUnit(try #require(live.controlOnlyUnits.last))?.value
        try #require(live.controlOnlyPending != nil)
        #expect(live.controlOnlyDiagnostics == "Units: Symphony 1: Pro Tools HD (current); Symphony 2: Pro Tools HD (selected)\nSelected: Symphony 2")
    }

    @Test func hd2_37_reconnectAndDeviceListClearEveryPickerState() async throws {
        let bus = HD2Bus(); bus.current = nil
        let state = await bus.launch()
        bus.a.clock = 3
        await state.pollControlOnlyPresence()
        bus.slow = true
        await state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))?.value
        try #require(state.controlOnlyPending != nil)
        state.reconnectOperation = { #expect(state.controlOnlyPending == nil && state.controlOnlyUnits.isEmpty) }
        await state.reconnectHardware()
        #expect(state.controlOnlyPending == nil && state.controlOnlyUnits.isEmpty)

        let listed = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID, productID: 16,
                                                       deviceUID: "device-list-audio"))
        let second = HD2Bus(); second.current = nil
        let listState = await second.launch()
        second.a.clock = 3
        await listState.pollControlOnlyPresence()
        second.slow = true
        await listState.selectControlOnlyUnit(try #require(listState.controlOnlyUnits.last))?.value
        listState.outputDevices.discover = {
            [.init(audioDeviceID: 901, identifier: listed, transportType: .usb, name: "USB Audio")]
        }
        listState.outputDevices.reconnect = { _ in }
        listState.handleHardwareDeviceListChanged()
        #expect(listState.controlOnlyPending == nil && listState.controlOnlyUnits.isEmpty)

        let wakeBus = HD2Bus()
        let wakeState = await wakeBus.launch()
        wakeState.wakeRetryLimit = 0
        wakeState.reconnectOperation = {}
        wakeState.hardwareSleepState = .sleeping
        wakeState.wakeTwoUnitReplay()
        try await Task.sleep(for: .milliseconds(10))
        await wakeState.wakeReconnectTask?.value
        wakeBus.current = nil
        wakeBus.a.clock = 10
        await wakeState.pollControlOnlyPresence()
        wakeBus.a.clock = 13
        await wakeState.pollControlOnlyPresence()
        #expect(wakeState.controlOnlyUnitPickerVisible)
    }

    @Test(arguments: [false, true], [0, 1, 2])
    func hd2_38_missingReceiptUsesFreshStatus(bound: Bool, opened: Int) async throws {
        let bus = HD2Bus()
        if !bound { bus.current = nil }
        let state = await bus.launch()
        bus.a.clock = 3
        await state.pollControlOnlyPresence()
        let old = state.controlOnly
        let hold = HD2Hold()
        defer { hold.resume() }
        bus.noReply = true
        bus.heldReceipt = hold
        let pick = state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))
        try await hold.waitForEntry()
        let before = bus.statusCount
        await state.pollControlOnlyPresence()
        #expect(bus.statusCount == before && state.controlOnlyPending != nil)
        bus.listingFails = true
        hold.resume()
        await pick?.value
        #expect(bus.listingFailureReplies == 1 && state.controlOnlyPending != nil)
        bus.listingFails = false
        if opened == 2 {
            // A live old token or a zero token can precede the requested open.
            bus.selected = 2
            await state.pollControlOnlyPresence()
            #expect(state.controlOnlyPending != nil && ControlOnlyPage(state) == nil)
        }
        bus.attach(opened == 0 ? nil : UInt64(opened))
        await state.pollControlOnlyPresence()
        #expect(bus.picks == [2] && state.controlOnlyPending == nil)
        if let old { #expect(old.hardwareWriteGate?.allowsWrites == false) }
        if opened == 0 {
            #expect(state.controlOnly == nil && state.controlOnlyUnitPickerVisible && state.controlOnlyPickerSelection == 0)
            #expect(state.statusMessage == "That Symphony choice did not work. Pick a Symphony to connect.")
            await state.pollControlOnlyPresence()
            #expect(state.statusMessage == "That Symphony choice did not work. Pick a Symphony to connect.")
            bus.noReply = false
            await state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.first))?.value
            #expect(state.controlOnlyPickerSelection == 1 && state.controlOnly?.token == bus.token)
        } else {
            #expect(state.controlOnly?.token == bus.token && state.controlOnlyPickerSelection == UInt64(opened))
            #expect(state.controlOnly?.hardwareWriteGate?.allowsWrites == true)
            #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == (opened == 1 ? 38 : 12))
            #expect(state.statusMessage == (opened == 1 ? "Symphony 1 is open." : "Connected via USB"))
        }
    }

    @Test(arguments: ["settings", "panel", "format", "readback"])
    func hd2_39_pickDoesNotWaitForReads(operation: String) async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let page = try #require(ControlOnlyPage(state))
        let format = try #require(page.settings[.mainFormat])
        let hold = HD2Hold()
        defer { hold.resume() }
        bus.heldRead = (operation == "panel" ? 0x28 : operation == "format" ? 0x25 : 0xa1, hold)
        let read = Task {
            switch operation {
            case "settings": await state.refreshControlOnlySettings(page.unit)
            case "panel": await state.refreshControlOnlyFrontPanel(page.unit)
            default: await state.editControlOnly(format, to: 6, on: page.unit)
            }
        }
        try await hold.waitForEntry()
        bus.heldRead = nil
        let pick = state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))
        #expect(page.unit.hardwareWriteGate?.allowsWrites == false)
        #expect(state.controlOnlyPickerSelection == 2 && state.controlOnlyRows.isEmpty)
        #expect(state.statusMessage == "Connecting to Symphony 2…")
        hold.resume()
        await read.value
        await pick?.value
        #expect(bus.picks == [2] && ControlOnlyPage(state)?.reading(.headphone2Level) == 12)
        #expect(bus.a.format == (operation == "readback" ? 6 : 2))
        #expect(bus.b.format == 2)
    }

    @Test(arguments: ["failure", "cancel", "superseded", "removed"])
    func hd2_40_formatReleasesLatestListedPick(outcome: String) async throws {
        let bus = HD2Bus()
        bus.a.mute = 1
        let state = await bus.launch()
        let page = try #require(ControlOnlyPage(state))
        let format = try #require(page.settings[.mainFormat])
        let hold = HD2Hold()
        defer { hold.resume() }
        bus.heldWrite = (outcome == "failure" || outcome == "cancel" ? 0x27 : 0x25, hold)
        if outcome == "failure" { bus.a.failWrite = 0x25 }
        let edit = page.edit(format, to: 6)
        try await hold.waitForEntry()
        let first = state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))
        var latest: Task<Void, Never>?
        if outcome == "superseded" {
            latest = state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.first))
            #expect(state.controlOnlyPickerSelection == 1 && state.statusMessage == "Connecting to Symphony 1…")
        } else {
            #expect(state.controlOnlyPickerSelection == 2 && state.statusMessage == "Connecting to Symphony 2…")
        }
        #expect(bus.picks.isEmpty && page.unit.hardwareWriteGate?.allowsWrites == true)
        if outcome == "removed" {
            bus.ids = [1]
            await state.pollControlOnlyPresence()
        }
        if outcome == "cancel" { edit.cancel() }
        hold.resume()
        await edit.value
        await first?.value
        await latest?.value
        #expect(state.controlOnlyPending == nil && state.controlOnly?.hardwareWriteGate?.allowsWrites == true)
        #expect(bus.a.format == (outcome == "failure" ? 2 : 6) && bus.b.format == 2)
        if outcome == "failure" {
            #expect(bus.a.mute == 1, "Do not leave the old format unmuted after a failed change")
            #expect(bus.a.writes.suffix(3).elementsEqual([Transfer(0x27, [0]), Transfer(0x25, [6]), Transfer(0x27, [1])]))
        }
        if outcome == "removed" {
            #expect(bus.picks.isEmpty && state.controlOnly === page.unit && !state.controlOnlyUnitPickerVisible)
            #expect(state.statusMessage == "Connected via USB" && ControlOnlyPage(state)?.settings[.mainFormat]?.value == 6)
        } else {
            let target: UInt64 = outcome == "superseded" ? 1 : 2
            #expect(bus.picks == [target] && state.controlOnlyPickerSelection == target)
        }
    }

    @Test func hd2_41_reconnectKeepsReplacementDuringDisconnect() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let original = try #require(state.controlOnly)
        let info = try #require(bus.status())
        let replacement = try #require(ControlOnlyConnection(info: info, transport: HD2Peer(bus)))
        state.reconnectOperation = { Issue.record("The retired reconnect continued on the replacement") }
        await state.reconnectHardware { existing in
            #expect(existing === original)
            await existing.disconnect()
            state.device = replacement
        }
        #expect(original.hardwareWriteGate?.allowsWrites == false)
        #expect(state.device === replacement && replacement.hardwareWriteGate?.allowsWrites == true)
    }

    @Test func hd2_45_reconnectContinuesWhenTheUnitDetachesDuringDisconnect() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        var continued = false
        state.reconnectOperation = { continued = true }
        await state.reconnectHardware { existing in
            await existing.disconnect()
            state.device = nil
        }
        #expect(continued, "Rescan still looks for hardware when the old unit has already gone")
    }

    @Test(arguments: [false, true], [false, true])
    func hd2_42_boundPickerSurvivesMiss(pending: Bool, discoveryOff: Bool) async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let unit = try #require(state.controlOnly)
        if pending {
            bus.slow = true
            await state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))?.value
        }
        let units = state.controlOnlyUnits
        let status = state.statusMessage
        let pick = state.controlOnlyPending?.id
        bus.missStatus = !discoveryOff
        state.controlOnlyDiscovery = { !discoveryOff }
        await state.pollControlOnlyPresence()
        #expect(state.controlOnly === unit && state.controlOnlyUnitPickerVisible && state.controlOnlyUnits == units)
        #expect(state.controlOnlyPending?.id == pick && state.statusMessage == status)
        #expect(state.controlOnlyPickerSelection == (pending ? 2 : 1))
        bus.missStatus = false
        state.controlOnlyDiscovery = { true }
        if pending { bus.attach(2) }
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyPending == nil && state.controlOnly?.token == bus.token)
        #expect(state.controlOnlyPickerSelection == (pending ? 2 : 1))
    }

    @Test func hd2_43_discoveryCleanupIsQuietAndEndsProgress() async throws {
        let bus = HD2Bus()
        bus.current = nil
        let state = await bus.launch()
        bus.a.clock = 3
        await state.pollControlOnlyPresence()
        try #require(state.controlOnlyStartupPickerVisible)
        state.clearControlOnlyDiscoveryState()
        #expect(!state.controlOnlyStartupPickerVisible && state.statusMessage == "Symphony disconnected")
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = state.controlOnlyWaiting
            _ = state.controlOnlyPending
            _ = state.controlOnlyUnits
            _ = state.statusMessage
        } onChange: { changed.withLock { $0 = true } }
        state.clearControlOnlyDiscoveryState()
        #expect(!changed.withLock { $0 })
    }

    @Test func hd2_44_lateReceiptCannotCoverReplacement() async throws {
        let bus = HD2Bus()
        bus.current = nil
        let state = await bus.launch()
        bus.a.clock = 3
        await state.pollControlOnlyPresence()
        let hold = HD2Hold()
        defer { hold.resume() }
        bus.heldReceipt = hold
        let pick = state.selectControlOnlyUnit(try #require(state.controlOnlyUnits.last))
        try await hold.waitForEntry()
        let id = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
                                                  productID: 16, deviceUID: "late-receipt"))
        state.makeUSBConnection = { identifier in
            XPCDeviceConnection(identifier: identifier, transport: ControlFixture(), settingsStore: DeviceSettingsStore())
        }
        try #require(state.connectAtLaunch([.init(audioDeviceID: 916, identifier: id,
                                                 transportType: .usb, name: "Symphony USB Audio")]))
        let replacement = try #require(state.device)
        let status = state.statusMessage
        let probes = bus.statusCount
        hold.resume()
        await pick?.value
        #expect(state.device === replacement && state.statusMessage == status)
        #expect(state.controlOnlyUnits.isEmpty && state.controlOnlyPending == nil && bus.statusCount == probes)
    }

    @Test func hd2_17_singleAndLegacyDisconnect() async throws {
        for version: UInt64 in [15, 16] {
            let bus = HD2Bus()
            bus.version = version
            bus.ids = [1]
            let state = await bus.launch()
            #expect(state.isControlOnlyUnit && !state.controlOnlyUnitPickerVisible)
            #expect(state.controlOnlyUnits.count == (version == 15 ? 0 : 1))
            state.controlOnlyBusy = true
            let status = state.statusMessage
            bus.online = false
            let found = await state.connectControlOnlyIfPresent()
            #expect(!found && state.controlOnlyBusy && state.statusMessage == status)
            bus.online = true
            bus.attach(nil)
            await state.pollControlOnlyPresence()
            #expect(state.connectionMode == .disconnected)
            #expect(state.controlOnly == nil && state.controlOnlyRows.isEmpty && !state.controlOnlyBusy)
            #expect(state.statusMessage == "Symphony disconnected")
        }
    }

    @Test func hd2_18_locationOrderThroughModeChange() async throws {
        let bus = HD2Bus()
        bus.ids = [4, 2, 3, 1]
        bus.a.pid = 14
        let state = await bus.launch()
        #expect(state.controlOnlyUnits.map(\.registryID) == [1, 2, 3, 4])
        #expect(state.controlOnlyPickerSelection == 1)
        bus.ids = [3, 1, 4, 2]
        bus.a.pid = 15
        bus.attach(1)
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyUnits.map(\.registryID) == [1, 2, 3, 4])
        #expect(state.controlOnly?.identifier.mode == .proToolsHD)
        #expect(state.controlOnlySummary?.hasPrefix("Units: Symphony 1: Pro Tools HD (current); Symphony 2: Pro Tools HD") == true)

        // Also exercise the Mach encoder and decoder through a local peer.
        let fixture = ControlFixture()
        fixture.listed = [
            ControlOnlyUnitInfo(registryID: 2, locationID: 20, productID: 14, mode: .standalone),
            ControlOnlyUnitInfo(registryID: 1, locationID: 10, productID: 15, mode: .proToolsHD, isCurrent: true),
            ControlOnlyUnitInfo(registryID: 0, locationID: 30, productID: 15, mode: .proToolsHD),
            ControlOnlyUnitInfo(registryID: 3, locationID: 40, productID: 14, mode: .proToolsHD),
            ControlOnlyUnitInfo(registryID: 4, locationID: 50, productID: 255, mode: .standalone)
        ]
        let (listener, transport) = monitorPeer(fixture)
        defer { xpc_connection_cancel(listener) }
        let initial = await transport.helperVersionInfo()
        #expect(initial?.controlOnlyUnits.map(\.registryID) == [1, 2])
        #expect(initial?.controlOnlyCurrentRegistryID == 1 && initial?.controlOnlySelectedRegistryID == nil)
        let accepted = await transport.selectControlOnlyUnit(registryID: 2)
        let unknown = await transport.selectControlOnlyUnit(registryID: 999)
        #expect(accepted && !unknown)
        let reply = await transport.helperVersionInfo()
        #expect(reply?.controlOnlySelectedRegistryID == 2 && reply?.controlOnlyCurrentRegistryID == 1)
    }

    @Test func hd2_19_lateEditGestureMenuAndMeter() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let page = try #require(ControlOnlyPage(state))
        let poll = try #require(state.controlOnlyMeterPoll)
        let row = try #require(page.settings[.loopSync])
        state.usbMeterWindowVisible = { true }
        state.selectedArea = .input
        bus.a.clock = 4
        await poll.tick(state, unit: page.unit, area: .input) // discard the first frame
        let (entered, entry) = AsyncStream<UInt8>.makeStream()
        let (meters, releaseMeter) = AsyncStream<Void>.makeStream()
        let (writes, releaseWrite) = AsyncStream<Void>.makeStream()
        let deadline = Task {
            try await Task.sleep(for: .seconds(3))
            entry.finish()
            releaseMeter.finish()
            releaseWrite.finish()
        }
        defer { deadline.cancel(); releaseMeter.finish(); releaseWrite.finish() }
        bus.a.beforeMeterReply = { entry.yield(0x30); for await _ in meters { break } }
        bus.holdWrite = { entry.yield(0x53); for await _ in writes { break } }
        var signals = entered.makeAsyncIterator()
        let meter = Task { await poll.tick(state, unit: page.unit, area: .input) }
        let meterStarted = await signals.next()
        try #require(meterStarted == 0x30)
        let edit = page.edit(row, to: 0)
        let writeStarted = await signals.next()
        try #require(writeStarted == 0x53)
        #expect(state.controlOnlyBusy && state.controlOnlyPending == nil)
        let pick = state.selectControlOnlyUnit(state.controlOnlyUnits[1])
        #expect(page.unit.hardwareWriteGate?.allowsWrites == false)
        #expect(state.controlOnlyRows.isEmpty && ControlOnlyPage(state) == nil && !state.canClearControlOnlyMeters)
        await pick?.value
        let next = try #require(ControlOnlyPage(state))
        let before = bus.b.events
        releaseWrite.finish()
        releaseMeter.finish()
        await edit.value
        await meter.value
        await page.edit(row, to: 0).value
        #expect(bus.b.events == before && bus.b.writes.allSatisfy { $0.op == 0x31 })
        #expect(state.inputMeterLevels.isEmpty && next.settings[.loopSync]?.value == 1)
        #expect(ControlOnlyPage(state)?.settings[.loopSync]?.value == 1 && !state.controlOnlyBusy)

        // A held gesture and a menu edit are mutually exclusive. Exercise
        // the gesture on the return trip, including its release readback.
        let gesture = try #require(ControlOnlyLevelGesture(page: next, selector: .headphone2Level))
        bus.b.didWriteControl = { if $0.op == 0x23 { entry.yield(0x23) } }
        gesture.send(19)
        let gestureStarted = await signals.next()
        try #require(gestureStarted == 0x23)
        await state.selectControlOnlyUnit(state.controlOnlyUnits[0])?.value
        let after = bus.a.events
        gesture.send(10)
        await gesture.finish()
        #expect(bus.a.events == after && state.controlOnlyLevelGesture == nil)
        #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == 38)
        #expect(bus.rejectedTransfers == 0)
    }

    @Test func hd2_20_refusedPickRebindsForEditing() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let old = try #require(state.controlOnly)
        bus.refuse = true
        await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
        let page = try #require(ControlOnlyPage(state))
        #expect(state.controlOnlyPending == nil && state.statusMessage == "Symphony 1 is open.")
        #expect(page.unit !== old && page.unit.token == old.token)
        #expect((page.unit.transport as? HD2Peer) !== (old.transport as? HD2Peer))
        #expect(old.hardwareWriteGate?.allowsWrites == false && page.unit.hardwareWriteGate?.allowsWrites == true)
        bus.a.writes = []
        await page.edit(try #require(page.settings[.loopSync]), to: 0).value
        #expect(bus.a.writes == [Transfer(0x53, [0])])
        #expect(bus.b.events.isEmpty)
    }

    @Test func hd2_21_slowFirstReadKeepsTrying() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let retry = state.controlOnlyRetryAt
        bus.slow = true
        await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
        // Still the old live token, with the new selection acknowledged.
        #expect(state.controlOnlyPending != nil && state.controlOnlyPickerSelection == 2)
        #expect(!state.controlOnlyBusy && state.controlOnlyRetryAt == retry)
        bus.attach(nil)
        bus.a.clock = 9
        await state.pollControlOnlyPresence()
        #expect(state.statusMessage == "Connecting to Symphony 2…")
        #expect(state.controlOnlyUnitPickerVisible && state.controlOnlyPending != nil && ControlOnlyPage(state) == nil)
        #expect(state.controlOnlyRows.isEmpty && state.controlOnlyMeasuredRate == nil)
        let clock = StatusBarClock(state: state, observedRate: 48000, observedSource: "old", observedLock: true)
        #expect(clock.source == nil && clock.rate == nil && clock.locked == nil)
        for time in [10.0, 35.0] {
            bus.a.clock = time
            await state.pollControlOnlyPresence()
            #expect(state.statusMessage == "Symphony 2 is not answering yet. You can pick the other one.")
            #expect(state.controlOnlyPending != nil && state.controlOnlyUnitPickerVisible)
        }
        bus.attach(2)
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyPending == nil && state.controlOnly?.token == bus.token)
        #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == 12)
    }

    @Test func hd2_22_pickOtherWhilePending() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        let old = try #require(state.controlOnly)
        bus.slow = true
        await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
        try #require(state.controlOnlyPending != nil)
        // A is still open. Picking it again must supersede B and bind a
        // new peer even though A never lost its original token.
        await state.selectControlOnlyUnit(state.controlOnlyUnits[0])?.value
        #expect(bus.picks == [2, 1])
        #expect(state.controlOnlyPending == nil && state.controlOnlyPickerSelection == 1)
        #expect(state.controlOnly !== old && state.controlOnly?.token == old.token)
        #expect(state.controlOnly?.hardwareWriteGate?.allowsWrites == true)
        await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
        bus.attach(nil)
        await state.pollControlOnlyPresence()
        bus.slow = false
        await state.selectControlOnlyUnit(state.controlOnlyUnits[0])?.value
        #expect(bus.picks == [2, 1, 2, 1] && state.controlOnlyPending == nil)
        #expect(state.controlOnly?.token == bus.token && state.controlOnlyPickerSelection == 1)
    }

    @Test func hd2_23_vanishedChoiceNamesOpenUnit() async throws {
        let bus = HD2Bus()
        let state = await bus.launch()
        bus.slow = true
        await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
        bus.selected = nil
        bus.ids = [1]
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyPending == nil && !state.controlOnlyUnitPickerVisible)
        #expect(state.controlOnly?.hardwareWriteGate?.allowsWrites == true)
        #expect(state.statusMessage == "Symphony 1 is open.")
        #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == 38)
        bus.ids = [1, 2]
        await state.pollControlOnlyPresence()
        await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
        bus.selected = 1
        await state.pollControlOnlyPresence()
        #expect(state.statusMessage == "Symphony 1 is open." && state.controlOnlyPending == nil)

        bus.slow = false
        await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
        bus.slow = true
        await state.selectControlOnlyUnit(state.controlOnlyUnits[0])?.value
        bus.selected = nil
        bus.ids = [2]
        bus.attach(nil)
        await state.pollControlOnlyPresence()
        bus.attach(2)
        await state.pollControlOnlyPresence()
        #expect(state.statusMessage == "Symphony 2 is open." && state.controlOnlyPending == nil)
    }

    @Test func hd2_24_helperGoneThenBack() async throws {
        for helperGone in [true, false] {
            let bus = HD2Bus()
            let state = await bus.launch()
            bus.slow = true
            await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
            try #require(state.controlOnlyPending != nil)
            bus.online = !helperGone
            bus.ids = []
            bus.attach(nil)
            await state.pollControlOnlyPresence()
            #expect(state.connectionMode == .disconnected)
            #expect(state.controlOnlyPending == nil && state.controlOnly == nil && !state.controlOnlyUnitPickerVisible)
            bus.online = true
            bus.ids = [2, 1]
            bus.attach(2)
            await state.pollControlOnlyPresence()
            #expect(state.controlOnlyUnitPickerVisible && state.controlOnly?.token == bus.token)
            #expect(ControlOnlyPage(state)?.reading(.headphone2Level) == 12)
        }
    }

    @Test func hd2_25_headphonesFollowOnlyThisUnit() async throws {
        for unidentified in [false, true] {
            let bus = HD2Bus()
            if unidentified { bus.a.identity = nil; bus.b.identity = nil }
            let state = await bus.launch()
            let routesB = [Transfer(0x31, [224, 0]), Transfer(0x31, [225, 1]),
                           Transfer(0x31, [226, 2]), Transfer(0x31, [227, 3])]
            #expect(bus.a.writes == initialHeadphoneRoutes && bus.b.writes.isEmpty)
            let page = try #require(ControlOnlyPage(state))
            await page.edit(try #require(page.settings[.headphone(1)]), to: 1).value
            #expect(bus.a.headphones == 0x21 && bus.b.headphones == 0x10)
            bus.a.writes = []
            await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
            #expect(bus.b.writes == routesB)
            #expect(bus.b.readOps.contains(0x54) && bus.a.writes.isEmpty)
            #expect(state.controlOnlyReport?.controlOnlyIdentity == bus.b.identity)
            await state.selectControlOnlyUnit(state.controlOnlyUnits[0])?.value
            let routesA = [Transfer(0x31, [224, 2]), Transfer(0x31, [225, 3]),
                           Transfer(0x31, [226, 4]), Transfer(0x31, [227, 5])]
            #expect(bus.a.writes == routesA && bus.b.writes == routesB)
            bus.b.failRead = 0x54
            bus.b.writes = []
            await state.selectControlOnlyUnit(state.controlOnlyUnits[1])?.value
            #expect(bus.b.writes.isEmpty && ControlOnlyPage(state)?.settings[.headphone(1)] == nil)
        }
    }

    @Test func hd2_26_diagnosticsExactlyMatchOneUnit() async {
        let fixture = ControlFixture()
        fixture.version = 16
        fixture.cards = [0, 0]
        fixture.listed = [ControlOnlyUnitInfo(registryID: 1, locationID: 10, productID: 15, mode: .proToolsHD, isCurrent: true)]
        let state = await launch(fixture)
        // Single-unit diagnostics omit the hardware ID, as pair diagnostics do.
        let summary = """
        Mode: Pro Tools HD
        USB product ID: 0x0F
        Firmware: 4.5.6
        Cards: None / None
        """
        let diagnostics = """
        \(summary)
        Helper version: 16; token: non-zero
        0x28: source 2, external lock 1, measured 96000 Hz
        HD headphone source re-write: 0 of 4 destinations confirmed
        Bank 1 last set in Maestro: no recorded edit
        Bank 1 unit reported at connect: Analog in 1–8 (raw 1)
        Bank 2 last set in Maestro: no recorded edit
        Bank 2 unit reported at connect: Digital out 1–8 (raw 2)
        Measured rate: 96000 Hz
        Use Loop Sync: Off
        Peak hold: 2 seconds
        Over hold: Infinite
        Sum to Mono: Off
        Dim: Off
        Mute: Off
        Refused helper requests since launch: 0
        """
        #expect(state.controlOnlySummary == summary)
        #expect(state.controlOnlyDiagnostics == diagnostics)
    }

    @Test func hd2_26_simulationOperandsTokensAndDefaults() async throws {
        let base = ["--simulate-control-only", "hd"]
        let mode = "--simulate-control-only-second", cards = "--simulate-cards-second"
        for suffix in [[mode], [mode, "usb"], [mode, "hd", mode, "hd"], [mode, "hd", cards],
                       [mode, "hd", cards, "3,99"], [mode, "hd", cards, "1,3"], [cards], [cards, "6,3"]] {
            #expect(throws: (any Error).self) { try ControlOnlySimulation.request(in: base + suffix) }
        }
        let state = AppState(arguments: base + [mode, "hd", cards, "3,1"])
        await state.completeLaunchDiscovery()
        let old = try #require(state.controlOnly)
        var tokens = [old.token]
        for index in [1, 0, 1, 0] {
            await state.selectControlOnlyUnit(state.controlOnlyUnits[index])?.value
            let page = try #require(ControlOnlyPage(state))
            tokens.append(page.unit.token)
            #expect(page.settings[.channel(.input, 0, .gain)]?.value == (index == 1 ? 37 : nil))
            #expect(page.reading(.headphone2Level) == 25 && state.controlOnlyRetryDelay == 0)
        }
        #expect(tokens == [1, 2, 3, 4, 5])
        let stale = try? await old.read(SymphonyIORequestBuilder.getOptionBoardType(slot: 0))
        #expect(stale == nil)
        let missing = try? await state.controlOnly?.transport.sendControlOnlyGetProperty(
            bRequest: 0x60, wValue: 0x8000, wIndex: 255, dataLength: 1)
        #expect(missing == nil)
    }
}
