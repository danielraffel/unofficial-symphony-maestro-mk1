import SwiftUI
import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import MaestroCore
import MaestroDevice

/// Device Settings — everything about the Symphony I/O hardware, on one page.
///
/// Sections, in this order: Clock, Connection, Volume Keys,
/// Front Panel, Cards, Naming, Info (then Status when there is an error).
/// While Apogee's original Symphony I/O drivers are installed, a warning comes
/// first (`OriginalApogeeDriversWarning`).
/// Mode-aware: shows different controls for Symphony/Standalone/Pro Tools HD modes.
///
/// This page used to be two pages (Device Settings and System Setup), each with
/// its own load. Both loads are kept, each on its own trigger, so the hardware is
/// read exactly as often as before -- see `isLoading` and `loadProperties`.
///
/// Evidence: `og_source/maestro2/App/Controllers/APDeviceSettingsTabRowViewController.m`
/// Evidence: `og_source/maestro2/App/Controllers/APSystemSetupTabRowViewController.m`
/// Evidence: `og_source/generic/CoreAudio/mAEstro.h` — clock and sample rate properties
/// What Device Settings last read for one unit on one connection, so the page
/// opens with it and a reload changes only what differs. It used to open on
/// fixed defaults (no rate, "Internal", unknown cards, no device name) and
/// blank rows before re-reading them, and the fields flickered as the reads
/// came in (owner, 2026-12-19). Display only: never written to the hardware.
struct DeviceSettingsSnapshot {
    var opticalFormatCard1: UInt32?
    var opticalFormatCard2: UInt32?
    var meterBank1Source: UInt32
    var meterBank2Source: UInt32
    var peripheralPrefix: String
    var deviceMode: UInt32
    var peakHoldMode: UInt32
    var overHoldMode: UInt32
    var sampleRate: Double
    var clockSource: UInt32
    var clockLocked: Bool
    var firmwareVersion: String
    var parsedFirmware: FirmwareInfo?
    var board1Reading: BoardTypeReading
    var board2Reading: BoardTypeReading
    var availableRates: [Double]
}

