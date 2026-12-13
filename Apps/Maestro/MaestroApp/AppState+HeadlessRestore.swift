import Foundation
import MaestroCore
import MaestroDevice
import os

/// Why a headless restore ended (`AppState.runHeadlessRestore`). Each is a
/// normal end: the entry point (`HeadlessRestore`) logs it and exits 0.
enum HeadlessRestoreOutcome: String, Equatable, Sendable {
    /// The saved state is on the unit and nothing is owed.
    case restored
    /// The driver holds state the app sent: it has served Maestro since it
    /// started, so the unit already has the user's routing and mixers.
    /// Nothing was written.
    case driverNotFresh
    /// The driver does not say whether it is fresh (a build without the
    /// mixer-instance report, or the read failed). Nothing was written.
    case driverStateUnknown
    /// No ThunderBridge or PCIe Symphony (a USB unit, none at all, or the
    /// driver's audio device never appeared).
    case notThunderBridge
    /// The app asked for the unit (`RestoreOwnershipLock`).
    case appTookOver
    /// The app had the unit when the headless run started.
    case appOwnsUnit
}

/// Issue 70: with the Maestro app closed, the saved ThunderBridge/PCIe
/// routing and card mixers reach a fresh driver (after a Mac restart, a
/// replug, a driver update), as Apogee's resident daemon did on every
/// device arrival (og_source/maestrolink/Software/apogDriverPlugInServer.cpp:1021-1028).
///
/// The same restore the app runs at launch, in the same order
/// (`syncSavedStateToHardware`, then the health loop and the D5 mixer
/// restore until nothing is owed), with the app's side effects left out:
/// no window, meters, Mac volume sync, default-output switch, USB, setup
/// recall or driver handover.
extension AppState {
    static let restoreLog = Logger(subsystem: "com.danielraffel.maestro", category: "restore-agent")

    /// Find the ThunderBridge/PCIe Symphony and restore it. The driver's
    /// audio device can appear a little after the PCI function (a restart,
    /// a replug), so discovery is retried for a bounded time.
    @MainActor
    func runHeadlessRestore(discoveryAttempts: Int = 30, discoveryPause: Duration = .seconds(2)) async {
        headlessRestore = true
        launchDiscoveryPending = false
        Self.restoreLog.notice("headless restore: start")
        var connected = false
        for attempt in 1...max(1, discoveryAttempts) {
            guard headlessOutcome == nil else { return }
            let discovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO]
            if let launchDiscoveryOperation { discovered = await launchDiscoveryOperation() }
            else {
                discovered = await Task.detached(priority: .utility) {
                    CoreAudioDeviceConnection.discoverAllSymphonyIO()
                }.value
            }
            guard headlessOutcome == nil else { return }
            let bridges = discovered.filter { $0.transportType == .thunderbolt }
            if !bridges.isEmpty {
                // Only the ThunderBridge/PCIe device is offered: never USB.
                connected = connectAtLaunch(bridges)
                break
            }
            // A USB Symphony and no ThunderBridge device: the unit is in a
            // USB mode. Nothing for the headless restore to do.
            if !discovered.isEmpty || attempt == discoveryAttempts { break }
            try? await Task.sleep(for: discoveryPause)
        }
        guard headlessOutcome == nil else { return }
        guard connected, let tb = device as? ThunderboltDeviceConnection else {
            finishHeadless(.notThunderBridge)
            return
        }
        if connectionMode == .hardware {
            guard await headlessRestoreConnected(tb) else { return }
        } else {
            // The Symphony is off. The health loop reconnects when it comes
            // on (`reconnectHardware`), and the restore runs then.
            Self.restoreLog.notice("headless restore: Symphony not answering; waiting for it")
        }
        guard headlessOutcome == nil, device === tb else { return }
        startThunderboltHealthCheck()
        // D5: as at the app's launch.
        if connectionMode == .hardware { syncCardMixerToHardware() }
    }

    /// On a live endpoint: the fresh-driver check, then the app's launch
    /// steps for ThunderBridge (`initializeHardwareIfNeeded`, `readCardTypes`,
    /// `syncSavedStateToHardware`). False when the run ended here.
    @MainActor
    func headlessRestoreConnected(_ tb: ThunderboltDeviceConnection) async -> Bool {
        if let verdict = await headlessDriverVerdict(tb) {
            finishHeadless(verdict)
            return false
        }
        await initializeHardwareIfNeeded()
        await readCardTypes()
        guard headlessOutcome == nil, device === tb else { return false }
        await syncSavedStateToHardware()
        return headlessOutcome == nil && device === tb
    }

    /// Nil when the driver is fresh: it reports that it holds no app state
    /// for either card mixer (the flags the first 0xB0-0xB3 command of a
    /// mixer sets, kept across an in-place link recovery). Otherwise why the
    /// headless restore must not write.
    @MainActor
    func headlessDriverVerdict(_ tb: ThunderboltDeviceConnection) async -> HeadlessRestoreOutcome? {
        let link = await Task.detached(priority: .utility) { tb.linkState() }.value
        guard let instance = link?.mixerInstance else {
            Self.restoreLog.notice("headless restore: the driver does not report its mixer state; nothing written")
            return .driverStateUnknown
        }
        guard !instance.holdsAppState.contains(true) else {
            Self.restoreLog.notice("headless restore: the driver already holds Maestro's mixers \(instance.holdsAppState.description, privacy: .public); nothing written")
            return .driverNotFresh
        }
        Self.restoreLog.notice("headless restore: fresh driver; restoring the saved state")
        return nil
    }

    /// Nothing is owed on this connection: the card output table and both
    /// card mixers (and the D5 restore), the input routing, the two-unit and
    /// converter replays, and the levels at connect.
    @MainActor
    func headlessRestoreSettled(_ tb: ThunderboltDeviceConnection) -> Bool {
        device === tb && connectionMode == .hardware && !hardwareWritesSuspended
            && unitAIdentityState != .pending
            && !cardOutputTableReplayNeeded && !cardOutputRestoreRunning && !tb.cardMixers.needsRestore
            && cardMixerRestoreRun == nil && !cardMixerLedger.isPending
            && !twoUnitReplayNeeded && !inputRoutingReplayNeeded
            && !converterRoutingReplayNeeded && !(mixedPort2ConverterRouting && converterRoutingRestoreOwed)
            && monitorLevelsOwed == nil
    }

    /// End the run: nothing more reaches the unit from this process, then
    /// the entry point is told (it exits, which releases the ownership lock).
    @MainActor
    func finishHeadless(_ outcome: HeadlessRestoreOutcome) {
        guard headlessOutcome == nil else { return }
        headlessOutcome = outcome
        device?.hardwareWriteGate?.retire()
        stopThunderboltHealthCheck()
        cardMixerRestoreRun?.task.cancel()
        Self.restoreLog.notice("headless restore: done (\(outcome.rawValue, privacy: .public))")
        print("[Maestro] Headless restore: \(outcome.rawValue)")
        headlessFinish?(outcome)
    }

    /// The app asked for the unit: stop before the next command and close
    /// the driver connection.
    @MainActor
    func yieldHeadlessRestore() {
        guard headlessOutcome == nil else { return }
        device?.hardwareWriteGate?.retire()
        (device as? ThunderboltDeviceConnection)?.closeDextClient()
        finishHeadless(.appTookOver)
    }
}
