import AppKit
import MaestroCore
import SwiftUI

/// How several converters are shown on the Input and Output pages: which are
/// folded away, and whether they stand side by side or one per row (tester
/// request, 2026-12-22: a project often uses one of several). It only changes
/// the page: audio, routing and channel numbers do not depend on it.
@Observable final class ConverterDisplay {
    static let key = "foldedConverters"
    static let stackedKey = "stackedConverters"
    static let unitsStackedKey = "stackedUnits"

    @ObservationIgnored private let defaults: UserDefaults
    private var folded: Set<String>
    /// Where a Shift-click's range starts: the last one clicked.
    @ObservationIgnored private var lastClicked: String?
    /// One converter per row, for converters alone (`unitsAreStacked` is for
    /// pages with a Symphony I/O).
    var isStacked: Bool { didSet { defaults.set(isStacked, forKey: Self.stackedKey) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        folded = Set(defaults.stringArray(forKey: Self.key) ?? [])
        isStacked = defaults.bool(forKey: Self.stackedKey)
        unitsStacked = defaults.object(forKey: Self.unitsStackedKey) as? Bool
    }

    /// The same choice for a page with a Symphony I/O on it. Until one is
    /// made, two Symphony I/Os are stacked, so that both are in view, and
    /// converters stay beside theirs, as before.
    private var unitsStacked: Bool?
    func unitsAreStacked(symphonies: Int) -> Bool { unitsStacked ?? (symphonies > 1) }
    func stackUnits(_ stacked: Bool) {
        unitsStacked = stacked
        defaults.set(stacked, forKey: Self.unitsStackedKey)
    }

    /// A converter by its place in the chain and its model, so another model
    /// put in the same place starts unfolded. The same for both pages.
    nonisolated static func id(port: Int, position: Int, model: String) -> String { "\(port).\(position).\(model)" }

    /// `page` is every converter on the page. A lone one cannot be folded, and
    /// one folded beside others shows again when it is the only one left.
    func isFolded(_ id: String, page: [String]) -> Bool { page.count > 1 && folded.contains(id) }

    /// Folds or unfolds a converter, or with `all` every one on the page.
    func toggle(_ id: String, page: [String], all: Bool) {
        set(all ? page : [id], folded: !folded.contains(id))
    }

    /// Folds or unfolds, as this one, every converter from the last one
    /// clicked to it.
    func toggleRange(to id: String, page: [String]) {
        guard let end = page.firstIndex(of: id) else { return }
        let start = lastClicked.flatMap(page.firstIndex) ?? end
        set(Array(page[min(start, end)...max(start, end)]), folded: !folded.contains(id))
    }

    /// A click on a converter's title, with the modifier keys held.
    func click(_ id: String, page: [String], keys: NSEvent.ModifierFlags) {
        if keys.contains(.command) { showOnly(id, page: page) }
        else if keys.contains(.shift) { toggleRange(to: id, page: page) }
        else { toggle(id, page: page, all: keys.contains(.option)) }
        lastClicked = id
    }

    /// Unfolds this converter and folds the others, or, when it is already the
    /// only one open, unfolds them all.
    func showOnly(_ id: String, page: [String]) {
        let isAlone = page.allSatisfy { folded.contains($0) == ($0 != id) }
        set(page, folded: !isAlone)
        set([id], folded: false)
    }

    func setAll(_ page: [String], folded: Bool) { set(page, folded: folded) }

    private func set(_ ids: [String], folded fold: Bool) {
        if fold { folded.formUnion(ids) } else { folded.subtract(ids) }
        defaults.set(folded.sorted(), forKey: Self.key)
    }
}

extension ConverterSystem.UnitChannelRange {
    var foldID: String { ConverterDisplay.id(port: unit.port + 1, position: unit.address, model: unit.modelName) }
}

extension AppState {
    struct FoldableUnit: Equatable {
        let id: String
        let title: String
    }

