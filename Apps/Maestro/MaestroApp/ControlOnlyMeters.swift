import Foundation
import MaestroCore
import MaestroDevice

enum MeterReadSource: String {
    case unit, card
}

struct MeterReadStatistics {
    private let defaultSource: MeterReadSource
    private var started: TimeInterval?
    private var attempted = 0
    private var completed = 0, failed = 0
    var skipped = 0
    private var fallback = 0
    private var sources: Set<MeterReadSource> = []
    private var groups: Set<String> = []
    private var totalMS = 0.0, maxMS = 0.0

    init(defaultSource: MeterReadSource = .card) {
        self.defaultSource = defaultSource
    }

    var summary: String {
        "attempted=\(attempted) completed=\(completed) failed=\(failed) skipped=\(skipped)"
    }

    mutating func begin(group: String? = nil) {
        attempted += 1
        if let group { groups.insert(group) }
    }

    mutating func recordSource(_ source: MeterReadSource) {
        sources.insert(source)
        if source == .card { fallback += 1 }
    }

    mutating func recordFallback() { recordSource(.card) }

    mutating func finish(success: Bool, elapsed: TimeInterval) {
        if success { completed += 1 } else { failed += 1 }
        let ms = max(0, elapsed * 1000)
        totalMS += ms
        maxMS = max(maxMS, ms)
    }

    mutating func tick(_ transport: String, now: TimeInterval) -> String? {
        guard let started else { self.started = now; return nil }
        let interval = now - started
        guard interval >= 10 else { return nil }
        let groupText = groups.isEmpty ? "" : " groups=\(groups.sorted().joined(separator: ","))"
        let source: String
        switch sources.count {
        case 1: source = sources.first?.rawValue ?? MeterReadSource.card.rawValue
        case 0: source = defaultSource.rawValue
        default: source = "mixed"
        }
        let rate = Double(completed) / max(interval, 0.001)
        let line = String(format: "%@ meter reads (%.1f s): attempted=%d completed=%d failed=%d mean=%.1f ms max=%.1f ms skipped=%d fallback=%d rate=%.1f/s source=%@%@",
                          transport, interval, attempted, completed, failed,
                          totalMS / Double(max(1, completed + failed)), maxMS, skipped, fallback, rate, source, groupText)
        self = Self(defaultSource: defaultSource)
        self.started = now
        return line
    }
}

/// The rack drives Symphony 1. A secondary session owns its own task.
final class ControlOnlyMeterPoll {
    static let interval: Duration = .milliseconds(50)
    private var nextRead: TimeInterval
    private var group: SymphonyIOMeterGroup?
    private var discardFirst = true
    private var failures = 0
    private var failedBursts = 0
    private var statistics = MeterReadStatistics(defaultSource: .unit)
    var summary: String { statistics.summary }
    private var generation = 0

    // Slot changes replace the page's poll, but the old read may still
    // be outstanding. Unrelated attachments never share this latch.
    private final class Read { var pending = false }
    private let read: Read

    init(attachedAt: TimeInterval) {
        nextRead = attachedAt + 3
        read = Read()
    }

    // A new owner for the page task, with the same attachment's retry deadline.
    init(moving poll: ControlOnlyMeterPoll) {
        read = poll.read
        nextRead = poll.nextRead
        failedBursts = poll.failedBursts
        failures = poll.failures
    }

    func invalidatePendingSample() { generation += 1 }

    func missedDeadlines(_ count: Int) { statistics.skipped += count }

    func secondsUntilEligible(now: TimeInterval) -> TimeInterval { max(0, nextRead - now) }

    func stop(_ state: AppState, area: NavigationArea? = nil) {
        guard let group, area == nil || area == (group == .input ? .input : .output) else { return }
        let secondary = state.secondControlOnlySession?.meterPoll === self
        guard state.controlOnlyMeterPoll === self || (secondary && state.controlOnlyPair != nil) else { return }
        let slot: DeviceUnit = secondary ? .b : .a
        print("[Maestro] " + state.controlMeterPrefix(slot) + "Control-only meters stopped")
        self.group = nil
        generation += 1
        discardFirst = true
        failures = 0
        if state.controlOnlyPair != nil {
            state.clearControlDisplay(slot, blankLevels: true)
            return
        }
        state.inputMeterLevels = []
        state.digitalInputMeterLevels = []
        state.outputMeterLevels = []
        state.digitalOutputMeterLevels = []
        state.clearDisplayedMeterHolds()
    }

    @MainActor
    func tick(_ state: AppState, unit: ControlOnlyConnection, area: NavigationArea) async {
        await tick(state, session: state.controlOnlySession, unit: unit, area: area)
    }

