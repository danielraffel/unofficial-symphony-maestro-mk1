import SwiftUI
import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import MaestroCore
import MaestroDevice

private func monitorRingColor(muted: Bool, dimmed: Bool, summed: Bool) -> Color {
    switch MonitorKnobRing.forState(muted: muted, dimmed: dimmed, summed: summed) {
    case .mute: return RackPalette.mute
    case .dim: return RackPalette.dim
    case .sum: return RackPalette.sum
    case .normal: return RackPalette.knobRing
    }
}


/// Output Controls view — per-channel output strips with analog/digital ref levels,
/// optional trim faders, Speaker/HP inline controls, and DIGITAL section with ADAT meters.
/// Mirrors InputControlsView structure with output-specific adaptations.
///
/// # Parity with the original Maestro's Output tab
///
/// The user guide (July 2018, p. 57) documents eight controls. Seven are here:
/// Show/Hide Trims, Reset Trims, Analog Ref Level, Digital Ref Level, Trim
/// Fader, D/A Meter and S/PDIF Mirrors, all with the option-click and range
/// behaviour Apogee describes.
///
/// The eighth, "Device Icon & ID Button", is implemented on the routing page. Note that the
/// guide's *text* for item 1 is a copy of item 4's ("use this drop down menu to
/// choose the analog level for each D/A conversion channel") — the callout
/// points at the device icon and the ID button in the row header, which is a
/// different control entirely. The ID button toggles
/// `kmAEstroPropertyIdentify` / `SymphonyIOCommands_IdentifyUnit` (`0x33`) to
/// flash the front-panel LEDs (`APAnchorDeviceViewController.m:191-196`).
/// `AudioPropertySelector.identify` ("AEbb") maps to the stateful `0x33` command.
///
/// Evidence: `og_source/maestro2/App/Controllers/Output/`
/// Evidence: `og_source/generic/CoreAudio/mAEstro.h` — output properties
struct OutputControlsView: View {
    let appState: AppState

    var body: some View {
        if appState.controlOnlyPair != nil {
            UnitRackPage(appState: appState, input: false)
        } else if let page = ControlOnlyPage(appState) {
            ControlOnlyRack(page: page, area: .output)
                .id(page.unit.token)
                .navigationTitle("Output")
        } else if appState.showsUnitRack(input: false) {
            UnitRackPage(appState: appState, input: false)
        } else {
            AudioOutputControlsView(appState: appState, unit: appState.activeUnit)
        }
    }
}

struct AudioOutputControlsView: View {
    // A control-only rack embeds just the same monitor section. Its bindings
    // use the read snapshot, never the audio-mode store, overlay or ASP.
    private let controlPage: ControlOnlyPage?
    @State private var controlKnobs = ControlOnlyKnobEdit()
    private let appState: AppState
    /// The Symphony I/O this page shows and sets, fixed for the page's life.
    private let unit: DeviceUnit
    /// Set when it is one unit's part of a page with others (`UnitRackPage`).
    private let section: SymphonyRackSection?
    private var scope: UnitScope { appState.scope(unit) }
    @State private var loadedScope: PreferenceViewScope
    private var converterVolumeKeys: Bool { controlPage == nil && appState.converterVolumeKeys }
    private var canEditPreferences: Bool {
        loadedScope.isWritable && loadedScope == scope.preferenceScope
    }
    /// Edits also wait while hardware writes are suspended (sleep, wake
    /// validation): an edit then would be shown and saved but never sent.
    /// Kept out of `canEditPreferences`, which also gates loading the page.
    private var canEditHardware: Bool { canEditPreferences && !appState.hardwareWritesSuspended }
    // Fixed for this page's lifetime. Queued monitor operations must never
    // follow a later picker selection.
    private let monitorTarget: AppState.UnitWriteTarget
    private let bMonitor: UnitBMonitorState

    @State private var channels: [OutputChannelState]
    @State private var errorMessage: String?
    @State private var showResetAlert: Bool = false
    /// Non-nil while the "reset defaults" confirmation is up; carries the scope.
    @State private var pendingResetScope: SymphonyIOResetScope?
    /// SPDIF Coax 1-2 Mirrors value.
    ///
    /// Legacy's own default is `m_nSPDIFMirrorsID = 2`
    /// (`SymphonyIO_IOBoard.cpp:96`), i.e. wire value 1 — the board's first
    /// output pair. Both slots default the same way; the old `5` on slot 2 was
    /// an 8x8-shaped guess ("Digital 1-2") that names a different pair on every
    /// other card.
    @State private var spdifMirror1: UInt32 = 1
    /// SPDIF Coax 3-4 Mirrors value.
    @State private var spdifMirror2: UInt32 = 1
    /// Measured height of the tallest analog strip — used to match ADAT/DIGITAL heights.
    @State private var analogStripHeight: CGFloat = 0

