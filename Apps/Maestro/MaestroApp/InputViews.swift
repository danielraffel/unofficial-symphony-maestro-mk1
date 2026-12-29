import SwiftUI
import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import MaestroCore
import MaestroDevice


enum InputRowCaption: String, CaseIterable {
    case analogLevel = "Analog Level"
    case digitalRef = "Digital Ref"
    case softLimit = "Soft Limit"
    case levelTrim = "Level Trim"

    static func visible(levels: [AnalogInputLevel], showTrims: Bool) -> [Self] {
        guard !levels.isEmpty else { return [] }
        // No row carries a caption: the pills say what they hold, and the
        // controls' tooltips name them (owner, 2026-11-22: the caption column
        // looked cluttered).
        return []
    }
}

private enum InputRowAnchors: PreferenceKey {
    static var defaultValue: [InputRowCaption: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [InputRowCaption: Anchor<CGRect>],
                       nextValue: () -> [InputRowCaption: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { first, _ in first })
    }
}

private extension View {
    func inputCaptionAnchor(_ row: InputRowCaption, enabled: Bool) -> some View {
        anchorPreference(key: InputRowAnchors.self, value: .bounds) { enabled ? [row: $0] : [:] }
    }
}

private func rowCaption(_ text: String) -> some View {
    Text(text)
        .font(.system(size: 8, weight: .semibold))
        .foregroundStyle(.secondary)
        .lineLimit(1)
}

/// Input Controls view — horizontal channel strips matching legacy Maestro 2 layout.
/// Ref level and soft limit displayed as stacked labels above the meter (like original).
/// Toolbar provides Show/Hide Trims and Reset Trims buttons.
///
/// Evidence: `og_source/maestro2/App/Controllers/Input/APAnalogInputSidebarViewController.m`
/// Evidence: `og_source/maestro2/App/Controllers/Input/APAnalogInputController.m`
struct InputControlsView: View {
    let appState: AppState

    var body: some View {
        if appState.controlOnlyPair != nil {
            UnitRackPage(appState: appState, input: true)
        } else if let page = ControlOnlyPage(appState) {
            ControlOnlyRack(page: page, area: .input)
                .id(page.unit.token)
                .navigationTitle("Input")
        } else if appState.showsUnitRack(input: true) {
            UnitRackPage(appState: appState, input: true)
        } else {
            AudioInputControlsView(appState: appState, unit: appState.activeUnit)
        }
    }
}

struct AudioInputControlsView: View {
    private let appState: AppState
    /// The Symphony I/O this page shows and sets, fixed for the page's life.
    private let unit: DeviceUnit
    /// Set when it is one unit's part of a page with others (`UnitRackPage`).
    private let section: SymphonyRackSection?
    private var scope: UnitScope { appState.scope(unit) }
    @State private var loadedScope: PreferenceViewScope
    private var canEditPreferences: Bool {
        loadedScope.isWritable && loadedScope == scope.preferenceScope
    }
    /// Edits also wait while hardware writes are suspended (sleep, wake
    /// validation): an edit then would be shown and saved but never sent.
    /// Kept out of `canEditPreferences`, which also gates loading the page.
    private var canEditHardware: Bool { canEditPreferences && !appState.hardwareWritesSuspended }
    /// Seed the persisted strip state before the first body evaluation. The async task below
    /// still performs migration, simulation, and the normal board-count refresh; this seed only
    /// prevents an empty rack from appearing while that task is scheduled.
    @State private var channels: [InputChannelState]
    @State private var errorMessage: String?
    @State private var showResetAlert: Bool = false
    /// Non-nil while the "reset input defaults" confirmation is up; carries the scope.
    @State private var pendingResetScope: SymphonyIOResetScope?
    /// SPDIF Coax Replace values per board.
    @State private var spdifReplace1: UInt32 = 0
    @State private var spdifReplace2: UInt32 = 0
    /// Measured height of the tallest analog strip — used to match ADAT/DIGITAL heights.
    @State private var analogStripHeight: CGFloat = 0
    /// True once `initializeChannels()` has run. The DIGITAL column is gated on
    /// this rather than on `!channels.isEmpty`: a card with no analog inputs at
    /// all (a 16 Digital In / 16 Analog Out) has zero strips, and gating on the
    /// strip array would then hide the only input controls it has.
    @State private var didInitializeChannels = false
    /// Gain values as last settled by the group rules, indexed like `channels`.
    /// The gain knob mutates `channels[i].gain` through its binding, so this is
    /// the only way to recover the pre-move value a relative group move needs.
    @State private var appliedGains: [Double] = []
    @State private var gainDragActive = false
    @State private var micPreDAWReload = MicPreDAWDeferredReload()
    @State private var lastFrontPanelGainRevision = 0
    @State private var scrollPosition: ScrollPosition
    /// The strip whose trim value is being typed into, if any — one at a time.
    @State private var editingTrim: Int?
    /// Keyboard focus among the trim readouts; Tab moves it along the strips.
    @FocusState private var focusedTrim: Int?

    /// What strip `index`'s trim readout needs to take part in Tab order. A
    /// strip with no trim readout (trims hidden, a Mic/Instrument strip with
    /// its gain knob, or converters where the setting does nothing) is skipped.
    private func trimEntry(_ index: Int) -> LevelReadoutEntry<Int> {
        LevelReadoutEntry(id: index, editing: $editingTrim, focus: $focusedTrim) { current, forward in
            let strips = Array(0..<min(channels.count, analogInputStripCount))
            return LevelEntry.neighbour(of: current, in: strips, forward: forward) { strip in
                InputChannelLogic.hasEditableTrimReadout(
                    level: AnalogInputLevel(rawValue: channels[strip].inputType) ?? .plus4dBu,
                    showTrims: showTrims,
                    convertersOnly: appState.converterRoutingSurface)
                // A Mic or Instrument strip's typed gain takes part too.
                || InputChannelLogic.hasEditableGainReadout(
                    level: AnalogInputLevel(rawValue: channels[strip].inputType) ?? .plus4dBu,
                    convertersOnly: appState.converterRoutingSurface)
            }
        }
    }
    @State private var scrollRestorationPending = true
    @State private var scrollObservationEnabled = false
    @State private var scrollRestorationTarget: CGFloat?
    @State private var scrollRestorationGeneration = 0
    @AppStorage("rememberControlTabScrollPositions") private var rememberControlTabScrollPositions = true

    init(appState: AppState, unit: DeviceUnit, section: SymphonyRackSection? = nil) {
        self.appState = appState
        self.section = section
        self.unit = unit
        let scope = appState.scope(unit)
        _loadedScope = State(initialValue: scope.preferenceScope)
        let channels = Self.seedChannels(scope)
        _channels = State(initialValue: channels)
        _appliedGains = State(initialValue: channels.map(\.gain))
        _didInitializeChannels = State(initialValue: true)
        let offset = ControlTabScrollPreferences.remembers
            ? appState.controlTabScrollOffset(for: .input) : 0
        _scrollPosition = State(initialValue: ScrollPosition(x: offset))
    }

    private static func seedChannels(_ scope: UnitScope) -> [InputChannelState] {
        let count = scope.cardLayout.analogInputStripCount
        guard let saved: [InputChannelState] = scope.channelStore.load(ChannelStateStore.inputKey),
              !saved.isEmpty else {
            return (0..<count).map { _ in InputChannelState() }
        }
        if saved.count >= count { return Array(saved.prefix(count)) }
        return saved + (saved.count..<count).map { _ in InputChannelState() }
    }

    /// The installed cards' layout — every count on this page comes from here.
    /// See `CardLayout`: the `*PairsPerBoard` counts are the XLink bus slice and
    /// report 8 pairs for an 8MicPre, which has no converters at all.
    private var layout: CardLayout { scope.cardLayout }

    /// User-editable insert names, edited in Device Settings and shared across
    /// every channel -- see `InsertLabels`. Stored as a plain dictionary so it
    /// lives in UserDefaults without a custom coder.
    private var insertLabelsJSON: String {
        appState.insertLabelsJSON(for: unit)
    }

