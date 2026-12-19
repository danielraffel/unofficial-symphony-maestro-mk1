import Foundation
import MaestroCore
import MaestroDevice

struct USBPairPublicationKey: Equatable {
    let connection: ObjectIdentifier
    let generation: UUID
    let epoch, identity: UInt64
    let card0, card1: IOCardType
}

struct USBPlanRow: Equatable {
    let identity: UInt64
    let card0, card1: UInt8
    private var dirtyKey: String { "usbRestorePlanDirty.\(identity)" }
    private var acceptedKey: String { "usbRestorePlanAccepted.\(identity).\(card0).\(card1)" }
    var allStamp: String { UserDefaults.standard.string(forKey: "usbRestorePlanDirty.0") ?? "" }
    var dirtyStamp: String? {
        let legacy = UserDefaults.standard.string(forKey: "usbRestorePlanDirty.\(identity).\(card0).\(card1)") ?? ""
        let local = UserDefaults.standard.string(forKey: dirtyKey) ?? ""
        let stamp = [allStamp,local,legacy].joined(separator: "/")
        return stamp == "//" || UserDefaults.standard.string(forKey: acceptedKey) == stamp ? nil : stamp
    }
    var isDirty: Bool { dirtyStamp != nil }
    var discardIdentity: UInt64 {
        !allStamp.isEmpty && UserDefaults.standard.string(forKey: "usbRestorePlanDiscardedAll") != allStamp ? 0 : identity
    }

    // A unit-wide dirty stamp stays in defaults so every card row can compare
    // against it. Once a current row was accepted, a launch must leave that
    // freshly stored plan alone. Older stamps can also name a single card row.
    static var pendingDiscardIdentities: Set<UInt64> {
        let keys = UserDefaults.standard.dictionaryRepresentation().keys
        var dirtyUnits = Set<UInt64>(), acceptedUnits = Set<UInt64>(), dirtyRows = Set<UInt64>()
        for key in keys where key.hasPrefix("usbRestorePlan") {
            let fields = key.split(separator: ".")
            guard fields.count >= 2, let identity = UInt64(fields[1]) else { continue }
            if fields[0] == "usbRestorePlanDirty", fields.count == 2 {
                if identity == 0 {
                    let row = Self(identity: 0, card0: 0, card1: 0)
                    if UserDefaults.standard.string(forKey: "usbRestorePlanDiscardedAll") != row.allStamp {
                        return [0]
                    }
                } else {
                    dirtyUnits.insert(identity)
                }
            } else if fields.count == 4, let a = UInt8(fields[2]), let b = UInt8(fields[3]) {
                let row = Self(identity: identity, card0: a, card1: b)
                if fields[0] == "usbRestorePlanAccepted", !row.isDirty { acceptedUnits.insert(identity) }
                if fields[0] == "usbRestorePlanDirty", row.isDirty { dirtyRows.insert(identity) }
            }
        }
        return dirtyUnits.subtracting(acceptedUnits).union(dirtyRows)
    }

    func sendDiscard(on peer: XPCDeviceConnection?) -> Task<Bool, Never> {
        if let peer, peer.isConnected {
            return peer.discardPlan(identity: identity, card0: card0, card1: card1)
        }
        return MachXPCTransport().discardPlan(identity: identity, card0: card0, card1: card1)
    }

    static func retryDiscards(on peer: XPCDeviceConnection?, replies: DispatchGroup? = nil) {
        for identity in pendingDiscardIdentities {
            // The signed discard selects all card rows of the identity.
            let row = USBPlanRow(identity: identity, card0: 0, card1: 0)
            let all = row.allStamp
            let reply = row.sendDiscard(on: peer)
            replies?.enter()
            Task.detached {
                defer { replies?.leave() }
                if await reply.value, identity == 0, row.allStamp == all { row.confirmDiscardAll(all) }
            }
        }
    }

    func markDirty() -> String? {
        UserDefaults.standard.set(UUID().uuidString, forKey: dirtyKey)
        return dirtyStamp
    }
    func clearDirty(ifMatching stamp: String?) {
        if let stamp, dirtyStamp == stamp { UserDefaults.standard.set(stamp, forKey: acceptedKey) }
    }
    func confirmDiscardAll(_ sent: String) { UserDefaults.standard.set(sent, forKey: "usbRestorePlanDiscardedAll") }
}