    // Speaker / HP state — inline in output tab
    @State private var aSpeakerDim: Bool = false
    @State private var aSpeakerMono: Bool = false
    @State private var aSpeakerConfig: UInt32 = 2  // default Stereo (Out 1-2)
    /// Speaker Select mask — bit 0/1/2 = set A/B/C, shown as pills 1/2/3.
    ///
    /// This really is a **bitmask**, not a selected index, so more than one
    /// speaker set can be active at once — which is what makes the guide's
    /// "hold down [command] and select another speaker set button" possible.
    /// `MaestroSpeakerSetAssignmentMask` is A=0x1, B=0x2, C=0x4
    /// (`mAEstro.h:581-587`); `kMaestroProperty_SpeakerSetSelection` ('AELD',
    /// `mAEstro.h:1127`) carries it whole (`SymphonyIO.cpp:3540-3548`); and
    /// `AnalogOutMutedForSpeakerSets` tests one bit per analog output PAIR —
    /// `mask & (0x01 << (channel / 2))` (`SymphonyIO.cpp:7316`) — so any subset
    /// of pairs can be unmuted together. On the wire it is one byte of `0xE9`
    /// (`SymphonyIOCommand.setActiveSpeakerSet`, masked to `& 0x07`).
    ///
    /// Defaults to set A, as the daemon does (`SymphonyIO.cpp:168`).
    @State private var aSpeakerSetMask: UInt32 = SpeakerOutputLogic.defaultSpeakerSetMask
    // HP level/mute synced via AppState (shared with monitor panel)
    @State private var aHp1Dim: Bool = false
    @State private var aHp1Mono: Bool = false
    // Source IDs are output-pair indices 0-15 (see hpSourceOptions), so the first
    // analog pair is 0, not 1. The old default of 1 selected "Line 3-4".
    @State private var aHp1Source: UInt32 = 0
    @State private var aHp2Dim: Bool = false
    @State private var aHp2Mono: Bool = false
    @State private var aHp2Source: UInt32 = 0
    private var hp1Source: UInt32 {
        get {
            if let page = controlPage { return UInt32(page.reading(.headphone1RoutingID) ?? 0) }
            return monitorTarget.unit == .b ? bMonitor.values[.headphone1RoutingID]?.asUInt32 ?? UInt32.max : aHp1Source
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.headphone1RoutingID] = .uint32(newValue) }
            else { aHp1Source = newValue }
        }
    }
    private var hp2Source: UInt32 {
        get {
            if let page = controlPage { return UInt32(page.reading(.headphone2RoutingID) ?? 0) }
            return monitorTarget.unit == .b ? bMonitor.values[.headphone2RoutingID]?.asUInt32 ?? UInt32.max : aHp2Source
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.headphone2RoutingID] = .uint32(newValue) }
            else { aHp2Source = newValue }
        }
    }
    @State private var isMonitorLoading = true
    @State private var scrollPosition: ScrollPosition
    /// The strip whose trim value is being typed into, if any — one at a time.
    @State private var editingTrim: Int?
    /// Keyboard focus among the trim readouts; Tab moves it along the strips.
    @FocusState private var focusedTrim: Int?

    /// What strip `index`'s trim readout needs to take part in Tab order.
    /// Every analog output has a trim, so the readouts are enabled or not
    /// together: shown with Show Trims, and inert on converters.
    private func trimEntry(_ index: Int) -> LevelReadoutEntry<Int> {
        LevelReadoutEntry(id: index, editing: $editingTrim, focus: $focusedTrim) { current, forward in
            let strips = Array(0..<min(channels.count, analogOutputStripCount))
            let enabled = OutputChannelLogic.hasEditableTrimReadout(
                showTrims: showTrims,
                convertersOnly: appState.converterRoutingSurface)
            return LevelEntry.neighbour(of: current, in: strips, forward: forward) { _ in enabled }
        }
    }
    @State private var scrollRestorationPending = true
    @State private var scrollObservationEnabled = false
    @State private var scrollRestorationTarget: CGFloat?
    @State private var scrollRestorationGeneration = 0
    @AppStorage("rememberControlTabScrollPositions") private var rememberControlTabScrollPositions = true

    init(appState: AppState, unit: DeviceUnit = .a, monitorFor page: ControlOnlyPage? = nil,
         section: SymphonyRackSection? = nil) {
        controlPage = page
        self.section = section
        self.appState = appState
        self.unit = unit
        let scope = appState.scope(unit)
        _loadedScope = State(initialValue: scope.preferenceScope)
        monitorTarget = scope.writeTarget
        bMonitor = appState.unitBMonitor
        if page != nil {
            _channels = State(initialValue: [])
            _scrollPosition = State(initialValue: ScrollPosition(x: 0))
            return
        }
        let count = max(scope.cardLayout.analogOutputStripCount, 1)
        let restored: [OutputChannelState]? = scope.channelStore.load(ChannelStateStore.outputKey)
        if let restored, !restored.isEmpty {
            _channels = State(initialValue: restored.count >= count
                              ? Array(restored.prefix(count))
                              : restored + (restored.count..<count).map { _ in OutputChannelState() })
        } else {
            _channels = State(initialValue: (0..<count).map { _ in OutputChannelState() })
        }
        let offset = ControlTabScrollPreferences.remembers
            ? appState.controlTabScrollOffset(for: .output) : 0
        _scrollPosition = State(initialValue: ScrollPosition(x: offset))
    }

    /// Speaker output **mode** — not a source selector. The IDs are
    /// non-contiguous (0, 2, 6, 8, 9, 10 — `SymphonyIOVendorSpecific.h:967-975`,
    /// cross-checked against `eMainOutControls`, `mAEstro.h:540-546`), so this
    /// list always carries the ID beside the name and never a row index.
    ///
    /// Mode `0` is `eSymphonyIOSpeakerOutputMode_Off`, but Apogee's UI calls it
    /// **"Line"** (`SymphonyIO.cpp:3502`) — it disables the speaker knob and,
    /// in the original, changed the keyboard volume's Audio Output to
    /// Headphone 1 (`SymphonyIO.cpp:6142-6168`), which is what the guide
    /// describes under Line. Maestro does the same
    /// (`AppState.speakerModeChangedByUser`). Calling the mode
    /// "Off" made it look like a mute.
    ///
    /// Analog Out Format — the speaker modes this unit can actually drive, in
    /// Apogee's own order and under Apogee's own names.
    ///
    /// The rule and the names both come from the daemon rather than from the
    /// user guide's prose: see `SpeakerOutputLogic.availableModes`. Two things
    /// the old local version got wrong and the daemon rule fixes — it counted
    /// only module 1's outputs (the daemon counts the device's), and it offered
    /// "2 Speaker Sets" at four analog outputs, a tier the daemon does not have.
    private var speakerConfigLabels: [(UInt32, String)] {
        SpeakerOutputLogic.availableModes(
            analogOutputChannels: analogOutputStripCount,
            module1IsTwoBySix: layout.isKnown && layout.slot1 == .twoBySix
        ).map { ($0, SpeakerOutputLogic.name($0)) }
    }

    /// Whether the speaker level knob, Mute and Dim are live. Line mode turns
    /// outputs 1/2 into plain line outputs and takes the monitor functions with
    /// it (`SymphonyIO.cpp:7327-7333`; User's Guide p. 60).
    private var speakerControlsEnabled: Bool {
        if let controlPage { return controlPage.speakerControlsEnabled }
        if converterVolumeKeys {
            // Volume Keys › Audio Output on None: the mixer level stays at
            // 0 dB and there is nothing to turn.
            return !(appState.keyboardVolumeOutputAvailable && appState.keyboardVolumeOutput(for: .a) == .none)
        }
        return SpeakerOutputLogic.speakerControlsEnabled(
            mode: speakerConfig, analogOutputChannels: analogOutputStripCount)
    }

    /// Dimmed only once the cards are known: before that the speaker
    /// controls would dim and come back at every launch.
    private var speakerDimmed: Bool { !speakerControlsEnabled && (controlPage != nil || layout.isKnown) }

    /// Sum to Mono is also dead in 5.1 and 7.1 (`SymphonyIO.cpp:7335-7344`).
    private var speakerSumEnabled: Bool {
        SpeakerOutputLogic.sumToMonoEnabled(
            mode: speakerConfig, analogOutputChannels: analogOutputStripCount)
    }

    /// The installed cards' layout — every count on this page comes from here.
    private var layout: CardLayout {
        if let controlPage { return controlPage.layout ?? CardLayout(slot1: .none, slot2: .none) }
        return scope.cardLayout
    }

    /// Headphone Output Source options, as **source IDs 0-15**.
    ///
    /// These are NOT the `kmAEstroHeadPhoneAssign*` constants from
    /// `mAEstro.h:437-448` — that is the Ensemble-family encoding, and the values
    /// above 15 that we used to offer (17, 23, 25 … 37) cannot even survive the
    /// `0x54` register, whose nibbles are 4 bits wide. "Optical 7-8" (17) was
    /// masked to 1, i.e. silently re-selected "Line 1-2".
    ///
    /// The Symphony MKI daemon builds its own list instead:
    /// `m_aHPSourceIDs[i] = boardIdx * 8 + startChannel/2 + i`
    /// (`SymphonyIO_Stream.cpp:264-276`), so board 0's output pairs are 0-7 and
    /// board 1's are 8-15, analog pairs before digital within each board. Names
    /// come from the stream that owns the ID — "Line N-M"
    /// (`SymphonyIO_Stream.cpp:485-495`) or "Optical N-M"
    /// (`OpticalOut_SymphonyIO_Stream.cpp:132-148`), numbered continuously across
    /// boards per plug type.
    private var hpSourceOptions: [(UInt32, String)] {
        layout.headphoneSources.map { ($0.id, $0.name) }
    }

    /// SPDIF Coax Mirrors — the output pairs each slot's module can mirror onto
    /// its coax output.
    ///
    /// `SymphonyIOBoardSPDIFCoaxReplace` (`SymphonyIOVendorSpecific.h:937-948`,
    /// shared by the `0x36` mirror command at `:204-216`) is eight pair indices
    /// within that board's own 16-channel slice plus `Off`; the `Analog…` /
    /// `Digital…` names are the 8x8 card's split, which is why the header itself
    /// notes they "dont make sense for certain boards". The old slot-2 list was
    /// both fixed to "Optical" labels and ran to ID 12, four values past the end
    /// of the enum.
    ///
    /// `Off` is filtered out: the coax output is always tapped from *some* pair
    /// (User's Guide p. 76), and legacy's mirror list is the replace list minus
    /// its Off entry — `SymphonyIO_IOBoard.cpp:1212-1214`, "doesn't includes OFF
    /// option". See `OutputChannelLogic.mirrorOptions`.
    private var spdifMirror1Options: [CardLayout.SPDIFOption] {
        OutputChannelLogic.mirrorOptions(layout.spdifOptions(slot: 0, isInput: false))
    }

    private var spdifMirror2Options: [CardLayout.SPDIFOption] {
        OutputChannelLogic.mirrorOptions(layout.spdifOptions(slot: 1, isInput: false))
    }

    /// Converters on this page when no Symphony I/O is connected.
    private var converterCount: Int { layout.converterLayout?.channelRanges(input: false).count ?? 0 }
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
        let ids = (layout.converterLayout?.channelRanges(input: false) ?? []).map(\.foldID)
        return ids.map { appState.converterDisplay.isFolded($0, page: ids) }
    }

    private func converterFold(_ range: ConverterSystem.UnitChannelRange, page: [String]) -> ConverterFold? {
        let state = appState, scope = scope, strips = (range.first - 1)...(range.last - 1)
        return ConverterFold(id: range.foldID, page: page, display: state.converterDisplay,
                             levels: strips.map { strip in
                                 { (Self.meterLevel(scope.outputMeterLevels, strip), -60) }
                             },
                             isOver: { strips.contains { scope.outputIsOver($0) } },
                             onClear: state.clearMeters, showZoneColoring: state.showMeterZoneColoring,
                             isStacked: isStacked)
    }

    /// Converters have no trims, whatever was last chosen for a Symphony I/O.
    private var showTrims: Bool { scope.showOutputTrims && !appState.converterRoutingSurface }

    /// Number of analog output strips to show — based on detected board types,
    /// falls back to USB channel count when boards aren't detected yet.
    ///
    /// `analogOutputPairsPerBoard` is the XLink bus slice, not the converter
    /// count: it reports 8 pairs for an 8MicPre (which has no converters) and so
    /// drew 32 output strips on a 16x16 + 8MicPre, and 16 analog output strips on
    /// an A16 IP + 8MicPre — a pair of cards with zero analog outputs between
    /// them. That is the legacy `SymphonyIO.cpp:975-978` bug this project is
    /// explicitly not copying (`Docs/issue-1-research.md`).
    private var analogOutputStripCount: Int { layout.analogOutputStripCount }

    /// Board-aware channel labels for analog output strips.
    private var outputChannelLabels: [String] {
        let count = analogOutputStripCount
        guard count > 0 else { return [] }
        // Converters: the unit channel this host output plays to, "C Line 1".
        // Asked for once: every call works out the names of the whole system.
        let converters = layout.converterLayout?.hostChannelNames(input: false) ?? []
        return (0..<count).map { $0 < converters.count ? converters[$0] : "Line \($0 + 1)" }
    }

    /// Board-aware digital output stereo pairs (AES / ADAT meter strips).
    private var digitalOutputPairs: [CardLayout.DigitalPair] { layout.digitalOutputPairs }

    /// Whether to draw the DIGITAL column at all. Every module carries S/PDIF
    /// coax (user guide pp. 10-12), so the column — and the S/PDIF Mirrors popups
    /// in it — is not gated on the card having ADAT/AES pairs. A 16x16 has none.
    private var hasDigitalIO: Bool { layout.showsDigitalSection(isInput: false) }

    var body: some View {
        if controlPage != nil { outputMonitorSection }
        else if let section { sectionBody(section) }
        else { audioPage }
    }

    /// In a section, a DIGITAL or monitor panel with no analog strips before it
    /// comes right after the unit's own panel, which leaves the gap.
    private var followsUnitPanel: Bool { section != nil && min(channels.count, analogOutputStripCount) == 0 }

    /// The unit's folded meters: its analog channels, then its digital ones.
    private func unitFold(_ section: SymphonyRackSection) -> ConverterFold? {
        let state = appState, scope = scope
        let strips = min(channels.count, analogOutputStripCount), pairs = digitalOutputPairs.map(\.meterIndex)
        let analog: [LevelReading] = (0..<strips).map { strip in { (Self.meterLevel(scope.outputMeterLevels, strip), -60) } }
        let digital: [LevelReading] = pairs.flatMap { pair -> [LevelReading] in
            [{ (Self.meterLevel(scope.digitalOutputMeterLevels, pair), -60) },
             { (Self.meterLevel(scope.digitalOutputMeterLevels, pair, offset: 1), -60) }]
        }
        return ConverterFold(
            id: AppState.foldID(unit), page: section.foldIDs, display: state.converterDisplay,
            levels: analog + digital,
            isOver: {
                (0..<strips).contains { scope.outputIsOver($0) }
                    || pairs.contains { scope.outputIsOver($0, digital: true) || scope.outputIsOver($0, digital: true, offset: 1) }
            },
            onClear: state.clearMeters, showZoneColoring: state.showMeterZoneColoring,
            isStacked: section.isStacked, noun: "unit")
    }

    /// This unit's row, or its part of one long row, on a page with others.
    private func sectionBody(_ section: SymphonyRackSection) -> some View {
        let fold = unitFold(section)
        return updates(resetAlerts(HStack(alignment: .top, spacing: 0) {
            SymphonyUnitPanel(appState: appState, unit: unit, input: false, section: section,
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
        // Analog output strips
        // Once for the page, not once a strip.
        let labels = outputChannelLabels
        let ranges = layout.converterLayout?.channelRanges(input: false) ?? []
        let unitRanges = Dictionary(ranges.map { ($0.first, $0) }, uniquingKeysWith: { first, _ in first })
        let foldIDs = ranges.map(\.foldID)
        let folds = converterFolds
        let foldedEnds = Set(zip(ranges, folds).filter(\.1).map(\.0.last))
        AnalogChannelStrips(indices: (0..<min(channels.count, analogOutputStripCount)).map { TrimStripID(strip: $0, unit: unit) },
                            sectionFollows: true,
                            // After the unit's panel, or a converter's.
                            startsSection: { unitRanges[$0.strip + 1] != nil || (section != nil && $0.strip == 0) },
                            isFolded: { item in
                                unitRanges[item.strip + 1].map {
                                    appState.converterDisplay.isFolded($0.foldID, page: foldIDs)
                                } ?? false
                            },
                            isStacked: isStacked,
                            openingOffset: section?.openingOffset ?? (rememberControlTabScrollPositions
                                ? appState.controlTabScrollOffset(for: .output) : 0),
                            deferAbove: section == nil ? StripBuildOrder.deferAbove : 0,
                            stripHeight: analogStripHeight > 0 ? analogStripHeight : nil) { item in
            if let range = unitRanges[item.strip + 1] {
                ConverterUnitLabelColumn(range: range, input: false,
                                         matchHeight: sectionHeight,
                                         // A folded one before it already leaves the gap.
                                         isFirst: isStacked || item.strip == 0 || foldedEnds.contains(range.first - 1),
                                         fold: converterFold(range, page: foldIDs))
            }
        } strip: { item in
            let i = item.strip
            OutputChannelStripView(
                channel: $channels[i],
                label: i < labels.count ? labels[i] : "Out \(i + 1)",
                appState: appState,
                unit: unit,
                meterIndex: i,
                showTrims: showTrims,
                onAnalogRefChange: { level in
                    applyAnalogRefChange(i, level: level)
                },
                onDigitalRefChange: { level in
                    applyDigitalRefChange(i, level: level)
                },
                onTrimChange: { _ in
                    saveChannelStates()
                    Task { await writeOutputProperty(i, .analogIOType,
                        value: .uint32(outputAnalogIOTypeWithTrim(i))) }
                },
                trimEntry: trimEntry(i),
                showZoneColoring: appState.showMeterZoneColoring
            )
            .background(GeometryReader { geo in
                Color.clear.preference(key: AnalogStripHeightKey.self, value: geo.size.height)
            })
            .id(TrimStripID(strip: i, unit: unit))
        }

        // Speaker / HP section — inline after analog strips, no header
        // Gate on !channels.isEmpty so monitor+digital don't flash before analog strips render.
        // No divider at a section boundary: none after the last
        // analog strip, none before the first digital pair
        // (owner, 2026-12-16, to try). Dividers stay between like
        // columns, and between the monitor and DIGITAL columns.
        // The monitor and DIGITAL columns share one outline, with
        // the usual divider between them (owner, 2026-12-17).
        if !channels.isEmpty {
            let digital = DigitalCoaxColumn(isInput: false, width: isStacked ? ChannelStripStandard.width : nil) {
                if layout.hasSPDIF(slot: 0) { spdifMirror1Dropdown }
                if layout.hasSPDIF(slot: 1) { spdifMirror2Dropdown }
            }
            if isStacked {
                // On the rows' grid: the converters' left column,
                // then the first strip (owner, 2026-12-22).
                HStack(alignment: .top, spacing: 0) {
                    outputMonitorSection.rackSectionOutline(leadingGap: false)
                    if hasDigitalIO { digital.rackSectionOutline(leadingGap: false) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .pinnedToPageEdge(true)
            } else {
                HStack(alignment: .top, spacing: 0) {
                    outputMonitorSection
                    if hasDigitalIO {
                        RackDivider(color: RackPalette.panelDivider)
                        digital.frame(height: sectionHeight, alignment: .top)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .rackSectionOutline(leadingGap: folds.last != true && !followsUnitPanel)
            }
        }

        // DIGITAL section — ADAT output pair meters
        if hasDigitalIO && !channels.isEmpty {

            // Digital output pair meters in board order. Each has
            // its divider before it, so a rack with no pairs does
            // not end in a line.
            let digOutPairs = digitalOutputPairs
            ForEach(Array(digOutPairs.enumerated()), id: \.offset) { index, digPair in
                if index > 0 { RackDivider() }
                ADATStereoPairView(
                    label: digPair.label,
                    left: { (Self.meterLevel(scope.digitalOutputMeterLevels, digPair.meterIndex),
                             Self.meterLevel(scope.digitalOutputPeakHold, digPair.meterIndex)) },
                    right: { (Self.meterLevel(scope.digitalOutputMeterLevels, digPair.meterIndex, offset: 1),
                              Self.meterLevel(scope.digitalOutputPeakHold, digPair.meterIndex, offset: 1)) },
                    matchHeight: sectionHeight,
                    alignOutputMeter: true,
                    showZoneColoring: appState.showMeterZoneColoring,
                    leftOver: { scope.outputIsOver(digPair.meterIndex, digital: true) },
                    rightOver: { scope.outputIsOver(digPair.meterIndex, digital: true, offset: 1) },
                    onClear: appState.clearMeters
                )
                .rackCardRounding(leading: index == 0,
                                  trailing: index == digOutPairs.count - 1 && section != nil)
            }
        }
    }

    private var onUnit: String { section?.namesUnit == true ? " on \(unit.name)" : "" }

    private func resetAlerts(_ content: some View) -> some View {
        content
            .alert("Reset All Output Trims\(onUnit)?", isPresented: $showResetAlert) {
                Button("Cancel", role: .cancel) { }
                Button("Reset All Trims", role: .destructive) {
                    // Only the strips that were not already at 0.0 need a write;
                    // the trim rides in byte[1] of the packed analog-IO-type
                    // command, so the reset re-sends that command.
                    let touched = OutputChannelLogic.resetTrims(&channels)
                    saveChannelStates()
                    for i in touched {
                        Task { await writeOutputProperty(i, .analogIOType,
                            value: .uint32(outputAnalogIOTypeWithTrim(i))) }
                    }
                }
            } message: {
                Text("All output trim values will be reset to 0.0 dB.")
            }
            .alert("Reset monitor settings\(onUnit)?",
                   isPresented: Binding(get: { pendingResetScope != nil },
                                        set: { if !$0 { pendingResetScope = nil } })) {
                Button("Cancel", role: .cancel) { pendingResetScope = nil }
                Button("Reset", role: .destructive) {
                    let scope = pendingResetScope ?? .allButCalibration
                    pendingResetScope = nil
                    Task { await resetMonitorDefaults(scope: scope) }
                }
            } message: {
                Text(resetMonitorMessage)
            }
    }

    /// Reads and reloads that follow the unit, on the page or in a section.
    private func updates(_ content: some View) -> some View {
        content
        .task(id: appState.viewReloadToken) {
            initializeOutputChannels()
            await loadSettings()
            restoreSessionScrollPosition()
        }
        // Board detection is async and lands AFTER the first `.task` — without
        // this the strip array keeps whatever count the pre-detection layout had.
        .onChange(of: appState.cardLayoutToken) { _, _ in
            scrollRestorationPending = true
            initializeOutputChannels()
            restoreSessionScrollPosition()
        }
    }

    /// Two units' reads take turns (`SerialLoads`). Unit A's wait for the
    /// hardware is not part of its turn, so unit B's do not wait for it.
    private func loadSettings() async {
        guard let section else {
            await loadSPDIFMirrors()
            return await loadMonitorState()
        }
        await section.loads.run { await loadSPDIFMirrors() }
        if unit == .a, !(await hardwareIsReady()) { isMonitorLoading = false; return }
        await section.loads.run { await loadMonitorState() }
    }

    private var audioPage: some View {
        updates(resetAlerts(VStack(spacing: 0) {
            // Toolbar row — Show/Hide Trims, Reset Trims
            HStack {
                // Both trim buttons are hidden only when no channel carries a
                // trim at all (a card pair with zero analog outputs, e.g. an
                // A16 IP). Legacy does exactly this — hides, never disables:
                // `APAnalogOutputSidebarViewController.m:86-88`.
                if analogOutputStripCount > 0 {
                    Button { scope.showOutputTrims.toggle() } label: {
                        TrimsToggleLabel(shown: scope.showOutputTrims)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .maestroHelp("Show or hide the Trim faders on every analog output strip.")
                    .symphonyOnly(appState.converterRoutingSurface)

                    // NOT gated on the faders being visible — legacy's Reset
                    // Trims works either way (`:120-129`).
                    Button("Reset Trims") {
                        showResetAlert = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .maestroHelp("Reset Trims — sets every analog output trim to 0.0 dB "
                          + "and changes nothing else.")
                    .symphonyOnly(appState.converterRoutingSurface)
                }

                // Two scopes, matching SymphonyIOResetRequestType. The default
                // offered first preserves trims — they are calibration data.
                Menu {
                    Button("Reset Monitor Settings (keep trims)") {
                        pendingResetScope = .allButCalibration
                    }
                    Button("Reset Monitor Settings and Trims", role: .destructive) {
                        pendingResetScope = .all
                    }
                } label: {
                    BorderedDropdownLabel(title: "Reset Defaults")
                }
                .borderedDropdownMenuStyle()
                .maestroHelp("Restore speaker/headphone levels, mute, dim, sum and speaker mode "
                      + "to the factory defaults. Headphone sources and outputs freed from speaker sets "
                      + "also return to their defaults.")
                // Unit B reset/replay is a separate plan item.
                .disabled(unit == .b)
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

            ScrollViewReader { scrollProxy in
            ScrollView(isStacked ? [.horizontal, .vertical] : .horizontal) {
                let rack = isStacked
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: ChannelRackStyle.sectionGap))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
                rack {
                    rackColumns
                }
                .fixedSize(horizontal: false, vertical: true) // dividers match strip height, not page height
                .channelRack(isStacked: isStacked)
                .frame(maxHeight: .infinity, alignment: .top) // fill page, content at top, scrollbar at bottom
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .onPreferenceChange(AnalogStripHeightKey.self) { analogStripHeight = $0 }
                .background {
                    ControlTabScrollObserver(
                        tab: "Output",
                        restorationOffset: appState.controlTabScrollOffset(for: .output)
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
                        appState.setControlTabScrollOffset(offset, for: .output)
                    } onDetachOffset: { offset in
                        guard rememberControlTabScrollPositions else { return }
                        appState.setControlTabScrollOffset(offset, for: .output)
                    }
                }
            }
            .defaultScrollAnchor(.topLeading)
            .scrollPosition($scrollPosition)
            .onChange(of: rememberControlTabScrollPositions) { _, enabled in
                if !enabled {
                    scrollRestorationTarget = nil
                    scrollPosition.scrollTo(x: 0)
                    appState.setControlTabScrollOffset(0, for: .output)
                }
            }
            // Tab can move editing to a strip that is scrolled out of view;
            // bring it in by the smallest amount (no move when already visible).
            .onChange(of: editingTrim) { _, strip in
                if let strip { scrollProxy.scrollTo(TrimStripID(strip: strip, unit: unit)) }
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
        .navigationTitle("Output")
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
            guard area != .output else { return }
            scrollRestorationGeneration += 1
            scrollObservationEnabled = false
            scrollRestorationPending = true
        }))
    }

    private var resetMonitorMessage: String {
        if pendingResetScope == .all {
            return "Speaker and headphone levels return to -20 dB; mute, dim and sum turn off; speaker mode returns to Stereo; headphone sources return to Line 1-2; outputs freed from speaker sets return to their default routes; all output trims return to 0.0 dB."
        }
        return "Speaker and headphone levels return to -20 dB; mute, dim and sum turn off; speaker mode returns to Stereo; headphone sources return to Line 1-2; outputs freed from speaker sets return to their default routes. Trims are not changed."
    }

    /// Reapply the session offset after asynchronous channel and monitor state
    /// loading has established the scroll content width.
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
        scrollRestorationTarget = appState.controlTabScrollOffset(for: .output) > 0
            ? appState.controlTabScrollOffset(for: .output) : nil
        scrollRestorationPending = false
        scrollObservationEnabled = true
    }

    private var speakerDim: Bool {
        get {
            if let page = controlPage { return page.reading(.outputDim) == 1 }
            return monitorTarget.unit == .b ? bMonitor.values[.outputDim]?.asBool ?? false : aSpeakerDim
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.outputDim] = .bool(newValue) }
            else { aSpeakerDim = newValue }
        }
    }
    private var speakerDimBinding: Binding<Bool> {
        Binding(get: { speakerDim }, set: { speakerDim = $0 })
    }

    private var speakerMono: Bool {
        get {
            if let page = controlPage { return page.reading(.outputSumToMono) == 1 }
            return monitorTarget.unit == .b ? bMonitor.values[.outputSumToMono]?.asBool ?? false : aSpeakerMono
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.outputSumToMono] = .bool(newValue) }
            else { aSpeakerMono = newValue }
        }
    }
    private var speakerMonoBinding: Binding<Bool> {
        Binding(get: { speakerMono }, set: { speakerMono = $0 })
    }

    private var speakerConfig: UInt32 {
        get {
            if let page = controlPage { return UInt32(page.reading(.speakerOutputMode) ?? 0) }
            return monitorTarget.unit == .b ? bMonitor.values[.speakerOutputMode]?.asUInt32 ?? 2 : aSpeakerConfig
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.speakerOutputMode] = .uint32(newValue) }
            else { aSpeakerConfig = newValue }
        }
    }


    private var speakerSetMask: UInt32 {
        get {
            if let page = controlPage { return UInt32(page.reading(.activeSpeakerSet) ?? 0) }
            return monitorTarget.unit == .b ? bMonitor.values[.activeSpeakerSet]?.asUInt32 ?? 1 : aSpeakerSetMask
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.activeSpeakerSet] = .uint32(newValue) }
            else { aSpeakerSetMask = newValue }
        }
    }


    private var hp1Dim: Bool {
        get {
            if let page = controlPage { return page.reading(.headphone1Dim) == 1 }
            return monitorTarget.unit == .b ? bMonitor.values[.headphone1Dim]?.asBool ?? false : aHp1Dim
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.headphone1Dim] = .bool(newValue) }
            else { aHp1Dim = newValue }
        }
    }
    private var hp1DimBinding: Binding<Bool> {
        Binding(get: { hp1Dim }, set: { hp1Dim = $0 })
    }

    private var hp1Mono: Bool {
        get {
            if let page = controlPage { return page.reading(.headphone1SumToMono) == 1 }
            return monitorTarget.unit == .b ? bMonitor.values[.headphone1SumToMono]?.asBool ?? false : aHp1Mono
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.headphone1SumToMono] = .bool(newValue) }
            else { aHp1Mono = newValue }
        }
    }
    private var hp1MonoBinding: Binding<Bool> {
        Binding(get: { hp1Mono }, set: { hp1Mono = $0 })
    }

    private var hp2Dim: Bool {
        get {
            if let page = controlPage { return page.reading(.headphone2Dim) == 1 }
            return monitorTarget.unit == .b ? bMonitor.values[.headphone2Dim]?.asBool ?? false : aHp2Dim
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.headphone2Dim] = .bool(newValue) }
            else { aHp2Dim = newValue }
        }
    }
    private var hp2DimBinding: Binding<Bool> {
        Binding(get: { hp2Dim }, set: { hp2Dim = $0 })
    }

    private var hp2Mono: Bool {
        get {
            if let page = controlPage { return page.reading(.headphone2SumToMono) == 1 }
            return monitorTarget.unit == .b ? bMonitor.values[.headphone2SumToMono]?.asBool ?? false : aHp2Mono
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.headphone2SumToMono] = .bool(newValue) }
            else { aHp2Mono = newValue }
        }
    }
    private var hp2MonoBinding: Binding<Bool> {
        Binding(get: { hp2Mono }, set: { hp2Mono = $0 })
    }

    private var speakerLevel: Double {
        get {
            return monitorTarget.unit == .b ? -Double(bMonitor.values[.outputLevel]?.asUInt32 ?? 64) : appState.speakerLevel
        }
        nonmutating set {
            if monitorTarget.unit == .b { bMonitor.values[.outputLevel] = .uint32(UInt32(max(0, -newValue))) }
            else { appState.speakerLevel = newValue }
        }
    }
    private var speakerLevelBinding: Binding<Double> {
        if let page = controlPage { return controlKnobs.binding(.outputLevel, page: page) }
        return Binding(get: { speakerLevel }, set: { speakerLevel = $0 })
    }

    private var speakerMuted: Bool {
        get {
            if let page = controlPage { return page.monitorMuted(.outputMute, level: .outputLevel) }
            return monitorTarget.unit == .b ? bMonitor.values[.outputMute]?.asBool ?? false : appState.speakerMuted
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.outputMute] = .bool(newValue) }
            else { appState.speakerMuted = newValue }
        }
    }
    private var speakerMutedBinding: Binding<Bool> {
        Binding(get: { speakerMuted }, set: { speakerMuted = $0 })
    }

    private var hp1Level: Double {
        get {
            return monitorTarget.unit == .b ? -Double(bMonitor.values[.headphone1Level]?.asUInt32 ?? 64) : appState.hp1Level
        }
        nonmutating set {
            if monitorTarget.unit == .b { bMonitor.values[.headphone1Level] = .uint32(UInt32(max(0, -newValue))) }
            else { appState.hp1Level = newValue }
        }
    }
    private var hp1LevelBinding: Binding<Double> {
        if let page = controlPage { return controlKnobs.binding(.headphone1Level, page: page) }
        return Binding(get: { hp1Level }, set: { hp1Level = $0 })
    }

    private var hp1Muted: Bool {
        get {
            if let page = controlPage { return page.monitorMuted(.headphone1Mute, level: .headphone1Level) }
            return monitorTarget.unit == .b ? bMonitor.values[.headphone1Mute]?.asBool ?? false : appState.hp1Muted
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.headphone1Mute] = .bool(newValue) }
            else { appState.hp1Muted = newValue }
        }
    }
    private var hp1MutedBinding: Binding<Bool> {
        Binding(get: { hp1Muted }, set: { hp1Muted = $0 })
    }

    private var hp2Level: Double {
        get {
            return monitorTarget.unit == .b ? -Double(bMonitor.values[.headphone2Level]?.asUInt32 ?? 64) : appState.hp2Level
        }
        nonmutating set {
            if monitorTarget.unit == .b { bMonitor.values[.headphone2Level] = .uint32(UInt32(max(0, -newValue))) }
            else { appState.hp2Level = newValue }
        }
    }
    private var hp2LevelBinding: Binding<Double> {
        if let page = controlPage { return controlKnobs.binding(.headphone2Level, page: page) }
        return Binding(get: { hp2Level }, set: { hp2Level = $0 })
    }

    private var hp2Muted: Bool {
        get {
            if let page = controlPage { return page.monitorMuted(.headphone2Mute, level: .headphone2Level) }
            return monitorTarget.unit == .b ? bMonitor.values[.headphone2Mute]?.asBool ?? false : appState.hp2Muted
        }
        nonmutating set {
            guard controlPage == nil else { return }
            if monitorTarget.unit == .b { bMonitor.values[.headphone2Mute] = .bool(newValue) }
            else { appState.hp2Muted = newValue }
        }
    }
    private var hp2MutedBinding: Binding<Bool> {
        Binding(get: { hp2Muted }, set: { hp2Muted = $0 })
    }

    private var speakerOutputMode: UInt32 {
        get { monitorTarget.unit == .b ? bMonitor.values[.speakerOutputMode]?.asUInt32 ?? 2 : appState.speakerOutputMode }
        nonmutating set {
            if monitorTarget.unit == .b { bMonitor.values[.speakerOutputMode] = .uint32(newValue) }
            else { appState.speakerOutputMode = newValue }
        }
    }


    private func monitorUnknown(_ selector: AudioPropertySelector) -> Bool {
        if let controlPage { return controlPage.reading(selector) == nil }
        return monitorTarget.unit == .b && bMonitor.values[selector] == nil
    }

    private func controlDrag(_ selector: AudioPropertySelector, dragging: Bool) {
        guard let page = controlPage else { return }
        if dragging { controlKnobs.begin(selector, page: page) }
        else { controlKnobs.end() }
    }

    // MARK: - Speaker / HP Inline Section

    @ViewBuilder
    private var outputMonitorSection: some View {
        VStack(spacing: 6) {
            if controlPage == nil || analogOutputStripCount > 0 {
                speakerMonitorSection
                RackDivider(color: RackPalette.panelDivider).symphonyOnly(converterVolumeKeys)
            }

            // Headphone 1 section — level/mute via AppState for monitor panel sync
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    RotaryKnobView(
                        value: hp1LevelBinding,
                        range: -64...0,
                        step: 1,
                        label: "Headphone 1",
                        unit: "dB",
                        size: 32,
                        defaultValue: nil,
                        arcColor: monitorRingColor(muted: hp1Muted, dimmed: hp1Dim, summed: hp1Mono),
                        leadingLabel: true,
                        onUserChange: { level in
                            guard controlPage == nil, !isMonitorLoading else { return }
                            appState.showLevelOverlay(source: .headphone1, level: level, muted: hp1Muted)
                            Task { await writeMonitorProperty(.headphone1Level, value: .uint32(UInt32(max(0, -level)))) }
                            if monitorTarget.unit == .a { appState.writeASPVolume(level, output: .headphone1) }
                        },
                        onDragStateChange: { dragging in controlDrag(.headphone1Level, dragging: dragging) }
                    )
                    .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.headphone1Level)))
                    .maestroHelp("Headphone Level — controls the output level of Headphone 1. "
                          + "Drag to adjust, or double-click the knob or its value to type a level.")

                    outputToggle("M", isOn: hp1MutedBinding, tint: RackPalette.mute,
                                 tooltip: "Mute — silences Headphone 1.") {
                        if controlPage == nil { appState.showLevelOverlay(source: .headphone1, level: hp1Level, muted: hp1Muted) }
                        applyMonitorToggle(.mute, clicked: .headphone1, value: hp1Muted)
                    }
                    .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.headphone1Mute)))
                    outputToggle("D", isOn: hp1DimBinding, tint: RackPalette.dim,
                                 tooltip: Self.dimTooltip("Headphone 1")) {
                        applyMonitorToggle(.dim, clicked: .headphone1, value: hp1Dim)
                    }
                    .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.headphone1Dim)))
                    outputToggle("Σ", isOn: hp1MonoBinding, tint: RackPalette.sum,
                                 tooltip: Self.sumTooltip("Headphone 1")) {
                        applyMonitorToggle(.sum, clicked: .headphone1, value: hp1Mono)
                    }
                    .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.headphone1SumToMono)))
                }

                if controlPage == nil || controlPage?.settings[.headphone(1)] != nil {
                    // HP 1 routing dropdown below knob
                    PillMenu(
                        text: controlPage?.settings[.headphone(1)]?.displayed ?? hpSourceOptions.first(where: { $0.0 == hp1Source })?.1 ?? (monitorTarget.unit == .b ? "Unknown" : "Line 1-2"),
                        fontSize: 8,
                        pillHeight: 18,
                        toolTip: "Headphone 1 Routing — selects the software outputs routed to "
                               + "Headphone Out 1.",
                        options: hpSourceOptions.map { val, name in
                            (name, {
                                if let page = controlPage { page.editMonitor(.headphone1RoutingID, value: UInt8(val)); return }
                                if monitorTarget.unit == .a { hp1Source = val }
                                Task { await selectHeadphoneSource(.headphone1, sourceID: val) }
                            })
                        }
                    )
                    .frame(maxWidth: .infinity)
                    .disabled(controlPage == nil && monitorTarget.unit == .b && isMonitorLoading)
                }
            }
            .symphonyOnly(converterVolumeKeys)

            RackDivider(color: RackPalette.panelDivider).symphonyOnly(converterVolumeKeys)

            // Headphone 2 section — level/mute via AppState for monitor panel sync
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    RotaryKnobView(
                        value: hp2LevelBinding,
                        range: -64...0,
                        step: 1,
                        label: "Headphone 2",
                        unit: "dB",
                        size: 32,
                        defaultValue: nil,
                        arcColor: monitorRingColor(muted: hp2Muted, dimmed: hp2Dim, summed: hp2Mono),
                        leadingLabel: true,
                        onUserChange: { level in
                            guard controlPage == nil, !isMonitorLoading else { return }
                            appState.showLevelOverlay(source: .headphone2, level: level, muted: hp2Muted)
                            Task { await writeMonitorProperty(.headphone2Level, value: .uint32(UInt32(max(0, -level)))) }
                            if monitorTarget.unit == .a { appState.writeASPVolume(level, output: .headphone2) }
                        },
                        onDragStateChange: { dragging in controlDrag(.headphone2Level, dragging: dragging) }
                    )
                    .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.headphone2Level)))
                    .maestroHelp("Headphone Level — controls the output level of Headphone 2. "
                          + "Drag to adjust, or double-click the knob or its value to type a level.")

                    outputToggle("M", isOn: hp2MutedBinding, tint: RackPalette.mute,
                                 tooltip: "Mute — silences Headphone 2.") {
                        if controlPage == nil { appState.showLevelOverlay(source: .headphone2, level: hp2Level, muted: hp2Muted) }
                        applyMonitorToggle(.mute, clicked: .headphone2, value: hp2Muted)
                    }
                    .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.headphone2Mute)))
                    outputToggle("D", isOn: hp2DimBinding, tint: RackPalette.dim,
                                 tooltip: Self.dimTooltip("Headphone 2")) {
                        applyMonitorToggle(.dim, clicked: .headphone2, value: hp2Dim)
                    }
                    .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.headphone2Dim)))
                    outputToggle("Σ", isOn: hp2MonoBinding, tint: RackPalette.sum,
                                 tooltip: Self.sumTooltip("Headphone 2")) {
                        applyMonitorToggle(.sum, clicked: .headphone2, value: hp2Mono)
                    }
                    .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.headphone2SumToMono)))
                }

                if controlPage == nil || controlPage?.settings[.headphone(2)] != nil {
                    // HP 2 routing dropdown below knob
                    PillMenu(
                        text: controlPage?.settings[.headphone(2)]?.displayed ?? hpSourceOptions.first(where: { $0.0 == hp2Source })?.1 ?? (monitorTarget.unit == .b ? "Unknown" : "Line 1-2"),
                        fontSize: 8,
                        pillHeight: 18,
                        toolTip: "Headphone 2 Routing — selects the software outputs routed to "
                               + "Headphone Out 2.",
                        options: hpSourceOptions.map { val, name in
                            (name, {
                                if let page = controlPage { page.editMonitor(.headphone2RoutingID, value: UInt8(val)); return }
                                if monitorTarget.unit == .a { hp2Source = val }
                                Task { await selectHeadphoneSource(.headphone2, sourceID: val) }
                            })
                        }
                    )
                    .frame(maxWidth: .infinity)
                    .disabled(controlPage == nil && monitorTarget.unit == .b && isMonitorLoading)
                }
            }
            .symphonyOnly(converterVolumeKeys)
        }
        .onDisappear { controlKnobs.end() }
        .frame(width: isStacked ? ConverterUnitPanel.width : nil, alignment: .leading)
        // 10 pt from the panel's edge and from the line before DIGITAL, as
        // DIGITAL's menus are (owner, 2026-12-17).
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        // No strip fill: this is a section, not a channel strip, and has to
        // read differently from the strips beside it (owner, 2026-12-16).
        .frame(height: isStacked ? nil : sectionHeight, alignment: .top)
    }

    private var speakerMonitorSection: some View {
        // Speaker section
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                RotaryKnobView(
                    value: speakerLevelBinding,
                    range: -64...0,
                    step: 1,
                    label: converterVolumeKeys ? "Volume" : "Speaker",
                    unit: "dB",
                    size: 32,
                    defaultValue: nil,
                    arcColor: monitorRingColor(muted: speakerMuted, dimmed: speakerDim, summed: speakerMono && speakerSumEnabled),
                    leadingLabel: true,
                    onUserChange: { level in
                        guard controlPage == nil, !isMonitorLoading else { return }
                        appState.showLevelOverlay(source: .speaker, level: level, muted: speakerMuted)
                        Task { await writeMonitorProperty(.outputLevel, value: .uint32(UInt32(max(0, -level)))) }
                        if monitorTarget.unit == .a { appState.writeASPVolume(level) }
                    },
                    onDragStateChange: { dragging in controlDrag(.outputLevel, dragging: dragging) }
                )
                .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.outputLevel)))
                .maestroHelp(converterVolumeKeys ? ConverterMonitorText.volume
                      : "Speaker Level — controls the speaker output level. In 2 or 3 "
                      + "Speaker Sets mode every active set is adjusted together. "
                      + "Drag to adjust, or double-click the knob or its value to type a level.")
                .disabled(speakerDimmed)
                .allowsHitTesting(speakerControlsEnabled)
                .opacity(speakerDimmed ? 0.4 : 1)

                // M / D / Σ, in the original's order and with the original's
                // meanings: M is Mute, Σ is Sum to Mono. We used to label
                // Sum to Mono "M", which reads as Mute and is what a public
                // bug report called out. Art: `Mute_Medium_On.png` renders
                // "M", `Dim_Medium_On.png` "D", `Sum_Medium_On.png` "Σ".
                outputToggle("M", isOn: speakerMutedBinding, tint: RackPalette.mute,
                             tooltip: converterVolumeKeys ? ConverterMonitorText.mute
                                 : "Mute — silences the speaker output.",
                             enabled: !speakerDimmed) {
                    if controlPage == nil { appState.showLevelOverlay(source: .speaker, level: speakerLevel, muted: speakerMuted) }
                    applyMonitorToggle(.mute, clicked: .speaker, value: speakerMuted)
                }
                // Not dimmed until the cards are known, but never clickable
                // while the speaker controls are off (as the knob).
                .allowsHitTesting(speakerControlsEnabled)
                .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.outputMute)))
                outputToggle("D", isOn: speakerDimBinding, tint: RackPalette.dim,
                             tooltip: Self.dimTooltip("speaker"),
                             enabled: !speakerDimmed) {
                    applyMonitorToggle(.dim, clicked: .speaker, value: speakerDim)
                }
                // Not dimmed until the cards are known, but never clickable
                // while the speaker controls are off (as the knob).
                .allowsHitTesting(speakerControlsEnabled)
                .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.outputDim)))
                .symphonyOnly(converterVolumeKeys)
                outputToggle("Σ", isOn: speakerMonoBinding, tint: RackPalette.sum,
                             tooltip: Self.sumTooltip("speaker"),
                             enabled: speakerSumEnabled) {
                    applyMonitorToggle(.sum, clicked: .speaker, value: speakerMono)
                }
                .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.outputSumToMono)))
                .symphonyOnly(converterVolumeKeys)
            }

            // Analog Out Format below the knob, Speaker Select pills inline
            // to its right — the original's arrangement.
            // Tight spacing and narrow Speaker Select pills leave the format
            // menu room for "Stereo (Out 1-2)" clear of its hover chevron.
            HStack(spacing: 2) {
                PillMenu(
                    text: speakerConfigLabels.first(where: { $0.0 == speakerConfig })?.1
                        ?? speakerConfigLabels.first?.1 ?? "Line",
                    fontSize: 8,
                    pillHeight: 18,
                    toolTip: "Analog Out Format — how the analog outputs are configured. "
                           + "Line leaves outputs 1/2 as plain line outputs with level, "
                           + "Mute, Dim and Sum disabled; Stereo makes them speaker outputs; "
                           + "2 or 3 Speaker Sets pairs them up for the Speaker Select "
                           + "buttons; 5.1 and 7.1 need 6 and 8 analog outputs.",
                    options: speakerConfigLabels.map { val, name in
                        (name, {
                            if let page = controlPage { page.editMonitor(.speakerOutputMode, value: UInt8(val)); return }
                            let oldMode = speakerConfig
                            speakerConfig = val
                            speakerOutputMode = val
                            guard SpeakerOutputLogic.modeChangeClearsMonitorState(from: oldMode,
                                                                                   to: val) else { return }
                            let changedUnit = monitorTarget.unit
                            // Legacy clears these controls on every user
                            // mode transition before applying the new
                            // format. Keep the UI and both transports in
                            // the same state even when the hardware was
                            // previously muted or dimmed.
                            speakerMuted = false
                            speakerDim = false
                            speakerMono = false
                            // The Mac's mute control follows where the speaker is its output.
                            if monitorTarget.unit == .a { appState.writeASPMute(false) }
                            Task {
                                let muteWriteSucceeded = await writeMonitorProperty(.outputMute, value: .bool(false))
                                if muteWriteSucceeded, changedUnit == .a {
                                    appState.recordMonitorMuteWritten(.speakers, muted: false)
                                }
                                await writeMonitorProperty(.outputDim, value: .bool(false))
                                await writeMonitorProperty(.outputSumToMono, value: .bool(false))
                                if await writeMonitorProperty(.speakerOutputMode, value: .uint32(val)) {
                                    await appState.applySpeakerSetRouting(from: oldMode, to: val,
                                                                          device: monitorTarget.device)
                                }
                                if oldMode == 0, val != 0 {
                                    // Out of Line: the unit puts its speakers back on the
                                    // level they had before. Show that level, read from
                                    // the unit once it has changed mode.
                                    try? await Task.sleep(for: .milliseconds(300))
                                    if !(await AppState.speakersInLine(monitorTarget.device, known: val)),
                                       let attenuation = (try? await monitorTarget.device?.getProperty(
                                           PropertyAddress(selector: .outputLevel)))?.asUInt32 {
                                        speakerLevel = -Double(attenuation)
                                    }
                                }
                                // Volume Keys names unit B's Speaker entry after its mode.
                                if monitorTarget.unit == .b { appState.unitBSpeakerOutputMode = val }
                                // Line makes Headphone 1 the volume keys' output, as in
                                // the original, and leaving Line puts the earlier one
                                // back. Only now that the unit has the new format: the
                                // driver reads the chosen output's level when it is
                                // told the choice, and a speaker level read while the
                                // unit was still in Line is not the speakers' level
                                // (the keys then had nothing to move).
                                appState.speakerModeChangedByUser(from: oldMode, to: val, unit: changedUnit)
                                if oldMode == 0, val != 0, changedUnit == .a {
                                    await appState.refreshUSBSpeakerVolumeAfterLine()
                                }
                            }
                        })
                    }
                )
                .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.speakerOutputMode)))
                .frame(maxWidth: .infinity)

                ForEach(0..<3, id: \.self) { index in
                    speakerSelectButton(index)
                        .modifier(MonitorReadingAvailability(unknown: monitorUnknown(.activeSpeakerSet)))
                }
            }
            .symphonyOnly(converterVolumeKeys)
        }
    }

    /// Meter level at `index + offset`, or silence when the payload has no word
    /// for that pair.
    private static func meterLevel(_ levels: [Double], _ index: Int?, offset: Int = 0) -> Double {
        guard let index, index + offset < levels.count else { return -60 }
        return levels[index + offset]
    }

    // MARK: - SPDIF Mirror Dropdowns

    /// Apogee's own description of the control, condensed (User's Guide p. 57
    /// item 8 and p. 76 "S/PDIF Coax Output").
    private static func spdifMirrorTooltip(slotLabel: String) -> String {
        "S/PDIF Coax Mirrors — the coax output is tapped from one of \(slotLabel)'s "
        + "analog or digital output pairs and transmits it in parallel. Choose which "
        + "pair is duplicated. The pair keeps feeding its own outputs as well."
    }

    /// Name to show for a stored mirror ID, falling back to the card's first
    /// pair when the stored value is not one this card offers (card swap, or a
    /// device that never answered the read).
    private static func mirrorName(_ id: UInt32,
                                   in options: [CardLayout.SPDIFOption]) -> String {
        guard let resolved = OutputChannelLogic.resolvedMirrorID(id, options: options),
              let option = options.first(where: { $0.id == resolved }) else { return "—" }
        return option.name
    }

    @ViewBuilder
    private var spdifMirror1Dropdown: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("SPDIF Coax\n1-2 Mirrors")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            PillMenu(
                text: Self.mirrorName(spdifMirror1, in: spdifMirror1Options),
                fontSize: 9,
                pillHeight: 20,
                toolTip: Self.spdifMirrorTooltip(slotLabel: "Module 1"),
                options: spdifMirror1Options.map { [appState] option in
                    let optVal = option.id
                    return (option.name, {
                        spdifMirror1 = optVal
                        // The unit as it is now (see `UnitWriteTarget`).
                        let target = scope.writeTarget
                        Task {
                            guard let device = target.device else { return }
                            do {
                                try await device.setProperty(
                                    PropertyAddress(selector: .spdifMirrorID, scope: .output),
                                    value: .uint32(optVal)
                                )
                                appState.markSetupEdited(.outputChannelSettings, unit: unit)
                                appState.saveDigitalSetting(.spdifMirrorID, slot: 0, value: optVal, for: target)
                            } catch {
                                print("[Maestro] SPDIF Mirror 1-2 write failed: \(error)")
                            }
                        }
                    })
                }
            )
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var spdifMirror2Dropdown: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("SPDIF Coax\n3-4 Mirrors")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            PillMenu(
                text: Self.mirrorName(spdifMirror2, in: spdifMirror2Options),
                fontSize: 9,
                pillHeight: 20,
                toolTip: Self.spdifMirrorTooltip(slotLabel: "Module 2"),
                options: spdifMirror2Options.map { [appState] option in
                    let optVal = option.id
                    return (option.name, {
                        spdifMirror2 = optVal
                        // The unit as it is now (see `UnitWriteTarget`).
                        let target = scope.writeTarget
                        Task {
                            guard let device = target.device else { return }
                            do {
                                try await device.setProperty(
                                    PropertyAddress(selector: .spdifMirrorID, scope: .output, element: 1),
                                    value: .uint32(optVal)
                                )
                                appState.markSetupEdited(.outputChannelSettings, unit: unit)
                                appState.saveDigitalSetting(.spdifMirrorID, slot: 1, value: optVal, for: target)
                            } catch {
                                print("[Maestro] SPDIF Mirror 3-4 write failed: \(error)")
                            }
                        }
                    })
                }
            )
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Toggle/Button Helpers

    /// The dim depth is fixed in firmware — `cstSymphonyIODimLevelOffsetDb 15`
    /// (`SymphonyIOGeneral.h:20`, applied at `SymphonyIOMainController.cpp:1513`)
    /// — and the User's Guide quotes the same number (p. 58, item 5). It is not
    /// adjustable and not guessable, so the tooltip says it.
    private static func dimTooltip(_ target: String) -> String {
        "Dim — lowers the \(target) output level by 15 dB, for talking over the "
        + "playback without muting it."
    }

    private static func sumTooltip(_ target: String) -> String {
        "Sum to Mono — combines the left and right channels of the \(target) "
        + "output to mono, to check the mono compatibility of a stereo signal."
    }

    /// Speaker Select — pill 1/2/3 for speaker sets A/B/C.
    ///
    /// Live only in 2 and 3 Speaker Sets mode (`SymphonyIO.cpp:3516-3533`).
    /// A plain click selects that set alone; Command-click adds or removes it,
    /// and the last set cannot be switched off
    /// (`APSpeakerOutputViewController.m:738-760`).
    @ViewBuilder
    private func speakerSelectButton(_ index: Int) -> some View {
        let enabled = index < SpeakerOutputLogic.speakerSetCount(mode: speakerConfig)
        let isOn = SpeakerOutputLogic.speakerSetIsOn(
            index: index, mask: speakerSetMask, mode: speakerConfig)
        let press = {
            let extending = NSEvent.modifierFlags.contains(.command)
                || (NSApp.currentEvent?.modifierFlags.contains(.command) ?? false)
            let next = SpeakerOutputLogic.speakerSetMask(
                clicking: index, current: speakerSetMask, extending: extending)
            guard next != speakerSetMask else { return }
            if let page = controlPage { page.editMonitor(.activeSpeakerSet, value: UInt8(next)); return }
            speakerSetMask = next
            Task { await writeMonitorProperty(.activeSpeakerSet, value: .uint32(next)) }
        }
        #if DEBUG
        let _ = DrawnControls.record?("Speaker Select \(index)", .toggle(press))
        #endif
        Button(action: press) {
            Text("\(index + 1)")
                .font(.system(size: 9, weight: .medium))
                .frame(width: 14, height: 18)
                .background(RoundedRectangle(cornerRadius: 4)
                    .fill(isOn ? Color.green.opacity(0.25) : Color.gray.opacity(0.15)))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.primary.opacity(0.2), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOn ? Color.green : .secondary)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .maestroHelp("Speaker Select \(index + 1) — switches monitoring to speaker set "
              + "\(index + 1). Available in 2 and 3 Speaker Sets mode; "
              + "Command-click to engage more than one set.")
    }

    @ViewBuilder
    private func outputToggle(_ label: String, altIcon: String? = nil, isOn: Binding<Bool>, tint: Color, tooltip: String = "", enabled: Bool = true, action: @escaping () -> Void) -> some View {
        let isSymbol = label.contains(".")
        let press = {
            isOn.wrappedValue.toggle()
            action()
        }
        #if DEBUG
        let _ = DrawnControls.record?(tooltip, .toggle(press))
        #endif
        Button(action: press) {
            if isSymbol {
                Image(systemName: isOn.wrappedValue ? label : (altIcon ?? label))
                    .font(.system(size: 11))
                    .frame(width: 24, height: 20)
                    .background(RoundedRectangle(cornerRadius: 4).fill(isOn.wrappedValue ? tint : RackPalette.frameButton))
            } else {
                Text(label)
                    .font(.system(size: 10, weight: .bold))
                    .frame(minWidth: 28, minHeight: 20)
                    // A solid fill with a white letter when on, as the
                    // original's Mute/Dim/Sum art (owner, 2026-12-17).
                    .background(RoundedRectangle(cornerRadius: 4).fill(isOn.wrappedValue ? tint : RackPalette.frameButton))
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOn.wrappedValue ? Color.white : RackPalette.scaleText)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .maestroHelp(tooltip)
    }

    // MARK: - Data Loading

    private func initializeOutputChannels() {
        guard canEditPreferences else { return }
        let n = max(analogOutputStripCount, 1)
        // Keyed by the installed card pair — see `ChannelStateStore`.
        if let saved: [OutputChannelState] = scope.channelStore.load(ChannelStateStore.outputKey),
           !saved.isEmpty {
            if saved.count >= n {
                channels = Array(saved.prefix(n))
            } else {
                channels = saved + (saved.count..<n).map { _ in OutputChannelState() }
            }
            print("[Maestro] initializeOutputChannels: restored \(channels.count) channel states from UserDefaults (\(analogOutputStripCount) strips)")
        } else {
            channels = (0..<n).map { _ in OutputChannelState() }
            print("[Maestro] initializeOutputChannels: no saved state — using defaults (\(analogOutputStripCount) strips)")
        }
    }

    private func saveChannelStates() {
        guard canEditPreferences else { return }
        // An edit that slipped in as writes were suspended: the unit did not
        // take it, so neither save nor show it.
        guard !appState.hardwareWritesSuspended else { return initializeOutputChannels() }
        scope.channelStore.save(channels, for: ChannelStateStore.outputKey)
        appState.markSetupEdited(.outputChannelSettings, unit: unit)
    }

    private func loadSPDIFMirrors() async {
        guard let device = scope.device else { return }
        do {
            let val = try await device.getProperty(PropertyAddress(selector: .spdifMirrorID, scope: .output))
            if let u = val.asUInt32 { spdifMirror1 = u }
        } catch {
            print("[Maestro] loadSPDIFMirrors mirror1: \(error)")
        }
        do {
            // Slot 2 is the same 0x36 command with nValue 1, as the daemon sent
            // it (`SymphonyIO_IOBoard.cpp:467, 906`). 'AEsJ' has no command
            // behind it on either transport, so slot 2 was never read or set.
            let val = try await device.getProperty(PropertyAddress(selector: .spdifMirrorID, scope: .output, element: 1))
            if let u = val.asUInt32 { spdifMirror2 = u }
        } catch {
            print("[Maestro] loadSPDIFMirrors mirror2: \(error)")
        }
    }

    private func hardwareIsReady() async -> Bool {
        let deadline = Date().addingTimeInterval(30)
        while !appState.isHardwareInitialized {
            if Date() > deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    private func loadMonitorState() async {
        defer { isMonitorLoading = false }
        if monitorTarget.unit == .b {
            if let device = monitorTarget.device { await bMonitor.refresh(from: device) }
            return
        }
        guard monitorTarget.device != nil else { return }
        guard await hardwareIsReady() else { return }
        // In Line mode the unit answers a speaker level or mute read with 0
        // (full level, unmuted) whatever the speakers are set to: that is not
        // their level and must never be shown or stepped from. The original
        // never read them there (SymphonyIO.cpp:6660, 3144-3150).
        let inLine = await AppState.speakersInLine(
            monitorTarget.device,
            known: monitorTarget.unit == .a ? appState.speakerOutputMode : appState.unitBSpeakerOutputMode)
        do {
            if !inLine, let attenuation = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .outputLevel)))?.asUInt32 {
                speakerLevel = -Double(attenuation)
            }
        } catch { print("[Maestro] ERROR: output loadMonitorState outputLevel: \(error)") }
        do {
            if !inLine, let mute = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .outputMute)))?.asBool {
                speakerMuted = mute
            }
        } catch { print("[Maestro] ERROR: output loadMonitorState outputMute: \(error)") }
        do {
            if let dim = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .outputDim)))?.asBool {
                speakerDim = dim
            }
        } catch DeviceConnectionError.unsupportedProperty(_) {
            // Optional on some Symphony/ThunderBridge configurations.
        } catch { print("[Maestro] ERROR: output loadMonitorState outputDim: \(error)") }
        do {
            if let mono = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .outputSumToMono)))?.asBool {
                speakerMono = mono
            }
        } catch DeviceConnectionError.unsupportedProperty(_) {
            // Optional on some Symphony/ThunderBridge configurations.
        } catch { print("[Maestro] ERROR: output loadMonitorState outputSumToMono: \(error)") }
        do {
            if let mode = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .speakerOutputMode)))?.asUInt32 {
                speakerConfig = mode
                speakerOutputMode = mode
            }
        } catch { /* speakerOutputMode may not be supported on MKI */ }
        do {
            // Speaker Select mask (0xE9). `SymphonyIO::init` reads it the same
            // way before it trusts its own copy (`SymphonyIO.cpp:1334-1339`).
            // A zero mask is never legal, so it is treated as "no answer".
            if let mask = (try await monitorTarget.device?.getProperty(
                PropertyAddress(selector: .activeSpeakerSet)))?.asUInt32, mask & 0x7 != 0 {
                speakerSetMask = mask & 0x7
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { /* not on every unit */ }
        do {
            if let att = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone1Level)))?.asUInt32 {
                hp1Level = -Double(min(att, 64))
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { print("[Maestro] ERROR: output loadMonitorState HP1 level: \(error)") }
        do {
            if let mute = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone1Mute)))?.asBool {
                hp1Muted = mute
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { print("[Maestro] ERROR: output loadMonitorState HP1 mute: \(error)") }
        do {
            if let dim = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone1Dim)))?.asBool {
                hp1Dim = dim
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { /* HP dim may not be supported */ }
        do {
            if let mono = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone1SumToMono)))?.asBool {
                hp1Mono = mono
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { /* HP mono may not be supported */ }
        do {
            if let att = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone2Level)))?.asUInt32 {
                hp2Level = -Double(min(att, 64))
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { print("[Maestro] ERROR: output loadMonitorState HP2 level: \(error)") }
        do {
            if let mute = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone2Mute)))?.asBool {
                hp2Muted = mute
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { print("[Maestro] ERROR: output loadMonitorState HP2 mute: \(error)") }
        do {
            if let dim = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone2Dim)))?.asBool {
                hp2Dim = dim
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { /* HP dim may not be supported */ }
        do {
            if let mono = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone2SumToMono)))?.asBool {
                hp2Mono = mono
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { /* HP mono may not be supported */ }
        do {
            if let routing = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone1RoutingID)))?.asUInt32 {
                hp1Source = routing
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { print("[Maestro] ERROR: output loadMonitorState HP1 routing: \(error)") }
        do {
            if let routing = (try await monitorTarget.device?.getProperty(PropertyAddress(selector: .headphone2RoutingID)))?.asUInt32 {
                hp2Source = routing
            }
        } catch DeviceConnectionError.unsupportedProperty(_) { } catch { print("[Maestro] ERROR: output loadMonitorState HP2 routing: \(error)") }
    }

    // MARK: - Reference Level Changes (with option-click fan-out)

    /// Legacy's `[APUtilities optionKeyIsDown]` (`APUtilities.m:69-72`).
    ///
    /// `NSApp.currentEvent` is the menu's mouse-up by the time a `PillMenu`
    /// action fires, so the live hardware modifier state is consulted as well.
    /// Same pair of reads the Input page uses.
    private static var optionKeyIsDown: Bool {
        NSEvent.modifierFlags.contains(.option)
            || (NSApp.currentEvent?.modifierFlags.contains(.option) ?? false)
    }

    /// Analog Ref change. Option-click applies it to every other analog output.
    /// Evidence: `APOutputTabRowViewController.m:230-243`.
    ///
    /// The trim byte rides in byte[1] of the packed analog-IO-type command, so
    /// every affected channel re-sends that one command and nothing else.
    private func applyAnalogRefChange(_ index: Int, level: UInt32) {
        guard canEditPreferences else { return }
        guard channels.indices.contains(index),
              OutputChannelLogic.offersAnalogRef(level) else { return }
        let before = channels[index]
        OutputChannelLogic.applyAnalogRefChange(&channels, channel: index, to: level)
        // The unit and its saved state as they are now (see `UnitWriteTarget`).
        let target = scope.writeTarget
        let after = channels[index]
        let packed = outputAnalogIOTypeWithTrim(index)
        Task {
            if !(await writeOutputProperty(index, .analogIOType, value: .uint32(packed), on: target.device)) {
                // Put back only this change: a newer one to the channel stays.
                if index < channels.count, channels[index] == after {
                    channels[index] = before
                    target.channelStore.save(channels, for: ChannelStateStore.outputKey)
                }
            }
        }

        if Self.optionKeyIsDown {
            for i in OutputChannelLogic.applyAnalogRefToAll(&channels, to: level, excluding: index) {
                let packed = outputAnalogIOTypeWithTrim(i)
                Task { await writeOutputProperty(i, .analogIOType, value: .uint32(packed)) }
            }
        }
        saveChannelStates()
    }

    /// Digital Ref change. Option-click applies it to every other analog output.
    /// Evidence: `APOutputTabRowViewController.m:245-253`.
    ///
    /// Selecting -20 dBFS shrinks the trim range to 0…-2 dB (User's Guide p. 74,
    /// step 6), so a positive trim is clamped and its packed analog-IO-type
    /// command re-sent alongside the digital-reference command.
    private func applyDigitalRefChange(_ index: Int, level: UInt32) {
        guard canEditPreferences else { return }
        let trimClamped = OutputChannelLogic.applyDigitalRefChange(
            &channels, channel: index, to: level)
        Task { await writeOutputProperty(index, .digitalRefLevel, value: .uint32(level)) }
        if trimClamped {
            Task { await writeOutputProperty(index, .analogIOType,
                                             value: .uint32(outputAnalogIOTypeWithTrim(index))) }
        }

        if Self.optionKeyIsDown {
            for change in OutputChannelLogic.applyDigitalRefToAll(
                &channels, to: level, excluding: index) {
                let i = change.index
                let packed = outputAnalogIOTypeWithTrim(i)
                let alsoTrim = change.trimChanged
                Task {
                    await writeOutputProperty(i, .digitalRefLevel, value: .uint32(level))
                    if alsoTrim {
                        await writeOutputProperty(i, .analogIOType, value: .uint32(packed))
                    }
                }
            }
        }
        saveChannelStates()
    }

    // MARK: - Property Writes

    @discardableResult
    private func writeOutputProperty(_ index: Int, _ selector: AudioPropertySelector, value: PropertyValue) async -> Bool {
        await writeOutputProperty(index, selector, value: value, on: scope.device)
    }

    /// The same, to a unit taken before the write was queued.
    @discardableResult
    private func writeOutputProperty(_ index: Int, _ selector: AudioPropertySelector, value: PropertyValue,
                                     on device: (any DeviceConnection)?) async -> Bool {
        guard canEditHardware else { return false }
        guard let device else { return false }
        do {
            let element = UInt32(index)
            try await device.setProperty(
                PropertyAddress(selector: selector, scope: .output, element: element),
                value: value
            )
            return true
        } catch {
            print("[Maestro] Output channel write \(selector) ch\(index) failed: \(error)")
            errorMessage = "Could not update output channel \(index + 1)."
            return false
        }
    }

    /// Encode output analog ref type + trim into a single UInt32 for the USB command.
    /// Format: bits[7:0] = type, bits[15:8] = trim (Int8 tenths-of-dB as UInt8 bit pattern).
    private func outputAnalogIOTypeWithTrim(_ index: Int) -> UInt32 {
        guard index < channels.count else { return 1 }
        let type = channels[index].analogRefLevel
        let trimTenths = Int8(clamping: Int((channels[index].trim * 10).rounded()))   // rounded, as the connect replay (0.3 dB is 2.999... tenths)
        let trimByte = UInt32(UInt8(bitPattern: trimTenths))
        return (trimByte << 8) | type
    }

    @discardableResult
    private func writeMonitorProperty(_ selector: AudioPropertySelector, value: PropertyValue) async -> Bool {
        do {
            guard appState.isCurrent(monitorTarget), let device = monitorTarget.device else { return false }
            try await device.setProperty(PropertyAddress(selector: selector), value: value)
            appState.markSetupEdited(.monitorControls, unit: unit)
            return true
        } catch {
            print("[Maestro] ERROR: writeMonitorProperty \(selector) failed: \(error)")
            return false
        }
    }

    /// Apply one monitor button to the clicked output, or to all monitor outputs
    /// when Option is held. The original uses the same value for every output
    /// (`APSpeakerOutputViewController.m:559-708`).
    private func applyMonitorToggle(
        _ control: MonitorOutputToggle.Control,
        clicked: SymphonyIORequestBuilder.MonitorOutput,
        value: Bool
    ) {
        if let page = controlPage, let selector = monitorToggleSelector(control, target: clicked) {
            page.editMonitor(selector, value: value ? 0 : 1)
            return
        }
        let targets = MonitorOutputToggle.targets(
            for: control,
            clicked: clicked,
            option: Self.optionKeyIsDown,
            speakerMode: speakerConfig)
        for target in targets {
            setMonitorToggleValue(control, target: target, value: value)
            guard let selector = monitorToggleSelector(control, target: target) else { continue }
            Task { await writeMonitorProperty(selector, value: .bool(value)) }
            if control == .mute, monitorTarget.unit == .a {
                // The plain speaker path remains `if monitorTarget.unit == .a { appState.writeASPMute(speakerMuted) }` in effect.
                appState.writeASPMute(value, output: keyboardOutput(for: target))
            }
        }
    }

    private func monitorToggleSelector(
        _ control: MonitorOutputToggle.Control,
        target: SymphonyIORequestBuilder.MonitorOutput
    ) -> AudioPropertySelector? {
        switch (control, target) {
        case (.mute, .speaker): return .outputMute
        case (.mute, .headphone1): return .headphone1Mute
        case (.mute, .headphone2): return .headphone2Mute
        case (.dim, .speaker): return .outputDim
        case (.dim, .headphone1): return .headphone1Dim
        case (.dim, .headphone2): return .headphone2Dim
        case (.sum, .speaker): return .outputSumToMono
        case (.sum, .headphone1): return .headphone1SumToMono
        case (.sum, .headphone2): return .headphone2SumToMono
        }
    }

    private func setMonitorToggleValue(
        _ control: MonitorOutputToggle.Control,
        target: SymphonyIORequestBuilder.MonitorOutput,
        value: Bool
    ) {
        switch (control, target) {
        case (.mute, .speaker): speakerMuted = value
        case (.mute, .headphone1): hp1Muted = value
        case (.mute, .headphone2): hp2Muted = value
        case (.dim, .speaker): speakerDim = value
        case (.dim, .headphone1): hp1Dim = value
        case (.dim, .headphone2): hp2Dim = value
        case (.sum, .speaker): speakerMono = value
        case (.sum, .headphone1): hp1Mono = value
        case (.sum, .headphone2): hp2Mono = value
        }
    }

    private func keyboardOutput(
        for target: SymphonyIORequestBuilder.MonitorOutput
    ) -> KeyboardVolumeOutput {
        switch target {
        case .speaker: return .speakers
        case .headphone1: return .headphone1
        case .headphone2: return .headphone2
        }
    }

    /// Select a headphone Output Source — **both** halves of the operation.
    ///
    /// Step 1 stores the choice in `0x54`, which the vendor header describes as
    /// "opaque for the firmware … store/recall" and which changes nothing audible
    /// on its own. Step 2 is legacy's `RouteHeadphones()`: the `0x31` crosspoint
    /// write to destinations 224/225 or 226/227, sourced from whatever Output
    /// Routing currently feeds the selected pair. Doing only step 1 is the
    /// "headphone Output Source does nothing" report.
    ///
    /// ADAT-safe: step 2 writes only destinations 224-227.
    private func selectHeadphoneSource(
        _ headphone: SymphonyIOHeadphoneRouting.Headphone,
        sourceID: UInt32
    ) async {
        let selector: AudioPropertySelector =
            headphone == .headphone1 ? .headphone1RoutingID : .headphone2RoutingID
        guard appState.isCurrent(monitorTarget), let device = monitorTarget.device else { return }
        if monitorTarget.unit == .b {
            do {
                try await device.setProperty(PropertyAddress(selector: selector), value: .uint32(sourceID))
                bMonitor.values[selector] = .uint32(sourceID)
                errorMessage = nil
            } catch { errorMessage = error.localizedDescription }
            return
        }
        await HeadphoneCrosspoint.select(headphone, sourceID: sourceID, device: device, state: appState) {
            await writeMonitorProperty(selector, value: .uint32(sourceID))
        }
    }

    /// Restore the monitor section to the daemon's defaults.
    ///
    /// Values from `SymphonyIO::ResetToDefaults` (`SymphonyIO.cpp:1570-1637`):
    /// 20 dB attenuation on speaker and both headphones, mute/dim/sum all off,
    /// speaker mode Stereo when the unit has at least two analog outputs (else
    /// Off), and peak/over hold Off in USB Audio boot mode.
    ///
    /// `scope` follows `SymphonyIOResetRequestType`: trims are calibration data
    /// and survive `.allButCalibration`, which is the default the UI offers first.
    ///
    /// Resetting monitor defaults also restores headphone sources and output
    /// pairs freed from speaker sets. Other output crosspoints remain owned by
    /// the routing pages (`SymphonyIO.cpp:1626-1634`).
    private func resetMonitorDefaults(scope: SymphonyIOResetScope) async {
        guard canEditHardware else { return }
        // The trims below are saved after several awaits: keep them to this unit.
        let target = self.scope.writeTarget
        let oldSpeakerMode = speakerConfig
        let attenuation = UInt32(SymphonyIOMonitorDefaults.levelAttenuationDB)
        let level = -Double(SymphonyIOMonitorDefaults.levelAttenuationDB)

        speakerLevel = level
        hp1Level = level
        hp2Level = level
        speakerMuted = SymphonyIOMonitorDefaults.muted
        hp1Muted = SymphonyIOMonitorDefaults.muted
        hp2Muted = SymphonyIOMonitorDefaults.muted
        speakerDim = SymphonyIOMonitorDefaults.dimmed
        hp1Dim = SymphonyIOMonitorDefaults.dimmed
        hp2Dim = SymphonyIOMonitorDefaults.dimmed
        speakerMono = SymphonyIOMonitorDefaults.summedToMono
        hp1Mono = SymphonyIOMonitorDefaults.summedToMono
        hp2Mono = SymphonyIOMonitorDefaults.summedToMono
        speakerSetMask = SpeakerOutputLogic.defaultSpeakerSetMask
        hp1Source = 0
        hp2Source = 0

        await writeMonitorProperty(.outputLevel, value: .uint32(attenuation))
        await writeMonitorProperty(.headphone1Level, value: .uint32(attenuation))
        await writeMonitorProperty(.headphone2Level, value: .uint32(attenuation))
        // All three outputs got the same level; the Mac's control shows the
        // one chosen under Volume Keys.
        if monitorTarget.unit == .a {
            for output in [KeyboardVolumeOutput.speakers, .headphone1, .headphone2] {
                appState.writeASPVolume(level, output: output)
            }
        }

        for (selector, flag) in [
            (AudioPropertySelector.outputMute, SymphonyIOMonitorDefaults.muted),
            (.headphone1Mute, SymphonyIOMonitorDefaults.muted),
            (.headphone2Mute, SymphonyIOMonitorDefaults.muted),
            (.outputDim, SymphonyIOMonitorDefaults.dimmed),
            (.headphone1Dim, SymphonyIOMonitorDefaults.dimmed),
            (.headphone2Dim, SymphonyIOMonitorDefaults.dimmed),
            (.outputSumToMono, SymphonyIOMonitorDefaults.summedToMono),
            (.headphone1SumToMono, SymphonyIOMonitorDefaults.summedToMono),
            (.headphone2SumToMono, SymphonyIOMonitorDefaults.summedToMono)
        ] {
            let wrote = await writeMonitorProperty(selector, value: .bool(flag))
            if wrote, monitorTarget.unit == .a {
                switch selector {
                case .outputMute: appState.recordMonitorMuteWritten(.speakers, muted: flag)
                case .headphone1Mute: appState.recordMonitorMuteWritten(.headphone1, muted: flag)
                case .headphone2Mute: appState.recordMonitorMuteWritten(.headphone2, muted: flag)
                default: break
                }
            }
        }
        if monitorTarget.unit == .a {
            for output in [KeyboardVolumeOutput.speakers, .headphone1, .headphone2] {
                appState.writeASPMute(SymphonyIOMonitorDefaults.muted, output: output)
            }
        }

        // Speaker mode from board types, but ONLY when those types were actually
        // measured. Unprovenanced boards read as .none, which yields 0 analog
        // outs and therefore mode Off -- and Off greys out the speaker knob
        // and leaves the volume keys nothing to move, while the confirmation text promises
        // "returns to Stereo". Defaulting to Stereo on unknown provenance keeps
        // the dialog honest.
        let boardsMeasured = self.scope.primaryBoardSource == .detected
                          && self.scope.secondaryBoardSource == .detected
        let mode: SymphonyIOSpeakerMode
        if boardsMeasured {
            let analogOuts = self.scope.primaryBoardType.analogOutputChannels
                           + self.scope.secondaryBoardType.analogOutputChannels
            mode = SymphonyIOMonitorDefaults.speakerMode(analogOutputChannels: analogOuts)
        } else {
            mode = .stereo
        }
        speakerConfig = UInt32(mode.rawValue)
        speakerOutputMode = UInt32(mode.rawValue)
        let modeWriteSucceeded = await writeMonitorProperty(.speakerOutputMode, value: .uint32(UInt32(mode.rawValue)))
        await writeMonitorProperty(.activeSpeakerSet,
                                   value: .uint32(SpeakerOutputLogic.defaultSpeakerSetMask))
        let publish = appState.usbPairEditCompletion()
        let selected1 = await writeMonitorProperty(.headphone1RoutingID, value: .uint32(0))
        let selected2 = await writeMonitorProperty(.headphone2RoutingID, value: .uint32(0))
        if monitorTarget.unit == .a, let device = target.device {
            let routed1 = await HeadphoneCrosspoint.apply(.headphone1, sourceID: 0, device: device,
                                             cachedRoutes: appState.cachedOutputRouteMap(),
                                             transport: appState.transportType ?? .usb, state: appState)
            let routed2 = await HeadphoneCrosspoint.apply(.headphone2, sourceID: 0, device: device,
                                             cachedRoutes: appState.cachedOutputRouteMap(),
                                             transport: appState.transportType ?? .usb, state: appState)
            if selected1, selected2, routed1, routed2 { publish?() }
        }
        if modeWriteSucceeded {
            await appState.applySpeakerSetRouting(from: oldSpeakerMode, to: UInt32(mode.rawValue),
                                                  device: target.device)
        }
        appState.resetKeyboardVolumeOutput(unit: monitorTarget.unit)

        await writeMonitorProperty(.peakHoldMode,
                                   value: .uint32(UInt32(SymphonyIOMonitorDefaults.peakHoldMode)))
        await writeMonitorProperty(.oversHoldMode,
                                   value: .uint32(UInt32(SymphonyIOMonitorDefaults.oversHoldMode)))

        if scope.resetsTrims {
            for i in 0..<channels.count { channels[i].trim = 0 }
            target.channelStore.save(channels, for: ChannelStateStore.outputKey)
            for i in 0..<channels.count {
                await writeOutputProperty(i, .analogIOType,
                                          value: .uint32(outputAnalogIOTypeWithTrim(i)), on: target.device)
            }
        }
        print("[Maestro] Monitor reset to defaults (scope: \(scope), trims \(scope.resetsTrims ? "cleared" : "preserved"))")
    }
}

