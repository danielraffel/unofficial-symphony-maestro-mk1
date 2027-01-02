import AppKit
import SwiftUI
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
        var data = Data()
        for i in 0..<32 {
            data.append(UInt8(i))
            data.append(i == 1 || i == 8 ? 0xa0 : 0x20)
        }
        units[1].meterBytes = data
        units[1].gain = 51
        units[1].bankSources = [2, 1]
    }

    func state(enabled: Bool? = nil) -> AppState {
        let state = AppState(defaults: units[0].defaults)
        if let enabled { state.controlOnlyPairEnabled = enabled }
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
            controlOnlyPairActive: active, controlOnlyAudioPresent: audio, controlOnlyFPGAVersions: true)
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
        if op == 0xde, reply.status == 0 {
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

    @Test func versionRowsFollowTheirUnitThroughSelectionAndRescan() async throws {
        let bus = PairBus()
        bus.version = 18
        bus.units[1].pid = 8
        bus.units[1].fpga[1] = [0x72, 0, 0]
        bus.units[1].fpga[2] = [0x30, 0, 0]
        bus.units[1].clockBytes = [1, 0, 0, 0xbb, 0x80]
        let state = await bus.start()
        for i in [1, 0, 1] {
            state.selectControlOnlyUnit(state.controlOnlyUnits[i])
            let selected = try #require(state.controlOnlySettingsSession)
            let view = try #require(ControlOnlyPage(state, session: selected))
            #expect(state.controlOnlyDeviceName == "Symphony \(i + 1)")
            #expect(view.infoText.hasPrefix("Device Name: Symphony \(i + 1)\n"))
            #expect(view.infoText.contains(i == 0 ? "Hardware ID: 1234" : "Hardware ID: 5678"))
            #expect(view.infoText.contains(i == 0 ? "FPGA Version: v73" : "FPGA Version: v72"))
            #expect(view.infoText.contains(i == 0 ? "Version: v33" : "Version: v30"))
            #expect(view.clockSource == (i == 0 ? "Pro Tools" : nil))
        }
        let fields = try #require(URLComponents(url: state.reportBugURL, resolvingAgainstBaseURL: false)?.queryItems)
        let rates = try #require(fields.first { $0.name == "doing" }?.value)
        #expect(rates.contains("Symphony 1 · Sample rate 96 kHz") && rates.contains("Symphony 2 · Sample rate 48 kHz"))
        #expect(!state.reportBugURL.absoluteString.contains("5678"))
        await state.reconnectHardware()
        await bus.settle(state)
        for unit in bus.units {
            #expect(unit.versionGets == [Transfer(0xa0, 0, 1, [3]), Transfer(0xa0, 0, 2, [3])])
        }
    }

    @Test(arguments: [false, true])
    func lateVersionCannotSurviveSleepOrRemoval(sleep: Bool) async throws {
        let bus = PairBus()
        bus.version = 18
        let hold = bus.hold(1, 0xa0)
        defer { hold.release() }
        let state = bus.state()
        await state.completeLaunchDiscovery()
        let session = try #require(state.secondControlOnlySession)
        let task = try #require(session.refreshTask)
        try await hold.wait()
        if sleep { state.suspendTwoUnitReplay() }
        else {
            bus.listed = [0]
            await state.pollControlOnlyPresence()
        }
        hold.release()
        await task.value
        #expect(session.fpgaVersions?.replies.isEmpty == true)
        #expect(bus.units[1].versionGets == [Transfer(0xa0, 0, 1, [3])])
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
        // Both are still listed. Keep the waiting panels, never the audio pages.
        #expect(state.connectionMode == .disconnected && state.isControlOnlyUnit)
        #expect(state.controlOnly == nil && state.secondControlOnlySession == nil)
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
            case 13: bus.audio = d.roll(2) == 0; if bus.audio { forget() }; log.append("audio \(bus.audio)")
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
        bus.listed = [1, 0]; bus.ready = [true, true]; bus.missing = false; bus.receipt = .accepted; bus.dropRequest = false; bus.audio = false; bus.delay = { 0 }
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
    @Test func pairFollowsTheSingleUnitFixes() async throws {
        let bus = PairBus()
        let s = await bus.start()
        s.usbMeterWindowVisible = { true }
        let pages = NavigationArea.visible(forControlOnly: true)
        s.selectedArea = pages[0]
        for area in pages {
            #expect(s.selectedArea == area)
            bus.time += 10
            await s.pollControlOnlyPresence(); await bus.settle(s)
            #expect(SidebarFocus.moveSelection(in: s, down: true))
        }
        for index in 0...1 {
            #expect(bus.units[index].readOps.contains(0x28))
            #expect(!bus.units[index].events.contains(.get(Transfer(0x51, [5]))))
        }
        bus.units[1].failReads = true
        let second = try page(s, 1)
        await s.refreshControlOnlySettings(second.unit, session: second.session)
        await s.refreshControlOnlyFrontPanel(second.unit, session: second.session)
        let first = try page(s, 0), silent = try page(s, 1)
        #expect(DeviceSettingsView.showsClock(first) && DeviceSettingsView.showsFrontPanel(first))
        #expect(!DeviceSettingsView.showsClock(silent) && !DeviceSettingsView.showsFrontPanel(silent))
    }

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
            for field in ["Cards:", "0x28:", "Bank 1 unit reported", "HD headphone source re-write:",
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
        #expect(!report.contains("Hardware ID"))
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
        let window = mount(s)
        defer { window.close() }
        try await waitForView(window) { !s.inputMeterLevels.isEmpty && !s.unitBInputMeterLevels.isEmpty }
        #expect(s.unitBInputMeterLevels.first != s.inputMeterLevels.first)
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
        let section = ControlOnlyRackSection(state: s, slot: p.slot, area: .input, showTrims: false,
                                             ids: s.foldableUnits(input: true).map(\.id), stacked: true,
                                             stripHeight: 0, scrollTo: { _ in })
        let fold = try #require(section.fold(p))
        #expect(fold.levels.isEmpty && !fold.isOver())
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

extension StandardDefaultsSuites.ControlOnlyPairTests {
    private struct Pages: View {
        let state: AppState

        var body: some View {
            VStack(spacing: 0) {
                MonitorToolbarView()
                StatusBarView()
                DetailView(area: state.selectedArea)
            }
            .background(RackPalette.page)
            .environment(state)
        }
    }

    private func mount(_ state: AppState, width: CGFloat = 1520, height: CGFloat = 960) -> NSWindow {
        let window = OffscreenWindow(contentRect: NSRect(x: -9000, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Pages(state: state))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func waitForView(_ window: NSWindow, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        } while !ready() && ContinuousClock.now < deadline
        try #require(ready())
    }

    private func save(_ window: NSWindow, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["MAESTRO_PAIR_SHOTS"] else { return }
        let host = try #require(window.contentView)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"), options: .atomic)
    }

    private func preserveLayout() -> () -> Void {
        let defaults = UserDefaults.standard
        let keys = [ConverterDisplay.unitsStackedKey, ConverterDisplay.key]
        let saved = keys.map { defaults.object(forKey: $0) }
        return { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
    }

    private func picker(_ view: NSView?) -> NSSegmentedControl? {
        guard let view else { return nil }
        if let segments = view as? NSSegmentedControl, segments.segmentCount == 2,
           segments.label(forSegment: 0) == "Symphony 1" { return segments }
        return view.subviews.lazy.compactMap { picker($0) }.first
    }

    @Test(arguments: [0, 1]) func foldedLaunchPollsIndependently(held: Int) async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus(), s = bus.state()
        s.selectedArea = .input
        s.startControlOnlyMonitoring()
        await s.completeLaunchDiscovery()
        await bus.settle(s)
        let ids = s.foldableUnits(input: true).map(\.id)
        #expect(ids.count == 2)
        s.converterDisplay.setAll(ids, folded: true)
        let stop = bus.hold(held, 0x30)
        defer { stop.release() }
        bus.time = 4
        let window = mount(s)
        defer { window.close() }
        try await stop.wait()
        try await waitForView(window) { self.meterReads(bus.units[1 - held]).count >= 3 }
        #expect(meterReads(bus.units[held]).count == 1)
        stop.release()
        try await waitForView(window) { !s.inputMeterLevels.isEmpty && !s.unitBInputMeterLevels.isEmpty }
        s.selectedArea = .output
        try await waitForView(window) { !s.outputMeterLevels.isEmpty && !s.unitBOutputMeterLevels.isEmpty }
        #expect(s.inputMeterLevels.isEmpty && s.unitBInputMeterLevels.isEmpty)
        s.clearControlOnlyDiscoveryState()
    }

    @Test func renderPairLayouts() async throws {
        let restore = preserveLayout()
        defer { restore() }
        for (first, second, stacked, folds) in [("hd", "standalone", true, 0), ("standalone", "hd", false, 0),
                                               ("hd", "hd", true, 1), ("standalone", "standalone", false, 2)] {
            let bus = PairBus()
            let s = AppState(arguments: ["--simulate-control-only", first, "--simulate-control-only-second", second,
                                         "--simulate-control-only-pair", "--simulate-cards", "3,1", "--simulate-cards-second", "6,3"],
                             defaults: bus.units[0].defaults)
            s.controlOnlyNow = { bus.time }
            s.usbMeterWindowVisible = { true }
            await s.completeLaunchDiscovery()
            await bus.settle(s)
            let ids = s.foldableUnits(input: true).map(\.id)
            #expect(s.foldableUnits(input: false).map(\.title) == ["Symphony 1", "Symphony 2"])
            #expect(s.rackSections(input: true) == [.symphony(.a), .symphony(.b)])
            s.converterDisplay.setAll(ids, folded: false)
            s.converterDisplay.setAll(Array(ids.prefix(folds)), folded: true)
            s.stackUnits(stacked, input: true)
            #expect(s.unitsAreStacked(input: false) == stacked)
            #expect(ConverterDisplay().unitsAreStacked(symphonies: 2) == stacked)
            bus.time = 4
            for area in [NavigationArea.input, .output] {
                s.selectedArea = area
                let a = try page(s, 0), b = try page(s, 1)
                #expect(a.strips(for: area).count == 8 && b.strips(for: area).count == 24)
                #if DEBUG
                var frames: [String: CGRect] = [:]
                DrawnControls.frame = { frames[$0] = $1 }
                defer { DrawnControls.frame = nil }
                #endif
                let window = mount(s, width: folds == 0 ? (stacked ? 4100 : 5900) : (folds == 1 ? 4100 : 1400),
                                   height: stacked ? 1000 : 600)
                defer { window.close() }
                try await waitForView(window) {
                    area == .input ? !s.inputMeterLevels.isEmpty && !s.unitBInputMeterLevels.isEmpty
                        : !s.outputMeterLevels.isEmpty && !s.unitBOutputMeterLevels.isEmpty
                }
                try await Task.sleep(for: .milliseconds(300))
                #expect(picker(window.contentView) == nil)
                #if DEBUG
                let strips = frames.filter { !$0.key.hasPrefix("panel") }
                #expect(strips.keys.filter { $0.hasPrefix("0.") }.count == (folds == 0 ? 8 : 0))
                #expect(strips.keys.filter { $0.hasPrefix("1.") }.count == (folds < 2 ? 24 : 0))
                // One row: the unit without the 8MicPre is as tall as the one with
                // it, and so is its name panel. Stacked, each panel fits its own.
                let heights = { (key: String) in Set(frames.filter { $0.key.hasPrefix(key) }.map { $0.value.height.rounded() }) }
                if folds == 0, !stacked { #expect(Set(frames.values.map { $0.height.rounded() }).count == 1, "\(frames)") }
                if folds == 0, stacked {
                    #expect(heights("0.") == heights("panel Symphony 1") && heights("1.") == heights("panel Symphony 2"))
                }
                for (slot, mode) in [first, second].enumerated() {
                    let title = "panel Symphony \(slot + 1) " + (mode == "hd" ? "Pro Tools HD" : "Standalone")
                    #expect(frames[title] != nil)
                }
                for (id, frame) in frames {
                    #expect(frame.width > 0 && frame.height > 0)
                    #expect(!frames.contains { $0.key != id && $0.value.intersects(frame.insetBy(dx: 1, dy: 1)) },
                            "Overlap at \(id) \(frame)")
                }
                #endif
                try save(window, "\(area.rawValue)-\(first)-\(second)-\(stacked ? "stacked" : "side")-\(folds)")
            }
        }
    }

    #if DEBUG
    /// The 8MicPre's rows take no room until an input is at Mic or Instrument;
    /// then every strip and name panel in the row grows, and shrinks again
    /// after the last one. The meters stay where they are.
    @Test(arguments: [nil, false, true] as [Bool?])
    func inputStripsGrowOnlyForMicInputs(stacked: Bool?) async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus()
        let second = ["--simulate-control-only-second", "hd", "--simulate-control-only-pair", "--simulate-cards-second", "6,3"]
        let s = AppState(arguments: ["--simulate-control-only", "hd", "--simulate-cards", "3,1"] + (stacked == nil ? [] : second),
                         defaults: bus.units[0].defaults)
        s.controlOnlyNow = { bus.time }
        s.usbMeterWindowVisible = { true }
        await s.completeLaunchDiscovery()
        if let stacked {
            await bus.settle(s)
            s.converterDisplay.setAll(s.foldableUnits(input: true).map(\.id), folded: false)
            s.stackUnits(stacked, input: true)
        }
        bus.time = 4
        s.selectedArea = .input
        var frames: [String: CGRect] = [:]
        DrawnControls.frame = { frames[$0] = $1 }
        defer { DrawnControls.frame = nil }
        let window = mount(s, width: stacked == nil ? 2600 : stacked! ? 4100 : 5900, height: stacked == true ? 1000 : 600)
        defer { window.close() }
        func settled(_ name: String) async throws -> (first: CGRect, heights: Set<CGFloat>) {
            let end = ContinuousClock.now + .milliseconds(800)
            try await waitForView(window) { ContinuousClock.now > end }
            try save(window, "strips-\(stacked.map { $0 ? "stacked" : "side" } ?? "one")-\(name)")
            return (try #require(frames["0.0"]), Set(frames.filter { stacked != true || $0.key.hasPrefix("0.") || $0.key.hasPrefix("panel Symphony 1") }
                .map { $0.value.height.rounded() }))
        }
        func set(_ channel: Int, _ level: AnalogInputLevel) async throws {
            let row = try #require(try page(s, 0).settings[.channel(.input, channel, .level)])
            await (try page(s, 0)).edit(row, to: UInt8(level.rawValue)).value
        }
        let tall = try await settled("mic")
        try await set(0, .plus4dBu)
        let instrument = try await settled("instrument")
        try await set(1, .plus4dBu)
        let line = try await settled("line")
        try await set(3, .mic)
        let again = try await settled("again")
        #expect(tall.heights.count == 1 && line.heights.count == 1, "\(tall) \(line)")
        #expect(instrument.heights == tall.heights && again.heights == tall.heights)
        #expect(tall.first.height - line.first.height > 80)
        #expect(tall.first.minX == line.first.minX)
    }
    #endif

    @Test func renderWaitingAndSettings() async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus()
        bus.units[1].pid = ApogeeUSB.SymphonyIO.pidStandalone
        bus.ready = [false, true]
        bus.units[1].clockBytes = [1, 0, 0, 0xbb, 0x80]
        let s = await bus.start()
        #expect(s.controlOnlyPairEnabled && s.showsMonitorToolbar && s.showsClearMetersCommand)
        #expect(s.controlOnlyStatusLine == "Pro Tools HD · Standalone")
        #expect(s.endpointStatusMessage == "Waiting for Symphony 1…")
        #expect(s.controlOnlyPair?.waitingSince[.a] == 0)
        #expect(ControlOnlyWaitingView.message(elapsed: 9.99) == "Connecting…")
        #expect(ControlOnlyWaitingView.message(elapsed: 10) == "Not answering. Check its power, mode and USB cable, then choose Rescan (⌘R).")
        s.selectedArea = .input
        s.converterDisplay.setAll(s.foldableUnits(input: true).map(\.id), folded: false)
        s.stackUnits(true, input: true)
        let waiting = mount(s)
        defer { waiting.close() }
        try await waitForView(waiting) { true }
        try save(waiting, "connecting")
        bus.time = 11
        await s.pollControlOnlyPresence()
        let slow = mount(s)
        defer { slow.close() }
        try await waitForView(slow) { !s.unitBInputMeterLevels.isEmpty }
        try save(slow, "not-answering")
        let clock = StatusBarClock(state: s, observedRate: 96000, observedSource: "Internal", observedLock: true)
        #expect(clock.rate == nil && clock.locked == nil && clock.source == nil)
        #expect(!s.canClearControlOnlyMeters && ControlOnlyPage(s) == nil)
        #expect(s.clearMetersTitle.contains("Symphony 1") && s.primaryLabel("Speaker").contains("Symphony 1"))
        #expect(DetailView.destination(for: .mixer, state: s) == .deviceSettings)
        bus.ready[1] = false
        await s.pollControlOnlyPresence()
        #expect(s.showsUnitRack(input: true) && s.showsUnitRack(input: false))
        #expect(s.controlOnly == nil && s.secondControlOnlySession == nil)
        #expect(DetailView.destination(for: .outputRouting, state: s) == .deviceSettings)
        bus.ready = [true, true]
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        s.selectedArea = .deviceSettings
        #if DEBUG
        var displayed: ControlOnlyPage?
        DrawnControls.settings = { displayed = $0 }
        defer { DrawnControls.settings = nil }
        #endif
        let settings = mount(s)
        defer { settings.close() }
        try await waitForView(settings) { picker(settings.contentView) != nil }
        let selection = try #require(picker(settings.contentView))
        let before = bus.units.map(\.events)
        for index in [1, 0] {
            selection.selectedSegment = index
            selection.sendAction(selection.action, to: selection.target)
            try await waitForView(settings) { s.selectedUnit.rawValue == index }
            #expect(s.controlOnlySettingsSession === s.controlOnlySession(for: s.selectedUnit))
            #expect(s.controlOnlySettingsCaption.contains(index == 0 ? "Pro Tools" : "front panel"))
            #expect(s.controlOnly?.token == 101)
            #if DEBUG
            #expect(displayed?.session === s.controlOnlySettingsSession)
            #expect(displayed?.slot.rawValue == index)
            #expect((displayed?.settings[.loopSync] != nil) == (index == 0))
            #endif
            #expect(s.controlOnlySettingsSession?.clock?.measuredRate == (index == 0 ? 96000 : 48000))
            #expect(s.controlOnlySettingsSession?.report?.controlOnlyIdentity == bus.units[index].identity)
            #expect(s.controlOnlyMeasuredRate == 96000)
            try save(settings, "settings-\(index + 1)")
        }
        #expect(bus.units.map(\.events) == before && bus.picks == 0)
    }
}

#if DEBUG
extension StandardDefaultsSuites.ControlOnlyPairTests {
    @MainActor private final class Drawn {
        var controls: [(String, DrawnControls.Control)] = []
        var entries: [TrimStripID: LevelReadoutEntry<Int>] = [:]

        init() {
            DrawnControls.record = { self.controls.append(($0, $1)) }
            DrawnControls.readout = { self.entries[$0] = $1 }
        }

        func stop() {
            DrawnControls.record = nil
            DrawnControls.readout = nil
        }

        func action(_ name: String, choice: String? = nil, level: Double = -0.4) throws -> () -> Void {
            let control = try #require(controls.last { $0.0.hasPrefix(name) }, "Missing \(name)").1
            switch control {
            case .menu(let options):
                let item = choice.map { value in options.first { $0.0 == value } } ?? options.last
                return try #require(item, "\(name) choices \(options.map(\.0))").1
            case .toggle(let toggle): return toggle
            case .level(let binding): return { binding.wrappedValue = level }
            }
        }
    }

    /// Fold the other section, keeping it connected and polled. Exercise the
    /// menu actions and bindings furnished by the actual visible controls.
    @Test(arguments: [0, 1], [NavigationArea.input, .output])
    func drawnEdits(index: Int, area: NavigationArea) async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus()
        for unit in bus.units { unit.format = 9 }
        let s = await bus.start()
        s.selectedUnit = index == 0 ? .b : .a
        s.selectedArea = area
        let ids = s.foldableUnits(input: area == .input).map(\.id)
        s.converterDisplay.setAll(ids, folded: false)
        s.converterDisplay.showOnly(ids[index], page: ids)
        let drawn = Drawn()
        defer { drawn.stop() }
        let window = mount(s, width: 2300)
        defer { window.close() }
        let target = bus.units[index], other = bus.units[1 - index]
        let baseline = other.events
        try await waitForView(window) { drawn.controls.contains { $0.0 == "Show Trims" } }
        try drawn.action("Show Trims")()
        try await waitForView(window) { drawn.controls.contains { $0.0 == "level" } }
        func use(_ name: String, _ op: UInt8, choice: String? = nil, level: Double = -0.4) async throws {
            // A completed edit may have replaced the rows. Give SwiftUI the
            // next layout pass before taking another menu's callbacks.
            try await waitForView(window) { true }
            let mark = target.writes.count
            let action = try drawn.action(name, choice: choice, level: level)
            Acting.$unit.withValue(index) { action() }
            try await waitForView(window) {
                let session = s.controlOnlySession(for: index == 0 ? .a : .b)
                return target.writes.count > mark && session?.busy == false && session?.levelGesture == nil
            }
            #expect(target.writes.dropFirst(mark).contains { $0.op == op }, "\(name) wrote \(target.writes.dropFirst(mark))")
            #expect(other.events == baseline && bus.crossed.isEmpty, "\(name) reached the other unit")
        }
        try await use("level", 0x20)
        try await use("Reset Trims", 0x20, choice: "Symphony \(index + 1)")
        #expect((area == .input ? target.inputTrims[2] : target.outputTrims[0]) == 0)
        try await use("Over", 0x13)
        try await use("Module 1 coax", area == .input ? 0x35 : 0x36)
        try await use("Digital Ref", 0x21, choice: "-12 dBfs")
        if area == .input {
            try await use("Knob Gain", 0xc4, level: 59)
            try await use("Polarity", 0xc5)
            try await use("Phantom", 0xc6)
            try await use("High Pass", 0xca)
            try await use("Group", 0xc7)
            try await use("Insert In", 0xc9)
            try await use("Insert Select", 0xc8)
            try await use("Soft Limit", 0x22)
            try await use("Analog Level", 0x20, choice: "-10 dBV")
        } else {
            try await use("Analog Ref Level", 0x20, choice: "-10 dBV")
            for name in ["Headphone 1", "Headphone 2", "speaker"] {
                let speaker = name == "speaker"
                try await use("Knob " + (speaker ? "Speaker" : name), speaker ? 0x26 : 0x23, level: -15)
                try await use("Mute — silences " + (speaker ? "the speaker" : name), speaker ? 0x27 : 0x24)
                try await use("Dim — lowers the " + name, 0xe7)
                try await use("Sum to Mono — combines the left and right channels of the " + name, 0xe8)
                if !speaker { try await use(name + " Routing", 0x54) }
            }
            try await use("Speaker Select 0", 0xe9)
            try await use("Analog Out Format", 0x25, choice: "Line")
            let line = try page(s, index)
            #expect(!line.speakerControlsEnabled)
            target.failWrite = 0x54
            try await use("Headphone 1 Routing", 0x54, choice: "Line 1-2")
            target.failWrite = nil
            try await use("Retry Headphone 1", 0x54)
        }
    }

    @Test func toolbarAndCommandStayOnOne() async throws {
        let bus = PairBus(), s = await bus.start()
        s.selectedUnit = .b
        let drawn = Drawn()
        defer { drawn.stop() }
        let host = NSHostingView(rootView: VStack {
            MonitorToolbarView()
            ClearMetersCommand(appState: s)
        }.environment(s))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 150)
        let window = OffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let second = bus.units[1].events
        for label in ["Speaker", "Headphone 1", "Headphone 2"] {
            for action in ["level", "mute"] {
                let mark = bus.units[0].writes.count
                host.layoutSubtreeIfNeeded()
                let title = "Toolbar \(action) Symphony 1 · \(label)"
                try drawn.action(title, level: -17)()
                try await waitForView(window) { bus.units[0].writes.count > mark && !s.controlOnlyBusy }
                #expect(bus.units[1].events == second)
            }
        }
        let clear = try drawn.action("⌘K Clear Meters · Symphony 1")
        clear()
        try await waitForView(window) { bus.units[0].writes.suffix(2).map(\.op) == [0x13, 0x13] }
        bus.ready[0] = false
        await s.pollControlOnlyPresence()
        clear()
        try await waitForView(window) { !s.canClearControlOnlyMeters }
        // A render during the presence query can still belong to the old
        // attachment. Collect a fresh tree after the new status was applied.
        window.contentView = nil
        drawn.controls = []
        window.contentView = NSHostingView(rootView: MonitorToolbarView().environment(s))
        try await waitForView(window) { drawn.controls.contains { $0.0 == "Knob " } }
        let placeholders = drawn.controls.compactMap { item -> Binding<Double>? in
            if item.0 == "Knob ", case .level(let binding) = item.1 { return binding }
            return nil
        }
        #expect(placeholders.count >= 3)
        for knob in placeholders.suffix(3) {
            knob.wrappedValue = -17
            #expect(knob.wrappedValue == -64)
        }
        #expect(!drawn.controls.contains { $0.0.hasPrefix("Toolbar mute") })
        #expect(bus.units[1].events == second)
    }

    @Test(arguments: [0, 1]) func focusAndStaleActions(index: Int) async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus(), s = await bus.start()
        s.selectedArea = .input
        let slot: DeviceUnit = index == 0 ? .a : .b
        let ids = s.foldableUnits(input: true).map(\.id)
        s.converterDisplay.setAll(ids, folded: false)
        let drawn = Drawn()
        defer { drawn.stop() }
        let window = mount(s)
        defer { window.close() }
        try await waitForView(window) { drawn.entries.count == 16 }
        let entry = try #require(drawn.entries[TrimStripID(strip: 0, unit: slot)])
        let other = try #require(drawn.entries[TrimStripID(strip: 0, unit: slot == .a ? .b : .a)])
        var tab: ((Bool) -> Void)?
        DrawnControls.tab = { tab = $0 }
        defer { DrawnControls.tab = nil }
        entry.editing.wrappedValue = entry.id
        try await waitForView(window) { entry.focus.wrappedValue == 0 && tab != nil }
        for forward in [true, false, true] {
            let move = try #require(tab)
            tab = nil
            move(forward)
            let expected = forward ? 1 : 0
            try await waitForView(window) {
                entry.editing.wrappedValue == expected && entry.focus.wrappedValue == expected && tab != nil
            }
            #expect(other.focus.wrappedValue == nil && other.editing.wrappedValue == nil)
        }
        let live = try page(s, index)
        bus.ready[1 - index] = false
        await s.pollControlOnlyPresence()
        try await waitForView(window) { entry.editing.wrappedValue == 1 }
        #expect(other.editing.wrappedValue == nil && live.isCurrent && entry.focus.wrappedValue == 1)
        bus.tokens[1 - index] += 300
        bus.ready[1 - index] = true
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        try await waitForView(window) { entry.editing.wrappedValue == 1 }
        let current = try page(s, index)
        #expect(current.session === live.session && entry.focus.wrappedValue == 1)
        let stillEditing = try #require(drawn.entries[TrimStripID(strip: 1, unit: slot)])
        #expect(stillEditing.focus.wrappedValue == 1 && stillEditing.editing.wrappedValue == 1)
        let stale = try #require(live.strips(for: .input).first)
        let menu: ((Bool) -> Void)? = stale.action(.phase) { $0 ? 1 : 0 }
        let gain = ControlOnlyKnobEdit().binding(.gain, strip: stale)
        bus.ports.swapAt(0, 1)
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        #expect(!live.isCurrent)
        let before = bus.units.map(\.events)
        menu?(true)
        gain.wrappedValue = 49
        live.clearAction()
        await live.resetTrims(.input)
        try await waitForView(window) { true }
        #expect(bus.units.map(\.events) == before)
    }
}
#endif