extension AppState {
    @MainActor
    func usbProtectedPairMask() -> UInt32 {
        let routes = cachedOutputRouteMap()
        var mask: UInt32 = 0
        let first = SymphonyIORoutingAddress.ioBoard0Base
        for (destination, source) in routes where (first..<first + 32).contains(destination) {
            if CardOutputTableOrder.mixer(ofSource: source) != nil {
                mask |= 1 << ((destination - first) / 2)
            }
        }
        for hp in SymphonyIOHeadphoneRouting.Headphone.allCases {
            if let sources = usbHeadphoneSources(hp, cachedRoutes: routes),
               CardOutputTableOrder.mixer(ofSource: sources.left) != nil ||
               CardOutputTableOrder.mixer(ofSource: sources.right) != nil {
                mask |= 1 << (16 + hp.rawValue)
            }
        }
        return mask
    }

    func publicationKey(_ usb: XPCDeviceConnection) -> USBPairPublicationKey? {
        guard device === usb, !hardwareWritesSuspended, !converterRoutingSurface, connectedUnit == nil,
              let identity = unitAIdentity, (usbHelperVersion ?? 0) >= XPCDeviceConnection.protectedPairsHelperVersion,
              usbHelperVersionKey?.connection == ObjectIdentifier(usb), usbHelperVersionKey?.epoch == usb.helperEpoch
        else { return nil }
        return USBPairPublicationKey(connection: ObjectIdentifier(usb), generation: unitAGeneration, epoch: usb.helperEpoch,
                                     identity: identity, card0: primaryBoardType, card1: secondaryBoardType)
    }

    var currentUSBPlanRow: USBPlanRow? {
        guard device is XPCDeviceConnection, !isControlOnlyUnit, connectedUnit == nil,
              let identity = unitAIdentity, cardLayout.isKnown else { return nil }
        return USBPlanRow(identity: identity, card0: primaryBoardType.rawValue, card1: secondaryBoardType.rawValue)
    }

    // Bind the notification to the store captured by the edit. Its owner
    // can differ from the visible unit by the time a hardware reply arrives.
    var externalChannelSave: ((UInt64?) -> Void)? {
        guard !(device is XPCDeviceConnection), !isControlOnlyUnit else { return nil }
        return { [weak self] owner in self?.usbSavedPlanChanged(identity: owner ?? 0) }
    }

    func usbSavedPlanChanged(identity: UInt64? = nil) {
        guard connectionMode != .simulated, !isControlOnlyUnit else { return }
        let usb = device as? XPCDeviceConnection
        if usb != nil, usbHelperVersionKnown, (usbHelperVersion ?? 0) < XPCDeviceConnection.restorePlanHelperVersion { return }
        let row = USBPlanRow(identity: identity ?? channelStateStore.identity ?? 0,
                             card0: primaryBoardType.rawValue, card1: secondaryBoardType.rawValue)
        usbPlanEditRevision &+= 1
        if let usb { Task { @MainActor in self.scheduleUSBPlanPublish(on: usb) } }
        let stamp = row.markDirty(), all = row.allStamp
        let peer = usb ?? lastUSBPlanConnection
        let first = row.sendDiscard(on: peer)
        Task { @MainActor in
            var reply = first
            var attempt = 1
            while await !reply.value && row.dirtyStamp == stamp {
                try? await Task.sleep(for: .seconds(Self.restoreRetryPause(attempt)))
                guard !Task.isCancelled, row.dirtyStamp == stamp else { return }
                reply = row.sendDiscard(on: peer)
                attempt += 1
            }
            if row.identity == 0, row.dirtyStamp == stamp, await reply.value { row.confirmDiscardAll(all) }
        }
    }

    /// Whether an edit's plan publication is still waiting for its debounce.
    @MainActor var usbPlanPublishPendingForQuit: Bool {
        usbPlanDebounce != nil && device is XPCDeviceConnection && connectionMode != .simulated
    }

