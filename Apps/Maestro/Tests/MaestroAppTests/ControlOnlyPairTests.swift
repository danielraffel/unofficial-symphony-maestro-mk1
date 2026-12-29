import Foundation
import Observation
import Testing
import XPC
import os
import MaestroCore
@testable import MaestroApp
@testable import MaestroDevice

/// Hold a reply after the fixture has seen the request. Cancellation alone
/// doesn't release the reply, as with a request already sent to the helper.
@MainActor private final class ReplyHold {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func pause() async {
        entered = true
        guard !released else { return }
        Task {
            try await Task.sleep(for: .seconds(5))
            if !released { Issue.record("Timed out with a held reply"); release() }
        }
        await withCheckedContinuation { continuation = $0 }
    }

    func wait() async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !entered && ContinuousClock.now < deadline { await Task.yield() }
        try #require(entered)
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

/// Which Symphony the running test action belongs to. Tasks it starts inherit it.
private enum Acting { @TaskLocal static var unit: Int? }

@MainActor private final class PairBus {
    var crossed: [String] = []
    /// Every request yields up to this often, so that the units' requests interleave.
    var delay: () -> Int = { 0 }
    let units = [ControlFixture(), ControlFixture()]
    var ids: [UInt64] = [12, 11]
    var ports: [UInt32] = [10, 20]
    var tokens: [UInt64] = [101, 202]
    var ready = [true, true]
    var meters = [true, true]
    var listed = [1, 0]
    var selected: UInt64?
    var version: UInt64 = 17
    var audio = false, failed = false, missing = false, active = false
    var receipt = ControlOnlySelectionResult.accepted
    var dropRequest = false
    var requests = [[UInt64: UInt16]]()
    var created = [UInt64]()
    var holdBytes: [[UInt8]] = [[2, 1], [2, 2]]
    var statusCount = 0, rejected = 0, picks = 0
    var holds = [Int: (op: UInt8, write: Bool, hold: ReplyHold)]()
    var receiptHold: ReplyHold?
    var statusHold: ReplyHold?
    weak var owner: PairPeer?
    var time: TimeInterval = 0

    init() {
        units[1].identity = 0x5678
        units[1].hpLevels = [11, 12]
        units[1].headphones = 0x10
        units[1].meterBytes = Data((0..<32).flatMap { i -> [UInt8] in [UInt8(i), i == 1 || i == 8 ? 0xa0 : 0x20] })
        units[1].gain = 51
        units[1].bankSources = [2, 1]
    }

    func state(enabled: Bool = true) -> AppState {
        let state = AppState(defaults: units[0].defaults)
        state.controlOnlyPairEnabled = enabled
        state.launchDiscoveryOperation = { [] }
        state.launchPCIIsPresent = { false }
        state.controlOnlyDiscovery = { true }
        state.controlOnlyTransport = { PairPeer(self) }
        state.controlOnlyNow = { self.time }
        state.usbMeterWindowVisible = { true }
        state.launchDiscoveryPending = true
        return state
    }

    func start() async -> AppState {
        let state = state()
        await state.completeLaunchDiscovery()
        await settle(state)
        return state
    }

    func settle(_ state: AppState) async {
        await state.controlOnlySession.refreshTask?.value
        await state.secondControlOnlySession?.refreshTask?.value
    }

    func hold(_ index: Int, _ op: UInt8, write: Bool = false) -> ReplyHold {
        let hold = ReplyHold()
        holds[index] = (op, write, hold)
        return hold
    }

    func pause(_ index: Int, _ op: UInt8, write: Bool) async {
        if let pending = holds[index], pending.op == op, pending.write == write {
            holds[index] = nil
            await pending.hold.pause()
        }
    }

    func status(current: Int? = nil) -> XPCHelperVersionReply {
        let current = current ?? listed.first(where: { ready[$0] })
        let rows = listed.map { i in
            let pid = units[i].pid
            return ControlOnlyUnitInfo(registryID: ids[i], locationID: ports[i], productID: pid,
                mode: USBMode(productID: pid)!, isCurrent: current == i,
                session: version >= 17 ? .init(state: ready[i] ? .ready : .opening,
                    attachment: UInt64(i + 1), sessionToken: ready[i] ? tokens[i] : 0,
                    refusedRequests: units[i].refusalCount, identity: ready[i] ? units[i].identity : nil, firmware: ready[i] ? "4.5.6" : nil, meters: meters[i]) : nil)
        }
        return XPCHelperVersionReply(version: version, followFrontPanel: false,
            controlOnlyProductID: current.map { units[$0].pid },
            controlOnlyMode: current.flatMap { USBMode(productID: units[$0].pid) },
            controlOnlyIdentity: current.flatMap { units[$0].identity },
            controlOnlyHeadphonesAndInserts: true, controlOnlyMainOutputFormat: true,
            controlOnlyMainOutputClears: true, controlOnlyMonitor: true, controlOnlyMeters: current.map { meters[$0] } ?? false,
            token: current.map { tokens[$0] } ?? 0, controlOnlyUnits: rows,
            controlOnlyCurrentRegistryID: current.map { ids[$0] }, controlOnlySelectedRegistryID: selected,
            controlOnlyListingFailed: failed, controlOnlyPairSupported: version >= 17,
            controlOnlyPairActive: active, controlOnlyAudioPresent: audio)
    }
}

@MainActor private final class PairPeer: ControlOnlyPairDiscovery {
    let bus: PairBus
    nonisolated let epoch = OSAllocatedUnfairLock(initialState: UInt64(0))
    nonisolated var helperEpoch: UInt64 { epoch.withLock { $0 } }
    nonisolated let isConnected = true
    private var token: UInt64 = 0
    nonisolated init(_ bus: PairBus) { self.bus = bus }

    func helperVersionInfo() async -> XPCHelperVersionReply? {
        bus.statusCount += 1
        if bus.missing { return nil }
        let info = bus.status()
        if token == 0 { token = info.token }
        if let hold = bus.statusHold { bus.statusHold = nil; await hold.pause() }
        return info
    }

    func requestSessions(for info: XPCHelperVersionReply, epoch: UInt64) async -> ControlOnlySelectionResult {
        bus.owner = self
        bus.requests.append(info.eligiblePair ?? [:])
        if !bus.dropRequest { bus.active = bus.receipt != .refused }
        if let hold = bus.receiptHold { bus.receiptHold = nil; await hold.pause() }
        return bus.receipt
    }

    func connection(for row: ControlOnlyUnitInfo, in info: XPCHelperVersionReply, epoch: UInt64) -> ControlOnlyConnection? {
        guard bus.active, let index = bus.ids.firstIndex(of: row.registryID), let token = row.session?.sessionToken else { return nil }
        let peer = PairPeer(bus)
        peer.token = token
        bus.created.append(token)
        return ControlOnlyConnection(info: bus.status(current: index), transport: peer)
    }

    func selectControlOnlyUnit(registryID: UInt64) async -> Bool { bus.picks += 1; return false }

    private func endpoint(_ op: UInt8) throws -> Int {
        let owner = bus.tokens.firstIndex(of: token)
        if let actor = Acting.unit, let owner, actor != owner { bus.crossed.append(String(format: "%02x for %d reached %d", op, actor, owner)) }
        guard let i = owner, bus.ready[i], bus.listed.contains(i) else {
            bus.rejected += 1
            throw DeviceConnectionError.notConnected
        }
        return i
    }

    func sendControlOnlyGetProperty(bRequest op: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        let i = try endpoint(op)
        let reply = try bus.units[i].read(op, value: wValue, index: wIndex, length: dataLength)
        for _ in 0..<bus.delay() { await Task.yield() }
        await bus.pause(i, op, write: false)
        if op == 0xde {
            return XPCPropertyReply(status: 0, data: Data(reply.data.prefix(2)) + Data(bus.holdBytes[i]))
        }
        return reply
    }