#if DEBUG
extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test(arguments: [NavigationArea.input, .output]) func pairBanksAndFoldClear(area: NavigationArea) async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus(), s = await bus.start()
        s.selectedArea = area
        let input = area == .input
        let ids = s.foldableUnits(input: input).map(\.id)
        let drawn = Drawn()
        defer { drawn.stop() }
        for slot in DeviceUnit.allCases {
            let i = slot.rawValue
            let p = try page(s, i)
            #expect(p.slot == slot)
            let other = bus.units[1 - i].writes
            let section = ControlOnlyRackSection(state: s, slot: slot, area: area, showTrims: false,
                                                  ids: ids, stacked: true, stripHeight: 0, scrollTo: { _ in })
            s.converterDisplay.setAll(ids, folded: false)
            s.converterDisplay.showOnly(ids[i], page: ids)
            drawn.controls = []
            let window = mount(s, width: 2400)
            defer { window.close() }
            try await waitForView(window) { drawn.controls.filter { $0.0 == "Over" }.count >= 16 }
            let entry = try #require(drawn.entries[TrimStripID(strip: 0, unit: slot)])
            let strip = try #require(p.strips(for: area).first)
            if input {
                #expect(InputChannelStripView.controlOnly(strip, showTrims: false, entry: entry).unit == slot)
            } else {
                #expect(OutputChannelStripView.controlOnly(strip, showTrims: false, entry: entry).unit == slot)
            }
            let banks = ControlMeterBank.banks(slot, input: input)
            for bank in banks { s[keyPath: bank.levels] = Array(repeating: -60, count: 32) }
            s[keyPath: banks[0].levels][0] = -13
            let layout = try #require(p.layout)
            let pair = try #require((input ? layout.digitalInputPairs : layout.digitalOutputPairs).first)
            let digital = try #require(pair.meterIndex)
            s[keyPath: banks[1].levels][digital] = -17
            s[keyPath: banks[1].levels][digital + 1] = -19
            let view = ControlOnlyDigitalMeter(page: p, pair: pair, input: input, height: .fixed(300))
            #expect(view.meter.reading()().level == -17)
            #expect(view.meter.reading(1)().level == -19)
            let fold = try #require(section.fold(p))
            #expect(fold.levels.count == 16)
            #expect(fold.levels[0]().level == -13 && fold.levels[8]().level == -17)
            let lights = drawn.controls.compactMap { item -> (() -> Void)? in
                if item.0 == "Over", case .toggle(let action) = item.1 { return action }
                return nil
            }
            // SwiftUI may render a strip more than once. The last callback
            // need not be digital, so exercise every drawn light.
            try #require(lights.count >= 16)
            let foldedClear = try #require(fold.onClear)
            for clear in lights + [foldedClear] {
                let mark = bus.units[i].writes.count
                s.meterOvers[banks[1].id] = [digital + 1]
                #expect(fold.isOver() && view.meter.over(1) && !view.meter.over())
                clear()
                // A click while a clear is still finishing is ignored, so wait for that too.
                try await waitForView(window) { bus.units[i].writes.count == mark + 2 && !p.session.busy }
                #expect(!fold.isOver() && !view.meter.over(1))
                #expect(bus.units[i].writes.suffix(2).map(\.op) == [0x13, 0x13])
                #expect(bus.units[1 - i].writes == other)
            }
            for bank in banks { s[keyPath: bank.levels] = [] }
        }
    }

    @Test func waitingDeadlineWithoutAnotherPoll() async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus()
        bus.ready = [false, false]
        let s = await bus.start()
        s.selectedArea = .input
        bus.time = 9.8
        let drawn = Drawn()
        defer { drawn.stop() }
        var messages: [DeviceUnit: [String]] = [:]
        DrawnControls.waiting = { messages[$0, default: []].append($1) }
        defer { DrawnControls.waiting = nil }
        let window = mount(s)
        defer { window.close() }
        try await waitForView(window) {
            DeviceUnit.allCases.allSatisfy { messages[$0]?.last?.hasPrefix("Not answering.") == true }
        }
        for slot in DeviceUnit.allCases { #expect(messages[slot]?.first == "Connecting…") }
        #expect(!drawn.controls.contains { $0.0 == "Show Trims" || $0.0 == "Reset Trims" })
        #expect(bus.units.allSatisfy { $0.events.isEmpty })
    }

    @Test func v16KeepsPerPagePicker() async throws {
        let bus = PairBus()
        bus.version = 16
        let s = await bus.start()
        #expect(s.controlOnlyPairEnabled && s.controlOnlyPair == nil && bus.requests.isEmpty)
        #expect(s.controlOnlyUnitPickerVisible && s.controlOnly != nil)
        for area in [NavigationArea.input, .output, .deviceSettings] {
            s.selectedArea = area
            let window = mount(s)
            defer { window.close() }
            try await waitForView(window) { picker(window.contentView) != nil }
            #expect(s.primaryLabel("Speaker") == "Speaker" && s.clearMetersTitle == "Clear Meters")
            #expect(!s.showsUnitRack(input: area == .input))
        }
    }

    @Test(arguments: [0, 1]) func waitingForFirstRead(index: Int) async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus(), s = bus.state()
        let stop = bus.hold(index, 0xa1)
        defer { stop.release() }
        await s.completeLaunchDiscovery()
        try await stop.wait()
        let slot: DeviceUnit = index == 0 ? .a : .b
        let other: DeviceUnit = index == 0 ? .b : .a
        await s.controlOnlySession(for: other)?.refreshTask?.value
        var messages: [DeviceUnit: String] = [:]
        var displayed: DeviceUnit?
        DrawnControls.waiting = { messages[$0] = $1 }
        DrawnControls.settings = { displayed = $0.slot }
        defer { DrawnControls.waiting = nil; DrawnControls.settings = nil }
        let drawn = Drawn()
        defer { drawn.stop() }
        s.selectedArea = .input
        s.converterDisplay.setAll(s.foldableUnits(input: true).map(\.id), folded: false)
        let window = mount(s)
        defer { window.close() }
        try await waitForView(window) { drawn.entries.count == 8 && messages[slot] == "Connecting…" }
        #expect(drawn.entries.keys.allSatisfy { $0.unit == other })
        bus.time = 30
        s.selectedArea = .output
        try await waitForView(window) { messages[slot]?.hasPrefix("Not answering.") == true }
        messages = [:]
        s.selectControlOnlyUnit(s.controlOnlyUnits[index])
        s.selectedArea = .deviceSettings
        try await waitForView(window) { messages[slot]?.hasPrefix("Not answering.") == true }
        #expect(displayed == nil && picker(window.contentView) != nil)
        stop.release()
        await bus.settle(s)
        try await waitForView(window) { displayed == slot }
        bus.ready[index] = false
        await s.pollControlOnlyPresence()
        #expect(s.controlOnlyPair?.waitingSince[slot] == 30)
        try await waitForView(window) { messages[slot] == "Connecting…" }
    }

    @Test(arguments: [NavigationArea.input, .output])
    func rememberedPairScroll(area: NavigationArea) async throws {
        let restore = preserveLayout()
        defer { restore() }
        let defaults = UserDefaults.standard, key = "rememberControlTabScrollPositions"
        let old = defaults.object(forKey: key)
        defer { defaults.set(old, forKey: key) }
        defaults.set(true, forKey: key)
        let bus = PairBus(), s = await bus.start()
        let input = area == .input
        s.selectedArea = area
        s.converterDisplay.setAll(s.foldableUnits(input: input).map(\.id), folded: false)
        s.stackUnits(false, input: input)
        s.setControlTabScrollOffset(230, for: area)
        func scroll(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroll).first
        }
        let drawn = Drawn()
        defer { drawn.stop() }
        let window = mount(s, width: 880)
        defer { window.close() }
        let rack = try #require(scroll(window.contentView!))
        try await waitForView(window) { abs(rack.contentView.bounds.minX - 230) <= 1 }
        let b = try #require(drawn.entries[TrimStripID(strip: 0, unit: .b)])
        b.editing.wrappedValue = 0
        try await waitForView(window) { rack.contentView.bounds.minX > 450 }
        let offset = rack.contentView.bounds.minX
        try await waitForView(window) { abs(s.controlTabScrollOffset(for: area) - offset) <= 1 }
        #expect(s.controlTabScrollOffset(for: area == .input ? .output : .input) == 0)
        s.selectedArea = .deviceSettings
        try await waitForView(window) { picker(window.contentView) != nil }
        s.selectedArea = area
        try await waitForView(window) {
            guard let back = scroll(window.contentView!) else { return false }
            return abs(back.contentView.bounds.minX - offset) <= 1
        }
        defaults.set(false, forKey: key)
        try await waitForView(window) {
            abs(s.controlTabScrollOffset(for: area)) <= 1
                && (scroll(window.contentView!)?.contentView.bounds.minX ?? 1) <= 1
        }
        #expect(s.controlTabScrollOffset(for: area == .input ? .output : .input) == 0)
    }

    @Test func pairTransitions() async throws {
        let restore = preserveLayout()
        defer { restore() }
        let bus = PairBus(), s = bus.state()
        bus.ready = [false, false]
        await s.completeLaunchDiscovery()
        #expect(s.controlOnlyPair != nil && s.isControlOnlyUnit)
        #expect(s.endpointStatusMessage == "Waiting for Symphony 1…")
        s.selectedArea = .output
        let ids = s.foldableUnits(input: false).map(\.id)
        s.converterDisplay.setAll(ids, folded: false)
        s.stackUnits(false, input: false)
        let drawn = Drawn()
        defer { drawn.stop() }
        let window = mount(s, width: 950)
        defer { window.close() }
        try await waitForView(window) { s.showsUnitRack(input: false) }
        #expect(picker(window.contentView) == nil && drawn.entries.isEmpty)
        // Only Symphony 2 unfolded, so that the headphone menu drawn is its own.
        s.converterDisplay.showOnly(ids[1], page: ids)
        bus.ready = [true, true]
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        try await waitForView(window) { drawn.entries.count == 8 }
        let a = try page(s, 0), b = try page(s, 1)
        s.selectControlOnlyUnit(s.controlOnlyUnits[1])
        let reset = try drawn.action("Reset Trims", choice: "Symphony 2")
        let old = try drawn.action("Headphone 1 Routing")
        s.converterDisplay.setAll(ids, folded: false)
        try await waitForView(window) { drawn.entries.count == 16 }
        let before = bus.units.map(\.writes)
        bus.listed = [0]
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        try await waitForView(window) { !s.showsUnitRack(input: false) }
        #expect(s.controlOnly === a.unit && s.selectedUnit == .a && !b.isCurrent)
        #expect(s.primaryLabel("Speaker") == "Speaker" && s.clearMetersTitle == "Clear Meters")
        bus.tokens[1] += 300
        bus.listed = [1, 0]
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        try await waitForView(window) { s.showsUnitRack(input: false) }
        #expect(s.controlOnly === a.unit && s.selectedUnit == .b)
        #expect(s.controlOnlySettingsSession?.secondaryConnection?.token == bus.tokens[1])
        let after = bus.units.map(\.writes)
        #expect(before[0] == after[0])
        reset()
        old()
        try await waitForView(window) { true }
        #expect(bus.units.map(\.writes) == after)
        #expect(s.selectedArea == .output && picker(window.contentView) == nil)
        await s.reconnectHardware()
        await bus.settle(s)
        #expect(s.controlOnly === a.unit && s.controlOnlySettingsSession?.secondaryConnection?.token == bus.tokens[1])
    }
}
#endif

