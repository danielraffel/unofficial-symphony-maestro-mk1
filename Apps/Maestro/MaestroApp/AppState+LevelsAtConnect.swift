import Foundation
import MaestroCore
import MaestroDevice
import os

/// See `AppState.monitorLevelsSettled`.
struct MonitorLevelsSettled {
    /// Weak, so a later connection allocated at the same address is never
    /// taken for this one.
    weak var connection: ThunderboltDeviceConnection?
    let recoveryCount: UInt32
    let outputs: Set<MonitorLevelsAtConnect.Output>
}

struct MonitorMutesSettled {
    let id = UUID()
    weak var connection: (any DeviceConnection)?
    let generation: UUID
    let recoveryCount: UInt32?
    var outputs: Set<MonitorMutesAtConnect.Output>
    var usbHelperEpoch: UInt64? = nil
    var usbConfiguration: USBHeadphoneConfiguration? = nil
    var usbMacMutes: [MonitorMutesAtConnect.Output: Bool] = [:]
}

struct USBHeadphoneIdentityMismatch {
    let generation: UUID
    let epoch: UInt64
    let appIdentity: UInt64
    let configuration: USBHeadphoneConfiguration
    var passes: Int
}

/// A4: speaker and headphone levels at connect, ThunderBridge/PCIe.
///
/// The original owned these levels on the Mac and wrote them at every connect
/// (`SymphonyIO::ApplySettingsToHardware`,
/// og_source/maestrolink/Software/SymphonyIO.cpp:4670, :4677). Ours puts each
/// of unit A's outputs at the QUIETER of the level saved on this Mac and the
/// unit's own (`MonitorLevelsAtConnect`), so a Symphony I/O that was
/// power-cycled comes back at the user's lower level instead of its -20 dB
/// default, and nothing is ever made louder than the unit had it.
///
/// Mutes use the same connect boundary as levels. The USB helper remains the
/// speaker owner, while ThunderBridge restores all three outputs towards mute.
/// Dim, mono and the speaker set are already written at connect with the
/// other settings this Mac owns (`DeviceSettingsStore.ownedSettings`). Unit B
/// and converters are not touched. USB is not changed here: its helper keeps
/// and writes the speaker level itself.
extension AppState {
    static func keyboardOutput(_ output: MonitorLevelsAtConnect.Output) -> KeyboardVolumeOutput {
        switch output {
        case .speakers: .speakers
        case .headphone1: .headphone1
        case .headphone2: .headphone2
        }
    }

