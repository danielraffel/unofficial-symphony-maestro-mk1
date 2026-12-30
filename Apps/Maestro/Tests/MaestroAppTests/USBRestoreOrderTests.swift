import AppKit
import Testing
@testable import MaestroApp
import MaestroCore
@testable import MaestroDevice

/// A fake unit: records every write in order, can fail chosen writes, and can
/// run a hook when a chosen write arrives (an edit made mid-restore).
final class RecordingUnit: XPCTransport, @unchecked Sendable {
    struct Write: Equatable {
        let request: UInt8, value: UInt16, index: UInt16, data: [UInt8]
        /// Input strips, Software Return and Master of the unit's mixers.
        /// (0x31 to 228-231 is a mixer's Software Return source.)
        var isMixer: Bool { (0xB0...0xB4).contains(request) || (request == 0x31 && (data.first ?? 0) >= 228) }
        /// An output route: 0x31 [destination, source], outputs are 32-63.
        var isOutputRoute: Bool { request == 0x31 && (32..<64).contains(data.first ?? 0) }
        /// A headphone crosspoint: 0x31 to 224/225 (headphone 1) or 226/227.
        var isHeadphoneRoute: Bool { request == 0x31 && (224...227).contains(data.first ?? 0) }
        /// Anything a listener hears: an output or a headphone.
        var isAudibleRoute: Bool { isOutputRoute || isHeadphoneRoute }
        var isMixerFedRoute: Bool { isOutputRoute && data.count > 1 && (64..<128).contains(data[1]) }
        var isMixerFedHeadphone: Bool { isHeadphoneRoute && data.count > 1 && (64..<128).contains(data[1]) }
        var isInputRoute: Bool { request == 0x31 && !isOutputRoute && (data.first ?? 0) < 0xE0 }
        /// The mixer (0 or 1) a mixer write belongs to.
        var mixer: Int? {
            if (0xB0...0xB4).contains(request) { return (1...2).contains(value) ? Int(value) - 1 : nil }
            guard request == 0x31, let destination = data.first, destination >= 228 else { return nil }
            return destination < 230 ? 0 : 1
        }
        var isSpeakerMode: Bool { request == 0x25 }
    }
    private let lock = NSLock()
    private var recorded: [Write] = []
    private var helper: [String] = []
    /// What the helper answers to "helperVersion"; nil for one that predates
    /// the question (it still answers the meter read).
    var version: UInt64? = XPCDeviceConnection.requiredHelperVersion
    func helperVersion() async -> UInt64? { version }
    /// What the helper says the unit holds; nil: an older helper, nothing said.
    var boardTypes: [IOCardType] = [.optical, .none]
    var onIdentityRead: (@MainActor @Sendable () -> Void)?
    /// Reply to strip reads from the last write, or the simulated power-on image.
    var initialReturnByte: UInt8?
    var reportReturningUnit = false
    /// What the unit answers for its headphone selectors (0x54); nil: no answer.
    var headphoneAssignments: UInt8?
    var refusesProtection = false
    var pauseProtection: (@Sendable () async -> Void)?
    struct Publication: Equatable {
        var identity: UInt64
        var card0, card1: UInt8
        var mask: UInt32
    }
    private var releaseCountsAtPublication: [Int] = []
    var releaseCountsWhenSent: [Int] { lock.withLock { releaseCountsAtPublication } }
    private var finished = 0
    var completedPublications: Int { lock.withLock { finished } }
    private var sent: [Publication] = []
    private var storedProtectionMask: UInt32 = 0
    var publications: [Publication] { lock.withLock { sent } }
    func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32) async -> Bool {
        await setProtectedPairs(identity: identity, card0: card0, card1: card1, mask: mask, intersect: false)
    }
    func setProtectedPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32,
                           intersect: Bool) async -> Bool {
        lock.withLock { #expect(!Thread.isMainThread) }
        let effective = lock.withLock { intersect ? mask & storedProtectionMask : mask }
        lock.withLock {
            sent.append(.init(identity: identity, card0: card0, card1: card1, mask: effective))
            releaseCountsAtPublication.append(releases.count)
        }
        await pauseProtection?()
        lock.withLock { finished += 1 }
        if !refusesProtection { lock.withLock { storedProtectionMask = effective } }
        return !refusesProtection
    }
    private(set) var discards: [UInt64] = []
    var discardReplyDelay: Duration = .zero
    var refuseOnceAsStale = false, refuseRecording = false, loseDiscardReply = false
    func discardPlan(identity: UInt64, card0: UInt8, card1: UInt8) -> Task<Bool, Never> {
        let accepted = lock.withLock {
            discards.append(identity)
            if !loseDiscardReply, shadow?.supportsUnitHoldsPlan == true {
                shadow?.appliedPlanDigest = nil
                rowRevision += 1
            }
            return !loseDiscardReply
        }
        let delay = discardReplyDelay
        return Task { try? await Task.sleep(for: delay); return accepted }
    }
    private(set) var skipped: (Data, UInt64)?
    func reportRestoreSkipped(digest: Data, configure: UInt64) { skipped = (digest, configure) }
    private var publishedPlanDigests: [Data] = []
    var planDigests: [Data] { lock.withLock { publishedPlanDigests } }
    private(set) var heldReports: [Bool] = []
    private var rowRevision: UInt64 = 37
    private(set) var bases: [UInt64?] = []
    func publishPairs(identity: UInt64, card0: UInt8, card1: UInt8, mask: UInt32, intersect: Bool,
                      plan: USBRecordedRestorePlan?, baseRevision: UInt64?, unitHoldsPlan: Bool) async -> USBPlanPublishResult {
        if (version ?? 0) >= 11 {
            let status = lock.withLock { () -> USBPlanPublishResult in
                bases.append(baseRevision)
                heldReports.append(unitHoldsPlan)
                if let plan { publishedPlanDigests.append(plan.digest) }
                if refuseOnceAsStale { rowRevision += 1; refuseOnceAsStale = false }
                if baseRevision != rowRevision { return .staleRevision }
                if plan != nil && refuseRecording { return .planRefused }
                return .accepted
            }
            if status == .planRefused {
                _ = await setProtectedPairs(identity: identity, card0: card0, card1: card1, mask: mask)
            }
            if status != .accepted { return status }
        }
        guard await setProtectedPairs(identity: identity, card0: card0, card1: card1, mask: mask,
                                      intersect: intersect) else { return .storageFailed }
        if let plan, unitHoldsPlan {
            lock.withLock {
                shadow?.appliedPlanDigest = plan.digest
                shadow?.appliedPlanCards = [card0, card1]
                let configure = shadow?.configures
                shadow?.appliedPlanConfigure = configure
            }
        }
        return .accepted
    }
    var shadow: USBWriteShadow?
    /// Runs once, at the next status question (as the plan is about to be recorded).
    var beforeNextStatus: (@Sendable () async -> Void)?
    func writeShadow() async -> USBWriteShadow? {
        if let hook = lock.withLock({ () -> (@Sendable () async -> Void)? in
            defer { beforeNextStatus = nil }
            return beforeNextStatus
        }) { await hook() }
        return lock.withLock {
            var report = shadow
            if (version ?? 0) >= 11 { report?.planRevision = rowRevision }
            return report
        }
    }
    private var omitOwedReply = false
    func setOwed(_ owed: Bool?) { lock.withLock { shadow?.unlockOwed = owed } }
    func omitUnlockOwedReply() { lock.withLock { omitOwedReply = true } }
    func unlockOwed() async -> Bool? { lock.withLock { omitOwedReply ? nil : shadow?.unlockOwed } }
    var enrollmentFailures = 0
    var releaseLeavesOwed = false
    var lockReadbackStuck = false
    private var unlockReads = 0
    var unlockReadCount: Int { lock.withLock { unlockReads } }
    /// What a helper's configure leaves on the unit: both I/O boards on USB
    /// 1-16, both headphones on USB 1-2 (MaestroVolumeProxy.c direct_route_table).
    static var helperDirectTable: USBWriteShadow {
        var routes: [UInt8: UInt8] = [:]
        for destination in UInt8(32)...63 { routes[destination] = 192 + (destination - 32) % 16 }
        for destination in UInt8(224)...227 { routes[destination] = 192 + (destination - 224) % 2 }
        return USBWriteShadow(routes: routes, digital: [0x3400: 0, 0x3401: 0])
    }
    var shouldFail: (@Sendable (Write) -> Bool)?
    var onWrite: (@Sendable (Write) async throws -> Void)?

    private var epoch: UInt64 = 0
    private var epochObserver: (@Sendable () -> Void)?
    var helperEpoch: UInt64 { lock.withLock { epoch } }
    func observeHelperEpoch(_ observer: @escaping @Sendable () -> Void) {
        lock.withLock { epochObserver = observer }
    }
    /// The helper restarted under the app.
    func restartHelper() {
        let observer = lock.withLock {
            epoch += 1
            return epochObserver
        }
        observer?()
    }

    var writes: [Write] { lock.withLock { recorded } }
    var helperEvents: [String] { lock.withLock { helper } }
    var releasedAtWriteCounts: [Int] { lock.withLock { releases } }
    private var releases: [Int] = []
    var isConnected: Bool { true }

    func holdUnlockForRestore(_ enabled: Bool) async -> Bool {
        lock.withLock {
            helper.append("hold \(enabled)")
            guard enrollmentFailures > 0 else { return true }
            enrollmentFailures -= 1
            return false
        }
    }

    func releaseUnlockAfterRestore() async -> Bool? {
        lock.withLock {
            helper.append("release")
            releases.append(recorded.count)
            if !releaseLeavesOwed { shadow?.unlockOwed = false }
            return releaseLeavesOwed
        }
    }

    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        let write = Write(request: bRequest, value: wValue, index: wIndex, data: Array(data))
        if shadow?.supportsUnitHoldsPlan == true && ![0x23,0x24,0x26,0x27,0xdd].contains(bRequest) {
            lock.withLock { rowRevision += 1; shadow?.appliedPlanDigest = nil }
        }
        if shouldFail?(write) == true { throw DeviceConnectionError.transportError("unit refused") }
        lock.withLock {
            recorded.append(write)
            if write.isOutputRoute {
                shadow?.silencedPairs &= ~(1 << ((write.data[0] - 32) / 2))
            } else if write.isHeadphoneRoute {
                shadow?.silencedPairs &= ~(1 << (16 + (write.data[0] - 224) / 2))
            }
        }
        try await onWrite?(write)
    }
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        if reportReturningUnit {
            if bRequest == 0xa1, boardTypes.indices.contains(Int(wIndex)) {
                return XPCPropertyReply(status: 0, data: Data([boardTypes[Int(wIndex)].rawValue]))
            }
            if bRequest == 0x23 { return XPCPropertyReply(status: 0, data: Data([40])) }
            if bRequest == 0xc0 {
                await onIdentityRead?()
                return XPCPropertyReply(status: 0, data: Data([0,0,0,0,0xf2,0xa0,0,0x55]))
            }
        }
        if initialReturnByte != nil, bRequest == 0x31, let destination = UInt8(exactly: wIndex) {
            let route = writes.last { $0.request == 0x31 && $0.data.first == destination }?.data.last
            return XPCPropertyReply(status: 0, data: Data([route ?? Self.helperDirectTable.routes[destination] ?? 0]))
        }
        if let initialReturnByte, (0xb0...0xb3).contains(bRequest) {
            let initial: UInt8
            switch bRequest {
            case 0xb0: initial = wValue == 1 && wIndex == 32 ? initialReturnByte : 48
            case 0xb1: initial = 64
            default: initial = 0
            }
            return XPCPropertyReply(status: 0, data: Data(last(bRequest, mixer: wValue, strip: wIndex) ?? [initial]))
        }
        if bRequest == 0x54, let headphoneAssignments {
            return XPCPropertyReply(status: 0, data: Data([headphoneAssignments]))
        }
        // The fixture represents a unit with both headphones unmuted.
        // Answer the reset request as a distinct decoy for those reads.
        if bRequest == 0x24, dataLength == 1 {
            return XPCPropertyReply(status: 0, data: Data([0]))
        }
        if bRequest == SymphonyIOResetRequest.command, dataLength == 1 {
            return XPCPropertyReply(status: 0, data: Data([2]))
        }
        if bRequest == 0xDD, dataLength == 1 {
            let locked = lock.withLock {
                unlockReads += 1
                return lockReadbackStuck || shadow?.unlockOwed == true
            }
            return XPCPropertyReply(status: 0, data: Data([locked ? 1 : 0]))
        }
        if holdsAnalogSettings {
            let reply = analogSettingReply(bRequest, wValue, wIndex) ?? Array(repeating: 0, count: Int(dataLength))
            return XPCPropertyReply(status: 0, data: Data(reply))
        }
        throw DeviceConnectionError.transportError("no reads")
    }
    /// Answer every read as a unit that keeps what it was sent: the analog
    /// type (0x60) and the type question (0x20) from the type writes, any
    /// other from the last write to the same address, zeros before one.
    var holdsAnalogSettings = false
    /// The type question (0x20) answers "not current" whatever was written.
    var typeQuestionRefuses = false
    private func analogSettingReply(_ request: UInt8, _ value: UInt16, _ index: UInt16) -> [UInt8]? {
        let written = writes
        switch request {
        case 0x60:
            return written.last { $0.request == 0x20 && $0.value == value && $0.index == index }.map { [$0.data[0]] }
        case 0x20:
            if typeQuestionRefuses { return [0, 0] }
            let type = UInt8(value & 0xFF)
            guard let last = written.last(where: { $0.request == 0x20 && $0.value == value & 0xFF00 && $0.index == index })
            else { return nil }
            return [last.data[0] == type ? 1 : 0, last.data.count > 1 ? last.data[1] : 0]
        default:
            return written.last { $0.request == request && $0.value == value && $0.index == index }?.data
        }
    }
    func noteHeadphoneState(configuration: USBHeadphoneConfiguration, index: UInt64, attenuation: UInt64?,
                            muted: Bool?, connectSeed: Bool) async -> USBHeadphoneNoteResult {
        shadow?.headphoneUnitIdentity == configuration.unitIdentity && shadow?.configures == configuration.configures
            ? .accepted : .failed
    }
    func getSoftwareMeterLevels() async -> (Float, Float)? { (0, 0) }
    func setSwReturnMute(_ muted: Bool) { lock.withLock { helper.append("mute \(muted)") } }
    func setSwReturnLevel(_ dB: Double) {}
    func setSwReturnProcessing(_ enabled: Bool) { lock.withLock { helper.append("processing \(enabled)") } }
    func resetAudioOutput() {}
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {}

    var mixerReply: (@Sendable (Bool) -> Void)?
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8,
                        completed: @escaping @Sendable (Bool) -> Void) {
        lock.withLock {
            rowRevision += 1
            shadow?.appliedPlanDigest = nil
            mixerReply = completed
        }
    }

    /// What the unit holds for one mixer command at one strip: the last write.
    func last(_ request: UInt8, mixer: UInt16, strip: UInt16) -> [UInt8]? {
        writes.last { $0.request == request && $0.value == mixer && $0.index == strip }?.data
    }
}

/// Replays a recording unit's write log from what the unit held before it and
/// reports every point at which the rule was broken, for the outputs (32-63)
/// and the headphones (224-227) alike:
///
/// * a route was written that plays a mixer which had not been written in
///   full (every strip, Software Return and Master);
/// * a control of a mixer was written while an output or a headphone was
///   playing that mixer and it had not been written in full (this is what put
///   live inputs in a headphone left on Mixer 1);
/// * at the end, something still plays a mixer that was not written in full.
private enum USBWriteLogChecker {
    static func mixer(ofSource source: UInt8) -> Int? {
        source == 64 || source == 65 ? 0 : source == 96 || source == 97 ? 1 : nil
    }

