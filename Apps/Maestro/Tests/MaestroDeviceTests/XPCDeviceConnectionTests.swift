import XPC
import Testing
import Foundation
@testable import MaestroDevice
@testable import MaestroCore

// MARK: - Mock XPC Transport

/// Mock XPC transport that records sent messages and returns configurable replies.
final class MockXPCTransport: XPCTransport, @unchecked Sendable {
    var _isConnected = true
    var setPropertyCalls: [(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data)] = []
    var getPropertyCalls: [(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16)] = []
    var controlOnlySetPropertyCalls: [(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data)] = []
    var controlOnlyGetPropertyCalls: [(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16)] = []

    /// Reply to return for getProperty calls.
    var nextReply: XPCPropertyReply = XPCPropertyReply(status: 0, data: Data([0]))

    /// Error to throw for getProperty calls (if set, overrides nextReply).
    var nextError: Error?

    var isConnected: Bool { _isConnected }

    /// Error to throw for setProperty calls (simulates a failed USB write).
    var nextSetError: Error?

    /// Unit and helper calls in the order they were made.
    var events: [String] = []
    /// Fail the first N setProperty calls (a failed USB write).
    var failFirstSets = 0
    /// Fail every setProperty call at this wIndex.
    var failWIndex: UInt16?

    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        setPropertyCalls.append((bRequest, wValue, wIndex, data))
        events.append("unit:\(String(bRequest, radix: 16)):\(wValue):\(wIndex)")
        if failFirstSets > 0 { failFirstSets -= 1; throw DeviceConnectionError.transportError("x") }
        if let f = failWIndex, f == wIndex { throw DeviceConnectionError.transportError("x") }
        if let err = nextSetError { throw err }
    }

    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        getPropertyCalls.append((bRequest, wValue, wIndex, dataLength))
        if let err = nextError { throw err }
        if let data = replies[bRequest] { return XPCPropertyReply(status: 0, data: data) }
        return nextReply
    }

    func sendControlOnlySetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        controlOnlySetPropertyCalls.append((bRequest, wValue, wIndex, data))
    }

    func sendControlOnlyGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        controlOnlyGetPropertyCalls.append((bRequest, wValue, wIndex, dataLength))
        if let data = replies[bRequest] { return XPCPropertyReply(status: 0, data: data) }
        return nextReply
    }

    /// Replies by vendor request, ahead of `nextReply`.
    var replies: [UInt8: Data] = [:]
    var monitorOutputCalls: [(output: UInt64, attenuation: UInt64, muted: Bool)] = []
    var acceptsMonitorOutput = true
    var monitorOutput: UInt64?

    func helperMonitorOutput() async -> UInt64? { monitorOutput }

    func setMonitorOutput(_ output: UInt64, attenuation: UInt64, muted: Bool) async -> Bool {
        guard acceptsMonitorOutput else { return false }
        monitorOutputCalls.append((output, attenuation, muted))
        monitorOutput = output
        return true
    }

    func getSoftwareMeterLevels() async -> (Float, Float)? {
        return nil  // Not available in test mock
    }

    var swReturnMuteCalls: [Bool] = []

    func setSwReturnMute(_ muted: Bool) {
        events.append("helperMute:\(muted)")
        swReturnMuteCalls.append(muted)
    }

    var mixerParamCalls: [(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8)] = []

    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {
        mixerParamCalls.append((usbCmd, mixer, channel, value))
    }

    var swReturnLevelCalls: [Double] = []

    func setSwReturnLevel(_ dB: Double) {
        events.append("helperLevel:\(dB)")
        swReturnLevelCalls.append(dB)
    }

    var swReturnChannelLevelCalls: [(channel: Int, dB: Double)] = []

    func setSwReturnChannelLevel(channel: Int, dB: Double) {
        swReturnChannelLevelCalls.append((channel, dB))
    }

    var swReturnProcessingCalls: [Bool] = []

    func setSwReturnProcessing(_ enabled: Bool) {
        swReturnProcessingCalls.append(enabled)
    }

    var swReturnSourceCalls: [UInt32] = []

    func setSwReturnSource(_ source: UInt32) {
        swReturnSourceCalls.append(source)
    }

    /// Records that the audio path rebuild was requested.
    var resetAudioOutputCount = 0
    func resetAudioOutput() { resetAudioOutputCount += 1 }
}

// MARK: - Test Helpers

private func makeTestIdentifier() -> USBDeviceIdentifier {
    USBDeviceIdentifier(
        vendorID: ApogeeUSB.vendorID,
        productID: ApogeeUSB.SymphonyIO.pid16ch,
        deviceUID: "test-xpc-device"
    )!
}

private func makeControlOnlyIdentifier() -> USBDeviceIdentifier {
    USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
                        productID: ApogeeUSB.SymphonyIO.pidProToolsHD,
                        deviceUID: "test-control-only")!
}

// MARK: - XPCDeviceConnection Tests

@Suite("XPCDeviceConnection")
struct XPCDeviceConnectionTests {

    @Test("USB connect restores saved headphone mutes without replaying them")
    func savedHeadphoneMutes() async {
        let transport = MockXPCTransport()
        transport.replies[0x24] = Data([0])
        // The decoy read whose first byte differs: the 0x24 reply is then believed.
        transport.replies[0xA0] = Data([2, 0, 0])
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        conn.recordSavedMonitorMute(.headphone1, muted: true)
        conn.recordSavedMonitorMute(.headphone2, muted: true)
        _ = await conn.beginRestoreElision()
        let result = await conn.applySavedMonitorMutes()
        conn.endRestoreElision()
        #expect(result.settled == [.headphone1: true, .headphone2: true])
        #expect(transport.setPropertyCalls.filter { $0.bRequest == 0x24 }.count == 2)
        #expect(conn.savedMonitorMute(.headphone1) == true)
        #expect(conn.savedMonitorMute(.headphone2) == true)
        #expect(!XPCDeviceConnection.storedSelectors.contains(.headphone1Mute))
    }

