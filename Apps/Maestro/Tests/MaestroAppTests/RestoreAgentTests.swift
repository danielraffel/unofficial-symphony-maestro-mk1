import Foundation
import Testing
@testable import MaestroApp
import MaestroCore
import MaestroDevice

extension StandardDefaultsSuites {
/// Issue 70: the resident background restore agent (`RestoreAgent`) over an
/// in-memory driver and a scratch hardware owner lock. Every state
/// transition, and the hand-over to the app and back.
@Suite("Background restore agent", .serialized)
@MainActor
struct RestoreAgentTests {
    private func restoringDefaults() -> () -> Void {
        let defaults = UserDefaults.standard
        let before = defaults.dictionaryRepresentation()
        return {
            for key in defaults.dictionaryRepresentation().keys where before[key] == nil { defaults.removeObject(forKey: key) }
            for (key, value) in before { defaults.set(value, forKey: key) }
        }
    }

    private let layout = CardLayout(slot1: .analogADDA16, slot2: .analogADDA16)
    private let identity: UInt64 = 0xF2C0_7001

    private func scratchLock() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("maestro-agent-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("hardware-owner.lock")
        try Data().write(to: url)
        return url
    }

    /// The saved state: Mixer 1 on Line 1/2 with a muted strip, so a
    /// mixer-fed route and a non-default strip are both owed on a fresh driver.
    /// Saved as the app saves it: on a connected ThunderBridge session (the
    /// routing keys depend on the connection), here on a throwaway driver.
    private func saveState(_ state: AppState) {
        UserDefaults.standard.removeObject(forKey: "mixerWideState.migratedTo")
        UserDefaults.standard.set(true, forKey: ThunderboltInputRoutingMigration.doneKey)
        state.device = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                                   audioDeviceID: 0, driver: FakeThunderboltDriver())
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.isHardwareInitialized = true
        state.unitAIdentity = identity
        state.unitAIdentityState = .known(identity)
        state.primaryBoardType = layout.slot1
        state.secondaryBoardType = layout.slot2
        state.primaryBoardSource = .cached
        state.secondaryBoardSource = .cached
        state.peripheralRoutingCache(direction: "output").save([16: Set([0])])
        // Input pair 1 records Line 3/4 (column 1), not the default.
        state.peripheralRoutingCache(direction: "input").save([0: 1])
        var strips: [MixerChannelState] = state.channelStateStore.load(ChannelStateStore.mixerKey(0))
            ?? Array(repeating: MixerChannelState(level: 0, pan: 0, isMuted: false, isSoloed: false),
                     count: layout.mixerChannels.count)
        strips[2] = MixerChannelState(level: -6, pan: 0, isMuted: true, isSoloed: false)
        state.channelStateStore.save(strips, for: ChannelStateStore.mixerKey(0))
    }

    private final class Counter { var connects = 0; var states: [AppState] = [] }

