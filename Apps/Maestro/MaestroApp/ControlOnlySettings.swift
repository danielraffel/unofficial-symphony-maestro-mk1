import Foundation
import MaestroCore
import MaestroDevice
import SwiftUI

/// The existing 0x51 reply carries the lock byte and a big-endian measured rate.
struct ControlOnlyClock {
    let locked: Bool?
    let measuredRate: Int?
    let bytes: Data?
    let updates: SymphonyIOParameterUpdates?

    init?(_ reply: Data?, mode: USBMode, updates: SymphonyIOParameterUpdates?) {
        let validRateReply = reply.flatMap { $0.count == 5 && $0[0] <= 1 ? $0 : nil }
        guard validRateReply != nil || updates != nil else { return nil }
        self.bytes = reply
        self.updates = updates
        // SymphonyIO.cpp:6460-6471,6588-6598,2962-2968. In HD and Standalone
        // the external lock bit alone cannot distinguish an internal master from
        // a lost clock. The original reports Internal as locked in both modes.
        if mode == .proToolsHD || mode == .standalone {
            if let updates, let source = SymphonyIOClockSource(rawValue: updates.clockSource), source != .unknown {
                locked = ClockSourceMenu.isLocked(sourceKey: UInt32(source.rawValue), externalClockLocked: updates.externalClockLocked)
            } else { locked = nil }
        } else { locked = validRateReply.map { $0[0] == 1 } }
        let hz = validRateReply?.dropFirst().reduce(0) { ($0 << 8) | Int($1) } ?? 0
        measuredRate = updates.map { Int($0.measuredSampleRate) } ?? ((32_000...200_000).contains(hz) ? hz : nil)
    }
}

/// Values live for one helper attachment. Options are the bytes accepted by
/// this particular module/channel. A row exists only after a successful read.
struct ControlOnlySetting: Identifiable {
    let key: ControlOnlyKey
    var id: String { key.label }
    let revision = UUID()
    let area: NavigationArea
    let choices: [(UInt8, String)]
    var value: UInt8
    var frontPanelRead: USBControlRequest?
    var trimReadback: USBControlRequest?
    var validateTrim: (@MainActor (ControlOnlyConnection) async throws -> Void)?
    var unavailable: Set<UInt8> = []
    var retryOnFailure = false
    let edit: (@MainActor (UInt8, ControlOnlyEdit) async throws -> Void)?
    /// The setting's own read, when no other setting depends on it
    /// (`ControlOnlyKey.standsAlone`): all there is to read after an edit.
    var readback: USBControlRequest?

    var displayed: String { label(value) }
    func label(_ value: UInt8) -> String { choices.first { $0.0 == value }?.1 ?? "" }

    /// The value in a reply to `readback`, if it is one this row can have.
    func value(from reply: Data?) -> UInt8? {
        // A trim's reply is [1 when the level is the channel's own, trim].
        let byte = trimReadback == nil ? reply?.first : (reply?.first == 1 ? reply?.last : nil)
        return byte.flatMap { byte in choices.contains { $0.0 == byte } ? byte : nil }
    }
}

/// Recheck the attachment and wake generation between transfers in a user edit.
@MainActor
struct ControlOnlyEdit {
    let session: ControlOnlySession
    let unit: ControlOnlyConnection
    let current: () -> Bool
    let didRoute: (USBControlRequest) -> Void

    func write(_ request: USBControlRequest) async throws {
        guard current() else { throw DeviceConnectionError.notConnected }
        try await unit.userWrite(request)
    }

    func changeMainFormat(to selected: UInt8, validModes: [UInt8], state: AppState) async throws {
        let query = SymphonyIORequestBuilder.getSpeakerMode()
        guard let mode = try await unit.read(query).first, validModes.contains(mode) else {
            throw DeviceConnectionError.transportError("Main Output format could not be confirmed.")
        }
        guard mode != selected else { return }

        // SymphonyIO.cpp:5733-5790,6111-6118. Only a user format change
        // clears these switches. A failed read leaves that switch alone.
        var enabled: [ControlOnlySpeakerSwitch] = []
        if unit.supportsMainOutputClears {
            for control in ControlOnlySpeakerSwitch.allCases {
                guard current() else { throw DeviceConnectionError.notConnected }
                let request = try SymphonyIOPropertyMapper.buildReadRequest(for: control.address)
                guard (try? await unit.read(request).first) == 1 else { continue }
                if control == .mute {
                    guard current() else { throw DeviceConnectionError.notConnected }
                    let level = try SymphonyIOPropertyMapper.buildReadRequest(for: PropertyAddress(selector: .outputLevel))
                    guard let attenuation = try? await unit.read(level).first,
                          attenuation < SymphonyIOConstants.speakerVolumeMaximum else { continue }
                }
                enabled.append(control)
            }
        }

        // An ordinary read or readback never owns the gate. Once the clears
        // begin, finish the sequence on this attachment even if the calling
        // view goes away. A failed transfer still releases any queued pick.
        try Task.checkCancellation()
        guard current() else { throw DeviceConnectionError.notConnected }
        let prefix = state.controlPrefix(session)
        let writes = Task { @MainActor [enabled] in
            defer { state.finishControlOnlyFormatWrites(on: unit, session: session) }
            var unmuting = false
            do {
                for control in enabled {
                    if control == .mute { unmuting = true }
                    try await write(SymphonyIOPropertyMapper.buildWriteRequest(for: control.address, value: .bool(false)))
                }
                let format = PropertyAddress(selector: .speakerOutputMode)
                try await write(SymphonyIOPropertyMapper.buildWriteRequest(for: format, value: .uint32(UInt32(selected))))
            } catch {
                // The user is leaving a previously muted unit. Its last
                // write may have landed even if the reply never arrived.
                if unmuting, current() {
                    do {
                        try await write(SymphonyIOPropertyMapper.buildWriteRequest(
                            for: ControlOnlySpeakerSwitch.mute.address, value: .bool(true)))
                    } catch {
                        state.noteUSBEvent(prefix + "Symphony choice: could not confirm mute after a failed format change")
                    }
                }
                throw error
            }
        }
        session.formatWrites = writes
        try await writes.value
    }

    func setHeadphone(_ hp: SymphonyIOHeadphoneRouting.Headphone, pair: UInt8) async throws {
        // A verified read first: the helper's single-read check compares with
        // the previous reply, which with meters running is a meter word (often
        // zero, the same byte as "both headphones on the first pair").
        _ = try await unit.read(SymphonyIORequestBuilder.getHeadphoneAssignments())
        guard !session.requiresValidation || current() else { throw DeviceConnectionError.notConnected }
        let saved = try await unit.headphoneAssignmentForEdit()
        if session.requiresValidation { session.routingHeadphones.insert(hp) }
        try await write(SymphonyIORequestBuilder.setHeadphoneAssignments(
            hp1: hp == .headphone1 ? pair : saved & 15,
            hp2: hp == .headphone2 ? pair : saved >> 4))
        for route in hdHeadphoneRoutes(hp, pair: pair) {
            try await write(route)
            didRoute(route)
        }
    }