struct DeviceSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase

    init(appState: AppState? = nil) {
        guard let appState else { return }
        if let seed = appState.deviceSettingsSeed() {
            _opticalFormatCard1 = State(initialValue: seed.opticalFormatCard1)
            _opticalFormatCard2 = State(initialValue: seed.opticalFormatCard2)
            _meterBank1Source = State(initialValue: seed.meterBank1Source)
            _meterBank2Source = State(initialValue: seed.meterBank2Source)
            _peripheralPrefix = State(initialValue: seed.peripheralPrefix)
            _deviceMode = State(initialValue: seed.deviceMode)
            _peakHoldMode = State(initialValue: seed.peakHoldMode)
            _overHoldMode = State(initialValue: seed.overHoldMode)
            _sampleRate = State(initialValue: seed.sampleRate)
            _clockSource = State(initialValue: seed.clockSource)
            _clockLocked = State(initialValue: seed.clockLocked)
            _firmwareVersion = State(initialValue: seed.firmwareVersion)
            _parsedFirmware = State(initialValue: seed.parsedFirmware)
            _board1Reading = State(initialValue: seed.board1Reading)
            _board2Reading = State(initialValue: seed.board2Reading)
            _availableRates = State(initialValue: seed.availableRates)
        } else {
            // The first open: what Maestro already knows (the status bar's
            // rate and lock, the cards read at connect).
            if let rate = appState.meterDevice?.nominalSampleRate, rate > 0 {
                _sampleRate = State(initialValue: rate)
            }
            if let locked = appState.meterDevice?.isClockLocked {
                _clockLocked = State(initialValue: appState.clockLockSuppressed ? true : locked)
            }
            if appState.activeUnit == .a {
                _board1Reading = State(initialValue: appState.primaryBoardReading)
                _board2Reading = State(initialValue: appState.secondaryBoardReading)
            }
        }
    }

    /// The text values a re-read can change, for their crossfade.
    private var fadedValues: String {
        [firmwareVersion, unitADeviceName, String(clockLocked),
         appState.connectionLabel, String(describing: board1Reading), String(describing: board2Reading),
         appState.connectionMode == .hardware ? "h" : "o"].joined(separator: "|")
    }

    private var snapshot: DeviceSettingsSnapshot {
        DeviceSettingsSnapshot(
            opticalFormatCard1: opticalFormatCard1, opticalFormatCard2: opticalFormatCard2,
            meterBank1Source: meterBank1Source, meterBank2Source: meterBank2Source,
            peripheralPrefix: peripheralPrefix, deviceMode: deviceMode,
            peakHoldMode: peakHoldMode, overHoldMode: overHoldMode,
            sampleRate: sampleRate, clockSource: clockSource, clockLocked: clockLocked,
            firmwareVersion: firmwareVersion, parsedFirmware: parsedFirmware,
            board1Reading: board1Reading, board2Reading: board2Reading,
            availableRates: availableRates)
    }

    // MARK: Read by `loadSettings` (front panel, cards, naming, mode, meter holds)

    @State private var opticalFormatCard1: UInt32? // 0=ADAT/SMUX, 1=S/PDIF; nil=unavailable
    @State private var opticalFormatCard2: UInt32?
    @State private var isWritingOpticalFormat = false
    @State private var settingsLoadGeneration = UUID()
    // meterBank picker removed — front panel bank switching is done via physical button.
    // Seeds match the daemon's own initializer: bank 1 shows analog INPUT 1-8,
    // bank 2 shows analog OUTPUT 1-8 -- inputs on the left column, outputs on the
    // right. A rack with no analog in/out is corrected by the card-aware clamp in
    // `loadSettings()` (the daemon's `ResetMeterSourceToDefault`).
    // Evidence: og_source/maestrolink/Software/SymphonyIO.cpp:181-182, 289-290, 1722-1723
    @State private var meterBank1Source: UInt32 = 1  // eMetersShowValues_AnalogInput_1_8
    @State private var meterBank2Source: UInt32 = 0  // eMetersShowValues_AnalogOutput_1_8
    @State private var peripheralPrefix: String = "A"
    /// The unit's Audio Interface Mode. Read once per load, by `loadSettings`, from
    /// the unit this page shows; also gates the clock controls (`isProToolsMode`).
    @State private var deviceMode: UInt32 = 1        // 1=Symphony
    /// Peak Hold and Over Hold. Read once per load, by `loadSettings`.
    @State private var peakHoldMode: UInt32 = 0   // 0=Off, 1=2sec, 2=Infinite
    @State private var overHoldMode: UInt32 = 0   // 0=Off, 1=2sec, 2=Infinite
    /// Whether the AIM explainer popover is showing.
    @State private var showAIMInfo = false
    /// User-editable insert names -- see `InsertLabels`. Shared across channels,
    /// which is why they are edited here rather than on an individual strip.
    private var insertLabelsJSON: String {
        appState.insertLabelsJSON(for: appState.activeUnit)
    }

    // MARK: Read by `loadProperties` (clock, firmware, boards, word clock)

    @State private var sampleRate: Double = 0
    @State private var clockSource: UInt32 = 1  // 1 = Internal (legacy eSymphonyIOClockSource enum; 0 = Unknown)
    /// A source this view put into `clockSource` from a readback, so the picker's
    /// onChange can tell it from a user selection. Same idea as `programmaticRate`.
    @State private var programmaticClockSource: UInt32?
    @State private var propertiesLoadGeneration = UUID()
    /// The two loads' late values, set together (`DeviceSettingsLateValues`).
    @State private var lateValues = DeviceSettingsLateValues()
    @State private var clockLocked: Bool = false
    @State private var firmwareVersion: String = "—"
    @State private var parsedFirmware: FirmwareInfo?
    /// Slot 1 board type WITH its provenance — detected this session, restored
    /// from cache, simulated, or genuinely unknown. Card detection (`0xA1`, a
    /// `0xC0` vendor EP0 read) currently fails on USB, so this is very often
    /// `.cached`; the panel must say so rather than presenting it as measured.
    @State private var board1Reading: BoardTypeReading = .unknown
    /// Slot 2 board type with its provenance. See `board1Reading`.
    @State private var board2Reading: BoardTypeReading = .unknown
    @State private var showCopied: Bool = false
    @State private var showPortsInfo = false
    @State private var showVBusInfo = false
    @State private var showClockStatusInfo = false
    @State private var dextActionInFlight = false
    @State private var dextActionStatus: String?
    @State private var showDextActionAlert = false
    @State private var dextAlertTitle = "ThunderBridge Driver"
    @State private var dextAlertMessage = ""
    /// Set for the whole duration of a rate write, including the windows that wait
    /// for the virtual device to follow and for a DAW to take the rate back, so the
    /// reconcile loop leaves the picker alone until the write has resolved.
    @State private var rateWriteInFlight = false
    /// Set from a rate selection until the Symphony has finished switching. The
    /// picker is disabled meanwhile: a second selection sent while the device is
    /// still switching can be dropped, or be judged "already there" against the
    /// rate the first change is about to leave.
    ///
    /// The computer reporting the new rate is not the end of the change: the
    /// Symphony's clock re-acquires after that (its relays click a moment
    /// later). Apogee's daemon treated the source as stabilized 5 seconds after
    /// a rate change (the same window as `AppState.suppressClockLockReporting`),
    /// so the picker comes back when that window ends. Same rule over USB and
    /// ThunderBridge.
    @State private var rateSettling = false
    /// The in-flight rate write, cancelled when a new selection supersedes it.
    @State private var rateWriteTask: Task<Void, Never>?
    /// Which write is the current one.
    ///
    /// A write is not instantaneous -- up to about eight seconds across the set,
    /// the follow window and the DAW watch -- and the picker stays live throughout,
    /// so a second selection can arrive while the first is still resolving. A Bool
    /// cannot express "still the current write": the superseded write's own
    /// `defer` would lower the flag while the new one was mid-flight, and its
    /// watch windows would report a rate the user had already replaced as though
    /// something else on the Mac had taken it back. Every write compares its
    /// generation before touching shared state, so a superseded one stays silent.
    @State private var rateWriteGeneration = 0

    /// A rate this view put into `sampleRate` itself, so the picker's onChange can
    /// tell it apart from one the user picked. Without it, reading the hardware's
    /// rate and showing it writes it straight back -- a pointless hardware write
    /// on every refresh, and it clears whatever the last error said.
    @State private var programmaticRate: Double?
    /// Pickers the last load changed, so their onChange knows the change came
    /// from the read, not the user (as `programmaticRate`).
    @State private var loadedByRead: [String: AnyHashable] = [:]

    // MARK: Shared

    @State private var errorMessage: String?
    /// `loadSettings` is in flight. Lowered only by the newest settings load.
    @State private var settingsLoading = true
    /// `loadProperties` is in flight. Lowered only by the newest properties load.
    @State private var propertiesLoading = true
    /// The load has lasted `PageLoading.lookDelay`: only then does the page
    /// show placeholders and grey its controls. Before, it refuses clicks.
    @State private var loadIsSlow = false

    /// True while either load is in flight.
    ///
    /// Two flags, not one: the two loads run concurrently on different triggers,
    /// and a single shared flag would let the faster one re-enable the controls
    /// while the slower one is still assigning readbacks -- which would then reach
    /// the pickers' onChange as user selections and be written to the hardware.
    private var isLoading: Bool { settingsLoading || propertiesLoading || !appState.routingHardwareAvailable }

    /// Whether the grey placeholder skeleton shows. With no hardware the load
    /// never finishes, so the page shows its last values (or dashes) with the
    /// controls disabled instead of looking stuck. Maestro 2 had no device
    /// settings page without a device
    /// (`og_source/maestro2/App/Controllers/APSystemSymphonySetupViewController.m:67-70`
    /// disables the controls rather than redacting them).
    private var showsPlaceholder: Bool {
        (settingsLoading || propertiesLoading) && appState.routingHardwareAvailable && loadIsSlow
    }
    /// Disabled-looking only for a slow load; see `PageLoading`.
    private var showsLoadingLook: Bool { isLoading && loadIsSlow }

    /// Hover text for the AIM info button — the one fact that matters at a glance.
    private static let aimExplainer =
        "The Symphony I/O runs in one of four Audio Interface Modes at a time. "
        + "The mode can only be changed on the unit itself, not from this app."

    private let deviceModeNames: [UInt32: String] = [
        0: "DFU", 1: "Symphony", 2: "Standalone",
        3: "Pro Tools HD", 4: "USB Audio 16ch",
        5: "USB Audio 32ch", 6: "USB Audio 8ch"
    ]

    // P3F-52: eMaestroEnum_MetersShowValues — source options for each front panel meter bank.
    // Evidence: og_source/generic/mAEstroTypes.h lines 17-39
    /// In the original's order, inputs before outputs: its radio column read
    /// Analog In, Analog Out, Digital In, Digital Out from the top
    /// (`og_source/maestro2/App/Views/APDevice16ChannelMetersView.xib`, label
    /// frames y 165, 146, 127, 108). Only the order shown; each row sends its
    /// own value.
    private let allMeterSourceOptions: [(UInt32, String)] = [
        (1, "Analog In 1-8"),
        (0, "Analog Out 1-8"),
        (3, "Digital In 1-8"),
        (2, "Digital Out 1-8"),
        (5, "Analog In 9-16"),
        (4, "Analog Out 9-16"),
        (7, "Digital In 9-16"),
        (6, "Digital Out 9-16"),
    ]

    /// The installed cards' layout — capability gating on this page comes from here.
    private var layout: CardLayout { appState.unitCardLayout }

    /// The optical format selector follows the direction provided by the card.
    /// AD16 is output-only, so reading `opticalInFormat` for that slot reports
    /// an unavailable value even though the card's optical output is present.
    /// Cards with optical input keep the legacy input selector; output-only
    /// cards use the matching output selector.
    private func opticalFormatSelector(card: UInt32) -> AudioPropertySelector {
        let board = layout.card(atSlot: Int(card))
        return board.opticalFormatUsesInput ? .opticalInFormat : .opticalOutFormat
    }

    private var settingsLoadID: DeviceSettingsLoadID {
        DeviceSettingsLoadID(reloadToken: appState.viewReloadToken,
                             cardLayoutToken: appState.cardLayoutToken,
                             deviceID: appState.unitDevice.map(ObjectIdentifier.init))
    }

    /// Meter bank sources the installed cards can actually feed. A 16x16 has no
    /// digital channels, so "Digital In/Out" meters nothing; an A16 IP has no
    /// analog outputs at all.
    private var meterSourceOptions: [(UInt32, String)] {
        let available = allMeterSourceOptions.filter { layout.hasMeterSource($0.0) }
        return available.isEmpty ? allMeterSourceOptions : available
    }

    /// The original exposed this popup only when more than one monitor device
    /// existed (`og_source/maestro2/App/Controllers/
    /// APSystemKeyboardVolumeControlViewController.m:48-83`).
    private var hasTwoMonitorDevices: Bool {
        SymphonyExtendedSelectors.supported(by: appState.servingDextBuild)
            && appState.transportType == .thunderbolt
            && appState.portSelection.selection == .ports1And2
            && appState.unitB?.setupComplete == true
    }

    /// Two Symphony I/Os are shown (the Unit A / Unit B picker is up), so the
    /// settings that are not per unit say so in their section footer.
    private var showsBothUnitsFooter: Bool { appState.unitPickerVisible }

    // Keys 1-5 are the legacy eSymphonyIOClockSource enum values (SymphonyIOVendorSpecific.h:857-865),
    // sent verbatim as ClockMode pData[0]. The old dict was off-by-one with invented digital
    // "sources" (AES/EBU, S/PDIF, ADAT, Optical S/PDIF are board sub-sources, not clock sources).
    // Each board's inputs are listed one by one with their own keys; see `ClockSourceMenu`.
    //
    // Over USB the Symphony runs on its internal clock only: Apogee's software
    // offered no other source in the USB interface mode
    // (`og_source/maestrolink/Software/SymphonyIO.cpp:1735-1738, 1754-1755`), and
    // its daemon treated any other reading as Internal (`:6465-6466`). Offering
    // Word Clock or IO Board here sent the unit choices it does not act on.
    // Over ThunderBridge each fitted board is offered as its own inputs (coax,
    // AES pairs, optical), as Apogee's software did in the Symphony mode. The
    // optical row's name follows the rate and the board's optical format.
    /// As the status bar's: the unit's own lock state where it reports one.
    private var shownClockLocked: Bool {
        if appState.clockLockSuppressed { return true }
        return ClockStatusRule.shownLocked(isUSB: appState.transportType == .usb,
                                           reported: appState.reportedClockLocked ?? clockLocked)
    }

    private var clockSourceChoices: [ClockSourceChoice] {
        appState.clockSourceChoices(sampleRate: sampleRate > 0 ? sampleRate : nil)
    }

    /// A second Symphony I/O on port 2 takes its clock from unit A through
    /// Loop Sync, so unit A cannot take Loop Sync itself.
    private var unitBFollowsUnitA: Bool { appState.unitBFollowsUnitA }

    /// Fallback rates shown when device doesn't report available rates.
    private static let defaultRates: [Double] = [
        44100, 48000, 88200, 96000, 176400, 192000
    ]

    /// Rates queried from the actual device — updated in loadStatus().
    @State private var availableRates: [Double] = defaultRates

    /// The original Over Hold popup offered only the three choices below.
    private var peakHoldOptions: [(UInt32, String)] {
        MeterDisplaySettings.PeakHoldMode.allCases.map { ($0.wireValue, $0.rawValue) }
    }

    private var overHoldOptions: [(UInt32, String)] {
        MeterDisplaySettings.OverHoldMode.userFacingCases.map { ($0.wireValue, $0.rawValue) }
    }

    /// Port 2's converters are listed with port 1's (from the driver's
    /// converter report), so the two-port rows leave their unit lines out.
    private var port2UnitsListedAbove: Bool {
        appState.converterSystem?.source == .driver && appState.converterSystem?.port2Counted == true
    }

    /// Volume Keys is shown when there is something to choose: the unit
    /// (two Symphony I/Os at 64 channels) or the output the keys move.
    private var showsVolumeKeys: Bool {
        !appState.isControlOnlyUnit &&
            (hasTwoMonitorDevices || appState.keyboardVolumeOutputAvailable || appState.keyboardVolumeUnavailableReason != nil)
    }

    /// While Maestro is still looking, or the USB helper's version is not
    /// read yet, Volume Keys may be about to appear: its place is kept so the
    /// sections below do not move when it does (owner, 2026-12-19).
    private var reservesVolumeKeys: Bool {
        guard !appState.isControlOnlyUnit else { return false }
        if !appState.launchRevealed { return true }
        return appState.connectionMode == .hardware && appState.device is XPCDeviceConnection
            && !appState.usbHelperVersionKnown
    }

    /// The unit whose outputs the Audio Output pop-up lists: the one chosen
    /// as Peripheral, as in the original; unit A when there is one unit.
    private var volumeKeysUnit: DeviceUnit { hasTwoMonitorDevices ? appState.monitorDevice : .a }

    /// Is the device in Pro Tools HD mode?
    private var isProToolsMode: Bool { deviceMode == 3 }

    var body: some View {
        if let session = appState.controlOnlySettingsSession, let page = ControlOnlyPage(appState, session: session),
           appState.controlOnlyPair == nil || page.readyForDisplay {
            #if DEBUG
            let _ = DrawnControls.settings?(page)
            #endif
            settingsForm(page)
                .disabled(appState.hardwareWritesSuspended)
                .allowsHitTesting(!page.session.busy)   // no grey flash on every edit
        } else if appState.controlOnlyPair != nil {
            ControlOnlyWaitingView(state: appState, slot: appState.selectedUnit)
        } else {
            audioSettings
        }
    }

    private static let bankHelp = "Choose which inputs or outputs this front-panel meter bank shows."
    private static let peakHelp = "How long peak indications are held, on Maestro's meters and the Symphony's front panel."
    private static let overHelp = "How long over indications are held, on Maestro's meters and the Symphony's front panel."
    private static let opticalHelp = "Choose whether this card's optical ports use ADAT/SMUX or S/PDIF format."

    @ViewBuilder private func controlPicker(_ page: ControlOnlyPage, _ key: ControlOnlyKey, _ title: String) -> some View {
        if let row = page.settings[key] {
            settingsPicker(title, selection: Binding(get: { row.value }, set: { page.edit(row, to: $0) }),
                           choices: row.choices)
        }
    }

    private func settingsPicker<Value: Hashable>(_ title: String, selection: Binding<Value>,
                                                 choices: [(Value, String)]) -> some View {
        Picker(title, selection: selection.appliedAfterMenuCloses()) {
            ForEach(choices, id: \.0) { value, name in Text(name).tag(value) }
        }
    }

    /// A section with no rows would leave its heading on its own: a unit that
    /// has not answered yet, or has stopped answering, has no settings to show.
    static func showsClock(_ page: ControlOnlyPage?) -> Bool {
        guard let page else { return true }
        return page.session.clock?.measuredRate != nil || page.clockSource != nil || page.settings[.loopSync] != nil
    }

    static func showsFrontPanel(_ page: ControlOnlyPage?) -> Bool {
        guard let page else { return true }
        return [ControlOnlyKey.bank(1), .bank(2), .peakHold, .overHold].contains { page.settings[$0] != nil }
    }

    /// Who sets the clock, rate and routing in Pro Tools HD and Standalone
    /// modes. Above the form: a grouped Form on macOS ignores
    /// listRowBackground, and draws the heading after a header-only section small.
    /// Tint and border as `OriginalApogeeDriversWarning`.
    private var controlOnlyNote: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(.blue)
            // No fixedSize: measured at no width it makes the window taller.
            Text(appState.controlOnlySettingsCaption)
                .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            SeeHelpLink(section: .proToolsHD, appState: appState, popover: .constant(false), label: "Learn more")
                .fixedSize()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(Color.blue.opacity(0.45), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    private func settingsForm(_ page: ControlOnlyPage?) -> some View {
        settingsSections(page)
            .safeAreaInset(edge: .top, spacing: 0) {
                if page != nil { controlOnlyNote.padding(.bottom, 4).background(RackPalette.page) }
            }
        .navigationTitle("Device Settings")
    }

    private func settingsSections(_ page: ControlOnlyPage?) -> some View {
        Form {
            // Above everything, and never greyed out by a load: this is the one
            // thing on the page that may explain why the rest misbehaves.
            if page == nil, let found = appState.originalApogeeDrivers, !found.isEmpty {
                OriginalApogeeDriversWarning(finding: found, conflict: appState.apogeeDriverConflict)
                    .unredacted()
            }
            if Self.showsClock(page) { clockSection(page) }
            connectionSection
            vbusSection
            if showsVolumeKeys || reservesVolumeKeys { volumeKeysSection }
            if Self.showsFrontPanel(page) { frontPanelSection(page) }
            cardsSection(page)
            if page == nil {
                namingSection
                infoSection
            } else if let page {
                controlOnlyInfoSection(page)
            }

            if page == nil, let error = errorMessage {
                Section("Status") {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        // The page colour behind every page (`ContentView`), not the form's own.
        .scrollContentBackground(.hidden)
    }

    private var audioSettings: some View {
        settingsForm(nil)
        .redacted(reason: showsPlaceholder ? .placeholder : [])
        // Redaction is cosmetic -- it greys the content out and still delivers every
        // click. Combined with the `guard !isLoading` in each onChange, that silently
        // THREW AWAY the user's change: the picker moved to the new value, nothing was
        // written, and the load had already taken its reading so nothing corrected the
        // picker back. Reported as "sometimes it doesn't fire and the app shows the new
        // rate while the device stays on the old one". The window is not small -- the
        // loaders wait up to 30 s for hardware init and then do USB reads that fail
        // slowly. Placeholder content must not be operable.
        //
        // .disabled is therefore on the hardware-backed Sections individually rather
        // than on the Form: disabling the Form also inerts the app-side preferences
        // and Rescan, and Rescan is exactly what someone reaches for during a load
        // that is taking 30 s. Only the controls whose onChange would drop the write
        // need to refuse the click.
        .animation(.easeIn(duration: 0.15), value: showsLoadingLook)
        // A re-read that changes a shown value (device name, firmware,
        // clock status, cards) crossfades it, as the status bar does.
        .animation(StatusFade.animation, value: fadedValues)
        .task(id: isLoading) {
            guard isLoading else { loadIsSlow = false; return }
            try? await Task.sleep(for: PageLoading.lookDelay)
            if !Task.isCancelled { loadIsSlow = true }
        }
        // Two loads, each on the trigger it always had. `settingsLoadID` includes
        // `viewReloadToken`, so every read that moved to `loadSettings` still runs
        // on each trigger it ran on before, and nothing is read twice.
        .task(id: settingsLoadID) {
            await loadSettings()
        }
        .task(id: appState.viewReloadToken) {
            await loadProperties()
        }
        .task { await reconcileSampleRate() }
        // Same reason as the About box: pick up an activation that finished after launch.
        .onAppear {
            appState.refreshInstalledDexts()
            appState.refreshOriginalApogeeDrivers()
            if let status = SystemExtensionInstaller.shared.lastStatus {
                presentDextStatus(status, showAlert: true)
            }
            SystemExtensionInstaller.shared.onStatusChange = { status in
                presentDextStatus(status, showAlert: true)
                dextActionInFlight = false
                appState.refreshInstalledDexts()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            // The user may have enabled or disabled the extension in System Settings
            // while Maestro remained open. Refresh the database when we return so the
            // row and action link never require a relaunch to become accurate.
            appState.refreshInstalledDexts()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            // Loop Sync's measured lock has to be asked for: each read is a
            // ClockRateAndLock query to both units, and it is also the retry for
            // restoring saved Loop Sync settings. Only with two Symphony I/Os at
            // 64 channels, and only while this page is in front.
            // The driver list is not refreshed here: the app-wide loop in
            // AppShell already does that every two seconds whatever is on
            // screen, including while System Settings shows its sheet.
            while !Task.isCancelled {
                if appState.loopSyncVisible { await appState.refreshLoopSync() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .alert(dextAlertTitle, isPresented: $showDextActionAlert) {
            switch dextAlertTitle {
            case "Enable the Maestro ThunderBridge Driver Extension", "Maestro ThunderBridge Driver Extension Setup Failed":
                Button("Open Driver Extensions…", action: openDriverExtensions)
                Button("Later", role: .cancel) { }
            default:
                Button("OK", role: .cancel) { }
            }
        } message: {
            Text(dextAlertMessage)
        }
    }

    // MARK: - Sections, in page order

    // P3F-21: Mode-aware Clock section
    @ViewBuilder private func clockSection(_ page: ControlOnlyPage?) -> some View {
        Section {
            if let page {
                if let rate = page.session.clock?.measuredRate {
                    LabeledContent("Sample Rate", value: formatSampleRate(Double(rate)))
                }
                if let source = page.clockSource {
                    LabeledContent("Clock Source", value: source)
                }
                if let row = page.settings[.loopSync] {
                    Toggle(isOn: Binding(get: { row.value == 0 }, set: { page.edit(row, to: $0 ? 0 : 1) })) {
                        InfoLabel(title: row.id, paragraphs: LoopSyncInfo.hdParagraphs, helpSection: .clock, appState: appState)
                    }
                    .maestroHelp(LoopSyncInfo.toggleHelp)
                }
            } else if appState.activeUnit == .b, let unitB = appState.unitB {
                if appState.loopSyncVisible {
                    LoopSyncControls(appState: appState)
                } else {
                    LabeledContent("Clock Source", value: unitB.clockSourceName)
                }
                LabeledContent("Sample Rate", value: formatSampleRate(sampleRate))
            } else {
                Group {
                    // Sample Rate first, then Clock Source, then Loop Sync.
                    Picker("Sample Rate", selection: $sampleRate.appliedAfterMenuCloses()) {
                        if availableRates.isEmpty {
                            // Keep the initial 0-valued selection valid while the
                            // asynchronous device query is still in flight.
                            Text("Loading…").tag(0.0)
                        } else {
                            ForEach(availableRates, id: \.self) { rate in
                                Text(formatSampleRate(rate)).tag(rate)
                            }
                        }
                    }
                    .disabled(showsLoadingLook || isProToolsMode || rateSettling || appState.hardwareWritesSuspended)
                    .allowsHitTesting(!isLoading)
                    .accessibilityRespondsToUserInteraction(!isLoading)
                    .maestroHelp("Set the Symphony's sample rate. An audio application with a session open, such as a DAW, may set its own rate instead.")
                    .onChange(of: sampleRate) { _, newRate in
                        // Our own assignment, not the user's. This is checked BEFORE
                        // the loading guard and the marker is always consumed: the
                        // first load sets the rate while `isLoading` is true, and
                        // returning at that guard first left the marker armed at the
                        // launch rate, where it swallowed the user's first deliberate
                        // return to that rate (the pick showed, nothing was sent, and
                        // the picker snapped back two seconds later).
                        let mine = programmaticRate
                        programmaticRate = nil
                        if let mine, abs(mine - newRate) < 1.0 { return }
                        guard !isLoading, !appState.hardwareWritesSuspended else { return }
                        // One writer at a time, and the flag goes up HERE rather than
                        // inside the task: between this closure and the task's first
                        // line the reconcile loop could otherwise get a turn, read the
                        // not-yet-changed hardware, and snap the picker back.
                        rateWriteTask?.cancel()
                        rateWriteInFlight = true
                        rateSettling = true
                        rateWriteGeneration += 1
                        let generation = rateWriteGeneration
                        rateWriteTask = Task {
                            await writeSampleRate(newRate, generation: generation)
                        }
                    }

                    // The non-master's source is dictated by the topology.
                    if appState.loopSyncState?.settings.effectiveMaster == .b {
                        LabeledContent("Clock Source", value: "Loop Sync")
                    } else {
                        // The info button is the label, outside the menu, so it
                        // works while the menu is disabled (Pro Tools HD mode).
                        // With one source (USB: Internal only) there is nothing
                        // to choose, so it is plain text, not a menu of one
                        // (owner, 2026-12-18).
                        LabeledContent {
                            if clockSourceChoices.count == 1, let only = clockSourceChoices.first {
                                Text(only.name)
                                    .foregroundStyle(.secondary)
                                    .maestroHelp("Over USB the Symphony runs on its internal clock.")
                            } else {
                                Picker("Clock Source", selection: $clockSource.appliedAfterMenuCloses()) {
                                    ForEach(clockSourceChoices) { choice in
                                        Text(choice.name).tag(choice.id)
                                    }
                                }
                                .labelsHidden()
                                .disabled(isProToolsMode)
                                .maestroHelp("Where the Symphony takes its clock from: Internal (its own crystal), Word Clock (the rear-panel BNC input), or a card's digital input.")
                            }
                        } label: {
                            InfoLabel(title: "Clock Source", paragraphs: SettingsInfoText.clockSource,
                                      helpSection: .clock, appState: appState)
                        }
                        .onChange(of: clockSource) { _, newSource in
                            guard !isLoading else { return }
                            // A readback, not a selection: do not send the device the
                            // value it just reported.
                            if programmaticClockSource == newSource {
                                programmaticClockSource = nil
                                return
                            }
                            programmaticClockSource = nil
                            Task { await writeClockSource(newSource) }
                        }
                        // The source changed outside this menu (Audio MIDI Setup, a
                        // DAW, the driver): show it, and do not send it back.
                        .onChange(of: appState.reportedClockSource) { _, reported in
                            guard !isLoading, !appState.convertersIdentified, let reported,
                                  let row = ClockSourceMenu.row(for: reported, in: clockSourceChoices),
                                  row != clockSource else { return }
                            programmaticClockSource = row
                            clockSource = row
                        }
                        // The rows change when the board types arrive or a card
                        // changes. Keep the selection on the row for the same source
                        // (IO Board 1 <-> AES 1-2) instead of a tag with no row, and
                        // do not send it: nothing was chosen.
                        .onChange(of: clockSourceChoices.map(\.id)) { _, ids in
                            guard !ids.contains(clockSource),
                                  let row = ClockSourceMenu.row(for: clockSource, in: clockSourceChoices),
                                  row != clockSource else { return }
                            programmaticClockSource = row
                            clockSource = row
                        }
                    }
                    if unitBFollowsUnitA && appState.loopSyncState?.settings.effectiveMaster != .b {
                        Text(ClockSourceMenu.loopSyncUnavailableNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if appState.loopSyncVisible {
                        LoopSyncControls(appState: appState)
                    } else if reservesLoopSync {
                        LabeledContent("Use Loop Sync") { Text("—").foregroundStyle(.secondary) }
                        LabeledContent("Configured Role") { Text("—").foregroundStyle(.secondary) }
                        LabeledContent("Clock Status") { Text("—").foregroundStyle(.secondary) }
                    }

                    if isProToolsMode {
                        Text("Clock settings are controlled by Pro Tools")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }

                    // Single-unit status keeps its existing read path.
                    if !appState.loopSyncVisible && !reservesLoopSync {
                        HStack {
                            // The info button beside its label, as on every
                            // other row (owner, 2026-12-17).
                            HStack(spacing: 6) {
                                Text("Clock Status")
                                Button { showClockStatusInfo.toggle() } label: {
                                    Image(systemName: "info.circle")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("About Clock Status")
                                .maestroHelp("Explain Ready and Clock Mismatch.")
                                // Same look as the Ports and Audio Interface
                                // Mode pop-ups: left-aligned (the row's trailing
                                // alignment would otherwise carry into it).
                                .popover(isPresented: $showClockStatusInfo, arrowEdge: .bottom) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        ForEach(PortStatusMessage.clockInfoParagraphs, id: \.self) { paragraph in
                                            Text(LocalizedStringKey(paragraph))
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        SeeHelpLink(section: .clock, appState: appState, popover: $showClockStatusInfo)
                                    }
                                    .font(.callout)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(width: 340, alignment: .leading)
                                    .padding(14)
                                }
                            }
                            Spacer()
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(!appState.routingHardwareAvailable ? Color.gray : shownClockLocked ? .green : .red)
                                    .frame(width: 8, height: 8)
                                Text(!appState.routingHardwareAvailable ? "—" : PortStatusMessage.clock(locked: shownClockLocked))   // Apogee's wording (SymphonyIO.cpp:2961-2968)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .disabled(showsLoadingLook)
                .allowsHitTesting(!isLoading)
                .accessibilityRespondsToUserInteraction(!isLoading)
            }
        } header: {
            Text("Clock")
        } footer: {
            if showsBothUnitsFooter { Text("Applies to both units.") }
        }
    }

    /// Unit A's name: the connected unit's model, else what the firmware read
    /// said, else the name that read will give (Symphony I/O over
    /// ThunderBridge, the USB product name otherwise), as
    /// `deviceInfoReportForDiagnostics` does.
    var unitADeviceName: String {
        if let model = appState.connectedUnit?.modelName { return model }
        guard let device = appState.device else { return parsedFirmware?.deviceName ?? "—" }
        // Over ThunderBridge it is always Symphony I/O, from the first frame:
        // the connection's identifier still reads "Symphony I/O : USB Audio",
        // which showed until the firmware read replaced it (owner, 2026-12-19).
        if appState.transportType == .thunderbolt || device is ThunderboltDeviceConnection { return "Symphony I/O" }
        return parsedFirmware?.deviceName ?? device.identifier.displayName
    }

    /// The Symphony Source row is kept (with "—") while the page loads on
    /// ThunderBridge with a driver that has the selector, until the driver's
    /// answer is in.
    private var reservesSymphonySource: Bool {
        appState.layoutTransport == .thunderbolt && appState.activeUnit == .a && (isLoading || appState.layoutPending)
            && (appState.servingDextBuild == nil || SymphonyExtendedSelectors.supported(by: appState.servingDextBuild))
    }

    /// ThunderBridge and PCIe rows that are not there yet are kept with "—"
    /// while the page settles, for the transport Maestro was on last time
    /// at launch (`AppState.layoutTransport`), so the page does not grow
    /// and push everything down when they arrive (owner, 2026-12-19).
    private var reservesThunderboltRows: Bool {
        appState.layoutTransport == .thunderbolt && appState.activeUnit == .a
            && !appState.isControlOnlyUnit && (isLoading || appState.layoutPending)
    }

    /// Loop Sync's three rows, kept until the driver's answer is in.
    private var reservesLoopSync: Bool {
        reservesThunderboltRows && !appState.loopSyncVisible
            && (appState.servingDextBuild == nil || SymphonyExtendedSelectors.supported(by: appState.servingDextBuild))
    }

    @ViewBuilder private var connectionSection: some View {
        Section("Connection") {
            if appState.isControlOnlyUnit {
                LabeledContent("Device Name", value: appState.controlOnlyDeviceName)
                LabeledContent("Connection", value: ConnectionLabel.text(isThunderbolt: false, pciIdentifier: nil) + " (control only)")
                if appState.connectionMode == .hardware { rescanButton }
            } else if appState.connectionMode == .hardware {
                if appState.activeUnit == .b {
                    LabeledContent("Device Name", value: "Symphony I/O")
                    LabeledContent("Connection", value: appState.connectionLabel)
                } else {
                    // The name is known before the firmware is read (the
                    // same name the read gives), so it is there when the page
                    // opens instead of appearing after it (owner, 2026-12-19).
                    LabeledContent("Device Name", value: unitADeviceName)
                    LabeledContent("Connection", value: appState.connectionLabel)
                }

                // EXPERIMENT (64 channels): only with a driver that reports
                // the two-port experiment on.
                // Stage 2: the same setting Audio MIDI Setup shows as
                // "Source" (named after the device there, for the Sound
                // menu), with plain labels here. Shown only when the
                // device publishes it. Its port-2 detail rows are in Info.
                if let port2 = appState.secondPortState, appState.portSelection.selection != nil {
                    let shown = PortsPresentation(model: appState.portSelection, state: port2,
                                                   convertersOnPort1: appState.convertersOnPort1)
                    LabeledContent {
                        HStack(spacing: 6) {
                            if shown.isChecking {
                                ProgressView().controlSize(.small)
                            }
                            // The menu can show the pending choice independently
                            // of the channel count Core Audio currently publishes.
                            Menu {
                                ForEach(PortSelection.allCases) { choice in
                                    Button {
                                        appState.choosePortSelection(choice)
                                    } label: {
                                        if choice == shown.shownSelection {
                                            Label(choice.pickerLabel, systemImage: "checkmark")
                                        } else {
                                            Text(choice.pickerLabel)
                                        }
                                    }
                                }
                            } label: {
                                Text(shown.shownSelection.pickerLabel)
                            }
                            .accessibilityLabel("Symphony Source")
                            .fixedSize()
                            .maestroHelp("Choose 32 channels or 64 channels from two Symphony I/Os.")
                            .disabled(!appState.portSelection.canChoose)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("Symphony Source")
                                Button { showPortsInfo.toggle() } label: {
                                    Image(systemName: "info.circle")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("About Ports")
                                .maestroHelp("Explain the available channel counts.")
                                // Same look as the Audio Interface Mode popover:
                                // left-aligned (the row's trailing alignment
                                // would otherwise carry into the popover).
                                .popover(isPresented: $showPortsInfo, arrowEdge: .bottom) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(PortSelection.infoText(convertersOnPort1: appState.convertersOnPort1))
                                        SeeHelpLink(section: .twoUnits, appState: appState, popover: $showPortsInfo)
                                    }
                                    .font(.callout)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(width: 340, alignment: .leading)
                                    .padding(14)
                                }
                        }
                    }
                    // No explanation lines under the row: the ⓘ popover explains
                    // the choices, and the lines made the section grow as the
                    // page loaded (owner, 2026-12-19).
                    if let status = shown.statusLine {
                        Group {
                            if shown.statusIsRefusal {
                                // A refused request: stands apart in orange.
                                Label(status, systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            } else {
                                Text(status)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } else if reservesSymphonySource {
                    // Kept while the page loads on ThunderBridge, so the
                    // section does not grow when the menu arrives.
                    LabeledContent("Symphony Source") { Text("—").foregroundStyle(.secondary) }
                }

                rescanButton
            } else if appState.connectionMode == .simulated, let unit = appState.connectedUnit {
                // Converter simulation: the same rows a real converter gets.
                LabeledContent("Device Name", value: unit.modelName ?? "Unknown unit")
                LabeledContent("Connection", value: "Converter simulation — no hardware")
            } else if appState.connectionMode == .simulated, appState.cardSimulation != nil {
                // Card-simulation harness: say so, so a screenshot of this
                // page is self-describing.
                LabeledContent("Device Name", value: "Symphony I/O (simulated)")
                LabeledContent("Connection", value: "Card simulation — no hardware")
            } else if !appState.launchRevealed {
                // Still looking at launch: the connected layout, so nothing
                // below moves when the Symphony is found; only the text
                // changes. "Connecting…" as the sidebar badge says.
                LabeledContent("Device Name", value: "—")
                LabeledContent("Connection", value: "Connecting…")
                if reservesSymphonySource {
                    LabeledContent("Symphony Source") { Text("—").foregroundStyle(.secondary) }
                }
                Button("Rescan") {}
                    .disabled(true)
            } else {
                LabeledContent("Connection", value: "Offline")
            }
        }
    }

    private var rescanButton: some View {
        Button("Rescan") {
            Task { await appState.reconnectHardware() }
        }
        .maestroHelp("Re-establish the link to Symphony and rebuild the audio "
              + "path. Same as File > Rescan (⌘R).")
    }

    // The original's System Setup › "VBus" pop-up
    // (og_source/symphonymk1/ext/maestro2/App/Views/
    // APSystemSymphonySetupView.xib:131-230, the label at :283), in its own
    // section after Connection. ThunderBridge and the PCIe card only.
    @ViewBuilder private var vbusSection: some View {
        if appState.vbusShown {
            let reason = appState.vbusUnavailableReason
            let choice = appState.vbusChoice
            let status = reason == nil ? appState.vbusStatusLine : nil
            let note = reason == nil ? appState.vbusReopenNote : nil
            Section("VBus") {
                LabeledContent {
                    Picker("VBus", selection: Binding(
                        get: { reason == nil ? choice : VBusChannels.none },
                        set: { appState.chooseVBus($0) }
                    ).appliedAfterMenuCloses()) {
                        ForEach(VBusChannels.allCases) { entry in
                            Text(entry.label).tag(entry)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .maestroHelp("Add virtual channels for sending audio between applications.")
                    .disabled(reason != nil || !appState.vbusDriverSupports)
                } label: {
                    HStack(spacing: 6) {
                        Text("VBus")
                        Button { showVBusInfo.toggle() } label: {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(VBusChannels.infoTitle)
                        .maestroHelp("Explain VBus.")
                        // Same look as the Ports and Clock Status popovers:
                        // left-aligned, with Apogee's article as a link.
                        .popover(isPresented: $showVBusInfo, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(VBusChannels.infoTitle)
                                    .font(.headline)
                                ForEach(VBusChannels.infoParagraphs, id: \.self) { paragraph in
                                    Text(paragraph)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                Link(VBusChannels.apogeeArticleTitle, destination: VBusChannels.apogeeArticleURL)
                                SeeHelpLink(section: .vbus, appState: appState, popover: $showVBusInfo)
                            }
                            .font(.callout)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 340, alignment: .leading)
                            .padding(14)
                        }
                    }
                }
                if let range = appState.vbusDeviceChannels {
                    LabeledContent("Device channels", value: range)
                }
                if reason != nil || status != nil || note != nil {
                    VStack(alignment: .leading, spacing: 2) {
                        if let reason {
                            Label(reason, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        if let status {
                            Text(status)
                        }
                        // Same caution style as the Ports message for a
                        // refused 64 channels.
                        if let note {
                            Label(note, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, status == nil ? 0 : 4)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        } else if reservesThunderboltRows {
            // Kept while the page settles (`reservesThunderboltRows`).
            Section("VBus") {
                LabeledContent("VBus") { Text("—").foregroundStyle(.secondary) }
            }
        }
    }

    // The original's "Keyboard Volume Control": Peripheral (hidden with one
    // monitor device or none) and Audio Output
    // (og_source/symphonymk1/ext/maestro2/App/Controllers/
    // APSystemKeyboardVolumeControlViewController.m:41-84; the labels are in
    // Views/APSystemKeyboardVolumeControlView.xib:175, 210, 233).
    @ViewBuilder private var volumeKeysSection: some View {
        let unit = volumeKeysUnit
        let output = appState.keyboardVolumeOutput(for: unit)
        let speakerMode = appState.keyboardVolumeSpeakerMode(for: unit)
        Section {
            if !showsVolumeKeys {
                // Kept in place while it may be about to appear
                // (`reservesVolumeKeys`): the real row's height, no clicks.
                Picker(selection: .constant(0)) {
                    Text("—").tag(0)
                } label: {
                    InfoLabel(title: "Audio Output", paragraphs: SettingsInfoText.audioOutput,
                              helpSection: .volumeKeys, appState: appState)
                }
                .pickerStyle(.menu)
                .allowsHitTesting(false)
            }
            if hasTwoMonitorDevices {
                Picker("Peripheral", selection: Binding(
                    get: { appState.monitorDevice },
                    set: { unit in
                        guard unit != appState.monitorDevice else { return }
                        appState.chooseMonitorDevice(unit)
                        appState.markSetupEdited(.deviceSettings)
                    }
                ).appliedAfterMenuCloses()) {
                    Text(KeyboardVolumeOutput.peripheralName(prefix: appState.peripheralPrefix, name: "Symphony I/O"))
                        .tag(DeviceUnit.a)
                    Text(KeyboardVolumeOutput.peripheralName(prefix: appState.unitBPeripheralPrefix, name: "Symphony I/O"))
                        .tag(DeviceUnit.b)
                }
                .pickerStyle(.menu)
                .maestroHelp("Which Symphony I/O the Mac's volume and mute keys control.")
            }
            if appState.keyboardVolumeOutputAvailable {
                Picker(selection: Binding(
                    get: { appState.keyboardVolumeOutput(for: unit) },
                    set: { output in
                        guard output != appState.keyboardVolumeOutput(for: unit) else { return }
                        appState.chooseKeyboardVolumeOutput(output, unit: unit)
                        appState.markSetupEdited(.deviceSettings)
                    }
                ).appliedAfterMenuCloses()) {
                    ForEach(appState.keyboardVolumeEntries(for: unit), id: \.self) { entry in
                        Text(entry.label(speakerMode: speakerMode)).tag(entry)
                    }
                } label: {
                    InfoLabel(title: "Audio Output", paragraphs: SettingsInfoText.audioOutput,
                              helpSection: .volumeKeys, appState: appState)
                }
                .pickerStyle(.menu)
                .maestroHelp(appState.converterVolumeKeys
                    ? "What the Mac's volume and mute keys control: the level of Mixer 1, or nothing."
                    : "Which output the Mac's volume and mute keys control.")
            } else if appState.keyboardVolumeUnavailableReason != nil {
                // An older USB helper: the keys move the speaker, and that is shown.
                Picker("Audio Output", selection: .constant(KeyboardVolumeOutput.speakers)) {
                    Text(KeyboardVolumeOutput.speakers.label(speakerMode: appState.speakerOutputMode))
                        .tag(KeyboardVolumeOutput.speakers)
                }
                .pickerStyle(.menu)
                .disabled(true)
            }
        } header: {
            Text("Volume Keys")
        } footer: {
            if let reason = appState.keyboardVolumeUnavailableReason {
                Text(reason)
            } else if appState.keyboardVolumeOutputAvailable {
                if output == .speakers, output.keysDoNothing(speakerMode: speakerMode) {
                    Text("With Analog Out Format set to Line on the Output page, the volume keys do not change a level with Speaker chosen; the mute key still mutes the speaker output. Choose Headphone 1 or Headphone 2 to control a headphone.")
                } else if output == .mixer1Level {
                    Text("The keys turn Mixer 1 down and up. It is heard only on outputs fed from Mixer 1 in Output Routing.")
                } else if output == .none {
                    Text("The volume keys do nothing, and Mixer 1 is not turned down by them.")
                }
            }
        }
        .task(id: unit) {
            if unit == .b { await appState.refreshUnitBSpeakerMode() }
        }
    }

    // P3F-52: Front panel meter bank sources, and the meter hold times. One
    // section: the User's Guide's front-panel meter view (p. 65 item 2) and
    // the Peak/Over hold times (p. 77) used to sit on two different pages.
    // Clearing meters is on the toolbar as Clear Meters (Cmd+K), which is also
    // where Apogee puts it.
    @ViewBuilder private func frontPanelSection(_ page: ControlOnlyPage?) -> some View {
        Section("Front Panel") {
            if let page {
                controlPicker(page, .bank(1), "Bank 1 Source").maestroHelp(Self.bankHelp)
                controlPicker(page, .bank(2), "Bank 2 Source").maestroHelp(Self.bankHelp)
                controlPicker(page, .peakHold, "Peak Hold").maestroHelp(Self.peakHelp)
                controlPicker(page, .overHold, "Over Hold").maestroHelp(Self.overHelp)
            } else {
                // P3F-52: Per-bank source selection (eMaestroEnum_MetersShowValues).
                // Element 1 = bank 1, element 2 = bank 2.
                // Evidence: og_source/generic/mAEstroTypes.h:17-39,
                //           og_source/maestro2/App/Controllers/APDeviceMetersViewController.m:205-246
                settingsPicker("Bank 1 Source", selection: $meterBank1Source, choices: meterSourceOptions)
                .maestroHelp(Self.bankHelp)
                .onChange(of: meterBank1Source) { _, newValue in
                    // The load set this value (`loadedByRead`); not the user's choice. A
                    // different value is, even if a mark was left behind. Checked first.
                    guard loadedByRead.removeValue(forKey: "bank1") != AnyHashable(newValue) else { return }
                    guard !isLoading else { return }
                    Task {
                        await writeProperty(.metersShowInput, element: 1, value: .uint32(newValue))
                    }
                }

                settingsPicker("Bank 2 Source", selection: $meterBank2Source, choices: meterSourceOptions)
                .maestroHelp(Self.bankHelp)
                .onChange(of: meterBank2Source) { _, newValue in
                    // The load set this value (`loadedByRead`); not the user's choice. A
                    // different value is, even if a mark was left behind. Checked first.
                    guard loadedByRead.removeValue(forKey: "bank2") != AnyHashable(newValue) else { return }
                    guard !isLoading else { return }
                    Task {
                        await writeProperty(.metersShowInput, element: 2, value: .uint32(newValue))
                    }
                }

                settingsPicker("Peak Hold", selection: $peakHoldMode, choices: peakHoldOptions)
                .maestroHelp(Self.peakHelp)
                .onChange(of: peakHoldMode) { _, newValue in
                    // The load set this value (`loadedByRead`); not the user's choice. A
                    // different value is, even if a mark was left behind. Checked first.
                    guard loadedByRead.removeValue(forKey: "peak") != AnyHashable(newValue) else { return }
                    guard !isLoading else { return }
                    Task {
                        await writeProperty(.peakHoldMode, value: .uint32(newValue))
                    }
                }

                settingsPicker("Over Hold", selection: $overHoldMode, choices: overHoldOptions)
                .maestroHelp(Self.overHelp)
                .onChange(of: overHoldMode) { _, newValue in
                    // The load set this value (`loadedByRead`); not the user's choice. A
                    // different value is, even if a mark was left behind. Checked first.
                    guard loadedByRead.removeValue(forKey: "over") != AnyHashable(newValue) else { return }
                    guard !isLoading else { return }
                    Task {
                        await writeProperty(.oversHoldMode, value: .uint32(newValue))
                    }
                }

                // About the front panel, so it lives here (owner, 2026-12-08);
                // it was under Volume Keys.
                // Kept while Maestro is still looking at launch, for the
                // transport it was on last time (`AppState.layoutTransport`).
                let followFrontPanelLive = appState.device is XPCDeviceConnection
                    || appState.device is ThunderboltDeviceConnection
                if followFrontPanelLive || (appState.layoutPending && appState.layoutTransport != nil) {
                    Toggle(isOn: Binding(
                        get: { appState.followFrontPanelHelperValue },
                        set: { appState.requestFollowFrontPanelChange($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            InfoLabel(title: "Follow the front panel while Maestro is closed",
                                      paragraphs: SettingsInfoText.followFrontPanel,
                                      helpSection: .volumeKeys, appState: appState)
                            Text("For people who use the Symphony's front-panel knobs while Maestro isn't running.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            // Status of the setting, only when there is something
                            // to say: an always-present row left an empty line.
                            if let caption = appState.followFrontPanelCaption {
                                Text(caption)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(!followFrontPanelLive || !appState.followFrontPanelAvailable || appState.followFrontPanelWriteInProgress)
                }
            }
        }
        .disabled(page == nil && showsLoadingLook)
        .allowsHitTesting(!(page == nil && isLoading))
    }

    // S/PDIF Coax Replace/Mirror are not here — controls are in the Input tab
    // (SPDIF Replace) and Output tab (SPDIF Mirrors) inline with DIGITAL section.
    // Evidence: og_source APDeviceSettingsTabRowViewController.m has no SPDIF segments.
    @ViewBuilder private func cardsSection(_ page: ControlOnlyPage?) -> some View {
        // Insert Labels — User's Guide p.65 item 4: "If you have a Mic Pre
        // module installed, this section lets you customize the Insert
        // labels." Shown only with a usable MicPre, exactly as the Guide
        // describes and as the rest of the MicPre surface is gated.
        //
        // Names are keyed by INSERT and shared across every channel: the
        // daemon re-notifies all eight channels after one rename
        // (SymphonyIOBoard_MicPre8ch.cpp:590-593). Clearing a field restores
        // the default, matching the daemon's empty-string behaviour.
        //
        // These are app-side. Legacy held them in daemon memory as
        // kmAEstroPropertyInsertNameForID ('AEiv'); with no daemon they live
        // in UserDefaults, and the user-visible behaviour is the same.
        let hasOptical = page.map { $0.settings[.optical(0)] != nil || $0.settings[.optical(1)] != nil }
            ?? (layout.hasOpticalPorts(slot: 0) || layout.hasOpticalPorts(slot: 1))
        let hasMicPre = page == nil && InputChannelLogic.micPreIsUsable(
            primary: appState.unitPrimaryBoardType, secondary: appState.unitSecondaryBoardType)
        if hasOptical || hasMicPre {
            Section("Cards") {
                // P3F-17: Optical format — per card (matching original Maestro 2)
                // Per slot, and only for a module that HAS optical ports — a 16x16
                // has none at all (user guide p. 11), so a format picker for it
                // writes a setting nothing can act on.
                if let page {
                    controlPicker(page, .optical(0), "Card 1").maestroHelp(Self.opticalHelp)
                    controlPicker(page, .optical(1), "Card 2").maestroHelp(Self.opticalHelp)
                } else if hasOptical {
                    Group {
                        if layout.hasOpticalPorts(slot: 0) {
                            Picker("Card 1", selection: opticalFormatSelection(card: 0).appliedAfterMenuCloses()) {
                                if opticalFormatCard1 == nil {
                                    Text("Unavailable").tag(nil as UInt32?)
                                }
                                // The original's two choices, by name
                                // (APDeviceOpticalFormatView.xib:126, 149).
                                Text("ADAT/SMUX").tag(UInt32(0) as UInt32?)
                                Text("SPDIF").tag(UInt32(1) as UInt32?)
                            }
                            .maestroHelp(Self.opticalHelp)
                        }

                        if layout.hasOpticalPorts(slot: 1) {
                            Picker("Card 2", selection: opticalFormatSelection(card: 1).appliedAfterMenuCloses()) {
                                if opticalFormatCard2 == nil {
                                    Text("Unavailable").tag(nil as UInt32?)
                                }
                                Text("ADAT/SMUX").tag(UInt32(0) as UInt32?)
                                Text("SPDIF").tag(UInt32(1) as UInt32?)
                            }
                            .maestroHelp(Self.opticalHelp)
                        }
                    }
                    .disabled(showsLoadingLook || isWritingOpticalFormat)
                    .allowsHitTesting(!isLoading)
                    .accessibilityRespondsToUserInteraction(!isLoading)
                }

                if hasMicPre {
                    ForEach(1...InsertLabels.count, id: \.self) { id in
                        insertLabelField(UInt32(id))
                    }
                    if insertLabels.hasAnyCustom {
                        Button("Reset Insert Labels") {
                            var labels = insertLabels
                            labels.resetAll()
                            saveInsertLabels(labels)
                        }
                        .maestroHelp("Restore the default names, Insert 1 through Insert 8.")
                    }
                }
            }
        }
    }

    @ViewBuilder private var namingSection: some View {
        Section("Naming") {
            Picker("Peripheral Prefix", selection: $peripheralPrefix.appliedAfterMenuCloses()) {
                ForEach(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init), id: \.self) { letter in
                    Text(letter).tag(letter)
                }
            }
            .onChange(of: peripheralPrefix) { _, newValue in
                // The load set this value (`loadedByRead`); not the user's choice. A
                // different value is, even if a mark was left behind. Checked first.
                guard loadedByRead.removeValue(forKey: "prefix") != AnyHashable(newValue) else { return }
                guard !isLoading else { return }
                appState.unitPeripheralPrefix = CardLayout.peripheralPrefix(newValue)
                Task { await writeProperty(.prefix, value: .string(newValue)) }
            }
        }
        .disabled(showsLoadingLook)
        .allowsHitTesting(!isLoading)
        .accessibilityRespondsToUserInteraction(!isLoading)
    }

    /// Read-only facts: what hardware this is, and the driver extension serving it.
    /// The app's own version lines are in App Settings › About.
    /// Info for a unit in Pro Tools HD or Standalone mode, from what the
    /// helper and the unit report in that mode.
    @ViewBuilder private func controlOnlyInfoSection(_ page: ControlOnlyPage) -> some View {
        Section {
            ForEach(page.infoRows, id: \.label) { row in
                if let component = row.component {
                    LabeledContent {
                        Text(row.value)
                    } label: {
                        VersionLabel(title: row.label, component: component, card: row.card,
                                     versions: page.session.fpgaVersions, firmware: component == .overall ? row.value : nil)
                    }
                } else if row.label == "Audio Interface Mode" {
                    aimRow(row.value)
                } else {
                    LabeledContent(row.label, value: row.value)
                }
            }
        } header: {
            HStack {
                Text("Info")
                Spacer()
                infoCopyButton { page.infoText }
            }
        }
    }

    // P3F-20: Audio Interface Mode (read-only; set on the unit)
    @ViewBuilder private func aimRow(_ mode: String) -> some View {
            LabeledContent {
                Text(mode)
                    .foregroundStyle(.secondary)
            } label: {
                HStack(spacing: 6) {
                    Text("Audio Interface Mode")
                    // The mode is read-only here -- it can only be changed on the
                    // unit itself -- so the how-to is one tap away rather than a
                    // permanent caption line under a row nobody can act on.
                    Button { showAIMInfo.toggle() } label: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .maestroHelp(Self.aimExplainer)
                    .accessibilityLabel("About Audio Interface Mode")
                    .popover(isPresented: $showAIMInfo, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(Self.aimExplainer)
                            Text("Maestro works fully in Symphony and USB modes, and as a control "
                                 + "panel in Pro Tools HD and Standalone modes. What each of the "
                                 + "four modes is for is in Help.")
                                .foregroundStyle(.secondary)
                            SeeHelpLink(section: .interfaceMode, appState: appState, popover: $showAIMInfo)
                        }
                        .font(.callout)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 300, alignment: .leading)
                        .padding(14)
                    }
                }
            }
    }

    @ViewBuilder private var infoSection: some View {
        Section {
            aimRow(deviceModeNames[deviceMode] ?? "Unknown")

            if appState.connectionMode == .hardware {
                if appState.activeUnit == .b {
                    ForEach(appState.unitBDeviceInfo.rows, id: \.label) { row in
                        LabeledContent(row.label, value: row.value)
                    }
                } else {
                    // Device Name and Connection are in the Connection section.
                    // Mode and Channel Count only when Device Name does not
                    // already say them.
                    let report = currentDeviceReport()
                    ForEach(Array(report.identityRows.dropFirst(2).enumerated()), id: \.offset) { _, row in
                        LabeledContent(row.label, value: row.value)
                    }
                    if let hw = report.hardwareID { LabeledContent("Hardware ID", value: hw) }
                    if let info = parsedFirmware {
                        if let system = appState.converterSystem {
                            // One row per unit, by port, in the order they are cabled.
                            ConverterUnitRows(appState: appState, system: system)
                            if let caption = appState.port2RoutingCaption {
                                Text(caption)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if let unit = appState.connectedUnit {
                            // One row per unit, in the order they are cabled.
                            ForEach(Array(unit.unitRows.enumerated()), id: \.offset) { _, row in
                                LabeledContent(row.label, value: row.value)
                            }
                        }
                        if appState.connectedUnit == nil {
                            LabeledContent {
                                Text(DeviceInfoReport.versionText(info.firmwareVersion))
                            } label: {
                                VersionLabel(title: "Firmware",
                                             component: .overall, versions: appState.cachedUnitVersions)
                            }
                            // A version the unit does not report on this connection
                            // is left out, not shown as "Unknown". Copy and
                            // Diagnostics still state it.
                            if DeviceInfoReport.versionText(info.fpgaVersion) != "Unknown" {
                                LabeledContent {
                                    Text(DeviceInfoReport.versionText(info.fpgaVersion))
                                } label: {
                                    VersionLabel(title: "FPGA Version",
                                                 component: .mainFPGA, versions: appState.cachedUnitVersions)
                                }
                            }
                        }
                        // Board types, with provenance. Never present a cached
                        // value as a measurement — card detection fails on USB.
                        if appState.connectedUnit != nil {
                            // A converter has no option cards. Saying "not
                            // detected" for them would read as a fault.
                            Label(ConnectedUnit.deviceInfoNotice, systemImage: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            LabeledContent {
                                Text(DeviceInfoReport.boardLine(
                                    board1Reading, version: info.ioBoard1Version,
                                    hardwareVersion: report.board1HardwareVersion)
                                    .replacingOccurrences(of: ", Version: Unknown", with: ""))
                            } label: {
                                VersionLabel(title: "IOBoard 1",
                                    component: .primaryFPGA, card: board1Reading.card,
                                    versions: appState.cachedUnitVersions)
                            }
                            .maestroHelp(board1Reading.detailedText)
                            LabeledContent {
                                Text(DeviceInfoReport.boardLine(
                                    board2Reading, version: info.ioBoard2Version,
                                    hardwareVersion: report.board2HardwareVersion)
                                    .replacingOccurrences(of: ", Version: Unknown", with: ""))
                            } label: {
                                VersionLabel(title: "IOBoard 2",
                                    component: .secondaryFPGA, card: board2Reading.card,
                                    versions: appState.cachedUnitVersions)
                            }
                            .maestroHelp(board2Reading.detailedText)
                        }
                        if appState.connectedUnit == nil, let notice = boardDetectionNotice {
                            Label(notice, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        // Over ThunderBridge the XMOS version is the Overall
                        // reading shown as Firmware above (SymphonyIO.cpp:1436-1442).
                        if appState.connectedUnit == nil, report.showsXMOS,
                           DeviceInfoReport.versionText(info.xmosVersion) != "Unknown" {
                            LabeledContent("XMOS Version", value: DeviceInfoReport.versionText(info.xmosVersion))
                        }
                    } else {
                        LabeledContent("Firmware Version", value: DeviceInfoReport.versionText(firmwareVersion))
                    }
                }

                if let system = appState.cardLayout.converterLayout {
                    // The host channels the converters use, port 1's first.
                    LabeledContent("Inputs", value: "\(system.hostInputCount)")
                    LabeledContent("Outputs", value: "\(system.hostOutputCount)")
                } else if let channels = appState.connectedUnit?.channels {
                    // The link always carries 32 channels; these are the
                    // ones the converter itself has.
                    LabeledContent("Inputs", value: "\(channels.inputs)")
                    LabeledContent("Outputs", value: "\(channels.outputs)")
                }

                // The port-2 detail rows; the Ports choice itself is in Connection.
                // One unit at 32 channels: one line, not five.
                if let port2 = appState.secondPortState {
                    if port2.experimentOn {
                        LabeledContent(SecondPortState.port1Label, value: SecondPortState.portValue(
                            SecondPortState.port1Value, convertersOnPort1: appState.convertersOnPort1))
                    }
                    if port2.isNotInUse(sixtyFourSelected: appState.portSelection.sixtyFourSelected) {
                        LabeledContent(SecondPortState.notInUseLabel, value: SecondPortState.notInUseValue)
                    } else if appState.portSelection.selection != nil {
                        let shown = PortsPresentation(model: appState.portSelection, state: port2,
                                                       convertersOnPort1: appState.convertersOnPort1)
                        ForEach(Array(shown.rows.filter { !port2UnitsListedAbove || !$0.label.hasPrefix("Port 2 Unit") }
                            .enumerated()), id: \.offset) { _, row in
                            LabeledContent(row.label, value: SecondPortState.portValue(
                                row.value, convertersOnPort1: appState.convertersOnPort1))
                        }
                    } else {
                        // A stage-1 driver (no selector): its rows as before.
                        ForEach(Array(port2.deviceInfoRows(convertersOnPort1: appState.convertersOnPort1).filter { !port2UnitsListedAbove || !$0.label.hasPrefix("Port 2 Unit") }
                            .enumerated()), id: \.offset) { _, row in
                            LabeledContent(row.label, value: row.value)
                        }
                    }
                }
                if appState.reverseMixedTopology {
                    Label(ConverterTopologyText.reverseMixed, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if appState.connectionMode == .simulated, let unit = appState.connectedUnit {
                if let system = appState.converterSystem {
                    ConverterUnitRows(appState: appState, system: system)
                } else {
                    ForEach(Array(unit.unitRows.enumerated()), id: \.offset) { _, row in
                        LabeledContent(row.label, value: row.value)
                    }
                }
                Label(ConnectedUnit.deviceInfoNotice, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let system = appState.cardLayout.converterLayout {
                    LabeledContent("Inputs", value: "\(system.hostInputCount)")
                    LabeledContent("Outputs", value: "\(system.hostOutputCount)")
                } else if let channels = unit.channels {
                    LabeledContent("Inputs", value: "\(channels.inputs)")
                    LabeledContent("Outputs", value: "\(channels.outputs)")
                }
            } else if appState.connectionMode == .simulated, let sim = appState.cardSimulation {
                // Card-simulation harness: name the forced boards with their
                // `simulated` provenance so a screenshot of this panel is
                // self-describing.
                LabeledContent("IOBoard 1", value: DeviceInfoReport.boardLine(board1Reading, version: nil))
                    .maestroHelp(board1Reading.detailedText)
                LabeledContent("IOBoard 2", value: DeviceInfoReport.boardLine(board2Reading, version: nil))
                    .maestroHelp(board2Reading.detailedText)
                if let notice = boardDetectionNotice {
                    Label(notice, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let device = appState.device {
                    // Device Name is in Connection; the mode says the channel count.
                    LabeledContent("Mode", value: device.identifier.mode.displayName)
                }
                LabeledContent("Simulated Channels",
                               value: "\(sim.totalInputChannels) in / \(sim.totalOutputChannels) out")
            }

            // The second Symphony I/O, whichever unit is shown.
            if let unitB = appState.unitB, appState.unitPickerVisible {
                Text("Unit B (Port 2)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                LabeledContent("Model", value: "Symphony I/O")
                LabeledContent("IOBoard 1", value: unitB.slotValid[0] ? unitB.slot1.productName : "Not read")
                LabeledContent("IOBoard 2", value: unitB.slotValid[1] ? unitB.slot2.productName : "Not read")
                LabeledContent("Prefix", value: appState.unitBPeripheralPrefix)
                LabeledContent("Clock", value: unitB.clockSourceName)
                LabeledContent("Set-up", value: unitB.setupComplete ? "Complete" : "Incomplete")
                LabeledContent("Message Errors", value: "\(unitB.txErrors)")
            }

            // The driver extension serving the ThunderBridge: the other half of
            // "what is running" for a hardware problem, previously only visible
            // with `systemextensionsctl list` in a terminal.
            let info = appState.softwareInfoReport
            LabeledContent {
                HStack(spacing: 8) {
                    Text(info.dextStatusLine)
                        .foregroundStyle(info.dextNeedsAction ? .orange : .primary)
                    if info.dextNeedsAction {
                        let needsSettings = info.dextActionOpensSettings
                        let actionTitle = needsSettings
                            ? "Open Driver Settings…"
                            : (dextActionInFlight ? "Working…" : "Install / Approve…")
                        Button(actionTitle) {
                            UserDefaults.standard.removeObject(forKey: "maestro.thunderbridge.lastPrompt")
                            if needsSettings {
                                openDriverExtensions()
                            } else {
                                dextActionInFlight = true
                                dextActionStatus = "Requesting driver activation…"
                                SystemExtensionInstaller.shared.activate()
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    appState.refreshInstalledDexts()
                                    dextActionInFlight = false
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(dextActionInFlight)
                        .maestroHelp("Register or request approval for the embedded ThunderBridge driver")
                    } else {
                        // Keep the settings shortcut available even when the
                        // extension is healthy, so users can review its state
                        // without needing to manufacture an error first.
                        Button("Open Driver Settings…", action: openDriverExtensions)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .maestroHelp("Open macOS Login Items & Extensions for the Maestro driver")
                    }
                }
            } label: {
                InfoLabel(title: "Maestro ThunderBridge Driver Extension",
                          paragraphs: SettingsInfoText.driverExtension,
                          helpSection: .troubleshooting, appState: appState)
            }
            if info.dextNeedsAction && info.installedDextVersion != nil && !info.driverUpdateUnfinished {
                Text("To enable or disable: open System Settings → Login Items & Extensions → By App → Maestro → Driver Extension.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let dextActionStatus {
                Label(dextActionStatus, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let notice = info.dextNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("Info")
                Spacer()
                infoCopyButton {
                    appState.refreshSecondPortState()
                    appState.deviceInfoSnapshot = currentDeviceReport()
                    return appState.copyText
                }
            }
        }
    }

    @ViewBuilder private func infoCopyButton(copy: @escaping () -> String) -> some View {
        if appState.connectionMode == .hardware {
            Button {
                let text = copy()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                showCopied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    showCopied = false
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showCopied ? "checkmark" : "doc.on.doc")
                    Text(showCopied ? "Copied!" : "Copy")
                }
                .foregroundStyle(showCopied ? .green : .secondary)
                .font(.caption)
            }
            .buttonStyle(.plain)
            .maestroHelp("Copy device info to clipboard")
        }
    }

    /// Only user selections write hardware. Assigning a readback while loading
    /// must never send an optical-format change or silently select ADAT.
    private func opticalFormatSelection(card: UInt32) -> Binding<UInt32?> {
        Binding {
            card == 0 ? opticalFormatCard1 : opticalFormatCard2
        } set: { newValue in
            guard !isLoading, !isWritingOpticalFormat, let newValue, newValue <= 1 else { return }
            guard let device = appState.unitDevice, device.isConnected else {
                setOpticalReadback(nil, card: card)
                errorMessage = "Device not connected. Optical format is unavailable."
                return
            }
            let loadID = settingsLoadID
            isWritingOpticalFormat = true
            Task { await writeOpticalFormat(newValue, card: card, device: device, loadID: loadID) }
        }
    }

    private func setOpticalReadback(_ value: UInt32?, card: UInt32) {
        let validValue = value.flatMap { $0 <= 1 ? $0 : nil }
        if card == 0 { opticalFormatCard1 = validValue }
        else { opticalFormatCard2 = validValue }
        // Optical channel names everywhere follow the confirmed format.
        if let validValue, card < 2 {
            appState.unitChannelNaming.opticalIsSPDIF[Int(card)] = validValue == 1
        }
    }

    /// Keep showing confirmed hardware state until the write and readback finish.
    /// Only one optical write may run at a time; reconnect/reload invalidates its result.
    private func writeOpticalFormat(_ format: UInt32, card: UInt32,
                                    device: any DeviceConnection, loadID: DeviceSettingsLoadID) async {
        defer { isWritingOpticalFormat = false }
        guard settingsLoadID == loadID else { return }
        let address = PropertyAddress(selector: opticalFormatSelector(card: card), element: card)
        do {
            try await device.setProperty(address, value: .uint32(format))
            // USB acknowledges the vendor write before the card's optical
            // register is always visible to the next read.  A single
            // immediate read can therefore put the picker back on the old
            // value while the menu still shows the user's new checkmark.
            // Poll briefly for the confirmed value instead of presenting a
            // transiently stale readback as truth.
            var actual: UInt32?
            for attempt in 0..<4 {
                if attempt > 0 {
                    try await Task.sleep(for: .milliseconds(75))
                }
                if let value = try await device.getProperty(address).asUInt32,
                   value <= 1 {
                    actual = value
                    if value == format { break }
                }
            }
            guard let actual else {
                throw DeviceConnectionError.transportError("Optical format readback was unavailable")
            }
            guard settingsLoadID == loadID else { return }
            let previous = card == 0 ? opticalFormatCard1 : opticalFormatCard2
            setOpticalReadback(actual, card: card)
            appState.rememberUnitDigitalSetting(address.selector, slot: Int(card), value: actual)
            if actual != previous { appState.markSetupEdited(.deviceSettings) }
            errorMessage = actual == format ? nil : "Card \(card + 1) did not confirm the requested optical format."
        } catch {
            guard settingsLoadID == loadID else { return }
            // A failed reply cannot tell us whether the hardware changed.
            setOpticalReadback(nil, card: card)
            errorMessage = "Card \(card + 1) optical format is unavailable: \(error.localizedDescription)"
        }
    }

    private func readSetting(_ selector: AudioPropertySelector, element: UInt32 = 0) async throws -> PropertyValue? {
        try Task.checkCancellation()
        do {
            let value = try await appState.unitDevice?.getProperty(PropertyAddress(selector: selector, element: element))
            try Task.checkCancellation()
            return value
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    private func loadSettings() async {
        // Re-asserted, not just relied on from the initial @State: .task(id:) re-runs
        // on every preset load, and after the first run isLoading was already false --
        // so a reload left the panel live over content that was being replaced under
        // the user's cursor. isLoading is meant to be true exactly while a load is in
        // flight, which is what .disabled(isLoading) and the guards below assume.
        let generation = UUID()
        settingsLoadGeneration = generation
        settingsLoading = true
        lateValues.begin("settings")
        // Kept while re-read (only a slot without optical ports clears), so
        // the rows do not vanish and come back.
        if !layout.hasOpticalPorts(slot: 0) { opticalFormatCard1 = nil }
        if !layout.hasOpticalPorts(slot: 1) { opticalFormatCard2 = nil }
        defer {
            lateValues.end("settings")
            if settingsLoadGeneration == generation {
                settingsLoading = false
                appState.saveDeviceSettingsSnapshot(snapshot)
            }
        }
        guard appState.unitDevice != nil else { return }
        // P3G-25 pattern: add 30-second timeout guard to prevent permanent spinner
        // if hardware initialization never completes (daemon crash, device unplugged, etc.).
        let deadline = Date().addingTimeInterval(30)
        while !appState.isHardwareInitialized {
            if Date() > deadline {
                print("[Maestro] loadSettings: timed out waiting for hardware init")
                return
            }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
        }
        // Read into locals and set together at the end, so the values that
        // were not already shown arrive in one change (one fade), not one row
        // at a time as each read answers (owner, 2026-12-19).
        var optical1: UInt32?
        var optical2: UInt32?
        var readMode: UInt32?
        var bank1 = meterBank1Source
        var bank2 = meterBank2Source
        var readPeak: UInt32?
        var readOver: UInt32?
        var readPrefix: String?
        if layout.hasOpticalPorts(slot: 0) {
            do {
                optical1 = (try await readSetting(opticalFormatSelector(card: 0), element: 0))?.asUInt32
            } catch is CancellationError {
                return
            } catch {
                print("[Maestro] ERROR: loadSettings opticalInFormat card1 failed: \(error)")
            }
        }
        if layout.hasOpticalPorts(slot: 1) {
            do {
                optical2 = (try await readSetting(opticalFormatSelector(card: 1), element: 1))?.asUInt32
            } catch is CancellationError {
                return
            } catch {
                print("[Maestro] ERROR: loadSettings opticalInFormat card2 failed: \(error)")
            }
        }
        do {
            readMode = (try await readSetting(.deviceMode))?.asUInt32
        } catch is CancellationError {
            return
        } catch {
            print("[Maestro] ERROR: loadSettings deviceMode failed: \(error)")
        }
        // P3G-35 / P3F-52: Read meter display state on init.
        do {
            if let src = (try await readSetting(.metersShowInput, element: 1))?.asUInt32 {
                bank1 = src
            }
        } catch is CancellationError {
            return
        } catch {
            print("[Maestro] ERROR: loadSettings meterBank1Source failed: \(error)")
        }
        do {
            if let src = (try await readSetting(.metersShowInput, element: 2))?.asUInt32 {
                bank2 = src
            }
        } catch is CancellationError {
            return
        } catch {
            print("[Maestro] ERROR: loadSettings meterBank2Source failed: \(error)")
        }
        // A bank set to a source these cards cannot feed shows a blank popup and
        // a dead front-panel bank. Fall back to the card-aware default.
        // Evidence: `SymphonyIOMonitorDefaults.meterSourceBank1/2`.
        let options = meterSourceOptions
        if !options.contains(where: { $0.0 == bank1 }) {
            bank1 = UInt32(SymphonyIOMonitorDefaults.meterSourceBank1(
                hasAnalogInputs: layout.slot1.analogInputChannels
                    + layout.slot2.analogInputChannels > 0).rawValue)
        }
        if !options.contains(where: { $0.0 == bank2 }) {
            bank2 = UInt32(SymphonyIOMonitorDefaults.meterSourceBank2(
                hasAnalogOutputs: layout.slot1.analogOutputChannels
                    + layout.slot2.analogOutputChannels > 0).rawValue)
        }
        do {
            readPeak = (try await readSetting(.peakHoldMode))?.asUInt32
        } catch is CancellationError {
            return
        } catch {
            print("[Maestro] ERROR: loadSettings peakHoldMode failed: \(error)")
        }
        do {
            if let over = (try await readSetting(.oversHoldMode))?.asUInt32 {
                readOver = MeterDisplaySettings.OverHoldMode.allCases
                    .first { $0.wireValue == over }?.userFacingValue.wireValue
                    ?? MeterDisplaySettings.OverHoldMode.infinite.wireValue
            }
        } catch is CancellationError {
            return
        } catch {
            print("[Maestro] ERROR: loadSettings oversHoldMode failed: \(error)")
        }
        do {
            if let pfx = (try await readSetting(.prefix))?.asString,
               !pfx.isEmpty {
                readPrefix = pfx
            }
        } catch is CancellationError {
            return
        } catch {
            print("[Maestro] ERROR: loadSettings prefix failed: \(error)")
        }
        // A newer load owns the rows now; it sets them itself.
        guard settingsLoadGeneration == generation else { return }
        // Set together with the other load's values (`lateValues`), in one change.
        await lateValues.apply("settings") {
            guard settingsLoadGeneration == generation else { return }
            if let optical1 { setOpticalReadback(optical1, card: 0) }
            if let optical2 { setOpticalReadback(optical2, card: 1) }
            if let readMode { deviceMode = readMode }
            // Each value the read changes is marked, so its picker's onChange
            // does not send it back to the unit: the loading flag may already
            // be down when that onChange runs.
            func load<T: Hashable>(_ key: String, _ current: inout T, _ value: T) {
                guard current != value else { return }
                loadedByRead[key] = AnyHashable(value)
                current = value
            }
            load("bank1", &meterBank1Source, bank1)
            load("bank2", &meterBank2Source, bank2)
            if let readPeak { load("peak", &peakHoldMode, readPeak) }
            if let readOver { load("over", &overHoldMode, readOver) }
            if let readPrefix {
                load("prefix", &peripheralPrefix, String(readPrefix.prefix(1)))
                appState.unitPeripheralPrefix = CardLayout.peripheralPrefix(readPrefix)
            }
        }
    }

// MARK: Insert labels

    private var insertLabels: InsertLabels {
        guard let data = insertLabelsJSON.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: String].self, from: data)
        else { return InsertLabels() }
        return InsertLabels(storage: dict)
    }

    private func saveInsertLabels(_ labels: InsertLabels) {
        guard labels.storage != insertLabels.storage, let data = try? JSONEncoder().encode(labels.storage),
              let json = String(data: data, encoding: .utf8) else { return }
        appState.setInsertLabelsJSON(json, for: appState.activeUnit)
        appState.markSetupEdited(.deviceSettings)
    }

    /// One insert's name field. Binding writes through `InsertLabels`, which
    /// trims, caps the length, and treats an emptied field as "use the default"
    /// rather than storing a blank that would render as an empty menu row.
    @ViewBuilder
    private func insertLabelField(_ id: UInt32) -> some View {
        let binding = Binding<String>(
            get: { insertLabels[id] },
            set: { newValue in
                var labels = insertLabels
                labels[id] = newValue
                saveInsertLabels(labels)
            }
        )
        LabeledContent("\(id)") {
            // .labelsHidden(): inside a Form, SwiftUI renders a TextField's title
            // as a visible label NEXT to the field, so the default name showed up
            // twice per row — once greyed inside the box as the prompt and again
            // beside it. The title is still set because VoiceOver reads it.
            TextField(InsertLabels.defaultName(id), text: binding)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 200)
                .maestroHelp("Name for insert \(id). This name is shared by every channel. "
                      + "Clear the field to go back to \"\(InsertLabels.defaultName(id))\".")
        }
    }

    private func writeProperty(_ selector: AudioPropertySelector, element: UInt32 = 0, value: PropertyValue) async {
        guard let device = appState.unitDevice else { return }
        do {
            try await device.setProperty(
                PropertyAddress(selector: selector, element: element),
                value: value
            )
            appState.markSetupEdited(.deviceSettings)
            errorMessage = nil
        } catch {
            errorMessage = "Error: \(error.localizedDescription)"
        }
    }

    private func openDriverExtensions() {
        let driverExtensions = "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.driver_extension.extension-point"
        if let url = URL(string: driverExtensions), NSWorkspace.shared.open(url) { return }
        if let fallback = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(fallback)
        }
    }

    private func presentDextStatus(_ status: SystemExtensionInstaller.Status, showAlert: Bool) {
        switch status {
        case .needsUserApproval:
            dextActionStatus = "Maestro ThunderBridge driver extension approval is required in System Settings."
            dextAlertTitle = "Enable the Maestro ThunderBridge Driver Extension"
            dextAlertMessage = "macOS has installed the Maestro ThunderBridge driver extension, but it needs your approval. Open Driver Extensions, choose Maestro Symphony Thunderbridge, and turn it on."
        case .willCompleteAfterReboot:
            dextActionStatus = "Restart required to finish enabling the Maestro ThunderBridge driver extension."
            dextAlertTitle = "Restart Required"
            dextAlertMessage = "The ThunderBridge driver will finish installing after you restart your Mac."
        case .upgradePending:
            dextActionStatus = "Maestro ThunderBridge driver extension update is pending; reconnect ThunderBridge after closing audio applications."
            dextAlertTitle = "Driver Update Pending"
            dextAlertMessage = "macOS already has a Maestro ThunderBridge driver extension activation in progress. Close audio applications, then disconnect and reconnect the ThunderBridge to finish the update."
        case .heldForApogeeDriver:
            dextActionStatus = ApogeeDriverConflict.consequence
            dextAlertTitle = ApogeeDriverConflict.heldBannerTitle
            dextAlertMessage = ApogeeDriverConflict.heldBannerMessage
        case .failed(let message):
            dextActionStatus = "Maestro ThunderBridge driver extension setup failed: \(message)"
            dextAlertTitle = "Maestro ThunderBridge Driver Extension Setup Failed"
            dextAlertMessage = "Maestro could not finish setting up its ThunderBridge driver extension. Open Driver Extensions to check its state, then try again.\n\n\(message)"
        case .notBundled:
            dextActionStatus = "This app does not contain the Maestro ThunderBridge driver extension. Reinstall Maestro."
            dextAlertTitle = "Driver Not Installed"
            dextAlertMessage = "This copy of Maestro does not include the ThunderBridge driver. Install the signed Maestro package, then reopen the app."
        case .activating:
            dextActionStatus = "Requesting driver activation…"
        case .activated:
            dextActionStatus = "Driver activation completed."
            UserDefaults.standard.removeObject(forKey: "maestro.thunderbridge.lastPrompt")
        }
        if showAlert {
            switch status {
            case .needsUserApproval, .willCompleteAfterReboot, .upgradePending, .heldForApogeeDriver, .failed,
                 .notBundled:
                let token: String
                switch status {
                case .needsUserApproval: token = "approval"
                case .willCompleteAfterReboot: token = "reboot"
                case .upgradePending: token = "upgrade"
                case .heldForApogeeDriver: token = "apogee-driver"
                case .failed: token = "failed"
                case .notBundled: token = "missing"
                default: token = ""
                }
                if UserDefaults.standard.string(forKey: "maestro.thunderbridge.lastPrompt") != token {
                    UserDefaults.standard.set(token, forKey: "maestro.thunderbridge.lastPrompt")
                    showDextActionAlert = true
                }
            case .activating, .activated:
                break
            }
        }
    }

    // MARK: - Device Info report

    /// The Device Settings › Info panel's content as one value.
    ///
    /// This page is the only place that knows all of it: the firmware XML it parsed, and
    /// the board readings it resolved against that XML. The About box copies the same
    /// report via `appState.deviceInfoSnapshot`, which `loadProperties` publishes.
    private func currentDeviceReport() -> DeviceInfoReport {
        var report = (parsedFirmware ?? FirmwareInfo()).report(
            connectionMode: appState.connectionLabel,
            board1: board1Reading,
            board2: board2Reading,
            deviceModel: appState.device?.identifier.displayName,
            mode: identityMode,
            channelCount: identityChannelCount,
            connectedUnit: appState.connectedUnit?.displayName,
            connectedUnitModel: appState.connectedUnit?.modelName
        )
        report.hardwareID = appState.unitAHardwareIDText ?? report.hardwareID
        // The XMOS version is the unit's Overall firmware reading, which the
        // Firmware line shows; over USB the daemon XML that gave it is gone.
        report.showsXMOS = appState.transportType != .thunderbolt && report.xmosVersion != nil
        report.board1HardwareVersion = DeviceInfoReport.hardwareVersionText(board1Reading)
        report.board2HardwareVersion = DeviceInfoReport.hardwareVersionText(board2Reading)
        report.firmwareCheckLine = SymphonyLatestFirmware.checkLine(
            appState.cachedUnitVersions, card1: board1Reading.card, card2: board2Reading.card)
        report.connectedUnitLines = appState.converterSystem?.reportLines(
                twoPortDriver: appState.secondPortState != nil)
            ?? appState.connectedUnit?.unitRows.map { "\($0.label): \($0.value)" } ?? []
        if appState.connectedUnit != nil, let raw = ConnectedUnit.rawProbeLine(appState.connectedUnitProbeWord) {
            report.connectedUnitLines.append(raw)
        }
        report.port2Lines = (appState.secondPortState?.reportLines(
            sixtyFourSelected: appState.portSelection.sixtyFourSelected,
            convertersOnPort1: appState.convertersOnPort1) ?? [])
            .map { SecondPortState.portLine($0, convertersOnPort1: appState.convertersOnPort1) }
        report.vbusLine = appState.vbusReportLine
        report.unitBLines = appState.unitBDeviceInfoReportLines
        return report
    }

    /// The USB channel mode, over USB only: the ThunderBridge driver's device
    /// carries a USB product ID that does not say how many channels run.
    private var identityMode: String? {
        guard appState.transportType != .thunderbolt else { return nil }
        return appState.device?.identifier.mode.displayName
    }

    /// Over ThunderBridge, what the Ports selection runs (32 or 64).
    private var identityChannelCount: Int? {
        guard let device = appState.device else { return nil }
        guard appState.transportType == .thunderbolt else { return device.identifier.mode.channelCount }
        return appState.portSelection.selection?.channelCount ?? 32
    }

    // MARK: - Board Detection Provenance

    /// One-line honesty notice under the board rows, or nil when both slots were
    /// genuinely read back from the hardware this session.
    private var boardDetectionNotice: String? {
        let sources = [board1Reading.source, board2Reading.source]
        if sources.allSatisfy(\.isTrustworthy) { return nil }
        if sources.contains(.simulated) {
            return "Card simulation is active — the board types above are forced for testing and are not this unit's real hardware."
        }
        if sources.allSatisfy({ $0 == .unknown }) {
            return "I/O card detection did not succeed and there is no stored value, so the installed boards are unknown."
        }
        return "I/O card detection did not succeed this session. Board types above are the last stored values, not read from the hardware."
    }


    /// Establish what each option-board slot may honestly claim.
    ///
    /// Attempts a live `0xA1` read for each slot. That read is a `0xC0` vendor
    /// EP0 read, which currently returns `kIOReturnNotResponding` on USB and has
    /// no handler in `MaestroVolumeProxy.c`, so on a USB unit it is expected to
    /// fail — in which case we fall back to the value `AppState` restored from
    /// `UserDefaults` and label it as cached. If there is no cache entry either,
    /// the slot is reported unknown rather than "None", because an empty slot and
    /// a failed read are not the same claim.
    ///
    /// Building the detection mechanism itself is out of scope here; this only
    /// stops the panel presenting a guess as a measurement.
    private func loadBoardReadings(device: any DeviceConnection,
                                   firmware: FirmwareInfo?) async -> (BoardTypeReading, BoardTypeReading) {
        let simulating = SimulatedDevice.isSimulatingCards()
        let defaults = UserDefaults.standard

        func liveRead(_ selector: AudioPropertySelector) async -> IOCardType? {
            guard let raw = (try? await device.getProperty(PropertyAddress(selector: selector)))?.asUInt32,
                  raw <= UInt32(UInt8.max),
                  let card = IOCardType(rawValue: UInt8(raw))
            else { return nil }
            return card
        }

        // The daemon's version XML is an on-device source too, when it works.
        let xml1 = firmware?.xmlBoardType(slot: 1)
        let xml2 = firmware?.xmlBoardType(slot: 2)

        let live1 = await liveRead(.primaryBoardType) ?? xml1
        let live2 = await liveRead(.secondaryBoardType) ?? xml2

        // A cache entry only counts if the key actually exists — AppState's
        // in-memory default is `.none`, which would otherwise masquerade as a
        // cached "empty slot".
        let cached1 = defaults.object(forKey: "cachedPrimaryBoardType") != nil
            ? appState.primaryBoardType : nil
        let cached2 = defaults.object(forKey: "cachedSecondaryBoardType") != nil
            ? appState.secondaryBoardType : nil

        return (BoardTypeReading.resolve(live: live1, cached: cached1, isSimulated: simulating)
                    .withHardwareMajor(appState.primaryBoardHardwareMajor),
                BoardTypeReading.resolve(live: live2, cached: cached2, isSimulated: simulating)
                    .withHardwareMajor(appState.secondaryBoardHardwareMajor))
    }

    private func loadProperties() async {
        // See loadSettings: .task(id:) re-runs per preset load and the flag is false
        // by then, so it has to be re-asserted here rather than left to @State.
        // Only the newest load may lower the flag. A reload that supersedes this
        // one would otherwise have its flag cleared underneath it, and the
        // values it then assigns would reach the pickers' onChange as user input.
        //
        // Audio Interface Mode, Peak Hold and Over Hold are NOT read here: they
        // were read by both pages' loads when this page was two pages, and are
        // now read once, by `loadSettings`, whose trigger (`settingsLoadID`)
        // includes this one's (`viewReloadToken`). Do not add them back.
        let generation = UUID()
        propertiesLoadGeneration = generation
        propertiesLoading = true
        lateValues.begin("properties")
        defer {
            lateValues.end("properties")
            if propertiesLoadGeneration == generation {
                propertiesLoading = false
                appState.saveDeviceSettingsSnapshot(snapshot)
            }
        }
        guard let device = appState.device else {
            errorMessage = "No device connected"
            return
        }
        let deadline = Date().addingTimeInterval(30)
        while !appState.isHardwareInitialized {
            if Date() > deadline {
                print("[Maestro] loadProperties: timed out waiting for hardware init")
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        // Clock source. This used to be left at its initial "Internal" on every
        // appearance, so the picker forgot the selection as soon as the user left
        // the tab while the hardware stayed on the source they had chosen -- and
        // "Internal" could not then be picked to go back, because the picker saw
        // no change. Thunderbolt answers from the dext's clock control; USB has
        // no read opcode and answers with what this session last wrote (0 until
        // then, which matches no row and is ignored). The USB CoreAudio device is
        // still not consulted: its clock-source IDs are not this enum.
        // A board source comes back with its input; `row(for:in:)` picks the
        // menu row for it.
        // Each slot's optical format names the optical clock row and, on a
        // DA16, picks the input byte that row sends.
        if appState.transportType != .usb { await appState.refreshChannelNaming() }
        if appState.convertersIdentified {
            // Converters: the driver's report says which clock runs. The
            // Symphony I/O clock control is not asked.
            appState.refreshConverterSystem()
            let source = (appState.converterSystem?.clockExternal ?? false)
                ? ClockSourceMenu.wordClock : ClockSourceMenu.internalClock
            if source != clockSource {
                programmaticClockSource = source
                clockSource = source
            }
        } else if let reported = (try? await device.getProperty(
                PropertyAddress(selector: .clockSource)))?.asUInt32,
           let source = ClockSourceMenu.row(for: reported, in: clockSourceChoices),
           source != clockSource {
            programmaticClockSource = source
            clockSource = source
        }

        // Use CoreAudio standard APIs for sample rate / lock — daemon returns 'who?' on MKI.
        // When XPC path is active, meterDevice is a CoreAudioDeviceConnection to the real
        // USB device — use it to read sample rate and clock lock status.
        let caDev = (device as? CoreAudioDeviceConnection) ?? appState.meterDevice
        if let conn = caDev {
            if let rate = conn.nominalSampleRate, abs(rate - sampleRate) >= 1.0 {
                programmaticRate = rate
                sampleRate = rate
            }
            clockLocked = appState.clockLockSuppressed ? true : conn.isClockLocked
            // Query actual available rates from the device
            let deviceRates = conn.availableSampleRates
            if !deviceRates.isEmpty {
                availableRates = deviceRates
            }
        } else if let rate = (try? await device.getProperty(
                    PropertyAddress(selector: .sampleRate)))?.asFloat64,
                  rate > 0, abs(rate - sampleRate) >= 1.0 {
            // No CoreAudio connection (card simulation, or a transport that does
            // not present a HAL device): ask the connection itself. Without this
            // `sampleRate` stays at its initial 0, which matches no Picker tag, so
            // the Sample Rate row renders EMPTY rather than showing the rate the
            // status bar is already displaying.
            programmaticRate = rate
            sampleRate = rate
        }
        if caDev == nil,
           let status = (try? await device.getProperty(
                PropertyAddress(selector: .clockStatus)))?.asUInt32 {
            // `.clockStatus` is 0 when the PLL is locked. Same reason as the rate
            // above: without this the row stays at its initial `false` and claims
            // an internally-clocked device is unlocked.
            clockLocked = (status == 0)
        }
        // Try reading firmware info. The daemon's 'AEt1' (versionString) returns an XML plist
        // with full component details — but the daemon is broken on macOS 26.
        // The XPC path can read 'AEve' (version) which returns 3 bytes (major.minor.build),
        // but USB vendor reads may fail on MKI firmware. Fall back to static device info.
        // Read into locals and assigned once, so the rows that show them
        // change only if the reading differs (they were blanked first).
        var readFirmware: FirmwareInfo?
        var readVersion = "—"
        do {
            if let ver = (try await device.getProperty(PropertyAddress(selector: .versionString))).asString,
               !ver.isEmpty {
                readFirmware = FirmwareInfo.parse(ver)
            }
        } catch {
            // versionString not available (expected on XPC path)
        }
        if readFirmware == nil {
            // Try raw firmware version (3 bytes → "major.minor.build")
            do {
                if let ver = (try await device.getProperty(PropertyAddress(selector: .version))).asString,
                   !ver.isEmpty {
                    readVersion = ver
                }
            } catch {
                // USB vendor reads may fail on MKI — use static info
            }
            readFirmware = FirmwareInfo.fromDevice(device, firmwareVersion: readVersion)
        }
        // Over ThunderBridge the name is Symphony I/O (set again below with
        // the versions); set it now so it does not change twice.
        if appState.transportType == .thunderbolt { readFirmware?.deviceName = "Symphony I/O" }
        let (readBoard1, readBoard2) = await loadBoardReadings(device: device, firmware: readFirmware)
        // ThunderBridge has no daemon XML and no `.version` property, and over
        // USB the daemon that gave the XML is gone: read the components with
        // 0xA0 as the original did (SymphonyIO.cpp:756, 807, 981, 990). 2-4
        // bounded reads, skipped for converters and while hardware access is
        // suspended. A component that was not read stays nil and shows "Unknown".
        if appState.transportType == .thunderbolt || appState.usbVersionReadsAllowed {
            func installed(_ reading: BoardTypeReading) -> IOCardType? {
                reading.source == .detected || reading.source == .cached ? reading.card : nil
            }
            let versions = await appState.loadUnitVersions(
                slot1: installed(readBoard1), slot2: installed(readBoard2))
            guard propertiesLoadGeneration == generation, appState.device === device else { return }
            var info = readFirmware ?? FirmwareInfo()
            if appState.transportType == .thunderbolt {
                info.deviceName = "Symphony I/O"
                info.firmwareVersion = versions?.text(.overall)
            } else if let overall = versions?.text(.overall) {
                info.firmwareVersion = overall
                readVersion = overall
            }
            info.fpgaVersion = versions?.text(.mainFPGA) ?? info.fpgaVersion
            info.ioBoard1Version = versions?.text(.primaryFPGA) ?? info.ioBoard1Version
            info.ioBoard2Version = versions?.text(.secondaryFPGA) ?? info.ioBoard2Version
            readFirmware = info
        }
        // Set together with the other load's values (`lateValues`), in one change.
        guard propertiesLoadGeneration == generation else { return }
        await lateValues.apply("properties") {
            guard propertiesLoadGeneration == generation else { return }
            if firmwareVersion != readVersion { firmwareVersion = readVersion }
            parsedFirmware = readFirmware
            board1Reading = readBoard1
            board2Reading = readBoard2
        }
        guard propertiesLoadGeneration == generation else { return }
        // Hand the assembled report to AppState so the About box can copy hardware and
        // software in one button without duplicating the provenance logic above.
        appState.refreshSecondPortState()
        await appState.refreshLoopSync()
        appState.deviceInfoSnapshot = currentDeviceReport()
        // No word clock divide control: 'AEwd' was an Ensemble setting (mAEstro.h, "exists
        // for Ensemble"; handled only by ensembleController.cpp). The Symphony
        // I/O has no command for it, its firmware sets the Loop Sync divider
        // from the sample rate by itself (SymphonyIOMainBoard.cpp
        // applyCorrespondingWordClockDivider), and the converters have none.
        errorMessage = nil
    }

    /// Change the sample rate on the real hardware, then confirm both ends moved.
    ///
    /// The target is deliberately the REAL device, never the "Maestro USB" virtual
    /// one: over USB the rate belongs to the UAC2 clock in the hardware, so the
    /// virtual device follows it. Apogee's daemon worked the same way -- in USB
    /// Audio mode it sent no rate command at all, only recording the time of the
    /// change (og_source/maestrolink/Software/SymphonyIO.cpp:1897-1902, and the
    /// comment at :6536-6539). There is no XPC fallback for the same reason: a
    /// vendor rate command is not how this hardware takes its rate, so a fallback
    /// that "succeeds" and changes nothing is worse than no fallback.
    /// Keep the picker showing what the hardware is actually doing, for as long as
    /// this view is on screen.
    ///
    /// Every other path that moves the picker is event-shaped: a load reads once,
    /// and a write watches for a couple of seconds. Anything that changes the rate
    /// outside those windows left the picker stale indefinitely -- the front panel,
    /// another app, Audio MIDI Setup, or a DAW writing its project rate back after
    /// the write's own watch window has closed (see
    /// reportIfSomethingTookTheRateBack). A stale picker is worse than a slow one:
    /// it is the app stating a fact about the hardware that is not true.
    ///
    /// Deliberately a poll and not a property listener, for the reason given on
    /// CoreAudioDeviceConnection.waitForNominalSampleRate -- a listener's lifetime
    /// and Sendable requirements buy nothing here, where a HAL read is cheap and
    /// 2 s of staleness is invisible. The task is tied to the view, so it stops
    /// when the panel closes.
    private func reconcileSampleRate() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !isLoading, !rateWriteInFlight, !isProToolsMode else { continue }
            guard let conn = (appState.device as? CoreAudioDeviceConnection) ?? appState.meterDevice,
                  let actual = conn.nominalSampleRate,
                  abs(actual - sampleRate) >= 1.0
            else { continue }
            programmaticRate = actual
            sampleRate = actual
        }
    }

    private func writeSampleRate(_ rate: Double, generation: Int) async {
        /// True while this write is still the one the user is waiting on.
        func isCurrent() -> Bool { generation == rateWriteGeneration }
        // meterDevice is a CoreAudioDeviceConnection to the real USB device even when
        // the primary device connection is XPC.
        guard !appState.hardwareWritesSuspended,
              let conn = (appState.device as? CoreAudioDeviceConnection) ?? appState.meterDevice else {
            errorMessage = "Cannot set the sample rate: no CoreAudio connection to the hardware."
            rateWriteInFlight = false
            rateSettling = false
            return
        }
        // Only the current write may lower the flag; a superseded one leaving would
        // re-open the reconcile loop on top of the write that replaced it.
        // A change the hardware accepted keeps the picker disabled until the
        // settle window ends; every other way out releases it at once.
        var holdForSettle = false
        defer {
            if isCurrent() {
                rateWriteInFlight = false
                if !holdForSettle { rateSettling = false }
            }
        }
        do {
            guard !appState.hardwareWritesSuspended else { return }
            let settled = try await conn.setNominalSampleRateAndWait(rate)
            guard isCurrent() else { return }
            // Ours, not the user's: without the sentinel this assignment re-enters
            // onChange as though it were a fresh selection. Armed ONLY when it will
            // actually move the picker -- on the ordinary success path `sampleRate`
            // is already `settled`, no onChange fires, and a sentinel left armed
            // then swallows the user's next deliberate selection of that same rate.
            if abs(settled - sampleRate) >= 1.0 {
                programmaticRate = settled
                sampleRate = settled
            }
            guard abs(settled - rate) < 1.0 else {
                errorMessage = "The hardware stayed at \(formatSampleRate(settled)) — "
                    + "it would not accept \(formatSampleRate(rate))."
                return
            }
            errorMessage = nil
            if let tbDevice = appState.device as? ThunderboltDeviceConnection,
               let health = tbDevice.readTimingHealth() {
                print("[Maestro] TB timing health after rate change: rate=\(health.sampleRate) frame=\(health.frameReadback)/\(health.expectedFrame) latency=\(health.inputLatency)/\(health.outputLatency) safety=\(health.inputSafety)/\(health.outputSafety) int=0x\(String(health.intStatus, radix: 16)) xlink=0x\(String(health.xlinkStatus, radix: 16))")
            }
            // The PLL re-acquires over the next few seconds; do not let a refresh
            // in that window report the clock as unlocked.
            appState.suppressClockLockReporting()
            // The picker comes back once the clock has re-locked (at least
            // 1.5 s, at most 3 s); see SampleRatePickerHold.
            holdForSettle = true
            Task { @MainActor in
                let clock = ContinuousClock()
                let start = clock.now
                while isCurrent() {
                    try? await Task.sleep(for: SampleRatePickerHold.pollInterval)
                    if SampleRatePickerHold.shouldRelease(elapsed: clock.now - start,
                                                          clockLocked: conn.isClockLocked) { break }
                }
                if isCurrent() { rateSettling = false }
            }
            clockLocked = true
            await confirmVirtualDeviceFollowed(rate, isCurrent: isCurrent)
            guard isCurrent() else { return }
            await reportIfSomethingTookTheRateBack(rate, from: conn, isCurrent: isCurrent)
        } catch {
            guard isCurrent() else { return }
            errorMessage = "Error setting sample rate: \(error.localizedDescription)"
        }
    }

    /// The virtual device follows the hardware, it does not lead. If it does not
    /// arrive, say so: otherwise the picker looks correct while anything playing
    /// through "Maestro USB" is silent, which is the failure this whole path
    /// exists to remove.
    ///
    /// Two things make this more than a wait. The driver notices a rate mismatch
    /// from its IO callback, so with nothing playing through "Maestro USB" it will
    /// not notice until the next playback -- so after a short grace period we ask
    /// it directly. And a device that was never going to be asked is not a device
    /// that failed, so the alarming wording is reserved for a driver that had the
    /// question put to it, has audio running, and still disagrees.
    private func confirmVirtualDeviceFollowed(_ rate: Double, isCurrent: () -> Bool) async {
        guard let asp = CoreAudioDeviceConnection.findDevice(named: AppState.aspUSBDeviceName)
        else { return }   // not installed — nothing to follow

        // Playing through it? Then its own follower is already on this, and the
        // change lands within a configuration change.
        if await CoreAudioDeviceConnection.waitForNominalSampleRate(
            of: asp, toReach: rate, timeoutMilliseconds: 750) != nil { return }

        // Idle, or slow. Ask it directly -- it accepts a rate that agrees with the
        // hardware and refuses one that does not, so this cannot desync anything.
        CoreAudioDeviceConnection.nudgeNominalSampleRate(of: asp, to: rate)
        if await CoreAudioDeviceConnection.waitForNominalSampleRate(
            of: asp, toReach: rate, timeoutMilliseconds: 2250) != nil { return }

        // Three seconds have passed; if the user has since picked a different rate
        // this complaint is about a rate nobody is waiting for any more.
        guard isCurrent() else { return }

        let stuck = CoreAudioDeviceConnection.nominalSampleRate(of: asp)
            .map(formatSampleRate) ?? "an unknown rate"
        switch CoreAudioDeviceConnection.isDeviceRunning(asp) {
        case .some(true):
            errorMessage = "The hardware is at \(formatSampleRate(rate)) but “Maestro USB” is "
                + "still at \(stuck), and audio is playing through it — that audio is silent or wrong "
                + "until they agree. Stopping and restarting playback will move it."
        case .some(false):
            errorMessage = "The hardware is at \(formatSampleRate(rate)) but “Maestro USB” is "
                + "still at \(stuck). Nothing is playing through it, so nothing is broken yet — it "
                + "should pick the rate up when playback next starts."
        case .none:
            // Could not tell whether it is running, so imply neither. The
            // actionable half is true in both cases.
            errorMessage = "The hardware is at \(formatSampleRate(rate)) but “Maestro USB” is "
                + "still at \(stuck). Anything playing through it will be silent or wrong until "
                + "they agree; stopping and restarting playback will move it."
        }
    }

    /// The set succeeded and then something else undid it.
    ///
    /// A DAW holding the Symphony pins it to the *project* sample rate and writes
    /// that rate back about 200 ms after anyone else changes it. Every earlier
    /// check passes: the set returns noErr, the front panel shows the new rate,
    /// and "Maestro USB" dutifully follows -- then the DAW writes 48 kHz and the
    /// whole stack follows it back down. Measured 2026-09-12 against Logic Pro:
    /// five attempts, five reverts to the same constant whatever the rate was
    /// before, and with Logic suspended the change held indefinitely.
    ///
    /// So this is checked last, after the follow window, and the process is named.
    /// "It would not accept that rate" would be a lie pointing at the interface.
    private func reportIfSomethingTookTheRateBack(
        _ rate: Double, from conn: CoreAudioDeviceConnection, isCurrent: () -> Bool
    ) async {
        // Watch past the write-back, not just up to it. Returning early on the
        // first matching read would sample the window the DAW has not reached yet.
        var actual = rate
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(200))
            guard let now = conn.nominalSampleRate else { continue }
            if abs(now - rate) >= 1.0 { actual = now; break }
        }
        guard abs(actual - rate) >= 1.0 else { return }
        // The user picked something else while this was watching: the rate did not
        // get "taken back", it got superseded, and blaming another app for the
        // user's own second click is exactly the wrong story to tell.
        guard isCurrent() else { return }

        programmaticRate = actual
        sampleRate = actual

        let holders = conn.otherOutputClients
        if holders.isEmpty {
            errorMessage = "The hardware moved to \(formatSampleRate(rate)) and then went back "
                + "to \(formatSampleRate(actual)). Something else on this Mac is setting the "
                + "rate — an app playing through “Symphony I/O : USB Audio” will hold it at its "
                + "own rate."
        } else {
            let names = ListFormatter.localizedString(byJoining: holders.map(\.name))
            let verb = holders.count == 1 ? "is" : "are"
            let them = holders.count == 1 ? "it" : "them"
            errorMessage = "\(names) \(verb) playing through “Symphony I/O : USB Audio” and put "
                + "it back to \(formatSampleRate(actual)). Change the rate there — a DAW holds "
                + "its project rate — or quit \(them), then set \(formatSampleRate(rate)) here."
        }
    }

    private func writeClockSource(_ source: UInt32) async {
        // Converters take their clock from the converter config (bit 0). The
        // Symphony I/O clock control would send them a ClockMode command.
        if appState.convertersIdentified {
            errorMessage = appState.setConverterClock(external: source == ClockSourceMenu.wordClock)
                ? nil : "The driver did not accept the clock source. It needs the driver from this version of Maestro."
            return
        }
        guard let device = appState.device else { return }
        let unitBFollows = unitBFollowsUnitA
        guard ClockSourceMenu.unitAMaySend(source, unitBFollows: unitBFollows) else {
            errorMessage = ClockSourceMenu.loopSyncUnavailableNote
            return
        }
        do {
            try await device.setProperty(
                PropertyAddress(selector: .clockSource),
                value: .uint32(source)
            )
            // The status bar shows this; a board input and USB send no Core
            // Audio notification of their own.
            if ClockSourceMenu.decode(source) != nil { appState.reportedClockSource = source }
            appState.rememberClockSourceChoice(source)
            errorMessage = nil
        } catch {
            errorMessage = unitBFollows
                ? ClockSourceMenu.refusedWithUnitBNote
                : "Error setting clock source: \(error.localizedDescription)"
        }
    }

    private func formatSampleRate(_ rate: Double) -> String { SampleRateText.format(rate) }
}

/// Device Info rows for the older converters: one per unit, by port, with
/// its X-Symphony firmware; a Device Type picker for a unit whose routing does
/// not say what it is; and the firmware notice, once, when a unit needs 2.7.
/// The authentication result is only in the copied details.
struct ConverterUnitRows: View {
    let appState: AppState
    let system: ConverterSystem

    var body: some View {
        let rows = system.deviceInfoRows(twoPortDriver: appState.secondPortState != nil)
        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
            LabeledContent(row.label, value: row.value)
        }
        // An older driver (the probe word) cannot take a Device Type.
        if !system.driverSupportsConverterControls,
           (system.ports[0] + system.ports[1]).contains(where: { !$0.deviceTypeChoices.isEmpty }) {
            Text(ConverterDriverText.update)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        ForEach(system.driverSupportsConverterControls
                ? system.ports[0] + (system.port2Counted ? system.ports[1] : []) : [], id: \.rowID) { unit in
            if let current = unit.deviceType, !unit.deviceTypeChoices.isEmpty {
                Picker("Device Type, port \(unit.port + 1) unit \(unit.address)", selection: Binding(
                    get: { current },
                    set: { appState.setConverterDeviceType($0, port: unit.port, address: unit.address) }).appliedAfterMenuCloses()) {
                    ForEach(unit.deviceTypeChoices) { Text($0.label).tag($0) }
                }
                .maestroHelp("Routing 0x0" + String(unit.routing, radix: 16, uppercase: true)
                      + " can be more than one unit. Choose the one that is connected.")
            }
        }
        ForEach(system.firmwareNotices, id: \.self) { notice in
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}

private extension ConverterUnit {
    var rowID: Int { port * 4 + address }
}

/// App Settings — Maestro itself, not the hardware: General, When a Device
/// Connects, Updates, Diagnostics, Feedback & Support and About. Everything here is
/// stored on the Mac; nothing on this page reads or writes the Symphony I/O.
struct AppSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(DiagnosticsRecorder.self) private var diagnostics
    @EnvironmentObject private var updates: UpdateController
    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = .auto
    @AppStorage(MaestroHelpModifier.preferenceKey) private var showTooltips = true
    @AppStorage("rememberControlTabScrollPositions") private var rememberControlTabScrollPositions = true
    @AppStorage("autoLaunchEnabled") private var autoLaunchEnabled = false
    @AppStorage("autoSwitchToSymphony") private var autoSwitchToSymphony = true
    @AppStorage("preferredUSBOutput") private var preferredUSBOutput = 0  // 0=Maestro USB, 1=USB Audio (Apple)
    @AppStorage("openMostRecentSetupAtLaunch") private var openMostRecentSetupAtLaunch = false
    /// Separate from Device Settings › Info's Copy so the two buttons never flash
    /// each other's checkmark.
    @State private var showSoftwareCopied: Bool = false

    var body: some View {
        Form {
            Section("General") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .maestroHelp("Auto follows your Mac’s appearance. Light and Dark apply only to Maestro.")
                .unredacted()

                Toggle("Show tooltips", isOn: $showTooltips)
                    .maestroHelp("Show short explanations when you hold the pointer over controls.")

                @Bindable var mutableAppState = appState
                Toggle("Meter Zone Coloring", isOn: $mutableAppState.showMeterZoneColoring)
                    .maestroHelp("When enabled, idle meter segments show a muted green/yellow/red gradient indicating their dB zone. When disabled, idle segments are a uniform gray.")

                Toggle("Remember Input, Output, and Mixer scroll positions", isOn: $rememberControlTabScrollPositions)
                    .maestroHelp("Keep each wide control tab at its current horizontal position until Maestro quits")

                Toggle(isOn: $openMostRecentSetupAtLaunch) {
                    InfoLabel(title: "Open the most recent setup file at launch",
                              paragraphs: SettingsInfoText.openRecentSetup,
                              // Help's presets and setup files answer is under Routing.
                              helpSection: .routing, appState: appState)
                }

                Toggle(isOn: $mutableAppState.hideRoutingNamePrefix) {
                    InfoLabel(title: "Hide the prefix letter in Input and Output Routing",
                              paragraphs: SettingsInfoText.hideRoutingPrefix,
                              helpSection: .routing, appState: appState)
                }

            }

            Section("When a Device Connects") {
                Toggle("Launch Maestro automatically when connecting a device", isOn: $autoLaunchEnabled)
                    .onChange(of: autoLaunchEnabled) { _, enabled in
                        AutoLaunchManager.shared.setEnabled(enabled)
                    }
                    .maestroHelp("Install a LaunchAgent that opens Maestro when a Symphony IO is plugged in")

                Toggle(isOn: $autoSwitchToSymphony) {
                    InfoLabel(title: "Automatically switch to Symphony when connected",
                              paragraphs: SettingsInfoText.autoSwitch, helpSection: .usbOutput, appState: appState)
                }
                    .maestroHelp("When you plug in the Symphony I/O, make it your Mac's output device automatically instead of having to pick it in the Sound menu.")

                if autoSwitchToSymphony && !appState.isControlOnlyUnit {
                    Picker(selection: $preferredUSBOutput) {
                        Text("Maestro USB (Recommended)").tag(0)
                        Text("USB Audio (No Keyboard Volume)").tag(1)
                    } label: {
                        InfoLabel(title: "Preferred USB output", paragraphs: SettingsInfoText.preferredUSBOutput,
                                  helpSection: .usbOutput, appState: appState)
                    }
                    .maestroHelp("Which device to select when the Symphony is connected over USB. 'Maestro USB' is recommended — it has working volume keys/slider. 'USB Audio' is Apple's raw device (lowest-latency recording, but no keyboard volume control).")
                }
            }

            Section("Updates") {
                Toggle(isOn: $updates.automaticallyChecksForUpdates) {
                    Text("Automatically check for updates")
                    Text("Updates are never installed automatically.")
                }
                    .maestroHelp(UpdateChannelCopy.automaticCheckHelp)
                    .unredacted()
                Button("Check for Updates…", action: updates.checkForUpdates)
                    .disabled(!updates.canCheckForUpdates)
                    .unredacted()
                UpdateChannelSettings()
            }

            // Diagnostics is offered on Stable and Beta
            // (DiagnosticsAvailability.showOnStable). Its own section: a
            // setting, where Feedback & Support holds ways to reach people
            // (owner, 2026-12-19). Left out, not shown empty, when hidden.
            if appState.controlOnlySimulation == nil, DiagnosticsAvailability.showsSwitch(betaChannel: updates.effectiveChannel == .beta,
                                                   recording: diagnostics.isRecording) {
                Section("Diagnostics") {
                    DiagnosticsSettingsRow()
                        .unredacted()
                }
            }

            Section("Feedback & Support") {
                // One row each, so the form draws a separator between them.
                VStack(alignment: .leading, spacing: 4) {
                    Button("Report a Bug ↗") { NSWorkspace.shared.open(appState.reportBugURL) }
                        .maestroHelp("Open a new issue in the project's GitHub repository in your browser.")
                    HStack(spacing: 4) {
                        Text("Enable diagnostics, reproduce the problem and share it. Without it, we can't investigate.")
                            .foregroundStyle(.secondary)
                        SeeHelpLink(section: .feedback, appState: appState, popover: .constant(false))
                    }
                    .font(.caption)
                }
                .unredacted()
                VStack(alignment: .leading, spacing: 4) {
                    Button("Discuss on Gearspace ↗") { NSWorkspace.shared.open(FeedbackLinks.discussion) }
                        .maestroHelp("Open the Symphony I/O thread on Gearspace in your browser to ask questions and share tips.")
                    Text("Community support from fellow Apogee users.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .unredacted()
                Text("This is a community project. Please don't contact Apogee for support with it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Device Settings › Info answers "what hardware is this". This answers
            // "what code is running", which is the other half of any bug report.
            // The driver extension's row stays with the hardware in Device Settings › Info.
            Section {
                let info = appState.softwareInfoReport
                LabeledContent("Maestro", value: info.versionLine)
                LabeledContent("macOS", value: info.osVersion)
                LabeledContent("Audio Path", value: info.audioPath)
                if let pciDeviceIdentifier = info.pciDeviceIdentifier {
                    LabeledContent("PCI Device", value: pciDeviceIdentifier)
                }
                LabeledContent("App Path", value: info.appPath)
                    .maestroHelp(info.appPath)
            } header: {
                HStack {
                    Text("About")
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(appState.softwareInfoReport.clipboardText, forType: .string)
                        showSoftwareCopied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            showSoftwareCopied = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showSoftwareCopied ? "checkmark" : "doc.on.doc")
                            Text(showSoftwareCopied ? "Copied!" : "Copy")
                        }
                        .foregroundStyle(showSoftwareCopied ? .green : .secondary)
                        .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .maestroHelp("Copy software info to clipboard")
                }
            }
        }
        .formStyle(.grouped)
        // The page colour behind every page (`ContentView`), not the form's own.
        .scrollContentBackground(.hidden)
        .navigationTitle("App Settings")
    }
}

/// Device Settings reads in two loads that finish at different moments. Each
/// hands its late values here; they are set together, in one change (one
/// fade), when every load still reading has handed its own over, or after
/// `limit`, so the page never waits long on a slow read (owner, 2026-12-19).
@MainActor
final class DeviceSettingsLateValues {
    static let limit: Duration = PageLoading.lookDelay
    private var reading: [String: Int] = [:]
    private var held: [String: () -> Void] = [:]

    func begin(_ load: String) { reading[load, default: 0] += 1 }

    /// A load that ended (finished, returned early or was cancelled) no
    /// longer holds the others back.
    func end(_ load: String) {
        if let count = reading[load] { reading[load] = count > 1 ? count - 1 : nil }
        if let own = held.removeValue(forKey: load) { own() }
        flushIfReady()
    }

    func apply(_ load: String, limit: Duration = DeviceSettingsLateValues.limit,
               _ values: @escaping () -> Void) async {
        held[load] = values
        if flushIfReady() { return }
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while held[load] != nil, clock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if let own = held.removeValue(forKey: load) { own() }
    }

    @discardableResult
    private func flushIfReady() -> Bool {
        guard !held.isEmpty, reading.keys.allSatisfy({ held[$0] != nil }) else { return false }
        let all = held
        held = [:]
        for values in all.values { values() }
        return true
    }
}


/// A Device Info version, with an orange warning icon when the unit reports a
/// version that is not the one in Apogee's last firmware release. The icon
/// links to the unofficial firmware updater's page.
private struct VersionLabel: View {
    let title: String
    let component: SymphonyVersionComponent
    var card: IOCardType? = nil
    let versions: SymphonyVersions?
    // Control-only firmware already arrived formatted in the helper status.
    var firmware: String? = nil
    @State private var showInfo = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            // In the place of an info icon, and opened the same way: a popover
            // that explains, with the link to the updater inside it.
            if let current = firmware ?? versions?.text(component),
               let latest = SymphonyLatestFirmware.latestText(component, card: card),
               firmware != nil ? current != latest : SymphonyLatestFirmware.isNotLatest(component, versions?.replies[component], card: card) {
                Button { showInfo.toggle() } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(RackPalette.warningText)
                }
                .buttonStyle(.plain)
                .maestroHelp("A newer version is available.")
                .accessibilityLabel("\(title): a newer version is available")
                .popover(isPresented: $showInfo, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("\(title) is at version \(current). The latest, "
                             + "from Apogee's last release (5.4c), is \(latest).")
                        Text("You can update it with the unofficial Symphony I/O MK1 Firmware "
                             + "Updater. Read its warnings first: use it at your own risk.")
                            .foregroundStyle(.secondary)
                        Link("Open the firmware updater's page", destination: SymphonyLatestFirmware.updaterURL)
                    }
                    .font(.callout)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 300, alignment: .leading)
                    .padding(14)
                }
            }
        }
    }
}
