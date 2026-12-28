import Foundation
import MaestroCore
import MaestroDevice
import os

/// How the window's launch put the saved state on a ThunderBridge unit.
enum LaunchStateDecision: Equatable, Sendable {
    /// The driver already holds it, as the last owner stamped: nothing written.
    case adopted(HardwareOwnerStamp)
    /// The full launch restore, and why.
    case fullRestore(String)
}

/// Issue 70: opening Maestro writes nothing to a Symphony that is already
/// set up. The background restore agent (or the window before it quit) put
/// the whole saved state on the unit and card and left a stamp in the
/// hardware owner lock (`HardwareOwnerStamp`). The window adopts that state
/// when the driver it finds is the stamped one: no restore, so a mixer-fed
/// output is not silenced while its mixer is written again. Anything else is
/// the full launch restore, as before.
///
/// The stamp is only ever written by the holder of the lock, and only with
/// nothing owed: by the agent after a fresh restore that settled, by the
/// window at a quit whose writes all returned. The window clears it at
/// launch, so a crash leaves none; the agent clears it before a recovery or
/// a fresh restore, and after a fail-safe stop.
extension AppState {
    /// A write of the restore was refused on `device` (see `restoreWriteRefused`).
    @MainActor
    func noteRestoreWriteRefused(on device: (any DeviceConnection)?, _ what: String) {
        guard let tb = device as? ThunderboltDeviceConnection else { return }
        if restoreWriteRefused !== tb { Self.launchNote("no owner stamp on this connection: refused \(what)") }
        restoreWriteRefused = tb
    }

    static let launchLog = Logger(subsystem: "com.danielraffel.maestro", category: "launch")

    static func launchNote(_ message: String) {
        launchLog.notice("\(message, privacy: .public)")
        print("[Maestro] launch: \(message)")
    }

    /// Why nothing may be stamped or adopted on this connection whatever the
    /// driver says: work owed, or a set-up the stamp does not describe.
    @MainActor
    func ownerStampVeto(_ tb: ThunderboltDeviceConnection) -> String? {
        guard device === tb, transportType == .thunderbolt, connectionMode == .hardware else { return "not connected over ThunderBridge" }
        if hardwareWritesSuspended { return "the Mac is asleep" }
        if connectedUnit != nil { return "the unit is not a Symphony I/O" }
        if converterSystem != nil { return "converters are on the cable" }
        if usesTwoUnitReplay || unitBOnCard || portSelection.selection?.channelCount == 64 { return "two units" }
        if unitAIdentity == nil { return "the unit's identity is not known" }
        if let reason = cardTableUnreadableReason() { return reason }
        if let reason = thunderboltChannelOrderUnknownReason { return reason }
        if !mixerPreferences.isWritable { return "saved mixer state is not available for this unit" }
        if RoutingMixerReset.isPending(.thunderboltCardMixer) || RoutingMixerReset.isPending(.thunderboltInputRouting) {
            return "the routing and mixer reset has not reached the unit yet"
        }
        if recallInFlight { return "a recall is running" }
        return nil
    }

