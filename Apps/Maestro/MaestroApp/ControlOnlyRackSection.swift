import MaestroCore
import MaestroDevice
import SwiftUI

extension DeviceUnit {
    var symphonyTitle: String { "Symphony \(rawValue + 1)" }
}

extension ControlOnlyPage {
    var readyForDisplay: Bool { layout != nil && !settings.isEmpty }
}

extension AppState {
    @MainActor
    func controlPage(for slot: DeviceUnit) -> ControlOnlyPage? {
        guard let session = controlOnlySession(for: slot) else { return nil }
        return ControlOnlyPage(self, session: session)
    }
}

struct ControlOnlyWaitingView: View {
    let state: AppState
    let slot: DeviceUnit
    @State private var expired: TimeInterval?

    static func message(elapsed: TimeInterval) -> String {
        elapsed >= 10 ? "Not answering. Check its power, mode and USB cable, then choose Rescan (⌘R)." : "Connecting…"
    }

    var body: some View {
        let start = state.controlOnlyPair?.waitingSince[slot] ?? state.controlOnlyPair?.firstListedAt ?? 0
        let remaining = start + 10 - state.controlOnlyNow()
        let message = Self.message(elapsed: expired == start ? 10 : 10 - remaining)
        #if DEBUG
        let _ = DrawnControls.waiting?(slot, message)
        #endif
        Text(message)
            .foregroundStyle(.secondary)
            .frame(width: 270, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .task(id: start) {
                guard remaining > 0 else { return }
                do {
                    try await Task.sleep(for: .seconds(remaining))
                    expired = start
                } catch { return }
            }
    }
}

struct ControlOnlyRackToolbar: View {
    let state: AppState
    let area: NavigationArea
    @State private var pending: ControlOnlyPage?

