import SwiftUI
import MaestroCore
import MaestroDevice

enum ControlOnlyChannelField: String, CaseIterable {
    case level = "analog level", digital = "digital reference", trim
    case softLimit = "soft limit", gain, phase = "polarity invert", hpf = "high-pass filter"
    case phantom = "phantom power", group = "gain group", insert = "Insert", insertReturn = "Insert return"
}

enum ControlOnlySpeakerSwitch: String, CaseIterable {
    // SymphonyIO.cpp:6116-6118 clears the speaker switches in this order.
    case sum = "Sum to Mono", dim = "Dim", mute = "Mute"

    var address: PropertyAddress {
        switch self {
        case .sum: PropertyAddress(selector: .outputSumToMono)
        case .dim: PropertyAddress(selector: .outputDim)
        case .mute: PropertyAddress(selector: .outputMute)
        }
    }
}

enum ControlOnlyKey: Hashable {
    case monitor(AudioPropertySelector)
    case speakerSwitch(ControlOnlySpeakerSwitch)
    case channel(NavigationArea, Int, ControlOnlyChannelField)
    case coax(NavigationArea, Int), optical(Int), headphone(Int), bank(Int)
    case mainFormat, peakHold, overHold, loopSync

    /// No other setting's value, choices or presence depends on this one.
    /// A level, an output's digital reference (its trim range), a gain group,
    /// an insert, a format, a source or a meter bank does not stand alone.
    var standsAlone: Bool {
        switch self {
        case .monitor, .speakerSwitch, .peakHold, .overHold, .loopSync: true
        case .channel(_, _, .trim), .channel(.input, _, .digital), .channel(_, _, .softLimit), .channel(_, _, .gain),
             .channel(_, _, .phase), .channel(_, _, .hpf), .channel(_, _, .phantom), .channel(_, _, .insertReturn): true
        default: false
        }
    }

    var label: String {
        switch self {
        case let .channel(area, index, field): "\(area.rawValue) \(index + 1) \(field.rawValue)"
        case let .coax(area, slot): "Module \(slot + 1) coax \(area == .input ? "replaces" : "mirrors")"
        case let .optical(slot): "Module \(slot + 1) optical format"
        case let .headphone(number): "Headphone \(number) source"
        case let .bank(number): "Meter bank \(number)"
        case let .monitor(selector): ControlOnlyMonitor.label(selector)
        case let .speakerSwitch(control): control.rawValue
        case .mainFormat: "Analog Out Format"
        case .peakHold: "Peak hold"
        case .overHold: "Over hold"
        case .loopSync: "Use Loop Sync"
        }
    }
}

/// A snapshot of the controls read on one attachment. Menus capture this
/// snapshot so a selection can't be delivered to a replacement unit.
@MainActor
struct ControlOnlyPage {
    let state: AppState
    let session: ControlOnlySession
    let unit: ControlOnlyConnection
    let slot: DeviceUnit
    private let generation: UUID

    var isCurrent: Bool {
        session.connection(in: state) === unit && generation == session.generation(in: state)
    }

    var clearAction: () -> Void {
        {
            guard isCurrent else { return }
            state.clearMeters(on: unit, session: session)
        }
    }

    func resetTrims(_ area: NavigationArea) async {
        guard isCurrent else { return }
        await state.resetControlOnlyTrims(area, on: unit, session: session)
    }

    let layout: CardLayout?
    let settings: [ControlOnlyKey: ControlOnlySetting]

    init?(_ state: AppState) {
        self.init(state, session: state.controlOnlySession)
    }

    init?(_ state: AppState, session: ControlOnlySession) {
        guard state.controlOnlyPending == nil, session.isActive(in: state),
              let unit = session.connection(in: state) else { return nil }
        slot = session === state.controlOnlySession ? .a : .b
        generation = session.generation(in: state)
        self.session = session
        self.state = state
        self.unit = unit
        let rows = Dictionary(uniqueKeysWithValues: session.rows.map { ($0.key, $0) })
        settings = rows
        if let first = session.cards.0, let second = session.cards.1 {
            let coax = (0..<2).map { slot in
                UInt32(rows[.coax(.input, slot)]?.value ?? 0)
            }
            layout = CardLayout(slot1: first, slot2: second, naming: .init(spdifReplace: coax))
        } else {
            layout = nil
        }
    }