    /// The units that can be folded on the Input or Output page, in the page's
    /// order: Symphony I/Os and the converters behind one, or converters alone.
    /// Empty with fewer than two, where there is nothing to choose between.
    func foldableUnits(input: Bool) -> [FoldableUnit] {
        if controlOnlyPair != nil {
            return [DeviceUnit.a, .b].map { FoldableUnit(id: Self.foldID($0), title: $0.symphonyTitle) }
        }
        guard !isControlOnlyUnit else { return [] }
        let all: [FoldableUnit]
        if let system = unitCardLayout.converterLayout {
            all = system.channelRanges(input: input).map {
                FoldableUnit(id: $0.foldID, title: "Unit \($0.prefix) (\($0.unit.modelName))")
            }
        } else {
            let converters = port2ConverterSection
            all = rackSections(input: input).map { section in
                switch section {
                case .symphony(let unit):
                    return FoldableUnit(id: Self.foldID(unit), title: "\(unit.name) (Symphony I/O)")
                case .converter(let index):
                    return FoldableUnit(id: converters?.foldID(index) ?? "",
                                        title: "Unit \(converters?.letter(index) ?? "?") (\(converters?.model(index) ?? "Converter"))")
                }
            }
        }
        return all.count > 1 ? all : []
    }

    /// Whether the units on the page are one above the other, and the switch.
    func unitsAreStacked(input: Bool) -> Bool {
        showsUnitRack(input: input) ? converterDisplay.unitsAreStacked(symphonies: controlOnlyPair == nil ? shownSymphonyUnits.count : 2)
            : converterDisplay.isStacked
    }
    func stackUnits(_ stacked: Bool, input: Bool) {
        if showsUnitRack(input: input) { converterDisplay.stackUnits(stacked) } else { converterDisplay.isStacked = stacked }
    }
}

extension Port2ConverterSection {
    func model(_ unit: Int) -> String { units.indices.contains(unit) ? units[unit] : "Converter" }
    func letter(_ unit: Int) -> Character { Character(UnicodeScalar(65 + unit + 1)!) }
    func foldID(_ unit: Int) -> String { ConverterDisplay.id(port: 2, position: unit + 1, model: model(unit)) }
}

/// View menu items for several units. They are there only when the page shown
/// has units to fold (owner, 2026-12-22).
struct ConverterCommands: View {
    let appState: AppState

    var body: some View {
        let area = appState.selectedArea, input = area == .input
        let units = area == .input || area == .output ? appState.foldableUnits(input: input) : []
        if !units.isEmpty {
            let display = appState.converterDisplay, page = units.map(\.id)
            let noun = appState.showsUnitRack(input: input) ? "Units" : "Converters"
            let stacked = appState.unitsAreStacked(input: input)
            Divider()
            Button(stacked ? "Show \(noun) Side by Side" : "Stack \(noun)") { appState.stackUnits(!stacked, input: input) }
                .keyboardShortcut("l", modifiers: [.command, .option])
            let anyOpen = page.contains { !display.isFolded($0, page: page) }
            Button(anyOpen ? "Fold All \(noun)" : "Unfold All \(noun)") { display.setAll(page, folded: anyOpen) }
                .keyboardShortcut("0", modifiers: [.command, .option])
            // The first nine, one for each digit.
            ForEach(Array(units.prefix(9).enumerated()), id: \.element.id) { index, unit in
                Button((display.isFolded(unit.id, page: page) ? "Unfold " : "Fold ") + unit.title) {
                    display.toggle(unit.id, page: page, all: false)
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .option])
            }
        }
    }
}

/// How a converter's panel folds, and what it shows while folded.
struct ConverterFold {
    let isFolded: Bool
    /// Its key with Option and Command, by its place on the page.
    let shortcut: Int?
    /// One converter per row, where a folded one is a single line.
    var isStacked = false
    /// What the help calls it.
    var noun = "converter"
    /// A click on the title, with the modifier keys held.
    let click: @MainActor (NSEvent.ModifierFlags) -> Void
    /// Its channels' levels, in order.
    let levels: [LevelReading]
    var isOver: @MainActor () -> Bool = { false }
    var onClear: (() -> Void)?
    var showZoneColoring = false

    @MainActor init?(id: String, page: [String], display: ConverterDisplay, levels: [LevelReading],
                     isOver: @escaping @MainActor () -> Bool = { false }, onClear: (() -> Void)?,
                     showZoneColoring: Bool, isStacked: Bool = false, noun: String = "converter") {
        guard page.count > 1 else { return nil }
        isFolded = display.isFolded(id, page: page)
        shortcut = page.firstIndex(of: id).map { $0 + 1 }.flatMap { $0 < 10 ? $0 : nil }
        click = { display.click(id, page: page, keys: $0) }
        self.levels = levels
        self.isOver = isOver
        self.onClear = onClear
        self.showZoneColoring = showZoneColoring
        self.isStacked = isStacked
        self.noun = noun
    }
}

/// The panel's title with its triangle at the other end of the row, so the
/// title, the lines below it and the meters share one left edge, the Digital
/// panel's (owner, 2026-12-22).
struct ConverterFoldTitle: View {
    let title: String
    let fold: ConverterFold