    private var insertLabels: InsertLabels {
        guard let data = insertLabelsJSON.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: String].self, from: data)
        else { return InsertLabels() }
        return InsertLabels(storage: dict)
    }

    /// Whether a MicPre8 module is installed in either slot.
    /// It is always slot 1 in practice (slot 0 is a hard init failure in the
    /// legacy daemon, `SymphonyIO.cpp:933-948`) but either is accepted here.
    private var micPreInstalled: Bool { Self.hasMicPre(scope) }
    private static func hasMicPre(_ scope: UnitScope) -> Bool {
        InputChannelLogic.micPreIsUsable(
            primary: scope.primaryBoardType, secondary: scope.secondaryBoardType)
    }
    /// In one row every unit leaves room for the preamp buttons when one of
    /// them has them, so they are equally tall.
    private var rowHasMicPre: Bool {
        guard let section, !section.isStacked else { return micPreInstalled }
        return appState.shownSymphonyUnits.contains { Self.hasMicPre(appState.scope($0)) }
    }

    /// Analog INPUT channels contributed by the card the MicPre delegates onto --
    /// i.e. the card that is not the MicPre itself.
    ///
    /// A MicPre8 has no converters; `installMicPre`
    /// (`SymphonyIO_IOBoard.cpp:606-625`) delegates it onto the host board's
    /// analog input stream, and returns false when the host has none. Pairing a
    /// MicPre8 with a 16 Digital In + 16 Analog Out card therefore yields no
    /// preamps at all, and offering Mic/Instrument there would put eight preamp
    /// strips in front of zero analog inputs.
    private var micPreHostAnalogInputs: Int {
        let primary = scope.primaryBoardType
        let secondary = scope.secondaryBoardType
        let host = primary == .micPre8 ? secondary : primary
        return host.analogInputChannels
    }

    /// Number of analog input strips to show — based on detected board types,
    /// falls back to the device channel count when boards aren't detected yet.
    private var analogInputStripCount: Int { layout.analogInputStripCount }

    /// The card that owns a given 0-based analog input strip.
    private func cardForStrip(_ index: Int) -> IOCardType {
        layout.cardForAnalogInputStrip(index)
    }

    /// Board-aware channel labels for analog input strips.
    ///
    /// The label is derived LIVE from each channel's current analog level:
    /// Mic → "Mic N", Instrument → "Inst N", everything else → "Line N".
    /// Numbering is continuous across the whole device, not per-card.
    /// Evidence: `SymphonyIOBoard_MicPre8ch.cpp:914-961`, `SymphonyIO_Stream.cpp:653-655`.
    private var inputChannelLabels: [String] {
        let named = appState.inputNamingLayout(for: unit, channels: channels)
        // Asked for once: every call works out the names of the whole system.
        let converters = named.converterLayout?.hostChannelNames(input: true) ?? []
        return (0..<analogInputStripCount).map { index in
            if index < converters.count { return converters[index] }
            let board = index < named.slot1.analogInputChannels ? 0 : 1
            let local = board == 0 ? index : index - named.slot1.analogInputChannels
            return named.analogChannelName(board: board, channelOnCard: local, isInput: true)
        }
    }

    /// Converters on this page when no Symphony I/O is connected.
    private var converterCount: Int { layout.converterLayout?.channelRanges(input: true).count ?? 0 }
    private var isStacked: Bool { appState.converterDisplay.isStacked && converterCount > 1 }
    /// The section columns' height: the measured strips', or a strip's usual
    /// height while every converter is folded and there is none to measure.
    private var sectionHeight: CGFloat? {
        if analogStripHeight > 0 { return analogStripHeight }
        let folds = converterFolds
        return !isStacked && !folds.isEmpty && folds.allSatisfy(\.self) ? ConverterUnitPanel.stripHeight : nil
    }
    /// Whether each converter on the page is folded, in order.
    private var converterFolds: [Bool] {
        let ids = (layout.converterLayout?.channelRanges(input: true) ?? []).map(\.foldID)
        return ids.map { appState.converterDisplay.isFolded($0, page: ids) }
    }

    private func converterFold(_ range: ConverterSystem.UnitChannelRange, page: [String]) -> ConverterFold? {
        let state = appState, scope = scope, strips = (range.first - 1)...(range.last - 1)
        return ConverterFold(id: range.foldID, page: page, display: state.converterDisplay,
                             levels: strips.map { strip in
                                 { (Self.meterLevel(scope.inputMeterLevels, strip), -60) }
                             },
                             isOver: { strips.contains { scope.inputIsOver($0) } },
                             onClear: state.clearMeters, showZoneColoring: state.showMeterZoneColoring,
                             isStacked: isStacked)
    }

    /// Converters have no trims, whatever was last chosen for a Symphony I/O.
    private var showTrims: Bool { scope.showInputTrims && !appState.converterRoutingSurface }

    private var visibleRowCaptions: [InputRowCaption] {
        let levels = channels.prefix(analogInputStripCount).map {
            AnalogInputLevel(rawValue: $0.inputType) ?? .plus4dBu
        }
        return InputRowCaption.visible(levels: levels, showTrims: showTrims)
    }

    private let rowCaptionWidth: CGFloat = 68

    /// Board-aware digital input stereo pairs (AES / ADAT meter strips).
    private var digitalInputPairs: [CardLayout.DigitalPair] { layout.digitalInputPairs }

    /// Whether to draw the DIGITAL column at all.
    ///
    /// Deliberately NOT `digitalInputPairs.count > 0`. That gate hid the whole
    /// column on a 16x16, whose S/PDIF coax is its only digital I/O — every
    /// module carries the S/PDIF RCA pair (user guide pp. 10-12). The ADAT/AES
    /// meter strips inside the column stay gated on real digital pairs.
    private var hasDigitalIO: Bool { layout.showsDigitalSection(isInput: true) }

    var body: some View {
        if let section { sectionBody(section) } else { audioPage }
    }

    /// In a section, a DIGITAL or monitor panel with no analog strips before it
    /// comes right after the unit's own panel, which leaves the gap.
    private var followsUnitPanel: Bool { section != nil && min(channels.count, analogInputStripCount) == 0 }

    /// The unit's folded meters: its analog channels, then its digital ones.
    private func unitFold(_ section: SymphonyRackSection) -> ConverterFold? {
        let state = appState, scope = scope
        let strips = min(channels.count, analogInputStripCount), pairs = digitalInputPairs.map(\.meterIndex)
        let analog: [LevelReading] = (0..<strips).map { strip in { (Self.meterLevel(scope.inputMeterLevels, strip), -60) } }
        let digital: [LevelReading] = pairs.flatMap { pair -> [LevelReading] in
            [{ (Self.meterLevel(scope.digitalInputMeterLevels, pair), -60) },
             { (Self.meterLevel(scope.digitalInputMeterLevels, pair, offset: 1), -60) }]
        }
        return ConverterFold(
            id: AppState.foldID(unit), page: section.foldIDs, display: state.converterDisplay,
            levels: analog + digital,
            isOver: {
                (0..<strips).contains { scope.inputIsOver($0) }
                    || pairs.contains { scope.inputIsOver($0, digital: true) || scope.inputIsOver($0, digital: true, offset: 1) }
            },
            onClear: state.clearMeters, showZoneColoring: state.showMeterZoneColoring,
            isStacked: section.isStacked, noun: "unit")
    }

    /// This unit's row, or its part of one long row, on a page with others.
    private func sectionBody(_ section: SymphonyRackSection) -> some View {
        let fold = unitFold(section)
        return updates(resetAlerts(HStack(alignment: .top, spacing: 0) {
            SymphonyUnitPanel(appState: appState, unit: unit, input: true, section: section,
                              fold: fold, height: sectionHeight)
            if fold?.isFolded != true { rackColumns }
        }))
        // Its own width too: in a shorter row the Speaker panel took the rest.
        .fixedSize()
        .onPreferenceChange(AnalogStripHeightKey.self) { analogStripHeight = $0 }
        .refusesInputWhileLoading(!canEditHardware)
        .onChange(of: section.reset) { _, reset in
            switch reset?.kind {
            case .trims: showResetAlert = true
            case .defaults(let scope): pendingResetScope = scope
            case nil: break
            }
        }
        .onChange(of: editingTrim) { _, strip in
            if let strip { section.scrollTo(TrimStripID(strip: strip, unit: unit)) }
        }
        .onChange(of: errorMessage) { _, message in section.report(message) }
    }

    /// The strips, then the sections after them.
    @ViewBuilder private var rackColumns: some View {
        // Once for the page, not once a strip.
        let labels = inputChannelLabels
        let ranges = layout.converterLayout?.channelRanges(input: true) ?? []
        let unitRanges = Dictionary(ranges.map { ($0.first, $0) }, uniquingKeysWith: { first, _ in first })
        let foldIDs = ranges.map(\.foldID)
        let folds = converterFolds
        let foldedEnds = Set(zip(ranges, folds).filter(\.1).map(\.0.last))
        AnalogChannelStrips(indices: (0..<min(channels.count, analogInputStripCount)).map { TrimStripID(strip: $0, unit: unit) },
                            sectionFollows: (hasDigitalIO && didInitializeChannels) || section != nil,
                            // After the unit's panel, or a converter's.
                            startsSection: { unitRanges[$0.strip + 1] != nil || (section != nil && $0.strip == 0) },
                            isFolded: { item in
                                unitRanges[item.strip + 1].map {
                                    appState.converterDisplay.isFolded($0.foldID, page: foldIDs)
                                } ?? false
                            },
                            isStacked: isStacked,
                            openingOffset: section?.openingOffset ?? (rememberControlTabScrollPositions
                                ? appState.controlTabScrollOffset(for: .input) : 0),
                            deferAbove: section == nil ? StripBuildOrder.deferAbove : 0,
                            stripHeight: analogStripHeight > 0 ? analogStripHeight : nil) { item in
            if let range = unitRanges[item.strip + 1] {
                ConverterUnitLabelColumn(range: range, input: true,
                                         matchHeight: sectionHeight,
                                         // A folded one before it already leaves the gap.
                                         isFirst: isStacked || item.strip == 0 || foldedEnds.contains(range.first - 1),
                                         fold: converterFold(range, page: foldIDs))
            }
        } strip: { item in
            let i = item.strip
            InputChannelStripView(
                channel: $channels[i],
                label: i < labels.count ? labels[i] : "In \(i + 1)",
                appState: appState,
                unit: unit,
                meterIndex: i,
                showTrims: showTrims,
                providesCaptionAnchors: i == 0,
                phantomObserved: appState.phantomObserved(unit: unit, channel: i),
                onPhantomChange: { enabled in
                    let target = scope.writeTarget
                    channels[i].recordPhantomRequest(enabled, identity: nil,
                                                     boardSlot: 1, channel: i)
                    let requested = channels[i]
                    saveChannelStates()
                    Task {
                        let accepted = await writeChannelProperty(i, .phantom, value: .bool(enabled), on: target.device)
                        let identity = target.channelStore.identity
                        if accepted { appState.clearPhantomObserved(unit: target.unit, channel: i) }
                        // An ON made before the identity is known keeps showing
                        // and gets its provenance when the identity arrives.
                        if accepted, requested.phantom, identity == nil {
                            appState.notePendingPhantomProvenance(unit: target.unit, channel: i)
                        } else {
                            appState.dropPendingPhantomProvenance(unit: target.unit, channel: i)
                        }
                        var saved: [InputChannelState] = target.channelStore.load(ChannelStateStore.inputKey) ?? []
                        if i < saved.count {
                            saved[i].finishPhantomRequest(requested, accepted: accepted,
                                identity: identity, boardSlot: 1, channel: i)
                            target.channelStore.save(saved, for: ChannelStateStore.inputKey)
                        }
                        if unit == target.unit, appState.isCurrent(target), i < channels.count {
                            channels[i].finishPhantomRequest(requested, accepted: accepted,
                                identity: identity, boardSlot: 1, channel: i)
                            // The strips were reloaded during the write (a DAW edit):
                            // the reloaded copy predates this ON. Show it as saved.
                            if accepted, requested.phantom, i < saved.count, saved[i].phantom,
                               !channels[i].phantom,
                               channels[i].inputType == AnalogInputLevel.mic.rawValue {
                                channels[i].phantom = true
                                channels[i].phantomProvenance = saved[i].phantomProvenance
                            }
                        }
                    }
                },
                onPhaseChange: { enabled in
                    Task { await writeChannelProperty(i, .phaseReverse, value: .bool(enabled)) }
                    saveChannelStates()
                },
                onHPFChange: { enabled in
                    Task { await writeChannelProperty(i, .highPassFilter, value: .bool(enabled)) }
                    saveChannelStates()
                },
                onSoftLimitChange: { mode in
                    applySoftLimitChange(i, mode: mode)
                },
                onGainChange: { gain in
                    applyGainChange(i, to: gain)
                },
                onGainDragChange: { dragging in
                    gainDragActive = dragging
                    if !dragging, micPreDAWReload.dragEnded() { initializeChannels() }
                },
                onInputTypeChange: { value in
                    applyInputTypeChange(i, to: value)
                },
                onDigitalRefChange: { level in
                    applyDigitalRefChange(i, level: level)
                },
                onTrimChange: { trim in
                    saveChannelStates()
                    // Trim is sent as part of the analog ref level command
                    Task { await writeChannelProperty(i, .analogIOType,
                        value: .uint32(analogIOTypeWithTrim(i))) }
                },
                trimEntry: trimEntry(i),
                showZoneColoring: appState.showMeterZoneColoring,
                boardType: cardForStrip(i),
                channelNumber: i + 1,
                micPreBacked: InputChannelLogic.isMicPreBacked(
                    number: i + 1, micPreInstalled: micPreInstalled,
                    hostAnalogInputChannels: micPreHostAnalogInputs),
                rackHasMicPre: rowHasMicPre,
                insertOptions: InputChannelLogic.insertOptions(
                    forChannel: i, in: channels, labels: insertLabels),
                insertLabels: insertLabels,
                onGroupChange: { group in applyGroupChange(i, to: group) },
                onInsertChange: { insert in applyInsertChange(i, to: insert) },
                onInsertReturnChange: { enabled in
                    Task { await writeChannelProperty(i, .insertReturnEnable,
                                                      value: .bool(enabled)) }
                    saveChannelStates()
                }
            )
            .background(GeometryReader { geo in
                Color.clear.preference(key: AnalogStripHeightKey.self, value: geo.size.height)
            })
            .id(TrimStripID(strip: i, unit: unit))
        }

        // DIGITAL divider + SPDIF + ADAT — inline after analog strips
        // Gate on didInitializeChannels so digital/ADAT don't flash
        // before the analog strips render.
        if hasDigitalIO && didInitializeChannels {
            // As the Output page: no divider on either side of
            // DIGITAL. The strip fill ends there, with rounded
            // corners (owner, 2026-12-16).
            // SPDIF Coax + DIGITAL label column
            DigitalCoaxColumn(isInput: true, width: isStacked ? ConverterUnitPanel.width + 20 : nil) {

                // One coax pair per module, and the command is
                // per board (nValue = board index), so each popup
                // appears only when that slot's module has the jacks
                // and lists only the pairs that module supplies.
                if layout.hasSPDIF(slot: 0) {
                    spdifReplaceDropdown(
                        label: "SPDIF Coax\n1-2 Replaces",
                        value: $spdifReplace1,
                        selector: .spdifReplaceID
                    )
                }

                if layout.hasSPDIF(slot: 1) {
                    spdifReplaceDropdown(
                        label: "SPDIF Coax\n3-4 Replaces",
                        value: $spdifReplace2,
                        selector: .spdifReplaceID,
                        element: 1
                    )
                }
            }
            .frame(height: isStacked ? nil : sectionHeight, alignment: .top)
            .fixedSize(horizontal: false, vertical: isStacked)
            .rackSectionOutline(leadingGap: !isStacked && folds.last != true && !followsUnitPanel)
            .pinnedToPageEdge(isStacked)

            // Digital input pair meters in board order. Each has
            // its divider before it, so a rack with no pairs does
            // not end in a line.
            let digPairs = digitalInputPairs
            ForEach(Array(digPairs.enumerated()), id: \.offset) { index, digPair in
                if index > 0 { RackDivider() }
                ADATStereoPairView(
                    label: digPair.label,
                    left: { (Self.meterLevel(scope.digitalInputMeterLevels, digPair.meterIndex),
                             Self.meterLevel(scope.digitalInputPeakHold, digPair.meterIndex)) },
                    right: { (Self.meterLevel(scope.digitalInputMeterLevels, digPair.meterIndex, offset: 1),
                              Self.meterLevel(scope.digitalInputPeakHold, digPair.meterIndex, offset: 1)) },
                    matchHeight: sectionHeight,
                    alignInputMeter: true,
                    showZoneColoring: appState.showMeterZoneColoring,
                    leftOver: { scope.inputIsOver(digPair.meterIndex, digital: true) },
                    rightOver: { scope.inputIsOver(digPair.meterIndex, digital: true, offset: 1) },
                    onClear: appState.clearMeters
                )
                .rackCardRounding(leading: index == 0,
                                  trailing: index == digPairs.count - 1 && section != nil)
            }
        }
    }

    private var onUnit: String { section?.namesUnit == true ? " on \(unit.name)" : "" }

    private func resetAlerts(_ content: some View) -> some View {
        content
            .alert("Reset All Input Trims\(onUnit)?", isPresented: $showResetAlert) {
                Button("Cancel", role: .cancel) { }
                Button("Reset All Trims", role: .destructive) {
                    // Sets trim to 0.0 on every analog input and changes nothing
                    // else. Only line-level channels are pushed — Mic/Instrument
                    // carry no trim byte, so a write there is a hardware no-op.
                    let writes = InputChannelLogic.resetTrims(&channels)
                    saveChannelStates()
                    for i in writes {
                        Task { await writeChannelProperty(i, .analogIOType,
                            value: .uint32(analogIOTypeWithTrim(i))) }
                    }
                }
            } message: {
                Text("All input trim values will be reset to 0.0 dB.")
            }
            .alert("Reset input settings\(onUnit)?",
                   isPresented: Binding(get: { pendingResetScope != nil },
                                        set: { if !$0 { pendingResetScope = nil } })) {
                Button("Cancel", role: .cancel) { pendingResetScope = nil }
                Button("Reset", role: .destructive) {
                    let scope = pendingResetScope ?? .allButCalibration
                    pendingResetScope = nil
                    Task { await resetInputDefaults(scope: scope) }
                }
            } message: {
                Text(resetConfirmationMessage)
            }
    }

    /// Reads and reloads that follow the unit, on the page or in a section.
    private func updates(_ content: some View) -> some View {
        content
        .task(id: appState.viewReloadToken) {
            initializeChannels()
            await loadSettings()
            restoreSessionScrollPosition()
        }
        // Board detection is async and lands AFTER the first `.task` — without
        // this the strip array keeps whatever count the pre-detection layout had.
        .onChange(of: appState.cardLayoutToken) { _, _ in
            scrollRestorationPending = true
            initializeChannels()
            restoreSessionScrollPosition()
        }
        .onChange(of: appState.phantomObservationRevision) { _, _ in
            let saved: [InputChannelState] = scope.channelStore.load(ChannelStateStore.inputKey) ?? []
            for index in channels.indices where index < saved.count {
                // Observation is an external OFF authority. It may clear a
                // visible ON, but must never create one from a stale saved bit.
                if !saved[index].phantom {
                    channels[index].phantom = false
                    channels[index].phantomProvenance = nil
                }
            }
        }
        .onChange(of: appState.micPreObservationRevision) { _, _ in
            // A DAW edit landed; a knob the user is dragging here wins until release.
            if micPreDAWReload.request(dragging: gainDragActive) { initializeChannels() }
        }
        .onChange(of: appState.frontPanelMicPreUpdate) { _, update in
            applyFrontPanelGain(update)
        }
    }

    /// Two units' reads take turns (`SerialLoads`).
    private func loadSettings() async {
        guard let section else { return await loadDigitalSettings() }
        await section.loads.run { await loadDigitalSettings() }
    }

    private var audioPage: some View {
        updates(resetAlerts(VStack(spacing: 0) {
            // Toolbar row — Show/Hide Trims, Reset Trims (styled like Reset Routing)
            HStack {
                Button { scope.showInputTrims.toggle() } label: {
                    TrimsToggleLabel(shown: scope.showInputTrims)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .maestroHelp("Show or hide the Trim faders on every analog input strip.")
                .symphonyOnly(appState.converterRoutingSurface)

                // Reset Trims is NOT gated on trims being visible — legacy only
                // hides the button when no channel supports trim at all
                // (APAnalogInputSidebarViewController.m:92-93).
                Button("Reset Trims") {
                    showResetAlert = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .maestroHelp("Reset Trims — sets every analog input trim to 0.0 dB and nothing else")
                .symphonyOnly(appState.converterRoutingSurface)

                // Two scopes, matching SymphonyIOResetRequestType, and the same
                // shape as the Output page. The default offered first preserves
                // trims: they are calibration data (and legacy groups the two
                // reference levels in with them).
                Menu {
                    Button("Reset Input Settings (keep trims)") {
                        pendingResetScope = .allButCalibration
                    }
                    Button("Reset Input Settings and Trims", role: .destructive) {
                        pendingResetScope = .all
                    }
                } label: {
                    BorderedDropdownLabel(title: "Reset Defaults")
                }
                .borderedDropdownMenuStyle()
                .maestroHelp("Restore the input channel settings to the factory defaults. "
                      + "Routing is not touched.")
                .symphonyOnly(appState.converterRoutingSurface)

                Spacer()
                if converterCount > 1 {
                    UnitLayoutPicker(noun: "converters", isStacked: appState.converterDisplay.isStacked) {
                        appState.converterDisplay.isStacked = $0
                    }
                }
            }
            .frame(height: PageToolbarRow.height)
            // Starts where the strip rack's outer edge does (the rack's .padding(.horizontal, 9)),
            // not 16 pt in, which lined it up with the controls inside the
            // strips instead (owner, 2026-12-17).
            .padding(.leading, 9)
            .padding(.trailing, 16)
            .padding(.vertical, 6)

            // Mic Pre controls can be taller than the available window. Let the
            // rack scroll vertically instead of imposing its intrinsic height
            // on the NavigationSplitView and displacing the sidebar bottom.
            // The height reaches only the one frame that uses it (see
            // ViewportReader), so the strips are not rebuilt while the window
            // resizes (owner, 2026-12-17).
            ViewportReader {
            ScrollViewReader { scrollProxy in
            ScrollView(isStacked ? [.horizontal, .vertical] : .horizontal) {
                let captions = visibleRowCaptions
                let rack = isStacked
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: ChannelRackStyle.sectionGap))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
                rack {
                    if !captions.isEmpty {
                        Color.clear.frame(width: rowCaptionWidth, height: 0)
                    }
                    rackColumns
                }
                .overlayPreferenceValue(InputRowAnchors.self) { anchors in
                    GeometryReader { geometry in
                        ForEach(captions, id: \.self) { caption in
                            if let anchor = anchors[caption] {
                                let bounds = geometry[anchor]
                                rowCaption(caption.rawValue)
                                    .frame(width: rowCaptionWidth - 6, alignment: .trailing)
                                    .position(x: rowCaptionWidth / 2,
                                              y: caption == .levelTrim ? bounds.minY + 8 : bounds.midY)
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
                .fixedSize(horizontal: false, vertical: true) // dividers match strip height, not page height
                .channelRack(isStacked: isStacked)
                .frame(maxHeight: .infinity, alignment: .top) // keep digital columns anchored like Output
                // 34 = 16 pt of padding + room for an always-visible scroll bar
                // (mouse users); filling the whole view hid the bar on this page.
                .modifier(ViewportMinHeight { StripRackSizing.height(in: $0) })
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .onPreferenceChange(AnalogStripHeightKey.self) { analogStripHeight = $0 }
                .background {
                    ControlTabScrollObserver(
                        tab: "Input",
                        restorationOffset: appState.controlTabScrollOffset(for: .input)
                    ) { offset in
                        guard rememberControlTabScrollPositions, scrollObservationEnabled else { return }
                        if offset == 0 && !scrollPosition.isPositionedByUser { return }
                        if scrollPosition.isPositionedByUser, scrollRestorationTarget != nil {
                            scrollRestorationTarget = nil
                            scrollRestorationGeneration += 1
                            scrollRestorationPending = false
                        }
                        if let target = scrollRestorationTarget {
                            if offset == 0 || abs(offset - target) <= 1 { return }
                            scrollRestorationTarget = nil
                        }
                        appState.setControlTabScrollOffset(offset, for: .input)
                    } onDetachOffset: { offset in
                        guard rememberControlTabScrollPositions else { return }
                        appState.setControlTabScrollOffset(offset, for: .input)
                    }
                }
            }
            .defaultScrollAnchor(.topLeading)
            .scrollPosition($scrollPosition)
            .onChange(of: rememberControlTabScrollPositions) { _, enabled in
                if !enabled {
                    scrollRestorationTarget = nil
                    scrollPosition.scrollTo(x: 0)
                    appState.setControlTabScrollOffset(0, for: .input)
                }
            }
            // Tab can move editing to a strip that is scrolled out of view;
            // bring it in by the smallest amount (no move when already visible).
            .onChange(of: editingTrim) { _, strip in
                if let strip { scrollProxy.scrollTo(TrimStripID(strip: strip, unit: unit)) }
            }
            }
            }

            if let error = errorMessage {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
        }
        // Not greyed out for a short load: see `PageLoading`.
        .refusesInputWhileLoading(!canEditHardware)
        .navigationTitle("Input")
        .onAppear {
            scrollRestorationPending = true
            restoreSessionScrollPosition()
        }
        .onDisappear {
            scrollRestorationGeneration += 1
            scrollObservationEnabled = false
            scrollRestorationPending = true
        }
        .onChange(of: appState.selectedArea) { _, area in
            guard area != .input else { return }
            scrollRestorationGeneration += 1
            scrollObservationEnabled = false
            scrollRestorationPending = true
        }))
    }

    /// Channel content is populated asynchronously after the view is created.
    /// Reapply the in-memory session offset after that content exists so SwiftUI
    /// does not clamp a valid saved position back to zero during tab switches.
    /// Publish the saved session offset to the native observer. The observer is
    /// the only restoration writer. SwiftUI's delayed `ScrollPosition.scrollTo`
    /// retries used to write zero first and then the saved value as the document
    /// width settled, which produced the small visible slide when returning to a
    /// tab. The native observer applies the offset without an animated SwiftUI
    /// transaction and retries only against the clip view while layout settles.
    private func restoreSessionScrollPosition() {
        scrollRestorationGeneration += 1
        guard rememberControlTabScrollPositions else {
            scrollRestorationTarget = nil
            scrollRestorationPending = false
            scrollObservationEnabled = true
            return
        }
        scrollRestorationTarget = appState.controlTabScrollOffset(for: .input) > 0
            ? appState.controlTabScrollOffset(for: .input) : nil
        scrollRestorationPending = false
        scrollObservationEnabled = true
    }

    private func initializeChannels() {
        guard canEditPreferences else { return }
        // Keyed by the installed card pair — see `ChannelStateStore`.
        if let saved: [InputChannelState] = scope.channelStore.load(ChannelStateStore.inputKey),
           !saved.isEmpty {
            let n = analogInputStripCount
            if saved.count >= n {
                channels = Array(saved.prefix(n))
            } else {
                channels = saved + (saved.count..<n).map { _ in InputChannelState() }
            }
            // One-time migration: old default was inputType=0 (Variable); new default is 1 (+4 dBu).
            if !appState.hardwareWritesSuspended,
               !UserDefaults.standard.bool(forKey: "inputTypeDefaultMigrated") {
                for i in channels.indices where channels[i].inputType == 0 {
                    channels[i].inputType = 1  // +4 dBu
                }
                if scope.device is XPCDeviceConnection { appState.usbSavedPlanChanged() }
                scope.channelStore.save(channels, for: ChannelStateStore.inputKey)
                UserDefaults.standard.set(true, forKey: "inputTypeDefaultMigrated")
                print("[Maestro] initializeChannels: migrated inputType defaults from Variable to +4 dBu")
            }
            print("[Maestro] initializeChannels: restored \(channels.count) channel states from UserDefaults")
        } else {
            channels = (0..<analogInputStripCount).map { _ in InputChannelState() }
            print("[Maestro] initializeChannels: no saved state — using defaults (\(analogInputStripCount) strips)")
        }
        let identity = scope.channelStore.identity
        for index in channels.indices {
            channels[index] = channels[index].recalled(identity: identity, boardSlot: 1, channel: index,
                keepsUnverifiedOn: appState.pendingPhantomOn(unit: unit, channel: index))
        }
        applySimulatedAnalogLevels()
        syncAppliedGains()
        didInitializeChannels = true
        // Readings from before the page opened are already in the saved state
        // (AppState applies them); only follow new ones from here on.
        lastFrontPanelGainRevision = appState.frontPanelMicPreUpdate?.revision ?? 0
        print("[Maestro] initializeChannels: skipping daemon queries (unsupported on Symphony IO MKI)")
    }

    private func saveChannelStates() {
        guard canEditPreferences else { return }
        // An edit that slipped in as writes were suspended: the unit did not
        // take it, so neither save nor show it.
        guard !appState.hardwareWritesSuspended else { return restoreSavedChannels() }
        scope.channelStore.save(channels, for: ChannelStateStore.inputKey)
        appState.markSetupEdited(.inputChannelSettings, unit: unit)
    }

    /// Put the strips back to the saved state (a binding has already changed
    /// the local copy by the time a handler runs).
    private func restoreSavedChannels() {
        let saved: [InputChannelState] = scope.channelStore.load(ChannelStateStore.inputKey) ?? []
        let identity = scope.channelStore.identity
        for index in channels.indices {
            let state = index < saved.count ? saved[index] : InputChannelState()
            channels[index] = state.recalled(identity: identity, boardSlot: 1, channel: index,
                keepsUnverifiedOn: appState.pendingPhantomOn(unit: unit, channel: index))
        }
        applySimulatedAnalogLevels()
        syncAppliedGains()
    }

    /// Reflect a gain selected on the physical front panel in the saved strip
    /// state. This deliberately updates state only; writing the same property
    /// back would create an encoder feedback loop. Evidence: the original
    /// parameter loop calls `UpdateMicPreGain` for MicPre1…8
    /// (`og_source/maestrolink/Software/SymphonyIO.cpp:6688-6718`).
    private func applyFrontPanelGain(_ update: AppState.FrontPanelMicPreUpdate?) {
        guard let update, update.revision > lastFrontPanelGainRevision,
              unit == update.unit, update.channel < channels.count else { return }
        // While the user drags a gain knob here, their value wins: the reading
        // is dropped, not replayed when the drag ends.
        if gainDragActive { lastFrontPanelGainRevision = update.revision; return }
        let index = update.channel
        let level = AnalogInputLevel(rawValue: channels[index].inputType) ?? .plus4dBu
        guard level == .mic || level == .instrument else { return }
        // Group members move by the same limited offset; nothing is written to
        // the hardware (the firmware groups itself, SymphonyIOBoard_MicPre8ch.cpp:293-299).
        InputChannelLogic.applyGainChange(&channels, channel: index, to: update.gain)
        syncAppliedGains()
        // AppState already persisted the observation and marked real gain changes as edits.
        lastFrontPanelGainRevision = update.revision
    }

    /// Debug: force analog levels from `-MaestroSimulateAnalogLevels` so a Mic or
    /// Instrument strip can be screenshotted without driving the popup. Only
    /// levels the channel actually offers are applied (Mic needs a MicPre-backed
    /// channel, Instrument one of channels 1-4), exactly as the popup would.
    /// Inert without a card-simulation request.
    private func applySimulatedAnalogLevels() {
        guard let presets = SimulatedDevice.simulatedAnalogLevels() else { return }
        for (i, preset) in presets.enumerated() where i < channels.count {
            guard let preset else { continue }
            let number = i + 1
            let backed = InputChannelLogic.isMicPreBacked(number: number, micPreInstalled: micPreInstalled, hostAnalogInputChannels: micPreHostAnalogInputs)
            let offered = InputChannelLogic.analogLevelOptions(number: number, micPreBacked: backed)
            guard offered.contains(preset.level) else {
                print("[Maestro] CARD SIMULATION: channel \(number) does not offer \(preset.level.displayName) — ignored")
                continue
            }
            _ = InputChannelLogic.applyLevelChange(&channels[i], to: preset.level)
            if let gain = preset.gain {
                channels[i].gain = InputChannelLogic.clampGain(gain, level: preset.level)
            }
            channels[i].softLimit = InputChannelLogic.coerceSoftLimit(
                channels[i].softLimit, card: cardForStrip(i))
        }
        print("[Maestro] CARD SIMULATION: preset analog levels applied to \(presets.compactMap { $0 }.count) channel(s)")
    }

    @discardableResult
    private func writeChannelProperty(_ index: Int, _ selector: AudioPropertySelector, value: PropertyValue) async -> Bool {
        await writeChannelProperty(index, selector, value: value, on: scope.device)
    }

    /// The same, to a unit taken before an earlier await.
    @discardableResult
    private func writeChannelProperty(_ index: Int, _ selector: AudioPropertySelector, value: PropertyValue,
                                      on device: (any DeviceConnection)?) async -> Bool {
        guard canEditHardware else { return false }
        guard let device else { return false }
        do {
            let element = UInt32(index)
            try await device.setProperty(
                PropertyAddress(selector: selector, scope: .input, element: element),
                value: value
            )
            return true
        } catch {
            print("[Maestro] Input channel write \(selector) ch\(index) failed: \(error)")
            errorMessage = "Could not update input channel \(index + 1)."
            return false
        }
    }

    /// Encode analog ref type + trim into a single UInt32 for the USB command.
    /// Format: bits[7:0] = type, bits[15:8] = trim byte.
    ///
    /// The trim byte is level-dependent: `round(10*dB)` for +4 dBu/-10 dBV,
    /// `round(2*dB)` for Variable, and the 127 "do not set" sentinel for
    /// Mic/Instrument (which carry gain, not trim).
    /// Evidence: `SymphonyIOControl.cpp:595-635`; command `0x20` pData = [type, trim].
    private func analogIOTypeWithTrim(_ index: Int) -> UInt32 {
        guard index < channels.count else { return 0 }
        let level = AnalogInputLevel(rawValue: channels[index].inputType) ?? .plus4dBu
        return InputChannelLogic.analogIOTypeWithTrim(level: level, trim: channels[index].trim)
    }

    /// Apply an analog level change: push the new type (+ trim), and if the change
    /// dropped the channel out of Mic, clear +48 V on the hardware too.
    ///
    /// Legacy left phantom latched here (`fTurnOffPhantomPower` was assigned and
    /// never read), so `ApplySettingsToHardware` re-pushed +48 V onto a channel now
    /// set to Instrument or Line. We clear it instead.
    private func applyInputTypeChange(_ index: Int, to value: UInt32) {
        guard canEditPreferences else { return }
        guard index < channels.count, let level = AnalogInputLevel(rawValue: value) else { return }
        InputChannelLogic.applyLevelChange(&channels[index], to: level)
        var changed = [index]
        if Self.optionKeyIsDown {
            changed += InputChannelLogic.applyLevelToAll(&channels, to: level,
                micPreInstalled: micPreInstalled, hostAnalogInputChannels: micPreHostAnalogInputs,
                excluding: index)
        }
        let target = scope.writeTarget
        let layout: CardLayout? = unit == .b ? appState.unitBLayout : scope.cardLayout
        var writes: [ThunderboltPreset.Write] = []
        for channel in changed {
            channels[channel].softLimit = InputChannelLogic.coerceSoftLimit(channels[channel].softLimit,
                                                                           card: cardForStrip(channel))
            let element = UInt32(channel)
            func put(_ selector: AudioPropertySelector, _ value: PropertyValue, scope: PropertyScope = .global) {
                writes.append(.property(PropertyAddress(selector: selector, scope: scope, element: element), value))
            }
            // OFF first when leaving Mic; a type failure must not leave power on.
            // Safety departure: og_source/maestrolink/Software/SymphonyIOBoard_MicPre8ch.cpp:455-526.
            if micPreInstalled && channel < 8 && level != .mic {
                put(.phantom, .bool(false))
                appState.clearPhantomObserved(unit: unit, channel: channel)
                appState.dropPendingPhantomProvenance(unit: unit, channel: channel)
            }
            put(.analogIOType, .uint32(analogIOTypeWithTrim(channel)), scope: .input)
            if micPreInstalled && channel < 8 {
                put(.insertReturnEnable, .bool(channels[channel].insertReturn))
                for assignment in insertAssignmentWrites() {
                    writes.append(.property(PropertyAddress(selector: .insertID, element: UInt32(assignment.insert)),
                                            .uint32(UInt32(assignment.mask))))
                }
                put(.micGain, .uint32(UInt32(max(0, min(85, channels[channel].micGain.rounded())))))
                put(.instrumentGain, .uint32(UInt32(max(0, min(65, channels[channel].instrumentGain.rounded())))))
                put(.groupID, .uint32(channels[channel].group))
            }
        }
        let sequence = writes
        let hasPreampWrites = micPreInstalled && changed.contains(where: { $0 < 8 })
        syncAppliedGains()
        saveChannelStates()
        Task {
            guard let device = target.device else { return }
            do {
                if hasPreampWrites {
                    guard let layout else { throw DeviceConnectionError.notConnected }
                    try await MicPreSettingsReplay.apply(sequence, layout: layout, device: device)
                } else {
                    // Preserve the existing non-MicPre/converter property path.
                    for write in sequence {
                        if case .property(let address, let value) = write {
                            try await device.setProperty(address, value: value)
                        }
                    }
                }
            } catch { errorMessage = "Could not update input channel \(index + 1)." }
        }
    }

    /// Digital Ref change, with legacy's option-click "apply to every channel".
    /// Evidence: APInputTabRowViewController.m:275-283.
    private func applyDigitalRefChange(_ index: Int, level: UInt32) {
        guard canEditPreferences else { return }
        Task { await writeChannelProperty(index, .digitalRefLevel, value: .uint32(level)) }
        if Self.optionKeyIsDown {
            for i in InputChannelLogic.applyDigitalRefToAll(&channels, to: level, excluding: index) {
                Task { await writeChannelProperty(i, .digitalRefLevel, value: .uint32(level)) }
            }
        }
        saveChannelStates()
    }

    /// Soft Limit change. Option-click applies it to every channel whose card
    /// offers that value, and turns soft limit OFF on the ones that do not —
    /// legacy bug 9466's fix, which is not the same as `coerceSoftLimit`.
    /// Evidence: APInputTabRowViewController.m:287-330.
    private func applySoftLimitChange(_ index: Int, mode: UInt32) {
        guard canEditPreferences else { return }
        Task { await writeChannelProperty(index, .softLimit, value: .uint32(mode)) }
        if Self.optionKeyIsDown {
            let cards = (0..<channels.count).map { cardForStrip($0) }
            let others = InputChannelLogic.applySoftLimitToAll(
                &channels, to: mode, cards: cards, excluding: index)
            for i in others {
                let value = channels[i].softLimit
                Task { await writeChannelProperty(i, .softLimit, value: .uint32(value)) }
            }
        }
        saveChannelStates()
    }

    /// Gain change, routed through the group rules.
    ///
    /// The knob writes `channels[index].gain` directly through its binding, so
    /// the pre-move value is restored from `appliedGains` before the group logic
    /// converts the request into a relative offset.
    ///
    /// The firmware has been told the grouping (`0xC7`, see `applyGroupChange`),
    /// so ONLY the touched channel is written — the device derives every other
    /// member's gain itself and re-sending the derived values would apply the
    /// offset twice.
    /// Evidence: `SymphonyIOBoard_MicPre8ch.cpp:293-299` ("Don't set any derived
    /// group gains down to firmware ... The device is also calculating grouped
    /// gain changes").
    private func applyGainChange(_ index: Int, to requested: Double) {
        guard canEditPreferences else { return }
        guard index < channels.count else { return }
        if index < appliedGains.count {
            channels[index].gain = appliedGains[index]
        }
        let result = InputChannelLogic.applyGainChange(&channels, channel: index, to: requested)
        syncAppliedGains()
        for i in result.hardwareWrites {
            let value = UInt32(max(0, channels[i].gain.rounded()))
            let level = AnalogInputLevel(rawValue: channels[i].inputType) ?? .plus4dBu
            let device = scope.device
            Task { await writeChannelProperty(i, InputChannelLogic.gainSelector(for: level), value: .uint32(value), on: device) }
        }
        saveChannelStates()
        if result.changed.contains(index) {
            appState.showLevelOverlay(source: .micPre(channel: index, state: channels[index]),
                                      level: channels[index].gain)
        }
    }

    /// Group assignment. Joining a group does NOT equalise gains — members keep
    /// their existing offsets and only move together from here on.
    /// Evidence: the daemon only writes `setMicPreGroup` (0xC7); gains are
    /// untouched until the next gain move (`SymphonyIOBoard_MicPre8ch.cpp:833-856`).
    ///
    /// Writes `0xC7` for the touched channel only; the firmware derives the rest
    /// of the group from there.
    private func applyGroupChange(_ index: Int, to group: UInt32) {
        guard canEditPreferences else { return }
        guard index < channels.count else { return }
        channels[index].group = group
        Task { await writeChannelProperty(index, .groupID, value: .uint32(group)) }
        saveChannelStates()
    }

    /// Insert assignment. The insert return follows it automatically, so both
    /// are pushed. Evidence: SymphonyIOBoard_MicPre8ch.cpp:608-617.
    private func applyInsertChange(_ index: Int, to insert: UInt32) {
        guard canEditPreferences else { return }
        guard index < channels.count else { return }
        let returnChanged = InputChannelLogic.applyInsertChange(&channels, channel: index, to: insert)
        let returnEnabled = channels[index].insertReturn
        let assignments = insertAssignmentWrites()
        let device = scope.device
        Task {
            await pushInsertAssignments(assignments, on: device)
            if returnChanged {
                await writeChannelProperty(index, .insertReturnEnable, value: .bool(returnEnabled))
            }
        }
        saveChannelStates()
    }

    /// The complete eight-insert table, snapshotted from the CURRENT channel state.
    ///
    /// `0xC8` is addressed by INSERT, not by channel, and the daemon rebuilds all
    /// eight on every change — writing mask 0 is the only thing that releases an
    /// insert a channel just gave up. Doing anything less leaves a stale insert
    /// patched into a channel that no longer claims it.
    /// Evidence: `SymphonyIOBoard_MicPre8ch.cpp:1790-1810`
    /// (`SetInsertAssignmentInHardware`).
    private func insertAssignmentWrites() -> [(insert: Int, mask: UInt8)] {
        InputChannelLogic.insertAssignmentMasks(in: channels)
    }

    /// Push one full insert table. `element` is the INSERT index here — see the
    /// `.insertID` case in `SymphonyIOPropertyMapper`.
    private func pushInsertAssignments(_ assignments: [(insert: Int, mask: UInt8)]) async {
        await pushInsertAssignments(assignments, on: scope.device)
    }

    private func pushInsertAssignments(_ assignments: [(insert: Int, mask: UInt8)],
                                       on device: (any DeviceConnection)?) async {
        guard let device else { return }
        for (insert, mask) in assignments {
            do {
                try await device.setProperty(
                    PropertyAddress(selector: .insertID, scope: .input, element: UInt32(insert)),
                    value: .uint32(UInt32(mask))
                )
            } catch {
                print("[Maestro] Insert \(insert + 1) assignment write failed: \(error)")
            }
        }
    }

    // MARK: - Reset to defaults

    /// What the confirmation dialog promises, phrased for the cards actually
    /// installed — on a unit with no MicPre the preamp sentence would be a lie.
    private var resetConfirmationMessage: String {
        let full = pendingResetScope == .all
        var parts: [String] = ["Soft Limit turns Off on every analog input."]
        if micPreInstalled {
            parts.append("Mic Pre channels return to +4 dBu with gain at 0 dB, "
                         + "no group and no insert, and 48 V, polarity and the "
                         + "high-pass filter switched off.")
        }
        parts.append(full
            ? "Every analog input returns to +4 dBu and -16 dBfs, with its trim at 0.0 dB."
            : "Analog Ref, Digital Ref and trims are left alone on line inputs.")
        parts.append("Routing is not changed.")
        return parts.joined(separator: " ")
    }

    /// Restore the Input page to the legacy factory defaults and push them.
    ///
    /// WRITE ORDER is legacy's `ApplySettingsToHardware`
    /// (`SymphonyIOBoard_MicPre8ch.cpp:2269-2296`): analog level FIRST, then
    /// insert enable, gain, group, polarity, **then phantom**, then high-pass.
    /// Phantom last-but-one is a safety ordering, not a stylistic one: the
    /// hardware refuses +48 V on a channel that is not at Mic
    /// (`SymphonyIOBoard_MicPre8ch.cpp:686-696`), so it can only be trusted once
    /// the level has been established.
    private func resetInputDefaults(scope: SymphonyIOResetScope) async {
        guard canEditHardware else { return }
        let result = InputChannelLogic.resetToDefaults(
            &channels,
            includingCalibration: scope.resetsTrims,
            micPreInstalled: micPreInstalled,
            hostAnalogInputChannels: micPreHostAnalogInputs)
        syncAppliedGains()
        saveChannelStates()
        guard !result.changed.isEmpty else { return }

        let micPre = Set(result.micPreChannels)
        for i in result.changed {
            // 1. Analog level (+ trim in byte[1]) — everything else depends on it.
            await writeChannelProperty(i, .analogIOType, value: .uint32(analogIOTypeWithTrim(i)))

            if micPre.contains(i) {
                // 2. Insert return off. The insert ASSIGNMENT is addressed by
                //    insert rather than channel, so it is one table written once,
                //    after this loop.
                await writeChannelProperty(i, .insertReturnEnable, value: .bool(false))
                // 3. Restore both independent MicPre gain stages.
                await writeChannelProperty(i, .micGain,
                                           value: .uint32(UInt32(InputResetDefaults.gain)))
                await writeChannelProperty(i, .instrumentGain,
                                           value: .uint32(UInt32(InputResetDefaults.gain)))
                // 4. Group.
                await writeChannelProperty(i, .groupID, value: .uint32(InputResetDefaults.group))
                // 5. Polarity.
                await writeChannelProperty(i, .phaseReverse, value: .bool(InputResetDefaults.polarity))
                // 6. Phantom — after the level is known to be +4 dBu.
                await writeChannelProperty(i, .phantom, value: .bool(InputResetDefaults.phantom))
                // 7. High pass.
                await writeChannelProperty(i, .highPassFilter,
                                           value: .bool(InputResetDefaults.highPassFilter))
            }

            // Line-channel settings. Digital Ref is legal here because step 1 has
            // already put the channel back at a line level.
            await writeChannelProperty(i, .digitalRefLevel, value: .uint32(channels[i].digitalRefLevel))
            await writeChannelProperty(i, .softLimit, value: .uint32(channels[i].softLimit))
        }

        // One eight-insert rebuild releases everything the reset gave up — a
        // per-channel write cannot, because mask 0 has to reach each insert.
        if result.releasedAnInsert {
            await pushInsertAssignments(insertAssignmentWrites())
        }
    }

    /// Mirror of the gain values the group logic last settled on, so a knob move
    /// can be re-read as a relative offset.
    private func syncAppliedGains() {
        appliedGains = channels.map(\.gain)
    }

    /// Legacy's `[APUtilities optionKeyIsDown]` (`APUtilities.m:69-72`), which reads
    /// the modifier flags of the current event. `NSApp.currentEvent` is the menu's
    /// mouse-up by the time a `PillMenu` action fires, so the live hardware state
    /// is consulted as well.
    private static var optionKeyIsDown: Bool {
        NSEvent.modifierFlags.contains(.option)
            || (NSApp.currentEvent?.modifierFlags.contains(.option) ?? false)
    }

    // MARK: - SPDIF Replace Helpers

    /// Meter level at `index + offset`, or silence when the payload has no word
    /// for that pair.
    private static func meterLevel(_ levels: [Double], _ index: Int?, offset: Int = 0) -> Double {
        guard let index, index + offset < levels.count else { return -60 }
        return levels[index + offset]
    }

    /// SPDIF Coax Replace options for one slot's module.
    ///
    /// `SymphonyIOBoardSPDIFCoaxReplace` (`SymphonyIOVendorSpecific.h:937-948`)
    /// is eight pair indices within the board's own 16-channel slice — its own
    /// comment says the `Analog`/`Digital` names "dont make sense for certain
    /// boards (e.g. AD16 which should have analog 1 through 16 instead of
    /// digital)" — so the names and the count come from the installed card.
    private func spdifReplaceOptions(element: UInt32) -> [CardLayout.SPDIFOption] {
        layout.spdifOptions(slot: Int(element), isInput: true)
    }

    @ViewBuilder
    private func spdifReplaceDropdown(label: String, value: Binding<UInt32>, selector: AudioPropertySelector, element: UInt32 = 0) -> some View {
        let spdifReplaceOptions = spdifReplaceOptions(element: element)
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            PillMenu(
                text: spdifReplaceOptions.first(where: { $0.id == value.wrappedValue })?.name ?? "Off",
                fontSize: 9,
                pillHeight: 20,
                toolTip: "SPDIF Replace — replace an input pair with the SPDIF coax input",
                options: spdifReplaceOptions.map { [appState] option in
                    let optVal = option.id
                    return (option.name, {
                        value.wrappedValue = optVal
                        // The unit as it is now: unit B's answer must not
                        // land in unit A's names or saved settings.
                        let target = scope.writeTarget
                        Task {
                            guard let device = target.device else { return }
                            do {
                                try await device.setProperty(
                                    PropertyAddress(selector: selector, scope: .input, element: element),
                                    value: .uint32(optVal)
                                )
                                // The replaced pair is renamed "SPDIF Cx" in routing
                                // and mixer labels, as the daemon renamed it.
                                if element < 2 {
                                    appState.setSPDIFReplaceNaming(slot: Int(element), value: optVal, for: target)
                                    appState.markSetupEdited(.inputChannelSettings, unit: unit)
                                    appState.saveDigitalSetting(.spdifReplaceID, slot: Int(element),
                                                                value: optVal, for: target)
                                }
                            } catch {
                                print("[Maestro] SPDIF Replace write failed: \(error)")
                            }
                        }
                    })
                }
            )
            .frame(maxWidth: .infinity)
        }
    }

    private func loadDigitalSettings() async {
        let target = scope.writeTarget
        guard let device = target.device else { return }
        do {
            let val = try await device.getProperty(PropertyAddress(selector: .spdifReplaceID, scope: .input))
            if let u = val.asUInt32 {
                spdifReplace1 = u
                appState.setSPDIFReplaceNaming(slot: 0, value: u, for: target)
            }
        } catch {
            print("[Maestro] loadDigitalSettings spdifReplace1: \(error)")
        }
        do {
            let val = try await device.getProperty(PropertyAddress(selector: .spdifReplaceID, scope: .input, element: 1))
            if let u = val.asUInt32 {
                spdifReplace2 = u
                appState.setSPDIFReplaceNaming(slot: 1, value: u, for: target)
            }
        } catch {
            print("[Maestro] loadDigitalSettings spdifReplace2: \(error)")
        }
    }
}

/// ADAT stereo pair meter — two thin LED meters side by side with a shared label.
/// Displayed in the DIGITAL section of Input/Output views.
struct ADATStereoPairView: View {
    let label: String
    let left: LevelReading
    let right: LevelReading
    /// When set, the strip matches this total height — Spacer fills gap between label and meters.
    var matchHeight: CGFloat? = nil
    /// Input analog strips have three fixed setting rows and a 16-point
    /// breathing row before their meter. Reuse that top lane so digital
    /// meters share both meter edges with the analog columns.
    var alignInputMeter: Bool = false
    /// Output analog strips have two fixed setting rows (analog and digital
    /// reference) before the same 16-point breathing row. Pushing the meters
    /// to the bottom only lined up while Show Trims was off: the trim
    /// readout row under the analog meters moved their bottom edge up
    /// (owner, 2026-11-24). A fixed top lane lines them up either way.
    var alignOutputMeter: Bool = false
    var showZoneColoring: Bool = false

    var leftOver: @MainActor () -> Bool = { false }
    var rightOver: @MainActor () -> Bool = { false }
    var onClear: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 3) {
            // Label pill — matches analog channel strip style
            // One line at the strip's size, shrunk to fit a long pair name
            // ("SPDIF Opt 1/2", "SPDIF Cx 3/4") rather than truncated; the row
            // keeps its height so the meters stay level with the other strips.
            ChannelStripTitle(text: label, minimumScale: Self.labelMinimumScale)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(RackPalette.well)
                )
                .maestroHelp(label)

            // Spacer fills the gap where analog strips have pills — pushes meters to bottom
            if matchHeight != nil {
                if alignInputMeter {
                    // 3 rows of 18 pt + 2 gaps of 3 pt, + 16 breathing, + 3 gap.
                    Spacer().frame(height: 79)
                } else if alignOutputMeter {
                    // 2 rows of 18 pt + 1 gap of 3 pt, + 16 breathing, + 3 gap.
                    Spacer().frame(height: 58)
                } else {
                    Spacer(minLength: 0)
                }
            }

            HStack(alignment: .top, spacing: 1) {
                // Left LED meter (no scale)
                LEDMeterView(
                    read: left,
                    label: "",
                    height: 200,
                    width: ChannelStripStandard.meterBarWidth,
                    rangeDB: 48,
                    showZoneColoring: showZoneColoring,
                    isOver: leftOver,
                    onClear: onClear
                )
                // Center scale between meters — labels centered for readability
                adatCenterScale
                // Right LED meter (no scale)
                LEDMeterView(
                    read: right,
                    label: "",
                    height: 200,
                    width: ChannelStripStandard.meterBarWidth,
                    rangeDB: 48,
                    showZoneColoring: showZoneColoring,
                    isOver: rightOver,
                    onClear: onClear
                )
            }
        }
        .frame(width: 70)
        // The same inset on all four sides (owner, 2026-12-17).
        .padding(5)
        // An "N.A." pair carries nothing at this rate or format. It stays, as
        // in the original (Maestro 2.10.5, bug 11832), faded so it reads as
        // inactive. The strip has no controls, so it sends nothing.
        .opacity(isNotApplicable ? Self.notApplicableOpacity : 1)
        .frame(height: matchHeight, alignment: .top)
        .background(
            // Square, except beside a section (`rackCardRounding`); the rack
            // rounds its own outer corners (`channelRack`).
            ChannelRackCardFill()
        )
    }

    /// Smallest scale for the label: "SPDIF Opt 1/2" at 11 pt bold needs about
    /// 0.7 of the 60 pt the strip leaves it.
    static let labelMinimumScale: CGFloat = 0.6
    static let notApplicableOpacity: Double = 0.45

    var isNotApplicable: Bool { CardLayout.isNotApplicable(label) }

    /// Centered dB scale drawn between left and right ADAT meters.
    /// Uses segment-center alignment so labels at extremes don't clip.
    /// Perceptually scaled: labeled marks every 6 dB + minor ticks at 3/9 for density near 0.
    @ViewBuilder
    private var adatCenterScale: some View {
        let meterHeight: CGFloat = 200
        let scale = MeterScale(rangeDB: 48)
        let indicatorSpace = LEDMeterView.indicatorSpace(shown: onClear != nil)
        let segmentHeight = (meterHeight - indicatorSpace - 23) / 24
        let majorMarks: [Int] = [0, 6, 12, 18, 24, 30, 36, 42, 48]
        let minorMarks: [Int] = [3, 9]  // perceptual density near 0 dB
        // Extra height for top/bottom labels (half text height above 0 dB, below -48 dB)
        let labelPad: CGFloat = 6

        Canvas { context, size in
            // Scale positions inset by labelPad so extreme labels aren't clipped
            let topY: CGFloat = labelPad + indicatorSpace + segmentHeight / 2
            let bottomY: CGFloat = size.height - labelPad - segmentHeight / 2

            // Major marks — labeled with ticks on both sides (perceptual spacing)
            for db in majorMarks {
                let y = scale.perceptualY(db: Double(db), topCenter: Double(topY), bottomCenter: Double(bottomY))

                var tickL = Path()
                tickL.move(to: CGPoint(x: 0, y: y))
                tickL.addLine(to: CGPoint(x: 3, y: y))
                context.stroke(tickL, with: .color(.gray.opacity(0.4)), lineWidth: 0.5)

                var tickR = Path()
                tickR.move(to: CGPoint(x: size.width - 3, y: y))
                tickR.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(tickR, with: .color(.gray.opacity(0.4)), lineWidth: 0.5)

                // Centered label with minus sign (dBFS)
                let label = db == 0 ? "0" : "-\(db)"
                let text = Text(label)
                    .font(ReadoutType.scale(size: 7.5))
                    .foregroundColor(.gray)
                context.draw(text, at: CGPoint(x: size.width / 2, y: y), anchor: .center)
            }

            // Minor marks — tick only (no label), perceptual density near 0 dB
            for db in minorMarks {
                let y = scale.perceptualY(db: Double(db), topCenter: Double(topY), bottomCenter: Double(bottomY))

                var tickL = Path()
                tickL.move(to: CGPoint(x: 1, y: y))
                tickL.addLine(to: CGPoint(x: 3, y: y))
                context.stroke(tickL, with: .color(.gray.opacity(0.25)), lineWidth: 0.5)

                var tickR = Path()
                tickR.move(to: CGPoint(x: size.width - 3, y: y))
                tickR.addLine(to: CGPoint(x: size.width - 1, y: y))
                context.stroke(tickR, with: .color(.gray.opacity(0.25)), lineWidth: 0.5)
            }
        }
        .frame(width: 22, height: meterHeight + labelPad * 2)
        .offset(y: -labelPad) // shift scale up so marks align with meter segments
    }
}

