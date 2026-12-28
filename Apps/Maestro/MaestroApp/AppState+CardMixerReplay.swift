import Foundation
import MaestroCore
import MaestroDevice

struct ConverterMixerActivation: Equatable {
    let signature: String
    let audioModeChanges: UInt32
    let mixerInstanceNonce: UInt64?
}

extension AppState {
    @MainActor
    @discardableResult
    func resetMixerDefaults(mixer: Int, editor: inout MixerEditorState, inputElements: [UInt32]) -> Task<Void, Never>? {
        guard editor.canEdit(self) else { return nil }
        let connection = device
        let signature = converterSystem?.routingSignature
        let topology = converterMixerTopologyGeneration.capture()
        let empty = MixerChannelState(level: 0, pan: 0, isMuted: false, isSoloed: false)
        let converterStart = editor.channels.count - port2ConverterMixerChannels.count
        editor.channels = editor.channels.indices.map { $0 >= converterStart ? Self.newConverterMixerStrip : empty }
        editor.swReturnChannel = empty
        editor.softwareReturnSource = 0
        editor.masterLevel = 0
        editor.save(appState: self, selectedMixer: mixer)
        editor = MixerEditorState(appState: self, selectedMixer: mixer)

        guard let connection else { return nil }
        let snapshot = editor
        let usb = connection as? XPCDeviceConnection
        let base = UInt32(mixer + 1) << 16
        let master = base | UInt32(usb == nil ? USBMixerStrip.masterLogicalID : USBMixerStrip.master)
        let softwareReturn = base | UInt32(usb == nil ? USBMixerStrip.softwareReturnLogicalID : USBMixerStrip.softwareReturn)
        let savedSource = UInt32(clamping: mixerPreferences.integer(forKey: "mixerSoftwareReturnSource_\(mixer)"))
        let sendSource = softwareReturnPairCount > 0
            && !TwoUnitMixer.isHeld(shown: 0, saved: savedSource, pairCount: softwareReturnPairCount)

        mixerResetsInFlight += 1
        return Task { @MainActor in
            var completed = false
            var anyStripWriteFailed = false
            defer {
                if !completed {
                    print("[Maestro] Mixer reset did not complete; restoring the saved mixer state on the next service pass")
                    converterMixerRestoreActivation = nil
                    (connection as? ThunderboltDeviceConnection)?.cardMixers.noteOwed()
                    if connection is XPCDeviceConnection {
                        // USB: the restore puts the saved (reset) mixers on the unit.
                        usbRestoreOwed = true
                        usbRestoreRetryAfter = .distantPast
                    }
                }
                mixerResetsInFlight -= 1
            }
            let isCurrent: @MainActor @Sendable () -> Bool = {
                self.device === connection && connection.isConnected && snapshot.canEdit(self)
                    && self.converterSystem?.routingSignature == signature
                    && self.converterMixerTopologyGeneration.isCurrent(topology)
            }
            @MainActor
            func write(_ selector: AudioPropertySelector, _ element: UInt32, _ value: PropertyValue) async -> Bool {
                guard isCurrent() else {
                    print("[Maestro] Mixer reset stopped before \(selector.rawValue) element \(element): connection or chain changed")
                    return false
                }
                do {
                    try await connection.setProperty(.init(selector: selector, element: element), value: value)
                    return true
                } catch {
                    print("[Maestro] Mixer reset write \(selector.rawValue) element \(element) failed: \(error)")
                    return false
                }
            }
            if isCurrent(), mixerPageMayWriteStrips(mixer: mixer, recalling: false) {
                for element in inputElements {
                    guard isCurrent() else { return }
                    // One strip's failed write does not stop the reset (as
                    // before 0.9.43); only a changed connection or chain does.
                    // A failure is remembered: the reset then ends as not
                    // completed, so the saved state is put on the unit again.
                    if await !write(.mixerChannelLevel, element, .float64(0)) { anyStripWriteFailed = true }
                    if await !write(.mixerChannelMute, element, .bool(false)) { anyStripWriteFailed = true }
                }
                guard isCurrent() else { return }
                if await !write(.mixerChannelLevel, master, .float64(0)) { anyStripWriteFailed = true }
            }
            guard isCurrent() else { return }
            if let tb = connection as? ThunderboltDeviceConnection {
                guard await resetPort2ConverterMixerToDefaults(tb, mixer: mixer) else { return }
            }
            if sendSource { guard await write(.mixerSoftwareReturnID, base, .uint32(0)) else { return } }
            if let usb {
                // Keep helper processing in place until the unit has the
                // captured mixer's Software Return controls.
                let controls: [(AudioPropertySelector, PropertyValue)] = [
                    (.mixerChannelLevel, .float64(0)), (.mixerChannelMute, .bool(false)),
                    (.mixerChannelSolo, .bool(false))
                ]
                for (selector, value) in controls {
                    guard isCurrent() else { return }
                    let address = PropertyAddress(selector: selector, element: softwareReturn)
                    if await !usb.setUnitMixerWithRetry(address, value: value, shouldContinue: isCurrent) {
                        print("[Maestro] Mixer reset USB write \(selector.rawValue) element \(softwareReturn) failed")
                        return
                    }
                }
                guard isCurrent() else { return }
                usb.applyHelperSoftwareReturn(usbHelperSoftwareReturn(editing: (mixer, 0, false)))
            } else {
                guard await write(.mixerChannelLevel, softwareReturn, .float64(0)) else { return }
                guard await write(.mixerChannelPan, softwareReturn, .float64(0)) else { return }
                guard await write(.mixerChannelMute, softwareReturn, .bool(false)) else { return }
                guard await write(.mixerChannelSolo, softwareReturn, .bool(false)) else { return }
            }
            completed = !anyStripWriteFailed
        }
    }

