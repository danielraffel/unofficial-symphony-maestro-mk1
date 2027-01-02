import Foundation
import Testing
import MaestroCore
@testable import MaestroDevice
@testable import MaestroApp

/// Whole-unit presets of a Symphony I/O, one unit and two: save, change
/// everything, load. `MAESTRO_PRESET_TRACE` names a folder for the file and the
/// commands sent, to compare two versions of Maestro.
extension StandardDefaultsSuites {
@Suite("Symphony I/O presets end to end", .serialized)
@MainActor
struct SymphonyPresetTraceTests {
    static func state(twoUnits: Bool, identity: UInt64) throws -> (AppState, ThunderboltDeviceConnection, FakeThunderboltDriver) {
        let s = AppState()
        let driver = FakeThunderboltDriver()
        driver.driverBuild = 178
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, driver: driver)
        s.connectionMode = .hardware
        s.transportType = .thunderbolt
        s.isHardwareInitialized = true
        s.servingDextBuild = .build(178)
        s.primaryBoardType = .analogADDA16
        s.secondaryBoardType = .analogADDA16
        s.primaryBoardSource = .detected
        s.secondaryBoardSource = .detected
        s.device = tb
        s.unitAIdentity = identity
        s.unitAIdentityState = .known(identity)
        let selection: PortSelection = twoUnits ? .ports1And2 : .port1
        driver.portSelectionOverride = selection.rawValue
        if twoUnits {
            let board = IOCardType.analogADDA16.rawValue
            driver.unitB = UnitBState(present: true, boardType: [board, board], boardValid: [1, 1], prefix: 0x42,
                                      clockSource: 1, setupFlags: 1, txErrors: 0, generation: 1)
            driver.port2 = SecondPortState(portCount: 2, flags: 0x0F)
            s.portSelection.deviceReported(dataSourceID: selection.rawValue, state: nil)
            s.unitB = driver.unitB?.info
            s.unitBDevice = tb.makeUnitBConnection()
            s.unitBIdentity = identity + 0x100
            s.unitBIdentityState = .known(identity + 0x100)
        } else {
            s.portSelection.deviceReported(dataSourceID: selection.rawValue, state: nil)
        }
        for index in UInt8(0)..<32 {
            for port in UInt8(0)...1 {
                driver.seedRead(command: 0x31, value: UInt32(SymphonyIORoutingAddress.p2pBase + index), port: port, reply: [32 + index])
            }
        }
        s.thunderboltAppliedChannelOrder = driver.readChannelOrder()
        s.cardMixerCommandGap = .zero
        s.cardMixerEditQuietWindow = .zero
        return (s, tb, driver)
    }

    /// Settings are `[selector: value]`, kept as a list of pairs in no order.
    private static func text(_ value: Any) -> Any {
        switch value {
        case let values as [String: Any]: return values.mapValues(text)
        case let values as [Any]: return values.map(text)
        default: return "\(value)"
        }
    }

    static func setMixers(_ s: AppState, seed: Double, returns: [Double]) {
        for mixer in 0..<2 {
            var editor = MixerEditorState(appState: s, selectedMixer: mixer)
            for index in editor.channels.indices {
                editor.channels[index] = MixerChannelState(level: -Double(index % 20) - seed, pan: index % 2 == 0 ? -0.5 : 0.25,
                                                           isMuted: index % 3 == 0, isSoloed: false)
            }
            editor.masterLevel = -seed - Double(mixer)
            editor.swReturnLeftLevel = returns[mixer]
            editor.softwareReturnSource = UInt32(mixer + 1)
            editor.save(appState: s, selectedMixer: mixer)
        }
    }