    /// On quit, publish the plan an edit left waiting, within `timeout`. Quitting
    /// within the debounce otherwise left the helper without a plan, and the
    /// next launch restored again (pausing mixer-fed outputs).
    @MainActor
    func flushPendingUSBPlanForQuit(timeout: Duration = .milliseconds(1500)) async {
        let deadline = ContinuousClock.now + timeout
        // Writes that finish while it is sent (a mixer reset's, say) schedule
        // another publication: send that one too, within the same bound.
        for _ in 0..<4 {
            guard usbPlanPublishPendingForQuit, let usb = device as? XPCDeviceConnection else { return }
            usbPlanDebounce?.cancel()
            usbPlanDebounce = nil
            guard usbRestoreTask == nil, publicationKey(usb) != nil else { return }
            publishUSBProtectedPairs(on: usb)
            guard let publication = usbPairPublication else { return }
            let left = deadline - ContinuousClock.now
            guard left > .zero else { return }
            let finished = await withTaskGroup(of: Bool.self) { group in
                group.addTask { await publication.value; return true }
                group.addTask { try? await Task.sleep(for: left); return false }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            guard finished else { return }
            await Task.yield()
        }
    }

    @MainActor
    func scheduleUSBPlanPublish(on usb: XPCDeviceConnection) {
        guard let key = publicationKey(usb), (usbHelperVersion ?? 0) >= XPCDeviceConnection.restorePlanHelperVersion else { return }
        usbPlanDebounce?.cancel()
        usbPlanDebounce = Task { @MainActor [weak self, weak usb] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.usbPlanDebounce = nil
            guard let self, let usb, self.usbRestoreTask == nil, self.publicationKey(usb) == key else { return }
            self.publishUSBProtectedPairs(on: usb)
        }
    }

    /// Capture the old saved mask before the edit. Call only once its route writes succeed.
    @MainActor
    func usbPairEditCompletion() -> (@MainActor () -> Void)? {
        guard let usb = device as? XPCDeviceConnection, let key = publicationKey(usb),
              (usbHelperVersion ?? 0) < XPCDeviceConnection.restorePlanHelperVersion else { return nil }
        let old = usbProtectedPairMask()
        return { [weak self] in
            guard let self, self.publicationKey(usb) == key else { return }
            self.publishUSBProtectedPairs(on: usb, ifChangedFrom: old)
        }
    }

    @MainActor
    func publishUSBProtectedPairs(on usb: XPCDeviceConnection, ifChangedFrom previousMask: UInt32? = nil) {
        guard let update = publicationKey(usb) else { return }
        let mask = usbProtectedPairMask()
        let withPlan = (usbHelperVersion ?? 0) >= XPCDeviceConnection.restorePlanHelperVersion
        guard withPlan || mask != previousMask else { return }
        let completedRestore = previousMask == nil ? usbRestoreTask : nil
        let clearOnly = usbRestoreOwed || usbRestoreTask != completedRestore
        func canReportHeld() -> Bool {
            usbPlanCompletedRestore == update && usbRestoreTask == nil && !usbRestoreOwed &&
                !hardwareWritesSuspended && setupRecallDepth == 0 && mixerResetsInFlight == 0
        }
        let reportAfterRestore = canReportHeld()
        let configure = usbRestoredHelperConfigures
        if withPlan { usbPlanPublicationSequence &+= 1 }
        let revision = usbPlanEditRevision
        let row = USBPlanRow(identity: update.identity, card0: update.card0.rawValue, card1: update.card1.rawValue)
        if withPlan { lastUSBPlanConnection = usb }
        let stamp = row.dirtyStamp
        let sequence = usbPlanPublicationSequence
        let previous = usbPairPublication
        usbPairPublication = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.publicationKey(usb) == update else { return }
            let intersect = (withPlan || mask != 0) && (clearOnly || self.usbRestoreOwed ||
                (self.usbRestoreTask != nil && self.usbRestoreTask != completedRestore))
            let retry = self.usbPairLastFailure?.update == update && self.usbPairLastFailure?.mask == mask
            if !withPlan, retry, previousMask == nil, let configure, self.usbPairLastFailure?.retriedAt == configure { return }
            func current() -> Bool {
                self.publicationKey(usb) == update
                    && (!withPlan || (sequence == self.usbPlanPublicationSequence &&
                        revision == self.usbPlanEditRevision && stamp == row.dirtyStamp))
            }
            var plan: USBRecordedRestorePlan?
            var result = USBPlanPublishResult.storageFailed
            // Re-read the revision and re-record on contention. Continued
            // contention uses the same bounded backoff as a lost reply.
            var attempts = 0, settleChecks = 0
            while attempts < 3 {
                attempts += 1
                guard current() else { return }
                let status = withPlan ? await usb.helperPlanStatus() : nil
                let base = status?.planRevision
                guard current() else { return }
                // A suspended or queued edit may never have reached the helper.
                // Its previous, identical plan would otherwise still skip on launch.
                if status?.supportsUnitHoldsPlan == true, status?.appliedPlanDigest != nil,
                   self.usbRestoredGeneration == update.generation,
                   intersect || usb.settledPlanWriteSequence == nil {
                    if await !usb.discardPlan(identity: row.identity, card0: row.card0, card1: row.card1).value {
                        if current() { self.usbSavedPlanChanged(identity: row.identity) }
                        return
                    }
                    continue // The discard advanced the revision.
                }
                if intersect, let last = self.usbPairLastSuccess, last.key == update,
                   last.mask == 0 || last.mask == mask { return }
                if withPlan && base == nil && !intersect { break }
                if withPlan {
                    usb.settingsStore.refreshSavedValues()
                    if self.usbProtectedPairMask() != mask {
                        self.publishUSBProtectedPairs(on: usb)
                        return
                    }
                }
                let refused = self.refusedUSBPlan.map { $0.key == update && $0.revision == revision && $0.stamp == stamp } ?? false
                if refused && !intersect { return }
                let writes = usb.settledPlanWriteSequence
                if withPlan && !clearOnly && !intersect && !self.usbRestoreOwed &&
                    self.usbRestoredGeneration == update.generation && self.usbRestoredHelperEpoch == update.epoch {
                    plan = await self.recordedUSBRestorePlan(on: usb)
                    guard current(), !self.usbRestoreOwed, self.usbProtectedPairMask() == mask else { return }
                } else { plan = nil }
                var held = false
                if reportAfterRestore, canReportHeld(), let plan, let writes, let status, status.supportsUnitHoldsPlan,
                   status.configures == configure, status.headphoneUnitIdentity == row.identity {
                    held = usb.confirmsPlan(plan, recordedAt: writes, status: status)
                }
                // Writes that echo the restore (the routing and headphone syncs
                // after it) can be in flight or land while the plan is recorded.
                // Wait for them and check again rather than report the plan
                // unconfirmed, or the next launch restores again and pauses the audio.
                if !held, reportAfterRestore, canReportHeld(), plan != nil, settleChecks < 6,
                   status?.supportsUnitHoldsPlan == true,
                   XPCDeviceConnection.planWritesMoved(recorded: writes, settledNow: usb.settledPlanWriteSequence,
                                                       failed: usb.planWriteHasFailed) {
                    settleChecks += 1
                    attempts -= 1
                    print("[USBPlan] writes landed while checking; checking again")
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                if !held, reportAfterRestore, let plan {
                    if let writes, let status {
                        print("[USBPlan] not held: " + usb.planConfirmationGaps(plan, recordedAt: writes, status: status))
                    } else {
                        print("[USBPlan] not held: writes \(writes == nil ? "unsettled" : "settled"), status \(status == nil ? "missing" : "ok")")
                    }
                }
                result = await usb.publishPairs(identity: row.identity, card0: row.card0, card1: row.card1,
                                                 mask: mask, intersect: intersect, plan: plan, baseRevision: base, unitHoldsPlan: held)
                guard current() else { return }
                if result == .planRefused {
                    self.refusedUSBPlan = (update,revision,stamp)
                    plan = nil
                    result = .accepted
                }
                if result != .staleRevision { break }
            }
            guard current() else { return }
            if result == .accepted {
                if plan != nil { row.clearDirty(ifMatching: stamp) }
                self.usbPlanRetryAttempts = 0
                self.usbPlanRetryAfter = nil
                self.usbPairLastSuccess = (update, mask)
                self.usbPairLastFailure = nil
                return
            }
            // A refused narrowing is not a failed save: leave the retry state alone.
            if intersect { return }
            self.usbPairLastFailure = (update, mask, retry ? configure : nil, revision)
            if withPlan {
                self.usbPlanRetryAttempts += 1
                self.usbPlanRetryAfter = Date().addingTimeInterval(Self.restoreRetryPause(self.usbPlanRetryAttempts))
            }
            if self.usbPairFailureLogged != update {
                self.usbPairFailureLogged = update
                print("[Maestro] USB helper did not save the mixer-fed output pairs")
            }
        }
    }
}