/// A `PillMenu` whose items can be individually disabled.
///
/// Needed for the Insert popup: insert IDs are exclusive across channels, and
/// legacy greys out an ID already claimed by another channel rather than hiding
/// it (`APAnalogInputController.m:425-441`, backed by
/// `kmAEstroPropertyInsertEnableForID`, `SymphonyIOBoard_MicPre8ch.cpp:1216-1248`).
///
/// TODO(controls): this duplicates `PillMenu`'s chrome because `PillMenu.options`
/// is `[(String, () -> Void)]` with no enabled flag. Folding an `enabled` field
/// into `PillMenu` would delete this type — `Controls.swift` is owned elsewhere.
struct DisablablePillMenu: View {
    let text: String
    var highlight: Bool = false
    var highlightColor: Color = .blue
    var fontSize: CGFloat = 8
    var pillHeight: CGFloat = 18
    var toolTip: String = ""
    /// (label, enabled, action)
    let options: [(String, Bool, () -> Void)]
    @State private var isHovered = false

    var body: some View {
        #if DEBUG
        let _ = DrawnControls.record?(toolTip, .menu(options.filter(\.1).map { ($0.0, $0.2) }))
        #endif
        Button {
            showNativeMenu()
        } label: {
            ZStack {
                Text(text)
                    .font(.system(size: fontSize, weight: .medium))
                    .lineLimit(1)
                HStack {
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: max(6, fontSize - 1), weight: .medium))
                        .opacity(isHovered ? 0.5 : 0)
                        .padding(.trailing, 3)
                }
            }
            .foregroundStyle(highlight ? highlightColor : .primary)
            .frame(maxWidth: .infinity)
            .frame(height: pillHeight)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isHovered ? RackPalette.wellHover : RackPalette.well)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(highlight ? highlightColor.opacity(isHovered ? 0.22 : 0.15) : .clear)
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(highlight
                        ? highlightColor.opacity(isHovered ? 0.6 : 0.5)
                        : RackPalette.wellEdge.opacity(isHovered ? 1 : 0.6), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .maestroHelp(toolTip)
    }

    private func showNativeMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false   // otherwise AppKit re-enables every item
        for (label, enabled, action) in options {
            let item = NSMenuItem(title: label, action: #selector(DisablablePillMenuTarget.fire), keyEquivalent: "")
            let target = DisablablePillMenuTarget(action)
            item.target = target
            item.representedObject = target   // prevent ARC dealloc during menu display
            item.isEnabled = enabled
            if label == text { item.state = .on }
            menu.addItem(item)
        }
        if let event = NSApp.currentEvent, let contentView = event.window?.contentView {
            let point = contentView.convert(event.locationInWindow, from: nil)
            menu.popUp(positioning: nil, at: point, in: contentView)
        }
    }
}

