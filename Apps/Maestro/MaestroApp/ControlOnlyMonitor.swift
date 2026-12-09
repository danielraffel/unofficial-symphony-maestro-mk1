import SwiftUI
import MaestroCore
import MaestroDevice

/// The byte domains are the unit's, including attenuation rather than signed dB.
enum ControlOnlyMonitor {
    static let levels: [AudioPropertySelector] = [.outputLevel, .headphone1Level, .headphone2Level]
    static let mutes: [AudioPropertySelector] = [.outputMute, .headphone1Mute, .headphone2Mute]
    static let switches: [AudioPropertySelector] = mutes + [
        .outputDim, .headphone1Dim, .headphone2Dim,
        .outputSumToMono, .headphone1SumToMono, .headphone2SumToMono
    ]

    static func label(_ selector: AudioPropertySelector) -> String {
        switch selector {
        case .outputLevel: "Speaker level"
        case .headphone1Level: "Headphone 1 level"
        case .headphone2Level: "Headphone 2 level"
        case .headphone1Mute: "Headphone 1 mute"
        case .headphone2Mute: "Headphone 2 mute"
        case .headphone1Dim: "Headphone 1 dim"
        case .headphone2Dim: "Headphone 2 dim"
        case .headphone1SumToMono: "Headphone 1 sum to mono"
        case .headphone2SumToMono: "Headphone 2 sum to mono"
        case .activeSpeakerSet: "Speaker sets"
        default: selector.description
        }
    }

    static func key(_ selector: AudioPropertySelector) -> ControlOnlyKey {
        switch selector {
        case .outputMute: .speakerSwitch(.mute)
        case .outputDim: .speakerSwitch(.dim)
        case .outputSumToMono: .speakerSwitch(.sum)
        case .speakerOutputMode: .mainFormat
        case .headphone1RoutingID: .headphone(1)
        case .headphone2RoutingID: .headphone(2)
        default: .monitor(selector)
        }
    }

    static func permits(_ selector: AudioPropertySelector, value: UInt8, format: UInt8?, analog: Int) -> Bool {
        switch selector {
        case .activeSpeakerSet:
            guard let format else { return false }
            let sets = SpeakerOutputLogic.speakerSetCount(mode: UInt32(format))
            return analog > 0 && value > 0 && Int(value) < (1 << sets)
        case .outputLevel, .outputMute, .outputDim, .outputSumToMono:
            guard let format else { return false }
            if selector == .outputSumToMono {
                return SpeakerOutputLogic.sumToMonoEnabled(mode: UInt32(format), analogOutputChannels: analog)
            }
            return SpeakerOutputLogic.speakerControlsEnabled(mode: UInt32(format), analogOutputChannels: analog)
        default: return true
        }
    }
}

extension ControlOnlyPage {
    func reading(_ selector: AudioPropertySelector) -> UInt8? {
        settings[ControlOnlyMonitor.key(selector)]?.value
    }

    var toolbarOutputs: [KeyboardVolumeOutput] {
        guard unit.supportsMonitor else { return [] }
        return KeyboardVolumeOutput.entries(hasAnalogOutput: (layout?.analogOutputStripCount ?? 0) > 0,
                                            convertersOnly: false)
    }

    var speakerControlsEnabled: Bool {
        ControlOnlyMonitor.permits(.outputLevel, value: 0, format: reading(.speakerOutputMode),
                                   analog: layout?.analogOutputStripCount ?? 0)
    }

    func monitorLevel(_ selector: AudioPropertySelector) -> Double {
        if let gesture = state.controlOnlyLevelGesture, gesture.unit === unit,
           gesture.row.key == ControlOnlyMonitor.key(selector) {
            return -Double(gesture.lastAttenuation)
        }
        return -Double(reading(selector) ?? 64)
    }

    func monitorMuted(_ selector: AudioPropertySelector, level: AudioPropertySelector) -> Bool {
        reading(selector) == 1 || (reading(level) != nil && monitorLevel(level) == -64)
    }

    @discardableResult
    func toggleToolbarMute(_ output: KeyboardVolumeOutput) -> Task<Void, Never>? {
        guard let mute = output.muteSelector, let level = output.levelSelector else { return nil }
        return editMonitor(mute, value: monitorMuted(mute, level: level) ? 0 : 1)
    }

