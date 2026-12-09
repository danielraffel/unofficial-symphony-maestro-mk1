import Foundation
import MaestroCore
import MaestroDevice

/// One poller per attachment. The rack owns the lifetime of its polling task.
final class ControlOnlyMeterPoll {
    static let interval: Duration = .milliseconds(100)
    private var nextRead: TimeInterval
    private var group: SymphonyIOMeterGroup?
    private var discardFirst = true
    private var failures = 0
    private var failedBursts = 0
    private var inFlight = false
    private var generation = 0

    init(attachedAt: TimeInterval) { nextRead = attachedAt + 3 }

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
        func visible() -> Bool {
            state.controlOnly === unit && state.controlOnlyMeterPoll === self && unit.supportsMeters && unit.isConnected
                && !state.hardwareWritesSuspended && !Task.isCancelled
                && state.selectedArea == area && (area == .input || area == .output) && state.usbMeterWindowVisible()
        }
        guard visible() else {
            if state.controlOnlyMeterPoll === self { stop(state, area: area == .input || area == .output ? area : nil) }
            return
        }
        guard !inFlight, !state.controlOnlyBusy, state.controlOnlyLevelGesture == nil, state.controlOnlyNow() >= nextRead,
              let first = state.controlOnlyCards.0, let second = state.controlOnlyCards.1 else { return }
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
        let data = try? await unit.read(SymphonyIORequestBuilder.getMeterData(group: wanted))
        guard visible(), epoch == generation, wake == state.wakeValidationGeneration else { return }
        guard let data, !TDMMeterPayload.isSetupPacketEcho(data, group: wanted.rawValue, requestLength: 64) else {
            failures += 1
            print("[Maestro] Control-only meter read failed (\(failures)/3)")
            if failures == 3 {
                stop(state)
                state.controlOnlyMetersUnavailable = true
                // Back off: 10 s, 30 s, then a minute between attempts.
                failedBursts += 1
                nextRead = state.controlOnlyNow() + (failedBursts == 1 ? 10 : failedBursts == 2 ? 30 : 60)
            }
            return
        }
        failures = 0
        failedBursts = 0
        if discardFirst { discardFirst = false; return }
        state.controlOnlyMetersUnavailable = false
        let layout = CardLayout(slot1: first, slot2: second)
        let count = input ? layout.analogInputStripCount : layout.analogOutputStripCount
        let analog = state.tdmMeterReadings(from: data, count: count, isInput: input, layout: layout)
        let digital = TDMMeterPayload.digitalReadings(data, layout: layout, isInput: input)
        if input {
            state.inputMeterLevels = analog.map(\.level)
            state.digitalInputMeterLevels = digital.map(\.level)
        } else {
            state.outputMeterLevels = analog.map(\.level)
            state.digitalOutputMeterLevels = digital.map(\.level)
        }
        state.updateMeterHolds(over: [input ? .input : .output: AppState.overChannels(analog),
                                      input ? .digitalInput : .digitalOutput: AppState.overChannels(digital)])
    }
}

extension AppState {
    var canClearControlOnlyMeters: Bool {
        controlOnly?.supportsMeters == true && !hardwareWritesSuspended && !controlOnlyBusy && controlOnlyLevelGesture == nil
    }

    @MainActor
    func clearControlOnlyMeters(_ unit: ControlOnlyConnection, wake: Int) async {
        guard controlOnly === unit, unit.supportsMeters, !controlOnlyBusy, controlOnlyLevelGesture == nil,
              wake == wakeValidationGeneration, !hardwareWritesSuspended else { return }
        controlOnlyBusy = true
        defer {
            if controlOnly === unit && wake == wakeValidationGeneration { controlOnlyBusy = false }
        }
        // Both original selectors (globalPeaksClear, globalOversClear) write
        // the same register and byte. Neither selector is a USB index.
        let clear = USBControlRequest(direction: .write, request: SymphonyIOCommand.clearMeters.rawValue, data: Data([1]))
        for _ in 0..<2 {
            guard device === unit, unit.supportsMeters, !hardwareWritesSuspended,
                  wake == wakeValidationGeneration else { return }
            do { try await unit.userWrite(clear) }
            catch { print("[Maestro] Clear Meters failed: \(error)"); return }
        }
    }
}
