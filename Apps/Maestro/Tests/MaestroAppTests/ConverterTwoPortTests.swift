import AppKit
import SwiftUI
import Testing
import MaestroCore
@testable import MaestroDevice
@testable import MaestroApp

/// Tester report 2026-11-22 (diagnostics 73D9A557): Converters only, port 1 =
/// AD-16X, DA-16X, AD-16X, DA-16X; port 2 = DA-16X; 64 channels.
extension StandardDefaultsSuites {
@Suite("Converters on both ports at 64 channels", .serialized)
@MainActor
struct ConverterTwoPortTests {
    private func waitForSignal(_ signal: DispatchSemaphore) async {
        let signalled = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: signal.wait(timeout: .now() + 5) == .success)
            }
        }
        #expect(signalled)
    }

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

    @Test("Device Settings follows the serving driver through a 64-channel search", arguments: [159, 160])
    func portSearchLifecycle(build: UInt32) throws {
        for reason in [SecondPortState.Miss.noClock, .linkDown, .noReply] {
            let (app, connection, driver, _) = try hardwareState(build: build)
            driver.portSelectionOverride = PortSelection.port1.rawValue
            driver.port2 = SecondPortState(portCount: 2, search: .idle)
            app.applyPortSelection(id: connection.portSelectionID())
            func presentation() throws -> PortsPresentation {
                PortsPresentation(model: app.portSelection, state: try #require(app.secondPortState))
            }
            app.choosePortSelection(.ports1And2)
            #expect(connection.portSelectionID() == PortSelection.ports1And2.rawValue)
            #expect(try presentation().shownSelection == (build == 160 ? .ports1And2 : .port1))
            // The actual streams and the HAL selector now both say 32. The
            // legacy prefix still gives older clients their original refusal.
            driver.portSelectionOverride = PortSelection.port1.rawValue
            let refused = SecondPortState.audioRefusedFlag | (1 << 8)
            var wire = [UInt32](repeating: 0, count: 18)
            wire[1] = 2
            wire[14] = refused
            wire[16] = 1
            wire[17] = reason.rawValue
            driver.port2 = try #require(SecondPortState.decode(wire))
            app.applyPortSelection(id: connection.portSelectionID())
            let waiting = try presentation()
            #expect(app.thunderboltHardwareChannels == 32)
            if build == 160 && reason != .noClock {
                // A clock on port 2: keep looking, as before.
                #expect(waiting.isChecking && waiting.shownSelection == .ports1And2)
                #expect(waiting.statusLine == "Looking for a unit on port 2…")
                #expect(!waiting.statusIsRefusal && app.portSelection.canChoose)
            } else {
                // 64 picked here with nothing on port 2 (no clock): back to
                // 32 with the reason (owner, 2026-12-20).
                #expect(!waiting.isChecking && waiting.shownSelection == .port1)
                #expect(connection.portSelectionID() == PortSelection.port1.rawValue)
                #expect(waiting.statusIsRefusal && app.portSelection.canChoose)
                if build == 160 { #expect(waiting.statusLine == reason.message) }
            }
            wire[16] = 2
            driver.port2 = try #require(SecondPortState.decode(wire))
            app.applyPortSelection(id: connection.portSelectionID())
            let expired = try presentation()
            #expect(expired.shownSelection == .port1 && !expired.isChecking && app.portSelection.canChoose)
            #expect(expired.statusLine == (build == 160 ? reason.message : waiting.statusLine))
            #expect(expired.statusIsRefusal)
            if build == 160 {
                let message = try #require(expired.statusLine)
                #expect(message.contains("PC-32 cable"))
                switch reason {
                case .noClock: #expect(message.contains("No clock") && message.contains("word clock"))
                case .linkDown: #expect(message.contains("data link is down"))
                case .noReply: #expect(message.contains("didn’t answer") && message.contains("power"))
                }
            }
            app.choosePortSelection(.ports1And2)
            #expect(connection.portSelectionID() == PortSelection.ports1And2.rawValue)
        }
    }

    @Test("Choosing 32 cancels a pending search even when HAL already reports 32")
    func portSearchCancel() throws {
        let (app, connection, driver, _) = try hardwareState(build: 160)
        driver.port2 = SecondPortState(portCount: 2, search: .pending)
        app.applyPortSelection(id: PortSelection.port1.rawValue)
        #expect(app.portSelection.canChoose)
        app.choosePortSelection(.port1)
        #expect(connection.portSelectionID() == PortSelection.port1.rawValue)
    }

    @Test("64 picked in Maestro with no clock on port 2 goes back to 32 at the first miss, with the reason")
    func portSearchFirstMissFallsBack() throws {
        let (app, connection, driver, _) = try hardwareState(build: 160)
        driver.portSelectionOverride = PortSelection.port1.rawValue
        driver.port2 = SecondPortState(portCount: 2, search: .idle)
        app.applyPortSelection(id: connection.portSelectionID())
        app.choosePortSelection(.ports1And2)
        #expect(connection.portSelectionID() == PortSelection.ports1And2.rawValue)

        // The driver looks (search pending, no miss yet): keep showing 64.
        driver.port2 = SecondPortState(portCount: 2, search: .pending)
        app.applyPortSelection(id: PortSelection.port1.rawValue)
        #expect(app.portSelection.displayedSelection == .ports1And2)

        // Its first look found no clock: Maestro writes 32.
        driver.port2 = SecondPortState(portCount: 2, search: .pending, lastMiss: .noClock)
        app.applyPortSelection(id: PortSelection.port1.rawValue)
        #expect(connection.portSelectionID() == PortSelection.port1.rawValue)
        #expect(app.portSelection.displayedSelection == .port1)
        #expect(app.portSelection.notice == SecondPortState.Miss.noClock.message)

        // The driver ends its search: 32, the reason stays until the next choice.
        driver.port2 = SecondPortState(portCount: 2, search: .idle)
        app.applyPortSelection(id: PortSelection.port1.rawValue)
        #expect(app.portSelection.displayedSelection == .port1 && app.portSelection.canChoose)
        #expect(app.portSelection.notice == SecondPortState.Miss.noClock.message)
    }

    @Test("64 picked in Maestro keeps looking when port 2 has a clock but the unit is not ready")
    func portSearchClockKeepsLooking() throws {
        let (app, connection, driver, _) = try hardwareState(build: 160)
        driver.portSelectionOverride = PortSelection.port1.rawValue
        driver.port2 = SecondPortState(portCount: 2, search: .idle)
        app.applyPortSelection(id: connection.portSelectionID())
        app.choosePortSelection(.ports1And2)
        for miss in [SecondPortState.Miss.linkDown, .noReply] {
            driver.port2 = SecondPortState(portCount: 2, search: .pending, lastMiss: miss)
            app.applyPortSelection(id: PortSelection.port1.rawValue)
            #expect(app.portSelection.displayedSelection == .ports1And2 && !app.portSelection.fallBackDue)
            #expect(connection.portSelectionID() == PortSelection.ports1And2.rawValue)
        }
    }

    @Test("64 already set at connect keeps the driver's long search after a miss")
    func portSearchInheritedKeepsLooking() throws {
        let (app, connection, driver, _) = try hardwareState(build: 160)
        driver.portSelectionOverride = PortSelection.port1.rawValue
        driver.port2 = SecondPortState(portCount: 2, search: .pending, lastMiss: .noClock)
        app.applyPortSelection(id: connection.portSelectionID())
        #expect(app.portSelection.displayedSelection == .ports1And2)
        #expect(!app.portSelection.fallBackDue)
        #expect(connection.portSelectionID() == PortSelection.port1.rawValue)  // nothing written
        #expect(app.portSelection.driverSearching)
    }

    @Test("An expired search inherited at launch stays quiet on repeated reads")
    func portSearchInheritedExpiry() throws {
        let (app, connection, driver, _) = try hardwareState(build: 160)
        app.stopPortSelectionObservation()
        driver.port2 = SecondPortState(portCount: 2, search: .expired, lastMiss: .noReply)
        driver.portSelectionOverride = PortSelection.port1.rawValue
        for _ in 0..<2 {
            app.applyPortSelection(id: connection.portSelectionID())
            #expect(app.portSelection.notice == nil)
        }
    }

    @Test("High-numbered tester driver serves the 64-byte selector and legacy picker")
    func portSearchLegacySize() throws {
        let (app, connection, driver, _) = try hardwareState(build: 9006)
        var sizes: [Int] = []
        driver.port2 = DextUserClient.readPort2State(build: 9006) { words, size in
            sizes.append(size)
            guard size == 64 else { return kIOReturnBadArgument }
            words[1] = 2
            return KERN_SUCCESS
        }
        #expect(sizes == [72, 64])
        driver.portSelectionOverride = PortSelection.port1.rawValue
        app.applyPortSelection(id: connection.portSelectionID())
        #expect(app.secondPortState?.experimentOn == true && app.portSelection.canChoose)
        app.choosePortSelection(.ports1And2)
        #expect(connection.portSelectionID() == PortSelection.ports1And2.rawValue)
        #expect(app.portSelection.displayedSelection == .port1)
    }

    @Test("A pending search expires in Device Settings without another HAL notification")
    func portSearchExpiryWithoutNotification() async throws {
        let (app, connection, driver, _) = try hardwareState(build: 160)
        driver.portSelectionOverride = PortSelection.port1.rawValue
        driver.port2 = SecondPortState(portCount: 2, search: .pending, lastMiss: .noClock)
        app.applyPortSelection(id: connection.portSelectionID())
        #expect(app.portSelection.displayedSelection == .ports1And2)
        driver.port2 = nil
        try await Task.sleep(for: .milliseconds(2500))
        #expect(app.portSelection.driverSearching && app.secondPortState?.search == .pending)
        driver.port2 = SecondPortState(portCount: 2, search: .expired, lastMiss: .noReply)
        let deadline = ContinuousClock.now + .seconds(5)
        while app.portSelection.driverSearching && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(app.portSelection.displayedSelection == .port1 && app.portSelection.canChoose)
        #expect(app.portSelection.notice == SecondPortState.Miss.noReply.message)
    }

    private func mixedHardwareState(build: UInt32 = 158, driver: FakeThunderboltDriver = .init())
        throws -> (AppState, ThunderboltDeviceConnection, FakeThunderboltDriver, ConverterSystem) {
        let s = AppState()
        let flags = ConverterState.unitInquireOK | ConverterState.unitXtdOK
        let report = ConverterState(
            flags: ConverterState.flagPort2Converters | ConverterState.flagHealthy,
            unitCount: [1, 2],
            units: [[0xFFFF | (0xFFFF << 8) | flags, 0, 0, 0],
                    [0x37 | (0x02 << 8) | flags,
                     0xC7 | (0x02 << 8) | flags, 0, 0]], config: 0)
        let system = try #require(ConverterSystem(state: report))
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
        s.connectedUnit = nil
        s.secondPortState = driver.port2
        s.portSelection.deviceReported(dataSourceID: PortSelection.ports1And2.rawValue,
                                       state: driver.port2)
        s.converterSystem = system
        s.primaryBoardSource = .detected
        s.secondaryBoardSource = .detected
        s.unitAIdentity = 0xF256_0001
        s.unitAIdentityState = .known(0xF256_0001)
        s.thunderboltAppliedChannelOrder = driver.readChannelOrder()
        s.cardMixerCommandGap = .zero
        s.cardMixerEditQuietWindow = .zero
        #expect(!tb.cardMixers.isBypassed)
        return (s, tb, driver, system)
    }

    @Test func bothPortChainChangeHealthOrder() async throws {
        let (s, _, driver, _) = try hardwareState()
        let word = ConverterState.unitInquireOK | ConverterState.unitXtdOK | 0x257
        func report(both: Bool) -> ConverterState {
            .init(flags: ConverterState.flagPort1Converters | (both ? ConverterState.flagPort2Converters : 0),
                  unitCount: [1, both ? 1 : 0], units: [[word,0,0,0], [both ? word : 0,0,0,0]])
        }
        s.installedDexts = []
        s.connectedUnitProbeWord = 0x257
        s.cardMixerCommandGap = .zero
        driver.converterStateOverride = report(both: false)
        s.refreshConverterSystem()
        await s.syncOutputRoutingToHardware()
        driver.converterStateOverride = report(both: true)
        s.refreshConverterSystem()
        s.converterRoutingStore?.save(.init(inputs: [0: 1]))
        try #require(s.converterRoutingReplayNeeded && s.port2ConverterMixerChannels.count == 8)
        let mark = driver.sent.count
        s.startThunderboltHealthCheck()
        defer { s.stopThunderboltHealthCheck() }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline && (s.converterMixerRestoreActivation == nil ||
            !driver.sent.dropFirst(mark).contains { $0.command == 0xB6 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let commands = Array(driver.sent.dropFirst(mark))
        // Two Rosettas on origin/dev: reset and saved input, then the eight
        // Port 2 strips on each mixer, in level/pan/mute/solo order.
        let expected: [UInt8] = [0xB7, 0xB6] + Array(repeating: [0xB0, 0xB1, 0xB3, 0xB2], count: 16).flatMap { $0 }
        #expect(commands.map(\.command) == expected)
        #expect(commands.first(where: { $0.command == 0xB6 })?.payload == [0, 1, 1])
        let strips = commands.filter { (0xB0...0xB3).contains($0.command) }
        let stripValues = [1, 2].flatMap { mixer in
            (32..<40).flatMap { channel in Array(repeating: UInt32(mixer << 16 | channel), count: 4) }
        }
        #expect(strips.map(\.value) == stripValues)
    }

    @Test func counts() throws {
        let s = try state()
        let layout = s.cardLayout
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

    @Test("mixed routing lifecycle uses absolute entries, chain state and the driver build gate")
    func mixedRoutingLifecycleAndBuildGate() async throws {
        let (s, tb, driver, system) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        #expect(s.mixedPort2ConverterRouting)
        #expect(layout.hostOffset == 32)
        #expect(s.converterRoutingStore?.key.contains(system.routingSignature) == true)
        #expect(s.converterRoutingStore?.key != "symphonyCardInputs.\(system.routingSignature)")

        let outputBus = try #require(layout.outputs.first?.bus)
        let inputBus = try #require(layout.inputs.dropFirst().first?.bus)
        let edits = ConverterRoutingEdits(outputs: [outputBus: ConverterRouting.mixerSource(mixer: 0, side: 0)],
                                          inputs: [32: inputBus])
        s.converterRoutingStore?.save(edits)
        s.converterRoutingEdits = edits
        s.cardMixerCommandGap = .zero
        await s.syncOutputRoutingToHardware()

        let commands = driver.sent
        let firstMixer = try #require(commands.firstIndex { 0xB0...0xB3 ~= $0.command })
        #expect(!commands.contains { $0.command == 0xB7 })
        let expectedOutputPayload: [UInt8] = [UInt8(outputBus), 128, 1]
        let expectedInputPayload: [UInt8] = [32, UInt8(inputBus), 1]
        let output = try #require(commands.firstIndex {
            $0.command == 0xB5 && $0.payload == expectedOutputPayload
        })
        let input = try #require(commands.firstIndex {
            $0.command == 0xB6 && $0.payload == expectedInputPayload
        })
        let disabled = try #require(commands.firstIndex {
            $0.command == 0xB5 && $0.payload == [UInt8(outputBus), 0, 0]
        })
        #expect(disabled < firstMixer && input < firstMixer && firstMixer < output)
        #expect(commands[output].value == 0x8000_0000 && commands[input].value == 0x8000_0000)

        let beforeReset = driver.sent.count
        #expect(await s.resetConverterRouting())
        #expect(driver.sent.dropFirst(beforeReset).first?.command == 0xB7)
        #expect(driver.sent.dropFirst(beforeReset).first?.value == ConverterRouting.port2GroupValue)
        #expect(s.converterRoutingStore?.load().isEmpty == true)

        s.servingDextBuild = .build(156)
        #expect(!s.mixedPort2ConverterRouting)
        #expect(s.converterRoutingLayout == nil)
        let beforeOld = driver.sent.count
        await s.serviceConverterRoutingRestore(tb)
        await s.syncOutputRoutingToHardware()
        #expect(!driver.sent.dropFirst(beforeOld).contains { $0.value == 0x8000_0000 || $0.command == 0xB7 })
    }

    @Test("mixed converter detach and 32-channel mode hide the group but retain chain state")
    func mixedRoutingStateSurvivesTopologyHide() throws {
        let (s, _, _, system) = try mixedHardwareState()
        let saved = ConverterRoutingEdits(outputs: [32: 128], inputs: [32: 32])
        s.converterRoutingStore?.save(saved)
        s.converterRoutingEdits = saved
        s.converterSystem = ConverterSystem(source: .driver, ports: [[], system.ports[1]], port2Counted: false)
        #expect(!s.mixedPort2ConverterRouting)
        #expect(s.converterRoutingLayout == nil)
        s.converterSystem = system
        #expect(s.mixedPort2ConverterRouting)
        #expect(s.converterRoutingEdits == saved)
    }

    @Test("mixed converter routing replays once per driver nonce with pages closed")
    func mixedRoutingReplaysForFreshDriverActivation() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        let bus = try #require(layout.outputs.first?.bus)
        let saved = ConverterRoutingEdits(outputs: [bus: ConverterRouting.mixerSource(mixer: 0, side: 0)])
        s.converterRoutingStore?.save(saved)
        s.converterRoutingEdits = saved

        await s.syncOutputRoutingToHardware()
        #expect(driver.sent.contains { $0.command == 0xB5 && $0.payload == [UInt8(bus), 128, 1] })
        let mark = driver.sent.count
        driver.linkReported = false
        await s.serviceConverterRoutingRestore(tb)
        driver.linkReported = true
        await s.serviceConverterRoutingRestore(tb)
        await s.syncOutputRoutingToHardware()
        #expect(driver.sent.count == mark)
        let active = try #require(driver.port2)
        driver.port2 = SecondPortState(portCount: 2, audio: active.audio | (2 << 16))
        s.secondPortState = driver.port2
        await s.serviceConverterRoutingRestore(tb)
        #expect(driver.sent.dropFirst(mark).contains { $0.command == 0xB5 && $0.payload == [UInt8(bus),128,1] })
        #expect(!driver.sent.dropFirst(mark).contains { $0.command == 0xB7 })
        driver.simulateDriverRestart()
        let restarted = driver.sent.count
        _ = tb.probeEndpoint() // The health pass observes the new nonce before servicing the card table.
        await s.serviceCardOutputTable(tb)
        await s.syncOutputRoutingToHardware()
        await s.serviceConverterRoutingAfterHealth(tb)
        let replay = groupCommands(driver, since: restarted)
        #expect(replay.contains(.init(command: 0xB5, payload: [32, 0, 0])))
        for command in layout.fullOutputCommands(saved) + layout.fullInputCommands(saved) {
            #expect(replay.contains(command))
        }
        #expect(driver.converterRouteWord(command: 0xB5, entry: 32) == 0x180)
    }

    @Test("converter replay yields to a user edit and leaves the edit as the saved route")
    func mixedRoutingReplayUserEditFence() async throws {
        let (s, _, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        let buses = Array(layout.outputs.prefix(2).map(\.bus))
        #expect(buses.count == 2)
        let saved = ConverterRoutingEdits(outputs: [buses[0]: 96, buses[1]: 98])
        s.converterRoutingStore?.save(saved)
        s.converterRoutingEdits = saved

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        driver.beforeCommand = { command in
            if command.command == 0xB5 {
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let replay = Task { @MainActor in await s.replayConverterRouting() }
        await waitForSignal(started)

        let user = ConverterRoutingEdits(outputs: [buses[0]: -1])
        let userDone = DispatchSemaphore(value: 0)
        s.changeConverterRouting(user,
                                 commands: [ConverterRouting.outputCommand(bus: buses[0], source: nil)]) { _ in
            userDone.signal()
        }
        release.signal()
        release.signal()
        await replay.value
        await waitForSignal(userDone)

        let sent = driver.sent
        #expect(sent.contains { $0.payload == [UInt8(buses[0]), 0, 0] })
        #expect(!sent.contains { $0.payload == [UInt8(buses[1]), 98, 1] })
        #expect(s.converterRoutingStore?.load() == user)
    }

    @Test("a refused converter replay remains owed until a later healthy pass")
    func mixedRoutingFailureRemainsOwed() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        let bus = try #require(layout.outputs.first?.bus)
        let saved = ConverterRoutingEdits(outputs: [bus: 128])
        s.converterRoutingStore?.save(saved)
        s.converterRoutingEdits = saved
        driver.shouldFail = { $0.command == 0xB5 && $0.value == 0x8000_0000 }

        await s.syncOutputRoutingToHardware()
        #expect(s.converterRoutingRestoreOwed)

        driver.shouldFail = nil
        let before = driver.sent.count
        await s.serviceConverterRoutingRestore(tb)
        #expect(driver.sent.count > before)
        #expect(!s.converterRoutingRestoreOwed)
        #expect(driver.sent.dropFirst(before).contains {
            $0.command == 0xB5 && $0.payload == [UInt8(bus), 128, 1]
        })
    }

    @Test("converter reset keeps its captured connection and chain target")
    func mixedRoutingResetCapturesTarget() async throws {
        let (s, _, oldDriver, system) = try mixedHardwareState()
        let newDriver = FakeThunderboltDriver()
        let newTB = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                                 audioDeviceID: 0, driver: newDriver)
        s.converterRoutingStore?.save(ConverterRoutingEdits(outputs: [32: 128]))
        s.converterRoutingEdits = s.converterRoutingStore?.load() ?? .init()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        oldDriver.beforeCommand = { command in
            if command.command == 0xB7 {
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let reset = Task { @MainActor in await s.resetConverterRouting() }
        await waitForSignal(started)
        s.device = newTB
        s.converterSystem = ConverterSystem(source: .driver,
                                            ports: [[], system.ports[1]], port2Counted: false)
        release.signal()
        #expect(!(await reset.value))
        #expect(newDriver.sent.isEmpty)
        #expect(oldDriver.sent.contains { $0.command == 0xB7 })
    }

    @Test("a Port 2 reset prompt refuses when its chain changes before confirmation")
    func mixedRoutingResetPromptTarget() async throws {
        let (s, tb, driver, system) = try mixedHardwareState()
        let signature = s.converterRoutingSignature
        let topology = s.converterMixerTopologyGeneration.capture()
        s.converterRoutingStore?.save(.init(outputs: [32: 128]))
        s.converterRoutingEdits = s.converterRoutingStore?.load() ?? .init()
        let oldStore = ConverterRoutingStore(signature: signature ?? "")
        s.converterSystem = ConverterSystem(source: .driver, ports: [[], system.ports[1]], port2Counted: false)
        let sent = driver.sent.count
        #expect(!(await s.resetConverterRouting(capturedConnection: tb, capturedSignature: signature,
                                                 capturedTopology: topology, capturedMixed: true)))
        #expect(driver.sent.count == sent)
        #expect(oldStore.load().outputs == [32: 128])
    }

    @Test("mixed layout keeps Software Return within DAW 1-32")
    func mixedSoftwareReturnPairs() throws {
        let (s, _, _, _) = try mixedHardwareState()
        let prefs = s.mixerPreferences
        let key = "mixerSoftwareReturnSource_0"
        let previous = prefs.object(forKey: key)
        defer { prefs.set(previous, forKey: key) }
        prefs.set(15, forKey: key)
        #expect(MixerEditorState(appState: s, selectedMixer: 0).softwareReturnSource == 15)
        prefs.set(16, forKey: key)
        #expect(MixerEditorState(appState: s, selectedMixer: 0).softwareReturnSource == 0)
        #expect(prefs.integer(forKey: key) == 16)
    }

    @Test func mixedPairAndResetRetry() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        s.converterRoutingStore?.save(.init())
        await s.syncOutputRoutingToHardware()
        let pair = try #require(layout.toggleOutput(row: 0, column: 0, edits: .init()))
        let right = pair.commands[1].payload
        driver.shouldFail = { $0.command == 0xB5 && $0.payload == right }
        let done = DispatchSemaphore(value: 0)
        s.changeConverterRouting(pair.edits, commands: pair.commands) { _ in done.signal() }
        #expect(s.converterRoutingStore?.load() == pair.edits)
        await waitForSignal(done)
        #expect(s.converterRoutingEdits == pair.edits)
        driver.shouldFail = nil
        let mark = driver.sent.count
        await s.serviceConverterRoutingRestore(tb)
        #expect(driver.sent.dropFirst(mark).map(\.payload) == pair.commands.map(\.payload))
        #expect(pair.commands.allSatisfy { driver.converterRouteWord(command: 0xB5, entry: $0.payload[0]) == 0 })
        driver.shouldFail = { $0.command == 0xB7 }
        #expect(!(await s.resetConverterRouting()))
        #expect(s.converterRoutingEdits.isEmpty && s.converterRoutingStore?.load().isEmpty == true)
        driver.shouldFail = nil
        let retry = driver.sent.count
        await s.serviceConverterRoutingRestore(tb)
        #expect(driver.sent.dropFirst(retry).contains { $0.command == 0xB5 && $0.payload == [right[0], 97, 1] })
        #expect(!driver.sent.dropFirst(retry).contains { $0.command == 0xB7 })
    }

    @Test func mixedStripsGateAndRouteAway() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        let bus = try #require(layout.outputs.first?.bus)
        let saved = ConverterRoutingEdits(outputs: [bus: 128])
        s.converterRoutingStore?.save(saved)
        driver.shouldFail = { $0.command == 0xB1 && $0.value == 0x10020 }
        await s.syncOutputRoutingToHardware()
        #expect(tb.cardMixers.isWritten(0))
        let disabled = [UInt8(bus), 0, 0], enabled = [UInt8(bus), 128, 1]
        #expect(driver.sent.contains { $0.command == 0xB5 && $0.payload == disabled && $0.value == 0x8000_0000 })
        #expect(!driver.sent.contains { $0.command == 0xB5 && $0.payload == enabled })
        driver.shouldFail = nil
        let retry = driver.sent.count
        await s.serviceConverterRoutingRestore(tb)
        #expect(groupCommands(driver, since: retry) == [ConverterRouting.outputCommand(bus: bus, source: 128)])
        #expect(!driver.sent.dropFirst(retry).contains { $0.command == 0xB7 })
        tb.cardMixers.clear(mixers: [0])
        let mark = driver.sent.count
        await s.syncOutputRoutingToHardware()
        let routes = driver.sent.dropFirst(mark).filter { $0.command == 0xB5 && $0.payload.first == UInt8(bus) }
        #expect(routes.map(\.payload) == [disabled, enabled])
        #expect(routes.allSatisfy { $0.value == 0x8000_0000 })
        #expect(tb.cardMixers.isWritten(0))

        // The driver disables the upper table when port 2 goes away. A held
        // mixer feed from that activation must not block a plain Symphony.
        driver.port2 = SecondPortState(portCount: 2, audio: SecondPortState.audioStage2)
        s.secondPortState = driver.port2
        driver.portSelectionOverride = PortSelection.port1.rawValue
        s.portSelection.deviceReported(dataSourceID: PortSelection.port1.rawValue, state: driver.port2)
        #expect(s.converterSystem != nil)
        tb.cardMixers.clear(mixers: [0])
        let fallback = driver.sent.count
        await s.syncOutputRoutingToHardware()
        #expect(tb.cardMixers.isWritten(0))
        #expect(!s.cardOutputTableReplayNeeded && !tb.cardMixers.needsRestore)
        #expect(!driver.sent.dropFirst(fallback).contains { $0.value == ConverterRouting.port2GroupValue })
    }

    @Test func mixedDirectRouteDoesNotRepeatWhileStripsAreOwed() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        s.converterRoutingStore?.save(.init(outputs: [32: -1]))
        driver.shouldFail = { $0.command == 0xB1 && $0.value == 0x10020 }
        await s.syncOutputRoutingToHardware()
        #expect(driver.converterRouteWord(command: 0xB5, entry: 32) == 0)
        let mark = driver.sent.count
        await s.serviceConverterRoutingAfterHealth(tb)
        #expect(!driver.sent.dropFirst(mark).contains { $0.value == ConverterRouting.port2GroupValue })
    }

    private func groupCommands(_ driver: FakeThunderboltDriver, since mark: Int) -> [ConverterRouting.Command] {
        driver.sent.dropFirst(mark).filter { $0.value == ConverterRouting.port2GroupValue }.map {
            ConverterRouting.Command(command: $0.command, payload: $0.payload)
        }
    }

    @Test func mixedFailedConnectRetriesFullTables() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        let saved = ConverterRoutingEdits(outputs: [32: -1])
        s.converterRoutingStore?.save(saved)
        driver.shouldFail = { $0.command == 0xB5 && $0.payload == [32, 0, 0] }
        await s.syncOutputRoutingToHardware()
        #expect(s.converterRoutingRestoreOwed)
        let mark = driver.sent.count
        driver.shouldFail = nil
        await s.serviceConverterRoutingAfterHealth(tb)
        #expect(groupCommands(driver, since: mark) == layout.fullOutputCommands(saved) + layout.fullInputCommands(saved))
        #expect(!s.converterRoutingRestoreOwed)
    }

    @Test func relaunchKeepsDisabledOutputOnSameDriver() async throws {
        let (first, _, driver, _) = try mixedHardwareState()
        let saved = ConverterRoutingEdits(outputs: [32: -1])
        first.converterRoutingStore?.save(saved)
        await first.syncOutputRoutingToHardware()
        try #require(driver.converterRouteWord(command: 0xB5, entry: 32) == 0)
        let mark = driver.sent.count
        let (next, tb, _, _) = try mixedHardwareState(driver: driver)
        let layout = try #require(next.converterRoutingLayout)
        await next.syncOutputRoutingToHardware()
        await next.serviceConverterRoutingAfterHealth(tb)
        let writes = groupCommands(driver, since: mark)
        #expect(writes == layout.fullOutputCommands(saved) + layout.fullInputCommands(saved))
        #expect(!driver.sent.dropFirst(mark).contains {
            $0.command == 0xB7 || ($0.command == 0xB5 && $0.payload[0] == 32 && $0.payload[2] != 0)
        })
    }

    @Test("mixed first contact disables saved mixer-fed converter outputs before card mixers")
    func mixedFirstContactDisablesMixerFeedBeforeMixerRestore() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        s.converterRoutingStore?.save(.init(outputs: [32: 128]))
        s.invalidateCardOutputTable(tb)
        await s.syncOutputRoutingToHardware()
        let disable = try #require(driver.sent.firstIndex { $0.command == 0xB5 && $0.payload == [32, 0, 0] })
        let mixer = driver.sent.firstIndex { 0xB0...0xB3 ~= $0.command }
        #expect(mixer == nil || disable < mixer!)
    }

    @Test("quarantine disables a card mixer route when the converter report is unavailable but bypassed")
    func quarantineNilConverterReportWhileBypassed() throws {
        let (_, tb, driver, _) = try mixedHardwareState()
        tb.cardMixers.recordRoute(channel: 32, mixer: 0)
        tb.cardMixers.isBypassed = true
        driver.unitB = UnitBState(present: true,
                                  boardType: [IOCardType.analogADDA16.rawValue, IOCardType.none.rawValue],
                                  boardValid: [1, 1], prefix: 0x42, clockSource: 1,
                                  setupFlags: 1, txErrors: 0, generation: 1)
        driver.converterStateOverride = nil
        let mark = driver.sent.count
        tb.quarantineCardMixers([0])
        #expect(driver.sent.dropFirst(mark).contains {
            $0.command == ThunderboltCardRouting.outputRouteCommand &&
            $0.payload == [32, 96, 0]
        })
    }

    @Test(arguments: [false, true])
    func mixedSignatureChangeReplacesRetainedRoutes(recount: Bool) async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        var report = try #require(driver.converterStateOverride)
        let ddKey = ConverterConfig.deviceTypeKey(port: 1, address: 1, routing: ConverterRules.routingDD, simulated: false)
        let previous = UserDefaults.standard.object(forKey: ddKey)
        defer { UserDefaults.standard.set(previous, forKey: ddKey) }
        let flags = ConverterState.unitInquireOK | ConverterState.unitXtdOK
        // Recount moves the Rosetta from address 1 to 2; the Device Type case
        // keeps it at address 2 behind a DD-16X.
        report.units[1] = recount ? [flags | 0x257, flags | 0x2C7, 0, 0]
                                  : [flags | 0x2F7, flags | 0x257, 0, 0]
        driver.converterStateOverride = report
        s.refreshConverterSystem()
        let before = try #require(s.converterRoutingLayout)
        try #require(before.outputs.contains { $0.bus == 48 })
        s.converterRoutingStore?.save(.init(outputs: [48: -1]))
        await s.serviceConverterRoutingRestore(tb)
        let key = s.converterRoutingStore?.key
        try #require(driver.converterRouteWord(command: 0xB5, entry: 48) == 0)
        if recount {
            report.units[1].swapAt(0, 1)
        } else {
            report.config |= 1 << (ConverterConfig.ddAsDAShift + 4)
            report.units[1][0] |= ConverterState.unitTypeIsDA
        }
        let nextSystem = try #require(ConverterSystem(state: report))
        let nextStore = ConverterRoutingStore(signature: nextSystem.routingSignature)
        let previousRoutes = nextStore.load()
        defer { nextStore.save(previousRoutes) }
        nextStore.save(.init())
        if recount {
            driver.converterStateOverride = report
            s.refreshConverterSystem()
        } else {
            s.setConverterDeviceType(.ddAsDA, port: 1, address: 1)
            let deadline = ContinuousClock.now + .seconds(2)
            while s.converterRoutingStore?.key == key && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try #require(s.converterRoutingStore?.key != key && s.converterRoutingStore?.key == nextStore.key)
        try #require(s.converterRoutingEdits.isEmpty)
        try #require(driver.converterRouteWord(command: 0xB5, entry: 48) == 0)
        let mark = driver.sent.count
        await s.serviceConverterRoutingRestore(tb)
        await s.serviceConverterRoutingRestore(tb)
        let page = try #require(s.converterRoutingLayout)
        #expect(s.converterRoutingEdits.isEmpty)
        #expect(groupCommands(driver, since: mark) == page.fullOutputCommands(.init()) + page.fullInputCommands(.init()))
        for (bus, source) in page.outputSources(s.converterRoutingEdits) {
            #expect(driver.converterRouteWord(command: 0xB5, entry: UInt8(bus)) == (0x100 | source))
        }
        for (host, bus) in page.inputSources(s.converterRoutingEdits) {
            #expect(driver.converterRouteWord(command: 0xB6, entry: UInt8(host)) == (0x100 | bus))
        }
    }

    @Test(arguments: ["recall", "output reset", "input reset"])
    func mixedFailedSymphonyOperationRestoresConverterMixer(operation: String) async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        let saved = ConverterRoutingEdits(outputs: [32: 128])
        s.converterRoutingStore?.save(saved)
        await s.syncOutputRoutingToHardware()
        try #require(driver.mixerFeeds[32] == 0)
        let mark = driver.sent.count
        let generation = s.converterRoutingEditGeneration.capture()
        if operation == "recall" {
            let writes: [ThunderboltPreset.Write] = [.output(.init(channel: 0, slot: 64, enabled: true)),
                .property(.init(selector: .mixerChannelMute, element: 1 << 16), .bool(true))]
            // A Symphony recall can start before the driver reports the
            // converter chain. Its next layout check aborts after one write.
            let report = try #require(driver.converterStateOverride)
            driver.converterStateOverride = nil
            driver.beforeCommand = { command in
                if command.command == 0xB5 && command.payload == [0, 64, 1] {
                    driver.converterStateOverride = report
                }
            }
            s.beginRecall()
            #expect(throws: (any Error).self) { try tb.applyPresetWrites(writes, layout: s.cardLayout) }
            driver.beforeCommand = nil
            try #require(driver.sent.dropFirst(mark).contains { $0.command == 0xB5 && $0.payload == [0, 64, 1] })
            await s.recoverFromFailedRecall(tb)
            s.finishRecall()
        } else if operation == "output reset" {
            driver.shouldFail = { $0.command == 0xB5 && $0.payload.first == 0 }
            await OutputRoutingView(appState: s).resetToDefaultRouting()
        } else {
            driver.shouldFail = { $0.command == 0x31 }
            await InputRoutingView(appState: s).resetToDefaultRouting()
        }
        let writes = driver.sent.dropFirst(mark)
        #expect(!s.converterRoutingEditGeneration.isCurrent(generation))
        #expect(!writes.contains { $0.command == 0xB5 && $0.payload[0] >= 32 && $0.value == 0 })
        #expect(groupCommands(driver, since: mark).contains(.init(command: 0xB5, payload: [32, 0, 0])))
        #expect(s.converterRoutingRestoreOwed)
        driver.shouldFail = nil
        let recoveryStart = driver.sent.count
        await s.serviceCardOutputTable(tb)
        let recovery = groupCommands(driver, since: recoveryStart)
        #expect(recovery.contains(.init(command: 0xB5, payload: [32, 0, 0])))
        #expect(driver.converterRouteWord(command: 0xB5, entry: 32) == 0)
        await s.serviceConverterRoutingAfterHealth(tb)
        #expect(driver.mixerFeeds[32] == 0 && !s.converterRoutingRestoreOwed)
        #expect(driver.converterRouteWord(command: 0xB5, entry: 32) == 0x180)
        #expect(driver.sent.count > recoveryStart)
    }

    @Test func deferredPort2MixerClickAndRealRefusal() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        s.converterRoutingStore?.save(.init())
        let change = try #require(layout.toggleOutput(row: layout.playbackPairCount, column: 0, edits: .init()))
        func click() async -> Bool {
            await withCheckedContinuation { done in
                s.changeConverterRouting(change.edits, commands: change.commands) { done.resume(returning: $0) }
            }
        }
        #expect(await click())
        #expect(s.converterRoutingStore?.load() == change.edits && s.converterRoutingRestoreOwed)
        #expect(driver.converterRouteWord(command: 0xB5, entry: 32) == 0)
        driver.shouldFail = { $0.command == 0xB5 && $0.payload[0] == 33 }
        #expect(!(await click()))
        driver.shouldFail = nil
        await s.syncOutputRoutingToHardware()
        #expect(driver.mixerFeeds[32] == 0 && driver.mixerFeeds[33] == 0 && !s.converterRoutingRestoreOwed)
        #expect(tb.cardMixers.isWritten(0))
    }

    @Test func sameTypeReplacementKeepsChainRoutes() async throws {
        let (s, tb, driver, original) = try mixedHardwareState()
        let saved = ConverterRoutingEdits(outputs: [32: -1], inputs: [33: 32])
        s.converterRoutingStore?.save(saved)
        await s.syncOutputRoutingToHardware()
        let key = s.converterRoutingStore?.key
        let active = driver.port2
        driver.port2 = .init(portCount: 2, audio: SecondPortState.audioStage2)
        s.secondPortState = driver.port2
        var replacement = try #require(driver.converterStateOverride)
        // Another DA-16X at address 2, with a different firmware minor.
        replacement.units[1][1] -= 1
        driver.converterStateOverride = replacement
        s.refreshConverterSystem()
        driver.port2 = active
        s.secondPortState = active
        try #require(s.converterSystem != original)
        #expect(s.converterRoutingStore?.key == key)
        let mark = driver.sent.count
        await s.serviceConverterRoutingRestore(tb)
        #expect(s.converterRoutingEdits == saved)
        #expect(groupCommands(driver, since: mark) == [
            .init(command: 0xB5, payload: [32, 0, 0]), .init(command: 0xB6, payload: [33, 32, 1])])
    }

    @Test func refusedFlaggedDisableRecoversAt32WithConverterReport() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        s.converterRoutingStore?.save(.init(outputs: [32: 128]))
        await s.syncOutputRoutingToHardware()
        try #require(driver.mixerFeeds[32] == 0)
        tb.cardMixers.clear(mixers: [0])
        driver.shouldFail = { $0.value == ConverterRouting.port2GroupValue && $0.payload == [32, 0, 0] }
        await s.restoreThunderboltOutputTable(tb)
        #expect(s.cardOutputTableReplayNeeded && !tb.cardMixers.isWritten(0))
        driver.port2 = .init(portCount: 2, audio: SecondPortState.audioStage2)
        driver.portSelectionOverride = PortSelection.port1.rawValue
        s.secondPortState = driver.port2
        s.portSelection.deviceReported(dataSourceID: PortSelection.port1.rawValue, state: driver.port2)
        s.cardOutputRetryAfter = .distantPast
        await s.serviceCardOutputTable(tb)
        #expect(s.converterSystem != nil && !s.mixedPort2ConverterRouting)
        #expect(!s.cardOutputTableReplayNeeded && !tb.cardMixers.needsRestore)
        #expect(tb.cardMixers.writtenMixers == [0, 1])
    }

    @Test func mixedHealthPassAttemptsFailedRouteOnce() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        s.converterRoutingStore?.save(.init(inputs: [33: 32]))
        let failFirst = DispatchSemaphore(value: 0)
        failFirst.signal()
        driver.shouldFail = { command in
            guard command.command == 0xB6 && command.payload == [33, 32, 1] else { return false }
            return failFirst.wait(timeout: .now()) == .success
        }
        await s.serviceCardOutputTable(tb)
        #expect(driver.converterRouteWord(command: 0xB6, entry: 33) != 0x120)
        #expect(s.converterRoutingRestoreOwed)
        await s.serviceConverterRoutingAfterHealth(tb)
        #expect(driver.converterRouteWord(command: 0xB6, entry: 33) == 0x120)
        #expect(!s.converterRoutingRestoreOwed)
    }

    @Test func legacyConverterHealthDoesNotReplay() async throws {
        for chain in ["ad16x", Self.chain] {
            let (s, tb, driver, _) = try hardwareState()
            let word = ConverterState.unitInquireOK | ConverterState.unitXtdOK | 0x237
            let both = chain == Self.chain
            let report = ConverterState(flags: ConverterState.flagPort1Converters | (both ? ConverterState.flagPort2Converters : 0),
                                        unitCount: [1, both ? 1 : 0], units: [[word,0,0,0], [both ? word : 0,0,0,0]])
            driver.converterStateOverride = report
            s.connectedUnitProbeWord = 0x237
            let system = try #require(ConverterSystem(state: report))
            s.converterSystem = system
            s.connectedUnit = system.connectedUnit
            s.secondPortState = nil
            s.converterRoutingStore?.save(.init())
            await s.syncOutputRoutingToHardware()
            #expect(driver.sent.contains { $0.command == 0xB7 })
            let mark = driver.sent.count
            s.secondPortState = driver.port2
            await s.serviceConverterRoutingAfterHealth(tb)
            driver.linkReported = false
            await s.serviceConverterRoutingAfterHealth(tb)
            #expect(driver.sent.dropFirst(mark).filter { (0xB5...0xB7).contains($0.command) }.isEmpty)
        }
    }

    @Test func mixedVectorsThroughFake() throws {
        let (_, _, driver, _) = try mixedHardwareState()
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Drivers/Thunderbolt/Tests/RegisterTrace/MixedRoutingVectors.inc")
        let vectors = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { $0.first == "{" }
        #expect(!vectors.isEmpty)
        for line in vectors {
            let v = line.split { !"0123456789-".contains($0) }.compactMap { Int($0) }
            try #require(v.count == 6)
            let flags = ConverterState.unitInquireOK | ConverterState.unitXtdOK
            let units = v[0] == 1 ? [flags | 0x237,0,0,0] : [flags | 0x257,flags | 0x237,0,0]
            driver.converterStateOverride = ConverterState(flags: ConverterState.flagPort2Converters,
                unitCount: [0, v[0]], units: [[0,0,0,0],units])
            let cmd = UInt8(v[1]), dest = UInt8(v[2])
            let before = driver.sent.count
            do {
                try driver.sendVendorCommand(command: cmd, value: 0x8000_0000,
                    payload: Data([dest, UInt8(v[3]), UInt8(v[4])]), port: 0)
                #expect(v[5] >= 0 && driver.converterRouteWord(command: cmd, entry: dest) == v[5], "\(line)")
            } catch {
                #expect(v[5] == -1 && driver.sent.count == before, "\(line)")
            }
        }
    }

    @Test func mixedReplayWhileEditPending() async throws {
        let (s, tb, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        s.converterRoutingStore?.save(.init())
        await s.syncOutputRoutingToHardware()
        let pair = try #require(layout.toggleOutput(row: 0, column: 0, edits: .init()))
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        driver.beforeCommand = { cmd in
            if cmd.command == 0xB5 && cmd.payload == pair.commands[0].payload {
                started.signal()
                _ = release.wait(timeout: .now() + 2)
            }
        }
        let done = DispatchSemaphore(value: 0)
        s.changeConverterRouting(pair.edits, commands: pair.commands) { _ in done.signal() }
        await waitForSignal(started)
        s.converterRoutingRestoreOwed = true
        let mark = driver.sent.count
        await s.serviceConverterRoutingRestore(tb)
        #expect(driver.sent.count == mark && s.converterRoutingRestoreOwed)
        #expect(s.converterRoutingEdits == pair.edits && s.converterRoutingStore?.load() == pair.edits)
        driver.beforeCommand = nil
        release.signal()
        await waitForSignal(done)
        await s.serviceConverterRoutingRestore(tb)
        #expect(!s.converterRoutingRestoreOwed)
        #expect(driver.sent.suffix(2).map(\.payload) == pair.commands.map(\.payload))
    }

    @Test func mixedClickImmediatelyFollowedByReset() async throws {
        let (s, _, driver, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        s.converterRoutingStore?.save(.init())
        await s.syncOutputRoutingToHardware()
        let pair = try #require(layout.toggleOutput(row: 0, column: 0, edits: .init()))
        let mark = driver.sent.count
        let done = DispatchSemaphore(value: 0)
        s.changeConverterRouting(pair.edits, commands: pair.commands) { _ in done.signal() }
        #expect(await s.resetConverterRouting())
        await waitForSignal(done)
        #expect(driver.sent.dropFirst(mark).map(\.command) == [0xB5, 0xB5, 0xB7])
        #expect(s.converterRoutingEdits.isEmpty && s.converterRoutingStore?.load().isEmpty == true)
    }

    @Test func mixedResetAcrossFallbackOnSameConnection() async throws {
        let (s, _, driver, _) = try mixedHardwareState()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        driver.beforeCommand = { cmd in
            if cmd.command == 0xB7 {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let mark = driver.sent.count
        let reset = Task { await s.resetConverterRouting() }
        await waitForSignal(entered)
        driver.port2 = SecondPortState(portCount: 2, audio: SecondPortState.audioStage2)
        s.secondPortState = driver.port2
        release.signal()
        #expect(!(await reset.value))
        #expect(!driver.sent.dropFirst(mark).contains { $0.command == 0xB7 })
    }

    @Test func symphonyRoutingWithAndWithoutConverters() async throws {
        let (plain, _, a, _) = try mixedHardwareState()
        plain.converterSystem = nil
        a.converterStateOverride = nil
        a.port2 = nil
        a.portSelectionOverride = PortSelection.port1.rawValue
        plain.secondPortState = nil
        plain.portSelection.deviceReported(dataSourceID: PortSelection.port1.rawValue, state: nil)
        plain.unitAIdentity = 0xF256_0001
        plain.unitAIdentityState = .known(0xF256_0001)
        let (mixed, _, b, _) = try mixedHardwareState()
        mixed.converterRoutingStore?.save(.init(outputs: [32: -1], inputs: [33: 32]))
        #expect(plain.cardLayout.inputRoutingColumns == mixed.cardLayout.inputRoutingColumns)
        #expect(plain.cardLayout.outputRoutingColumns == mixed.cardLayout.outputRoutingColumns)
        for direction in ["input", "output"] {
            #expect(plain.peripheralRoutingCache(direction: direction).key == mixed.peripheralRoutingCache(direction: direction).key)
        }
        let plainPage = OutputRoutingView(appState: plain), mixedPage = OutputRoutingView(appState: mixed)
        #expect(plainPage.grid == mixedPage.grid)
        #expect(plain.inputNamingLayout(for: .a).inputRoutingColumns == mixed.inputNamingLayout(for: .a).inputRoutingColumns)
        let name = "stage 2 parity \(UUID())"
        let previous = OutputRoutingPresetStore.load()
        defer {
            OutputRoutingPresetStore.store(previous, replacing: OutputRoutingPresetStore.load())
            RoutingPresetChannelOrder.unmark(name: name, presetKey: OutputRoutingPresetStore.unitAKey)
        }
        plainPage.savePreset(name, unitARows: [1: [3], 16: [0]])
        let plainPresets = OutputRoutingPresetStore.load()
        OutputRoutingPresetStore.store(previous, replacing: plainPresets)
        mixedPage.savePreset(name, unitARows: [1: [3], 16: [0]])
        #expect(plainPresets.unitA[name] == [1: [3], 1000: [0], 1001: []])
        #expect(OutputRoutingPresetStore.load() == plainPresets)
        defer {
            PresetManager.deleteRoutingPreset(name: name, key: "inputRoutingPresets")
            RoutingPresetChannelOrder.unmark(name: name, presetKey: "inputRoutingPresets")
        }
        func run(_ s: AppState, _ driver: FakeThunderboltDriver) async -> [FakeThunderboltDriver.Command] {
            let cache = s.peripheralRoutingCache(direction: "input")
            _ = ThunderboltInputRoutingMigration.run(routingKey: cache.key)
            cache.save([0: 1, 3: 0])
            InputRoutingView(appState: s).savePreset(name, rows: cache.load() ?? [:])
            RoutingMixerReset.clearPending(.thunderboltInputRouting)
            let mark = driver.sent.count
            await s.syncInputRoutingToHardware(restoreFollows: true)
            await s.syncOutputRoutingToHardware()
            return driver.sent.dropFirst(mark).filter { command in
                let port2Strip = (0xB0...0xB3).contains(command.command)
                    && (32..<64).contains(command.value & 0xffff)
                return command.value != ConverterRouting.port2GroupValue && !port2Strip
            }
        }
        let left = await run(plain, a)
        #expect(PresetManager.loadRoutingPresets(key: "inputRoutingPresets")[name] == [0: 1, 3: 0])
        PresetManager.deleteRoutingPreset(name: name, key: "inputRoutingPresets")
        let right = await run(mixed, b)
        #expect(left.filter { $0.command == 0x31 }.count == 4)
        #expect(left.contains { $0.command == 0xB5 } && left.contains { $0.command == 0xB0 })
        #expect(left == right)
        let beforeA = a.sent.count, beforeB = b.sent.count
        await plainPage.resetToDefaultRouting()
        await mixedPage.resetToDefaultRouting()
        let resetA = Array(a.sent.dropFirst(beforeA)), resetB = Array(b.sent.dropFirst(beforeB))
        #expect(resetA.contains { $0.command == 0xB5 })
        #expect(resetA == resetB)
        let inputStartA = a.sent.count, inputStartB = b.sent.count
        await InputRoutingView(appState: plain).resetToDefaultRouting()
        let inputA = Array(a.sent.dropFirst(inputStartA))
        await InputRoutingView(appState: mixed).resetToDefaultRouting()
        let inputB = Array(b.sent.dropFirst(inputStartB))
        // Shipping single-Symphony reset also resets the card capture table.
        // Sending that unflagged B7 on a mixed chain would reset its converters.
        #expect(inputA.filter { $0.command == 0xB7 }.count == 1)
        #expect(inputB.filter { $0.command == 0x31 }.count == 32)
        #expect(inputA.filter { $0.command != 0xB7 } == inputB)
        #expect(PresetManager.loadRoutingPresets(key: "inputRoutingPresets")[name] == [0: 1, 3: 0])
        #expect(mixed.converterRoutingStore?.load() == .init(outputs: [32: -1], inputs: [33: 32]))
    }

    @Test func mixedDeviceInfoAndNames() throws {
        let (s, _, _, system) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        #expect(layout.inputs.first?.name == "B Line 1")
        #expect(layout.outputs.first?.name == "C Line 1")
        #expect(layout.playbackRowNames(system: system).first?.hasPrefix("C Line") == true)
        #expect(s.port2RoutingCaption?.contains("Port 2 group") == true)
        let active = s.secondPortState
        s.secondPortState = SecondPortState(portCount: 2, audio: SecondPortState.audioStage2)
        #expect(s.converterRoutingLayout == nil)
        #expect(s.port2RoutingCaption?.contains("not in the routing pages yet") == true)
        s.secondPortState = active
        s.servingDextBuild = .build(156)
        #expect(s.port2RoutingCaption == "Maestro shows these channels on the Input and Output pages. They are not in the routing pages yet.")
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

    @Test("mixed output meters follow direct and mixer Output Routing sources")
    func mixedOutputMetersFollowRouting() throws {
        let (s, _, _, _) = try mixedHardwareState()
        let layout = try #require(s.converterRoutingLayout)
        s.syncPort2ConverterMeterLevels()
        let first = try #require(layout.outputs.first)

        var mixerWords = Array(repeating: UInt32(0), count: 132)
        mixerWords[128] = 0x8000_0000
        s.converterRoutingEdits = ConverterRoutingEdits(outputs: [first.bus: 128])
        s.updatePort2ConverterCardMeters(mixerWords)
        #expect(s.port2ConverterOutputMeterLevels.first == MeterReading.card(word: mixerWords[128]).level)

        var directWords = Array(repeating: UInt32(0), count: 132)
        directWords[96] = 0x8000_0000
        s.converterRoutingEdits = ConverterRoutingEdits(outputs: [first.bus: 96])
        s.updatePort2ConverterCardMeters(directWords)
        #expect(s.port2ConverterOutputMeterLevels.first == MeterReading.card(word: directWords[96]).level)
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
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 1440, height: 700),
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