    @MainActor
    func tick(_ state: AppState, session: ControlOnlySession, unit: ControlOnlyConnection, area: NavigationArea) async {
        let slot: DeviceUnit = session === state.controlOnlySession ? .a : .b
        guard slot == .a || (state.controlOnlyPair != nil && state.secondControlOnlySession === session
                             && state.unitBDevice == nil) else { return }
        let prefix = state.controlMeterPrefix(slot)
        func visible() -> Bool {
            session.connection(in: state) === unit && session.meterPoll === self && unit.supportsMeters && unit.isConnected
                && !state.hardwareWritesSuspended && !Task.isCancelled
                && state.selectedArea == area && (area == .input || area == .output) && state.usbMeterWindowVisible()
        }
        guard visible() else {
            if session.meterPoll === self && session.connection(in: state) === unit {
                stop(state, area: area == .input || area == .output ? area : nil)
            }
            return
        }
        if let line = statistics.tick("Control-only", now: state.controlOnlyNow()) { state.noteMeterEvent(prefix + line) }
        guard !read.pending else { statistics.skipped += 1; return }
        guard !session.busy, session.levelGesture == nil, state.controlOnlyNow() >= nextRead,
              let first = session.cards.0, let second = session.cards.1 else { return }
        let input = area == .input
        let wanted: SymphonyIOMeterGroup = input ? .input : .output
        if wanted != group {
            stop(state)
            group = wanted
            print("[Maestro] \(prefix)Control-only meters started (\(area.rawValue))")
        }
        read.pending = true
        defer { read.pending = false }
        let epoch = generation
        let binding = session.generation(in: state)
        let wake = state.wakeValidationGeneration
        let start = state.controlOnlyNow()
        statistics.begin()
        let data = try? await unit.read(SymphonyIORequestBuilder.getMeterData(group: wanted))
        let duration = max(0, state.controlOnlyNow() - start)
        let valid = data.map { !TDMMeterPayload.isSetupPacketEcho($0, group: wanted.rawValue, requestLength: 64) } ?? false
        statistics.finish(success: valid, elapsed: duration)
        if valid { statistics.recordSource(.unit) }
        guard visible(), epoch == generation, wake == state.wakeValidationGeneration,
              !session.requiresValidation || binding == session.generation(in: state) else { return }
        guard let data, valid else {
            failures += 1
            print("[Maestro] \(prefix)Control-only meter read failed (\(failures)/3)")
            if failures == 3 {
                stop(state)
                session.metersUnavailable = true
                // Back off: 10 s, 30 s, then a minute between attempts.
                failedBursts += 1
                nextRead = state.controlOnlyNow() + (failedBursts == 1 ? 10 : failedBursts == 2 ? 30 : 60)
            }
            return
        }
        failures = 0
        failedBursts = 0
        if discardFirst { discardFirst = false; return }
        session.metersUnavailable = false
        let layout = CardLayout(slot1: first, slot2: second)
        let count = input ? layout.analogInputStripCount : layout.analogOutputStripCount
        let analog = state.tdmMeterReadings(from: data, count: count, isInput: input, layout: layout)
        let digital = TDMMeterPayload.digitalReadings(data, layout: layout, isInput: input)
        if state.controlOnlyPair != nil {
            var over: [DisplayMeterBank: Set<Int>] = [:]
            for (bank, readings) in zip(ControlMeterBank.banks(slot, input: input), [analog, digital]) {
                state[keyPath: bank.levels] = state.smoothMeterLevels(bank.levels, raw: readings.map(\.level), session: session)
                over[bank.id] = AppState.overChannels(readings)
            }
            state.updateMeterHolds(over: over, session: session)
            return
        }
        if input {
            state.inputMeterLevels = state.smoothMeterLevels(\.inputMeterLevels, raw: analog.map(\.level), session: session)
            state.digitalInputMeterLevels = state.smoothMeterLevels(\.digitalInputMeterLevels, raw: digital.map(\.level), session: session)
        } else {
            state.outputMeterLevels = state.smoothMeterLevels(\.outputMeterLevels, raw: analog.map(\.level), session: session)
            state.digitalOutputMeterLevels = state.smoothMeterLevels(\.digitalOutputMeterLevels, raw: digital.map(\.level), session: session)
        }
        state.updateMeterHolds(over: [input ? .input : .output: AppState.overChannels(analog),
                                      input ? .digitalInput : .digitalOutput: AppState.overChannels(digital)], session: session)
    }
}

extension AppState {
    func controlMeterPrefix(_ slot: DeviceUnit) -> String {
        controlOnlyPair == nil ? "" : "Symphony \(slot.rawValue + 1) · "
    }

    func controlPrefix(_ session: ControlOnlySession) -> String {
        controlMeterPrefix(session === controlOnlySession ? .a : .b)
    }

    func retirePairMeters(_ session: ControlOnlySession, moving: Bool) {
        let slot: DeviceUnit = session === controlOnlySession ? .a : .b
        session.secondaryMeterTask?.cancel()
        session.secondaryMeterTask = nil
        let replacement = moving ? session.meterPoll.map { ControlOnlyMeterPoll(moving: $0) } : nil
        session.meterPoll?.stop(self)
        session.meterPoll = replacement
        clearControlDisplay(slot, blankLevels: true)
        if slot == .b {
            // The card smooths into pre-sized digital arrays on its next bind.
            let silent = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
            unitBDigitalInputMeterLevels = silent
            unitBDigitalOutputMeterLevels = silent
            unitBDigitalInputPeakHold = silent
            unitBDigitalOutputPeakHold = silent
        }
        if !moving { session.metersUnavailable = false }
    }