    @Test("a failed USB mute write stays owed and does not settle or erase the saved mute")
    func failedSavedHeadphoneMute() async {
        let transport = MockXPCTransport()
        transport.replies[0x24] = Data([0])
        // The decoy read whose first byte differs: the 0x24 reply is then believed.
        transport.replies[0xA0] = Data([2, 0, 0])
        transport.failFirstSets = 1
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        conn.recordSavedMonitorMute(.headphone1, muted: true)
        _ = await conn.beginRestoreElision()
        let result = await conn.applySavedMonitorMutes()
        conn.endRestoreElision()
        #expect(result.owed)
        #expect(result.settled[.headphone1] == nil)
        #expect(conn.savedMonitorMute(.headphone1) == true)
    }

    @Test("an unreadable USB mute read is left owed")
    func unreadableSavedHeadphoneMute() async {
        let transport = MockXPCTransport()
        transport.replies[0x24] = Data([0xFF])
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        conn.recordSavedMonitorMute(.headphone1, muted: true)
        _ = await conn.beginRestoreElision()
        let result = await conn.applySavedMonitorMutes()
        conn.endRestoreElision()
        #expect(result.owed)
        #expect(result.settled.isEmpty)
        #expect(transport.setPropertyCalls.isEmpty)
    }

    @Test func isConnectedDelegatestoTransport() {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        #expect(conn.isConnected == true)
        transport._isConnected = false
        #expect(conn.isConnected == false)
    }

    @Test func getPropertySendsCorrectUSBFields() async throws {
        let transport = MockXPCTransport()
        transport.nextReply = XPCPropertyReply(status: 0, data: Data([20]))
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let value = try await conn.getProperty(PropertyAddress(selector: .outputLevel))
        #expect(value == .float64(-20.0))

        #expect(transport.getPropertyCalls.count == 1)
        let call = transport.getPropertyCalls[0]
        #expect(call.bRequest == SymphonyIOCommand.speakerOutputVolume.rawValue)
    }

    @Test("a helper with no unit open (-2) is 'not connected'; any other failed read is a transport error")
    func getPropertyUnitNotOpen() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        let meters = PropertyAddress(selector: .meterData, scope: .input)
        transport.nextReply = XPCPropertyReply(status: XPCDeviceConnection.helperStatusUnitNotOpen, data: Data())
        await #expect(throws: DeviceConnectionError.notConnected) { _ = try await conn.getProperty(meters) }
        transport.nextReply = XPCPropertyReply(status: -1, data: Data())
        do {
            _ = try await conn.getProperty(meters)
            Issue.record("a failed read must throw")
        } catch DeviceConnectionError.transportError {
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func setPropertySendsCorrectUSBFields() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        try await conn.setProperty(
            PropertyAddress(selector: .outputMute),
            value: .bool(true))

        #expect(transport.setPropertyCalls.count == 1)
        let call = transport.setPropertyCalls[0]
        #expect(call.bRequest == SymphonyIOCommand.speakerOutputMute.rawValue)
    }

    @Test("control-only connections use explicit control-only XPC requests")
    func controlOnlyRequestsAreFlagged() async throws {
        let transport = MockXPCTransport()
        transport.replies[SymphonyIOCommand.softLimit.rawValue] = Data([2])
        let info = XPCHelperVersionReply(version: 8, followFrontPanel: false, controlOnlyProductID: 15,
            controlOnlyMode: .proToolsHD, token: 1)
        let conn = try #require(ControlOnlyConnection(info: info, transport: transport))
        let address = PropertyAddress(selector: .softLimit, scope: .input)
        _ = try await conn.getProperty(address)
        try await conn.userWrite(SymphonyIOPropertyMapper.buildWriteRequest(for: address, value: .uint32(2)))
        #expect(transport.controlOnlyGetPropertyCalls.count == 1)
        #expect(transport.controlOnlyGetPropertyCalls[0].bRequest == 0x22)
        #expect(transport.controlOnlySetPropertyCalls.count == 1)
        #expect(transport.controlOnlySetPropertyCalls[0].bRequest == 0x22)
        #expect(transport.getPropertyCalls.isEmpty)
        #expect(transport.setPropertyCalls.isEmpty)
    }

    @Test func insertMaskReadIsScopedToControlOnly() async throws {
        let transport = MockXPCTransport()
        transport.replies[0xc8] = Data([0x80])
        let info = XPCHelperVersionReply(version: 8, followFrontPanel: false, controlOnlyProductID: 14,
            controlOnlyMode: .standalone, controlOnlyHeadphonesAndInserts: true, token: 1)
        let unit = try #require(ControlOnlyConnection(info: info, transport: transport))
        let address = PropertyAddress(selector: .insertID, element: 6)
        #expect(try await unit.getProperty(address) == .uint32(128))
        let call = try #require(transport.controlOnlyGetPropertyCalls.first)
        #expect(call.bRequest == 0xc8 && call.wIndex == 6 && call.wValue == 0 && call.dataLength == 1)
        #expect(throws: DeviceConnectionError.self) { try SymphonyIOPropertyMapper.buildReadRequest(for: address) }
        #expect(transport.getPropertyCalls.isEmpty)
    }