    /// What a setting's menu shows: the choice just made while the settings
    /// that depend on it are re-read, otherwise the value.
    func shownValue(_ row: ControlOnlySetting) -> UInt8 {
        session.chosen.flatMap { $0.key == row.key ? $0.value : nil } ?? row.value
    }
    func shown(_ row: ControlOnlySetting) -> String { row.label(shownValue(row)) }

    /// The same for a menu that has its own names, only while it differs.
    func chosen(_ key: ControlOnlyKey) -> UInt32? {
        session.chosen.flatMap { $0.key == key ? UInt32($0.value) : nil }
    }

    @discardableResult
    func edit(_ row: ControlOnlySetting, to value: UInt8) -> Task<Void, Never> {
        Task { await state.editControlOnly(row, to: value, on: unit, session: session) }
    }

    var clockSource: String? {
        guard unit.identifier.mode == .proToolsHD, let raw = session.clock?.updates?.clockSource,
              let source = SymphonyIOClockSource(rawValue: raw), source != .unknown else { return nil }
        return StatusBarClock.hdSource
    }

    struct InfoRow {
        let label: String
        let value: String
        var component: SymphonyVersionComponent?
        var card: IOCardType?
    }

    // The page and Copy use the same rows, including partial readings.
    var infoRows: [InfoRow] {
        var rows = [InfoRow(label: "Audio Interface Mode", value: unit.identifier.mode.modeDescription)]
        guard isCurrent, let report = session.report, report.token == unit.token else { return rows }
        if let id = report.controlOnlyIdentity {
            rows.append(InfoRow(label: "Hardware ID", value: SymphonyHardwareID.text(id)))
        }
        if let firmware = report.firmware, DeviceInfoReport.versionText(firmware) != "Unknown" {
            rows.append(InfoRow(label: "Firmware", value: firmware, component: .overall))
        }
        let versions = session.fpgaVersions
        if let main = versions?.text(.mainFPGA) {
            rows.append(InfoRow(label: "FPGA Version", value: main, component: .mainFPGA))
        }
        for (index, card) in [session.cards.0, session.cards.1].enumerated() {
            guard let card else { continue }
            let component = SymphonyVersionComponent.fpga(slot: index)
            let value = DeviceInfoReport.boardLine(.detected(card), version: versions?.text(component))
                .replacingOccurrences(of: ", Version: Unknown", with: "")
            rows.append(InfoRow(label: "IOBoard \(index + 1)", value: value, component: component, card: card))
        }
        return rows
    }

    var infoText: String {
        // Copied text says which of two units it describes.
        let name = state.controlOnlyUnits.count >= 2 ? ["Device Name: \(state.controlOnlyDeviceName)"] : []
        return (name + infoRows.map { "\($0.label): \($0.value)" }).joined(separator: "\n")
    }

    var monitorRows: [ControlOnlySetting] {
        let keys: [ControlOnlyKey] = [.mainFormat] + ControlOnlySpeakerSwitch.allCases.map(ControlOnlyKey.speakerSwitch)
            + [.headphone(1), .headphone(2)]
        return keys.compactMap { settings[$0] }
    }

    /// Whether one of the 8MicPre's inputs is at Mic or Instrument.
    var showsPreampRows: Bool {
        guard let layout, layout.slot2 == .micPre8 else { return false }
        return strips(for: .input).contains {
            $0.id < min(8, layout.slot1.analogInputChannels) && $0.level.isPreampLevel
        }
    }

    func strips(for area: NavigationArea) -> [ControlOnlyStrip] {
        guard let layout else { return [] }
        let count = area == .input ? layout.analogInputStripCount : layout.analogOutputStripCount
        return (0..<count).compactMap { ControlOnlyStrip(page: self, area: area, index: $0) }
    }
}

