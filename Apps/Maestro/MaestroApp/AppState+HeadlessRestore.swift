import Foundation
import MaestroCore
import MaestroDevice
import os

/// Issue 70: what the background restore agent (`RestoreAgent`) writes, in
/// order, in one place. Lists from planning p148 "Write order": (a) a fresh
/// driver, (b) a unit power cycle (link recovery) the agent saw while it
/// owned the unit.
///
/// Never written unattended, by either list: the speaker set and a saved
/// Line mode (both can make other outputs play, or play at full level), the
/// prefix (no hardware), the saved card-input clock (can unlock the unit),
/// the analog input/output reference levels, soft limit and every Mic Pre
/// setting (gain and 48 V with nobody at the Mac), sample rate, port mode,
/// the Mac's default output and volume sync. Two units, 64 channels and
/// port-2 converters are left alone entirely (`headlessFailSafeReason`).
struct HeadlessRestorePlan: Equatable, Sendable {
    enum Step: String, CaseIterable, Sendable {
        /// Optical format, S/PDIF Replaces and Mirrors (`reapplyDigitalSettings`).
        case digitalSettings
        /// `ownedSettings`, filtered as described there.
        case ownedSettings
        /// Levels and mutes at connect: quieter only, towards muted (M1).
        case levelsAtConnect
        /// One unit's Loop Sync output.
        case loopSync
        /// The saved capture table, the routing restore that follows owing
        /// the mixers (`syncInputRoutingToHardware(restoreFollows:)`), and
        /// the card host inputs.
        case inputRouting
        /// The saved capture table and the card host inputs only. The
        /// driver replays outputs and mixers itself on a recovery, so the
        /// mixers are not marked owed and nothing else is rewritten.
        case inputRoutingOnly
        /// Card outputs and both card mixers, in the app's order: direct
        /// routes and disabled mixer-fed outputs, then each mixer in full
        /// before its routes.
        case outputTable
        /// The saved headphone sources and their crosspoints.
        case headphoneSources
        /// Which output the Mac's volume keys move (a driver mapping).
        case volumeKeysOutput
        /// The VBus size the driver serves.
        case vbus
    }

    let steps: [Step]

    /// (a) Both card mixer flags clear on this driver instance.
    static let fresh = HeadlessRestorePlan(steps: [
        .digitalSettings, .ownedSettings, .levelsAtConnect, .loopSync,
        .inputRouting, .outputTable, .headphoneSources, .volumeKeysOutput, .vbus,
    ])

    /// (b) A link recovery seen while owner. Outputs, mixer-fed routes,
    /// mixers, optical, Replaces, Mirrors, clock and Loop Sync are the
    /// driver's replay.
    static let recovery = HeadlessRestorePlan(steps: [
        .levelsAtConnect, .inputRoutingOnly, .ownedSettings, .headphoneSources,
    ])

    /// The owned settings written unattended: a saved monitor mode other
    /// than Line, dim only where saved on (on is quieter, and dim cannot be
    /// read back), mono, the front-panel meter sources, peak and over hold.
    static let ownedSettings: Set<AudioPropertySelector> = [
        .speakerOutputMode,
        .outputDim, .outputSumToMono,
        .headphone1Dim, .headphone1SumToMono,
        .headphone2Dim, .headphone2SumToMono,
        .frontPanelMeterBank, .metersShowInput,
        .peakHoldMode, .oversHoldMode,
    ]

    /// Written only when the saved value is on.
    static let onlyWhenOn: Set<AudioPropertySelector> = [.outputDim, .headphone1Dim, .headphone2Dim]

    static func isOn(_ value: PropertyValue) -> Bool {
        switch value {
        case .uint32(let v): v != 0
        case .int32(let v): v != 0
        case .bool(let v): v
        default: false
        }
    }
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
        guard device === tb else { return false }
        await refreshThunderboltChannelOrder(tb)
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
        case .digitalSettings:
            await reapplyDigitalSettings()
        case .ownedSettings:
            await headlessWriteOwnedSettings(tb)
        case .levelsAtConnect:
            await applyMonitorLevelsAtConnect(tb)
        case .loopSync:
            if loopSyncOneUnit { await refreshLoopSync() }
        case .inputRouting:
            await syncInputRoutingToHardware(restoreFollows: true)
        case .inputRoutingOnly:
            await headlessReplayInputRouting(tb)
        case .outputTable:
            await syncOutputRoutingToHardware()
        case .headphoneSources:
            await headlessWriteHeadphoneSources(tb)
        case .volumeKeysOutput:
            await serviceKeyboardVolumeOutput()
        case .vbus:
            await serviceVBus()
        }
    }

    @MainActor
    func headlessWriteOwnedSettings(_ tb: ThunderboltDeviceConnection) async {
        var written = 0, refused = 0
        for entry in tb.settingsStore.entries() {
            let selector = entry.address.selector
            guard HeadlessRestorePlan.ownedSettings.contains(selector) else { continue }
            if selector == .speakerOutputMode, entry.value.asUInt32 == SpeakerOutputLogic.line { continue }
            if HeadlessRestorePlan.onlyWhenOn.contains(selector), !HeadlessRestorePlan.isOn(entry.value) { continue }
            guard device === tb else { return }
            do {
                try await tb.setProperty(entry.address, value: entry.value)
                written += 1
            } catch {
                refused += 1
            }
        }
        Self.restoreNote("owned settings: \(written) written" + (refused == 0 ? "" : ", \(refused) refused"))
    }

    /// The saved headphone sources: the unit's record of the choice, then
    /// the audible crosspoint from the saved output routing.
    @MainActor
    func headlessWriteHeadphoneSources(_ tb: ThunderboltDeviceConnection) async {
        let saved: [(SymphonyIOHeadphoneRouting.Headphone, AudioPropertySelector)] =
            [(.headphone1, .headphone1RoutingID), (.headphone2, .headphone2RoutingID)]
        for (headphone, selector) in saved {
            let address = PropertyAddress(selector: selector)
            guard device === tb, let value = tb.settingsStore.value(for: address),
                  let id = value.asUInt32 else { continue }
            try? await tb.setProperty(address, value: value)
            await HeadphoneCrosspoint.apply(headphone, sourceID: id, device: tb,
                                            cachedRoutes: cachedOutputRouteMap(),
                                            transport: .thunderbolt, state: self)
        }
    }

    /// (b) The saved capture table and the card host inputs, without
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

    /// What is still owed after (a), empty when nothing is: the card output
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

    /// After (a): the passes the app's health loop would make (channel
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
        device?.hardwareWriteGate?.retire()
        stopThunderboltHealthCheck()
        cardMixerRestoreRun?.task.cancel()
    }
}