    /// - Parameters:
    ///   - onUnit: destination to source as the unit holds them before the
    ///     log (a unit that was not power-cycled keeps an earlier session's).
    ///   - written: mixers already written in full before the log.
    ///   - strips: the unit's strip numbers of the fitted cards' inputs.
    static func violations(_ writes: [RecordingUnit.Write], onUnit: [UInt8: UInt8] = [:],
                           written: Set<Int> = [], strips: [Int], settled: Bool = true) -> [String] {
        var required: Set<[UInt16]> = []
        for strip in strips { for command in 0xB0...0xB3 { required.insert([UInt16(command), UInt16(strip)]) } }
        required.formUnion([[0xB0, 33], [0xB0, 32], [0xB3, 32], [0xB2, 32]])
        var routes = onUnit
        var written = written
        var seen: [Int: Set<[UInt16]>] = [:]
        var problems: [String] = []
        func fed(_ mixer: Int) -> [UInt8] { routes.filter { self.mixer(ofSource: $0.value) == mixer }.keys.sorted() }
        for (index, write) in writes.enumerated() {
            if write.isAudibleRoute, write.data.count > 1 {
                if let mixer = mixer(ofSource: write.data[1]), !written.contains(mixer) {
                    problems.append("write \(index): destination \(write.data[0]) routed from mixer \(mixer + 1) before that mixer was written")
                }
                routes[write.data[0]] = write.data[1]
            } else if let mixer = write.mixer, !written.contains(mixer) {
                let playing = fed(mixer)
                if !playing.isEmpty {
                    problems.append("write \(index): mixer \(mixer + 1) control 0x\(String(write.request, radix: 16))/\(write.index) written while destination(s) \(playing) played it and it was not written")
                    seen[mixer] = []
                    continue
                }
                seen[mixer, default: []].insert([UInt16(write.request), write.index])
                if required.isSubset(of: seen[mixer] ?? []) { written.insert(mixer) }
            }
        }
        if settled {
            for (destination, source) in routes.sorted(by: { $0.key < $1.key }) {
                if let mixer = mixer(ofSource: source), !written.contains(mixer) {
                    problems.append("end: destination \(destination) is still on mixer \(mixer + 1), which was not written")
                }
            }
        }
        return problems
    }
}

extension StandardDefaultsSuites {
@Suite("USB restore order", .serialized)
@MainActor
struct USBRestoreOrderTests {
    func restoringDefaults() -> () -> Void {
        let defaults = UserDefaults.standard
        let before = defaults.dictionaryRepresentation()
        for key in before.keys where key.hasPrefix("usbRestorePlan") { defaults.removeObject(forKey: key) }
        return {
            for key in defaults.dictionaryRepresentation().keys where before[key] == nil { defaults.removeObject(forKey: key) }
            for (key, value) in before { defaults.set(value, forKey: key) }
        }
    }