    @Test func getPropertyThrowsWhenDisconnected() async {
        let transport = MockXPCTransport()
        transport._isConnected = false
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        await #expect(throws: DeviceConnectionError.self) {
            try await conn.getProperty(PropertyAddress(selector: .outputLevel))
        }
    }

    @Test func setPropertyThrowsWhenDisconnected() async {
        let transport = MockXPCTransport()
        transport._isConnected = false
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        await #expect(throws: DeviceConnectionError.self) {
            try await conn.setProperty(
                PropertyAddress(selector: .outputMute),
                value: .bool(false))
        }
    }

    @Test func sampleRateReturnsCachedValue() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        // Default cache is 48000
        let value = try await conn.getProperty(PropertyAddress(selector: .sampleRate))
        #expect(value == .float64(48000.0))
        // No XPC call for cached property
        #expect(transport.getPropertyCalls.isEmpty)
    }

    @Test func sampleRateCacheUpdatesOnSet() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        try await conn.setProperty(
            PropertyAddress(selector: .sampleRate),
            value: .float64(96000.0))

        let cached = try await conn.getProperty(PropertyAddress(selector: .sampleRate))
        #expect(cached == .float64(96000.0))
    }

    @Test func clockSourceReturnsCachedValue() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let value = try await conn.getProperty(PropertyAddress(selector: .clockSource))
        #expect(value == .uint32(0))
        #expect(transport.getPropertyCalls.isEmpty)
    }

    @Test func clockSourceCacheUpdatesOnSet() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        try await conn.setProperty(
            PropertyAddress(selector: .clockSource),
            value: .uint32(1))

        let cached = try await conn.getProperty(PropertyAddress(selector: .clockSource))
        #expect(cached == .uint32(1))
    }

    @Test func hasPropertyTrueForMappedSelectors() async {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let hasMute = await conn.hasProperty(PropertyAddress(selector: .outputMute))
        #expect(hasMute == true)

        let hasRate = await conn.hasProperty(PropertyAddress(selector: .sampleRate))
        #expect(hasRate == true)
    }

    @Test func hasPropertyFalseForUnmapped() async {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let has = await conn.hasProperty(PropertyAddress(selector: .daemonAlive))
        #expect(has == false)
    }

    @Test func readOnlyPropertyCannotBeSet() async {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        await #expect(throws: DeviceConnectionError.self) {
            try await conn.setProperty(
                PropertyAddress(selector: .version),
                value: .string("1.0.0"))
        }
    }

    @Test func isPropertySettableForOutputLevel() async {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        let settable = await conn.isPropertySettable(PropertyAddress(selector: .outputLevel))
        #expect(settable == true)
    }

    @Test func isPropertySettableFalseForVersion() async {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        let settable = await conn.isPropertySettable(PropertyAddress(selector: .version))
        #expect(settable == false)
    }

    @Test func getPropertyPropagatesTransportError() async {
        let transport = MockXPCTransport()
        transport.nextError = DeviceConnectionError.transportError("XPC reply error")
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        await #expect(throws: DeviceConnectionError.self) {
            try await conn.getProperty(PropertyAddress(selector: .outputLevel))
        }
    }

    @Test func getPropertyFailsOnNonZeroStatus() async {
        let transport = MockXPCTransport()
        transport.nextReply = XPCPropertyReply(status: -1, data: Data())
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        await #expect(throws: DeviceConnectionError.self) {
            try await conn.getProperty(PropertyAddress(selector: .outputLevel))
        }
    }

    @Test func setPropertyMultipleCallsTracked() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        try await conn.setProperty(PropertyAddress(selector: .outputMute), value: .bool(true))
        try await conn.setProperty(PropertyAddress(selector: .outputMute), value: .bool(false))

        #expect(transport.setPropertyCalls.count == 2)
    }

    // MARK: - S5: Failed USB Write Surfaces as Thrown Error

    /// A failed USB write (transport reply with non-zero status) must propagate
    /// as a thrown error from setProperty instead of a silent false success.
    @Test func setPropertyThrowsOnFailedUSBWrite() async {
        let transport = MockXPCTransport()
        transport.nextSetError = DeviceConnectionError.transportError("USB write failed: status -1")
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        await #expect(throws: DeviceConnectionError.self) {
            try await conn.setProperty(
                PropertyAddress(selector: .outputMute),
                value: .bool(true))
        }
        // The write was attempted (not swallowed) before the failure surfaced.
        #expect(transport.setPropertyCalls.count == 1)
    }

    /// When a write-only property's USB write fails, the write-only cache must be
    /// left unchanged — the failure means the hardware never accepted the value,
    /// so a subsequent read must not report the (unwritten) value as current.
    @Test func setPropertyLeavesCacheUnchangedOnFailedWrite() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        // Default cached value for peakHoldMode is 0.
        let before = try await conn.getProperty(PropertyAddress(selector: .peakHoldMode))
        #expect(before == .uint32(0))

        // Fail the USB write.
        transport.nextSetError = DeviceConnectionError.transportError("USB write failed: status -1")
        await #expect(throws: DeviceConnectionError.self) {
            try await conn.setProperty(
                PropertyAddress(selector: .peakHoldMode),
                value: .uint32(2))
        }

        // Cache must NOT have advanced to 2 — the write failed.
        let after = try await conn.getProperty(PropertyAddress(selector: .peakHoldMode))
        #expect(after == .uint32(0))
    }

    /// A successful write (no transport error) still updates the write-only cache.
    /// Guards against over-correcting the S5 fix into never updating the cache.
    @Test func setPropertyUpdatesCacheOnSuccessfulWrite() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        try await conn.setProperty(
            PropertyAddress(selector: .peakHoldMode),
            value: .uint32(2))

        #expect(transport.setPropertyCalls.count == 1)
        let cached = try await conn.getProperty(PropertyAddress(selector: .peakHoldMode))
        #expect(cached == .uint32(2))
    }

    @Test func identifierPreserved() {
        let transport = MockXPCTransport()
        let id = makeTestIdentifier()
        let conn = XPCDeviceConnection(identifier: id, transport: transport)
        #expect(conn.identifier == id)
    }

    @Test func micGainRoundTrip() async throws {
        let transport = MockXPCTransport()
        transport.nextReply = XPCPropertyReply(status: 0, data: Data([45]))
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let address = PropertyAddress(selector: .micGain, element: 2)
        let value = try await conn.getProperty(address)
        #expect(value == .uint32(45))
    }

    @Test func phantomRoundTrip() async throws {
        let transport = MockXPCTransport()
        transport.nextReply = XPCPropertyReply(status: 0, data: Data([1]))
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let value = try await conn.getProperty(PropertyAddress(selector: .phantom))
        #expect(value == .bool(true))
    }

    // MARK: - Write-Only Cached Property Tests

    @Test func peakHoldModeReturnsCachedDefault() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let value = try await conn.getProperty(PropertyAddress(selector: .peakHoldMode))
        #expect(value == .uint32(0))
        // The unit is asked (0xDE); the mock's one-byte reply is unusable, so
        // the cached default is what comes back.
        #expect(transport.getPropertyCalls.map(\.bRequest) == [SymphonyIOCommand.getCurrentPreferenceSettings.rawValue])
    }

    @Test func peakHoldModeCacheUpdatesOnSet() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        try await conn.setProperty(
            PropertyAddress(selector: .peakHoldMode),
            value: .uint32(2))

        let cached = try await conn.getProperty(PropertyAddress(selector: .peakHoldMode))
        #expect(cached == .uint32(2))
    }

    @Test func oversHoldModeReturnsCachedDefault() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let value = try await conn.getProperty(PropertyAddress(selector: .oversHoldMode))
        #expect(value == .uint32(0))
        #expect(transport.getPropertyCalls.map(\.bRequest) == [SymphonyIOCommand.getCurrentPreferenceSettings.rawValue])
    }

    @Test func frontPanelMeterBankReadsHardwareNotCache() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        // SymphonyIOSettings: m_cMetersShow1, m_cMetersShow2, overs, peak.
        transport.nextReply = XPCPropertyReply(status: 0, data: Data([1, 0, 0, 0]))

        let value = try await conn.getProperty(PropertyAddress(selector: .frontPanelMeterBank))
        #expect(value == .uint32(1), "bank 1 source comes from byte 0 of the 0xDE block")
        #expect(transport.getPropertyCalls.count == 1,
                "must reach the device — answering from cache is what made the picker lie")
        #expect(transport.getPropertyCalls.first?.bRequest == 0xDE)
    }

    @Test func metersShowInputReadsEachBankFromItsOwnByte() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        // Bank 1 = Analog In 1-8 (1), bank 2 = Analog Out 1-8 (0). This is the real
        // dev-unit state that the pickers used to misreport as Out 1-8 on both.
        transport.nextReply = XPCPropertyReply(status: 0, data: Data([1, 0, 0, 0]))

        let bank1 = try await conn.getProperty(PropertyAddress(selector: .metersShowInput, element: 1))
        let bank2 = try await conn.getProperty(PropertyAddress(selector: .metersShowInput, element: 2))
        #expect(bank1 == .uint32(1))
        #expect(bank2 == .uint32(0))
        #expect(transport.getPropertyCalls.allSatisfy { $0.bRequest == 0xDE })
    }

    @Test func metersShowInputWriteStillUsesTheBankOpcode() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        try await conn.setProperty(
            PropertyAddress(selector: .metersShowInput, element: 2),
            value: .uint32(3))

        // Reads go to 0xDE, but writes still go to 0x10 -- with the bank in wIndex.
        let call = try #require(transport.setPropertyCalls.last)
        #expect(call.bRequest == 0x10)
        #expect(call.wValue == 0)
        #expect(call.wIndex == 1, "element 2 is the right bank, bank value 1")
        #expect(call.data == Data([3]))
    }

    @Test func prefixReturnsCachedDefault() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        let value = try await conn.getProperty(PropertyAddress(selector: .prefix))
        #expect(value == .string("A"))
        #expect(transport.getPropertyCalls.isEmpty)
    }

    @Test func prefixSetDoesNotSendUSB() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        try await conn.setProperty(
            PropertyAddress(selector: .prefix),
            value: .string("B"))

        // Prefix has no USB opcode — should not send any USB command
        #expect(transport.setPropertyCalls.isEmpty)

        let cached = try await conn.getProperty(PropertyAddress(selector: .prefix))
        #expect(cached == .string("B"))
    }

    // MARK: - Volume Keys › Audio Output

    @Test("the keys' output is sent to the helper with that output's own level and mute")
    func keyboardVolumeOutputReachesTheHelper() async throws {
        for (output, value, levelRequest, muteRequest, index) in [
            (KeyboardVolumeOutput.speakers, UInt64(1), UInt8(0x26), UInt8(0x27), UInt16(0)),
            (.headphone1, 2, 0x23, 0x24, 0),
            (.headphone2, 3, 0x23, 0x24, 1),
        ] {
            let transport = MockXPCTransport()
            transport.replies = [levelRequest: Data([37]), muteRequest: Data([1])]
            let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
            let state = await conn.setKeyboardVolumeOutput(output)
            #expect(state == XPCDeviceConnection.KeyboardVolumeState(attenuation: 37, muted: true))
            #expect(transport.monitorOutputCalls.count == 1)
            #expect(transport.monitorOutputCalls.first?.output == value)
            #expect(transport.monitorOutputCalls.first?.attenuation == 37)
            #expect(transport.monitorOutputCalls.first?.muted == true)
            // The level and mute were read from that output, by its index.
            #expect(transport.getPropertyCalls.map(\.bRequest) == [levelRequest, muteRequest])
            #expect(transport.getPropertyCalls.allSatisfy { $0.wIndex == index })
            // Choosing an output writes nothing to the unit.
            #expect(transport.setPropertyCalls.isEmpty)
        }
    }

    @Test("nothing is sent when the output's level cannot be read, or for a converter choice")
    func keyboardVolumeOutputNeedsItsLevel() async throws {
        let transport = MockXPCTransport()
        transport.nextError = DeviceConnectionError.transportError("no answer")
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        #expect(await conn.setKeyboardVolumeOutput(.headphone1) == nil)
        #expect(transport.monitorOutputCalls.isEmpty)
        transport.nextError = nil
        #expect(await conn.setKeyboardVolumeOutput(.none) == nil)
        #expect(await conn.setKeyboardVolumeOutput(.mixer1Level) == nil)
        #expect(transport.monitorOutputCalls.isEmpty)
        // A helper that refuses (an older one never answers) changes nothing.
        transport.acceptsMonitorOutput = false
        #expect(await conn.setKeyboardVolumeOutput(.headphone2) == nil)
        // What the helper says it moves now.
        transport.monitorOutput = 3
        #expect(await conn.keyboardVolumeOutputInHelper() == .headphone2)
        transport.monitorOutput = nil
        #expect(await conn.keyboardVolumeOutputInHelper() == nil)
    }

    @Test("the saved choice is not a connection property")
    func keyboardVolumeOutputIsNotAProperty() async throws {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        await #expect(throws: (any Error).self) {
            try await conn.setProperty(PropertyAddress(selector: .keyboardVolumeOutputID), value: .uint32(3))
        }
        #expect(transport.setPropertyCalls.isEmpty)
        #expect(conn.settingsStore.value(for: PropertyAddress(selector: .keyboardVolumeOutputID)) == nil)
    }

    // MARK: - USB Health Check Probe

    /// Health check uses deviceMode as a lightweight read-only probe.
    /// Verifies it sends the correct USB fields via XPC.
    @Test func healthCheckProbeReadsDeviceMode() async throws {
        let transport = MockXPCTransport()
        transport.nextReply = XPCPropertyReply(status: 0, data: Data([0]))
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        _ = try await conn.getProperty(PropertyAddress(selector: .deviceMode))

        #expect(transport.getPropertyCalls.count == 1)
        let call = transport.getPropertyCalls[0]
        #expect(call.bRequest == SymphonyIOCommand.symphonyIOMode.rawValue)
    }

    /// Health check probe should throw when transport is disconnected,
    /// which triggers proxy-side USB recovery.
    @Test func healthCheckProbeThrowsWhenDisconnected() async {
        let transport = MockXPCTransport()
        transport._isConnected = false
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        await #expect(throws: DeviceConnectionError.self) {
            try await conn.getProperty(PropertyAddress(selector: .deviceMode))
        }
    }

    /// Health check probe should propagate transport errors (stale USB handle).
    @Test func healthCheckProbePropagatesTransportError() async {
        let transport = MockXPCTransport()
        transport.nextError = DeviceConnectionError.transportError("USB stale handle")
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        await #expect(throws: DeviceConnectionError.self) {
            try await conn.getProperty(PropertyAddress(selector: .deviceMode))
        }
    }

    // MARK: - Software Mute

    @Test func setSwReturnMuteDelegatesToTransport() {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        conn.setSwReturnMute(true)
        conn.setSwReturnMute(false)

        #expect(transport.swReturnMuteCalls == [true, false])
    }

    @Test func sendMixerParamDelegatesToTransport() {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        conn.sendMixerParam(usbCmd: 0xB0, mixer: 1, channel: 5, value: 42)
        conn.sendMixerParam(usbCmd: 0xB1, mixer: 1, channel: 5, value: 50)

        #expect(transport.mixerParamCalls.count == 2)
        #expect(transport.mixerParamCalls[0].usbCmd == 0xB0)
        #expect(transport.mixerParamCalls[0].value == 42)
        #expect(transport.mixerParamCalls[1].usbCmd == 0xB1)
        #expect(transport.mixerParamCalls[1].value == 50)
    }

    // MARK: - Recovery Detection Pattern Tests

    /// Verify the recovery detection state machine logic:
    /// failure→success transition should be detectable.
    @Test func recoveryDetectionStateMachine() {
        // Simulate the state machine used in AppState meter polling.
        var meterPollWasDisconnected = false
        var deviceRecoveryCount = 0
        var lastRecoveryTime = Date.distantPast

        // Initial state: not disconnected
        #expect(meterPollWasDisconnected == false)
        #expect(deviceRecoveryCount == 0)

        // Simulate TDM read failure
        meterPollWasDisconnected = true
        #expect(meterPollWasDisconnected == true)

        // Simulate TDM read success (recovery)
        if meterPollWasDisconnected {
            meterPollWasDisconnected = false
            let now = Date()
            if now.timeIntervalSince(lastRecoveryTime) > 5.0 {
                lastRecoveryTime = now
                deviceRecoveryCount += 1
            }
        }
        #expect(deviceRecoveryCount == 1)
        #expect(meterPollWasDisconnected == false)
    }

    /// Verify debounce prevents duplicate recovery events within 5 seconds.
    @Test func recoveryDebouncePreventsDuplicates() {
        var deviceRecoveryCount = 0
        var lastRecoveryTime = Date.distantPast

        // First recovery — should increment
        let now = Date()
        if now.timeIntervalSince(lastRecoveryTime) > 5.0 {
            lastRecoveryTime = now
            deviceRecoveryCount += 1
        }
        #expect(deviceRecoveryCount == 1)

        // Immediate second recovery (within 5s) — should NOT increment
        if now.timeIntervalSince(lastRecoveryTime) > 5.0 {
            lastRecoveryTime = now
            deviceRecoveryCount += 1
        }
        #expect(deviceRecoveryCount == 1, "Debounce should prevent duplicate increment")
    }

    /// Verify SW Return re-sync sends correct proxy calls during recovery.
    @Test func swReturnResyncedOnRecovery() {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)

        // Simulate what recovery code does: re-sync SW Return
        conn.setSwReturnMute(true)
        conn.setSwReturnLevel(-6.0)

        #expect(transport.swReturnMuteCalls == [true])
        #expect(transport.swReturnLevelCalls == [-6.0])
    }

    // MARK: - Mixer strips restore (no forced mutes)

    /// The connect/recovery restore writes each strip exactly as saved, and an
    /// unsaved strip at the default: unmuted, 0 dB, centre. Nothing is muted
    /// that Maestro does not show muted (the removed Input Monitoring setting
    /// used to force 64 mutes here).
    @Test func mixerStripsRestoreWritesWhatIsShown() async {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        let muted = MixerChannelState(level: -12, pan: 0.5, isMuted: true, isSoloed: true)
        let open = MixerChannelState(level: -6, pan: 0, isMuted: false, isSoloed: false)
        // Mixer 1: strips 0 and 1 saved. Mixer 2: nothing saved.
        let result = await conn.restoreMixerStrips(saved: [[muted, open], []], hardwareIndexes: [0, 1, 16],
                                                   spacing: .zero)
        #expect(result.applied == 2 * 3 * 4 && result.failed == 0)
        func byte(_ request: UInt8, mixer: UInt16, channel: UInt16) -> UInt8? {
            transport.setPropertyCalls.last { $0.bRequest == request && $0.wValue == mixer && $0.wIndex == channel }?.data.first
        }
        // 0xB3 mute, 0xB2 solo.
        #expect(byte(0xB3, mixer: 1, channel: 0) == 1)
        #expect(byte(0xB2, mixer: 1, channel: 0) == 1)
        #expect(byte(0xB3, mixer: 1, channel: 1) == 0)
        #expect(byte(0xB3, mixer: 1, channel: 16) == 0)   // unsaved: default, unmuted
        for channel: UInt16 in [0, 1, 16] {
            #expect(byte(0xB3, mixer: 2, channel: channel) == 0)
            #expect(byte(0xB2, mixer: 2, channel: channel) == 0)
            // Default level 0 dB and centre pan are written too: the unit may hold anything.
            #expect(byte(0xB0, mixer: 2, channel: channel) == byte(0xB0, mixer: 1, channel: 16))
            #expect(byte(0xB1, mixer: 2, channel: channel) == 64)
        }
        #expect(byte(0xB0, mixer: 1, channel: 0) != byte(0xB0, mixer: 1, channel: 16))
        // Never an unmute before its level, and only strips 0-31 (never 32/33 here).
        let firstMute = transport.setPropertyCalls.firstIndex { $0.bRequest == 0xB3 }!
        let firstLevel = transport.setPropertyCalls.firstIndex { $0.bRequest == 0xB0 }!
        #expect(firstLevel < firstMute)
        #expect(transport.setPropertyCalls.allSatisfy { $0.wIndex < 32 })
        // The helper is not touched by the strips.
        #expect(transport.swReturnMuteCalls.isEmpty && transport.swReturnProcessingCalls.isEmpty)
    }

    @Test func mixerStripsRestoreStopsWhenNoLongerCurrent() async {
        let transport = MockXPCTransport()
        let conn = XPCDeviceConnection(identifier: makeTestIdentifier(), transport: transport)
        let result = await conn.restoreMixerStrips(saved: [], hardwareIndexes: [0, 1], spacing: .zero,
                                                   isCurrent: { false })
        #expect(result.applied == 0 && transport.setPropertyCalls.isEmpty)
    }
}

