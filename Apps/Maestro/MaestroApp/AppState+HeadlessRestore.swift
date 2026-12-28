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
/// sample rate); port-2 converters, unread cards and a 64-channel system it
/// could not match to what was saved are left alone (`headlessFailSafeReason`).
///
/// Two Symphony I/Os at 64 channels (issue 70, 2026-12-19): only once both
/// units are matched to what was saved for them (`headlessTwoUnitRefusal`),
/// as Apogee's daemon recalled each unit's settings by its hardware unique ID
/// (og_source/symphonymk1/ext/maestrolink/Software/SymphonyIO.cpp:719-745,
/// 4824-4846) and wrote nothing for a unit it had none for (:4858-4875).
/// Then FRESH is the window's launch followed by its two-unit replay; a
/// recovery is the single-unit recovery plus unit B's own input routing and
/// settings, and a power cycle of unit B alone is unit B's part only
/// (`freshTwoUnits`, `recoveryTwoUnits`, `unitBRecovery`). As with one unit,
/// a recovery never rewrites the card's table or mixers.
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
        /// Two units: both units' tables, the card's routes and mixers and
        /// both units' settings (`replayUnitBSettings`), as the window's
        /// health loop sends them at 64 channels.
        case twoUnitReplay
        /// Two units: unit B's own input table and settings only
        /// (`headlessReplayUnitB`); the card's table and mixers stay.
        case unitBSettings
    }

    let steps: [Step]

    /// Both card mixer flags clear on this driver instance.
    static let fresh = HeadlessRestorePlan(steps: [.launchRestore, .volumeKeysOutput, .vbus])

    /// A link recovery seen while owner.
    static let recovery = HeadlessRestorePlan(steps: [.deviceSettings, .inputRoutingOnly])

    /// Two matched units, fresh driver: the window's launch, then its
    /// two-unit replay (at 64 channels the launch leaves routing and mixers
    /// to that replay).
    static let freshTwoUnits = HeadlessRestorePlan(steps: [.launchRestore, .twoUnitReplay, .volumeKeysOutput, .vbus])

    /// Two matched units, unit A's link recovery: the single-unit recovery
    /// (unit A's settings and input routing; the driver keeps the card's
    /// table and mixers), then unit B's own part, which the driver set up
    /// again with its defaults.
    static let recoveryTwoUnits = HeadlessRestorePlan(steps: [.deviceSettings, .inputRoutingOnly, .unitBSettings])

    /// Two matched units, unit B alone switched off and on: unit B's part
    /// only. Nothing is written to unit A or the card.
    static let unitBRecovery = HeadlessRestorePlan(steps: [.unitBSettings])
}

/// Issue 70, two units: what the agent compares between its looks. Both
/// identities, unit B's cards and the driver's unit B generation (bumped each
/// time the driver configures or leaves unit B: SymphonyThunderbridge.cpp,
/// LeaveTwoUnit and ConfigureUnitB), the driver instance and its recovery
/// count.
struct HeadlessTwoUnitMatch: Equatable, Sendable {
    var unitA: UInt64
    var unitB: UInt64
    var unitBCards: SecondUnitInfo
    var unitBGeneration: UInt32
    var nonce: UInt64?
    var recoveryCount: UInt32
}

/// Unit B as the driver last reported it (selector 11, no bus traffic).
struct HeadlessUnitBReport: Equatable, Sendable {
    var present: Bool
    var generation: UInt32
}

/// The agent has stopped writing; read from the thread a two-unit replay
/// runs on.
final class HeadlessWriteStop: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func stop() { lock.lock(); stopped = true; lock.unlock() }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

/// How long the agent waits for unit B at 64 channels, and how it looks
/// (`headlessConfirmTwoUnits`).
struct HeadlessTwoUnitLooks: Sendable {
    var wait: Duration = .seconds(30)
    var looks = 3
    var spacing: Duration = .seconds(1)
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
    /// one Symphony I/O at 32 channels with its cards read, or two at 64
    /// channels matched to what was saved for them (`headlessTwoUnitRefusal`).
    @MainActor
    func headlessFailSafeReason(_ tb: ThunderboltDeviceConnection) -> String? {
        if connectedUnit != nil { return "the connected unit is not a Symphony I/O" }
        if converterSystem != nil || mixedPort2ConverterRouting || cardLayout.converter != nil
            || cardLayout.converterLayout != nil { return "converters" }
        if usesTwoUnitReplay || PortSelection(dataSourceID: tb.portSelectionID()) == .ports1And2 {
            if let reason = headlessTwoUnitRefusal(tb) { return reason }
        }
        if let reason = RoutingResetGuard.refusalReason(board1: primaryBoardReading, board2: secondaryBoardReading) {
            return reason
        }
        return nil
    }

