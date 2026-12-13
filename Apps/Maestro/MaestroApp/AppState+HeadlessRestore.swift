import Foundation
import MaestroCore
import MaestroDevice
import os

/// Issue 70: what the background restore agent (`RestoreAgent`) writes, in
/// order, in one place. Apogee's daemon re-applied every saved setting when
/// the device arrived and when a unit came back; the agent does the same,
/// with the window's own code (planning p148, owner decision 2026-12-12:
/// "we want to behave like them").
///
/// - Fresh driver: exactly the window's launch restore
///   (`restoreSavedStateAtLaunch`: optical, Replaces and Mirrors, then the
///   device settings with the saved card-input clock, monitor mode, speaker
///   set, dim, mono, meter sources, holds, levels at connect, Loop Sync,
///   analog and Mic Pre settings and headphone sources, then input routing,
///   card outputs and both mixers, then a saved Line mode), then the Volume
///   Keys output and VBus, as the window's health loop does.
/// - Link recovery: the same device settings
///   (`reapplyDeviceSettingsAfterRecovery`, which the window runs at a
///   recovery too) and the saved input routing without marking the mixers
///   owed. The driver replays outputs and mixers itself, so neither is
///   rewritten, and the window's `restoreAfterLinkRecovery` is never called.
///
/// In both, speaker and headphone levels and mutes go only through the
/// quieter-only, never-unmute step (`applyMonitorLevelsAtConnect`). The
/// agent makes no Core Audio write (the Mac's mute, volume, default output or
/// sample rate); two units, 64 channels and port-2 converters are left alone
/// (`headlessFailSafeReason`).
struct HeadlessRestorePlan: Equatable, Sendable {
    enum Step: String, CaseIterable, Sendable {
        /// The window's launch restore (`restoreSavedStateAtLaunch`).
        case launchRestore
        /// The device settings after a recovery
        /// (`reapplyDeviceSettingsAfterRecovery`), Line included.
        case deviceSettings
        /// The saved capture table and the card host inputs only.
        case inputRoutingOnly
        /// Which output the Mac's volume keys move (a driver mapping).
        case volumeKeysOutput
        /// The VBus size the driver serves.
        case vbus
    }

    let steps: [Step]

    /// Both card mixer flags clear on this driver instance.
    static let fresh = HeadlessRestorePlan(steps: [.launchRestore, .volumeKeysOutput, .vbus])

    /// A link recovery seen while owner.
    static let recovery = HeadlessRestorePlan(steps: [.deviceSettings, .inputRoutingOnly])
}

extension AppState {
    static let restoreLog = Logger(subsystem: "com.danielraffel.maestro", category: "restore-agent")

    /// One line in the unified log and in the agent's own log file.
    static func restoreNote(_ message: String) {
        restoreLog.notice("\(message, privacy: .public)")
        print("[Maestro] restore agent: \(message)")
    }

    /// The driver's answer to "has an app written this driver's card
    /// mixers?", read once. Nil when the link state could not be read.
    struct HeadlessDriverReading: Equatable, Sendable {
        var nonce: UInt64?
        var holdsAppState: [Bool]?
        var recoveryCount: UInt32
        var live: Bool
    }

    @MainActor
    func headlessReadDriver(_ tb: ThunderboltDeviceConnection) async -> HeadlessDriverReading? {
        // The driver's cached link state only (no bus traffic). Never
        // `probeEndpoint`, which falls back to a round trip over XLink when
        // this read fails, as it does for hours while the unit is off.
        let link = await Task.detached(priority: .utility) { tb.linkState() }.value
        guard let link else { return nil }
        return HeadlessDriverReading(nonce: link.mixerInstance?.nonce,
                                     holdsAppState: link.mixerInstance?.holdsAppState,
                                     recoveryCount: link.recoveryCount,
                                     live: ThunderboltEndpointHealth.evaluate(linkState: link).isLive)
    }