    private func port2ConverterMixerStates(mixer: Int, count: Int, signature: String) -> [MixerChannelState] {
        let key = ChannelStateStore.converterMixerKey(signature: signature, mixer: mixer,
                                                       simulated: connectionMode == .simulated)
        let saved: [MixerChannelState] = channelStateStore.load(key) ?? []
        return Array(saved.prefix(count))
            + Array(repeating: Self.newConverterMixerStrip, count: max(0, count - saved.count))
    }

    /// The Mixer page's Reset Mixer Defaults path uses this same write stage
    /// for converter strips, keeping their safety default muted on the card.
    @MainActor
    @discardableResult
    func resetPort2ConverterMixerToDefaults(_ tb: ThunderboltDeviceConnection, mixer: Int) async -> Bool {
        guard device === tb, connectionMode == .hardware,
              let system = converterSystem, system.port2Counted,
              !port2ConverterMixerChannels.isEmpty else { return true }
        let states = Array(repeating: Self.newConverterMixerStrip,
                           count: port2ConverterMixerChannels.count)
        // Only the mix being reset: the other mix keeps what the user set.
        guard (0..<2).contains(mixer) else { return true }
        let writes = ConverterMixerReplay.writes(mixer: mixer, channels: port2ConverterMixerChannels, states: states)
        let topology = converterMixerTopologyGeneration
        let generation = topology.capture()
        do {
            try await tb.writeCardMixerEdits(writes, shouldContinue: {
                tb.isConnected && topology.isCurrent(generation)
            }, gap: cardMixerCommandGap)
            return true
        } catch {
            print("[Maestro] Converter mixer reset failed: \(error)")
            return false
        }
    }