// Found by the final reviews of the two-unit work: each failed before its fix.
extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test func Review2LateStatusAfterRescan() async throws {
        let bus = PairBus()
        bus.units[1].mute = 1
        let s = await bus.start()
        let a = try page(s, 0), b = try page(s, 1)
        let status = ReplyHold()
        bus.statusHold = status
        let poll = Task { await s.pollControlOnlyPresence() }
        try await status.wait()
        await s.reconnectHardware()
        await bus.settle(s)
        try #require(s.controlOnly === a.unit && s.secondControlOnlySession === b.session)
        try #require(!s.isReconnecting)
        let now = try page(s, 1), row = try #require(now.settings[.mainFormat])
        let to = try #require(row.choices.first { $0.0 != row.value && $0.0 != 0 }?.0)
        let hold = bus.hold(1, 0x27, write: true)
        let edit = now.edit(row, to: to)
        try await hold.wait()
        status.release()
        await poll.value
        hold.release()
        await edit.value
        print("Review2 stale status, B format=\(bus.units[1].format), requested=\(to), mute=\(bus.units[1].mute)")
        #expect(bus.units[1].format == to || bus.units[1].mute == 1)
        #expect(s.controlOnly === a.unit)
        #expect(s.secondControlOnlySession === b.session)
        #expect(b.unit.hardwareWriteGate?.allowsWrites == true)
    }

    @Test(arguments: [0x54, 0x31] as [UInt8])
    func Review2HeadphoneSurvivesPartnerLoss(holdOp: UInt8) async throws {
        let bus = PairBus(), s = await bus.start()
        let b = try page(s, 1), device = bus.units[1]
        let row = try #require(b.settings[.headphone(1)])
        try #require(row.value == 0 && b.session.appliedRoutes[225] == 1)
        let editStart = device.writes.count
        let hold = bus.hold(1, holdOp, write: true)
        let edit = b.edit(row, to: 2)
        try await hold.wait()
        bus.listed = [1]
        await s.pollControlOnlyPresence()
        hold.release()
        await edit.value
        await bus.settle(s)
        bus.time += 20
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        try #require(s.controlOnly === b.unit && s.controlOnlySession === b.session)
        try #require(device.headphones == 0x12)
        try #require(try page(s, 0).settings[.headphone(1)]?.value == 2)
        let sent = device.writes.dropFirst(editStart).filter { $0.op == 0x31 }.map(\.bytes)
        print("Review2 HP hold=\(holdOp) 0x31=\(sent) retry=\(b.session.failedEdits)")
        #expect(sent.contains([224, 4]))
        #expect(sent.contains([225, 5]))
        #expect(b.session.appliedRoutes[225] == 5)
    }

    @Test func Review2AudioVeto() async throws {
        let bus = PairBus(), s = await bus.start()
        let before = bus.units.map { $0.writes.count }
        // A fresh registry walk already sees audio but gQueue has not
        // revoked the helper's old top-level token yet (C:6120,6148).
        bus.listed = [1]
        bus.audio = true
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        #expect(s.controlOnly == nil)
        #expect(s.secondControlOnlySession == nil)
        print("Review2 veto before=\(before), after=\(bus.units.map { $0.writes.count }), extra=\(bus.units[1].writes.dropFirst(before[1]))")
        #expect(bus.units.map { $0.writes.count } == before)
    }

    @Test func Review2StaleClearCommand() async throws {
        let bus = PairBus(), s = await bus.start()
        let drawn = Drawn()
        defer { drawn.stop() }
        let host = NSHostingView(rootView: ClearMetersCommand(appState: s))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 90)
        host.layoutSubtreeIfNeeded()
        let oldClear = try drawn.action("⌘K Clear Meters · Symphony 1")
        bus.listed = [1]
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        try #require(s.controlOnly?.token == 202)
        let count = bus.units[1].writes.count
        oldClear()
        try await Task.sleep(for: .milliseconds(60))
        let foreign = Array(bus.units[1].writes.dropFirst(count))
        print("Review2 stale clear sent \(foreign)")
        #expect(foreign.isEmpty)
    }

    @Test func Review2ClipsBeforeClear() async throws {
        let bus = PairBus(), s = await bus.start()
        try await light(s, bus)
        let b = try page(s, 1)
        let hold = bus.hold(1, 0x30)
        let sample = Task { try await tick(s, 1) }
        try await hold.wait()
        let clear = s.clearMeters(on: b.unit, session: b.session)
        hold.release()
        try await sample.value
        await clear?.value
        #expect(!s.meterIsOver(.unitBInput, 1))
        #expect(s.meterIsOver(.input, 0))
    }
}



extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test func Review2AnonymousPhantomSafety() async throws {
        let bus = PairBus()
        bus.ports = [0,0]
        bus.units[1].identity = bus.units[0].identity
        bus.units[0].phantom = 1
        bus.units[0].keepPhantomOn = true
        let s = await bus.start()
        let first = try page(s, 0), second = try page(s, 1)
        try #require(first.unit.token == 202 && second.unit.token == 101)
        let original = bus.units[1].events
        let mode = try #require(second.settings[.channel(.input, 0, .level)])
        let mark = bus.units[0].writes.count
        await second.edit(mode, to: 1).value
        #expect(Array(bus.units[0].writes.dropFirst(mark)) == [Transfer(0xc6, [0])])
        #expect(bus.units[0].inputType == 3 && bus.units[0].phantom == 1)
        #expect(bus.units[1].events == original)
        bus.units[0].keepPhantomOn = false
        let retry = try #require(try page(s, 1).settings[.channel(.input, 0, .level)])
        let start = bus.units[0].events.count
        await second.edit(retry, to: 1).value
        let events = Array(bus.units[0].events.dropFirst(start))
        let off = try #require(events.firstIndex(of: .set(Transfer(0xc6,[0]))))
        let verify = try #require(events.firstIndex(of: .get(Transfer(0xc6,[1]))))
        let level = try #require(events.firstIndex { if case .set(let t) = $0 { return t.op == 0x20 }; return false })
        #expect(off < verify && verify < level)
        #expect(bus.units[0].inputType == 1 && bus.units[0].phantom == 0 && bus.units[1].events == original)
    }

    @Test func Review2AmbiguousHistoryAfterLoss() async throws {
        let bus = PairBus()
        bus.units[1].identity = bus.units[0].identity
        let s = await bus.start()
        let b = try page(s, 1)
        let bank = try #require(b.settings[.bank(1)])
        let choice = try #require(bank.choices.first { $0.0 != bank.value }?.0)
        await b.edit(bank, to: choice).value
        try #require(b.session.unidentifiedBankEdits[1]?.byte == choice)
        bus.listed = [1]
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        try #require(s.controlOnly === b.unit)
        // The other Symphony with that same ID is now the sole unit.
        bus.listed = [0]
        bus.tokens[0] += 300
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        try #require(s.controlOnly?.token == 401)
        let line = try #require(s.controlOnlyDiagnostics?.split(separator: "\n").first { $0.contains("Bank 1 last set") })
        print("Review2 duplicate ID, unedited A: \(line)")
        #expect(line.contains("no recorded edit"))
    }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test func reviewQuit() async throws {
        let bus = PairBus()
        bus.units[1].mute = 1
        let state = await bus.start()
        let b = try page(state, 1)
        let format = try #require(b.settings[.mainFormat])
        let target = try #require(format.choices.first { $0.0 != 0 && $0.0 != format.value }?.0)
        let hold = bus.hold(1, 0x27, write: true)
        defer { hold.release() }
        let edit = b.edit(format, to: target)
        try await hold.wait()
        try #require(bus.units[1].mute == 0 && b.session.formatWrites != nil)
        let delegate = MaestroAppDelegate()
        delegate.appState = state
        try #require(!state.setupDocumentEdited && !state.usbPlanPublishPendingForQuit)
        let empty = delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow
        hold.release()
        await edit.value
        print("QUIT terminateNow=\(empty) old=\(format.value) requested=\(target) final=\(bus.units[1].format) mute=\(bus.units[1].mute)")
        #expect(bus.units[1].format == target || bus.units[1].mute == 1)
    }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test(arguments: [false, true])
    func Review2AcceptedWhileSuspended(rescan: Bool) async throws {
        let bus = PairBus(), s = bus.state()
        let receipt = ReplyHold()
        bus.receiptHold = receipt
        let launch = Task { await s.completeLaunchDiscovery() }
        try await receipt.wait()
        try #require(bus.active && s.controlOnlyPair?.requested == false)
        if rescan { await s.reconnectHardware() }
        else {
            s.suspendTwoUnitReplay()
            bus.tokens = [401, 402]
            s.wakeTwoUnitReplay()
            await s.wakeReconnectTask?.value
        }
        receipt.release()
        await launch.value
        for _ in 0..<20 {
            bus.time += 2
            await s.pollControlOnlyPresence()
            await bus.settle(s)
        }
        print("Review2 rescan=\(rescan), status=\(bus.statusCount), requests=\(bus.requests.count), created=\(bus.created)")
        #expect(s.controlOnlyPair?.requested == true)
        #expect(s.controlPage(for: .a)?.readyForDisplay == true)
        #expect(s.controlPage(for: .b)?.readyForDisplay == true)
    }
}