    func changeType(_ request: USBControlRequest, previous: UInt8, preamp: Bool,
                    inserts: [UInt32]?) async throws {
        let channel = request.index
        let mic = UInt8(AnalogInputLevel.mic.rawValue)
        let instrument = UInt8(AnalogInputLevel.instrument.rawValue)
        let target = request.data[0]
        // Read the new level's stored trim before anything is written, so a
        // failed read leaves the channel as it was.
        let levelWrite = try await withCarriedTrim(request)
        guard preamp else { return try await write(levelWrite) }
        let address = PropertyAddress(selector: .analogIOType, scope: .input, element: UInt32(channel))
        let old = previous == mic && target != mic
            ? mic : try await unit.read(SymphonyIOPropertyMapper.buildReadRequest(for: address))[0]
        if target != mic {
            // Safety departure, as in the USB and ThunderBridge pages
            // (InputViews.applyInputTypeChange): the original never turned
            // 48 V off here (fTurnOffPhantomPower is set and never read,
            // SymphonyIOBoard_MicPre8ch.cpp:403,423). Maestro does, and confirms it.
            if old == mic {
                let phantom = PropertyAddress(selector: .phantom, element: UInt32(channel))
                try await write(SymphonyIOPropertyMapper.buildWriteRequest(for: phantom, value: .bool(false)))
                guard current(), try await unit.read(SymphonyIOPropertyMapper.buildReadRequest(for: phantom))[0] == 0 else {
                    throw DeviceConnectionError.transportError("48 V could not be confirmed off.")
                }
            }
            if unit.supportsHeadphonesAndInserts, target != instrument {
                guard let inserts else { throw DeviceConnectionError.transportError("Insert assignments are unavailable.") }
                // As the original: every change to a line level frees the
                // insert and disables its return, whatever the old level, then
                // the type write. Its line-type branch returns before the group
                // reset (SymphonyIOBoard_MicPre8ch.cpp:447-466), so no group write.
                try await setInsert(0, channel: Int(channel), assignments: inserts)
            }
        }
        try await write(levelWrite)
        // As the original: a change to Mic or Instrument from another level
        // takes the channel out of its gain group after the type write
        // (SymphonyIOBoard_MicPre8ch.cpp:513-521). The firmware keeps the group
        // otherwise (SymphonyIOStateData.cpp:460-465). The original also re-sends
        // the stage's cached gain (UpdateMicPreGain); the unit keeps Mic and
        // Instrument gains apart, so Maestro does not.
        if target == mic || target == instrument, old != target {
            let group = PropertyAddress(selector: .groupID, element: UInt32(channel))
            try await write(SymphonyIOPropertyMapper.buildWriteRequest(for: group, value: .uint32(0)))
        }
    }

    /// The level write with the trim the unit has stored for the new level, as
    /// the original sends it, instead of the do-not-set byte (which the
    /// firmware would store as a 12.7 dB trim). Mic and Instrument keep 127.
    private func withCarriedTrim(_ request: USBControlRequest) async throws -> USBControlRequest {
        let target = request.data[0]
        let output = request.value & 0x8000 == 0
        guard output ? (target == 1 || target == 2)
                     : AnalogInputLevel(rawValue: UInt32(target))?.isPreampLevel == false else { return request }
        let query = USBControlRequest(direction: .read, request: request.request,
                                      value: request.value | UInt16(target), index: request.index, data: Data(count: 2))
        let reply = try await unit.read(query)
        guard reply.count == 2, current() else { throw DeviceConnectionError.notConnected }
        let trim = output ? OutputChannelLogic.carriedTrimByte(stored: reply[1])
                          : InputChannelLogic.carriedTrimByte(stored: reply[1],
                                                              level: AnalogInputLevel(rawValue: UInt32(target))!)
        return USBControlRequest(direction: .write, request: request.request, value: request.value,
                                 index: request.index, data: Data([target, trim]))
    }

    func setInsert(_ value: UInt8, channel: Int, assignments: [UInt32]) async throws {
        var updated = assignments
        updated[channel] = UInt32(value)
        for request in SymphonyIORequestBuilder.setInsertAssignments(insertPerChannel: updated) {
            try await write(request)
        }
        try await write(SymphonyIORequestBuilder.setInsertReturnEnable(channel: UInt16(channel), enabled: value != 0))
    }
}

private typealias Headphone = SymphonyIOHeadphoneRouting.Headphone

private func hdHeadphoneRoutes(_ hp: Headphone, pair: UInt8) -> [USBControlRequest] {
    let source = 2 * pair
    return [
        SymphonyIORequestBuilder.setAudioRoute(destination: hp.destinations.left, source: source),
        SymphonyIORequestBuilder.setAudioRoute(destination: hp.destinations.right, source: source + 1)
    ]
}

extension AppState {
    private func meterSourceKey(bank: Int, unit: ControlOnlyConnection, session: ControlOnlySession) -> String? {
        guard let report = session.report, report.token == unit.token,
              let identity = report.controlOnlyIdentity, identity != 0 else { return nil }
        if session.ambiguousMeterIdentities.contains(identity) { return nil }
        // A shared identity in the same mode cannot identify whose history this is.
        if controlOnlyPair != nil, controlOnlyUnits.contains(where: {
            $0.registryID != unit.registryID && $0.mode == unit.identifier.mode && $0.session?.identity == identity
        }) { return nil }
        let mode = unit.identifier.mode == .proToolsHD ? "proToolsHD" : "standalone"
        let scope = controlOnlySimulation == nil ? "" : "sim."
        return "controlOnlyMeterSource.v1.\(scope)\(String(identity, radix: 16)).\(mode).\(bank)"
    }

    func updateControlOnlyReport(_ report: XPCHelperVersionReply, unit: ControlOnlyConnection, session: ControlOnlySession) {
        session.report = report
        controlOnlyUnits = report.controlOnlyUnits
        if session === controlOnlySession { unitAIdentity = report.controlOnlyIdentity }
        let duplicateIdentities = Set(report.controlOnlyUnits.compactMap { $0.session?.identity })
            .filter { identity in
                report.controlOnlyUnits.filter { $0.session?.identity == identity }.count > 1
            }
        session.ambiguousMeterIdentities.formUnion(duplicateIdentities)
        if report.controlOnlyIdentity != nil {
            for (bank, value) in session.unidentifiedBankEdits {
                saveControlOnlyMeterSource(value.byte, bank: bank, unit: unit, session: session, at: value.date)
            }
        }
    }

