import Foundation
import Testing
import MaestroCore
@testable import MaestroDevice
@testable import MaestroApp

/// Other suites read the same settings: a test that saves mixers, routes or
/// names puts back what it found.
struct SavedDefaults {
    private let before = UserDefaults.standard.dictionaryRepresentation()
    func restore() {
        let defaults = UserDefaults.standard
        for (key, value) in defaults.dictionaryRepresentation() {
            guard let old = before[key] else { defaults.removeObject(forKey: key); continue }
            if (old as? NSObject) != (value as? NSObject) { defaults.set(old, forKey: key) }
        }
        for (key, value) in before where defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
    }
}

/// Whole-unit presets with converters (reported 2027-01-02 from a PCIe card
/// with five of them: saving said "Cannot recall this preset").
extension StandardDefaultsSuites {
@Suite("Converter presets", .serialized)
@MainActor
struct ConverterPresetTests {
    nonisolated static let ad: UInt32 = 0x237, da: UInt32 = 0x2C7, dd: UInt32 = 0x2F7, rosetta: UInt32 = 0x257

    struct Rig {
        let s: AppState, tb: ThunderboltDeviceConnection, driver: FakeThunderboltDriver
        let directory: URL
        func url(_ name: String = "one") -> URL { directory.appendingPathComponent(name + ".mst2") }
        let settings: SavedDefaults
        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
            settings.restore()
        }
        /// Everything kept for a converter chain.
        static func clear() {
            let defaults = UserDefaults.standard
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("converter")
                || key.contains("conv:") || key.hasPrefix("conv.") { defaults.removeObject(forKey: key) }
        }
        func routes() -> (out: [Int: Int], in: [Int: Int]) {
            guard let layout = s.converterRoutingLayout else { return ([:], [:]) }
            return (layout.outputSources(s.converterRoutingEdits), layout.inputSources(s.converterRoutingEdits))
        }
    }