    func readHeadphoneAssignmentForEdit() async throws -> XPCPropertyReply {
        try await sendControlOnlyGetProperty(bRequest: 0x54, wValue: 0, wIndex: 0, dataLength: 1)
    }

    func sendControlOnlySetProperty(bRequest op: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        let i = try endpoint(op)
        let write: (UInt8, UInt16, UInt16, Data) throws -> Void = bus.units[i].sendControlOnlySetProperty
        try write(op, wValue, wIndex, data)
        for _ in 0..<bus.delay() { await Task.yield() }
        await bus.pause(i, op, write: true)
    }

    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws { throw DeviceConnectionError.notConnected }
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply { throw DeviceConnectionError.notConnected }
    func getSoftwareMeterLevels() async -> (Float, Float)? { nil }
    nonisolated func setSwReturnMute(_ muted: Bool) {}
    nonisolated func setSwReturnLevel(_ dB: Double) {}
    nonisolated func setSwReturnProcessing(_ enabled: Bool) {}
    nonisolated func resetAudioOutput() {}
    nonisolated func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {}
}

extension StandardDefaultsSuites {
@MainActor @Suite(.serialized)
struct ControlOnlyPairTests {
    private func page(_ state: AppState, _ index: Int) throws -> ControlOnlyPage {
        let session = try #require(state.controlOnlySession(for: index == 0 ? .a : .b))
        return try #require(ControlOnlyPage(state, session: session))
    }

    @Test(arguments: [0, 1], [false, true])
    func independentReads(held: Int, remove: Bool) async throws {
        let bus = PairBus()
        let other = 1 - held
        let hold = bus.hold(held, 0xc3)
        defer { hold.release() }
        let state = bus.state()
        await state.completeLaunchDiscovery()
        let primary = try #require(state.controlOnly)
        let stalled = try page(state, held)
        let refresh = try #require(stalled.session.refreshTask)
        try await hold.wait()
        let running = try page(state, other)
        await running.session.refreshTask?.value
        let before = bus.units[held].events
        let otherPage = try page(state, other)
        let row = try #require(otherPage.settings[.loopSync])
        await otherPage.edit(row, to: 0).value
        #expect(bus.units[other].star == 0 && bus.units[held].star == 1)
        let events = bus.units.map(\.events)
        let revisions = running.session.rows.map(\.revision)
        let count = bus.statusCount
        for i in 0..<10 {
            state.selectControlOnlyUnit(state.controlOnlyUnits[i % 2])
            #expect(state.controlOnlySettingsSession === state.controlOnlySession(for: i % 2 == 0 ? .a : .b))
            #expect(state.device === primary && state.controlOnly === primary && primary.token == 101)
        }
        #expect(bus.statusCount == count && bus.picks == 0 && bus.units.map(\.events) == events)
        #expect(running.session.rows.map(\.revision) == revisions && bus.units[held].events == before)
        await state.pollControlOnlyPresence()
        #expect(bus.statusCount == count + 1 && bus.requests.count == 1 && bus.created == [101, 202])
        #expect(bus.owner != nil && stalled.session.busy && !running.session.busy)
        if remove {
            bus.listed = [other]
            await state.pollControlOnlyPresence()
            await bus.settle(state)
            #expect(state.controlOnlySession === running.session && state.controlOnly === running.unit)
            #expect(state.secondControlOnlySession == nil && bus.owner == nil)
        }
        hold.release()
        await refresh.value
        #expect(bus.rejected == 0)
        #expect(try page(state, remove ? 0 : other).settings[.loopSync]?.value == 0)
        if remove {
            #expect(stalled.session.rows.isEmpty && stalled.unit.hardwareWriteGate?.allowsWrites == false)
        } else {
            #expect(state.controlOnly === primary && state.device === primary)
            #expect(try page(state, 0).reading(.headphone2Level) == 38)
            #expect(try page(state, 1).reading(.headphone2Level) == 12)
            #expect(try page(state, held).settings[.loopSync]?.value == 1)
            #expect(state.unitAIdentity == 0x1234 && state.secondControlOnlySession?.report?.controlOnlyIdentity == 0x5678)
        }
    }
    @Test
    func staleWriteStopsWhenItsUnitLeaves() async throws {
        let bus = PairBus()
        let state = await bus.start()
        let held = bus.hold(1, 0x53, write: true)
        let p = try page(state, 1)
        let row = try #require(p.settings[.loopSync])
        let edit = p.edit(row, to: 0)
        try await held.wait()
        let writesA = bus.units[0].writes.count
        bus.listed = [0]
        await state.pollControlOnlyPresence()
        #expect(state.secondControlOnlySession == nil)
        held.release()
        await edit.value
        #expect(bus.units[0].writes.count == writesA)
        #expect(bus.units[1].writes.filter { $0.op == 0x53 }.count == 1)
        #expect(state.controlOnly?.hardwareWriteGate?.allowsWrites == true)
    }

    @Test
    func listedSetAndModeChangesRequestAgain() async throws {
        let bus = PairBus()
        let state = await bus.start()
        #expect(bus.requests.count == 1)
        bus.listed = [0]
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlyPair == nil)
        bus.units[1].pid = ApogeeUSB.SymphonyIO.pidStandalone
        bus.listed = [1, 0]
        await state.pollControlOnlyPresence()
        #expect(bus.requests.count == 2)
        #expect(state.controlOnlyUnits.count == 2)
        #expect(state.controlOnlyUnits.contains { $0.mode == .standalone })
    }

    @Test
    func oneUnitNeverReadyStillBindsTheReadyUnit() async throws {
        let bus = PairBus()
        bus.ready = [true, false]
        let state = await bus.start()
        #expect(state.controlOnly != nil)
        #expect(state.secondControlOnlySession == nil)
        #expect(state.isControlOnlyUnit)
        #expect(state.controlOnlyUnits.count == 2)
        #expect(state.controlOnlyUnits.contains { $0.session?.state == .opening })
    }

}
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test
    func refusedPairFallsBackOnceToSingleton() async throws {
        let bus = PairBus()
        bus.receipt = .refused
        let state = await bus.start()
        #expect(state.controlOnlyPair == nil)
        #expect(state.controlOnly != nil)
        #expect(bus.requests.count == 1)
        await state.pollControlOnlyPresence()
        #expect(bus.requests.count == 1)
    }

    @Test
    func secondUnitCanBeReadyAlone() async throws {
        let bus = PairBus()
        bus.ready = [false, true]
        let state = await bus.start()
        #expect(state.isControlOnlyUnit)
        #expect(state.controlOnly == nil)
        #expect(state.secondControlOnlySession != nil)
        #expect(state.selectedUnit == .b)
        let page = try page(state, 1)
        #expect(page.unit.token == 202)
        #expect(page.reading(.headphone2Level) == 12)
    }

    @Test
    func everySettingWritesOnlyToItsSession() async throws {
        let bus = PairBus()
        let state = await bus.start()
        let keys: [ControlOnlyKey] = [.loopSync, .bank(1), .headphone(1), .speakerSwitch(.mute)]
        for index in 0..<2 {
            for key in keys {
                let p = try page(state, index)
                #expect(p.unit.token == (index == 0 ? 101 : 202))
                guard let row = p.settings[key], let next = row.choices.first(where: { $0.0 != row.value && !row.unavailable.contains($0.0) }) else { continue }
                let before = bus.units[index].writes.count
                let otherBefore = bus.units[1 - index].writes.count
                await p.edit(row, to: next.0).value
                #expect(bus.units[index].writes.count > before, "\(key) was not written on Symphony \(index + 1)")
                #expect(bus.units[1 - index].writes.count == otherBefore, "\(key) crossed onto Symphony \(2 - index)")
            }
        }
    }