/// Projects wire values into the same channel models the audio strips render.
/// Missing controls have no callback and never display a model default.
@MainActor
struct ControlOnlyStrip: Identifiable {
    let page: ControlOnlyPage
    let area: NavigationArea
    let id: Int
    let level: AnalogInputLevel

    init?(page: ControlOnlyPage, area: NavigationArea, index: Int) {
        guard let byte = page.settings[.channel(area, index, .level)]?.value,
              let level = AnalogInputLevel(rawValue: UInt32(byte)) else { return nil }
        self.page = page
        self.area = area
        self.id = index
        self.level = level
    }

    subscript(_ field: ControlOnlyChannelField) -> ControlOnlySetting? {
        page.settings[.channel(area, id, field)]
    }

    var fixedInputLevelLabel: String? {
        guard area == .input, let row = self[.level], row.choices.count == 1 else { return nil }
        return row.displayed
    }

    func chosen(_ field: ControlOnlyChannelField) -> UInt32? { page.chosen(.channel(area, id, field)) }

    var showsSignalMeter: Bool { page.unit.supportsMeters && !page.session.metersUnavailable }

    var trimStep: Double { InputChannelLogic.trimRange(for: level)?.step ?? 0.1 }
    var trim: Double { Double(Int8(bitPattern: self[.trim]?.value ?? 0)) * trimStep }

    var input: InputChannelState {
        InputChannelState(gain: Double(self[.gain]?.value ?? 0), phantom: self[.phantom]?.value == 1,
                          phase: self[.phase]?.value == 1, hpf: self[.hpf]?.value == 1,
                          softLimit: UInt32(self[.softLimit]?.value ?? 0), inputType: level.rawValue, trim: trim,
                          digitalRefLevel: UInt32(self[.digital]?.value ?? 0), group: UInt32(self[.group]?.value ?? 0),
                          insert: UInt32(self[.insert]?.value ?? 0), insertReturn: self[.insertReturn]?.value == 1)
    }

    var output: OutputChannelState {
        OutputChannelState(analogRefLevel: level.rawValue, digitalRefLevel: UInt32(self[.digital]?.value ?? 0), trim: trim)
    }

    func action<T>(_ field: ControlOnlyChannelField, encode: @escaping (T) -> UInt8) -> ((T) -> Void)? {
        guard let row = self[field] else { return nil }
        return { page.edit(row, to: encode($0)) }
    }

    var trimAction: ((Double) -> Void)? {
        action(.trim) { UInt8(bitPattern: Int8(($0 / trimStep).rounded())) }
    }
}

struct ControlOnlyRack: View {
    let page: ControlOnlyPage
    let area: NavigationArea
    @AppStorage("rememberControlTabScrollPositions") private var rememberControlTabScrollPositions = true
    @State private var confirmReset = false
    @State private var editing: Int?
    @FocusState private var focus: Int?