/// Target-action bridge for NSMenuItem → Swift closure.
private class DisablablePillMenuTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

/// A single input channel strip matching legacy Maestro 2 layout:
/// Label → Ref Level → Soft Limit → Preamp buttons → Gain readout → Fader + Meter → dB readout.
///
/// Evidence: `og_source/maestro2/App/Controllers/Input/APAnalogInputController.m`
/// Evidence: `SymphonyIOVendorSpecific.h` — SymphonyIOAnalogIOType enum
struct InputChannelStripView: View {
    @Binding var channel: InputChannelState
    let label: String
    /// Keep 20 Hz meter observation inside each strip. Reading these arrays in
    /// InputView would invalidate the entire horizontal rack on every sample.
    var appState: AppState? = nil
    /// The Symphony I/O the strip belongs to.
    var unit: DeviceUnit = .a
    var meterIndex: Int? = nil
    var meterLevel: Double = -60
    var meterPeakHold: Double = -60
    var showTrims: Bool = false
    var providesCaptionAnchors = false
    /// dext 153: a DAW switched this channel's 48V on (display only; see
    /// `PhantomDisplay`). The button shows ON when either side has it on.
    var phantomObserved = false
    var onPhantomChange: ((Bool) -> Void)?
    var onPhaseChange: ((Bool) -> Void)?
    var onHPFChange: ((Bool) -> Void)?
    var onSoftLimitChange: ((UInt32) -> Void)?
    /// Mic/Instrument preamp gain in dB — written to 'AEmg' (0xC3).
    var onGainChange: ((Double) -> Void)?
    /// True while the user drags this strip's gain knob.
    var onGainDragChange: ((Bool) -> Void)?
    var onInputTypeChange: ((UInt32) -> Void)?
    var onDigitalRefChange: ((UInt32) -> Void)?
    var onTrimChange: ((Double) -> Void)?