@Suite("USB write shadow")
struct USBWriteShadowTests {
    private func route(_ pairs: [(UInt8, UInt8)]) -> USBControlRequest {
        SymphonyIORequestBuilder.setAudioRoutes(pairs.map { (destination: $0.0, source: $0.1) })
    }

    @Test("a route of an output or headphone the unit holds is held; anything else is sent")
    func holds() {
        var shadow = USBWriteShadow(routes: [32: 192, 33: 193, 224: 192, 228: 192], digital: [0x3401: 1])
        #expect(shadow.holds(route([(32, 192)])))
        #expect(shadow.holds(route([(32, 192), (33, 193)])))
        #expect(!shadow.holds(route([(32, 192), (33, 194)])), "a batch is held only whole")
        #expect(shadow.holds(route([(224, 192)])))
        #expect(!shadow.holds(route([(228, 192)])), "a mixer's Software Return source is always sent")
        #expect(!shadow.holds(route([(34, 194)])), "unknown")
        #expect(shadow.holds(SymphonyIORequestBuilder.setOpticalFormat(board: 1, format: 1)))
        #expect(!shadow.holds(SymphonyIORequestBuilder.setOpticalFormat(board: 1, format: 0)))
        #expect(!shadow.holds(SymphonyIORequestBuilder.setOpticalFormat(board: 0, format: 0)))
        shadow.note(route([(32, 64)]), ok: true)
        #expect(shadow.routes[32] == 64)
        shadow.note(route([(33, 65)]), ok: false)
        #expect(shadow.routes[33] == nil, "a failed write is unknown")
    }