    /// Why the agent must leave this system alone, nil when it may write:
    /// only one Symphony I/O on port 1 at 32 channels, cards read.
    @MainActor
    func headlessFailSafeReason(_ tb: ThunderboltDeviceConnection) -> String? {
        if connectedUnit != nil { return "the connected unit is not a Symphony I/O" }
        if usesTwoUnitReplay { return "two units" }
        if PortSelection(dataSourceID: tb.portSelectionID()) == .ports1And2 { return "64 channels" }
        if converterSystem != nil || mixedPort2ConverterRouting || cardLayout.converter != nil
            || cardLayout.converterLayout != nil { return "converters" }
        if let reason = RoutingResetGuard.refusalReason(board1: primaryBoardReading, board2: secondaryBoardReading) {
            return reason
        }
        return nil
    }

    /// Mark a live endpoint connected, as the reconnect path does, when it
    /// was attached while the Symphony was off.
    @MainActor
    func headlessMarkLive(_ tb: ThunderboltDeviceConnection) {
        guard device === tb, connectionMode != .hardware else { return }
        connectionMode = .hardware
        transportType = .thunderbolt
        transportPresent = true
        isHardwareInitialized = true
    }

    /// The cards and the unit's identity, as the app's launch reads them,
    /// waiting a bounded time for the identity. False when the connection
    /// changed meanwhile.
    @MainActor
    func headlessReadUnit(_ tb: ThunderboltDeviceConnection, identityWait: Duration = .seconds(10),
                          poll: Duration = .milliseconds(100)) async -> Bool {
        await initializeHardwareIfNeeded()
        await readCardTypes()
        let clock = ContinuousClock()
        let deadline = clock.now + identityWait
        while device === tb, unitAIdentityState == .pending, clock.now < deadline {
            try? await Task.sleep(for: poll)
        }
        // `readCardTypes` has read the driver's channel order too, as in
        // the window's launch.
        return device === tb
    }

    /// Run `plan` on `tb`, step by step, stopping at the first step after
    /// `stop()` turns true (the app asked for the unit). Returns the steps
    /// that ran.
    @MainActor
    @discardableResult
    func runHeadlessPlan(_ plan: HeadlessRestorePlan, on tb: ThunderboltDeviceConnection,
                         stop: () -> Bool = { false }) async -> [HeadlessRestorePlan.Step] {
        var ran: [HeadlessRestorePlan.Step] = []
        for step in plan.steps {
            guard !stop(), device === tb, connectionMode == .hardware, !hardwareWritesSuspended else { break }
            await runHeadlessStep(step, on: tb)
            ran.append(step)
        }
        return ran
    }

    @MainActor
    private func runHeadlessStep(_ step: HeadlessRestorePlan.Step, on tb: ThunderboltDeviceConnection) async {
        switch step {
        case .launchRestore:
            await restoreSavedStateAtLaunch()
        case .deviceSettings:
            await reapplyDeviceSettingsAfterRecovery(tb, deferLine: false)
        case .inputRoutingOnly:
            await headlessReplayInputRouting(tb)
        case .volumeKeysOutput:
            await serviceKeyboardVolumeOutput()
        case .vbus:
            await serviceVBus()
        }
    }

    /// Recovery: the saved capture table and the card host inputs, without
    /// marking the mixers owed: the driver kept or replayed them, and their
    /// inputs are the XLink slots this table puts back.
    @MainActor
    func headlessReplayInputRouting(_ tb: ThunderboltDeviceConnection) async {
        guard connectedUnit == nil else { return }
        await refreshThunderboltChannelOrder(tb)
        if let reason = thunderboltChannelOrderUnknownReason {
            Self.restoreNote("input routing not written: \(reason)")
            return
        }
        let cache = peripheralRoutingCache(direction: "input")
        let writes = InputRoutingReplay.writes(
            saved: cache.load() ?? [:], columns: cardLayout.inputRoutingColumns,
            pairCount: tb.identifier.mode.channelCount / 2)
        var written = 0
        for write in writes {
            guard device === tb else { return }
            do {
                try await tb.setProperty(
                    PropertyAddress(selector: .routing, scope: .input, element: UInt32(write.destination)),
                    value: .uint32(UInt32(write.source)))
                written += 1
            } catch {
                print("[Maestro] restore agent: input route \(write.destination) refused: \(error)")
            }
        }
        Self.restoreNote("input routing: wrote \(written) of \(writes.count)")
        await replaySymphonyCardInputs()
    }