    var controlStrip: ControlOnlyStrip? = nil
    var rackHeight: CGFloat? = nil
    var showsSignalMeter: Bool { controlStrip?.showsSignalMeter ?? true }
    @State private var stripKnob = ControlOnlyKnobEdit()

    private func dragChanged(_ dragging: Bool, field: ControlOnlyChannelField = .trim) {
        guard let controlStrip else { return }
        if dragging { stripKnob.begin(field, strip: controlStrip) } else { stripKnob.end() }
    }

    private var trimBinding: Binding<Double> {
        if let controlStrip { return stripKnob.binding(.trim, strip: controlStrip) }
        return Binding(get: { channel.trim }, set: { trim in
            guard channel.trim != trim else { return }
            channel.trim = trim
            onTrimChange?(trim)
        })
    }
    /// Ties this strip's trim readout into the page's one-at-a-time editing
    /// and Tab order.
    let trimEntry: LevelReadoutEntry<Int>
    var showZoneColoring: Bool = false
    /// The I/O card type for this channel's board — determines the soft limit list.
    var boardType: IOCardType = .none
    /// 1-based device-wide channel number (continuous across cards).
    var channelNumber: Int = 1
    /// Whether a MicPre8 module feeds this channel (device inputs 1-8).
    var micPreBacked: Bool = false
    /// Whether ANY channel in this rack can show MicPre controls.
    ///
    /// The Group / Insert / preamp-button rows are reserved as blank space on
    /// channels that cannot use them, so every strip in the rack keeps the same
    /// height and the meters share one baseline -- `AnalogStripHeightKey` takes
    /// the max across strips, so a ragged rack stretches the digital columns too.
    /// But when NO strip in the rack can ever show them there is nothing to align
    /// against, and reserving anyway just adds ~110 pt of dead space below every
    /// meter. Legacy sized its strip view once at 82x270 and swapped contents
    /// inside it (`APAnalogInputView.xib`); it never grew a rack that had no
    /// MicPre.
    var rackHasMicPre: Bool = false
    /// Insert popup contents for THIS channel — insert IDs are exclusive across
    /// channels, so an ID claimed elsewhere arrives with `enabled == false`.
    var insertOptions: [(value: UInt32, name: String, enabled: Bool)] = []
    /// User-editable insert names from Device Settings; shared across channels.
    var insertLabels: InsertLabels = InsertLabels()
    /// Group popup — the parent owns the whole group, so the change is routed up.
    var onGroupChange: ((UInt32) -> Void)?
    /// Insert assignment ('AEit'). The parent also pushes the insert return that follows it.
    var onInsertChange: ((UInt32) -> Void)?
    /// Insert return "In" button ('AEir').
    var onInsertReturnChange: ((Bool) -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    /// Converters on port 1: the Symphony I/O channel settings do nothing.
    private var convertersOnly: Bool { appState?.converterRoutingSurface ?? false }

    /// The channel's current analog reference level (wire enum).
    private var level: AnalogInputLevel {
        AnalogInputLevel(rawValue: channel.inputType) ?? .plus4dBu
    }

    private var resolvedMeterLevel: Double {
        guard let scope = appState?.scope(unit), let meterIndex else { return meterLevel }
        return meterIndex < scope.inputMeterLevels.count ? scope.inputMeterLevels[meterIndex] : -60
    }

    private var resolvedMeterPeakHold: Double {
        guard let scope = appState?.scope(unit), let meterIndex else { return meterPeakHold }
        return meterIndex < scope.inputPeakHold.count ? scope.inputPeakHold[meterIndex] : -60
    }

    /// Soft limit options for the card that owns this channel.
    /// The 16x16 exposes only Off / On (On == -4 dBfs).
    private var softLimitLabels: [(UInt32, String)] {
        InputChannelLogic.softLimitOptions(card: boardType).map { ($0.value, $0.name) }
    }

    /// Analog level options — per-CHANNEL capability, not per-card.
    private var inputTypeLabels: [(UInt32, String)] {
        InputChannelLogic.analogLevelOptions(number: channelNumber, micPreBacked: micPreBacked)
            .map { ($0.rawValue, $0.displayName) }
    }

    /// Whether this channel shows the preamp row (48V, Ø, HPF).
    /// Present on a MicPre-backed channel set to Mic **or Instrument**.
    private var hasMicPreControls: Bool {
        InputChannelLogic.showsPreampControls(micPreBacked: micPreBacked, level: level)
    }

    /// Whether this channel shows the Group popup (MicPre channel at a preamp level).
    /// Wired to `0xC7` via `SymphonyIOPropertyMapper` `.groupID`.
    private var hasGroupControl: Bool {
        InputChannelLogic.showsGroupControl(micPreBacked: micPreBacked, level: level)
    }

    /// Whether this channel shows the Insert popup + "In" (insert return) button.
    /// Wired to `0xC8` / `0xC9` via `.insertID` / `.insertReturnEnable`.
    private var hasInsertControls: Bool {
        InputChannelLogic.showsInsertControls(micPreBacked: micPreBacked, level: level)
    }

    /// +48 V is interlocked to Mic — the daemon silently refuses it at any other
    /// level, so the button is disabled rather than allowed to lie.
    private var phantomEnabled: Bool { InputChannelLogic.phantomAllowed(level: level) }
    private var phantomShownOn: Bool { channel.phantom || phantomObserved }

    /// Whether the strip shows a gain knob (Mic/Instrument) instead of a trim fader.
    private var usesGainKnob: Bool { InputChannelLogic.usesGainKnob(level: level) }

    /// Trim fader range and step at this channel's level; the trim readout
    /// accepts exactly the same values.
    private var trimSpec: (range: ClosedRange<Double>, step: Double) {
        InputChannelLogic.trimRange(for: level) ?? (-2.0...2.0, 0.1)
    }

    /// Whether anything sits beside the meter (gain knob or trim fader).
    /// The gain knob is always present on preamp channels — it is the channel's
    /// primary control, not an optional "show trims" extra.
    private var hasSideControl: Bool { usesGainKnob || showTrims }

    /// Digital ref level options — same as output (Evidence: SymphonyIOVendorSpecific.h)
    private let digitalRefLabels: [(UInt32, String)] = [
        (0, "-20 dBfs"), (1, "-18 dBfs"), (2, "-16 dBfs"),
        (3, "-14 dBfs"), (4, "-12 dBfs"), (5, "-10 dBfs")
    ]

    var body: some View {
        VStack(spacing: 3) {
            // Channel label — styled prominently with background pill
            ChannelStripTitle(text: label)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(RackPalette.well)
                )

            // Stacked dropdown labels — fixed-width pills, chevron on hover only
            VStack(spacing: 3) {
                // Analog reference level
                if let levelLabel = controlStrip?.fixedInputLevelLabel {
                    Text(levelLabel).font(.caption).accessibilityLabel("Analog Level, \(levelLabel)")
                } else if let onInputTypeChange {
                    PillMenu(
                        text: inputTypeName(channel.inputType),
                        toolTip: "Analog Level — Sets the analog reference level (+4 dBu for pro gear, -10 dBV for consumer)",
                        options: inputTypeLabels.map { val, name in
                            // The parent runs the full transition (clamp gain/trim,
                            // clear phantom when leaving Mic, push to hardware).
                            // The channel still has its old level here, so
                            // the parent can keep that level's trim.
                            (name, { onInputTypeChange(val) })
                        }
                    )
                    .inputCaptionAnchor(.analogLevel, enabled: providesCaptionAnchors)
                }

                // Digital Ref is available at fixed line levels. The other
                // levels reserve the lane so the rows stay aligned.
                // Evidence: APAnalogInputController.m:349-354.
                let digitalRefState = InputChannelLogic.digitalRefVisibility(for: level)
                if digitalRefState != .hidden && (controlStrip == nil || onDigitalRefChange != nil) {
                    PillMenu(
                        text: digitalRefLabels.first(where: { $0.0 == channel.digitalRefLevel })?.1 ?? "-16 dBfs",
                        toolTip: digitalRefState == .disabled
                            ? "Digital Ref — not available at \(level.displayName) level"
                            : "Digital Ref — Sets digital headroom reference (-16 dBfs standard, -20 dBfs for more headroom)",
                        options: digitalRefLabels.map { val, name in
                            (name, {
                                channel.digitalRefLevel = val
                                onDigitalRefChange?(val)
                            })
                        }
                    )
                    .disabled(digitalRefState == .disabled)
                    .opacity(digitalRefState == .disabled ? 0.45 : 1)
                    .inputCaptionAnchor(.digitalRef, enabled: providesCaptionAnchors)
                } else {
                    // Keep the row height stable so neighbouring strips (and the
                    // ADAT columns that match their height) stay aligned.
                    // A faint empty box, as under the mixer's Master, so the
                    // lane reads as an empty slot and not a gap (owner,
                    // 2026-12-16). Not a control.
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(RackPalette.slotEdge, lineWidth: 1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 18)
                        .accessibilityHidden(true)
                        .inputCaptionAnchor(.digitalRef, enabled: providesCaptionAnchors)
                }

                // Soft limiter
                if let onSoftLimitChange {
                    PillMenu(
                        text: InputChannelLogic.softLimitName(channel.softLimit, card: boardType),
                        highlight: channel.softLimit > 0,
                        highlightColor: .purple,
                        toolTip: "Soft Limit — Analog limiter that gently catches peaks before clipping",
                        options: softLimitLabels.map { val, name in
                            (name, { channel.softLimit = val; onSoftLimitChange(val) })
                        }
                    )
                    .inputCaptionAnchor(.softLimit, enabled: providesCaptionAnchors)
                }
            }
            // Analog Ref, Digital Ref and Soft Limit are Symphony I/O settings.
            .symphonyOnly(convertersOnly)

            // Constant breathing room so toggling trims doesn't shift vertically
            Spacer().frame(height: 16)

            // Meter + optional trim fader area.
            // Default: just the meter + scale (left), centered. Show Trims: trim fader + meter filling width.
            HStack(alignment: .top, spacing: 1) {
                if usesGainKnob && (controlStrip == nil || onGainChange != nil) {
                    // Mic / Instrument channels carry preamp GAIN (a separate
                    // property, 'AEmg'/0xC3), not calibration trim: integer dB,
                    // 0-85 for Mic and 0-65 for Instrument, 1 dB step.
                    // The widget swap is driven by the analog level, not the card
                    // (APAnalogInputController.m:583-590).
                    let gainRange = InputChannelLogic.gainRange(for: level) ?? 0...85
                    VStack(spacing: 4) {
                        RotaryKnobView(
                            value: controlStrip.map { stripKnob.binding(.gain, strip: $0) } ?? $channel.gain,
                            range: gainRange,
                            step: 1,
                            label: "Gain",
                            unit: "dB",
                            size: 40,
                            defaultValue: 0,
                            externalReadout: true,  // drawn just below, inside this column
                            onUserChange: controlStrip == nil ? onGainChange : nil,
                            onDragStateChange: { dragChanged($0, field: .gain); onGainDragChange?($0) }
                        )
                        // The Level Trim value belongs to the knob, so it sits
                        // directly beneath it inside the knob's own column —
                        // where Apogee puts it (User's Guide p. 56). It is NOT
                        // in the readout row below the meter: there it would sit
                        // unlabelled next to the meter-level number, and nothing
                        // would say which was which.
                        EditableLevelReadout(
                            value: controlStrip.map { stripKnob.binding(.gain, strip: $0) } ?? Binding(
                                get: { InputChannelLogic.clampGain(channel.gain, level: level) },
                                set: { onGainChange?(InputChannelLogic.clampGain($0, level: level)) }),
                            range: InputChannelLogic.gainRange(for: level) ?? 0...85,
                            step: 1,
                            entry: trimEntry)
                            .maestroHelp("Gain — type the mic pre gain in dB")
                        Spacer(minLength: 0)
                    }
                    .frame(width: 46, height: 200, alignment: .top)
                    .onDisappear { stripKnob.end() }
                    .maestroHelp("Level Trim — adjusts the gain of the mic pre. "
                          + (level == .instrument ? "0–65 dB at Instrument level." : "0–85 dB at Mic level.")
                          + " When the channel is in a Group, the whole group moves with it and existing offsets between members are preserved.")
                    .transition(.opacity)
                } else if showTrims {
                    FaderView(
                        value: trimBinding,
                        range: trimSpec.range,
                        step: trimSpec.step,
                        defaultValue: 0,  // 0.0 dB is the default at every level
                        height: 200,
                        showScale: true,
                        externalReadout: true,
                        onDragStateChange: { dragChanged($0) },
                        thumbHeight: 14,
                        thumbWidth: 18
                    )
                    .onDisappear { stripKnob.end() }
                    .maestroHelp("Trim — precisely trims the A/D conversion level once the reference levels have been chosen.")
                    .symphonyOnly(convertersOnly)
                    .transition(.opacity)
                }

                // A/D converter meter: -48 to 0 dBFS — scale always on left
                if showsSignalMeter {
                    LEDMeterView(
                        read: { (resolvedMeterLevel, resolvedMeterPeakHold) },
                        label: "",
                        height: 200,
                        width: ChannelStripStandard.meterBarWidth,
                        showScale: true,
                        scaleOnLeft: true,
                        rangeDB: 48,
                        showZoneColoring: showZoneColoring,
                        isOver: { appState?.scope(unit).inputIsOver(meterIndex) == true },
                        onClear: controlStrip?.page.clearAction ?? appState.map { state in { state.clearMeters() } }
                    )
                } else {
                    LEDMeterView.emptyScaledLane(height: 200, width: ChannelStripStandard.meterBarWidth)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .offset(x: hasSideControl ? 0 : -8) // center the group visually within the strip
            .inputCaptionAnchor(.levelTrim, enabled: providesCaptionAnchors)
            .animation(.easeInOut(duration: 0.15), value: showTrims)

            // Trim readout + Meter Level readout — a LINE-strip row (User's Guide
            // p. 55, items 6 and 8). A Mic/Instrument strip has neither: its gain
            // number lives under the knob and the original shows no meter-level
            // box beside the mic pre meter (p. 56). The row is still reserved on
            // those strips so Group / Insert / Ø-48-HPF stay on one grid across
            // the whole rack.
            if hasSideControl && !usesGainKnob {
                HStack(spacing: 3) {
                    // The readout and fader use the same edit binding and trim range.
                    EditableLevelReadout(
                        value: trimBinding,
                        range: trimSpec.range,
                        step: trimSpec.step,
                        entry: trimEntry,
                        height: nil)
                        .disabled(convertersOnly)
                        .maestroHelp("Trim — calibration trim, currently \(String(format: "%.1f", channel.trim)) dB. Click to type a value; Tab moves to the next channel.")
                    // Tenths of a dB, as the original: this is the number read
                    // while calibrating a trim against a tone (User's Guide
                    // p. 55 item 8). Both boxes share the row equally and the
                    // digits are monospaced, so the width never changes.
                    if showsSignalMeter {
                        MeterLevelReadout(read: { (resolvedMeterLevel, -60) })
                            .maestroHelp("Meter Level, in dBFS")
                    }
                }
                .offset(x: 0)
                .padding(.top, 4)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.15), value: showTrims)
            } else if rackHasMicPre && showTrims {
                // With trims shown the line strips have a readout row here, so
                // a Mic / Instrument strip reserves it too and every strip's
                // Group / Insert / Ø-48-HPF rows sit at the same height. With
                // trims hidden no strip has the row, and Group follows the
                // meter with the same gap as above it (owner, 2026-12-16: the
                // reserved row left twice the space under the meter). Without
                // an 8MicPre there are no such rows, and the strip ends under
                // its meter, as on the Output page (owner, 2026-11-22).
                Color.clear.frame(height: Self.readoutRowHeight)
            }

            // ---- Group / Insert / preamp buttons ----------------------------
            // Order is Apogee's, from the Mic Pre Module Input Tab (User's Guide
            // p. 56): Level Trim and its meter first, then Group, then Insert
            // (with "In" on the label line and the selection popup beneath it),
            // and the Ø / 48 / high-pass row last.
            //
            // A MicPre strip sits directly beside a plain Line strip, so the
            // rows are RESERVED rather than omitted on channels that have no
            // preamp — the same thing Digital Ref already does. Without that the
            // rack's rows stagger wherever a Mic strip meets a Line strip.
            groupRow
            insertRow
            preampButtonRow

        }
        .frame(width: 112)
        // The same inset on all four sides (owner, 2026-12-17).
        .padding(5)
        .frame(minHeight: rackHeight, maxHeight: rackHeight == nil ? nil : .infinity, alignment: .top)
        .background(
            // Square, except beside a section (`rackCardRounding`); the rack
            // rounds its own outer corners (`channelRack`).
            ChannelRackCardFill()
        )
        .animation(.easeInOut(duration: 0.15), value: showTrims)
    }