    /// Two units at 64 channels: why they are not the two units the saved
    /// state was made for, nil when they are. Each unit's saved state is kept
    /// under its hardware unique ID, as Apogee's daemon kept it
    /// (og_source/symphonymk1/ext/maestrolink/Software/SymphonyIO.cpp:719-745
    /// reads the ID, :4824-4846 names the settings by it), and nothing is
    /// written for units it has nothing for (:4858-4875). Here that means:
    /// unit A on port 1 and unit B on port 2 are exactly the pair the window
    /// last restored at 64 channels (`TwoUnitPairRecord`), unit B's ID read
    /// for the driver's current set-up of it, the window's own checks for a
    /// two-unit replay (`replayUnitBSettings`), and the units seen the same
    /// on separate looks (`headlessConfirmTwoUnits`). Reads only: no store
    /// is opened and nothing migrated before this passes.
    @MainActor
    func headlessTwoUnitRefusal(_ tb: ThunderboltDeviceConnection) -> String? {
        guard PortSelection(dataSourceID: tb.portSelectionID()) == .ports1And2 else {
            return "64 channels: the Ports setting changed"
        }
        guard let info = unitB, info.setupComplete, unitBDevice is ThunderboltUnitBConnection,
              usesTwoUnitReplay, unitBLayout != nil, unitBInputRoutingAllowed else {
            return "64 channels: unit B is not set up"
        }
        guard let a = unitAIdentity else { return "64 channels: unit A's identity is not known" }
        guard let now = headlessTwoUnitLook(tb) else {
            return "64 channels: unit B's identity was not read for the driver's current set-up of it"
        }
        guard primaryBoardSource == .detected, secondaryBoardSource == .detected,
              unitBBoardSource(slot: 0) == .detected, unitBBoardSource(slot: 1) == .detected else {
            return "64 channels: a unit's cards were not read"
        }
        if let reason = thunderboltChannelOrderUnknownReason { return "64 channels: \(reason)" }
        guard TwoUnitPairRecord.matches(a: a, b: now.unitB, productID: tb.identifier.productID, in: stateDefaults) else {
            return TwoUnitPairRecord.recorded(productID: tb.identifier.productID, in: stateDefaults) == nil
                ? "64 channels: Maestro has not yet set up two units on this card; left for the app (open Maestro once)"
                : "64 channels: these are not the two units, in this order, that Maestro last set up; left for the app"
        }
        // An identity this state already holds for unit B must be the one
        // just read (a different unit with the same cards keeps the
        // connection, `applyUnitB`).
        if let held = unitBIdentity, held != now.unitB { return "64 channels: unit B is another unit than before" }
        guard let confirmed = headlessTwoUnits, confirmed.connection == ObjectIdentifier(tb),
              confirmed.match == now, confirmed.match.unitA == a, confirmed.match.unitBCards == info else {
            return "64 channels: the two units were not the same on separate looks"
        }
        return nil
    }

    /// One look at both units: the driver's cached state (selectors 5 and
    /// 11, no bus traffic) and unit B's ID as read for this very set-up of
    /// it. Nil when any of it cannot be read, the unit is not live, unit B is
    /// not configured, or its ID was read for an earlier set-up.
    @MainActor
    func headlessTwoUnitLook(_ tb: ThunderboltDeviceConnection) -> HeadlessTwoUnitMatch? {
        guard let link = tb.linkState(), ThunderboltEndpointHealth.evaluate(linkState: link).isLive,
              let report = tb.readUnitBState(), report.present, let cards = report.info, cards.setupComplete,
              let a = unitAIdentity, let read = headlessUnitBIdentityRead,
              read.generation == report.generation, read.nonce == link.mixerInstance?.nonce else { return nil }
        return HeadlessTwoUnitMatch(unitA: a, unitB: read.id, unitBCards: cards, unitBGeneration: report.generation,
                                    nonce: link.mixerInstance?.nonce, recoveryCount: link.recoveryCount)
    }