    /// The stamp for what is on the unit now, or why there is none: read
    /// afresh (the ledger sees the driver state with it), nothing owed.
    @MainActor
    func settledOwnerStamp(_ tb: ThunderboltDeviceConnection, link: LinkState?,
                           entry: LinkState?? = nil) -> (HardwareOwnerStamp?, String) {
        if let veto = ownerStampVeto(tb) { return (nil, veto) }
        guard let build = ownerStampBuild else { return (nil, "this app's build is unknown") }
        guard let link, let instance = link.mixerInstance else { return (nil, "the driver does not report its mixer state") }
        // Off or recovering: the unit will come back at its own start-up
        // state, which is not what was saved.
        guard ThunderboltEndpointHealth.evaluate(linkState: link).isLive else {
            return (nil, "the unit is off or its link is recovering")
        }
        guard instance.holdsAppState.count >= 2, instance.holdsAppState.prefix(2).allSatisfy({ $0 }) else {
            return (nil, "the driver does not hold both mixers")
        }
        let owed = headlessRestoreOwed(tb)
        guard owed.isEmpty else { return (nil, "still owed: \(owed.joined(separator: ", "))") }
        guard tb.cardMixers.isRestored, thunderboltInputRoutingWritten, !thunderboltInputTableUncertain,
              thunderboltSeenRecoveryCount == link.recoveryCount else {
            return (nil, "the restore has not completed on this driver state")
        }
        if twoUnitReplayNeeded || converterRoutingReplayNeeded { return (nil, "a replay is owed") }
        if deviceSettingsOwed === tb { return (nil, "a saved device setting was refused by the unit") }
        if restoreWriteRefused === tb { return (nil, "a saved setting was refused by the unit") }
        if let entry, let reason = Self.driverStateMoved(since: entry, link) { return (nil, reason) }
        return (HardwareOwnerStamp(nonce: instance.nonce, recoveryCount: link.recoveryCount,
                                   cardReinitCount: link.cardReinitCount, uid: ownerStampUID, build: build), "")
    }

    /// Why the driver state now is not the one a restore started on (nil:
    /// the same instance at the same recovery and re-init counts). A power
    /// cycle that completed while the restore ran was not replayed by it.
    static func driverStateMoved(since entry: LinkState?, _ link: LinkState) -> String? {
        guard let entry else { return "the driver state at the start of the restore is unknown" }
        guard entry.mixerInstance?.nonce == link.mixerInstance?.nonce,
              entry.recoveryCount == link.recoveryCount, entry.cardReinitCount == link.cardReinitCount else {
            return "the driver state changed during the restore (recovery \(entry.recoveryCount) → \(link.recoveryCount), re-init \(entry.cardReinitCount) → \(link.cardReinitCount))"
        }
        return nil
    }

    /// Why the state on the driver now is not the one the last owner
    /// stamped, nil when it is: a valid stamp for this driver instance at
    /// its counts, both mixers held, this user and build, the unit live.
    @MainActor
    func ownerStampRefusal(_ read: HardwareOwnerStampRead?, link: LinkState?) -> String? {
        guard let read else { return "this process does not hold the hardware owner lock" }
        guard let stamp = read.stamp else { return read.reason }
        guard let link else { return "the driver's link state could not be read" }
        guard ThunderboltEndpointHealth.evaluate(linkState: link).isLive else {
            return "the unit is off or its link is recovering"
        }
        return stamp.adoptRefusal(link: link, uid: ownerStampUID, build: ownerStampBuild)
    }

    /// After the agent's RECOVERY: `prior` carried to the driver state now,
    /// or why not. The same driver instance with no card re-init, at the
    /// same or a later recovery count, both mixers held, the unit live, the
    /// same user and build; the recovery's device settings and input
    /// routing all written, nothing else owed on this Mac.
    @MainActor
    func recoveryOwnerStamp(_ tb: ThunderboltDeviceConnection, prior: HardwareOwnerStamp,
                            link: LinkState?, entry: LinkState?) -> (HardwareOwnerStamp?, String) {
        if let veto = ownerStampVeto(tb) { return (nil, veto) }
        guard let build = ownerStampBuild, build == prior.build, ownerStampUID == prior.uid else {
            return (nil, "the stamp before the recovery is another user's or build's")
        }
        guard let link, let instance = link.mixerInstance else { return (nil, "the driver does not report its mixer state") }
        guard ThunderboltEndpointHealth.evaluate(linkState: link).isLive else {
            return (nil, "the unit is off or its link is recovering")
        }
        guard instance.nonce == prior.nonce, link.cardReinitCount == prior.cardReinitCount,
              link.recoveryCount >= prior.recoveryCount else {
            return (nil, "the stamp before the recovery named another driver state")
        }
        guard instance.holdsAppState.count >= 2, instance.holdsAppState.prefix(2).allSatisfy({ $0 }) else {
            return (nil, "the driver does not hold both mixers")
        }
        guard headlessInputRoutingWritten else { return (nil, "the input routing was not all written") }
        if deviceSettingsOwed === tb { return (nil, "a saved device setting was refused by the unit") }
        if monitorLevelsOwed != nil { return (nil, "the levels at connect are still owed") }
        if restoreWriteRefused === tb { return (nil, "a saved setting was refused by the unit") }
        // Exactly the recovery this replayed: not a later one that completed
        // while its plan ran.
        if let reason = Self.driverStateMoved(since: entry, link) { return (nil, reason) }
        return (HardwareOwnerStamp(nonce: instance.nonce, recoveryCount: link.recoveryCount,
                                   cardReinitCount: link.cardReinitCount, uid: prior.uid, build: build), "")
    }

