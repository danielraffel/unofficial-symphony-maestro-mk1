import AppKit
import SwiftUI
import Testing
import MaestroCore
import MaestroDevice
@testable import MaestroApp

/// Tester report 2026-11-22 (diagnostics 73D9A557): Converters only, port 1 =
/// AD-16X, DA-16X, AD-16X, DA-16X; port 2 = DA-16X; 64 channels.
extension StandardDefaultsSuites {
@Suite("Converters on both ports at 64 channels", .serialized)
@MainActor
struct ConverterTwoPortTests {
    static let chain = "ad16x+da16x+ad16x+da16x|da16x"

    private func state(clearBoards: Bool = true) throws -> AppState {
        let s = AppState()
        if clearBoards { s.primaryBoardType = .none; s.secondaryBoardType = .none }
        let system = try #require(ConverterSystem(simulationName: Self.chain))
        s.converterSystem = system
        s.connectedUnit = system.connectedUnit
        return s
    }

    private func hardwareState(build: UInt32 = 156, converterInquire: UInt32 = 0x02F7)
        throws -> (AppState, ThunderboltDeviceConnection, FakeThunderboltDriver, ConverterSystem) {
        let s = try state()
        let word = ConverterState.unitInquireOK | ConverterState.unitXtdOK | converterInquire
        let report = ConverterState(flags: ConverterState.flagPort2Converters | ConverterState.flagHealthy,
                                    unitCount: [0, 1],
                                    units: [[0, 0, 0, 0], [word, 0, 0, 0]], config: 0)
        let system = try #require(ConverterSystem(state: report))
        let driver = FakeThunderboltDriver()
        driver.driverBuild = build
        driver.converterStateOverride = report
        driver.port2 = SecondPortState(portCount: 2,
                                       audio: SecondPortState.audioStage2
                                           | SecondPortState.audioActiveFlag
                                           | SecondPortState.audioPublished64)
        driver.portSelectionOverride = PortSelection.ports1And2.rawValue
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, driver: driver)
        s.connectionMode = .hardware
        s.transportType = .thunderbolt
        s.isHardwareInitialized = true
        s.servingDextBuild = .build(build)
        s.primaryBoardType = .analogADDA16
        s.secondaryBoardType = .analogADDA16
        s.device = tb
        // The fake has no output-table replay. Keep its mixer admission open
        // so these tests exercise the converter write path itself.
        tb.cardMixers.isBypassed = true
        s.secondPortState = driver.port2
        s.portSelection.deviceReported(dataSourceID: PortSelection.ports1And2.rawValue,
                                       state: driver.port2)
        s.converterSystem = system
        return (s, tb, driver, system)
    }

    @Test func counts() throws {
        let s = try state()
        let layout = s.cardLayout
        if let r = s.converterRoutingLayout {
        }
        #expect(layout.analogOutputStripCount == 48)
        #expect(layout.analogInputStripCount == 32)
        #expect(s.softwareReturnPairCount == 32)
    }

    @Test("build 155 exposes no port-2 converter mixer group")
    func olderDriverGate() throws {
        let s = try state()
        s.servingDextBuild = .build(155)
        #expect(s.port2ConverterMixerChannels.isEmpty)
    }

    @Test("new converter strips retain the muted reset default")
    func converterResetDefault() {
        #expect(AppState.newConverterMixerStrip.level == 0)
        #expect(AppState.newConverterMixerStrip.pan == 0)
        #expect(AppState.newConverterMixerStrip.isMuted)
        #expect(!AppState.newConverterMixerStrip.isSoloed)
    }

    @Test("real Thunderbolt mixer commands encode level, pan, mute and solo at converter slot 32")
    func realCommandBytes() async throws {
        let (_, tb, driver, _) = try hardwareState()
        tb.cardMixers.isBypassed = true
        let element = (UInt32(1) << 16) | 32
        try await tb.setProperty(.init(selector: .mixerChannelLevel, element: element), value: .float64(-6))
        try await tb.setProperty(.init(selector: .mixerChannelPan, element: element), value: .float64(-0.25))
        try await tb.setProperty(.init(selector: .mixerChannelMute, element: element), value: .bool(true))
        try await tb.setProperty(.init(selector: .mixerChannelSolo, element: element), value: .bool(false))
        let sent = Array(driver.sent.suffix(4))
        #expect(sent.map(\.command) == [0xB0, 0xB1, 0xB3, 0xB2])
        #expect(sent.map(\.value) == [element, element, element, element])
        #expect(sent.map(\.payload) == [[42], [48], [1], [0]])
    }