    private func saveControlOnlyMeterSource(_ value: UInt8, bank: Int, unit: ControlOnlyConnection, session: ControlOnlySession, at date: Date = Date()) {
        if let key = meterSourceKey(bank: bank, unit: unit, session: session) {
            stateDefaults.set(Int(value), forKey: key)
            stateDefaults.set(date, forKey: key + ".date")
            session.unidentifiedBankEdits[bank] = nil
        } else {
            session.unidentifiedBankEdits[bank] = (value, date)
        }
    }

    @MainActor
    func refreshControlOnlySettings(_ unit: ControlOnlyConnection, recallAtConnect: Bool = true) async {
        await refreshControlOnlySettings(unit, session: controlOnlySession, recallAtConnect: recallAtConnect)
    }

    @MainActor
    func refreshControlOnlySettings(_ unit: ControlOnlyConnection, session: ControlOnlySession, recallAtConnect: Bool = true) async {
        guard controlOnlyPending == nil, session.connection(in: self) === unit, !hardwareWritesSuspended else { return }
        let generation = session.generation(in: self)
        let wake = wakeValidationGeneration
        session.busy = true
        defer { if session.connection(in: self) === unit, session.generation(in: self) == generation, wakeValidationGeneration == wake { session.busy = false } }

        func current() -> Bool {
            controlOnlyPending == nil && session.connection(in: self) === unit && session.generation(in: self) == generation && wakeValidationGeneration == wake && !hardwareWritesSuspended && !Task.isCancelled
        }
        var missing = false
        // One poll for "Not answering"; any answered request in it clears the count.
        defer { if current() { session.requestHealth?.recordPoll(success: !missing) } }
        var bankBytes: [UInt8]?
        func read(_ request: USBControlRequest) async -> Data? {
            guard current() else { return nil }
            let data = try? await unit.read(request)
            if data == nil { missing = true }
            if bankBytes == nil, request.request == SymphonyIOCommand.getCurrentPreferenceSettings.rawValue,
               let data, data.count == 4 { bankBytes = Array(data.prefix(2)) }
            return data
        }
        func card(_ slot: UInt16) async -> IOCardType? {
            guard let byte = await read(SymphonyIORequestBuilder.getOptionBoardType(slot: slot))?.first else { return nil }
            return IOCardType(rawValue: byte)
        }
        let first = await card(0)
        let second = await card(1)
        guard current() else { return }
        session.cards = (first, second)
        missing = missing || first == nil || second == nil
        let layout = CardLayout(slot1: first ?? .none, slot2: second ?? .none)
        var rows: [ControlOnlySetting] = []
        typealias Choices = [(UInt8, String)]
        let switches: Choices = [(0, "Off"), (1, "On")]
        func appendEdit(_ area: NavigationArea, _ key: ControlOnlyKey, _ choices: Choices, _ value: UInt8?,
                        frontPanelRead: USBControlRequest? = nil, trimReadback: USBControlRequest? = nil, validateTrim: (@MainActor (ControlOnlyConnection) async throws -> Void)? = nil, unavailable: Set<UInt8> = [], retryOnFailure: Bool = true,
                        query: USBControlRequest? = nil,
                        edit: @escaping @MainActor (UInt8, ControlOnlyEdit) async throws -> Void) {
            guard let value else { missing = true; return }
            guard choices.contains(where: { $0.0 == value }) else { return }
            rows.append(ControlOnlySetting(key: key, area: area, choices: choices, value: value,
                                           frontPanelRead: frontPanelRead, trimReadback: trimReadback, validateTrim: validateTrim, unavailable: unavailable, retryOnFailure: retryOnFailure, edit: edit,
                                           readback: key.standsAlone ? trimReadback ?? query : nil))
        }
        func append(_ area: NavigationArea, _ key: ControlOnlyKey, _ choices: Choices, _ value: UInt8?,
                    frontPanelRead: USBControlRequest? = nil, trimReadback: USBControlRequest? = nil,
                    unavailable: Set<UInt8> = [],
                    validateTrim: (@MainActor (ControlOnlyConnection) async throws -> Void)? = nil,
                    query: USBControlRequest? = nil,
                    write: @escaping (UInt8, ControlOnlyConnection) async throws -> USBControlRequest) {
            appendEdit(area, key, choices, value, frontPanelRead: frontPanelRead, trimReadback: trimReadback, validateTrim: validateTrim, unavailable: unavailable, retryOnFailure: false, query: query) { value, edit in
                try await edit.write(write(value, edit.unit))
            }
        }
        @discardableResult
        func property(_ area: NavigationArea, _ key: ControlOnlyKey, _ choices: Choices, _ address: PropertyAddress,
                      bool: Bool = false, frontPanel: Bool = false) async -> UInt8? {
            guard let query = try? SymphonyIOPropertyMapper.buildReadRequest(for: address),
                  let data = await read(query),
                  let decoded = try? SymphonyIOPropertyMapper.decodeResponse(
                    USBControlResponse(data: data, bytesTransferred: data.count), for: address) else { missing = true; return nil }
            let value = bool ? data.first : decoded.asUInt32.flatMap(UInt8.init(exactly:))
            guard let value else { missing = true; return nil }
            guard choices.contains(where: { $0.0 == value }) else { return nil }
            append(area, key, choices, value, frontPanelRead: frontPanel ? query : nil, query: query) { value, _ in
                try SymphonyIOPropertyMapper.buildWriteRequest(for: address,
                    value: bool ? .bool(value == 1) : .uint32(UInt32(value)))
            }
            return value
        }

        await refreshControlOnlyClock(unit, session: session)
        if session.clock == nil { missing = true }

        if unit.identifier.mode == .proToolsHD {
            let op = SymphonyIOCommand.proToolsStarSync.rawValue
            let query = USBControlRequest(direction: .read, request: op, data: Data(count: 1))
            let star = await read(query)?.first
            // SymphonyIO.cpp:1272,1863-1874 and SymphonyIOControl.cpp:922-955.
            append(.deviceSettings, .loopSync, [(0, "On"), (1, "Off")], star, query: query) { byte, _ in
                USBControlRequest(direction: .write, request: op, data: Data([byte]))
            }
        }
        let holds: Choices = [(0, "Off"), (1, "2 seconds"), (2, "Infinite")]
        await property(.deviceSettings, .peakHold, holds, PropertyAddress(selector: .peakHoldMode))
        await property(.deviceSettings, .overHold, holds + [(3, "Auto clear")], PropertyAddress(selector: .oversHoldMode))

        var meterBanks: [(bank: Int, address: PropertyAddress, reported: UInt8)] = []
        var savedHeadphones: [(Headphone, UInt8)] = []
        if unit.supportsMainOutputFormat {
            let mode = await read(SymphonyIORequestBuilder.getSpeakerMode())?.first
            if first != nil && second != nil {
                let modes = SpeakerOutputLogic.availableModes(analogOutputChannels: layout.analogOutputStripCount,
                                                             module1IsTwoBySix: layout.slot1 == .twoBySix)
                let choices = modes.map { (UInt8($0), SpeakerOutputLogic.name($0)) }
                appendEdit(.output, .mainFormat, choices, mode, retryOnFailure: false) { [weak self] selected, edit in
                    guard let self else { throw DeviceConnectionError.notConnected }
                    try await edit.changeMainFormat(to: selected, validModes: choices.map { $0.0 }, state: self)
                }
            }
            if unit.supportsMainOutputClears && !unit.supportsMonitor {
                for control in ControlOnlySpeakerSwitch.allCases {
                    guard let query = try? SymphonyIOPropertyMapper.buildReadRequest(for: control.address),
                          // Status only: an unanswered switch read must not start the 15 s
                          // re-read cycle. The format change reads these fresh itself.
                          let byte = await read(query)?.first, byte <= 1 else { continue }
                    rows.append(ControlOnlySetting(key: .speakerSwitch(control), area: .output,
                                                   choices: switches, value: byte, edit: nil))
                }
            }
        }
        if unit.supportsMonitor {
            let levels = ControlOnlyMonitor.levels
            let mutes = ControlOnlyMonitor.mutes
            let speaker: [AudioPropertySelector] = [.outputLevel, .outputMute, .outputDim, .outputSumToMono, .activeSpeakerSet]
            for selector in levels + ControlOnlyMonitor.switches + [.activeSpeakerSet] {
                if speaker.contains(selector) && layout.analogOutputStripCount == 0 { continue }
                let address = PropertyAddress(selector: selector)
                guard let query = try? SymphonyIOPropertyMapper.buildReadRequest(for: address) else { continue }
                let isLevel = levels.contains(selector)
                let choices: Choices
                if isLevel { choices = (0...64).map { (UInt8($0), "\(-$0) dB") } }
                else if selector == .activeSpeakerSet { choices = (1...7).map { (UInt8($0), String($0)) } }
                else { choices = switches }
                let value = await read(query)?.first
                appendEdit(.output, ControlOnlyMonitor.key(selector), choices, value,
                           frontPanelRead: isLevel || mutes.contains(selector) ? query : nil,
                           retryOnFailure: false, query: query) { selected, edit in
                    if let output = mutes.firstIndex(of: selector) {
                        let level = levels[output]
                        let levelRead = try SymphonyIOPropertyMapper.buildReadRequest(for: PropertyAddress(selector: level))
                        guard try await edit.unit.read(levelRead)[0] < 64 else { return }
                    }
                    let property: PropertyValue = isLevel || selector == .activeSpeakerSet
                        ? .uint32(UInt32(selected)) : .bool(selected != 0)
                    try await edit.write(SymphonyIOPropertyMapper.buildWriteRequest(for: address, value: property))
                }
            }
        }
        // A missing slot reply is unknown, so never derive strips from the audio-mode cache.
        if first != nil && second != nil {
            var assignments: [UInt32]?
            if unit.supportsHeadphonesAndInserts, layout.slot2 == .micPre8 {
                var table = Array(repeating: UInt32(0), count: 8)
                var complete = true
                for insert in 0..<8 {
                    let address = PropertyAddress(selector: .insertID, element: UInt32(insert))
                    guard let request = try? SymphonyIOPropertyMapper.buildReadRequest(for: address, controlOnlyInserts: true),
                          let mask = await read(request)?.first, mask.nonzeroBitCount <= 1 else {
                        complete = false
                        missing = true
                        continue
                    }
                    if mask != 0 { table[mask.trailingZeroBitCount] = UInt32(insert + 1) }
                }
                if complete { assignments = table }
            }
            if SymphonyIOPropertyMapper.allowFrontPanelMeterWrites {
                for bank in 1...2 {
                    let address = PropertyAddress(selector: .metersShowInput, element: UInt32(bank))
                    if let bankBytes { meterBanks.append((bank, address, bankBytes[bank - 1])) }
                }
            }
            for (slot, board) in [layout.slot1, layout.slot2].enumerated() {
                let number = UInt32(slot)
                if board.hasOpticalPorts {
                    await property(.deviceSettings, .optical(slot), [(0, "ADAT"), (1, "S/PDIF")],
                                   PropertyAddress(selector: .opticalInFormat, element: number))
                }
                if board.hasSPDIFCoax {
                    let inputs = layout.spdifOptions(slot: slot, isInput: true)
                    let outputs = OutputChannelLogic.mirrorOptions(layout.spdifOptions(slot: slot, isInput: false))
                    await property(.input, .coax(.input, slot), inputs.map { (UInt8($0.id), $0.name) },
                                   PropertyAddress(selector: .spdifReplaceID, scope: .input, element: number))
                    await property(.output, .coax(.output, slot), outputs.map { (UInt8($0.id), $0.name) },
                                   PropertyAddress(selector: .spdifMirrorID, scope: .output, element: number))
                }
            }
            for input in [true, false] {
                let area: NavigationArea = input ? .input : .output
                let count = input ? layout.analogInputStripCount : layout.analogOutputStripCount
                for channel in 0..<count {
                    guard current() else { return }
                    func key(_ field: ControlOnlyChannelField) -> ControlOnlyKey { .channel(area, channel, field) }
                    func addr(_ selector: AudioPropertySelector) -> PropertyAddress {
                        PropertyAddress(selector: selector, scope: input ? .input : .output, element: UInt32(channel))
                    }
                    let pre = input && layout.slot2 == .micPre8 && channel < min(8, layout.slot1.analogInputChannels)
                    let levels = input ? InputChannelLogic.analogLevelOptions(number: channel + 1, micPreBacked: pre)
                                       : [.plus4dBu, .minus10dBV]
                    let analog = addr(.analogIOType)
                    let levelRead = try? SymphonyIOPropertyMapper.buildReadRequest(for: analog)
                    guard let levelRead, let byte = await read(levelRead)?.first else { missing = true; continue }
                    guard let level = AnalogInputLevel(rawValue: UInt32(byte)), levels.contains(level) else { continue }
                    appendEdit(area, key(.level), levels.map { (UInt8($0.rawValue), $0.displayName) }, byte,
                               retryOnFailure: pre && unit.supportsHeadphonesAndInserts) { [assignments] v, edit in
                        let request = SymphonyIORequestBuilder.setAnalogReferenceLevel(channel: UInt16(channel), isOutput: !input, type: v)
                        try await edit.changeType(request, previous: byte, preamp: pre, inserts: assignments)
                    }
                    var digital: UInt8?
                    if !input || InputChannelLogic.digitalRefVisibility(for: level) == .enabled {
                        digital = await property(area, key(.digital),
                            (0...5).map { (UInt8($0), "\(-20 + 2 * $0) dBFS") }, addr(.digitalRefLevel))
                    }
                    if let spec = InputChannelLogic.trimRange(for: level), input || digital != nil {
                        let range = input ? spec.range : OutputChannelLogic.trimRange(digitalRefLevel: UInt32(digital ?? 0)).range
                        let query = USBControlRequest(direction: .read, request: SymphonyIOCommand.analogReferenceLevel.rawValue,
                            value: levelRead.value | UInt16(byte), index: levelRead.index, data: Data(count: 2))
                        let trimReply = await read(query)
                        if trimReply == nil { missing = true }
                        if let trim = trimReply, trim[0] == 1 {
                            // Whole steps, not dB: adding 0.1 up from -2.0 rounds
                            // past 0.0, which left 0 dB out of the -2...0 range an
                            // output has at -20 dBFS and hid its trim.
                            let steps = Int((range.lowerBound / spec.step).rounded())...Int((range.upperBound / spec.step).rounded())
                            var choices: Choices = steps.map {
                                (UInt8(bitPattern: Int8($0)), String(format: "%.1f dB", Double($0) * spec.step))
                            }
                            // The unit can hold a trim outside the range: the
                            // 12.7 dB an earlier Maestro left (`carriedTrimByte`),
                            // or a rise kept when the output's digital reference
                            // went to -20 dBFS. Shown as it is, so that it can be
                            // seen and reset, but it cannot be chosen.
                            let inRange = choices.contains { $0.0 == trim[1] }
                            if !inRange {
                                choices.append((trim[1], String(format: "%.1f dB", Double(Int8(bitPattern: trim[1])) * spec.step)))
                            }
                            append(area, key(.trim), choices, trim[1], trimReadback: query,
                                   unavailable: inRange ? [] : [trim[1]], validateTrim: { connection in
                                guard try await connection.read(levelRead).first == byte else { throw DeviceConnectionError.notConnected }
                            }) { value, _ in
                                SymphonyIORequestBuilder.setAnalogReferenceLevel(channel: UInt16(channel),
                                    isOutput: !input, type: byte, trimValue: value)
                            }
                        }
                    }
                    guard input else { continue }
                    let soft = InputChannelLogic.softLimitOptions(card: layout.cardForAnalogInputStrip(channel))
                    await property(area, key(.softLimit), soft.map { (UInt8($0.value), $0.name) }, addr(.softLimit))
                    if pre && level.isPreampLevel {
                        if unit.supportsHeadphonesAndInserts {
                            if let assignments {
                                let occupied = Set(assignments.enumerated().compactMap { index, id in
                                    index != channel && id != 0 ? UInt8(id) : nil
                                })
                                let choices: Choices = [(0, "None")] + (1...8).map { (UInt8($0), String($0)) }
                                appendEdit(area, key(.insert), choices, UInt8(assignments[channel]), unavailable: occupied) { v, edit in
                                    try await edit.setInsert(v, channel: channel, assignments: assignments)
                                }
                            }
                            await property(area, key(.insertReturn), switches, addr(.insertReturnEnable), bool: true)
                        }
                        let maxGain = level == .mic ? 85 : 65
                        await property(area, key(.gain), (0...maxGain).map { (UInt8($0), "\($0) dB") },
                                       addr(InputChannelLogic.gainSelector(for: level)), frontPanel: true)
                        await property(area, key(.phase), switches, addr(.phaseReverse), bool: true)
                        await property(area, key(.hpf), switches, addr(.highPassFilter), bool: true)
                        if level == .mic {
                            await property(area, key(.phantom), switches, addr(.phantom), bool: true)
                        }
                        await property(area, key(.group), InputChannelLogic.groupOptions().map { (UInt8($0.0), $0.1) },
                                       addr(.groupID))
                    }
                }
            }
            if unit.supportsHeadphonesAndInserts, unit.identifier.mode == .proToolsHD,
               layout.slot1.totalOutputChannels + layout.slot2.totalOutputChannels > 0,
               let packed = await read(SymphonyIORequestBuilder.getHeadphoneAssignments())?.first {
                let choices: Choices = layout.headphoneSources.map { (UInt8($0.id), $0.name) }
                for hp in Headphone.allCases {
                    let pair = hp == .headphone1 ? packed & 15 : packed >> 4
                    let fitted = choices.contains { $0.0 == pair }
                    if fitted { savedHeadphones.append((hp, pair)) }
                    let options = fitted ? choices : choices + [(pair, "Unavailable output pair \(pair + 1)")]
                    appendEdit(.output, .headphone(hp.rawValue + 1), options, pair,
                               unavailable: fitted ? [] : [pair]) { selected, edit in
                        try await edit.setHeadphone(hp, pair: selected)
                    }
                }
            }
        }
        guard current() else { return }
        session.latestBanks = bankBytes
        if session.connectBanks == nil {
            session.connectBanks = bankBytes ?? []
            let bytes = bankBytes?.map { String(format: "%02X", $0) }.joined(separator: " ") ?? "not read"
            noteUSBEvent(controlPrefix(session) + "Control-only connect 0xDE bank bytes: " + bytes)
        }
        if !meterBanks.isEmpty {
            let choices: Choices = SymphonyIOFrontPanelMeterSource.allCases.compactMap { source in
                layout.hasMeterSource(UInt32(source.rawValue)) ? (source.rawValue, Self.bankLabel(source.rawValue)) : nil
            }
            for (bank, address, reported) in meterBanks {
                guard current() else { return }
                let setSource: @MainActor (UInt8, ControlOnlyEdit) async throws -> Void = { value, edit in
                    try await edit.write(SymphonyIOPropertyMapper.buildWriteRequest(for: address, value: .uint32(UInt32(value))))
                }
                appendEdit(.deviceSettings, .bank(bank), choices, reported, retryOnFailure: false, edit: setSource)
            }
        }
        guard current() else { return }
        session.rows = rows
        for (hp, pair) in savedHeadphones {
            if session.routingHeadphones.contains(hp) {
                // The other unit left while this source was being changed.
                session.appliedRoutes[hp.destinations.left] = nil
                session.appliedRoutes[hp.destinations.right] = nil
            }
            if session.appliedRoutes[hp.destinations.left] != nil &&
               session.appliedRoutes[hp.destinations.right] != nil { continue }
            // Needs only the card reads and this headphone's 0x54 read (both
            // behind savedHeadphones), as the original: an unrelated setting
            // the unit does not answer must not keep the saved source from
            // being put back.
            guard recallAtConnect else { missing = true; continue }
            for route in hdHeadphoneRoutes(hp, pair: pair) {
                guard current() else { return }
                let destination = route.data[0], source = route.data[1]
                if session.appliedRoutes[destination] == source { continue }
                do {
                    try await unit.userWrite(route)
                    guard current() else { return }
                    session.connectRoutes[destination] = true
                    noteHDHeadphoneRoute(route, token: unit.token, session: session)
                    if destination == hp.destinations.right { session.routingHeadphones.remove(hp) }
                } catch {
                    guard current() else { return }
                    session.connectRoutes[destination] = false
                    missing = true
                    break
                }
            }
        }
        guard current() else { return }
        if missing || rows.isEmpty {
            if controlOnlyPair != nil { session.retryCount += 1 }
            session.retryDelay = min(15, max(2, 2 * session.retryDelay))
            session.retryAt = controlOnlyNow() + Double(session.retryDelay)
        } else {
            session.retryDelay = 0
            session.retryAt = .infinity
        }
        session.panelPollAt = controlOnlyNow() + 10

        if !missing, !rows.isEmpty { session.recordFullSettingsRead(now: controlOnlyNow()) }

        // Only after a complete settings pass. Keep optional version failures
        // out of read(), which schedules a retry for missing settings.
        guard !missing, !rows.isEmpty, session.attachmentToken == unit.token,
              let report = session.report, report.token == unit.token, report.controlOnlyFPGAVersions,
              session.fpgaVersions == nil else { return }
        session.fpgaVersions = SymphonyVersions()
        for component in SymphonyVersions.componentsToRead(slot1: first, slot2: second) where component != .overall {
            guard current(), unit.isConnected else { return }
            let request = USBControlRequest(direction: .read, request: SymphonyIOCommand.symphonyIOVersion.rawValue,
                                            value: 0, index: UInt16(component.rawValue), data: Data(count: SymphonyVersionReply.byteCount))
            let bytes = try? await unit.read(request)
            guard current(), unit.isConnected else { return }
            session.fpgaVersions?.replies[component] = bytes.flatMap(SymphonyVersionReply.init(data:))
        }
    }