    /// Unit B as the driver reports it now (no bus traffic).
    @MainActor
    func headlessUnitBReport(_ tb: ThunderboltDeviceConnection) -> HeadlessUnitBReport? {
        tb.readUnitBState().map { HeadlessUnitBReport(present: $0.present, generation: $0.generation) }
    }

    /// Unit B's unique ID (one 0xC0 read on port 2, bounded), for the
    /// driver's current set-up of unit B: read again whenever the driver has
    /// set unit B up since (its generation, or the driver instance, moved).
    /// False when it could not be read, or unit B was set up again during
    /// the read.
    @MainActor
    func headlessReadUnitBIdentity(_ tb: ThunderboltDeviceConnection) async -> Bool {
        guard let before = tb.readUnitBState(), before.present else { headlessUnitBIdentityRead = nil; return false }
        let nonce = tb.linkState()?.mixerInstance?.nonce
        if let read = headlessUnitBIdentityRead, read.generation == before.generation, read.nonce == nonce { return true }
        headlessUnitBIdentityRead = nil
        let id = await SymphonyIdentityReader.withDeadline {
            await tb.readHardwareUniqueID(port: ThunderboltUnitBConnection.port)
        }
        guard device === tb, let id, id != 0, let after = tb.readUnitBState(), after.present,
              after.generation == before.generation, tb.linkState()?.mixerInstance?.nonce == nonce else { return false }
        headlessUnitBIdentityRead = (generation: before.generation, nonce: nonce, id: id)
        return true
    }

    /// At 64 channels: wait, at most `wait`, for the driver to set unit B up,
    /// read its ID, then look at both units `looks` times, `spacing` apart.
    /// They count as confirmed only when every look is the same
    /// (kiwimartin's suggestion on issue 70: a stable match across separate
    /// polls, not one snapshot). Reads only: until the agent admits the
    /// units (`headlessAdmitTwoUnits`), finding unit B neither restores Loop
    /// Sync nor chooses the monitor device (`headlessTwoUnitHold`).
    @MainActor
    func headlessConfirmTwoUnits(_ tb: ThunderboltDeviceConnection, wait: Duration, looks: Int,
                                 spacing: Duration, poll: Duration = .milliseconds(250),
                                 stop: () -> Bool = { false }) async {
        headlessTwoUnits = nil
        headlessUnitBWatchedGeneration = nil
        headlessTwoUnitWritesAllowed = false
        applyPortSelection(id: tb.portSelectionID())
        let clock = ContinuousClock()
        let deadline = clock.now + wait
        while device === tb, !stop() {
            refreshUnitB()
            if unitB?.setupComplete == true, unitBDevice != nil { break }
            if clock.now >= deadline { return }
            try? await Task.sleep(for: poll)
        }
        guard device === tb, !stop(), await headlessReadUnitBIdentity(tb), device === tb,
              let first = headlessTwoUnitLook(tb) else { return }
        for _ in 1..<max(looks, 2) {
            try? await Task.sleep(for: spacing)
            guard device === tb, !stop() else { return }
            refreshUnitB()
            _ = await headlessReadUnitBIdentity(tb)
            guard device === tb, headlessTwoUnitLook(tb) == first else {
                Self.restoreNote("two units: they changed between looks; left for the app")
                return
            }
        }
        headlessTwoUnits = (ObjectIdentifier(tb), first)
        headlessUnitBWatchedGeneration = first.unitBGeneration
        Self.restoreNote("two units: unit A \(String(first.unitA, radix: 16)) and unit B \(String(first.unitB, radix: 16)) the same on \(max(looks, 2)) looks")
    }