    // MARK: - Row grid (Apogee's order, reserved on every strip)

    /// Heights of the rows that are reserved rather than omitted, so a MicPre
    /// strip and the Line strip beside it stay on the same grid.
    private static let readoutRowHeight: CGFloat = 21
    private static let captionRowHeight: CGFloat = 16
    private static let pillRowHeight: CGFloat = 18
    private static let buttonRowHeight: CGFloat = 16

    /// **Group** — caption above, value below, exactly as the manual's strip has
    /// it. Grouped channels move by a shared RELATIVE offset; their existing gain
    /// differences are preserved, and the group drops to Off whenever the analog
    /// level changes.
    /// Evidence: SymphonyIOBoard_MicPre8ch.cpp:186-330, :513-526.
    @ViewBuilder
    private var groupRow: some View {
        if hasGroupControl && (controlStrip == nil || onGroupChange != nil) {
            VStack(spacing: 2) {
                HStack(spacing: 0) {
                    rowCaption("Group")
                    Spacer(minLength: 0)
                }
                .frame(height: Self.captionRowHeight)
                PillMenu(
                    text: InputChannelLogic.groupName(channel.group),
                    highlight: channel.group != InputChannelLogic.groupOff,
                    highlightColor: .teal,
                    toolTip: "Group — chooses a Level Trim group, for controlling the Level Trim of multiple inputs simultaneously. Any level offset that exists before inputs are grouped is preserved after a group is chosen.",
                    options: InputChannelLogic.groupOptions().map { val, name in
                        (name, { onGroupChange?(val) })
                    }
                )
            }
        } else if rackHasMicPre {
            Color.clear.frame(height: Self.captionRowHeight + 2 + Self.pillRowHeight)
        }
    }

