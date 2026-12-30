import Foundation
import MaestroCore
import MaestroDevice

/// The helper counts the discovery peer, not the per-unit property peers.
final class ControlOnlyPair {
    let discovery: any ControlOnlyPairDiscovery
    let epoch: UInt64
    let listed: [UInt64: UInt16]
    var requested = false
    var firstListedAt: TimeInterval?
    // The deadline belongs to this wait, even across page and layout changes.
    var waitingSince: [DeviceUnit: TimeInterval] = [:]
    var version: UInt64 = 0
    var refusals: UInt64 = 0
    var missed = false

    init(_ discovery: any ControlOnlyPairDiscovery, listed: [UInt64: UInt16]) {
        self.discovery = discovery
        self.epoch = discovery.helperEpoch
        self.listed = listed
    }

    var live: Bool { discovery.isConnected && discovery.helperEpoch == epoch }
}

extension AppState {
    func controlOnlySession(for unit: DeviceUnit) -> ControlOnlySession? {
        unit == .a ? controlOnlySession : secondControlOnlySession
    }

    var controlOnlySettingsSession: ControlOnlySession? {
        controlOnlySession(for: controlOnlyPair == nil ? .a : selectedUnit)
    }

    private var controlSessions: [ControlOnlySession] {
        [controlOnlySession, secondControlOnlySession].compactMap { $0 }
    }

    func invalidateControlOnlySessions() {
        unitAGeneration = UUID()
        for session in controlSessions { session.invalidateEdits() }
    }

    // Also called by the device observer when audio takes over directly.
    func endControlOnlyPair() {
        for session in controlSessions {
            retirePairMeters(session, moving: false)
            session.connection(in: self)?.hardwareWriteGate?.retire()
            session.assignSecondary(nil)
            session.invalidateEdits()
        }
        controlOnlyPair = nil
        secondControlOnlySession = nil
        controlOnlyUnits = []
        selectedUnit = .a
    }

    @MainActor
    func disconnectControlOnlyPair() {
        endControlOnlyPair()
        device = nil
        markHardwareDisconnected()
        transportPresent = false
    }

    @MainActor
    func validateControlOnlyPairAfterWake() async -> Bool {
        let wake = wakeValidationGeneration
        guard let pair = controlOnlyPair,
              let info = await pair.discovery.helperVersionInfo(), !info.controlOnlyListingFailed,
              controlOnlyPair === pair, hardwareSleepState == .validating,
              wake == wakeValidationGeneration, !Task.isCancelled else { return false }
        hardwareSleepState = .awake
        wakeDownProbeCount = 0
        if pair.live, let set = info.eligiblePair {
            _ = await reconcileControlOnlyPair(info, set: set, discovery: pair.discovery)
        } else if !pair.live || !collapseControlOnlyPair(info) {
            disconnectControlOnlyPair()
        }
        replaySuspendedReconnectIfNeeded()
        return true
    }

    /// Only discovery is awaited here. The status following a request must
    /// still name the same set, even after a lost receipt or a concurrent Rescan.
    @MainActor
    func reconcileControlOnlyPair(_ info: XPCHelperVersionReply, set: [UInt64: UInt16],
                                  discovery: any ControlOnlyPairDiscovery) async -> Bool {
        guard unitBDevice == nil, !(device is ThunderboltDeviceConnection) else { return false }
        var status = info
        // The helper forgets the request when its own listing changes, even
        // between two polls here, and a request can be lost. Asking again for a
        // pair it still holds changes nothing.
        // So does a request whose acceptance this app never saw (Rescan or sleep
        // came first): nothing can be placed until it has.
        if controlOnlyPair?.listed != set || !info.controlOnlyPairActive || controlOnlyPair?.requested != true {
            let pair: ControlOnlyPair
            if let existing = controlOnlyPair, existing.listed == set { pair = existing }
            else { pair = ControlOnlyPair(discovery, listed: set) }
            controlOnlyPair = pair
            // Invalidate departed targets before waiting for the receipt.
            placeControlOnlySessions(info, pair: pair)
            let wake = wakeValidationGeneration
            let epoch = controlOnlyDiscoveryEpoch
            func current() -> Bool {
                controlOnlyPair === pair && pair.live && epoch == controlOnlyDiscoveryEpoch
                    && wake == wakeValidationGeneration && !hardwareWritesSuspended && !Task.isCancelled
            }
            let receipt = await discovery.requestSessions(for: info, epoch: pair.epoch)
            guard current() else { return true }
            if receipt == .refused {
                // Pair opt-in is an enhancement. A refusal goes back to the
                // existing single-unit path. That path knows one session, so
                // it must not start with a second one still attached.
                if secondControlOnlySession != nil { disconnectControlOnlyPair() }
                controlOnlyPair = nil
                controlOnlyPairRefusedSet = set
                controlOnlyPairRetryAt = controlOnlyNow() + 10
                return false
            }
            guard let fresh = await discovery.helperVersionInfo(),
                  current(), fresh.eligiblePair == set else { return true }
            // A positive receipt is the app's recorded acceptance. A no-reply
            // result only counts once a fresh status proves the helper kept the
            // pair request. Refusals were handled above and are retried later.
            if receipt == .accepted || fresh.controlOnlyPairActive {
                pair.requested = true
                status = fresh
            } else {
                pair.requested = false
                return true
            }
        }
        guard let pair = controlOnlyPair else { return false }
        pair.missed = false
        controlOnlyPairRefusedSet = nil
        placeControlOnlySessions(status, pair: pair)
        return true
    }