    @Test(arguments: [false, true])
    func saveChangeLoad(twoUnits: Bool) async throws {
        let settings = SavedDefaults()
        defer { settings.restore() }
        let (s, _, driver) = try Self.state(twoUnits: twoUnits, identity: 0x5E_0000_0001)
        try #require(s.unitBOnCard == twoUnits)
        s.refreshConverterSystem()   // as the app does: a Symphony I/O never looks like converters
        #expect(s.converterSystem == nil && s.device.flatMap { $0 as? ThunderboltDeviceConnection }.flatMap(s.converterRestoreIsReady) == nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SymphonyPreset-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("one.mst2")
        s.peripheralRoutingCache(direction: "output").save([0: [1], 1: [0], 16: [3]] as [Int: Set<Int>])
        Self.setMixers(s, seed: 3, returns: [-7, -7])
        UserDefaults.standard.set(#"["Kick","Snare"]"#, forKey: s.mixerNamesKey())
        try await s.savePresetBundle(to: url, associateWithDocument: false)
        let routes = s.peripheralRoutingCache(direction: "output").loadMulti()
        let strips = MixerEditorState(appState: s, selectedMixer: 1).channels

        s.peripheralRoutingCache(direction: "output").save([0: [0]] as [Int: Set<Int>])
        Self.setMixers(s, seed: 9, returns: [-20, -20])
        UserDefaults.standard.set(#"["X"]"#, forKey: s.mixerNamesKey())
        await s.syncOutputRoutingToHardware()   // the driver takes mixer writes from here on
        let mark = driver.sent.count
        try await s.loadPresetBundle(from: url, associateWithDocument: false)
        await s.syncOutputRoutingToHardware()   // what follows a load
        let sent = driver.sent.dropFirst(mark)
        // The file holds the whole table, so the rows nobody set come back too.
        let loaded = try #require(s.peripheralRoutingCache(direction: "output").loadMulti())
        for (row, columns) in routes ?? [:] { #expect(columns.isSubset(of: loaded[row] ?? [])) }
        #expect(MixerEditorState(appState: s, selectedMixer: 1).channels == strips)
        #expect(MixerEditorState(appState: s, selectedMixer: 1).masterLevel == -4)
        #expect(UserDefaults.standard.string(forKey: s.mixerNamesKey())?.contains("Kick") == true)
        #expect(sent.count > 250)
        if let folder = ProcessInfo.processInfo.environment["MAESTRO_PRESET_TRACE"] {
            let out = URL(fileURLWithPath: folder)
            try sent.map { "\($0.port) \($0.command) \($0.value) \($0.payload)" }.joined(separator: "\n")
                .write(to: out.appendingPathComponent("commands-\(twoUnits ? 2 : 1).txt"), atomically: true, encoding: .utf8)
            // Dictionaries are written in no fixed order, so compare them parsed.
            let plist = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: url.appendingPathComponent("ThunderBridge.plist")), format: nil)
            let sorted = try JSONSerialization.data(withJSONObject: Self.text(plist), options: [.sortedKeys, .prettyPrinted])
            try String(decoding: sorted, as: UTF8.self).write(to: out.appendingPathComponent("file-\(twoUnits ? 2 : 1).txt"),
                                                  atomically: true, encoding: .utf8)
        }
    }

    /// Before 1.0.17 a file whose two mixers had different Software Returns
    /// could be saved and not loaded, and any load put the level from before
    /// it back: the page and the restore read a key the load did not write.
    @Test(arguments: [[-7.0, -7.0], [-7.0, -12.0]])
    func softwareReturnComesBack(returns: [Double]) async throws {
        let settings = SavedDefaults()
        defer { settings.restore() }
        let (s, tb, driver) = try Self.state(twoUnits: false, identity: 0x5E_0000_0002)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SoftwareReturn-\(UUID()).mst2")
        defer { try? FileManager.default.removeItem(at: url) }
        Self.setMixers(s, seed: 3, returns: returns)
        try await s.savePresetBundle(to: url, associateWithDocument: false)
        Self.setMixers(s, seed: 9, returns: [-30, -31])
        await s.syncOutputRoutingToHardware()   // the driver takes mixer writes from here on
        try await s.loadPresetBundle(from: url, associateWithDocument: false)
        #expect((0..<2).map { MixerEditorState(appState: s, selectedMixer: $0).swReturnLeftLevel } == returns)
        let card = returns.map { UInt8(48 + $0) }
        #expect((0..<2).map { driver.control(mixer: $0, command: 0xB0, channel: 1000) } == card)
        // The restore that follows a load writes the mixers from what is saved.
        await s.syncOutputRoutingToHardware()
        #expect(!tb.cardMixers.needsRestore)
        #expect((0..<2).map { driver.control(mixer: $0, command: 0xB0, channel: 1000) } == card)
    }
}
}