    var body: some View {
        let strips = page.strips(for: area)
        let showTrims = page.state.controlOnlyShowsTrims(area)
        VStack(alignment: .leading, spacing: 0) {
            if strips.contains(where: { $0[.trim] != nil }) {
                HStack {
                    Button { page.state.toggleControlOnlyTrims(area) } label: { TrimsToggleLabel(shown: showTrims) }
                        .maestroHelp("Show or hide the Trim faders on every strip.")
                    Button("Reset Trims") { confirmReset = true }
                        .maestroHelp("Reset Trims — sets every trim on this page to 0.0 dB and changes nothing else.")
                }
                .buttonStyle(.bordered).controlSize(.small)
                .frame(height: PageToolbarRow.height).padding(.horizontal, 16).padding(.vertical, 6)
                .alert("Reset All \(area.rawValue) Trims?", isPresented: $confirmReset) {
                    Button("Cancel", role: .cancel) {}
                    Button("Reset All Trims", role: .destructive) {
                        Task { await page.state.resetControlOnlyTrims(area, on: page.unit, session: page.session) }
                    }
                }
            }
            ViewportReader {
                ScrollViewReader { proxy in
                    ControlTabScrollObserver(
                        appState: page.state,
                        area: area,
                        axes: .horizontal,
                        restoreToken: ControlTabScrollRestoreToken(cardLayout: page.state.cardLayoutToken),
                        defaultScrollAnchor: .topLeading,
                        defaultScrollAnchorRole: .alignment
                    ) {
                        // As Input/Output: strips and dividers are as tall as the
                        // strips' content; the rack fills the page so the scroll
                        // bar sits flush at the bottom.
                        ControlOnlyColumns(page: page, area: area, strips: strips, showTrims: showTrims,
                                           openingOffset: rememberControlTabScrollPositions
                                               ? page.state.controlTabScrollOffset(for: area) : 0,
                                           editing: $editing, focus: $focus)
                            .fixedSize(horizontal: false, vertical: true)
                            .channelRack()
                            .animation(.stripHeight, value: [showTrims, area == .input && page.showsPreampRows])
                            .frame(maxHeight: .infinity, alignment: .top)
                            .modifier(ViewportMinHeight { StripRackSizing.height(in: $0) })
                            .padding(.horizontal, 9)
                            .padding(.vertical, 8)
                    }
                    .onChange(of: editing) { _, id in if let id { proxy.scrollTo(TrimStripID(strip: id, unit: page.slot)) } }
                }
            }
        }
        .modifier(ControlOnlyPolling(page: page, area: area))
        .safeAreaInset(edge: .bottom, alignment: .leading, spacing: 0) {
            ControlOnlyRetries(page: page, area: area)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(page.state.hardwareWritesSuspended)
    }
}

/// Each section supplies its own editor and focus. Only the scroll reader
/// is shared, so its IDs include the unit as well as the channel number.
struct ControlOnlyColumns: View {
    let page: ControlOnlyPage
    let area: NavigationArea
    let strips: [ControlOnlyStrip]
    let showTrims: Bool
    /// The strips', as on the normal pages.
    private var height: RackHeight { strips.isEmpty ? .natural : .row }
    let openingOffset: CGFloat
    /// In a unit's section beside its name panel, where the outer strips are
    /// rounded; alone, the rack rounds its own ends (`channelRack`).
    let inUnitSection: Bool
    /// An input of the unit beside this one is at Mic or Instrument: its taller
    /// strips set the row's height, as on the normal Input page.
    let rowShowsPreampRows: Bool
    @Binding var editing: Int?
    let focus: FocusState<Int?>.Binding

    init(page: ControlOnlyPage, area: NavigationArea, strips: [ControlOnlyStrip], showTrims: Bool,
         openingOffset: CGFloat = 0, inUnitSection: Bool = false, rowShowsPreampRows: Bool = false, editing: Binding<Int?>,
         focus: FocusState<Int?>.Binding) {
        self.page = page
        self.area = area
        self.strips = strips
        self.showTrims = showTrims
        self.openingOffset = openingOffset
        self.inUnitSection = inUnitSection
        self.rowShowsPreampRows = rowShowsPreampRows
        self._editing = editing
        self.focus = focus
    }

