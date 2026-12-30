/// XPC-based DeviceConnection routing property operations through MaestroVolumeProxy.
///
/// Uses SymphonyIOPropertyMapper to convert property addresses to USB control requests,
/// then serializes them as XPC messages to the proxy daemon which executes them via
/// direct USB vendor EP0 commands.
///
/// This bypasses the broken Apogee daemon on macOS 26 and uses the same USB path
/// that the AudioServerPlugin's volume/mute controls already use successfully.

import MaestroCore
import Foundation

// MARK: - XPC Reply

/// Sendable reply from an XPC getProperty request.
public struct XPCPropertyReply: Sendable {
    /// 0 = success, negative = error.
    public let status: Int64
    /// Response data from the USB device.
    public let data: Data

    public init(status: Int64, data: Data) {
        self.status = status
        self.data = data
    }
}

private func wireBool(_ message: xpc_object_t, _ key: String) -> Bool? {
    guard let value = xpc_dictionary_get_value(message, key), xpc_get_type(value) == XPC_TYPE_BOOL else { return nil }
    return xpc_bool_get_value(value)
}

public struct ControlOnlyUnitInfo: Sendable, Equatable, Identifiable {
    public struct Session: Sendable, Equatable {
        public enum State: String, Sendable { case listed, opening, retry, ready }
        public let state: State
        public let attachment, sessionToken, refusedRequests: UInt64
        public let identity: UInt64?
        public let firmware: String?
        public let headphonesAndInserts, mainOutputFormat, mainOutputClears, monitor, meters: Bool

        public init(state: State, attachment: UInt64, sessionToken: UInt64,
                    refusedRequests: UInt64 = 0, identity: UInt64? = nil,
                    firmware: String? = nil, headphonesAndInserts: Bool = true,
                    mainOutputFormat: Bool = true, mainOutputClears: Bool = true,
                    monitor: Bool = true, meters: Bool = true) {
            self.state = state
            self.attachment = attachment
            self.sessionToken = sessionToken
            self.refusedRequests = refusedRequests
            self.identity = identity
            self.firmware = firmware
            self.headphonesAndInserts = headphonesAndInserts
            self.mainOutputFormat = mainOutputFormat
            self.mainOutputClears = mainOutputClears
            self.monitor = monitor
            self.meters = meters
        }

        fileprivate init?(_ row: xpc_object_t) {
            func number(_ key: String) -> UInt64? {
                guard let field = xpc_dictionary_get_value(row, key), xpc_get_type(field) == XPC_TYPE_UINT64 else { return nil }
                return xpc_uint64_get_value(field)
            }
            guard let raw = xpc_dictionary_get_string(row, "state"), let state = State(rawValue: String(cString: raw)),
                  let attachment = number("attachment"), let token = number("sessionToken"),
                  let refused = number("controlOnlyRefusedRequests"), (state == .ready) == (token != 0),
                  state == .listed || attachment != 0,
                  let hp = wireBool(row, "controlOnlyHeadphonesAndInserts"),
                  let format = wireBool(row, "controlOnlyMainOutputFormat"),
                  let clears = wireBool(row, "controlOnlyMainOutputClears"),
                  let monitor = wireBool(row, "controlOnlyMonitor"), let meters = wireBool(row, "controlOnlyMeters")
            else { return nil }
            identity = number("identity")
            firmware = xpc_dictionary_get_string(row, "firmware").map(String.init(cString:))
            guard xpc_dictionary_get_value(row, "identity") == nil || (state == .ready && (identity ?? 0) != 0),
                  xpc_dictionary_get_value(row, "firmware") == nil || (state == .ready && firmware?.isEmpty == false)
            else { return nil }
            self.state = state
            self.attachment = attachment
            sessionToken = token
            refusedRequests = refused
            headphonesAndInserts = hp
            mainOutputFormat = format
            mainOutputClears = clears
            self.monitor = monitor
            self.meters = meters
        }
    }
    public let session: Session?
    public let registryID: UInt64
    public let locationID: UInt32
    public let productID: UInt16
    public let mode: USBMode
    public let isCurrent: Bool
    public var id: UInt64 { registryID }
    public init(registryID: UInt64, locationID: UInt32, productID: UInt16, mode: USBMode,
                isCurrent: Bool = false, session: Session? = nil) {
        self.session = session
        self.registryID = registryID
        self.locationID = locationID
        self.productID = productID
        self.mode = mode
        self.isCurrent = isCurrent
    }
}

public struct XPCFollowFrontPanelReply: Sendable, Equatable {
    public let succeeded: Bool
    public let enabled: Bool
    public init(succeeded: Bool, enabled: Bool) {
        self.succeeded = succeeded
        self.enabled = enabled
    }
}

public struct XPCHelperVersionReply: Sendable, Equatable {
    public let version: UInt64
    /// Nil means the helper answered its version question but predates the
    /// front-panel-follow field.
    public let followFrontPanel: Bool?
    public let controlOnlyProductID: UInt16?
    public let controlOnlyMode: USBMode?
    public let controlOnlyFPGAVersions: Bool
    public let controlOnlyMonitor: Bool
    public let controlOnlyMeters: Bool
    public let controlOnlyMainOutputClears: Bool
    public let controlOnlyMainOutputFormat: Bool
    public let controlOnlyHeadphonesAndInserts: Bool
    public let controlOnlyIdentity: UInt64?
    public let token: UInt64
    public let firmware: String?
    public let refusals: [String: UInt64]
    public let controlOnlyRefusedRequests: UInt64
    public let controlOnlyUnits: [ControlOnlyUnitInfo]
    public let controlOnlyCurrentRegistryID: UInt64?
    public let controlOnlySelectedRegistryID: UInt64?
    /// The helper could not enumerate the registry for this reply. The unit
    /// list is therefore a cached snapshot and cannot confirm a pending pick.
    /// Older helpers omit this field and decode as `false`.
    public let controlOnlyListingFailed: Bool
    public let controlOnlyPairSupported, controlOnlyPairActive, controlOnlyAudioPresent: Bool

    package var eligiblePair: [UInt64: UInt16]? {
        guard controlOnlyPairSupported, !controlOnlyListingFailed, !controlOnlyAudioPresent,
              controlOnlyUnits.count == 2 else { return nil }
        let a = controlOnlyUnits[0], b = controlOnlyUnits[1]
        guard a.registryID != b.registryID else { return nil }
        return [a.registryID: a.productID, b.registryID: b.productID]
    }
    public init(version: UInt64, followFrontPanel: Bool?, controlOnlyProductID: UInt16? = nil,
                controlOnlyMode: USBMode? = nil, controlOnlyIdentity: UInt64? = nil,
                controlOnlyHeadphonesAndInserts: Bool = false, controlOnlyMainOutputFormat: Bool = false,
                controlOnlyMainOutputClears: Bool = false, controlOnlyMonitor: Bool = false,
                controlOnlyMeters: Bool = false, controlOnlyRefusedRequests: UInt64 = 0, token: UInt64 = 0,
                firmware: String? = nil, refusals: [String: UInt64] = [:],
                controlOnlyUnits: [ControlOnlyUnitInfo] = [], controlOnlyCurrentRegistryID: UInt64? = nil,
                controlOnlySelectedRegistryID: UInt64? = nil, controlOnlyListingFailed: Bool = false,
                controlOnlyPairSupported: Bool = false, controlOnlyPairActive: Bool = false,
                controlOnlyAudioPresent: Bool = false, controlOnlyFPGAVersions: Bool = false) {
        self.controlOnlyFPGAVersions = version >= 18 && controlOnlyFPGAVersions
        self.controlOnlyPairSupported = version >= 17 && controlOnlyPairSupported
        self.controlOnlyPairActive = self.controlOnlyPairSupported && controlOnlyPairActive
        self.controlOnlyAudioPresent = controlOnlyAudioPresent
        self.version = version
        self.followFrontPanel = followFrontPanel
        self.token = token
        self.firmware = firmware
        self.refusals = refusals
        self.controlOnlyProductID = controlOnlyProductID
        self.controlOnlyMonitor = controlOnlyMonitor
        self.controlOnlyMeters = controlOnlyMeters
        self.controlOnlyMainOutputClears = controlOnlyMainOutputClears
        self.controlOnlyMainOutputFormat = controlOnlyMainOutputFormat
        self.controlOnlyHeadphonesAndInserts = controlOnlyHeadphonesAndInserts
        self.controlOnlyMode = controlOnlyMode
        self.controlOnlyIdentity = controlOnlyIdentity
        self.controlOnlyRefusedRequests = controlOnlyRefusedRequests
        // Picker numbers follow physical ports regardless of mode or PID priority.
        self.controlOnlyUnits = controlOnlyUnits.sorted { lhs, rhs in
            if lhs.locationID == rhs.locationID { return lhs.registryID < rhs.registryID }
            if lhs.locationID == 0 { return false }
            return rhs.locationID == 0 || lhs.locationID < rhs.locationID
        }
        self.controlOnlySelectedRegistryID = controlOnlySelectedRegistryID
        self.controlOnlyCurrentRegistryID = controlOnlyCurrentRegistryID
        self.controlOnlyListingFailed = controlOnlyListingFailed
    }
}

public enum ControlOnlySelectionResult: Sendable, Equatable {
    case accepted
    case refused
    case noReply
}

// MARK: - XPC Transport Protocol

/// Abstraction over the XPC connection for testability.
///
/// Real implementation uses `xpc_connection_t`; tests can substitute a mock.
public protocol XPCTransport: Sendable {
    /// Counts the times the helper behind this connection went away
    /// (restarted or crashed) while the app kept running. Unit A's connection
    /// generation does not change then, but the helper that answers next
    /// programs the direct routes again, so the app's restore must run again.
    var helperEpoch: UInt64 { get }
    func observeHelperEpoch(_ observer: @escaping @Sendable () -> Void)

    /// Send a setProperty message and await the proxy's reply. Throws if the XPC
    /// round-trip fails or the proxy reports a non-zero (USB write) status (S5).
    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws
    func sendControlOnlySetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws

    /// Send a getProperty message and wait for a reply.
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply
    func sendControlOnlyGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply

    /// One HD assignment GET immediately before the user's three writes.
    func readHeadphoneAssignmentForEdit() async throws -> XPCPropertyReply

    /// Query software return meter peaks from proxy render callback.
    /// Returns (peakL, peakR) in linear 0..1, or nil if not available.
    func getSoftwareMeterLevels() async -> (Float, Float)?

    /// Per-USB-playback-channel peaks measured in the proxy render callback,
    /// linear 0..1, index = USB channel (0/1 are post software gain/mute).
    /// Reading resets the proxy's accumulators, so a caller must not also call
    /// `getSoftwareMeterLevels()` in the same cycle. Returns nil when the proxy
    /// is unreachable. An older proxy that only reports L/R yields a 2-element
    /// array.
    func getSoftwareOutputPeaks() async -> [Float]?

    /// Set the proxy's software mute on USB playback 1-2. When it may be on is
    /// one rule, ``USBHelperSoftwareReturn``.
    func setSwReturnMute(_ muted: Bool)

    /// Send a mixer parameter command directly (bypasses generic setProperty).
    /// usbCmd: 0xB0=fader, 0xB1=pan, 0xB2=solo, 0xB3=mute.
    /// nValue = (mixer << 16) | channel, data = 1 byte value.
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8)
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8, completed: @escaping @Sendable (Bool) -> Void)

    /// Set the proxy's software SW Return gain in dB (both sides). Maestro keeps
    /// this at 0 dB: the unit's own mixer (strip 32) owns the Software Return
    /// fader. Overwrites both per-side gains.
    func setSwReturnLevel(_ dB: Double)

    /// Set one side of the software return independently.
    func setSwReturnChannelLevel(channel: Int, dB: Double)

    /// Select whether the software gain/mute stage should process USB channels 1-2.
    func setSwReturnProcessing(_ enabled: Bool)

    /// Ask the proxy to tear down and rebuild its output AudioUnit.
    ///
    /// This is the half "Reconnect Hardware" was missing. Reconnecting the app
    /// re-establishes the app-to-proxy link and clears stale meters, but the
    /// audio path is proxy-to-hardware -- so if the AudioUnit is bound to a
    /// device that has gone away (or to the wrong one), reconnecting the app
    /// cannot fix it. Rebuilding re-resolves the device, re-coerces the sample
    /// rate, recomputes the presentation delay and bumps the clock generation.
    func resetAudioOutput()

    /// The installed helper's version (`MAESTRO_HELPER_VERSION` in
    /// Drivers/VolumeProxy/MaestroVolumeProxy.c), nil when it did not answer:
    /// a helper from before the question existed, or one that is not there.
    func helperVersion() async -> UInt64?

    func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32) async -> Bool
    func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32,
                           intersect: Bool) async -> Bool

    func publishPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32,
                      intersect: Bool, plan: USBRecordedRestorePlan?, baseRevision: UInt64?, unitHoldsPlan: Bool) async -> USBPlanPublishResult
    @discardableResult func discardPlan(identity: UInt64, card0: UInt8, card1: UInt8) -> Task<Bool, Never>
    func reportRestoreSkipped(digest: Data, configure: UInt64)

    /// One compatibility reply containing both the helper epoch's version and
    /// the confirmed front-panel-follow value.
    func helperVersionInfo() async -> XPCHelperVersionReply?

    /// Select one of the helper's listed control-only units by its current
    /// registry ID. The helper remembers the USB location for re-enumeration.
    func selectControlOnlyUnit(registryID: UInt64) async -> Bool
    func selectControlOnlyUnitResult(registryID: UInt64) async -> ControlOnlySelectionResult

    func holdUnlockForRestore(_ enabled: Bool) async -> Bool
    func releaseUnlockAfterRestore() async -> Bool?
    func unlockOwed() async -> Bool?

    /// The helper-owned background front-panel-follow setting.
    func followFrontPanelEnabled() async -> Bool?

    /// Set the helper-owned setting. The reply contains both the disk-write
    /// result and the value the helper actually retained.
    func setFollowFrontPanel(_ enabled: Bool) async -> XPCFollowFrontPanelReply

    func muteHeadphoneAtConnectOutcome(configuration: USBHeadphoneConfiguration, index: UInt64) async -> USBHeadphoneMuteAtConnectResult

    /// The output the helper's volume and mute move now (1 speakers, 2
    /// Headphone 1, 3 Headphone 2), nil when it did not say.
    func helperMonitorOutput() async -> UInt64?

    /// Tell the helper which output the volume and mute of "Maestro USB" move
    /// from now on ("setMonitorOutput"), with that output's current level
    /// (attenuation, 0-64 dB) and mute. Nothing is written to the unit.
    /// False when the helper refused or did not answer.
    func setMonitorOutput(_ output: UInt64, attenuation: UInt64, muted: Bool) async -> Bool

    /// Record a headphone level and/or mute observed by Maestro without
    /// writing the unit. The helper uses it for front-panel changes and the
    /// post-connect seed, which preserves any safer pending restore value.
    func noteHeadphoneState(configuration: USBHeadphoneConfiguration, index: UInt64, attenuation: UInt64?,
                            muted: Bool?, connectSeed: Bool) async -> USBHeadphoneNoteResult

    /// Mute a headphone only if the helper still has this configuration open.
    func muteHeadphoneAtConnect(configuration: USBHeadphoneConfiguration, index: UInt64) async -> Bool

    /// Reconcile the selected Mac control without echoing a USB mute write.
    func syncHeadphoneMuteAtConnect(configuration: USBHeadphoneConfiguration, index: UInt64, muted: Bool) async -> Bool

    /// What the unit holds of what the helper wrote to it since it opened it
    /// (helper "getWriteShadow"): nil from a helper without the question, or
    /// with no unit open.
    func writeShadow() async -> USBWriteShadow?

    /// Whether the transport is connected.
    var isConnected: Bool { get }
}

/// The USB handle and configure on which a headphone observation was made.
public struct USBHeadphoneConfiguration: Codable, Equatable, Sendable {
    public let unitIdentity: UInt64
    public let helperInstance: UInt64
    public let configures: UInt64

    public init(unitIdentity: UInt64, helperInstance: UInt64, configures: UInt64) {
        self.unitIdentity = unitIdentity
        self.helperInstance = helperInstance
        self.configures = configures
    }
}

public enum USBHeadphoneNoteResult: Int64, Sendable {
    case accepted = 0
    case pendingRestore = -4
    case changedSinceRestore = -5
    case failed = -1
}

public enum USBHeadphoneMuteAtConnectResult: Int64, Sendable {
    case accepted = 0
    case followedFrontPanelUnmuted = -6
    case failed = -1
}

public enum USBPlanPublishResult: Int64, Sendable {
    case accepted = 0
    case storageFailed = -1
    case planRefused = -3
    case staleRevision = -4
}

/// What the unit holds, as far as the helper knows: every route and digital
/// format setting (0x34 optical format, 0x35/0x36 S/PDIF coax, per board) it
/// has written to the unit it has open and the unit took, configure's direct
/// table included. Forgotten by the helper when the unit goes away.
///
/// The connect restore skips a write the unit already holds
/// (``XPCDeviceConnection/beginRestoreElision()``): 0.9.25 rewrote every saved
/// route, both headphones and the optical format while USB audio played,
/// about 3 s after a replug, and the owner heard the audio stop briefly.
/// Only the routes of audible destinations (outputs 32-63, headphones
/// 224-227) and the digital settings are ever skipped.
public struct USBWriteShadow: Sendable, Equatable {
    /// Output and headphone pairs silenced by this configure (zero before helper 7).
    public var silencedPairs: UInt32 = 0
    public var supportsUnitHoldsPlan = false
    public var planRevision: UInt64?
    public var replayState: String?
    public var replayReason: String?
    public var replayRemainingMs: UInt64 = 0
    public var appliedPlanDigest: Data?
    public var appliedPlanConfigure: UInt64?
    public var appliedPlanCards: [UInt8]?
    /// Destination to source.
    public var routes: [UInt8: UInt8]
    /// `(request << 8) | board` to value.
    public var digital: [UInt16: UInt8]
    /// How many times the helper has configured a unit since it started
    /// (each configure rewrites the output and headphone routes); nil from
    /// a helper that does not say.
    public var configures: UInt64?
    /// Whether each headphone's saved level and mute were verified during the
    /// most recent configure, with the identity the helper read in that configure.
    public var headphoneLevelVerified: [Bool]
    public var headphoneMuteVerified: [Bool]
    public var headphoneUnitIdentity: UInt64?
    public var helperInstance: UInt64?
    public var unlockOwed: Bool?