extension StandardDefaultsSuites.ControlOnlyPairTests {
    /// A pick made while a poll is out: the old poll leaves the unit alone.
    @Test func pickDuringPollKeepsTheUnit() async throws {
        let bus = PairBus()
        bus.version = 16
        let s = await bus.start()
        let unit = try #require(s.controlOnly)
        try #require(s.controlOnlyPair == nil && s.controlOnlyUnits.count == 2)
        let status = ReplyHold()
        bus.statusHold = status
        let poll = Task { await s.pollControlOnlyPresence() }
        try await status.wait()
        let other = try #require(s.controlOnlyUnits.first { $0.registryID != unit.registryID })
        let next = ReplyHold()
        bus.statusHold = next // the pick's own poll, if it starts one
        let pick = s.selectControlOnlyUnit(other)
        status.release()
        await poll.value
        #expect(s.controlOnly === unit)
        next.release()
        await pick?.value
    }

    /// USB Audio on another device: a pick still settles.
    @Test func pickSettlesWhileAudioIsPresent() async throws {
        let bus = PairBus()
        bus.version = 16
        bus.ready = [false, false]
        let s = await bus.start()
        bus.time += 4 // the picker appears after three seconds
        await s.pollControlOnlyPresence()
        try #require(s.controlOnly == nil && s.controlOnlyUnitPickerVisible)
        bus.ready = [true, true]
        bus.audio = true
        let pick = try #require(s.selectControlOnlyUnit(s.controlOnlyUnits[0]))
        await pick.value
        await s.pollControlOnlyPresence()
        #expect(s.controlOnlyPending == nil)
        #expect(s.controlOnly != nil)
    }