    @Test("connect and converter-system assignment share a two-send stale-readback bound")
    func deviceTypeApplyBound() async throws {
        let (s, _, driver, system) = try hardwareState()
        await Task.yield()
        driver.converterConfigStaleReadbacks = 1
        let unit = try #require(system.ports[1].first)
        let key = ConverterConfig.deviceTypeKey(port: unit.port, address: unit.address,
                                                routing: unit.routing, simulated: false)
        let old = UserDefaults.standard.object(forKey: key)
        defer {
            if let old { UserDefaults.standard.set(old, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        ConverterConfig.saveDeviceType(.ddAsDA, unit: unit, simulated: false)
        s.converterSystem = nil
        s.converterSystem = system
        for _ in 0..<8 { await Task.yield() }
        #expect(driver.converterConfigWrites.count <= 2)
        #expect(driver.converterConfigWrites.count == 2)
    }

    @Test("each port-2 audio activation reapplies a stored Rosetta 200 type")
    func deviceTypeReappliesAfterEachAudioActivation() async throws {
        let (s, _, driver, _) = try hardwareState()
        let p1 = ConverterState.unitInquireOK | ConverterState.unitXtdOK | 0x0237
        let p2 = ConverterState.unitInquireOK | ConverterState.unitXtdOK | 0x0257
        let base = ConverterState(flags: ConverterState.flagPort1Converters | ConverterState.flagPort2Converters
                                       | ConverterState.flagHealthy,
                                   unitCount: [1, 1], units: [[p1, 0, 0, 0], [p2, 0, 0, 0]], config: 0)
        let system = try #require(ConverterSystem(state: base))
        let unit = try #require(system.ports[1].first)
        let key = ConverterConfig.deviceTypeKey(port: unit.port, address: unit.address,
                                                routing: unit.routing, simulated: false)
        let old = UserDefaults.standard.object(forKey: key)
        defer {
            if let old { UserDefaults.standard.set(old, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        ConverterConfig.saveDeviceType(.rosetta200, unit: unit, simulated: false)
        s.connectedUnitProbeWord = p1 & 0xFFFF

        var mode = UInt32(0)
        for cycle in 0...5 {
            mode += 1
            let before = driver.converterConfigWrites.count
            driver.converterStateOverride = ConverterState(flags: base.flags,
                unitCount: [1, 1], units: base.units, config: 0)
            driver.port2 = SecondPortState(portCount: 2,
                audio: SecondPortState.audioStage2 | SecondPortState.audioActiveFlag
                    | SecondPortState.audioPublished64 | (mode << 16))
            s.refreshSecondPortState()
            try await Task.sleep(for: .milliseconds(50))
            #expect(s.converterSystem?.ports[1].first?.modelName == "Rosetta 200")
            #expect(driver.converterConfigWrites.count == before + 1)
            #expect(driver.converterConfigWrites.last.map {
                $0 & (1 << (ConverterConfig.r200Shift + 4)) != 0
            } == true)
            if cycle == 5 { break }

            mode += 1
            driver.converterStateOverride = ConverterState(flags: ConverterState.flagPort1Converters,
                unitCount: [1, 0], units: [[p1, 0, 0, 0], [0, 0, 0, 0]],
                config: driver.converterConfigWrites.last ?? 0)
            driver.port2 = SecondPortState(portCount: 2, audio: SecondPortState.audioStage2 | (mode << 16))
            s.refreshSecondPortState()
            try await Task.sleep(for: .milliseconds(50))
            #expect(s.converterSystem?.ports[1].isEmpty == true)
            #expect(driver.converterConfigWrites.last.map {
                $0 & (1 << (ConverterConfig.r200Shift + 4)) == 0
            } == true)
        }

        // The picker still shows the active chain when the next driver
        // fallback happens. Its send must use the live report instead.
        mode += 1
        driver.converterStateOverride = ConverterState(flags: ConverterState.flagPort1Converters,
            unitCount: [1, 0], units: [[p1, 0, 0, 0], [0, 0, 0, 0]],
            config: driver.converterConfigWrites.last ?? 0)
        driver.port2 = SecondPortState(portCount: 2, audio: SecondPortState.audioStage2 | (mode << 16))
        let beforePicker = driver.converterConfigWrites.count
        s.setConverterDeviceType(.rosetta200, port: unit.port, address: unit.address)
        #expect(driver.converterConfigWrites.count == beforePicker)
        try await Task.sleep(for: .milliseconds(50))
        #expect(driver.converterConfigWrites.count == beforePicker + 1)
        #expect(driver.converterConfigWrites.last.map {
            $0 & (1 << (ConverterConfig.r200Shift + 4)) == 0
        } == true)
        #expect(s.converterSystem?.ports[1].isEmpty == true)
    }