    public init(routes: [UInt8: UInt8] = [:], digital: [UInt16: UInt8] = [:], configures: UInt64? = nil,
                headphoneLevelVerified: [Bool] = [], headphoneMuteVerified: [Bool] = [],
                headphoneUnitIdentity: UInt64? = nil, helperInstance: UInt64? = nil) {
        self.routes = routes
        self.digital = digital
        self.configures = configures
        self.headphoneLevelVerified = headphoneLevelVerified
        self.headphoneMuteVerified = headphoneMuteVerified
        self.headphoneUnitIdentity = headphoneUnitIdentity
        self.helperInstance = helperInstance
    }

    static func isAudibleDestination(_ destination: UInt8) -> Bool {
        (32...63).contains(destination) || (224...227).contains(destination)
    }

    private static func routePairs(_ request: USBControlRequest) -> [(UInt8, UInt8)]? {
        guard request.request == SymphonyIOCommand.audioRouting.rawValue,
              !request.data.isEmpty, request.data.count % 2 == 0 else { return nil }
        let bytes = Array(request.data)
        return stride(from: 0, to: bytes.count, by: 2).map { (bytes[$0], bytes[$0 + 1]) }
    }

    /// Whether `request` is a digital format write (0x34 optical format,
    /// 0x35/0x36 S/PDIF Coax, board 0 or 1) the shadow keeps.
    static func isDigitalFormatWrite(_ request: USBControlRequest) -> Bool {
        digitalKey(request) != nil
    }

    private static func digitalKey(_ request: USBControlRequest) -> UInt16? {
        guard (0x34...0x36).contains(request.request), request.value == 0, request.index <= 1,
              request.data.count == 1 else { return nil }
        return UInt16(request.request) << 8 | request.index
    }

    /// Whether the unit already holds everything `request` writes, and it is
    /// one of the writes that may be skipped.
    public func holds(_ request: USBControlRequest) -> Bool {
        if let pairs = Self.routePairs(request) {
            return pairs.allSatisfy { Self.isAudibleDestination($0.0) && routes[$0.0] == $0.1 }
        }
        if let key = Self.digitalKey(request) { return digital[key] == request.data.first }
        return false
    }

    /// `request` was sent: what the unit holds now (unknown where it failed).
    public mutating func note(_ request: USBControlRequest, ok: Bool) {
        if let pairs = Self.routePairs(request) {
            for (destination, source) in pairs { routes[destination] = ok ? source : nil }
        } else if let key = Self.digitalKey(request) {
            digital[key] = ok ? request.data.first : nil
        }
    }
}

public extension XPCTransport {
    func selectControlOnlyUnit(registryID: UInt64) async -> Bool { false }
    func selectControlOnlyUnitResult(registryID: UInt64) async -> ControlOnlySelectionResult {
        await selectControlOnlyUnit(registryID: registryID) ? .accepted : .refused
    }
    func sendControlOnlySetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        throw DeviceConnectionError.notConnected
    }
    func sendControlOnlyGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        throw DeviceConnectionError.notConnected
    }
    func readHeadphoneAssignmentForEdit() async throws -> XPCPropertyReply {
        try await sendControlOnlyGetProperty(bRequest: SymphonyIOCommand.headphoneAssignments.rawValue,
                                             wValue: 0, wIndex: 0, dataLength: 1)
    }
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8, completed: @escaping @Sendable (Bool) -> Void) {
        sendMixerParam(usbCmd: usbCmd, mixer: mixer, channel: channel, value: value)
        completed(false) // This transport supplies no acknowledgement.
    }

    /// Transports that predate per-channel software peaks report nothing; the
    /// app then keeps its SW Return L/R path and shows no software output meters.
    func getSoftwareOutputPeaks() async -> [Float]? { nil }

    /// Transports that do not model configure reports use the legacy path.
    func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32) async -> Bool { false }
    func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32,
                           intersect: Bool) async -> Bool {
        await setProtectedPairs(identity: identity, card0: card0, card1: card1, mask: mask)
    }
    func publishPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32,
                      intersect: Bool, plan: USBRecordedRestorePlan?, baseRevision: UInt64?, unitHoldsPlan: Bool) async -> USBPlanPublishResult {
        guard plan == nil else { return .storageFailed }
        return await setProtectedPairs(identity: identity, card0: card0, card1: card1, mask: mask,
                                       intersect: intersect) ? .accepted : .storageFailed
    }
    func discardPlan(identity: UInt64, card0: UInt8, card1: UInt8) -> Task<Bool, Never> { Task { false } }
    func reportRestoreSkipped(digest: Data, configure: UInt64) {}
    func helperVersion() async -> UInt64? { XPCDeviceConnection.audioOutputHelperVersion }
    func helperVersionInfo() async -> XPCHelperVersionReply? {
        guard let version = await helperVersion() else { return nil }
        return XPCHelperVersionReply(version: version, followFrontPanel: await followFrontPanelEnabled())
    }
    func holdUnlockForRestore(_ enabled: Bool) async -> Bool { false }
    func releaseUnlockAfterRestore() async -> Bool? { nil }
    func unlockOwed() async -> Bool? { await writeShadow()?.unlockOwed }
    func followFrontPanelEnabled() async -> Bool? { nil }
    func setFollowFrontPanel(_ enabled: Bool) async -> XPCFollowFrontPanelReply {
        XPCFollowFrontPanelReply(succeeded: false, enabled: false)
    }
    func muteHeadphoneAtConnectOutcome(configuration: USBHeadphoneConfiguration, index: UInt64) async -> USBHeadphoneMuteAtConnectResult {
        await muteHeadphoneAtConnect(configuration: configuration, index: index) ? .accepted : .failed
    }

    /// Transports that do not model the helper's volume output say nothing
    /// and accept nothing.
    func helperMonitorOutput() async -> UInt64? { nil }
    func setMonitorOutput(_ output: UInt64, attenuation: UInt64, muted: Bool) async -> Bool { false }
    func noteHeadphoneState(configuration: USBHeadphoneConfiguration, index: UInt64, attenuation: UInt64?,
                            muted: Bool?, connectSeed: Bool) async -> USBHeadphoneNoteResult { .failed }
    func muteHeadphoneAtConnect(configuration: USBHeadphoneConfiguration, index: UInt64) async -> Bool { false }
    func syncHeadphoneMuteAtConnect(configuration: USBHeadphoneConfiguration, index: UInt64, muted: Bool) async -> Bool { false }
    /// Transports that do not model the helper's record know nothing: every
    /// write is sent.
    func writeShadow() async -> USBWriteShadow? { nil }

    func setSwReturnChannelLevel(channel: Int, dB: Double) {
        // Older test transports and proxies use the linked command.  The real
        // transport overrides this with the side-specific XPC message.
        setSwReturnLevel(dB)
    }
}

// MARK: - Mach XPC Transport (real implementation)

extension XPCTransport {
    public var helperEpoch: UInt64 { 0 }
    public func observeHelperEpoch(_ observer: @escaping @Sendable () -> Void) {}
}

/// Pair discovery owns the opt-in. Use the already enumerated set for
/// the request, then a fresh report from this peer to bind each ready row.
package protocol ControlOnlyPairDiscovery: XPCTransport, AnyObject {
    func requestSessions(for info: XPCHelperVersionReply, epoch: UInt64) async -> ControlOnlySelectionResult
    @MainActor func connection(for row: ControlOnlyUnitInfo, in info: XPCHelperVersionReply, epoch: UInt64) -> ControlOnlyConnection?
}

/// XPC transport connecting to the MaestroVolumeProxy LaunchDaemon.
public final class MachXPCTransport: ControlOnlyPairDiscovery, @unchecked Sendable {
    private let connection: xpc_connection_t
    private let queue: DispatchQueue
    public let hardwareWriteGate: HardwareWriteGate
    private var boundControlToken: UInt64 = 0
    private var boundRegistryID: UInt64?
    private var requestedPair: [UInt64: UInt16]?
    private let pairGates = NSHashTable<HardwareWriteGate>.weakObjects()
    private var _connected = true
    private let lock = NSLock()

    public convenience init(serviceName: String = "com.danielraffel.Maestro.volumeproxy",
                            hardwareWriteGate: HardwareWriteGate = HardwareWriteGate()) {
        let queue = DispatchQueue(label: "com.danielraffel.Maestro.xpc-transport")
        // Tests never reach the real USB helper (and through it the unit).
        let connection = xpc_connection_create_mach_service(
            TestEnvironment.isRunningTests ? serviceName + ".unavailable-in-tests" : serviceName, queue, 0)
        self.init(connection: connection, queue: queue, hardwareWriteGate: hardwareWriteGate)
    }

    init(connection: xpc_connection_t, queue: DispatchQueue, hardwareWriteGate: HardwareWriteGate = HardwareWriteGate()) {
        self.connection = connection
        self.queue = queue
        self.hardwareWriteGate = hardwareWriteGate

        xpc_connection_set_event_handler(connection) { [weak self] event in
            guard xpc_get_type(event) == XPC_TYPE_ERROR else { return }
            // Interrupted or invalid: the helper went away. The one that
            // answers next configures the unit again (direct routes).
            // S5: Only CONNECTION_INVALID is terminal (service gone / cancelled).
            // CONNECTION_INTERRUPTED (e.g. proxy restart) is recoverable — the next
            // successful reply resets _connected, so never latch disconnected on it.
            if xpc_equal(event, XPC_ERROR_CONNECTION_INVALID) {
                self?.setConnected(false)
            }
            self?.bumpHelperEpoch()
        }
        xpc_connection_resume(connection)
    }

    private func setConnected(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        _connected = value
    }

    private var _helperEpoch: UInt64 = 0
    private var helperEpochObserver: (@Sendable () -> Void)?
    func bumpHelperEpoch() {
        let observer = lock.withLock {
            _helperEpoch &+= 1
            if boundRegistryID != nil { hardwareWriteGate.retire() }
            requestedPair = nil
            for gate in pairGates.allObjects { gate.retire() }
            pairGates.removeAllObjects()
            return helperEpochObserver
        }
        observer?()
    }
    public var helperEpoch: UInt64 { lock.withLock { _helperEpoch } }

    public func observeHelperEpoch(_ observer: @escaping @Sendable () -> Void) {
        lock.withLock { helperEpochObserver = observer }
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _connected
    }

    private func validControlReply(_ reply: xpc_object_t) -> Bool {
        lock.withLock {
            guard boundRegistryID != nil else { return true }
            guard _helperEpoch == 0, hardwareWriteGate.allowsWrites,
                  let status = xpc_dictionary_get_value(reply, "status") else { return false }
            return xpc_get_type(status) == XPC_TYPE_INT64
        }
    }