    @Test("while the restore skips, a held route is not sent and counts as written; afterwards it is sent")
    func elision() async throws {
        let transport = ShadowTransport()
        transport.shadow = USBWriteShadow(routes: [32: 192])
        let conn = XPCDeviceConnection(identifier: USBDeviceIdentifier(
            vendorID: ApogeeUSB.vendorID, productID: ApogeeUSB.SymphonyIO.pid16ch, deviceUID: "shadow")!,
            transport: transport)
        let line1 = PropertyAddress(selector: .routing, scope: .output, element: 32)
        #expect(await conn.beginRestoreElision())
        try await conn.setProperty(line1, value: .uint32(192))
        #expect(transport.setPropertyCalls.isEmpty)
        try await conn.setProperty(line1, value: .uint32(64))
        try await conn.setProperty(line1, value: .uint32(64))
        #expect(transport.setPropertyCalls.count == 1, "what was just written is held too")
        #expect(conn.endRestoreElision() == 2)
        try await conn.setProperty(line1, value: .uint32(64))
        #expect(transport.setPropertyCalls.count == 2, "outside the restore every write is sent")
    }

    @Test("outside the restore, an optical format the unit already holds is not sent; a change, or no shadow, is")
    func digitalFormatHeldOutsideRestore() async throws {
        let transport = ShadowTransport()
        // What the helper's configure leaves: both boards ADAT/SMUX.
        transport.shadow = USBWriteShadow(digital: [0x3400: 0, 0x3401: 0])
        let conn = XPCDeviceConnection(identifier: USBDeviceIdentifier(
            vendorID: ApogeeUSB.vendorID, productID: ApogeeUSB.SymphonyIO.pid16ch, deviceUID: "shadow")!,
            transport: transport)
        let board0 = PropertyAddress(selector: .opticalInFormat, element: 0)
        let board1 = PropertyAddress(selector: .opticalInFormat, element: 1)
        try await conn.setProperty(board0, value: .uint32(0))
        try await conn.setProperty(board1, value: .uint32(0))
        #expect(transport.setPropertyCalls.isEmpty, "no 0x34 when the unit holds it")
        try await conn.setProperty(board1, value: .uint32(1))
        #expect(transport.setPropertyCalls == [0x34], "a different format is sent")
        transport.shadow = nil
        try await conn.setProperty(board0, value: .uint32(0))
        #expect(transport.setPropertyCalls == [0x34, 0x34], "a helper that does not say gets the write")
    }
}

