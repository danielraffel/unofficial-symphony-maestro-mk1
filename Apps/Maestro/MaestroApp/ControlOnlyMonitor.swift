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
        if let gesture = session.levelGesture, gesture.unit === unit,
           gesture.row.key == ControlOnlyMonitor.key(selector) {
            return -Double(gesture.lastValue)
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
@Observable @MainActor
final class ControlOnlyKnobEdit {
    @MainActor private struct Target {
        let page: ControlOnlyPage
        let row: ControlOnlySetting
        let generation: UUID
        let wake: Int
        let id = UUID()

        var current: Bool {
            let state = page.state
            return page.session.connection(in: state) === page.unit && page.session.generation(in: state) == generation &&
                state.wakeValidationGeneration == wake && !state.hardwareWritesSuspended &&
                page.session.knobOwners[row.key] == id
        }

        func gesture(for byte: UInt8) -> ControlOnlyLevelGesture? {
            guard current, let livePage = ControlOnlyPage(page.state, session: page.session), let live = livePage.settings[row.key],
                  live.trimReadback?.value == row.trimReadback?.value,
                  live.frontPanelRead?.request == row.frontPanelRead?.request,
                  live.choices.contains(where: { $0.0 == byte }), !live.unavailable.contains(byte)
            else { return nil }
            return ControlOnlyLevelGesture(page: livePage, row: live)
        }
    }

    private var target: Target?
    private var draft: UInt8?
    private var released: (target: Target, value: UInt8)?

    private func draftValue(_ key: ControlOnlyKey?, page: ControlOnlyPage) -> UInt8? {
        if let target, target.page.unit === page.unit, target.row.key == key, target.current { return draft }
        if let released, released.target.page.unit === page.unit, released.target.row.key == key,
           released.target.current { return released.value }
        return nil
    }
    private var drag: ControlOnlyLevelGesture?

    func binding(_ field: ControlOnlyChannelField, strip: ControlOnlyStrip) -> Binding<Double> {
        let row = strip[field]
        return Binding(get: {
            let gesture = strip.page.session.levelGesture
            let byte = self.draftValue(row?.key, page: strip.page) ?? (gesture?.row.revision == row?.revision ? gesture?.lastValue : row?.value)
            return field == .gain ? Double(byte ?? 0) : Double(Int8(bitPattern: byte ?? 0)) * strip.trimStep
        }, set: { value in
            guard let row, value.isFinite else { return }
            let byte: UInt8?
            if field == .gain {
                byte = UInt8(exactly: InputChannelLogic.clampGain(value, level: strip.level).rounded())
            } else {
                byte = Int8(exactly: (value / strip.trimStep).rounded()).map(UInt8.init(bitPattern:))
            }
            if let byte { self.send(byte, row: row, page: strip.page) }
        })
    }

    func begin(_ field: ControlOnlyChannelField, strip: ControlOnlyStrip) {
        begin(strip[field], page: strip.page)
    }

    func binding(_ selector: AudioPropertySelector, page: ControlOnlyPage) -> Binding<Double> {
        Binding(get: { self.draftValue(ControlOnlyMonitor.key(selector), page: page).map { -Double($0) } ?? page.monitorLevel(selector) }, set: { level in
            guard level.isFinite, let row = page.settings[ControlOnlyMonitor.key(selector)] else { return }
            self.send(UInt8(min(64, max(0, -level.rounded()))), row: row, page: page)
        })
    }

    private func send(_ byte: UInt8, row: ControlOnlySetting, page: ControlOnlyPage) {
        let single = target == nil
        if single { begin(row, page: page) }
        guard let target, target.current, target.page.unit === page.unit, target.row.key == row.key else { return }
        draft = byte
        if drag == nil { drag = target.gesture(for: byte) }
        drag?.send(byte)
        if single { end() }
    }

    func begin(_ selector: AudioPropertySelector, page: ControlOnlyPage) {
        begin(page.settings[ControlOnlyMonitor.key(selector)], page: page)
    }

    private func begin(_ row: ControlOnlySetting?, page: ControlOnlyPage) {
        guard target == nil, let row, page.session.connection(in: page.state) === page.unit, !page.state.hardwareWritesSuspended else { return }
        let next = Target(page: page, row: row, generation: page.session.generation(in: page.state), wake: page.state.wakeValidationGeneration)
        page.session.knobOwners[row.key] = next.id
        page.session.knobWaiters.removeValue(forKey: row.key)?.resume()
        target = next
        drag = ControlOnlyLevelGesture(page: page, row: row)
    }

    @discardableResult
    func end() -> Task<Void, Never>? {
        guard let target else { return nil }
        let value = draft
        self.target = nil
        draft = nil
        if let drag {
            self.drag = nil
            return Task { await drag.finish() }
        }
        guard let value, target.current else { return nil }
        released = (target, value)
        return Task {
            defer { if released?.target.id == target.id { released = nil } }
            let session = target.page.session
            while target.current && (session.busy || session.levelGesture != nil) {
                await withCheckedContinuation { session.knobWaiters[target.row.key] = $0 }
            }
            guard let final = target.gesture(for: value) else { return }
            final.send(value)
            await final.finish()
        }
    }
}

/// One gesture sends the latest sample after each write completes. Each write is
/// scoped to the originating attachment and wake generation. Finish reads
/// just this register, including when a write completed short or timed out.
@Observable @MainActor
final class ControlOnlyLevelGesture {
    let unit: ControlOnlyConnection
    let row: ControlOnlySetting
    private let state: AppState
    private let session: ControlOnlySession
    private let generation: UUID
    private let wake: Int
    private let owner: UUID?
    private var tail: Task<Void, Never>?
    private var pending: UInt8?
    private var validated = false
    private(set) var lastValue: UInt8
    private var failed = false
    private var finishing = false

    convenience init?(page: ControlOnlyPage, selector: AudioPropertySelector) {
        guard let row = page.settings[ControlOnlyMonitor.key(selector)] else { return nil }
        self.init(page: page, row: row)
    }

    init?(page: ControlOnlyPage, row: ControlOnlySetting) {
        switch row.key {
        case let .monitor(selector) where ControlOnlyMonitor.levels.contains(selector):
            guard ControlOnlyMonitor.permits(selector, value: row.value, format: page.reading(.speakerOutputMode),
                                             analog: page.layout?.analogOutputStripCount ?? 0) else { return nil }
        case .channel(_, _, .gain), .channel(_, _, .trim): break
        default: return nil
        }
        guard page.session.levelGesture == nil, !page.session.busy,
              let currentRow = page.session.rows.first(where: { $0.revision == row.revision }),
              page.session.connection(in: page.state) === page.unit, !page.state.hardwareWritesSuspended else { return nil }
        unit = page.unit
        state = page.state
        session = page.session
        generation = session.generation(in: state)
        wake = state.wakeValidationGeneration
        owner = session.knobOwners[row.key]
        self.row = currentRow
        lastValue = currentRow.value
        session.levelGesture = self
    }

    private var current: Bool {
        session.connection(in: state) === unit && session.generation(in: state) == generation && !state.hardwareWritesSuspended && state.wakeValidationGeneration == wake
            && session.levelGesture === self && session.knobOwners[row.key] == owner
    }

    func send(_ value: UInt8) {
        guard !finishing, current, value != lastValue, row.choices.contains(where: { $0.0 == value }),
              let apply = row.edit else { return }
        lastValue = value
        pending = value
        guard tail == nil else { return }
        tail = Task {
            defer { tail = nil }
            let edit = ControlOnlyEdit(session: session, unit: unit, current: { self.current }, didRoute: { _ in })
            do {
                guard current, !failed else { return }
                if !validated {
                    try await row.validateTrim?(unit)
                    validated = true
                }
                while current, let next = pending {
                    pending = nil
                    try await apply(next, edit)
                }
            } catch { failed = true }
        }
    }

    func finish() async {
        guard !finishing else { return }
        finishing = true
        await tail?.value
        defer { if session.levelGesture === self { session.levelGesture = nil } }
        guard current, let request = row.trimReadback ?? row.frontPanelRead else { return }
        let bytes = try? await unit.read(request)
        let value = row.trimReadback == nil ? bytes?.first : (bytes?.first == 1 ? bytes?.last : nil)
        guard current, let i = session.rows.firstIndex(where: { $0.revision == row.revision }) else { return }
        if let value, row.choices.contains(where: { $0.0 == value }) { session.rows[i].value = value }
        else {
            session.rows.remove(at: i)
            session.retryAt = min(session.retryAt, state.controlOnlyNow() + 2)
        }
    }
}