    @Test("page-closed lifecycle restore sends saved controls and muted defaults through the connection")
    func realLifecycleRestore() async throws {
        let (s, tb, driver, system) = try hardwareState()
        s.cardMixerCommandGap = .zero
        let count = s.port2ConverterMixerChannels.count
        let saved = Array(repeating: MixerChannelState(level: -6, pan: -0.25,
                                                        isMuted: false, isSoloed: true), count: count)
        for mixer in 0..<2 {
            s.channelStateStore.save(saved, for: ChannelStateStore.converterMixerKey(
                signature: system.routingSignature, mixer: mixer))
        }
        await s.servicePort2ConverterMixerRestore(tb)
        let writes = driver.sent.filter { $0.command >= 0xB0 && $0.command <= 0xB3 }
        #expect(writes.count == count * 2 * 4)
        #expect(writes.contains { $0.command == 0xB0 && $0.value == 0x0001_0020 && $0.payload == [42] })
        #expect(writes.contains { $0.command == 0xB1 && $0.value == 0x0001_0020 && $0.payload == [48] })
        #expect(writes.contains { $0.command == 0xB3 && $0.value == 0x0001_0020 && $0.payload == [0] })
        #expect(writes.contains { $0.command == 0xB2 && $0.value == 0x0001_0020 && $0.payload == [1] })

        let (defaultsState, defaultsTB, defaultsDriver, _) = try hardwareState()
        defaultsState.cardMixerCommandGap = .zero
        for mixer in 0..<2 {
            defaultsState.channelStateStore.save([MixerChannelState](), for: ChannelStateStore.converterMixerKey(
                signature: system.routingSignature, mixer: mixer))
        }
        await defaultsState.servicePort2ConverterMixerRestore(defaultsTB)
        let defaultWrites = defaultsDriver.sent.filter { $0.command >= 0xB0 && $0.command <= 0xB3 }
        #expect(defaultWrites.contains { $0.command == 0xB3 && $0.value == 0x0001_0020 && $0.payload == [1] })
        #expect(defaultWrites.contains { $0.command == 0xB2 && $0.value == 0x0001_0020 && $0.payload == [0] })
    }

