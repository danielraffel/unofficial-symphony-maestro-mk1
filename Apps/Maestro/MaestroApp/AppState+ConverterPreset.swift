import Foundation
import MaestroCore
import MaestroDevice

/// Whole-unit presets with converters on port 1 (`ConverterPreset`). With a
/// Symphony I/O on port 1 and converters on port 2 the Symphony's own preset
/// carries the converters' part (`ThunderboltPresetBundle.swift`).
extension AppState {
    private struct ConverterPresetTarget {
        let system: ConverterSystem
        let layout: ConverterRoutingLayout
    }

    /// The identified converter chain, nil while a unit is not identified.
    private var converterPresetTarget: ConverterPresetTarget? {
        guard converterRoutingSurface, cardLayout.converterLayout != nil, converterRoutingSignature != nil,
              let system = converterSystem, let layout = converterRoutingLayout else { return nil }
        return ConverterPresetTarget(system: system, layout: layout)
    }

    private static let converterPresetNotReady =
        "Maestro has not identified every converter yet. Check that they are all powered on, then try again."

    /// What is saved for the converters now.
    @MainActor
    private func currentConverterPreset(_ target: ConverterPresetTarget,
                                        connection: ThunderboltDeviceConnection) -> ConverterPreset {
        let port1Count = cardLayout.mixerChannels.count
        var mixers: [ThunderboltPreset.Mixer] = [], port2: [[MixerChannelState]] = []
        for index in 0..<2 {
            let snapshot = MixerStateSnapshot(channelCount: port1Count, mixer: index, store: channelStateStore,
                                              preferences: mixerPreferences)
            mixers.append(ThunderboltPreset.Mixer(snapshot: snapshot))
            port2.append(Array(mixerStripStates(unitA: snapshot.channels, mixer: index).dropFirst(port1Count)))
        }
        let names = UserDefaults.standard.string(forKey: mixerNamesKey())
            .flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
        func hold(_ selector: AudioPropertySelector) -> UInt32? {
            connection.settingsStore.value(for: PropertyAddress(selector: selector))?.asUInt32
        }
        return ConverterPreset(
            chain: .init(system: target.system, layout: target.layout, edits: converterRoutingEdits, port2Strips: port2),
            mixers: mixers, channelNames: names,
            peakHoldMode: hold(.peakHoldMode), overHoldMode: hold(.oversHoldMode))
    }

    @MainActor
    private func converterPresetWrites(_ preset: ConverterPreset,
                                       _ target: ConverterPresetTarget) -> [ConverterPreset.Write] {
        preset.writes(layout: target.layout, port1Inputs: thunderboltMixerInputNumbers(),
                      port2Inputs: port2ConverterMixerChannels.map(\.hardwareIndex),
                      softwareReturnPairs: softwareReturnPairCount)
    }

    @MainActor
    private func validate(_ preset: ConverterPreset, _ target: ConverterPresetTarget) throws {
        try preset.validate(system: target.system, layout: target.layout,
                            port1Count: cardLayout.mixerChannels.count,
                            port2Count: port2ConverterMixerChannels.count)
    }

    @MainActor
    func saveConverterPresetBundle(to url: URL, connection: ThunderboltDeviceConnection) throws {
        guard let target = converterPresetTarget, mixerPreferences.isWritable else {
            throw ThunderboltPreset.RecallError.cannotSave(Self.converterPresetNotReady)
        }
        let preset = currentConverterPreset(target, connection: connection)
        // A file that could not be loaded again must not be written.
        do { try validate(preset, target) } catch ThunderboltPreset.RecallError.unsupported(let why) {
            throw ThunderboltPreset.RecallError.cannotSave(why)
        }
        try preset.writeBundle(to: url)
    }

    /// Load a converter preset. The units get all of it first; what Maestro
    /// keeps changes only after that. If a write fails, what was saved before
    /// goes back on the units, now or on a later health pass.
    @MainActor
    func loadConverterPresetBundle(from url: URL, connection: ThunderboltDeviceConnection) async throws {
        let preset = try ConverterPreset.loadBundle(from: url)
        guard let target = converterPresetTarget, mixerPreferences.isWritable else {
            throw ThunderboltPreset.RecallError.unsupported(Self.converterPresetNotReady)
        }
        try validate(preset, target)
        let signature = target.system.routingSignature
        let writes = converterPresetWrites(preset, target)

        // Edits wait for the load, and a restore that is running stops.
        converterPresetLoading = true
        defer { converterPresetLoading = false }
        converterRoutingEditGeneration.invalidate()
        connection.mixerEdits.invalidate()
        let topology = converterMixerTopologyGeneration.capture()
        let edits = connection.mixerEdits.capture()
        let recovery = await Task.detached(priority: .utility) { connection.linkState()?.recoveryCount }.value
        func unchanged(_ count: UInt32?) -> Bool {
            !hardwareWritesSuspended && device === connection && converterRoutingSignature == signature
                && converterMixerTopologyGeneration.isCurrent(topology) && count == recovery
        }
        do {
            guard unchanged(recovery) else { throw DeviceConnectionError.notConnected }
            try await queueConverterPreset {
                try connection.applyConverterPreset(writes, signature: signature, recoveryCount: recovery)
            }
            let count = await Task.detached(priority: .utility) { connection.linkState()?.recoveryCount }.value
            guard unchanged(count) else {
                throw ThunderboltPreset.RecallError.failed("the converters changed while the preset was loading")
            }
        } catch {
            converterPresetRestoreOwed = true
            converterPresetRestoreAttempts = 0
            converterPresetRestoreAfter = .distantPast
            await serviceConverterPresetRestore(connection)
            throw error
        }

        converterPresetLoading = false
        converterRoutingEdits = preset.chain.edits(target.layout)
        converterRoutingStore?.save(converterRoutingEdits)
        for (index, mixer) in preset.mixers.enumerated() {
            saveMixerStrips(mixer.channels + preset.chain.port2Strips[index], mixer: index)
        }
        try channelStateStore.saveMixerPreset(preset.mixers, sourceCount: 32)
        UserDefaults.standard.set(String(data: try JSONEncoder().encode(preset.channelNames), encoding: .utf8),
                                  forKey: mixerNamesKey())
        // A port-2 restore that read the old strips may have finished behind
        // the load: it runs again from what is saved now. A mixer control
        // moved during the load puts everything owed.
        let edited = !connection.mixerEdits.isCurrent(edits)
        connection.mixerEdits.invalidate()
        converterMixerRestoreActivation = nil
        converterPresetRestoreOwed = edited
        converterPresetRestoreAttempts = 0
        converterPresetRestoreAfter = .distantPast

        // The meter hold times, through the write Device Settings uses.
        for (selector, value) in [(AudioPropertySelector.peakHoldMode, preset.peakHoldMode),
                                  (.oversHoldMode, preset.overHoldMode)] {
            let address = PropertyAddress(selector: selector)
            guard let value, connection.settingsStore.value(for: address)?.asUInt32 ?? 0 != value else { continue }
            do { try await connection.setProperty(address, value: .uint32(value)) }
            catch { print("[Maestro] Converter preset: \(selector) not restored: \(error)") }
        }
        refreshSoftwareReturnMeterGains()
        statusMessage = "Settings loaded."
        viewReloadToken = UUID()
    }

