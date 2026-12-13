import Foundation
import Testing
@testable import MaestroApp
import MaestroCore
import MaestroDevice

extension StandardDefaultsSuites {
/// Issue 70: the headless restore the login agent runs with the app closed
/// (`AppState.runHeadlessRestore`), over an in-memory driver. It writes only
/// to a driver that holds no app state, writes exactly what the app's launch
/// writes in the same order, ends once nothing is owed, and stops before its
/// next command when the app takes the unit.
@Suite("Headless restore with Maestro closed", .serialized)
@MainActor
struct HeadlessRestoreTests {
    private func restoringDefaults() -> () -> Void {
        let defaults = UserDefaults.standard
        let before = defaults.dictionaryRepresentation()
        return {
            for key in defaults.dictionaryRepresentation().keys where before[key] == nil { defaults.removeObject(forKey: key) }
            for (key, value) in before { defaults.set(value, forKey: key) }
        }
    }

    private let layout = CardLayout(slot1: .analogADDA16, slot2: .analogADDA16)

    /// A connection as `connectAtLaunch` leaves it on a live endpoint. The
    /// cards and the identity are cached from an earlier session (the
    /// restore reads them again). Mixer 1 is saved on Line 1/2 with a muted
    /// strip, so a mixer-fed route and a non-default strip are both owed.
    private func makeState(headless: Bool, driver: FakeThunderboltDriver = FakeThunderboltDriver(),
                           identity: UInt64 = 0xF2C0_7001) -> (AppState, ThunderboltDeviceConnection, FakeThunderboltDriver) {
        UserDefaults.standard.removeObject(forKey: "mixerWideState.migratedTo")
        let state = AppState()
        state.headlessRestore = headless
        state.cardMixerCommandGap = .zero
        state.cardMixerEditQuietWindow = .zero
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.isHardwareInitialized = true
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, driver: driver)
        state.device = tb
        state.primaryBoardType = layout.slot1
        state.secondaryBoardType = layout.slot2
        state.primaryBoardSource = .cached
        state.secondaryBoardSource = .cached
        state.unitAIdentity = identity
        state.unitAIdentityState = .known(identity)
        UserDefaults.standard.set(true, forKey: ThunderboltInputRoutingMigration.doneKey)
        // 32 channels: 16 software pairs, so row 16 is Mixer 1. Column 0 is Line 1/2.
        state.peripheralRoutingCache(direction: "output").save([16: Set([0])])
        var strips: [MixerChannelState] = state.channelStateStore.load(ChannelStateStore.mixerKey(0))
            ?? Array(repeating: MixerChannelState(level: 0, pan: 0, isMuted: false, isSoloed: false),
                     count: layout.mixerChannels.count)
        strips[2] = MixerChannelState(level: -6, pan: 0, isMuted: true, isSoloed: false)
        state.channelStateStore.save(strips, for: ChannelStateStore.mixerKey(0))
        return (state, tb, driver)
    }

    /// Health cycles (no waiting for the backoff) until nothing is owed: the
    /// health loop's channel-order read, card restore, Volume Keys output,
    /// then input routing replay.
    private func settle(_ state: AppState, _ tb: ThunderboltDeviceConnection, cycles: Int = 12) async {
        for _ in 0..<cycles {
            // A restore a step spawned runs to its end first, as between two
            // health passes two seconds apart.
            for _ in 0..<400 where state.cardOutputRestoreRunning {
                try? await Task.sleep(for: .milliseconds(2))
            }
            await state.refreshThunderboltChannelOrder(tb)
            state.cardOutputRetryAfter = .distantPast
            await state.serviceCardOutputTable(tb)
            await state.serviceKeyboardVolumeOutput()
            if state.inputRoutingReplayNeeded {
                state.inputRoutingReplayNeeded = false
                await state.syncInputRoutingToHardware()
            }
            if state.headlessRestoreSettled(tb) { return }
        }
    }

    private func violations(_ state: AppState, _ driver: FakeThunderboltDriver) -> [String] {
        CardWriteLogChecker.violations(driver.log, required: CardWriteLogChecker.required(
            layout: layout, routes: state.thunderboltCaptureRoutes(unit: .a)), settled: true)
    }