    @Test
    func remapKeepsSessionsWithTokensAndDropsOldGeneration() async throws {
        let bus = PairBus()
        let state = await bus.start()
        let oldB = try #require(state.secondControlOnlySession)
        let held = bus.hold(1, 0x53, write: true)
        let p = try page(state, 1)
        let row = try #require(p.settings[.loopSync])
        let edit = p.edit(row, to: 0)
        try await held.wait()
        bus.ports = [20, 10]
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlySession === oldB)
        #expect(state.controlOnly === p.unit)
        #expect(state.selectedUnit == .b || state.selectedUnit == .a)
        #expect(bus.rejected == 0)
        bus.tokens[1] = 303
        bus.ready[1] = true
        await state.pollControlOnlyPresence()
        #expect(state.secondControlOnlySession?.attachmentToken == 303 || state.controlOnlySession.attachmentToken == 303)
        held.release()
        await edit.value
        #expect(bus.units[0].writes.allSatisfy { $0.op != 0x53 })
    }

    @Test
    func staleHeadphoneReadStopsBeforeSecondTransfer() async throws {
        let bus = PairBus()
        let state = await bus.start()
        let held = bus.hold(1, 0x54, write: false)
        let p = try page(state, 1)
        let row = try #require(p.settings[.headphone(1)])
        let before = bus.units[1].events.count
        let edit = p.edit(row, to: 1)
        try await held.wait()
        bus.listed = [0]
        await state.pollControlOnlyPresence()
        held.release()
        await edit.value
        let events = bus.units[1].events.dropFirst(before)
        #expect(events.filter { if case .get(let transfer) = $0 { return transfer.op == 0x54 }; return false }.count == 1)
    }

    @Test
    func staleMultiWriteStopsAfterRemoval() async throws {
        let bus = PairBus()
        let state = await bus.start()
        let held = bus.hold(1, 0x54, write: true)
        let p = try page(state, 1)
        let row = try #require(p.settings[.headphone(1)])
        let beforeB = bus.units[1].writes.count
        let beforeA = bus.units[0].writes.count
        let edit = p.edit(row, to: 1)
        try await held.wait()
        bus.listed = [0]
        await state.pollControlOnlyPresence()
        held.release()
        await edit.value
        #expect(bus.units[1].writes[beforeB...].filter { $0.op == 0x54 }.count == 1)
        #expect(bus.units[1].writes[beforeB...].filter { $0.op == 0x31 }.isEmpty)
        #expect(bus.units[0].writes[beforeA...].filter { $0.op == 0x31 }.isEmpty)
    }

    @Test
    func helperSilenceRetiresPairAfterOneMiss() async throws {
        let bus = PairBus()
        let state = await bus.start()
        bus.missing = true
        #expect(await state.pollControlOnlyPresence() == ())
        #expect(state.controlOnlyPair != nil)
        #expect(await state.pollControlOnlyPresence() == ())
        #expect(state.controlOnlyPair == nil)
        #expect(state.secondControlOnlySession == nil)
        #expect(state.controlOnly?.hardwareWriteGate?.allowsWrites == false || state.controlOnly == nil)
    }

    @Test
    func audioTakesOverAndClearsBothSessions() async throws {
        let bus = PairBus()
        let state = await bus.start()
        let a = try #require(state.controlOnly)
        let b = try #require(state.secondControlOnlySession?.secondaryConnection)
        bus.audio = true
        state.launchDiscoveryOperation = { [] }
        state.launchDiscoveryPending = true
        await state.completeLaunchDiscovery()
        #expect(state.controlOnlyPair == nil)
        #expect(state.secondControlOnlySession == nil)
        #expect(a.hardwareWriteGate?.allowsWrites == false)
        #expect(b.hardwareWriteGate?.allowsWrites == false)
    }
}

// Found while auditing: rare arrivals, departures and lost replies.
extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test func symphony1LeavesAndIsNotLeftBehind() async throws {
        let bus = PairBus()
        let state = await bus.start()
        let old = try #require(state.controlOnly), other = try #require(state.secondControlOnlySession)
        bus.ready[0] = false; bus.tokens[0] = 303
        await state.pollControlOnlyPresence()
        #expect(state.controlOnly == nil && state.device == nil)
        #expect(old.hardwareWriteGate?.allowsWrites == false)
        #expect(state.secondControlOnlySession === other && state.connectionMode == .hardware)
        let waiting = state.controlOnlySession
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlySession === waiting, "a poll with nothing new replaces nothing")
        #expect(state.controlOnlyUnits.count == 2 && state.isControlOnlyUnit)
        bus.ready[0] = true
        await state.pollControlOnlyPresence()
        await bus.settle(state)
        #expect(state.controlOnly?.token == 303 && state.secondControlOnlySession === other)
    }

    @Test(arguments: [false, true]) func forgottenPairIsAskedForAgain(lost: Bool) async throws {
        let bus = PairBus()
        if lost { bus.receipt = .noReply; bus.dropRequest = true }
        let state = await bus.start()
        if !lost { bus.active = false; bus.tokens[1] = 303 }   // the helper saw one unit go and return between polls
        bus.receipt = .accepted; bus.dropRequest = false
        for _ in 0..<3 { bus.time += 2; await state.pollControlOnlyPresence() }
        await bus.settle(state)
        #expect(bus.active && bus.requests.count >= 2)
        #expect(state.controlOnly?.token == 101 && state.secondControlOnlySession?.secondaryConnection?.token == bus.tokens[1])
    }

    @Test func bothLeaveOneAfterTheOther() async throws {
        let bus = PairBus()
        let state = await bus.start()
        for i in 0..<2 { bus.ready[i] = false; bus.tokens[i] += 300; await state.pollControlOnlyPresence() }
        #expect(state.connectionMode == .disconnected && !state.isControlOnlyUnit)
        bus.ready[1] = true
        await state.pollControlOnlyPresence()
        #expect(state.connectionMode == .hardware && state.controlOnly == nil && state.secondControlOnlySession != nil)
        bus.ready[0] = true
        await state.pollControlOnlyPresence(); await bus.settle(state)
        #expect(state.controlOnly?.token == 401 && state.secondControlOnlySession?.secondaryConnection?.token == 502)
    }

    /// The single unit is Symphony 2 once the other one is switched on.
    @Test func refusalLeavesOneSession() async throws {
        let bus = PairBus()
        bus.listed = [1]
        let state = await bus.start()
        bus.listed = [1, 0]; bus.ready[0] = false; bus.receipt = .refused
        for _ in 0..<2 { await state.pollControlOnlyPresence(); await bus.settle(state) }
        #expect(state.controlOnlyPair == nil && state.secondControlOnlySession == nil && state.controlOnly?.token == 202)
        let row = try #require(try page(state, 0).settings[.loopSync])
        try await page(state, 0).edit(row, to: 0).value
        #expect(bus.units[1].star == 0 && bus.units[0].writes.isEmpty)
    }

    /// Changing the format first clears Mute. Once that has started, it finishes on its own unit.
    @Test(arguments: [false, true]) func formatChangeFinishesWhenNumbersSwap(fails: Bool) async throws {
        let bus = PairBus()
        for unit in bus.units { unit.mute = 1; unit.sum = 1; unit.supportsMonitor = true }
        let state = await bus.start()
        let old = try page(state, 1), row = try #require(old.settings[.mainFormat])
        let to = try #require(row.choices.first { $0.0 != row.value && $0.0 != 0 }?.0)
        let before = bus.units[0].writes.count
        if fails { bus.units[1].failWrite = 0x25 }
        let held = bus.hold(1, 0x27, write: true)
        let edit = Task { await Acting.$unit.withValue(1) { await old.edit(row, to: to).value } }
        try await held.wait()
        bus.ports = [20, 10]
        await state.pollControlOnlyPresence()
        #expect(state.controlOnlySession === old.session)
        held.release()
        await edit.value
        bus.time += 12; await state.pollControlOnlyPresence(); await bus.settle(state)
        #expect(bus.units[1].format == (fails ? row.value : to) && bus.units[1].mute == (fails ? 1 : 0))
        #expect(bus.units[0].writes.count == before && bus.units[0].mute == 1 && bus.crossed.isEmpty)
        #expect(!old.session.busy && old.session.formatWrites == nil)
        #expect(try page(state, 0).settings[.mainFormat] != nil)
    }

    @Test func rescanKeepsBothAndWritesNothing() async throws {
        let bus = PairBus()
        let state = await bus.start()
        let units = [state.controlOnly, state.secondControlOnlySession?.secondaryConnection], writes = bus.units.map(\.writes.count)
        await state.reconnectHardware(); await bus.settle(state)
        #expect(state.controlOnly === units[0] && state.secondControlOnlySession?.secondaryConnection === units[1])
        #expect(bus.units.map(\.writes.count) == writes && !state.isReconnecting)
        #expect(try page(state, 0).settings[.loopSync] != nil && page(state, 1).settings[.loopSync] != nil)
    }

    @Test func refusedPairIsTriedAgainLater() async throws {
        let bus = PairBus()
        bus.receipt = .refused
        let state = await bus.start()
        bus.receipt = .accepted
        bus.time += 2; await state.pollControlOnlyPresence()
        #expect(bus.requests.count == 1)
        bus.time += 12; await state.pollControlOnlyPresence(); await bus.settle(state)
        #expect(bus.requests.count == 2 && state.secondControlOnlySession != nil && state.controlOnly != nil)
    }
}

