import Synchronization
import CoreAudio
import Foundation
import Testing
@testable import MaestroApp
import MaestroCore
@testable import MaestroDevice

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
                           knownIdentity: @escaping () -> UInt64? = { 0xF2C0_7001 },
                           onConsole: @escaping () -> Bool = { true },
                           store: DeviceSettingsStore = DeviceSettingsStore(),
                           backoffCap: Duration = .seconds(1),
                           yieldHoldOff: Duration = .milliseconds(300),
                           serviceInRegistry: @escaping () -> Bool = { false },
                           coreAudioLists: @escaping () -> Bool = { false },
                           staleLimit: Duration = .milliseconds(200),
                           minimumUptime: Duration = .zero,
                           finishLimit: Duration = .seconds(10),
                           configure: @escaping @MainActor (AppState) -> Void = { _ in },
                           audioDeviceCurrent: @escaping @MainActor (AppState) -> Bool = { _ in true },
                           output: FakeMacOutput = FakeMacOutput(),
                           idle: Duration = .milliseconds(15),
                           lookLimit: Duration = .milliseconds(60)) -> RestoreAgent {
        var env = RestoreAgent.Environment()
        env.acquireLock = { holdOff in
            await RestoreOwnershipLock.waitForLockNotingHolder(at: url, holdOff: holdOff, poll: .milliseconds(5))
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
                                                 audioDeviceID: 0, settingsStore: store, driver: driver)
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
            // The same user and build as the test windows (`openWindow`).
            state.ownerStampBuild = "1185"
            state.ownerStampUID = 501
            configure(state)
            return (state, tb)
        }
        env.idle = idle
        env.noDriverPoll = idle
        env.lookBeforeYieldLimit = lookLimit
        env.burst = .milliseconds(5)
        env.backoff = .milliseconds(15)
        env.backoffCap = backoffCap
        env.yieldHoldOff = yieldHoldOff
        // The Mac's own IORegistry and Core Audio are never consulted in tests.
        env.driverServicePresent = serviceInRegistry
        env.coreAudioListsDriver = coreAudioLists
        env.staleDeviceListLimit = staleLimit
        env.selfHealMinimumUptime = minimumUptime
        env.finishBeforeYieldLimit = finishLimit
        env.settlePasses = 12
        env.settlePause = .zero
        env.identityWait = .milliseconds(50)
        env.twoUnitLooks = HeadlessTwoUnitLooks(wait: .milliseconds(300), looks: 3, spacing: .milliseconds(20))
        env.unitBRetryPause = .milliseconds(50)
        env.appRemoved = { false }
        env.onConsole = onConsole
        env.audioDeviceCurrent = audioDeviceCurrent
        // The Mac's own output is never read or changed by a test.
        env.outputSystem = output.system
        env.outputDefaults = .standard
        let agent = RestoreAgent(environment: env)
        agent.onAppRemoved = {}
        // Never a machine-wide notification from a test.
        agent.onFinishingBeforeYield = {}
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
        await stop(run)
    }

    @Test("the plan: fresh is the window's launch restore; recovery is device settings and input routing only")
    func planSteps() {
        #expect(HeadlessRestorePlan.fresh.steps == [.launchRestore, .volumeKeysOutput, .vbus])
        #expect(HeadlessRestorePlan.recovery.steps == [.deviceSettings, .inputRoutingOnly])
    }

    /// A state and connection on `driver` as the window's launch leaves them
    /// after the attach (not headless).
    private func windowState(_ driver: FakeThunderboltDriver,
                             store: DeviceSettingsStore = DeviceSettingsStore()) -> (AppState, ThunderboltDeviceConnection) {
        let state = AppState()
        state.cardMixerCommandGap = .zero
        state.cardMixerEditQuietWindow = .zero
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, settingsStore: store, driver: driver)
        state.device = tb
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.isHardwareInitialized = true
        state.unitAIdentity = identity
        state.unitAIdentityState = .known(identity)
        state.primaryBoardType = layout.slot1
        state.secondaryBoardType = layout.slot2
        state.primaryBoardSource = .cached
        state.secondaryBoardSource = .cached
        return (state, tb)
    }

    @Test("fresh: the agent sends exactly what the window's launch sends, in the same order, Loop Sync included")
    func freshEqualsWindowLaunch() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        saveState(AppState())
        // Saved device settings the window replays: peak hold, a monitor
        // mode, dim off.
        func savedSettings() -> DeviceSettingsStore {
            let store = DeviceSettingsStore()
            store.record(.uint32(1), for: PropertyAddress(selector: .peakHoldMode))
            store.record(.bool(false), for: PropertyAddress(selector: .outputDim))
            return store
        }

        let windowDriver = FakeThunderboltDriver()
        windowDriver.loopSyncSettings = LoopSyncSettings(enabled: false)
        let (window, windowTB) = windowState(windowDriver, store: savedSettings())
        await window.initializeHardwareIfNeeded()
        await window.readCardTypes()
        await window.restoreSavedStateAtLaunch()
        _ = await window.headlessSettle(windowTB, passes: 12, pause: .zero)

        let agentDriver = FakeThunderboltDriver()
        agentDriver.loopSyncSettings = LoopSyncSettings(enabled: false)
        let (agent, agentTB) = windowState(agentDriver, store: savedSettings())
        agent.headlessRestore = true
        #expect(await agent.headlessReadUnit(agentTB, identityWait: .milliseconds(50)))
        await agent.runHeadlessPlan(HeadlessRestorePlan(steps: [.launchRestore]), on: agentTB)
        _ = await agent.headlessSettle(agentTB, passes: 12, pause: .zero)

        #expect(!agentDriver.sent.isEmpty)
        #expect(agentDriver.sent == windowDriver.sent)
        #expect(agentDriver.log == windowDriver.log)
        #expect(agentDriver.sent.contains { $0.command == SymphonyIOCommand.peakHold.rawValue })
        // Loop Sync (one unit): the window's rule, applied the same way.
        #expect(agent.loopSyncVisible == window.loopSyncVisible)
        #expect(windowDriver.loopSyncWrites == [LoopSyncSettings()])
        #expect(agentDriver.loopSyncWrites == windowDriver.loopSyncWrites)
    }

    @Test("the agent may mute, never unmutes (unit or Mac), never raises a level and never writes the Mac volume")
    func neverLouderNeverUnmuteNoMacVolume() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        // The unit: speakers at -40 dB and unmuted, headphones at -40 and muted.
        driver.seedRead(command: 0x25, reply: [2])
        driver.seedRead(command: 0x26, reply: [40])
        driver.seedRead(command: 0x23, value: 0, reply: [40])
        driver.seedRead(command: 0x23, value: 1, reply: [40])
        driver.seedRead(command: 0x27, reply: [0])
        driver.seedRead(command: 0x24, value: 0, reply: [1])
        driver.seedRead(command: 0x24, value: 1, reply: [1])
        // Saved: everything louder, speakers muted, headphones unmuted.
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        for output in MonitorLevelsAtConnect.Output.allCases { seed.recordSavedMonitorLevel(output, attenuation: 10) }
        seed.recordSavedMonitorMute(.speakers, muted: true)
        seed.recordSavedMonitorMute(.headphone1, muted: false)
        seed.recordSavedMonitorMute(.headphone2, muted: false)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        driver.simulateLinkRecovery()
        #expect(await until { agent.history.contains(.recovery) && agent.phase == .ownerIdle })
        let levels = driver.sent.filter { $0.command == 0x26 || $0.command == 0x23 }
        #expect(levels.allSatisfy { ($0.payload.first ?? 0) >= 40 }, "\(levels)")
        let mutes = driver.sent.filter { $0.command == 0x27 || $0.command == 0x24 }
        #expect(mutes.allSatisfy { $0.payload.first == 1 }, "never unmuted: \(mutes)")
        #expect(mutes.contains { $0.command == 0x27 }, "the speakers were muted, as saved")
        // The Mac's mute: muted only, as the window writes it (macOS then
        // keeps "muted" across a replug); the Mac volume never.
        #expect(counter.states.allSatisfy { $0.macMuteWrites.allSatisfy { $0 } })
        #expect(counter.states.contains { $0.macMuteWrites.contains(true) }, "the saved mute reached the driver's mute")
        #expect(counter.states.allSatisfy { $0.macVolumeWrites == 0 })
        await stop(run)
    }

    // MARK: Window gaps

    /// Over ThunderBridge the optical format is the driver's Core Audio
    /// DataSource control, which the fake driver cannot take, so the launch
    /// runs on a simulated device that records the property.
    @Test("window launch: the remembered optical format is written, as at a reconnect")
    func windowLaunchWritesDigitalSettings() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (state, _) = windowState(FakeThunderboltDriver())
        let device = SimulatedDevice.symphonyIO32ch()
        state.device = device
        state.primaryBoardType = .optical
        let card = state.cardLayout.card(atSlot: 0)
        try #require(card.hasOpticalPorts)
        let selector: AudioPropertySelector = card.opticalFormatUsesInput ? .opticalInFormat : .opticalOutFormat
        let address = PropertyAddress(selector: selector, element: 0)
        device.setPropertyDirect(address, value: .uint32(0))
        state.rememberDigitalSetting(selector, slot: 0, value: 1)
        try #require(state.rememberedDigitalSettings.writes(layout: state.cardLayout).count == 1)
        await state.restoreSavedStateAtLaunch()
        #expect(try await device.getProperty(address).asUInt32 == 1)
    }

    @Test("window link recovery: the saved device settings are written again")
    func windowRecoveryRewritesDeviceSettings() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let (state, tb) = windowState(driver)
        tb.settingsStore.record(.uint32(1), for: PropertyAddress(selector: .peakHoldMode))
        await state.restoreAfterLinkRecovery(tb)
        #expect(driver.sent.contains { $0.command == SymphonyIOCommand.peakHold.rawValue })
    }

    // MARK: ADOPT

    @Test("both mixers held, stamped by the last owner for this driver state: adopt, nothing written")
    func heldAdopts() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        driver.claimAppState()
        try stampAsLastOwner(url, driver)
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.adopt))
        #expect(!agent.history.contains(.fresh))
        #expect(driver.sent.isEmpty)
        #expect(driver.mixerFeeds == [0: 0, 1: 0])
        await stop(run)
    }

    @Test("both mixers held, no stamp: RECOVERY (input side and settings), never outputs or mixers")
    func heldWithoutStampRecovers() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        driver.claimAppState()
        let logMark = driver.log.count
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && agent.history.contains(.recovery) })
        #expect(!agent.history.contains(.adopt) && !agent.history.contains(.fresh))
        #expect(driver.sent.contains { $0.command == SymphonyIOCommand.audioRouting.rawValue })
        #expect(cardWrites(driver.log[logMark...]) == 0)
        await stop(run)
    }

    @Test("one mixer held, no stamp: FRESH")
    func oneHeldAdopts() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        try driver.sendVendorCommand(command: 0xB3, value: 2 << 16, payload: Data([0]), port: 0)
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.fresh) && !agent.history.contains(.adopt))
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

    @Test("a route refused during a recovery is tried again: with Maestro closed nothing else would open its strip")
    func recoveryRetriesARefusedInputRoute() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        driver.linkUp = false
        #expect(await until { agent.phase == .unitOff })
        let mark = driver.sent.count
        let refusals = Mutex(0)
        driver.shouldFail = { command in
            guard command.command == SymphonyIOCommand.audioRouting.rawValue else { return false }
            return refusals.withLock { $0 += 1; return $0 <= 3 }
        }
        driver.simulateLinkRecovery()
        driver.linkUp = true
        #expect(await until { agent.phase == .ownerIdle && agent.history.contains(.recovery) })
        let routes = driver.sent[mark...].filter { $0.command == SymphonyIOCommand.audioRouting.rawValue }
        #expect(refusals.withLock { $0 } > 3 && !routes.isEmpty, "the refused routes were not sent again")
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
        try stampAsLastOwner(url, driver)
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

    /// p150 finding 5.
    @Test("connection errors in a row: the pause doubles to the cap; an evaluated connection starts it again")
    func backoffDoublesAndResets() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let known = AgentTestFlag()
        let agent = makeAgent(driver, lock: url, knownIdentity: { known.value ? 0xF2C0_7001 : nil },
                              backoffCap: .milliseconds(120))
        let run = Task { await agent.run() }
        // Identity unreadable: each connection fails evaluation.
        #expect(await until { agent.backoffs.count >= 6 })
        #expect(Array(agent.backoffs.prefix(6)) == [.milliseconds(15), .milliseconds(30), .milliseconds(60),
                                                   .milliseconds(120), .milliseconds(120), .milliseconds(120)])
        known.set()
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        let before = agent.backoffs.count
        // The connection that was evaluated reset the count: the next
        // error pauses for the first step again.
        driver.linkReported = false
        #expect(await until { agent.backoffs.count > before })
        #expect(agent.backoffs[before] == .milliseconds(15))
        driver.linkReported = true
        await stop(run)
    }

    @Test("the production pauses: 2 s doubling to 60 s")
    func productionBackoff() {
        let env = RestoreAgent.Environment()
        #expect(env.backoff == .seconds(2))
        #expect(env.backoffCap == .seconds(60))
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

    // MARK: Two units (issue 70)

    private let unitBIdentity: UInt64 = 0xF2C0_7002
    private let layoutB = CardLayout(slot1: .analogADDA16, slot2: .none)

    private func unitBState(generation: UInt32 = 1, valid: [UInt8] = [1, 1]) -> UnitBState {
        UnitBState(present: true, boardType: [IOCardType.analogADDA16.rawValue, IOCardType.none.rawValue],
                   boardValid: valid, prefix: 0x42, clockSource: 1, setupFlags: 1, txErrors: 0,
                   generation: generation)
    }

    /// A driver running two units at 64 channels. Loop Sync is readable and
    /// differs from the saved choice, so a Loop Sync restore would write.
    private func twoUnitDriver(generation: UInt32 = 1) -> FakeThunderboltDriver {
        let driver = FakeThunderboltDriver()
        driver.portSelectionOverride = PortSelection.ports1And2.rawValue
        driver.unitB = unitBState(generation: generation)
        driver.port2 = SecondPortState(portCount: 2, flags: 0x0F)
        driver.loopSyncSettings = LoopSyncSettings(enabled: true, master: .a)
        return driver
    }

    /// Unit B answers its unique-ID read (0xC0 on port 2) with `id`.
    private func seedUnitBIdentity(_ driver: FakeThunderboltDriver, _ id: UInt64) {
        driver.seedRead(command: SymphonyIdentityReader.command, port: ThunderboltUnitBConnection.port,
                        reply: (0..<8).map { UInt8(truncatingIfNeeded: id >> (56 - 8 * $0)) })
    }

    /// Unit A's cards read now; unit B found and identified by the agent.
    private func configureUnitAOnly() -> @MainActor (AppState) -> Void {
        { state in
            state.servingDextBuild = .build(140)
            state.primaryBoardSource = .detected
            state.secondaryBoardSource = .detected
        }
    }

    /// What the window saved and restored for this pair of units (unit A
    /// `identity` on port 1, unit B `unitB` on port 2): Mixer 1 on unit A's
    /// Line 1/2, a Loop Sync choice, and the pair recorded as the window
    /// records it after a two-unit replay (unless `recordPair` is false).
    private func saveTwoUnitState(unitB: UInt64, recordPair: Bool = true) {
        UserDefaults.standard.removeObject(forKey: "mixerWideState.migratedTo")
        UserDefaults.standard.set(true, forKey: ThunderboltInputRoutingMigration.doneKey)
        LoopSyncSettings(enabled: false, master: .a).save(in: .standard)
        let state = AppState()
        let driver = twoUnitDriver()
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, driver: driver)
        state.device = tb
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.isHardwareInitialized = true
        state.servingDextBuild = .build(140)
        state.unitAIdentity = identity
        state.unitAIdentityState = .known(identity)
        state.primaryBoardType = layout.slot1
        state.secondaryBoardType = layout.slot2
        state.primaryBoardSource = .detected
        state.secondaryBoardSource = .detected
        state.unitB = driver.unitB?.info
        state.unitBDevice = tb.makeUnitBConnection()
        state.unitBOwner = ObjectIdentifier(tb)
        state.portSelection.deviceReported(dataSourceID: PortSelection.ports1And2.rawValue, state: nil)
        state.unitBIdentity = unitB
        state.unitBIdentityState = .known(unitB)
        #expect(state.unitBOnCard)
        state.peripheralRoutingCache(direction: "output").save([16: Set([0])])
        if recordPair {
            TwoUnitPairRecord.record(a: identity, b: unitB, productID: tb.identifier.productID, in: .standard)
        }
    }

    /// Nothing at all reached the units or the card: no card write, no unit
    /// write, no Loop Sync, no monitor device.
    private func nothingWritten(_ driver: FakeThunderboltDriver, _ item: String = "") {
        #expect(cardWrites(driver.log[...]) == 0, "\(item)")
        #expect(driver.sent.filter { $0.command != SymphonyIdentityReader.command }.isEmpty, "\(item)")
        #expect(driver.loopSyncWrites.isEmpty, "\(item)")
        #expect(driver.monitorDeviceCalls.isEmpty, "\(item)")
    }

    @Test("two units at 64 channels, the pair the window last set up: FRESH restores both units, the card's 64 routes and both mixers")
    func twoUnitsMatchedRestoreBoth() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, configure: configureUnitAOnly())
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.fresh))
        #expect(!agent.history.contains(.failSafe))
        let state = try #require(counter.states.last)
        #expect(state.usesTwoUnitReplay)
        #expect(state.unitBIdentity == unitBIdentity)
        #expect(!state.twoUnitReplayNeeded)
        #expect(driver.routes.count == 64)
        #expect(driver.mixerFeeds == [0: 0, 1: 0])
        let needed = CardWriteLogChecker.required(layout: layout, second: layoutB,
                                                  routes: state.thunderboltCaptureRoutes(unit: .a),
                                                  secondRoutes: state.thunderboltCaptureRoutes(unit: .b))
        #expect(CardWriteLogChecker.violations(driver.log, required: needed) == [])
        // Unit B's own input table was written (port 2), and Loop Sync
        // restored once the units were admitted.
        #expect(driver.sent.contains { $0.command == 0x31 && $0.port == ThunderboltUnitBConnection.port })
        #expect(driver.loopSyncWrites == [LoopSyncSettings(enabled: false, master: .a)])
        // Idle: nothing more is written.
        let mark = driver.sent.count
        try await Task.sleep(for: .milliseconds(150))
        #expect(driver.sent.count == mark)
        await stop(run)
    }

    @Test("two units: unit B's identity unread, a slot unread, another unit B, unit B changing between looks, ports swapped, another unit A, or no pair recorded: nothing written, not even Loop Sync or the monitor device")
    func twoUnitsMismatchWritesNothing() async throws {
        enum Case: CaseIterable { case identityUnread, slotUnread, otherUnitB, unstable, swapped, otherUnitA, noPairRecorded }
        for item in Case.allCases {
            let restore = restoringDefaults()
            defer { restore() }
            let url = try scratchLock()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            switch item {
            case .swapped:
                // The window set up B on port 1 and A on port 2; now A is on 1.
                saveTwoUnitState(unitB: unitBIdentity, recordPair: false)
                TwoUnitPairRecord.record(a: unitBIdentity, b: identity,
                                         productID: SimulatedDevice.symphonyIO32ch().identifier.productID, in: .standard)
            case .otherUnitA:
                saveTwoUnitState(unitB: unitBIdentity, recordPair: false)
                TwoUnitPairRecord.record(a: 0xF2C0_7055, b: unitBIdentity,
                                         productID: SimulatedDevice.symphonyIO32ch().identifier.productID, in: .standard)
            case .noPairRecorded:
                saveTwoUnitState(unitB: unitBIdentity, recordPair: false)
            default:
                saveTwoUnitState(unitB: unitBIdentity)
            }
            let driver = twoUnitDriver()
            switch item {
            case .identityUnread: driver.refuseRead(command: SymphonyIdentityReader.command, port: ThunderboltUnitBConnection.port)
            case .slotUnread: driver.unitB = unitBState(valid: [1, 0]); seedUnitBIdentity(driver, unitBIdentity)
            case .otherUnitB: seedUnitBIdentity(driver, 0xF2C0_7099)
            default: seedUnitBIdentity(driver, unitBIdentity)
            }
            // Unit B set up again by the driver every few ms: never the same twice.
            let churn = Task.detached {
                var generation: UInt32 = 1
                while !Task.isCancelled, item == .unstable {
                    generation += 1
                    driver.unitB = UnitBState(present: true, boardType: [IOCardType.analogADDA16.rawValue, IOCardType.none.rawValue],
                                              boardValid: [1, 1], prefix: 0x42, clockSource: 1, setupFlags: 1,
                                              txErrors: 0, generation: generation)
                    try? await Task.sleep(for: .milliseconds(3))
                }
            }
            let agent = makeAgent(driver, lock: url, configure: configureUnitAOnly())
            let run = Task { await agent.run() }
            #expect(await until { agent.phase == .failSafe }, "\(item)")
            try await Task.sleep(for: .milliseconds(150))
            churn.cancel()
            nothingWritten(driver, "\(item)")
            #expect(!agent.history.contains(.fresh), "\(item)")
            #expect(!agent.history.contains(.recovery), "\(item)")
            await stop(run)
        }
    }

    @Test("two units: unit B set up after the agent stood down is looked at again and restored")
    func twoUnitsLateUnitB() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        driver.unitB = UnitBState(present: false, boardType: [0, 0], boardValid: [0, 0], prefix: 0,
                                  clockSource: 0, setupFlags: 0, txErrors: 0, generation: 1)
        seedUnitBIdentity(driver, unitBIdentity)
        let agent = makeAgent(driver, lock: url, configure: configureUnitAOnly())
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .failSafe })
        nothingWritten(driver)
        driver.unitB = unitBState(generation: 2)
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.fresh))
        #expect(driver.routes.count == 64)
        await stop(run)
    }

    /// Restored and idle, then `change` happens to unit B. Returns the
    /// driver and what was sent from the change on.
    private func afterRestoreUnitB(_ change: @escaping (FakeThunderboltDriver) -> Void) async throws
        -> (agent: RestoreAgent, driver: FakeThunderboltDriver, run: Task<Void, Never>, mark: Int, logMark: Int) {
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        let url = try scratchLock()
        let agent = makeAgent(driver, lock: url, configure: configureUnitAOnly())
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        let mark = driver.sent.count
        let logMark = driver.log.count
        change(driver)
        return (agent, driver, run, mark, logMark)
    }

    @Test("two units restored and idle: unit B switched off and on puts back unit B's routing and settings only; unit A and the card are not written")
    func twoUnitsUnitBPowerCycle() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (agent, driver, run, mark, logMark) = try await afterRestoreUnitB { $0.unitB = self.unitBState(generation: 3) }
        #expect(await until { agent.history.contains(.recovery) })
        #expect(await until { agent.phase == .ownerIdle })
        let sent = driver.sent[mark...]
        #expect(sent.contains { $0.command == 0x31 && $0.port == ThunderboltUnitBConnection.port }, "unit B's input table written again")
        #expect(sent.allSatisfy { $0.port == ThunderboltUnitBConnection.port || $0.command == SymphonyIdentityReader.command },
                "nothing to unit A or the card: \(sent.filter { $0.port != ThunderboltUnitBConnection.port })")
        #expect(cardWrites(driver.log[logMark...]) == 0)
        let after = driver.sent.count
        try await Task.sleep(for: .milliseconds(150))
        #expect(driver.sent.count == after)
        await stop(run)
    }

    @Test("two units restored and idle: unit A's link recovery puts back both units' input routing and settings, never the card's routes or mixers")
    func twoUnitsUnitARecovery() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (agent, driver, run, mark, logMark) = try await afterRestoreUnitB { driver in
            driver.simulateLinkRecovery()
            driver.unitB = self.unitBState(generation: 2)   // the driver set unit B up again too
        }
        #expect(await until { agent.history.contains(.recovery) })
        #expect(await until { agent.phase == .ownerIdle })
        let sent = driver.sent[mark...]
        #expect(sent.contains { $0.command == 0x31 && $0.port == ThunderboltUnitBConnection.port })
        #expect(sent.contains { $0.command == 0x31 && $0.port != ThunderboltUnitBConnection.port })
        #expect(cardWrites(driver.log[logMark...]) == 0, "\(driver.log[logMark...].filter { if case .driverState = $0 { false } else { true } })")
        await stop(run)
    }

    @Test("two units restored and idle: unit B replaced by another unit with the same cards: its ID is read again and nothing is written")
    func twoUnitsUnitBReplaced() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let (agent, driver, run, mark, logMark) = try await afterRestoreUnitB { driver in
            self.seedUnitBIdentity(driver, 0xF2C0_7099)
            driver.unitB = self.unitBState(generation: 5)
        }
        let monitorMark = driver.monitorDeviceCalls.count
        #expect(await until { agent.phase == .failSafe })
        try await Task.sleep(for: .milliseconds(100))
        // Only its new ID (a read) tells it apart: same cards, same port.
        #expect(driver.sent[mark...].isEmpty)
        #expect(driver.monitorDeviceCalls.count == monitorMark, "no monitor-device choice for the other unit")
        #expect(driver.loopSyncWrites.count == 1, "only the first restore's Loop Sync")
        #expect(cardWrites(driver.log[logMark...]) == 0)
        await stop(run)
    }

    @Test("two units: a yield during the two-unit replay stops it at the next write, both units are unlocked, then nothing")
    func twoUnitsYieldStopsReplay() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blockOnce = AgentTestFlag()
        // The first unit table write (0x31) of the two-unit replay blocks.
        driver.beforeCommand = { command in
            guard command.command == 0x31, blockOnce.take() else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        let agent = makeAgent(driver, lock: url, finishLimit: .milliseconds(30), configure: configureUnitAOnly())
        let run = Task { await agent.run() }
        let blocked = await Task.detached { agentTestWait(entered) }.value
        #expect(blocked)
        #expect(agent.phase == .fresh)
        agent.requestYield()
        let atYield = driver.sent.count
        // Let go (after the 30 ms finish limit): while the stopped replay
        // finishes, only its unlock is admitted; any other write is refused.
        try await Task.sleep(for: .milliseconds(100))
        #expect(throws: DeviceConnectionError.self) {
            try driver.sendVendorCommand(command: 0x2A, value: 0, payload: Data([1]), port: 0)
        }
        release.signal()
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        let after = driver.sent[atYield...]
        // The blocked write, then only the unlocks (0xDD), never another setting.
        #expect(after.filter { $0.command != 0xDD }.count <= 1, "\(after.map(\.command))")
        #expect(after.contains { $0.command == 0xDD }, "the units were unlocked")
        #expect(!driver.isConnected)
        await stop(run)
    }

    @Test("two units, adopted after the app: nothing written; unit B switched off and on later is put back")
    func twoUnitsAdoptThenUnitBPowerCycle() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        // A driver that does not report its mixer state: ADOPT.
        driver.reportsMixerInstance = false
        let agent = makeAgent(driver, lock: url, configure: configureUnitAOnly())
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.adopt))
        nothingWritten(driver)
        let mark = driver.sent.count
        driver.unitB = unitBState(generation: 4)
        #expect(await until { agent.history.contains(.recovery) })
        #expect(await until { agent.phase == .ownerIdle })
        #expect(driver.sent[mark...].contains { $0.command == 0x31 && $0.port == ThunderboltUnitBConnection.port })
        await stop(run)
    }

    @Test("the window records the pair it restored at 64 channels; the agent never does")
    func windowRecordsPair() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let product = SimulatedDevice.symphonyIO32ch().identifier.productID
        UserDefaults.standard.removeObject(forKey: TwoUnitPairRecord.key(productID: product))
        saveTwoUnitState(unitB: unitBIdentity, recordPair: false)
        #expect(TwoUnitPairRecord.recorded(productID: product, in: .standard) == nil)
        // The window's two-unit replay records it.
        let state = AppState()
        state.cardMixerCommandGap = .zero
        state.cardMixerEditQuietWindow = .zero
        let driver = twoUnitDriver()
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, driver: driver)
        state.device = tb
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.isHardwareInitialized = true
        state.servingDextBuild = .build(140)
        state.unitAIdentity = identity
        state.primaryBoardType = layout.slot1
        state.secondaryBoardType = layout.slot2
        state.primaryBoardSource = .detected
        state.secondaryBoardSource = .detected
        state.unitB = driver.unitB?.info
        state.unitBDevice = tb.makeUnitBConnection()
        state.unitBOwner = ObjectIdentifier(tb)
        state.portSelection.deviceReported(dataSourceID: PortSelection.ports1And2.rawValue, state: nil)
        state.unitBIdentity = unitBIdentity
        state.twoUnitReplayNeeded = true
        await state.replayUnitBSettings()
        #expect(!state.twoUnitReplayNeeded)
        #expect(TwoUnitPairRecord.matches(a: identity, b: unitBIdentity, productID: product, in: .standard))
    }

    /// A restore agent's state, made directly (no running agent, whose stop
    /// would retire the gate), with both units confirmed and admitted at 64
    /// channels as the agent's FRESH restore admits them.
    private func admittedHeadlessState(_ driver: FakeThunderboltDriver) async -> (AppState, ThunderboltDeviceConnection) {
        let state = AppState()
        state.headlessRestore = true
        state.cardMixerCommandGap = .zero
        state.cardMixerEditQuietWindow = .zero
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, driver: driver)
        driver.connect(audioDeviceID: 0)
        state.device = tb
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.isHardwareInitialized = true
        state.servingDextBuild = .build(140)
        state.unitAIdentity = identity
        state.unitAIdentityState = .known(identity)
        state.primaryBoardType = layout.slot1
        state.secondaryBoardType = layout.slot2
        state.primaryBoardSource = .detected
        state.secondaryBoardSource = .detected
        await state.refreshThunderboltChannelOrder(tb)
        await state.headlessConfirmTwoUnits(tb, wait: .milliseconds(300), looks: 2, spacing: .milliseconds(10))
        #expect(state.headlessFailSafeReason(tb) == nil)
        await state.headlessAdmitTwoUnits(tb)
        #expect(state.headlessTwoUnitWritesAllowed)
        // What the admission itself started (Loop Sync, the monitor device).
        try? await Task.sleep(for: .milliseconds(100))
        return (state, tb)
    }

    @Test("two units admitted, then 32 channels, another unit B and 64 again: the admission ends at the change; no card-input replay at 32, no Loop Sync or monitor device for the other unit")
    func twoUnitsAdmissionEndsOnPortsChange() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        let (state, tb) = await admittedHeadlessState(driver)
        let logMark = driver.log.count
        let sentMark = driver.sent.count
        let loopMark = driver.loopSyncWrites.count
        let monitorMark = driver.monitorDeviceCalls.count
        // 32 channels: unit B goes.
        driver.portSelectionOverride = PortSelection.port1.rawValue
        driver.unitB = UnitBState(present: false, boardType: [0, 0], boardValid: [0, 0], prefix: 0,
                                  clockSource: 0, setupFlags: 0, txErrors: 0, generation: 1)
        state.applyPortSelection(id: tb.portSelectionID())
        #expect(!state.headlessTwoUnitWritesAllowed)
        #expect(state.headlessTwoUnits == nil)
        // The 64 -> 32 card-input replay runs 100 ms after the change.
        try await Task.sleep(for: .milliseconds(250))
        #expect(cardWrites(driver.log[logMark...]) == 0, "no card-input replay at 32")
        #expect(driver.sent.count == sentMark)
        // Another unit B with the same cards, then 64 channels again.
        seedUnitBIdentity(driver, 0xF2C0_7099)
        driver.unitB = unitBState(generation: 7)
        driver.portSelectionOverride = PortSelection.ports1And2.rawValue
        state.applyPortSelection(id: tb.portSelectionID())
        state.refreshSecondPortState()
        try await Task.sleep(for: .milliseconds(200))
        #expect(state.unitB != nil, "unit B followed")
        #expect(!state.headlessTwoUnitWritesAllowed)
        #expect(driver.loopSyncWrites.count == loopMark, "no Loop Sync for the other unit")
        #expect(driver.monitorDeviceCalls.count == monitorMark, "no monitor device for the other unit")
        #expect(cardWrites(driver.log[logMark...]) == 0)
        #expect(driver.sent.count == sentMark)
    }

    @Test("two units admitted, then the driver sets unit B up again with the same cards: the admission ends and the monitor device is not chosen again")
    func twoUnitsAdmissionEndsOnUnitBGeneration() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        let (state, _) = await admittedHeadlessState(driver)
        let monitorMark = driver.monitorDeviceCalls.count
        let loopMark = driver.loopSyncWrites.count
        driver.unitB = unitBState(generation: 9)
        state.refreshSecondPortState()
        try await Task.sleep(for: .milliseconds(150))
        #expect(!state.headlessTwoUnitWritesAllowed)
        #expect(state.headlessTwoUnits == nil)
        #expect(driver.monitorDeviceCalls.count == monitorMark)
        #expect(driver.loopSyncWrites.count == loopMark)
    }

    @Test("two units: unit B's own saved settings (its prefix) are sent to it on port 2, from its store bound to its ID")
    func twoUnitsUnitBSavedSettingsSent() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveTwoUnitState(unitB: unitBIdentity)
        DeviceSettingsStore(defaults: .standard, productID: SimulatedDevice.symphonyIO32ch().identifier.productID,
                            unit: .b, identity: unitBIdentity, allowLegacyMigration: false)
            .record(.string("C"), for: PropertyAddress(selector: .prefix))
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, configure: configureUnitAOnly())
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.fresh))
        let prefix = ThunderboltDeviceConnection.prefixCommand
        #expect(driver.sent.contains { $0.command == prefix && $0.port == ThunderboltUnitBConnection.port && $0.payload == [0x43] },
                "\(driver.sent.filter { $0.port == ThunderboltUnitBConnection.port }.map(\.command))")
        #expect(counter.states.last?.unitBPeripheralPrefix == "C")
        await stop(run)
    }

    @Test("the window's two-unit replay for a unit B generation the driver has left sends nothing")
    func replayPinnedToUnitBGeneration() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        saveTwoUnitState(unitB: unitBIdentity)
        let state = AppState()
        state.cardMixerCommandGap = .zero
        state.cardMixerEditQuietWindow = .zero
        let driver = twoUnitDriver(generation: 2)
        let tb = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                             audioDeviceID: 0, driver: driver)
        driver.connect(audioDeviceID: 0)
        state.device = tb
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.isHardwareInitialized = true
        state.servingDextBuild = .build(140)
        state.unitAIdentity = identity
        state.primaryBoardType = layout.slot1
        state.secondaryBoardType = layout.slot2
        state.primaryBoardSource = .detected
        state.secondaryBoardSource = .detected
        state.unitB = driver.unitB?.info
        state.unitBDevice = tb.makeUnitBConnection()
        state.unitBOwner = ObjectIdentifier(tb)
        state.portSelection.deviceReported(dataSourceID: PortSelection.ports1And2.rawValue, state: nil)
        state.unitBIdentity = unitBIdentity
        await state.refreshThunderboltChannelOrder(tb)
        let mark = driver.sent.count
        let logMark = driver.log.count
        state.twoUnitReplayNeeded = true
        await state.replayUnitBSettings(expectedUnitBGeneration: 1)
        #expect(state.twoUnitReplayNeeded, "not run")
        #expect(driver.sent.count == mark)
        #expect(cardWrites(driver.log[logMark...]) == 0)
        // Control: the generation it is at now runs it.
        await state.replayUnitBSettings(expectedUnitBGeneration: 2)
        #expect(!state.twoUnitReplayNeeded)
        #expect(driver.sent.count > mark)
    }

    @Test("Loop Sync restored for the confirmed unit B only: a driver that has set unit B up again is not written")
    func loopSyncPinnedToUnitBGeneration() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        let (state, _) = await admittedHeadlessState(driver)
        driver.loopSyncSettings = LoopSyncSettings(enabled: true, master: .a)
        let mark = driver.loopSyncWrites.count
        driver.unitB = unitBState(generation: 5)
        await state.refreshLoopSync(restoring: true, expectedUnitBGeneration: 1)
        #expect(driver.loopSyncWrites.count == mark)
        driver.unitB = unitBState(generation: 1)
        await state.refreshLoopSync(restoring: true, expectedUnitBGeneration: 1)
        #expect(driver.loopSyncWrites.count == mark + 1, "control: the confirmed generation is written")
    }

    @Test("two units restored and idle: a unit-B-only recovery that failed is tried again")
    func twoUnitsUnitBRecoveryRetried() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let failOnce = AgentTestFlag()
        let (agent, driver, run, mark, _) = try await afterRestoreUnitB { driver in
            driver.shouldFail = { command in
                command.command == 0x31 && command.port == ThunderboltUnitBConnection.port && failOnce.take()
            }
            driver.unitB = self.unitBState(generation: 3)
        }
        #expect(await until { self.count(agent, .recovery) >= 2 })
        #expect(await until { agent.phase == .ownerIdle })
        let written = driver.sent[mark...].filter { $0.command == 0x31 && $0.port == ThunderboltUnitBConnection.port }
        #expect(!written.isEmpty, "unit B's input table written on the second try")
        let after = driver.sent.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(driver.sent.count == after, "no more tries once written")
        await stop(run)
    }

    @Test("two units: stood down with unit B absent, then looked at again when it appears: the Mac's output is switched back once, not again")
    func twoUnitsReevaluationSwitchesOutputOnce() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveTwoUnitState(unitB: unitBIdentity)
        let driver = twoUnitDriver()
        seedUnitBIdentity(driver, unitBIdentity)
        let output = FakeMacOutput()
        output.current = symphonyUID
        windowMovedOutputOnUnplug(driver, output)
        #expect(outputMarker() != nil)
        driver.unitB = UnitBState(present: false, boardType: [0, 0], boardValid: [0, 0], prefix: 0,
                                  clockSource: 0, setupFlags: 0, txErrors: 0, generation: 1)
        let present = AgentConsoleFlag(false)
        let agent = makeAgent(driver, lock: url, present: { present.value }, configure: configureUnitAOnly(),
                              output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        driver.simulateDriverRestart()
        present.value = true
        agent.noteDriverEvent()
        #expect(await until { agent.phase == .failSafe })
        #expect(await until { output.sets == [symphonyUID] })
        driver.unitB = unitBState(generation: 2)
        #expect(await until { agent.phase == .ownerIdle && agent.history.contains(.fresh) })
        try await Task.sleep(for: .milliseconds(100))
        #expect(output.sets == [symphonyUID], "once")
        await stop(run)
    }

    @Test("one unit: the plans and the single-unit steps are unchanged")
    func singleUnitPlansUnchanged() {
        #expect(HeadlessRestorePlan.fresh.steps == [.launchRestore, .volumeKeysOutput, .vbus])
        #expect(HeadlessRestorePlan.recovery.steps == [.deviceSettings, .inputRoutingOnly])
        #expect(HeadlessRestorePlan.freshTwoUnits.steps == [.launchRestore, .twoUnitReplay, .volumeKeysOutput, .vbus])
        #expect(HeadlessRestorePlan.recoveryTwoUnits.steps == [.deviceSettings, .inputRoutingOnly, .unitBSettings])
        #expect(HeadlessRestorePlan.unitBRecovery.steps == [.unitBSettings])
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
        // The app quits without a stamp, the driver's mixers never written:
        // nothing says the unit has the saved state, so FRESH.
        app = nil
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.fresh))
        #expect(!agent.history.contains(.adopt))
        #expect(app == nil)
        await stop(run)
    }

    /// p150 finding 3: the app ended the agent during a hand-over (SIGTERM or
    /// SIGKILL), so the yield's adopt marker died with it, and launchd started
    /// a new agent while the app held the unit. When the app quits, the new
    /// agent finds a driver whose flags are clear and must still adopt.
    @Test("an agent started while the app holds the unit adopts what the app stamped when it gets the lock")
    func restartedAgentAdopts() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        var app = RestoreOwnershipLock.tryAcquire(at: url)
        try #require(app != nil)
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        // The app wrote its mixers and quit cleanly (stamped).
        driver.claimAppState()
        try stampAsLastOwner(url, driver)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter)
        let run = Task { await agent.run() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(agent.phase == .waitingForLock)
        app = nil
        #expect(await until { agent.phase == .ownerIdle })
        #expect(count(agent, .adopt) == 1)
        #expect(!agent.history.contains(.fresh))
        #expect(driver.sent.isEmpty, "nothing written: \(driver.sent)")
        #expect(cardWrites(driver.log[...]) == 0)
        #expect(app == nil)
        await stop(run)
    }

    /// The lock free at start (no app): the agent's own fresh evaluation.
    @Test("an agent that finds the lock free evaluates the driver itself")
    func freeLockEvaluates() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        #expect(!agent.history.contains(.adopt))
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
        // The agent's hold-off look takes the lock for an instant: look as the app does, every few ms.
        var app = await takeLock(url)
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

    @Test("after the app restarted the driver (no stamp for the new one), the agent restores it: FRESH")
    func takeOverAfterAppAdoptsClearFlags() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        driver.claimAppState()
        try stampAsLastOwner(url, driver)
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
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        #expect(driver.sent.count > mark)
        #expect(count(agent, .adopt) == 1, "only the first look, on the stamped driver")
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
        // The yield comes during FRESH, which it would let finish: a short
        // bound makes the agent let go while the write is still blocked.
        let agent = makeAgent(driver, lock: url, finishLimit: .milliseconds(30))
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
        // The agent's hold-off look takes the lock for an instant: look as the app does, every few ms.
        let app = await takeLock(url)
        #expect(app != nil)
        withExtendedLifetime(app) {}
        await stop(run)
    }

    // MARK: Levels changed while Maestro is closed

    /// The unit's speakers and headphones at `attenuation`, unmuted.
    private func seedUnitLevels(_ driver: FakeThunderboltDriver, _ attenuation: UInt8, headphones: UInt8? = nil) {
        driver.seedRead(command: 0x25, reply: [2])
        driver.seedRead(command: 0x26, reply: [attenuation])
        driver.seedRead(command: 0x23, value: 0, reply: [headphones ?? attenuation])
        driver.seedRead(command: 0x23, value: 1, reply: [headphones ?? attenuation])
        driver.seedRead(command: 0x27, reply: [0])
        driver.seedRead(command: 0x24, value: 0, reply: [0])
        driver.seedRead(command: 0x24, value: 1, reply: [0])
    }

    private func levelWrites(_ driver: FakeThunderboltDriver) -> [FakeThunderboltDriver.Command] {
        driver.sent.filter { $0.command == 0x26 || $0.command == 0x23 }
    }

    /// A window launch on its own driver that reads the unit at `unit` dB
    /// attenuation, with the saved values in `store` (the shared defaults).
    private func windowLaunchLevelWrites(store: DeviceSettingsStore, unit: UInt8,
                                         headphones: UInt8? = nil) async -> [FakeThunderboltDriver.Command] {
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        seedUnitLevels(driver, unit, headphones: headphones)
        let (window, tb) = windowState(driver, store: store)
        await window.applyMonitorLevelsAtConnect(tb)
        return levelWrites(driver)
    }

    @Test("a level raised with the keys while the agent owns (after FRESH) is saved; the window's launch then moves nothing")
    func raisedAfterFreshIsSaved() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 20)
        let driver = FakeThunderboltDriver()
        seedUnitLevels(driver, 20)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        let state = try #require(counter.states.last)
        #expect(await until { state.headlessRecordsMonitorChanges })
        // The keys turn the speakers up to -16 dB: the driver's control moves.
        seedUnitLevels(driver, 16, headphones: 20)
        state.adoptObservedThunderboltMacVolume(-16)
        #expect(seed.savedMonitorLevel(.speakers) == 16)
        await stop(run)
        // Maestro opens: saved == unit, nothing is turned down.
        #expect(await windowLaunchLevelWrites(store: store, unit: 16, headphones: 20).isEmpty)
        #expect(seed.savedMonitorLevel(.speakers) == 16)
    }

    /// Daniel's case (2026-12-12 19:50): the agent adopted after the app
    /// quit (nothing written), the level was turned up, Maestro opened and
    /// turned it back down to the stale saved level.
    @Test("after ADOPT: a level raised is saved, so the window's launch moves nothing; still nothing written by the adopt")
    func raisedAfterAdoptIsSaved() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 32)
        seed.recordSavedMonitorMute(.speakers, muted: false)
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        driver.claimAppState()
        seedUnitLevels(driver, 20)
        // The window settled the levels on this driver state and quit cleanly.
        store.recordLevelsSettled(.init(nonce: 0x1000, recoveryCount: 0))
        try stampAsLastOwner(url, driver)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .adopt) == 1 })
        let state = try #require(counter.states.last)
        #expect(await until { state.headlessRecordsMonitorChanges })
        #expect(driver.sent.isEmpty, "adopt writes nothing to the unit: \(driver.sent)")
        seedUnitLevels(driver, 16, headphones: 20)
        state.adoptObservedThunderboltMacVolume(-16)
        #expect(seed.savedMonitorLevel(.speakers) == 16)
        // A mute with the keys is saved too, and so is the unmute after it
        // (a save, not a write).
        state.adoptObservedMacMute(true)
        #expect(seed.savedMonitorMute(.speakers) == true)
        state.adoptObservedMacMute(false)
        #expect(seed.savedMonitorMute(.speakers) == false)
        #expect(driver.sent.isEmpty)
        await stop(run)
        #expect(await windowLaunchLevelWrites(store: store, unit: 16).isEmpty)
    }

    @Test("power cycle while the agent owns: the boot level is never saved; RECOVERY restores the saved level, which stays")
    func powerCycleBootLevelNotSaved() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        for output in MonitorLevelsAtConnect.Output.allCases { seed.recordSavedMonitorLevel(output, attenuation: 32) }
        let driver = FakeThunderboltDriver()
        seedUnitLevels(driver, 32)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        let state = try #require(counter.states.last)
        #expect(await until { state.headlessRecordsMonitorChanges })
        // The unit power-cycles and boots at -20 dB; the driver shows that
        // on its control before the agent's next look at the link state.
        seedUnitLevels(driver, 20)
        let mark = driver.sent.count
        driver.simulateLinkRecovery()
        state.adoptObservedThunderboltMacVolume(-20)
        #expect(seed.savedMonitorLevel(.speakers) == 32, "the boot level is not the user's")
        #expect(await until { agent.history.contains(.recovery) && agent.phase == .ownerIdle })
        let restored = driver.sent[mark...].filter { $0.command == 0x26 }
        #expect(restored.contains { $0.payload == [32] }, "RECOVERY set the saved level: \(restored)")
        #expect(seed.savedMonitorLevel(.speakers) == 32)
        #expect(await until { state.headlessRecordsMonitorChanges }, "recording resumes after the restore")
        await stop(run)
    }

    @Test("unit off, during a yield, or without the lock: nothing is saved")
    func notSavedWhenOffOrNotOwner() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 30)
        seed.recordSavedMonitorMute(.speakers, muted: false)
        let driver = FakeThunderboltDriver()
        seedUnitLevels(driver, 30)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        let state = try #require(counter.states.last)
        #expect(await until { state.headlessRecordsMonitorChanges })
        // Link down (unit off): not saved, even before the agent notices.
        driver.linkUp = false
        state.adoptObservedThunderboltMacVolume(-10)
        state.adoptObservedMacMute(true)
        #expect(seed.savedMonitorLevel(.speakers) == 30)
        #expect(seed.savedMonitorMute(.speakers) == false)
        driver.linkUp = true
        #expect(await until { agent.phase == .ownerIdle && state.headlessRecordsMonitorChanges })
        // The app asks for the unit: recording stops at the request.
        agent.requestYield()
        #expect(!state.headlessRecordsMonitorChanges)
        state.adoptObservedThunderboltMacVolume(-12)
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        state.adoptObservedThunderboltMacVolume(-14)
        state.adoptObservedMacMute(true)
        #expect(seed.savedMonitorLevel(.speakers) == 30)
        #expect(seed.savedMonitorMute(.speakers) == false)
        // The restores never wrote an unmute.
        #expect(!driver.sent.contains { ($0.command == 0x27 || $0.command == 0x24) && $0.payload.first == 0 })
        await stop(run)
    }

    /// 2026-12-12 19:53: `killall coreaudiod` while the agent was owner; the
    /// device came back with a new AudioDeviceID and the agent kept the old one.
    @Test("Core Audio restarts while owner: the connection is made again, adopted with nothing written, and key changes are saved on the new one")
    func coreAudioRestartReadopts() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 30)
        let driver = FakeThunderboltDriver()
        seedUnitLevels(driver, 30, headphones: 30)
        let counter = Counter()
        let stale = AgentStaleStates()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store,
                              audioDeviceCurrent: { !stale.contains($0) })
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        let before = try #require(counter.states.last)
        #expect(await until { before.headlessRecordsMonitorChanges })
        let connects = counter.connects
        let mark = driver.sent.count
        // coreaudiod restarts: the connection's device ID names nothing now.
        stale.add(before)
        #expect(await until { counter.connects > connects && agent.phase == .ownerIdle && count(agent, .adopt) == 1 })
        #expect(!before.headlessRecordsMonitorChanges, "tracking on the old ID stopped")
        let after = try #require(counter.states.last)
        #expect(after !== before)
        #expect(await until { after.headlessRecordsMonitorChanges }, "tracking resumed on the new connection")
        #expect(count(agent, .fresh) == 1, "the same driver instance is never restored again")
        #expect(driver.sent.count == mark, "nothing sent to the unit: \(driver.sent[mark...])")
        // A later key change is saved through the new connection; one seen
        // on the old state is not.
        before.adoptObservedThunderboltMacVolume(-10)
        #expect(seed.savedMonitorLevel(.speakers) == 30)
        seedUnitLevels(driver, 18, headphones: 30)
        after.adoptObservedThunderboltMacVolume(-18)
        #expect(seed.savedMonitorLevel(.speakers) == 18)
        await stop(run)
    }

    // MARK: Launch keeps a level changed while nobody watched (same driver, no power cycle)

    /// A window launch on `driver` (its link state as it is now) with the
    /// saved values in `store`; the level writes it made.
    private func windowLaunch(_ driver: FakeThunderboltDriver, store: DeviceSettingsStore) async -> [FakeThunderboltDriver.Command] {
        let mark = driver.sent.count
        let (window, tb) = windowState(driver, store: store)
        await window.applyMonitorLevelsAtConnect(tb)
        return driver.sent[mark...].filter { $0.command == 0x26 || $0.command == 0x23 || $0.command == 0x27 || $0.command == 0x24 }
    }

    @Test("same driver, no power cycle: a level changed while nobody owned the unit is kept and saved, nothing written")
    func gapChangeKeptOnSameDriver() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 32)
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        seedUnitLevels(driver, 32, headphones: 30)
        // A window settles the levels and quits.
        _ = await windowLaunch(driver, store: store)
        #expect(store.levelsSettledAt != nil)
        // Nobody owns the unit: the knob turns the speakers up to -16 and
        // mutes them; nobody sees it.
        seedUnitLevels(driver, 16, headphones: 30)
        driver.seedRead(command: 0x27, reply: [1])
        let writes = await windowLaunch(driver, store: store)
        #expect(writes.isEmpty, "nothing written: \(writes)")
        #expect(seed.savedMonitorLevel(.speakers) == 16)
        #expect(seed.savedMonitorMute(.speakers) == true)
        // Unmuted again in the next gap: kept as well (a save, not a write).
        driver.seedRead(command: 0x27, reply: [0])
        #expect(await windowLaunch(driver, store: store).isEmpty)
        #expect(seed.savedMonitorMute(.speakers) == false)
    }

    @Test("the unit power-cycled since (recovery count changed): it boots at -20, the saved -32 is written")
    func powerCycledSinceUsesQuieterOf() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 32)
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        seedUnitLevels(driver, 32, headphones: 30)
        _ = await windowLaunch(driver, store: store)
        driver.simulateLinkRecovery()
        seedUnitLevels(driver, 20, headphones: 30)
        let writes = await windowLaunch(driver, store: store)
        #expect(writes.contains { $0.command == 0x26 && $0.payload == [32] }, "\(writes)")
        #expect(seed.savedMonitorLevel(.speakers) == 32)
    }

    @Test("a new driver instance (new nonce): quieter of saved and unit, as before")
    func newDriverUsesQuieterOf() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 32)
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        seedUnitLevels(driver, 32, headphones: 30)
        _ = await windowLaunch(driver, store: store)
        driver.simulateDriverRestart()
        seedUnitLevels(driver, 16, headphones: 30)
        let writes = await windowLaunch(driver, store: store)
        #expect(writes.contains { $0.command == 0x26 && $0.payload == [32] }, "\(writes)")
        #expect(seed.savedMonitorLevel(.speakers) == 32)
        // A driver that gives no nonce: never kept, quieter-of each time.
        let old = FakeThunderboltDriver()
        old.reportsMixerInstance = false
        old.connect(audioDeviceID: 0)
        seedUnitLevels(old, 32, headphones: 30)
        _ = await windowLaunch(old, store: store)
        #expect(store.levelsSettledAt == nil)
        seedUnitLevels(old, 16, headphones: 30)
        let oldWrites = await windowLaunch(old, store: store)
        #expect(oldWrites.contains { $0.command == 0x26 && $0.payload == [32] })
    }

    @Test("agent ADOPT on the same driver: a level changed in the gap is kept and saved, nothing written; then the window moves nothing")
    func adoptKeepsGapChange() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 32)
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        seedUnitLevels(driver, 32, headphones: 30)
        // The window settled and quit; the agent waited for the lock (so it adopts).
        _ = await windowLaunch(driver, store: store)
        driver.claimAppState()
        var app = RestoreOwnershipLock.tryAcquire(at: url)
        try stampAsLastOwner(url, driver)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store)
        let run = Task { await agent.run() }
        try await Task.sleep(for: .milliseconds(50))
        // Turned up while nobody watched.
        seedUnitLevels(driver, 16, headphones: 30)
        let mark = driver.sent.count
        app = nil
        #expect(await until { agent.phase == .ownerIdle && count(agent, .adopt) == 1 })
        let state = try #require(counter.states.last)
        #expect(await until { state.headlessRecordsMonitorChanges })
        #expect(driver.sent.count == mark, "adopt wrote nothing")
        #expect(seed.savedMonitorLevel(.speakers) == 16)
        await stop(run)
        #expect(await windowLaunch(driver, store: store).isEmpty)
        #expect(app == nil)
    }

    @Test("after a yield the agent is owner again soon after the app lets go, and never before the app took it")
    func quickTakeoverAfterYield() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        agent.requestYield()
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        // The app takes it within its hand-over window (here after 100 ms).
        try await Task.sleep(for: .milliseconds(100))
        // The agent's hold-off look takes the lock for an instant: look as the app does, every few ms.
        var app = await takeLock(url, within: .milliseconds(200))
        #expect(app != nil, "the agent did not take it back first")
        try await Task.sleep(for: .milliseconds(400))
        #expect(agent.phase == .waitingForLock)
        let clock = ContinuousClock()
        let quit = clock.now
        app = nil
        #expect(await until { agent.phase == .ownerIdle })
        #expect(clock.now - quit < .seconds(1), "owner again at once, not after a fixed hold-off")
        #expect(count(agent, .adopt) == 1)
        await stop(run)
    }

    @Test("the production timings: a 2 s bound to see the app take the lock, then a 0.5 s look")
    func productionTakeoverTimings() {
        #expect(RestoreAgent.Environment().yieldHoldOff == .seconds(2))
    }

    // MARK: Two users (decision F)

    @Test("a session not at the screen never takes the lock or connects; it does once it is")
    func offConsoleWaits() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let counter = Counter()
        let onConsole = AgentTestFlag()
        let agent = makeAgent(driver, lock: url, counter: counter, onConsole: { onConsole.value })
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .offConsole })
        try await Task.sleep(for: .milliseconds(100))
        #expect(counter.connects == 0)
        #expect(driver.sent.isEmpty)
        var other = RestoreOwnershipLock.tryAcquire(at: url)
        #expect(other != nil, "the lock is free for the session at the screen")
        other = nil
        onConsole.set()
        #expect(await until { agent.phase == .ownerIdle && agent.history.contains(.fresh) })
        #expect(other == nil)
        await stop(run)
    }

    @Test("the owner's session leaves the screen: writes drained, unit released; back at the screen it adopts")
    func leavingConsoleReleases() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let counter = Counter()
        let atScreen = AgentConsoleFlag(true)
        let agent = makeAgent(driver, lock: url, counter: counter, onConsole: { atScreen.value })
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        atScreen.value = false
        #expect(await until { agent.phase == .offConsole })
        #expect(agent.lastDrain?.drained == true)
        #expect(!driver.isConnected)
        var other = RestoreOwnershipLock.tryAcquire(at: url)
        #expect(other != nil, "the other user's session can take the unit")
        // The other user's app writes; then that user leaves and this one returns.
        driver.simulateNewClientProcess()
        driver.connect(audioDeviceID: 0)
        try driver.sendVendorCommand(command: 0xB3, value: 0, payload: Data([0]), port: 0)
        let mark = driver.sent.count
        other = nil
        atScreen.value = true
        #expect(await until { agent.phase == .ownerIdle && count(agent, .adopt) == 1 })
        #expect(driver.sent.count == mark, "nothing written when taking the unit back")
        #expect(count(agent, .fresh) == 1)
        #expect(other == nil)
        await stop(run)
    }

    // MARK: Left out

    // MARK: A replug after many hand-overs (issue 70, 2026-12-12)

    @Test("the Mac-control listeners: added once per device, removed exactly as added, never from a device that has gone")
    func aspListenerSymmetry() {
        let recorder = AgentListenerRecorder()
        let state = AppState()
        state.aspListenerHAL = recorder.hal
        state.transportType = .thunderbolt
        recorder.setAlive([7, 8])
        state.aspDeviceID = 7
        state.installASPListeners()
        state.installASPListeners()
        #expect(recorder.adds(7) == [kAudioDevicePropertyVolumeDecibels, kAudioDevicePropertyMute], "added once")
        // The ID and the transport change before the removal: removed from
        // 7, as added, and never the volume selector that was not added.
        state.aspDeviceID = 8
        state.transportType = nil
        state.removeASPListeners()
        #expect(recorder.removes(7) == [kAudioDevicePropertyVolumeDecibels, kAudioDevicePropertyMute])
        #expect(recorder.removes(8).isEmpty)
        let asked = recorder.events.count
        state.removeASPListeners()
        #expect(recorder.events.count == asked, "a second removal asks nothing")
        // The device leaves Core Audio before the removal: nothing is asked of it.
        state.transportType = .thunderbolt
        state.installASPListeners()
        #expect(recorder.adds(8).count == 2)
        recorder.setAlive([7])
        state.removeASPListeners()
        #expect(recorder.removes(8).isEmpty)
        #expect(recorder.unmatchedRemoves().isEmpty)
    }

    @Test("an 8MicPre change that arrives after the state was let go reaches nothing (1.0.3 crash)")
    func micPreNotificationAfterRelease() async throws {
        let calls = AgentConsoleValue<[(AudioObjectPropertyAddress, AudioObjectPropertyListenerProc, UInt)]>([])
        weak var dropped: AppState?
        do {
            let state = AppState()
            dropped = state
            state.aspListenerHAL = ASPListenerHAL(
                add: { _, address, proc, context in
                    calls.value.append((address, proc, UInt(bitPattern: context)))
                    return noErr
                },
                remove: { _, _, _, _ in noErr }, deviceExists: { _ in true })
            state.transportType = .thunderbolt
            state.secondaryBoardType = .micPre8
            state.aspDeviceID = 100
            state.startMicPreDAWSync()
            let context = try #require(state.micPreDAWListeners?.context)
            #expect(calls.value.count == 40, "five properties on eight inputs")
            #expect(calls.value.allSatisfy { $0.2 == UInt(bitPattern: context.toOpaque()) })
            #expect(context.takeUnretainedValue().state === state)
        }
        // Let go without its listeners being removed: the state is freed, and
        // what Core Audio still holds must be safe to call.
        #expect(await until { dropped == nil })
        for (address, proc, context) in calls.value {
            var address = address
            #expect(proc(100, 1, &address, UnsafeMutableRawPointer(bitPattern: context)) == noErr)
        }
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(dropped == nil)
    }

    @Test("the 8MicPre listeners: removed from the device they were added to, at every hand-over, and never added again after it")
    func micPreListenersGoWithTheUnit() async throws {
        let recorder = AgentListenerRecorder()
        recorder.setAlive([7, 8])
        let state = AppState()
        state.aspListenerHAL = recorder.hal
        state.transportType = .thunderbolt
        state.secondaryBoardType = .micPre8
        state.aspDeviceID = 7
        state.startMicPreDAWSync()
        state.aspDeviceID = 8
        state.stopMicPreDAWSync()
        #expect(recorder.adds(7).count == 40 && recorder.removes(7) == recorder.adds(7))
        #expect(recorder.removes(8).isEmpty)
        // The agent hands the unit over (`RestoreAgent.release`, `closeConnection`).
        state.startMicPreDAWSync()
        #expect(recorder.adds(8).count == 40)
        state.headlessStopWriting()
        #expect(recorder.removes(8).count == 40, "nothing is left listening")
        state.headlessStopWriting()
        #expect(recorder.removes(8).count == 40)
        // Card discovery that was under way ends after the hand-over.
        state.startMicPreDAWSync()
        #expect(recorder.adds(8).count == 40, "a state that was let go does not listen again")
        #expect(recorder.unmatchedRemoves().isEmpty)
        // A device that has gone is not asked.
        let other = AppState()
        other.aspListenerHAL = recorder.hal
        other.transportType = .thunderbolt
        other.secondaryBoardType = .micPre8
        other.aspDeviceID = 9
        other.startMicPreDAWSync()
        other.stopMicPreDAWSync()
        #expect(recorder.adds(9).count == 40 && recorder.removes(9).isEmpty)
    }

    @Test("20 hand-overs, then a replug: FRESH on the new driver; listeners removed as added, none from the departed device")
    func replugAfterManyHandOvers() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 30)
        let driver = FakeThunderboltDriver()
        seedUnitLevels(driver, 30, headphones: 30)
        let recorder = AgentListenerRecorder()
        recorder.setAlive([100])
        let deviceID = AgentConsoleValue<AudioObjectID>(100)
        let present = AgentConsoleFlag(true)
        let stale = AgentStaleStates()
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, present: { present.value }, store: store,
                              yieldHoldOff: .milliseconds(20),
                              configure: { state in
                                  state.aspListenerHAL = recorder.hal
                                  state.aspDeviceID = deviceID.value
                              },
                              audioDeviceCurrent: { !stale.contains($0) })
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        #expect(await until { counter.states.last?.headlessRecordsMonitorChanges == true })
        for cycle in 1...20 {
            agent.requestYield()
            #expect(await until { count(agent, .adopt) == cycle && agent.phase == .ownerIdle })
            #expect(await until { counter.states.last?.headlessRecordsMonitorChanges == true })
        }
        #expect(recorder.adds(100).count == 42, "21 connections, volume and mute each")
        // The cable comes out: the device leaves Core Audio.
        let last = try #require(counter.states.last)
        recorder.setAlive([])
        present.value = false
        stale.add(last)
        #expect(await until { agent.phase == .noDriver })
        #expect(!last.headlessRecordsMonitorChanges)
        // Back: a new driver instance (flags clear) under a new device ID.
        driver.simulateDriverRestart()
        deviceID.value = 200
        recorder.setAlive([200])
        present.value = true
        agent.noteDriverEvent()
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 2 })
        #expect(recorder.removes(100).count == 40, "every listener removed except the departed device's last two")
        #expect(recorder.unmatchedRemoves().isEmpty, "nothing removed that was not added")
        #expect(await until { recorder.adds(200).count == 2 }, "listening again on the new device")
        await stop(run)
    }

    @Test("the driver in the IORegistry, its device missing from this process's Core Audio list: the process ends after the bound, lock released")
    func staleDeviceListSelfHeals() async throws {
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url, present: { false }, serviceInRegistry: { true },
                              coreAudioLists: { false }, staleLimit: .milliseconds(200))
        let calls = AgentConsoleValue(0)
        agent.onStaleDeviceList = { calls.value += 1 }
        let clock = ContinuousClock()
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        let seen = clock.now
        #expect(await until { calls.value > 0 })
        #expect(clock.now - seen >= .milliseconds(150), "not before the bound")
        await run.value   // the run ends by itself
        #expect(agent.ended)
        #expect(calls.value == 1, "called once")
        #expect(RestoreOwnershipLock.tryAcquire(at: url) != nil, "the lock is free for the next process")
        #expect(driver.sent.isEmpty)
    }

    @Test("no self-heal: a young process, the driver absent from the IORegistry, the device listed, or the lock not ours")
    func staleDeviceListNotHealed() async throws {
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for (service, listed, uptime, holdLock) in [(true, false, Duration.seconds(3600), false),
                                                    (false, false, .zero, false),
                                                    (true, true, .zero, false),
                                                    (true, false, .zero, true)] {
            let app = holdLock ? RestoreOwnershipLock.tryAcquire(at: url) : nil
            let agent = makeAgent(FakeThunderboltDriver(), lock: url, present: { false },
                                  serviceInRegistry: { service }, coreAudioLists: { listed },
                                  staleLimit: .milliseconds(50), minimumUptime: uptime)
            let healed = AgentTestFlag()
            agent.onStaleDeviceList = { healed.set() }
            let run = Task { await agent.run() }
            if !holdLock { #expect(await until { agent.phase == .noDriver }) }
            try await Task.sleep(for: .milliseconds(400))
            #expect(!healed.value, "service \(service) listed \(listed) uptime \(uptime) lock held \(holdLock)")
            #expect(!agent.ended)
            await stop(run)
            withExtendedLifetime(app) {}
        }
    }

    @Test("the production self-heal: 10 s with the driver present and unlisted, a process at least 60 s old, a non-zero exit")
    func productionSelfHealTimings() {
        let env = RestoreAgent.Environment()
        #expect(env.staleDeviceListLimit == .seconds(10))
        #expect(env.selfHealMinimumUptime == .seconds(60))
        #expect(RestoreAgent.staleDeviceListExitStatus != 0)
    }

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

    // MARK: The window adopts a driver that already holds its state (issue 70, 2026-12-13)

    private let stampBuild = "1185"
    private let stampUID: uid_t = 501

    /// The window's launch as AppShell runs it over ThunderBridge, holding
    /// `lock`: the cards, the launch restore or the adopt, then the health
    /// loop (fast) and D5.
    private func openWindow(_ driver: FakeThunderboltDriver, store: DeviceSettingsStore,
                            lock: RestoreOwnershipLock?, build: String? = nil,
                            uid: uid_t? = nil) async -> AppState {
        if !driver.hardwareWriteGate.allowsWrites { driver.simulateNewClientProcess() }
        driver.connect(audioDeviceID: 0)
        let (window, _) = windowState(driver, store: store)
        window.restoreOwnership = lock
        window.takeOwnerStampAtLaunch()
        #expect(lock.map { $0.readStamp() == .none } ?? true, "read once, cleared at once")
        window.ownerStampBuild = build ?? stampBuild
        window.ownerStampUID = uid ?? stampUID
        window.thunderboltHealthPause = .milliseconds(5)
        await window.initializeHardwareIfNeeded()
        await window.readCardTypes()
        await window.restoreOrAdoptSavedStateAtLaunch()
        window.startThunderboltHealthCheck()
        window.syncCardMixerToHardware()
        return window
    }

    /// `passes` more healthy health-loop passes, and D5 ended.
    private func healthPasses(_ window: AppState, _ passes: Int) async -> Bool {
        let start = window.thunderboltHealthyPasses
        guard await until(.seconds(10), { window.thunderboltHealthyPasses >= start + passes && !window.cardOutputRestoreRunning })
        else { return false }
        await window.cardMixerRestoreRun?.task.value
        return await until(.seconds(10), { window.thunderboltHealthyPasses >= start + passes + 1 })
    }

    /// The window quits as `finishTermination` does with nothing in flight,
    /// and lets go of the lock.
    private func quit(_ window: AppState) async {
        if !window.retireHardwareWritesForQuit().isEmpty {
            _ = await window.retireAndDrainHardwareWritesForQuit()
        }
        window.restoreOwnership = nil
    }

    /// The lock, as the app takes it (`acquireForApp` looks again every
    /// 50 ms): the agent's hold-off look holds it for an instant.
    private func takeLock(_ url: URL, within timeout: Duration = .seconds(10)) async -> RestoreOwnershipLock? {
        var lock: RestoreOwnershipLock?
        _ = await until(timeout) { lock = RestoreOwnershipLock.tryAcquire(at: url); return lock != nil }
        return lock
    }

    /// The stamp a window that quit cleanly leaves for the driver as it is
    /// now (written in place: the lock file is never replaced).
    private func stampAsLastOwner(_ url: URL, _ driver: FakeThunderboltDriver) throws {
        let link = try #require(driver.readLinkState())
        let stamp = HardwareOwnerStamp(nonce: try #require(link.mixerInstance?.nonce), recoveryCount: link.recoveryCount,
                                       cardReinitCount: link.cardReinitCount, uid: stampUID, build: stampBuild)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(stamp.line.utf8))
        try handle.close()
    }

    /// A window that restores in full and quits cleanly: the stamp it leaves.
    private func restoredAndQuit(_ driver: FakeThunderboltDriver, store: DeviceSettingsStore,
                                 url: URL) async throws -> HardwareOwnerStamp {
        let lock = try #require(await takeLock(url))
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .fullRestore("no stamp (cleared, or never written)"))
        #expect(await healthPasses(window, 3))
        #expect(violations(window, driver).isEmpty)
        await quit(window)
        let stamp = try #require(lock.readStamp().stamp, "a clean quit leaves a stamp")
        #expect(stamp.uid == stampUID && stamp.build == stampBuild)
        return stamp
    }

    @Test("owner stamp: written as one strict line; anything else is no stamp")
    func ownerStampParse() {
        let stamp = HardwareOwnerStamp(nonce: 0x1000, recoveryCount: 3, cardReinitCount: 1, uid: 501, build: "1185")
        #expect(stamp.line == "maestro-owner-stamp v1 nonce=0000000000001000 recovery=3 reinit=1 uid=501 build=1185\n")
        #expect(HardwareOwnerStampRead.parse(Array(stamp.line.utf8)) == .stamp(stamp))
        #expect(HardwareOwnerStampRead.parse([]) == .none)
        let bad = [
            "maestro-owner-stamp v1 nonce=0000000000001000 recovery=3 reinit=1 uid=501 build=1185",   // no newline
            "maestro-owner-stamp v1 nonce=1000 recovery=3 reinit=1 uid=501 build=1185\n",             // short nonce
            "maestro-owner-stamp v1 nonce=000000000000100G recovery=3 reinit=1 uid=501 build=1185\n",
            "maestro-owner-stamp v1 nonce=0000000000001000 recovery=03 reinit=1 uid=501 build=1185\n",
            "maestro-owner-stamp v1 nonce=0000000000001000 recovery=-3 reinit=1 uid=501 build=1185\n",
            "maestro-owner-stamp v1 nonce=0000000000001000 recovery=99999999999 reinit=1 uid=501 build=1185\n",
            "maestro-owner-stamp v1 nonce=0000000000001000 recovery=3 reinit=1 uid=501 build=1.x\n",
            "maestro-owner-stamp v1 nonce=0000000000001000 recovery=3 reinit=1 uid=501 build=1185 extra=1\n",
            "maestro-owner-stamp v1  nonce=0000000000001000 recovery=3 reinit=1 uid=501 build=1185\n",
            "maestro-owner-stamp v2 nonce=0000000000001000 recovery=3 reinit=1 uid=501 build=1185\n",
            "maestro-owner-stamp v1 recovery=3 nonce=0000000000001000 reinit=1 uid=501 build=1185\n",
            "maestro-owner-stamp v1 nonce=0000000000001000 recovery=3 reinit=1 uid=501 build=1185\nmore\n",
            String(repeating: "x", count: 400),
        ]
        for text in bad { #expect(HardwareOwnerStampRead.parse(Array(text.utf8)) == .malformed, "\(text)") }
        #expect(HardwareOwnerStampRead.parse([0xFF, 0xFE, 0x0A]) == .malformed)
        // A package's build: the release with the commit it was made from.
        let commit = String(repeating: "0123456789", count: 4)
        let build = try? #require(HardwareOwnerStamp.build(version: "0.9.48", commit: commit))
        #expect(build == "0.9.48+\(commit)")
        let packaged = HardwareOwnerStamp(nonce: .max, recoveryCount: .max, cardReinitCount: .max, uid: .max,
                                          build: build ?? "")
        #expect(HardwareOwnerStampRead.parse(Array(packaged.line.utf8)) == .stamp(packaged))
        #expect(HardwareOwnerStamp.build(version: "0.9.48", commit: commit + "-dirty") == nil)
        #expect(HardwareOwnerStamp.build(version: "0.9.48", commit: nil) == nil)
        #expect(HardwareOwnerStamp.build(version: nil, commit: commit) == nil)
        #expect(!HardwareOwnerStamp.isValidBuild("0.9.48+0123"))
        #expect(!HardwareOwnerStamp.isValidBuild("0.9.48+\(commit)+\(commit)"))
    }

    @Test("owner stamp: only the holder writes it, on the file it holds; the read is bounded")
    func ownerStampLockFile() async throws {
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let lock = try #require(RestoreOwnershipLock.tryAcquire(at: url))
        #expect(lock.readStamp() == .none)
        let stamp = HardwareOwnerStamp(nonce: 0xABCD, recoveryCount: 2, cardReinitCount: 0, uid: 501, build: "1185")
        #expect(lock.writeStamp(stamp))
        #expect(lock.readStamp() == .stamp(stamp))
        #expect(lock.writeStamp(nil))
        #expect(lock.readStamp() == .none)
        // Something else in the file (it is mode 666): not a stamp.
        try Data(repeating: 0x41, count: 4096).write(to: url)
        #expect(lock.readStamp() == .malformed)
        // The file replaced under the holder: nothing written.
        let moved = url.appendingPathExtension("old")
        try FileManager.default.moveItem(at: url, to: moved)
        try Data().write(to: url)
        #expect(!lock.writeStamp(stamp))
        #expect(try Data(contentsOf: url).isEmpty)
    }

    @Test("window launch on a driver that holds the stamped state: nothing written, over many health passes, a mixer-fed output saved")
    func windowAdoptsStampedDriver() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        // Loop Sync off in the driver: the full restore applies the saved
        // choice (on); the adopted launch only reads it.
        driver.loopSyncSettings = LoopSyncSettings(enabled: false)
        let stamp = try await restoredAndQuit(driver, store: store, url: url)
        #expect(driver.mixerFeeds == [0: 0, 1: 0], "output 1/2 plays Mixer 1")
        #expect(driver.loopSyncWrites == [LoopSyncSettings()])
        // Reopened.
        let sent = driver.sent.count, events = driver.log.count
        let loopSync = driver.loopSyncWrites.count, keys = driver.monitorOutputCalls.count
        let vbus = driver.vbusCallCount
        let lock = try #require(await takeLock(url))
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .adopted(stamp))
        #expect(lock.readStamp() == .none, "the stamp spoke for this launch only")
        #expect(await healthPasses(window, 6))
        #expect(driver.sent.count == sent, "nothing sent to the unit: \(Array(driver.sent[sent...]))")
        #expect(cardWrites(driver.log[events...]) == 0, "nothing sent to the card: \(Array(driver.log[events...]))")
        #expect(driver.loopSyncWrites.count == loopSync, "Loop Sync read, not written")
        #expect(window.loopSyncState?.settings == LoopSyncSettings())
        // The Volume Keys output and VBus are told to this process's driver
        // client as at every connect (driver calls, not unit or card writes).
        #expect(driver.monitorOutputCalls.count - keys <= 1 && driver.vbusCallCount - vbus <= 1,
                "\(driver.monitorOutputCalls.count - keys) \(driver.vbusCallCount - vbus)")
        #expect(driver.mixerFeeds == [0: 0, 1: 0])
        let tb = try #require(window.device as? ThunderboltDeviceConnection)
        #expect(!tb.cardMixers.needsRestore && tb.cardMixers.writtenMixers == [0, 1])
        #expect(!window.cardMixerLedger.isPending)
        #expect(window.headlessRestoreOwed(tb).isEmpty)
        // A user edit: a strip of Mixer 1 muted, saved then sent as the
        // Mixer page does. Only that edit is sent.
        var strips: [MixerChannelState] = try #require(window.channelStateStore.load(ChannelStateStore.mixerKey(0)))
        strips[3].isMuted = true
        window.channelStateStore.save(strips, for: ChannelStateStore.mixerKey(0))
        let strip = layout.mixerChannels[3].hardwareIndex
        try await tb.setProperty(PropertyAddress(selector: .mixerChannelMute, element: 1 << 16 | UInt32(strip)),
                                 value: .bool(true))
        #expect(await healthPasses(window, 4))
        #expect(driver.sent.count == sent + 1, "\(Array(driver.sent[sent...]))")
        #expect(Array(driver.log[events...]) == [.mixer(mixer: 0, command: 0xB3, channel: UInt32(strip), byte: 1)])
        // And it quits cleanly again: stamped for the same driver state.
        await quit(window)
        #expect(lock.readStamp() == .stamp(stamp))
    }

    @Test("window launch: each difference from the stamp, or no valid stamp, is a full restore")
    func windowStampMismatchRestores() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        let stamp = try await restoredAndQuit(driver, store: store, url: url)
        func launch(_ prepare: (RestoreOwnershipLock) throws -> Void, build: String? = nil,
                    uid: uid_t? = nil) async throws -> (LaunchStateDecision?, Int) {
            let lock = try #require(await takeLock(url))
            try prepare(lock)
            let events = driver.log.count
            let window = await openWindow(driver, store: store, lock: lock, build: build, uid: uid)
            let decision = window.lastLaunchDecision
            #expect(await healthPasses(window, 2))
            let writes = cardWrites(driver.log[events...])
            await quit(window)
            return (decision, writes)
        }
        func isFull(_ decision: LaunchStateDecision?, _ text: String) -> Bool {
            if case .fullRestore(let reason) = decision { return reason.contains(text) }
            return false
        }
        var other = stamp
        other.nonce &+= 1
        var result = try await launch { $0.writeStamp(other) }
        #expect(isFull(result.0, "another driver instance"), "\(String(describing: result.0))")
        #expect(result.1 > 0, "the restore ran")
        other = stamp
        other.recoveryCount &+= 1
        result = try await launch { $0.writeStamp(other) }
        #expect(isFull(result.0, "link recovery"), "\(String(describing: result.0))")
        other = stamp
        other.cardReinitCount &+= 1
        result = try await launch { $0.writeStamp(other) }
        #expect(isFull(result.0, "card re-init"), "\(String(describing: result.0))")
        result = try await launch({ $0.writeStamp(stamp) }, uid: 502)
        #expect(isFull(result.0, "another user"), "\(String(describing: result.0))")
        result = try await launch({ $0.writeStamp(stamp) }, build: "1186")
        #expect(isFull(result.0, "build 1185, this is 1186"), "\(String(describing: result.0))")
        result = try await launch { _ in try Data("maestro-owner-stamp v1 nonce=zz\n".utf8).write(to: url) }
        #expect(isFull(result.0, "not valid"), "\(String(describing: result.0))")
        result = try await launch { $0.writeStamp(nil) }
        #expect(isFull(result.0, "no stamp"), "\(String(describing: result.0))")
        // Each of these quit cleanly and left a stamp: the stamp is good.
        result = try await launch { _ in }
        #expect(result.0 == .adopted(stamp))
        #expect(result.1 == 0)
        // Work owed on this Mac whatever the driver holds: the routing and
        // mixer reset has not reached the unit.
        RoutingMixerReset.setPending(.thunderboltCardMixer)
        result = try await launch { _ in }
        #expect(isFull(result.0, "reset has not reached the unit"), "\(String(describing: result.0))")
        #expect(result.1 > 0)
        // A real link recovery since the stamp.
        driver.simulateLinkRecovery()
        result = try await launch { _ in }
        #expect(isFull(result.0, "link recovery"), "\(String(describing: result.0))")
        // Without the lock: never adopted.
        let window = await openWindow(driver, store: store, lock: nil)
        #expect(isFull(window.lastLaunchDecision, "does not hold the hardware owner lock"))
        window.stopThunderboltHealthCheck()
    }

    @Test("window launch: a driver that does not hold both mixers is restored in full, whatever the stamp says")
    func windowStampFlagClearRestores() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let link = try #require(driver.readLinkState())
        let lock = try #require(RestoreOwnershipLock.tryAcquire(at: url))
        lock.writeStamp(HardwareOwnerStamp(nonce: try #require(link.mixerInstance?.nonce),
                                           recoveryCount: link.recoveryCount, cardReinitCount: link.cardReinitCount,
                                           uid: stampUID, build: stampBuild))
        let window = await openWindow(driver, store: DeviceSettingsStore(), lock: lock)
        guard case .fullRestore(let reason) = window.lastLaunchDecision else {
            Issue.record("adopted a driver without its mixers")
            return
        }
        #expect(reason.contains("does not hold both mixers"), "\(reason)")
        #expect(await healthPasses(window, 2))
        #expect(violations(window, driver).isEmpty)
        window.stopThunderboltHealthCheck()
    }

    @Test("agent FRESH, then the window opens: adopted, nothing written")
    func agentFreshThenWindowAdopts() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url, store: store, configure: { [stampBuild, stampUID] state in
            state.ownerStampBuild = stampBuild
            state.ownerStampUID = stampUID
        })
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && agent.history.contains(.fresh) })
        agent.requestYield()
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        let lock = try #require(await takeLock(url))
        let stamp = try #require(lock.readStamp().stamp, "the agent stamped its completed restore")
        let sent = driver.sent.count, events = driver.log.count
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .adopted(stamp))
        #expect(await healthPasses(window, 5))
        #expect(driver.sent.count == sent, "\(Array(driver.sent[sent...]))")
        #expect(cardWrites(driver.log[events...]) == 0)
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("agent: no stamp while a fresh restore or a recovery runs; a completed recovery carries the stamp")
    func agentRecoveryClearsStamp() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        // A stamp left from before (a forged one would do the same): gone
        // before the restore's first write.
        try Data(HardwareOwnerStamp(nonce: 0x1000, recoveryCount: 0, cardReinitCount: 0, uid: stampUID,
                                    build: stampBuild).line.utf8).write(to: url)
        let atFirstWrite = AgentConsoleValue<Data?>(nil)
        driver.beforeCommand = { _ in
            if atFirstWrite.value == nil { atFirstWrite.value = try? Data(contentsOf: url) }
        }
        let agent = makeAgent(driver, lock: url, configure: { [stampBuild, stampUID] state in
            state.ownerStampBuild = stampBuild
            state.ownerStampUID = stampUID
        })
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && agent.history.contains(.fresh) })
        #expect(atFirstWrite.value == Data(), "cleared before the first write")
        driver.beforeCommand = nil
        func fileStamp() throws -> HardwareOwnerStampRead {
            HardwareOwnerStampRead.parse(Array(try Data(contentsOf: url)))
        }
        #expect(try fileStamp().stamp != nil)
        let before = try #require(try fileStamp().stamp)
        // No stamp while the recovery writes.
        let duringRecovery = AgentConsoleValue<Data?>(nil)
        driver.beforeCommand = { _ in
            if duringRecovery.value == nil { duringRecovery.value = try? Data(contentsOf: url) }
        }
        driver.simulateLinkRecovery()
        #expect(await until { agent.history.contains(.recovery) && agent.phase == .ownerIdle })
        driver.beforeCommand = nil
        #expect(duringRecovery.value == Data())
        // The card keeps its routes and mixers across a link recovery; the
        // recovery put the rest back: the same stamp at the new count.
        var carried = before
        carried.recoveryCount = 1
        #expect(try fileStamp() == .stamp(carried))
        await stop(run)
    }

    @Test("a write that failed, or one still in the driver, at the hand-over: no stamp")
    func failedWriteAtQuitClearsStamp() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        let stamp = try await restoredAndQuit(driver, store: store, url: url)
        // Adopted and settled; then the health loop is stopped so nothing
        // retries the failed edit before the quit.
        var lock: RestoreOwnershipLock? = try #require(await takeLock(url))
        var window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .adopted(stamp))
        #expect(await healthPasses(window, 3))
        window.stopThunderboltHealthCheck()
        let tb = try #require(window.device as? ThunderboltDeviceConnection)
        #expect(window.settledOwnerStamp(tb, link: tb.linkState()).0 == stamp, "before the edit it would stamp")
        driver.shouldFail = { $0.command == 0xB3 }
        let strip = layout.mixerChannels[3].hardwareIndex
        _ = try? await tb.setProperty(PropertyAddress(selector: .mixerChannelMute, element: 1 << 16 | UInt32(strip)),
                                      value: .bool(true))
        driver.shouldFail = nil
        await quit(window)
        #expect(lock?.readStamp() == HardwareOwnerStampRead.none, "the edit is owed: the next launch restores")
        lock = nil
        // The next launch restores in full; one whose write is still in the
        // driver at quit leaves no stamp.
        lock = try #require(await takeLock(url))
        window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .fullRestore("no stamp (cleared, or never written)"))
        #expect(await healthPasses(window, 3))
        window.stopThunderboltHealthCheck()
        window.decideOwnerStampAtQuit()
        #expect(window.ownerStampAtQuit != nil && window.ownerStampAtQuit! != nil, "this quit would have stamped")
        window.leaveOwnerStampAtQuit(drained: false)
        #expect(lock?.readStamp() == HardwareOwnerStampRead.none)
    }

    @Test("a saved device setting the unit refused: no stamp, the next launch restores in full")
    func refusedDeviceSettingLeavesNoStamp() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        store.record(.uint32(1), for: PropertyAddress(selector: .peakHoldMode))
        let driver = FakeThunderboltDriver()
        driver.shouldFail = { $0.command == SymphonyIOCommand.peakHold.rawValue }
        var lock: RestoreOwnershipLock? = try #require(await takeLock(url))
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(await healthPasses(window, 3))
        await quit(window)
        #expect(lock?.readStamp() == HardwareOwnerStampRead.none)
        lock = nil
        // Accepted this time: the next launch writes it and stamps.
        driver.shouldFail = nil
        lock = try #require(await takeLock(url))
        let next = await openWindow(driver, store: store, lock: lock)
        #expect(next.lastLaunchDecision == .fullRestore("no stamp (cleared, or never written)"))
        #expect(driver.sent.contains { $0.command == SymphonyIOCommand.peakHold.rawValue })
        #expect(await healthPasses(next, 3))
        await quit(next)
        #expect(lock?.readStamp().stamp != nil)
    }

    // MARK: A power cycle across a hand-over (2026-12-13, build 1184)

    /// The window owns with -12 saved; the unit is switched off; the window
    /// is quit while it is off; the unit comes back at its -20 default.
    @Test("unit switched off while the window owns, window quit while off, unit back at -20: RECOVERY, the boot level is never saved")
    func powerCycleAcrossHandOver() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        for output in MonitorLevelsAtConnect.Output.allCases { seed.recordSavedMonitorLevel(output, attenuation: 12) }
        store.record(.uint32(1), for: PropertyAddress(selector: .peakHoldMode))
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        seedUnitLevels(driver, 12, headphones: 12)
        // The window owns and settles at (nonce, 0).
        var lock: RestoreOwnershipLock? = try #require(await takeLock(url))
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(await healthPasses(window, 3))
        #expect(store.levelsSettledAt == .init(nonce: 0x1000, recoveryCount: 0))
        // An agent waits for the lock meanwhile.
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store)
        let run = Task { await agent.run() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(agent.phase == .waitingForLock)
        // Switched off; the window is quit while the unit is off.
        driver.linkUp = false
        try await Task.sleep(for: .milliseconds(50))
        await quit(window)
        #expect(lock?.readStamp() == HardwareOwnerStampRead.none, "no stamp while the unit is off")
        lock = nil
        #expect(await until { agent.phase == .unitOff })
        let sentMark = driver.sent.count, logMark = driver.log.count
        // Back at its start-up level, after a link recovery; the driver
        // shows the boot level on its control at once.
        seedUnitLevels(driver, 20, headphones: 20)
        driver.simulateLinkRecovery()
        driver.linkUp = true
        if let state = counter.states.last { state.adoptObservedThunderboltMacVolume(-20) }
        #expect(seed.savedMonitorLevel(.speakers) == 12, "nothing saved before the settle")
        #expect(await until { agent.phase == .ownerIdle && agent.history.contains(.recovery) })
        #expect(!agent.history.contains(.adopt), "\(agent.history)")
        #expect(!agent.history.contains(.fresh))
        let state = try #require(counter.states.last)
        // The settle (RECOVERY's levels step) keeps the quieter of saved
        // and unit, never louder, as the window's connect does: the unit
        // stays at -20 and that is the level from here on. Nothing was
        // saved from the control before it.
        #expect(seed.savedMonitorLevel(.speakers) == 20)
        let sent = driver.sent[sentMark...]
        #expect(sent.contains { $0.command == SymphonyIOCommand.audioRouting.rawValue }, "input routing rewritten")
        #expect(sent.contains { $0.command == SymphonyIOCommand.peakHold.rawValue }, "device settings re-applied")
        #expect(cardWrites(driver.log[logMark...]) == 0, "the driver keeps the outputs and mixers")
        #expect(store.levelsSettledAt == .init(nonce: 0x1000, recoveryCount: 1), "settled at the new count")
        #expect(await until { state.headlessRecordsMonitorChanges }, "recording opens after the settle")
        await stop(run)
    }

    @Test("ADOPT after a hand-over opens level recording only where the levels were settled at this driver state")
    func adoptWithoutSettleDoesNotRecord() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let seed = windowState(FakeThunderboltDriver(), store: store).1
        seed.recordSavedMonitorLevel(.speakers, attenuation: 12)
        let driver = FakeThunderboltDriver()
        driver.connect(audioDeviceID: 0)
        driver.claimAppState()
        seedUnitLevels(driver, 20)
        // Stamped for this driver state, but the levels were never settled on it.
        try stampAsLastOwner(url, driver)
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .adopt) == 1 })
        let state = try #require(counter.states.last)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!state.headlessRecordsMonitorChanges)
        state.adoptObservedThunderboltMacVolume(-20)
        #expect(seed.savedMonitorLevel(.speakers) == 12)
        await stop(run)
    }

    @Test("the window launches while the unit is off, then it comes back: full restore, never adopt")
    func windowLaunchWhileOffRestores() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        _ = try await restoredAndQuit(driver, store: store, url: url)
        // Off, with the stamp still naming this driver state.
        driver.linkUp = false
        let lock = try #require(await takeLock(url))
        let window = await openWindow(driver, store: store, lock: lock)
        guard case .fullRestore(let reason) = window.lastLaunchDecision else {
            Issue.record("adopted while the unit was off")
            return
        }
        #expect(reason.contains("off or its link is recovering"), "\(reason)")
        // Back after a power cycle: the window's recovery restores it all.
        let logMark = driver.log.count, sentMark = driver.sent.count
        driver.simulateLinkRecovery()
        driver.linkUp = true
        #expect(await until { cardWrites(driver.log[logMark...]) > 0 })
        #expect(await healthPasses(window, 3))
        #expect(driver.sent[sentMark...].contains { $0.command == SymphonyIOCommand.audioRouting.rawValue })
        #expect(violations(window, driver).isEmpty)
        await quit(window)
        #expect(lock.readStamp().stamp?.recoveryCount == 1, "stamped again once it was all back")
    }

    // MARK: The window opens while the agent restores (2026-12-13, build 1185)

    /// The app's hand-over (`acquireForApp`) against this in-process agent:
    /// the yield goes to it, its "finishing" answer to `finishing`. A pid
    /// is given so that a lock still held at the deadline is signalled.
    private func appHandOver(_ agent: RestoreAgent, finishing: AgentConsoleFlag,
                             finishWait: Duration = .seconds(10),
                             signals: AgentConsoleValue<[Int32]> = AgentConsoleValue([]),
                             yieldWait: Duration = .milliseconds(150)) -> RestoreOwnershipLock.AppHandOver {
        agent.onFinishingBeforeYield = { finishing.value = true }
        var seams = RestoreOwnershipLock.AppHandOver()
        seams.requestYield = { MainActor.assumeIsolated { agent.requestYield() } }
        seams.watchFinishing = { { finishing.value } }
        seams.findAgents = { [4242] }
        seams.signal = { _, sig in signals.value.append(sig) }
        seams.yieldWait = yieldWait
        seams.killWait = .milliseconds(100)
        seams.finishWait = finishWait
        seams.poll = .milliseconds(5)
        seams.note = { _ in }
        return seams
    }

    @Test("the window opens during FRESH: the agent finishes and stamps it, then lets go; the window waits, adopts and writes nothing")
    func yieldDuringFreshFinishesFirst() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        // Each write takes 2 ms, so the restore is still running when asked.
        driver.beforeCommand = { _ in usleep(2000) }
        let agent = makeAgent(driver, lock: url, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .fresh && driver.log.count > 4 })
        let finishing = AgentConsoleFlag(false)
        let signals = AgentConsoleValue<[Int32]>([])
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                            signals: signals))
        let lock = try #require(result.lock)
        // (f) While the window waited, every write was the agent's: it had
        // drained and closed its client before the window got the lock.
        let atAcquire = driver.sent.count
        #expect(finishing.value, "the agent said it finishes the restore first")
        #expect(signals.value.isEmpty, "the agent was not ended")
        #expect(agent.lastDrain?.drained == true)
        #expect(!driver.isConnected)
        #expect(count(agent, .fresh) == 1 && agent.history.contains(.ownerIdle))
        driver.beforeCommand = nil
        let stamp = try #require(lock.readStamp().stamp, "the completed restore was stamped")
        #expect(driver.sent.count == atAcquire)
        let sent = driver.sent.count, events = driver.log.count
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .adopted(stamp))
        #expect(await healthPasses(window, 3))
        #expect(driver.sent.count == sent, "\(Array(driver.sent[sent...]))")
        #expect(cardWrites(driver.log[events...]) == 0)
        #expect(violations(window, driver).isEmpty)
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("the window opens during RECOVERY: the agent finishes it and carries the stamp; the window adopts and writes nothing")
    func yieldDuringRecoveryFinishesFirst() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        store.record(.uint32(1), for: PropertyAddress(selector: .peakHoldMode))
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        let before = try #require(HardwareOwnerStampRead.parse(Array(try Data(contentsOf: url))).stamp)
        // A power cycle; the recovery's writes take 20 ms each.
        driver.beforeCommand = { _ in usleep(20_000) }
        let mark = driver.sent.count
        driver.simulateLinkRecovery()
        #expect(await until { agent.phase == .recovery && driver.sent.count > mark })
        let finishing = AgentConsoleFlag(false)
        let signals = AgentConsoleValue<[Int32]>([])
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                            signals: signals))
        let lock = try #require(result.lock)
        driver.beforeCommand = nil
        #expect(finishing.value)
        #expect(signals.value.isEmpty)
        let recovered = driver.sent[mark...]
        #expect(recovered.contains { $0.command == SymphonyIOCommand.audioRouting.rawValue }, "input routing written")
        #expect(recovered.contains { $0.command == SymphonyIOCommand.peakHold.rawValue }, "device settings written")
        let stamp = try #require(lock.readStamp().stamp, "the stamp was carried across the recovery")
        #expect(stamp.recoveryCount == 1 && stamp.nonce == before.nonce)
        let sent = driver.sent.count, events = driver.log.count
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .adopted(stamp))
        #expect(await healthPasses(window, 3))
        #expect(driver.sent.count == sent, "\(Array(driver.sent[sent...]))")
        #expect(cardWrites(driver.log[events...]) == 0)
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("a recovery with no stamp before it, or one that did not complete, leaves no stamp")
    func recoveryCarriesOnlyAMatchingStamp() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        func fileStamp() throws -> HardwareOwnerStampRead { HardwareOwnerStampRead.parse(Array(try Data(contentsOf: url))) }
        // Another build's stamp before the power cycle: not carried.
        var other = try #require(try fileStamp().stamp)
        other.build = "1186"
        try FileHandle(forWritingTo: url).write(contentsOf: Data(other.line.utf8))
        driver.simulateLinkRecovery()
        #expect(await until { count(agent, .recovery) == 1 && agent.phase == .ownerIdle })
        #expect(try fileStamp() == .none)
        // The next recovery: no stamp before it, none after.
        driver.simulateLinkRecovery()
        #expect(await until { count(agent, .recovery) == 2 && agent.phase == .ownerIdle })
        #expect(try fileStamp() == .none, "nothing to carry")
        await stop(run)
    }

    @Test("yield while idle: let go at once, no finishing answer, no added wait")
    func yieldWhileIdleIsImmediate() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        let finishing = AgentConsoleFlag(false)
        let signals = AgentConsoleValue<[Int32]>([])
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                            signals: signals))
        #expect(result.lock != nil)
        #expect(ContinuousClock.now - started < .milliseconds(150), "within the yield wait, not the finish wait")
        #expect(!finishing.value)
        #expect(signals.value.isEmpty)
        await stop(run)
    }

    // MARK: A yield while the unit is off: one look at the driver first

    /// The agent owns a restored unit and idles at `idle`; the unit goes off
    /// and the agent sees it (woken by a device-list event).
    private func agentSeesUnitOff(_ driver: FakeThunderboltDriver, _ agent: RestoreAgent) async -> Bool {
        guard await until(.seconds(10), { agent.phase == .ownerIdle && count(agent, .fresh) == 1 }) else { return false }
        driver.linkUp = false
        agent.noteAudioDevicesChanged()
        return await until { agent.phase == .unitOff }
    }

    @Test("(a) the window asks while the agent still thinks the unit is off, but it is back with a recovery: RECOVERY first, stamp carried, the window adopts and writes nothing")
    func yieldInUnitOffRunsDueRecovery() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        store.record(.uint32(1), for: PropertyAddress(selector: .peakHoldMode))
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url, store: store, idle: .seconds(60))
        let run = Task { await agent.run() }
        #expect(await agentSeesUnitOff(driver, agent))
        let before = try #require(HardwareOwnerStampRead.parse(Array(try Data(contentsOf: url))).stamp)
        // The unit is back and the driver has recovered the link; the agent
        // has not looked yet (its next look is a minute away).
        let mark = driver.sent.count
        driver.simulateLinkRecovery()
        driver.linkUp = true
        let finishing = AgentConsoleFlag(false)
        let signals = AgentConsoleValue<[Int32]>([])
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                            signals: signals, yieldWait: .seconds(2)))
        let lock = try #require(result.lock)
        #expect(finishing.value, "the agent said it finishes the restore first")
        #expect(signals.value.isEmpty)
        #expect(agent.history.contains(.recovery))
        let recovered = driver.sent[mark...]
        #expect(recovered.contains { $0.command == SymphonyIOCommand.audioRouting.rawValue }, "input routing written")
        #expect(recovered.contains { $0.command == SymphonyIOCommand.peakHold.rawValue }, "device settings written")
        let stamp = try #require(lock.readStamp().stamp, "the stamp was carried across the recovery")
        #expect(stamp.recoveryCount == 1 && stamp.nonce == before.nonce)
        let sent = driver.sent.count, events = driver.log.count
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .adopted(stamp))
        #expect(await healthPasses(window, 3))
        #expect(driver.sent.count == sent, "\(Array(driver.sent[sent...]))")
        #expect(cardWrites(driver.log[events...]) == 0)
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("(b) the window asks while the unit is still off: let go at once, no finishing answer, nothing written")
    func yieldInUnitOffStillOffIsImmediate() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        // A long look bound: letting go comes from the look, not the bound.
        let agent = makeAgent(driver, lock: url, idle: .seconds(60), lookLimit: .seconds(5))
        let run = Task { await agent.run() }
        #expect(await agentSeesUnitOff(driver, agent))
        let mark = driver.sent.count
        let finishing = AgentConsoleFlag(false)
        let signals = AgentConsoleValue<[Int32]>([])
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                            signals: signals, yieldWait: .seconds(2)))
        #expect(result.lock != nil)
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(!finishing.value)
        #expect(signals.value.isEmpty)
        #expect(driver.sent.count == mark)
        #expect(!agent.history.contains(.recovery))
        await stop(run)
    }

    @Test("(c) the window asks while the agent has not found the device yet, and a fresh driver is there and live: FRESH first, then the window adopts")
    func yieldInNoDriverRunsDueFresh() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        let present = AgentConsoleFlag(false)
        let agent = makeAgent(driver, lock: url, present: { present.value }, store: store, idle: .seconds(60),
                              lookLimit: .milliseconds(100))
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        // The device is listed now; the agent has not looked again yet.
        present.value = true
        let finishing = AgentConsoleFlag(false)
        let signals = AgentConsoleValue<[Int32]>([])
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                            signals: signals, yieldWait: .seconds(2)))
        let lock = try #require(result.lock)
        #expect(finishing.value)
        #expect(signals.value.isEmpty)
        #expect(count(agent, .fresh) == 1)
        let stamp = try #require(lock.readStamp().stamp, "the fresh restore was stamped")
        let sent = driver.sent.count, events = driver.log.count
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .adopted(stamp))
        #expect(await healthPasses(window, 3))
        #expect(driver.sent.count == sent, "\(Array(driver.sent[sent...]))")
        #expect(cardWrites(driver.log[events...]) == 0)
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("(d) the look fails, or hangs in the driver: let go at once, within the look's bound")
    func yieldLookFailsOrHangs() async throws {
        for hang in [false, true] {
            let restore = restoringDefaults()
            defer { restore() }
            let url = try scratchLock()
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            saveState(AppState())
            let driver = FakeThunderboltDriver()
            // A failed read lets go at once; a hung one at the look's bound.
            let agent = makeAgent(driver, lock: url, idle: .seconds(60),
                                  lookLimit: hang ? .milliseconds(60) : .seconds(5))
            let run = Task { await agent.run() }
            #expect(await agentSeesUnitOff(driver, agent))
            driver.simulateLinkRecovery()
            driver.linkUp = true
            let release = DispatchSemaphore(value: 0)
            if hang {
                driver.beforeLinkStateRead = { release.wait() }
            } else {
                driver.linkReported = false
            }
            let mark = driver.sent.count
            let finishing = AgentConsoleFlag(false)
            let signals = AgentConsoleValue<[Int32]>([])
            let started = ContinuousClock.now
            let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                                signals: signals, yieldWait: .seconds(2)))
            #expect(result.lock != nil, "hang \(hang)")
            #expect(ContinuousClock.now - started < .seconds(1), "hang \(hang): within the app's first wait")
            #expect(!finishing.value, "hang \(hang)")
            #expect(signals.value.isEmpty, "hang \(hang)")
            #expect(driver.sent.count == mark, "hang \(hang)")
            driver.beforeLinkStateRead = nil
            release.signal()
            await stop(run)
        }
    }

    @Test("(e) the window asks while the agent thinks the unit is off; it is live again with nothing due (a link drop, no power cycle): let go at once, no finishing answer")
    func yieldInUnitOffNothingDueIsImmediate() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url, idle: .seconds(60), lookLimit: .seconds(5))
        let run = Task { await agent.run() }
        #expect(await agentSeesUnitOff(driver, agent))
        driver.linkUp = true
        let mark = driver.sent.count
        let finishing = AgentConsoleFlag(false)
        let signals = AgentConsoleValue<[Int32]>([])
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                            signals: signals, yieldWait: .seconds(2)))
        #expect(result.lock != nil)
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(!finishing.value)
        #expect(signals.value.isEmpty)
        #expect(driver.sent.count == mark)
        await stop(run)
    }

    @Test("(f) the window asks while the agent has no device, and there still is none: let go at once, no finishing answer")
    func yieldInNoDriverStillNoneIsImmediate() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url, present: { false }, idle: .seconds(60), lookLimit: .seconds(5))
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        let finishing = AgentConsoleFlag(false)
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing, yieldWait: .seconds(2)))
        #expect(result.lock != nil)
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(!finishing.value)
        await stop(run)
    }

    @Test("the production bound for the look: 1 s, inside the app's 3 s first wait")
    func lookBoundProduction() {
        #expect(RestoreAgent.Environment().lookBeforeYieldLimit == .seconds(1))
        #expect(RestoreOwnershipLock.AppHandOver().yieldWait == .seconds(3))
    }

    @Test("a restore that does not end within the agent's bound: it lets go anyway, unstamped; the window restores in full")
    func restoreOverrunYields() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        driver.beforeCommand = { _ in usleep(20_000) }
        let agent = makeAgent(driver, lock: url, store: store, finishLimit: .milliseconds(200))
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .fresh && driver.log.count > 2 })
        let finishing = AgentConsoleFlag(false)
        let signals = AgentConsoleValue<[Int32]>([])
        let started = ContinuousClock.now
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing,
                                                                                            signals: signals))
        let lock = try #require(result.lock)
        driver.beforeCommand = nil
        #expect(finishing.value)
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(signals.value.isEmpty, "it let go by itself")
        #expect(lock.readStamp() == HardwareOwnerStampRead.none)
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .fullRestore("no stamp (cleared, or never written)"))
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("the production bounds: the agent finishes for at most 22 s and a stopped two-unit replay's unlock 2 s more, well inside the window's 30 s from the answer")
    func productionFinishBounds() {
        let env = RestoreAgent.Environment()
        #expect(env.finishBeforeYieldLimit == .seconds(22))
        #expect(env.twoUnitUnlockLimit == .seconds(2))
        #expect(RestoreOwnershipLock.AppHandOver().finishWait == .seconds(30))
        // At least 5 s left for the drain and closing the connection.
        #expect(env.finishBeforeYieldLimit + env.twoUnitUnlockLimit + .seconds(5)
                <= RestoreOwnershipLock.AppHandOver().finishWait)
        #expect(RestoreOwnershipLock.finishingNotificationName == "com.danielraffel.maestro.restore.finishing")
    }

    // MARK: The stamp names only what was restored (review of 12d393d, 2026-12-13)

    /// Writes 0x35 (S/PDIF Coax Replace) for slot 1: saved as Maestro saves it.
    private func saveSPDIFReplace() {
        let (state, _) = windowState(FakeThunderboltDriver())
        state.rememberDigitalSetting(.spdifReplaceID, slot: 0, value: 1)
        #expect(state.rememberedDigitalSettings.writes(layout: state.cardLayout).count == 1)
    }

    @Test("a second power cycle completes while the first recovery is replayed: no stamp; the window restores in full")
    func secondRecoveryDuringFirstPlanNoStamp() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        store.record(.uint32(1), for: PropertyAddress(selector: .peakHoldMode))
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        #expect(HardwareOwnerStampRead.parse(Array(try Data(contentsOf: url))).stamp != nil)
        // The first recovery's first write: the unit power-cycles again
        // and that recovery completes at once.
        let second = AgentTestFlag()
        second.set()
        driver.beforeCommand = { _ in
            if second.take() { driver.simulateLinkRecovery() }
            usleep(20_000)
        }
        driver.simulateLinkRecovery()
        #expect(await until { agent.phase == .recovery })
        let finishing = AgentConsoleFlag(false)
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing))
        let lock = try #require(result.lock)
        driver.beforeCommand = nil
        #expect(finishing.value, "the window waited for the recovery")
        driver.connect(audioDeviceID: 0)
        #expect(driver.readLinkState()?.recoveryCount == 2)
        #expect(lock.readStamp() == HardwareOwnerStampRead.none, "only the first recovery was replayed")
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .fullRestore("no stamp (cleared, or never written)"))
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("a power cycle completes during FRESH, after its first writes: no stamp; the window restores in full")
    func recoveryDuringFreshNoStamp() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        saveSPDIFReplace()
        let store = DeviceSettingsStore()
        store.record(.uint32(1), for: PropertyAddress(selector: .peakHoldMode))
        let driver = FakeThunderboltDriver()
        // FRESH's first write (the S/PDIF Replace) lands; before the next
        // (the saved peak hold) the unit power-cycles and the link recovers:
        // the firmware is back at Replace Off, and nothing writes it again.
        let once = AgentTestFlag()
        driver.beforeCommand = { command in
            usleep(2000)
            if command.command == SymphonyIOCommand.peakHold.rawValue, once.take() {
                driver.simulateLinkRecovery()
            }
        }
        let agent = makeAgent(driver, lock: url, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .fresh && driver.log.count > 4 })
        let finishing = AgentConsoleFlag(false)
        let result = await RestoreOwnershipLock.acquireForApp(at: url, handOver: appHandOver(agent, finishing: finishing))
        let lock = try #require(result.lock)
        driver.beforeCommand = nil
        #expect(finishing.value)
        driver.connect(audioDeviceID: 0)
        #expect(driver.readLinkState()?.recoveryCount == 1)
        #expect(lock.readStamp() == HardwareOwnerStampRead.none, "the restore started before the power cycle")
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .fullRestore("no stamp (cleared, or never written)"))
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("a saved S/PDIF Replace the unit refuses during RECOVERY: no stamp; the window restores in full")
    func refusedDigitalDuringRecoveryNoStamp() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        saveSPDIFReplace()
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        let agent = makeAgent(driver, lock: url, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        #expect(driver.sent.contains { $0.command == SymphonyIOCommand.spdifCoaxReplaceInput.rawValue })
        #expect(HardwareOwnerStampRead.parse(Array(try Data(contentsOf: url))).stamp != nil)
        driver.shouldFail = { $0.command == SymphonyIOCommand.spdifCoaxReplaceInput.rawValue }
        driver.simulateLinkRecovery()
        #expect(await until { count(agent, .recovery) == 1 && agent.phase == .ownerIdle })
        #expect(HardwareOwnerStampRead.parse(Array(try Data(contentsOf: url))) == .none)
        agent.requestYield()
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        driver.shouldFail = nil
        let lock = try #require(await takeLock(url))
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .fullRestore("no stamp (cleared, or never written)"))
        window.stopThunderboltHealthCheck()
        await stop(run)
    }

    @Test("a saved S/PDIF Replace the unit refuses during FRESH: no stamp")
    func refusedDigitalDuringFreshNoStamp() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        saveSPDIFReplace()
        let driver = FakeThunderboltDriver()
        driver.shouldFail = { $0.command == SymphonyIOCommand.spdifCoaxReplaceInput.rawValue }
        let agent = makeAgent(driver, lock: url)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        #expect(HardwareOwnerStampRead.parse(Array(try Data(contentsOf: url))) == .none)
        await stop(run)
    }

    @Test("the window: a refused S/PDIF Replace at launch leaves no stamp at quit")
    func refusedDigitalInWindowNoStampAtQuit() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        saveSPDIFReplace()
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        driver.shouldFail = { $0.command == SymphonyIOCommand.spdifCoaxReplaceInput.rawValue }
        var lock: RestoreOwnershipLock? = try #require(await takeLock(url))
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(await healthPasses(window, 3))
        await quit(window)
        #expect(lock?.readStamp() == HardwareOwnerStampRead.none)
        lock = nil
    }

    // MARK: The output goes back to the Symphony after Maestro moved it away

    private var symphonyUID: String { SimulatedDevice.symphonyIO32ch().identifier.deviceUID }
    private var builtInUID: String { "BuiltInSpeakerDevice" }

    private func outputMarker() -> OutputReturnMarker? {
        OutputReturnMarker(plist: UserDefaults.standard.object(forKey: OutputReturn.markerKey))
    }

    /// The window is open with the Symphony as the Mac's output, and the
    /// cable is pulled: its removed-default recovery moves the output to the
    /// built-in device and records it on the driver instance it was on. Then
    /// the window quits (its listener removed).
    private func windowMovedOutputOnUnplug(_ driver: FakeThunderboltDriver, _ output: FakeMacOutput) {
        let (window, tb) = windowState(driver)
        window.outputReturn = OutputReturn(defaults: .standard, system: output.system)
        driver.connect(audioDeviceID: 0)
        _ = tb.probeEndpoint()
        output.current = builtInUID
        window.noteOutputMovedToBuiltIn(symphonyUID: symphonyUID, transport: .thunderbolt, stillListedUIDs: [],
                                        builtInUID: builtInUID,
                                        driverNonce: window.lastSeenDriverNonce)
        window.outputReturn.stopWatching()
    }

    /// The agent owns the unit with the cable out, then the Symphony is
    /// plugged back in: a new driver instance, live.
    private func replug(_ driver: FakeThunderboltDriver, _ present: AgentConsoleFlag, _ agent: RestoreAgent,
                        fresh: Int = 1) async -> Bool {
        driver.simulateDriverRestart()
        present.value = true
        agent.noteDriverEvent()
        return await until { agent.phase == .ownerIdle && count(agent, .fresh) == fresh }
    }

    @Test("(a) Symphony unplugged while the window had it as the output, window quit, replugged: the agent switches back once and clears the marker")
    func outputReturnsAfterReplugWithWindowClosed() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        output.current = symphonyUID
        windowMovedOutputOnUnplug(driver, output)
        let marker = try #require(outputMarker(), "the window recorded the move")
        #expect(marker.builtInUID == builtInUID && marker.symphonyUID == symphonyUID && marker.driverNonce != nil)
        let present = AgentConsoleFlag(false)
        let agent = makeAgent(driver, lock: url, present: { present.value }, output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        #expect(output.listening == 1, "watching for another choice while the Symphony is away")
        #expect(await replug(driver, present, agent))
        #expect(await until { output.sets == [symphonyUID] })
        #expect(output.current == symphonyUID)
        #expect(outputMarker() == nil)
        #expect(await until { output.listening == 0 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(output.sets.count == 1, "once")
        await stop(run)
        #expect(output.unmatchedRemoves == 0)
    }

    @Test("(b) another output chosen while the Symphony is away: marker cleared at once, no switch on its return")
    func outputChosenWhileAwayIsKept() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        let present = AgentConsoleFlag(false)
        let agent = makeAgent(driver, lock: url, present: { present.value }, output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver && output.listening == 1 })
        output.choose("AirPodsUID")
        #expect(await until { outputMarker() == nil })
        #expect(await until { output.listening == 0 }, "the listener goes with the marker")
        #expect(await replug(driver, present, agent))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(output.sets.isEmpty)
        #expect(output.current == "AirPodsUID")
        await stop(run)
    }

    @Test("(b) another output chosen while no Maestro process watched: no switch on the Symphony's return, marker cleared")
    func outputChosenUnwatchedIsKept() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        output.current = "AirPodsUID"   // no listener told
        let agent = makeAgent(driver, lock: url, output: output)
        driver.simulateDriverRestart()
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle && count(agent, .fresh) == 1 })
        #expect(await until { outputMarker() == nil })
        #expect(output.sets.isEmpty)
        #expect(output.current == "AirPodsUID")
        await stop(run)
    }

    @Test("(c) built-in, then another output, then built-in again by hand: no switch")
    func builtInChosenAgainByHandIsKept() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        let present = AgentConsoleFlag(false)
        let agent = makeAgent(driver, lock: url, present: { present.value }, output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver && output.listening == 1 })
        output.choose("AirPodsUID")
        output.choose(builtInUID)
        #expect(await until { outputMarker() == nil })
        #expect(await replug(driver, present, agent))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(output.sets.isEmpty)
        #expect(output.current == builtInUID)
        await stop(run)
    }

    @Test("(d) switching to the Symphony when it connects is off: no switch, marker cleared")
    func preferenceOffNoSwitch() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        UserDefaults.standard.set(false, forKey: OutputReturn.autoSwitchKey)
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        let present = AgentConsoleFlag(false)
        let agent = makeAgent(driver, lock: url, present: { present.value }, output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        #expect(await replug(driver, present, agent))
        #expect(await until { outputMarker() == nil })
        #expect(output.sets.isEmpty)
        #expect(output.current == builtInUID)
        await stop(run)
    }

    @Test("(e) no marker (the window was closed at the unplug, macOS moved the output): the agent never sets the output or listens")
    func noMarkerNeverSwitches() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        let present = AgentConsoleFlag(false)
        let agent = makeAgent(driver, lock: url, present: { present.value }, output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        #expect(await replug(driver, present, agent))
        // The cable out and in again.
        present.value = false
        let last = agent.state
        #expect(last != nil)
        #expect(await replug(driver, present, agent, fresh: 2))
        #expect(output.sets.isEmpty)
        #expect(output.adds == 0)
        await stop(run)
    }

    @Test("(f) a coreaudiod restart is not an unplug: no marker from the window, and the same driver instance never switches")
    func coreAudioRestartNeverSwitches() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        // The window: the Symphony's old ID vanished, but a device with its
        // UID is listed under a new ID.
        let (window, tb) = windowState(driver)
        window.outputReturn = OutputReturn(defaults: .standard, system: output.system)
        driver.connect(audioDeviceID: 0)
        _ = tb.probeEndpoint()
        window.noteOutputMovedToBuiltIn(symphonyUID: symphonyUID, transport: .thunderbolt,
                                        stillListedUIDs: [symphonyUID], builtInUID: builtInUID,
                                        driverNonce: window.lastSeenDriverNonce)
        #expect(outputMarker() == nil)
        // A marker on this driver instance (as if one were left): the
        // agent, first seeing that same instance, never switches.
        windowMovedOutputOnUnplug(driver, output)
        #expect(outputMarker() != nil)
        let stale = AgentStaleStates()
        let counter = Counter()
        let agent = makeAgent(driver, lock: url, counter: counter, audioDeviceCurrent: { !stale.contains($0) },
                              output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(await until { outputMarker() == nil }, "the same instance: the Symphony never left")
        #expect(output.sets.isEmpty)
        // Then a coreaudiod restart while owner, with a marker present (on
        // another instance): made again on the same instance, adopted, no switch.
        let other = FakeThunderboltDriver()
        other.simulateDriverRestart()
        windowMovedOutputOnUnplug(other, output)
        #expect(outputMarker() != nil)
        let before = try #require(counter.states.last)
        let connects = counter.connects
        stale.add(before)
        #expect(await until { counter.connects > connects && agent.phase == .ownerIdle && count(agent, .adopt) >= 1 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(output.sets.isEmpty)
        await stop(run)
    }

    @Test("(g) the window launches with a marker and the Symphony back and live: it switches once, writes nothing; not over USB")
    func windowLaunchSwitchesOnce() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        driver.simulateDriverRestart()
        let (window, _) = windowState(driver)
        window.outputReturn = OutputReturn(defaults: .standard, system: output.system)
        let mark = driver.sent.count
        window.applyOutputReturnIfOwed()
        window.applyOutputReturnIfOwed()
        #expect(output.sets == [symphonyUID])
        #expect(outputMarker() == nil)
        #expect(driver.sent.count == mark, "nothing written to the unit")
        window.outputReturn.stopWatching()
        // Over USB nothing is done with it.
        windowMovedOutputOnUnplug(driver, output)
        driver.simulateDriverRestart()
        let (usbWindow, _) = windowState(driver)
        usbWindow.outputReturn = OutputReturn(defaults: .standard, system: output.system)
        usbWindow.transportType = .usb
        usbWindow.applyOutputReturnIfOwed()
        #expect(output.sets == [symphonyUID])
        #expect(outputMarker() != nil)
        usbWindow.outputReturn.stopWatching()
    }

    @Test("(h) the marker survives the window quitting and the agent restarting")
    func markerSurvivesAgentRestart() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        let present = AgentConsoleFlag(false)
        let first = makeAgent(driver, lock: url, present: { present.value }, output: output)
        let firstRun = Task { await first.run() }
        #expect(await until { first.phase == .noDriver && output.listening == 1 })
        await stop(firstRun)
        #expect(output.listening == 0, "removed exactly as added when the process ends")
        #expect(outputMarker() != nil)
        let second = makeAgent(driver, lock: url, present: { present.value }, output: output)
        let run = Task { await second.run() }
        #expect(await until { second.phase == .noDriver && output.listening == 1 })
        #expect(await replug(driver, present, second))
        #expect(await until { output.sets == [symphonyUID] })
        #expect(outputMarker() == nil)
        await stop(run)
        #expect(output.unmatchedRemoves == 0)
    }

    @Test("a session not at the screen never switches the output")
    func offConsoleNeverSwitches() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        driver.simulateDriverRestart()
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let agent = makeAgent(driver, lock: url, onConsole: { false }, output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .offConsole })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(output.sets.isEmpty)
        #expect(outputMarker() != nil)
        await stop(run)
    }

    @Test("each output-return decision leaves its notice line")
    func outputReturnLogLines() throws {
        let suiteName = "maestro-output-return-log-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let output = FakeMacOutput()
        var lines: [String] = []
        func make(setWorks: Bool = true) -> OutputReturn {
            var system = output.system
            if !setWorks { system.setDefaultOutput = { _ in false } }
            let made = OutputReturn(defaults: defaults, system: system)
            made.note = { lines.append($0) }
            return made
        }
        let marker = OutputReturnMarker(builtInUID: "BuiltIn", symphonyUID: "Sym", driverNonce: 0xAB)
        func run(_ expected: String, setWorks: Bool = true, autoSwitch: Bool = true, current: String = "BuiltIn",
                 nonce: UInt64 = 0xCD) {
            lines = []
            output.current = "BuiltIn"   // Maestro has just chosen it
            let returner = make(setWorks: setWorks)
            returner.record(marker)
            defaults.set(autoSwitch, forKey: OutputReturn.autoSwitchKey)
            output.current = current
            returner.applyOnSymphonyReturn(symphonyUID: "Sym", nonce: nonce)
            returner.stopWatching()
            #expect(lines.first == "marker recorded: Maestro moved the output from Sym to BuiltIn (driver ab); it goes back when the Symphony returns")
            #expect(Array(lines.dropFirst()) == expected.components(separatedBy: "\n"), "\(lines)")
        }
        run("marker cleared: used\nswitched back: default output BuiltIn → Sym")
        run("marker cleared: used\nswitch back FAILED: the default output could not be set to Sym; it stays BuiltIn",
            setWorks: false)
        run("marker cleared: preference off (Automatically switch to Symphony when connected)", autoSwitch: false)
        run("marker cleared: same driver instance as at the move (ab); the Symphony never left", nonce: 0xAB)
        run("marker cleared: not built-in any more: the output is AirPods, not BuiltIn", current: "AirPods")
        // Another output chosen by hand, seen by the listener.
        lines = []
        output.current = "BuiltIn"
        let watcher = make()
        watcher.record(marker)
        output.choose("AirPods")
        #expect(lines.last == "marker cleared: another output chosen: AirPods")
        watcher.stopWatching()
    }

    // MARK: Review of 8c76bcd: the device, the driver instance, the window's device list

    @Test("a different ThunderBridge Symphony returns: no switch, the marker waits for its own; its own then switches")
    func otherSymphonyKeepsMarker() throws {
        let suiteName = "maestro-output-return-uid-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let output = FakeMacOutput()
        output.current = "BuiltIn"
        let returner = OutputReturn(defaults: defaults, system: output.system)
        returner.note = { _ in }
        returner.record(OutputReturnMarker(builtInUID: "BuiltIn", symphonyUID: "S1", driverNonce: 0xA))
        #expect(!returner.applyOnSymphonyReturn(symphonyUID: "S2", nonce: 0xB))
        #expect(output.sets.isEmpty)
        #expect(returner.marker != nil, "kept for S1")
        #expect(returner.applyOnSymphonyReturn(symphonyUID: "S1", nonce: 0xC))
        #expect(output.sets == ["S1"])
        #expect(returner.marker == nil)
        returner.stopWatching()
    }

    @Test("an unknown driver instance on either side: no switch, the marker cleared")
    func unknownNonceNeverSwitches() throws {
        let suiteName = "maestro-output-return-nonce-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let output = FakeMacOutput()
        for (moved, returning) in [(UInt64?.none, UInt64?.some(0xB)), (UInt64?.some(0xA), UInt64?.none),
                                   (UInt64?.none, UInt64?.none)] {
            output.current = "BuiltIn"
            let returner = OutputReturn(defaults: defaults, system: output.system)
            returner.note = { _ in }
            returner.record(OutputReturnMarker(builtInUID: "BuiltIn", symphonyUID: "S1", driverNonce: moved))
            #expect(!returner.applyOnSymphonyReturn(symphonyUID: "S1", nonce: returning))
            #expect(output.sets.isEmpty, "\(String(describing: moved)) \(String(describing: returning))")
            #expect(returner.marker == nil, "cleared, so it never lingers")
            returner.stopWatching()
        }
    }

    @Test("the agent on a driver that reports no instance: no switch, the marker cleared")
    func agentUnknownNonceNeverSwitches() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        #expect(outputMarker()?.driverNonce != nil)
        driver.simulateDriverRestart()
        driver.reportsMixerInstance = false
        let agent = makeAgent(driver, lock: url, output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle || agent.phase == .adopt })
        #expect(await until { outputMarker() == nil })
        #expect(output.sets.isEmpty)
        await stop(run)
    }

    @Test("a process that finds a marker while another output is chosen clears it at once")
    func markerClearedAtStartWhenOutputChanged() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let driver = FakeThunderboltDriver()
        let output = FakeMacOutput()
        windowMovedOutputOnUnplug(driver, output)
        output.current = "AirPodsUID"   // chosen while no Maestro process watched
        let addsBefore = output.adds
        let agent = makeAgent(driver, lock: url, present: { false }, output: output)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .noDriver })
        #expect(outputMarker() == nil, "cleared when the agent took the lock, before any return")
        #expect(output.adds == addsBefore, "no listener for a marker that is gone")
        await stop(run)
    }

    /// A window whose device-list handler sees `devices` (the fakes) and the
    /// Mac's default output `defaultID`; built-in is device 50.
    @MainActor
    private final class WindowDevices {
        var devices: [CoreAudioDeviceConnection.DiscoveredSymphonyIO] = []
        var defaultID: AudioDeviceID = 0
        var sets: [AudioDeviceID] = []
        var uids: [AudioDeviceID: String] = [50: "BuiltInSpeakerDevice"]
        var seams: AppState.OutputDeviceSeams {
            var seams = AppState.OutputDeviceSeams()
            seams.discover = { self.devices }
            seams.currentDefaultOutput = { self.defaultID }
            seams.builtInOutput = { 50 }
            seams.setDefaultOutput = { id in self.sets.append(id); self.defaultID = id; return true }
            seams.deviceUID = { self.uids[$0] }
            seams.reconnect = { _ in }
            return seams
        }
    }

    private func symphonyDevice(_ id: AudioDeviceID) -> CoreAudioDeviceConnection.DiscoveredSymphonyIO {
        CoreAudioDeviceConnection.DiscoveredSymphonyIO(audioDeviceID: id, identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                                      transportType: .thunderbolt, name: "Symphony I/O")
    }

    /// A window connected over ThunderBridge (device 10) with the Mac's output
    /// on `defaultID`, its device tracking seeded as at launch.
    private func trackingWindow(_ driver: FakeThunderboltDriver, _ devices: WindowDevices,
                                _ output: FakeMacOutput) -> AppState {
        let (window, tb) = windowState(driver)
        driver.connect(audioDeviceID: 0)
        _ = tb.probeEndpoint()
        window.outputReturn = OutputReturn(defaults: .standard, system: output.system)
        window.outputReturn.note = { _ in }
        window.outputDevices = devices.seams
        devices.devices = [symphonyDevice(10)]
        window.seedDeviceTracking()
        return window
    }

    @Test("the window, through its device-list handler: the Symphony as the output, unplugged: built-in and a marker on its driver instance")
    func windowUnplugRecordsMarker() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let driver = FakeThunderboltDriver()
        let devices = WindowDevices()
        devices.defaultID = 10
        let output = FakeMacOutput()
        let window = trackingWindow(driver, devices, output)
        // Unplugged: Core Audio first picks some device, and may tell the
        // default-output listener before the device-list handler runs.
        devices.devices = []
        devices.defaultID = 77
        output.current = "BuiltInSpeakerDevice"
        window.noteDefaultOutputChanged()
        window.handleHardwareDeviceListChanged()
        #expect(devices.sets == [50])
        let marker = try #require(outputMarker())
        #expect(marker.builtInUID == "BuiltInSpeakerDevice" && marker.symphonyUID == symphonyUID)
        #expect(marker.driverNonce == window.lastSeenDriverNonce && marker.driverNonce != nil)
        window.outputReturn.stopWatching()
    }

    @Test("(5a) the output moved off the Symphony by hand while it stays connected, then unplugged: no move, no marker")
    func windowChoiceBeforeUnplugIsKept() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let driver = FakeThunderboltDriver()
        let devices = WindowDevices()
        devices.defaultID = 10
        let output = FakeMacOutput()
        let window = trackingWindow(driver, devices, output)
        // AirPods chosen; the Symphony is still connected.
        devices.defaultID = 30
        window.noteDefaultOutputChanged()
        #expect(window.knownDefaultOutputDeviceID == 30)
        devices.devices = []
        window.handleHardwareDeviceListChanged()
        #expect(devices.sets.isEmpty, "the output stays on AirPods")
        #expect(outputMarker() == nil)
        window.outputReturn.stopWatching()
    }

    @Test("(5b) coreaudiod restarts with the window open: no marker; and a marker on that driver instance never switches")
    func windowCoreAudioRestartNeverSwitches() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let driver = FakeThunderboltDriver()
        let devices = WindowDevices()
        devices.defaultID = 10
        let output = FakeMacOutput()
        let window = trackingWindow(driver, devices, output)
        // Every device gets a new ID; the Symphony is listed again as 20.
        devices.devices = [symphonyDevice(20)]
        devices.defaultID = 0
        window.noteDefaultOutputChanged()
        window.handleHardwareDeviceListChanged()
        #expect(outputMarker() == nil, "a restart is not an unplug")
        output.current = "BuiltInSpeakerDevice"
        window.applyOutputReturnIfOwed()
        #expect(output.sets.isEmpty)
        // A marker on this same driver instance (as if one were left).
        window.outputReturn.record(OutputReturnMarker(builtInUID: "BuiltInSpeakerDevice", symphonyUID: symphonyUID,
                                                      driverNonce: window.lastSeenDriverNonce))
        window.applyOutputReturnIfOwed()
        #expect(output.sets.isEmpty)
        #expect(outputMarker() == nil, "cleared only")
        window.outputReturn.stopWatching()
    }

    @Test("the marker: one dictionary, devices by UID, the driver instance as hex; anything else is no marker")
    func markerFormat() {
        let marker = OutputReturnMarker(builtInUID: "B", symphonyUID: "S", driverNonce: 0xFEDC_BA98_7654_3211,
                                        movedAt: Date(timeIntervalSince1970: 0))
        #expect(marker.plist["driverNonce"] as? String == "fedcba9876543211")
        #expect(OutputReturnMarker(plist: marker.plist) == marker)
        #expect(OutputReturnMarker(plist: ["builtInUID": "B"]) == nil)
        #expect(OutputReturnMarker(plist: ["builtInUID": "B", "symphonyUID": "S", "driverNonce": "zz"]) == nil)
        #expect(OutputReturnMarker(plist: "x") == nil)
    }

    @Test("window restore, quit, the agent adopts in between, reopen: adopted")
    func windowQuitAgentAdoptReopen() async throws {
        let restore = restoringDefaults()
        defer { restore() }
        let url = try scratchLock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        saveState(AppState())
        let store = DeviceSettingsStore()
        let driver = FakeThunderboltDriver()
        let stamp = try await restoredAndQuit(driver, store: store, url: url)
        // The agent takes the lock after the quit and adopts (writes nothing).
        let agent = makeAgent(driver, lock: url, store: store)
        let run = Task { await agent.run() }
        #expect(await until { agent.phase == .ownerIdle })
        #expect(agent.history.contains(.adopt) || agent.history.contains(.fresh) == false)
        agent.requestYield()
        #expect(await until { agent.phase == .guiOwned || agent.phase == .waitingForLock })
        let lock = try #require(await takeLock(url))
        let sent = driver.sent.count, events = driver.log.count
        let window = await openWindow(driver, store: store, lock: lock)
        #expect(window.lastLaunchDecision == .adopted(stamp))
        #expect(await healthPasses(window, 4))
        #expect(driver.sent.count == sent)
        #expect(cardWrites(driver.log[events...]) == 0)
        window.stopThunderboltHealthCheck()
        await stop(run)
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

/// A settable thread-safe Bool for the console tests.
final class AgentConsoleFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(_ value: Bool) { flag = value }
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

/// States whose Core Audio device ID has gone stale (a coreaudiod restart).
@MainActor
final class AgentStaleStates {
    private var ids: Set<ObjectIdentifier> = []
    func add(_ state: AppState) { ids.insert(ObjectIdentifier(state)) }
    func contains(_ state: AppState) -> Bool { ids.contains(ObjectIdentifier(state)) }
}

/// A settable thread-safe value for the agent tests.
final class AgentConsoleValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Records the Mac-control listener calls a state makes, and which devices
/// are still in Core Audio's list.
final class AgentListenerRecorder: @unchecked Sendable {
    struct Event { let add: Bool; let device: AudioObjectID; let selector: AudioObjectPropertySelector }
    private let lock = NSLock()
    private var alive: Set<AudioObjectID> = []
    private var recorded: [Event] = []
    var events: [Event] { lock.withLock { recorded } }
    func setAlive(_ ids: Set<AudioObjectID>) { lock.withLock { alive = ids } }
    var hal: ASPListenerHAL {
        ASPListenerHAL(
            add: { [self] device, address, _, _ in
                lock.withLock { recorded.append(Event(add: true, device: device, selector: address.mSelector)) }
                return noErr
            },
            remove: { [self] device, address, _, _ in
                lock.withLock { recorded.append(Event(add: false, device: device, selector: address.mSelector)) }
                return noErr
            },
            deviceExists: { [self] device in lock.withLock { alive.contains(device) } })
    }
    func adds(_ device: AudioObjectID) -> [AudioObjectPropertySelector] {
        events.filter { $0.add && $0.device == device }.map(\.selector)
    }
    func removes(_ device: AudioObjectID) -> [AudioObjectPropertySelector] {
        events.filter { !$0.add && $0.device == device }.map(\.selector)
    }
    /// Removals with no listener outstanding for that device and selector.
    func unmatchedRemoves() -> [Event] {
        var outstanding: [String: Int] = [:]
        var unmatched: [Event] = []
        for event in events {
            let key = "\(event.device)/\(event.selector)"
            if event.add {
                outstanding[key, default: 0] += 1
            } else if outstanding[key, default: 0] > 0 {
                outstanding[key, default: 0] -= 1
            } else {
                unmatched.append(event)
            }
        }
        return unmatched
    }
}

/// The Mac's default output in memory: what is chosen, what Maestro set,
/// and the default-output listeners added and removed.
final class FakeMacOutput: @unchecked Sendable {
    private final class Token {}
    var current: String? = "BuiltInSpeakerDevice"
    private(set) var sets: [String] = []
    private(set) var adds = 0
    private(set) var removes = 0
    private(set) var unmatchedRemoves = 0
    private var handlers: [ObjectIdentifier: @MainActor () -> Void] = [:]
    var listening: Int { handlers.count }

    /// Held strongly: an agent made with the default fake keeps it.
    var system: OutputReturn.System {
        OutputReturn.System(
            defaultOutputUID: { self.current },
            setDefaultOutput: { uid in
                self.sets.append(uid)
                self.current = uid
                // Core Audio tells every listener, Maestro's own included.
                let pending = Array(self.handlers.values)
                Task { @MainActor in for handler in pending { handler() } }
                return true
            },
            addDefaultOutputListener: { handler in
                let token = Token()
                self.adds += 1
                self.handlers[ObjectIdentifier(token)] = handler
                return token
            },
            removeDefaultOutputListener: { token in
                self.removes += 1
                if self.handlers.removeValue(forKey: ObjectIdentifier(token)) == nil { self.unmatchedRemoves += 1 }
            })
    }

    /// Someone picks an output in Sound settings or the menu bar.
    @MainActor func choose(_ uid: String) {
        current = uid
        for handler in Array(handlers.values) { handler() }
    }
}