    @MainActor
    func bindPairMeters(_ session: ControlOnlySession, unit: ControlOnlyConnection, slot: DeviceUnit) {
        clearControlDisplay(slot, blankLevels: true)
        guard unit.supportsMeters else { return }
        if session.meterPoll == nil { session.meterPoll = ControlOnlyMeterPoll(attachedAt: controlOnlyNow()) }
        // The rack already drives A. B must run even if A hasn't answered.
        guard slot == .b, drivesSecondaryMeters else { return }
        startSecondaryMeters(session, unit: unit)
    }

    @MainActor
    func startSecondaryMeters(_ session: ControlOnlySession, unit: ControlOnlyConnection) {
        guard session.secondaryMeterTask == nil, let poll = session.meterPoll else { return }
        session.secondaryMeterTask = Task { @MainActor [weak self, weak session] in
            let clock = ContinuousClock()
            while !Task.isCancelled {
                let next = clock.now + ControlOnlyMeterPoll.interval
                do {
                    guard let self, let session, self.secondControlOnlySession === session,
                          session.meterPoll === poll, session.secondaryConnection === unit else { return }
                    await poll.tick(self, session: session, unit: unit, area: self.selectedArea)
                }
                let now = clock.now
                if now > next {
                    poll.missedDeadlines(1 + Int(next.duration(to: now) / ControlOnlyMeterPoll.interval))
                }
                try? await clock.sleep(until: next)
            }
        }
    }

    @MainActor
    func readUSBMeter(_ connection: XPCDeviceConnection, scope: PropertyScope) async throws -> PropertyValue {
        let start = controlOnlyNow()
        usbMeterStatistics.begin()
        var valid = false
        defer { usbMeterStatistics.finish(success: valid, elapsed: controlOnlyNow() - start) }
        let value = try await connection.getProperty(PropertyAddress(selector: .meterData, scope: scope))
        if case let .data(bytes) = value {
            let group: UInt8 = scope == .output ? 1 : scope == .input ? 0 : 2
            valid = !TDMMeterPayload.isSetupPacketEcho(bytes, group: group, requestLength: 64)
        }
        usbMeterStatistics.recordSource(valid ? .unit : .card)
        return value
    }

    var canClearControlOnlyMeters: Bool {
        canClearControlOnlyMeters(in: controlOnlySession)
    }

    func canClearControlOnlyMeters(in session: ControlOnlySession) -> Bool {
        controlOnlyPending == nil && session.connection(in: self)?.supportsMeters == true
            && !hardwareWritesSuspended && !session.busy && session.levelGesture == nil
    }

    /// Capture the attachment before queuing either write. A stale strip
    /// cannot clear a replacement, even when the same slot is filled again.
    @MainActor @discardableResult
    func clearMeters(on unit: ControlOnlyConnection, session: ControlOnlySession) -> Task<Void, Never>? {
        guard canClearControlOnlyMeters(in: session), session.connection(in: self) === unit else { return nil }
        let wake = wakeValidationGeneration
        let generation = session.generation(in: self)
        let prefix = controlPrefix(session)
        if controlOnlyPair != nil {
            guard session === controlOnlySession || session === secondControlOnlySession else { return nil }
            session.meterPoll?.invalidatePendingSample()
            clearControlDisplay(session === controlOnlySession ? .a : .b, blankLevels: false)
        } else {
            guard session === controlOnlySession else { return nil }
            clearDisplayedMeterHolds()
        }
        return Task {
            await clearControlOnlyMeters(unit, session: session, wake: wake, generation: generation, prefix: prefix)
        }
    }

    @MainActor
    private func clearControlOnlyMeters(_ unit: ControlOnlyConnection, session: ControlOnlySession,
                                        wake: Int, generation: UUID, prefix: String) async {
        func current() -> Bool {
            (!session.requiresValidation || session.generation(in: self) == generation)
                && session.connection(in: self) === unit && wake == wakeValidationGeneration
        }
        guard current(), canClearControlOnlyMeters(in: session) else { return }
        session.busy = true
        defer { if current() { session.busy = false } }
        // Both original selectors (globalPeaksClear, globalOversClear) write
        // the same register and byte. Neither selector is a USB index.
        let clear = USBControlRequest(direction: .write, request: SymphonyIOCommand.clearMeters.rawValue, data: Data([1]))
        for _ in 0..<2 {
            guard current(), unit.supportsMeters, !hardwareWritesSuspended else { return }
            do { try await unit.userWrite(clear) }
            catch {
                if prefix.isEmpty { print("[Maestro] Clear Meters failed: \(error)") }
                else { noteUSBEvent(prefix + "Clear Meters failed") }
                return
            }
        }
        if !prefix.isEmpty { noteUSBEvent(prefix + "Clear Meters acknowledged") }
    }
}