// Random use of both units, the same for each seed.
@MainActor private final class Dice {
    private var s: UInt64
    init(_ seed: UInt64) { s = seed &* 0x9E37_79B9_7F4A_7C15 | 1; for _ in 0..<8 { _ = roll(2) } }
    func roll(_ n: Int) -> Int { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Int((s >> 11) % UInt64(n)) }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    private func use(_ page: ControlOnlyPage, _ d: Dice) -> (name: String, run: @MainActor () async -> Void) {
        let rows = page.session.rows
        guard !rows.isEmpty else { return ("nothing", {}) }
        let row = rows[d.roll(rows.count)], value = row.choices[d.roll(row.choices.count)].0
        switch d.roll(13) {
        case 0..<5: return ("edit \(row.id)=\(value)", { await page.edit(row, to: value).value })
        case 5, 6:
            let levels = rows.filter {
                switch $0.key {
                case .channel(_, _, .gain), .channel(_, _, .trim): true
                case let .monitor(x): ControlOnlyMonitor.levels.contains(x)
                default: false
                }
            }
            guard !levels.isEmpty else { return ("nothing", {}) }
            let row = levels[d.roll(levels.count)], to = (0..<3).map { _ in row.choices[d.roll(row.choices.count)].0 }
            return ("drag \(row.id) \(to)", {
                guard let g = ControlOnlyLevelGesture(page: page, row: row) else { return }
                for v in to { g.send(v) }
                await g.finish()
            })
        case 7:
            let all = ControlOnlyMonitor.levels, sel = all[d.roll(all.count)], dB = -Double(d.roll(65)), knob = ControlOnlyKnobEdit()
            return ("knob \(ControlOnlyMonitor.label(sel)) \(dB)", {
                knob.begin(sel, page: page); knob.binding(sel, page: page).wrappedValue = dB
                await knob.end()?.value
            })
        case 8:
            let area: NavigationArea = d.roll(2) == 0 ? .input : .output
            return ("reset trims", { await page.state.resetControlOnlyTrims(area, on: page.unit, session: page.session) })
        case 10, 11:
            let poll = page.session.meterPoll
            let area = page.state.selectedArea
            return ("meter", { await poll?.tick(page.state, session: page.session, unit: page.unit, area: area) })
        case 12:
            return ("clear", { await page.state.clearMeters(on: page.unit, session: page.session)?.value })
        default: return ("read", { await page.state.refreshControlOnlySettings(page.unit, session: page.session) })
        }
    }

    private func values(_ session: ControlOnlySession) -> [String] { session.rows.map { "\($0.id)=\($0.value)" } }

    /// Used together, each Symphony gets exactly the writes it gets when it is used alone.
    @Test(arguments: 1...12) func togetherMatchesAlone(seed: UInt64) async throws {
        func run(_ only: Int?) async throws -> [([Transfer], [String], [ControlEvent])] {
            let bus = PairBus(), noise = Dice(seed + 900)
            bus.delay = { noise.roll(4) }
            if let only { bus.listed = [only] }
            let state = await bus.start(), dice = [Dice(seed), Dice(seed + 500)]
            let mine = only.map { [$0] } ?? [0, 1]
            state.selectedArea = .input
            bus.time = 3
            for _ in 0..<40 {
                bus.time += 0.1
                let tasks = try mine.map { i in
                    let page = try page(state, only == nil ? i : 0)
                    #expect(page.unit.token == bus.tokens[i])
                    let action = use(page, dice[i])
                    return Task { @MainActor in await Acting.$unit.withValue(i) { await action.run() } }
                }
                for t in tasks { await t.value }
            }
            #expect(bus.crossed.isEmpty && bus.rejected == 0)
            return try mine.map { i in
                (bus.units[i].writes, values(try page(state, only == nil ? i : 0).session), meterReads(bus.units[i]))
            }
        }
        let both = try await run(nil), alone = [try await run(0)[0], try await run(1)[0]]
        for i in 0..<2 {
            #expect(both[i].0.count > 10)
            #expect(both[i].2 == alone[i].2)
            #expect(both[i].0 == alone[i].0, "Symphony \(i + 1) was written differently")
            #expect(both[i].1 == alone[i].1, "Symphony \(i + 1) shows something else")
        }
    }