    /// Replay the converter-only card mixer inputs once port 2 is confirmed
    /// active. It uses the same paced, serialized write path and bounded retry
    /// rule as the existing card-mixer restore.
    @MainActor
    @discardableResult
    func servicePort2ConverterMixerRestore(_ tb: ThunderboltDeviceConnection) async -> Bool {
        guard device === tb, connectionMode == .hardware,
              let system = converterSystem,
              system.port2Counted,
              let port2 = secondPortState, port2.audioActive,
              !converterMixerRestoreInFlight else { return false }
        if port2ConverterMixerChannels.isEmpty { return true }
        let signature = system.routingSignature
        let activation = ConverterMixerActivation(signature: signature,
                                                   audioModeChanges: port2.audioModeChanges,
                                                   mixerInstanceNonce: tb.linkState()?.mixerInstance?.nonce)
        if mixedPort2ConverterRouting && activation.mixerInstanceNonce == nil { return false }
        guard converterMixerRestoreActivation != activation else { return true }
        let channels = port2ConverterMixerChannels
        let edits = tb.mixerEdits
        let topology = converterMixerTopologyGeneration
        let editGeneration = edits.capture()
        let topologyGeneration = topology.capture()
        converterMixerRestoreInFlight = true
        defer { converterMixerRestoreInFlight = false }
        let gap = cardMixerCommandGap
        for attempt in 0..<CardMixerReplay.maxAttempts {
            guard device === tb, connectionMode == .hardware,
                  converterSystem?.routingSignature == signature,
                  secondPortState?.audioActive == true,
                  topology.isCurrent(topologyGeneration),
                  edits.isCurrent(editGeneration) else {
                converterMixerRestoreActivation = nil
                return false
            }
            // Read the saved state at the start of each attempt. If a Mixer
            // page edit happens during the transaction, the generation fence
            // aborts before the next command and the next health pass rebuilds
            // from the user's newly saved values.
            var writes: [ThunderboltPreset.Write] = []
            for mixer in 0..<2 {
                let states = port2ConverterMixerStates(mixer: mixer, count: channels.count, signature: signature)
                writes += ConverterMixerReplay.writes(mixer: mixer, channels: channels, states: states)
            }
            guard !writes.isEmpty else { return false }
            do {
                try await tb.writeCardMixerEdits(writes, shouldContinue: {
                    tb.isConnected && edits.isCurrent(editGeneration) && topology.isCurrent(topologyGeneration)
                }, gap: gap)
                guard edits.isCurrent(editGeneration), topology.isCurrent(topologyGeneration),
                      converterSystem?.routingSignature == signature else {
                    converterMixerRestoreActivation = nil
                    return false
                }
                converterMixerRestoreActivation = activation
                print("[Maestro] Port-2 converter card mixers restored: \(writes.count) commands")
                return true
            } catch {
                print("[Maestro] Port-2 converter card mixer restore attempt \(attempt + 1) failed: \(error)")
                if attempt + 1 < CardMixerReplay.maxAttempts {
                    try? await Task.sleep(for: cardMixerEditQuietWindow)
                }
            }
        }
        return false
    }

    /// Input routing changes the receive slots under the card mixer. Rebuild
    /// both mixers immediately after a successful route write; the rewrite also
    /// mutes and unsolos every input left without a strip. Until it lands the
    /// driver keeps each strip whose input changed silent (dext 173). If an
    /// earlier route was refused, `settleThunderboltInputTable` comes first.
    @MainActor
    func thunderboltInputRoutingDidChange() {
        thunderboltInputRoutingWritten = true
        // One that began between the route and here still had the old routes.
        (device as? ThunderboltDeviceConnection)?.mixerEdits.invalidate()
        thunderboltCaptureTableDidChange()
    }

    /// An input route was refused, so the unit and the saved routes differ and
    /// a strip may be silent in the driver. The health loop writes the whole
    /// table again and then both mixers.
    @MainActor
    func thunderboltInputRouteFailed() {
        guard device is ThunderboltDeviceConnection else { return }
        if usesTwoUnitReplay {
            thunderboltInputRoutingWritten = false
            twoUnitReplayNeeded = true
        } else {
            thunderboltInputTableUncertain = true
            inputRoutingReplayNeeded = true
        }
        invalidateThunderboltInputMeterMap()
    }

    /// Passes that hold the mixers back for the input table. Then they are
    /// written anyway, so a unit that keeps refusing a route is not left
    /// without mixers.
    static let inputTableHoldPasses = 5

    /// Before the mixers are written: put the whole input table on the unit if
    /// it is not known to be the saved one. Written first, the mixers' mutes
    /// would tell the driver (build 173) that inputs still to be moved are the
    /// ones the strips were set for. False: the mixers wait for the next pass.
    @MainActor
    func settleThunderboltInputTable() async -> Bool {
        guard thunderboltInputTableUncertain, !usesTwoUnitReplay else { return true }
        guard !thunderboltInputTableRetryRunning else { return false }
        thunderboltInputTableRetryRunning = true
        defer { thunderboltInputTableRetryRunning = false }
        inputRoutingReplayNeeded = false
        await syncInputRoutingToHardware(restoreFollows: true)
        guard thunderboltInputTableUncertain else { return true }
        inputRoutingReplayNeeded = true
        thunderboltInputTableRetries += 1
        return thunderboltInputTableRetries >= Self.inputTableHoldPasses
    }

