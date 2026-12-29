import MaestroCore
import MaestroDevice
import SwiftUI

/// One unit's part of the Input or Output page when several are connected: a
/// Symphony I/O, or a converter on port 2 behind one.
enum RackSection: Hashable {
    case symphony(DeviceUnit)
    case converter(Int)
}

extension AppState {
    /// The units with channels on the Input or Output page, in channel order.
    /// The page shows them together (`UnitRackPage`) when there are two or
    /// more; one Symphony I/O, or converters alone, keep their own page.
    func rackSections(input: Bool) -> [RackSection] {
        if controlOnlyPair != nil { return [.symphony(.a), .symphony(.b)] }
        guard !isControlOnlyUnit, !converterRoutingSurface else { return [] }
        let symphonies = shownSymphonyUnits.map(RackSection.symphony)
        guard let section = port2ConverterSection else { return symphonies }
        return symphonies + Set((input ? section.inputs : section.outputs).map(\.unitIndex)).sorted().map(RackSection.converter)
    }

    func showsUnitRack(input: Bool) -> Bool { rackSections(input: input).count > 1 }

    static func foldID(_ unit: DeviceUnit) -> String { "symphony.\(unit == .a ? "a" : "b")" }

    /// The trims of every Symphony I/O shown, for the page's button and the menu.
    func showsTrims(input: Bool) -> Bool {
        shownSymphonyUnits.allSatisfy { showTrims(input: input, unit: $0) }
    }
    func toggleTrims(input: Bool) {
        let show = !showsTrims(input: input)
        for unit in shownSymphonyUnits { setShowTrims(show, input: input, unit: unit) }
    }

    /// Only live, empty slot reads count as an empty Symphony I/O.
    func hasNoIOCards(on unit: DeviceUnit) -> Bool {
        let slot1: BoardTypeReading
        let slot2: BoardTypeReading
        if unit == .b, let second = unitB {
            slot1 = BoardTypeReading(card: second.slot1, source: unitBBoardSource(slot: 0))
            slot2 = BoardTypeReading(card: second.slot2, source: unitBBoardSource(slot: 1))
        } else {
            slot1 = primaryBoardReading
            slot2 = secondaryBoardReading
        }
        return DetailView.showsNoIOCards(mode: connectionMode, hasConverter: unit == .a && converterRoutingSurface,
                                         slot1: slot1, slot2: slot2)
    }
}

/// A reset chosen above the strips, for the unit whose section carries it out.
struct RackReset: Equatable {
    enum Kind: Equatable { case trims, defaults(SymphonyIOResetScope) }
    let id = UUID()
    let unit: DeviceUnit
    let kind: Kind
}

/// Runs the units' opening reads one after the other: they share one card.
@MainActor final class SerialLoads {
    private var last: Task<Void, Never>?

