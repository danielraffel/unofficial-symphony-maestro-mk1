import SwiftUI
import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import MaestroCore
import MaestroDevice


extension AppState {
    var showsMonitorToolbar: Bool {
        controlOnlyPair != nil || !isControlOnlyUnit || (controlOnlyPending == nil && controlOnly?.supportsMonitor == true)
    }

    var showsClearMetersCommand: Bool {
        controlOnlyPair != nil || !isControlOnlyUnit || controlOnly?.supportsMeters == true
    }

    func primaryLabel(_ text: String) -> String {
        controlOnlyPair == nil ? text : "Symphony 1 · \(text)"
    }

    var clearMetersTitle: String {
        controlOnlyPair == nil ? "Clear Meters" : "Clear Meters · Symphony 1"
    }
}

// MARK: - Status Bar

struct StatusBarClock {
    static let hdSource = "Pro Tools"
    let rate: Double?
    let source: String?
    let locked: Bool?
    let link: PortStatusMessage.Link

    @MainActor
    init(state: AppState, observedRate: Double?, observedSource: String, observedLock: Bool?) {
        link = state.transportType == .thunderbolt ? state.thunderboltPortLink : .other
        if let unit = state.controlOnly, state.isControlOnlyUnit {
            rate = state.controlOnlyMeasuredRate.map(Double.init)
            source = state.controlOnlyPending == nil && unit.identifier.mode == .proToolsHD ? Self.hdSource : nil
            locked = state.controlOnlyClock?.locked
        } else if state.controlOnlyPair != nil {
            rate = nil
            source = nil
            locked = nil
        } else {
            rate = observedRate
            source = observedSource == "—" ? observedSource : state.reportedClockSourceName(sampleRate: rate) ?? observedSource
            // Nil ("—") until the lock state has been read: before the first
            // reading it is unknown, and showing it as unlocked put a wrong
            // "Clock Mismatch" on the bar for a moment at every connect
            // (owner, 2026-12-19).
            let reported = state.reportedClockLocked ?? observedLock
            locked = state.routingHardwareAvailable
                ? (state.clockLockSuppressed ? true
                   : reported.map { ClockStatusRule.shownLocked(isUSB: state.transportType == .usb, reported: $0) })
                : nil
        }
    }

    var rateText: String {
        guard let rate, rate.isFinite, rate > 0 else { return "—" }
        return SampleRateText.format(rate)
    }
}