    /// Converters on port 1 (and 2), or a Symphony I/O with converters on port 2.
    private func rig(port1: [UInt32], port2: [UInt32], symphony: Bool = false, build: UInt32 = 178, config: UInt32 = 0) throws -> Rig {
        let settings = SavedDefaults()
        Rig.clear()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ConverterPreset-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let s: AppState, tb: ThunderboltDeviceConnection, driver: FakeThunderboltDriver
        if symphony {
            (s, tb, driver) = try SymphonyPresetTraceTests.state(twoUnits: false, identity: 0x5E_0000_0003)
        } else {
            s = AppState()
            driver = FakeThunderboltDriver()
            tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, driver: driver)
            s.connectionMode = .hardware
            s.transportType = .thunderbolt
            s.isHardwareInitialized = true
            s.cardMixerCommandGap = .zero
            s.cardMixerEditQuietWindow = .zero
        }
        driver.driverBuild = build
        s.servingDextBuild = .build(build)
        if !symphony {
            connect(s, driver, port1: port1, port2: port2, symphony: symphony, config: config)
            s.device = tb
        }
        connect(s, driver, port1: port1, port2: port2, symphony: symphony, config: config)
        return Rig(s: s, tb: tb, driver: driver, directory: directory, settings: settings)
    }

    private func connect(_ s: AppState, _ driver: FakeThunderboltDriver, port1: [UInt32], port2: [UInt32], symphony: Bool,
                         config: UInt32 = 0) {
        let ok = ConverterState.unitInquireOK | ConverterState.unitXtdOK
        func words(_ units: [UInt32]) -> [UInt32] { (units.map { $0 | ok } + [0, 0, 0, 0]).prefix(4).map { $0 } }
        let report = ConverterState(
            flags: (port1.isEmpty ? 0 : ConverterState.flagPort1Converters)
                | (port2.isEmpty ? 0 : ConverterState.flagPort2Converters) | ConverterState.flagHealthy,
            unitCount: [symphony ? 1 : port1.count, port2.count],
            units: [symphony ? [0xFFFF | (0xFFFF << 8) | ok, 0, 0, 0] : words(port1), words(port2)], config: config)
        driver.converterStateOverride = report
        // The Device Type chosen for a unit: Maestro sends it when it connects.
        for unit in ConverterSystem(state: report)?.countedUnits ?? [] where unit.kind == .ddAsDA {
            ConverterConfig.saveDeviceType(.ddAsDA, unit: unit, simulated: false)
        }
        let both = !port2.isEmpty
        driver.port2 = both ? SecondPortState(portCount: 2, audio: SecondPortState.audioStage2
            | SecondPortState.audioActiveFlag | SecondPortState.audioPublished64) : nil
        let selection: PortSelection = both ? .ports1And2 : .port1
        driver.portSelectionOverride = selection.rawValue
        s.secondPortState = driver.port2
        s.portSelection.deviceReported(dataSourceID: selection.rawValue, state: driver.port2)
        s.connectedUnitProbeWord = port1.first.map { 0xF0CC_0000 | $0 } ?? 0   // as the driver reports it
        if s.device == nil { s.converterSystem = ConverterSystem(state: report) }
        else { s.refreshConverterSystem() }   // what the app does
        if s.converterSystem?.connectedUnit == nil { s.connectedUnit = nil }
        if symphony {   // setting `connectedUnit` starts the identification again
            s.unitAIdentity = 0x5E_0000_0003
            s.unitAIdentityState = .known(0x5E_0000_0003)
        }
    }

    private func fill(_ rig: Rig, seed: Int) throws {
        let s = rig.s, layout = try #require(s.converterRoutingLayout)
        // Outputs moved by `seed` pairs, one silent, one on each mixer side.
        let hosts = (0..<layout.visibleHostChannels).map { ConverterRouting.playbackSource(host: layout.hostOffset + $0) }
        var edits = ConverterRoutingEdits()
        let playable = Array(hosts.prefix(layout.outputs.count / 2 * 2))
        for (index, channel) in layout.outputs.enumerated() where !playable.isEmpty {
            edits.outputs[channel.bus] = playable[(index + 2 * seed) % playable.count]
        }
        if layout.outputs.count >= 6 {
            edits.outputs[layout.outputs[0].bus] = ConverterRouting.mixerSource(mixer: seed % 2, side: 0)
            edits.outputs[layout.outputs[1].bus] = ConverterRouting.mixerSource(mixer: seed % 2, side: 1)
            edits.outputs[layout.outputs[3].bus] = -1
        }
        for (index, host) in layout.defaultInputSources.keys.sorted().enumerated() {
            edits.inputs[host] = layout.inputs[(index + 2 * seed) % layout.inputs.count].bus
        }
        if let host = layout.defaultInputSources.keys.min() { edits.inputs[host] = -1 }
        s.converterRoutingEdits = edits
        s.converterRoutingStore?.save(edits)
        for mixer in 0..<2 {
            var editor = MixerEditorState(appState: s, selectedMixer: mixer)
            for index in editor.channels.indices {
                editor.channels[index] = .init(level: -Double((index + seed * 5) % 40), pan: (index + seed) % 2 == 0 ? -1 : 0.5,
                                               isMuted: (index + seed) % 3 == 0, isSoloed: (index + seed) % 7 == 0)
            }
            editor.masterLevel = -Double(seed + mixer)
            editor.swReturnChannel = .init(level: -Double(seed * 2 + mixer), pan: 0, isMuted: seed % 2 == 0, isSoloed: mixer == 1)
            editor.softwareReturnSource = UInt32(seed + mixer)
            editor.save(appState: s, selectedMixer: mixer)
        }
        UserDefaults.standard.set("[\"Name \(seed)\",\"\"]", forKey: s.mixerNamesKey())
    }

    private struct Saved: Equatable {
        var out: [Int: Int], into: [Int: Int], names: String?
        var strips: [[MixerChannelState]], masters: [Double], returns: [MixerChannelState], sources: [UInt32]
    }
    private func saved(_ rig: Rig) -> Saved {
        let editors = (0..<2).map { MixerEditorState(appState: rig.s, selectedMixer: $0) }
        let routes = rig.routes()
        let kept = rig.s.converterRoutingLayout.map { ($0.outputSources(rig.s.converterRoutingStore?.load() ?? .init())) }
        #expect(kept == routes.out)
        return Saved(out: routes.out, into: routes.in, names: UserDefaults.standard.string(forKey: rig.s.mixerNamesKey()),
                     strips: editors.map(\.channels), masters: editors.map(\.masterLevel),
                     returns: editors.map(\.swReturnChannel), sources: editors.map(\.softwareReturnSource))
    }

    /// What the card holds after `commands`, by control: the last value sent.
    private func card(_ commands: some Sequence<FakeThunderboltDriver.Command>) -> [String: [UInt8]] {
        var result: [String: [UInt8]] = [:]
        for c in commands {
            switch c.command {
            case 0xB0...0xB4: result["\(c.command) \(c.value)"] = c.payload
            case 0xB5, 0xB6: result["\(c.command) \(c.payload[0])"] = c.payload[2] == 0 ? [0] : [1, c.payload[1]]
            default: break
            }
        }
        return result
    }

    nonisolated static let chains: [[[UInt32]]] = [
        [[ad, da, da], [da, dd]],       // the report's five units, 64 channels
        [[ad, da], []],                 // 32 channels
        [[rosetta], []],                // both ways in one unit
        [[rosetta, rosetta], [rosetta]],
        [[dd], [ad]],
    ]

    @Test(arguments: chains)
    func saveChangeLoad(chain: [[UInt32]]) async throws {
        let rig = try rig(port1: chain[0], port2: chain[1])
        defer { rig.cleanUp() }
        let s = rig.s, system = try #require(s.converterSystem)
        try #require(s.converterRoutingSurface && system.countedUnits.count == chain[0].count + chain[1].count)
        try fill(rig, seed: 1)
        let before = saved(rig)
        try await s.savePresetBundle(to: rig.url(), associateWithDocument: false)
        #expect(rig.driver.sent.isEmpty, "saving must not write to the units")
        try fill(rig, seed: 2)
        #expect(saved(rig) != before)

        let mark = rig.driver.sent.count
        try await s.loadPresetBundle(from: rig.url(), associateWithDocument: false)
        let sent = Array(rig.driver.sent.dropFirst(mark))
        #expect(saved(rig) == before)
        #expect(s.statusMessage == "Settings loaded.")

        // The units hold what the pages show, every control of it.
        let layout = try #require(s.converterRoutingLayout), held = card(sent)
        for output in layout.outputs {
            #expect(held["181 \(output.bus)"] == before.out[output.bus].map { [1, UInt8($0)] } ?? [0])
        }
        for host in 0..<layout.hostChannels {
            #expect(held["182 \(host)"] == before.into[host].map { [1, UInt8($0)] } ?? [0])
        }
        let ids = s.thunderboltMixerInputNumbers().compactMap { $0 } + s.port2ConverterMixerChannels.map(\.hardwareIndex)
        #expect(ids.count == before.strips[0].count && Set(ids).count == ids.count)
        for mixer in 0..<2 {
            let base = (mixer + 1) << 16
            for (index, id) in (ids + [1000]).enumerated() {
                let state = index < ids.count ? before.strips[mixer][index] : before.returns[mixer]
                for command in 0xB0...0xB3 { #expect(held["\(command) \(base | id)"] != nil, "mixer \(mixer + 1) strip \(id) command \(command)") }
                #expect(held["179 \(base | id)"] == [state.isMuted ? 1 : 0])
                #expect(held["178 \(base | id)"] == [state.isSoloed ? 1 : 0])
            }
            #expect(held["176 \(base | 2000)"] != nil)
            #expect(held["180 \(base)"] == [UInt8(before.sources[mixer])])
        }
        // No output plays a mixer until both are complete.
        let fed = sent.firstIndex { $0.command == 0xB5 && $0.payload[2] != 0 && $0.payload[1] >= 128 } ?? sent.count
        let lastMixer = try #require(sent.lastIndex { (0xB0...0xB4).contains($0.command) })
        #expect(fed > lastMixer)
        #expect(sent.allSatisfy { (0xB0...0xB6).contains($0.command) })

        // The health pass that follows writes only the same port-2 strips.
        let after = rig.driver.sent.count
        await s.serviceConverterRoutingAfterHealth(rig.tb)
        let repeated = card(rig.driver.sent.dropFirst(after))
        #expect(repeated.allSatisfy { held[$0.key] == $0.value })
    }

    @Test("The names, routes and both mixers of a file load again after Maestro starts again")
    func fileSurvivesRelaunch() async throws {
        let rig = try rig(port1: [Self.ad, Self.da, Self.da], port2: [Self.da, Self.dd])
        defer { rig.cleanUp() }
        try fill(rig, seed: 3)
        let before = saved(rig)
        try await rig.s.savePresetBundle(to: rig.url())
        #expect(rig.s.currentSetupURL?.path == rig.url().path && !rig.s.setupDocumentEdited)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.url().path)
        #expect(names == ["Converters.plist"])
        let second = try self.rig(port1: [Self.ad, Self.da, Self.da], port2: [Self.da, Self.dd])   // clears what was kept
        defer { second.cleanUp() }
        #expect(saved(second) != before)
        try await second.s.loadPresetBundle(from: rig.url(), associateWithDocument: false)
        #expect(saved(second) == before)
        rig.s.currentSetupURL = nil
    }

    /// The reported chain word for word: the DD-16X is set to DA-16X, which
    /// the driver reports back in `config` and the signature carries.
    @Test func theReportedChainWithItsDeviceType() async throws {
        let rig = try rig(port1: [Self.ad, Self.da, Self.da], port2: [Self.da, Self.dd | ConverterState.unitTypeIsDA], config: 0x2000)
        defer { rig.cleanUp() }
        #expect(rig.s.converterSystem?.routingSignature == "p1u1r03-p1u2r0c-p1u3r0c-p2u1r0c-p2u2r0fda")
        try fill(rig, seed: 1)
        let before = saved(rig)
        try await rig.s.savePresetBundle(to: rig.url(), associateWithDocument: false)
        try fill(rig, seed: 2)
        try await rig.s.loadPresetBundle(from: rig.url(), associateWithDocument: false)
        #expect(saved(rig) == before && rig.s.statusMessage == "Settings loaded.")
        // The same units with the other Device Type are another chain.
        let other = try self.rig(port1: [Self.ad, Self.da, Self.da], port2: [Self.da, Self.dd])
        defer { other.cleanUp() }
        await expectRefused(other, rig.url(), "Device Type")
    }

    private func expectRefused(_ rig: Rig, _ url: URL, _ part: String) async {
        let before = saved(rig), mark = rig.driver.sent.count
        do {
            try await rig.s.loadPresetBundle(from: url, associateWithDocument: false)
            Issue.record("loaded \(url.lastPathComponent)")
        } catch { #expect(error.localizedDescription.contains(part), "\(error.localizedDescription)") }
        #expect(rig.driver.sent.count == mark && saved(rig) == before)
        #expect(!rig.s.converterPresetRestoreOwed && !rig.s.converterPresetLoading)
    }

    @Test func otherConvertersRefuseTheFile() async throws {
        let first = try rig(port1: [Self.ad, Self.da], port2: [])
        defer { first.cleanUp() }
        try fill(first, seed: 1)
        try await first.s.savePresetBundle(to: first.url(), associateWithDocument: false)
        for other in [[[Self.da, Self.ad], []], [[Self.ad, Self.da, Self.da], []], [[Self.ad, Self.da], [Self.da]], [[Self.ad], []]] {
            let rig = try rig(port1: other[0], port2: other[1])
            defer { rig.cleanUp() }
            await expectRefused(rig, first.url(), "saved with other converters (AD-16X, DA-16X)")
        }
    }

    @Test func damagedFilesAreRefused() async throws {
        let rig = try rig(port1: [Self.ad, Self.da], port2: [Self.ad])
        defer { rig.cleanUp() }
        try fill(rig, seed: 1)
        try await rig.s.savePresetBundle(to: rig.url(), associateWithDocument: false)
        let good = try ConverterPreset.loadBundle(from: rig.url())
        func refuse(_ part: String, _ change: (inout ConverterPreset) -> Void) async throws {
            var bad = good
            change(&bad)
            try bad.writeBundle(to: rig.url("bad"))
            await expectRefused(rig, rig.url("bad"), part)
        }
        try await refuse("newer version") { $0.version = 2 }
        try await refuse("routing is not valid") { $0.chain.outputs[good.chain.outputs.keys.min()!] = 127 + 64 }
        try await refuse("routing is not valid") { $0.chain.outputs.removeValue(forKey: good.chain.outputs.keys.min()!) }
        try await refuse("routing is not valid") { $0.chain.inputs[0] = 70 }
        try await refuse("routing is not valid") { $0.chain.inputs[99] = 0 }
        try await refuse("mixer settings") { $0.mixers[0].channels.removeLast() }
        try await refuse("mixer settings") { $0.mixers[1].channels[0].level = 40 }
        try await refuse("mixer settings") { $0.mixers[1].master = -.infinity }
        try await refuse("mixer settings") { $0.mixers.removeLast() }
        try await refuse("mixer settings") { $0.chain.port2Strips[0].append($0.chain.port2Strips[0][0]) }
        try Data("no".utf8).write(to: rig.url("bad").appendingPathComponent("Converters.plist"))
        await expectRefused(rig, rig.url("bad"), "could not be read")
    }

    @Test func aFileOfTheOtherKindIsRefused() async throws {
        let converters = try rig(port1: [Self.ad, Self.da], port2: [])
        try fill(converters, seed: 1)
        try await converters.s.savePresetBundle(to: converters.url(), associateWithDocument: false)
        let (symphony, _, driver) = try SymphonyPresetTraceTests.state(twoUnits: false, identity: 0x5E_0000_0004)
        try await symphony.savePresetBundle(to: converters.url("symphony"), associateWithDocument: false)
        // A Symphony I/O file on converters.
        await expectRefused(converters, converters.url("symphony"), "was not saved with converters")
        // A converter file on a Symphony I/O, and with no ThunderBridge.
        let mark = driver.sent.count
        for (state, connected) in [(symphony, true), (AppState(), false)] {
            await #expect(throws: ThunderboltPreset.RecallError.self, "connected \(connected)") {
                try await state.loadPresetBundle(from: converters.url(), associateWithDocument: false)
            }
        }
        #expect(driver.sent.count == mark)
        converters.cleanUp()
    }

    @Test func unidentifiedConvertersSayWhyNothingIsSaved() async throws {
        let rig = try rig(port1: [0x297, Self.da], port2: [])   // a routing byte no converter has
        defer { rig.cleanUp() }
        try #require(rig.s.converterRoutingSurface && rig.s.converterRoutingLayout == nil)
        do { try await rig.s.savePresetBundle(to: rig.url()); Issue.record("saved") }
        catch { #expect(error.localizedDescription.hasPrefix("Cannot save this preset: Maestro has not identified")) }
        #expect(!FileManager.default.fileExists(atPath: rig.url().path))
    }

    /// A refused write in each phase: nothing of the file is kept, and the
    /// units get what was saved before back.
    @Test(arguments: [0xB5, 0xB6, 0xB0, 0xB3, 0xB4] as [UInt8], [true, false])
    func aFailedLoadPutsTheSavedSettingsBack(command: UInt8, once: Bool) async throws {
        let rig = try rig(port1: [Self.ad, Self.da, Self.da], port2: [Self.da, Self.dd])
        defer { rig.cleanUp() }
        try fill(rig, seed: 1)
        try await rig.s.savePresetBundle(to: rig.url(), associateWithDocument: false)
        try fill(rig, seed: 2)
        let before = saved(rig), generation = MixerEditGeneration()
        rig.driver.shouldFail = { sent in
            guard sent.command == command, !once || generation.isCurrent(0) else { return false }
            generation.invalidate()
            return true
        }
        await #expect(throws: ThunderboltPreset.RecallError.self) {
            try await rig.s.loadPresetBundle(from: rig.url(), associateWithDocument: false)
        }
        #expect(saved(rig) == before)
        #expect(rig.s.converterPresetRestoreOwed == !once)
        rig.driver.shouldFail = nil
        rig.s.converterPresetRestoreAfter = .distantPast
        await rig.s.serviceConverterRoutingAfterHealth(rig.tb)
        #expect(!rig.s.converterPresetRestoreOwed)
        let held = card(rig.driver.sent), layout = try #require(rig.s.converterRoutingLayout)
        for output in layout.outputs { #expect(held["181 \(output.bus)"] == before.out[output.bus].map { [1, UInt8($0)] } ?? [0]) }
        for host in 0..<layout.hostChannels { #expect(held["182 \(host)"] == before.into[host].map { [1, UInt8($0)] } ?? [0]) }
        for (index, id) in rig.s.thunderboltMixerInputNumbers().enumerated() {
            #expect(held["179 \(1 << 16 | id!)"] == [before.strips[0][index].isMuted ? 1 : 0])
        }
        #expect(held["180 65536"] == [UInt8(before.sources[0])])
    }

    @Test(arguments: ["chain", "recovery"])
    func aChangeDuringTheLoadStopsIt(what: String) async throws {
        let rig = try rig(port1: [Self.ad, Self.da, Self.da], port2: [])
        defer { rig.cleanUp() }
        try fill(rig, seed: 1)
        try await rig.s.savePresetBundle(to: rig.url(), associateWithDocument: false)
        try fill(rig, seed: 2)
        let before = saved(rig), driver = rig.driver, once = MixerEditGeneration()
        driver.onWrite = { [unowned driver] event in
            guard case .mixer = event, once.isCurrent(0) else { return }
            once.invalidate()
            if what == "recovery" { driver.simulateLinkRecovery() } else {
                var report = driver.converterStateOverride!
                report.units[0].swapAt(0, 1)
                driver.converterStateOverride = report
            }
        }
        await #expect(throws: ThunderboltPreset.RecallError.self) {
            try await rig.s.loadPresetBundle(from: rig.url(), associateWithDocument: false)
        }
        #expect(saved(rig) == before)
        // After a recovery the driver is the same chain: the settings went
        // back at once. Another chain gets nothing of this one's.
        #expect(rig.s.converterPresetRestoreOwed == (what == "chain"))
    }

    @Test func editsWaitWhileAPresetLoads() async throws {
        let rig = try rig(port1: [Self.ad, Self.da], port2: [])
        defer { rig.cleanUp() }
        let layout = try #require(rig.s.converterRoutingLayout)
        rig.s.converterPresetLoading = true
        let change = try #require(layout.toggleOutput(row: 2, column: 0, edits: .init()))
        var accepted: Bool?
        rig.s.changeConverterRouting(change.edits, commands: change.commands) { accepted = $0 }
        #expect(accepted == false && rig.s.converterRoutingEdits.isEmpty)
        #expect(await rig.s.resetConverterRouting() == false)
        #expect(!MixerEditorState(appState: rig.s, selectedMixer: 0).canEdit(rig.s))
        rig.s.converterPresetLoading = false
        #expect(MixerEditorState(appState: rig.s, selectedMixer: 0).canEdit(rig.s))
    }

    @Test("A route change marks the open setup as edited, as on a Symphony I/O")
    func routingMarksTheSetupEdited() async throws {
        let rig = try rig(port1: [Self.ad, Self.da], port2: [])
        defer { rig.cleanUp(); rig.s.currentSetupURL = nil }
        try await rig.s.savePresetBundle(to: rig.url())
        #expect(!rig.s.setupDocumentEdited)
        let layout = try #require(rig.s.converterRoutingLayout)
        let change = try #require(layout.toggleOutput(row: 2, column: 0, edits: .init()))
        rig.s.changeConverterRouting(change.edits, commands: change.commands)
        #expect(rig.s.setupDocumentEdited)
    }

    @Test("The setup opened at launch waits for the saved converter settings, then loads")
    func launchRecall() async throws {
        let rig = try rig(port1: [Self.ad, Self.da, Self.da], port2: [Self.da, Self.dd])
        defer {
            rig.cleanUp()
            rig.s.currentSetupURL = nil
            rig.s.stateDefaults.removeObject(forKey: "openMostRecentSetupAtLaunch")
        }
        try fill(rig, seed: 1)
        let before = saved(rig)
        try await rig.s.savePresetBundle(to: rig.url())
        try fill(rig, seed: 2)
        rig.s.stateDefaults.set(true, forKey: "openMostRecentSetupAtLaunch")
        rig.s.recentSetupRecallHandled = false
        #expect(rig.s.converterRestoreIsReady(rig.tb) == false)
        rig.s.scheduleRecentSetupRecall()
        try await Task.sleep(for: .milliseconds(250))
        #expect(saved(rig) != before)
        await rig.s.syncOutputRoutingToHardware()
        await rig.s.serviceConverterRoutingAfterHealth(rig.tb)
        #expect(rig.s.converterRestoreIsReady(rig.tb) == true)
        await rig.s.recentSetupRecallTask?.value
        #expect(saved(rig) == before)
    }

    // MARK: Routing-page presets

    @Test(arguments: [false, true])
    func routingPagePresets(mixed: Bool) async throws {
        let rig = try mixed ? rig(port1: [], port2: [Self.ad, Self.da], symphony: true)
                            : rig(port1: [Self.ad, Self.da], port2: [Self.da])
        defer { rig.cleanUp() }
        if mixed { rig.s.converterRoutingStore?.save(.init()); await rig.s.syncOutputRoutingToHardware() }
        let s = rig.s, store = try #require(s.converterRoutingStore), layout = try #require(s.converterRoutingLayout)
        try fill(rig, seed: 1)
        let first = rig.routes()
        store.savePreset(name: "A", input: false, routes: s.converterRoutingEdits.outputs)
        store.savePreset(name: "A", input: true, routes: s.converterRoutingEdits.inputs)
        try fill(rig, seed: 2)
        for input in [false, true] {
            var edits = s.converterRoutingEdits
            let routes = try #require(store.presets(input: input)["A"])
            if input { edits.inputs = routes } else { edits.outputs = routes }
            let ok = await withCheckedContinuation { done in
                s.changeConverterRouting(edits, commands: input ? layout.fullInputCommands(edits) : layout.fullOutputCommands(edits)) {
                    done.resume(returning: $0)
                }
            }
            #expect(ok)
        }
        #expect(rig.routes() == first)
        // Another chain has its own list.
        connect(s, rig.driver, port1: mixed ? [] : [Self.da, Self.ad], port2: mixed ? [Self.da] : [], symphony: mixed)
        #expect(s.converterRoutingStore?.presetNames(input: false) == [])
    }

    // MARK: Converters behind a Symphony I/O

    @Test func symphonyWithConvertersSavesBoth() async throws {
        let rig = try rig(port1: [], port2: [Self.ad, Self.da], symphony: true)
        defer { rig.cleanUp() }
        let s = rig.s
        try #require(s.mixedPort2ConverterRouting && !s.port2ConverterMixerChannels.isEmpty)
        await s.syncOutputRoutingToHardware()
        try fill(rig, seed: 1)
        let before = saved(rig)
        try await s.savePresetBundle(to: rig.url(), associateWithDocument: false)
        try fill(rig, seed: 2)
        let mark = rig.driver.sent.count
        try await s.loadPresetBundle(from: rig.url(), associateWithDocument: false)
        #expect(s.statusMessage.hasPrefix("Settings loaded.") && s.statusMessage.contains("skipped") == false)
        #expect(saved(rig) == before)
        // The Symphony's half never touches a converter channel.
        #expect(!rig.driver.sent.dropFirst(mark).contains {
            $0.command == 0xB5 && $0.value == 0 && $0.payload[0] >= 32 || $0.command == 0xB6 && $0.value == 0
        })
        // The passes that follow put the converters' half on.
        await s.syncOutputRoutingToHardware()
        for _ in 0..<3 { await s.serviceCardOutputTable(rig.tb); await s.serviceConverterRoutingAfterHealth(rig.tb) }
        #expect(!s.converterRoutingRestoreOwed && !rig.tb.cardMixers.needsRestore)
        for (bus, source) in before.out { #expect(rig.driver.converterRouteWord(command: 0xB5, entry: UInt8(bus)) == 0x100 | source) }
        for (host, bus) in before.into { #expect(rig.driver.converterRouteWord(command: 0xB6, entry: UInt8(host)) == 0x100 | bus) }
        let held = card(rig.driver.sent), first = s.cardLayout.mixerChannels.count
        for (index, strip) in s.port2ConverterMixerChannels.enumerated() {
            #expect(held["179 \(1 << 16 | strip.hardwareIndex)"] == [before.strips[0][first + index].isMuted ? 1 : 0])
        }
    }

    @Test func symphonyPartLoadsWithoutItsConverters() async throws {
        let rig = try rig(port1: [], port2: [Self.ad, Self.da], symphony: true)
        defer { rig.cleanUp() }
        let s = rig.s
        await s.syncOutputRoutingToHardware()
        try fill(rig, seed: 1)
        let first = saved(rig), count = s.cardLayout.mixerChannels.count
        try await s.savePresetBundle(to: rig.url(), associateWithDocument: false)
        // Saved by 1.0.16 or earlier: a Symphony alone, with its card inputs.
        var old = try ThunderboltPreset.loadBundle(from: rig.url(), layout: s.cardLayout).preset
        old.converters = nil
        old.cardInputRoutes = Array(0..<32)
        try old.writeBundle(to: rig.url("old"))

        try fill(rig, seed: 2)
        let second = saved(rig)
        try await s.loadPresetBundle(from: rig.url("old"), associateWithDocument: false)
        var now = saved(rig)
        #expect(now.masters == first.masters && now.strips[0].prefix(count) == first.strips[0].prefix(count))
        #expect(now.out == second.out && now.into == second.into && now.strips[0].dropFirst(count) == second.strips[0].dropFirst(count))

        // Other converters, then none.
        for (port2, text) in [([Self.da], "saved with other converters"), ([], "not connected on port 2")] as [([UInt32], String)] {
            connect(s, rig.driver, port1: [], port2: port2, symphony: true)
            if port2.isEmpty { rig.driver.converterStateOverride = nil; s.converterSystem = nil }
            try fillSymphony(s, seed: 2)
            try await s.loadPresetBundle(from: rig.url(), associateWithDocument: false)
            now = Saved(out: [:], into: [:], names: nil, strips: [], masters: (0..<2).map {
                MixerEditorState(appState: s, selectedMixer: $0).masterLevel }, returns: [], sources: [])
            #expect(now.masters == first.masters, "port 2 \(port2): \(now.masters), saved \(first.masters)")
            #expect(s.statusMessage.contains("Converters skipped") == true && s.statusMessage.contains(text) == true,
                    "\(s.statusMessage)")
            #expect(s.converterRoutingEdits.isEmpty)
        }
    }

    private func fillSymphony(_ s: AppState, seed: Double) throws {
        SymphonyPresetTraceTests.setMixers(s, seed: seed + 5, returns: [0, 0])
    }

    // MARK: HD mode

    @Test func hdModeHasNoPresets() async throws {
        let s = AppState(arguments: ["--simulate-control-only", "hd", "--simulate-cards", "6,1"])
        await s.completeLaunchDiscovery()
        try #require(s.isControlOnlyUnit)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HD-\(UUID()).mst2")
        await #expect(throws: DeviceConnectionError.self) { try await s.savePresetBundle(to: url) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        await #expect(throws: DeviceConnectionError.self) { _ = try await s.loadPresetBundle(from: url) }
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("MaestroApp/MaestroApp.swift"), encoding: .utf8)
        #expect(source.contains("if !appState.isControlOnlyUnit {\n                CommandMenu(\"Presets\")"))
        #expect(source.contains("if !appState.isControlOnlyUnit {\n                    Button(\"Save\")"))
    }

    @Test func aSlashInANameIsNotAFolder() {
        let file = PresetLibrary.fileName(for: "44.1/48")
        #expect(!file.contains("/") && PresetLibrary.name(ofFile: file) == "44.1/48")
        #expect(PresetLibrary.fileName(for: "Mix 2") == "Mix 2" && PresetLibrary.name(ofFile: "Mix 2") == "Mix 2")
        #expect(PresetLibrary.shared.url(for: "44.1/48").deletingLastPathComponent().lastPathComponent == "Presets")
    }
}
}