    /// Units come and go, restart, swap ports, change mode and sleep in the middle
    /// of edits. Nothing may reach the other unit, and the pages must recover.
    @Test(arguments: 1...60) func comingAndGoing(seed: UInt64) async throws {
        let bus = PairBus(), d = Dice(seed), state = await bus.start()
        state.selectedArea = .input
        bus.delay = { d.roll(6) }
        state.wakeRetryInterval = .milliseconds(1)
        var running: [Task<Void, Never>] = [], log: [String] = [], next: UInt64 = 1000, old: [ControlOnlyPage] = []
        func forget() { bus.active = false }
        for _ in 0..<50 {
            bus.time += [0.1, 1, 2, 2, 11][d.roll(5)]
            switch d.roll(24) {
            case 0: bus.listed = [[0], [1], [1, 0], [1, 0], []][d.roll(5)]; forget(); log.append("listed \(bus.listed)")
            case 1: let i = d.roll(2); next += 10; bus.tokens[i] = next; log.append("new token \(i)")
            case 2: let i = d.roll(2); next += 10; bus.tokens[i] = next; bus.ready[i] = false; log.append("restart \(i)")
            case 3, 4: bus.ready = [true, true]; log.append("ready")
            case 5: bus.ports.swapAt(0, 1); log.append("ports")
            case 6:
                let i = d.roll(2); next += 10; bus.tokens[i] = next; bus.ids[i] = next + 1
                bus.units[i].pid = bus.units[i].pid == 15 ? ApogeeUSB.SymphonyIO.pidStandalone : 15; forget(); log.append("mode \(i)")
            case 7: state.suspendTwoUnitReplay(); await Task.yield(); state.wakeTwoUnitReplay(); log.append("sleep")
            case 8: bus.missing = d.roll(3) == 0; log.append("missing \(bus.missing)")
            case 9: bus.receipt = [.accepted, .accepted, .noReply, .refused][d.roll(4)]; bus.dropRequest = bus.receipt == .noReply && d.roll(2) == 0; log.append("receipt \(bus.receipt)")
            case 10: forget(); log.append("forgotten")
            case 12: state.selectedArea = state.selectedArea == .input ? .output : .input
            case 11: state.selectedUnit = d.roll(2) == 0 ? .a : .b
            default: break
            }
            if d.roll(2) == 0 { running.append(Task { @MainActor in await state.pollControlOnlyPresence() }) }
            if d.roll(6) == 0 { old = [DeviceUnit.a, .b].compactMap { state.controlOnlySession(for: $0) }.compactMap { ControlOnlyPage(state, session: $0) } }
            for unit in [DeviceUnit.a, .b] where d.roll(2) == 0 {
                guard let session = state.controlOnlySession(for: unit) else { continue }
                // Now and then, a page that was drawn a while ago.
                guard let page = d.roll(8) == 0 && !old.isEmpty ? old[d.roll(old.count)] : ControlOnlyPage(state, session: session),
                      let owner = bus.tokens.firstIndex(of: page.unit.token) else { continue }
                let action = use(page, d)
                log.append("\(owner): \(action.name)")
                running.append(Task { @MainActor in await Acting.$unit.withValue(owner) { await action.run() } })
            }
            for _ in 0..<d.roll(60) { await Task.yield() }
            #expect(state.controlOnlySession !== state.secondControlOnlySession)
            if let a = state.controlOnly, let b = state.secondControlOnlySession?.secondaryConnection { #expect(a !== b && a.token != b.token, Comment(rawValue: "\(a.token) \(b.token) \(bus.tokens) " + log.suffix(12).joined(separator: "; "))) }
        }
        bus.listed = [1, 0]; bus.ready = [true, true]; bus.missing = false; bus.receipt = .accepted; bus.dropRequest = false; bus.delay = { 0 }
        for t in running { await t.value }
        for _ in 0..<3000 where state.hardwareWritesSuspended || state.isReconnecting { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<6 { bus.time += 12; await state.pollControlOnlyPresence(); await bus.settle(state) }
        let story = Comment(rawValue: log.suffix(40).joined(separator: "; "))
        #expect(bus.crossed.isEmpty, story)
        #expect(state.controlOnlyPair != nil && bus.active && !state.hardwareWritesSuspended,
                Comment(rawValue: "pair \(state.controlOnlyPair != nil) active \(bus.active) sleep \(state.hardwareSleepState) reconnecting \(state.isReconnecting) mode \(state.connectionMode) device \(state.device == nil): " + log.suffix(40).joined(separator: "; ")))
        let order = [0, 1].sorted { bus.ports[$0] < bus.ports[$1] }
        for (slot, i) in order.enumerated() {
            let session = try #require(state.controlOnlySession(for: slot == 0 ? .a : .b), story)
            #expect(session.connection(in: state)?.token == bus.tokens[i] && !session.busy && session.levelGesture == nil, story)
            #expect(session.report?.controlOnlyIdentity == bus.units[i].identity, story)
            let shown = values(session)
            #expect(shown.count > 20, story)
            let page = try #require(ControlOnlyPage(state, session: session), story)
            await state.refreshControlOnlySettings(page.unit, session: session)
            #expect(values(session) == shown, story)
            let live = try #require(ControlOnlyPage(state, session: session), story)
            let row = try #require(live.settings[.loopSync] ?? live.settings[ControlOnlyMonitor.key(.headphone1Level)], story)
            let to = try #require(row.choices.first { $0.0 != row.value && !row.unavailable.contains($0.0) }?.0, story)
            let writes = bus.units.map(\.writes.count)
            await live.edit(row, to: to).value
            #expect(session.rows.first { $0.key == row.key }?.value == to,
                    "\(row.id) to \(to), format \(live.reading(.speakerOutputMode).map { "\($0)" } ?? "none"), analog \(live.layout?.analogOutputStripCount ?? -1), \(live.unit.identifier.mode), busy \(session.busy), reconnecting \(state.isReconnecting), \(state.hardwareSleepState)")
            #expect(bus.units[i].writes.count > writes[i] && bus.units[1 - i].writes.count == writes[1 - i], story)
        }
    }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    private func meterReads(_ unit: ControlFixture) -> [ControlEvent] {
        unit.events.filter { if case .get(let transfer) = $0 { return transfer.op == 0x30 }; return false }
    }

    private func tick(_ state: AppState, _ index: Int) async throws {
        let p = try page(state, index)
        let poll = try #require(p.session.meterPoll)
        await poll.tick(state, session: p.session, unit: p.unit, area: state.selectedArea)
    }

    private func light(_ state: AppState, _ bus: PairBus) async throws {
        state.selectedArea = .input
        bus.time += 3
        for _ in 0..<2 {
            for i in 0...1 { try await tick(state, i) }
            bus.time += 0.1
        }
        #expect(state.meterIsOver(.input, 0) && state.meterIsOver(.unitBInput, 1))
    }