    @MainActor
    func collapseControlOnlyPair(_ info: XPCHelperVersionReply) -> Bool {
        guard info.controlOnlyPairSupported, !info.controlOnlyAudioPresent,
              info.controlOnlyUnits.count == 1, let row = info.controlOnlyUnits.first,
              info.token != 0, row.session?.sessionToken == info.token,
              existingSession(for: row) != nil else { return false }
        placeControlOnlySessions(info, pair: nil)
        return true
    }

    private func existingSession(for row: ControlOnlyUnitInfo) -> ControlOnlySession? {
        controlSessions.first { session in
            guard let unit = session.connection(in: self) else { return false }
            return unit.registryID == row.registryID && unit.identifier.productID == row.productID
                && unit.token == row.session?.sessionToken && unit.isConnected
                && unit.transport.helperEpoch == 0
        }
    }

    /// Resolve *both* old bindings before changing either slot. There is no
    /// suspension point between planning the move and publishing both owners.
    @MainActor
    private func placeControlOnlySessions(_ info: XPCHelperVersionReply, pair: ControlOnlyPair?) {
        typealias Binding = (session: ControlOnlySession, unit: ControlOnlyConnection, report: XPCHelperVersionReply)
        if let pair {
            if pair.firstListedAt == nil { pair.firstListedAt = controlOnlyNow() }
            pair.version = info.version
            pair.refusals = info.controlOnlyRefusedRequests
        }
        let rows = info.controlOnlyUnits // already sorted by location, then registry ID
        func binding(_ row: ControlOnlyUnitInfo) -> Binding? {
            guard let details = row.session, details.state == .ready else { return nil }
            let existing = existingSession(for: row)
            let unit: ControlOnlyConnection
            if let live = existing?.connection(in: self) { unit = live }
            else {
                guard let pair, pair.requested, info.controlOnlyPairActive,
                      let new = pair.discovery.connection(for: row, in: info, epoch: pair.epoch) else { return nil }
                unit = new
            }
            let report = pair == nil ? info : info.sessionReport(row, details)
            return (existing ?? ControlOnlySession(), unit, report)
        }

        if pair != nil {
            for (index, row) in rows.enumerated() {
                let old = controlOnlyUnits.indices.contains(index) ? controlOnlyUnits[index] : nil
                if old?.registryID != row.registryID || old?.session?.sessionToken != row.session?.sessionToken
                    || old?.session?.state != row.session?.state {
                    let prefix = controlMeterPrefix(index == 0 ? .a : .b)
                    noteUSBEvent(prefix + "\(row.mode.modeDescription) · \(row.session?.state.rawValue ?? "listed") · attachment \(row.session?.attachment ?? 0)")
                }
            }
        }
        let first = binding(rows[0])
        let second = rows.count == 2 ? binding(rows[1]) : nil
        if let pair {
            for (slot, binding) in [(DeviceUnit.a, first), (.b, second)] {
                if pair.waitingSince[slot] == nil || binding?.unit !== controlOnlySession(for: slot)?.connection(in: self) {
                    pair.waitingSince[slot] = controlOnlyNow()
                }
            }
        }
        let primaryChanged = controlOnly !== first?.unit
        for session in controlSessions {
            let stays = session === controlOnlySession ? session === first?.session : session === second?.session
            if stays { continue }
            let moving = session === first?.session || session === second?.session
            if !moving {
                session.connection(in: self)?.hardwareWriteGate?.retire()
                if session.connection(in: self) != nil { session.recordLost(now: controlOnlyNow()) }
            }
            retirePairMeters(session, moving: moving)
            session.assignSecondary(nil)
            session.invalidateEdits()
        }

        placingControlOnlySessions = true
        defer { placingControlOnlySessions = false }
        let secondaryChanged = secondControlOnlySession !== second?.session
        if secondaryChanged {
            secondControlOnlySession = second?.session
            if let session = second?.session {
                if session.secondaryConnection != nil { session.recordLost(now: controlOnlyNow()) }
                session.secondaryGeneration = UUID()
                session.invalidateEdits()
                session.assignSecondary(second?.unit)
                session.attachmentToken = second?.unit.token ?? 0
                session.retryAt = 0
                if let second { session.recordOpened(second.unit, now: controlOnlyNow()) }
            }
        } else if let session = second?.session,
                  session.secondaryConnection !== second?.unit {
            if session.secondaryConnection != nil { session.recordLost(now: controlOnlyNow()) }
            session.secondaryGeneration = UUID()
            session.invalidateEdits()
            session.assignSecondary(second?.unit)
            session.attachmentToken = second?.unit.token ?? 0
            if let second { session.recordOpened(second.unit, now: controlOnlyNow()) }
        }
        if secondaryChanged, let second {
            bindPairMeters(second.session, unit: second.unit, slot: .b)
        }
        if primaryChanged { controlOnlySession = first?.session ?? ControlOnlySession() }
        // Symphony 2 can come or go while Symphony 1 is away, so the connection
        // state cannot depend on Symphony 1 changing.
        if primaryChanged || first == nil && (connectionMode == .hardware) != (second != nil) {
            if let first {
                stopMeterPolling()
                stopASPVolumeSync()
                bindPairMeters(first.session, unit: first.unit, slot: .a)
                bindControlOnly(first.unit, report: first.report, session: first.session)
                first.session.retryAt = 0
            } else if second != nil {
                // Symphony 1 is not here. Leave nothing behind for its slot to
                // resolve: the toolbar must not reach a retired attachment.
                stopMeterPolling()
                stopASPVolumeSync()
                device = nil
                clearMeterState()
                transportType = .usb
                transportPresent = true
                connectionMode = .hardware
                isHardwareInitialized = true
                statusMessage = "Waiting for Symphony 1…"
            } else {
                device = nil
                markHardwareDisconnected()
                transportPresent = false
            }
        }
        if pair == nil {
            controlOnlyPair = nil
            first?.session.requiresValidation = false
        }
        if controlOnlyUnits != rows { controlOnlyUnits = rows }
        let preferred = controlOnlyPreference
        let index = preferred.flatMap { choice in
            rows.firstIndex { choice.locationID == 0 ? $0.registryID == choice.registryID : $0.locationID == choice.locationID }
        } ?? rows.firstIndex { $0.registryID == info.controlOnlySelectedRegistryID }
          ?? rows.firstIndex(where: { $0.isCurrent && $0.session?.state == .ready })
          ?? rows.firstIndex(where: { $0.session?.state == .ready }) ?? 0
        selectedUnit = index == 0 ? .a : .b

        for target in [first, second].compactMap({ $0 }) {
            let session = target.session
            if let start = pair?.firstListedAt, session.firstReadyDelay == nil {
                session.firstReadyDelay = max(0, controlOnlyNow() - start)
            }
            session.requiresValidation = true
            target.unit.hardwareWriteGate?.openAfterValidation()
            if session.report != target.report {
                updateControlOnlyReport(target.report, unit: target.unit, session: session)
            }
            scheduleControlOnlyRefresh(session, on: target.unit)
        }
        if first != nil || second != nil {
            if firstControlConnect == nil { firstControlConnect = ProcessInfo.processInfo.systemUptime - launchUptime }
            isHardwareInitialized = true
        }
    }