    var body: some View {
        Button { fold.click(NSEvent.modifierFlags) } label: {
            HStack(spacing: 0) {
                Text(title)
                    .font(ControlPanelTitle.font)
                    .foregroundStyle(ControlPanelTitle.color)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(fold.isFolded ? 0 : 90))
                    .frame(width: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(fold.isFolded ? "Folded" : "Unfolded")
        .maestroHelp((fold.isFolded ? "Show this \(fold.noun)'s channels." : "Hide this \(fold.noun)'s channels. Its audio keeps playing.")
                     + (fold.shortcut.map { " Shortcut: ⌥⌘\($0)." } ?? "")
                     + " Option-click for every \(fold.noun) on this page (⌥⌘0). Shift-click for all from the last one you clicked. Command-click to show only this one.")
    }
}

/// A folded converter's meters: the strips' own meter at half its size, with
/// the same segments, colours and scale (owner, 2026-12-22). A stacked row has
/// the height for half the segments.
struct ConverterFoldedMeters: View {
    let fold: ConverterFold

    /// Sixteen to a row in a panel, which is as wide as that; a Symphony I/O's
    /// thirty-two take two rows there. One row in a stacked unit's line.
    private var rows: [ArraySlice<LevelReading>] {
        guard !fold.isStacked else { return [fold.levels[...]] }
        return stride(from: 0, to: fold.levels.count, by: 16).map { fold.levels[$0..<min($0 + 16, fold.levels.count)] }
    }

    private func style(_ rows: Int) -> MeterLadderStyle {
        MeterLadderStyle(rangeDB: 48, segmentCount: fold.isStacked || rows > 1 ? 12 : 24, width: ChannelStripStandard.meterBarWidth / 2,
                         segmentHeight: 3.5, segmentGap: 0.5, showZoneColoring: fold.showZoneColoring)
    }

    var body: some View {
        let rows = rows, style = style(rows.count)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 1.5) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, read in
                        MeterLadder(read: read, style: style)
                            .frame(width: style.width, height: style.height)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Shown while a folded converter has an Over, so that one is not missed.
struct ConverterOverBadge: View {
    let fold: ConverterFold

    var body: some View {
        if let onClear = fold.onClear, fold.isOver() {
            Button(action: onClear) {
                Text("Over")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 3).fill(RackPalette.meterClip))
            }
            .buttonStyle(.plain)
            .maestroHelp("Over on one of this \(fold.noun)'s channels — click to clear meters")
        }
    }
}

/// Side by side or one unit per row, above the strips.
struct UnitLayoutPicker: View {
    var noun = "units"
    let isStacked: Bool
    let stack: @MainActor (Bool) -> Void

    var body: some View {
        // Grey, as Mix 1/Mix 2 (owner, 2026-12-16).
        QuietSegmentedPicker(title: noun.capitalized, labels: ["Side by Side", "Stacked"], selection: Binding(
            get: { isStacked ? 1 : 0 }, set: { stack($0 == 1) }))
        .maestroHelp("Show the \(noun) side by side, or one above the other. This changes only the Input and Output pages. Shortcut: ⌥⌘L.")
    }
}

extension View {
    /// Keeps a stacked converter's panel at the page's left edge while its
    /// strips scroll sideways under it.
    @ViewBuilder func pinnedToPageEdge(_ pinned: Bool) -> some View {
        if pinned {
            background(RackPalette.page.padding(.leading, -ChannelRackStyle.sectionGap))
                .visualEffect { content, proxy in content.offset(x: pageEdgeShift(proxy)) }
                // The strips fade out as they pass under the panel, and only
                // once scrolled: at rest their rounded corners show (owner,
                // 2026-12-22).
                .overlay(alignment: .trailing) {
                    Color.clear
                        .overlay(alignment: .trailing) {
                            LinearGradient(colors: [RackPalette.page, RackPalette.page.opacity(0)],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: 16)
                                .offset(x: 16)
                        }
                        .visualEffect { content, proxy in
                            content.offset(x: pageEdgeShift(proxy)).opacity(min(1, pageEdgeShift(proxy) / 16))
                        }
                        .allowsHitTesting(false)
                }
                .zIndex(1)
        } else {
            self
        }
    }
}

/// How far a view has scrolled past the page's left margin.
private nonisolated func pageEdgeShift(_ proxy: GeometryProxy) -> CGFloat {
    max(0, ChannelRackStyle.sectionGap - proxy.frame(in: .scrollView).minX)
}