    // MARK: The window's launch

    /// The launch restore over ThunderBridge, or the adopt (see above). Any
    /// other connection: the launch restore.
    @MainActor
    func restoreOrAdoptSavedStateAtLaunch() async {
        guard let tb = device as? ThunderboltDeviceConnection, transportType == .thunderbolt else {
            restoreOwnership?.writeStamp(nil)
            await restoreSavedStateAtLaunch()
            return
        }
        let decision = await launchDecision(tb)
        restoreOwnership?.writeStamp(nil)
        guard device === tb else { return }
        switch decision {
        case .adopted(let stamp, let link):
            guard adoptSavedStateAtLaunch(tb, link: link) else {
                lastLaunchDecision = .fullRestore("the card's routing rule does not apply (converters)")
                Self.launchNote("full restore: the card's routing rule does not apply (converters)")
                await restoreSavedStateAtLaunch()
                return
            }
            lastLaunchDecision = .adopted(stamp)
            Self.launchNote("adopted the state on the unit, nothing written (stamp: nonce \(String(stamp.nonce, radix: 16)), recovery \(stamp.recoveryCount), re-init \(stamp.cardReinitCount), uid \(stamp.uid), build \(stamp.build))")
            await finishAdoptAtLaunch(tb)
        case .restore(let reason):
            lastLaunchDecision = .fullRestore(reason)
            Self.launchNote("full restore: \(reason)")
            await restoreSavedStateAtLaunch()
        }
    }

    private enum Decision {
        case adopted(HardwareOwnerStamp, LinkState)
        case restore(String)
    }

    /// Right after the lock is taken at launch: the stamp is read once and
    /// cleared. It speaks for this launch only; from here this process owns
    /// the unit, and it stamps again only at a quit with nothing owed, so a
    /// crash leaves none.
    @MainActor
    func takeOwnerStampAtLaunch() {
        guard let lock = restoreOwnership else { return }
        launchStampRead = lock.readStamp()
        lock.writeStamp(nil)
    }

    @MainActor
    private func launchDecision(_ tb: ThunderboltDeviceConnection) async -> Decision {
        guard let lock = restoreOwnership else { return .restore("this process does not hold the hardware owner lock") }
        let read = launchStampRead ?? lock.readStamp()
        launchStampRead = nil
        guard let stamp = read.stamp else { return .restore(read.reason) }
        let link = await Task.detached(priority: .utility) { tb.linkState() }.value
        guard device === tb else { return .restore("the connection changed") }
        if let refusal = ownerStampRefusal(read, link: link) { return .restore(refusal) }
        guard let link else { return .restore("the driver's link state could not be read") }
        if let veto = ownerStampVeto(tb) { return .restore(veto) }
        return .adopted(stamp, link)
    }