    @discardableResult
    func editMonitor(_ selector: AudioPropertySelector, value: UInt8) -> Task<Void, Never>? {
        guard let row = settings[ControlOnlyMonitor.key(selector)] else { return nil }
        return edit(row, to: value)
    }
}

/// Owned by one view so a disappearing knob cannot finish another view's drag.
@MainActor
final class ControlOnlyKnobEdit {
    private var dragging = false
    private var drag: ControlOnlyLevelGesture?

    func binding(_ selector: AudioPropertySelector, page: ControlOnlyPage) -> Binding<Double> {
        Binding(get: { page.monitorLevel(selector) }, set: { [self] level in
            guard level.isFinite else { return }
            let attenuation = UInt8(min(64, max(0, -level.rounded())))
            if dragging {
                guard let drag, drag.unit === page.unit, drag.row.key == ControlOnlyMonitor.key(selector) else { return }
                drag.send(attenuation)
            } else if let single = ControlOnlyLevelGesture(page: page, selector: selector) {
                single.send(attenuation)
                Task { await single.finish() }
            }
        })
    }

    func begin(_ selector: AudioPropertySelector, page: ControlOnlyPage) {
        guard !dragging else { return }
        dragging = true
        drag = ControlOnlyLevelGesture(page: page, selector: selector)
    }

    @discardableResult
    func end() -> Task<Void, Never>? {
        dragging = false
        guard let drag else { return nil }
        self.drag = nil
        return Task { await drag.finish() }
    }
}

/// One gesture owns a FIFO of changed knob samples. Every queued write is
/// scoped to the originating attachment and wake generation. Finish reads
/// just this register, including when a write completed short or timed out.
@Observable @MainActor
final class ControlOnlyLevelGesture {
    let unit: ControlOnlyConnection
    let row: ControlOnlySetting
    private let state: AppState
    private let wake: Int
    private var tail: Task<Void, Never>?
    private(set) var lastAttenuation: UInt8
    private var failed = false
    private var finishing = false

    init?(page: ControlOnlyPage, selector: AudioPropertySelector) {
        guard let row = page.settings[ControlOnlyMonitor.key(selector)],
              ControlOnlyMonitor.levels.contains(selector),
              ControlOnlyMonitor.permits(selector, value: row.value, format: page.reading(.speakerOutputMode),
                                         analog: page.layout?.analogOutputStripCount ?? 0),
              page.state.controlOnlyLevelGesture == nil, !page.state.controlOnlyBusy,
              let currentRow = page.state.controlOnlyRows.first(where: { $0.revision == row.revision }),
              page.state.device === page.unit, !page.state.hardwareWritesSuspended else { return nil }
        unit = page.unit
        state = page.state
        wake = state.wakeValidationGeneration
        self.row = currentRow
        lastAttenuation = currentRow.value
        state.controlOnlyLevelGesture = self
    }

    private var current: Bool {
        state.device === unit && !state.hardwareWritesSuspended && state.wakeValidationGeneration == wake
            && state.controlOnlyLevelGesture === self
    }

    func send(_ attenuation: UInt8) {
        guard !finishing, current, attenuation <= 64, attenuation != lastAttenuation, let apply = row.edit else { return }
        lastAttenuation = attenuation
        let previous = tail
        tail = Task {
            await previous?.value
            guard current, !failed else { return }
            let edit = ControlOnlyEdit(unit: unit, current: { self.current }, didRoute: { _ in })
            do { try await apply(attenuation, edit) } catch { failed = true }
        }
    }

    func finish() async {
        guard !finishing else { return }
        finishing = true
        await tail?.value
        defer { if state.controlOnlyLevelGesture === self { state.controlOnlyLevelGesture = nil } }
        guard current, let request = row.frontPanelRead else { return }
        let value = try? await unit.read(request).first
        guard current, let i = state.controlOnlyRows.firstIndex(where: { $0.revision == row.revision }) else { return }
        if let value, value <= 64 { state.controlOnlyRows[i].value = value }
        else {
            state.controlOnlyRows.remove(at: i)
            state.controlOnlyRetryAt = min(state.controlOnlyRetryAt, state.controlOnlyNow() + 2)
        }
    }
}