    private func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data,
                                 controlOnly: Bool) async throws {
        try hardwareWriteGate.check()
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setProperty")
        xpc_dictionary_set_uint64(msg, "bRequest", UInt64(bRequest))
        xpc_dictionary_set_uint64(msg, "wValue", UInt64(wValue))
        xpc_dictionary_set_uint64(msg, "wIndex", UInt64(wIndex))
        if controlOnly { try addressControlRequest(msg) }
        data.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                xpc_dictionary_set_data(msg, "data", base, ptr.count)
            }
        }
        // S5: observe the reply so a failed USB write surfaces as a thrown error
        // instead of a false success.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            xpc_connection_send_message_with_reply(connection, msg, queue) { [weak self] reply in
                if xpc_get_type(reply) == XPC_TYPE_ERROR {
                    continuation.resume(throwing: DeviceConnectionError.transportError("XPC reply error"))
                    return
                }
                guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
                    continuation.resume(throwing: DeviceConnectionError.transportError("XPC reply not a dictionary"))
                    return
                }
                if controlOnly && self?.validControlReply(reply) == false {
                    continuation.resume(throwing: DeviceConnectionError.notConnected)
                    return
                }
                // A successful reply proves the connection is alive again.
                self?.setConnected(true)
                let status = controlOnly ? xpc_dictionary_get_int64(reply, "status") : Self.status(reply)
                if status != 0 {
                    continuation.resume(throwing: DeviceConnectionError.transportError("USB write failed: status \(status)"))
                    return
                }
                continuation.resume(returning: ())
            }
        }
    }

    public func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        try await sendSetProperty(bRequest: bRequest, wValue: wValue, wIndex: wIndex, data: data, controlOnly: false)
    }

    public func sendControlOnlySetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        try await sendSetProperty(bRequest: bRequest, wValue: wValue, wIndex: wIndex, data: data, controlOnly: true)
    }

    private func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16,
                                 controlOnly: Bool, headphoneEdit: Bool = false) async throws -> XPCPropertyReply {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "getProperty")
        xpc_dictionary_set_uint64(msg, "bRequest", UInt64(bRequest))
        xpc_dictionary_set_uint64(msg, "wValue", UInt64(wValue))
        xpc_dictionary_set_uint64(msg, "wIndex", UInt64(wIndex))
        xpc_dictionary_set_uint64(msg, "dataLength", UInt64(dataLength))
        if headphoneEdit { xpc_dictionary_set_bool(msg, "headphoneEdit", true) }
        if controlOnly { try addressControlRequest(msg) }

        return try await withCheckedThrowingContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, msg, queue) { [weak self] reply in
                if xpc_get_type(reply) == XPC_TYPE_ERROR {
                    continuation.resume(throwing: DeviceConnectionError.transportError(
                        "XPC reply error"))
                    return
                }
                guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
                    continuation.resume(throwing: DeviceConnectionError.transportError(
                        "XPC reply not a dictionary"))
                    return
                }
                if controlOnly && self?.validControlReply(reply) == false {
                    continuation.resume(throwing: DeviceConnectionError.notConnected)
                    return
                }
                // S5: a successful reply proves the connection is alive again.
                self?.setConnected(true)

                let status = xpc_dictionary_get_int64(reply, "status")
                var responseData = Data()
                var dataLen: Int = 0
                if let dataPtr = xpc_dictionary_get_data(reply, "data", &dataLen), dataLen > 0 {
                    responseData = Data(bytes: dataPtr, count: dataLen)
                }
                continuation.resume(returning: XPCPropertyReply(
                    status: status, data: responseData))
            }
        }
    }

    public func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        try await sendGetProperty(bRequest: bRequest, wValue: wValue, wIndex: wIndex, dataLength: dataLength, controlOnly: false)
    }

    public func sendControlOnlyGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        try await sendGetProperty(bRequest: bRequest, wValue: wValue, wIndex: wIndex, dataLength: dataLength, controlOnly: true)
    }

    public func readHeadphoneAssignmentForEdit() async throws -> XPCPropertyReply {
        try await sendGetProperty(bRequest: SymphonyIOCommand.headphoneAssignments.rawValue, wValue: 0, wIndex: 0,
                                  dataLength: 1, controlOnly: true, headphoneEdit: true)
    }

    public func getSoftwareOutputPeaks() async -> [Float]? {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "getSoftwareMeterLevels")

        return await withCheckedContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, msg, queue) { reply in
                guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
                    continuation.resume(returning: nil)
                    return
                }
                var dataLen: Int = 0
                // Proxy >= this change: "levels16" = MAESTRO_SHM_CHANNELS floats.
                if let dataPtr = xpc_dictionary_get_data(reply, "levels16", &dataLen),
                   dataLen >= MemoryLayout<Float>.size * 2,
                   dataLen % MemoryLayout<Float>.size == 0 {
                    let n = dataLen / MemoryLayout<Float>.size
                    let peaks = dataPtr.bindMemory(to: Float.self, capacity: n)
                    continuation.resume(returning: Array(UnsafeBufferPointer(start: peaks, count: n)))
                    return
                }
                // Older proxy: only the SW Return L/R pair.
                guard let dataPtr = xpc_dictionary_get_data(reply, "levels", &dataLen),
                      dataLen == MemoryLayout<Float>.size * 2 else {
                    continuation.resume(returning: nil)
                    return
                }
                let peaks = dataPtr.bindMemory(to: Float.self, capacity: 2)
                continuation.resume(returning: [peaks[0], peaks[1]])
            }
        }
    }

    /// An older helper has no "helperVersion" command and sends no reply; the
    /// question is given two seconds.
    public func helperVersion() async -> UInt64? {
        await readHelperField("helperVersion") { reply in
            let version = xpc_dictionary_get_uint64(reply, "helperVersion")
            return version == 0 ? nil : version
        }
    }

    public func helperVersionInfo() async -> XPCHelperVersionReply? {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "helperVersion")
        let once = ResumeOnce<XPCHelperVersionReply?>()
        return await withCheckedContinuation { continuation in
            once.set(continuation)
            xpc_connection_send_message_with_reply(connection, msg, queue) { reply in
                guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { once.resume(nil); return }
                let version = xpc_dictionary_get_uint64(reply, "helperVersion")
                guard version != 0 else {
                    once.resume(nil); return
                }
                let followValue = xpc_dictionary_get_value(reply, "followFrontPanel")
                let productValue = xpc_dictionary_get_value(reply, "controlOnlyProductID")
                let productID = productValue.flatMap { UInt16(exactly: xpc_uint64_get_value($0)) }
                let mode: USBMode? = xpc_dictionary_get_string(reply, "controlOnlyMode").flatMap {
                    String(cString: $0) == "proToolsHD" ? .proToolsHD :
                    String(cString: $0) == "standalone" ? .standalone : nil
                }
                let identityValue = xpc_dictionary_get_value(reply, "controlOnlyIdentity")
                let token = xpc_dictionary_get_uint64(reply, "controlOnlyToken")
                self.lock.withLock {
                    if self.boundControlToken == 0 { self.boundControlToken = token }
                }
                var refusals = [String: UInt64]()
                if let counts = xpc_dictionary_get_dictionary(reply, "controlOnlyRefusals") {
                    xpc_dictionary_apply(counts) { key, value in
                        refusals[String(cString: key)] = xpc_uint64_get_value(value)
                        return true
                    }
                }
                let active = wireBool(reply, "controlOnlyPairActive")
                let audio = wireBool(reply, "controlOnlyAudioPresent")
                let failed = wireBool(reply, "controlOnlyListingFailed")
                var supported = version >= 17 && wireBool(reply, "controlOnlyPairSupported") == true &&
                    active != nil && audio != nil && failed != nil
                var units = [ControlOnlyUnitInfo]()
                if let listed = xpc_dictionary_get_value(reply, "controlOnlyUnits"), xpc_get_type(listed) == XPC_TYPE_ARRAY {
                    let count = xpc_array_get_count(listed)
                    for i in 0..<(version >= 17 ? min(count, 4) : count) {
                        let value = xpc_array_get_value(listed, i)
                        guard xpc_get_type(value) == XPC_TYPE_DICTIONARY else { continue }
                        let product = UInt16(exactly: xpc_dictionary_get_uint64(value, "productID")) ?? 0
                        guard let modeString = xpc_dictionary_get_string(value, "mode"),
                              let mode = USBMode(productID: product), mode.isControlOnly,
                              String(cString: modeString) == (mode == .proToolsHD ? "proToolsHD" : "standalone") else { continue }
                        let registryID = xpc_dictionary_get_uint64(value, "registryID")
                        guard registryID != 0 else { continue }
                        let session = version >= 17 ? ControlOnlyUnitInfo.Session(value) : nil
                        if version >= 17 {
                            guard session != nil, wireBool(value, "current") != nil,
                                  let location = xpc_dictionary_get_value(value, "locationID"),
                                  xpc_get_type(location) == XPC_TYPE_UINT64,
                                  UInt32(exactly: xpc_uint64_get_value(location)) != nil else { continue }
                        }
                        units.append(ControlOnlyUnitInfo(
                            registryID: registryID,
                            locationID: UInt32(truncatingIfNeeded: xpc_dictionary_get_uint64(value, "locationID")),
                            productID: product, mode: mode,
                            isCurrent: xpc_dictionary_get_bool(value, "current"), session: session))
                    }
                    if version >= 17 {
                        // Drop both sides of an ambiguous binding. Never promote
                        // two survivors of a malformed larger list to a pair.
                        let rows = units
                        units.removeAll { a in
                            rows.filter { b in
                                a.registryID == b.registryID ||
                                (a.locationID != 0 && a.locationID == b.locationID) ||
                                (a.session?.sessionToken != 0 && a.session?.sessionToken == b.session?.sessionToken) ||
                                (a.session?.attachment != 0 && a.session?.attachment == b.session?.attachment)
                            }.count > 1
                        }
                        supported = supported && units.count == count
                    }
                } else { supported = false }
                let currentRegistry = xpc_dictionary_get_uint64(reply, "controlOnlyCurrentRegistryID")
                let selectedRegistry = xpc_dictionary_get_uint64(reply, "controlOnlySelectedRegistryID")
                once.resume(XPCHelperVersionReply(version: version,
                                                  followFrontPanel: followValue.map { xpc_bool_get_value($0) },
                                                  controlOnlyProductID: productID,
                                                  controlOnlyMode: mode,
                                                  controlOnlyIdentity: identityValue.map { xpc_uint64_get_value($0) },
                                                  controlOnlyHeadphonesAndInserts: xpc_dictionary_get_bool(reply, "controlOnlyHeadphonesAndInserts"),
                                                  controlOnlyMainOutputFormat: xpc_dictionary_get_bool(reply, "controlOnlyMainOutputFormat"),
                                                  controlOnlyMainOutputClears: xpc_dictionary_get_bool(reply, "controlOnlyMainOutputClears"),
                                                  controlOnlyMonitor: xpc_dictionary_get_bool(reply, "controlOnlyMonitor"),
                                                  controlOnlyMeters: xpc_dictionary_get_bool(reply, "controlOnlyMeters"),
                                                  controlOnlyRefusedRequests: xpc_dictionary_get_uint64(reply, "controlOnlyRefusedRequests"),
                                                  token: token, firmware: xpc_dictionary_get_string(reply, "controlOnlyFirmware").map(String.init(cString:)),
                                                  refusals: refusals, controlOnlyUnits: units,
                                                  controlOnlyCurrentRegistryID: currentRegistry == 0 ? nil : currentRegistry,
                                                  controlOnlySelectedRegistryID: selectedRegistry == 0 ? nil : selectedRegistry,
                                                  controlOnlyListingFailed: failed ?? false,
                                                  controlOnlyPairSupported: supported, controlOnlyPairActive: active ?? false,
                                                  controlOnlyAudioPresent: audio ?? false,
                                                  controlOnlyFPGAVersions: wireBool(reply, "controlOnlyFPGAVersions") == true))
            }
            queue.asyncAfter(deadline: .now() + 2) { once.resume(nil) }
        }
    }

    /// Retain this discovery transport for the life of the pair. A receipt
    /// alone never authorizes a connection, even when another app opted in.
    public func openControlOnlyPair() async -> ControlOnlySelectionResult {
        let epoch = helperEpoch
        guard let info = await helperVersionInfo() else { return .refused }
        return await requestSessions(for: info, epoch: epoch)
    }

    package func requestSessions(for info: XPCHelperVersionReply, epoch: UInt64) async -> ControlOnlySelectionResult {
        guard let pair = info.eligiblePair,
              epoch == helperEpoch else { return .refused }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "openControlOnlyPair")
        let ids = xpc_array_create(nil, 0)
        for row in info.controlOnlyUnits { xpc_array_append_value(ids, xpc_uint64_create(row.registryID)) }
        xpc_dictionary_set_value(msg, "registryIDs", ids)
        let receipt = await selectionReceipt(msg)
        return lock.withLock {
            guard epoch == _helperEpoch else { return .noReply }
            requestedPair = receipt == .refused ? nil : pair
            return receipt
        }
    }

    /// A lost receipt can be resolved by fresh status on this same peer.
    /// A slow unit does not delay binding the ready one.
    public func controlOnlyPairConnections() async -> [ControlOnlyConnection] {
        await controlOnlyPairConnections { MachXPCTransport() }
    }

    func controlOnlyPairConnections(makeTransport: () -> MachXPCTransport) async -> [ControlOnlyConnection] {
        let epoch = helperEpoch
        guard let pair = lock.withLock({ requestedPair }), let info = await helperVersionInfo(),
              info.controlOnlyPairActive, info.eligiblePair == pair else { return [] }
        let connections = info.controlOnlyUnits.compactMap { row -> ControlOnlyConnection? in
            guard row.session?.state == .ready else { return nil }
            return ControlOnlyConnection(row: row, transport: makeTransport())
        }
        return lock.withLock {
            guard epoch == _helperEpoch, requestedPair == pair else { return [] }
            for connection in connections { pairGates.add(connection.hardwareWriteGate) }
            return connections
        }
    }

    /// No extra status trip and no throwaway peers for already bound tokens.
    package func connection(for row: ControlOnlyUnitInfo, in info: XPCHelperVersionReply,
                            epoch: UInt64) -> ControlOnlyConnection? {
        guard info.controlOnlyPairActive, let pair = info.eligiblePair, info.controlOnlyUnits.contains(row),
              row.session?.state == .ready else { return nil }
        return lock.withLock {
            guard epoch == _helperEpoch, requestedPair == pair,
                  let unit = ControlOnlyConnection(row: row, transport: MachXPCTransport()) else { return nil }
            pairGates.add(unit.hardwareWriteGate)
            return unit
        }
    }

    func bindControlRow(_ row: ControlOnlyUnitInfo) -> Bool {
        lock.withLock {
            guard boundControlToken == 0, _helperEpoch == 0, let session = row.session,
                  session.state == .ready, session.sessionToken != 0 else { return false }
            boundControlToken = session.sessionToken
            boundRegistryID = row.registryID
            return true
        }
    }

    private func addressControlRequest(_ msg: xpc_object_t) throws {
        xpc_dictionary_set_bool(msg, "controlOnly", true)
        try lock.withLock {
            if let id = boundRegistryID {
                guard _helperEpoch == 0, hardwareWriteGate.allowsWrites else { throw DeviceConnectionError.notConnected }
                xpc_dictionary_set_uint64(msg, "registryID", id)
                xpc_dictionary_set_uint64(msg, "sessionToken", boundControlToken)
            } else {
                xpc_dictionary_set_uint64(msg, "controlOnlyToken", boundControlToken)
            }
        }
    }

    public func selectControlOnlyUnit(registryID: UInt64) async -> Bool {
        await selectControlOnlyUnitResult(registryID: registryID) == .accepted
    }

    public func selectControlOnlyUnitResult(registryID: UInt64) async -> ControlOnlySelectionResult {
        guard registryID != 0 else { return .refused }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "selectControlOnlyUnit")
        xpc_dictionary_set_uint64(msg, "registryID", registryID)
        return await selectionReceipt(msg)
    }

    private func selectionReceipt(_ msg: xpc_object_t) async -> ControlOnlySelectionResult {
        await requestReply(msg, timeout: 2, fallback: ControlOnlySelectionResult.noReply) { reply in
            xpc_dictionary_get_value(reply, "status").map {
                xpc_get_type($0) == XPC_TYPE_INT64 && xpc_int64_get_value($0) == 0
                    ? .accepted : .refused
            } ?? .refused
        }.value
    }

    public func followFrontPanelEnabled() async -> Bool? {
        await readHelperField("helperVersion") { reply in
            xpc_dictionary_get_value(reply, "followFrontPanel").map { xpc_bool_get_value($0) }
        }
    }

    public func setFollowFrontPanel(_ enabled: Bool) async -> XPCFollowFrontPanelReply {
        guard hardwareWriteGate.allowsWrites else {
            return XPCFollowFrontPanelReply(succeeded: false, enabled: false)
        }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setFollowFrontPanel")
        xpc_dictionary_set_bool(msg, "enabled", enabled)
        let failed = XPCFollowFrontPanelReply(succeeded: false, enabled: false)
        return await requestReply(msg, timeout: 20, fallback: failed) { reply in
            guard let value = xpc_dictionary_get_value(reply, "enabled"),
                  xpc_dictionary_get_value(reply, "status") != nil else { return failed }
            return XPCFollowFrontPanelReply(succeeded: Self.status(reply) == 0, enabled: xpc_bool_get_value(value))
        }.value
    }

    public func muteHeadphoneAtConnectOutcome(configuration: USBHeadphoneConfiguration, index: UInt64) async -> USBHeadphoneMuteAtConnectResult {
        guard hardwareWriteGate.allowsWrites, index <= 1 else { return .failed }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "muteHeadphoneAtConnect")
        setHeadphoneConfiguration(configuration, on: msg)
        xpc_dictionary_set_uint64(msg, "index", index)
        return USBHeadphoneMuteAtConnectResult(rawValue: await sendStatusCommand(msg)) ?? .failed
    }

    public func writeShadow() async -> USBWriteShadow? {
        await readHelperField("getWriteShadow", timeout: 0.5) { reply in
            guard xpc_dictionary_get_int64(reply, "status") == 0 else { return nil }
            func bytes(_ key: String, _ count: Int) -> [UInt8]? {
                var length = 0
                guard let pointer = xpc_dictionary_get_data(reply, key, &length), length == count else { return nil }
                return Array(UnsafeRawBufferPointer(start: pointer, count: length))
            }
            guard let routes = bytes("routes", 256), let routesKnown = bytes("routesKnown", 256),
                  let digital = bytes("digital", 6), let digitalKnown = bytes("digitalKnown", 6) else {
                return nil
            }
            var shadow = USBWriteShadow()
            shadow.supportsUnitHoldsPlan = xpc_dictionary_get_bool(reply, "supportsUnitHoldsPlan")
            shadow.replayState = xpc_dictionary_get_string(reply,"replayState").map { String(cString: $0) }
            shadow.replayReason = xpc_dictionary_get_string(reply, "replayReason").map { String(cString: $0) }
            shadow.replayRemainingMs = xpc_dictionary_get_uint64(reply,"replayRemainingMs")
            if let revision = xpc_dictionary_get_value(reply, "planRevision"), xpc_get_type(revision) == XPC_TYPE_UINT64 {
                shadow.planRevision = xpc_uint64_get_value(revision)
            }
            shadow.silencedPairs = UInt32(exactly: xpc_dictionary_get_uint64(reply, "silencedPairs")) ?? 0
            for destination in 0..<256 where routesKnown[destination] != 0 {
                shadow.routes[UInt8(destination)] = routes[destination]
            }
            for slot in 0..<6 where digitalKnown[slot] != 0 {
                shadow.digital[UInt16(0x34 + slot / 2) << 8 | UInt16(slot % 2)] = digital[slot]
            }
            if xpc_dictionary_get_value(reply, "configures") != nil {
                shadow.configures = xpc_dictionary_get_uint64(reply, "configures")
            }
            if let digest = bytes("appliedPlanDigest", 32), let cards = bytes("appliedPlanCards", 2),
               let count = xpc_dictionary_get_value(reply, "appliedPlanConfigure"), xpc_get_type(count) == XPC_TYPE_UINT64,
               let mask = xpc_dictionary_get_value(reply, "silencedPairs"), xpc_get_type(mask) == XPC_TYPE_UINT64,
               xpc_uint64_get_value(mask) == 0 {
                shadow.appliedPlanDigest = Data(digest)
                shadow.appliedPlanConfigure = xpc_uint64_get_value(count)
                shadow.appliedPlanCards = cards
            }
            func verification(_ key: String) -> [Bool] {
                guard let values = bytes(key, 2), values.allSatisfy({ $0 <= 1 }) else { return [] }
                return values.map { $0 == 1 }
            }
            shadow.headphoneLevelVerified = verification("headphoneLevelVerified")
            shadow.headphoneMuteVerified = verification("headphoneMuteVerified")
            let identity = xpc_dictionary_get_uint64(reply, "headphoneUnitIdentity")
            shadow.headphoneUnitIdentity = identity == 0 ? nil : identity
            let instance = xpc_dictionary_get_uint64(reply, "helperInstance")
            shadow.helperInstance = instance == 0 ? nil : instance
            shadow.unlockOwed = Self.unlockOwed(in: reply)
            return shadow
        }
    }

    public func unlockOwed() async -> Bool? {
        // The obligation can outlive the open handle and its routing shadow.
        await readHelperField("getWriteShadow", timeout: 0.5) { Self.unlockOwed(in: $0) }
    }

    private static func unlockOwed(in reply: xpc_object_t) -> Bool? {
        guard let value = xpc_dictionary_get_value(reply, "unlockOwed"),
              xpc_get_type(value) == XPC_TYPE_BOOL else { return nil }
        return xpc_bool_get_value(value)
    }

    private func readHelperField<Result: Sendable>(_ command: String, timeout: Double = 2,
        _ decode: @escaping @Sendable (xpc_object_t) -> Result?
    ) async -> Result? {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", command)
        return await requestReply(msg, timeout: timeout, fallback: nil, decode: decode).value
    }

    // Submit before returning so an offline edit just before quit is delivered.
    private func requestReply<R: Sendable>(_ msg: xpc_object_t, timeout: Double = 2, fallback: R,
                                           decode: @escaping @Sendable (xpc_object_t) -> R) -> Task<R, Never> {
        let (stream, reply) = AsyncStream<R>.makeStream()
        xpc_connection_send_message_with_reply(connection,msg,queue) { response in
            reply.yield(xpc_get_type(response) == XPC_TYPE_DICTIONARY ? decode(response) : fallback)
            reply.finish()
        }
        queue.asyncAfter(deadline: .now() + timeout) { reply.finish() }
        return Task { [self] in
            defer { withExtendedLifetime(self) {} }
            for await value in stream { return value }
            return fallback
        }
    }

    public func helperMonitorOutput() async -> UInt64? {
        await readHelperField("helperVersion") { reply in
            let output = xpc_dictionary_get_uint64(reply, "monitorOutput")
            return output == 0 ? nil : output
        }
    }

    /// A helper from before version 3 does not know the command and sends no
    /// reply; the question is given two seconds.
    public func setMonitorOutput(_ output: UInt64, attenuation: UInt64, muted: Bool) async -> Bool {
        guard hardwareWriteGate.allowsWrites else { return false }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setMonitorOutput")
        xpc_dictionary_set_uint64(msg, "output", output)
        xpc_dictionary_set_uint64(msg, "attenuation", attenuation)
        xpc_dictionary_set_bool(msg, "muted", muted)
        return await sendStatusCommand(msg) == 0
    }

    public func noteHeadphoneState(configuration: USBHeadphoneConfiguration, index: UInt64, attenuation: UInt64?,
                                   muted: Bool?, connectSeed: Bool) async -> USBHeadphoneNoteResult {
        guard index <= 1, attenuation.map({ $0 <= 64 }) ?? true, attenuation != nil || muted != nil,
              hardwareWriteGate.allowsWrites else { return .failed }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "noteHeadphoneState")
        setHeadphoneConfiguration(configuration, on: msg)
        if connectSeed { xpc_dictionary_set_bool(msg, "connectSeed", true) }
        xpc_dictionary_set_uint64(msg, "index", index)
        if let attenuation { xpc_dictionary_set_uint64(msg, "attenuation", attenuation) }
        if let muted { xpc_dictionary_set_bool(msg, "muted", muted) }
        return USBHeadphoneNoteResult(rawValue: await sendStatusCommand(msg)) ?? .failed
    }

    public func muteHeadphoneAtConnect(configuration: USBHeadphoneConfiguration, index: UInt64) async -> Bool {
        guard hardwareWriteGate.allowsWrites, index <= 1 else { return false }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "muteHeadphoneAtConnect")
        setHeadphoneConfiguration(configuration, on: msg)
        xpc_dictionary_set_uint64(msg, "index", index)
        return await sendStatusCommand(msg) == 0
    }

    public func syncHeadphoneMuteAtConnect(configuration: USBHeadphoneConfiguration, index: UInt64,
                                           muted: Bool) async -> Bool {
        guard hardwareWriteGate.allowsWrites, index <= 1 else { return false }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "syncHeadphoneMuteAtConnect")
        setHeadphoneConfiguration(configuration, on: msg)
        xpc_dictionary_set_uint64(msg, "index", index)
        xpc_dictionary_set_bool(msg, "muted", muted)
        return await sendStatusCommand(msg) == 0
    }

    private func setHeadphoneConfiguration(_ configuration: USBHeadphoneConfiguration, on message: xpc_object_t) {
        xpc_dictionary_set_uint64(message, "unitIdentity", configuration.unitIdentity)
        xpc_dictionary_set_uint64(message, "helperInstance", configuration.helperInstance)
        xpc_dictionary_set_uint64(message, "configures", configuration.configures)
    }

    private static func status(_ reply: xpc_object_t) -> Int64 {
        guard let value = xpc_dictionary_get_value(reply,"status"), xpc_get_type(value) == XPC_TYPE_INT64 else { return -1 }
        return xpc_int64_get_value(value)
    }

    private func sendStatusCommand(_ msg: xpc_object_t) async -> Int64 {
        await requestReply(msg, fallback: -1, decode: Self.status).value
    }

    public func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32) async -> Bool {
        await setProtectedPairs(identity: identity, card0: card0, card1: card1, mask: mask, intersect: false)
    }

    public func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32,
                                  intersect: Bool = false) async -> Bool {
        await publishPairs(identity: identity, card0: card0, card1: card1, mask: mask, intersect: intersect, plan: nil, baseRevision: nil, unitHoldsPlan: false) == .accepted
    }

    @discardableResult
    public func discardPlan(identity: UInt64, card0: UInt8, card1: UInt8) -> Task<Bool, Never> {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "discardPlan")
        xpc_dictionary_set_uint64(msg, "identity", identity)
        xpc_dictionary_set_uint64(msg, "card0", UInt64(card0))
        xpc_dictionary_set_uint64(msg, "card1", UInt64(card1))
        return requestReply(msg, fallback: false) { Self.status($0) == 0 }
    }

    public func reportRestoreSkipped(digest: Data, configure: UInt64) {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "restoreSkipped")
        xpc_dictionary_set_uint64(msg, "configures", configure)
        digest.withUnsafeBytes { xpc_dictionary_set_data(msg, "digest", $0.baseAddress, $0.count) }
        xpc_connection_send_message_with_reply(connection, msg, queue) { _ in }
    }

    public func publishPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32,
                      intersect: Bool, plan: USBRecordedRestorePlan?, baseRevision: UInt64?, unitHoldsPlan: Bool) async -> USBPlanPublishResult {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setProtectedPairs")
        xpc_dictionary_set_uint64(msg, "identity", identity)
        xpc_dictionary_set_uint64(msg, "card0", UInt64(card0))
        xpc_dictionary_set_uint64(msg, "card1", UInt64(card1))
        xpc_dictionary_set_uint64(msg, "mask", UInt64(mask))
        if let baseRevision { xpc_dictionary_set_uint64(msg, "baseRevision", baseRevision) }
        if let plan {
            if unitHoldsPlan { xpc_dictionary_set_bool(msg, "unitHoldsPlan", true) }
            plan.bytes.withUnsafeBytes { xpc_dictionary_set_data(msg, "restorePlan", $0.baseAddress, $0.count) }
            plan.digest.withUnsafeBytes { xpc_dictionary_set_data(msg, "restoreDigest", $0.baseAddress, $0.count) }
        }
        xpc_dictionary_set_bool(msg, "intersect", intersect)
        return USBPlanPublishResult(rawValue: await sendStatusCommand(msg)) ?? .storageFailed
    }

    public func holdUnlockForRestore(_ enabled: Bool) async -> Bool {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "holdUnlockForRestore")
        xpc_dictionary_set_bool(msg, "enabled", enabled)
        return await sendStatusCommand(msg) == 0
    }

    public func releaseUnlockAfterRestore() async -> Bool? {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "releaseUnlockAfterRestore")
        return await requestReply(msg, fallback: nil) { reply in
            Self.status(reply) == 0 ? Self.unlockOwed(in: reply) : nil
        }.value
    }

    public func getSoftwareMeterLevels() async -> (Float, Float)? {
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "getSoftwareMeterLevels")

        return await withCheckedContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, msg, queue) { reply in
                guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
                    continuation.resume(returning: nil)
                    return
                }
                var dataLen: Int = 0
                guard let dataPtr = xpc_dictionary_get_data(reply, "levels", &dataLen),
                      dataLen == MemoryLayout<Float>.size * 2 else {
                    continuation.resume(returning: nil)
                    return
                }
                let peaks = dataPtr.bindMemory(to: Float.self, capacity: 2)
                continuation.resume(returning: (peaks[0], peaks[1]))
            }
        }
    }

    public func setSwReturnMute(_ muted: Bool) {
        guard hardwareWriteGate.allowsWrites else { return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setSwReturnMute")
        xpc_dictionary_set_int64(msg, "muted", muted ? 1 : 0)
        // Reply-based — fire-and-forget silently dropped on macOS 26.
        xpc_connection_send_message_with_reply(connection, msg, queue) { reply in
            if xpc_get_type(reply) == XPC_TYPE_ERROR {
                print("[Maestro] setSwReturnMute XPC ERROR: \(reply)")
            }
        }
    }

    public func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {
        sendMixerParam(usbCmd: usbCmd, mixer: mixer, channel: channel, value: value, completed: { _ in })
    }
    public func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8, completed: @escaping @Sendable (Bool) -> Void) {
        guard hardwareWriteGate.allowsWrites else { completed(false); return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setMixerParam")
        xpc_dictionary_set_uint64(msg, "usbCmd", UInt64(usbCmd))
        xpc_dictionary_set_uint64(msg, "mixer", UInt64(mixer))
        xpc_dictionary_set_uint64(msg, "channel", UInt64(channel))
        xpc_dictionary_set_uint64(msg, "value", UInt64(value))
        // Use reply-based send — fire-and-forget messages from user processes
        // to LaunchDaemons are silently dropped on macOS 26.
        let reply = requestReply(msg, fallback: false) { Self.status($0) == 0 }
        Task { completed(await reply.value) }
    }

    public func setSwReturnLevel(_ dB: Double) {
        guard hardwareWriteGate.allowsWrites else { return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setSwReturnLevel")
        xpc_dictionary_set_double(msg, "dB", dB)
        xpc_connection_send_message_with_reply(connection, msg, queue) { reply in
            if xpc_get_type(reply) == XPC_TYPE_ERROR {
                print("[Maestro] setSwReturnLevel XPC ERROR: \(reply)")
            }
        }
    }

    public func setSwReturnChannelLevel(channel: Int, dB: Double) {
        guard hardwareWriteGate.allowsWrites else { return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setSwReturnChannelLevel")
        xpc_dictionary_set_int64(msg, "channel", Int64(channel == 0 ? 0 : 1))
        xpc_dictionary_set_double(msg, "dB", dB)
        xpc_connection_send_message_with_reply(connection, msg, queue) { reply in
            if xpc_get_type(reply) == XPC_TYPE_ERROR {
                print("[Maestro] setSwReturnChannelLevel XPC ERROR: \(reply)")
            }
        }
    }

    public func setSwReturnProcessing(_ enabled: Bool) {
        guard hardwareWriteGate.allowsWrites else { return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "setSwReturnProcessing")
        xpc_dictionary_set_int64(msg, "enabled", enabled ? 1 : 0)
        xpc_connection_send_message_with_reply(connection, msg, queue) { reply in
            if xpc_get_type(reply) == XPC_TYPE_ERROR {
                print("[Maestro] setSwReturnProcessing XPC ERROR: \(reply)")
            }
        }
    }

    public func resetAudioOutput() {
        guard hardwareWriteGate.allowsWrites else { return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, "command", "resetAudioOutput")
        xpc_connection_send_message_with_reply(connection, msg, queue) { reply in
            if xpc_get_type(reply) == XPC_TYPE_ERROR {
                print("[Maestro] resetAudioOutput XPC ERROR: \(reply)")
            }
        }
    }

}

/// Resumes a continuation with the first answer only.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    func set(_ continuation: CheckedContinuation<T, Never>) { lock.withLock { self.continuation = continuation } }
    func resume(_ value: T) {
        let pending = lock.withLock { () -> CheckedContinuation<T, Never>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}

// MARK: - XPC Device Connection

/// DeviceConnection implementation that routes through XPC to MaestroVolumeProxy.
///
/// Property selectors are mapped to raw USB fields by SymphonyIOPropertyMapper,
/// then sent as generic setProperty/getProperty XPC commands to the proxy.
public final class XPCDeviceConnection: DeviceConnection, @unchecked Sendable {
    private let writeGate = HardwareWriteGate()
    public var hardwareWriteGate: HardwareWriteGate? { writeGate }

    public let identifier: USBDeviceIdentifier

    private let transport: XPCTransport
    private let listenerStorage = XPCListenerStorage()
    /// Interactive edits awaiting the legacy unlock confirmation, protected by
    /// the connection lock and updated under the write sequence owner.
    private var deferredPhantomOffWrites: [ThunderboltPreset.Write]?
    private var restoreUnlockSupport: (epoch: UInt64, supported: Bool)?
    @MainActor private var restoreEnrollment: (epoch: UInt64, task: Task<Bool?, Never>)?

    /// Cached write-only properties.
    private let lock = NSLock()
    private var cachedSampleRate: Double = 48000
    private var cachedClockSource: UInt32 = 0
    private var cachedFrontPanelMeterBank: UInt32 = 0
    private var cachedMetersShowInput: [UInt32: UInt32] = [1: 0, 2: 0]
    private var cachedPeakHoldMode: UInt32 = 0
    private var cachedOversHoldMode: UInt32 = 0
    private var cachedPrefix: String = "A"

    /// Settings that are saved on the Mac and written back to the unit on
    /// connect: the same list as ThunderBridge, see
    /// ``DeviceSettingsStore/ownedSettings`` for what is in it and why. Most of
    /// them can also be read on USB, and reads still come from the hardware;
    /// storing them is what lets a power-cycled unit be put back.
    static let storedSelectors = Set(DeviceSettingsStore.ownedSettings)

    /// Whether stored settings are written to the unit on connect over USB.
    ///
    /// On. It was switched off for a day during hardware testing (2026-11-13)
    /// while intermittent clicking after power cycles was chased: the replayed
    /// writes were the only new traffic and were suspected. The clicking turned
    /// out to track what reached the unit WHILE IT WAS STARTING UP -- the
    /// helper reconfiguring it before macOS had published its audio device, and
    /// this app's reconnect burst a second later. With the helper standing down
    /// during start-up and the app waiting `AppState.usbSettleInterval` after
    /// the unit appears, three of three power cycles were clean and the
    /// 8.6-second clock disturbance that had accompanied every one was gone.
    ///
    /// The replay now runs only after that wait, before meter polling starts,
    /// and with a pause between writes. `MAESTRO_USB_REPLAY_SETTINGS=0` turns it
    /// off; any other value leaves it on, so a typo cannot disable it silently.
    public static let replaysOnConnect: Bool =
        ProcessInfo.processInfo.environment["MAESTRO_USB_REPLAY_SETTINGS"] != "0"

    /// Pause between replayed writes. The unit's controller serves this control
    /// endpoint and the audio stream; there is no reason to send it a burst.
    static let replaySpacing: Duration = .milliseconds(25)

    /// In-memory unless the app hands in a persistent one.
    public let settingsStore: DeviceSettingsStore

    /// See `XPCTransport.helperEpoch`.
    public var helperEpoch: UInt64 { transport.helperEpoch }

    public func observeHelperEpoch(_ observer: @escaping @Sendable () -> Void) {
        transport.observeHelperEpoch(observer)
    }

    /// The helper version this app is built for. From 2 on, every configure of
    /// the unit leaves both I/O boards and both headphones on direct sources
    /// and the helper mutes no mixer strip. An older helper puts Line 1/2 on
    /// Mixer 1 each time it configures the unit, with that mixer's inputs
    /// muted to hide them, so Maestro must not unmute them under it.
    /// This is the requirement for mixers and routing only; Volume Keys ›
    /// Audio Output needs `audioOutputHelperVersion`.
    public static let requiredHelperVersion: UInt64 = 2

    /// The first helper with "setMonitorOutput" (Volume Keys › Audio
    /// Output). An older one always moves the speakers with the keys; it is
    /// still safe for mixers and routing from `requiredHelperVersion` on.
    public static let audioOutputHelperVersion: UInt64 = 3

    /// The first helper that persists and restores both headphone states.
    public static let headphoneStateHelperVersion: UInt64 = 4

    /// The first helper with the optional background front-panel-follow poll.
    public static let frontPanelFollowHelperVersion: UInt64 = 5

    public static let restoreUnlockHoldHelperVersion: UInt64 = 6
    public static let protectedPairsHelperVersion: UInt64 = 7

    public func publishPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32,
                      intersect: Bool, plan: USBRecordedRestorePlan?, baseRevision: UInt64?, unitHoldsPlan: Bool) async -> USBPlanPublishResult {
        await transport.publishPairs(identity: identity, card0: card0, card1: card1, mask: mask,
                                     intersect: intersect, plan: plan, baseRevision: baseRevision, unitHoldsPlan: unitHoldsPlan)
    }

    @discardableResult
    public func discardPlan(identity: UInt64, card0: UInt8, card1: UInt8) -> Task<Bool, Never> {
        transport.discardPlan(identity: identity, card0: card0, card1: card1)
    }

    public func helperPlanStatus() async -> USBWriteShadow? { await transport.writeShadow() }

    @MainActor
    @discardableResult
    public func requestRestoreUnlockHold() async -> Bool {
        let epoch = helperEpoch
        let task: Task<Bool?, Never>
        if let existing = restoreEnrollment, existing.epoch == epoch {
            task = existing.task
        } else {
            task = Task {
                guard let version = await transport.helperVersion(), helperEpoch == epoch else { return nil }
                let supported = version >= Self.restoreUnlockHoldHelperVersion
                lock.withLock { restoreUnlockSupport = (epoch, supported) }
                guard supported else { return false }
                if version >= Self.restorePlanHelperVersion, let first = await transport.writeShadow() {
                    // One fixed deadline; the remaining-work estimate never extends it.
                    let deadline = ContinuousClock.now + .milliseconds(min(first.replayRemainingMs, 18_000) + 2_000)
                    var report: USBWriteShadow? = first
                    while report == nil || report?.replayState == "pending" || report?.replayState == "running" {
                        // The bounded status request itself can take 500 ms.
                        let left = ContinuousClock.now.duration(to: deadline)
                        if left <= .milliseconds(600) {
                            try? await Task.sleep(for: max(.zero,left))
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                        guard !Task.isCancelled, helperEpoch == epoch else { return nil }
                        report = await transport.writeShadow()
                    }
                }
                guard !Task.isCancelled, helperEpoch == epoch, await transport.holdUnlockForRestore(true), helperEpoch == epoch else { return nil }
                print("[Maestro] USB restore: helper enrolled to hold the configure unlock (epoch \(epoch))")
                return true
            }
            restoreEnrollment = (epoch, task)
        }
        let acknowledged = await task.value
        if acknowledged == nil, restoreEnrollment?.task == task { restoreEnrollment = nil }
        return acknowledged == true && helperEpoch == epoch
    }

    private func supportsRestoreUnlock(at epoch: UInt64) -> Bool? {
        lock.withLock {
            guard let support = restoreUnlockSupport, support.epoch == epoch else { return nil }
            return support.supported
        }
    }

    public func currentUnlockOwed() async -> Bool? {
        let epoch = helperEpoch
        if supportsRestoreUnlock(at: epoch) == false { return false }
        let owed = await transport.unlockOwed()
        guard helperEpoch == epoch else { return nil }
        if owed != nil { lock.withLock { restoreUnlockSupport = (epoch, true) } }
        return owed
    }

    public func restoreUnlockNeedsRelease() async -> Bool {
        let owed = await currentUnlockOwed()
        return owed ?? (supportsRestoreUnlock(at: helperEpoch) == true)
    }

    @discardableResult
    public func releaseRestoreUnlock() async -> Bool {
        print("[Maestro] USB restore: asking helper to release the configure unlock")
        guard await transport.releaseUnlockAfterRestore() == false else { return false }
        await confirmDeferredMicPreUnlock()
        return true
    }

    /// The status the helper's "getProperty" replies with when it has no
    /// unit open (`MaestroVolumeProxy.c`, `HELPER_STATUS_UNIT_NOT_OPEN`).
    public static let helperStatusUnitNotOpen: Int64 = -2

    /// The helper's version, nil when it did not say.
    public func helperVersionNumber() async -> UInt64? { await transport.helperVersion() }

    public func helperVersionInfo() async -> XPCHelperVersionReply? { await transport.helperVersionInfo() }

    public func followFrontPanelEnabled() async -> Bool? { await transport.followFrontPanelEnabled() }

    public func setFollowFrontPanel(_ enabled: Bool) async -> XPCFollowFrontPanelReply {
        await transport.setFollowFrontPanel(enabled)
    }

    /// The level and mute an output had when it became the keys' output.
    public struct KeyboardVolumeState: Sendable, Equatable {
        public let attenuation: UInt32
        public let muted: Bool
        public init(attenuation: UInt32, muted: Bool) {
            self.attenuation = attenuation
            self.muted = muted
        }
    }

    /// The output the helper's volume and mute move now, nil when unknown.
    public func keyboardVolumeOutputInHelper() async -> KeyboardVolumeOutput? {
        guard let value = await transport.helperMonitorOutput() else { return nil }
        return [KeyboardVolumeOutput.speakers, .headphone1, .headphone2].first { $0.helperValue == value }
    }

    /// Record a headphone state observed by Maestro without sending it to the
    /// unit. Connect seeds distinguish pending restores from newer changes.
    public func noteHeadphoneState(configuration: USBHeadphoneConfiguration, index: UInt64, attenuation: UInt64?, muted: Bool?,
                                   connectSeed: Bool = false) async -> USBHeadphoneNoteResult {
        await transport.noteHeadphoneState(configuration: configuration, index: index, attenuation: attenuation,
                                           muted: muted, connectSeed: connectSeed)
    }

    public func muteHeadphoneAtConnect(_ configuration: USBHeadphoneConfiguration, index: UInt64) async -> Bool {
        await muteHeadphoneAtConnectOutcome(configuration, index: index) == .accepted
    }

    public func muteHeadphoneAtConnectOutcome(_ configuration: USBHeadphoneConfiguration, index: UInt64) async -> USBHeadphoneMuteAtConnectResult {
        await sequenceOwner.acquire()
        await paceRestoreTransfer()
        let canWrite = !Task.isCancelled && transport.isConnected
        let result = canWrite ? await transport.muteHeadphoneAtConnectOutcome(configuration: configuration, index: index) : .failed
        await sequenceOwner.release()
        return result
    }

    public func syncHeadphoneMuteAtConnect(_ configuration: USBHeadphoneConfiguration, index: UInt64,
                                           muted: Bool) async {
        _ = await transport.syncHeadphoneMuteAtConnect(configuration: configuration, index: index, muted: muted)
    }

    public var settledUSBHeadphoneConfiguration: USBHeadphoneConfiguration? {
        settingsStore.usbHeadphoneConfiguration
    }

    public func recordSettledUSBHeadphoneConfiguration(_ configuration: USBHeadphoneConfiguration) {
        settingsStore.recordUSBHeadphoneConfiguration(configuration)
    }

    /// The level and mute of an output, read from the unit; nil when either
    /// read failed or the output is not one of the unit's.
    public func keyboardVolumeState(of output: KeyboardVolumeOutput) async -> KeyboardVolumeState? {
        guard let level = output.levelSelector, let mute = output.muteSelector,
              let reading = try? await getProperty(PropertyAddress(selector: level)),
              let muted = (try? await getProperty(PropertyAddress(selector: mute)))?.asBool else { return nil }
        // Levels are read as dB (0 to -64) over USB; an attenuation is taken too.
        let attenuation: Double
        if case .float64(let dB) = reading { attenuation = -dB }
        else if let value = reading.asUInt32 { attenuation = Double(value) }
        else { return nil }
        return KeyboardVolumeState(attenuation: UInt32(max(0, min(64, attenuation.rounded()))), muted: muted)
    }

    /// Make `output` the one the volume and mute of "Maestro USB" move. The
    /// helper is given the output's own level and mute, read from the unit
    /// first, so that what it keeps (and puts back after a reconnect) belongs
    /// to that output and not to the one chosen before. Nothing is sent when
    /// they cannot be read. Returns what was read, nil when nothing changed.
    /// `known` stands in for the read where the unit cannot be asked (the
    /// speakers in Line answer 0).
    public func setKeyboardVolumeOutput(_ output: KeyboardVolumeOutput,
                                        known: KeyboardVolumeState? = nil) async -> KeyboardVolumeState? {
        var state = known
        if state == nil { state = await keyboardVolumeState(of: output) }
        guard let value = output.helperValue, let state,
              await transport.setMonitorOutput(value, attenuation: UInt64(state.attenuation), muted: state.muted)
        else { return nil }
        return state
    }

    public enum HelperStatus: Sendable, Equatable {
        /// The helper this app ships, or a newer one.
        case current
        /// An older helper: it answers, but not with a version this app
        /// accepts (or not the version question at all).
        case outdated
        /// No helper answered anything; nothing is concluded.
        case unknown
    }

    /// Asks the helper which one it is. A helper that does not know the
    /// question but answers the meter read it has always had is an old one.
    public func helperStatus() async -> HelperStatus {
        if let version = await transport.helperVersion() {
            return version >= Self.requiredHelperVersion ? .current : .outdated
        }
        return await transport.getSoftwareMeterLevels() != nil ? .outdated : .unknown
    }

    public init(identifier: USBDeviceIdentifier, transport: XPCTransport? = nil,
                settingsStore: DeviceSettingsStore = DeviceSettingsStore()) {
        self.identifier = identifier
        self.transport = transport ?? MachXPCTransport(hardwareWriteGate: writeGate)
        self.settingsStore = settingsStore
        // Start from what was saved, so a relaunch shows the user's settings
        // instead of the cache's built-in defaults.
        if let v = settingsStore.value(for: PropertyAddress(selector: .peakHoldMode))?.asUInt32 {
            cachedPeakHoldMode = v
        }
        if let v = settingsStore.value(for: PropertyAddress(selector: .oversHoldMode))?.asUInt32 {
            cachedOversHoldMode = v
        }
        if let v = settingsStore.value(for: PropertyAddress(selector: .prefix))?.asString, !v.isEmpty {
            cachedPrefix = v
        }
    }

    /// Read the original Symphony 0xC0 hardware UID through the existing USB
    /// proxy path, with the same bounded zero-retry rule.
    public func readHardwareUniqueID() async -> UInt64? {
        await SymphonyIdentityReader.read(attempts: SymphonyIdentityReader.maximumAttempts,
                                          delay: SymphonyIdentityReader.retryDelay) {
            let reply = try await self.transport.sendGetProperty(
                bRequest: SymphonyIdentityReader.command, wValue: 0, wIndex: 0,
                dataLength: UInt16(SymphonyIdentityReader.responseLength))
            guard reply.status == 0 else { throw DeviceConnectionError.transportError("USB identity status \(reply.status)") }
            return reply.data
        }
    }

    // MARK: - Cache Accessors

    private func getCachedSampleRate() -> Double {
        lock.lock(); defer { lock.unlock() }
        return cachedSampleRate
    }

    private func setCachedSampleRate(_ rate: Double) {
        lock.lock(); cachedSampleRate = rate; lock.unlock()
    }

    private func getCachedClockSource() -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        return cachedClockSource
    }

    private func setCachedClockSource(_ source: UInt32) {
        lock.lock(); cachedClockSource = source; lock.unlock()
    }

    /// Display settings from the existing read/write cache, with no USB request.
    public func cachedMeterHoldModes() -> (peak: UInt32, over: UInt32) {
        lock.lock(); defer { lock.unlock() }
        return (cachedPeakHoldMode, cachedOversHoldMode)
    }

    /// What the unit's headphone selector register (0x54) holds, as read:
    /// both nibbles become the last-written values a later write of one
    /// headphone keeps for the other. Without this the first write of one
    /// headphone's source set the other's selector to 0 (Line 1-2).
    public func noteUnitHeadphoneAssignments(_ byte: UInt8) {
        _ = SymphonyIOPropertyMapper.headphoneRegister.request(settingHP1: byte & 15, settingHP2: byte >> 4)
    }

    /// A normal settings restore updates the display caches on this connection.
    /// Replay ran those writes on the recording connection instead.
    public func seedDisplaySettings(after plan: USBRecordedRestorePlan) {
        lock.withLock { for write in plan.writes { confirmedPlanValues.note(write) } }
        for write in plan.writes {
            let selector: AudioPropertySelector
            switch SymphonyIOCommand(rawValue: write.request) {
            case .peakHold: selector = .peakHoldMode
            case .overHold: selector = .oversHoldMode
            default: continue
            }
            if let byte = write.data.first {
                updateCacheForWriteOnly(PropertyAddress(selector: selector), value: .uint32(UInt32(byte)))
            }
        }
        // The prefix is local. It has no wire record in either restore.
        let prefix = PropertyAddress(selector: .prefix)
        if Self.replaysOnConnect, let value = settingsStore.value(for: prefix) {
            updateCacheForWriteOnly(prefix, value: value)
        }
    }

    /// Return cached value for a write-only property.
    private func getCachedWriteOnly(_ address: PropertyAddress) -> PropertyValue {
        lock.lock(); defer { lock.unlock() }
        switch address.selector {
        case .sampleRate:       return .float64(cachedSampleRate)
        case .clockSource:      return .uint32(cachedClockSource)
        case .frontPanelMeterBank: return .uint32(cachedFrontPanelMeterBank)
        case .metersShowInput:  return .uint32(cachedMetersShowInput[address.element] ?? 0)
        case .peakHoldMode:     return .uint32(cachedPeakHoldMode)
        case .oversHoldMode:    return .uint32(cachedOversHoldMode)
        case .prefix:           return .string(cachedPrefix)
        default:                return .uint32(0)
        }
    }

    /// Update cached value for a write-only property.
    private func updateCacheForWriteOnly(_ address: PropertyAddress, value: PropertyValue) {
        lock.lock(); defer { lock.unlock() }
        switch address.selector {
        case .sampleRate:
            if let hz = value.asFloat64 { cachedSampleRate = hz }
        case .clockSource:
            if let src = value.asUInt32 { cachedClockSource = src }
        case .frontPanelMeterBank:
            if let bank = value.asUInt32 { cachedFrontPanelMeterBank = bank }
        case .metersShowInput:
            if let src = value.asUInt32 { cachedMetersShowInput[address.element] = src }
        case .peakHoldMode:
            if let mode = value.asUInt32 { cachedPeakHoldMode = mode }
        case .oversHoldMode:
            if let mode = value.asUInt32 { cachedOversHoldMode = mode }
        case .prefix:
            if let pfx = value.asString { cachedPrefix = pfx }
        default:
            break
        }
    }

    // MARK: - DeviceConnection Protocol

    public var isConnected: Bool {
        transport.isConnected
    }

    /// Query software return meter peaks from the proxy's render callback.
    /// Returns (peakL, peakR) in dBFS, or nil if unavailable.
    public func getSoftwareMeterLevels() async -> (Double, Double)? {
        guard let peaks = await transport.getSoftwareMeterLevels() else { return nil }
        let dBL = peaks.0 > 0.00001 ? 20.0 * log10(Double(peaks.0)) : -60.0
        let dBR = peaks.1 > 0.00001 ? 20.0 * log10(Double(peaks.1)) : -60.0
        return (max(dBL, -60.0), max(dBR, -60.0))
    }

    /// Per-USB-channel playback peaks (linear 0..1) from the proxy render
    /// callback. See `XPCTransport.getSoftwareOutputPeaks()`.
    public func getSoftwareOutputPeaks() async -> [Float]? {
        await transport.getSoftwareOutputPeaks()
    }

    public func getProperty(_ address: PropertyAddress) async throws -> PropertyValue {
        guard transport.isConnected else {
            throw DeviceConnectionError.notConnected
        }

        // Write-only properties: return cached values.
        // These have no USB read opcode — the XMOS firmware only accepts writes.
        if SymphonyIOPropertyMapper.writeOnlySelectors.contains(address.selector) {
            // Peak hold and over hold can be read from the unit, which is the
            // truth after a power cycle or a change made elsewhere. The saved
            // value is only the answer when the unit does not give one.
            if Self.readFromUnitWhenPossible.contains(address.selector),
               let live = try? await readFromUnit(address) {
                updateCacheForWriteOnly(address, value: live)
                return live
            }
            return getCachedWriteOnly(address)
        }

        return try await readFromUnit(address)
    }

    /// One read of the unit's front panel state (vendor read `0x28`). Nil when
    /// the unit does not answer or the reply is not a real reading.
    public func readParameterUpdates() async -> SymphonyIOParameterUpdates? {
        guard transport.isConnected else { return nil }
        let request = SymphonyIOParameterUpdates.readRequest
        await readGate.acquire()
        let answer = try? await transport.sendGetProperty(
            bRequest: request.request, wValue: request.value, wIndex: request.index,
            dataLength: UInt16(request.data.count))
        await readGate.release()
        guard let reply = answer, reply.status == 0 else { return nil }
        return SymphonyIOParameterUpdates(data: reply.data)
    }

    /// Take the clock source the unit reports when this session has not set one.
    ///
    /// USB has no dedicated read for the clock source, so it was remembered only
    /// until Maestro quit and showed "Internal" after every relaunch. The front
    /// panel report carries it. A source chosen in this session is not
    /// overridden: Apogee's daemon noted that the firmware does not report it
    /// reliably in the USB interface mode (`SymphonyIO.cpp:6462-6466`).
    public func seedClockSource(reported: UInt8) {
        guard (1...5).contains(reported) else { return }
        lock.lock(); defer { lock.unlock() }
        if cachedClockSource == 0 { cachedClockSource = UInt32(reported) }
    }

    /// A slot's board hardware major version: `SymphonyIOVersion` (0xA0) with
    /// type 5 (slot 1) or 6 (slot 2), 3 bytes back (major, minor, build), the
    /// way the original read it (`SymphonyIOControl.cpp:1120-1142`). The type is
    /// nValue, which the USB transport puts in wIndex. Nil when unanswered.
    public func readBoardHardwareMajor(slot: Int) async -> UInt8? {
        guard transport.isConnected, slot == 0 || slot == 1,
              let reply = try? await transport.sendGetProperty(
                bRequest: 0xA0, wValue: 0, wIndex: UInt16(5 + slot), dataLength: 3),
              reply.status == 0, reply.data.count >= 3 else { return nil }
        return reply.data[0]
    }

    static let readFromUnitWhenPossible: Set<AudioPropertySelector> = [.peakHoldMode, .oversHoldMode]

    /// The component versions (firmware, main FPGA, each card's FPGA) with
    /// `SymphonyIOVersion` (0xA0), one read each, as the original read them
    /// (SymphonyIO.cpp:756, 807, 981, 990). The component is nValue, which
    /// the USB transport puts in wIndex, as for `readBoardHardwareMajor`.
    /// The first unanswered read ends the attempt; what was read is returned.
    public func readSymphonyVersions(_ components: [SymphonyVersionComponent]) async -> SymphonyVersions {
        var result = SymphonyVersions()
        for component in components {
            guard transport.isConnected else { break }
            await readGate.acquire()
            let reply = try? await transport.sendGetProperty(
                bRequest: SymphonyIOCommand.symphonyIOVersion.rawValue, wValue: 0,
                wIndex: UInt16(component.rawValue), dataLength: UInt16(SymphonyVersionReply.byteCount))
            await readGate.release()
            guard let reply, reply.status == 0, let version = SymphonyVersionReply(data: reply.data) else { break }
            result.replies[component] = version
        }
        return result
    }

    private func readFromUnit(_ address: PropertyAddress) async throws -> PropertyValue {

        // The mapper is shared with ThunderBridge, so USB's own strip numbers
        // (Software Return 32, Master 33) are applied here, not there.
        let usbRequest = try SymphonyIOPropertyMapper.buildReadRequest(
            for: try USBMixerAddressing.usbAddress(for: address))

        // Not in the middle of the restore's check of a read (`trustedRead`).
        await readGate.acquire()
        let reply: XPCPropertyReply
        do {
            reply = try await transport.sendGetProperty(
                bRequest: usbRequest.request,
                wValue: usbRequest.value,
                wIndex: usbRequest.index,
                dataLength: UInt16(usbRequest.data.count))
        } catch {
            await readGate.release()
            throw error
        }
        await readGate.release()

        // -2: the helper has no unit open (helper 0.9.26 on; an older one
        // says -1 for that too). The app's recovery tells it from a read
        // that failed once (`USBLossDetector`).
        if reply.status == Self.helperStatusUnitNotOpen { throw DeviceConnectionError.notConnected }
        guard reply.status == 0 else {
            throw DeviceConnectionError.transportError(
                "XPC getProperty failed (status=\(reply.status))")
        }

        let response = USBControlResponse(data: reply.data, bytesTransferred: reply.data.count)
        return try SymphonyIOPropertyMapper.decodeResponse(
            response, for: address,
            cachedSampleRate: getCachedSampleRate(),
            cachedClockSource: getCachedClockSource())
    }

    private let sequenceOwner = AsyncSequenceOwner()
    /// One read of the unit at a time from this app while the restore checks
    /// an opcode (``trustedRead(_:)``): the meter, front panel and heartbeat
    /// reads (`readFromUnit`, `readParameterUpdates`) wait for it, so none of
    /// them falls between the reads of the check and leaves its bytes behind.
    private let readGate = AsyncSequenceOwner()

    private struct RequestAddress: Hashable {
        let request: UInt8, value: UInt16, index: UInt16
        init(_ request: USBControlRequest) {
            self.request = request.request; value = request.value; index = request.index
        }
    }

    /// What the restore sent and what it did not send because the unit
    /// already had it, for its log lines (`USB restore <phase>: sent N,
    /// held M (unit already had them)`).
    public struct RestoreCounts: Sendable, Equatable {
        /// Writes sent to the unit, landed or refused.
        public var sent = 0
        /// Writes not sent: the helper said the unit has them, or a read
        /// the unit was seen to answer showed it.
        public var held = 0
        public init(sent: Int = 0, held: Int = 0) { self.sent = sent; self.held = held }
        public static func - (lhs: Self, rhs: Self) -> Self {
            Self(sent: lhs.sent - rhs.sent, held: lhs.held - rhs.held)
        }
        public var line: String { "sent \(sent), held \(held) (unit already had them)" }
    }

    /// What the restore's read of a strip showed (``verifyMixerStrips``).
    private enum StripVerdict { case holds(Data), write }

    /// While the connect restore runs: what the unit holds
    /// (``USBWriteShadow``), and the counts.
    private var elisionShadow: USBWriteShadow?
    private var restoreActive = false
    private var restoreCounts = RestoreCounts()
    /// While the restore runs: read the unit before a write that can be read
    /// back (``readCompareRequest(for:)``) and skip it when the unit has the
    /// value. Off after `readCompareFailureLimit` reads in a row fail.
    private var readCompareActive = false
    private var readCompareFailures = 0
    private var readComparedCount = 0
    static let readCompareFailureLimit = 3
    /// The helper's configure count when the restore began
    /// (``USBWriteShadow/configures``).
    private var elisionConfigures: UInt64?
    /// A read or a write of the restore reached the unit (status 0).
    private var restoreReached = false
    /// Per read opcode, for this restore: whether the unit was seen to answer
    /// it (``trustedRead(_:)``). Absent: not known yet.
    private var readLiveness: [UInt8: Bool] = [:]
    private var probeAttempts: [UInt8: Int] = [:]
    /// A read of each opcode seen answered, as more decoys for the next check.
    private var answeredReads: [UInt8: USBControlRequest] = [:]
    /// How many reads of an opcode may end without telling an answer from
    /// residue before the opcode counts as not answered.
    static let probeAttemptLimit = 3
    /// The 0xDE preference block, read once per restore and dropped when a
    /// 0x10-0x12 write is sent.
    private var preferenceBlock: Data?
    private var stripVerdicts: [RequestAddress: StripVerdict] = [:]
    /// The least time between two transfers of the restore (its reads and
    /// the writes after them); zero: as fast as they go.
    private var restoreSpacing: Duration = .zero
    /// The least time before each of the restore's reads, also when
    /// `restoreSpacing` is zero: the strip reads go as a burst otherwise.
    private var restoreReadGap: Duration = .zero
    private var lastRestoreTransfer: ContinuousClock.Instant?

    /// Start skipping writes the unit already holds, for the restore: routes
    /// of outputs and headphones and the digital format settings the helper
    /// says it holds, and, with `compareReads`, every write whose value the
    /// unit can be asked for first (``readCompareRequest(for:)``) and is seen
    /// to answer (``trustedRead(_:)``). `spacing` is the least time between
    /// two of the restore's transfers, `readGap` the least time before each
    /// of its reads. Returns whether the helper said what it holds.
    @discardableResult
    public func beginRestoreElision(compareReads: Bool = false, spacing: Duration = .zero,
                                    readGap: Duration = .zero) async -> Bool {
        let shadow = await transport.writeShadow()
        lock.withLock {
            if elisionConfigures != shadow?.configures || restoreHelperInstance != shadow?.helperInstance {
                confirmedPlanValues = USBPlanValues()
            }
            restoreHelperInstance = shadow?.helperInstance
            elisionShadow = shadow
            restoreActive = true
            restoreCounts = RestoreCounts()
            readCompareActive = compareReads
            readCompareFailures = 0
            readComparedCount = 0
            elisionConfigures = shadow?.configures
            restoreReached = false
            readLiveness = [:]
            probeAttempts = [:]
            answeredReads = [:]
            preferenceBlock = nil
            stripVerdicts = [:]
            restoreSpacing = spacing
            restoreReadGap = readGap
            lastRestoreTransfer = nil
        }
        return shadow != nil
    }

    /// Stop skipping. Returns how many writes were skipped.
    @discardableResult
    public func endRestoreElision() -> Int {
        lock.withLock {
            elisionShadow = nil
            restoreActive = false
            readCompareActive = false
            preferenceBlock = nil
            stripVerdicts = [:]
            return restoreCounts.held
        }
    }

    /// Writes skipped since `beginRestoreElision`.
    public var restoreElidedWrites: Int { lock.withLock { restoreCounts.held } }
    /// Sent and held since `beginRestoreElision`; a phase logs the difference.
    public var restoreCountsNow: RestoreCounts { lock.withLock { restoreCounts } }
    /// Of the held ones, those skipped because a read showed the unit had it.
    public var restoreReadComparedSkips: Int { lock.withLock { readComparedCount } }
    /// The helper's configure count when the last restore began.
    public var restoreSilencedPairs: UInt32 { lock.withLock { elisionShadow?.silencedPairs ?? 0 } }
    public static let restorePlanHelperVersion: UInt64 = 12

    public func reportRestoreSkipped(_ digest: Data, configure: UInt64) {
        transport.reportRestoreSkipped(digest: digest, configure: configure)
    }

    private var confirmedPlanValues = USBPlanValues()
    private var restoreHelperInstance: UInt64?
    private var pendingPlanWrites = 0
    private var planWriteSequence: UInt64 = 0
    private var lastFailedPlanWrite: UInt64 = 0
    private var planWriteFailed = false

    private func beginPlanWrite() {
        lock.withLock { pendingPlanWrites += 1; planWriteSequence &+= 1 }
    }

    private func finishPlanWrite(success: Bool) {
        lock.withLock {
            pendingPlanWrites -= 1
            planWriteSequence &+= 1
            if !success {
                planWriteFailed = true
                lastFailedPlanWrite = planWriteSequence
            }
        }
    }

    public var planFailureSequence: UInt64 { lock.withLock { lastFailedPlanWrite } }

    public func completedFullPlanRestore(startingAt failure: UInt64) {
        lock.withLock {
            if lastFailedPlanWrite == failure { planWriteFailed = false }
        }
    }

    public var settledPlanWriteSequence: UInt64? {
        lock.withLock { !planWriteFailed && pendingPlanWrites == 0 ? planWriteSequence : nil }
    }

    /// Whether a plan write has failed since the last full restore.
    public var planWriteHasFailed: Bool { lock.withLock { planWriteFailed } }

    /// Whether to check the plan again: no write failed, and one was in flight
    /// when `recorded` was taken (nil) or has finished since.
    public static func planWritesMoved(recorded: UInt64?, settledNow: UInt64?, failed: Bool) -> Bool {
        !failed && (recorded == nil || settledNow != recorded)
    }

    public func confirmsPlan(_ plan: USBRecordedRestorePlan, recordedAt sequence: UInt64,
                             status: USBWriteShadow) -> Bool {
        lock.withLock {
            !planWriteFailed && pendingPlanWrites == 0 && planWriteSequence == sequence &&
                status.helperInstance != nil && status.helperInstance == restoreHelperInstance &&
                status.configures != nil && status.configures == elisionConfigures && confirmedPlanValues.holds(plan)
        }
    }

    /// Why ``confirmsPlan(_:recordedAt:status:)`` is false, for the log.
    public func planConfirmationGaps(_ plan: USBRecordedRestorePlan, recordedAt sequence: UInt64,
                                     status: USBWriteShadow) -> String {
        lock.withLock {
            var gaps: [String] = []
            if planWriteFailed { gaps.append("a write failed") }
            if pendingPlanWrites != 0 { gaps.append("\(pendingPlanWrites) writes pending") }
            if planWriteSequence != sequence { gaps.append("write sequence \(sequence) -> \(planWriteSequence)") }
            if status.helperInstance == nil || status.helperInstance != restoreHelperInstance { gaps.append("helper instance changed") }
            if status.configures == nil || status.configures != elisionConfigures {
                gaps.append("configure \(elisionConfigures.map(String.init) ?? "-") -> \(status.configures.map(String.init) ?? "-")")
            }
            let missing = confirmedPlanValues.unconfirmed(plan)
            if missing.count > 0 {
                gaps.append("\(missing.count) registers unconfirmed: " + missing.sample.joined(separator: "; "))
            }
            return gaps.isEmpty ? "none" : gaps.joined(separator: ", ")
        }
    }

    @TaskLocal public static var performingRestore = false
    @MainActor public var planWriteCompleted: (() -> Void)?
    @MainActor public var savedSettingDidChange: (() -> Void)?

    /// Require the same affirmative report before and after compiling the saved image.
    public func appliedRestoreDigest(identity: UInt64, cards: [UInt8], refresh: Bool) async -> Data? {
        let start = lock.withLock { elisionShadow }
        guard let start, let instance = start.helperInstance, instance != 0,
              let count = start.configures, count != 0 else { return nil }
        let report = refresh ? await transport.writeShadow() : start
        guard let report, report.helperInstance == instance, report.configures == count,
              report.appliedPlanConfigure == count, report.appliedPlanCards == cards,
              report.headphoneUnitIdentity == identity, report.silencedPairs == 0,
              let digest = report.appliedPlanDigest, digest.count == 32,
              digest == start.appliedPlanDigest else { return nil }
        return digest
    }

    public var restoreHelperConfigures: UInt64? { lock.withLock { elisionConfigures } }
    /// Whether the restore since `beginRestoreElision` reached the unit: a
    /// read answered with status 0 or a write landed.
    public var restoreReachedUnit: Bool { lock.withLock { restoreReached } }
    /// Per read opcode, whether this restore saw the unit answer it.
    public var restoreReadLiveness: [UInt8: Bool] { lock.withLock { readLiveness } }

    /// How many times the helper has configured a unit (nil: it does not
    /// say, or has no unit open). Asks the helper, not the unit.
    public func helperConfigureCount() async -> UInt64? {
        await transport.writeShadow()?.configures
    }

    /// A zero identity means the helper has an open configure but could not
    /// believe the unit's identity. It can still guard a one-way legacy mute.
    public func helperHeadphoneConfiguration() async -> USBHeadphoneConfiguration? {
        guard let shadow = await transport.writeShadow(),
              let instance = shadow.helperInstance, let configures = shadow.configures, configures > 0
        else { return nil }
        return USBHeadphoneConfiguration(unitIdentity: shadow.headphoneUnitIdentity ?? 0,
                                         helperInstance: instance, configures: configures)
    }

    /// Whether `request` is skipped because the unit already holds it.
    private func elides(_ request: USBControlRequest) -> Bool {
        lock.withLock {
            guard let shadow = elisionShadow, shadow.holds(request) else { return false }
            restoreCounts.held += 1
            return true
        }
    }

    /// Outside the restore: whether `request` is a digital format write
    /// (0x34-0x36) the helper says the unit already holds, so it is not sent
    /// and counts as written. 1142 wrote both boards' optical format again
    /// at every connect (`AppState.reapplyDigitalSettings`), after a restore
    /// that had written nothing, while USB audio played. A helper that does
    /// not say what it holds gets the write, as before.
    private func helperHoldsDigitalFormat(_ request: USBControlRequest) async -> Bool {
        guard USBWriteShadow.isDigitalFormatWrite(request), !lock.withLock({ restoreActive }),
              let shadow = await transport.writeShadow() else { return false }
        return shadow.holds(request)
    }

    /// Wait until the restore's spacing (for a read, at least its read gap)
    /// has passed since its last transfer.
    private func paceRestoreTransfer(read: Bool = false) async {
        let (active, configured, gap, last) = lock.withLock {
            (restoreActive, restoreSpacing, restoreReadGap, lastRestoreTransfer)
        }
        guard active else { return }
        let spacing = read ? max(configured, gap) : configured
        if spacing > .zero, let last {
            let wait = last + spacing - ContinuousClock.now
            if wait > .zero { try? await Task.sleep(for: wait) }
        }
        lock.withLock { lastRestoreTransfer = ContinuousClock.now }
    }

    /// One read of the restore, paced. Nil unless the helper says the unit
    /// answered (status 0) with the length asked for.
    private func restoreRead(_ read: USBControlRequest) async -> Data? {
        await paceRestoreTransfer(read: true)
        guard let reply = try? await transport.sendGetProperty(
            bRequest: read.request, wValue: read.value, wIndex: read.index,
            dataLength: UInt16(read.data.count)), reply.status == 0 else { return nil }
        lock.withLock { restoreReached = true }
        guard reply.data.count == read.data.count else { return nil }
        return reply.data
    }

    private enum TrustedRead: Equatable { case value(Data), failed, unproven }

    /// Reads whose replies tell a check that the unit's buffer was written
    /// (``trustedRead(_:)``): the reset request, the slot 1 board version,
    /// the preference block, then a read of each opcode already seen
    /// answered in this restore (a fader's 48 tells a mute's 0 apart). Any
    /// read will do, as long as its first byte is seen to differ from the
    /// one in the buffer before it.
    static let livenessDecoys: [USBControlRequest] = [
        USBControlRequest(direction: .read, request: SymphonyIOResetRequest.command, data: Data(count: 1)),
        USBControlRequest(direction: .read, request: 0xA0, value: 0, index: 5, data: Data(count: 3)),
        USBControlRequest(direction: .read, request: 0xDE, data: Data(count: 4)),
    ]

    /// A read of the restore whose reply can be believed.
    ///
    /// The XMOS control endpoint answers a vendor read from a buffer it shares
    /// between transfers and always sends the host's full length, also when
    /// the Core3 gave it nothing for the request
    /// (og_source/symphonymk1/ext/SymphonyIO/Software/XMOS/DFU_2.0/src/XMOS/USB/SymphonyIOVendorSpecifics.xc:15-35;
    /// MaestroVolumeProxy.c, the ECHO note at the 0x30 dump). A read the
    /// firmware does not answer then comes back with status 0 and the bytes
    /// of the transfer before it: after a strip was written to V, an
    /// unanswered read of the next strip says V. So the first read of each
    /// opcode in a restore is checked: the same read, then a decoy whose
    /// first byte is seen to differ, then the same read again. Only when the
    /// second reply is the first one again (the decoy's bytes did not come
    /// through) is the opcode answered, for the rest of this restore. When
    /// it is not, every write of that opcode is sent (`.unproven`).
    private func trustedRead(_ read: USBControlRequest, independently: Bool = false) async -> TrustedRead {
        if !independently, lock.withLock({ readLiveness[read.request] }) == false { return .unproven }
        await readGate.acquire()
        let result = await trustedReadHoldingGate(read, independently: independently)
        await readGate.release()
        return result
    }

    private func trustedReadHoldingGate(_ read: USBControlRequest, independently: Bool) async -> TrustedRead {
        let opcode = read.request
        guard let first = await restoreRead(read) else { return .failed }
        if !independently, lock.withLock({ readLiveness[opcode] }) == true { return .value(first) }
        let attempt: Int = independently ? 0 : lock.withLock {
            probeAttempts[opcode, default: 0] += 1
            return probeAttempts[opcode] ?? 1
        }
        var decoyByte: UInt8?
        let decoys = Self.livenessDecoys + lock.withLock { answeredReads.sorted { $0.key < $1.key }.map(\.value) }
        for decoy in decoys where decoy.request != opcode {
            guard let reply = await restoreRead(decoy), let byte = reply.first else { continue }
            if byte != first.first { decoyByte = byte; break }
        }
        guard let decoyByte else {
            if attempt >= Self.probeAttemptLimit {
                settleLiveness(opcode, answered: false,
                               why: "no other read gave a first byte different from its reply \(Self.hex(first))")
            }
            return .unproven
        }
        guard let again = await restoreRead(read) else { return .failed }
        let answered = again == first
        if answered { lock.withLock { answeredReads[opcode] = read } }
        if independently { return answered ? .value(first) : .unproven }
        settleLiveness(opcode, answered: answered,
                       why: answered ? "\(Self.hex(first)) again after a read of \(String(format: "%02X", decoyByte))"
                                     : "\(Self.hex(first)), then \(Self.hex(again)) after a read of \(String(format: "%02X", decoyByte))")
        return answered ? .value(first) : .unproven
    }

    private func settleLiveness(_ opcode: UInt8, answered: Bool, why: String) {
        lock.withLock { readLiveness[opcode] = answered }
        print(String(format: "[Maestro] USB restore read check 0x%02X: ", opcode)
            + (answered ? "answered (\(why))" : "not answered (\(why)); every write of it is sent"))
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    /// The 0xDE preference block, read (trusted) once per restore.
    private func preferenceSettings(_ read: USBControlRequest) async -> TrustedRead {
        if let block = lock.withLock({ preferenceBlock }) { return .value(block) }
        let result = await trustedRead(read)
        if case .value(let block) = result { lock.withLock { preferenceBlock = block } }
        return result
    }

    /// A strip reply that cannot be a real one (mute or solo other than 0
    /// or 1, a pan past full right) is not believed.
    static func plausibleStripReply(_ request: UInt8, _ data: Data) -> Bool {
        guard let byte = data.first else { return false }
        switch request {
        case 0xB2, 0xB3: return byte <= 1
        case 0xB1: return byte <= 128
        default: return true
        }
    }

    /// Before a mixer's strips are written in the restore: read every value
    /// they write. The strips' writes are then skipped only where the unit
    /// has the value, and only when every one of the mixer's reads was
    /// answered and plausible; when any was not, every strip of that mixer
    /// is written. A mixer must never be routed with a strip left at the
    /// unit's power-on 0 dB because a residue reply looked like the saved
    /// value.
    /// Stops at once when `isCurrent` turns false or the task is cancelled
    /// (no verdicts are kept, so every strip is written by a later run).
    public func verifyMixerStrips(mixer: Int, channels: [Int],
                                  isCurrent: @Sendable () async -> Bool = { true }) async {
        guard lock.withLock({ readCompareActive }) else { return }
        var keys: [RequestAddress] = []
        var values: [RequestAddress: Data] = [:]
        var trusted = true
        var why = ""
        for channel in channels where (0...31).contains(channel) {
            for step in USBMixerRestorePlan.stripSteps(mixer: mixer, channel: channel,
                                                      state: USBMixerRestorePlan.defaultStrip) {
                guard case .hardware(let address, let value) = step,
                      let write = try? SymphonyIOPropertyMapper.buildWriteRequest(
                        for: try USBMixerAddressing.usbAddress(for: address), value: value) else { continue }
                let key = RequestAddress(write)
                keys.append(key)
                guard trusted else { continue }
                guard let compare = Self.readCompareRequest(for: write), compare.reads.count == 1 else {
                    trusted = false; why = String(format: "no read for 0x%02X strip %d", write.request, channel); continue
                }
                guard !Task.isCancelled, await isCurrent() else {
                    print("[Maestro] USB restore mixer \(mixer + 1) strips: reads stopped (the restore was superseded)")
                    return
                }
                switch await trustedRead(compare.reads[0]) {
                case .value(let data) where Self.plausibleStripReply(write.request, data):
                    values[key] = data
                case .value(let data):
                    trusted = false; why = String(format: "0x%02X strip %d read ", write.request, channel) + Self.hex(data)
                case .failed:
                    trusted = false; why = String(format: "0x%02X strip %d read failed", write.request, channel)
                case .unproven:
                    trusted = false; why = String(format: "0x%02X not answered", write.request)
                }
            }
        }
        lock.withLock {
            for key in keys { stripVerdicts[key] = trusted ? values[key].map { .holds($0) } ?? .write : .write }
        }
        print("[Maestro] USB restore mixer \(mixer + 1) strips: "
            + (trusted ? "\(keys.count) values read" : "\(why); writing every strip of this mixer"))
    }

    /// During a restore: the first reply byte of `address`'s read, only when
    /// the unit is seen to answer that opcode (``trustedRead(_:)``); nil
    /// otherwise.
    public func restoreReadBelievedByte(_ address: PropertyAddress, independently: Bool = false) async -> UInt8? {
        guard lock.withLock({ restoreActive }),
              let read = try? SymphonyIOPropertyMapper.buildReadRequest(
                for: try USBMixerAddressing.usbAddress(for: address)),
              case .value(let data) = await trustedRead(read, independently: independently) else { return nil }
        return data.first
    }

    /// Whether the restore will skip this strip write (no transfer, so no
    /// pause before it).
    public func restoreHoldsStripWrite(_ address: PropertyAddress, value: PropertyValue) -> Bool {
        guard let write = try? SymphonyIOPropertyMapper.buildWriteRequest(
            for: try USBMixerAddressing.usbAddress(for: address), value: value) else { return false }
        return lock.withLock {
            guard readCompareActive, case .holds(let data)? = stripVerdicts[RequestAddress(write)] else { return false }
            return data == write.data
        }
    }

    /// How to ask the unit whether it holds what `request` writes: the reads
    /// and the replies that mean it does. Nil for a write that cannot be read
    /// back over USB. The firmware answers each of these reads with the
    /// value its write sets (SymphonyIOCore3MainController.cpp: 0x20 :1475,
    /// 0x21 :1508, 0x22 :1536, 0xE9 :1593, 0xE7/0xE8 :1616, 0x25 :1676,
    /// 0xB0-0xB3 :2379-2495; 0x31 the routing table, one read per
    /// destination; 0x10-0x12 through the 0xDE preference block,
    /// `SymphonyIOPropertyMapper`, handled by the caller).
    ///
    /// 0x20 (analog reference level) is a question, not a read: "is type T
    /// current?", with T in bits 16-23 of nValue (wValue's low byte), and the
    /// reply is [isCurrent, the trim kept for T]. A trim of
    /// `doNotSetTrimValue` is not compared.
    public static func readCompareRequest(for request: USBControlRequest)
        -> (reads: [USBControlRequest], matches: @Sendable ([Data]) -> Bool)? {
        let data = request.data
        switch request.request {
        case 0x21, 0x22, 0x25, 0xE7, 0xE8, 0xE9, 0xB0, 0xB1, 0xB2, 0xB3:
            guard data.count == 1 else { return nil }
            // The firmware answers a mixer read only for a mixer 1-2 and a
            // strip it has (0-33 for the level, 0-32 otherwise;
            // kSymphonyIOMixer_FaderCount / _InputChanelCount); a read it does
            // not answer is never sent.
            if (0xB0...0xB3).contains(request.request) {
                let strips: UInt16 = request.request == 0xB0 ? 34 : 33
                guard (1...2).contains(request.value), request.index < strips else { return nil }
            }
            let read = USBControlRequest(direction: .read, request: request.request,
                                         value: request.value, index: request.index, data: Data(count: 1))
            return ([read], { $0.count == 1 && $0[0].first == data.first })
        case 0x20:
            guard data.count == 2, request.value & 0x00FF == 0 else { return nil }
            let type = data[data.startIndex], trim = data[data.startIndex + 1]
            let read = USBControlRequest(direction: .read, request: 0x20,
                                         value: request.value | UInt16(type),
                                         index: request.index, data: Data(count: 2))
            return ([read], { replies in
                guard replies.count == 1, replies[0].count >= 2 else { return false }
                let reply = Array(replies[0])
                return reply[0] == 1 && (trim == SymphonyIOConstants.doNotSetTrimValue || reply[1] == trim)
            })
        case 0x31:
            // [destination, source] pairs: the source each destination plays now.
            let bytes = Array(data)
            guard !bytes.isEmpty, bytes.count % 2 == 0 else { return nil }
            let pairs = stride(from: 0, to: bytes.count, by: 2).map { (bytes[$0], bytes[$0 + 1]) }
            let reads = pairs.map { SymphonyIORequestBuilder.getAudioRoute(destination: UInt16($0.0)) }
            let sources = pairs.map(\.1)
            return (reads, { replies in
                replies.count == sources.count && zip(replies, sources).allSatisfy { $0.first == $1 }
            })
        default:
            return nil
        }
    }

    /// The restore's read before a write: true when the unit already holds
    /// what `request` (for `address`) writes, so it is not sent. A read that
    /// fails sends the write, as before; after a few in a row the restore
    /// stops asking. A read the unit is not seen to answer
    /// (``trustedRead(_:)``) sends it too.
    private func unitHolds(_ request: USBControlRequest, address: PropertyAddress) async -> Bool {
        guard lock.withLock({ readCompareActive }) else { return false }
        // A mixer strip read before its mixer was written (`verifyMixerStrips`).
        if let verdict = lock.withLock({ stripVerdicts[RequestAddress(request)] }) {
            guard case .holds(let data) = verdict, data == request.data else { return false }
            lock.withLock { restoreCounts.held += 1; readComparedCount += 1 }
            return true
        }
        var held: Bool?
        var unproven = false
        if [0x10, 0x11, 0x12].contains(request.request) {
            // Front panel meter source, peak and over hold: from the 0xDE
            // block, read once per restore, compared as the write they would
            // make.
            guard let usbAddress = try? USBMixerAddressing.usbAddress(for: address),
                  let read = try? SymphonyIOPropertyMapper.buildReadRequest(for: usbAddress) else { return false }
            switch await preferenceSettings(read) {
            case .value(let block):
                if let value = try? SymphonyIOPropertyMapper.decodeResponse(
                    USBControlResponse(data: block, bytesTransferred: block.count), for: address,
                    cachedSampleRate: getCachedSampleRate(), cachedClockSource: getCachedClockSource()),
                   let again = try? SymphonyIOPropertyMapper.buildWriteRequest(for: usbAddress, value: value) {
                    held = again.request == request.request && again.value == request.value
                        && again.index == request.index && again.data == request.data
                }
            case .failed: break
            case .unproven: unproven = true
            }
        } else if let compare = Self.readCompareRequest(for: request) {
            var replies: [Data] = []
            reads: for read in compare.reads {
                switch await trustedRead(read) {
                case .value(let data): replies.append(data)
                case .failed: break reads
                case .unproven: unproven = true; break reads
                }
            }
            if replies.count == compare.reads.count { held = compare.matches(replies) }
        } else {
            return false
        }
        if unproven { return false }
        return lock.withLock {
            guard let held else {
                readCompareFailures += 1
                if readCompareFailures >= Self.readCompareFailureLimit { readCompareActive = false }
                return false
            }
            readCompareFailures = 0
            if held { restoreCounts.held += 1; readComparedCount += 1 }
            return held
        }
    }

    /// The unit's reset request (0xDB, `SymphonyIOResetRequestType`), read
    /// as the original's getResetRequest did (og_source/eecontrol/generic/
    /// Products/SymphonyIO/SymphonyIOControl.cpp:1146-1165): nil when it
    /// cannot be read.
    public func readResetRequest() async -> SymphonyIOResetRequest? {
        guard transport.isConnected,
              let reply = try? await transport.sendGetProperty(bRequest: SymphonyIOResetRequest.command,
                                                                wValue: 0, wIndex: 0, dataLength: 1),
              reply.status == 0, let byte = reply.data.first else { return nil }
        return SymphonyIOResetRequest(rawValue: byte)
    }

    /// The 0xDB read as the reset request's checks make it.
    static let resetRequestRead = USBControlRequest(
        direction: .read, request: SymphonyIOResetRequest.command, data: Data(count: 1))

    /// Reads that put a first byte other than a reset request's in the shared
    /// buffer, for the checks of 0xDB (``answeredResetRequest()``). Several,
    /// because any one of them can happen to answer 3 or 4 (a board major
    /// version, a meter bank): the speaker and headphone levels, the
    /// preference block, both slots' board versions.
    static let resetRequestDecoys: [USBControlRequest] = [
        USBControlRequest(direction: .read, request: 0x26, data: Data(count: 1)),
        USBControlRequest(direction: .read, request: 0x23, value: 0, index: 0, data: Data(count: 1)),
        USBControlRequest(direction: .read, request: 0x23, value: 0, index: 1, data: Data(count: 1)),
        USBControlRequest(direction: .read, request: 0xDE, data: Data(count: 4)),
        USBControlRequest(direction: .read, request: 0xA0, value: 0, index: 5, data: Data(count: 3)),
        USBControlRequest(direction: .read, request: 0xA0, value: 0, index: 6, data: Data(count: 3)),
    ]

    /// One check of 0xDB, with `sequenceOwner` and `readGate` held: the
    /// read, a decoy whose first byte is seen to differ, the read again.
    /// The value only when the second read repeats the first (the unit
    /// answered 0xDB, the decoy's bytes did not come through); nil when a
    /// read failed or no decoy differed (``trustedRead(_:)``).
    private func answeredResetRequestHoldingGates() async -> UInt8? {
        await answeredReadHoldingGates(Self.resetRequestRead, decoys: Self.resetRequestDecoys)
    }

    /// `read`'s first byte, only when a decoy whose first byte is seen to
    /// differ leaves the second reply equal to the first (the unit answered
    /// it). With `sequenceOwner` and `readGate` held.
    private func answeredReadHoldingGates(_ read: USBControlRequest, decoys: [USBControlRequest]) async -> UInt8? {
        guard let first = await restoreRead(read), let byte = first.first else { return nil }
        var decoyed = false
        for decoy in decoys where decoy.request != read.request {
            guard let reply = await restoreRead(decoy), let other = reply.first else { continue }
            if other != byte { decoyed = true; break }
        }
        guard decoyed, let again = await restoreRead(read), again == first else { return nil }
        return byte
    }

    /// One check of 0xDB (``answeredResetRequestHoldingGates()``). Holds the
    /// write sequence as well as the read gate, so no write of this app (a
    /// fader, a route) lands between its reads and leaves its bytes behind.
    private func answeredResetRequest() async -> UInt8? {
        guard transport.isConnected else { return nil }
        await sequenceOwner.acquire()
        await readGate.acquire()
        let value = await answeredResetRequestHoldingGates()
        await readGate.release()
        await sequenceOwner.release()
        return value
    }

    /// Whether the unit is seen to answer "no card" (0) for the option board
    /// in `slot` (0xA1): the read, a decoy whose first byte differs, the
    /// read again (``answeredResetRequestHoldingGates()``). A single 0xA1
    /// reply of 0 can be the shared buffer's residue (``trustedRead(_:)``),
    /// so an empty slot is believed only this way.
    public func optionBoardReadsEmpty(slot: UInt16) async -> Bool {
        guard transport.isConnected else { return false }
        await sequenceOwner.acquire()
        await readGate.acquire()
        let value = await answeredReadHoldingGates(
            SymphonyIORequestBuilder.getOptionBoardType(slot: slot),
            decoys: [Self.resetRequestRead] + Self.resetRequestDecoys)
        await readGate.release()
        await sequenceOwner.release()
        return value == 0
    }

    /// A front-panel reset (0xDB ResetAll or ResetAllButCalibration) only when
    /// the unit is seen to say so twice: two checks `separation` apart, each
    /// a read, a decoy and the read again (``answeredResetRequest()``), both
    /// answering the same 3 or 4. Nil otherwise: the reset resets Maestro's
    /// saved state for the unit, and a reply the firmware did not give (the
    /// bytes of the transfer before it, `trustedRead(_:)`) must never do
    /// that. `isCurrent` is asked after the pause.
    public func confirmFrontPanelReset(separation: Duration,
                                       isCurrent: @Sendable () async -> Bool = { true }) async -> SymphonyIOResetRequest? {
        var seen: [UInt8] = []
        for check in 0..<2 {
            if check > 0 {
                do { try await Task.sleep(for: separation) } catch { return nil }
                guard await isCurrent() else { return nil }
            }
            guard let value = await answeredResetRequest(),
                  SymphonyIOResetRequest(rawValue: value)?.isFrontPanelReset == true else {
                print("[Maestro] USB front panel reset: 0xDB not confirmed (check \(check + 1) of 2); treated as no reset")
                return nil
            }
            seen.append(value)
        }
        guard seen[0] == seen[1] else {
            print("[Maestro] USB front panel reset: 0xDB answered \(seen[0]), then \(seen[1]); treated as no reset")
            return nil
        }
        return SymphonyIOResetRequest(rawValue: seen[0])
    }

    /// Whether the unit is seen to answer None (2) to 0xDB
    /// (``answeredResetRequest()``): the request is acknowledged.
    public func resetRequestReadsNone() async -> Bool {
        await answeredResetRequest() == SymphonyIOResetRequest.none.rawValue
    }

    @MainActor private func writeUSB(_ command: UInt8, _ value: UInt16, _ index: UInt16, _ data: Data) async throws {
        let covered = !(0x23...0x24).contains(command) && !(0x26...0x27).contains(command) && command != 0xdd
        var success = false
        if covered { beginPlanWrite() }
        defer {
            if covered {
                finishPlanWrite(success: success)
                planWriteCompleted?()
            }
        }
        try writeGate.check()
        try await transport.sendSetProperty(bRequest: command, wValue: value, wIndex: index, data: data)
        success = true
    }

    /// Acknowledge a front-panel reset once the settings are on the unit:
    /// write None, as the original's clearResetRequest did
    /// (og_source/eecontrol/generic/Products/SymphonyIO/SymphonyIOControl.cpp:1167-1180,
    /// called at og_source/maestrolink/Software/SymphonyIO.cpp:6427).
    ///
    /// True only once the unit is seen to answer None afterwards
    /// (``resetRequestReadsNone()``; a plain read right after the write
    /// would return the write's own byte from the shared buffer, answered or
    /// not). Up to `attempts` writes, each followed by that check.
    @discardableResult
    public func clearResetRequest(attempts: Int = 3) async -> Bool {
        for attempt in 0..<max(attempts, 1) {
            guard writeGate.allowsWrites, transport.isConnected else { return false }
            await sequenceOwner.acquire()
            var sent = true
            do {
                try await writeUSB(SymphonyIOResetRequest.command, 0, 0, Data([SymphonyIOResetRequest.none.rawValue]))
            } catch {
                sent = false
            }
            await sequenceOwner.release()
            if sent, await resetRequestReadsNone() { return true }
            print("[Maestro] USB front panel reset: clear \(attempt + 1) of \(attempts) "
                + (sent ? "not seen on the unit (0xDB does not answer None)" : "refused"))
        }
        return false
    }

    private func noteSent(_ request: USBControlRequest, ok: Bool) {
        lock.withLock {
            elisionShadow?.note(request, ok: ok)
            guard restoreActive else { return }
            restoreCounts.sent += 1
            if ok { restoreReached = true }
            // What was read before this write no longer says what the unit has.
            stripVerdicts[RequestAddress(request)] = nil
            if (0x10...0x12).contains(request.request) { preferenceBlock = nil }
        }
    }

    public func applyMicPreWrites(_ writes: [ThunderboltPreset.Write], duringUSBRestore: Bool = false) async throws {
        await sequenceOwner.acquire()
        var failure: (any Error)?
        var changes: [PropertyChange] = []
        do {
            for write in writes {
                guard case .property(let address, let value) = write else { continue }
                try await setOwnedProperty(address, value: value)
                changes.append(PropertyChange(address: address, value: value))
            }
        } catch { failure = error }
        if failure != nil {
            for write in MicPreSettingsReplay.phantomOffWrites(writes) {
                if case .property(let address, let value) = write {
                    do {
                        try await setOwnedProperty(address, value: value)
                        changes.append(PropertyChange(address: address, value: value))
                    } catch { failure = error }
                }
            }
        }
        let interactive = lock.withLock { deferredPhantomOffWrites ?? [] }
        let phantomOff = MicPreSettingsReplay.phantomOffWrites(writes)
        let cleanup = interactive + phantomOff.filter { !interactive.contains($0) }
        let ready = await confirmMicPreUnlock(cleanup: cleanup, failure: &failure, changes: &changes)
        lock.withLock {
            if ready != nil { deferredPhantomOffWrites = nil }
            else if !duringUSBRestore { deferredPhantomOffWrites = cleanup }
        }
        await sequenceOwner.release()
        for change in changes { await listenerStorage.notifyListeners(for: change.address, change: change) }
        if ready == false { throw DeviceConnectionError.transportError("The unit did not confirm the preference unlock") }
        if let failure { throw failure }
    }

    /// A failed or timed-out release reply leaves confirmation for the health
    /// tick. The helper remains responsible for sending the owed unlock.
    public func confirmDeferredMicPreUnlock() async {
        guard writeGate.allowsWrites, lock.withLock({ deferredPhantomOffWrites != nil }) else { return }
        await sequenceOwner.acquire()
        let cleanup = lock.withLock { deferredPhantomOffWrites }
        var changes: [PropertyChange] = []
        if writeGate.allowsWrites, let cleanup {
            var failure: (any Error)?
            let ready = await confirmMicPreUnlock(cleanup: cleanup, sendUnlock: false,
                                                  failure: &failure, changes: &changes)
            if ready != nil { lock.withLock { deferredPhantomOffWrites = nil } }
            if ready == false { print("[Maestro] USB Mic Pre: deferred unlock was not confirmed") }
        }
        await sequenceOwner.release()
        for change in changes { await listenerStorage.notifyListeners(for: change.address, change: change) }
    }

    private func readMicPreUnlock() async throws -> Bool {
        let reply = try await transport.sendGetProperty(bRequest: 0xDD, wValue: 0, wIndex: 0, dataLength: 1)
        return reply.status == 0 && reply.data == Data([0])
    }

    // nil means the helper currently owes the unlock. Check again after a
    // failed readback in case configure armed a hold just before the write.
    private func confirmMicPreUnlock(cleanup: [ThunderboltPreset.Write], sendUnlock: Bool = true,
                                     failure: inout (any Error)?, changes: inout [PropertyChange]) async -> Bool? {
        let owed = await currentUnlockOwed()
        guard sendUnlock ? owed != true : owed == false else { return nil }
        for attempt in 0..<10 {
            if attempt == 9 {
                for write in cleanup {
                    if case .property(let address, let value) = write {
                        do {
                            try await setOwnedProperty(address, value: value)
                            changes.append(PropertyChange(address: address, value: value))
                        } catch { failure = error }
                    }
                }
                if failure == nil { failure = DeviceConnectionError.transportError("Preference unlock timed out") }
            }
            do {
                if sendUnlock {
                    try await transport.sendSetProperty(bRequest: 0xDD, wValue: 0, wIndex: 0, data: Data([0]))
                }
                if try await readMicPreUnlock() { return true }
            } catch { if failure == nil { failure = error } }
            if await currentUnlockOwed() == true { return nil }
            if attempt < 9 { try? await Task.sleep(for: .milliseconds(5)) }
        }
        return false
    }

    public func setProperty(_ address: PropertyAddress, value: PropertyValue) async throws {
        try await setProperty(address, value: value, helperMuted: nil)
    }

    /// A Software Return mute on one mixer: the unit's own mute for that
    /// mixer, then the helper's single software mute set to `helperMuted`,
    /// which the caller takes from ``USBHelperSoftwareReturn`` (it is on only
    /// while a mixer that takes USB 1-2 feeds an output), never from this
    /// mixer's mute alone. Both happen in one turn of the write sequence, so
    /// the two never disagree.
    ///
    /// A plain `setProperty` of a Software Return mute writes the unit only.
    /// It used to be copied to the helper as well, which muted "Maestro USB"
    /// on outputs that no mixer fed.
    ///
    /// Solo stays the unit's 0xB2 alone: the helper has no solo, and the
    /// unit's mixer is what silences the other strips.
    public func setSoftwareReturnMute(_ address: PropertyAddress, muted: Bool, helperMuted: Bool) async throws {
        try await setProperty(address, value: .bool(muted), helperMuted: helperMuted)
    }

    private func setProperty(_ address: PropertyAddress, value: PropertyValue,
                             helperMuted: Bool?) async throws {
        // Include edits queued behind another property and the settings-store
        // update after its reply. Monitor level and mute are outside the plan.
        let covered = ![.outputLevel, .outputMute, .headphone1Level, .headphone2Level,
                        .headphone1Mute, .headphone2Mute].contains(address.selector)
        var success = false
        if covered { beginPlanWrite() }
        defer { if covered { finishPlanWrite(success: success) } }
        await sequenceOwner.acquire()
        do {
            try await setOwnedProperty(address, value: value)
            success = true
            if let helperMuted { transport.setSwReturnMute(helperMuted) }
            await sequenceOwner.release()
        } catch {
            await sequenceOwner.release()
            if covered { print("[USBPlan] write not confirmed: \(address.selector) \(address.scope) \(address.element): \(error)") }
            throw error
        }
        await listenerStorage.notifyListeners(for: address, change: PropertyChange(address: address, value: value))
    }

    private func setOwnedProperty(_ address: PropertyAddress, value: PropertyValue) async throws {

        guard transport.isConnected else {
            throw DeviceConnectionError.notConnected
        }

        guard !SymphonyIOPropertyMapper.readOnlySelectors.contains(address.selector) else {
            throw DeviceConnectionError.readOnly(address.selector)
        }

        // Cache-only properties (prefix, front-panel meter config) surface as
        // DeviceConnectionError.cacheOnly from the mapper below.
        do {
            do {
                // USB strip numbers (Software Return 32, Master 33); see readFromUnit.
                let usbRequest = try SymphonyIOPropertyMapper.buildWriteRequest(
                    for: try USBMixerAddressing.usbAddress(for: address), value: value)
                // S5: await the reply — a failed USB write throws instead of
                // silently reporting success and updating caches.
                // During the restore, a write the unit already holds is not
                // sent (`beginRestoreElision`); it counts as written.
                if !elides(usbRequest), await !unitHolds(usbRequest, address: address),
                   await !helperHoldsDigitalFormat(usbRequest) {
                    await paceRestoreTransfer()
                    do {
                        try await writeUSB(usbRequest.request, usbRequest.value, usbRequest.index, usbRequest.data)
                        noteSent(usbRequest, ok: true)
                    } catch {
                        noteSent(usbRequest, ok: false)
                        throw error
                    }
                }
                lock.withLock { confirmedPlanValues.note(usbRequest) }
            } catch DeviceConnectionError.cacheOnly {
                // No hardware opcode (or an unsafe one) — cache only, never send.
                //
                // Log it. The cache still updates below, so the UI shows the new
                // value either way; without this line a gated control looks
                // identical to one that reached the hardware, which is how the
                // front-panel dropdowns spent a session appearing to work.
                print("[Maestro] \(address.selector) is cache-only — "
                    + "cache updated, nothing sent to hardware")
            }

            // Update cache for write-only properties
            if SymphonyIOPropertyMapper.writeOnlySelectors.contains(address.selector) {
                updateCacheForWriteOnly(address, value: value)
            }
            // Reached only when the send did not throw.
            if Self.storedSelectors.contains(address.selector) {
                settingsStore.record(value, for: address)
                if !Self.performingRestore, DeviceSettingsStore.ownedSettings.contains(address.selector), address.selector != .prefix {
                    await MainActor.run { savedSettingDidChange?() }
                }
            }
        }

        // Notification happens after releasing the sequence owner, so a
        // listener may write another property without waiting on itself.
    }

    /// Hold the helper's software level at 0 dB (the unit's mixer owns the
    /// fader) and give it the mute ``USBHelperSoftwareReturn`` allows. Send
    /// this only after the unit's own strips have taken their values. There is
    /// no `muted` default on purpose.
    public func setHelperNeutral(muted: Bool) {
        guard writeGate.allowsWrites else { return }
        transport.setSwReturnLevel(0)
        transport.setSwReturnMute(muted)
    }

    /// Put the helper's software stage in the state the one rule gives.
    public func applyHelperSoftwareReturn(_ state: USBHelperSoftwareReturn.State) {
        setHelperNeutral(muted: state.muted)
        setSwReturnProcessing(state.processing)
    }

    /// One write to the unit's mixer, tried again once after a short delay.
    /// Returns whether it landed.
    public func setUnitMixerWithRetry(
        _ address: PropertyAddress, value: PropertyValue,
        retryDelay: Duration = .milliseconds(150),
        shouldContinue: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> Bool {
        for attempt in 0..<2 {
            if let shouldContinue, await !shouldContinue() { return false }
            do {
                try await setProperty(address, value: value, helperMuted: nil)
                return true
            } catch {
                if attempt == 0 { try? await Task.sleep(for: retryDelay) }
            }
        }
        return false
    }

    /// Put the unit's Software Return source, Master and Software Return
    /// strips, for both mixers, and the helper's software stage back to what
    /// Maestro has saved.
    ///
    /// Runs when Maestro connects, reconnects, and recovers after the unit was
    /// power-cycled (its mixer then returns to 0 dB, unmuted). The unit's mixer
    /// owns Software Return level, mute and solo and the Master level. The unit
    /// is written first; only when every unit write has landed (each is tried
    /// twice) is the helper set, so a level or mute an older Maestro
    /// left in the helper is never dropped before the unit holds its value.
    /// Returns whether the restore completed.
    @discardableResult
    public func restoreReturnAndMaster(helperMixer: Int = 0, defaults: UserDefaults,
                                      routedToOutput: [Bool] = [false, false],
                                      retryDelay: Duration = .milliseconds(150)) async -> Bool {
        await restoreReturnAndMaster(helperMixer: helperMixer,
            preferences: MixerPreferences(legacyDefaults: defaults),
            routedToOutput: routedToOutput, retryDelay: retryDelay)
    }

    @discardableResult
    public func restoreReturnAndMaster(
        helperMixer: Int = 0, preferences: MixerPreferences,
        routedToOutput: [Bool] = [false, false],
        retryDelay: Duration = .milliseconds(150)
    ) async -> Bool {
        var state = USBMixerSavedState.load(preferences: preferences)
        if !(transport is USBRestoreRecording) { preferences.logUSBRestore(state) }
        var unitOK = true
        var helperSteps: [USBMixerRestorePlan.Step] = []
        // An edit saved while these writes were going out is written again, so
        // the unit ends on what is saved now, not on the snapshot taken first.
        for _ in 0..<Self.restoreEditPasses {
            unitOK = true
            helperSteps = []
            for step in USBMixerRestorePlan.steps(for: state, helperMixer: helperMixer,
                                                  routedToOutput: routedToOutput) {
                if case .hardware(let address, let value) = step {
                    if await !setUnitMixerWithRetry(address, value: value, retryDelay: retryDelay) {
                        unitOK = false
                    }
                } else {
                    helperSteps.append(step)
                }
            }
            let now = USBMixerSavedState.load(preferences: preferences)
            if !unitOK || now == state { break }
            state = now
        }
        guard unitOK else {
            print("[Maestro] USB mixer restore did not complete: a write to the unit failed twice; the helper was left as it was")
            return false
        }
        for step in helperSteps {
            switch step {
            case .helperNeutral(let muted): setHelperNeutral(muted: muted)
            case .helperProcessing(let on): setSwReturnProcessing(on)
            case .hardware: break
            }
        }
        return true
    }

    /// How often a restore writes a strip (or the Master and Software Return
    /// block) again because its saved value changed while it was being written.
    static let restoreEditPasses = 4

    /// Write both mixers' input strips, saved or default, to the unit
    /// (``USBMixerRestorePlan/stripSteps(saved:hardwareIndexes:)``), paced like
    /// the other connect-time replays. Stops when `isCurrent` turns false.
    /// Returns how many writes landed and how many the unit refused.
    @discardableResult
    public func restoreMixerStrips(
        saved: [[MixerChannelState]], hardwareIndexes: [Int],
        spacing: Duration = .milliseconds(25),
        isCurrent: @Sendable () async -> Bool = { true }
    ) async -> (applied: Int, failed: Int) {
        let result = await restoreMixerStrips(
            hardwareIndexes: hardwareIndexes, spacing: spacing,
            savedStrip: { mixer, strip in
                mixer < saved.count && strip < saved[mixer].count ? saved[mixer][strip] : nil
            }, isCurrent: isCurrent)
        return (result.applied, result.failed)
    }

    /// The same restore with each strip's saved value read at the moment the
    /// strip is written (`savedStrip`, nil for a strip nobody saved), and read
    /// again after its four writes: a mute or level the user changes while the
    /// restore runs is what ends up on the unit. A restore that took one
    /// snapshot up front wrote the old value over such an edit while the page
    /// and the store showed the new one.
    ///
    /// `mixersWritten[m]` is true only when every strip of mixer `m` took all
    /// its writes: the caller routes a mixer to an output only then.
    @discardableResult
    public func restoreMixerStrips(
        hardwareIndexes: [Int],
        spacing: Duration = .milliseconds(25),
        savedStrip: @Sendable (_ mixer: Int, _ strip: Int) async -> MixerChannelState?,
        isCurrent: @Sendable () async -> Bool = { true }
    ) async -> (applied: Int, failed: Int, mixersWritten: [Bool]) {
        var applied = 0, failed = 0
        var written = [true, true]
        mixers: for mixer in 0..<2 {
            // During the restore: what the unit has, read first, so a strip
            // write is skipped only when every read of this mixer is believed.
            await verifyMixerStrips(mixer: mixer, channels: hardwareIndexes, isCurrent: isCurrent)
            for (strip, channel) in hardwareIndexes.enumerated() where (0...31).contains(channel) {
                var state = await savedStrip(mixer, strip) ?? USBMixerRestorePlan.defaultStrip
                for _ in 0..<Self.restoreEditPasses {
                    for step in USBMixerRestorePlan.stripSteps(mixer: mixer, channel: channel, state: state) {
                        guard case .hardware(let address, let value) = step else { continue }
                        guard await isCurrent() else {
                            for unfinished in mixer..<2 { written[unfinished] = false }
                            break mixers
                        }
                        if applied + failed > 0, spacing > .zero, !restoreHoldsStripWrite(address, value: value) {
                            try? await Task.sleep(for: spacing)
                        }
                        do {
                            try await setProperty(address, value: value, helperMuted: nil)
                            applied += 1
                        } catch {
                            failed += 1
                            written[mixer] = false
                        }
                    }
                    let now = await savedStrip(mixer, strip) ?? USBMixerRestorePlan.defaultStrip
                    if now == state { break }
                    state = now
                }
            }
        }
        return (applied, failed, written)
    }

    /// The monitor (speaker) mode, written on every connect and after a
    /// recovery: the saved one, or Stereo when none is saved, as the original
    /// did (og_source/maestrolink/Software/SymphonyIO.cpp:4669
    /// `setSpeakerOutputMode(m_MainOutMode)`, whose default at :128 is
    /// `eSymphonyIOSpeakerOutputMode_Stereo`). In a mode other than a speaker
    /// mode Line 1/2 play at full level and the volume keys do nothing, so
    /// this is never left to the unit's own default. A default is sent
    /// without being stored: only what the user chose is saved.
    /// Returns the mode sent, nil if the unit refused it.
    @discardableResult
    public func applySpeakerOutputMode() async -> UInt32? {
        let address = PropertyAddress(selector: .speakerOutputMode)
        do {
            if let saved = settingsStore.value(for: address), let mode = saved.asUInt32 {
                try await setProperty(address, value: saved)
                return mode
            }
            let stereo = UInt32(SymphonyIOSpeakerMode.stereo.rawValue)
            let request = try SymphonyIOPropertyMapper.buildWriteRequest(for: address, value: .uint32(stereo))
            guard transport.isConnected else { throw DeviceConnectionError.notConnected }
            await sequenceOwner.acquire()
            do {
                // During the restore a unit already in Stereo is not told so.
                if await !unitHolds(request, address: address) {
                    await paceRestoreTransfer()
                    do {
                        try await writeUSB(request.request, request.value, request.index, request.data)
                        noteSent(request, ok: true)
                    } catch {
                        noteSent(request, ok: false)
                        throw error
                    }
                }
                lock.withLock { confirmedPlanValues.note(request) }
                await sequenceOwner.release()
            } catch {
                await sequenceOwner.release()
                throw error
            }
            return stereo
        } catch {
            print("[Maestro] Speaker mode was not applied: \(error)")
            return nil
        }
    }

    /// Write every stored setting to the hardware. Called once per connect, as
    /// the original daemon did, so a unit that was power-cycled is put back to
    /// what the app is showing. A setting the hardware refuses stays stored and
    /// is reported in `failed`.
    public func reapplyStoredSettings(force: Bool = false) async -> DeviceSettingsReplay {
        var replay = DeviceSettingsReplay()
        guard Self.replaysOnConnect || force else { return replay }
        for entry in settingsStore.entries() where Self.storedSelectors.contains(entry.address.selector) {
            if replay.applied > 0 || !replay.failed.isEmpty {
                try? await Task.sleep(for: Self.replaySpacing)
            }
            do {
                try await setProperty(entry.address, value: entry.value)
                replay.applied += 1
            } catch {
                replay.failed.append(entry.address.selector)
            }
        }
        return replay
    }

    /// Restore unit A headphone mutes after the USB settings replay. The
    /// helper remains the speaker mute owner, so USB deliberately omits it.
    public struct MonitorMutesResult: Sendable {
        public var settled: [MonitorMutesAtConnect.Output: Bool] = [:]
        public var written: Set<MonitorMutesAtConnect.Output> = []
        public var owed = false
    }

    public func applySavedMonitorMutes() async -> MonitorMutesResult {
        var result = MonitorMutesResult()
        for output in [MonitorMutesAtConnect.Output.headphone1, .headphone2] {
            let address: PropertyAddress = switch output {
            case .headphone1: PropertyAddress(selector: .headphone1Mute)
            case .headphone2: PropertyAddress(selector: .headphone2Mute)
            case .speakers: PropertyAddress(selector: .outputMute)
            }
            let unit = await restoreReadBelievedByte(address).flatMap(SymphonyIOPropertyMapper.headphoneUserMute)
            var written = false
            let wanted = MonitorMutesAtConnect.write(output: output,
                                          saved: settingsStore.value(for: address)?.asBool,
                                          unit: unit, speakersInLine: false) != nil
            if wanted {
                do { try await setProperty(address, value: .bool(true)); written = true; result.written.insert(output) }
                catch { print("[Maestro] USB mutes at connect: \(output) could not be set muted: \(error)"); result.owed = true }
            }
            if wanted && !written { continue }
            if settingsStore.value(for: address)?.asBool == true && unit == nil {
                result.owed = true
                continue
            }
            if let value = MonitorMutesAtConnect.settled(output: output, unit: unit,
                                                         speakersInLine: false, written: written) {
                result.settled[output] = value
                if settingsStore.value(for: address)?.asBool != nil || value {
                    recordSavedMonitorMute(output, muted: value)
                }
            }
        }
        return result
    }

    public func savedMonitorMute(_ output: MonitorMutesAtConnect.Output) -> Bool? {
        settingsStore.value(for: Self.savedMuteAddress(output))?.asBool
    }

    public func recordSavedMonitorMute(_ output: MonitorMutesAtConnect.Output, muted: Bool) {
        guard savedMonitorMute(output) != muted else { return }
        settingsStore.record(.bool(muted), for: Self.savedMuteAddress(output))
    }

    private static func savedMuteAddress(_ output: MonitorMutesAtConnect.Output) -> PropertyAddress {
        switch output {
        case .speakers: PropertyAddress(selector: .outputMute)
        case .headphone1: PropertyAddress(selector: .headphone1Mute)
        case .headphone2: PropertyAddress(selector: .headphone2Mute)
        }
    }

    public func hasProperty(_ address: PropertyAddress) async -> Bool {
        if SymphonyIOPropertyMapper.writeOnlySelectors.contains(address.selector) { return true }
        return (try? SymphonyIOPropertyMapper.buildReadRequest(for: address)) != nil
    }

    public func isPropertySettable(_ address: PropertyAddress) async -> Bool {
        !SymphonyIOPropertyMapper.readOnlySelectors.contains(address.selector)
    }

    public func addListener(_ listener: PropertyListener, for address: PropertyAddress) async {
        listenerStorage.addListener(listener, for: address)
    }

    public func removeListener(_ listener: PropertyListener, for address: PropertyAddress) async {
        listenerStorage.removeListener(listener, for: address)
    }

    /// Mute/unmute the helper's software stage only (USB channels 1-2 of the
    /// "Maestro USB" device, while a mixer uses the default 1-2 pair). The
    /// Mixer page does not call this directly: a Software Return mute written
    /// with `setProperty` reaches the unit (0xB3) and this stage together.
    public func setSwReturnMute(_ muted: Bool) {
        guard writeGate.allowsWrites else { return }
        transport.setSwReturnMute(muted)
    }

    /// Send a mixer parameter directly via dedicated XPC command.
    /// Bypasses the generic setProperty path which has delivery issues.
    public func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {
        // Never put the CoreAudio-level IDs (1000/2000, stereo sides) on the USB
        // wire: the unit numbers Software Return 32 and Master 33.
        var channel = channel
        if USBMixerStrip.neverOnUSBWire.contains(channel) {
            switch channel {
            case USBMixerStrip.softwareReturnLogicalID: channel = USBMixerStrip.softwareReturn
            case USBMixerStrip.masterLogicalID: channel = USBMixerStrip.master
            default: return
            }
            // Neither strip has a pan.
            if usbCmd == SymphonyIOCommand.mixerInputPan.rawValue { return }
        }
        beginPlanWrite()
        guard writeGate.allowsWrites else {
            print("[USBPlan] mixer write held back by the write gate: 0x\(String(usbCmd, radix: 16)) mixer \(mixer) ch \(channel)")
            finishPlanWrite(success: false); return
        }
        let request = USBControlRequest(direction: .write, request: usbCmd, value: mixer, index: channel, data: Data([value]))
        transport.sendMixerParam(usbCmd: usbCmd, mixer: mixer, channel: channel, value: value) { [weak self] ok in
            guard let self else { return }
            if ok { lock.withLock { confirmedPlanValues.note(request) } }
            else { print("[USBPlan] mixer write not confirmed: \(request)") }
            finishPlanWrite(success: ok)
            Task { @MainActor in self.planWriteCompleted?() }
        }
    }

    /// Set SW Return fader level in dB (software gain in proxy render callback).
    public func setSwReturnLevel(_ dB: Double) {
        guard writeGate.allowsWrites else { return }
        transport.setSwReturnLevel(dB)
    }

    public func setSwReturnChannelLevel(channel: Int, dB: Double) {
        guard writeGate.allowsWrites else { return }
        transport.setSwReturnChannelLevel(channel: channel, dB: dB)
    }

    public func setSwReturnProcessing(_ enabled: Bool) {
        guard writeGate.allowsWrites else { return }
        transport.setSwReturnProcessing(enabled)
    }

    /// Ask the proxy to rebuild its output AudioUnit. See the protocol comment:
    /// this is the audio-path half of "Reconnect Hardware".
    public func resetAudioOutput() {
        guard writeGate.allowsWrites else { return }
        transport.resetAudioOutput()
    }

    public func disconnect() async {
        // XPC connections are lightweight — no explicit teardown needed.
    }
}

// MARK: - Listener Storage

/// Thread-safe listener storage for XPCDeviceConnection.
private final class XPCListenerStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var listeners: [PropertyAddress: [WeakRef]] = [:]

    func addListener(_ listener: PropertyListener, for address: PropertyAddress) {
        lock.lock()
        defer { lock.unlock() }
        var list = listeners[address] ?? []
        list.append(WeakRef(listener))
        listeners[address] = list
    }

    func removeListener(_ listener: PropertyListener, for address: PropertyAddress) {
        lock.lock()
        defer { lock.unlock() }
        listeners[address]?.removeAll { $0.value === listener }
    }

    func notifyListeners(for address: PropertyAddress, change: PropertyChange) async {
        let toNotify = getListeners(for: address)
        for listener in toNotify {
            await listener.propertyDidChange(change)
        }
    }

    private func getListeners(for address: PropertyAddress) -> [PropertyListener] {
        lock.lock()
        defer { lock.unlock() }
        return (listeners[address] ?? []).compactMap { $0.value }
    }

    private final class WeakRef: @unchecked Sendable {
        weak var value: PropertyListener?
        init(_ value: PropertyListener) { self.value = value }
    }
}

extension XPCDeviceConnection: RestoreValueWitness {
    /// During a restore: a value the replay found on the unit and so did not
    /// send counts as on the unit, as one sent does, once the restore's own
    /// checked read (`unitHolds`, the one that skips a write) agrees. The
    /// replay's plain read alone never vouches for the plan.
    /// Outside a restore the replay's own read decides, as before.
    public func noteRestoreValueOnUnit(_ address: PropertyAddress, value: PropertyValue) async -> Bool {
        guard lock.withLock({ restoreActive }) else { return true }
        guard let request = try? SymphonyIOPropertyMapper.buildWriteRequest(
                for: try USBMixerAddressing.usbAddress(for: address), value: value),
              await unitHolds(request, address: address) else { return false }
        return lock.withLock {
            guard restoreActive else { return false }
            confirmedPlanValues.note(request)
            return true
        }
    }
}