/// A single output channel strip matching the InputChannelStripView layout:
/// Label pill → Analog Ref Level → Digital Ref Level → Spacer → Meter + optional Trim → Readouts.
///
/// Evidence: `SymphonyIOVendorSpecific.h` — SymphonyIOAnalogIOType, SymphonyIODigitalReferenceLevel
struct OutputChannelStripView: View {
    @Binding var channel: OutputChannelState
    let label: String
    /// Keep 20 Hz meter observation inside each strip. Reading these arrays in
    /// OutputView would invalidate the entire horizontal rack on every sample.
    var appState: AppState? = nil
    /// The Symphony I/O the strip belongs to.
    var unit: DeviceUnit = .a
    var meterIndex: Int? = nil
    var meterLevel: Double = -60
    var meterPeakHold: Double = -60
    var showTrims: Bool = false
    var onAnalogRefChange: ((UInt32) -> Void)?
    var onDigitalRefChange: ((UInt32) -> Void)?
    var onTrimChange: ((Double) -> Void)?

    var controlStrip: ControlOnlyStrip?
    var rackHeight: CGFloat?
    var showsSignalMeter: Bool { controlStrip?.showsSignalMeter ?? true }
    @State private var stripKnob = ControlOnlyKnobEdit()

    private func dragChanged(_ dragging: Bool) {
        guard let controlStrip else { return }
        if dragging { stripKnob.begin(.trim, strip: controlStrip) } else { stripKnob.end() }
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
    /// Converters on port 1: the Symphony I/O channel settings do nothing.
    private var convertersOnly: Bool { appState?.converterRoutingSurface ?? false }
    @Environment(\.colorScheme) private var colorScheme

    private var resolvedMeterLevel: Double {
        guard let scope = appState?.scope(unit), let meterIndex else { return meterLevel }
        return meterIndex < scope.outputMeterLevels.count ? scope.outputMeterLevels[meterIndex] : -60
    }

    private var resolvedMeterPeakHold: Double {
        guard let scope = appState?.scope(unit), let meterIndex else { return meterPeakHold }
        return meterIndex < scope.outputPeakHold.count ? scope.outputPeakHold[meterIndex] : -60
    }

    /// Output analog ref: no Variable option (input-only).
    private let analogRefLabels: [(UInt32, String)] = [
        (OutputChannelLogic.plus4dBu, "+4 dBu"),
        (OutputChannelLogic.minus10dBV, "-10 dBV")
    ]

    /// Digital ref level options (same as input).
    private let digitalRefLabels: [(UInt32, String)] = [
        (0, "-20 dBfs"), (1, "-18 dBfs"), (2, "-16 dBfs"),
        (3, "-14 dBfs"), (4, "-12 dBfs"), (5, "-10 dBfs")
    ]

    /// Trim fader range for this strip. The ceiling drops to 0.0 dB at -20 dBFS
    /// digital reference — see `OutputChannelLogic.trimRange`.
    private var trimSpec: (range: ClosedRange<Double>, step: Double) {
        OutputChannelLogic.trimRange(digitalRefLevel: channel.digitalRefLevel)
    }

    /// "+2.0 … -2.0 dB" / "0.0 … -2.0 dB", written the way the user guide does
    /// (p. 74, step 6: "only a negative Trim value is possible (0dB to -2 dB)").
    private static func rangeText(_ range: ClosedRange<Double>) -> String {
        String(format: "%.1f to %.1f dB", range.upperBound, range.lowerBound)
    }

    var body: some View {
        VStack(spacing: 3) {
            // Channel label pill
            ChannelStripTitle(text: label)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(RackPalette.well)
                )
                .maestroHelp("\(label) — analog output, D/A conversion channel")

            // Stacked PillMenu dropdowns
            VStack(spacing: 3) {
                // Analog reference level
                if let onAnalogRefChange {
                    PillMenu(
                        text: analogRefLabels.first(where: { $0.0 == channel.analogRefLevel })?.1 ?? "+4 dBu",
                        toolTip: "Analog Ref Level — the analog reference for this D/A channel. "
                               + "+4 dBu for 'pro' gear; -10 dBV for semi-pro, hi-fi or musical "
                               + "instrument gear."
                               // Pro Tools HD / Standalone strips change one channel per edit.
                               + (controlStrip == nil ? " Option-click to set every channel at once." : ""),
                        options: analogRefLabels.map { val, name in
                            // The parent owns the mutation so the option-click
                            // fan-out and the trim clamp see one consistent array.
                            (name, { onAnalogRefChange(val) })
                        }
                    )
                }

                // Digital reference level
                if controlStrip == nil || onDigitalRefChange != nil {
                    PillMenu(
                        text: digitalRefLabels.first(where: { $0.0 == channel.digitalRefLevel })?.1 ?? "-16 dBfs",
                        toolTip: "Digital Ref Level — the digital reference for this D/A channel; "
                               + "a lower setting leaves more headroom. At -20 dBfs the Trim range "
                               + "shrinks to 0 … -2 dB."
                               + (controlStrip == nil ? " Option-click to set every channel at once." : ""),
                        options: digitalRefLabels.map { val, name in
                            (name, { onDigitalRefChange?(val) })
                        }
                    )
                }
            }
            // Analog and Digital Ref are Symphony I/O settings.
            .symphonyOnly(convertersOnly)

            // Constant breathing room (same as input — prevents vertical shift on trim toggle)
            Spacer().frame(height: 16)

            // Meter + optional trim fader
            HStack(alignment: .top, spacing: 1) {
                if showTrims {
                    FaderView(
                        value: trimBinding,
                        range: trimSpec.range,
                        step: trimSpec.step,
                        defaultValue: 0,
                        height: 200,
                        showScale: true,
                        externalReadout: true,
                        onDragStateChange: { dragChanged($0) },
                        thumbHeight: 14,
                        thumbWidth: 18
                    )
                    .onDisappear { stripKnob.end() }
                    .transition(.opacity)
                    .maestroHelp("Trim Fader — trims the D/A conversion level in 0.1 dB steps "
                          + "(\(Self.rangeText(trimSpec.range))). The D/A meter shows the "
                          + "signal BEFORE conversion, so calibrate against an external "
                          + "voltmeter on the analog output, not against the meter.")
                    .symphonyOnly(convertersOnly)
                }

                // Scale always on left side of meter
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
                        isOver: { appState?.scope(unit).outputIsOver(meterIndex) == true },
                        onClear: controlStrip?.page.clearAction ?? appState.map { state in { state.clearMeters() } }
                    )
                    .maestroHelp("D/A Meter — the level of this output BEFORE D/A conversion, "
                          + "-48 to 0 dBfs. It does not show the analog output level.")
                } else {
                    LEDMeterView.emptyScaledLane(height: 200, width: ChannelStripStandard.meterBarWidth)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .offset(x: showTrims ? 0 : -8) // center the group visually within the strip
            .animation(.easeInOut(duration: 0.15), value: showTrims)

            // Pill-styled readouts below meter — only when trims visible
            if showTrims {
                HStack(spacing: 3) {
                    // The readout and fader use the same edit binding and trim range.
                    EditableLevelReadout(
                        value: trimBinding,
                        range: trimSpec.range,
                        step: trimSpec.step,
                        entry: trimEntry,
                        height: nil)
                        .disabled(convertersOnly)
                        .maestroHelp("Trim: \(String(format: "%.1f", channel.trim)) dB "
                              + "(range \(Self.rangeText(trimSpec.range)), 0.1 dB steps). "
                              + "Click to type a value; Tab moves to the next channel.")
                    // Tenths of a dB, as the original (User's Guide p. 55
                    // item 8). Both boxes share the row equally and the digits
                    // are monospaced, so the width never changes.
                    if showsSignalMeter {
                        MeterLevelReadout(read: { (resolvedMeterLevel, -60) })
                            .maestroHelp("Meter Level Readout, in dBfs. "
                                  + "This reading is pre-Trim, so moving the Trim fader does not "
                                  + "change it — calibrate with an external voltmeter.")
                    }
                }
                .offset(x: 0)
                .padding(.top, 4)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.15), value: showTrims)
            }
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
}

extension OutputChannelStripView {
    static func controlOnly(_ strip: ControlOnlyStrip, showTrims: Bool, entry: LevelReadoutEntry<Int>, rackHeight: CGFloat? = nil) -> Self {
        Self(channel: .constant(strip.output), label: "Line \(strip.id + 1)",
             appState: strip.page.state, unit: strip.page.slot, meterIndex: strip.id,
             showTrims: showTrims && strip[.trim] != nil,
             onAnalogRefChange: strip.action(.level, encode: UInt8.init),
             onDigitalRefChange: strip.action(.digital, encode: UInt8.init),
             onTrimChange: strip.trimAction, controlStrip: strip, rackHeight: rackHeight, trimEntry: entry,
             showZoneColoring: strip.page.state.showMeterZoneColoring)
    }
}