    var body: some View {
        let coax = [0, 1].compactMap { page.settings[.coax(area, $0)] }
        let monitorShown = area == .output
            && (page.unit.supportsMonitor || page.monitorRows.contains { $0.edit != nil })
        let panelShown = monitorShown || !coax.isEmpty
        let preampRows = rowShowsPreampRows || (area == .input && page.showsPreampRows)
        let pairs = !page.unit.supportsMeters ? []
            : (area == .input ? page.layout?.digitalInputPairs : page.layout?.digitalOutputPairs) ?? []
        return HStack(alignment: .top, spacing: 0) {
            AnalogChannelStrips(indices: strips, sectionFollows: panelShown || (inUnitSection && pairs.isEmpty),
                                startsSection: { inUnitSection && $0.id == strips.first?.id },
                                openingOffset: openingOffset,
                                stripHeight: ConverterUnitPanel.symphonyStripHeight(
                                    input: area == .input, trims: showTrims, preampRows: preampRows),
                                before: { _ in EmptyView() }) { strip in
                let entry = LevelReadoutEntry(id: strip.id, editing: $editing, focus: focus) { current, forward in
                    LevelEntry.neighbour(of: current, in: strips.map(\.id), forward: forward) { index in
                        page.settings[.channel(area, index, .gain)] != nil ||
                        (showTrims && page.settings[.channel(area, index, .trim)] != nil)
                    }
                }
                let id = TrimStripID(strip: strip.id, unit: page.slot)
                #if DEBUG
                let _ = DrawnControls.readout?(id, entry)
                #endif
                if area == .input {
                    InputChannelStripView.controlOnly(strip, showTrims: showTrims, entry: entry, rackShowsPreampRows: preampRows)
                        .background(GeometryReader { geo in
                            Color.clear.preference(key: AnalogStripHeightKey.self, value: geo.size.height)
                        })
                        .id(id)
                        #if DEBUG
                        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                            DrawnControls.frame?("\(id.unit.rawValue).\(id.strip)", $0)
                        }
                        #endif
                } else {
                    OutputChannelStripView.controlOnly(strip, showTrims: showTrims, entry: entry)
                        .background(GeometryReader { geo in
                            Color.clear.preference(key: AnalogStripHeightKey.self, value: geo.size.height)
                        })
                        .id(id)
                        #if DEBUG
                        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                            DrawnControls.frame?("\(id.unit.rawValue).\(id.strip)", $0)
                        }
                        #endif
                }
            }
            // As the Input and Output pages: the monitor and DIGITAL columns
            // are one outlined panel, with a divider between them and none
            // after the last strip.
            if panelShown {
                HStack(alignment: .top, spacing: 0) {
                    if area == .output {
                        if page.unit.supportsMonitor {
                            AudioOutputControlsView(appState: page.state, unit: page.slot, monitorFor: page)
                        } else { monitorColumn }
                    }
                    if !coax.isEmpty {
                        if monitorShown { RackDivider(color: RackPalette.panelDivider) }
                        DigitalCoaxColumn(isInput: area == .input) {
                            ForEach(coax) { row in coaxMenu(row) }
                        }
                        .rackHeight(height)
                    }
                }
                .fixedSize(horizontal: false, vertical: height != .row)
                .rackSectionOutline()
            }
            ForEach(Array(pairs.enumerated()), id: \.offset) { index, pair in
                // As the Output page: none before the first digital pair.
                if index > 0 || !panelShown { RackDivider() }
                ControlOnlyDigitalMeter(page: page, pair: pair, input: area == .input, height: height)
                    .rackCardRounding(leading: index == 0 && panelShown,
                                      trailing: inUnitSection && index == pairs.count - 1)
                    .opacity(page.session.metersUnavailable ? 0 : 1)
            }
        }
    }

    @ViewBuilder private var monitorColumn: some View {
        let rows = page.monitorRows.filter { $0.edit != nil }
        if !rows.isEmpty {
            VStack(spacing: 6) { ForEach(rows) { row in menu(row) } }
                .frame(width: 128).padding(.horizontal, 8).padding(.vertical, 6)
                .rackHeight(height)
        }
    }

    @ViewBuilder private func coaxMenu(_ row: ControlOnlySetting) -> some View {
        if case let .coax(area, slot) = row.key {
            let pair = slot == 0 ? "1-2" : "3-4"
            VStack(alignment: .leading, spacing: 2) {
                Text("SPDIF Coax\n\(pair) \(area == .input ? "Replaces" : "Mirrors")")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                PillMenu(text: page.shown(row), fontSize: 9, pillHeight: 20, toolTip: row.id,
                         options: row.choices.map { value, name in (name, { page.edit(row, to: value) }) })
                    .accessibilityLabel(row.id)
                    .accessibilityValue(page.shown(row))
            }
        }
    }

    private func menu(_ row: ControlOnlySetting) -> some View {
        VStack(spacing: 3) {
            Text(row.key == .mainFormat ? "Main Output" : row.id).font(.caption.bold())
            DisablablePillMenu(text: page.shown(row), toolTip: row.id,
                               options: row.choices.map { byte, name in
                (name, !row.unavailable.contains(byte), { page.edit(row, to: byte) })
            })
            .disabled(row.choices.count < 2)
            .accessibilityLabel(row.id)
            .accessibilityValue(page.shown(row))
        }
    }
}