    /// The gate passed: unit B's ID is the one read, its own saved settings
    /// are the ones kept under that ID, and from here on the writes that
    /// follow unit B (Loop Sync, the monitor device, its names) are
    /// allowed, as in the window.
    ///
    /// Unit B's settings store is bound as the window binds it
    /// (`completeUnitIdentity`), but never from a copy kept before units had
    /// IDs (`allowLegacyMigration: false`): the window has set this pair up
    /// (`TwoUnitPairRecord`), so unit B's settings already sit under its ID.
    @MainActor
    func headlessAdmitTwoUnits(_ tb: ThunderboltDeviceConnection) async {
        guard usesTwoUnitReplay, let match = headlessTwoUnits?.match,
              let b = unitBDevice as? ThunderboltUnitBConnection else { return }
        if unitBIdentity != match.unitB {
            invalidateUnitBIdentity()
            unitBIdentityState = .known(match.unitB)
        }
        unitBIdentityAttempted = true
        let prefix = await b.settingsStore.resolveIdentity(productID: tb.identifier.productID, unit: .b,
                                                           identity: match.unitB, allowLegacyMigration: false)
        // Still the units confirmed: the admission ends at any change meanwhile.
        guard device === tb, unitBDevice === b, headlessTwoUnits?.match == match else { return }
        unitBPeripheralPrefix = prefix.map(CardLayout.peripheralPrefix) ?? unitBPeripheralPrefix
        headlessTwoUnitWritesAllowed = true
        refreshUnitBNamingFromSaved()
        refreshSecondPortState()
    }

    /// The units admitted are no longer known to be the ones there: unit B
    /// went, was made again, the driver set it up again, or the Ports
    /// setting changed. The writes that follow unit B wait until the agent
    /// matches the two units again (`headlessTwoUnitHold`); the agent's
    /// replays are refused until then (`headlessTwoUnitRefusal`). Nothing in
    /// the window.
    func headlessRevokeTwoUnits(_ why: String) {
        guard headlessRestore, headlessTwoUnits != nil || headlessTwoUnitWritesAllowed else { return }
        headlessTwoUnits = nil
        headlessTwoUnitWritesAllowed = false
        Self.restoreNote("two units: \(why); nothing more follows unit B until they are matched again")
    }

    /// Before each two-unit write pass: the units are still the admitted ones
    /// (unit B not set up again, its ID read for this set-up), and the
    /// replay sends nothing if the driver's unit B generation is not the
    /// admitted one. False when it did not run.
    @MainActor
    func headlessReplayTwoUnits(_ tb: ThunderboltDeviceConnection) async -> Bool {
        if let reason = headlessTwoUnitRefusal(tb) {
            Self.restoreNote("two-unit replay not sent: \(reason)")
            return false
        }
        guard let match = headlessTwoUnits?.match else { return false }
        if loopSyncNeedsRestore { await refreshLoopSync(restoring: true, expectedUnitBGeneration: match.unitBGeneration) }
        guard device === tb else { return false }
        await replayUnitBSettings(expectedUnitBGeneration: match.unitBGeneration)
        return true
    }

    /// Unit B alone (it was switched off and on, or the driver set it up
    /// again after unit A's recovery): its own input table and settings, as
    /// the single-unit recovery puts back unit A's. The driver sets a
    /// returning unit B up with default routing, the default optical format
    /// and its Loop Sync role (SymphonyThunderbridge.cpp, ConfigureUnitB); the
    /// card's output table and mixers are the card's and stay as they are.
    @MainActor
    func headlessReplayUnitB(_ tb: ThunderboltDeviceConnection) async -> Bool {
        if let reason = headlessTwoUnitRefusal(tb) {
            Self.restoreNote("unit B not restored: \(reason)")
            return false
        }
        guard let match = headlessTwoUnits?.match, let b = unitBDevice as? ThunderboltUnitBConnection,
              let layoutB = unitBLayout else { return false }
        if loopSyncNeedsRestore { await refreshLoopSync(restoring: true, expectedUnitBGeneration: match.unitBGeneration) }
        guard device === tb, unitBDevice === b else { return false }
        var plan = makeTwoUnitReplay(tb: tb, b: b, layoutB: layoutB)
        plan.units = [.b]
        plan.tables = plan.tables.filter { if case .unit(.b, _, _) = $0 { true } else { false } }
        plan.settings = plan.settings.filter { if case .unit(.b, _, _) = $0 { true } else { false } }
        plan.card = []
        plan.mixerLayouts = nil
        plan.consumesRoutingReset = false
        let stop = headlessWriteStop
        guard let link = tb.linkState() else { return false }
        headlessUnitBReplayRunning = true
        defer { headlessUnitBReplayRunning = false }
        do {
            try await Task.detached(priority: .utility) {
                try tb.replayTwoUnits(plan, unitB: b, recoveryCount: link.recoveryCount,
                                      unitBGeneration: match.unitBGeneration,
                                      shouldContinue: { !stop.isStopped })
            }.value
        } catch {
            Self.restoreNote("unit B: not all of its settings were written: \(error)")
            return false
        }
        guard device === tb, unitBDevice === b else { return false }
        refreshUnitBNamingFromSaved()
        Self.restoreNote("unit B: input routing and settings written")
        return true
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
                          poll: Duration = .milliseconds(100),
                          twoUnits: HeadlessTwoUnitLooks = HeadlessTwoUnitLooks(),
                          stop: () -> Bool = { false }) async -> Bool {
        // Reads only from here until the units are admitted again: what the
        // driver says now may be another unit B (`headlessTwoUnitHold`).
        headlessTwoUnitWritesAllowed = false
        await initializeHardwareIfNeeded()
        await readCardTypes()
        let clock = ContinuousClock()
        let deadline = clock.now + identityWait
        while device === tb, unitAIdentityState == .pending, clock.now < deadline {
            try? await Task.sleep(for: poll)
        }
        // At 64 channels, unit B as well (one Symphony I/O: nothing here).
        if device === tb, connectedUnit == nil, unitAIdentity != nil,
           PortSelection(dataSourceID: tb.portSelectionID()) == .ports1And2 {
            await headlessConfirmTwoUnits(tb, wait: twoUnits.wait, looks: twoUnits.looks,
                                          spacing: twoUnits.spacing, stop: stop)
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
        case .twoUnitReplay:
            twoUnitReplayNeeded = true
            twoUnitRetryAfter = .distantPast
            _ = await headlessReplayTwoUnits(tb)
        case .unitBSettings:
            headlessUnitBWritten = await headlessReplayUnitB(tb)
        }
    }