    private func noteHDHeadphoneRoute(_ route: USBControlRequest, token: UInt64, session: ControlOnlySession) {
        guard session.attachmentToken == token else { return }
        session.appliedRoutes[route.data[0]] = route.data[1]
    }

    @MainActor
    private func refreshControlOnlyClock(_ unit: ControlOnlyConnection, session: ControlOnlySession) async {
        let wake = wakeValidationGeneration
        let generation = session.generation(in: self)
        func current() -> Bool {
            controlOnlyPending == nil && session.connection(in: self) === unit
                && (!session.requiresValidation || session.generation(in: self) == generation) && wakeValidationGeneration == wake && !hardwareWritesSuspended && !Task.isCancelled
        }
        guard current() else { return }
        // One request, as the original. In every mode it took the clock
        // from 0x28 alone (SymphonyIO.cpp:6459-6471) and never sent 0x51, whose
        // answer 0x28 already carries. Sending 0x51 every ten seconds as well
        // ended with the unit answering nothing until it was switched off and on
        // (one Symphony with no Avid card, three runs, 2026-12-29).
        var rate: Data?
        var updates: SymphonyIOParameterUpdates?
        if unit.supportsClockUpdates {
            if let bytes = try? await unit.read(SymphonyIOParameterUpdates.readRequest) {
                updates = SymphonyIOParameterUpdates(data: bytes)
            }
        } else {
            rate = try? await unit.read(SymphonyIORequestBuilder.getClockRateAndLock())
        }
        if current() {
            let clock = ControlOnlyClock(rate, mode: unit.identifier.mode, updates: updates)
            session.clock = clock
            if let clock { session.recordClock(clock) }
        }
    }