    /// Run the connect step for unit A and adopt what it settled on. Called
    /// at connect (`syncDeviceSettingsToHardware`) and after a link recovery
    /// in place (the unit power-cycled under a running driver).
    @MainActor
    /// `onlyKeepingUnitLevels`: the agent's ADOPT, which never writes: run
    /// only when the unit's levels are to be kept (same driver, no power
    /// cycle since last settled), and do nothing otherwise.
    func applyMonitorLevelsAtConnect(_ tb: ThunderboltDeviceConnection, onlyKeepingUnitLevels: Bool = false) async {
        // Nothing is saved while the unit's levels are being found out, and
        // the step is owed until it has run on this connection.
        monitorLevelsSettled = nil
        monitorMutesSettled = nil
        monitorLevelsOwed = tb
        func admitted() -> Bool {
            device === tb && transportType == .thunderbolt && connectionMode == .hardware
                && isHardwareInitialized && !hardwareWritesSuspended
                && connectedUnit == nil && converterSystem == nil && unitAIdentity != nil
        }
        guard admitted() else { return }
        let link = await Task.detached(priority: .utility) { tb.linkState() }.value
        guard admitted(), let recovery = link?.recoveryCount else { return }
        // Same driver instance and no power cycle since the levels were last
        // settled (by this process or the other one): the unit's levels are
        // the user's, kept and saved, nothing written. Otherwise the unit may
        // be at its start-up levels: the quieter of those and the saved ones.
        let nonce = link?.mixerInstance?.nonce
        let stamp = nonce.map { DeviceSettingsStore.LevelsSettledAt(nonce: $0, recoveryCount: recovery) }
        let adoptUnit = stamp != nil && tb.settingsStore.levelsSettledAt == stamp
        if onlyKeepingUnitLevels, !adoptUnit {
            Self.levelsLog.info("restore agent: adopted; the unit may have power-cycled or its driver restarted since the levels were last settled, so they are left for the next restore")
            return
        }
        Self.levelsLog.info("levels at connect: driver \(nonce.map { String($0, radix: 16) } ?? "without a nonce", privacy: .public), recovery \(recovery, privacy: .public); last settled at \(tb.settingsStore.levelsSettledAt.map { "\(String($0.nonce, radix: 16)) / \($0.recoveryCount)" } ?? "never", privacy: .public): \(adoptUnit ? "keep the unit's levels" : "quieter of saved and unit", privacy: .public)")
        // The driver's echo of a level written below is not a Mac volume change.
        suppressMacVolumeOverlay()
        let applied = await tb.applySavedMonitorLevels(adoptUnit: adoptUnit)
        guard admitted() else { return }
        // Ran: converters (nil) have nothing to do either. A mute that could
        // not be read or written is tried again by the health loop, after a
        // pause.
        if monitorLevelsOwed === tb, applied?.mutesOwed != true { monitorLevelsOwed = nil }
        if applied?.mutesOwed == true { monitorMutesRetryAfter = Date().addingTimeInterval(5) }
        guard let result = applied else { return }
        // Settled on this driver instance at this recovery count. Without a
        // nonce (an older driver) nothing is stamped: quieter-of every time.
        tb.settingsStore.recordLevelsSettled(stamp)
        if let mode = result.speakerMode, mode != speakerOutputMode { speakerOutputMode = mode }
        // Recording starts with the levels the unit has now, so the shown
        // levels below are saved as they are adopted (`noteMonitorLevel`).
        monitorLevelsSettled = MonitorLevelsSettled(connection: tb, recoveryCount: recovery,
                                                    outputs: Set(result.settled.keys))
        monitorMutesSettled = MonitorMutesSettled(connection: tb, generation: unitAGeneration,
                                                  recoveryCount: recovery,
                                                  outputs: Set(result.mutesSettled.keys))
        for output in MonitorLevelsAtConnect.Output.allCases {
            guard let attenuation = result.settled[output] else { continue }
            let dB = -Double(attenuation)
            let keys = Self.keyboardOutput(output)
            // The driver has moved the Mac's volume control with the write
            // when this is the keys' output: its echo is not a Mac change.
            if result.written.contains(output) { writeASPVolume(dB, output: keys) }
            setKeyboardVolumeLevel(dB, of: keys)
        }
        let keptSpeakerMuted = speakerMuted
        for output in MonitorMutesAtConnect.Output.allCases {
            guard let muted = result.mutesSettled[output] else { continue }
            switch output {
            case .speakers:
                if !(keptSpeakerMuted && tb.savedMonitorMute(.speakers) == nil && !muted) {
                    speakerMuted = muted
                }
            case .headphone1: hp1Muted = muted
            case .headphone2: hp2Muted = muted
            }
            if result.mutesWritten.contains(output) {
                let keys: KeyboardVolumeOutput = switch output {
                case .speakers: .speakers
                case .headphone1: .headphone1
                case .headphone2: .headphone2
                }
                if output == .speakers || keys == keyboardVolumeOutput(for: .a) {
                    writeASPMute(muted, output: keys)
                }
            }
        }
        if !result.written.isEmpty {
            print("[Maestro] Levels at connect: turned down to the saved level: "
                + result.written.map { "\($0) -\(result.settled[$0] ?? 0) dB" }.joined(separator: ", "))
        }
    }

    /// The health loop: run the connect step again where it was owed and
    /// could not run (asleep, link state unreadable, identity not read yet).
    @MainActor
    func serviceMonitorLevels() async {
        guard let tb = monitorLevelsOwed, device === tb, Date() >= monitorMutesRetryAfter else { return }
        await applyMonitorLevelsAtConnect(tb)
    }

    /// A shown level changed: save it as the output's level when it is known
    /// to be unit A's real level on this connection (see
    /// `monitorLevelsSettled`). Never the speakers in Line, never converters.
    func noteMonitorLevel(_ output: MonitorLevelsAtConnect.Output, dB: Double) {
        guard let settled = monitorLevelsSettled, settled.outputs.contains(output),
              let tb = device as? ThunderboltDeviceConnection,
              settled.connection === tb,
              // The agent reads the link state afresh below instead.
              headlessRestore || tb.lastLinkState?.recoveryCount == settled.recoveryCount,
              transportType == .thunderbolt, connectionMode == .hardware,
              !hardwareWritesSuspended, connectedUnit == nil, converterSystem == nil,
              output != .speakers || speakerOutputMode != SpeakerOutputLogic.line,
              let attenuation = MonitorLevelsAtConnect.attenuation(dB: dB) else { return }
        if headlessRestore {
            guard headlessMayRecordMonitorChange(tb, recoveryCount: settled.recoveryCount) else { return }
            Self.levelsLog.info("restore agent: saved \(String(describing: output), privacy: .public) level -\(attenuation, privacy: .public) dB (changed while Maestro is closed)")
        }
        tb.recordSavedMonitorLevel(output, attenuation: attenuation)
    }

    func noteMonitorMute(_ output: MonitorMutesAtConnect.Output, muted: Bool) {
        guard let settled = monitorMutesSettled,
              settled.outputs.contains(output),
              let connection = device,
              settled.connection === connection,
              settled.generation == unitAGeneration,
              transportType == (connection is XPCDeviceConnection ? .usb : .thunderbolt),
              connectionMode == .hardware, isHardwareInitialized,
              !hardwareWritesSuspended, connectedUnit == nil, converterSystem == nil,
              unitAIdentity != nil,
              output != .speakers || speakerOutputMode != SpeakerOutputLogic.line else { return }
        if !headlessRestore, let recovery = settled.recoveryCount,
           (connection as? ThunderboltDeviceConnection)?.lastLinkState?.recoveryCount != recovery { return }
        if let tb = connection as? ThunderboltDeviceConnection {
            if headlessRestore {
                guard let recovery = settled.recoveryCount,
                      headlessMayRecordMonitorChange(tb, recoveryCount: recovery) else { return }
                Self.levelsLog.info("restore agent: saved \(String(describing: output), privacy: .public) \(muted ? "muted" : "unmuted", privacy: .public) (changed while Maestro is closed)")
            }
            tb.recordSavedMonitorMute(output, muted: muted)
        } else if let xpc = connection as? XPCDeviceConnection {
            // Same app-side store as 0.9.35. Only front-panel observations
            // and connect seeds are sent to the helper.
            saveUSBMonitorMute(xpc, output, muted: muted)
        }
    }

    func saveUSBMonitorMute(_ xpc: XPCDeviceConnection, _ output: MonitorMutesAtConnect.Output, muted: Bool) {
        let eligibilityChanges = output != .speakers && (xpc.savedMonitorMute(output) == true) != muted
        if eligibilityChanges { usbSavedPlanChanged() }
        xpc.recordSavedMonitorMute(output, muted: muted)
    }

    /// Send each mute immediately. A level gesture keeps only its latest
    /// observation. The next settle reads and seeds fresh values even when
    /// a note was refused, timed out or failed to reach disk.
    func sendUSBHeadphoneObservation(_ output: MonitorMutesAtConnect.Output,
                                     attenuation: UInt64?, muted: Bool?) {
        guard output != .speakers,
              let xpc = device as? XPCDeviceConnection, let identity = unitAIdentity,
              let settled = monitorMutesSettled, let configuration = settled.usbConfiguration,
              settled.connection === xpc, settled.generation == unitAGeneration,
              settled.outputs.contains(output), settled.usbHelperEpoch == xpc.helperEpoch,
              (usbHelperVersion ?? 0) >= XPCDeviceConnection.headphoneStateHelperVersion,
              transportType == .usb, connectionMode == .hardware, isHardwareInitialized,
              !hardwareWritesSuspended, connectedUnit == nil, converterSystem == nil else { return }
        if let muted { saveUSBMonitorMute(xpc, output, muted: muted) }
        let index: UInt64 = output == .headphone1 ? 0 : 1
        let task = Task { @MainActor [weak self] in
            if attenuation != nil {
                do { try await Task.sleep(for: .milliseconds(80)) }
                catch { return }
            }
            guard let self, !Task.isCancelled, self.device === xpc, self.unitAIdentity == identity,
                  self.monitorMutesSettled?.id == settled.id,
                  self.unitAGeneration == settled.generation, xpc.helperEpoch == settled.usbHelperEpoch,
                  self.connectionMode == .hardware, self.isHardwareInitialized,
                  !self.hardwareWritesSuspended else { return }
            _ = await xpc.noteHeadphoneState(configuration: configuration, index: index,
                                             attenuation: attenuation, muted: muted)
        }
        if attenuation != nil {
            usbHeadphoneLevelNotes[index]?.cancel()
            usbHeadphoneLevelNotes[index] = task
        }
    }

    @MainActor
    func applyMonitorMutesAtConnect(_ xpc: XPCDeviceConnection) async -> Bool {
        monitorMutesSettled = nil
        guard let identity = unitAIdentity else { return false }
        let generation = unitAGeneration
        let epoch = xpc.helperEpoch
        func current() -> Bool {
            device === xpc && unitAIdentity == identity && unitAGeneration == generation
                && xpc.helperEpoch == epoch && transportType == .usb && connectionMode == .hardware
                && isHardwareInitialized && !hardwareWritesSuspended
                && connectedUnit == nil && converterSystem == nil && !Task.isCancelled
        }
        guard current() else { return false }
        let versionIsCurrent = usbHelperVersionKey?.connection == ObjectIdentifier(xpc)
            && usbHelperVersionKey?.epoch == epoch
        guard versionIsCurrent, (usbHelperVersion ?? 0) >= XPCDeviceConnection.headphoneStateHelperVersion else {
            usbHeadphoneIdentityMismatch = nil
            return await applyLegacyUSBMonitorMutes(xpc)
        }

        // An unidentified helper configure uses the legacy mute rule. A
        // mismatched identity may mean the unit is changing, so require the
        // same report on three passes before using that rule there too.
        guard let configuration = await xpc.helperHeadphoneConfiguration(), current() else {
            if current() { usbHeadphoneIdentityMismatch = nil }
            return true
        }
        let matchesIdentity = configuration.unitIdentity == identity
        if matchesIdentity || configuration.unitIdentity == 0 {
            usbHeadphoneIdentityMismatch = nil
        } else {
            if usbHeadphoneIdentityMismatch?.configuration != configuration ||
                usbHeadphoneIdentityMismatch?.generation != generation ||
                usbHeadphoneIdentityMismatch?.epoch != epoch ||
                usbHeadphoneIdentityMismatch?.appIdentity != identity {
                usbHeadphoneIdentityMismatch = USBHeadphoneIdentityMismatch(
                    generation: generation, epoch: epoch, appIdentity: identity,
                    configuration: configuration, passes: 0)
            }
            let passes = usbHeadphoneIdentityMismatch?.passes ?? 0
            if passes < 3 { usbHeadphoneIdentityMismatch?.passes = passes + 1 }
            guard passes >= 2 else { return true }
            if passes == 2 {
                print("[Maestro] USB headphone identity differs for three passes on configure \(configuration.configures); using the saved-mute rule")
            }
        }
        // The original daemon heard changes while its window was closed
        // (og_source/maestrolink/Software/SymphonyIO.cpp:6456-6460, :6732-6743).
        // Adopt only when this is still the configure Maestro last settled on.
        let adopt = matchesIdentity && xpc.settledUSBHeadphoneConfiguration == configuration
        let before = [hp1Muted, hp2Muted]
        let outputs: [MonitorMutesAtConnect.Output] = [.headphone1, .headphone2]
        var mutes: [MonitorMutesAtConnect.Output: Bool] = [:]
        var levels: [MonitorMutesAtConnect.Output: UInt8] = [:]
        for (index, output) in outputs.enumerated() {
            let mute = PropertyAddress(selector: index == 0 ? .headphone1Mute : .headphone2Mute)
            mutes[output] = await xpc.restoreReadBelievedByte(mute, independently: matchesIdentity)
                .flatMap(SymphonyIOPropertyMapper.headphoneUserMute)
            guard current() else { return true }
            guard matchesIdentity else { continue }
            let level = PropertyAddress(selector: index == 0 ? .headphone1Level : .headphone2Level)
            if let value = await xpc.restoreReadBelievedByte(level, independently: true),
               value <= MonitorLevelsAtConnect.maximumAttenuation {
                levels[output] = value
            }
            guard current() else { return true }
        }
        guard await xpc.helperHeadphoneConfiguration() == configuration,
              current(), before == [hp1Muted, hp2Muted] else { return true }

        var wroteMute = false
        for (index, output) in outputs.enumerated()
            where !adopt && mutes[output] == false && xpc.savedMonitorMute(output) == true {
            guard current() else { return true }
            let result = await xpc.muteHeadphoneAtConnectOutcome(configuration, index: UInt64(index))
            switch result {
            case .accepted:
                mutes[output] = true
                wroteMute = true
            case .followedFrontPanelUnmuted:
                // The helper's believed poll value is newer than the saved
                // connect mute. Adopt that unmuted value and seed it below.
                mutes[output] = false
            case .failed:
                mutes[output] = nil
            }
        }
        if wroteMute {
            guard await xpc.helperHeadphoneConfiguration() == configuration,
                  current(), before == [hp1Muted, hp2Muted] else { return true }
        }

        // The helper checks the same configuration for every seed on its
        // queue. Check again after the last seed before publishing locally.
        for (index, output) in outputs.enumerated() where matchesIdentity {
            guard current() else { return true }
            if let muted = mutes[output] {
                let status = await xpc.noteHeadphoneState(configuration: configuration, index: UInt64(index),
                                                          attenuation: nil, muted: muted, connectSeed: true)
                guard current() else { return true }
                if status == .pendingRestore && !muted {
                    let result = await xpc.muteHeadphoneAtConnectOutcome(configuration, index: UInt64(index))
                    mutes[output] = result == .accepted ? true : (result == .followedFrontPanelUnmuted ? false : nil)
                } else if status == .changedSinceRestore {
                    let selector: AudioPropertySelector = index == 0 ? .headphone1Mute : .headphone2Mute
                    mutes[output] = await xpc.restoreReadBelievedByte(PropertyAddress(selector: selector),
                                                                     independently: true)
                        .flatMap(SymphonyIOPropertyMapper.headphoneUserMute)
                } else if status == .failed {
                    mutes.removeValue(forKey: output)
                }
            }
            guard current() else { return true }
            if let level = levels[output] {
                let status = await xpc.noteHeadphoneState(configuration: configuration, index: UInt64(index),
                                                          attenuation: UInt64(level), muted: nil, connectSeed: true)
                if status != .accepted { levels.removeValue(forKey: output) }
            }
        }
        guard await xpc.helperHeadphoneConfiguration() == configuration,
              current(), before == [hp1Muted, hp2Muted] else { return true }

        let owed = outputs.contains { output in
            mutes[output] == nil && (matchesIdentity || xpc.savedMonitorMute(output) == true)
        }
        for (index, output) in outputs.enumerated() {
            if let level = levels[output] {
                if index == 0 { hp1Level = -Double(level) } else { hp2Level = -Double(level) }
            }
            guard let muted = mutes[output] else { continue }
            if adopt || muted || xpc.savedMonitorMute(output) != nil {
                saveUSBMonitorMute(xpc, output, muted: muted)
            }
            if index == 0 { hp1Muted = muted } else { hp2Muted = muted }
        }
        if matchesIdentity && !owed { xpc.recordSettledUSBHeadphoneConfiguration(configuration) }
        monitorMutesSettled = MonitorMutesSettled(connection: xpc, generation: generation,
                                                  recoveryCount: nil, outputs: Set(mutes.keys),
                                                  usbHelperEpoch: epoch,
                                                  usbConfiguration: matchesIdentity ? configuration : nil,
                                                  usbMacMutes: mutes.filter { adopt || $0.value })
        if current() {
            let keys = keyboardVolumeOutput(for: .a)
            if matchesIdentity {
                await syncSettledUSBHeadphoneMute(keys, on: xpc)
            } else if (keys == .headphone1 && mutes[.headphone1] == true) ||
                        (keys == .headphone2 && mutes[.headphone2] == true),
                      keyboardVolumeSettled(keys), keyboardVolumeSent?.epoch == epoch {
                writeASPMute(true, output: keys)
            }
        }
        return owed || !current()
    }

    @MainActor
    private func applyLegacyUSBMonitorMutes(_ xpc: XPCDeviceConnection) async -> Bool {
        let oldHP1 = hp1Muted
        let oldHP2 = hp2Muted
        let values = await xpc.applySavedMonitorMutes()
        guard device === xpc else { return false }
        monitorMutesSettled = MonitorMutesSettled(connection: xpc, generation: unitAGeneration,
                                                  recoveryCount: nil, outputs: Set(values.settled.keys))
        // The shown mute changed while the step ran (the user, the Mac's mute
        // control or a view reading the unit): which of that and the step's
        // own write the unit ended at is not known, so the unit is asked and
        // its answer is shown and saved. Nothing is unmuted here. An answer
        // that cannot be believed leaves the step owed.
        var owed = values.owed
        for output in [MonitorMutesAtConnect.Output.headphone1, .headphone2] {
            let selector: AudioPropertySelector = output == .headphone1 ? .headphone1Mute : .headphone2Mute
            let shown = output == .headphone1 ? hp1Muted : hp2Muted
            let before = output == .headphone1 ? oldHP1 : oldHP2
            var muted = values.settled[output]
            if shown != before, muted != nil {
                let raw = await xpc.restoreReadBelievedByte(PropertyAddress(selector: selector))
                guard device === xpc else { return false }
                muted = raw.flatMap(SymphonyIOPropertyMapper.headphoneUserMute)
                if let muted { saveUSBMonitorMute(xpc, output, muted: muted) } else {
                    owed = true
                    monitorMutesSettled?.outputs.remove(output)
                }
            }
            guard let muted else { continue }
            if output == .headphone1 { hp1Muted = muted } else { hp2Muted = muted }
            // The Mac's mute control is told of a muted headphone where it is
            // the keys' output, so a later read of that control cannot bring
            // back "unmuted" and erase the saved mute. Only once this helper
            // is known to move that headphone: until then its mute may still
            // be the speakers', and the control is told when the keys' output
            // settles (`applyUSBKeyboardVolumeOutput`).
            let keys: KeyboardVolumeOutput = output == .headphone1 ? .headphone1 : .headphone2
            if muted, keyboardVolumeSettled(keys), keyboardVolumeSent?.epoch == xpc.helperEpoch {
                writeASPMute(true, output: keys)
            }
        }
        return owed
    }
}