private final class ShadowTransport: XPCTransport, @unchecked Sendable {
    var shadow: USBWriteShadow?
    var setPropertyCalls: [UInt8] = []
    var isConnected: Bool { true }
    func writeShadow() async -> USBWriteShadow? { shadow }
    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        setPropertyCalls.append(bRequest)
    }
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        XPCPropertyReply(status: 0, data: Data(count: Int(dataLength)))
    }
    func getSoftwareMeterLevels() async -> (Float, Float)? { nil }
    func setSwReturnMute(_ muted: Bool) {}
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {}
    func setSwReturnLevel(_ dB: Double) {}
    func setSwReturnProcessing(_ enabled: Bool) {}
    func resetAudioOutput() {}
}

// MARK: - Signed-helper wire contract (anonymous local XPC, no Mach service)

private final class PairPeer: @unchecked Sendable {
    let listener = xpc_connection_create(nil, .main)
    var version: UInt64 = 17
    var active = false, loseReceipt = false, refuse = false, badStatus = false
    var duringReply: (() -> Void)?
    var extraRow = false
    var requests = 0
    var packets: [String] = []
    var change: ((xpc_object_t, xpc_object_t) -> Void)?

    init() {
        xpc_connection_set_event_handler(listener) { [weak self] peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            xpc_connection_set_target_queue(peer, .main)
            xpc_connection_set_event_handler(peer) { [weak self] msg in
                guard let self, xpc_get_type(msg) == XPC_TYPE_DICTIONARY,
                      let sender = xpc_dictionary_get_remote_connection(msg),
                      let reply = xpc_dictionary_create_reply(msg),
                      let name = xpc_dictionary_get_string(msg, "command") else { return }
                switch String(cString: name) {
                case "helperVersion": status(reply)
                case "openControlOnlyPair":
                    requests += 1
                    let ids = xpc_dictionary_get_array(msg, "registryIDs")
                    #expect(ids.map { xpc_array_get_count($0) == 2 && xpc_array_get_uint64($0, 0) == 1 &&
                        xpc_array_get_uint64($0, 1) == 2 } == true)
                    active = !refuse
                    if loseReceipt { return }
                    xpc_dictionary_set_int64(reply, "status", refuse ? -1 : 0)
                default:
                    let id = xpc_dictionary_get_uint64(msg, "registryID")
                    let token = xpc_dictionary_get_uint64(msg, "sessionToken")
                    #expect(xpc_dictionary_get_bool(msg, "controlOnly"))
                    #expect(xpc_dictionary_get_value(msg, "controlOnlyToken") == nil)
                    #expect(token == 100 + id)
                    let edit = xpc_dictionary_get_bool(msg, "headphoneEdit")
                    packets.append("\(id) " + (edit ? "edit" : String(cString: name)))
                    if !badStatus { xpc_dictionary_set_int64(reply, "status", 0) }
                    var byte = UInt8(truncatingIfNeeded: id)
                    xpc_dictionary_set_data(reply, "data", &byte, 1)
                }
                duringReply?()
                xpc_connection_send_message(sender, reply)
            }
            xpc_connection_resume(peer)
        }
        xpc_connection_resume(listener)
    }

    func transport() -> MachXPCTransport {
        let peer = xpc_connection_create_from_endpoint(xpc_endpoint_create(listener))
        return MachXPCTransport(connection: peer, queue: DispatchQueue(label: "test.pair"))
    }

    private func status(_ reply: xpc_object_t) {
        xpc_dictionary_set_uint64(reply, "helperVersion", version)
        xpc_dictionary_set_uint64(reply, "controlOnlyProductID", 15)
        xpc_dictionary_set_string(reply, "controlOnlyMode", "proToolsHD")
        xpc_dictionary_set_uint64(reply, "controlOnlyToken", 101)
        xpc_dictionary_set_uint64(reply, "controlOnlyCurrentRegistryID", 1)
        xpc_dictionary_set_bool(reply, "controlOnlyPairSupported", true)
        xpc_dictionary_set_bool(reply, "controlOnlyPairActive", active)
        xpc_dictionary_set_bool(reply, "controlOnlyAudioPresent", false)
        xpc_dictionary_set_bool(reply, "controlOnlyListingFailed", false)
        let units = xpc_array_create(nil, 0)
        for id: UInt64 in [2, 1] {
            let row = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_uint64(row, "registryID", id)
            xpc_dictionary_set_uint64(row, "locationID", id * 10)
            xpc_dictionary_set_uint64(row, "productID", id == 1 ? 15 : 14)
            xpc_dictionary_set_string(row, "mode", id == 1 ? "proToolsHD" : "standalone")
            xpc_dictionary_set_bool(row, "current", id == 1)
            xpc_dictionary_set_string(row, "state", "ready")
            xpc_dictionary_set_uint64(row, "sessionToken", 100 + id)
            xpc_dictionary_set_uint64(row, "attachment", id)
            xpc_dictionary_set_uint64(row, "identity", 200 + id)
            xpc_dictionary_set_string(row, "firmware", "1.2.3")
            xpc_dictionary_set_uint64(row, "controlOnlyRefusedRequests", id)
            for key in ["HeadphonesAndInserts", "MainOutputFormat", "MainOutputClears", "Meters", "Monitor"] {
                xpc_dictionary_set_bool(row, "controlOnly" + key, id == 2)
            }
            if id == 2 { change?(reply, row) }
            xpc_array_append_value(units, row)
        }
        if extraRow { xpc_array_append_value(units, xpc_bool_create(false)) }
        xpc_dictionary_set_value(reply, "controlOnlyUnits", units)
    }
}