    /// **Insert** — the caption line carries the "In" (insert return) button on
    /// its right, with the insert selection popup directly beneath, matching the
    /// manual's strip. "In" only exists once an insert is assigned (legacy binds
    /// its `hidden` to the insert being None) but its slot is still reserved, so
    /// the popup below does not jump.
    /// Evidence: APAnalogInputController.m:244-248, :608-617 for the follow.
    @ViewBuilder
    private var insertRow: some View {
        if hasInsertControls && (controlStrip == nil || onInsertChange != nil) {
            VStack(spacing: 2) {
                HStack(spacing: 3) {
                    rowCaption("Insert")
                    Spacer(minLength: 0)
                    if channel.insert != InputChannelLogic.insertNone && (controlStrip == nil || onInsertReturnChange != nil) {
                        let press = {
                            let next = !channel.insertReturn
                            channel.insertReturn = next
                            onInsertReturnChange?(next)
                        }
                        #if DEBUG
                        let _ = DrawnControls.record?("Insert In", .toggle(press))
                        #endif
                        Button(action: press) {
                            Text("In")
                                .font(.system(size: 7, weight: .bold))
                                .foregroundStyle(channel.insertReturn ? .blue : .secondary)
                                .frame(width: 20, height: 14)
                                .background(channel.insertReturn ? Color.blue.opacity(0.2) : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 2))
                        }
                        .buttonStyle(.plain)
                        .maestroHelp("Insert In — enables the Insert Return. The Insert Send is always active once an insert is selected, so the send can be used as an analog direct out while In is not engaged.")
                    } else {
                        Color.clear.frame(width: 20, height: 14)
                    }
                }
                .frame(height: Self.captionRowHeight)
                DisablablePillMenu(
                    text: InputChannelLogic.insertName(channel.insert, labels: insertLabels),
                    highlight: channel.insert != InputChannelLogic.insertNone,
                    highlightColor: .blue,
                    toolTip: "Insert Select — inserts one of the eight rear-panel send/return pairs into the input signal path. The insert point occurs after the mic pre and high-pass filter and before the A/D conversion stage. Each insert can serve only one channel.",
                    options: insertOptions.map { val, name, enabled in
                        (name, enabled, { onInsertChange?(val) })
                    }
                )
            }
        } else if rackHasMicPre {
            Color.clear.frame(height: Self.captionRowHeight + 2 + Self.pillRowHeight)
        }
    }

    /// **Ø | 48 | high pass** — the manual's bottom button row, in that
    /// left-to-right order. Shown on a MicPre-backed channel set to Mic or
    /// Instrument. Phantom is separately interlocked to Mic: the daemon silently
    /// refuses +48 V at any other level (SymphonyIOBoard_MicPre8ch.cpp:686-696),
    /// so the button is disabled rather than allowed to show a state the hardware
    /// ignores.
    @ViewBuilder
    private var preampButtonRow: some View {
        if hasMicPreControls {
            HStack(spacing: 3) {
                if onPhaseChange != nil {
                    let press = {
                        let next = !channel.phase
                        channel.phase = next
                        onPhaseChange?(next)
                    }
                    #if DEBUG
                    let _ = DrawnControls.record?("Polarity", .toggle(press))
                    #endif
                    Button(action: press) {
                        // The phase symbol, as on the original's button and in the
                        // user guide's "Ø | 48 | high pass" row.
                        Text("Ø")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(channel.phase ? .orange : .secondary)
                            .frame(width: 18, height: Self.buttonRowHeight)
                            .background(channel.phase ? Color.orange.opacity(0.2) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                    .buttonStyle(.plain)
                    .maestroHelp("Polarity (Ø) — inverts the polarity of the input signal.")
                    .accessibilityLabel("Polarity invert")
                }

                if onPhantomChange != nil {
                    let press = {
                        guard phantomEnabled else { return }
                        // From what the button shows: a click on a DAW-lit 48V turns it off.
                        let next = !phantomShownOn
                        channel.phantom = next
                        onPhantomChange?(next)
                    }
                    #if DEBUG
                    let _ = DrawnControls.record?("Phantom", .toggle(press))
                    #endif
                    Button(action: press) {
                        Text("48V")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(phantomShownOn ? .yellow : .secondary)
                            .frame(width: 24, height: Self.buttonRowHeight)
                            .background(phantomShownOn ? Color.yellow.opacity(0.2) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                    .buttonStyle(.plain)
                    .disabled(!phantomEnabled)
                    .opacity(phantomEnabled ? 1 : 0.4)
                    .maestroHelp(phantomEnabled
                          ? "48V — enables 48 volt phantom power on this Analog IN channel. Condenser mics require it."
                          : "48V — Mic level only. The hardware refuses phantom power on a channel set to any other level, so this is unavailable until Analog Ref is Mic.")
                }

                if onHPFChange != nil {
                    let press = {
                        let next = !channel.hpf
                        channel.hpf = next
                        onHPFChange?(next)
                    }
                    #if DEBUG
                    let _ = DrawnControls.record?("High Pass", .toggle(press))
                    #endif
                    Button(action: press) {
                        Text("80Hz")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(channel.hpf ? .green : .secondary)
                            .frame(width: 26, height: Self.buttonRowHeight)
                            .background(channel.hpf ? Color.green.opacity(0.2) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                    .buttonStyle(.plain)
                    // Fixed corner frequency — the firmware never exposes it; the
                    // Symphony I/O user guide specifies 80 Hz.
                    .maestroHelp("High Pass — engages a fixed \(InputChannelLogic.highPassFrequencyHz) Hz high-pass filter on the input.")
                }
            }
            .frame(height: Self.buttonRowHeight)
        } else if rackHasMicPre {
            Color.clear.frame(height: Self.buttonRowHeight)
        }
    }

    /// Display name for the wire-enum analog level.
    private func inputTypeName(_ type: UInt32) -> String {
        AnalogInputLevel(rawValue: type)?.displayName ?? "?"
    }
}

extension InputChannelStripView {
    static func controlOnly(_ strip: ControlOnlyStrip, showTrims: Bool, entry: LevelReadoutEntry<Int>, rackHeight: CGFloat? = nil) -> Self {
        let layout = strip.page.layout
        let preamp = layout?.slot2 == .micPre8 && strip.id < min(8, layout?.slot1.analogInputChannels ?? 0)
        let options = strip[.insert].map { row in
            row.choices.map { (UInt32($0.0), $0.1, !row.unavailable.contains($0.0)) }
        } ?? []
        let label = layout?.coaxNameForAnalogInputStrip(strip.id)
            ?? InputChannelLogic.channelLabel(number: strip.id + 1, level: strip.level)
        return Self(channel: .constant(strip.input), label: label,
                    appState: strip.page.state, unit: strip.page.slot, meterIndex: strip.id,
                    showTrims: showTrims && strip[.trim] != nil,
                    onPhantomChange: strip.action(.phantom, encode: { $0 ? 1 : 0 }),
                    onPhaseChange: strip.action(.phase, encode: { $0 ? 1 : 0 }),
                    onHPFChange: strip.action(.hpf, encode: { $0 ? 1 : 0 }),
                    onSoftLimitChange: strip.action(.softLimit, encode: UInt8.init),
                    onGainChange: strip.action(.gain, encode: { UInt8($0.rounded()) }),
                    onInputTypeChange: strip.action(.level, encode: UInt8.init),
                    onDigitalRefChange: strip.action(.digital, encode: UInt8.init),
                    onTrimChange: strip.trimAction, controlStrip: strip, rackHeight: rackHeight, trimEntry: entry,
                    showZoneColoring: strip.page.state.showMeterZoneColoring, boardType: layout?.cardForAnalogInputStrip(strip.id) ?? .none,
                    channelNumber: strip.id + 1, micPreBacked: preamp, rackHasMicPre: layout?.slot2 == .micPre8,
                    insertOptions: options,
                    onGroupChange: strip.action(.group, encode: UInt8.init),
                    onInsertChange: strip.action(.insert, encode: UInt8.init),
                    onInsertReturnChange: strip.action(.insertReturn, encode: { $0 ? 1 : 0 }))
    }
}