    /// One HD unit stays connected until the helper itself lets it go, as in 1.0.9.
    @Test func loneUnitStaysWhileAudioIsPresent() async throws {
        let bus = PairBus()
        bus.listed = [0]
        let s = await bus.start()
        let unit = try #require(s.controlOnly)
        bus.audio = true
        await s.pollControlOnlyPresence()
        #expect(s.controlOnly === unit && unit.hardwareWriteGate?.allowsWrites == true)
    }

    @Test func clearDrawnForAnotherKindOfDeviceDoesNothing() async throws {
        let bus = PairBus(), s = await bus.start()
        let count = bus.units.map { $0.writes.count }
        s.clearMetersForDrawnControlOnly(unit: nil, session: s.controlOnlySession, drawnAsControlOnly: false)
        s.clearMetersForDrawnControlOnly(unit: nil, session: s.controlOnlySession, drawnAsControlOnly: true)
        try await Task.sleep(for: .milliseconds(60))
        #expect(bus.units.map { $0.writes.count } == count)
    }

    /// The helper restarts: both pages go at once, not one of them.
    @Test func helperRestartDuringPollDropsBoth() async throws {
        let bus = PairBus(), s = await bus.start()
        let status = ReplyHold()
        bus.statusHold = status
        let poll = Task { await s.pollControlOnlyPresence() }
        try await status.wait()
        let owner = try #require(bus.owner)
        owner.epoch.withLock { $0 += 1 }
        status.release()
        await poll.value
        #expect(s.controlOnlyPair == nil && s.controlOnly == nil && s.secondControlOnlySession == nil)
    }
}