@MainActor
struct PairTransportTests {
    @Test func olderHelpersKeepLegacyBinding() async throws {
        let peer = PairPeer()
        defer { xpc_connection_cancel(peer.listener) }
        for version: UInt64 in 8...16 {
            peer.version = version
            let transport = peer.transport()
            let info = try #require(await transport.helperVersionInfo())
            let unit = try #require(ControlOnlyConnection(info: info, transport: transport))
            #expect(unit.supportsHDClockStatus == (version >= 14))
            #expect(unit.token == 101 && !info.controlOnlyPairSupported)
            #expect(await transport.openControlOnlyPair() == .refused)
        }
        #expect(peer.requests == 0)
    }

    @Test func malformedPairNeverOptsIn() async throws {
        let peer = PairPeer(), transport = peer.transport()
        defer { xpc_connection_cancel(peer.listener) }
        peer.extraRow = true
        #expect(await transport.openControlOnlyPair() == .refused)
        peer.extraRow = false
        peer.change = { _, row in xpc_dictionary_set_uint64(row, "registryID", 1) }
        let duplicate = try #require(await transport.helperVersionInfo())
        #expect(duplicate.controlOnlyUnits.isEmpty)
        for field in ["controlOnlyPairSupported", "controlOnlyPairActive", "controlOnlyAudioPresent", "controlOnlyListingFailed"] {
            peer.change = { reply, _ in xpc_dictionary_set_value(reply, field, nil) }
            #expect(await transport.openControlOnlyPair() == .refused)
        }
        for field in ["controlOnlyAudioPresent", "controlOnlyListingFailed"] {
            peer.change = { reply, _ in xpc_dictionary_set_bool(reply, field, true) }
            #expect(await transport.openControlOnlyPair() == .refused)
        }
        for field in ["registryID", "productID", "locationID", "mode", "current", "state", "attachment",
                      "sessionToken", "controlOnlyMonitor", "controlOnlyMeters", "controlOnlyMainOutputFormat",
                      "controlOnlyHeadphonesAndInserts", "controlOnlyMainOutputClears", "controlOnlyRefusedRequests",
                      "firmware", "identity"] {
            peer.change = { _, row in xpc_dictionary_set_int64(row, field, 1) }
            let info = try #require(await transport.helperVersionInfo())
            #expect(info.controlOnlyUnits.count == 1, "wrong type for \(field)")
            #expect(await transport.openControlOnlyPair() == .refused)
        }
        for (field, number): (String, UInt64) in [("registryID", 1), ("locationID", 10), ("sessionToken", 101),
                                                   ("attachment", 1), ("registryID", 0), ("locationID", .max),
                                                   ("productID", 15), ("attachment", 0), ("sessionToken", 0), ("identity", 0)] {
            peer.change = { _, row in xpc_dictionary_set_uint64(row, field, number) }
            #expect(await transport.openControlOnlyPair() == .refused)
        }
        peer.change = { _, row in xpc_dictionary_set_string(row, "firmware", "") }
        #expect(await transport.openControlOnlyPair() == .refused)
        for state in ["missing", "retry", "opening", "listed"] {
            peer.change = { _, row in xpc_dictionary_set_string(row, "state", state) }
            #expect(await transport.openControlOnlyPair() == .refused)
        }
        #expect(peer.requests == 0)
    }

