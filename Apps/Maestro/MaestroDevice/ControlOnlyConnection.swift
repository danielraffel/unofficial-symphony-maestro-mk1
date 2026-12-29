import Foundation
import MaestroCore

/// USB control in HD and Standalone AIM has no Core Audio device.
/// Connect-time writes restore saved meter sources and the HD headphone crosspoints.
public final class ControlOnlyConnection: DeviceConnection, Sendable {
    public static let minimumHelperVersion: UInt64 = 8
    public let supportsHDClockStatus: Bool
    public let token: UInt64
    public let registryID: UInt64?
    public let supportsHeadphonesAndInserts: Bool
    public let supportsMonitor: Bool
    public let supportsMeters: Bool
    public let supportsMainOutputClears: Bool
    public let supportsMainOutputFormat: Bool
    public let identifier: USBDeviceIdentifier
    public let transport: any XPCTransport
    private let gate: HardwareWriteGate
    public var hardwareWriteGate: HardwareWriteGate? { gate }
    public var isConnected: Bool { transport.isConnected }

    public init?(info: XPCHelperVersionReply, transport: any XPCTransport) {
        guard info.version >= Self.minimumHelperVersion, info.token != 0, let pid = info.controlOnlyProductID,
              let id = USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID, productID: pid,
                                           deviceUID: "usb-control-\(info.token)"),
              id.mode.isControlOnly, id.mode == info.controlOnlyMode else { return nil }
        gate = (transport as? MachXPCTransport)?.hardwareWriteGate ?? HardwareWriteGate()
        supportsHDClockStatus = info.version >= 14 && id.mode == .proToolsHD
        token = info.token
        registryID = info.controlOnlyCurrentRegistryID
        supportsHeadphonesAndInserts = info.controlOnlyHeadphonesAndInserts
        supportsMonitor = info.controlOnlyMonitor
        supportsMeters = info.controlOnlyMeters
        supportsMainOutputClears = info.controlOnlyMainOutputClears
        supportsMainOutputFormat = info.controlOnlyMainOutputFormat
        self.identifier = id
        self.transport = transport
    }

    init?(row: ControlOnlyUnitInfo, transport: MachXPCTransport) {
        guard let session = row.session,
              let id = USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID, productID: row.productID,
                                           deviceUID: "usb-control-pair-\(session.attachment)"),
              id.mode.isControlOnly, id.mode == row.mode, transport.bindControlRow(row) else { return nil }
        gate = transport.hardwareWriteGate
        registryID = row.registryID
        token = session.sessionToken
        supportsHDClockStatus = row.mode == .proToolsHD
        supportsHeadphonesAndInserts = session.headphonesAndInserts
        supportsMonitor = session.monitor
        supportsMeters = session.meters
        supportsMainOutputClears = session.mainOutputClears
        supportsMainOutputFormat = session.mainOutputFormat
        identifier = id
        self.transport = transport
    }

    public func read(_ request: USBControlRequest) async throws -> Data {
        try Task.checkCancellation()
        let reply = try await transport.sendControlOnlyGetProperty(
            bRequest: request.request, wValue: request.value, wIndex: request.index,
            dataLength: UInt16(request.data.count))
        guard reply.status == 0, reply.data.count == request.data.count else {
            throw DeviceConnectionError.transportError("The Symphony did not return this setting.")
        }
        return reply.data
    }

    public func getProperty(_ address: PropertyAddress) async throws -> PropertyValue {
        let data = try await read(SymphonyIOPropertyMapper.buildReadRequest(for: address, controlOnlyInserts: supportsHeadphonesAndInserts))
        return try SymphonyIOPropertyMapper.decodeResponse(
            USBControlResponse(data: data, bytesTransferred: data.count), for: address)
    }

    public func headphoneAssignmentForEdit() async throws -> UInt8 {
        try gate.check()
        try Task.checkCancellation()
        let reply = try await transport.readHeadphoneAssignmentForEdit()
        guard reply.status == 0, reply.data.count == 1 else {
            throw DeviceConnectionError.transportError("The headphone assignment could not be read.")
        }
        return reply.data[0]
    }

    public func userWrite(_ request: USBControlRequest) async throws {
        try gate.check()
        try Task.checkCancellation()
        try await transport.sendControlOnlySetProperty(bRequest: request.request, wValue: request.value,
                                                      wIndex: request.index, data: request.data)
    }

    public func setProperty(_ address: PropertyAddress, value: PropertyValue) async throws {
        throw DeviceConnectionError.readOnly(address.selector)
    }

    public func hasProperty(_ address: PropertyAddress) async -> Bool {
        (try? await getProperty(address)) != nil
    }
    public func isPropertySettable(_ address: PropertyAddress) async -> Bool { false }
    public func addListener(_ listener: PropertyListener, for address: PropertyAddress) async {}
    public func removeListener(_ listener: PropertyListener, for address: PropertyAddress) async {}
    public func disconnect() async { gate.retire() }
}