    /// What is still owed after a fresh restore, empty when nothing is: the card output
    /// table and both card mixers (and the D5 restore), the input routing,
    /// the levels at connect and the Volume Keys output.
    @MainActor
    func headlessRestoreOwed(_ tb: ThunderboltDeviceConnection) -> [String] {
        guard device === tb, connectionMode == .hardware, !hardwareWritesSuspended else { return ["connection"] }
        var owed: [String] = []
        if unitAIdentityState == .pending { owed.append("identity") }
        if cardOutputTableReplayNeeded || cardOutputRestoreRunning || tb.cardMixers.needsRestore { owed.append("output table and card mixers") }
        if cardMixerRestoreRun != nil || cardMixerLedger.isPending { owed.append("card mixer restore") }
        if inputRoutingReplayNeeded { owed.append("input routing") }
        if monitorLevelsOwed != nil { owed.append("levels at connect") }
        if let wanted = keyboardVolumeWanted(), wanted != keyboardVolumeSent { owed.append("volume keys output") }
        return owed
    }

    /// After a fresh restore: the passes the app's health loop would make (channel
    /// order, card output table and D5 mixer restore, Volume Keys output,
    /// input routing retry) until nothing is owed, at most `passes` times.
    /// Returns what is still owed.
    @MainActor
    func headlessSettle(_ tb: ThunderboltDeviceConnection, passes: Int = 30, pause: Duration = .seconds(2),
                        stop: () -> Bool = { false }) async -> [String] {
        syncCardMixerToHardware()
        for pass in 0..<passes {
            let owed = headlessRestoreOwed(tb)
            if owed.isEmpty || stop() { return owed }
            if pass > 0 { try? await Task.sleep(for: pause) }
            for _ in 0..<500 where cardOutputRestoreRunning && !stop() {
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard !stop(), device === tb else { return headlessRestoreOwed(tb) }
            await refreshThunderboltChannelOrder(tb)
            await serviceCardOutputTable(tb)
            await serviceKeyboardVolumeOutput()
            await serviceMonitorLevels()
            if inputRoutingReplayNeeded, !stop() {
                inputRoutingReplayNeeded = false
                await syncInputRoutingToHardware()
            }
            rearmCardMixerRestoreIfPending()
        }
        return headlessRestoreOwed(tb)
    }

    /// Stop everything this state could still send (the agent is handing
    /// the unit over): no new write is admitted from here on.
    @MainActor
    func headlessStopWriting() {
        headlessStopRecordingMonitorChanges()
        device?.hardwareWriteGate?.retire()
        stopThunderboltHealthCheck()
        cardMixerRestoreRun?.task.cancel()
    }

    // MARK: Levels changed while Maestro is closed

    static let levelsLog = Logger(subsystem: "com.danielraffel.maestro", category: "levels")

    /// A level or mute seen on the Mac's control may be saved now: the agent
    /// allows it, still has this connection, and the driver's cached link
    /// state (selector 5, no bus traffic), read now rather than at the last
    /// idle tick, says the unit is live with the recovery count the levels
    /// were settled at. A unit that has just power-cycled reports its boot
    /// level through the same control before the agent's RECOVERY has run;
    /// that value is never saved.
    func headlessMayRecordMonitorChange(_ tb: ThunderboltDeviceConnection, recoveryCount: UInt32) -> Bool {
        guard headlessRecordsMonitorChanges, device === tb, !hardwareWritesSuspended,
              connectedUnit == nil, converterSystem == nil, unitAIdentity != nil,
              let link = tb.linkState(), link.recoveryCount == recoveryCount,
              ThunderboltEndpointHealth.evaluate(linkState: link).isLive else {
            Self.levelsLog.debug("restore agent: a level or mute change was seen and not saved (not owner, restoring, or the unit is not live)")
            return false
        }
        return true
    }

    /// After an adopt (nothing written): what the window's connect step
    /// would know, found without writing to the unit, so changes can be
    /// saved from here on. The unit's identity and cards (reads), the saved
    /// Volume Keys output given to our driver again (selector 15, a choice
    /// in the driver, not a unit write; the window gave it the same), and
    /// recording opened for every output at the current recovery count.
    /// False when it cannot be known (identity, fail-safe systems).
    @MainActor
    func headlessPrepareRecordingAfterAdopt(_ tb: ThunderboltDeviceConnection, identityWait: Duration) async -> Bool {
        guard await headlessReadUnit(tb, identityWait: identityWait), device === tb,
              unitAIdentity != nil, headlessFailSafeReason(tb) == nil else { return false }
        if tb.storedSpeakerModeIsLine { speakerOutputMode = SpeakerOutputLogic.line }
        await serviceKeyboardVolumeOutput()
        guard device === tb, let link = tb.linkState(),
              ThunderboltEndpointHealth.evaluate(linkState: link).isLive else { return false }
        // Same driver and no power cycle since the levels were last settled:
        // the unit's levels and mutes are kept and saved (changes made while
        // nobody watched, the knob included), nothing written; recording then
        // opens from the step's settled values.
        if let nonce = link.mixerInstance?.nonce,
           tb.settingsStore.levelsSettledAt == .init(nonce: nonce, recoveryCount: link.recoveryCount) {
            await applyMonitorLevelsAtConnect(tb, onlyKeepingUnitLevels: true)
            if device === tb, monitorLevelsSettled?.connection === tb { return true }
        }
        guard device === tb else { return false }
        monitorLevelsSettled = MonitorLevelsSettled(connection: tb, recoveryCount: link.recoveryCount,
                                                    outputs: Set(MonitorLevelsAtConnect.Output.allCases))
        monitorMutesSettled = MonitorMutesSettled(connection: tb, generation: unitAGeneration,
                                                  recoveryCount: link.recoveryCount,
                                                  outputs: Set(MonitorMutesAtConnect.Output.allCases))
        return true
    }

    /// Start saving observed level and mute changes (the agent owns the unit
    /// and its own restore has finished). Listens to the driver's volume and
    /// mute controls, as the window does (`installASPListeners`).
    @MainActor
    func headlessStartRecordingMonitorChanges(_ tb: ThunderboltDeviceConnection) {
        guard device === tb, monitorLevelsSettled?.connection === tb else {
            Self.levelsLog.info("restore agent: level changes are not saved on this connection (levels not settled)")
            return
        }
        if !headlessRecordsMonitorChanges, !TestEnvironment.isRunningTests {
            installASPListeners()
        }
        headlessRecordsMonitorChanges = true
        Self.levelsLog.info("restore agent: saving level and mute changes made while Maestro is closed")
    }

    /// Stop saving observed changes, and stop listening. The listeners hold
    /// this state unretained, so it is kept alive until callbacks already
    /// queued on the main queue have run.
    @MainActor
    func headlessStopRecordingMonitorChanges() {
        guard headlessRecordsMonitorChanges else { return }
        headlessRecordsMonitorChanges = false
        if !TestEnvironment.isRunningTests {
            removeASPListeners()
            DispatchQueue.main.async { withExtendedLifetime(self) {} }
        }
        Self.levelsLog.info("restore agent: stopped saving level and mute changes")
    }
}