    /// Recovery: the saved capture table and the card host inputs, without
    /// marking the mixers owed: the driver kept or replayed them, and their
    /// inputs are the XLink slots this table puts back.
    @MainActor
    func headlessReplayInputRouting(_ tb: ThunderboltDeviceConnection) async {
        headlessInputRoutingWritten = false
        guard connectedUnit == nil else { return }
        // The driver keeps a strip silent until its input is back, and with
        // Maestro closed nothing else brings it: a refused route is tried again.
        for attempt in 0..<6 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            guard device === tb, !headlessWriteStop.isStopped else { return }
            await refreshThunderboltChannelOrder(tb)
            if let reason = thunderboltChannelOrderUnknownReason {
                Self.restoreNote("input routing not written: \(reason)")
                continue
            }
            let writes = InputRoutingReplay.writes(
                saved: peripheralRoutingCache(direction: "input").load() ?? [:],
                columns: cardLayout.inputRoutingColumns, pairCount: tb.identifier.mode.channelCount / 2)
            var written = 0
            for write in writes {
                guard device === tb, !headlessWriteStop.isStopped else { return }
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
            headlessInputRoutingWritten = device === tb && written == writes.count
            if headlessInputRoutingWritten { break }
        }
        guard device === tb else { return }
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
        if usesTwoUnitReplay, twoUnitReplayNeeded || twoUnitReplayRunning { owed.append("two-unit replay") }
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
            // Two units: the window's health loop retries the replay with its
            // own growing pause (`twoUnitRetryAfter`).
            if usesTwoUnitReplay, twoUnitReplayNeeded, !stop() {
                guard await headlessReplayTwoUnits(tb) else { return headlessRestoreOwed(tb) }
            }
        }
        return headlessRestoreOwed(tb)
    }

    /// Stop everything this state could still send (the agent is handing
    /// the unit over): no new write is admitted from here on.
    @MainActor
    func headlessStopWriting() {
        headlessWriteStop.stop()
        headlessStopRecordingMonitorChanges()
        stopMicPreDAWSync()
        // A two-unit replay in flight stops at its next write and then
        // unlocks the units. Until it has (`headlessFinishTwoUnitReplay`,
        // then the agent's drain retires the gate), the gate admits that
        // unlock and nothing else (`HardwareWriteGate.close`), so no unit is
        // left locked and no other write goes out meanwhile.
        if twoUnitReplayRunning || headlessUnitBReplayRunning {
            device?.hardwareWriteGate?.close()
        } else {
            device?.hardwareWriteGate?.retire()
        }
        stopThunderboltHealthCheck()
        cardMixerRestoreRun?.task.cancel()
    }

    /// Wait, at most `limit`, for a two-unit replay that was told to stop to
    /// end (its unlock included).
    @MainActor
    func headlessFinishTwoUnitReplay(limit: Duration) async {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while twoUnitReplayRunning || headlessUnitBReplayRunning, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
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
        // Two units: changes are not saved at 64 channels (below), so unit B
        // is not waited for here.
        guard PortSelection(dataSourceID: tb.portSelectionID()) != .ports1And2 else { return false }
        guard await headlessReadUnit(tb, identityWait: identityWait), device === tb,
              unitAIdentity != nil, headlessFailSafeReason(tb) == nil else { return false }
        // Two units: the levels at connect and their recording are unit A's
        // only, so changes are not saved at 64 channels (as before issue 70's
        // two-unit restore).
        guard !usesTwoUnitReplay else { return false }
        if tb.storedSpeakerModeIsLine { speakerOutputMode = SpeakerOutputLogic.line }
        await serviceKeyboardVolumeOutput()
        guard device === tb, let link = tb.linkState(),
              ThunderboltEndpointHealth.evaluate(linkState: link).isLive else { return false }
        // Same driver and no power cycle since the levels were last settled:
        // the unit's levels and mutes are kept and saved (changes made while
        // nobody watched, the knob included), nothing written; recording then
        // opens from the step's settled values.
        // Otherwise (the unit power-cycled or the driver restarted since,
        // or a driver without a nonce) the unit may be at its start-up
        // levels: nothing is saved until a restore settles them at this
        // driver state (2026-12-13: a boot level of -20 was saved as the
        // user's after a hand-over).
        guard let nonce = link.mixerInstance?.nonce,
              tb.settingsStore.levelsSettledAt == .init(nonce: nonce, recoveryCount: link.recoveryCount) else {
            Self.levelsLog.info("restore agent: adopted; the levels were not settled at this driver state, so changes are not saved")
            return false
        }
        await applyMonitorLevelsAtConnect(tb, onlyKeepingUnitLevels: true)
        return device === tb && monitorLevelsSettled?.connection === tb
    }

    /// Start saving observed level and mute changes (the agent owns the unit
    /// and its own restore has finished). Listens to the driver's volume and
    /// mute controls, as the window does (`installASPListeners`).
    @MainActor
    func headlessStartRecordingMonitorChanges(_ tb: ThunderboltDeviceConnection) {
        guard !usesTwoUnitReplay else {
            Self.levelsLog.info("restore agent: level changes are not saved with two units")
            return
        }
        guard device === tb, monitorLevelsSettled?.connection === tb else {
            Self.levelsLog.info("restore agent: level changes are not saved on this connection (levels not settled)")
            return
        }
        if !headlessRecordsMonitorChanges { installASPListeners() }
        headlessRecordsMonitorChanges = true
        Self.levelsLog.info("restore agent: saving level and mute changes made while Maestro is closed")
    }

    /// Stop saving observed changes, and stop listening (exactly the
    /// listeners added; none on a device that has gone).
    @MainActor
    func headlessStopRecordingMonitorChanges() {
        guard headlessRecordsMonitorChanges else { return }
        headlessRecordsMonitorChanges = false
        removeASPListeners()
        Self.levelsLog.info("restore agent: stopped saving level and mute changes")
    }
}

/// Issue 70: the ordered pair of Symphony I/Os (unit A on port 1, unit B on
/// port 2) the window last restored at 64 channels, by hardware ID, per
/// product. The restore agent writes to two units only when they are this
/// pair. Recorded by the window only; nothing older is converted, so until
/// the window has run once with two units the agent leaves them alone.
enum TwoUnitPairRecord {
    static func key(productID: UInt16) -> String { "twoUnitRestorePair.v1.\(productID)" }

    static func text(a: UInt64, b: UInt64) -> String {
        "a=\(String(a, radix: 16)).b=\(String(b, radix: 16))"
    }

    static func record(a: UInt64, b: UInt64, productID: UInt16, in defaults: UserDefaults) {
        let value = text(a: a, b: b)
        if defaults.string(forKey: key(productID: productID)) != value {
            defaults.set(value, forKey: key(productID: productID))
        }
    }

    static func recorded(productID: UInt16, in defaults: UserDefaults) -> String? {
        defaults.string(forKey: key(productID: productID))
    }

    static func matches(a: UInt64, b: UInt64, productID: UInt16, in defaults: UserDefaults) -> Bool {
        recorded(productID: productID, in: defaults) == text(a: a, b: b)
    }
}