    /// A 16-channel USB unit (8 software pairs: row 8 is Mixer 1) with an
    /// Optical card, identity known, and Mixer 1 saved onto Line 1/2.
    private func makeState(uid: String, identity: UInt64, routeMixer1ToLine12: Bool = true, analogIn: Bool = false,
                           unit: RecordingUnit = RecordingUnit())
        throws -> (AppState, XPCDeviceConnection, RecordingUnit) {
        UserDefaults.standard.removeObject(forKey: "mixerWideState.migratedTo")
        let state = AppState()
        state.usbMixerStripSpacing = .zero
        // These tests start after the launch: its reveal has happened.
        state.launchRevealed = true
        state.restoreNoteDelay = .zero
        state.connectionMode = .hardware
        state.transportType = .usb
        state.isHardwareInitialized = true
        let id = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
            productID: ApogeeUSB.SymphonyIO.pid16ch, deviceUID: uid))
        let usb = XPCDeviceConnection(identifier: id, transport: unit)
        state.device = usb
        state.primaryBoardType = .optical
        state.primaryBoardSource = .detected
        state.secondaryBoardType = analogIn ? .analogAD16 : .none
        state.secondaryBoardSource = .detected
        state.unitAIdentity = identity
        state.unitAIdentityState = .known(identity)
        if routeMixer1ToLine12 {
            state.peripheralRoutingCache(direction: "output").save([8: Set([0])])
        }
        return (state, usb, unit)
    }

    /// What an earlier version left on a unit that was not power-cycled: Line
    /// 1/2 and a headphone following it on Mixer 1 (then the default).
    private static let staleMixer1: [UInt8: UInt8] = [32: 64, 33: 65, 224: 64, 225: 65]

    private func strips(_ state: AppState) -> [Int] {
        state.cardLayout.mixerChannels.map(\.hardwareIndex).filter { (0...31).contains($0) }
    }

    private func saveHeadphone1Source(_ id: UInt32, _ usb: XPCDeviceConnection) {
        usb.settingsStore.record(.uint32(id), for: PropertyAddress(selector: .headphone1RoutingID))
    }

    private func armHold(_ unit: RecordingUnit) {
        unit.shadow = USBWriteShadow(configures: 42, helperInstance: 7)
        unit.setOwed(true)
    }

    @Test("The recorded restore builds the same complete cold-unit image as Maestro",
          arguments: ["line-and-hp", "both-mixers", "speaker-sets", "direct"])
    func recordedRestoreMatchesUnit(scenario: String) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "record-" + scenario, identity: 0xF2A0_0069,
                                               routeMixer1ToLine12: false)
        if scenario == "both-mixers" { state.secondaryBoardType = .analogAD16 }
        let cache = state.peripheralRoutingCache(direction: "output")
        switch scenario {
        case "both-mixers":
            cache.save([8: Set([0]), 9: Set([1]), 2: Set([2])])
            state.mixerPreferences.set(3, forKey: "mixerSoftwareReturnSource_1")
            state.mixerPreferences.set(-20.0, forKey: "mixerSWReturnLeftLevel_0")
        case "speaker-sets":
            cache.save([8: Set([0, 1])])
            usb.settingsStore.record(.uint32(SpeakerOutputLogic.twoSpeakerSets),
                                     for: PropertyAddress(selector: .speakerOutputMode))
        case "direct": cache.save([3: Set([0])])
        default: cache.save([8: Set([0])])
        }
        var input = InputChannelState()
        input.trim = -1
        input.softLimit = 1
        state.channelStateStore.save(Array(repeating: input, count: 3), for: ChannelStateStore.inputKey)
        state.channelStateStore.save(Array(repeating: OutputChannelState(trim: -1), count: 4),
                                    for: ChannelStateStore.outputKey)
        usb.settingsStore.record(.uint32(1), for: PropertyAddress(selector: .activeSpeakerSet))
        usb.settingsStore.record(.bool(true), for: PropertyAddress(selector: .outputDim))
        usb.settingsStore.record(.bool(true), for: PropertyAddress(selector: .outputSumToMono))
        saveHeadphone1Source(0, usb)
        let register = SymphonyIOPropertyMapper.headphoneRegister
        let previous = try #require(register.request().data.first)
        _ = register.request(settingHP1: 0, settingHP2: 0)
        defer { _ = register.request(settingHP1: previous & 15, settingHP2: previous >> 4) }
        let protected = state.usbProtectedPairMask()
        var boot = RecordingUnit.helperDirectTable
        for dest in boot.routes.keys {
            let pair = dest >= 224 ? 16 + (dest - 224) / 2 : (dest - 32) / 2
            if protected & (1 << pair) != 0 { boot.routes[dest] = SymphonyIORoutingAddress.none }
        }
        if scenario == "direct" {
            unit.version = 12
            armHold(unit)
            await state.restoreUSBUnit(usb, helperMixer: 0)
            await state.usbPairPublication?.value
            #expect(unit.publications.last?.mask == protected)
            #expect(unit.planDigests.isEmpty)
            let recording = await state.recordedUSBRestorePlan(on: usb)
            #expect(recording == nil)
            return
        }
        boot.silencedPairs = protected
        unit.shadow = boot
        let plan = try #require(await state.recordedUSBRestorePlan(on: usb))
        #expect(unit.writes.isEmpty)
        #expect(plan.digest.count == 32)
        // C drives these exact recordings through the signed handler and production configure.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try String(contentsOf: repo.appendingPathComponent("Drivers/VolumeProxy/USBReplayPlans.fixture"),
                                 encoding: .utf8)
        let fields = try #require(fixture.split(separator: "\n").map { $0.split(separator: " ") }
            .first { $0.first == Substring(scenario) })
        #expect(UInt8(fields[1]) == state.primaryBoardType.rawValue)
        #expect(UInt8(fields[2]) == state.secondaryBoardType.rawValue)
        #expect(UInt32(fields[3], radix: 16) == protected)
        #expect(String(fields[4]) == plan.bytes.map { String(format: "%02x", $0) }.joined())
        let required: Set<UInt8> = [0x20,0x21,0x22,0x25,0xe7,0xe8,0xe9]
        #expect(required.isSubset(of: Set(plan.writes.map(\.request))))
        let replay = RecordingUnit()
        for w in plan.writes {
            try await replay.sendSetProperty(bRequest: w.request, wValue: w.value, wIndex: w.index, data: w.data)
        }
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(!state.usbRestoreOwed)

        struct Image: Equatable {
            var routes: [UInt8: UInt8]
            var registers: [[UInt16]: [UInt8]] = [:]
            mutating func apply(_ writes: [RecordingUnit.Write]) {
                for w in writes {
                    if w.request == SymphonyIOCommand.audioRouting.rawValue {
                        for i in stride(from: 0, to: w.data.count, by: 2) { routes[w.data[i]] = w.data[i + 1] }
                    } else {
                        registers[[UInt16(w.request), w.value, w.index]] = w.data
                    }
                }
            }
        }
        var restored = Image(routes: boot.routes), replayed = restored
        restored.apply(unit.writes)
        replayed.apply(replay.writes)
        #expect(replayed == restored)
        #expect(USBWriteLogChecker.violations(replay.writes, onUnit: boot.routes, strips: strips(state)).isEmpty)
    }

    @Test("A restore that needs the live unit or the software mute keeps its pair protection",
          arguments: ["mic-pre", "software-mute", "headphone-mute", "unknown-return", "input-reset", "output-reset", "panel-reset"])
    func planLeavesDependentPairsProtected(scenario: String) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "record-ineligible", identity: 0xF2A0_0072)
        saveHeadphone1Source(0, usb)
        switch scenario {
        case "mic-pre": state.secondaryBoardType = .micPre8
        case "software-mute":
            var strip = USBMixerRestorePlan.defaultStrip
            strip.isMuted = true
            MixerStateSnapshot.saveSoftwareReturn(strip, mixer: 0, preferences: state.mixerPreferences)
        case "headphone-mute": usb.recordSavedMonitorMute(.headphone1, muted: true)
        case "input-reset": RoutingMixerReset.setPending(.usbInputRouting)
        case "output-reset": RoutingMixerReset.setPending(.usbOutputRouting)
        case "panel-reset": FrontPanelResetMarker.set(.savedStateReset, for: 0xF2A0_0072)
        default: state.mixerPreferences.set(12, forKey: "mixerSoftwareReturnSource_0")
        }
        state.peripheralRoutingCache(direction: "output").save([8: Set([0])])
        #expect(await state.recordedUSBRestorePlan(on: usb) == nil)
        #expect(state.usbProtectedPairMask() == 0x10001)
        #expect(unit.writes.isEmpty)
    }

    @Test("Opening a second Maestro on the running unit leaves its audio routes alone")
    func reopensAfterAppRestore() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0086
        let (first, usb, unit) = try makeState(uid: "app-held", identity: identity)
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = true
        await first.restoreUSBUnit(usb, helperMixer: 0)
        await first.usbPairPublication?.value
        #expect(unit.writes.contains { $0.isMixerFedRoute })
        let before = unit.writes.count
        let (second, reopened, _) = try makeState(uid: "app-held", identity: identity, unit: unit)
        await second.restoreUSBUnit(reopened, helperMixer: 0)
        await second.usbPairPublication?.value
        #expect(unit.writes.count == before)
        #expect(unit.skipped?.1 == 7)
        #expect(second.usbMixerIsWritten(0) && second.usbMixerIsWritten(1))
        #expect(second.usbRestoredGeneration == second.unitAGeneration && !second.usbRestoreOwed)
    }

    @Test("A second Maestro skips the restore when the headphones follow a mixer-fed output",
          arguments: ["none", "hp1", "both"])
    func reopensWithHeadphonesOnMixer(headphones: String) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0090
        let (first, usb, unit) = try makeState(uid: "app-held-hp", identity: identity)
        if headphones != "none" { saveHeadphone1Source(0, usb) }
        if headphones == "both" { usb.settingsStore.record(.uint32(0), for: PropertyAddress(selector: .headphone2RoutingID)) }
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = true
        await first.restoreUSBUnit(usb, helperMixer: 0)
        await first.usbPairPublication?.value
        #expect(unit.heldReports.last == true)
        let before = unit.writes.count
        let (second, reopened, _) = try makeState(uid: "app-held-hp", identity: identity, unit: unit)
        if headphones != "none" { saveHeadphone1Source(0, reopened) }
        if headphones == "both" { reopened.settingsStore.record(.uint32(0), for: PropertyAddress(selector: .headphone2RoutingID)) }
        await second.restoreUSBUnit(reopened, helperMixer: 0)
        await second.usbPairPublication?.value
        #expect(unit.writes.count == before)
        #expect(unit.skipped?.1 == 7)
    }

    @Test("A restore that finds the unit already set reports the plan held, so the next launch skips")
    func warmRestoreReportsHeld() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0091
        let (first, usb, unit) = try makeState(uid: "warm-held", identity: identity)
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = true
        await first.restoreUSBUnit(usb, helperMixer: 0)
        await first.usbPairPublication?.value
        // The helper forgets it (an app write discarded the plan); the unit keeps every value.
        unit.shadow?.appliedPlanDigest = nil
        unit.shadow?.appliedPlanConfigure = nil
        let (second, warm, _) = try makeState(uid: "warm-held", identity: identity, unit: unit)
        await second.restoreUSBUnit(warm, helperMixer: 0)
        await second.usbPairPublication?.value
        #expect(unit.heldReports.last == true)
        let before = unit.writes.count
        let (third, reopened, _) = try makeState(uid: "warm-held", identity: identity, unit: unit)
        await third.restoreUSBUnit(reopened, helperMixer: 0)
        await third.usbPairPublication?.value
        #expect(unit.writes.count == before)
        #expect(unit.skipped?.1 == 7)
    }

    @Test("A write that echoes the restore while the plan is recorded does not stop the plan being confirmed")
    func echoWriteDuringRecordingStillReportsHeld() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0095
        let (first, usb, unit) = try makeState(uid: "echo-held", identity: identity)
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = true
        await first.restoreUSBUnit(usb, helperMixer: 0)
        await first.usbPairPublication?.value
        unit.shadow?.appliedPlanDigest = nil
        unit.shadow?.appliedPlanConfigure = nil
        let (second, warm, _) = try makeState(uid: "echo-held", identity: identity, unit: unit)
        // After the restore, as Maestro's routing sync does: write output 32's
        // route again with the source the restore gave it, while the plan is recorded.
        let source = try #require(unit.writes.last { write in
            write.request == SymphonyIOCommand.audioRouting.rawValue && write.data.first == 32
        }?.data[1])
        let reports = unit.heldReports.count
        await second.restoreUSBUnit(warm, helperMixer: 0)
        // The write reaches the unit before the status question is answered and
        // is acknowledged while the plan is being recorded.
        unit.onWrite = { write in
            if write.isOutputRoute { try? await Task.sleep(for: .milliseconds(300)) }
        }
        unit.beforeNextStatus = { [unit] in
            let sent = unit.writes.count
            Task { @MainActor in
                try? await warm.setProperty(PropertyAddress(selector: .routing, scope: .output, element: 32),
                                            value: .uint32(UInt32(source)))
            }
            for _ in 0..<2000 where unit.writes.count == sent { try? await Task.sleep(for: .milliseconds(1)) }
        }
        await second.usbPairPublication?.value
        #expect(unit.beforeNextStatus == nil)
        #expect(unit.heldReports.count > reports)
        #expect(unit.heldReports.last == true)
        let before = unit.writes.count
        let (third, reopened, _) = try makeState(uid: "echo-held", identity: identity, unit: unit)
        await third.restoreUSBUnit(reopened, helperMixer: 0)
        await third.usbPairPublication?.value
        #expect(unit.writes.count == before)
        #expect(unit.skipped?.1 == 7)
    }

    @Test("A launch that finds the analog channel settings on the unit still confirms the plan, so the next launch skips",
          arguments: [true, false])
    func warmAnalogSettingsConfirmPlan(headphonesSaved: Bool) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0093
        func launch(_ unit: RecordingUnit) throws -> (AppState, XPCDeviceConnection) {
            let (state, usb, _) = try makeState(uid: "warm-analog", identity: identity, analogIn: true, unit: unit)
            if headphonesSaved {
                saveHeadphone1Source(0, usb)
                usb.settingsStore.record(.uint32(0), for: PropertyAddress(selector: .headphone2RoutingID))
            }
            return (state, usb)
        }
        let unit = RecordingUnit()
        let (first, usb) = try launch(unit)
        first.channelStateStore.save(Array(repeating: InputChannelState(inputType: 1, trim: 0, digitalRefLevel: 4), count: 16),
                                     for: ChannelStateStore.inputKey)
        unit.holdsAnalogSettings = true
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = true
        await first.restoreUSBUnit(usb, helperMixer: 0)
        await first.usbPairPublication?.value
        #expect(unit.writes.contains { $0.request == 0x21 })
        // The helper forgets it (an app write discarded the plan); the unit keeps every value.
        unit.shadow?.appliedPlanDigest = nil
        unit.shadow?.appliedPlanConfigure = nil
        let typeWrites = unit.writes.filter { $0.request == 0x20 || $0.request == 0x21 }.count
        let (second, warm) = try launch(unit)
        await second.restoreUSBUnit(warm, helperMixer: 0)
        await second.usbPairPublication?.value
        // Found on the unit, not sent again.
        #expect(unit.writes.filter { $0.request == 0x20 || $0.request == 0x21 }.count < 2 * typeWrites)
        #expect(unit.heldReports.last == true)
        let before = unit.writes.count
        let (third, reopened) = try launch(unit)
        await third.restoreUSBUnit(reopened, helperMixer: 0)
        await third.usbPairPublication?.value
        #expect(unit.writes.count == before)
        #expect(unit.skipped?.1 == 7)
    }

    @Test("A headphone following the unit's source: the next launch skips, and a routing edit still re-points it")
    func followedHeadphoneSkipsAndTracksRouting() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0094
        let unit = RecordingUnit()
        // Both headphones on Line 1-2 in the unit, nothing saved on this Mac.
        // (A plan holds only mixer-fed or default direct routes, so a
        // headphone on a direct Line 3-4 is never in one, saved or not.)
        unit.headphoneAssignments = 0x00
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = true
        let (first, usb, _) = try makeState(uid: "followed-skip", identity: identity, unit: unit)
        await first.restoreUSBUnit(usb, helperMixer: 0)
        await first.usbPairPublication?.value
        #expect(unit.heldReports.last == true)
        // Headphone 1 follows Line 1-2, which Mixer 1 feeds.
        #expect(unit.writes.last { $0.isHeadphoneRoute && $0.data.first == 224 }?.data.last == 64)
        let before = unit.writes.count
        let (second, reopened, _) = try makeState(uid: "followed-skip", identity: identity, unit: unit)
        await second.restoreUSBUnit(reopened, helperMixer: 0)
        await second.usbPairPublication?.value
        #expect(unit.writes.count == before)
        #expect(unit.skipped?.1 == 7)
        // Line 1-2 now plays Input 1-2 directly: the following headphone goes with it.
        second.peripheralRoutingCache(direction: "output").save([0: Set([0])])
        let routes = second.cachedOutputRouteMap()
        #expect(await HeadphoneCrosspoint.reapplyAll(device: reopened, cachedRoutes: routes, state: second))
        let hp1 = unit.writes.dropFirst(before).last { $0.isHeadphoneRoute && $0.data.first == 224 }
        #expect(hp1 != nil && hp1?.data.last == routes[32])
    }

    @Test("A setting the checked read does not confirm is written; if that fails, the plan is not confirmed")
    func unconfirmedSettingKeepsRestoring() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0095
        let unit = RecordingUnit()
        let (first, usb, _) = try makeState(uid: "unconfirmed", identity: identity, analogIn: true, unit: unit)
        saveHeadphone1Source(0, usb)
        first.channelStateStore.save(Array(repeating: InputChannelState(inputType: 1, trim: 0, digitalRefLevel: 4), count: 16),
                                     for: ChannelStateStore.inputKey)
        unit.holdsAnalogSettings = true
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = true
        await first.restoreUSBUnit(usb, helperMixer: 0)
        await first.usbPairPublication?.value
        unit.shadow?.appliedPlanDigest = nil
        unit.shadow?.appliedPlanConfigure = nil
        // The plain type read says "Line" but the checked type question says no.
        unit.typeQuestionRefuses = true
        let (second, warm, _) = try makeState(uid: "unconfirmed", identity: identity, analogIn: true, unit: unit)
        saveHeadphone1Source(0, warm)
        let typeWrites = unit.writes.filter { $0.request == 0x20 }.count
        // Written after all; the unit refuses it.
        unit.shouldFail = { $0.request == 0x20 }
        await second.restoreUSBUnit(warm, helperMixer: 0)
        await second.usbPairPublication?.value
        unit.shouldFail = nil
        #expect(unit.writes.filter { $0.request == 0x20 }.count == typeWrites)
        #expect(unit.heldReports.last == false)
        // Once a type write lands, it counts.
        let (third, again, _) = try makeState(uid: "unconfirmed", identity: identity, analogIn: true, unit: unit)
        saveHeadphone1Source(0, again)
        await third.restoreUSBUnit(again, helperMixer: 0)
        await third.usbPairPublication?.value
        #expect(unit.writes.filter { $0.request == 0x20 }.count > typeWrites)
        #expect(unit.heldReports.last == true)
    }

    @Test("The plan is checked again when a write was in flight as it was recorded, or finished since; not after a failure")
    func planWritesMovedCases() {
        // In flight when recorded, finished by the check (the case seen on the unit).
        #expect(XPCDeviceConnection.planWritesMoved(recorded: nil, settledNow: 12, failed: false))
        // Still in flight at the check.
        #expect(XPCDeviceConnection.planWritesMoved(recorded: nil, settledNow: nil, failed: false))
        // Settled when recorded, another write landed since.
        #expect(XPCDeviceConnection.planWritesMoved(recorded: 10, settledNow: 12, failed: false))
        // Nothing moved.
        #expect(!XPCDeviceConnection.planWritesMoved(recorded: 12, settledNow: 12, failed: false))
        // A failed write is not waited for.
        #expect(!XPCDeviceConnection.planWritesMoved(recorded: nil, settledNow: nil, failed: true))
    }

    @Test("Quitting right after a routing edit still leaves a confirmed plan, so the next launch skips")
    func quitRightAfterEditPublishesPlan() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0097
        let (state, usb, unit) = try makeState(uid: "quit-edit", identity: identity)
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = true
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.heldReports.last == true)
        // Change a route; the helper drops the plan, and its publication waits for the debounce.
        state.peripheralRoutingCache(direction: "output").save([9: Set([0])])
        _ = try await state.writeOutputRoutePair(destLeft: 32, srcLeft: 96, device: usb)
        state.usbSavedPlanChanged()
        for _ in 0..<200 where !state.usbPlanPublishPendingForQuit { try await Task.sleep(for: .milliseconds(1)) }
        #expect(state.usbPlanPublishPendingForQuit)
        #expect(unit.shadow?.appliedPlanDigest == nil)
        let reports = unit.heldReports.count
        // Quit now, well inside the debounce.
        await state.flushPendingUSBPlanForQuit()
        #expect(unit.shadow?.appliedPlanDigest != nil)
        #expect(unit.heldReports.count > reports)
        #expect(unit.heldReports.last == true)
        let before = unit.writes.count
        let (next, reopened, _) = try makeState(uid: "quit-edit", identity: identity, routeMixer1ToLine12: false, unit: unit)
        await next.restoreUSBUnit(reopened, helperMixer: 0)
        await next.usbPairPublication?.value
        #expect(unit.writes.count == before)
        #expect(unit.skipped?.1 == 7)
    }

    @Test("Only acknowledged edits on the restored configure may attest to the saved plan",
          arguments: ["fader", "route", "failed", "timeout", "pending", "failed-fader", "suspended", "owed", "older", "reconfigured", "saved-only"])
    func publishAfterAppEdit(scenario: String) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0087
        let (state, usb, unit) = try makeState(uid: "app-edit", identity: identity)
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        unit.shadow?.supportsUnitHoldsPlan = scenario != "older"
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.heldReports.last == (scenario != "older"))
        let route = PropertyAddress(selector: .routing, scope: .output, element: 32)
        if scenario == "failed" {
            unit.shouldFail = { $0.isOutputRoute }
            await #expect(throws: DeviceConnectionError.self) { try await usb.setProperty(route, value: .uint32(64)) }
            unit.shouldFail = nil
        }
        if scenario == "timeout" {
            unit.onWrite = { _ in throw USBTransportError.timeout }
            await #expect(throws: USBTransportError.timeout) { try await usb.setProperty(route, value: .uint32(64)) }
            unit.onWrite = nil
        }
        if ["pending", "failed-fader", "fader"].contains(scenario) {
            let edited = scenario == "fader"
            usb.sendMixerParam(usbCmd: 0xb0, mixer: 1, channel: 33, value: edited ? 24 : 48)
            if edited { state.mixerPreferences.set(-24, forKey: "mixerMasterLevel_0") }
            if scenario != "pending" { unit.mixerReply?(scenario == "fader") }
        } else if scenario == "route" {
            state.peripheralRoutingCache(direction: "output").save([9: Set([0])])
            _ = try await state.writeOutputRoutePair(destLeft: 32, srcLeft: 96, device: usb)
        } else if scenario == "suspended" {
            usb.hardwareWriteGate?.holdForValidation()
            usb.sendMixerParam(usbCmd: 0xb0, mixer: 1, channel: 33, value: 48)
            usb.hardwareWriteGate?.openAfterValidation()
        } else if scenario == "saved-only" {
            state.mixerPreferences.set(-24, forKey: "mixerMasterLevel_0")
        } else if scenario != "owed" {
            try await usb.setProperty(route, value: .uint32(64))
        }
        if scenario == "owed" { state.usbRestoreOwed = true }
        if scenario == "reconfigured" { unit.shadow?.configures = 8 }
        // A fresh app opening before the next publication has no applied digest.
        if ["route", "fader"].contains(scenario) {
            let (early, peer, endpoint) = try makeState(uid: "app-edit", identity: identity, routeMixer1ToLine12: false)
            endpoint.version = 13
            endpoint.shadow = await unit.writeShadow()
            await early.restoreUSBUnit(peer, helperMixer: 0)
            await early.usbPairPublication?.value
            #expect(endpoint.skipped == nil && endpoint.writes.contains { $0.isMixerFedRoute })
        }
        let prior = unit.heldReports.count
        state.publishUSBProtectedPairs(on: usb)
        await state.usbPairPublication?.value
        let held = scenario == "route" || scenario == "fader"
        if scenario == "owed" { #expect(!unit.heldReports.dropFirst(prior).contains(true)) }
        else { #expect(unit.heldReports.dropFirst(prior).last == held) }
        let count = unit.writes.count
        let (next, reopened, _) = try makeState(uid: "app-edit", identity: identity, routeMixer1ToLine12: false, unit: unit)
        await next.restoreUSBUnit(reopened, helperMixer: 0)
        await next.usbPairPublication?.value
        #expect((unit.writes.count == count) == held)
        #expect((unit.skipped != nil) == held)
        if scenario == "pending" { unit.mixerReply?(true) }
    }

    @Test("A property awaiting its reply cannot attest until the reply arrives")
    func publishDuringPropertyWrite() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0089
        let (state, usb, unit) = try makeState(uid: "pending-route", identity: identity)
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 2, headphoneUnitIdentity: identity, helperInstance: 4)
        unit.shadow?.supportsUnitHoldsPlan = true
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.heldReports.last == true)
        unit.onWrite = { @MainActor _ in
            let before = unit.heldReports.count
            state.publishUSBProtectedPairs(on: usb)
            await state.usbPairPublication?.value
            #expect(unit.heldReports.dropFirst(before).last == false)
        }
        try await usb.setProperty(PropertyAddress(selector: .routing, scope: .output, element: 32), value: .uint32(64))
        unit.onWrite = nil
        state.publishUSBProtectedPairs(on: usb)
        await state.usbPairPublication?.value
        #expect(unit.heldReports.last == true)
    }

    @Test("A failed settings write remains unconfirmed until a later full restore")
    func failedSettingRequiresFullRestore() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0088
        let (state, usb, unit) = try makeState(uid: "failed-setting", identity: identity)
        unit.version = 13
        unit.shadow = USBWriteShadow(configures: 3, headphoneUnitIdentity: identity, helperInstance: 1)
        unit.shadow?.supportsUnitHoldsPlan = true
        unit.shouldFail = { $0.isSpeakerMode }
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.heldReports.last == false)
        unit.shouldFail = nil
        await state.restoreUSBUnit(usb, helperMixer: 0, owedOnly: true)
        await state.usbPairPublication?.value
        #expect(unit.heldReports.last == false)
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.heldReports.last == true)
    }

    @Test("Only an exact plan applied in this configure skips the hardware restore",
          arguments: ["equal", "changed", "prior-configure", "restart", "older", "absent", "interrupted-mixer", "interrupted-routes"])
    func opensAfterRecordedRestore(scenario: String) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xF2A0_0070
        let (state, usb, unit) = try makeState(uid: "recorded-open", identity: identity)
        saveHeadphone1Source(0, usb)
        unit.version = scenario == "older" ? 11 : 12
        let plan = try #require(await state.recordedUSBRestorePlan(on: usb))
        var shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        shadow.appliedPlanDigest = scenario == "absent" ? nil : plan.digest
        shadow.appliedPlanConfigure = scenario == "prior-configure" ? 6 : 7
        shadow.appliedPlanCards = [state.primaryBoardType.rawValue, state.secondaryBoardType.rawValue]
        if scenario.hasPrefix("interrupted") {
            shadow.appliedPlanConfigure = nil
            shadow.appliedPlanDigest = nil
            shadow.silencedPairs = state.usbProtectedPairMask()
            shadow.routes = RecordingUnit.helperDirectTable.routes
            for destination: UInt8 in [32, 33, 224, 225] { shadow.routes[destination] = 0xec }
            if scenario == "interrupted-routes" {
                shadow.routes[32] = 64
                shadow.routes[33] = 65
                shadow.routes[224] = nil // failed OUT, actual register unknown
            }
        }
        unit.shadow = shadow
        if scenario == "changed" { state.mixerPreferences.set(-24, forKey: "mixerMasterLevel_0") }
        if scenario == "restart" { state.usbRestoredHelperEpoch = usb.helperEpoch &+ 1 }
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(!state.usbRestoreOwed)
        #expect(state.usbMixerIsWritten(0) && state.usbMixerIsWritten(1))
        #expect(state.usbRestoredGeneration == state.unitAGeneration)
        #expect(state.usbRestoredHelperConfigures == 7)
        if scenario == "equal" {
            #expect(unit.skipped?.0 == plan.digest && unit.skipped?.1 == 7)
            #expect(unit.writes.isEmpty)
        } else {
            #expect(unit.writes.contains { $0.isMixerFedHeadphone })
            #expect(unit.writes.contains { $0.request == 0xb0 && $0.index == 32 })
            let trace = unit.writes
            let (control, originalUSB, original) = try makeState(uid: "recorded-open", identity: identity)
            saveHeadphone1Source(0, originalUSB)
            original.version = 8
            original.shadow = shadow
            await control.restoreUSBUnit(originalUSB, helperMixer: 0)
            #expect(trace == original.writes)
            if scenario.hasPrefix("interrupted") {
                #expect(USBWriteLogChecker.violations(trace, onUnit: shadow.routes, strips: strips(state)).isEmpty)
                #expect(unit.skipped == nil)
            }
        }
    }

    @Test("Opening during deferred replay waits before enrolling or sending writes", arguments: ["pending","running","edit"])
    func waitsBeforeEnrolling(stateName: String) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xf2a00085
        let (state, usb, unit) = try makeState(uid: "waiting", identity: identity)
        unit.version = 12
        let plan = try #require(await state.recordedUSBRestorePlan(on: usb))
        var report = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        report.replayState = stateName == "edit" ? "running" : stateName
        report.replayRemainingMs = 300
        unit.shadow = report
        let opening = Task { await state.restoreUSBUnit(usb, helperMixer: 0) }
        try await Task.sleep(for: .milliseconds(120))
        #expect(!unit.helperEvents.contains("hold true") && unit.writes.isEmpty)
        if stateName == "edit" {
            var editor = MixerEditorState(appState: state, selectedMixer: 0)
            editor.masterLevel = -45
            editor.save(appState: state, selectedMixer: 0)
            #expect(unit.discards.last == identity)
            report.replayState = "stopped"
            unit.shadow = report
            await opening.value
            #expect(unit.skipped == nil && unit.writes.contains { $0.request == 0xb0 && $0.index == 32 })
            return
        }
        report.replayState = "applied"
        report.appliedPlanDigest = plan.digest
        report.appliedPlanCards = [3,0]
        report.appliedPlanConfigure = 7
        unit.shadow = report
        await opening.value
        #expect(unit.skipped?.0 == plan.digest && unit.writes.isEmpty)
    }

    @Test("A completed final Software Return write schedules another publication", arguments: [false, true])
    func publishesAfterFinalReturnWrite(fails: Bool) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "final-return", identity: 0xf2a00086)
        armHold(unit)
        unit.version = 12
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        if fails {
            let count = unit.planDigests.count
            unit.shouldFail = { $0.request == 0xb0 && $0.index == 32 }
            let address = PropertyAddress(selector: .mixerChannelLevel, element: (1 << 16) | UInt32(USBMixerStrip.softwareReturn))
            await #expect(throws: DeviceConnectionError.self) { try await usb.setProperty(address, value: .float64(-19)) }
            try await Task.sleep(for: .milliseconds(2250))
            await state.usbPairPublication?.value
            #expect(unit.planDigests.count == count + 1)
            return
        }
        let gate = AsyncStream<Void>.makeStream()
        let entered = AsyncStream<Void>.makeStream()
        unit.onWrite = { _ in
            entered.continuation.finish()
            for await _ in gate.stream {}
        }
        let address = PropertyAddress(selector: .mixerChannelLevel, element: (1 << 16) | UInt32(USBMixerStrip.softwareReturn))
        let final = Task { try await usb.setProperty(address, value: .float64(-19)) }
        for await _ in entered.stream {}
        state.publishUSBProtectedPairs(on: usb)
        await state.usbPairPublication?.value
        let prior = unit.planDigests.count
        gate.continuation.finish()
        try await final.value
        #expect(unit.writes.last?.request == 0xb0 && unit.writes.last?.index == 32)
        try await Task.sleep(for: .milliseconds(2250))
        await state.usbPairPublication?.value
        #expect(unit.planDigests.count == prior+1)
    }

    @Test("Mixer edits on ThunderBridge and offline invalidate the preference owner's plan", arguments: [true,false])
    func invalidatesPreferenceOwner(onCard: Bool) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let a: UInt64 = 0xf2a00087, b: UInt64 = 0xf2a00088
        let (state, usb, unit) = try makeState(uid: "last-device", identity: b)
        armHold(unit)
        unit.version = 12
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        state.device = nil
        if onCard {
            state.device = ThunderboltDeviceConnection(identifier: usb.identifier, audioDeviceID: 0, driver: FakeThunderboltDriver())
            state.transportType = .thunderbolt
            state.unitAIdentity = a
            state.unitAIdentityState = .known(a)
            var input = InputChannelState()
            input.inputType = AnalogInputLevel.mic.rawValue
            state.channelStateStore.save([input], for: ChannelStateStore.inputKey)
            let before = unit.discards.count
            await state.applyFrontPanelChange(.micPreGain(channel: 0, 34, settled: true), isUserChange: false)
            let saved: [InputChannelState]? = state.channelStateStore.load(ChannelStateStore.inputKey)
            #expect(saved?.first?.gain == 34)
            #expect(unit.discards.count > before && unit.discards.last == a)

        } else {
            state.connectionMode = .disconnected
            let base = ChannelStateStore.mixerKey(0)
            let layoutKey = state.channelStateStore.key(base)
            UserDefaults.standard.set("unit:v3:f2a00087:3-0", forKey: layoutKey + ".migratedTo")
            UserDefaults.standard.set("unit:v3:f2a00087:3-0", forKey: "mixerWideState.migratedTo")
        }
        var editor = MixerEditorState(appState: state, selectedMixer: 0)
        editor.masterLevel = -35
        editor.save(appState: state, selectedMixer: 0)
        #expect(unit.discards.last == a)
        #expect(USBPlanRow(identity: a, card0: 3, card1: 4).isDirty)
    }

    @Test("The first routing and selector edits after a cold skip preserve headphone follow and its sibling")
    func firstEditAfterSkip() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xf2a00077
        let (state, usb, unit) = try makeState(uid: "cold-skip", identity: identity)
        unit.version = 12
        // Identity-scoped settings can arrive after the connection's initializer.
        usb.settingsStore.record(.uint32(2), for: PropertyAddress(selector: .peakHoldMode))
        usb.settingsStore.record(.uint32(3), for: PropertyAddress(selector: .oversHoldMode))
        usb.settingsStore.record(.string("Studio"), for: PropertyAddress(selector: .prefix))
        saveHeadphone1Source(0, usb)
        state.peripheralRoutingCache(direction: "output").save([8: Set([0,3])])
        usb.settingsStore.record(.uint32(3), for: PropertyAddress(selector: .headphone2RoutingID))
        let register = SymphonyIOPropertyMapper.headphoneRegister
        let previous = try #require(register.request().data.first)
        defer { _ = register.request(settingHP1: previous & 15, settingHP2: previous >> 4) }
        _ = register.request(settingHP1: 0, settingHP2: 0)
        let plan = try #require(await state.recordedUSBRestorePlan(on: usb))
        var shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        shadow.appliedPlanDigest = plan.digest
        shadow.appliedPlanConfigure = 7
        shadow.appliedPlanCards = [3, 0]
        unit.shadow = shadow
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(unit.skipped?.0 == plan.digest && unit.writes.isEmpty)
        #expect(usb.cachedMeterHoldModes() == (2, 3))
        let prefix = try await usb.getProperty(PropertyAddress(selector: .prefix))
        #expect(prefix.asString == "Studio")
        state.peripheralRoutingCache(direction: "output").save([3: Set([0])])
        _ = try await state.writeOutputRoutePair(destLeft: 32, srcLeft: 198, device: usb)
        await HeadphoneCrosspoint.reapplyAll(device: usb, cachedRoutes: state.cachedOutputRouteMap(), state: state)
        #expect(unit.writes.contains { $0.isHeadphoneRoute && $0.data == [224,198] })
        #expect(unit.writes.contains { $0.isHeadphoneRoute && $0.data == [225,199] })
        try await usb.setProperty(PropertyAddress(selector: .headphone1RoutingID), value: .uint32(2))
        #expect(unit.writes.last { $0.request == 0x54 }?.data == [0x32])
    }

    /// A Mac with no Output Source saved follows the unit's selectors, as the
    /// original did (tester, 0.9.54: silent headphones until reselected).
    @Test("With nothing saved on this Mac, the headphones follow the unit's Output Source",
          arguments: [(UInt8(0x10), true), (UInt8(0xFF), false), (nil, false)])
    func headphonesFollowUnitSelector(register byte: UInt8?, adopted: Bool) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "hp-follow-\(byte.map { String($0) } ?? "none")",
                                               identity: 0xF2A0_0091)
        let register = SymphonyIOPropertyMapper.headphoneRegister
        let previous = try #require(register.request().data.first)
        defer { _ = register.request(settingHP1: previous & 15, settingHP2: previous >> 4) }
        unit.headphoneAssignments = byte
        await state.restoreUSBUnit(usb, helperMixer: 0)
        let hp1 = usb.settingsStore.value(for: PropertyAddress(selector: .headphone1RoutingID))?.asUInt32
        let hp2 = usb.settingsStore.value(for: PropertyAddress(selector: .headphone2RoutingID))?.asUInt32
        let last224 = unit.writes.last { $0.isHeadphoneRoute && $0.data.first == 224 }?.data
        let last226 = unit.writes.last { $0.isHeadphoneRoute && $0.data.first == 226 }?.data
        // Followed for this connection, never saved as this Mac's choice.
        #expect(hp1 == nil && hp2 == nil)
        if adopted {
            // Headphone 1 on Line 1-2 (Mixer 1 here), headphone 2 on Line 3-4.
            #expect(state.usbHeadphoneSourceID(.headphone1, device: usb) == 0)
            #expect(state.usbHeadphoneSourceID(.headphone2, device: usb) == 1)
            #expect(last224 == [224, 64])
            #expect(last226.map { $0[1] } != SymphonyIORoutingAddress.p2pBase)
            #expect(!unit.writes.contains { $0.request == 0x54 })
            // Choosing headphone 1 keeps headphone 2 on the unit's Line 3-4.
            try await usb.setProperty(PropertyAddress(selector: .headphone1RoutingID), value: .uint32(2))
            #expect(unit.writes.last { $0.request == 0x54 }?.data == [0x12])
        } else {
            #expect(!unit.writes.contains { $0.isMixerFedHeadphone })
        }
    }

    @Test("A headphone source saved on this Mac wins over the unit's")
    func savedHeadphoneSourceWins() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "hp-saved-wins", identity: 0xF2A0_0092)
        let register = SymphonyIOPropertyMapper.headphoneRegister
        let previous = try #require(register.request().data.first)
        defer { _ = register.request(settingHP1: previous & 15, settingHP2: previous >> 4) }
        saveHeadphone1Source(1, usb)
        unit.headphoneAssignments = 0x10
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(state.usbHeadphoneSourceID(.headphone1, device: usb) == 1)
        #expect(state.usbHeadphoneSourceID(.headphone2, device: usb) == 1)
        // Headphone 1 follows Line 3-4 (helper direct, not Mixer 1).
        #expect(unit.writes.last { $0.isHeadphoneRoute && $0.data.first == 224 }?.data.last != 64)
    }

    @Test("Skipping a recording without a selector write preserves the live selector cache")
    func skipWithoutHeadphoneAssignments() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xf2a00083
        let (state, usb, unit) = try makeState(uid: "skip-no-selector", identity: identity)
        unit.version = 12
        let register = SymphonyIOPropertyMapper.headphoneRegister
        let previous = try #require(register.request().data.first)
        defer { _ = register.request(settingHP1: previous & 15, settingHP2: previous >> 4) }
        _ = register.request(settingHP1: 0, settingHP2: 7)
        let plan = try #require(await state.recordedUSBRestorePlan(on: usb))
        #expect(!plan.writes.contains { $0.request == 0x54 })
        var shadow = USBWriteShadow(configures: 7, headphoneUnitIdentity: identity, helperInstance: 72)
        shadow.appliedPlanDigest = plan.digest
        shadow.appliedPlanConfigure = 7
        shadow.appliedPlanCards = [3, 0]
        unit.shadow = shadow
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(unit.skipped?.0 == plan.digest && unit.writes.isEmpty)
        try await usb.setProperty(PropertyAddress(selector: .headphone1RoutingID), value: .uint32(2))
        #expect(unit.writes.last { $0.request == 0x54 }?.data == [0x72])
    }

    @Test("A stale base is recorded again and structural refusal falls back to mask only",
          arguments: [true, false])
    func handlesPublicationReply(stale: Bool) async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "plan-reply", identity: 0xf2a00080)
        armHold(unit)
        unit.version = 12
        unit.refuseOnceAsStale = stale
        unit.refuseRecording = !stale
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.planDigests.count == (stale ? 2 : 1))
        #expect(unit.bases == (stale ? [37,38] : [37]))
        #expect(unit.publications.last?.mask == state.usbProtectedPairMask())
        #expect(state.usbPairLastFailure == nil && state.usbPlanRetryAfter == nil)
        if !stale {
            state.publishUSBProtectedPairs(on: usb)
            await state.usbPairPublication?.value
            #expect(unit.planDigests.count == 1)
        }
    }

    @Test("Launch retries an offline dirty unit before discovering hardware")
    func launchRetriesDirtyPlan() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xf2a00092
        let (_, peer, helper) = try makeState(uid: "launch-dirty", identity: identity)
        let row = USBPlanRow(identity: identity, card0: 3, card1: 0)
        _ = row.markDirty()
        for _ in 0..<2 {
            let fresh = AppState()
            fresh.lastUSBPlanConnection = peer
            fresh.launchDiscoveryPending = true
            let before = helper.discards.count
            fresh.launchDiscoveryOperation = {
                #expect(Array(helper.discards.dropFirst(before)) == [identity])
                return []
            }
            await fresh.completeLaunchDiscovery()
            #expect(row.isDirty)
        }

        let fresh = AppState()
        let beforeConnect = helper.discards.count
        fresh.device = peer
        #expect(Array(helper.discards.dropFirst(beforeConnect)) == [identity])

        let delegate = MaestroAppDelegate()
        delegate.appState = fresh
        helper.discardReplyDelay = .seconds(2)
        let beforeQuit = helper.discards.count
        let start = ContinuousClock.now
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(start.duration(to: .now) < .milliseconds(600))
        #expect(Array(helper.discards.dropFirst(beforeQuit)) == [identity])
        row.clearDirty(ifMatching: row.dirtyStamp)
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(helper.discards.count == beforeQuit + 1)
    }

    @Test("An offline save discards its own row and prevents a fresh app from skipping")
    func offlineEditPreventsSkip() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xf2a00081
        let (state, usb, unit) = try makeState(uid: "offline-edit", identity: identity)
        armHold(unit)
        unit.version = 12
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        state.device = nil
        state.connectionMode = .disconnected
        state.transportType = nil
        unit.loseDiscardReply = true
        UserDefaults.standard.removeObject(forKey: "mixerWideState.migratedTo")
        state.markSetupEdited(.mixer)
        #expect(unit.discards.last == 0)
        let firstAttempt = unit.discards.count
        unit.loseDiscardReply = false
        let deadline = ContinuousClock.now + .seconds(4)
        while unit.discards.count == firstAttempt && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(unit.discards.count > firstAttempt)
        let (fresh, next, helper) = try makeState(uid: "offline-edit", identity: identity)
        helper.version = 12
        let plan = try #require(await fresh.recordedUSBRestorePlan(on: next))
        var report = USBWriteShadow(configures: 2, headphoneUnitIdentity: identity, helperInstance: 9)
        report.appliedPlanCards = [3,0]
        report.appliedPlanConfigure = 2
        report.appliedPlanDigest = plan.digest // lost offline discard
        helper.shadow = report
        await fresh.restoreUSBUnit(next, helperMixer: 0)
        await fresh.usbPairPublication?.value
        #expect(fresh.currentUSBPlanRow?.isDirty == false)
        #expect(helper.discards.first == identity || helper.discards.first == 0)
        #expect(helper.skipped == nil && helper.writes.contains { $0.request == 0xb0 })
    }

    @Test("An edit to a previously enrolled unit survives an unanswered helper version probe")
    func editWhileHelperVersionUnknown() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let identity: UInt64 = 0xf2a00082
        let (state, usb, unit) = try makeState(uid: "version-lost", identity: identity)
        unit.version = 12
        armHold(unit)
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.planDigests.count == 1)

        let (fresh, _, nextUnit) = try makeState(uid: "version-lost", identity: identity)
        fresh.usbHelperVersion = 0
        fresh.usbHelperVersionKnown = false
        var editor = MixerEditorState(appState: fresh, selectedMixer: 0)
        editor.masterLevel = -35
        editor.save(appState: fresh, selectedMixer: 0)
        #expect(nextUnit.writes.isEmpty)
        #expect(nextUnit.discards.last == identity)
        #expect(fresh.currentUSBPlanRow?.isDirty == true)
    }

    @Test("A successful restore and saved edits publish the new plan independently of hardware writes")
    func publishesRecordedEdits() async throws {
        var control: [RecordingUnit.Write]?
        for version in [8, 12] {
            for refuses in [false, true] {
                let reset = restoringDefaults()
                defer { reset() }
                let (state, usb, unit) = try makeState(uid: "plan-edit", identity: 0xF2A0_0071)
                unit.version = UInt64(version)
                unit.refusesProtection = refuses
                armHold(unit)
                await state.restoreUSBUnit(usb, helperMixer: 0)
                await state.usbPairPublication?.value
                #expect(!state.usbRestoreOwed)
                let start = unit.writes.count
                var editor = MixerEditorState(appState: state, selectedMixer: 0)
                editor.masterLevel = -24
                editor.save(appState: state, selectedMixer: 0)
                await Task.yield()
                await state.usbPlanDebounce?.value
                await state.usbPairPublication?.value
                let edit = state.usbPairEditCompletion()
                state.peripheralRoutingCache(direction: "output").save([9: Set([0])])
                _ = try await state.writeOutputRoutePair(destLeft: 32, srcLeft: 96, device: usb)
                edit?()
                await Task.yield()
                await state.usbPlanDebounce?.value
                await state.usbPairPublication?.value
                #expect(unit.writes.count == start + 2)
                #expect(unit.planDigests.count == (version == 8 ? 0 : 3))
                #expect(Set(unit.planDigests).count == unit.planDigests.count)
                if let control { #expect(control == unit.writes) } else { control = unit.writes }
            }
        }
    }

    @Test("A monitor mute invalidates the plan before saving and publishes mask-only")
    func headphoneMuteEditsPlan() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "plan-mute-edit", identity: 0xF2A0_0076)
        unit.version = 12
        armHold(unit)
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        let before = unit.discards.count
        state.recordMonitorMuteWritten(.headphone1, muted: true)
        #expect(unit.discards.count > before && usb.savedMonitorMute(.headphone1) == true)
        await Task.yield()
        await state.usbPlanDebounce?.value
        await state.usbPairPublication?.value
        #expect(unit.planDigests.count == 1)
        #expect(unit.publications.count == 2 && unit.publications.last?.mask == state.usbProtectedPairMask())
    }

    @Test("A failed plan save retries on the restore backoff without touching the unit")
    func retriesPlanPublication() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "plan-retry", identity: 0xF2A00075)
        unit.version = 12
        armHold(unit)
        unit.refusesProtection = true
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        let writes = unit.writes
        #expect(state.usbPlanRetryAfter.map { $0 > Date() } == true)
        state.serviceUSBRestore(usb)
        await state.usbPairPublication?.value
        #expect(unit.planDigests.count == 1)
        state.usbPlanRetryAfter = .distantPast
        state.serviceUSBRestore(usb)
        await state.usbPairPublication?.value
        #expect(unit.planDigests.count == 2 && unit.writes == writes)
        unit.refusesProtection = false
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.planDigests.count == 3 && Set(unit.planDigests).count == 1)
        #expect(state.usbPlanRetryAfter == nil && state.usbPairLastFailure == nil)
    }

    @Test("USB restores and routing edits match the 0.9.43 recordings", arguments: [UInt64(6), 8, 10, 11, 12])
    func shippingUSBRouteScenarios(version: UInt64) async throws {
        // 0x54 packs both headphone selectors. Scope the recording to a
        // fresh register image, and put the previous test's nibbles back.
        let register = SymphonyIOPropertyMapper.headphoneRegister
        let previous = try #require(register.request().data.first)
        _ = register.request(settingHP1: 0, settingHP2: 0)
        defer { _ = register.request(settingHP1: previous & 15, settingHP2: previous >> 4) }
        var trace = ""
        func record(_ name: String, _ writes: ArraySlice<RecordingUnit.Write>) {
            trace += "[\(name)]\n"
            for w in writes {
                trace += ([String(w.request), String(w.value), String(w.index)] + w.data.map(String.init))
                    .joined(separator: " ") + "\n"
            }
        }
        for scenario in ["slot2-mix2", "speaker-sets", "saved-direct"] {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "oracle-" + scenario, identity: 0xF2A0_0059,
                                                   routeMixer1ToLine12: false)
            armHold(unit)
            unit.version = version
            if scenario == "slot2-mix2" { state.secondaryBoardType = .analogADDA16 }
            let cache = state.peripheralRoutingCache(direction: "output")
            switch scenario {
            case "slot2-mix2":
                let col = try #require(state.cardLayout.outputRoutingColumns.firstIndex { $0.routingByte == 48 })
                cache.save([9: Set([col])])
                saveHeadphone1Source(0, usb)
                usb.settingsStore.record(.uint32(8), for: PropertyAddress(selector: .headphone2RoutingID))
            case "speaker-sets":
                cache.save([8: Set([0, 1])])
                usb.settingsStore.record(.uint32(SpeakerOutputLogic.twoSpeakerSets),
                                         for: PropertyAddress(selector: .speakerOutputMode))
            default:
                cache.save([3: Set([0])])
            }
            await state.restoreUSBUnit(usb, helperMixer: 0)
            #expect(!state.usbRestoreOwed)
            record(scenario, unit.writes[...])
            switch scenario {
            case "slot2-mix2":
                #expect(unit.writes.contains { $0.isOutputRoute && $0.data == [48, 96] })
                #expect(unit.writes.contains { $0.isHeadphoneRoute && $0.data == [226, 96] })
                let start = unit.writes.count
                var routes = cache.loadMulti() ?? [:]
                routes[9, default: []].insert(0)
                cache.save(routes)
                state.outputRoutingSaved()
                _ = try await state.writeOutputRoutePair(destLeft: 32, srcLeft: 96, device: usb)
                await HeadphoneCrosspoint.reapplyAll(device: usb, cachedRoutes: state.cachedOutputRouteMap(),
                                                     state: state)
                record("mix2-edit", unit.writes[start...])
            case "speaker-sets":
                let start = unit.writes.count
                await state.applySpeakerSetRouting(from: SpeakerOutputLogic.twoSpeakerSets,
                                                  to: SpeakerOutputLogic.stereo, device: usb)
                record("speaker-edit", unit.writes[start...])
            default:
                #expect(unit.writes.contains { $0.isOutputRoute && $0.data == [32, 198] })
            }
        }
        let url = try #require(Bundle.module.url(forResource: "USBRouteScenarios-v6", withExtension: "trace"))
        #expect(trace == (try String(contentsOf: url, encoding: .utf8)))
    }

    @Test("A helper-silenced pair recovers its implicit, saved direct or mixer route")
    func restoreSilencedPairs() async throws {
        let oracle = try String(contentsOf: #require(Bundle.module.url(forResource: "USBRestore-v6",
                                                                        withExtension: "trace")), encoding: .utf8)
        for row in [-1, 0, 8] {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "usb7-shadow", identity: 0xF2A0_0055,
                                                   routeMixer1ToLine12: false)
            RoutingMixerReset.clearPending(.usbOutputRouting)
            if row >= 0 { state.peripheralRoutingCache(direction: "output").save([row: Set([0])]) }
            unit.version = 7
            armHold(unit)
            unit.shadow?.silencedPairs = 0x10001
            unit.shadow?.routes = [32: 236, 33: 236, 224: 236, 225: 236]
            if row == 8 { saveHeadphone1Source(0, usb) }
            await state.restoreUSBUnit(usb, helperMixer: 0)
            await state.usbPairPublication?.value
            #expect(!state.usbRestoreOwed)
            if row == 8 {
                let elided = Set(["49 0 0 32 236", "49 0 0 33 236", "49 0 0 224 236", "49 0 0 225 236"])
                let expected = oracle.components(separatedBy: .newlines).filter { !$0.isEmpty && !elided.contains($0) }
                let actual = unit.writes.map { w in
                    ([String(w.request), String(w.value), String(w.index)] + w.data.map(String.init)).joined(separator: " ")
                }
                #expect(actual == expected)
                #expect(unit.writes.suffix(4).map(\.data) == [[32,64], [33,65], [224,64], [225,65]])
            } else {
                #expect(unit.writes.filter(\.isOutputRoute).map(\.data) == [[32,192], [33,193]])
            }
        }
    }

    @Test("Every fitted output pair may be published for each card type")
    func allCardOutputPairsFit() async throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Drivers/VolumeProxy/USBCardOutputPairs.inc")
        let text = try String(contentsOf: fixture, encoding: .utf8)
        let counts = try text.split(separator: ",").map { try #require(Int($0.trimmingCharacters(in: .whitespacesAndNewlines))) }
        #expect(counts == IOCardType.allCases.map { $0.totalOutputChannels / 2 })
        for card in IOCardType.allCases {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "usb7-card-\(card.rawValue)", identity: 0xF2A0_0063,
                                                   routeMixer1ToLine12: false)
            state.primaryBoardType = card
            state.secondaryBoardType = .analogADDA16 // Keep the layout known when the first slot is empty.
            unit.version = 7
            armHold(unit)
            let columns = state.cardLayout.outputRoutingColumns
            let cache = state.peripheralRoutingCache(direction: "output")
            cache.save([8: Set(columns.indices.filter { columns[$0].boardIndex == 0 })])
            await state.restoreUSBUnit(usb, helperMixer: 0)
            await state.usbPairPublication?.value
            try #require(counts.indices.contains(Int(card.rawValue)))
            let count = counts[Int(card.rawValue)]
            let fitted = (UInt32(1) << count) - 1
            #expect(unit.publications.last?.mask == fitted)
            if card == .optical {
                let adat = try #require(columns.firstIndex { $0.routingByte == 40 && $0.isDigital })
                cache.save([8: Set([adat])])
                await state.restoreUSBUnit(usb, helperMixer: 0)
                await state.usbPairPublication?.value
                let mask = try #require(unit.publications.last?.mask)
                #expect(mask == 1 << 4 && mask & ~fitted == 0)
            }
        }
    }

    @Test("A second restore leaves the output the user disabled silent")
    func disabledPairAfterRestore() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "usb7-disable", identity: 0xF2A0_0064,
                                               routeMixer1ToLine12: false)
        unit.version = 7
        armHold(unit)
        unit.shadow?.silencedPairs = 1 << 1
        unit.shadow?.routes = [34: 236, 35: 236]
        RoutingMixerReset.clearPending(.usbOutputRouting)
        let cache = state.peripheralRoutingCache(direction: "output")
        cache.save([8: Set([1])])
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(unit.writes.contains { $0.isOutputRoute && $0.data == [34, 64] })
        cache.save([Int: Set<Int>]())
        state.outputRoutingSaved()
        let result = try await state.writeOutputRoutePair(destLeft: 34, srcLeft: 236, device: usb)
        #expect(result == .written)
        #expect(unit.writes.suffix(2).map(\.data) == [[34, 236], [35, 236]])
        let start = unit.writes.count
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(!state.usbRestoreOwed)
        #expect(!unit.writes[start...].contains { $0.isOutputRoute && [34, 35].contains($0.data[0]) })
    }

    @Test("A power cycle and restore leave helper 6 and 7 on identical routes")
    func powerCycleRouteParity() async throws {
        for row in [8, 3, -1] {
            var legacy: [UInt8: UInt8]?
            for version: UInt64 in [6, 7] {
                let reset = restoringDefaults()
                defer { reset() }
                let (state, usb, unit) = try makeState(uid: "usb-cycle-\(row)-\(version)",
                                                       identity: 0xF2A0_0065, routeMixer1ToLine12: false)
                RoutingMixerReset.clearPending(.usbOutputRouting)
                let cache = state.peripheralRoutingCache(direction: "output")
                cache.save(row < 0 ? [:] : [row: Set([1])])
                unit.version = version
                armHold(unit)
                unit.shadow?.routes = RecordingUnit.helperDirectTable.routes
                if version == 7 {
                    unit.shadow?.silencedPairs = 1 << 1
                    unit.shadow?.routes[34] = 236
                    unit.shadow?.routes[35] = 236
                }
                var routes = try #require(unit.shadow?.routes)
                await state.restoreUSBUnit(usb, helperMixer: 0)
                #expect(!state.usbRestoreOwed)
                for write in unit.writes where write.isAudibleRoute { routes[write.data[0]] = write.data[1] }
                let expected: UInt8 = row == 8 ? 64 : row == 3 ? 198 : 194
                #expect(routes[34] == expected && routes[35] == expected + 1)
                if let legacy { #expect(routes == legacy) } else { legacy = routes }
            }
        }
    }

    @Test("An edit can clear protection while an unrelated route remains owed")
    func publishesOnlyClearsWhileOwed() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "usb7-clear", identity: 0xF2A0_0066)
        let cache = state.peripheralRoutingCache(direction: "output")
        cache.save([8: Set([0, 2])])
        unit.version = 7
        armHold(unit)
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.publications.map(\.mask) == [5])
        cache.save([8: Set([0, 1, 2])])
        state.outputRoutingSaved()
        unit.refusesProtection = true
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(!state.usbRestoreOwed && unit.publications.map(\.mask) == [5, 7])
        unit.refusesProtection = false
        unit.shouldFail = { $0.isOutputRoute && $0.data == [35, 65] }
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(state.usbRestoreOwed)
        let complete = try #require(state.usbPairEditCompletion())
        cache.save([0: Set([0]), 8: Set([1, 2])])
        state.outputRoutingSaved()
        let result = try await state.writeOutputRoutePair(destLeft: 32, srcLeft: 192, device: usb)
        #expect(result == .written)
        await HeadphoneCrosspoint.reapplyAll(device: usb, cachedRoutes: state.cachedOutputRouteMap(),
                                             state: state, completed: complete)
        await state.usbPairPublication?.value
        #expect(state.usbRestoreOwed && state.usbProtectedPairMask() == 6)
        #expect(unit.publications.map(\.mask) == [5, 7, 4])
        unit.shouldFail = nil
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(!state.usbRestoreOwed && unit.publications.map(\.mask) == [5, 7, 4, 6])
    }

    @Test("A failed saved grid edit waits for a successful restore before publication")
    func failedGridEditBeforePublish() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "usb7-grid-failure", identity: 0xF2A0_0060,
                                               routeMixer1ToLine12: false)
        unit.version = 7
        armHold(unit)
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        let cache = state.peripheralRoutingCache(direction: "output")
        let first = state.usbPairEditCompletion()
        cache.save([8: Set([0])])
        state.outputRoutingSaved()
        unit.shouldFail = { $0.isOutputRoute && $0.data == [33,65] }
        do {
            _ = try await state.writeOutputRoutePair(destLeft: 32, srcLeft: 64, device: usb)
            first?()
            Issue.record("the second channel should have failed")
        } catch {}
        unit.shouldFail = nil
        let second = state.usbPairEditCompletion()
        cache.save([8: Set([0]), 9: Set([1])])
        state.outputRoutingSaved()
        let result = try await state.writeOutputRoutePair(destLeft: 34, srcLeft: 96, device: usb)
        #expect(result == .written)
        await HeadphoneCrosspoint.reapplyAll(device: usb, cachedRoutes: state.cachedOutputRouteMap(),
                                              state: state, completed: second)
        await state.usbPairPublication?.value
        #expect(state.usbRestoreOwed)
        #expect(unit.publications.map(\.mask) == [0])
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(!state.usbRestoreOwed && unit.publications.map(\.mask) == [0, 3])
    }

    @Test("A restore whose helper still owes the unlock does not publish")
    func owedUnlockSuppressesPublication() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "usb7-unlock", identity: 0xF2A0_0062)
        unit.version = 7
        armHold(unit)
        unit.releaseLeavesOwed = true
        await state.restoreUSBUnit(usb, helperMixer: 0)
        await state.usbPairPublication?.value
        #expect(unit.releasedAtWriteCounts == [unit.writes.count])
        #expect(unit.publications.isEmpty)
    }

    @Test("A refused mask is retried at the next configure without additional USB writes")
    func retryPublicationAfterConfigure() async throws {
        var control: [RecordingUnit.Write]?
        for refuses in [false, true] {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "usb7-configure", identity: 0xF2A0_0061)
            unit.version = 7
            armHold(unit)
            unit.refusesProtection = refuses
            await state.restoreUSBUnit(usb, helperMixer: 0)
            await state.usbPairPublication?.value
            for _ in 0..<2 { await state.serviceHelperReconfigure(usb) }
            #expect(unit.publications.map(\.mask) == [1])
            // Two independent successful restores in the same configure give
            // a refused row one retry; successful publications follow each restore.
            for _ in 0..<2 {
                await state.restoreUSBUnit(usb, helperMixer: 0)
                await state.usbPairPublication?.value
            }
            #expect(unit.publications.count == (refuses ? 2 : 3))
            unit.refusesProtection = false
            unit.shadow?.configures = 43
            await state.serviceHelperReconfigure(usb)
            state.serviceUSBRestore(usb)
            await state.usbRestoreServiceTask?.value
            await state.usbPairPublication?.value
            await state.serviceHelperReconfigure(usb)
            #expect(!state.usbRestoreOwed && unit.publications.map(\.mask) == Array(repeating: 1, count: refuses ? 3 : 4))
            if let control { #expect(control == unit.writes) } else { control = unit.writes }
        }
    }

    @Test("Complete mixer-fed USB restore matches shipping helper 6")
    func shippingUSBRestoreTrace() async throws {
        let oracle = try String(contentsOf: #require(Bundle.module.url(forResource: "USBRestore-v6",
                                                                       withExtension: "trace")), encoding: .utf8)
        for (version, refuses) in [(6, false), (7, false), (7, true), (8, false), (8, true), (10, false), (10, true)] {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "usb7-oracle", identity: 0xF2A0_0055)
            unit.version = UInt64(version)
            unit.refusesProtection = refuses
            armHold(unit)
            saveHeadphone1Source(0, usb)
            await state.restoreUSBUnit(usb, helperMixer: 0)
            await state.usbPairPublication?.value
            let trace = unit.writes.map { w in
                ([String(w.request), String(w.value), String(w.index)] + w.data.map { String($0) }).joined(separator: " ")
            }.joined(separator: "\n") + "\n"
            #expect(trace == oracle)
            #expect(!state.usbRestoreOwed)
            #expect(unit.publications == (version == 6 ? [] : [
                .init(identity: 0xF2A0_0055, card0: 3, card1: 0, mask: 0x10001)]))
            #expect(unit.releasedAtWriteCounts == [unit.writes.count])
            #expect(unit.releaseCountsWhenSent == (version == 6 ? [] : [1]))
        }
    }

    @Test func controlOnlyRoundTripRestoresShippingTrace() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, audio) = try makeState(uid: "usb7-oracle", identity: 0xF2A0_0055)
        _ = await usb.settingsStore.resolveIdentity(productID: 16, unit: .a, identity: 0xF2A0_0055, allowLegacyMigration: false)
        saveHeadphone1Source(0, usb)
        audio.version = 8
        armHold(audio)
        await state.syncSavedStateToHardware()
        await state.usbPairPublication?.value
        #expect(state.usbRestoreHoldPeer === usb)
        let control = ControlFixture()
        state.launchDiscoveryOperation = { [] }
        state.controlOnlyDiscovery = { true }
        state.controlOnlyTransport = { control }
        await state.reconnectHardware()
        #expect(state.isControlOnlyUnit && control.reads > 0)
        #expect(state.usbRestoreHoldPeer === usb)
        await state.syncSavedStateToHardware()
        #expect(control.writes == [Transfer(0x31, [224, 6]), Transfer(0x31, [225, 7]),
                                   Transfer(0x31, [226, 4]), Transfer(0x31, [227, 5])] && control.legacy.isEmpty)
        let returning = RecordingUnit()
        returning.version = 8
        returning.reportReturningUnit = true
        armHold(returning)
        state.makeUSBConnection = { XPCDeviceConnection(identifier: $0, transport: returning, settingsStore: usb.settingsStore) }
        state.launchDiscoveryOperation = { [.init(audioDeviceID: 812, identifier: usb.identifier,
                                                 transportType: .usb, name: "Symphony USB Audio")] }
        await state.reconnectHardware()
        state.stopMeterPolling()
        await state.usbPairPublication?.value
        #expect(!state.isControlOnlyUnit && state.device is XPCDeviceConnection)
        let expected = try String(contentsOf: #require(Bundle.module.url(forResource: "USBRestore-v6",
                                                                         withExtension: "trace")), encoding: .utf8)
        let trace = returning.writes.map { w in
            ([String(w.request), String(w.value), String(w.index)] + w.data.map(String.init)).joined(separator: " ")
        }.joined(separator: "\n") + "\n"
        #expect(trace == expected)
        #expect(control.writes == [Transfer(0x31, [224, 6]), Transfer(0x31, [225, 7]),
                                   Transfer(0x31, [226, 4]), Transfer(0x31, [227, 5])] && control.legacy.isEmpty)
    }

    @Test("Saved mixer destinations cover both cards and the headphones following them")
    func savedUSBProtectedPairs() throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, _) = try makeState(uid: "usb7-cards", identity: 0xF2A0_0056)
        state.primaryBoardType = .analogADDA16
        state.secondaryBoardType = .analogADDA16
        let last = try #require(state.cardLayout.outputRoutingColumns.firstIndex { $0.routingByte == 62 })
        let cache = state.peripheralRoutingCache(direction: "output")
        cache.save([8: Set([0, 1]), 9: Set([last])])
        saveHeadphone1Source(1, usb)
        usb.settingsStore.record(.uint32(15), for: PropertyAddress(selector: .headphone2RoutingID))
        #expect(state.usbProtectedPairMask() == 0x38003)
        cache.save([0: Set([0, 1, last])])
        #expect(state.usbProtectedPairMask() == 0)
    }

    @Test("Restore and routing edits finish while the signed publication reply is pending")
    func publishesAfterSuccessfulUSBEdits() async throws {
        var legacy: [RecordingUnit.Write]?
        for (version, refuses) in [(6, false), (7, true), (7, false)] {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "usb7-edit", identity: 0xF2A0_0057)
            // An empty USB slot can have unknown display provenance.
            state.secondaryBoardSource = .unknown
            unit.version = UInt64(version)
            unit.refusesProtection = refuses
            armHold(unit)
            saveHeadphone1Source(0, usb)
            let gate = AsyncStream<Void>.makeStream()
            unit.pauseProtection = { for await _ in gate.stream {} }
            let watchdog = Task {
                try await Task.sleep(for: .seconds(4))
                gate.continuation.finish()
            }
            defer { watchdog.cancel(); gate.continuation.finish() }
            await state.restoreUSBUnit(usb, helperMixer: 0)
            await state.applySpeakerSetRouting(from: SpeakerOutputLogic.stereo,
                                               to: SpeakerOutputLogic.twoSpeakerSets, device: usb)
            await HeadphoneCrosspoint.select(.headphone1, sourceID: 2, device: usb, state: state) {
                do {
                    try await usb.setProperty(PropertyAddress(selector: .headphone1RoutingID), value: .uint32(2))
                    return true
                } catch { return false }
            }
            // The routing grid saves its choice before the writes and signals
            // completion only when the stereo pair and headphone reapply succeed.
            let complete = state.usbPairEditCompletion()
            state.peripheralRoutingCache(direction: "output").save([0: Set([0]), 8: Set([1])])
            state.outputRoutingSaved()
            let result = try await state.writeOutputRoutePair(destLeft: 32, srcLeft: 192, device: usb)
            await HeadphoneCrosspoint.reapplyAll(device: usb, cachedRoutes: state.cachedOutputRouteMap(),
                                                 state: state, completed: result == .written ? complete : nil)
            await state.applySpeakerSetRouting(from: SpeakerOutputLogic.twoSpeakerSets,
                                               to: SpeakerOutputLogic.stereo, device: usb)
            // Moving from one direct headphone source to another changes no bits.
            await HeadphoneCrosspoint.select(.headphone1, sourceID: 3, device: usb, state: state) {
                do {
                    try await usb.setProperty(PropertyAddress(selector: .headphone1RoutingID), value: .uint32(3))
                    return true
                } catch { return false }
            }
            #expect(unit.completedPublications == 0)
            #expect(!state.usbRestoreOwed)
            gate.continuation.finish()
            await state.usbPairPublication?.value
            #expect(unit.publications.map(\.mask) == (version == 6 ? [] : [0x10001, 0x10003, 3, 2, 0]))
            if let legacy { #expect(unit.writes == legacy) } else { legacy = unit.writes }
        }
    }

    @Test("A failed USB restore or a superseded edit cannot publish its saved mask")
    func unsuccessfulUSBProtection() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "usb7-failure", identity: 0xF2A0_0058)
        unit.version = 7
        unit.shouldFail = { $0.isMixer }
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(state.usbRestoreOwed)
        let complete = try #require(state.usbPairEditCompletion())
        state.invalidateUnitAIdentity()
        state.peripheralRoutingCache(direction: "output").save([Int: Set<Int>]())
        complete()
        await state.usbPairPublication?.value
        #expect(unit.publications.isEmpty)
    }

    @Test("Mic Pre skips the handshake only while helper 6 owes an unlock")
    func unlockAfterRoutes() async throws {
        func restore(version: UInt64, held: Bool, armDuringRestore: Bool = false) async throws -> RecordingUnit {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "held-micpre", identity: 0xF2A0_0040)
            state.secondaryBoardType = .micPre8
            state.peripheralRoutingCache(direction: "output").save([8: Set([0])])
            state.channelStateStore.save([InputChannelState()], for: ChannelStateStore.inputKey)
            saveHeadphone1Source(0, usb)
            unit.version = version
            armHold(unit)
            unit.setOwed(held)
            if armDuringRestore {
                unit.onWrite = { [weak unit] write in
                    if write.isMixer { unit?.setOwed(true) }
                }
            }
            await state.restoreUSBUnit(usb, helperMixer: 0)
            return unit
        }
        let legacy = try await restore(version: 5, held: false)
        #expect(legacy.helperEvents.filter { $0.hasPrefix("hold") || $0.hasPrefix("release") }.isEmpty)
        let unlock = try #require(legacy.writes.firstIndex { $0.request == 0xDD && $0.data == [0] })
        let mixerRoute = try #require(legacy.writes.lastIndex { $0.isMixerFedRoute })
        let headphone = try #require(legacy.writes.lastIndex { $0.isHeadphoneRoute })
        #expect(unlock < mixerRoute && mixerRoute < headphone)

        let unheld = try await restore(version: 6, held: false)
        #expect(unheld.writes == legacy.writes)
        #expect(unheld.unlockReadCount == legacy.unlockReadCount && legacy.unlockReadCount == 1)
        #expect(unheld.releasedAtWriteCounts.isEmpty)

        for unit in [try await restore(version: 6, held: true),
                     try await restore(version: 6, held: false, armDuringRestore: true)] {
            #expect(unit.writes == legacy.writes.filter { $0.request != 0xDD })
            #expect(unit.unlockReadCount == 0)
            #expect(unit.helperEvents.filter { $0.hasPrefix("hold") || $0.hasPrefix("release") }
                    == ["hold true", "release"])
            #expect(unit.releasedAtWriteCounts == [unit.writes.count])
        }
    }

    @Test("a held configure is released when restore is skipped, interrupted or owed")
    func releasesIncompleteRestore() async throws {
        for phase in ["suspended", "identity failed", "converter", "converter idle", "not ready",
                      "superseded", "write failed", "missing reply"] {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "held-\(phase)", identity: 0xF2A0_0041)
            unit.version = 6
            armHold(unit)
            switch phase {
            case "suspended": state.hardwareSleepState = .validating
            case "identity failed": state.unitAIdentityState = .pending
            case "missing reply": unit.omitUnlockOwedReply()
            case "converter", "converter idle": state.connectedUnit = .ad16x
            case "not ready": state.isHardwareInitialized = false
            case "superseded":
                unit.onWrite = { @MainActor [weak state] write in
                    if write.isAudibleRoute { state?.invalidateUnitAIdentity() }
                }
            default: unit.shouldFail = { $0.isMixer }
            }
            if phase == "identity failed" {
                await state.resolveUnitIdentity(for: .a, connection: usb) { nil }
            } else if phase == "suspended" || phase == "not ready" || phase == "converter idle" {
                await state.usbHealthTick()
                #expect(unit.writes.isEmpty, "\(phase)")
            } else {
                await state.restoreUSBUnit(usb, helperMixer: 0)
            }
            #expect(unit.releasedAtWriteCounts == [unit.writes.count], "\(phase)")
            if phase == "identity failed" {
                // 0.9.39 still replayed fallback mixer state after failed discovery.
                #expect(state.unitAIdentityState == .failed && unit.writes.contains { $0.isMixer })
                #expect(!unit.writes.contains { $0.isMixerFedRoute || $0.isMixerFedHeadphone })
            }
            if phase == "write failed" { #expect(state.usbRestoreOwed) }
        }
    }

    @Test("a USB reconnect retains the hold peer and a new helper epoch enrolls it again")
    func holdPeerSurvivesReconnect() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "hold-peer", identity: 0xF2A0_0042)
        unit.version = 6
        await state.refreshUSBRestoreHold(usb)
        state.connectionMode = .disconnected
        unit.restartHelper()
        let deadline = ContinuousClock.now + .seconds(2)
        while unit.helperEvents.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(unit.helperEvents == ["hold true", "hold true"])
        let nextUnit = RecordingUnit()
        nextUnit.version = 6
        let next = XPCDeviceConnection(identifier: usb.identifier, transport: nextUnit)
        state.device = next
        state.connectionMode = .hardware
        await state.refreshUSBRestoreHold(next)
        #expect(state.usbRestoreHoldPeer === next)
        #expect(nextUnit.helperEvents == ["hold true"])
        #expect(unit.helperEvents == ["hold true", "hold true"])
    }

    @Test("a failed enrollment is retried at the next health tick for the same helper epoch")
    func retriesEnrollment() async throws {
        let reset = restoringDefaults()
        defer { reset() }
        let (state, usb, unit) = try makeState(uid: "retry-enrollment", identity: 0xF2A0_0043)
        unit.version = 6
        unit.enrollmentFailures = 1
        await state.refreshUSBRestoreHold(usb)
        #expect(unit.helperEvents == ["hold true"])
        await state.usbHealthTick()
        await state.usbHealthTick()
        #expect(unit.helperEvents.filter { $0.hasPrefix("hold") } == ["hold true", "hold true"])

        unit.enrollmentFailures = 1
        unit.restartHelper()
        await state.usbHealthTick()
        await state.usbHealthTick()
        #expect(unit.helperEvents.filter { $0.hasPrefix("hold") } == Array(repeating: "hold true", count: 4))
    }

    @Test("a deferred interactive Mic Pre edit confirms unlock and turns phantom off if confirmation fails")
    func confirmsInteractiveMicPreEditAfterRelease() async throws {
        for stuck in [false, true] {
            let reset = restoringDefaults()
            defer { reset() }
            let (state, usb, unit) = try makeState(uid: "interactive-\(stuck)", identity: 0xF2A0_0044)
            unit.version = 6
            armHold(unit)
            unit.releaseLeavesOwed = true
            await state.refreshUSBRestoreHold(usb)
            let phantom = PropertyAddress(selector: .phantom, element: 9)
            try await usb.applyMicPreWrites([.property(phantom, .bool(true))])
            let edit = try #require(unit.writes.last)
            #expect(edit.data == [1] && edit.request != 0xDD)
            await usb.releaseRestoreUnlock()
            #expect(unit.unlockReadCount == 0)
            #expect(unit.writes == [edit])

            // The helper succeeds on a later timer tick.
            unit.setOwed(false)
            unit.lockReadbackStuck = stuck
            await state.usbHealthTick()
            #expect(unit.unlockReadCount > 0)
            let phantomWrites = unit.writes.filter { $0.request == edit.request && $0.index == edit.index }
            #expect(phantomWrites.map(\.data) == (stuck ? [[1], [0]] : [[1]]))
            #expect(!unit.writes.contains { $0.request == 0xDD })

            unit.setOwed(true)
            let gain = PropertyAddress(selector: .micGain, element: 9)
            try await usb.applyMicPreWrites([.property(gain, .uint32(10))])
            let previousReads = unit.unlockReadCount
            unit.setOwed(false)
            unit.lockReadbackStuck = false
            await state.usbHealthTick()
            #expect(unit.unlockReadCount == previousReads + 1, "gain-only edits also get confirmation")
        }
    }

    /// Every output and headphone a mixer feeds disabled first; then strips,
    /// Software Return and Master of both mixers; then the input routing;
    /// then the device settings, speaker mode first; then the mixer-fed
    /// routes, last.
    private func expectOrder(_ writes: [RecordingUnit.Write], strips: [Int],
                             sourceLocation: SourceLocation = #_sourceLocation) {
        // Whatever the unit held, also an earlier session's mixer routes.
        #expect(USBWriteLogChecker.violations(writes, onUnit: Self.staleMixer1, strips: strips) == [],
                sourceLocation: sourceLocation)
        let firstMixer = writes.firstIndex { $0.isMixer } ?? -1
        let disabled = writes.prefix(max(0, firstMixer)).filter { $0.isOutputRoute }.map { $0.data }
        #expect(disabled == [[32, SymphonyIORoutingAddress.none], [33, SymphonyIORoutingAddress.none]],
                "the mixer-fed pair is disabled before any strip is written", sourceLocation: sourceLocation)
        let lastMixer = writes.lastIndex { $0.isMixer } ?? -1
        let firstInput = writes.firstIndex { $0.isInputRoute } ?? -1
        let lastInput = writes.lastIndex { $0.isInputRoute } ?? -1
        let speaker = writes.firstIndex { $0.isSpeakerMode } ?? -1
        let firstOutput = writes.indices.first { $0 > firstMixer && writes[$0].isOutputRoute } ?? -1
        let firstMixerRoute = writes.firstIndex { $0.isMixerFedRoute } ?? -1
        let mixerRoutes = writes.filter { $0.isMixerFedRoute }.map { $0.data }
        let mixerWrites = writes.filter { $0.isMixer }.count
        let endsOnOutput = writes.last?.isOutputRoute == true
        #expect(lastMixer >= 0 && firstInput >= 0 && speaker >= 0 && firstOutput >= 0 && firstMixerRoute >= 0,
                "every step wrote something", sourceLocation: sourceLocation)
        #expect(lastMixer < firstInput, "mixers before input routing", sourceLocation: sourceLocation)
        #expect(lastInput < speaker, "input routing before device settings", sourceLocation: sourceLocation)
        #expect(speaker < firstOutput, "device settings before output routing", sourceLocation: sourceLocation)
        // The safety rule itself: every strip of both mixers, Software Return
        // and Master are on the unit before any mixer is routed to an output.
        #expect(lastMixer < firstMixerRoute, sourceLocation: sourceLocation)
        #expect(mixerRoutes == [[32, 64], [33, 65]], sourceLocation: sourceLocation)
        #expect(endsOnOutput, "output routing is written last", sourceLocation: sourceLocation)
        // 16 strips x 4 writes x 2 mixers, plus 5 return and Master writes each.
        #expect(mixerWrites == 16 * 8 + 10, sourceLocation: sourceLocation)
    }

    @Test("recovery: mixers, input routing, device settings, then output routing")
    func recoveryOrder() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-recovery", identity: 0xF2A0_0001)
        // The reset's default input table is still owed, so step 2 has writes.
        UserDefaults.standard.set(true, forKey: "routingMixerReset.pending.usbInputRouting")
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        expectOrder(unit.writes, strips: strips(state))
        // Consumed only now that every input route was written.
        #expect(!RoutingMixerReset.isPending(.usbInputRouting))
    }

    @Test("connect: identity discovery runs the same order, once")
    func connectOrder() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let identity: UInt64 = 0xF2A0_0002
        let (state, usb, unit) = try makeState(uid: "order-connect", identity: identity)
        UserDefaults.standard.set(true, forKey: "routingMixerReset.pending.usbInputRouting")
        // A fresh connection: identity not read yet.
        state.unitAIdentityState = .pending
        await state.resolveUnitIdentity(for: .a, connection: usb) { identity }
        expectOrder(unit.writes, strips: strips(state))
        // Launch and reconnect call this next; the restore is not repeated.
        let count = unit.writes.count
        await state.syncSavedStateToHardware()
        #expect(unit.writes.count == count)
    }

    @Test("no setting makes the recovery restore optional")
    func alwaysRestores() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        // Leftovers of the removed switch and of the removed Input Monitoring.
        UserDefaults.standard.set(false, forKey: "autoRecoverMixerState")
        UserDefaults.standard.set(0, forKey: "routingMode")
        let (state, usb, unit) = try makeState(uid: "order-always", identity: 0xF2A0_0003)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes.filter { $0.isMixer }.count == 16 * 8 + 10)
        #expect(unit.writes.filter { $0.isMixerFedRoute }.count == 2)
        // Nothing saved muted, nothing forced: every input strip is unmuted.
        #expect(unit.writes.filter { $0.request == 0xB3 && $0.index < 32 }.allSatisfy { $0.data == [0] })
    }

    @Test("a mixer whose strips did not all reach the unit is not routed: its output is disabled, the route owed and sent by the retry")
    func failedMixerIsNotRouted() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-failed", identity: 0xF2A0_0004)
        // Mixer 1, strip 5: the unit refuses its mute.
        unit.shouldFail = { $0.request == 0xB3 && $0.value == 1 && $0.index == 5 }
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes.filter { $0.isMixerFedRoute }.isEmpty)
        #expect(!state.usbMixerIsWritten(0))
        #expect(state.usbMixerIsWritten(1))
        // Not skipped: an earlier session's mixer route may still be on the
        // unit, so Line 1/2 is disabled until the mixer is written.
        let none = SymphonyIORoutingAddress.none
        #expect(unit.writes.filter { $0.isOutputRoute }.suffix(2).map { $0.data } == [[32, none], [33, none]])
        #expect(USBWriteLogChecker.violations(unit.writes, onUnit: Self.staleMixer1, strips: strips(state)) == [])
        // The connection does not count as restored, and it is said.
        #expect(state.usbRestoredGeneration != state.unitAGeneration)
        #expect(state.usbRestoreOwed)
        #expect(state.usbRestoreRetryAfter > Date())
        #expect(state.restoreStatusNote == PortStatusMessage.restoringMixerAndRouting)
        #expect(state.endpointStatusMessage == PortStatusMessage.restoringMixerAndRouting)
        // A click in Output Routing while that is so is owed too, not an error.
        let before = unit.writes.count
        #expect(try await state.writeOutputRoute(destination: 34, source: SymphonyIORoutingAddress.mixer0Base,
                                                 device: usb) == .deferred)
        #expect(unit.writes[before...].map { $0.data } == [[34, none]])
        // The meter loop retries with a pause: not inside it...
        state.usbRestoreRetryAfter = Date().addingTimeInterval(30)
        state.serviceUSBRestore(usb)
        #expect(state.usbRestoreServiceTask == nil)
        // ...and still failing, it stays owed, however often.
        for _ in 0..<4 {
            state.usbRestoreRetryAfter = .distantPast
            state.serviceUSBRestore(usb)
            await state.usbRestoreServiceTask?.value
            #expect(state.usbRestoreOwed)
            #expect(unit.writes.filter { $0.isMixerFedRoute }.isEmpty)
        }
        // The retry does not send the input routing or the speaker mode again.
        #expect(unit.writes.filter { $0.isSpeakerMode }.count == 1)
        // The unit takes the write: the mixer is written, then its route.
        unit.shouldFail = nil
        state.usbRestoreRetryAfter = .distantPast
        state.serviceUSBRestore(usb)
        await state.usbRestoreServiceTask?.value
        #expect(state.usbMixerIsWritten(0))
        #expect(unit.writes.suffix(2).map { $0.data } == [[32, 64], [33, 65]])
        let lastMixer = try #require(unit.writes.lastIndex { $0.isMixer })
        let firstRoute = try #require(unit.writes.firstIndex { $0.isMixerFedRoute })
        #expect(lastMixer < firstRoute)
        #expect(!state.usbRestoreOwed)
        #expect(state.usbRestoredGeneration == state.unitAGeneration)
        #expect(state.restoreStatusNote == nil)
        // Nothing owed: the loop leaves the unit alone.
        let quiet = unit.writes.count
        state.serviceUSBRestore(usb)
        await state.usbRestoreServiceTask?.value
        #expect(unit.writes.count == quiet)
        // With its mixer written a mixer route is immediate.
        #expect(try await state.writeOutputRoute(destination: 36, source: SymphonyIORoutingAddress.mixer1Base,
                                                 device: usb) == .written)
    }

    @Test("first launch after updating, unit not power-cycled: a headphone left on Mixer 1 is pointed away before any strip is written")
    func staleHeadphoneOnMixer() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-hp-stale", identity: 0xF2A0_0010, routeMixer1ToLine12: false)
        // The reset removed the saved routing; the headphone's source (Line
        // 1-2) is a device setting and was kept.
        for item in RoutingMixerReset.Pending.allCases { UserDefaults.standard.set(true, forKey: "routingMixerReset.pending.\(item.rawValue)") }
        saveHeadphone1Source(0, usb)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        let writes = unit.writes
        #expect(USBWriteLogChecker.violations(writes, onUnit: Self.staleMixer1, strips: strips(state)) == [])
        let firstMixer = try #require(writes.firstIndex { $0.isMixer })
        let before = writes[..<firstMixer]
        // Headphone 1 on what feeds Line 1/2 now (USB 1-2); headphone 2,
        // which nobody chose a source for, on the firmware's default.
        #expect(before.filter { $0.isHeadphoneRoute }.map { $0.data } == [[224, 192], [225, 193], [226, 192], [227, 193]])
        // What the unit holds is unknown after the reset: every output direct.
        let direct: [[UInt8]] = (0..<32).map { (n: Int) -> [UInt8] in [UInt8(32 + n), UInt8(192 + n % 16)] }
        let outputs: [[UInt8]] = before.filter { $0.isOutputRoute }.map { $0.data }
        #expect(outputs == direct)
        #expect(!RoutingMixerReset.isPending(.usbOutputRouting))
        // Every strip came back unmuted, with nothing listening to it.
        #expect(writes.filter { $0.request == 0xB3 && $0.index < 32 }.allSatisfy { $0.data == [0] })
        #expect(writes.filter { $0.isMixer }.count == 16 * 8 + 10)
        // The headphone's saved source is written again last.
        #expect(writes.suffix(2).map { $0.data } == [[224, 192], [225, 193]])
        #expect(!state.usbRestoreOwed)
        #expect(state.restoreStatusNote == nil)
        // The next restore does not write the whole direct table again.
        let count = unit.writes.count
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes[count...].filter { $0.isOutputRoute }.isEmpty)
    }

    @Test("a headphone following a mixer-fed pair is disabled while the mixer is written and routed after it, last")
    func headphoneFollowsMixerFedPair() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-hp-follow", identity: 0xF2A0_0011)
        saveHeadphone1Source(0, usb)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        let writes = unit.writes
        #expect(USBWriteLogChecker.violations(writes, onUnit: Self.staleMixer1, strips: strips(state)) == [])
        let none = SymphonyIORoutingAddress.none
        let firstMixer = try #require(writes.firstIndex { $0.isMixer })
        #expect(writes[..<firstMixer].filter { $0.isAudibleRoute }.map { $0.data }
                == [[224, none], [225, none], [226, 192], [227, 193], [32, none], [33, none]])
        // Outputs, then the headphone that follows them.
        #expect(writes.suffix(4).map { $0.data } == [[32, 64], [33, 65], [224, 64], [225, 65]])
        #expect(!state.usbRestoreOwed)
        // A retry of something owed does not silence a mixer that is written.
        state.usbRestoreOwed = true
        state.usbRestoreRetryAfter = .distantPast
        let count = writes.count
        state.serviceUSBRestore(usb)
        await state.usbRestoreServiceTask?.value
        #expect(unit.writes[count...].filter { $0.isAudibleRoute && $0.data[1] == none }.isEmpty)
        #expect(unit.writes.suffix(2).map { $0.data } == [[224, 64], [225, 65]])
    }

    @Test("a headphone whose mixer is not written is disabled and owed, also when its source is picked, and sent by the retry")
    func headphoneDeferredThenSent() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-hp-deferred", identity: 0xF2A0_0012)
        saveHeadphone1Source(0, usb)
        unit.shouldFail = { $0.request == 0xB3 && $0.value == 1 && $0.index == 5 }
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        let none = SymphonyIORoutingAddress.none
        #expect(unit.writes.filter { $0.isMixerFedRoute || $0.isMixerFedHeadphone }.isEmpty)
        #expect(unit.writes.suffix(2).map { $0.data } == [[224, none], [225, none]])
        #expect(USBWriteLogChecker.violations(unit.writes, onUnit: Self.staleMixer1, strips: strips(state)) == [])
        #expect(state.usbRestoreOwed)
        #expect(state.restoreStatusNote == PortStatusMessage.restoringMixerAndRouting)
        // Picking the source on the Output page meanwhile: the same gate.
        state.usbRestoreOwed = false
        let before = unit.writes.count
        #expect(await !HeadphoneCrosspoint.apply(.headphone2, sourceID: 0, device: usb,
                                                 cachedRoutes: state.cachedOutputRouteMap(), state: state))
        #expect(unit.writes[before...].map { $0.data } == [[226, none], [227, none]])
        #expect(state.usbRestoreOwed)
        // A headphone on a direct pair is not held back.
        #expect(await HeadphoneCrosspoint.apply(.headphone2, sourceID: 1, device: usb,
                                                cachedRoutes: state.cachedOutputRouteMap(), state: state))
        #expect(unit.writes.suffix(2).map { $0.data } == [[226, 194], [227, 195]])
        // The unit takes the write: the mixer, its routes, then the headphone.
        unit.shouldFail = nil
        state.usbRestoreRetryAfter = .distantPast
        state.serviceUSBRestore(usb)
        await state.usbRestoreServiceTask?.value
        #expect(unit.writes.suffix(4).map { $0.data } == [[32, 64], [33, 65], [224, 64], [225, 65]])
        #expect(USBWriteLogChecker.violations(unit.writes, onUnit: Self.staleMixer1, strips: strips(state)) == [])
        #expect(!state.usbRestoreOwed)
        #expect(state.restoreStatusNote == nil)
        // With its mixer written a headphone takes the mixer at once.
        #expect(await HeadphoneCrosspoint.apply(.headphone2, sourceID: 0, device: usb,
                                                cachedRoutes: state.cachedOutputRouteMap(), state: state))
        #expect(unit.writes.suffix(2).map { $0.data } == [[226, 64], [227, 65]])
    }

    @Test("a failed headphone selection is owed and retried by the USB restore service")
    func failedHeadphoneSelectionIsRetried() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-hp-selection-failed", identity: 0xF2A0_0015,
                                               routeMixer1ToLine12: false)
        saveHeadphone1Source(0, usb)
        unit.shouldFail = { $0.isHeadphoneRoute }

        #expect(await !HeadphoneCrosspoint.apply(.headphone1, sourceID: 0, device: usb,
                                                 cachedRoutes: state.cachedOutputRouteMap(), state: state))
        #expect(state.usbRestoreOwed)

        unit.shouldFail = nil
        state.usbRestoreRetryAfter = .distantPast
        state.serviceUSBRestore(usb)
        await state.usbRestoreServiceTask?.value
        #expect(unit.writes.suffix(2).map { $0.data } == [[224, 192], [225, 193]])
        #expect(!state.usbRestoreOwed)
    }

    @Test("a failed headphone write followed by helper restart invalidates mixer readiness")
    func failedHeadphoneWriteThenHelperRestart() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-hp-restart-after-failure", identity: 0xF2A0_0018)
        saveHeadphone1Source(0, usb)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(state.usbRestoredHelperEpoch == usb.helperEpoch)
        let cachedRoutes = state.cachedOutputRouteMap()
        // Hold the retry service where identity is pending so a route can be
        // attempted after it sees the restart and before it writes the mixers.
        let identity = state.unitAIdentityState
        state.unitAIdentityState = .pending
        unit.shouldFail = { $0.isHeadphoneRoute }
        #expect(await !HeadphoneCrosspoint.apply(.headphone1, sourceID: 0, device: usb,
                                                 cachedRoutes: cachedRoutes, state: state))
        #expect(state.usbRestoreOwed)
        #expect(state.usbMixerIsWritten(0))
        unit.shouldFail = nil
        unit.restartHelper()
        let before = unit.writes.count
        state.serviceUSBRestore(usb)
        #expect(!state.usbMixerIsWritten(0))
        #expect(await !HeadphoneCrosspoint.apply(.headphone1, sourceID: 0, device: usb,
                                                 cachedRoutes: cachedRoutes, state: state))
        #expect(!unit.writes[before...].contains { $0.isMixerFedHeadphone })
        state.unitAIdentityState = identity
        state.serviceUSBRestore(usb)
        #expect(state.usbRestoreServiceTask != nil)
        await state.usbRestoreServiceTask?.value
        #expect(state.usbMixerIsWritten(0))
        let retry = Array(unit.writes[before...])
        #expect(retry.contains { $0.isMixerFedHeadphone })
        #expect(USBWriteLogChecker.violations(retry, strips: strips(state)) == [])
    }

    @Test("reducing speaker sets reapplies saved headphone crosspoints")
    func reducingSpeakerSetsReappliesHeadphoneCrosspoints() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-speaker-set-reduce", identity: 0xF2A0_0016,
                                               routeMixer1ToLine12: false)
        state.peripheralRoutingCache(direction: "output").save([8: Set([1])])
        saveHeadphone1Source(1, usb)

        await state.applySpeakerSetRouting(from: SpeakerOutputLogic.twoSpeakerSets,
                                           to: SpeakerOutputLogic.stereo, device: usb)

        #expect(unit.writes.suffix(4).map { $0.data } == [[34, 194], [35, 195], [224, 194], [225, 195]])
    }

    @Test("increasing speaker sets reapplies saved headphone crosspoints")
    func increasingSpeakerSetsReappliesHeadphoneCrosspoints() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-speaker-set-increase", identity: 0xF2A0_0017,
                                               routeMixer1ToLine12: false)
        state.peripheralRoutingCache(direction: "output").save([0: Set([0])])
        saveHeadphone1Source(1, usb)

        await state.applySpeakerSetRouting(from: SpeakerOutputLogic.stereo,
                                           to: SpeakerOutputLogic.twoSpeakerSets, device: usb)

        #expect(unit.writes.suffix(4).map { $0.data } == [[34, 192], [35, 193], [224, 192], [225, 193]])
    }

    @Test("a route that cannot be taken off a mixer: that run writes no strip")
    func noStripWhileARouteCannotBeMoved() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-hp-refused", identity: 0xF2A0_0013)
        saveHeadphone1Source(0, usb)
        unit.shouldFail = { $0.isHeadphoneRoute }
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes.filter { $0.isMixer }.isEmpty)
        #expect(unit.writes.filter { $0.isMixerFedRoute }.isEmpty)
        #expect(state.usbRestoreOwed)
        unit.shouldFail = nil
        state.usbRestoreRetryAfter = .distantPast
        state.serviceUSBRestore(usb)
        await state.usbRestoreServiceTask?.value
        #expect(USBWriteLogChecker.violations(unit.writes, onUnit: Self.staleMixer1, strips: strips(state)) == [])
        #expect(unit.writes.suffix(2).map { $0.data } == [[224, 64], [225, 65]])
        #expect(!state.usbRestoreOwed)
    }

    @Test("an older USB helper under this app: no strip is written, the status bar asks for a reinstall, and a current helper is restored in full")
    func outdatedHelper() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-old-helper", identity: 0xF2A0_0014)
        // It does not know the version question but answers the meter read.
        unit.version = nil
        #expect(await usb.helperStatus() == .outdated)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes.filter { $0.isMixer }.isEmpty)
        #expect(unit.writes.filter { $0.isMixerFedRoute }.isEmpty)
        #expect(state.restoreStatusNote == PortStatusMessage.usbHelperOutdated)
        #expect(state.endpointStatusMessage == PortStatusMessage.usbHelperOutdated)
        #expect(state.usbRestoreOwed)
        // The Mixer page sends nothing under it either (it would unmute
        // strips on the mixer the old helper keeps on Line 1/2), and every
        // output was written direct although nothing is saved for them.
        #expect(state.usbMixerEditsBlockedByOldHelper)
        #expect(!MixerEditorState(appState: state, selectedMixer: 0).canEdit(state))
        #expect(!state.usbMixerIsWritten(0))
        #expect(unit.writes.filter { !$0.isMixer && $0.data.count == 2 && (32..<64).contains($0.data[0]) }.count >= 32)
        // One that answers with an older number is old too.
        unit.version = XPCDeviceConnection.requiredHelperVersion - 1
        #expect(await usb.helperStatus() == .outdated)
        // Reinstalled with USB support: the retry writes the mixers and routes.
        unit.version = XPCDeviceConnection.requiredHelperVersion
        state.usbRestoreRetryAfter = .distantPast
        state.serviceUSBRestore(usb)
        await state.usbRestoreServiceTask?.value
        #expect(unit.writes.filter { $0.isMixer }.count == 16 * 8 + 10)
        #expect(unit.writes.suffix(2).map { $0.data } == [[32, 64], [33, 65]])
        #expect(state.restoreStatusNote == nil)
        #expect(!state.usbRestoreOwed)
    }

    @Test("the helper source answers the version this app asks for")
    func helperSourceVersion() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Drivers/VolumeProxy/MaestroVolumeProxy.c")
        let text = try String(contentsOf: source, encoding: .utf8)
        let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("#define MAESTRO_HELPER_VERSION ") })
        let number = try #require(UInt64(line.split(separator: " ").last?.dropLast() ?? ""))
        // The helper this app ships has everything the app can ask for.
        #expect(number >= XPCDeviceConnection.restorePlanHelperVersion)
        #expect(number >= ControlOnlyConnection.minimumHelperVersion)
        #expect(number >= 18)
        let app = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Apps/Maestro/MaestroApp")
        let files = try #require(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        var checked = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let swift = try String(contentsOf: file, encoding: .utf8)
            #expect(!swift.contains("openControlOnlyPair") && !swift.contains("controlOnlyPairConnections"),
                    "Shipping app must keep single-unit discovery in \(file.lastPathComponent)")
            checked += 1
        }
        #expect(checked > 0)
        #expect(number >= XPCDeviceConnection.protectedPairsHelperVersion)
        #expect(number >= XPCDeviceConnection.frontPanelFollowHelperVersion)
        #expect(number >= XPCDeviceConnection.headphoneStateHelperVersion)
        #expect(XPCDeviceConnection.requiredHelperVersion == 2)
        #expect(number >= XPCDeviceConnection.requiredHelperVersion)
        #expect(text.contains("strcmp(cmd, \"helperVersion\") == 0"))
    }

    @Test("a helper that restarts under the app: no mixer route until the restore has run again on it")
    func helperRestart() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-helper", identity: 0xF2A0_000B)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(state.usbRestoredGeneration == state.unitAGeneration)
        let generation = state.unitAGeneration
        // The helper that answers next programs every output direct.
        unit.restartHelper()
        let before = unit.writes.count
        state.serviceUSBRestore(usb)
        // The connection generation did not change, so only this notices.
        #expect(state.unitAGeneration == generation)
        #expect(!state.usbMixerIsWritten(0))
        await state.usbRestoreServiceTask?.value
        let again = Array(unit.writes[before...])
        #expect(again.filter { $0.isMixerFedRoute }.map { $0.data } == [[32, 64], [33, 65]])
        #expect(again.filter { $0.isMixer }.count == 16 * 8 + 10)
        let lastMixer = try #require(again.lastIndex { $0.isMixer })
        let firstRoute = try #require(again.firstIndex { $0.isMixerFedRoute })
        #expect(lastMixer < firstRoute)
        // A new helper gets the device settings too.
        #expect(again.contains { $0.isSpeakerMode })
        #expect(!state.usbRestoreOwed)
    }

    @Test("a second power cycle inside the recovery debounce still gets a restore")
    func secondPowerCycleInsideDebounce() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-debounce", identity: 0xF2A0_000C)
        let first = Date()
        #expect(state.usbRecoveryRestoreDueOrOwed(now: first))
        state.lastRecoveryTime = first
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(!state.usbRestoreOwed)
        // Two seconds later the unit is power-cycled again.
        state.usbMixersWritten = nil
        #expect(!state.usbRecoveryRestoreDueOrOwed(now: first.addingTimeInterval(2)))
        #expect(state.usbRestoreOwed)
        // Not before the debounce has passed...
        let before = unit.writes.count
        state.serviceUSBRestore(usb)
        #expect(state.usbRestoreServiceTask == nil)
        // ...then in full, mixers before the route.
        state.usbRestoreRetryAfter = .distantPast
        state.serviceUSBRestore(usb)
        await state.usbRestoreServiceTask?.value
        let again = Array(unit.writes[before...])
        #expect(again.filter { $0.isMixerFedRoute }.count == 2)
        #expect(again.contains { $0.isSpeakerMode })
        #expect(!state.usbRestoreOwed)
    }

    @Test("a power cycle un-writes the mixers: nothing routes one until the restore has run again")
    func recoveryInvalidates() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-invalidate", identity: 0xF2A0_0005)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(state.usbMixerIsWritten(0))
        // What the meter poll does when the unit comes back.
        state.usbMixersWritten = nil
        let before = unit.writes.count
        await state.syncOutputRoutingToHardware()
        #expect(unit.writes[before...].filter { $0.isMixerFedRoute }.isEmpty)
    }

    @Test("a mute made while the strips are being restored is what the unit ends on")
    func editDuringRestoreWins() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-edit", identity: 0xF2A0_0006)
        let key = ChannelStateStore.mixerKey(0)
        let strips = Array(repeating: MixerChannelState(level: -6, pan: 0, isMuted: false, isSoloed: false), count: 16)
        state.channelStateStore.save(strips, for: key)
        // While strip 4's level is going out the user mutes strip 4 and drops
        // strip 9 to -30 dB: the page saves both at once.
        unit.onWrite = { @MainActor [weak state] write in
            guard let state, write.request == 0xB0, write.value == 1, write.index == 4, write.data == [42] else { return }
            var edited: [MixerChannelState] = state.channelStateStore.load(key) ?? []
            guard !edited[4].isMuted else { return }
            edited[4].isMuted = true
            edited[9].level = -30
            state.channelStateStore.save(edited, for: key)
        }
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.last(0xB3, mixer: 1, strip: 4) == [1])
        #expect(unit.last(0xB0, mixer: 1, strip: 9) == [18])
        #expect(unit.last(0xB3, mixer: 1, strip: 3) == [0])
        // And the store still says what the user chose.
        let saved: [MixerChannelState] = state.channelStateStore.load(key) ?? []
        #expect(saved[4].isMuted && saved[9].level == -30)
    }

    @Test("a Master change made while Master and Software Return are being restored is what the unit ends on")
    func masterEditDuringRestoreWins() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-master", identity: 0xF2A0_0007)
        let preferences = state.mixerPreferences
        preferences.set(-10.0, forKey: "mixerMasterLevel_0")
        unit.onWrite = { write in
            // Mixer 2's Master going out: Mixer 1's was written a moment ago.
            guard write.request == 0xB0, write.value == 2, write.index == 33 else { return }
            if preferences.object(forKey: "mixerMasterLevel_0") as? Double == -10 {
                preferences.set(-20.0, forKey: "mixerMasterLevel_0")
            }
        }
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.last(0xB0, mixer: 1, strip: 33) == [28])
    }

    @Test("two restores of one connection never overlap: the later one starts over and finishes in order")
    func oneRestoreAtATime() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-serial", identity: 0xF2A0_0008)
        let first = Task { @MainActor in await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0) }
        // Let the first get into its strip writes, then start the second.
        while unit.writes.count < 20 { await Task.yield() }
        let second = Task { @MainActor in await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0) }
        await first.value
        await second.value
        let writes = unit.writes
        // The first was stopped before it routed anything; the second wrote
        // every strip and only then the routes.
        let lastMixer = try #require(writes.lastIndex { $0.isMixer })
        let firstMixerRoute = try #require(writes.firstIndex { $0.isMixerFedRoute })
        #expect(lastMixer < firstMixerRoute)
        #expect(writes.filter { $0.isMixerFedRoute }.count == 2)
        #expect(writes.filter { $0.isMixer }.count > 16 * 8 + 10)
        #expect(state.usbRestoreTask == nil)
    }

    @Test("speaker mode: the saved one, or Stereo when none is saved, on every restore")
    func speakerMode() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-speaker", identity: 0xF2A0_0009, routeMixer1ToLine12: false)
        let address = PropertyAddress(selector: .speakerOutputMode)
        #expect(usb.settingsStore.value(for: address) == nil)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes.filter { $0.isSpeakerMode }.map { $0.data } == [[2]])
        #expect(state.speakerOutputMode == 2)
        // A default is sent, not saved.
        #expect(usb.settingsStore.value(for: address) == nil)
        // The user picks 5.1; the next recovery puts that back.
        try await usb.setProperty(address, value: .uint32(6))
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes.last { $0.isSpeakerMode }?.data == [6])
        #expect(state.speakerOutputMode == 6)
    }

    @Test("connect restore, saved routing equal to what the helper just wrote: no route of an output or headphone is written")
    func unchangedRoutesAreNotRewritten() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-elide", identity: 0xF2A0_000B, routeMixer1ToLine12: false)
        // USB 1-2 to the first output pair, 3-4 to the second, ... as the helper routes them.
        state.peripheralRoutingCache(direction: "output").save([0: Set([0]), 1: Set([1]), 2: Set([2]), 3: Set([3])])
        let saved = state.cachedOutputRouteMap()
        try #require(!saved.isEmpty)
        for (destination, source) in saved {
            try #require(RecordingUnit.helperDirectTable.routes[destination] == source, "saved equals the helper's table at \(destination)")
        }
        unit.shadow = RecordingUnit.helperDirectTable
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes.filter { $0.isAudibleRoute }.map(\.data) == [])
        #expect(usb.restoreElidedWrites >= saved.count)
        // The mixers are still written in full; nothing else changed.
        #expect(unit.writes.filter { $0.isMixer }.count == 16 * 8 + 10)
        #expect(state.usbMixerIsWritten(0) && state.usbMixerIsWritten(1))
        // An older helper says nothing: every saved route is written, as before.
        unit.shadow = nil
        let before = unit.writes.count
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        let routes = unit.writes.dropFirst(before).filter { $0.isOutputRoute }.map { $0.data[0] }
        #expect(Set(routes) == Set(saved.keys))
    }

    @Test("connect: a saved optical format the unit already holds is not written again; one it does not hold is")
    func connectDigitalSettingsHeldAreNotRewritten() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, _, unit) = try makeState(uid: "order-digital-held", identity: 0xF2A0_000D, routeMixer1ToLine12: false)
        let card = state.cardLayout.card(atSlot: 0)
        try #require(card.hasOpticalPorts)
        state.rememberDigitalSetting(card.opticalFormatUsesInput ? .opticalInFormat : .opticalOutFormat, slot: 0, value: 0)
        try #require(state.rememberedDigitalSettings.writes(layout: state.cardLayout).count == 1)
        // The helper's configure has just put both boards on ADAT/SMUX.
        unit.shadow = RecordingUnit.helperDirectTable
        await state.reapplyDigitalSettings()
        #expect(unit.writes.filter { $0.request == 0x34 }.isEmpty, "no 0x34 while USB audio plays")
        // A unit left on S/PDIF gets the saved ADAT/SMUX.
        var spdif = RecordingUnit.helperDirectTable
        spdif.digital[0x3400] = 1
        unit.shadow = spdif
        await state.reapplyDigitalSettings()
        #expect(unit.writes.filter { $0.request == 0x34 }.map(\.data) == [[0]])
    }

    @Test("connect restore: a saved route the unit does not hold is written")
    func changedRouteIsWritten() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-elide-changed", identity: 0xF2A0_000C, routeMixer1ToLine12: false)
        // USB 3-4 to the first output pair: the helper put USB 1-2 there.
        state.peripheralRoutingCache(direction: "output").save([1: Set([0])])
        let saved = state.cachedOutputRouteMap()
        let changed = try #require(saved.min { $0.key < $1.key })
        try #require(RecordingUnit.helperDirectTable.routes[changed.key] != changed.value)
        unit.shadow = RecordingUnit.helperDirectTable
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        let written = unit.writes.filter { $0.isOutputRoute }.map(\.data)
        #expect(written.contains([changed.key, changed.value]))
        #expect(written.count == saved.count)
    }

    @Test("connect restore with the helper's table on the unit and Mixer 1 saved on Line 1/2: the pair is disabled before the strips and routed after them")
    func elisionKeepsTheSafetyOrder() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-elide-mixer", identity: 0xF2A0_000D)
        unit.shadow = RecordingUnit.helperDirectTable
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        let writes = unit.writes
        #expect(USBWriteLogChecker.violations(writes, onUnit: RecordingUnit.helperDirectTable.routes,
                                              strips: strips(state)) == [])
        let firstMixer = try #require(writes.firstIndex { $0.isMixer })
        let lastMixer = try #require(writes.lastIndex { $0.isMixer })
        let disabled = writes.prefix(firstMixer).filter { $0.isOutputRoute }.map(\.data)
        #expect(disabled == [[32, SymphonyIORoutingAddress.none], [33, SymphonyIORoutingAddress.none]])
        let mixerRoutes = writes.indices.filter { writes[$0].isMixerFedRoute }
        #expect(mixerRoutes.map { writes[$0].data } == [[32, 64], [33, 65]])
        #expect(mixerRoutes.allSatisfy { $0 > lastMixer })
        // The headphones were already on USB 1-2: not written.
        #expect(!writes.contains { $0.isHeadphoneRoute })
    }

    @Test("the input routing reset flag survives a failed write and is consumed by the next complete one")
    func inputRoutingFlagConsumedOnSuccess() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, usb, unit) = try makeState(uid: "order-flag", identity: 0xF2A0_000A, routeMixer1ToLine12: false)
        UserDefaults.standard.set(true, forKey: "routingMixerReset.pending.usbInputRouting")
        let failing = AtomicFlag()
        failing.set(true)
        unit.shouldFail = { $0.isInputRoute && failing.value }
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(RoutingMixerReset.isPending(.usbInputRouting))
        failing.set(false)
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(!RoutingMixerReset.isPending(.usbInputRouting))
        #expect(unit.writes.contains { $0.isInputRoute })
        // With the flag consumed and nothing saved, no input route is sent again.
        let count = unit.writes.filter { $0.isInputRoute }.count
        await state.restoreUSBMixerAfterRecovery(usb, helperMixer: 0)
        #expect(unit.writes.filter { $0.isInputRoute }.count == count)
    }
}
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func set(_ new: Bool) { lock.withLock { stored = new } }
}