struct ControlOnlyRetries: View {
    let page: ControlOnlyPage
    let area: NavigationArea

    var body: some View {
        ForEach(page.session.rows.filter { $0.area == area && page.session.failedEdits[$0.id] != nil }) { row in
            if let target = page.session.failedEdits[row.id], !row.unavailable.contains(target),
               let choice = row.choices.first(where: { $0.0 == target }) {
                let retry = { _ = page.edit(row, to: target) }
                #if DEBUG
                let _ = DrawnControls.record?("Retry " + row.id, .toggle(retry))
                #endif
                Button("Retry \(row.id) (\(choice.1))", action: retry)
            }
        }
    }
}

struct ControlOnlyPolling: ViewModifier {
    let page: ControlOnlyPage
    let area: NavigationArea
    @State private var windowVisible = false

    func body(content: Content) -> some View {
        content
            .onAppear { windowVisible = page.state.usbMeterWindowVisible() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
                .merge(with: NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification))) { _ in
                windowVisible = page.state.usbMeterWindowVisible()
            }
            .task(id: windowVisible && !page.state.hardwareWritesSuspended ? area : nil) {
                guard windowVisible, !page.state.hardwareWritesSuspended, let poll = page.session.meterPoll else { return }
                defer {
                    if page.session.meterPoll === poll {
                        poll.stop(page.state, area: area)
                    }
                }
                let clock = ContinuousClock()
                while !Task.isCancelled, page.session.connection(in: page.state) === page.unit {
                    let next = clock.now + ControlOnlyMeterPoll.interval
                    await poll.tick(page.state, session: page.session, unit: page.unit, area: area)
                    let now = clock.now
                    if now > next {
                        // The page awaited the read. Count nominal ticks that elapsed during it.
                        poll.missedDeadlines(1 + Int(next.duration(to: now) / ControlOnlyMeterPoll.interval))
                    }
                    let retry = min(10, poll.secondsUntilEligible(now: page.state.controlOnlyNow()))
                    try? await clock.sleep(until: max(next, clock.now + .seconds(retry)))
                }
            }
    }
}

@MainActor
struct ControlOnlyMeter {
    let state: AppState
    let bank: ControlMeterBank
    let index: Int?

    func reading(_ offset: Int = 0) -> LevelReading {
        {
            let levels = state[keyPath: bank.levels]
            let peaks = state[keyPath: bank.peaks]
            guard let i = index.map({ $0 + offset }) else { return (-60, -60) }
            return (levels.indices.contains(i) ? levels[i] : -60, peaks.indices.contains(i) ? peaks[i] : -60)
        }
    }

    func over(_ offset: Int = 0) -> Bool { state.meterIsOver(bank.id, index, offset: offset) }
}

struct ControlOnlyDigitalMeter: View {
    let page: ControlOnlyPage
    let pair: CardLayout.DigitalPair
    let input: Bool
    let height: RackHeight

    var meter: ControlOnlyMeter {
        ControlOnlyMeter(state: page.state, bank: ControlMeterBank.banks(page.slot, input: input)[1], index: pair.meterIndex)
    }

    var body: some View {
        let meter = self.meter
        ADATStereoPairView(label: pair.label, left: meter.reading(), right: meter.reading(1), matchHeight: height,
                           alignInputMeter: input, alignOutputMeter: !input,
                           showZoneColoring: page.state.showMeterZoneColoring,
                           leftOver: { meter.over() }, rightOver: { meter.over(1) },
                           onClear: page.clearAction)
    }
}