    @MainActor
    func refreshControlOnlyFrontPanel(_ unit: ControlOnlyConnection) async {
        await refreshControlOnlyFrontPanel(unit, session: controlOnlySession)
    }

    @MainActor
    func refreshControlOnlyFrontPanel(_ unit: ControlOnlyConnection, session: ControlOnlySession) async {
        let wake = wakeValidationGeneration
        let generation = session.generation(in: self)
        func current() -> Bool {
            controlOnlyPending == nil && session.connection(in: self) === unit
                && (!session.requiresValidation || session.generation(in: self) == generation) && wakeValidationGeneration == wake && !hardwareWritesSuspended && !Task.isCancelled
        }
        session.busy = true
        session.readingBack = true
        var pollSucceeded = false
        defer { if current() { session.requestHealth?.recordPoll(success: pollSucceeded) } }
        defer {
            if session.connection(in: self) === unit, wakeValidationGeneration == wake,
               !session.requiresValidation || session.generation(in: self) == generation { session.busy = false }
        }
        session.panelPollAt = controlOnlyNow() + 10
        let area = selectedArea
        await refreshControlOnlyClock(unit, session: session)
        pollSucceeded = session.clock != nil
        guard area == .input || (area == .output && unit.supportsMonitor) else { return }
        let gains = session.rows.filter { $0.frontPanelRead != nil && ($0.area == area || $0.area == .output) }
        for row in gains {
            guard current(), selectedArea == area, usbMeterWindowVisible(), let query = row.frontPanelRead else { return }
            let value = try? await unit.read(query).first
            guard current(), let index = session.rows.firstIndex(where: { $0.revision == row.revision }) else { return }
            if let value, row.choices.contains(where: { $0.0 == value }) {
                session.rows[index].value = value
            } else {
                session.rows.remove(at: index)
                session.retryAt = min(session.retryAt, controlOnlyNow() + 2)
            }
        }
    }