    /// After a load that failed partway: everything saved for the converters
    /// goes on them again, with a growing pause between failed attempts.
    @MainActor
    func serviceConverterPresetRestore(_ connection: ThunderboltDeviceConnection) async {
        guard converterPresetRestoreOwed, device === connection, connectionMode == .hardware,
              !hardwareWritesSuspended, Date() >= converterPresetRestoreAfter,
              let target = converterPresetTarget else { return }
        let signature = target.system.routingSignature
        let generation = connection.mixerEdits.capture(), routes = converterRoutingEditGeneration.capture()
        converterRoutingEdits = converterRoutingStore?.load() ?? .init()
        let writes = converterPresetWrites(currentConverterPreset(target, connection: connection), target)
        let recovery = await Task.detached(priority: .utility) { connection.linkState()?.recoveryCount }.value
        do {
            try await queueConverterPreset {
                try connection.applyConverterPreset(writes, signature: signature, recoveryCount: recovery)
            }
            converterPresetRestoreOwed = !connection.mixerEdits.isCurrent(generation)
                || !converterRoutingEditGeneration.isCurrent(routes)
            converterPresetRestoreAttempts = 0
            print("[Maestro] Converter preset: the saved settings are on the converters again")
        } catch {
            converterPresetRestoreAttempts += 1
            converterPresetRestoreAfter = Date().addingTimeInterval(Self.restoreRetryPause(converterPresetRestoreAttempts))
            print("[Maestro] Converter preset: putting the saved settings back failed: \(error)")
        }
    }

    // MARK: Converters behind a Symphony I/O

    /// The converters' part of a Symphony I/O preset, nil without converters
    /// on port 2 that Maestro can route.
    @MainActor
    func port2ConverterPresetChain() -> ConverterPreset.Chain? {
        guard mixedPort2ConverterRouting, let system = converterSystem, let layout = converterRoutingLayout else { return nil }
        let first = cardLayout.mixerChannels.count
        return .init(system: system, layout: layout, edits: converterRoutingEdits, port2Strips: (0..<2).map { mixer in
            let snapshot = MixerStateSnapshot(channelCount: first, mixer: mixer, store: channelStateStore,
                                              preferences: mixerPreferences)
            return Array(mixerStripStates(unitA: snapshot.channels, mixer: mixer).suffix(port2ConverterMixerChannels.count))
        })
    }

    /// Why the converters' part of a file is not loaded, nil when it is.
    @MainActor
    func port2ConverterPresetSkipReason(_ chain: ConverterPreset.Chain) -> String? {
        guard mixedPort2ConverterRouting, let system = converterSystem, let layout = converterRoutingLayout else {
            return "Converters skipped: the ones in this preset are not connected on port 2 at 64 channels."
        }
        return chain.problem(system: system, layout: layout, port2Count: port2ConverterMixerChannels.count)
            .map { "Converters skipped: " + $0 }
    }

    /// Keep the converters' part once the Symphony I/O has its own. The
    /// port-2 restore, which already owns these routes and strips, puts the
    /// whole of it on the converters.
    @MainActor
    func commitPort2ConverterPreset(_ chain: ConverterPreset.Chain, connection: ThunderboltDeviceConnection) {
        guard let layout = converterRoutingLayout, let signature = converterRoutingSignature else { return }
        converterRoutingEditGeneration.invalidate()
        connection.mixerEdits.invalidate()
        converterRoutingEdits = chain.edits(layout)
        converterRoutingStore?.save(converterRoutingEdits)
        for (mixer, strips) in chain.port2Strips.enumerated() where !strips.isEmpty {
            channelStateStore.save(strips, for: ChannelStateStore.converterMixerKey(
                signature: signature, mixer: mixer, simulated: connectionMode == .simulated))
        }
        converterMixerRestoreActivation = nil
        converterRoutingNeedsDefaults.insert(signature)
        converterRoutingRestoreOwed = true
    }
}