    /// What arrives on the card's receive slots has changed (an Input
    /// Routing write, the connect-time replay landing or failing), so each
    /// Mixer strip's card input may have moved. The mixers are written again
    /// in full by the restore that already serves a recall's follow-up: the
    /// connection's ledger counts what is owed, and a run only covers what
    /// was owed when it began, so a second change during a run is followed by
    /// another run and none is lost. The mixers stay marked written, so no
    /// output fed from a mixer is switched off meanwhile. It also works after
    /// a link recovery or card re-init, which the Mixer page's own one-time
    /// restore does not follow.
    ///
    /// `startRestore` false: connect and link recovery, whose output sync
    /// runs next and does the one restore in order. Only the debt is noted;
    /// a restore started from here raced that sync, which then ran a second.
    @MainActor
    func thunderboltCaptureTableDidChange(startRestore: Bool = true) {
        invalidateThunderboltInputMeterMap()
        if usesTwoUnitReplay {
            twoUnitReplayNeeded = true
            if startRestore { Task { await replayUnitBSettings() } }
            return
        }
        guard let tb = device as? ThunderboltDeviceConnection else { return }
        tb.cardMixers.noteOwed()
        if startRestore { Task { await serviceCardOutputTable(tb) } }
    }

    /// D5: restore the saved card mixer once on a driver instance that holds no
    /// app mixer state (a fresh dext), even if the Mixer page is never opened.
    /// Launch and reconnect call this after the ThunderBridge health check has
    /// started; identity resolving later calls it again. It only starts a
    /// stored task and returns: nothing in either pipeline waits for it.
    ///
    /// "Fresh" comes from the driver (the 52-word link-state read,
    /// `DriverMixerInstance`), not from a new Swift connection object: an
    /// in-place recovery keeps the driver's state and its flags, so it is never
    /// followed by a restore. A driver without that report gets no restore.
    /// The original's restore was card registers only:
    /// og_source/maestrolink/Software/SymphonyPCIeCardMixer.cpp:1479-1604,1750-1755.
    @MainActor
    func syncCardMixerToHardware() {
        guard let tb = device as? ThunderboltDeviceConnection else { return }
        // Once after the routing and mixer reset: both mixers are written in
        // full even if the driver holds app state, because that state is what
        // the reset removed from this Mac (the driver kept running).
        cardMixerLedger.restoresHeldMixers = cardMixerLedger.restoresHeldMixers
            || RoutingMixerReset.isPending(.thunderboltCardMixer)
        cardMixerRestoreRequested = true
        if let run = cardMixerRestoreRun, run.connection === tb { return }
        cancelCardMixerRestore()
        guard cardMixerRestoreEligible(tb) else {
            // Re-armed when unit A's identity resolves (pending now, or a
            // failed read retried after a recovery); eligibility is checked again.
            cardMixerRestoreAwaitingIdentity = unitAIdentity == nil
            return
        }
        cardMixerRestoreAwaitingIdentity = false
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await CardMixerRestoreRunner.run(self.cardMixerRestoreEnvironment(tb))
            print("[Maestro] D5 card mixer restore: \(outcome)")
            if case .restored = outcome {
                self.refreshSoftwareReturnMeterGains()
                if self.cardMixerLedger.restoresHeldMixers {
                    RoutingMixerReset.clearPending(.thunderboltCardMixer)
                    self.cardMixerLedger.restoresHeldMixers = false
                }
            }
            if self.cardMixerRestoreRun?.token == token {
                self.cardMixerRestoreRun = nil
                self.cardMixerLedger.endAttempt()
            }
        }
        cardMixerRestoreRun = CardMixerRestoreRun(token: token, connection: tb, task: task)
    }

    /// Disconnect, replacement, or a link drop seen by the health loop.
    @MainActor
    func cancelCardMixerRestore() {
        guard let run = cardMixerRestoreRun else { return }
        run.task.cancel()
        cardMixerRestoreRun = nil
        cardMixerLedger.endAttempt()
    }

    /// Identity resolved after launch or reconnect asked for the restore.
    @MainActor
    func rearmCardMixerRestoreAfterIdentity() {
        guard cardMixerRestoreAwaitingIdentity else { return }
        syncCardMixerToHardware()
    }

    /// A healthy health-loop cycle: start another run if launch or reconnect
    /// asked for the restore, none is running, and the ledger still has it
    /// pending (a run that ended not ready, unstable without a recovery,
    /// superseded or failed). The ledger still refuses after an in-place
    /// recovery, and `CardMixerReplay.maxAttempts` bounds the runs.
    @MainActor
    func rearmCardMixerRestoreIfPending() {
        guard cardMixerRestoreRequested, cardMixerRestoreRun == nil, cardMixerLedger.isPending,
              let tb = device as? ThunderboltDeviceConnection, cardMixerRestoreEligible(tb) else { return }
        syncCardMixerToHardware()
    }

    /// Latch a driver instance as soon as it is seen, so an edit made before
    /// the restore task runs cannot hide that the driver started empty.
    @MainActor
    func observeCardMixerInstance(_ link: LinkState?) {
        cardMixerLedger.observe(link)
    }

    /// The Mixer page's recall-time sync leaves a mixer to D5 when D5 owns it
    /// on the serving driver instance (see `CardMixerRestoreLedger.pageDefersSync`).
    @MainActor
    func mixerPageDefersToCardMixerRestore(mixer: Int) async -> Bool {
        guard let tb = device as? ThunderboltDeviceConnection else { return false }
        // The restore writes both mixers in full and is not done yet: a
        // partial copy from the page would only interrupt it.
        if tb.cardMixers.needsRestore { return true }
        let link = await Task.detached(priority: .utility) { tb.linkState() }.value
        guard device === tb else { return true }
        observeCardMixerInstance(link)
        return cardMixerLedger.pageDefersSync(mixer: mixer, instance: link?.mixerInstance,
                                              eligible: cardMixerRestoreEligible(tb))
    }

    @MainActor
    private func cardMixerRestoreEligible(_ tb: ThunderboltDeviceConnection) -> Bool {
        // Not before the restore has completed (it writes both mixers in
        // full and then marks this restore complete, so in practice D5 has
        // nothing left to do on a driver the restore has run on).
        device === tb && !tb.cardMixers.needsRestore && !twoUnitSleeping && !usesTwoUnitReplay
            && connectionMode == .hardware && isHardwareInitialized
            && unitAIdentity != nil && connectedUnit == nil && converterSystem == nil
            && mixerPreferences.isWritable
            && portSelection.selection?.channelCount != 64
            && RoutingResetGuard.refusalReason(board1: primaryBoardReading, board2: secondaryBoardReading) == nil
    }

    @MainActor
    private func cardMixerRestoreEnvironment(_ tb: ThunderboltDeviceConnection) -> CardMixerRestoreRunner.Environment {
        let deferral = replayDeferral
        let edits = tb.mixerEdits
        let layout = cardLayout
        let preferencesKey = mixerPreferences.storageKey
        let ledger = { [weak self] in self?.cardMixerLedger.nonce }
        return CardMixerRestoreRunner.Environment(
            readLink: { await Task.detached(priority: .utility) { tb.linkState() }.value },
            sleep: { try await Task.sleep(for: $0) },
            decide: { [weak self] link in self?.cardMixerLedger.decide(link) ?? .unsupported },
            complete: { [weak self] in self?.cardMixerLedger.complete() },
            giveUp: { [weak self] in self?.cardMixerLedger.giveUp() },
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.cardMixerRestoreEligible(tb) && self.cardLayout == layout
                    && self.mixerPreferences.storageKey == preferencesKey
            },
            recallInFlight: { deferral.isInFlight() },
            epoch: { deferral.currentEpoch() },
            epochValid: { deferral.isValid($0) },
            editGeneration: { edits.capture() },
            beginAttempt: { [weak self] in self?.cardMixerLedger.beginAttempt() ?? false },
            plan: { [weak self] mixers in
                guard let self else { return [] }
                return CardMixerReplay.plan(mixers: mixers, layout: layout, store: self.channelStateStore,
                                            preferences: self.mixerPreferences,
                                            complete: self.cardMixerLedger.restoresHeldMixers,
                                            routes: self.thunderboltCaptureRoutes(unit: .a),
                                            pairCount: self.softwareReturnPairCount)
            },
            replay: { plan, recovery, epoch, generation, progress in
                let started = Date()
                guard let nonce = ledger() else { throw DeviceConnectionError.notConnected }
                let transaction = Task.detached(priority: .utility) {
                    try await tb.replayCardMixer(plan, layout: layout, recoveryCount: recovery, nonce: nonce,
                        shouldContinue: { deferral.isValid(epoch) && edits.isCurrent(generation) },
                        progress: progress)
                }
                try await withTaskCancellationHandler {
                    try await transaction.value
                } onCancel: {
                    transaction.cancel()
                }
                print(String(format: "[Maestro] D5 card mixer replay: %d commands, %d card register writes, %.3f s",
                             CardMixerReplay.commandCount(plan), CardMixerReplay.registerWrites(plan),
                             Date().timeIntervalSince(started)))
            })
    }
}

/// The stored D5 task and the connection it was started for.
struct CardMixerRestoreRun {
    let token: UUID
    let connection: ThunderboltDeviceConnection
    let task: Task<Void, Never>
}