    private func makeAgent(_ driver: FakeThunderboltDriver, lock url: URL, counter: Counter = Counter(),
                           present: @escaping () -> Bool = { true },
                           knownIdentity: @escaping () -> UInt64? = { 0xF2C0_7001 }) -> RestoreAgent {
        var env = RestoreAgent.Environment()
        env.acquireLock = { holdOff in
            await RestoreOwnershipLock.waitForLock(at: url, holdOff: holdOff, poll: .milliseconds(5))
        }
        env.connect = { [layout, identity] in
            guard present() else { return nil }
            let state = AppState()
            state.headlessRestore = true
            state.cardMixerCommandGap = .zero
            state.cardMixerEditQuietWindow = .zero
            counter.connects += 1
            counter.states.append(state)
            // A new client process opens a new gate (the real user client
            // is per connection).
            if !driver.hardwareWriteGate.allowsWrites { driver.simulateNewClientProcess() }
            let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                                 audioDeviceID: 0, driver: driver)
            state.device = tb
            state.connectionMode = .hardware
            state.transportType = .thunderbolt
            state.isHardwareInitialized = true
            if let known = knownIdentity() {
                state.unitAIdentity = known
                state.unitAIdentityState = .known(known)
            }
            state.primaryBoardType = layout.slot1
            state.secondaryBoardType = layout.slot2
            state.primaryBoardSource = .cached
            state.secondaryBoardSource = .cached
            _ = identity
            return (state, tb)
        }
        env.idle = .milliseconds(15)
        env.noDriverPoll = .milliseconds(15)
        env.burst = .milliseconds(5)
        env.backoff = .milliseconds(15)
        env.yieldHoldOff = .milliseconds(300)
        env.settlePasses = 12
        env.settlePause = .zero
        env.identityWait = .milliseconds(50)
        env.appRemoved = { false }
        let agent = RestoreAgent(environment: env)
        agent.onAppRemoved = {}
        return agent
    }

    private func until(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func count(_ agent: RestoreAgent, _ phase: RestoreAgent.Phase) -> Int {
        agent.history.filter { $0 == phase }.count
    }

    private func violations(_ state: AppState, _ driver: FakeThunderboltDriver) -> [String] {
        CardWriteLogChecker.violations(driver.log, required: CardWriteLogChecker.required(
            layout: layout, routes: state.thunderboltCaptureRoutes(unit: .a)), settled: true)
    }

    private func muteByte(_ driver: FakeThunderboltDriver, mixer: Int, strip: Int) -> UInt8? {
        driver.control(mixer: mixer, command: 0xB3, channel: UInt32(layout.mixerChannels[strip].hardwareIndex))
    }

    private func cardWrites(_ events: ArraySlice<FakeThunderboltDriver.Event>) -> Int {
        events.filter { if case .driverState = $0 { false } else { true } }.count
    }

    private func stop(_ run: Task<Void, Never>) async {
        run.cancel()
        await run.value
    }

    // MARK: FRESH

    @Test("fresh driver: outputs, both mixers and the mixer-fed route are restored, then idle writes and meters nothing")
    func freshThenIdle() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.fresh))
        let state = try #require(counter.states.last)
        #expect(violations(state, driver).isEmpty)
        #expect(driver.mixerFeeds == [0: 0, 1: 0])
        #expect(muteByte(driver, mixer: 0, strip: 2) == 1)
        let log = driver.log
        let disabled = try #require(log.firstIndex(of: .route(channel: 0, mixer: nil, enabled: false)))
        let firstMixer = try #require(log.firstIndex { if case .mixer = $0 { true } else { false } })
        let routed = try #require(log.firstIndex(of: .route(channel: 0, mixer: 0, enabled: true)))
        #expect(disabled < firstMixer && firstMixer < routed)
        #expect(driver.monitorOutputCalls.contains { $0.unit == .a })
        // Idle: no write, no meter read, over many idle periods.
        let mark = driver.sent.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(driver.sent.count == mark)
        #expect(driver.meterReadCount == 0)
        #expect(driver.timingHealthReadCount == 0)
        #expect(agent.phase == .ownerIdle)
        #expect(count(agent, .fresh) == 1)
        // Nothing the agent must never send went over the wire.
        let forbidden = driver.sent.filter { Self.forbiddenOpcodes.contains($0.command) }
        #expect(forbidden.isEmpty, "\(forbidden)")
        await stop(run)
    }

    /// Sample rate, clock, analog and digital reference levels, soft limit,
    /// input type, the HD board clocks, and every Mic Pre command.
    static let forbiddenOpcodes: Set<UInt8> = Set([0x03, 0x04, 0x20, 0x21, 0x22, 0x50, 0x60]
        + Array(0x81...0x84) + Array(0x91...0x94) + Array(0xC0...0xCF))

    @Test("the fresh list leaves out what can play louder or play elsewhere")
    func freshListExclusions() {
        let owned = HeadlessRestorePlan.ownedSettings
        #expect(!owned.contains(.activeSpeakerSet))
        #expect(!owned.contains(.prefix))
        #expect(!owned.contains(.headphone1RoutingID) && !owned.contains(.headphone2RoutingID))
        #expect(HeadlessRestorePlan.onlyWhenOn == [.outputDim, .headphone1Dim, .headphone2Dim])
        #expect(HeadlessRestorePlan.fresh.steps.first == .digitalSettings)
        #expect(HeadlessRestorePlan.fresh.steps.firstIndex(of: .inputRouting)!
                < HeadlessRestorePlan.fresh.steps.firstIndex(of: .outputTable)!)
        #expect(!HeadlessRestorePlan.recovery.steps.contains(.outputTable))
        #expect(!HeadlessRestorePlan.recovery.steps.contains(.inputRouting))
        #expect(!HeadlessRestorePlan.recovery.steps.contains(.digitalSettings))
        #expect(HeadlessRestorePlan.recovery.steps.first == .levelsAtConnect)
    }

    @Test("owned settings: a saved Line mode, dim off and the speaker set are not written; dim on is")
    func ownedSettingsFiltered() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let driver = FakeThunderboltDriver()
        let store = DeviceSettingsStore(defaults: UserDefaults(suiteName: "agent-owned-\(UUID().uuidString)")!,
                                        productID: SimulatedDevice.symphonyIO32ch().identifier.productID)
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, settingsStore: store, driver: driver)
        let state = AppState()
        state.device = tb
        state.connectionMode = .hardware
        store.record(.uint32(SpeakerOutputLogic.line), for: PropertyAddress(selector: .speakerOutputMode))
        store.record(.bool(false), for: PropertyAddress(selector: .outputDim))
        store.record(.uint32(1), for: PropertyAddress(selector: .activeSpeakerSet))
        await state.headlessWriteOwnedSettings(tb)
        #expect(driver.sent.isEmpty)
        store.record(.bool(true), for: PropertyAddress(selector: .outputDim))
        await state.headlessWriteOwnedSettings(tb)
        #expect(!driver.sent.isEmpty)
    }

    // MARK: ADOPT

    @Test("both mixers held: adopt, nothing written")
    func heldAdopts() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        driver.claimAppState()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.adopt))
        #expect(!agent.history.contains(.fresh))
        #expect(driver.sent.isEmpty)
        #expect(driver.mixerFeeds == [0: 0, 1: 0])
        await stop(run)
    }

    @Test("one mixer held is enough to adopt")
    func oneHeldAdopts() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        try driver.sendVendorCommand(command: 0xB3, value: 2 << 16, payload: Data([0]), port: 0)
        let before = driver.sent.count
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.adopt))
        #expect(driver.sent.count == before)
        await stop(run)
    }

    @Test("a driver that does not report its mixer state: adopt, nothing written")
    func unknownFlagsAdopt() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        driver.reportsMixerInstance = false
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.adopt))
        #expect(driver.sent.isEmpty)
        await stop(run)
    }

    // MARK: RECOVERY and new driver instances

    @Test("a unit power cycle while owner: input routing and approved settings only, never outputs or mixers")
    func recoveryWritesInputSideOnly() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        let logMark = driver.log.count
        let sentMark = driver.sent.count
        // The unit goes off (link down), then comes back with a recovery.
        driver.linkUp = false
        #expect(await until { agent.phase == .unitOff })
        #expect(driver.sent.count == sentMark, "nothing is written while the unit is off")
        driver.simulateLinkRecovery()
        driver.linkUp = true
        #expect(await until { agent.phase == .ownerIdle && agent.history.contains(.recovery) })
        #expect(cardWrites(driver.log[logMark...]) == 0, "no output route or mixer control was written")
        #expect(driver.sent[sentMark...].contains { $0.command == SymphonyIOCommand.audioRouting.rawValue },
                "the input routing was written")
        #expect(driver.timingHealthReadCount == 0, "no round trip over XLink while the unit was off")
        #expect(count(agent, .fresh) == 1)
        await stop(run)
    }

    @Test("an adopted driver's later recovery is owned too")
    func adoptedThenRecovery() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        driver.claimAppState()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(driver.sent.isEmpty)
        let logMark = driver.log.count
        driver.simulateLinkRecovery()
        #expect(await until { agent.history.contains(.recovery) && agent.phase == .ownerIdle })
        #expect(driver.sent.contains { $0.command == SymphonyIOCommand.audioRouting.rawValue })
        #expect(cardWrites(driver.log[logMark...]) == 0)
        await stop(run)
    }

    @Test("a new driver instance (restart or update: a new nonce) gets its own fresh evaluation")
    func newNonceIsFresh() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        driver.simulateDriverRestart()
        #expect(await until { count(agent, .fresh) == 2 && agent.phase == .ownerIdle })
        #expect(driver.mixerFeeds == [0: 0, 1: 0])
        await stop(run)
    }

    @Test("the driver stops answering: back off, reconnect, and a same-instance return with a recovery is a recovery")
    func lostThenBack() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        driver.linkReported = false
        #expect(await until { agent.history.contains(.errorBackoff) })
        driver.simulateLinkRecovery()
        driver.linkReported = true
        #expect(await until { agent.history.contains(.recovery) && agent.phase == .ownerIdle })
        #expect(counter.connects >= 2)
        #expect(count(agent, .fresh) == 1)
        #expect(driver.timingHealthReadCount == 0)
        await stop(run)
    }

    @Test("the unit's identity cannot be read: nothing written, retried, restored once it is known")
    func identityUnknownWaits() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let known = AgentTestFlag()
        let agent = makeAgent(driver, lock: url, knownIdentity: { known.value ? 0xF2C0_7001 : nil })
        let run = Task { await agent.run() }
        #expect(await until { agent.history.contains(.errorBackoff) })
        try await Task.sleep(for: .milliseconds(100))
        #expect(!agent.history.contains(.fresh))
        #expect(cardWrites(driver.log[...]) == 0)
        #expect(!driver.sent.contains { $0.command == SymphonyIOCommand.audioRouting.rawValue })
        known.set()
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        #expect(driver.mixerFeeds == [0: 0, 1: 0])
        await stop(run)
    }

    @Test("no ThunderBridge device: no connection, no writes; it is found once it appears")
    func noDriverThenArrives() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let present = AgentTestFlag()
        let agent = makeAgent(driver, lock: url, present: { present.value })
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        #expect(driver.sent.isEmpty)
        present.set()
        agent.noteDriverEvent()
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.fresh))
        await stop(run)
    }

    // MARK: Fail-safe

    @Test("64 channels: the driver's state is left alone")
    func sixtyFourChannelsFailSafe() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        driver.portSelectionOverride = PortSelection.ports1And2.rawValue
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .failSafe })
        try await Task.sleep(for: .milliseconds(100))
        #expect(agent.phase == .failSafe)
        #expect(cardWrites(driver.log[...]) == 0)
        #expect(!agent.history.contains(.fresh))
        // A recovery on such a system is left alone as well.
        let sent = driver.sent.count
        driver.simulateLinkRecovery()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!agent.history.contains(.recovery))
        #expect(driver.sent.count == sent)
        await stop(run)
    }

    // MARK: Hand-over

    @Test("the agent never writes without the lock: while the app holds it, nothing is connected or written")
    func neverWritesWithoutLock() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        var app = RestoreOwnershipLock.tryAcquire(at: url)
        let driver = FakeThunderboltDriver()
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter)
        let run = Task { await agent.run() }
        try await Task.sleep(for: .milliseconds(150))
        #expect(agent.phase == .waitingForLock)
        #expect(counter.connects == 0)
        #expect(driver.sent.isEmpty)
        // The app quits: the agent takes over and evaluates.
        app = nil
        #expect(await until { agent.phase == .ownerIdle })
        #expect(app == nil)
        await stop(run)
    }

    @Test("yield: writes drained, connection closed, lock released; the app owns it; after the app quits, adopt")
    func yieldAndTakeBack() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(RestoreOwnershipLock.tryAcquire(at: url) == nil, "the agent holds the lock")
        agent.requestYield()
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        #expect(agent.lastDrain?.drained == true)
        #expect(!driver.isConnected, "the agent's user client is closed")
        var app = RestoreOwnershipLock.tryAcquire(at: url)
        #expect(app != nil, "the lock is free for the app")
        // The app's session: it writes its mixers (flags set) as it would.
        driver.simulateNewClientProcess()
        driver.connect(audioDeviceID: 0)
        try driver.sendVendorCommand(command: 0xB3, value: 0, payload: Data([0]), port: 0)
        let mark = driver.sent.count
        try await Task.sleep(for: .milliseconds(150))
        #expect(agent.phase == .waitingForLock)
        #expect(driver.sent.count == mark)
        // The app quits: the agent takes the lock back and adopts.
        app = nil
        #expect(await until { agent.phase == .ownerIdle && count(agent, .adopt) == 1 })
        #expect(driver.sent.count == mark, "nothing written when taking over after the app")
        #expect(count(agent, .fresh) == 1)
        #expect(counter.connects == 2)
        // A later power cycle is the agent's again.
        driver.simulateLinkRecovery()
        #expect(await until { agent.history.contains(.recovery) })
        await stop(run)
    }

    @Test("after the app quits the agent adopts even a driver whose flags are clear")
    func takeOverAfterAppAdoptsClearFlags() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        driver.claimAppState()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        agent.requestYield()
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        // The app restarted the driver (an update) and wrote nothing yet.
        driver.simulateDriverRestart()
        driver.simulateNewClientProcess()
        driver.connect(audioDeviceID: 0)
        let mark = driver.sent.count
        #expect(await until { agent.phase == .ownerIdle && count(agent, .adopt) == 2 })
        #expect(driver.sent.count == mark)
        #expect(!agent.history.contains(.fresh))
        await stop(run)
    }

    @Test("a write blocked in the transport: the lock is held and the client open until it returns")
    func yieldWaitsForBlockedWrite() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blockOnce = AgentTestFlag()
        // The first card mixer control blocks in the "transport".
        driver.beforeCommand = { command in
            guard (0xB0...0xB3).contains(command.command), blockOnce.take() else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        let blocked = await Task.detached { agentTestWait(entered) }.value
        #expect(blocked)
        #expect(agent.phase == .fresh)
        agent.requestYield()
        let atYield = driver.sent.count
        try await Task.sleep(for: .milliseconds(150))
        #expect(agent.phase == .fresh, "not handed over while a write is in the driver")
        #expect(RestoreOwnershipLock.tryAcquire(at: url) == nil, "the lock is still held")
        #expect(driver.isConnected, "the client is still open")
        release.signal()
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        #expect(agent.lastDrain?.drained == true)
        #expect(!driver.isConnected)
        #expect(driver.sent.count <= atYield + 1, "only the blocked write landed after the request")
        let app = RestoreOwnershipLock.tryAcquire(at: url)
        #expect(app != nil)
        withExtendedLifetime(app) {}
        await stop(run)
    }

    // MARK: Left out

    @Test("the app's side effects stay off in the agent: no meters, no reconnect of its own")
    func sideEffectsStayOff() async {
        let restore = restoringDefaults()
        defer { restore() }
        let state = AppState()
        state.headlessRestore = true
        var reconnects = 0
        state.reconnectOperation = { reconnects += 1 }
        state.startMeterPolling()
        #expect(state.meterPollingTask == nil)
        await state.reconnectHardware()
        #expect(reconnects == 0)
        let app = AppState()
        app.startMeterPolling()
        #expect(app.meterPollingTask != nil)
        app.stopMeterPolling()
    }
}
}

/// A thread-safe flag for the agent tests.
final class AgentTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var taken = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
    /// True the first time only.
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}

/// Blocking wait off the test's actor (not callable from async code directly).
func agentTestWait(_ semaphore: DispatchSemaphore) -> Bool { semaphore.wait(timeout: .now() + 10) == .success }