    @MainActor
    func editControlOnly(_ row: ControlOnlySetting, to value: UInt8, on unit: ControlOnlyConnection) async {
        await editControlOnly(row, to: value, on: unit, session: controlOnlySession)
    }

    @MainActor
    func editControlOnly(_ row: ControlOnlySetting, to value: UInt8, on unit: ControlOnlyConnection, session: ControlOnlySession) async {
        guard let row = await rowWhenReadable(row, on: unit, session: session) else { return }
        guard controlOnlyPending == nil, session.connection(in: self) === unit, !session.busy, session.levelGesture == nil, !hardwareWritesSuspended, session.isActive(in: self),
              session.rows.contains(where: { $0.revision == row.revision }),
              let apply = row.edit, !row.unavailable.contains(value), row.choices.contains(where: { $0.0 == value }) else { return }
        if let selector = (ControlOnlyMonitor.levels + ControlOnlyMonitor.switches + [.activeSpeakerSet])
            .first(where: { ControlOnlyMonitor.key($0) == row.key }) {
            guard let page = ControlOnlyPage(self, session: session),
                  ControlOnlyMonitor.permits(selector, value: value, format: page.reading(.speakerOutputMode),
                                             analog: page.layout?.analogOutputStripCount ?? 0) else { return }
        }
        session.supersedeKnob(row.key)
        session.busy = true
        let wake = wakeValidationGeneration
        let generation = session.generation(in: self)
        func current() -> Bool {
            let finishing = row.key == .mainFormat && session.formatWrites != nil
            return (controlOnlyPending == nil || finishing) && session.connection(in: self) === unit
                && (session.generation(in: self) == generation || (session.requiresValidation && finishing))
                && wakeValidationGeneration == wake && !hardwareWritesSuspended
        }
        let prefix = controlPrefix(session)
        var acknowledged = false
        do {
            let edit = ControlOnlyEdit(session: session, unit: unit, current: current) { route in
                self.noteHDHeadphoneRoute(route, token: unit.token, session: session)
            }
            try await row.validateTrim?(unit)
            try await apply(value, edit)
            if current() {
                acknowledged = true
                session.failedEdits[row.id] = nil
                if case let .bank(bank) = row.key { saveControlOnlyMeterSource(value, bank: bank, unit: unit, session: session) }
            }
        } catch {
            // The saved assignment may already match the menu even if a later
            // crosspoint failed. Leave the user a way to finish the operation.
            if current(), row.retryOnFailure { session.failedEdits[row.id] = value }
        }
        if current(), case .headphone = row.key { session.routingHeadphones.removeAll() }
        if !prefix.isEmpty {
            session.editCount += 1
            noteUSBEvent(prefix + "\(row.id) edit \(acknowledged ? "acknowledged" : "unconfirmed")")
        }
        guard current() else { return }
        session.readingBack = true
        // A switch or menu nothing else depends on: read it back and no more.
        // The full re-read takes about a second, which held up the control and
        // ignored every other click (a tester, 1.0.15).
        if acknowledged, let query = row.readback {
            let reply = try? await unit.read(query)
            guard current() else { return }
            if let read = row.value(from: reply), let i = session.rows.firstIndex(where: { $0.revision == row.revision }) {
                session.rows[i].value = read
                session.busy = false
                return
            }
        } else if acknowledged {
            session.chosen = (row.key, value)
        }
        await refreshControlOnlySettings(unit, session: session, recallAtConnect: false)
        if current(), case let .bank(bank) = row.key {
            let readback = session.latestBanks?[bank - 1]
            noteUSBEvent(prefix + "Meter bank \(bank) edit: wrote \(value) (\(acknowledged ? "acknowledged" : "unconfirmed")), read-back \(readback.map(String.init) ?? "not read")")
        }
    }