/// Persistent status bar above the detail pane.
/// Shows clock lock status, source, sample rate, and system status.
///
/// Evidence: `og_source/maestro2/App/Views/APMaestroFullViewWindow.m` — toolbar items
struct StatusBarView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var clockLocked: Bool?
    @State private var clockSourceDisplayName: String = "Internal"
    @State private var sampleRate: Double?
    @State private var showPortMessageInfo = false

    var body: some View {
        let clock = StatusBarClock(state: appState, observedRate: sampleRate, observedSource: clockSourceDisplayName, observedLock: clockLocked)
        // The status row is drawn for Symphony 1. Keep that exact attachment
        // for its Clear Meters action so a delayed click cannot target a new
        // unit occupying the same slot.
        let drawnAsControlOnly = appState.isControlOnlyUnit
        let drawnSession = appState.controlOnlySession
        let drawnUnit = drawnAsControlOnly ? drawnSession.connection(in: appState) : nil
        let clearMeters = {
            appState.clearMetersForDrawnControlOnly(unit: drawnUnit, session: drawnSession,
                                                    drawnAsControlOnly: drawnAsControlOnly)
        }
        // A control-only unit can be present before its clock read succeeds.
        let hardwareAvailable = clock.locked != nil
        let shownClockLocked = clock.locked == true
        HStack(spacing: 16) {
            // Clock status, rate and source, with their separators: held back
            // (their space kept) until the launch has settled, then shown
            // with the rest of the window in one fade.
            HStack(spacing: 16) {
            if appState.controlOnlyPair != nil {
                Text("Symphony 1").font(.caption)
            }
            // Clock lock indicator
            HStack(spacing: 4) {
                Image(systemName: shownClockLocked ? "lock.fill" : "lock.open")
                    .foregroundStyle(!hardwareAvailable ? Color.secondary : shownClockLocked ? .green : .red)
                    .font(.system(size: 11))
                Text(!hardwareAvailable ? "—" : PortStatusMessage.clock(locked: shownClockLocked, link: clock.link))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .maestroHelp(appState.primaryLabel(clockHelp(locked: clock.locked)))

            Divider().frame(height: 14)

            // Sample rate, then clock source: the order of Device Settings > Clock
            // A slot as wide as the widest rate, so the divider after it stays
            // put at every rate and the routing pages' Hardware column can
            // start under it; the icon and rate are centred in it, so a
            // shorter rate leaves the same space on both sides (owner,
            // 2026-12-17). The text face with even-width digits: a monospaced
            // face's space is a digit wide ("48  kHz").
            ZStack {
                rateLabel("176.4 kHz").hidden()
                rateLabel(clock.rateText)
            }
            .contentShape(Rectangle())
            .maestroHelp(appState.controlOnlyPair != nil ? "Sample rate measured by Symphony 1." : appState.isControlOnlyUnit ? "Sample rate measured by the Symphony I/O." : "Sample Rate. Change it in Device Settings > Clock.")

            if let source = clock.source {
                Divider().frame(height: 14)

                // Clock source
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(source)
                        .font(.system(size: 11))
                }
                .contentShape(Rectangle())
                .maestroHelp(appState.controlOnlyPair != nil ? "Pro Tools sets Symphony 1’s clock source." : appState.isControlOnlyUnit ? "Pro Tools sets the clock source." : "Clock Source: where the Symphony I/O takes its clock from. Change it in Device Settings > Clock.")
            }
            }
            // With two units the bar is full at the smallest window: these
            // stay on one line and the message shortens.
            .lineLimit(1)
            .fixedSize()
            .opacity(appState.launchRevealed ? 1 : 0)
            .animation(StatusFade.animation, value: appState.launchRevealed)

            Spacer(minLength: 0)

            // System status + reconnect. The whole message, icon included, is
            // one piece keyed by what it says: a change fades the old one out
            // where it was and the new one in where it belongs, so nothing
            // slides as the text width changes (owner, 2026-12-19).
            ZStack(alignment: .trailing) {
            HStack(spacing: 4) {
                if hasConnectionIssue {
                    Button {
                        Task { await appState.reconnectHardware() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                            Text(appState.endpointStatusMessage)
                                .font(.system(size: 11))
                                .foregroundStyle(.orange.opacity(0.8))
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .maestroHelp(appState.portStatusMessage ?? appState.endpointStatusMessage)
                    // "No hardware detected" / "Bus error" is the short form:
                    // the whole message is one click away, in the same
                    // pop-up as About Clock Status, About Ports and About VBus.
                    if let fullMessage = appState.portStatusMessage {
                        Button { showPortMessageInfo.toggle() } label: {
                            Image(systemName: "info.circle")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(PortStatusMessage.infoLabel)
                        .maestroHelp(fullMessage)
                        .popover(isPresented: $showPortMessageInfo, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(fullMessage)
                                SeeHelpLink(section: .troubleshooting, appState: appState, popover: $showPortMessageInfo)
                            }
                            .font(.callout)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 340, alignment: .leading)
                            .padding(14)
                        }
                    }
                } else {
                    if appState.connectionMode == .hardware, appState.launchRevealed,
                       appState.controlOnlyPair == nil || appState.controlOnly != nil {
                        Image(systemName: "cable.connector")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    }
                    Text(appState.endpointStatusMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .id(statusPieceID)
            .transition(.opacity)
            }
            // Every change of the message (and of the cable icon with it)
            // is the same short crossfade, never a jump for one and a fade
            // for another (owner, 2026-12-19).
            .animation(StatusFade.animation, value: statusPieceID)

            // Clear Meters — resets all peak hold and over indicators (fixed position, far right)
            Button {
                clearMeters()
            } label: {
                // The bar starts with "Symphony 1", so the name can go when
                // there is no room for it.
                ViewThatFits(in: .horizontal) {
                    Text(appState.clearMetersTitle).fixedSize()
                    Text("Clear Meters").fixedSize()
                }
                .font(.system(size: 11))
            }
            .accessibilityLabel(appState.clearMetersTitle)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(appState.isControlOnlyUnit && !appState.canClearControlOnlyMeters)
            .maestroHelp(appState.primaryLabel("Clear all peak hold and over indicators (Cmd+K)"))

        }
        .padding(.leading, 12)
        .padding(.trailing, 20)
        .padding(.vertical, 6)
        // The info button goes away with the message. Left true, its pop-up
        // would open by itself when a message next appears. On the bar, not
        // the button: the button is gone by the time this changes.
        .onChange(of: appState.portStatusMessage == nil) { _, gone in
            if gone { showPortMessageInfo = false }
        }
        // Its own band between the toolbar and the page: darker than the
        // page in dark, as before; in light a grey between the white toolbar
        // and the page, which the system bar material no longer gave in the
        // macOS 26 style (owner, 2026-12-16).
        // Set apart by tone alone, as in the original: a band a little darker
        // than both the toolbar and the page, with no lines, which drew too
        // much attention (owner, 2026-12-17).
        // Dark: #252525, a shade off the toolbar and the page so the band
        // is there without standing out; the darker band was too stark
        // (owner, 2026-12-17).
        // Its own half step between the toolbar and the page (`RackPalette.statusBar`).
        .background(RackPalette.statusBar)
        .task(id: statusSourceID) {
            if !appState.isControlOnlyUnit { await observeStatus() }
        }
        // Optical channel names follow the rate (`CardLayout.ChannelNaming`).
        .onChange(of: sampleRate) { _, rate in
            if let rate, rate > 0 { appState.channelNaming.sampleRate = rate }
        }
    }

    /// What the status message shows, as one key: its text, whether it is
    /// the reconnect button, and whether the cable icon is there.
    private var statusPieceID: String {
        let icon = appState.connectionMode == .hardware && appState.launchRevealed
        return "\(hasConnectionIssue)|\(icon)|\(appState.endpointStatusMessage)"
    }

    private var hasConnectionIssue: Bool {
        appState.controlOnlyNotAnswering != nil
            || appState.statusMessage.contains("not responding")
            || appState.statusMessage.contains("No hardware")
            || appState.statusMessage.contains("error")
            || appState.endpointDisconnected
    }

    private struct StatusSourceID: Hashable {
        let connection: ObjectIdentifier?
        let audioConnection: ObjectIdentifier?
        let ready: Bool
        let disconnected: Bool
        let reload: UUID
    }

    private var statusSourceID: StatusSourceID {
        StatusSourceID(connection: appState.device.map { ObjectIdentifier($0) },
                       audioConnection: statusConnection.map { ObjectIdentifier($0) },
                       ready: appState.isHardwareInitialized,
                       disconnected: appState.connectionMode == .disconnected,
                       reload: appState.viewReloadToken)
    }

    private func rateLabel(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "waveform")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(text).font(.system(size: 11).monospacedDigit())
        }
    }

    private func clockHelp(locked: Bool?) -> String {
        guard appState.controlOnlyPair != nil || appState.routingHardwareAvailable else { return "Clock Status: no hardware is connected." }
        guard let locked else { return "Clock status is unavailable." }
        if locked { return "Clock Status: the Symphony I/O is locked to its clock source." }
        if appState.isControlOnlyUnit { return "The Symphony I/O reports a clock mismatch." }
        return "Clock Status: the Symphony I/O is not locked to its clock source. Check Clock Source in Device Settings > Clock."
    }

    private var statusConnection: CoreAudioDeviceConnection? {
        (appState.device as? CoreAudioDeviceConnection) ?? appState.meterDevice
    }

    private func observeStatus() async {
        // Cleared only when there is nothing to read. A re-read of a connected
        // unit (the connection's state changes a few times while it starts)
        // keeps the values shown until new ones arrive; clearing them made the
        // rate and clock source blink to "—" (owner, 2026-12-18).
        guard appState.isHardwareInitialized,
              appState.connectionMode != .disconnected,
              let device = appState.device else {
            sampleRate = nil
            clockLocked = nil
            clockSourceDisplayName = "—"
            return
        }

        if let conn = statusConnection {
            do {
                let observation = try conn.observeNominalSampleRate()
                defer { observation.stop() }
                for await rate in observation.rates {
                    guard !Task.isCancelled else { return }
                    sampleRate = rate
                    clockSourceDisplayName = "Internal" // Avoid unstable HAL clock-source-name query during device reconnects
                    clockLocked = appState.clockLockSuppressed ? true : conn.isClockLocked
                }
            } catch {
                print("[Maestro] Status rate observation failed: \(error)")
                // Keep all status fields current even if this HAL device refuses
                // listener registration. The normal path remains event-driven.
                while !Task.isCancelled {
                    await loadStatus()
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { break }
                }
            }
        } else {
            // Explicit card simulation uses the existing connection observer.
            let address = PropertyAddress(selector: .sampleRate)
            let observer = PropertyObserver()
            await device.addListener(observer, for: address)
            await loadStatus()
            for await _ in observer.stream {
                guard !Task.isCancelled else { break }
                await loadStatus()
            }
            await device.removeListener(observer, for: address)
            observer.finish()
        }
    }

    private func loadStatus() async {
        guard !Task.isCancelled, !appState.isControlOnlyUnit, appState.device != nil else { return }
        guard let conn = statusConnection else {
            // No HAL device behind this connection (card simulation, or a
            // transport that presents none). Ask the connection directly rather
            // than leaving the bar on its initial state, which reads as a red
            // "Unlocked" on a device that is in fact internally clocked.
            if let device = appState.device {
                if let rate = (try? await device.getProperty(
                        PropertyAddress(selector: .sampleRate)))?.asFloat64, rate > 0 {
                    sampleRate = rate
                    clockSourceDisplayName = "Internal"
                }
                // `.clockStatus` is 0 when the PLL is locked.
                if let status = (try? await device.getProperty(
                        PropertyAddress(selector: .clockStatus)))?.asUInt32 {
                    clockLocked = (status == 0)
                }
            }
            return
        }
        if let rate = conn.nominalSampleRate { sampleRate = rate }
        clockSourceDisplayName = "Internal" // Avoid unstable HAL clock-source-name query during device reconnects
        // A rate change unlocks the PLL momentarily; see AppState.clockLockSuppressed.
        clockLocked = appState.clockLockSuppressed ? true : conn.isClockLocked
        print("[Maestro] loadStatus: rate=\(sampleRate ?? 0) clockSrc=\(clockSourceDisplayName) locked=\(clockLocked.map { "\($0)" } ?? "unread")")
    }

}

// MARK: - Monitor Toolbar

/// Simplified monitor controls in the macOS toolbar — mute icon + knob for Speaker, HP1, HP2.
/// Full controls (Dim, Mono, routing) remain on the Output tab.
struct MonitorToolbarView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.undoManager) private var undoManager

    @State private var isLoading = true
    @State private var undoSpeakerLevel: Double = -20
    @State private var undoHP1Level: Double = -20
    @State private var undoHP2Level: Double = -20

    @State private var controlKnobs = ControlOnlyKnobEdit()

    var body: some View {
        // Quick clicks on these buttons are not a title-bar double-click.
        toolbarContent.background(TitleBarDoubleClick.ExcludedArea())
    }

    @ViewBuilder private var toolbarContent: some View {
        if let page = ControlOnlyPage(appState) {
            HStack(spacing: 12) {
                if appState.controlOnlyPair != nil {
                    Text("Symphony 1").font(.caption)
                }
                ForEach(page.toolbarOutputs, id: \.self) { output in
                    if output != page.toolbarOutputs.first { Divider().frame(height: 20) }
                    controlOnlyOutput(output, page: page)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .disabled(appState.hardwareWritesSuspended)
            .onDisappear { controlKnobs.end() }
        } else if appState.controlOnlyPair != nil {
            HStack {
                Text("Symphony 1").font(.caption)
                ForEach(0..<3, id: \.self) { index in
                    muteButton(icon: index == 0 ? "speaker.wave.2.fill" : "headphones", muted: false) {}
                    toolbarKnob(value: .constant(-64), muted: false)
                }
            }
            .disabled(true)
            .maestroHelp("Waiting for Symphony 1.")
        } else {
            audioToolbar
        }
    }

    @ViewBuilder
    private func controlOnlyOutput(_ output: KeyboardVolumeOutput, page: ControlOnlyPage) -> some View {
        if let level = output.levelSelector, let mute = output.muteSelector {
            let muted = page.monitorMuted(mute, level: level)
            let speaker = output == .speakers
            let label = appState.primaryLabel(speaker ? "Speaker" : output.label(speakerMode: 0))
            let toggle = { _ = page.toggleToolbarMute(output) }
            let binding = controlKnobs.binding(level, page: page)
            #if DEBUG
            let _ = DrawnControls.record?("Toolbar mute " + label, .toggle(toggle))
            let _ = DrawnControls.record?("Toolbar level " + label, .level(binding))
            #endif
            HStack(spacing: 4) {
                muteButton(icon: speaker ? (muted ? "speaker.slash.fill" : "speaker.wave.2.fill") : (muted ? "headphones.slash" : "headphones"),
                           muted: muted, action: toggle)
                .maestroHelp("\(label): " + (muted ? "Unmute" : "Mute"))
                .modifier(MonitorReadingAvailability(unknown: page.reading(mute) == nil))

                toolbarKnob(value: binding, muted: muted,
                            onDragStateChange: { dragging in
                                if dragging { controlKnobs.begin(level, page: page) }
                                else { controlKnobs.end() }
                            })
                    .maestroHelp("\(label) level — drag to adjust")
                    .modifier(MonitorReadingAvailability(unknown: page.reading(level) == nil))
            }
            .disabled(speaker && !page.speakerControlsEnabled)
            .opacity(speaker && !page.speakerControlsEnabled ? 0.4 : 1)
        }
    }

    private var audioToolbar: some View {
        @Bindable var state = appState
        let um = undoManager
        let prevSpeakerLevel = undoSpeakerLevel
        let prevHP1Level = undoHP1Level
        let prevHP2Level = undoHP2Level
        let convertersOnly = appState.converterVolumeKeys
        // Converters with Volume Keys › Audio Output on None: the mixer level
        // stays at 0 dB and there is nothing to turn.
        let converterKeysOff = convertersOnly && appState.keyboardVolumeOutputAvailable
            && appState.keyboardVolumeOutput(for: .a) == .none
        let speakerControlsEnabled = (convertersOnly && !converterKeysOff) || (!convertersOnly && SpeakerOutputLogic.speakerControlsEnabled(
            mode: appState.speakerOutputMode,
            analogOutputChannels: appState.cardLayout.analogOutputStripCount))
        // Dimmed only once the cards are known: before that the speaker
        // knob would dim and come back at every launch.
        let speakerDimmed = !speakerControlsEnabled && appState.cardLayout.isKnown
        return HStack(spacing: 12) {
            // Speaker: mute icon + knob
            HStack(spacing: 4) {
                muteButton(
                    icon: appState.speakerMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    muted: appState.speakerMuted
                ) {
                    guard !appState.hardwareWritesSuspended else { return }
                    appState.speakerMuted.toggle()
                    let muted = appState.speakerMuted
                    appState.markSetupEdited(.monitorControls)
                    appState.showLevelOverlay(source: .speaker, level: appState.speakerLevel, muted: muted)
                    let prev = !muted
                    um?.registerUndo(withTarget: appState) { s in
                        Task { @MainActor in
                            guard !s.hardwareWritesSuspended else { return }
                            s.speakerMuted = prev
                            try? await s.device?.setProperty(
                                PropertyAddress(selector: .outputMute), value: .bool(prev))
                        }
                    }
                    um?.setActionName("Speaker Mute")
                    Task { await writeProperty(.outputMute, value: .bool(muted)) }
                    appState.writeASPMute(muted)
                }
                .maestroHelp(convertersOnly ? ConverterMonitorText.mute
                      : appState.speakerMuted ? "Speaker: Unmute" : "Speaker: Mute")
                .disabled(speakerDimmed)
                .allowsHitTesting(speakerControlsEnabled)
                .opacity(speakerDimmed ? 0.4 : 1)

                toolbarKnob(
                    value: $state.speakerLevel, muted: appState.speakerMuted,
                    onUserChange: { level in
                        guard !isLoading else { return }
                        // Writes are suspended: the unit keeps its level.
                        guard !appState.hardwareWritesSuspended else { appState.speakerLevel = prevSpeakerLevel; return }
                        um?.registerUndo(withTarget: appState) { s in
                            Task { @MainActor in
                                guard !s.hardwareWritesSuspended else { return }
                                s.speakerLevel = prevSpeakerLevel
                                try? await s.device?.setProperty(
                                    PropertyAddress(selector: .outputLevel),
                                    value: .uint32(UInt32(max(0, -prevSpeakerLevel))))
                            }
                        }
                        um?.setActionName("Speaker Level")
                        undoSpeakerLevel = level
                        appState.markSetupEdited(.monitorControls)
                        appState.showLevelOverlay(source: .speaker, level: level, muted: appState.speakerMuted)
                        Task { await writeProperty(.outputLevel, value: .uint32(UInt32(max(0, -level)))) }
                        appState.writeASPVolume(level)
                    }
                )
                .maestroHelp(convertersOnly ? ConverterMonitorText.volume
                      : "Speaker level — drag to adjust")
                .disabled(speakerDimmed)
                .allowsHitTesting(speakerControlsEnabled)
                .opacity(speakerDimmed ? 0.4 : 1)
            }

            Divider().frame(height: 20).symphonyOnly(convertersOnly)

            // HP1: mute icon + knob
            HStack(spacing: 4) {
                muteButton(
                    icon: appState.hp1Muted ? "headphones.slash" : "headphones",
                    muted: appState.hp1Muted
                ) {
                    guard !appState.hardwareWritesSuspended else { return }
                    appState.hp1Muted.toggle()
                    let muted = appState.hp1Muted
                    appState.markSetupEdited(.monitorControls)
                    appState.showLevelOverlay(source: .headphone1, level: appState.hp1Level, muted: muted)
                    let prev = !muted
                    um?.registerUndo(withTarget: appState) { s in
                        Task { @MainActor in
                            guard !s.hardwareWritesSuspended else { return }
                            s.hp1Muted = prev
                            await s.writeMonitorPanelHeadphoneMute(.headphone1, muted: prev)
                        }
                    }
                    um?.setActionName("Headphone 1 Mute")
                    Task { await appState.writeMonitorPanelHeadphoneMute(.headphone1, muted: muted) }
                    appState.writeASPMute(muted, output: .headphone1)
                }
                .maestroHelp(appState.hp1Muted ? "Headphone 1: Unmute" : "Headphone 1: Mute")

                toolbarKnob(
                    value: $state.hp1Level, muted: appState.hp1Muted,
                    onUserChange: { level in
                        guard !isLoading else { return }
                        // Writes are suspended: the unit keeps its level.
                        guard !appState.hardwareWritesSuspended else { appState.hp1Level = prevHP1Level; return }
                        um?.registerUndo(withTarget: appState) { s in
                            Task { @MainActor in
                                guard !s.hardwareWritesSuspended else { return }
                                s.hp1Level = prevHP1Level
                                try? await s.device?.setProperty(
                                    PropertyAddress(selector: .headphone1Level),
                                    value: .uint32(UInt32(max(0, -prevHP1Level))))
                            }
                        }
                        um?.setActionName("Headphone 1 Level")
                        undoHP1Level = level
                        appState.markSetupEdited(.monitorControls)
                        appState.showLevelOverlay(source: .headphone1, level: level, muted: appState.hp1Muted)
                        Task { await writeProperty(.headphone1Level, value: .uint32(UInt32(max(0, -level)))) }
                        appState.writeASPVolume(level, output: .headphone1)
                    }
                )
                .maestroHelp("Headphone 1 level — drag to adjust")
            }
            .symphonyOnly(convertersOnly)

            Divider().frame(height: 20).symphonyOnly(convertersOnly)

            // HP2: mute icon + knob
            HStack(spacing: 4) {
                muteButton(
                    icon: appState.hp2Muted ? "headphones.slash" : "headphones",
                    muted: appState.hp2Muted
                ) {
                    guard !appState.hardwareWritesSuspended else { return }
                    appState.hp2Muted.toggle()
                    let muted = appState.hp2Muted
                    appState.markSetupEdited(.monitorControls)
                    appState.showLevelOverlay(source: .headphone2, level: appState.hp2Level, muted: muted)
                    let prev = !muted
                    um?.registerUndo(withTarget: appState) { s in
                        Task { @MainActor in
                            guard !s.hardwareWritesSuspended else { return }
                            s.hp2Muted = prev
                            await s.writeMonitorPanelHeadphoneMute(.headphone2, muted: prev)
                        }
                    }
                    um?.setActionName("Headphone 2 Mute")
                    Task { await appState.writeMonitorPanelHeadphoneMute(.headphone2, muted: muted) }
                    appState.writeASPMute(muted, output: .headphone2)
                }
                .maestroHelp(appState.hp2Muted ? "Headphone 2: Unmute" : "Headphone 2: Mute")

                toolbarKnob(
                    value: $state.hp2Level, muted: appState.hp2Muted,
                    onUserChange: { level in
                        guard !isLoading else { return }
                        // Writes are suspended: the unit keeps its level.
                        guard !appState.hardwareWritesSuspended else { appState.hp2Level = prevHP2Level; return }
                        um?.registerUndo(withTarget: appState) { s in
                            Task { @MainActor in
                                guard !s.hardwareWritesSuspended else { return }
                                s.hp2Level = prevHP2Level
                                try? await s.device?.setProperty(
                                    PropertyAddress(selector: .headphone2Level),
                                    value: .uint32(UInt32(max(0, -prevHP2Level))))
                            }
                        }
                        um?.setActionName("Headphone 2 Level")
                        undoHP2Level = level
                        appState.markSetupEdited(.monitorControls)
                        appState.showLevelOverlay(source: .headphone2, level: level, muted: appState.hp2Muted)
                        Task { await writeProperty(.headphone2Level, value: .uint32(UInt32(max(0, -level)))) }
                        appState.writeASPVolume(level, output: .headphone2)
                    }
                )
                .maestroHelp("Headphone 2 level — drag to adjust")
            }
            .symphonyOnly(convertersOnly)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        // Sleep or wake validation: a change would never reach the unit.
        .disabled(appState.hardwareWritesSuspended)
        .task(id: appState.viewReloadToken) {
            await loadMonitorState()
        }
    }

    private func toolbarKnob(value: Binding<Double>, muted: Bool,
                             onUserChange: ((Double) -> Void)? = nil,
                             onDragStateChange: ((Bool) -> Void)? = nil) -> some View {
        RotaryKnobView(value: value, range: -64...0, step: 1, label: "", unit: "dB",
                       size: 28, defaultValue: nil,
                       arcColor: muted ? RackPalette.mute : RackPalette.knobRing,
                       externalReadout: true, omitsEmptyLabel: true,
                       onUserChange: onUserChange, onDragStateChange: onDragStateChange)
    }

    // MARK: - Mute Button

    private func muteButton(icon: String, muted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12))
                // One width for the speaker and both headphones, so the row
                // lines up; the widest icon (the speaker with waves) is 18.
                .frame(width: 28, height: 22)
                .background(RoundedRectangle(cornerRadius: 4).fill(muted ? RackPalette.mute : RackPalette.frameButton))
        }
        .buttonStyle(.plain)
        .foregroundStyle(muted ? Color.white : RackPalette.scaleText)
    }

    // MARK: - Hardware I/O

    private func writeProperty(_ selector: AudioPropertySelector, value: PropertyValue) async {
        do {
            try await appState.device?.setProperty(PropertyAddress(selector: selector), value: value)
        } catch {
            print("[Maestro] ERROR: writeProperty \(selector) failed: \(error)")
        }
    }

    private func loadMonitorState() async {
        defer { isLoading = false }
        guard let device = appState.device, !(device is ControlOnlyConnection) else { return }
        let deadline = Date().addingTimeInterval(30)
        while !appState.isHardwareInitialized {
            if Date() > deadline {
                print("[Maestro] loadMonitorState: timed out waiting for hardware init")
                return
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        // Not in Line mode: the unit's reading there is 0, not the speakers'
        // level (see `AppState.speakersInLine`).
        guard !Task.isCancelled, appState.device === device else { return }
        let inLine = await AppState.speakersInLine(device, known: appState.speakerOutputMode)
        do {
            if !inLine, let attenuation = (try await device.getProperty(PropertyAddress(selector: .outputLevel))).asUInt32 {
                let level = -Double(attenuation)
                appState.speakerLevel = level
                undoSpeakerLevel = level
            }
        } catch {
            print("[Maestro] ERROR: loadMonitorState outputLevel failed: \(error)")
        }
        guard !Task.isCancelled, appState.device === device else { return }
        await Self.reloadSpeakerMute(appState, inLine: inLine)
        do {
            if let attenuation = (try await device.getProperty(PropertyAddress(selector: .headphone1Level))).asUInt32 {
                let level = -Double(attenuation)
                appState.hp1Level = level
                undoHP1Level = level
            }
        } catch DeviceConnectionError.unsupportedProperty(_) {
        } catch {
            print("[Maestro] ERROR: loadMonitorState headphone1Level failed: \(error)")
        }
        do {
            if let mute = (try await device.getProperty(PropertyAddress(selector: .headphone1Mute))).asBool {
                appState.hp1Muted = mute
            }
        } catch DeviceConnectionError.unsupportedProperty(_) {
        } catch {
            print("[Maestro] ERROR: loadMonitorState headphone1Mute failed: \(error)")
        }
        do {
            if let attenuation = (try await device.getProperty(PropertyAddress(selector: .headphone2Level))).asUInt32 {
                let level = -Double(attenuation)
                appState.hp2Level = level
                undoHP2Level = level
            }
        } catch DeviceConnectionError.unsupportedProperty(_) {
        } catch {
            print("[Maestro] ERROR: loadMonitorState headphone2Level failed: \(error)")
        }
        do {
            if let mute = (try await device.getProperty(PropertyAddress(selector: .headphone2Mute))).asBool {
                appState.hp2Muted = mute
            }
        } catch DeviceConnectionError.unsupportedProperty(_) {
        } catch {
            print("[Maestro] ERROR: loadMonitorState headphone2Mute failed: \(error)")
        }
    }

    static func reloadSpeakerMute(_ appState: AppState, inLine: Bool) async {
        do {
            if !inLine, let mute = (try await appState.device?.getProperty(PropertyAddress(selector: .outputMute)))?.asBool {
                // A muted speaker stays muted, as with the original; only the
                // Mac's own mute control is brought into line.
                // On ThunderBridge/PCIe a speaker muted earlier in this session
                // is muted again when the unit comes back unmuted (replug).
                let kept = appState.transportType == .thunderbolt && appState.speakerMuted
                let decision = SpeakerMuteAdoption.decide(unitMuted: mute, keptMuted: kept)
                if decision.writeUnit {
                    print("[Maestro] Speaker was muted before the unit was lost; muting it again")
                    try? await appState.device?.setProperty(PropertyAddress(selector: .outputMute), value: .bool(true))
                }
                appState.speakerMuted = decision.showMuted
                if decision.tellMac { appState.writeASPMute(true) }
            }
        } catch {
            print("[Maestro] ERROR: loadMonitorState outputMute failed: \(error)")
        }
    }
}

// MARK: - Converters only (no Symphony I/O)

/// Text for the monitor controls when the cable has converters only. The
/// AD-16X, DA-16X, DD-16X and Rosetta 800 have no speaker or headphone outputs
/// (their user guides; Apogee's software had no monitor controls for them).
enum ConverterMonitorText {
    static let volume = "Volume — what the Mac's volume keys control on converters: "
        + "the level of Mixer 1, which reaches the converters only where Output Routing sends it "
        + "(by default every DAW output goes straight to its converter output). "
        + "Outputs routed directly are not affected. Master in the Mixer is separate."
    static let mute = "Mute — silences Mixer 1 (the Mac's mute key does the same)."
}

extension View {
    /// Leaves out a Symphony I/O-only control when the cable has converters
    /// only (owner, 2026-12-22: it was greyed out). Unchanged with a Symphony
    /// I/O connected.
    @ViewBuilder
    func symphonyOnly(_ convertersOnly: Bool) -> some View {
        if !convertersOnly { self }
    }
}

/// The one fade the status bar, the connection badge and Device Settings'
/// text values use when they change (owner, 2026-12-19: gentle, and the same
/// for every message).
enum StatusFade {
    static let animation: Animation = .easeInOut(duration: 0.2)
}
