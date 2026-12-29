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

/// One poller per attachment. The rack owns the lifetime of its polling task.
final class ControlOnlyMeterPoll {
    static let interval: Duration = .milliseconds(50)
    private var nextRead: TimeInterval
    private var group: SymphonyIOMeterGroup?
    private var discardFirst = true
    private var failures = 0
    private var failedBursts = 0
    private var statistics = MeterReadStatistics(defaultSource: .unit)
    private var inFlight = false
    private var generation = 0

    init(attachedAt: TimeInterval) { nextRead = attachedAt + 3 }

    func missedDeadlines(_ count: Int) { statistics.skipped += count }

    func secondsUntilEligible(now: TimeInterval) -> TimeInterval { max(0, nextRead - now) }

    func stop(_ state: AppState, area: NavigationArea? = nil) {
        guard let group, area == nil || area == (group == .input ? .input : .output) else { return }
        print("[Maestro] Control-only meters stopped")
        self.group = nil
        generation += 1
        discardFirst = true
        failures = 0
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
        func visible() -> Bool {
            session.connection(in: state) === unit && session.meterPoll === self && unit.supportsMeters && unit.isConnected
                && !state.hardwareWritesSuspended && !Task.isCancelled
                && state.selectedArea == area && (area == .input || area == .output) && state.usbMeterWindowVisible()
        }
        guard visible() else {
            if session.meterPoll === self { stop(state, area: area == .input || area == .output ? area : nil) }
            return
        }
        if let line = statistics.tick("Control-only", now: state.controlOnlyNow()) { state.noteMeterEvent(line) }
        guard !inFlight else { statistics.skipped += 1; return }
        guard !session.busy, session.levelGesture == nil, state.controlOnlyNow() >= nextRead,
              let first = session.cards.0, let second = session.cards.1 else { return }
        let input = area == .input
        let wanted: SymphonyIOMeterGroup = input ? .input : .output
        if wanted != group {
            stop(state)
            group = wanted
            print("[Maestro] Control-only meters started (\(area.rawValue))")
        }
        inFlight = true
        defer { inFlight = false }
        let epoch = generation
        let wake = state.wakeValidationGeneration
        let start = state.controlOnlyNow()
        statistics.begin()
        let data = try? await unit.read(SymphonyIORequestBuilder.getMeterData(group: wanted))
        let duration = max(0, state.controlOnlyNow() - start)
        let valid = data.map { !TDMMeterPayload.isSetupPacketEcho($0, group: wanted.rawValue, requestLength: 64) } ?? false
        statistics.finish(success: valid, elapsed: duration)
        if valid { statistics.recordSource(.unit) }
        guard visible(), epoch == generation, wake == state.wakeValidationGeneration else { return }
        guard let data, valid else {
            failures += 1
            print("[Maestro] Control-only meter read failed (\(failures)/3)")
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

    @MainActor
    func clearControlOnlyMeters(_ unit: ControlOnlyConnection, session: ControlOnlySession, wake: Int) async {
        guard controlOnlyPending == nil, session.connection(in: self) === unit, unit.supportsMeters, !session.busy, session.levelGesture == nil,
              wake == wakeValidationGeneration, !hardwareWritesSuspended else { return }
        session.busy = true
        defer {
            if session.connection(in: self) === unit && wake == wakeValidationGeneration { session.busy = false }
        }
        // Both original selectors (globalPeaksClear, globalOversClear) write
        // the same register and byte. Neither selector is a USB index.
        let clear = USBControlRequest(direction: .write, request: SymphonyIOCommand.clearMeters.rawValue, data: Data([1]))
        for _ in 0..<2 {
            guard session.connection(in: self) === unit, unit.supportsMeters, !hardwareWritesSuspended,
                  wake == wakeValidationGeneration else { return }
            do { try await unit.userWrite(clear) }
            catch { print("[Maestro] Clear Meters failed: \(error)"); return }
        }
    }
}