    /// `row` as it is once the reads in progress have ended: they may have
    /// replaced it. nil when the unit or the setting went away meanwhile, or a
    /// later edit of the same setting is waiting too.
    @MainActor
    private func rowWhenReadable(_ row: ControlOnlySetting, on unit: ControlOnlyConnection,
                                 session: ControlOnlySession) async -> ControlOnlySetting? {
        guard session.busy, session.readingBack else { return row }
        let generation = session.generation(in: self)
        let wake = wakeValidationGeneration
        let id = UUID()
        session.waitingEdits[row.key] = id
        defer { if session.waitingEdits[row.key] == id { session.waitingEdits[row.key] = nil } }
        let deadline = ContinuousClock.now + .seconds(5)
        // Until nothing at all is going on: another waiting edit may go first.
        while session.busy || session.levelGesture != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
            guard session.waitingEdits[row.key] == id, session.connection(in: self) === unit,
                  session.generation(in: self) == generation, wakeValidationGeneration == wake,
                  !hardwareWritesSuspended, !Task.isCancelled else { return nil }
        }
        // A trim or gain of another level counts in other steps, so a value
        // chosen for the level before a change must not reach the new one.
        return session.rows.first {
            $0.key == row.key && $0.trimReadback?.value == row.trimReadback?.value
                && $0.frontPanelRead?.request == row.frontPanelRead?.request
        }
    }

    @MainActor
    func resetControlOnlyTrims(_ area: NavigationArea, on unit: ControlOnlyConnection) async {
        await resetControlOnlyTrims(area, on: unit, session: controlOnlySession)
    }

    @MainActor
    func resetControlOnlyTrims(_ area: NavigationArea, on unit: ControlOnlyConnection, session: ControlOnlySession) async {
        guard controlOnlyPending == nil, session.connection(in: self) === unit, !hardwareWritesSuspended, !session.busy, session.levelGesture == nil else { return }
        let wake = wakeValidationGeneration
        let generation = session.generation(in: self)
        func current() -> Bool {
            controlOnlyPending == nil && session.connection(in: self) === unit
                && (!session.requiresValidation || session.generation(in: self) == generation)
                && wakeValidationGeneration == wake && !hardwareWritesSuspended
        }
        let changed = session.rows.filter {
            if case let .channel(side, _, .trim) = $0.key, side == area {
                session.supersedeKnob($0.key)
                return $0.value != 0
            }
            return false
        }
        guard !changed.isEmpty else { return }
        session.busy = true
        for row in changed {
            let edit = ControlOnlyEdit(session: session, unit: unit, current: {
                current() && (!session.requiresValidation || session.rows.contains { $0.revision == row.revision })
            }, didRoute: { _ in })
            guard !session.requiresValidation || edit.current() else { return }
            do {
                try await row.validateTrim?(unit)
                try await row.edit?(0, edit)
            }
            catch { break }
        }
        guard current() else { return }
        session.readingBack = true
        await refreshControlOnlySettings(unit, session: session, recallAtConnect: false)
    }

    private static func bankLabel(_ raw: UInt8) -> String {
        guard let source = SymphonyIOFrontPanelMeterSource(rawValue: raw) else { return "Unknown" }
        return "\(source.isAnalog ? "Analog" : "Digital") \(source.isInput ? "in" : "out") \(source.firstChannel)–\(source.firstChannel + 7)"
    }

    /// What the Copy buttons give for a control-only unit: what it is, not
    /// the helper and register detail that Diagnostics records.
    var controlOnlySummary: String? {
        if let pair = controlOnlyPair { return pairReport(pair, detailed: false) }
        if controlOnlyUnits.count >= 2,
           controlOnlyPending != nil || controlOnlyWaiting?.shown == true {
            let selected = controlOnlyPending?.unit.registryID ?? controlOnlyWaiting?.selected
            let list = controlOnlyUnits.enumerated().map { index, item in
                let markers = [item.isCurrent ? "current" : nil,
                               selected == item.registryID ? "selected" : nil].compactMap { $0 }
                let suffix = markers.isEmpty ? "" : " (\(markers.joined(separator: ", ")))"
                return "Symphony \(index + 1): \(item.mode.modeDescription)\(suffix)"
            }.joined(separator: "; ")
            let selectedName = selected.flatMap { id in
                controlOnlyUnits.firstIndex { $0.registryID == id }.map { "Symphony \($0 + 1)" }
            } ?? "none"
            return "Units: \(list)\nSelected: \(selectedName)"
        }
        guard controlOnlyPending == nil, isControlOnlyUnit, let unit = controlOnly, let report = controlOnlyReport else { return nil }
        let units = controlOnlyUnits.count >= 2 ? controlOnlyUnits.enumerated().map { index, item in
            "Symphony \(index + 1): \(item.mode.modeDescription)\(item.isCurrent ? " (current)" : "")"
        } : []
        let lines = (units.isEmpty ? [] : ["Units: \(units.joined(separator: "; "))"]) +
            ["Mode: \(unit.identifier.mode.modeDescription)",
             String(format: "USB product ID: 0x%02X", unit.identifier.productID),
             "Firmware: \(report.firmware ?? "unavailable")",
             "Cards: \(controlOnlyCards.0?.productName ?? "unavailable") / \(controlOnlyCards.1?.productName ?? "unavailable")"]
        return lines.joined(separator: "\n")
    }

    var controlOnlyDiagnostics: String? {
        if let pair = controlOnlyPair { return pairReport(pair, detailed: true) }
        if controlOnlyUnits.count >= 2,
           (controlOnlyPending != nil || controlOnlyWaiting?.shown == true),
           let summary = controlOnlySummary {
            return summary
        }
        guard isControlOnlyUnit, let unit = controlOnly, let report = controlOnlyReport,
              let summary = controlOnlySummary else { return nil }
        var lines = [summary]
        lines.append("Helper version: \(report.version); token: \(report.token == 0 ? "zero" : "non-zero")")
        lines += controlDetails(unit, session: controlOnlySession)
        lines.append("Refused helper requests since launch: \(report.controlOnlyRefusedRequests)")
        lines += report.refusals.keys.sorted().map { "\($0): \(report.refusals[$0] ?? 0)" }
        return lines.joined(separator: "\n")
    }

    private func controlDetails(_ unit: ControlOnlyConnection, session: ControlOnlySession) -> [String] {
        var lines: [String] = []
        if !unit.supportsClockUpdates {   // otherwise never asked for
            let bytes = session.clock?.bytes?.map { String(format: "%02X", $0) }.joined(separator: " ")
            lines.append("0x51: \(bytes ?? "not read")")
        }
        if unit.supportsClockUpdates || unit.identifier.mode == .proToolsHD {
            let packet = session.clock?.updates.map { "source \($0.clockSource), external lock \($0.externalClockLocked ? 1 : 0), measured \($0.measuredSampleRate) Hz" }
            lines.append("0x28: \(packet ?? "not read")")
        }
        if unit.identifier.mode == .proToolsHD {
            if unit.supportsHeadphonesAndInserts {
                let confirmed = session.connectRoutes.values.filter { $0 }.count
                lines.append("HD headphone source re-write: \(confirmed) of 4 destinations confirmed")
                for destination in session.connectRoutes.keys.sorted() where session.connectRoutes[destination] == false {
                    lines.append("HD headphone source re-write: failed destination \(destination)")
                }
            } else { lines.append("HD headphone source re-write: helper does not support it") }
        }
        func describe(_ byte: UInt8) -> String { "\(Self.bankLabel(byte)) (raw \(byte))" }
        for bank in 1...2 {
            let key = meterSourceKey(bank: bank, unit: unit, session: session)
            let pending = session.unidentifiedBankEdits[bank]
            let byte = pending?.byte ?? key.flatMap { stateDefaults.object(forKey: $0) as? Int }.flatMap(UInt8.init(exactly:))
            let date = pending?.date ?? key.flatMap { stateDefaults.object(forKey: $0 + ".date") as? Date }
            let saved = byte.map { describe($0) + " at " + (date?.formatted() ?? "unknown time") }
            lines.append("Bank \(bank) last set in Maestro: \(saved ?? "no recorded edit")")
            let reported = session.connectBanks.flatMap { $0.indices.contains(bank - 1) ? $0[bank - 1] : nil }
            lines.append("Bank \(bank) unit reported at connect: \(reported.map(describe) ?? "not read")")
        }
        if let hz = session.clock?.measuredRate { lines.append("Measured rate: \(hz) Hz") }
        lines += session.rows.map { "\($0.id): \($0.displayed)" }
        return lines
    }

    private func pairReport(_ pair: ControlOnlyPair, detailed: Bool) -> String {
        var lines: [String] = []
        if detailed {
            lines.append("System · Helper version: \(pair.version), listing: \(pair.missed ? "cached" : "current"), total refusals: \(pair.refusals)")
        }
        for (index, row) in controlOnlyUnits.prefix(2).enumerated() {
            let slot: DeviceUnit = index == 0 ? .a : .b
            let prefix = controlMeterPrefix(slot)
            let state = row.session?.state.rawValue ?? "listed"
            let selected = selectedUnit == slot ? " (selected)" : ""
            lines.append(prefix + "Mode: \(row.mode.modeDescription) · \(state)\(selected)")
            guard detailed else { continue }
            lines.append(prefix + String(format: "USB product ID: 0x%02X", row.productID)
                         + " · attachment \(row.session?.attachment ?? 0)")
            lines.append(prefix + "Firmware: \(row.session?.firmware ?? "unavailable")")
            lines.append(prefix + "Refused helper requests: \(row.session?.refusedRequests ?? 0)")
            guard let session = controlOnlySession(for: slot), let unit = session.connection(in: self),
                  unit.token == row.session?.sessionToken else {
                lines.append(prefix + "Waiting for a response. Cards, clock, banks, headphone routes and meters unavailable.")
                continue
            }
            let cards = session.cards
            lines.append(prefix + "Cards: \(cards.0?.productName ?? "unavailable") / \(cards.1?.productName ?? "unavailable")")
            let delay = session.firstReadyDelay.map { String(format: "%.3f s", $0) } ?? "unavailable"
            lines.append(prefix + "First ready: \(delay), retries: \(session.retryCount), retry delay: \(session.retryDelay) s, edits: \(session.editCount)")
            lines += controlDetails(unit, session: session).map { prefix + $0 }
            if unit.identifier.mode == .standalone { lines.append(prefix + "Headphone routes: stored in unit") }
            let stats = session.meterPoll?.summary ?? "unsupported"
            lines.append(prefix + "Control-only meter reads: \(stats), unavailable=\(session.metersUnavailable)")
        }
        return lines.joined(separator: "\n")
    }
}
