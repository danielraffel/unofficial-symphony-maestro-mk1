import Foundation
import Testing
@testable import MaestroApp
import MaestroCore
import MaestroDevice

/// A USB unit that answers headphone mute reads (0x24, wIndex = headphone)
/// and the restore's decoy read (0xDB, "none" = 2), and takes mute writes.
private final class MuteUnit: XPCTransport, @unchecked Sendable {
    static let identity: UInt64 = 0x4D55_5445_0001

    struct Note: Equatable {
        let identity: UInt64
        let index: UInt64
        let attenuation: UInt64?
        let muted: Bool?
        var connectSeed = false
        var instance: UInt64 = 17
        var configures: UInt64 = 1
    }
    private let lock = NSLock()
    private var mutes: [UInt16: UInt8] = [0: 0, 1: 0]
    var levels: [UInt16: UInt8] = [0: 40, 1: 40]
    private var sets: [(index: UInt16, value: UInt8)] = []
    private var notes: [Note] = []
    var stateNotes: [Note] { lock.withLock { notes } }
    var refuseNotes = false
    private var reads: [UInt8] = []
    var readCommands: [UInt8] { lock.withLock { reads } }
    var helperVersionValue: UInt64? = XPCDeviceConnection.headphoneStateHelperVersion
    var failWrites = false
    var answer: UInt8?
    /// Runs once, during the first mute read of the selected headphone.
    var duringFirstRead: (@Sendable () async -> Void)?
    var hookHeadphone: UInt16 = 0
    var beforeGuardedWrite: (@Sendable () -> Void)?
    var helperInstance: UInt64 = 17
    var macMutes: [Bool] = []
    var helperOutput: UInt64?
    var pendingLevel: UInt64?
    var pendingMute = false
    var changedLevel = false
    var guardedWrites = 0
    var reportAvailable = true
    var reportIdentity: UInt64? = MuteUnit.identity
    var followedAtConnect: Set<UInt64> = []
    var configures: UInt64 = 1
    var configuration: USBHeadphoneConfiguration {
        USBHeadphoneConfiguration(unitIdentity: reportIdentity ?? 0,
                                  helperInstance: helperInstance, configures: configures)
    }
    func writeShadow() async -> USBWriteShadow? {
        guard reportAvailable, (helperVersionValue ?? 0) >= XPCDeviceConnection.headphoneStateHelperVersion else { return nil }
        return USBWriteShadow(configures: configures, headphoneLevelVerified: [false, false],
                              headphoneMuteVerified: [false, false], headphoneUnitIdentity: reportIdentity,
                              helperInstance: helperInstance)
    }

    var muteWrites: [(index: UInt16, value: UInt8)] { lock.withLock { sets } }
    func helperVersion() async -> UInt64? { helperVersionValue }
    func helperMonitorOutput() async -> UInt64? { helperOutput }
    func noteHeadphoneState(configuration: USBHeadphoneConfiguration, index: UInt64,
                            attenuation: UInt64?, muted: Bool?, connectSeed: Bool) async -> USBHeadphoneNoteResult {
        guard configuration == self.configuration else { return .failed }
        return lock.withLock {
            notes.append(Note(identity: configuration.unitIdentity, index: index, attenuation: attenuation,
                              muted: muted, connectSeed: connectSeed, instance: configuration.helperInstance,
                              configures: configuration.configures))
            if refuseNotes { return .failed }
            if index == 0, connectSeed {
                if muted == false && pendingMute { return .pendingRestore }
                if let attenuation {
                    if changedLevel { return .changedSinceRestore }
                    if attenuation < (pendingLevel ?? 0) { return .pendingRestore }
                }
            }
            if index == 0, let attenuation { pendingLevel = attenuation }
            return .accepted
        }
    }

    func muteHeadphoneAtConnect(configuration: USBHeadphoneConfiguration, index: UInt64) async -> Bool {
        guardedWrites += 1
        beforeGuardedWrite?()
        guard configuration == self.configuration else { return false }
        do {
            try await sendSetProperty(bRequest: 0x24, wValue: 0, wIndex: UInt16(index), data: Data([1]))
            return true
        } catch { return false }
    }