    @Test func pairBindingAndRestart() async throws {
        let peer = PairPeer(), discovery = peer.transport()
        defer { xpc_connection_cancel(peer.listener) }
        peer.active = true
        #expect(await discovery.controlOnlyPairConnections(makeTransport: peer.transport).isEmpty)
        peer.refuse = true
        #expect(await discovery.openControlOnlyPair() == .refused)
        peer.active = true
        #expect(await discovery.controlOnlyPairConnections(makeTransport: peer.transport).isEmpty)
        peer.refuse = false
        peer.loseReceipt = true
        #expect(await discovery.openControlOnlyPair() == .noReply)
        peer.active = false
        #expect(await discovery.controlOnlyPairConnections(makeTransport: peer.transport).isEmpty)
        peer.active = true
        peer.change = { _, row in xpc_dictionary_set_uint64(row, "registryID", 3) }
        #expect(await discovery.controlOnlyPairConnections(makeTransport: peer.transport).isEmpty)
        peer.change = { _, row in
            xpc_dictionary_set_string(row, "state", "retry")
            xpc_dictionary_set_uint64(row, "sessionToken", 0)
            xpc_dictionary_set_value(row, "identity", nil)
            xpc_dictionary_set_value(row, "firmware", nil)
        }
        let partial = await discovery.controlOnlyPairConnections(makeTransport: peer.transport)
        #expect(partial.map(\.registryID) == [1])
        peer.change = nil
        let pair = await discovery.controlOnlyPairConnections(makeTransport: peer.transport)
        try #require(pair.count == 2)
        let a = pair[0], b = pair[1]
        #expect(a.registryID == 1 && b.registryID == 2 && a.token == 101 && b.token == 102)
        #expect(a.identifier.mode == .proToolsHD && b.identifier.mode == .standalone)
        #expect(!a.supportsMonitor && b.supportsMonitor && !a.supportsMeters && b.supportsMeters)
        #expect(a.hardwareWriteGate !== b.hardwareWriteGate)
        _ = await b.transport.helperVersionInfo()
        let read = USBControlRequest(direction: .read, request: 0x23, data: Data([0]))
        let write = USBControlRequest(direction: .write, request: 0x23, data: Data([21]))
        #expect(try await b.read(read) == Data([2]))
        #expect(try await a.headphoneAssignmentForEdit() == 1)
        await a.disconnect()
        await #expect(throws: (any Error).self) { try await a.userWrite(write) }
        try await b.userWrite(write)
        #expect(peer.packets == ["2 getProperty", "1 edit", "2 setProperty"])
        peer.badStatus = true
        await #expect(throws: (any Error).self) { try await b.userWrite(write) }
        await #expect(throws: (any Error).self) { try await b.read(read) }
        peer.badStatus = false
        discovery.bumpHelperEpoch()
        #expect(b.hardwareWriteGate?.allowsWrites == false)
        await #expect(throws: (any Error).self) { try await b.read(read) }
        #expect(peer.packets.count == 5)
        #expect(await discovery.controlOnlyPairConnections(makeTransport: peer.transport).isEmpty)
        peer.loseReceipt = false
        peer.duringReply = {
            if peer.requests == 3 { discovery.bumpHelperEpoch() }
        }
        #expect(await discovery.openControlOnlyPair() == .noReply)
        peer.duringReply = nil
        #expect(await discovery.openControlOnlyPair() == .accepted)
        let renewed = await discovery.controlOnlyPairConnections(makeTransport: peer.transport)
        let unit = try #require(renewed.first)
        let transport = try #require(unit.transport as? MachXPCTransport)
        transport.bumpHelperEpoch()
        #expect(!transport.hardwareWriteGate.allowsWrites)
        await #expect(throws: (any Error).self) { try await unit.read(read) }
        #expect(peer.packets.count == 5)
        let other = try #require(renewed.last)
        peer.duringReply = { discovery.bumpHelperEpoch() }
        await #expect(throws: (any Error).self) { try await other.read(read) }
        #expect(await discovery.openControlOnlyPair() == .refused)
        #expect(peer.requests == 4)
        peer.duringReply = nil
        #expect(await discovery.openControlOnlyPair() == .accepted)
        peer.duringReply = { discovery.bumpHelperEpoch() }
        #expect(await discovery.controlOnlyPairConnections(makeTransport: peer.transport).isEmpty)
    }
}