    private func expectUnitEqualsTable(_ state: AppState, _ tb: ThunderboltDeviceConnection,
                                       _ driver: FakeThunderboltDriver,
                                       sourceLocation: SourceLocation = #_sourceLocation) {
        for (destination, source) in state.thunderboltOutputTable(for: tb, quiet: true) {
            let wanted = ThunderboltCardRouting.route(destination: destination, source: source)
            #expect(wanted != nil && driver.routes[wanted!.channel] == wanted,
                    "output \(destination) ← \(source)", sourceLocation: sourceLocation)
        }
    }

    private func muteByte(_ driver: FakeThunderboltDriver, mixer: Int, strip: Int) -> UInt8? {
        driver.control(mixer: mixer, command: 0xB3, channel: UInt32(layout.mixerChannels[strip].hardwareIndex))
    }

    /// The app's launch steps for ThunderBridge, as AppShell runs them.
    private func appLaunch(_ state: AppState) async {
        await state.initializeHardwareIfNeeded()
        await state.readCardTypes()
        await state.syncSavedStateToHardware()
    }

    // MARK: Fresh driver

    @Test("fresh driver: the output table, both mixers and the mixer-fed route are written, then nothing is owed")
    func freshDriverRestores() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, tb, driver) = makeState(headless: true)
        var finished: [HeadlessRestoreOutcome] = []
        state.headlessFinish = { finished.append($0) }
        #expect(await state.headlessRestoreConnected(tb))
        await settle(state, tb)
        #expect(state.headlessRestoreSettled(tb))
        #expect(violations(state, driver).isEmpty)
        #expect(tb.cardMixers.writtenMixers == [0, 1])
        #expect(driver.mixerFeeds == [0: 0, 1: 0])
        #expect(muteByte(driver, mixer: 0, strip: 2) == 1)
        expectUnitEqualsTable(state, tb, driver)
        // Line 1/2 is disabled until Mixer 1 is written, then routed.
        let log = driver.log
        let disabled = try #require(log.firstIndex(of: .route(channel: 0, mixer: nil, enabled: false)))
        let firstMixer = try #require(log.firstIndex { if case .mixer = $0 { true } else { false } })
        let routed = try #require(log.firstIndex(of: .route(channel: 0, mixer: 0, enabled: true)))
        #expect(disabled < firstMixer && firstMixer < routed)
        // The Volume Keys output went to the new driver too.
        #expect(driver.monitorOutputCalls.contains { $0.unit == .a })
        #expect(finished.isEmpty, "the run ends from the health loop, not before")
        #expect(state.headlessCheckSettled(tb))
        #expect(finished == [.restored])
        // Nothing more reaches the unit from this process.
        let mark = driver.sent.count
        state.cardOutputTableReplayNeeded = true
        await state.serviceCardOutputTable(tb)
        #expect(driver.sent.count == mark)
    }

    @Test("the headless run sends exactly what the app's launch sends, in the same order")
    func sameWritesAsAppLaunch() async {
        let restore = restoringDefaults()
        defer { restore() }
        let (headless, tbH, driverH) = makeState(headless: true)
        #expect(await headless.headlessRestoreConnected(tbH))
        await settle(headless, tbH)
        restore()
        let (app, tbA, driverA) = makeState(headless: false)
        await appLaunch(app)
        await settle(app, tbA)
        #expect(!driverH.sent.isEmpty)
        #expect(driverH.sent == driverA.sent)
        #expect(driverH.log == driverA.log)
    }

    // MARK: Driver not fresh

    @Test("the driver holds Maestro's mixers: nothing is written and the run ends")
    func heldMixersWriteNothing() async {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, tb, driver) = makeState(headless: true)
        driver.claimAppState()
        var finished: [HeadlessRestoreOutcome] = []
        state.headlessFinish = { finished.append($0) }
        #expect(await !state.headlessRestoreConnected(tb))
        #expect(finished == [.driverNotFresh])
        #expect(driver.sent.isEmpty)
        #expect(driver.mixerFeeds == [0: 0, 1: 0], "the driver's start-up state is untouched")
    }

    @Test("one mixer held is enough to leave the unit alone")
    func oneHeldMixerWritesNothing() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let driver = FakeThunderboltDriver()
        // An earlier session wrote one control of Mixer 2.
        try driver.sendVendorCommand(command: 0xB3, value: 2 << 16, payload: Data([0]), port: 0)
        let before = driver.sent.count
        let (state, tb, _) = makeState(headless: true, driver: driver)
        var finished: [HeadlessRestoreOutcome] = []
        state.headlessFinish = { finished.append($0) }
        #expect(await !state.headlessRestoreConnected(tb))
        #expect(finished == [.driverNotFresh])
        #expect(driver.sent.count == before)
    }

    @Test("a driver that does not report its mixer state: nothing is written")
    func unknownDriverWritesNothing() async {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, tb, driver) = makeState(headless: true)
        driver.linkReported = false
        var finished: [HeadlessRestoreOutcome] = []
        state.headlessFinish = { finished.append($0) }
        #expect(await !state.headlessRestoreConnected(tb))
        #expect(finished == [.driverStateUnknown])
        #expect(driver.sent.isEmpty)
    }

    // MARK: Waiting

    @Test("cards unread: no mixer is routed and the run waits; after the cards are read it completes")
    func cardsUnreadWaitsThenCompletes() async {
        let restore = restoringDefaults()
        defer { restore() }
        let driver = FakeThunderboltDriver()
        driver.boards = nil
        let (state, tb, _) = makeState(headless: true, driver: driver)
        var finished: [HeadlessRestoreOutcome] = []
        state.headlessFinish = { finished.append($0) }
        #expect(await state.headlessRestoreConnected(tb))
        await settle(state, tb, cycles: 2)
        #expect(!state.headlessRestoreSettled(tb))
        #expect(!driver.log.contains { if case .route(_, .some, true) = $0 { true } else { false } },
                "no output was routed from a mixer")
        #expect(finished.isEmpty)
        // The cards answer (the health loop's recovery re-reads them).
        driver.boards = (layout.slot1.rawValue, layout.slot2.rawValue)
        await state.readCardTypes()
        await settle(state, tb)
        #expect(state.headlessRestoreSettled(tb))
        #expect(violations(state, driver).isEmpty)
        expectUnitEqualsTable(state, tb, driver)
    }

    @Test("no ThunderBridge or PCIe device appears: the run ends without connecting")
    func noBridgeEnds() async {
        let restore = restoringDefaults()
        defer { restore() }
        let state = AppState()
        state.launchDiscoveryOperation = { [] }
        var finished: [HeadlessRestoreOutcome] = []
        state.headlessFinish = { finished.append($0) }
        await state.runHeadlessRestore(discoveryAttempts: 2, discoveryPause: .milliseconds(1))
        #expect(finished == [.notThunderBridge])
        #expect(state.headlessRestore)
        #expect(!(state.device is ThunderboltDeviceConnection))
    }

    @Test("a write the driver keeps refusing: the run gives up after its limit and writes nothing more")
    func refusedWriteGivesUp() async {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, tb, driver) = makeState(headless: true)
        driver.shouldFail = { $0.command == 0xB3 }
        var finished: [HeadlessRestoreOutcome] = []
        state.headlessFinish = { finished.append($0) }
        #expect(await state.headlessRestoreConnected(tb))
        await settle(state, tb, cycles: 2)
        #expect(!state.headlessRestoreSettled(tb))
        #expect(!state.headlessRestoreOwed(tb).isEmpty)
        // Within the limit the run goes on.
        #expect(!state.headlessCheckSettled(tb))
        #expect(finished.isEmpty)
        #expect(!driver.log.contains { if case .route(_, .some, true) = $0 { true } else { false } },
                "no output is routed from a mixer that could not be written")
        // Past it, it ends.
        #expect(state.headlessCheckSettled(tb, now: Date().addingTimeInterval(state.headlessSettleLimit + 1)))
        #expect(finished == [.incomplete])
        let mark = driver.sent.count
        driver.shouldFail = nil
        state.cardOutputRetryAfter = .distantPast
        state.cardOutputTableReplayNeeded = true
        await state.serviceCardOutputTable(tb)
        #expect(driver.sent.count == mark)
    }

    @Test("a card event while waiting for the Symphony reconnects; none during the first connect or once connected")
    func deviceEventReconnectsOnlyWhileWaiting() async {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, _, _) = makeState(headless: true)
        var reconnects = 0
        state.reconnectOperation = { reconnects += 1 }
        state.headlessFinish = { _ in }
        state.connectionMode = .disconnected
        // The launch event, delivered while the first discovery runs.
        state.headlessNoteDeviceEvent()
        for _ in 0..<20 { await Task.yield() }
        #expect(reconnects == 0)
        state.headlessDiscoveryDone = true
        state.headlessNoteDeviceEvent()
        for _ in 0..<50 where reconnects == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(reconnects == 1)
        // Connected (restoring or restored): left alone.
        state.connectionMode = .hardware
        state.headlessNoteDeviceEvent()
        for _ in 0..<20 { await Task.yield() }
        #expect(reconnects == 1)
        // Not headless: never.
        let (app, _, _) = makeState(headless: false)
        app.reconnectOperation = { reconnects += 1 }
        app.connectionMode = .disconnected
        app.headlessDiscoveryDone = true
        app.headlessNoteDeviceEvent()
        for _ in 0..<20 { await Task.yield() }
        #expect(reconnects == 1)
    }

    // MARK: Left out

    @Test("the app's side effects stay off: no meters, no default-output switch")
    func sideEffectsStayOff() async {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, tb, _) = makeState(headless: true)
        #expect(await state.headlessRestoreConnected(tb))
        state.startMeterPolling()
        #expect(state.meterPollingTask == nil)
        // Not headless: the same call starts them (the guard is the flag).
        let (app, _, _) = makeState(headless: false)
        app.startMeterPolling()
        #expect(app.meterPollingTask != nil)
        app.stopMeterPolling()
    }

    // MARK: Takeover

    @Test("the app takes over mid-restore: the headless run stops before its next command, the app restores in full")
    func appTakeoverStopsHeadless() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, tb, driver) = makeState(headless: true)
        var finished: [HeadlessRestoreOutcome] = []
        state.headlessFinish = { finished.append($0) }
        // Slow every command so the restore is still running when the app asks.
        driver.beforeCommand = { _ in usleep(2_000) }
        let run = Task { @MainActor in await state.headlessRestoreConnected(tb) }
        // Wait until the first mixer has started to land.
        for _ in 0..<2_000 {
            if driver.log.contains(where: { if case .mixer = $0 { true } else { false } }) { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(driver.log.contains { if case .mixer = $0 { true } else { false } })
        state.yieldHeadlessRestore()
        let atYield = driver.sent.count
        _ = await run.value
        #expect(finished == [.appTookOver])
        // At most the one command already past the gate lands after the request.
        #expect(driver.sent.count <= atYield + 1)
        let afterYield = driver.sent.count
        state.cardOutputTableReplayNeeded = true
        await state.serviceCardOutputTable(tb)
        #expect(driver.sent.count == afterYield)
        // The app opens its own client on the same driver and restores in full.
        driver.beforeCommand = nil
        driver.simulateNewClientProcess()
        let app = AppState()
        app.cardMixerCommandGap = .zero
        app.cardMixerEditQuietWindow = .zero
        app.connectionMode = .hardware
        app.transportType = .thunderbolt
        app.isHardwareInitialized = true
        let appTB = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                                audioDeviceID: 0, driver: driver)
        app.device = appTB
        app.primaryBoardType = layout.slot1
        app.secondaryBoardType = layout.slot2
        app.primaryBoardSource = .cached
        app.secondaryBoardSource = .cached
        app.unitAIdentity = 0xF2C0_7001
        app.unitAIdentityState = .known(0xF2C0_7001)
        await appLaunch(app)
        for _ in 0..<12 {
            app.cardOutputRetryAfter = .distantPast
            await app.serviceCardOutputTable(appTB)
            if !appTB.cardMixers.needsRestore, !app.cardOutputTableReplayNeeded { break }
        }
        #expect(!appTB.cardMixers.needsRestore)
        #expect(violations(app, driver).isEmpty)
        #expect(muteByte(driver, mixer: 0, strip: 2) == 1)
        expectUnitEqualsTable(app, appTB, driver)
    }
}
}