    @MainActor
    func scheduleControlOnlyRefresh(_ session: ControlOnlySession, on unit: ControlOnlyConnection) {
        guard session.refreshTask == nil, !session.busy, session.levelGesture == nil else { return }
        let settings = controlOnlyNow() >= session.retryAt
        guard settings || (controlOnlyNow() >= session.panelPollAt && usbMeterWindowVisible()) else { return }
        let generation = session.generation(in: self)
        let wake = wakeValidationGeneration
        session.refreshTask = Task { @MainActor [weak self] in
            if let writes = session.formatWrites { _ = await writes.result }
            guard let self, !Task.isCancelled, session.generation(in: self) == generation,
                  session.connection(in: self) === unit, wake == wakeValidationGeneration else { return }
            defer { if !Task.isCancelled { session.refreshTask = nil } }
            guard !session.busy, session.levelGesture == nil, !hardwareWritesSuspended else { return }
            if settings { await refreshControlOnlySettings(unit, session: session) }
            else { await refreshControlOnlyFrontPanel(unit, session: session) }
        }
    }
}

extension XPCHelperVersionReply {
    func sessionReport(_ row: ControlOnlyUnitInfo, _ details: ControlOnlyUnitInfo.Session) -> XPCHelperVersionReply {
        XPCHelperVersionReply(
            version: self.version, followFrontPanel: self.followFrontPanel,
            controlOnlyProductID: row.productID, controlOnlyMode: row.mode,
            controlOnlyIdentity: details.identity, controlOnlyHeadphonesAndInserts: details.headphonesAndInserts,
            controlOnlyMainOutputFormat: details.mainOutputFormat, controlOnlyMainOutputClears: details.mainOutputClears,
            controlOnlyMonitor: details.monitor, controlOnlyMeters: details.meters,
            controlOnlyRefusedRequests: details.refusedRequests, token: details.sessionToken,
            firmware: details.firmware, refusals: self.refusals, controlOnlyUnits: controlOnlyUnits,
            controlOnlyCurrentRegistryID: row.registryID,
            controlOnlySelectedRegistryID: self.controlOnlySelectedRegistryID,
            controlOnlyPairSupported: true, controlOnlyPairActive: self.controlOnlyPairActive,
            controlOnlyFPGAVersions: self.controlOnlyFPGAVersions)
    }
}