// Found by the second round of reviews, with one unit.
extension StandardDefaultsSuites.ControlOnlyPairTests {
    private func one(_ f: ControlFixture, version: UInt64 = 17, pid: UInt16 = 15) async -> AppState {
        f.pid = pid
        f.supportsMonitor = true
        f.supportsMeters = true
        f.version = version
        let s = AppState(defaults: f.defaults)
        s.launchDiscoveryOperation = { [] }
        s.controlOnlyNow = { f.clock }
        s.controlOnlyDiscovery = { true }
        s.controlOnlyTransport = { f }
        s.launchDiscoveryPending = true
        s.usbMeterWindowVisible = { true }
        await s.completeLaunchDiscovery()
        return s
    }

    @Test(arguments: [1, 5]) func oneUnitRescanConnectsWhenReady(readyOn: Int) async throws {
        let f = ControlFixture()
        let s = await one(f, version: readyOn == 1 ? 16 : 17, pid: readyOn == 1 ? 15 : 14)
        let old = try #require(s.controlOnly)
        let mark = s.viewReloadToken
        var attempts = 0
        s.launchDiscoveryOperation = {
            attempts += 1
            f.clock += 2
            f.token = attempts < readyOn ? 0 : 456
            return []
        }
        await s.reconnectHardware()
        #expect(s.controlOnly !== old && s.controlOnly?.token == 456 && s.connectionMode == .hardware)
        #expect(s.statusMessage == "Connected via USB" && s.viewReloadToken != mark && attempts == readyOn)
    }