    @Test("lifecycle restore stops before a converter edit and leaves the user's value last")
    func lifecycleEditWins() async throws {
        let (s, tb, driver, _) = try hardwareState()
        s.cardMixerCommandGap = .milliseconds(1)
        let restore = Task { await s.servicePort2ConverterMixerRestore(tb) }
        // Wait until the restore has really sent a strip write, then edit.
        for _ in 0..<2000 where !driver.sent.contains(where: { $0.command >= 0xB0 && $0.command <= 0xB3 }) {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(driver.sent.contains { $0.command >= 0xB0 && $0.command <= 0xB3 })
        try await tb.setProperty(.init(selector: .mixerChannelLevel, element: 0x0001_0020), value: .float64(-12))
        _ = await restore.value
        #expect(driver.sent.last?.command == 0xB0)
        #expect(driver.sent.last?.value == 0x0001_0020)
        #expect(driver.sent.last?.payload == [36])
        // The edit fenced the running restore: it stopped early instead of
        // replaying every strip of both mixers before the edit was sent.
        let mixerWrites = driver.sent.filter { $0.command >= 0xB0 && $0.command <= 0xB3 }
        #expect(mixerWrites.count < s.port2ConverterMixerChannels.count * 2 * 4)
        // ...and the restore really was running: it had sent at least one
        // strip write before the edit arrived.
        #expect(mixerWrites.count > 1)
    }

    @Test("lifecycle restore repeats after the driver re-enables the same converter chain")
    func lifecycleRestoreRepeatsAfterAudioActivation() async throws {
        let (s, tb, driver, system) = try hardwareState()
        s.cardMixerCommandGap = .zero
        let saved = Array(repeating: MixerChannelState(level: -6, pan: 0,
                                                        isMuted: false, isSoloed: false),
                          count: s.port2ConverterMixerChannels.count)
        for mixer in 0..<2 {
            s.channelStateStore.save(saved, for: ChannelStateStore.converterMixerKey(
                signature: system.routingSignature, mixer: mixer))
        }
        await s.servicePort2ConverterMixerRestore(tb)
        let first = driver.sent.filter { 0xB0...0xB3 ~= $0.command }
        let active = try #require(driver.port2)
        driver.port2 = SecondPortState(portCount: active.portCount, flags: active.flags,
                                       units: active.units, audio: active.audio | (2 << 16))
        s.refreshSecondPortState()
        await s.servicePort2ConverterMixerRestore(tb)
        let replay = driver.sent.filter { 0xB0...0xB3 ~= $0.command }.dropFirst(first.count)
        #expect(first.contains { $0.command == 0xB0 && $0.value == 0x10020 && $0.payload == [42] })
        #expect(first.contains { $0.command == 0xB3 && $0.value == 0x20020 && $0.payload == [0] })
        #expect(replay.map(\.command) == first.map(\.command))
        #expect(replay.map(\.value) == first.map(\.value))
        #expect(replay.map(\.payload) == first.map(\.payload))
    }

    @Test("lifecycle restore repeats for a new driver instance with the same activation")
    func lifecycleRestoreRepeatsAfterDriverRestart() async throws {
        let (s, tb, driver, system) = try hardwareState()
        s.cardMixerCommandGap = .zero
        let saved = Array(repeating: MixerChannelState(level: -6, pan: 0,
                                                        isMuted: false, isSoloed: false),
                          count: s.port2ConverterMixerChannels.count)
        for mixer in 0..<2 {
            s.channelStateStore.save(saved, for: ChannelStateStore.converterMixerKey(
                signature: system.routingSignature, mixer: mixer))
        }
        await s.servicePort2ConverterMixerRestore(tb)
        let first = driver.sent.filter { 0xB0...0xB3 ~= $0.command }
        driver.simulateDriverRestart()
        await s.servicePort2ConverterMixerRestore(tb)
        let replay = driver.sent.filter { 0xB0...0xB3 ~= $0.command }.dropFirst(first.count)
        #expect(replay.map(\.command) == first.map(\.command))
        #expect(replay.map(\.value) == first.map(\.value))
        #expect(replay.map(\.payload) == first.map(\.payload))
    }

    @Test("a failed converter reset is replayed on the next restore pass")
    func failedConverterResetIsReplayed() async throws {
        final class FailureState: @unchecked Sendable {
            let lock = NSLock()
            var converterWrites = 0
            var failing = true
            func shouldFail(_ command: FakeThunderboltDriver.Command) -> Bool {
                lock.withLock {
                    guard 0xB0...0xB3 ~= command.command,
                          command.value & 0xFFFF >= 32 else { return false }
                    converterWrites += 1
                    return failing && converterWrites >= 3
                }
            }
        }
        let (s, tb, driver, system) = try hardwareState()
        s.cardMixerCommandGap = .zero
        let saved = Array(repeating: MixerChannelState(level: -6, pan: 0.25,
                                                        isMuted: false, isSoloed: true),
                          count: s.port2ConverterMixerChannels.count)
        for mixer in 0..<2 {
            s.channelStateStore.save(saved, for: ChannelStateStore.converterMixerKey(
                signature: system.routingSignature, mixer: mixer))
        }
        await s.servicePort2ConverterMixerRestore(tb)
        let beforeReset = driver.sent.count
        let failures = FailureState()
        driver.shouldFail = { failures.shouldFail($0) }
        var editor = MixerEditorState(appState: s, selectedMixer: 0)
        let reset = try #require(s.resetMixerDefaults(mixer: 0, editor: &editor, inputElements: []))
        await reset.value
        let failedResetWrites = driver.sent.dropFirst(beforeReset).filter {
            0xB0...0xB3 ~= $0.command && $0.value & 0xFFFF >= 32
        }
        #expect(failedResetWrites.count == 2)
        failures.lock.withLock { failures.failing = false }
        let beforeRestore = driver.sent.count
        await s.servicePort2ConverterMixerRestore(tb)
        let replay = Array(driver.sent.dropFirst(beforeRestore).filter {
            0xB0...0xB3 ~= $0.command && $0.value & 0xFFFF >= 32
        })
        #expect(replay.count == s.port2ConverterMixerChannels.count * 2 * 4)
        func has(_ command: UInt8, _ value: UInt32, _ payload: UInt8) -> Bool {
            replay.contains { $0.command == command && $0.value == value && $0.payload == [payload] }
        }
        for strip in s.port2ConverterMixerChannels {
            for mixer in 1...2 {
                let value = UInt32(mixer << 16) | UInt32(strip.hardwareIndex)
                let level: UInt8 = mixer == 1 ? 48 : 42
                let pan: UInt8 = mixer == 1 ? 64 : 80
                let mute: UInt8 = mixer == 1 ? 1 : 0
                let solo: UInt8 = mixer == 1 ? 0 : 1
                #expect(has(0xB0, value, level))
                #expect(has(0xB1, value, pan))
                #expect(has(0xB3, value, mute))
                #expect(has(0xB2, value, solo))
            }
        }
    }

    @Test("each explicit Device Type action sends and the last choice reads back")
    func explicitDeviceTypeActionsAlwaysSend() async throws {
        let (s, _, driver, system) = try hardwareState()
        try await Task.sleep(for: .milliseconds(50))
        let unit = try #require(system.ports[1].first)
        let key = ConverterConfig.deviceTypeKey(port: unit.port, address: unit.address,
                                                routing: unit.routing, simulated: false)
        let old = UserDefaults.standard.object(forKey: key)
        defer {
            if let old { UserDefaults.standard.set(old, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let before = driver.converterConfigWrites.count
        for type in [ConverterDeviceType.ddAsAD, .ddAsDA, .ddAsAD, .ddAsDA, .ddAsAD] {
            s.setConverterDeviceType(type, port: unit.port, address: unit.address)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(driver.converterConfigWrites.count == before + 5)
        #expect(s.converterSystem?.ports[1].first?.deviceType == .ddAsAD)
    }

    @Test("build 155 keeps the read-only port-2 converter input meter bank")
    func olderDriverPort2SectionMeters() throws {
        let (s, _, _, _) = try hardwareState(build: 155, converterInquire: 0x0237)
        s.connectedUnit = nil
        s.syncPort2ConverterMeterLevels()
        let section = try #require(s.port2ConverterSection)
        #expect(section.units == ["AD-16X"])
        #expect(section.inputs.count == 16)
        #expect(section.inputs.first?.hostChannel == 33)
        #expect(section.inputs.first?.meterWord == 32)
        #expect(s.port2ConverterMixerChannels.isEmpty)
        #expect(s.port2ConverterInputMeterLevels.count == section.inputs.count)
        #expect(s.port2ConverterOutputMeterLevels.count == section.outputs.count)
        let seeded = UInt32(0x8000_0000)
        s.updatePort2ConverterCardMeters(Array(repeating: 0, count: 128).enumerated().map {
            $0.offset == section.inputs[0].meterWord ? seeded : 0
        })
        #expect(s.port2ConverterInputMeterLevels.first == MeterReading.card(word: seeded).level)
        #expect(s.port2ConverterInputMeterLevels.dropFirst().allSatisfy { $0 == -60 })
    }

    @Test("converter software fallback uses absolute zero-based mixer host channels")
    func converterSoftwareFallbackUsesAbsoluteHostChannel() throws {
        let (s, _, driver, _) = try hardwareState(converterInquire: 0x0237)
        s.connectedUnit = nil
        #expect(driver.readMeters() == nil)
        s.syncPort2ConverterMeterLevels()
        var peaks = Array(repeating: Float(-60), count: 64)
        let first = try #require(s.port2ConverterMixerChannels.first)
        #expect(first.hostChannel == 32)
        peaks[32] = -12
        s.updatePort2ConverterSoftwareMeters(inputPeaks: peaks, outputPeaks: nil)
        let strip = s.cardLayout.mixerChannels.count
        #expect(s.mixerInputMeterPresentation(strip: strip).level == -12)
        #expect(s.port2ConverterInputMeterLevels.first == -12)
    }

    @Test("a confirmed Mix 1 reset cannot write or save Mix 2 after selection changes")
    func mixerResetKeepsConfirmedTarget() async throws {
        let (s, tb, driver, system) = try hardwareState()
        s.cardMixerCommandGap = .zero
        let mix2Key = ChannelStateStore.converterMixerKey(signature: system.routingSignature, mixer: 1)
        let original = Array(repeating: MixerChannelState(level: -6, pan: 0.25, isMuted: false, isSoloed: true),
                             count: s.port2ConverterMixerChannels.count)
        s.channelStateStore.save(original, for: mix2Key)
        try await tb.setProperty(.init(selector: .mixerChannelMute, element: 0x20020), value: .bool(false))
        let start = driver.sent.count
        let (writes, writeStarted) = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        driver.onWrite = { event in
            if case .mixer(mixer: 0, command: 0xB0, channel: 0, byte: _) = event {
                writeStarted.yield(())
                _ = resume.wait(timeout: .now() + 5)
            }
        }
        var editor = MixerEditorState(appState: s, selectedMixer: s.lastSelectedMixer)
        let reset = try #require(s.resetMixerDefaults(mixer: s.lastSelectedMixer, editor: &editor,
                                                     inputElements: [0x10000, 0x10001]))
        let finish = Task { await reset.value; writeStarted.finish() }
        for await _ in writes {
            s.lastSelectedMixer = 1
            #expect(!s.mixerPageMayWriteStrips(mixer: 1, recalling: true))
            resume.signal()
            break
        }
        await finish.value
        driver.onWrite = nil
        #expect(s.lastSelectedMixer == 1)
        let sent = driver.sent.dropFirst(start)
        #expect(sent.contains { $0.command == 0xB3 && $0.value == 0x10020 && $0.payload == [1] })
        #expect(sent.contains { $0.command == 0xB3 && $0.value == 0x10001 && $0.payload == [0] })
        #expect(sent.contains { $0.command == 0xB0 && $0.value == (0x10000 | 2000) && $0.payload == [48] })
        #expect(sent.contains { $0.command == 0xB3 && $0.value == (0x10000 | 1000) && $0.payload == [0] })
        #expect(sent.contains { $0.command == 0xB4 && $0.value == 0x10000 && $0.payload == [0] })
        #expect(!sent.contains { $0.value >> 16 == 2 })
        #expect(driver.sent.last { $0.command == 0xB3 && $0.value == 0x20020 }?.payload == [0])
        #expect((s.channelStateStore.load(mix2Key) as [MixerChannelState]?) == original)
    }

    @Test("build 155 has no converter mixer group and sends nothing for converter inputs")
    func olderDriverSendsNothing() async throws {
        let (s, tb, driver, _) = try hardwareState(build: 155)
        #expect(s.port2ConverterMixerChannels.isEmpty)
        await s.servicePort2ConverterMixerRestore(tb)
        #expect(driver.sent.filter { $0.command >= 0xB0 && $0.command <= 0xB3 }.isEmpty)
    }

    @Test("the real converter reset stage sends muted strips")
    func resetSendsMutedConverters() async throws {
        let (s, tb, driver, _) = try hardwareState()
        s.cardMixerCommandGap = .zero
        // Resetting Mix 1 (wire mixer ID 1) mutes every converter strip of
        // Mix 1 and sends nothing at all for Mix 2 (wire mixer ID 2).
        await s.resetPort2ConverterMixerToDefaults(tb, mixer: 0)
        let strips = s.port2ConverterMixerChannels
        #expect(!strips.isEmpty)
        for strip in strips {
            let value = UInt32(0x0001_0000) | UInt32(strip.hardwareIndex)
            #expect(driver.sent.contains { $0.command == 0xB3 && $0.value == value && $0.payload == [1] })
            #expect(driver.sent.contains { $0.command == 0xB2 && $0.value == value && $0.payload == [0] })
        }
        #expect(!driver.sent.contains { ($0.command >= 0xB0 && $0.command <= 0xB3) && ($0.value >> 16) == 2 })
    }

    @Test("converter meter holds use the dedicated bank for both-port converter chains")
    func bothPortMeterBank() throws {
        let (s, _, _, _) = try hardwareState()
        s.syncPort2ConverterMeterLevels()
        #expect(s.port2ConverterMixerMeterLevels.count == s.port2ConverterMixerChannels.count)
        // A card word on the first port-2 converter strip's bus slot reaches
        // that Mixer strip's level and its held peak, and no other strip.
        let first = try #require(s.port2ConverterMixerChannels.first)
        let seeded = UInt32(0x8000_0000)
        let word = try #require(first.meterWord)
        s.updatePort2ConverterCardMeters(Array(repeating: 0, count: 128).enumerated().map {
            $0.offset == word ? seeded : 0
        })
        s.updateMeterHolds(over: [:])
        let strip = s.cardLayout.mixerChannels.count
        let expected = MeterReading.card(word: seeded).level
        #expect(s.mixerInputMeterPresentation(strip: strip).level == expected)
        #expect(s.mixerInputMeterPresentation(strip: strip + 1).level == -60)
    }

    private func host(_ view: AnyView) -> (NSWindow, NSHostingView<AnyView>) {
        let root = AnyView(
            NavigationSplitView {
                List { ForEach(0..<7, id: \.self) { Text("Area \($0)") } }
                    .frame(minWidth: 158, idealWidth: 158)
            } detail: {
                VStack(spacing: 0) {
                    Text("Status").frame(maxWidth: .infinity)
                    view.frame(maxHeight: .infinity)
                }
            }
            .frame(minWidth: 800, minHeight: 500)
        )
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 1440, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    @Test func outputRoutingFitsWindow() throws {
        let s = try state()
        let (w, h) = host(AnyView(OutputRoutingView(appState: s).environment(s)))
        defer { w.close() }
        #expect(h.fittingSize.height <= 500)
        #expect(h.fittingSize.width <= 800)
    }

    @Test func inputRoutingFitsWindow() throws {
        let s = try state()
        let (w, h) = host(AnyView(InputRoutingView(appState: s).environment(s)))
        defer { w.close() }
        #expect(h.fittingSize.height <= 500)
        #expect(h.fittingSize.width <= 800)
    }

    @Test func staleBoardsCounts() throws {
        let s = try state(clearBoards: false)
        s.primaryBoardType = .analogADDA16; s.secondaryBoardType = .analogADDA16
        let (w, h) = host(AnyView(InputRoutingView(appState: s).environment(s)))
        defer { w.close() }
        let (w2, h2) = host(AnyView(OutputRoutingView(appState: s).environment(s)))
        defer { w2.close() }
        #expect(s.cardLayout.analogOutputStripCount == 48)
        #expect(h.fittingSize.height <= 500)
        #expect(h2.fittingSize.height <= 500)
    }

    @Test func unavailableNoteAlone() throws {
        let (w, h) = host(AnyView(ConverterRoutingUnavailableNote(title: "Input Routing")))
        defer { w.close() }
        #expect(h.fittingSize.height <= 500)
    }
}
}