    /// Take the stamped state as this connection's own: the card ledger
    /// (both mixers written, the table as saved, the restore complete), the
    /// D5 restore done, the input routing written. Sends nothing.
    @MainActor
    @discardableResult
    func adoptSavedStateAtLaunch(_ tb: ThunderboltDeviceConnection, link: LinkState) -> Bool {
        var routes: [UInt8: Int?] = [:]
        for (destination, source) in thunderboltOutputTable(for: tb, quiet: true) {
            guard let route = thunderboltCardRoute(destination: destination, source: source,
                                                   unitBActive: unitBOnCard) else { continue }
            routes[route.channel] = .some(CardOutputTableOrder.mixer(of: route))
        }
        for channel in thunderboltUnreachedChannels where routes[channel] == nil {
            routes[channel] = .some(nil)
        }
        // The saved capture table is on the unit: the strips are numbered
        // from it (before their card inputs are taken below).
        thunderboltInputRoutingWritten = true
        inputRoutingReplayNeeded = false
        invalidateThunderboltInputMeterMap()
        guard tb.cardMixers.adopt(link, routes: routes) else { return false }
        cardRestoreOwner = (ObjectIdentifier(tb), CardRestoreOwner(storageKey: mixerPreferences.storageKey,
                                                                   layout: cardLayout))
        cardRestoreStripInputs = thunderboltStripInputNumbers()
        cardOutputTableReplayNeeded = false
        cardOutputRetryAttempts = 0
        cardOutputRetryAfter = .distantPast
        cardBlockedChecks = 0
        thunderboltSeenRecoveryCount = link.recoveryCount
        observeCardMixerInstance(link)
        cardMixerLedger.complete()
        updateRestoreStatus()
        return true
    }

    /// What the launch restore would read back without writing: the levels
    /// kept as the unit has them (`onlyKeepingUnitLevels`), the monitor
    /// mode shown, phantom power as the driver reports it, Loop Sync's state
    /// (written only where it differs from the saved choice).
    @MainActor
    private func finishAdoptAtLaunch(_ tb: ThunderboltDeviceConnection) async {
        if cardLayout.slot2 == .micPre8 { applyPhantomObservations(tb.lastLinkState) }
        await applyMonitorLevelsAtConnect(tb, onlyKeepingUnitLevels: true)
        guard device === tb else { return }
        if loopSyncOneUnit { await refreshLoopSync() }
        if let mode = tb.settingsStore.value(for: PropertyAddress(selector: .speakerOutputMode))?.asUInt32 {
            speakerOutputMode = mode
        }
    }

    // MARK: Quit

    /// Decided once, before the quit retires the writes: the stamp a clean
    /// quit leaves, or nil (and why, in the log).
    @MainActor
    func decideOwnerStampAtQuit() {
        guard ownerStampAtQuit == nil else { return }
        guard restoreOwnership != nil, let tb = device as? ThunderboltDeviceConnection else {
            ownerStampAtQuit = .some(nil)
            return
        }
        let (stamp, reason) = settledOwnerStamp(tb, link: tb.linkState())
        if stamp == nil { Self.launchNote("quit: no owner stamp left (\(reason))") }
        ownerStampAtQuit = .some(stamp)
    }

    /// The quit's writes have been waited for: leave the stamp only when
    /// every one returned.
    @MainActor
    func leaveOwnerStampAtQuit(drained: Bool) {
        guard let lock = restoreOwnership else { return }
        var stamp = drained ? (ownerStampAtQuit ?? nil) : nil
        if !drained { Self.launchNote("quit: no owner stamp left (a write was still in the driver)") }
        // A write that was in flight when the stamp was decided and then
        // failed or was deferred left work owed.
        if stamp != nil, let tb = device as? ThunderboltDeviceConnection,
           tb.cardMixers.needsRestore || cardOutputTableReplayNeeded || inputRoutingReplayNeeded {
            Self.launchNote("quit: no owner stamp left (a write that was in flight did not land)")
            stamp = nil
        }
        lock.writeStamp(stamp)
    }
}