    func run(_ work: @escaping @MainActor () async -> Void) async {
        let previous = last
        let task = Task {
            await previous?.value
            if !Task.isCancelled { await work() }
        }
        last = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

/// What a Symphony I/O's section needs from the page around it. Without one,
/// `AudioInputControlsView` and `AudioOutputControlsView` are the whole page.
struct SymphonyRackSection {
    /// Every unit on the page, in order, for folding.
    let foldIDs: [String]
    let isStacked: Bool
    /// No gap before the panel: it starts a row, or follows another panel.
    let startsRow: Bool
    /// For a folded unit, which has no strip to measure.
    let foldedHeight: CGFloat
    /// The page's scroll position, from where this unit's strips start.
    let openingOffset: CGFloat
    /// The confirmations name the unit when there is another.
    let namesUnit: Bool
    let reset: RackReset?
    let loads: SerialLoads
    let scrollTo: @MainActor (TrimStripID) -> Void
    let report: @MainActor (String?) -> Void
}

/// A Symphony I/O's title panel: the converters' own, so all units match.
struct SymphonyUnitPanel: View {
    let appState: AppState
    let unit: DeviceUnit
    let input: Bool
    let section: SymphonyRackSection
    let fold: ConverterFold?
    let height: CGFloat?

    var body: some View {
        let first = unit == .a ? 1 : 33
        let prefix = unit == .a ? appState.peripheralPrefix : appState.unitBPeripheralPrefix
        let letter = unit == .a ? "A" : "B"
        ConverterUnitPanel(title: "Unit \(letter) · Port \(unit == .a ? 1 : 2)",
                           // The routing pages' prefix, when it is not the unit's own letter.
                           model: "Symphony I/O" + (prefix == letter ? "" : " (\(prefix))"),
                           channels: "\(input ? "DAW inputs" : "DAW outputs") \(first)–\(first + 31)",
                           matchHeight: fold?.isFolded == true ? section.foldedHeight : height,
                           isFirst: section.startsRow, fold: fold)
            .pinnedToPageEdge(section.isStacked)
    }
}

/// The Input or Output page with several units: two Symphony I/Os, or one with
/// converters behind it. One long row, or one row for each unit, each of which
/// can be folded. Apogee's Maestro also showed both units on these pages
/// (`og_source/maestro2/App/Controllers`: a row for every selected unit).
///
/// The page owns the scrolling and the buttons above the strips. Each
/// Symphony I/O's section keeps its own unit, settings and confirmations, also
/// while folded.
struct UnitRackPage: View {
    let appState: AppState
    let input: Bool

    @State private var stripHeight: CGFloat = 0
    @State private var showUSBTrims = false
    @State private var reset: RackReset?
    @State private var errors: [DeviceUnit: String] = [:]
    @State private var loads = SerialLoads()
    @State private var scrollPosition: ScrollPosition
    @State private var scrollObservationEnabled = false
    @State private var scrollRestorationTarget: CGFloat?
    @AppStorage("rememberControlTabScrollPositions") private var rememberControlTabScrollPositions = true

    init(appState: AppState, input: Bool) {
        self.appState = appState
        self.input = input
        let offset = ControlTabScrollPreferences.remembers
            ? appState.controlTabScrollOffset(for: input ? .input : .output) : 0
        _scrollPosition = State(initialValue: ScrollPosition(x: offset))
    }

    private var area: NavigationArea { input ? .input : .output }
    private var display: ConverterDisplay { appState.converterDisplay }

    var body: some View {
        let sections = appState.rackSections(input: input)
        let units = appState.controlOnlyPair == nil ? appState.shownSymphonyUnits : [.a, .b]
        VStack(spacing: 0) {
            if appState.controlOnlyPair != nil {
                ControlOnlyRackToolbar(state: appState, area: area, showTrims: $showUSBTrims)
            } else {
                toolbar(units)
            }
            ViewportReader {
                ScrollViewReader { scrollProxy in
                    scroller(sections, units, scrollProxy)
                }
            }
            ForEach(units.filter { errors[$0] != nil }, id: \.self) { unit in
                HStack {
                    Label((units.count > 1 ? "\(unit.name): " : "") + (errors[unit] ?? ""),
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
        }
        .navigationTitle(area.rawValue)
        .onAppear { restoreSessionScrollPosition() }
        .onDisappear { scrollObservationEnabled = false }
        .onChange(of: appState.selectedArea) { _, selected in
            if selected != area { scrollObservationEnabled = false }
        }
        .onChange(of: appState.cardLayoutToken) { _, _ in restoreSessionScrollPosition() }
    }

    // MARK: Buttons above the strips

    private func toolbar(_ units: [DeviceUnit]) -> some View {
        HStack {
            if input || units.contains(where: { appState.scope($0).cardLayout.analogOutputStripCount > 0 }) {
                Button { appState.toggleTrims(input: input) } label: {
                    TrimsToggleLabel(shown: appState.showsTrims(input: input))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .maestroHelp("Show or hide the Trim faders on every analog \(input ? "input" : "output") strip.")

                let trimsHelp = "Reset Trims — sets every analog \(input ? "input" : "output") trim to 0.0 dB and changes nothing else."
                if units.count > 1 {
                    Menu {
                        ForEach(units, id: \.self) { unit in
                            Button("\(unit.name)…") { reset = RackReset(unit: unit, kind: .trims) }
                        }
                    } label: { BorderedDropdownLabel(title: "Reset Trims") }
                        .borderedDropdownMenuStyle()
                        .maestroHelp(trimsHelp)
                } else {
                    Button("Reset Trims") { reset = RackReset(unit: .a, kind: .trims) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .maestroHelp(trimsHelp)
                }
            }
            Menu {
                ForEach(units, id: \.self) { unit in
                    if units.count > 1 {
                        Section(unit.name) { resetItems(unit) }
                    } else {
                        resetItems(unit)
                    }
                }
            } label: { BorderedDropdownLabel(title: "Reset Defaults") }
                .borderedDropdownMenuStyle()
                .maestroHelp(input
                    ? "Restore the input channel settings to the factory defaults. Routing is not touched."
                    : "Restore speaker/headphone levels, mute, dim, sum and speaker mode to the factory defaults. "
                        + "Headphone sources and outputs freed from speaker sets also return to their defaults."
                        + (units.count > 1 ? " For Unit A only." : ""))
            Spacer()
            UnitLayoutPicker(isStacked: display.unitsAreStacked(symphonies: units.count)) { display.stackUnits($0) }
        }
        .frame(height: PageToolbarRow.height)
        .padding(.leading, 9)
        .padding(.trailing, 16)
        .padding(.vertical, 6)
    }

    @ViewBuilder private func resetItems(_ unit: DeviceUnit) -> some View {
        let noun = input ? "Input" : "Monitor"
        Group {
            Button("Reset \(noun) Settings (keep trims)") {
                reset = RackReset(unit: unit, kind: .defaults(.allButCalibration))
            }
            Button("Reset \(noun) Settings and Trims", role: .destructive) {
                reset = RackReset(unit: unit, kind: .defaults(.all))
            }
        }
        // Unit B's monitor reset is a separate plan item.
        .disabled(!input && unit == .b)
    }

    // MARK: Strips

    private func scroller(_ sections: [RackSection], _ units: [DeviceUnit], _ scrollProxy: ScrollViewProxy) -> some View {
        let isStacked = display.unitsAreStacked(symphonies: units.count)
        let rack = isStacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ChannelRackStyle.sectionGap))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
        return ScrollView(isStacked ? [.horizontal, .vertical] : .horizontal) {
            rack {
                if appState.controlOnlyPair != nil {
                    let ids = appState.foldableUnits(input: input).map(\.id)
                    ForEach(units, id: \.self) { slot in
                        ControlOnlyRackSection(state: appState, slot: slot, area: area, showTrims: showUSBTrims,
                                               ids: ids, stacked: isStacked, stripHeight: stripHeight,
                                               scrollTo: { scrollProxy.scrollTo($0) })
                    }
                } else {
                    rows(sections, units, isStacked, scrollProxy)
                }
            }
                .fixedSize(horizontal: false, vertical: true)
                .channelRack(isStacked: isStacked)
                .frame(maxHeight: .infinity, alignment: .top)
                .modifier(ViewportMinHeight { StripRackSizing.height(in: $0) })
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                // Kept while every unit is folded and there is none to measure.
                .onPreferenceChange(AnalogStripHeightKey.self) { if $0 > 0 { stripHeight = $0 } }
                .background { scrollObserver }
        }
        .defaultScrollAnchor(.topLeading)
        .scrollPosition($scrollPosition)
        .onChange(of: rememberControlTabScrollPositions) { _, enabled in
            if !enabled {
                scrollRestorationTarget = nil
                scrollPosition.scrollTo(x: 0)
                appState.setControlTabScrollOffset(0, for: area)
            }
        }
    }

    @ViewBuilder private func rows(_ sections: [RackSection], _ units: [DeviceUnit], _ isStacked: Bool,
                                   _ scrollProxy: ScrollViewProxy) -> some View {
        let converters = appState.port2ConverterSection
        let ids = appState.foldableUnits(input: input).map(\.id)
        let height = stripHeight > 0 ? stripHeight : ConverterUnitPanel.symphonyStripHeight(input: input)
        let offset = rememberControlTabScrollPositions ? appState.controlTabScrollOffset(for: area) : 0
        ForEach(units, id: \.self) { unit in
            let section = SymphonyRackSection(
                foldIDs: ids, isStacked: isStacked,
                startsRow: isStacked || unit == units.first || endsWithPanel(.a, ids),
                foldedHeight: height,
                openingOffset: isStacked || unit == units.first ? offset : offset - width(.a, ids),
                namesUnit: units.count > 1,
                reset: reset?.unit == unit ? reset : nil,
                loads: loads,
                scrollTo: { scrollProxy.scrollTo($0) },
                report: { errors[unit] = $0 })
            Group {
                if appState.hasNoIOCards(on: unit) {
                    HStack(alignment: .top, spacing: 0) {
                        SymphonyUnitPanel(appState: appState, unit: unit, input: input, section: section,
                                          fold: nil, height: height)
                        Text("No I/O cards detected.")
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } else if input {
                    AudioInputControlsView(appState: appState, unit: unit, section: section)
                } else {
                    AudioOutputControlsView(appState: appState, unit: unit, section: section)
                }
            }
            // Another unit in its place, or its saved settings becoming known,
            // makes this section anew and leaves the other alone.
            .id(appState.preferenceViewScope(for: unit))
        }
        if let converters {
            Port2ConverterSectionView(
                section: converters,
                direction: input ? .input : .output,
                display: display,
                foldIDs: ids,
                isStacked: isStacked,
                followsPanel: endsWithPanel(units.last ?? .a, ids),
                levels: { [appState, input] in
                    input ? appState.port2ConverterInputMeterLevels : appState.port2ConverterOutputMeterLevels
                },
                matchHeight: height,
                showZoneColoring: appState.showMeterZoneColoring,
                onClear: appState.clearMeters)
        }
    }

    /// Whether a unit's part ends in an outlined panel, which leaves the gap
    /// after it: folded, or with no digital strips after the DIGITAL column.
    private func endsWithPanel(_ unit: DeviceUnit, _ ids: [String]) -> Bool {
        let layout = appState.scope(unit).cardLayout
        return display.isFolded(AppState.foldID(unit), page: ids)
            || (layout.showsDigitalSection(isInput: input)
                && (input ? layout.digitalInputPairs : layout.digitalOutputPairs).isEmpty)
    }

    /// About how wide a unit's part of one long row is, to build the strips in
    /// view first.
    private func width(_ unit: DeviceUnit, _ ids: [String]) -> CGFloat {
        let panel = ConverterUnitPanel.width + 20 + ChannelRackStyle.sectionGap
        guard !display.isFolded(AppState.foldID(unit), page: ids) else { return panel }
        let layout = appState.scope(unit).cardLayout
        let strips = input ? layout.analogInputStripCount + layout.digitalInputPairs.count
            : layout.analogOutputStripCount + layout.digitalOutputPairs.count
        return panel * 2 + CGFloat(strips) * StripBuildOrder.stripWidth
    }

    // MARK: Scroll position (as the single-unit pages: the native observer is the only writer)

    private var scrollObserver: some View {
        ControlTabScrollObserver(
            tab: area.rawValue,
            restorationOffset: appState.controlTabScrollOffset(for: area)
        ) { offset in
            guard rememberControlTabScrollPositions, scrollObservationEnabled else { return }
            if offset == 0 && !scrollPosition.isPositionedByUser { return }
            if scrollPosition.isPositionedByUser { scrollRestorationTarget = nil }
            if let target = scrollRestorationTarget {
                if offset == 0 || abs(offset - target) <= 1 { return }
                scrollRestorationTarget = nil
            }
            appState.setControlTabScrollOffset(offset, for: area)
        } onDetachOffset: { offset in
            guard rememberControlTabScrollPositions else { return }
            appState.setControlTabScrollOffset(offset, for: area)
        }
    }

    private func restoreSessionScrollPosition() {
        let offset = appState.controlTabScrollOffset(for: area)
        scrollRestorationTarget = rememberControlTabScrollPositions && offset > 0 ? offset : nil
        scrollObservationEnabled = true
    }
}