    func muteHeadphoneAtConnectOutcome(configuration: USBHeadphoneConfiguration, index: UInt64) async -> USBHeadphoneMuteAtConnectResult {
        guard configuration == self.configuration else { return .failed }
        if followedAtConnect.contains(index) { return .followedFrontPanelUnmuted }
        return await muteHeadphoneAtConnect(configuration: configuration, index: index) ? .accepted : .failed
    }

    func syncHeadphoneMuteAtConnect(configuration: USBHeadphoneConfiguration, index: UInt64,
                                    muted: Bool) async -> Bool {
        guard configuration == self.configuration else { return false }
        macMutes.append(muted)
        return true
    }

    func clearNotes() { lock.withLock { notes.removeAll() } }
    func setUnit(_ index: UInt16, muted: Bool) { lock.withLock { mutes[index] = muted ? 1 : 0 } }
    var isConnected: Bool { true }

    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        if bRequest == 0x23, let level = data.first {
            lock.withLock {
                levels[wIndex] = level
                if wIndex == 0 {
                    pendingLevel = UInt64(level)
                    changedLevel = true
                }
            }
            return
        }
        guard bRequest == 0x24 else { return }
        if failWrites { throw DeviceConnectionError.transportError("refused") }
        lock.withLock {
            sets.append((wIndex, data.first ?? 0))
            mutes[wIndex] = data.first ?? 0
            if wIndex == 0 && data.first == 1 { pendingMute = false }
        }
    }
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        lock.withLock { reads.append(bRequest) }
        if bRequest == 0x24, wIndex == hookHeadphone, let hook = lock.withLock({ () -> (@Sendable () async -> Void)? in defer { duringFirstRead = nil }; return duringFirstRead }) {
            await hook()
        }
        var data = Data(count: Int(dataLength))
        if bRequest == 0x24, !data.isEmpty { data[0] = lock.withLock { answer ?? mutes[wIndex] ?? 0 } }
        if bRequest == 0x23, !data.isEmpty { data[0] = lock.withLock { levels[wIndex] ?? 40 } }
        if bRequest == SymphonyIOResetRequest.command, !data.isEmpty { data[0] = 2 }
        return XPCPropertyReply(status: 0, data: data)
    }
    func getSoftwareMeterLevels() async -> (Float, Float)? { (0, 0) }
    func setSwReturnMute(_ muted: Bool) {}
    func setSwReturnLevel(_ dB: Double) {}
    func setSwReturnProcessing(_ enabled: Bool) {}
    func resetAudioOutput() {}
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {}
}