    @Test func levelsHoldsAndClear() async throws {
        let bus = PairBus()
        bus.holdBytes[0] = [0, 0]
        let s = await bus.start()
        s.selectedArea = .input
        bus.time = 2.99
        for i in 0...1 {
            try await tick(s, i)
            #expect(meterReads(bus.units[i]).isEmpty)
        }
        bus.time = 3
        for i in 0...1 { try await tick(s, i) }
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty)
        bus.time += 0.1
        for i in 0...1 { try await tick(s, i) }
        #expect(s.unitBDevice == nil && !s.unitBOnCard)
        #expect(s.inputMeterLevels.first == MeterReading.unit(word: 0x9001).level)
        #expect(s.unitBInputMeterLevels.first == MeterReading.unit(word: 0x2000).level)
        #expect(s.unitBDigitalInputMeterLevels.first == MeterReading.unit(word: 0xa008).level)
        #expect(s.meterIsOver(.input, 0) && !s.meterIsOver(.input, 1))
        #expect(s.meterIsOver(.unitBInput, 1) && !s.meterIsOver(.unitBInput, 0))
        #expect(s.meterIsOver(.unitBDigitalInput, 0))
        #expect(s.inputPeakHold.first == -60 && s.unitBInputPeakHold == s.unitBInputMeterLevels)
        let peak = s.unitBInputPeakHold
        let a = bus.units[0], b = bus.units[1]
        a.meterBytes = Data(count: 64)
        b.meterBytes = Data(count: 64)
        bus.time += 3
        try await tick(s, 0)
        #expect(!s.meterIsOver(.input, 0) && s.meterIsOver(.unitBInput, 1))
        try await tick(s, 1)
        #expect(s.unitBInputPeakHold == peak && s.unitBInputMeterLevels != peak)
        #expect(s.meterIsOver(.unitBInput, 1))
        a.writes = []; b.writes = []
        s.selectedUnit = .b
        s.clearMeters()
        for _ in 0..<200 where a.writes.count < 2 || s.controlOnlyBusy { await Task.yield() }
        let clears = [Transfer(0x13, [1]), Transfer(0x13, [1])]
        #expect(a.writes == clears && b.writes.isEmpty)
        #expect(s.unitBInputPeakHold == peak && s.meterIsOver(.unitBInput, 1))
        let p = try page(s, 1)
        await s.clearMeters(on: p.unit, session: p.session)?.value
        #expect(b.writes == clears && a.writes == clears)
        #expect(!s.meterIsOver(.unitBInput, 1) && !s.meterIsOver(.unitBDigitalInput, 0))
        #expect(s.unitBInputPeakHold.allSatisfy { $0 == -60 })
        s.selectedArea = .output
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty)
        b.meterBytes = Data(repeating: 0x99, count: 64)
        bus.time += 0.1
        try await tick(s, 1)
        #expect(s.unitBOutputMeterLevels.isEmpty)
        bus.time += 0.1
        try await tick(s, 1)
        #expect(s.unitBOutputMeterLevels.first == MeterReading.unit(word: 0x9999).level)
        #expect(s.unitBDigitalOutputPeakHold == s.unitBDigitalOutputMeterLevels)
        #expect(s.meterIsOver(.unitBOutput, 0) && s.meterIsOver(.unitBDigitalOutput, 0))
        #expect(s.outputMeterLevels.isEmpty && meterReads(b).last == .get(Transfer(0x30, 0, 1, [64])))
    }

    private struct Display: Equatable {
        let levels, digital, peaks, digitalPeaks: [Double]
        let overs, digitalOvers: Set<Int>
        let reads: [ControlEvent]
        let backoff: Double
        let unavailable: Bool
    }

    @Test(arguments: [0, 1]) func partnerMatchesAlone(held: Int) async throws {
        let other = 1 - held
        let bus = PairBus(), solo = PairBus()
        // Use infinite holds for the comparison. The singleton's hold clock
        // is real uptime while the pair can advance through minutes of retries.
        bus.holdBytes[other] = [2, 2]
        solo.holdBytes[other] = [2, 2]
        solo.listed = [other]
        let s = await bus.start(), one = await solo.start()
        s.selectedArea = .input; one.selectedArea = .input
        func display(_ state: AppState, _ index: Int, _ fixture: PairBus) throws -> Display {
            let session = try page(state, index).session
            let poll = try #require(session.meterPoll)
            return Display(levels: index == 0 ? state.inputMeterLevels : state.unitBInputMeterLevels,
                digital: index == 0 ? state.digitalInputMeterLevels : state.unitBDigitalInputMeterLevels,
                peaks: index == 0 ? state.inputPeakHold : state.unitBInputPeakHold,
                digitalPeaks: index == 0 ? state.digitalInputPeakHold : state.unitBDigitalInputPeakHold,
                overs: state.meterOvers[index == 0 ? .input : .unitBInput] ?? [],
                digitalOvers: state.meterOvers[index == 0 ? .digitalInput : .unitBDigitalInput] ?? [],
                reads: meterReads(fixture.units[other]), backoff: poll.secondsUntilEligible(now: fixture.time),
                unavailable: session.metersUnavailable)
        }
        func compare() async throws {
            bus.time += 0.1; solo.time = bus.time
            try await tick(s, other); try await tick(one, 0)
            let together = try display(s, other, bus), alone = try display(one, 0, solo)
            #expect(together == alone)
        }
        bus.time = 3
        for _ in 0..<2 { try await compare(); try await tick(s, held) }
        let wait = bus.hold(held, 0x30)
        defer { wait.release() }
        let blocked = Task { try await tick(s, held) }
        try await wait.wait()
        try await tick(s, held)
        #expect(meterReads(bus.units[held]).count == 3)
        for _ in 0..<4 { try await compare() }
        let stalled = try page(s, held)
        await s.clearMeters(on: stalled.unit, session: stalled.session)?.value
        wait.release(); try await blocked.value
        #expect(!s.meterIsOver(held == 0 ? .input : .unitBInput, held))
        bus.units[held].failRead = 0x30
        let failed = try #require(stalled.session.meterPoll)
        for delay in [10.0, 30.0, 60.0] {
            for _ in 0..<3 { try await compare(); try await tick(s, held) }
            #expect(stalled.session.metersUnavailable)
            #expect(abs(failed.secondsUntilEligible(now: bus.time) - delay) < 0.001)
            let count = meterReads(bus.units[held]).count
            bus.time += delay - 0.5
            try await compare(); try await tick(s, held)
            #expect(meterReads(bus.units[held]).count == count)
            bus.time += 0.5
        }
        let before = try display(s, other, bus)
        bus.ready[held] = false
        await s.pollControlOnlyPresence(); await bus.settle(s)
        #expect(try display(s, other, bus) == before)
        if held == 0 { s.clearMeters() }
        #expect(try display(s, other, bus) == before)
        bus.units[other].meterBytes = Data(count: 64)
        solo.units[other].meterBytes = Data(count: 64)
        try await compare()
        bus.tokens[held] += 500; bus.ready[held] = true
        await s.pollControlOnlyPresence(); await bus.settle(s)
        try await compare()
        #expect(try page(s, held).session.metersUnavailable == false)
        bus.units[other].failRead = 0x30; solo.units[other].failRead = 0x30
        for _ in 0..<4 { try await compare() }
    }

    @Test func remapSleepAndVisibility() async throws {
        let bus = PairBus(), s = await bus.start()
        try await light(s, bus)
        let hold = bus.hold(1, 0x30)
        defer { hold.release() }
        let blocked = Task { try await tick(s, 1) }
        try await hold.wait()
        bus.ports.swapAt(0, 1)
        await s.pollControlOnlyPresence(); await bus.settle(s)
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty)
        #expect(s.meterHolds.isEmpty && s.meterOvers.isEmpty && s.meterUpdatedAt.isEmpty)
        try await tick(s, 0)
        #expect(meterReads(bus.units[1]).count == 3)
        hold.release(); try await blocked.value
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty)
        for _ in 0..<2 {
            for i in 0...1 { try await tick(s, i) }
            bus.time += 0.1
        }
        #expect(s.meterIsOver(.input, 1) && s.meterIsOver(.unitBInput, 0))
        let writes = bus.hold(0, 0x13, write: true)
        defer { writes.release() }
        let b = try page(s, 1)
        let clear = s.clearMeters(on: b.unit, session: b.session)
        try await writes.wait()
        bus.ports.swapAt(0, 1)
        await s.pollControlOnlyPresence(); await bus.settle(s)
        writes.release(); await clear?.value
        #expect(bus.units[0].writes.filter { $0.op == 0x13 }.count == 1)
        try await light(s, bus)
        s.suspendTwoUnitReplay()
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty && s.meterOvers.isEmpty)
        let reads = bus.units.map(meterReads)
        for i in 0...1 { try await tick(s, i) }
        #expect(bus.units.map(meterReads) == reads)
        s.wakeTwoUnitReplay(); await s.wakeReconnectTask?.value; await bus.settle(s)
        try await light(s, bus)
        s.usbMeterWindowVisible = { false }
        let snapshot = bus.units.map(meterReads)
        for i in 0...1 { try await tick(s, i) }
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty && s.meterOvers.isEmpty)
        s.usbMeterWindowVisible = { true }
        s.selectedArea = .deviceSettings
        for i in 0...1 { try await tick(s, i) }
        #expect(bus.units.map(meterReads) == snapshot)
        try await light(s, bus)
        bus.listed = [1]
        await s.pollControlOnlyPresence(); await bus.settle(s)
        #expect(s.controlOnly?.token == 202 && s.controlOnlyPair == nil)
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty && s.meterOvers.isEmpty)
        bus.listed = [1, 0]; bus.tokens[0] += 300
        await s.pollControlOnlyPresence(); await bus.settle(s)
        try await light(s, bus)
        s.clearControlOnlyDiscoveryState()
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty && s.meterOvers.isEmpty)
    }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test func diagnosticsKeepCapturedNumbers() async throws {
        let bus = PairBus()
        bus.ready[0] = false
        bus.ids = [88112233, 88112244]
        bus.tokens = [77992233, 77992244]
        bus.units[1].refusalCount = 19
        let s = await bus.start()
        let waiting = try #require(s.controlOnlyDiagnostics)
        #expect(waiting.contains("Symphony 1 · Mode: Pro Tools HD · opening"))
        #expect(waiting.contains("Symphony 1 · Waiting") && waiting.contains("Symphony 2 · Cards:"))
        #expect(waiting.contains("Symphony 2 · Refused helper requests: 19"))
        bus.time = 30; bus.ready[0] = true
        await s.pollControlOnlyPresence(); await bus.settle(s)
        try await light(s, bus)
        bus.time += 11
        for i in 0...1 { try await tick(s, i) }
        let report = try #require(s.controlOnlyDiagnostics)
        #expect(report.contains("Symphony 1 · First ready: 30.000 s"))
        for slot in ["Symphony 1 · ", "Symphony 2 · "] {
            for field in ["Cards:", "0x51:", "0x28:", "Bank 1 unit reported", "HD headphone source re-write:",
                          "Control-only meter reads:", "First ready:", "Refused helper requests:"] {
                #expect(report.contains(slot + field))
            }
            #expect(s.usbMeterEvents.contains { $0.contains(slot + "Control-only meter reads") && $0.contains("completed=2") })
        }
        let captured = s.usbLaunchDiagnostics
        let b = try page(s, 1)
        let row = try #require(b.settings[.loopSync])
        let hold = bus.hold(1, 0x53, write: true)
        defer { hold.release() }
        let action = b.edit(row, to: 0)
        try await hold.wait()
        bus.ports.swapAt(0, 1)
        await s.pollControlOnlyPresence(); await bus.settle(s)
        hold.release(); await action.value
        let swapped = try #require(s.controlOnlyDiagnostics)
        #expect(swapped.contains("Symphony 1 · Refused helper requests: 19"))
        #expect(swapped.contains("Symphony 1 · Bank 1 unit reported at connect: Digital out"))
        #expect(s.usbLaunchDiagnostics.contains("Symphony 2 · Use Loop Sync edit"))
        for line in captured.split(separator: "\n") where line.contains("Symphony") {
            #expect(s.usbLaunchDiagnostics.contains(line))
        }
        for line in swapped.split(separator: "\n") {
            #expect(line.hasPrefix("System · ") || line.hasPrefix("Symphony 1 · ") || line.hasPrefix("Symphony 2 · "))
        }
        let all = waiting + report + swapped + s.usbLaunchDiagnostics + (s.controlOnlySummary ?? "")
        for secret in ["88112233", "88112244", "77992233", "77992244", "1234", "5678",
                       "Hardware ID", "token", "registryID", "serial"] {
            #expect(!all.localizedCaseInsensitiveContains(secret))
        }
        #expect(s.controlOnlySummary?.contains("meter reads") == false)
        bus.missing = true
        await s.pollControlOnlyPresence()
        #expect(s.controlOnlyDiagnostics?.contains("listing: cached") == true)
    }

    @Test func singletonReportAndAmbiguousBanks() async throws {
        let bus = PairBus()
        bus.listed = [0]
        let s = await bus.start()
        let legacy = PairBus()
        legacy.listed = [0]
        let comparison = legacy.state(enabled: false)
        await comparison.completeLaunchDiscovery()
        let report = try #require(s.controlOnlyDiagnostics)
        #expect(report.contains("Hardware ID: 1234"))
        #expect(report == comparison.controlOnlyDiagnostics)
        bus.units[1].identity = bus.units[0].identity
        bus.listed = [1, 0]
        await s.pollControlOnlyPresence(); await bus.settle(s)
        let b = try page(s, 1), row = try #require(b.settings[.bank(1)])
        let to = try #require(row.choices.first { $0.0 != row.value }?.0)
        await b.edit(row, to: to).value
        #expect(b.session.unidentifiedBankEdits[1]?.byte == to)
        #expect(s.controlOnlySession.unidentifiedBankEdits.isEmpty)
        #expect(s.controlOnlyDiagnostics?.contains("Symphony 1 · Bank 1 last set in Maestro: no recorded edit") == true)
    }

    @Test func cardBanksRejectUSB() async throws {
        let bus = PairBus(), s = await bus.start()
        try await light(s, bus)
        let old = try page(s, 1), poll = try #require(old.session.meterPoll)
        let primary = SimulatedDevice.symphonyIO32ch()
        s.device = primary
        s.connectionMode = .simulated
        s.transportType = .thunderbolt
        s.applySecondUnitSimulation(SecondUnitInfo(slot1: .analogADDA16, slot2: .analogADDA16), identifier: primary.identifier)
        try #require(s.unitBOnCard && s.controlOnlyPair == nil && s.secondControlOnlySession == nil)
        s.inputMeterLevels = [-14]
        s.unitBInputMeterLevels = [-6]
        s.unitBDigitalOutputMeterLevels = [-5]
        s.mixerMeterLevels = [-3]
        s.updateMeterHolds(over: [.input: [0], .unitBInput: [0], .unitBDigitalOutput: [0], .mixer: [0]])
        for bank: DisplayMeterBank in [.input, .unitBInput, .unitBDigitalOutput, .mixer] {
            #expect(s.meterIsOver(bank, 0))
        }
        let holds = s.meterHolds, overs = s.meterOvers
        let reads = meterReads(bus.units[1])
        await poll.tick(s, session: old.session, unit: old.unit, area: .input)
        poll.stop(s)
        #expect(s.clearMeters(on: old.unit, session: old.session) == nil)
        let status = bus.status(), set = try #require(status.eligiblePair)
        let result = await s.reconcileControlOnlyPair(status, set: set, discovery: PairPeer(bus))
        #expect(!result && s.unitBOnCard && s.controlOnlyPair == nil)
        #expect(await s.connectControlOnlyIfPresent() == false)
        #expect(s.meterHolds == holds && s.meterOvers == overs && s.unitBInputMeterLevels == [-6])
        #expect(meterReads(bus.units[1]) == reads)
        s.clearDisplayedMeterHolds()
        #expect(s.meterHolds.isEmpty && s.meterOvers.isEmpty)
        #expect(s.inputPeakHold == [-60] && s.unitBInputPeakHold == [-60])
    }

    @Test func simulatedPairRescanAndWake() async throws {
        let args = ["--simulate-control-only", "hd", "--simulate-control-only-second", "standalone"]
        let legacy = AppState(arguments: args)
        await legacy.completeLaunchDiscovery()
        #expect(!legacy.controlOnlyPairEnabled && legacy.controlOnlyReport?.version == 16 && legacy.secondControlOnlySession == nil)
        #expect(throws: (any Error).self) { try ControlOnlySimulation.request(in: ["--simulate-control-only-pair"]) }
        let bus = PairBus()
        let s = AppState(arguments: args + ["--simulate-control-only-pair"], defaults: bus.units[0].defaults)
        s.controlOnlyNow = { bus.time }
        s.usbMeterWindowVisible = { true }
        s.launchDiscoveryOperation = { Issue.record("Simulation used audio discovery"); return [] }
        await s.completeLaunchDiscovery(); await bus.settle(s)
        let a = try page(s, 0), b = try page(s, 1)
        #expect(s.connectionMode == .simulated && s.controlOnlyPairEnabled && s.unitBDevice == nil)
        #expect(s.controlOnlyReport?.version == 17 && s.controlOnlyReport?.controlOnlyPairActive == true)
        #expect(a.session.cards != b.session.cards && a.session.connectBanks != b.session.connectBanks)
        #expect(a.unit.identifier.mode == .proToolsHD && b.unit.identifier.mode == .standalone)
        #expect(a.session.appliedRoutes.count == 4 && b.session.appliedRoutes.isEmpty)
        #expect(s.controlOnlyDiagnostics?.contains("Symphony 2 · Headphone routes: stored in unit") == true)
        #expect(b.settings[.headphone(1)] == nil && b.settings[.loopSync] == nil)
        let first = try #require(a.unit.transport as? SimulatedControlOnlyTransport)
        let second = try #require(b.unit.transport as? SimulatedControlOnlyTransport)
        #expect(await first.headphoneRoutes.count == 4)
        #expect(await second.headphoneRoutes.isEmpty)
        let sources = SymphonyIORequestBuilder.getHeadphoneAssignments()
        let hdSources = try await a.unit.read(sources)
        let storedSources = try await b.unit.read(sources)
        #expect(hdSources != storedSources)
        s.selectedArea = .input
        bus.time = 4
        for _ in 0..<2 { try await tick(s, 0) }
        let deadline = ContinuousClock.now + .seconds(2)
        while s.unitBInputMeterLevels.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!s.unitBInputMeterLevels.isEmpty && s.unitBInputMeterLevels.first != s.inputMeterLevels.first)
        await s.clearMeters(on: b.unit, session: b.session)?.value
        #expect(await second.lastWrite?.request == 0x13)
        #expect(await first.lastWrite?.request == 0x31)
        await s.reconnectHardware(); await bus.settle(s)
        #expect(s.controlOnly === a.unit && s.secondControlOnlySession?.secondaryConnection === b.unit)
        s.suspendTwoUnitReplay()
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty)
        s.wakeTwoUnitReplay(); await s.wakeReconnectTask?.value; await bus.settle(s)
        #expect(!s.hardwareWritesSuspended && s.connectionMode == .simulated && s.lastLaunchDiscovered == nil)
        #expect(!a.session.rows.isEmpty && !b.session.rows.isEmpty && s.unitBDevice == nil)
        s.clearControlOnlyDiscoveryState()
    }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test(arguments: [0, 1]) func delayedSettingsAndSilentMeters(index: Int) async throws {
        let bus = PairBus(), other = 1 - index
        let stalled = bus.hold(index, 0xa1)
        defer { stalled.release() }
        let s = bus.state()
        await s.completeLaunchDiscovery()
        try await stalled.wait()
        await s.controlOnlySession(for: other == 0 ? .a : .b)?.refreshTask?.value
        let live = try page(s, other)
        s.selectedArea = .input
        bus.time = 30
        let row = try #require(live.settings[.loopSync])
        await live.edit(row, to: 0).value
        #expect(bus.units[other].star == 0 && bus.units[index].star == 1)
        stalled.release()
        await bus.settle(s)
        let quiet = try page(s, index)
        bus.units[index].meterBytes = Data(count: 64)
        for _ in 0..<2 { try await tick(s, index); bus.time += 0.1 }
        let levels = index == 0 ? s.inputMeterLevels : s.unitBInputMeterLevels
        #expect(!levels.isEmpty && levels.allSatisfy { $0 == -60 } && !quiet.session.metersUnavailable)
        quiet.session.retryAt = 0
        quiet.session.retryDelay = 0
        let retries = quiet.session.retryCount
        bus.units[index].failRead = 0xa1
        for _ in 0..<4 {
            bus.time += 16
            await s.pollControlOnlyPresence(); await bus.settle(s)
            try await tick(s, other)
            #expect(quiet.session.retryDelay > 0 && !live.session.busy)
        }
        #expect(quiet.session.retryDelay == 15 && quiet.session.retryCount >= 4)
        #expect(!meterReads(bus.units[other]).isEmpty)
        #expect(quiet.session.retryCount == retries + 4)
        #expect(s.controlOnlyDiagnostics?.contains("retry delay: 15 s") == true)
    }

    @Test func slotBackoffAndNoCardFallback() async throws {
        let bus = PairBus(), s = await bus.start()
        try await light(s, bus)
        #expect(s.meterHolds[.unitBOutput] == nil && s.meterHolds[.output] == nil)
        let old = try page(s, 1)
        bus.units[1].failRead = 0x30
        for _ in 0..<3 { try await tick(s, 1); bus.time += 0.1 }
        let count = meterReads(bus.units[1]).count
        #expect(old.session.metersUnavailable)
        bus.ports.swapAt(0, 1)
        await s.pollControlOnlyPresence(); await bus.settle(s)
        #expect(s.controlOnlyMetersUnavailable)
        try await tick(s, 0)
        #expect(meterReads(bus.units[1]).count == count)
        bus.units[1].failRead = nil
        bus.time += 10
        for _ in 0..<2 { try await tick(s, 0); bus.time += 0.1 }
        #expect(!s.controlOnlyMetersUnavailable && s.meterIsOver(.input, 1))
        bus.ready[1] = false
        await s.pollControlOnlyPresence(); await bus.settle(s)
        for _ in 0..<2 { try await tick(s, 1); bus.time += 0.1 }
        #expect(s.controlOnly == nil && s.meterIsOver(.unitBInput, 0))
        let before = s.unitBInputPeakHold, timestamps = s.meterUpdatedAt
        s.clearMeters()
        #expect(s.meterIsOver(.unitBInput, 0) && s.unitBInputPeakHold == before)
        bus.ready[1] = true; bus.tokens[1] += 500
        await s.pollControlOnlyPresence(); await bus.settle(s)
        #expect(s.meterUpdatedAt[\.unitBInputMeterLevels] == timestamps[\.unitBInputMeterLevels])
        #expect(s.meterIsOver(.unitBInput, 0) && s.unitBInputPeakHold == before)
        #expect(s.clearMeters(on: old.unit, session: old.session) == nil)
    }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test func rescanDropsOldSample() async throws {
        let bus = PairBus(), s = await bus.start()
        try await light(s, bus)
        let before = s.unitBInputMeterLevels
        let hold = bus.hold(1, 0x30)
        defer { hold.release() }
        bus.units[1].meterBytes = Data(repeating: 0x3f, count: 64)
        let read = Task { try await tick(s, 1) }
        try await hold.wait()
        await s.reconnectHardware(); await bus.settle(s)
        hold.release(); try await read.value
        #expect(s.unitBInputMeterLevels == before)
        try await tick(s, 1)
        #expect(s.unitBInputMeterLevels != before)
    }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test(arguments: [0, 1]) func metersUnsupportedOnOneUnit(index: Int) async throws {
        let bus = PairBus()
        bus.meters[index] = false
        let s = await bus.start()
        let p = try page(s, index)
        #expect(p.session.meterPoll == nil)
        #expect(s.clearMeters(on: p.unit, session: p.session) == nil)
        s.selectedArea = .input
        bus.time = 4
        for _ in 0..<2 { try await tick(s, 1 - index) }
        #expect(meterReads(bus.units[index]).isEmpty && meterReads(bus.units[1 - index]).count == 2)
        #expect(s.meterIsOver(index == 0 ? .unitBInput : .input, 1 - index))
    }

    @Test func unassignedPeerCannotBorrowASlot() async throws {
        let bus = PairBus(), s = await bus.start()
        try await light(s, bus)
        let p = try page(s, 1)
        let stale = ControlOnlySession()
        stale.assignSecondary(p.unit)
        stale.cards = p.session.cards
        let poll = ControlOnlyMeterPoll(attachedAt: 0)
        stale.meterPoll = poll
        let before = bus.units[1].events
        await poll.tick(s, session: stale, unit: p.unit, area: .input)
        await s.clearMeters(on: p.unit, session: stale)?.value
        #expect(bus.units[1].events == before && s.meterIsOver(.unitBInput, 1))
        #expect(s.clearMeters(on: p.unit, session: s.controlOnlySession) == nil)
        #expect(s.meterIsOver(.input, 0))
    }
}
