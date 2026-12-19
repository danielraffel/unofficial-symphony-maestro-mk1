import Foundation
import MaestroCore
import CryptoKit

/// A private endpoint for compiling the saved state. It has no hardware handle,
/// write shadow, or XPC connection. A read can never suppress a saved write.
public final class USBRestoreRecording: XPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [USBControlRequest] = []
    public var writes: [USBControlRequest] { lock.withLock { records } }
    public var isConnected: Bool { true }

    public func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        try lock.withLock {
            guard records.count < USBRecordedRestorePlan.maximumRecords else {
                throw DeviceConnectionError.transportError("USB restore plan exceeds the record limit")
            }
            records.append(USBControlRequest(direction: .write, request: bRequest,
                                             value: wValue, index: wIndex, data: data))
        }
    }
    public func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16,
                                dataLength: UInt16) async throws -> XPCPropertyReply {
        throw DeviceConnectionError.notConnected
    }
    public init() {}
    public func getSoftwareMeterLevels() async -> (Float, Float)? { nil }
    public func setSwReturnMute(_ muted: Bool) {}
    public func setSwReturnLevel(_ dB: Double) {}
    public func setSwReturnProcessing(_ enabled: Bool) {}
    public func resetAudioOutput() {}
    public func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {}

    /// 0x54 packs both headphone assignments. An offline restore has its own
    /// register, initially at power-on defaults, separate from the live mapper.
    public func withHeadphoneRegister<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        try await SymphonyIOPropertyMapper.$recordedHeadphones.withValue(HeadphoneAssignmentRegister(), operation: body)
    }
}

public struct USBRecordedRestorePlan: Sendable {
    public let bytes: Data
    public let digest: Data
    public let writes: [USBControlRequest]

    // Each record is opcode, little-endian value and index, byte length, payload.
    // The maximum layout takes 256 input-strip writes plus returns, routes and settings.
    static let maximumRecords = 512

    public init?(_ writes: [USBControlRequest]) {
        guard (1...Self.maximumRecords).contains(writes.count) else { return nil }
        var bytes = Data()
        for w in writes {
            guard w.direction == .write, (1...4).contains(w.data.count),
                  Self.commands.contains(w.request) else { return nil }
            bytes.append(contentsOf: [w.request, UInt8(truncatingIfNeeded: w.value), UInt8(w.value >> 8),
                                      UInt8(truncatingIfNeeded: w.index), UInt8(w.index >> 8), UInt8(w.data.count)])
            bytes.append(w.data)
        }
        self.writes = writes
        self.bytes = bytes
        digest = Data(SHA256.hash(data: bytes))
    }

    public func seedHeadphoneRegister() -> UInt8? {
        guard let byte = writes.last(where: { $0.request == SymphonyIOCommand.headphoneAssignments.rawValue })?.data.first
        else { return nil }
        _ = SymphonyIOPropertyMapper.headphoneRegister.request(settingHP1: byte & 15, settingHP2: byte >> 4)
        return byte
    }

    static let commands = Set([
        SymphonyIOCommand.audioRouting, .mixerFaderLevel, .mixerInputPan, .mixerInputSolo, .mixerInputMute,
        .analogReferenceLevel, .digitalReferenceLevel, .softLimit, .speakerOutputMode, .activeSpeakerSet,
        .monitorOutputDim, .monitorSumToMono, .headphoneAssignments, .frontPanelMeterShow, .peakHold, .overHold
    ].map(\.rawValue))
}

/// Final values of the registers represented in a plan. A saved edit can
/// precede its throttled write. Only acknowledged or positively held values
/// count when comparing that saved image with this connection.
struct USBPlanValues {
    private enum Register: Hashable {
        case property(UInt8, UInt16, UInt16)
        case route(UInt8)
    }
    private var values: [Register: Data] = [:]

    mutating func note(_ write: USBControlRequest) {
        guard USBRecordedRestorePlan.commands.contains(write.request) else { return }
        if write.request == SymphonyIOCommand.audioRouting.rawValue {
            let bytes = Array(write.data)
            for i in stride(from: 0, to: bytes.count - 1, by: 2) {
                values[.route(bytes[i])] = Data([bytes[i + 1]])
            }
        } else {
            values[.property(write.request, write.value, write.index)] = write.data
        }
    }

    func holds(_ plan: USBRecordedRestorePlan) -> Bool {
        var saved = Self()
        for write in plan.writes { saved.note(write) }
        return saved.values.allSatisfy { values[$0.key] == $0.value }
    }

    /// The plan's registers this connection has not confirmed, for the log.
    func unconfirmed(_ plan: USBRecordedRestorePlan, limit: Int = 12) -> (count: Int, sample: [String]) {
        var saved = Self()
        for write in plan.writes { saved.note(write) }
        let missing = saved.values.filter { values[$0.key] != $0.value }
        let hex = { (d: Data?) in d.map { $0.map { String(format: "%02x", $0) }.joined() } ?? "-" }
        let sample = missing.prefix(limit).map { key, want -> String in
            switch key {
            case let .route(dest): return "route \(dest) want \(hex(want)) have \(hex(values[key]))"
            case let .property(req, value, index):
                return String(format: "0x%02x v%u i%u", req, value, index) + " want \(hex(want)) have \(hex(values[key]))"
            }
        }
        return (missing.count, sample.sorted())
    }
}