    /// The other headphone's source changed on the unit: an edit leaves it alone.
    @Test func oneUnitEditLeavesTheOtherHeadphone() async throws {
        let f = ControlFixture()
        let s = await one(f)
        let unit = try #require(s.controlOnly)
        let row = try #require(s.controlOnlyRows.first { $0.key == .headphone(1) })
        f.headphones = 0x13
        await s.editControlOnly(row, to: 4, on: unit)
        f.writes = []
        f.clock += 2
        await s.pollControlOnlyPresence()
        #expect(f.writes.isEmpty)
    }

    /// The same with two units, after an edit that finished and one that failed.
    @Test func pairEditLeavesTheOtherHeadphone() async throws {
        let bus = PairBus(), s = await bus.start()
        let b = try page(s, 1)
        bus.units[1].headphones = 0x20
        await b.edit(try #require(b.settings[.headphone(1)]), to: 4).value
        let count = bus.units[1].writes.count
        bus.time += 20
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        #expect(bus.units[1].writes.count == count && b.session.routingHeadphones.isEmpty)
    }

    /// USB Audio seen at launch, gone before Core Audio lists it.
    @Test func unitLoadsAfterAudioLeaves() async throws {
        let bus = PairBus()
        bus.listed = [0]
        bus.audio = true
        let s = await bus.start()
        #expect(s.controlOnly == nil)
        bus.audio = false
        bus.tokens[0] = 456
        for _ in 0..<3 { bus.time += 16; await s.pollControlOnlyPresence(); await bus.settle(s) }
        #expect(s.controlOnly?.token == 456 && !s.controlOnlyRows.isEmpty && bus.rejected == 0)
    }
}

// Mute is off for a moment during a format change: the other unit leaving then
// must not leave it off with the old format.
extension StandardDefaultsSuites.ControlOnlyPairTests {
    @Test func formatChangeFinishesWhenTheOtherUnitLeaves() async throws {
        let bus = PairBus()
        bus.units[1].mute = 1
        let s = await bus.start()
        let b = try page(s, 1), row = try #require(b.settings[.mainFormat])
        let to = try #require(row.choices.first { $0.0 != row.value && $0.0 != 0 }?.0)
        let hold = bus.hold(1, 0x27, write: true)
        let edit = b.edit(row, to: to)
        try await hold.wait()
        try #require(bus.units[1].mute == 0 && bus.units[1].format == row.value)
        bus.listed = [1]
        await s.pollControlOnlyPresence()
        hold.release()
        await edit.value
        await s.pollControlOnlyPresence()
        await bus.settle(s)
        #expect(bus.units[1].format == to || bus.units[1].mute == 1)
        #expect(s.controlOnly === b.unit)
    }
}