@MainActor
@Suite("USB: headphone mutes at connect (app)")
struct USBMutesAtConnectAppTests {
    private func make(settings: DeviceSettingsStore = DeviceSettingsStore()) throws -> (AppState, XPCDeviceConnection, MuteUnit) {
        let state = AppState()
        state.connectionMode = .hardware
        state.transportType = .usb
        state.isHardwareInitialized = true
        let unit = MuteUnit()
        let id = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
            productID: ApogeeUSB.SymphonyIO.pid16ch, deviceUID: "usb-mutes-\(UUID())"))
        let usb = XPCDeviceConnection(identifier: id, transport: unit, settingsStore: settings)
        state.device = usb
        state.unitAIdentity = MuteUnit.identity
        state.unitAIdentityState = .known(MuteUnit.identity)
        return (state, usb, unit)
    }

    /// The step as the restore runs it: inside the restore's read checks.
    private func step(_ state: AppState, _ usb: XPCDeviceConnection, _ unit: MuteUnit) async -> Bool {
        await state.refreshUSBHelperVersion()
        _ = await usb.beginRestoreElision()
        defer { usb.endRestoreElision() }
        return await state.applyMonitorMutesAtConnect(usb)
    }

    @Test("a saved mute is put back on a unit that came back unmuted, and a view read before the step does not erase it")
    func restores() async throws {
        let (state, usb, unit) = try make()
        unit.helperVersionValue = XPCDeviceConnection.audioOutputHelperVersion
        usb.recordSavedMonitorMute(.headphone1, muted: true)
        usb.recordSavedMonitorMute(.headphone2, muted: false)
        // A view reads the power-cycled unit before the step: real changes.
        state.hp1Muted = true
        state.hp1Muted = false
        #expect(usb.savedMonitorMute(.headphone1) == true)
        let owed = await step(state, usb, unit)
        #expect(!owed)
        #expect(unit.muteWrites.map(\.index) == [0] && unit.muteWrites.first?.value == 1)
        #expect(state.hp1Muted && !state.hp2Muted)
        #expect(usb.savedMonitorMute(.headphone1) == true && usb.savedMonitorMute(.headphone2) == false)
        #expect(unit.readCommands == [0x24, 0xDB, 0x24, 0x24])
        #expect(unit.guardedWrites == 0 && unit.stateNotes.isEmpty && unit.macMutes.isEmpty)
        // From here on changes are saved.
        state.hp1Muted = false
        #expect(usb.savedMonitorMute(.headphone1) == false)
        state.hp2Muted = true
        #expect(usb.savedMonitorMute(.headphone2) == true)
    }

    @Test("an unmuted saved state never unmutes the unit, and the unit's mute is saved")
    func neverUnmutes() async throws {
        let (state, usb, unit) = try make()
        usb.recordSavedMonitorMute(.headphone1, muted: false)
        unit.setUnit(0, muted: true)
        unit.setUnit(1, muted: true)   // nothing saved for headphone 2
        _ = await step(state, usb, unit)
        #expect(unit.muteWrites.isEmpty)
        #expect(state.hp1Muted && state.hp2Muted)
        #expect(usb.savedMonitorMute(.headphone1) == true && usb.savedMonitorMute(.headphone2) == true)
    }

    @Test("a followed front-panel unmute is adopted instead of being overwritten at connect")
    func adoptsFollowedFrontPanelUnmute() async throws {
        let (state, usb, unit) = try make()
        usb.recordSavedMonitorMute(.headphone1, muted: true)
        unit.followedAtConnect = [0]
        #expect(!(await step(state, usb, unit)))
        #expect(unit.muteWrites.isEmpty)
        #expect(state.hp1Muted == false)
        #expect(unit.stateNotes.contains { $0.index == 0 && $0.muted == false && $0.connectSeed })
        #expect(usb.savedMonitorMute(.headphone1) == false)
    }

    @Test("the shown mute changing while the step runs (a view or the Mac's control reading 'unmuted') never unmutes the unit or erases the saved mute")
    func shownMuteChangesDuringStep() async throws {
        let (state, usb, unit) = try make()
        unit.helperVersionValue = XPCDeviceConnection.audioOutputHelperVersion
        usb.recordSavedMonitorMute(.headphone1, muted: true)
        state.hp1Muted = true
        unit.duringFirstRead = { await MainActor.run { state.hp1Muted = false } }
        #expect(!(await step(state, usb, unit)))
        #expect(unit.muteWrites.map(\.value) == [1], "muted once, never unmuted")
        #expect(state.hp1Muted, "the unit's own answer is shown")
        #expect(usb.savedMonitorMute(.headphone1) == true)
    }

    @Test("nothing saved and an unmuted unit: nothing is written")
    func nothingSaved() async throws {
        let (state, usb, unit) = try make()
        _ = await step(state, usb, unit)
        #expect(unit.muteWrites.isEmpty && !state.hp1Muted && !state.hp2Muted)
    }

    @Test("a refused write stays owed: the saved mute is kept and nothing is recorded as unmuted")
    func failedWrite() async throws {
        let (state, usb, unit) = try make()
        unit.helperVersionValue = XPCDeviceConnection.audioOutputHelperVersion
        usb.recordSavedMonitorMute(.headphone1, muted: true)
        unit.failWrites = true
        #expect(await step(state, usb, unit))
        state.hp1Muted = true
        state.hp1Muted = false         // not settled for this output: not saved
        #expect(usb.savedMonitorMute(.headphone1) == true)
        unit.failWrites = false
        #expect(!(await step(state, usb, unit)))
        #expect(state.hp1Muted && unit.muteWrites.count == 1)
    }

    @Test("unreadable mute is owed, even with a matching persisted configuration")
    func unreadableMuteIsOwed() async throws {
        for saved in [true, nil] as [Bool?] {
            let (state, usb, unit) = try make()
            if let saved { usb.recordSavedMonitorMute(.headphone1, muted: saved) }
            unit.answer = 0x30
            usb.recordSettledUSBHeadphoneConfiguration(unit.configuration)
            #expect(await step(state, usb, unit))
            #expect(unit.muteWrites.isEmpty && usb.savedMonitorMute(.headphone1) == saved)
            #expect(state.monitorMutesSettled?.outputs.isEmpty == true)
            #expect(unit.stateNotes.count == 2 && unit.stateNotes.allSatisfy { $0.muted == nil })
        }
    }

    @Test("matching persisted configuration adopts mute bits without verified flags and syncs a chosen Mac unmute")
    func adoptsAndSeedsHeadphoneState() async throws {
        let (state, usb, unit) = try make()
        usb.recordSettledUSBHeadphoneConfiguration(unit.configuration)
        unit.helperOutput = KeyboardVolumeOutput.headphone1.helperValue
        state.keyboardVolumePending[.a] = KeyboardVolumeOutput.headphone1.rawValue
        unit.answer = 2   // minimum-volume mute only
        unit.levels[1] = 65  // outside the believed level range
        usb.recordSavedMonitorMute(.headphone1, muted: true)
        #expect(!(await step(state, usb, unit)))
        #expect(unit.muteWrites.isEmpty && !state.hp1Muted && state.hp1Level == -40)
        #expect(usb.savedMonitorMute(.headphone1) == false)
        #expect(unit.macMutes.isEmpty)
        await state.serviceKeyboardVolumeOutput()
        #expect(unit.macMutes == [false])
        #expect(unit.stateNotes == [
            .init(identity: MuteUnit.identity, index: 0, attenuation: nil, muted: false, connectSeed: true),
            .init(identity: MuteUnit.identity, index: 0, attenuation: 40, muted: nil, connectSeed: true),
            .init(identity: MuteUnit.identity, index: 1, attenuation: nil, muted: false, connectSeed: true),
        ])
    }

    @Test("a new count, a new helper instance, a different saved identity and first run all restore the saved mute")
    func changedConfigurationUsesFallback() async throws {
        for variant in 0..<5 {
            let (state, usb, unit) = try make()
            if variant != 3 {
                let previous = USBHeadphoneConfiguration(unitIdentity: variant == 2 ? MuteUnit.identity + 1 : MuteUnit.identity,
                                                         helperInstance: unit.helperInstance, configures: unit.configures)
                usb.recordSettledUSBHeadphoneConfiguration(previous)
            }
            switch variant {
            case 0: unit.configures += 1
            case 1: unit.helperInstance += 1
            case 4: unit.helperVersionValue = 3
            default: break
            }
            usb.recordSavedMonitorMute(.headphone1, muted: true)
            #expect(!(await step(state, usb, unit)), "variant \(variant)")
            #expect(unit.muteWrites.map(\.value) == [1])
            #expect(unit.guardedWrites == (variant == 4 ? 0 : 1))
            #expect(state.hp1Muted && usb.savedMonitorMute(.headphone1) == true)
        }
    }

    @Test("a unit the helper could not identify gets the 0.9.35 step: the saved mute is put back, nothing is adopted")
    func unidentifiedUnitUsesLegacyStep() async throws {
        let (state, usb, unit) = try make()
        usb.recordSavedMonitorMute(.headphone1, muted: true)
        usb.recordSettledUSBHeadphoneConfiguration(unit.configuration)
        unit.reportIdentity = nil
        #expect(!(await step(state, usb, unit)))
        #expect(unit.muteWrites.map(\.value) == [1])
        #expect(unit.stateNotes.isEmpty && unit.guardedWrites == 1)
        #expect(state.hp1Muted && usb.savedMonitorMute(.headphone1) == true)
    }

    @Test("a missing report or a different open unit cannot receive the previous unit's fallback")
    func reportCannotBindToUnit() async throws {
        for variant in [0, 2] {
            let (state, usb, unit) = try make()
            usb.recordSavedMonitorMute(.headphone1, muted: true)
            usb.recordSettledUSBHeadphoneConfiguration(unit.configuration)
            switch variant {
            case 0: unit.reportAvailable = false
            default: unit.reportIdentity = MuteUnit.identity + 1
            }
            #expect(await step(state, usb, unit))
            #expect(unit.muteWrites.isEmpty && unit.stateNotes.isEmpty && unit.readCommands.isEmpty)
            #expect(usb.savedMonitorMute(.headphone1) == true && state.monitorMutesSettled == nil)
        }
    }

    @Test("three consecutive reports of the same mismatched configure use the guarded legacy mute rule")
    func persistentIdentityMismatchUsesFallback() async throws {
        let (state, usb, unit) = try make()
        usb.recordSavedMonitorMute(.headphone1, muted: true)
        unit.reportIdentity = MuteUnit.identity + 1
        #expect(await step(state, usb, unit))
        #expect(await step(state, usb, unit))
        unit.configures += 1
        #expect(await step(state, usb, unit))
        #expect(await step(state, usb, unit))
        #expect(unit.readCommands.isEmpty && unit.guardedWrites == 0)
        #expect(!(await step(state, usb, unit)))
        #expect(unit.readCommands == [0x24, 0xDB, 0x24, 0x24])
        #expect(unit.guardedWrites == 1 && unit.muteWrites.map(\.value) == [1])
        #expect(state.hp1Muted && usb.savedMonitorMute(.headphone1) == true)
        #expect(usb.settledUSBHeadphoneConfiguration == nil && unit.stateNotes.isEmpty)
    }

    @Test("the Output tab mute binding saves both directions for the next helper 4 configure")
    func outputTabMutePersistsAcrossConfigure() async throws {
        for muted in [false, true] {
            let (state, usb, unit) = try make()
            unit.setUnit(0, muted: !muted)
            #expect(!(await step(state, usb, unit)))
            #expect(state.hp1Muted == !muted)
            unit.clearNotes()
            // OutputViews' binding updates this property before the write.
            state.hp1Muted = muted
            try await usb.setProperty(PropertyAddress(selector: .headphone1Mute), value: .bool(muted))
            #expect(usb.savedMonitorMute(.headphone1) == muted && unit.stateNotes.isEmpty)

            unit.configures += 1
            unit.setUnit(0, muted: false)
            let before = unit.muteWrites.count
            #expect(!(await step(state, usb, unit)))
            #expect(state.hp1Muted == muted && usb.savedMonitorMute(.headphone1) == muted)
            #expect(unit.muteWrites.dropFirst(before).map(\.value) == (muted ? [1] : []))
        }
    }

    @Test("a level written after its connect read survives the stale seed and stays shown")
    func staleLevelSeedDoesNotPublish() async throws {
        let (state, usb, unit) = try make()
        unit.levels[0] = 20
        unit.hookHeadphone = 1
        unit.duringFirstRead = {
            try? await unit.sendSetProperty(bRequest: 0x23, wValue: 0, wIndex: 0, data: Data([55]))
            await MainActor.run { state.hp1Level = -55 }
        }
        #expect(!(await step(state, usb, unit)))
        #expect(unit.stateNotes.contains { $0.index == 0 && $0.attenuation == 20 && $0.connectSeed })
        #expect(unit.pendingLevel == 55 && state.hp1Level == -55)
    }

    @Test("a refused unmuted seed puts back the helper's pending mute or leaves the step owed")
    func pendingMuteSeedRestore() async throws {
        for fails in [false, true] {
            let (state, usb, unit) = try make()
            let previous = unit.configuration
            usb.recordSettledUSBHeadphoneConfiguration(previous)
            usb.recordSavedMonitorMute(.headphone1, muted: true)
            state.hp1Muted = true
            unit.pendingMute = true
            unit.failWrites = fails
            #expect(await step(state, usb, unit) == fails)
            #expect(unit.stateNotes.contains { $0.index == 0 && $0.muted == false && $0.connectSeed })
            #expect(unit.guardedWrites == 1 && unit.muteWrites.map(\.value) == (fails ? [] : [1]))
            #expect(state.hp1Muted && usb.savedMonitorMute(.headphone1) == true)
            #expect(state.monitorMutesSettled?.outputs.contains(.headphone1) == !fails)
        }
        // With a new configure and no app-side record, an unsuccessful
        // pending mute must also leave the new pair absent.
        let (state, usb, unit) = try make()
        unit.pendingMute = true
        unit.failWrites = true
        #expect(await step(state, usb, unit))
        #expect(usb.savedMonitorMute(.headphone1) == nil && usb.settledUSBHeadphoneConfiguration == nil)
    }

    @Test("a configure during either headphone's read discards the whole connect pass")
    func configureChangedDuringMuteRead() async throws {
        for index in UInt16(0)...1 {
            let (state, usb, unit) = try make()
            usb.recordSavedMonitorMute(.headphone1, muted: true)
            let previous = unit.configuration
            usb.recordSettledUSBHeadphoneConfiguration(previous)
            unit.hookHeadphone = index
            unit.duringFirstRead = { unit.configures += 1 }
            #expect(await step(state, usb, unit))
            #expect(unit.muteWrites.isEmpty && unit.stateNotes.isEmpty && state.hp1Level == -20)
            #expect(usb.savedMonitorMute(.headphone1) == true && state.monitorMutesSettled == nil)
            #expect(usb.settledUSBHeadphoneConfiguration == previous)
            #expect(!(await step(state, usb, unit)))
            #expect(unit.muteWrites.map(\.value) == [1])
            #expect(usb.settledUSBHeadphoneConfiguration == unit.configuration)
        }
    }

    @Test("a unit swap after the final reads cannot send A's mute to B")
    func configureChangedBeforeFallback() async throws {
        let (state, usb, unit) = try make()
        usb.recordSavedMonitorMute(.headphone1, muted: true)
        unit.beforeGuardedWrite = {
            unit.configures += 1
            unit.reportIdentity = MuteUnit.identity + 1
        }
        #expect(await step(state, usb, unit))
        #expect(unit.guardedWrites == 1 && unit.muteWrites.isEmpty && unit.stateNotes.isEmpty)
        #expect(usb.savedMonitorMute(.headphone1) == true && usb.settledUSBHeadphoneConfiguration == nil)
    }

    @Test("passive recall reads and optimistic view assignments cannot send notes or erase a pending helper level")
    func passiveReadDoesNotReplacePendingLevel() async throws {
        let (state, usb, unit) = try make()
        unit.pendingLevel = 50
        unit.setUnit(0, muted: true)
        unit.levels[0] = 65 // connect level unreadable after the failed helper restore
        #expect(!(await step(state, usb, unit)))
        unit.clearNotes()
        unit.levels[0] = 20
        unit.setUnit(0, muted: false)
        await state.refreshAfterRecall()
        #expect(state.hp1Level == -20 && !state.hp1Muted)
        #expect(usb.savedMonitorMute(.headphone1) == false)
        state.hp1Muted = true // an optimistic view assignment
        await state.writeMonitorPanelHeadphoneMute(.headphone1, muted: false)
        #expect(usb.savedMonitorMute(.headphone1) == false && unit.muteWrites.map(\.value) == [0])
        try await Task.sleep(for: .milliseconds(120))
        #expect(unit.stateNotes.isEmpty && unit.pendingLevel == 50)
    }

    @Test("a persisted configuration is scoped to its unit and is outside replay")
    func persistsConfigurationPerUnit() async throws {
        let suite = "Maestro.HeadphoneConfiguration.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let product = ApogeeUSB.SymphonyIO.pid16ch
        let settings = DeviceSettingsStore(defaults: defaults, productID: product, identity: MuteUnit.identity)
        let (state, usb, unit) = try make(settings: settings)
        #expect(!(await step(state, usb, unit)))
        let reopened = DeviceSettingsStore(defaults: defaults, productID: product, identity: MuteUnit.identity)
        #expect(reopened.usbHeadphoneConfiguration == unit.configuration && reopened.entries().isEmpty)
        let other = DeviceSettingsStore(defaults: defaults, productID: product, identity: MuteUnit.identity + 1)
        #expect(other.usbHeadphoneConfiguration == nil)
    }

    private func waitForNotes(_ count: Int, from unit: MuteUnit) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while unit.stateNotes.count < count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(unit.stateNotes.count >= count)
    }

    @Test("the front panel sends a mute before the pending level and never bundles fields")
    func muteImmediateLevelCoalesced() async throws {
        let (state, usb, unit) = try make()
        state.hp1Level = -35
        #expect(unit.stateNotes.isEmpty)
        _ = await step(state, usb, unit)
        unit.clearNotes()
        await state.applyFrontPanelChange(.level(.headphone1, -45, settled: false))
        await state.applyFrontPanelChange(.level(.headphone1, -48, settled: true))
        await state.applyFrontPanelChange(.muteAll(true))
        try await waitForNotes(3, from: unit)
        #expect(Set(unit.stateNotes.prefix(2).map(\.index)) == [0, 1])
        #expect(unit.stateNotes.prefix(2).allSatisfy { $0.attenuation == nil && $0.muted == true })
        #expect(unit.stateNotes.last == .init(identity: MuteUnit.identity, index: 0, attenuation: 48, muted: nil))
    }

    @Test("mute-all sends mute-only notes through the guards, even if one shown mute is unchanged")
    func muteAllUsesSettledGuard() async throws {
        let (state, usb, unit) = try make()
        await state.applyFrontPanelChange(.muteAll(true))
        #expect(unit.stateNotes.isEmpty)
        unit.setUnit(0, muted: true)
        _ = await step(state, usb, unit)
        unit.clearNotes()
        await state.applyFrontPanelChange(.muteAll(true))
        try await waitForNotes(2, from: unit)
        #expect(unit.stateNotes.map(\.index).sorted() == [0, 1])
        #expect(unit.stateNotes.allSatisfy { $0.attenuation == nil && $0.muted == true })
    }

    @Test("a refused front-panel mute survives a helper restart and stale saved state")
    func refusedMuteSurvivesHelperRestart() async throws {
        let (state, usb, unit) = try make()
        #expect(!(await step(state, usb, unit)))
        unit.clearNotes()
        unit.refuseNotes = true
        await state.applyFrontPanelChange(.muteAll(true))
        try await waitForNotes(2, from: unit)
        #expect(usb.savedMonitorMute(.headphone1) == true && unit.stateNotes.first?.muted == true)
        unit.refuseNotes = false
        unit.helperInstance += 1  // count restarts at the same value
        unit.levels[0] = 57
        unit.setUnit(0, muted: false)
        unit.clearNotes()
        #expect(!(await step(state, usb, unit)))
        #expect(unit.muteWrites.map(\.value) == [1, 1])
        #expect(state.hp1Muted && usb.savedMonitorMute(.headphone1) == true)
        #expect(unit.stateNotes.filter { $0.index == 0 } == [
            .init(identity: MuteUnit.identity, index: 0, attenuation: nil, muted: true, connectSeed: true, instance: 18),
            .init(identity: MuteUnit.identity, index: 0, attenuation: 57, muted: nil, connectSeed: true, instance: 18),
        ])
    }

    @Test("not connected, identity unknown or hardware not ready: nothing is read, written or saved")
    func guards() async throws {
        for refuse in 0..<3 {
            let (state, usb, unit) = try make()
            usb.recordSavedMonitorMute(.headphone1, muted: true)
            switch refuse {
            case 0: state.connectionMode = .disconnected
            case 1: state.unitAIdentity = nil
            default: state.isHardwareInitialized = false
            }
            _ = await step(state, usb, unit)
            #expect(unit.muteWrites.isEmpty, "case \(refuse)")
            state.hp1Muted = true
            state.hp1Muted = false
            #expect(usb.savedMonitorMute(.headphone1) == true, "case \(refuse)")
        }
    }
}