    var body: some View {
        let pages = DeviceUnit.allCases.compactMap { state.controlPage(for: $0) }.filter { page in
            page.strips(for: area).contains { $0[.trim] != nil }
        }
        let showTrims = state.controlOnlyShowsTrims(area)
        let toggle = { state.toggleControlOnlyTrims(area) }
        HStack {
            if !pages.isEmpty {
                #if DEBUG
                let _ = DrawnControls.record?("Show Trims", .toggle(toggle))
                let _ = DrawnControls.record?("Reset Trims", .menu(pages.map { page in
                    (page.slot.symphonyTitle, { reset(page) })
                }))
                #endif
                Button(action: toggle) { TrimsToggleLabel(shown: showTrims) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .maestroHelp("Show or hide the Trim faders on both units.")
                Menu {
                    ForEach(pages, id: \.slot) { page in
                        Button("\(page.slot.symphonyTitle)…") { pending = page }
                    }
                } label: { BorderedDropdownLabel(title: "Reset Trims") }
                    .borderedDropdownMenuStyle()
                    .maestroHelp("Choose the Symphony whose trims to reset to 0.0 dB.")
            }
            Spacer()
            UnitLayoutPicker(isStacked: state.converterDisplay.unitsAreStacked(symphonies: 2)) {
                state.converterDisplay.stackUnits($0)
            }
        }
        .frame(height: PageToolbarRow.height)
        .padding(.leading, 9)
        .padding(.trailing, 16)
        .padding(.vertical, 6)
        .alert("Reset All \(area.rawValue) Trims on \(pending?.slot.symphonyTitle ?? "")?",
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { page in
            Button("Cancel", role: .cancel) {}
            Button("Reset All Trims", role: .destructive) {
                reset(page)
            }
        }
    }

    private func reset(_ page: ControlOnlyPage) {
        Task { await page.resetTrims(area) }
    }
}

/// An opening slot still owns its place in the rack. Only a change of
/// attachment in this slot replaces the editor or its polling task.
struct ControlOnlyRackSection: View {
    let state: AppState
    let slot: DeviceUnit
    let area: NavigationArea
    let showTrims: Bool
    let ids: [String]
    let stacked: Bool
    let stripHeight: CGFloat
    let scrollTo: (TrimStripID) -> Void

    private var input: Bool { area == .input }

    /// In one row, every open unit is as tall as one with an input at Mic or
    /// Instrument.
    private var rowShowsPreampRows: Bool {
        !stacked && DeviceUnit.allCases.contains {
            input && state.controlPage(for: $0)?.showsPreampRows == true
                && !state.converterDisplay.isFolded(AppState.foldID($0), page: ids)
        }
    }

    var body: some View {
        if let page = state.controlPage(for: slot) {
            section(page)
                .modifier(ControlOnlyPolling(page: page, area: area))
                .id(ObjectIdentifier(page.unit))
        } else {
            section(nil)
        }
    }

    func fold(_ page: ControlOnlyPage?) -> ConverterFold? {
        let banks = ControlMeterBank.banks(slot, input: input)
        var meters: [ControlOnlyMeter] = []
        if let layout = page?.layout, page?.unit.supportsMeters == true {
            let count = input ? layout.analogInputStripCount : layout.analogOutputStripCount
            meters = (0..<count).map { ControlOnlyMeter(state: state, bank: banks[0], index: $0) }
            for pair in input ? layout.digitalInputPairs : layout.digitalOutputPairs {
                for offset in 0...1 {
                    meters.append(ControlOnlyMeter(state: state, bank: banks[1], index: pair.meterIndex.map { $0 + offset }))
                }
            }
        }
        return ConverterFold(id: AppState.foldID(slot), page: ids, display: state.converterDisplay,
                             levels: meters.map { $0.reading() },
                             isOver: { meters.contains { $0.over() } }, onClear: page?.clearAction,
                             showZoneColoring: state.showMeterZoneColoring, isStacked: stacked, noun: "unit")
    }

    private func hasOpenStrips(_ slot: DeviceUnit) -> Bool {
        guard let page = state.controlPage(for: slot), page.readyForDisplay, !page.strips(for: area).isEmpty else { return false }
        return !state.converterDisplay.isFolded(AppState.foldID(slot), page: ids)
    }

    private func section(_ page: ControlOnlyPage?) -> some View {
        let fold = fold(page)
        let mode = page?.session.notAnswering == true ? "Not answering" : state.controlOnlyUnits.indices.contains(slot.rawValue)
            ? state.controlOnlyUnits[slot.rawValue].mode.modeDescription : ""
        let startsRow = stacked || slot == .a || state.converterDisplay.isFolded(AppState.foldID(.a), page: ids)
        // The name panel is as tall as the strips beside it: its own, or for a
        // folded unit those of the other one in the same row.
        let open = hasOpenStrips(slot)
        let foldedInRow = !open && fold?.isFolded == true && !stacked && DeviceUnit.allCases.contains(where: hasOpenStrips)
        let height = open || foldedInRow ? RackHeight.row
            : .fixed(stripHeight > 0 ? stripHeight : ConverterUnitPanel.symphonyStripHeight(input: input))
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                ConverterUnitPanel(title: slot.symphonyTitle, model: "Symphony I/O", channels: mode,
                                   matchHeight: height, isFirst: startsRow, fold: fold)
                    .pinnedToPageEdge(stacked)
                    #if DEBUG
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                        DrawnControls.frame?("panel \(slot.symphonyTitle) \(mode)", $0)
                    }
                    #endif
                if let page, page.readyForDisplay {
                    if fold?.isFolded != true {
                        ControlOnlyEditor(page: page, area: area, showTrims: showTrims, rowShowsPreampRows: rowShowsPreampRows, scrollTo: scrollTo)
                    }
                } else {
                    ControlOnlyWaitingView(state: state, slot: slot)
                }
            }
            if let page { ControlOnlyRetries(page: page, area: area) }
        }
        .fixedSize(horizontal: true, vertical: !foldedInRow)
    }
}

private struct ControlOnlyEditor: View {
    let page: ControlOnlyPage
    let area: NavigationArea
    let showTrims: Bool
    let rowShowsPreampRows: Bool
    let scrollTo: (TrimStripID) -> Void
    @State private var editing: Int?
    @FocusState private var focus: Int?

    var body: some View {
        ControlOnlyColumns(page: page, area: area, strips: page.strips(for: area), showTrims: showTrims,
                           inUnitSection: true, rowShowsPreampRows: rowShowsPreampRows, editing: $editing, focus: $focus)
            .onChange(of: editing) { _, strip in
                if let strip { scrollTo(TrimStripID(strip: strip, unit: page.slot)) }
            }
    }
}
