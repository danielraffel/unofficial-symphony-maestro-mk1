import SwiftUI
import AppKit
import Observation
import os
import ApplicationServices
import CoreAudio
import CoreGraphics
import MaestroCore
import MaestroDevice

private struct ConverterConfigActivation: Equatable {
    let routing: [[UInt8]]
    let audioModeChanges: UInt32?
    let port2Active: Bool

    init(system: ConverterSystem, port2: SecondPortState?) {
        // Device Type changes the layout, but does not replace the chain.
        routing = [system.ports[0].map(\.routing), system.port2Counted ? system.ports[1].map(\.routing) : []]
        audioModeChanges = port2?.audioModeChanges
        port2Active = port2?.audioActive == true
    }
}

private struct UnitInputMeterLevels: Sendable {
    let analog: [MeterReading]
    let digital: [MeterReading]
    let overAnalog: Set<Int>
    let overDigital: Set<Int>
}

/// Session-scroll preference shared by the three horizontally wide control tabs.
/// Missing UserDefaults data means the feature is enabled by default.
enum ControlTabScrollPreferences {
    static var remembers: Bool {
        UserDefaults.standard.object(forKey: "rememberControlTabScrollPositions") as? Bool ?? true
    }
}

// MARK: - ASP Volume/Mute Callbacks

/// CoreAudio property listener callback for ASP volume changes.
/// Called when media volume keys change the "Symphony I/O : Maestro" device.
private func aspVolumeChanged(
    _ objectID: AudioObjectID,
    _ numberAddresses: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>,
    _ clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData else { return noErr }
    let context = Unmanaged<ASPListenerContext>.fromOpaque(clientData).takeUnretainedValue()
    DispatchQueue.main.async {
        context.state?.adoptMacMonitorChange(mute: false)
    }
    return noErr
}


/// CoreAudio property listener callback for ASP mute changes.
private func aspMuteChanged(
    _ objectID: AudioObjectID,
    _ numberAddresses: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>,
    _ clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData else { return noErr }
    let context = Unmanaged<ASPListenerContext>.fromOpaque(clientData).takeUnretainedValue()
    DispatchQueue.main.async {
        context.state?.adoptMacMonitorChange(mute: true)
    }
    return noErr
}

/// What the Mac-control and 8MicPre listeners are registered with: the state, held
/// weakly, so a call that arrives after the listeners were dropped (or
/// left on a device that has gone) reaches nothing.
final class ASPListenerContext: @unchecked Sendable {
    weak var state: AppState?
    init(_ state: AppState) { self.state = state }
}

/// The Core Audio calls behind the Mac-control listeners (tests record them).
struct ASPListenerHAL {
    typealias Call = (AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerProc,
                      UnsafeMutableRawPointer) -> OSStatus
    var add: Call
    var remove: Call
    /// The device is still in this process's Core Audio device list.
    var deviceExists: (AudioObjectID) -> Bool

    static var live: ASPListenerHAL { ASPListenerHAL(
        add: { device, address, proc, context in
            var address = address
            return AudioObjectAddPropertyListener(device, &address, proc, context)
        },
        remove: { device, address, proc, context in
            var address = address
            return AudioObjectRemovePropertyListener(device, &address, proc, context)
        },
        deviceExists: { device in
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            let system = AudioObjectID(kAudioObjectSystemObject)
            guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return false }
            return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).contains(device)
        }) }

    /// Tests: nothing reaches Core Audio.
    static var inert: ASPListenerHAL {
        ASPListenerHAL(add: { _, _, _, _ in noErr }, remove: { _, _, _, _ in noErr }, deviceExists: { _ in true })
    }
}

/// Exactly the listeners added, on the device they were added to.
struct ASPListenerRegistration {
    let device: AudioObjectID
    let listeners: [(address: AudioObjectPropertyAddress, proc: AudioObjectPropertyListenerProc)]
    let context: Unmanaged<ASPListenerContext>
}

private func micPreDAWPropertyChanged(
    _ objectID: AudioObjectID,
    _ numberAddresses: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>,
    _ clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    // A trigger only: the values come from the driver's per-unit, per-channel
    // records (see scheduleMicPreDAWRefresh), not from this HAL element.
    guard let clientData, numberAddresses > 0 else { return noErr }
    let context = Unmanaged<ASPListenerContext>.fromOpaque(clientData).takeUnretainedValue()
    DispatchQueue.main.async {
        context.state?.scheduleMicPreDAWRefresh(objectID: objectID)
    }
    return noErr
}

/// CoreAudio listener: fires when the system audio device list changes (a device is plugged in
/// or removed). Drives "auto-switch to Symphony when connected."
private func hardwareDevicesChanged(
    _ objectID: AudioObjectID,
    _ numberAddresses: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>,
    _ clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData else { return noErr }
    nonisolated(unsafe) let appState = Unmanaged<AppState>.fromOpaque(clientData).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            appState.handleHardwareDeviceListChanged()
        }
    }
    return noErr
}

// MARK: - Connection Mode

/// Whether the app is connected to real hardware or a simulator.
enum ConnectionMode: Equatable {
    /// Connected to real hardware via IOUSBHost.
    case hardware
    /// Using in-memory simulated device for development.
    case simulated
    /// No device connected.
    case disconnected
}

// MARK: - App State

/// Observable application state shared across views.
///
/// On launch, attempts to discover real hardware via IOUSBHost.
/// Falls back to a simulated device for development if no hardware found.
///
/// Evidence: `og_source/maestro2/App/Controllers/APApplicationDelegate.m`
@Observable
final class AppState: @unchecked Sendable {
    struct FrontPanelMicPreUpdate: Equatable {
        let unit: DeviceUnit
        let channel: Int
        let gain: Double
        let revision: Int
    }

    /// Latest hardware encoder gain, consumed by the Input page. This is a
    /// state update only: the front-panel path never writes the value back.
    var frontPanelMicPreUpdate: FrontPanelMicPreUpdate?
    private var frontPanelMicPreRevision = 0
    var phantomObservationRevision = 0
    /// dext 153, physical A0..7 then B0..7: a DAW switched phantom on and the
    /// unit took it (`PhantomDisplay.observedOn`). Display only, never saved.
    var phantomObservedOn: [Bool] = Array(repeating: false, count: 16)
    /// Maestro's own accepted 48V ON made while the unit's identity was not
    /// known, per unit, for the connection generation it was made in
    /// (`PhantomDisplay.finishProvenance`). Session memory only.
    @ObservationIgnored var pendingPhantomProvenance: [DeviceUnit: (generation: UUID, channels: Set<Int>)] = [:]
    /// Session-only Identify latches, one per unit connection.
    let identifyA = IdentifyState()
    let identifyB = IdentifyState()
    /// Identity belongs to the connection generation. Pending discovery blocks
    /// edits; failed discovery follows the existing migration receipts.
    var unitAIdentityState: UnitIdentityState = .pending
    var unitBIdentityState: UnitIdentityState = .pending
    var unitAIdentity: UInt64? {
        get { unitAIdentityState.identity }
        set { unitAIdentityState = newValue.map(UnitIdentityState.known) ?? .pending }
    }
    var unitBIdentity: UInt64? {
        get { unitBIdentityState.identity }
        set { unitBIdentityState = newValue.map(UnitIdentityState.known) ?? .pending }
    }
    var unitAGeneration = UUID()
    var unitBGeneration = UUID()
    var unitAIdentityTask: Task<UInt64?, Never>?
    var unitBIdentityTask: Task<UInt64?, Never>?

    var identityRecoveryRetried = false
    private weak var identityRetryConnection: AnyObject?
    var usbIdentityRestoreGeneration: UUID?
    var cardDiscoveryTask: Task<Void, Never>?
    private var cardDiscoveryTaskGeneration: UUID?
    private weak var cardDiscoveryTaskConnection: AnyObject?
    var usbMixerLifecycleRestoreGeneration: UUID?
    /// The running USB restore (`restoreUSBUnit`): one at a time per connection.
    @ObservationIgnored var usbRestoreTask: Task<Void, Never>?
    /// Retain the opt-in peer as the USB device disappears and reconnects.
    @ObservationIgnored var usbRestoreHoldPeer: XPCDeviceConnection?
    /// Which mixers the USB restore has written in full on this connection,
    /// since the unit last came back from a power cycle. Output Routing sends
    /// a route fed by a mixer only when that mixer is listed here.
    @ObservationIgnored var usbMixersWritten: (generation: UUID, helperEpoch: UInt64, mixers: [Bool])?
    /// The connection generation whose ordered USB restore ran to the end.
    @ObservationIgnored var usbRestoredGeneration: UUID?
    /// The USB restore did not finish (a mixer or a route is still owed):
    /// tried again by the meter loop, with a growing pause.
    @ObservationIgnored var usbRestoreOwed = false
    /// Headphone source IDs read from the unit for headphones with no Output
    /// Source saved on this Mac, for the connection (unit A generation) they
    /// were read on. Never saved (`followUnitHeadphoneSources`).
    @ObservationIgnored var usbUnitHeadphoneSources: (generation: UUID, ids: [Int: UInt32])?
    /// The installed USB helper is older than this app (a custom install
    /// that left the USB support out): no mixer is written under it.
    @ObservationIgnored var usbHelperOutdated = false
    /// Mixer edits are not sent over USB while the installed helper is older
    /// than this app (see `MixerEditorState.canEdit`).
    var usbMixerEditsBlockedByOldHelper: Bool { usbHelperOutdated && device is XPCDeviceConnection }
    @ObservationIgnored var usbRestoreServiceTask: Task<Void, Never>?
    @ObservationIgnored var usbRestoreRetryAttempts = 0
    @ObservationIgnored var usbRestoreRetryAfter = Date.distantPast
    @ObservationIgnored var usbHeadphoneIdentityMismatch: USBHeadphoneIdentityMismatch?
    /// The helper connection the USB restore last ran on: a helper that
    /// reconnects re-programs the direct routes, so the restore runs again.
    @ObservationIgnored var usbRestoredHelperEpoch: UInt64?
    /// The helper's configure count when the completed restore began
    /// (`serviceHelperReconfigure`); nil from a helper that does not say.
    @ObservationIgnored var usbRestoredHelperConfigures: UInt64?
    /// The connection generation whose input routing and device settings the
    /// restore has sent (a retry of owed mixers or routes leaves them alone).
    @ObservationIgnored var usbSettingsRestored: (generation: UUID, helperEpoch: UInt64)?
    /// When the last USB restore began, and for which connection generation.
    /// A loss that ends after a restore for the same generation began is
    /// that restore's to put right, not a second one's
    /// (`usbRestoreCoversLoss`).
    @ObservationIgnored var usbRestoreStarted: USBRestoreStart?
    /// The connection generation whose front-panel reset has put Maestro's
    /// saved state for the unit back to defaults (once per generation: a
    /// retry before 0xDB is cleared must not wipe edits made since).
    @ObservationIgnored var usbFrontPanelResetGeneration: UUID?
    /// The connection generation whose front-panel reset has lowered the
    /// speaker and headphone levels (once: a retry must not lower a level
    /// raised since; across relaunches `FrontPanelResetMarker` says so).
    @ObservationIgnored var usbFrontPanelResetLevelsGeneration: UUID?
    /// Each slot's card as read from the unit, with the connection and unit
    /// generation it was read on (`noteBoardRead`). Unlike `.detected`, this
    /// also holds a slot seen to be empty over USB
    /// (`XPCDeviceConnection.optionBoardReadsEmpty`), and it is only believed
    /// for the connection and generation that read it
    /// (`frontPanelResetCardRefusal`).
    @ObservationIgnored var boardReadsOnConnection: [Int: BoardReadOnConnection] = [:]
    /// The pause between the two checks of a front-panel reset request
    /// (`XPCDeviceConnection.confirmFrontPanelReset`).
    @ObservationIgnored var usbResetConfirmSeparation: Duration =
        TestEnvironment.isRunningTests ? .milliseconds(1) : .milliseconds(100)
    /// How many USB restores have begun (past their guards), for the log and
    /// the tests.
    @ObservationIgnored var usbRestoreRuns = 0
    /// ThunderBridge: the app asked for the restore (the connection's ledger,
    /// `ThunderboltDeviceConnection.cardMixers`, says by itself when one is
    /// owed), whether one is running, and when to try next.
    @ObservationIgnored var cardOutputTableReplayNeeded = false
    @ObservationIgnored var cardOutputRestoreRunning = false
    @ObservationIgnored var cardOutputRetryAttempts = 0
    @ObservationIgnored var cardOutputRetryAfter = Date.distantPast
    /// Checks in a row that found the cards or the unit's identity unread,
    /// and the driver state in which the direct defaults were then written
    /// (`cardRestoreStillBlocked`).
    @ObservationIgnored var cardBlockedChecks = 0
    @ObservationIgnored var cardBlockedConnection: ObjectIdentifier?
    @ObservationIgnored var cardDirectFallback: (connection: ObjectIdentifier, epoch: UInt64)?
    /// 64 channels: the pause after a replay that did not complete, and the
    /// connections on which the reset's default input tables have landed.
    @ObservationIgnored var twoUnitRetryAttempts = 0
    @ObservationIgnored var twoUnitRetryAfter = Date.distantPast
    @ObservationIgnored var twoUnitResetDefaultsSent: (a: ObjectIdentifier, b: ObjectIdentifier)?
    /// Whose saved state the connection's card mixer marks were written from.
    @ObservationIgnored var cardRestoreOwner: (connection: ObjectIdentifier, owner: CardRestoreOwner)?
    /// The strips' card inputs when `cardRestoreOwner` was recorded.
    @ObservationIgnored var cardRestoreStripInputs: [[Int?]]?
    /// Counts Output Routing edits, so a restore can tell one happened under it.
    @ObservationIgnored var outputRouteEdits: UInt64 = 0
    @ObservationIgnored var outputRouteDeferredSinceSave = false
    /// A bundle recall has sent its first write (a failure after that leaves
    /// the unit differing from what is saved).
    @ObservationIgnored var recallWritesStarted = false
    /// Pause between a card mixer's writes, and before a whole-mixer write is
    /// started again after an edit (tests set zero).
    @ObservationIgnored var cardMixerCommandGap: Duration = CardMixerReplay.commandGap
    @ObservationIgnored var cardMixerEditQuietWindow: Duration = CardMixerReplay.quietWindow
    /// Status bar text while saved routing or mixer state is not on the unit
    /// yet (`updateRestoreStatus`).
    var restoreStatusNote: String?
    /// The note is in the status bar only once it has lasted
    /// `restoreNoteDelay` (the pages' one-second rule): a restore that ends
    /// sooner never shows it, so a launch changes the message once
    /// (owner, 2026-12-19).
    var restoreNoteShown = false
    @ObservationIgnored var restoreNoteDelay: Duration = PageLoading.lookDelay
    @ObservationIgnored var restoreNoteTask: Task<Void, Never>?
    /// One-time explanation shown after the driver-144 fader migration.
    var mixerHeadroomNotice: String?
    /// The ThunderBridge connection `thunderboltAppliedChannelOrder` was read
    /// from: a new connection reads it afresh, a rediscovery of the same one
    /// keeps it.
    @ObservationIgnored weak var thunderboltAppliedChannelOrderConnection: ThunderboltDeviceConnection?
    /// A headphone crosspoint was skipped while the ThunderBridge order was
    /// not known: written once it is (`thunderboltChannelOrderDidChange`).
    @ObservationIgnored var thunderboltHeadphoneCrosspointOwed = false
    /// Observation token for per-unit preferences stored outside the model.
    var unitPreferenceRevision = 0
    /// Pause between the strip writes of a USB mixer restore (tests set zero).
    @ObservationIgnored var usbMixerStripSpacing: Duration = .milliseconds(5)
    /// The least time between two transfers of a USB restore that asks the
    /// unit before it writes, while no mixer feeds an output (audio plays
    /// throughout it); zero under the tests.
    @ObservationIgnored var usbRestoreReadSpacing: Duration =
        TestEnvironment.isRunningTests ? .zero : .milliseconds(25)
    /// The least time before each read of a USB restore, also while a mixer
    /// feeds an output and the restore otherwise goes at its own pace: the
    /// mixer strip reads are not sent as one burst. Zero under the tests.
    @ObservationIgnored var usbRestoreMinimumReadGap: Duration =
        TestEnvironment.isRunningTests ? .zero : .milliseconds(3)
    @ObservationIgnored var cachedMixerPreferences: (key: String, value: MixerPreferences)?
    /// D5: which mixers are restored on which driver instance (keyed by the
    /// driver's own nonce), the stored restore task, and whether launch or
    /// reconnect asked for it while unit A's identity was still pending.
    @ObservationIgnored var cardMixerLedger = CardMixerRestoreLedger()
    @ObservationIgnored var cardMixerRestoreRun: CardMixerRestoreRun?
    @ObservationIgnored var cardMixerRestoreAwaitingIdentity = false
    @ObservationIgnored var cardMixerRestoreRequested = false
    /// Port-2 converter mixer strips are restored after the driver reports
    /// active 64-channel audio. A new activation, reconnect or wake replays
    /// the saved chain state.
    @ObservationIgnored var converterMixerRestoreActivation: ConverterMixerActivation?
    @ObservationIgnored var converterMixerRestoreInFlight = false
    @ObservationIgnored let converterMixerTopologyGeneration = MixerEditGeneration()
    /// Converter routing is restored once per chain and serving driver
    /// activation. The audio-mode counter catches a fresh 64-channel
    /// activation, while the driver nonce catches a restart that reused the
    /// same topology counters.
    @ObservationIgnored var converterRoutingRestoreActivation: ConverterMixerActivation?
    @ObservationIgnored var converterRoutingRestoreInFlight = false
    @ObservationIgnored var converterRoutingRestoreOwed = false
    @ObservationIgnored private var converterRoutingPendingEdits = 0
    @ObservationIgnored private var converterRoutingRestoreNonce: UInt64?
    @ObservationIgnored var converterRoutingNeedsDefaults: Set<String> = []
    /// A converter preset is being written (about a second): routing and
    /// mixer edits wait, so none is saved under the preset.
    @ObservationIgnored var converterPresetLoading = false
    /// A converter preset failed partway: what is saved goes back on the units.
    @ObservationIgnored var converterPresetRestoreOwed = false
    @ObservationIgnored var converterPresetRestoreAttempts = 0
    @ObservationIgnored var converterPresetRestoreAfter = Date.distantPast
    @ObservationIgnored let converterRoutingEditGeneration = MixerEditGeneration()
    @ObservationIgnored var mixerResetsInFlight = 0
    @ObservationIgnored private var converterConfigApplyTask: Task<Void, Never>?
    @ObservationIgnored private var converterConfigApplyProgress: (activation: ConverterConfigActivation, sends: Int)?

    func retryFailedIdentityOnRecovery() {
        guard unitAIdentityState == .failed, !identityRecoveryRetried,
              identityRetryConnection === (device as AnyObject?) else { return }
        identityRecoveryRetried = true
        unitAIdentityState = .pending
    }

    func invalidateUnitAIdentity() {
        unitAIdentityTask?.cancel()
        unitAIdentityTask = nil
        unitAGeneration = UUID()
        controlOnlySession.wakeKnobs()
        usbIdentityRestoreGeneration = nil
        // A loss seen on the connection that is going away is not this new
        // connection's: its discovery restores the unit once.
        usbLoss = USBLossDetector()
        // Keep the discovery handle until its task has been cancelled and
        // awaited by the next owner. This prevents a replacement discovery
        // from running concurrently against a retired connection.
        // Discovery's own unit/converter findings invalidate identity; that
        // must not cancel the discovery that made them (it re-captures the
        // generation and continues).
        if !discoveryOwnsInvalidation { cardDiscoveryTask?.cancel() }
        unitAIdentityState = .pending
    }
    @ObservationIgnored var discoveryOwnsInvalidation = false

    func invalidateUnitBIdentity() {
        unitBIdentityTask?.cancel()
        unitBIdentityTask = nil
        unitBGeneration = UUID()
        unitBIdentityState = .pending
        unitBIdentityAttempted = false
    }
    /// Latches the single unit-B identity attempt for the current connection.
    var unitBIdentityAttempted = false

    /// Whether a unit is there to write to. Routing pages disable Reset
    /// Routing, Identify and preset loading while this is false, and the
    /// status bar shows dashes. Simulation counts as connected.
    var routingHardwareAvailable: Bool {
        Self.routingHardwareAvailable(mode: connectionMode, hasDevice: device != nil)
    }

    nonisolated static func routingHardwareAvailable(mode: ConnectionMode, hasDevice: Bool) -> Bool {
        mode != .disconnected && hasDevice
    }

    /// Currently connected device (real or simulated).
    var device: (any DeviceConnection)? {
        willSet {
            if device !== newValue {
                if newValue is XPCDeviceConnection || newValue is ThunderboltDeviceConnection {
                    USBPlanRow.retryDiscards(on: (newValue as? XPCDeviceConnection) ?? lastUSBPlanConnection)
                }
                usbPlanDebounce?.cancel()
                if !placingControlOnlySessions, controlOnlyPair != nil { endControlOnlyPair() }
                if device is ControlOnlyConnection && !placingControlOnlySessions {
                    controlOnlyCards = (nil, nil)
                    controlOnlyMeterPoll?.stop(self)
                    controlOnlyMeterPoll = nil
                    controlOnlyLevelGesture = nil
                    controlOnlyRows = []
                    controlOnlyReport = nil
                    controlOnlyUnits = []
                    controlOnlyPending = nil
                    controlOnlyFormatWrites = nil
                    controlOnlyClock = nil
                    controlOnlyBusy = false
                }
                if !(newValue is XPCDeviceConnection || newValue is ControlOnlyConnection),
                   !(device is ControlOnlyConnection && newValue == nil) {
                    usbRestoreHoldPeer = nil
                }
                lastMacMonitorWrite = nil
                suppressMacVolumeOverlay()
                if hardwareWritesSuspended {
                    newValue?.hardwareWriteGate?.holdForValidation()
                    reconnectRequestedWhileSuspended = true
                    wakeStableRecoveryCount = nil
                    wakeStableProbeCount = 0
                }
                // D5: the restore belongs to the connection it started on.
                cardMixerRestoreRun?.task.cancel()
                cardMixerRestoreRun = nil
                cardMixerRestoreAwaitingIdentity = false
                cardMixerRestoreRequested = false
                converterMixerTopologyGeneration.invalidate()
                converterMixerRestoreActivation = nil
                converterRoutingRestoreActivation = nil
                converterRoutingRestoreOwed = true
                converterConfigApplyProgress = nil
                identifyA.reset()
                identifyB.reset()
                invalidateUnitAIdentity()
                invalidateUnitBIdentity()
                unitBIdentityAttempted = false
                identityRecoveryRetried = false
                identityRetryConnection = newValue as AnyObject?
                thunderboltInputRoutingWritten = false
                thunderboltInputTableUncertain = false
                thunderboltInputTableRetries = 0
                thunderboltCaptureRoutesCache.removeAll()
            }
        }
    }
    /// Currently selected navigation area.
    var selectedArea: NavigationArea = .launchDefault {
        didSet {
            if oldValue != selectedArea {
                controlOnlyMeterPoll?.stop(self)
                secondControlOnlySession?.meterPoll?.stop(self)
            }
        }
    }
    /// Which mix the Mixer tab was last showing (0 = Mix 1, 1 = Mix 2), so
    /// leaving the tab and coming back does not silently return to Mix 1 and
    /// put someone's hands on the wrong mixer. Kept until Maestro quits; a
    /// fresh launch starts on Mix 1.
    var lastSelectedMixer: Int = 0
    /// Whether to show the About panel.
    var showAbout: Bool = false
    /// The section Help opens at, once (a pop-up's "See Help for more.").
    var helpSection: HelpSectionID?

    /// What Help is asked to show. `HelpWindow.open` also opens the window.
    func openHelp(at section: HelpSectionID? = nil) {
        helpSection = section
    }
    /// Connection mode.
    var connectionMode: ConnectionMode = .disconnected {
        didSet {
            if connectionMode == .disconnected {
                converterMixerTopologyGeneration.invalidate()
                converterMixerRestoreActivation = nil
                converterRoutingRestoreActivation = nil
                converterRoutingRestoreOwed = true
                converterConfigApplyProgress = nil
                invalidateUnitAIdentity()
                invalidateUnitBIdentity()
                identifyA.reset()
                identifyB.reset()
            }
        }
    }
    /// Active transport type (USB or Thunderbolt).
    var transportType: TransportType? = nil {
        didSet {
            if let transportType, transportType != oldValue { LaunchLayout.remember(transportType, in: stateDefaults) }
            if transportType != .usb {
                followFrontPanelHelperValue = false
                followFrontPanelHelperKnown = false
                usbHelperVersionKnown = false
            }
        }
    }
    /// Whether the transport itself is present. ThunderBridge can remain
    /// enumerated while the downstream Symphony is powered off, so this must
    /// not be inferred from `connectionMode`.
    var transportPresent: Bool = false
    /// Status message for the user.
    var statusMessage: String = "Initializing..."
    /// USB control-only Symphony modes have no Core Audio device. The helper's
    /// status reply identifies the attachment for signed property requests.
    var controlOnlySession = ControlOnlySession()
    var secondControlOnlySession: ControlOnlySession?
    @ObservationIgnored var controlOnlyPairEnabled = false
    var controlOnlyPair: ControlOnlyPair?
    @ObservationIgnored var placingControlOnlySessions = false
    @ObservationIgnored var controlOnlyDiscoveryEpoch = 0
    @ObservationIgnored var controlOnlyPairRefusedSet: [UInt64: UInt16]?
    @ObservationIgnored var controlOnlyPairRetryAt: TimeInterval = 0
    @ObservationIgnored var controlOnlyPreference: ControlOnlyUnitInfo?
    var controlOnly: ControlOnlyConnection? { controlOnlySession.connection(in: self) }
    var isControlOnlyUnit: Bool {
        // A listed pair owns the pages even while both units are opening.
        controlOnlyPair != nil || controlOnlySession.isActive(in: self)
    }
    /// Whether the connected Symphony is in Pro Tools HD or Standalone mode;
    /// nil while none is connected, which says nothing about the mode.
    var connectedControlOnly: Bool? {
        if isControlOnlyUnit { return true }
        return device == nil || device is ControlOnlyConnection ? nil : false
    }
    let controlOnlySimulation: ControlOnlySimulation?
    var controlOnlyStatusLine: String? {
        guard isControlOnlyUnit, controlOnlyPending == nil else { return nil }
        if controlOnlyPair != nil {
            return controlOnlyUnits.map { $0.mode.modeDescription }.joined(separator: " · ")
        }
        if let unit = controlOnly { return unit.identifier.mode == .proToolsHD ? "Pro Tools HD mode" : "Standalone mode" }
        return "Waiting for Symphony 1…"
    }
    var controlOnlySettingsCaption: String {
        controlOnlySettingsSession?.connection(in: self)?.identifier.mode == .proToolsHD
            ? "Pro Tools controls clock, sample rate and routing."
            : "Set clock and sample rate on the front panel. Headphone sources follow the routing stored in the unit."
    }
    /// The unit that stopped answering: "Symphony", or which one of two.
    var controlOnlyNotAnswering: String? {
        guard isControlOnlyUnit || controlOnlyPair != nil else { return nil }
        guard controlOnlyPair != nil else { return controlOnlySession.notAnswering ? "Symphony" : nil }
        let first = controlOnlySession.notAnswering, second = secondControlOnlySession?.notAnswering == true
        return first && second ? "Symphony 1 and 2" : first ? "Symphony 1" : second ? "Symphony 2" : nil
    }
    /// The helper's additive list of control-only units. An older helper leaves
    /// this empty and keeps the original single-unit layout.
    var controlOnlyUnits: [ControlOnlyUnitInfo] = []
    /// Two or more units are listed and none has answered yet. Observed, and
    /// `shown` is stored: a page redraws for a changed value, not for the time.
    struct WaitingForControlOnlyUnit: Equatable {
        let since: TimeInterval
        var selected: UInt64?
        var shown = false
        var refused = false

        var message: String {
            refused ? "That Symphony choice did not work. Pick a Symphony to connect." : "Connecting to a Symphony…"
        }
    }
    private(set) var controlOnlyWaiting: WaitingForControlOnlyUnit?
    /// The numbered physical locations that were present when a selection
    /// ended. A later bind resolves the open unit against these locations.
    /// Keeping locations instead of a bare number avoids naming a unit that
    /// disappeared while the helper was switching.
    @ObservationIgnored private var controlOnlyEndedSelectionLocations: [UInt32]?
    var controlOnlyStartupPickerVisible: Bool {
        controlOnly == nil && connectionMode == .disconnected
            && controlOnlyWaiting?.shown == true && controlOnlyUnits.count >= 2
    }

    /// Nothing is left to wait for. With one unit there never was, and nothing changes.
    private func endControlOnlyWaiting(includingBound: Bool = false) {
        let wasVisible = controlOnlyWaiting?.shown == true || (controlOnly == nil && controlOnlyPending != nil)
        if controlOnlyWaiting != nil { controlOnlyWaiting = nil }
        guard includingBound || controlOnly == nil else { return }
        if !controlOnlyUnits.isEmpty { controlOnlyUnits = [] }
        if controlOnlyPending != nil { controlOnlyPending = nil }
        if wasVisible, connectionMode == .disconnected { statusMessage = "Symphony disconnected" }
    }

    /// Core Audio ownership supersedes control-only discovery. This is the
    /// single cleanup used by launch, reconnect and device-list ownership
    /// paths, and invalidates late replies from an old picker probe.
    @MainActor
    func clearControlOnlyDiscoveryState() {
        if controlOnlyPairEnabled {
            controlOnlyDiscoveryEpoch &+= 1
            controlOnlyPairRefusedSet = nil
            if controlOnlyPair != nil { disconnectControlOnlyPair() }
        }
        endControlOnlyWaiting(includingBound: true)
        if controlOnlyEndedSelectionLocations != nil { controlOnlyEndedSelectionLocations = nil }
        if controlOnlyProbe != nil { controlOnlyProbe = nil }
    }
    var controlOnlyUnitPickerVisible: Bool {
        (isControlOnlyUnit || controlOnlyStartupPickerVisible) && controlOnlyUnits.count >= 2
    }
    struct PendingControlOnlySelection {
        let id = UUID()
        var unit: ControlOnlyUnitInfo
        let number: Int
        let started: TimeInterval
        let numberedLocations: [UInt32]
        // nil until the request returns. A timeout is a completed request
        // whose outcome must be learned from a fresh status reply.
        var receipt: ControlOnlySelectionResult?
    }
    var controlOnlyPending: PendingControlOnlySelection?
    var controlOnlyPickerSelection: UInt64 {
        if controlOnlyPair != nil, controlOnlyUnits.count == 2 {
            return controlOnlyUnits[selectedUnit == .a ? 0 : 1].registryID
        }
        if let pending = controlOnlyPending {
            return pending.unit.registryID
        }
        if controlOnlyStartupPickerVisible { return controlOnlyWaiting?.selected ?? 0 }
        return controlOnlyUnits.first(where: { $0.isCurrent })?.registryID ?? 0
    }
    /// The device name in Device Settings: with two units, the one shown, by
    /// the name its switch and the Input and Output pages use.
    var controlOnlyDeviceName: String {
        guard controlOnlyUnits.count >= 2,
              let index = controlOnlyUnits.firstIndex(where: { $0.registryID == controlOnlyPickerSelection })
        else { return "Symphony I/O" }
        return "Symphony \(index + 1)"
    }
    @ObservationIgnored private var controlOnlyPresenceCheck: Task<Void, Never>?
    /// One probe connection reused until it binds to a unit, so a unit that
    /// has not answered yet does not cost a new helper connection per poll.
    @ObservationIgnored private var controlOnlyProbe: (any XPCTransport)?
    @ObservationIgnored let launchUptime = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored var firstControlConnect: TimeInterval?
    @ObservationIgnored var lastControlPresence: String?
    @ObservationIgnored var usbDiagnosticEvents: [String] = []
    @ObservationIgnored var usbMeterEvents: [String] = []
    @ObservationIgnored var usbMeterStatistics = MeterReadStatistics()
    @ObservationIgnored var thunderboltMeterStatistics = MeterReadStatistics()
    /// Set when a unit meter reply arrives so the display pass runs at once.
    @ObservationIgnored var unitMeterReplyArrived = false
    /// The card's own meter frames, so a new one is shown when it is written.
    @ObservationIgnored var cardMeterFrames = CardMeterFrames()
    /// A new frame the wait found, for the pass it starts.
    @ObservationIgnored var cardMeterWordsFound: [UInt32]?
    @ObservationIgnored var cardMeterStatistics = CardMeterStatistics()

    @MainActor @discardableResult
    func selectControlOnlyUnit(_ unit: ControlOnlyUnitInfo) -> Task<Void, Never>? {
        if controlOnlyPair != nil {
            guard let index = controlOnlyUnits.firstIndex(where: { $0.registryID == unit.registryID }) else { return nil }
            selectedUnit = index == 0 ? .a : .b
            return nil
        }
        guard controlOnlyUnitPickerVisible,
              let index = controlOnlyUnits.firstIndex(where: { $0.registryID == unit.registryID }),
              unit.registryID != 0, controlOnlyPending != nil || !controlOnlyUnits[index].isCurrent else { return nil }
        let pending = PendingControlOnlySelection(unit: controlOnlyUnits[index], number: index + 1,
                                                  started: controlOnlyNow(),
                                                  numberedLocations: controlOnlyUnits.map(\.locationID))
        controlOnlyEndedSelectionLocations = nil
        controlOnlyPending = pending
        statusMessage = "Connecting to Symphony \(pending.number)…"
        noteUSBEvent("Symphony choice: picked Symphony \(pending.number) of \(controlOnlyUnits.count)")

        // Only the output format writes need the old gate. Show the pick
        // immediately and let the last write wake the latest selection.
        if let writes = controlOnlySession.formatWrites {
            return Task { @MainActor [weak self] in
                _ = await writes.result
                guard let self, controlOnlyPending?.id == pending.id else { return }
                await sendControlOnlySelection(pending).value
            }
        }
        return sendControlOnlySelection(pending)
    }

    /// Decide before either the picker or the edit resumes. If the target
    /// vanished, the original edit does its normal readback exactly once.
    @MainActor
    func finishControlOnlyFormatWrites(on unit: ControlOnlyConnection, session: ControlOnlySession) {
        guard session.connection(in: self) === unit else { return }
        session.formatWrites = nil
        guard let pending = controlOnlyPending,
              !controlOnlyUnits.contains(where: { $0.registryID == pending.unit.registryID }) else { return }
        controlOnlyPending = nil
        statusMessage = controlOnlySimulation == nil ? "Connected via USB" : "Simulated"
    }

    @MainActor
    private func sendControlOnlySelection(_ pending: PendingControlOnlySelection) -> Task<Void, Never> {
        let connection = controlOnly
        let transport: any XPCTransport
        if let connection { transport = connection.transport }
        else if let probe = controlOnlyProbe { transport = probe }
        else {
            let probe = controlOnlyTransport()
            controlOnlyProbe = probe
            transport = probe
        }
        connection?.hardwareWriteGate?.retire()
        controlOnlyMeterPoll?.stop(self)
        controlOnlyMeterPoll = nil
        controlOnlyLevelGesture = nil
        controlOnlyKnobOwners.removeAll()
        controlOnlyRows = []
        controlOnlyCards = (nil, nil)
        controlOnlyClock = nil
        controlOnlyBusy = false
        return Task { @MainActor [weak self] in
            guard let self, controlOnlyPending?.id == pending.id else { return }
            let result = await transport.selectControlOnlyUnitResult(registryID: pending.unit.registryID)
            guard controlOnlyPending?.id == pending.id else { return }
            controlOnlyPending?.receipt = result
            if result == .refused {
                noteUSBEvent("Symphony choice: helper did not accept Symphony \(pending.number)")
            }
            await checkControlOnlyPresence()
        }
    }

    var controlOnlyMeasuredRate: Int? { controlOnlyClock?.measuredRate }
    @ObservationIgnored private var controlOnlyMonitor: Task<Void, Never>?
    @ObservationIgnored var makeUSBConnection: ((USBDeviceIdentifier) -> XPCDeviceConnection)?
    @ObservationIgnored var controlOnlyNow: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @ObservationIgnored var bridgeWatchProbe: (@Sendable (AudioDeviceID) -> Bool)?
    @ObservationIgnored var launchPCIIsPresent = { SystemExtensionInstaller.shared.isThunderBridgePresent() }
    @ObservationIgnored var controlOnlyDiscovery: () -> Bool = { IOUSBHostDiscovery.hasControlOnlyUnit() }
    @ObservationIgnored var controlOnlyTransport: @Sendable () -> any XPCTransport = { MachXPCTransport() }
    /// The debug card-simulation request this process was launched with, or nil.
    ///
    /// Non-nil means: no hardware discovery, no reconnects, no device-list
    /// listener — the session is pinned to the simulated unit so the forced
    /// board types can never be clobbered by a real `0xA1` read, and nothing the
    /// harness does can reach a real unit. See `CardSimulation`.
    let cardSimulation: CardConfiguration?
    let stateDefaults: UserDefaults

    /// Per-channel saved state, scoped to the installed card pair.
    var channelStateStore: ChannelStateStore {
        // The converter simulation keeps its own (`sim:`) state too.
        ChannelStateStore(defaults: stateDefaults, layout: cardLayout,
                          isSimulatingCards: cardSimulation != nil || connectionMode == .simulated,
                          identity: unitAIdentity,
                          awaitingIdentity: connectionMode == .hardware && unitAIdentityState == .pending && device != nil && cardLayout.converterLayout == nil && cardLayout.converter == nil,
                          allowLegacyMigration: allowsLegacyUnitState(unit: .a), willSave: externalChannelSave)
    }
    /// Whether hardware initialization is complete. Views must wait for this
    /// before reading from the device to avoid racing with initializeDevice().
    var isHardwareInitialized: Bool = false
    /// Metering-only CoreAudio connection. Used when `device` is XPCDeviceConnection
    /// (daemon broken on macOS 26) — software metering still works via CoreAudio IO proc
    /// because it reads from the USB audio class driver, not the daemon.
    var meterDevice: CoreAudioDeviceConnection?
    /// Trim visibility belongs to the physical unit, as it did in the original
    /// app. Evidence: `Docs/2026-11-21-parity-differences.md:242` (I10).
    /// The legacy global values are copied to unit A on first access.
    private func unitPreferenceKey(_ base: String, unit: DeviceUnit) -> String {
        let scope = preferenceViewScope(for: unit)
        return "\(base).\(unit == .a ? "a" : "b").\(scope.key ?? scope.generation.uuidString)"
    }

    private func unitBoolPreference(_ base: String, unit: DeviceUnit) -> Bool {
        _ = unitPreferenceRevision
        let scope = preferenceViewScope(for: unit)
        guard let scopeKey = scope.key else {
            return unit == .a ? (UserDefaults.standard.object(forKey: base) as? Bool ?? false) : false
        }
        let key = "\(base).\(unit == .a ? "a" : "b").\(scopeKey)"
        if UserDefaults.standard.object(forKey: key) == nil,
           unit == .a,
           let legacy = UserDefaults.standard.object(forKey: base) as? Bool {
            UserDefaults.standard.set(legacy, forKey: key)
        }
        return UserDefaults.standard.bool(forKey: key)
    }

    private func setUnitBoolPreference(_ value: Bool, _ base: String, unit: DeviceUnit) {
        guard let scopeKey = preferenceViewScope(for: unit).key else { return }
        UserDefaults.standard.set(value, forKey: "\(base).\(unit == .a ? "a" : "b").\(scopeKey)")
        unitPreferenceRevision &+= 1
    }

    let converterDisplay = ConverterDisplay()

    func showTrims(input: Bool, unit: DeviceUnit) -> Bool {
        isControlOnlyUnit ? false : unitBoolPreference(input ? "inputShowTrims" : "outputShowTrims", unit: unit)
    }
    func setShowTrims(_ value: Bool, input: Bool, unit: DeviceUnit) {
        guard !isControlOnlyUnit else { return }
        setUnitBoolPreference(value, input ? "inputShowTrims" : "outputShowTrims", unit: unit)
    }
    /// Pro Tools HD and Standalone modes: one setting for each page, kept like
    /// the normal pages' (one button covers both Symphonys there).
    private static func controlOnlyTrimsKey(_ area: NavigationArea) -> String { "controlOnly\(area.rawValue)ShowTrims" }
    func controlOnlyShowsTrims(_ area: NavigationArea) -> Bool {
        _ = unitPreferenceRevision
        return stateDefaults.bool(forKey: Self.controlOnlyTrimsKey(area))
    }
    func toggleControlOnlyTrims(_ area: NavigationArea) {
        stateDefaults.set(!controlOnlyShowsTrims(area), forKey: Self.controlOnlyTrimsKey(area))
        unitPreferenceRevision &+= 1
    }
    /// For the menu and for pages that show one unit: the chosen unit's.
    var showInputTrims: Bool {
        get { showTrims(input: true, unit: activeUnit) }
        set { setShowTrims(newValue, input: true, unit: activeUnit) }
    }
    var showOutputTrims: Bool {
        get { showTrims(input: false, unit: activeUnit) }
        set { setShowTrims(newValue, input: false, unit: activeUnit) }
    }

    func insertLabelsJSON(for unit: DeviceUnit) -> String {
        _ = unitPreferenceRevision
        guard let scopeKey = preferenceViewScope(for: unit).key else {
            return unit == .a ? (UserDefaults.standard.string(forKey: "micPreInsertLabels") ?? "{}") : "{}"
        }
        let key = "micPreInsertLabels.\(unit == .a ? "a" : "b").\(scopeKey)"
        if UserDefaults.standard.object(forKey: key) == nil, unit == .a,
           let legacy = UserDefaults.standard.string(forKey: "micPreInsertLabels") {
            UserDefaults.standard.set(legacy, forKey: key)
        }
        return UserDefaults.standard.string(forKey: key) ?? "{}"
    }

    func setInsertLabelsJSON(_ value: String, for unit: DeviceUnit) {
        guard let scopeKey = preferenceViewScope(for: unit).key else { return }
        UserDefaults.standard.set(value, forKey: "micPreInsertLabels.\(unit == .a ? "a" : "b").\(scopeKey)")
        unitPreferenceRevision &+= 1
    }
    /// Whether idle meter segments show muted zone coloring (green/yellow/red gradient).
    /// Disabled by default — when enabled, unlit segments show a dim version of their zone color.
    /// App Settings › "Hide the prefix letter in Input and Output Routing"
    /// (owner, 2026-12-20). Display only, per Mac, off by default.
    var hideRoutingNamePrefix: Bool = UserDefaults.standard.bool(forKey: "hideRoutingNamePrefix") {
        didSet { UserDefaults.standard.set(hideRoutingNamePrefix, forKey: "hideRoutingNamePrefix") }
    }

    var showMeterZoneColoring: Bool = UserDefaults.standard.bool(forKey: "meterZoneColoring") {
        didSet { UserDefaults.standard.set(showMeterZoneColoring, forKey: "meterZoneColoring") }
    }
    /// View › Meter Fall Speed. Per Mac.
    var meterFallSpeed = UserDefaults.standard.string(forKey: "meterFallSpeed")
        .flatMap(MeterFallSpeed.init(rawValue:)) ?? .standard {
        didSet {
            UserDefaults.standard.set(meterFallSpeed.rawValue, forKey: "meterFallSpeed")
            cardMeterFrames.fallRate = meterFallSpeed.rate
        }
    }
    /// Current speaker level (shared between monitor panel and volume key handler).
    var unitBMonitor = UnitBMonitorState()
    var unitBDeviceInfo = SymphonyDeviceInfo()
    var speakerLevel: Double = -20 {
        didSet { if speakerLevel != oldValue { noteMonitorLevel(.speakers, dB: speakerLevel) } }
    }
    /// Current speaker mute state (shared between monitor panel and volume key handler).
    var speakerMuted: Bool = false {
        didSet { if speakerMuted != oldValue { noteMonitorMute(.speakers, muted: speakerMuted) } }
    }
    /// Current Analog Out Format. Line mode disables the speaker monitor
    /// controls, and the Mac's volume keys then do nothing unless a headphone
    /// is chosen under Volume Keys › Audio Output (a ThunderBridge driver
    /// before build 142 moves Headphone 1 by itself in Line mode).
    var speakerOutputMode: UInt32 = SpeakerOutputLogic.stereo
    /// HP1 level (shared between output tab and monitor panel).
    var hp1Level: Double = -20 {
        didSet { if hp1Level != oldValue { noteMonitorLevel(.headphone1, dB: hp1Level) } }
    }
    /// HP1 mute (shared between output tab and monitor panel).
    var hp1Muted: Bool = false {
        didSet { if hp1Muted != oldValue { noteMonitorMute(.headphone1, muted: hp1Muted) } }
    }
    /// HP2 level (shared between output tab and monitor panel).
    var hp2Level: Double = -20 {
        didSet { if hp2Level != oldValue { noteMonitorLevel(.headphone2, dB: hp2Level) } }
    }
    /// A4: the connection, driver link state and outputs whose levels the
    /// connect step has read from the unit. Only then is a level change saved
    /// as the output's level (`noteMonitorLevel`); before it, and after a
    /// link recovery until the step has run again, what the app shows may be
    /// a default or the unit's start-up level, not one the user chose.
    @ObservationIgnored var monitorLevelsSettled: MonitorLevelsSettled?
    @ObservationIgnored var monitorMutesSettled: MonitorMutesSettled?
    @ObservationIgnored var usbHeadphoneLevelNotes: [UInt64: Task<Void, Never>] = [:]
    /// Earliest time the health loop runs the connect step again for a mute
    /// that could not be read or written.
    @ObservationIgnored var monitorMutesRetryAfter = Date.distantPast
    /// A4: the connection whose connect step is still owed (it could not run:
    /// asleep, the link state unreadable). Retried by the health loop
    /// (`serviceMonitorLevels`); only ever set by the connect and recovery
    /// calls, so the service never makes the first run.
    @ObservationIgnored weak var monitorLevelsOwed: ThunderboltDeviceConnection?
    /// HP2 mute (shared between output tab and monitor panel).
    var hp2Muted: Bool = false {
        didSet { if hp2Muted != oldValue { noteMonitorMute(.headphone2, muted: hp2Muted) } }
    }
    /// The setup file currently associated with the document window.
    var currentSetupURL: URL? {
        didSet { stateDefaults.set(currentSetupURL?.path, forKey: "currentSetupURL") }
    }
    /// Whether a stored setup value changed since the last save or recall.
    var setupDocumentEdited = false
    var initialSetupRestoreFinished = false {
        didSet { if initialSetupRestoreFinished && !oldValue { suppressMacVolumeOverlay() } }
    }
    @ObservationIgnored var recentSetupRecallHandled = false
    @ObservationIgnored var recentSetupRecallTask: Task<Void, Never>?
    @ObservationIgnored weak var recentSetupRecallConnection: (any DeviceConnection)?
    @ObservationIgnored var setupRecallDepth = 0
    @ObservationIgnored var setupRecallRevision = 0
    @ObservationIgnored private var setupEditRevision = 0
    var setupDocumentTitle: String { SetupDocumentTitle.title(for: currentSetupURL) }

    static func loadCurrentSetupURL(defaults: UserDefaults = .standard) -> URL? {
        guard let path = defaults.string(forKey: "currentSetupURL"),
              FileManager.default.fileExists(atPath: path) else {
            defaults.removeObject(forKey: "currentSetupURL")
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    @MainActor
    /// `unit` is the one the edit was made on; the chosen unit when not given.
    func markSetupEdited(_ kind: SetupEditKind, unit: DeviceUnit? = nil) {
        guard kind.marksDocumentEdited else { return }
        switch kind {
        case .mixer: usbSavedPlanChanged(identity: ChannelStateStore.identity(in: mixerPreferences.storageKey) ?? 0)
        case .inputChannelSettings, .outputChannelSettings:
            if device is XPCDeviceConnection { usbSavedPlanChanged() }
        default: usbSavedPlanChanged(identity: scope(unit ?? activeUnit).channelStore.identity ?? 0)
        }
        guard setupRecallDepth == 0 else { return }
        // Over USB a setup file holds only channel names: nothing in it to
        // save, so no edited mark and no save prompt.
        guard transportType != .usb else { return }
        setupEditRevision &+= 1
        guard currentSetupURL != nil else { return }
        setupDocumentEdited = true
        WindowDocumentBridge.updateEditedState()
    }

    @MainActor
    func showLevelOverlay(source: LevelOverlaySource, level: Double, muted: Bool = false,
                          change: LevelOverlayChangeSource = .maestroControl) {
        guard change.showsOverlay, !hardwareWritesSuspended, setupRecallDepth == 0 else { return }
        LevelOverlayController.shared.show(source: source, level: level, muted: muted)
    }
    /// Changes whenever every reading a page holds has gone stale and the panels
    /// must re-read from scratch: a preset load, or a reconnect. Pages observe it
    /// with `.task(id: appState.viewReloadToken)`.
    var viewReloadToken: UUID = UUID()

    /// The UI-facing split between transport presence and Symphony endpoint
    /// health. Both ThunderBridge PCI personalities use the same transport
    /// state; USB only reports a transport when its audio endpoint exists.
    var connectionPresentation: ConnectionPresentation {
        ConnectionPresentation(
            transportType: transportType,
            transportPresent: transportPresent,
            endpointState: connectionMode == .hardware ? .connected : .disconnected
        )
    }

    /// Status text for the right side of the detail toolbar. A powered-off
    /// Symphony behind an enumerated ThunderBridge is distinct from a missing
    /// transport, while the existing scanning/error messages remain intact.
    var endpointStatusMessage: String {
        // Until the launch reveal, the bar keeps saying it is looking; then
        // the message changes at once, as every status message does.
        if !launchRevealed, connectionMode == .hardware { return "Looking for your Symphony…" }
        if let hardwareSuspendedNote { return hardwareSuspendedNote }
        // The badge beside it says which unit is not answering; this says what
        // to do, short enough for the bar with two units.
        if let unit = controlOnlyNotAnswering { return unit == "Symphony" ? "Switch the Symphony off and on" : "Restart \(unit)" }
        if controlOnlyPair != nil, controlOnly == nil { return "Waiting for Symphony 1…" }
        if connectionMode == .hardware, restoreNoteShown, let restoreStatusNote { return restoreStatusNote }
        if endpointDisconnected {
            if portStatusMessage != nil,
               let short = PortStatusMessage.shortStatus(thunderboltPortLink, port: .primary,
                                                         bothPortsInUse: thunderboltBothPortsInUse) {
                return short
            }
            return connectionPresentation.endpointLabel
        }
        return statusMessage
    }

    /// The transport is there but the unit behind it is not answering.
    var endpointDisconnected: Bool {
        connectionMode == .disconnected && transportPresent && transportType != nil
    }

    /// The driver's link watch on port 1, as the status message needs it.
    /// Updated by the ThunderBridge health loop only when it changes.
    var thunderboltPortLink: PortStatusMessage.Link = .other

    /// Apogee's wording for why nothing answers on port 1 of the ThunderBridge
    /// or Symphony 64 PCIe card ("No hardware has been detected on the primary
    /// port of the ThunderBridge. Verify…"), nil when the driver does not say.
    var portStatusMessage: String? {
        guard endpointDisconnected, transportType == .thunderbolt else { return nil }
        return PortStatusMessage.primary(thunderboltPortLink, card: thunderboltCardPhrase)
    }

    /// "the ThunderBridge" or "the Symphony 64 PCIe card", looked up by the
    /// health loop when the link state changes (an IOKit query).
    var thunderboltCardPhrase: String = PortStatusMessage.defaultCard

    /// 64 channels (both ports) are selected on the device. Read by the
    /// health loop while the link is down, because `portSelection` is cleared
    /// when the unit stops answering. The short status names the port only
    /// then ("No hardware detected on port 1").
    var thunderboltBothPortsInUse = false

    /// The health loop's link reading: store it (and which card it is) only
    /// when it changes, so the 2 s loop does not churn the views.
    /// `bothPortsInUse` is asked for only while the link is down.
    @MainActor
    func updateThunderboltPortLink(_ link: PortStatusMessage.Link,
                                   bothPortsInUse: @autoclosure () -> Bool = false) {
        if link != .other {
            let both = bothPortsInUse()
            if both != thunderboltBothPortsInUse { thunderboltBothPortsInUse = both }
        }
        guard link != thunderboltPortLink else { return }
        if link != .other {
            let phrase = PortStatusMessage.cardPhrase(
                pciIdentifier: SystemExtensionInstaller.shared.presentThunderBridgePCIIdentifier())
            if phrase != thunderboltCardPhrase { thunderboltCardPhrase = phrase }
        }
        thunderboltPortLink = link
    }

    /// Session-only horizontal offsets for the wide Input, Output, and Mixer
    /// tabs. These reset naturally when AppState is recreated on relaunch.
    /// Session-only UI bookkeeping. Scroll position writes can arrive once per
    /// display frame from both SwiftUI and AppKit. This state is read explicitly
    /// when a control tab is created/restored, so it must not participate in
    /// Observation and invalidate the whole tab tree during a drag.
    @ObservationIgnored
    var controlTabScrollOffsets: [NavigationArea: CGFloat] = [:]

    func controlTabScrollOffset(for area: NavigationArea) -> CGFloat {
        controlTabScrollOffsets[area] ?? 0
    }

    func setControlTabScrollOffset(_ offset: CGFloat, for area: NavigationArea) {
        controlTabScrollOffsets[area] = max(0, offset)
    }

    // MARK: - USB Recovery Detection

    /// Incremented when USB recovery is detected (meter polling failure→success transition).
    /// MixerView observes via .onChange to re-sync persisted state to hardware.
    var deviceRecoveryCount: Int = 0
    /// USB: whether failed reads are a unit that went away (`USBLossDetector`).
    @ObservationIgnored var usbLoss = USBLossDetector()
    /// USB: when a read last told the unit's health (a meter read or the
    /// heartbeat); the heartbeat reads only when no meter read has lately.
    @ObservationIgnored var usbLastReadOutcomeAt: Date = .distantPast
    /// USB: whether Maestro's window can be seen (tests replace it).
    @ObservationIgnored var usbMeterWindowVisible: @MainActor () -> Bool = { AppState.mainWindowIsVisible() }
    /// USB: the 1 Hz tick that watches the unit while no meter is read, and
    /// runs recovery, the owed restore and the volume keys' output.
    @ObservationIgnored var usbHealthTask: Task<Void, Never>?
    /// The heartbeat's pace, and how long since the last read before it reads.
    @ObservationIgnored var usbHealthInterval: Duration = .seconds(1)
    /// Debounce guard — prevents rapid recovery events from triggering multiple re-syncs.
    var lastRecoveryTime: Date = .distantPast

    /// ThunderBridge remains enumerated when the interface loses power, so its
    /// PCI/Core Audio presence cannot drive lifecycle state. This task polls the
    /// dext's FPGA-backed health probe and reconnects only after it recovers.
    private var thunderboltHealthTask: Task<Void, Never>?
    /// Last live FPGA/XLink presence verdict. Meter polling consults this
    /// cached result instead of issuing a control transaction every 50 ms.
    /// Hidden opt-in for the Core Audio input tap behind the software meters
    /// (`defaults write com.danielraffel.maestro MaestroSoftwareMetering -bool YES`).
    /// Off by default since 0.8.29: both transports meter from hardware, and an
    /// input IOProc makes macOS treat the app as a microphone client.
    static var softwareMeteringOptedIn: Bool {
        UserDefaults.standard.bool(forKey: "MaestroSoftwareMetering")
    }

    private var thunderboltHardwareResponsive = true
    /// Distinguish reconnect startup grace from a device that was already
    /// proven healthy. Once a live probe has succeeded, use the shorter loss
    /// threshold so power-off is reflected promptly.
    private var thunderboltHasHealthyProbe = false
    /// The driver's link-recovery count when last seen, nil until the first
    /// probe. A recovery re-sends the board-order capture table.
    @ObservationIgnored var thunderboltSeenRecoveryCount: UInt32?
    /// The pause between health-loop passes (tests shorten it).
    @ObservationIgnored var thunderboltHealthPause: Duration = .seconds(2)
    /// Healthy health-loop passes completed (tests).
    @ObservationIgnored private(set) var thunderboltHealthyPasses = 0
    /// Avoid reopening the private dext client on every one-second failed probe.
    private var thunderboltControlReconnectAttempted = false
    /// Bounded tolerance for a DriverKit upgrade handoff, owned by the health
    /// loop and read by the meter poll so the two can never disagree. sysextd
    /// can list a `terminating_for_upgrade` record for hours (2026-10-21: build
    /// 105 still owned the PCI card 30+ min after 106 was "activated"), so a
    /// second registration must never be an unbounded exception.
    private var thunderboltExtensionSwapGrace = ExtensionSwapGrace()
    private var thunderboltExtensionSwapGraceActive = false
    /// Linear trims (SW Return fader and mute) applied to the host-playback
    /// peaks that drive the ThunderBridge SW Return meters, so they read the
    /// same as USB, where the proxy meters after its own trims. Refreshed from
    /// the persisted mixer state whenever the mixer saves and when polling starts.
    var softwareReturnMeterGains: [(left: Double, right: Double)] = [(1.0, 1.0), (1.0, 1.0)]
    /// The same strips' fader and mute whatever Pre-Mute Metering says: what
    /// the Software Return passes on to its mixer's Master.
    var softwareReturnPostFaderGains: [(left: Double, right: Double)] = [(1.0, 1.0), (1.0, 1.0)]

    /// Per mixer, the gain from host playback to the mixer's output over USB
    /// (`USBMasterMeter.gain`): what its Software Return adds to the Master meter.
    var usbMasterMeterGains: [Double] = [1.0, 1.0]

    /// Recompute `softwareReturnMeterGains` and `usbMasterMeterGains` from the
    /// persisted Software Return and Master state.
    @MainActor
    func refreshSoftwareReturnMeterGains() {
        let defaults = mixerPreferences
        // Each mixer has its own mute; the stereo fader's level is stored per
        // mixer (both sides hold the same value). Software Return has no pan.
        let returns = (0..<2).map { mixer -> (level: Double, muted: Bool, soloed: Bool) in
            let saved = MixerStateSnapshot.savedSoftwareReturn(mixer: mixer, preferences: defaults)
            return (defaults.object(forKey: "mixerSWReturnLeftLevel_\(mixer)") as? Double ?? saved.level,
                    saved.isMuted, saved.isSoloed)
        }
        // With Pre-Mute Metering on (the default) the meter shows what arrives
        // at the strip, as the input strips do; off, what the strip passes on.
        let preMute = UserDefaults.standard.object(forKey: SoftwareReturnMeterGain.preMuteMeteringKey) as? Bool ?? true
        softwareReturnMeterGains = returns.map {
            SoftwareReturnMeterGain.meterGains(preMuteMetering: preMute, levelDB: $0.level, isMuted: $0.muted)
        }
        softwareReturnPostFaderGains = returns.map {
            SoftwareReturnMeterGain.meterGains(preMuteMetering: false, levelDB: $0.level, isMuted: $0.muted)
        }
        usbMasterMeterGains = returns.enumerated().map { mixer, own in
            // A soloed input strip silences the return in the unit's mixer,
            // so it adds nothing to the Master meter either.
            let inputs: [MixerChannelState] = channelStateStore.load(ChannelStateStore.mixerKey(mixer)) ?? []
            return USBMasterMeter.gain(
                softwareReturnLevelDB: own.level, softwareReturnMuted: own.muted,
                silencedBySolo: USBMasterMeter.softwareReturnSilencedBySolo(
                    returnSoloed: own.soloed, anyInputSoloed: inputs.contains(where: \.isSoloed)),
                masterLevelDB: MixerStateSnapshot.savedMasterLevel(mixer: mixer, preferences: defaults))
        }
    }

    /// A ThunderBridge device that just appeared (or a Symphony that just
    /// powered on) should become the default output only once its endpoint is
    /// live; the device exists even while the Symphony is off (dext 108+).
    private var pendingAutoSwitchAfterReconnect = false
    /// The USB auto-switch's wait for "Maestro USB"; cancelled by a newer edge.
    private var usbAutoSwitchTask: Task<Void, Never>?
    /// Looks again for "Maestro USB" when the volume sync started before
    /// the audio plug-in published it (`startASPVolumeSync`).
    private var aspVolumeSyncRetryTask: Task<Void, Never>?
    /// USB: "Maestro USB" was not found at connect; a change of the Mac's
    /// device list looks for it again too (`linkLateASPDevice`).
    private var aspVolumeAwaitingDevice = false
    /// USB: "Maestro USB" turned up after the connection, before the helper
    /// was told the output the keys move. The settle step then gives the
    /// Mac's control Maestro's level instead of taking the control's.
    var macVolumeOwedMaestroLevel = false
    /// Re-probes a present ThunderBridge while the app is connected over USB.
    var thunderboltWatchTask: Task<Void, Never>?
    /// Change detection for the persisted probe log (see `logThunderboltProbe`).
    private var thunderboltLastProbeKey = ""
    private var thunderboltProbeCount = 0
    /// Persisted lifecycle evidence: `log show --predicate 'subsystem == "com.danielraffel.maestro" AND category == "tb-lifecycle"'`.
    private static let tbLog = Logger(subsystem: "com.danielraffel.maestro", category: "tb-lifecycle")
    /// Meter statistics are public-default log entries so a hardware check can
    /// retrieve them with `/usr/bin/log show` without enabling debug logging.
    static let meterLog = Logger(subsystem: "com.danielraffel.maestro", category: "meter-poll")
    /// Allow the dext/Core Audio service a short startup window after a
    /// reconnect. Device-list appearance can precede a usable FPGA/XLink
    /// response by several polling intervals; removal notifications still
    /// provide the immediate unplug path.
    private let thunderboltHealthFailureThreshold = 4
    /// A terminating older registration is expected briefly during an upgrade,
    /// but it must not suppress power-cycle recovery indefinitely. macOS can
    /// leave that registration around for much longer than the actual handoff.
    private let thunderboltExtensionSwapGraceInterval: TimeInterval = 15

    // No separate USB health check. The optional 30-second probe that was here
    // was redundant and broken: the front panel sync already reads the unit
    // through the same helper every 300 ms for the life of the app (a failed
    // read is what makes the helper reopen a stale connection), and the probe
    // kept using the connection it started with after a reconnect, and never
    // started unless Maestro launched on USB.

    @MainActor
    func startThunderboltHealthCheck() {
        thunderboltHealthTask?.cancel()
        // The restore agent writes only through `RestoreAgent`.
        guard !headlessRestore else { return }
        guard device is ThunderboltDeviceConnection else { return }
        // Do not let the first meter poll trust stale DMA contents while the
        // first live FPGA/XLink probe is still in flight.
        thunderboltHardwareResponsive = false
        thunderboltHasHealthyProbe = false
        thunderboltExtensionSwapGrace = ExtensionSwapGrace(interval: thunderboltExtensionSwapGraceInterval)
        thunderboltExtensionSwapGraceActive = false
        thunderboltLastProbeKey = ""
        thunderboltProbeCount = 0
        Self.tbLog.notice("health loop start mode=\(String(describing: self.connectionMode), privacy: .public)")
        thunderboltHealthTask = Task { @MainActor [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self else { break }
                guard let tb = self.device as? ThunderboltDeviceConnection else { break }
                if self.deferHealthCheckForSleep() {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                // One read per cycle of the dext's link-watch state (dext 113,
                // kSelectorReadLinkState): no bus traffic. The driver samples the
                // card's XLink clock-detect bit itself (2 s while down, 5 s idle,
                // not at all while audio wraps flow) and re-locks on the clock's
                // return. The PCI endpoint can remain enumerated after the
                // Symphony is powered off, in which case stale timing and meter
                // memory must never keep the UI in Connected state.
                let verdict = await Task.detached(priority: .utility) {
                    tb.probeEndpoint()
                }.value
                // The probe is not cancellable. If a reconnect ran while it was
                // in flight (front-panel switch to a USB mode, cable pull) this
                // task is cancelled and `device` is no longer `tb`; acting on
                // the stale verdict marked a freshly connected USB session
                // "Symphony disconnected" (2026-10-22 12:59).
                guard !Task.isCancelled,
                      (self.device as? ThunderboltDeviceConnection) === tb else { break }
                if self.deferHealthCheckForSleep() {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                self.applyPhantomObservations(tb.lastLinkState)
                // D5: latch the driver instance from the read just made, before
                // anything could edit a mixer on it.
                self.observeCardMixerInstance(tb.lastLinkState)
                let audioRunning = tb.isAudioRunning
                let healthy = verdict.isLive
                self.updateThunderboltPortLink(
                    tb.lastLinkState?.state.portStatusLink ?? .other,
                    bothPortsInUse: PortSelection(dataSourceID: tb.portSelectionID()) == .ports1And2)
                // Registrations come from the list AppShell refreshes every two
                // seconds; populate it once here if nothing has yet, rather
                // than re-reading sysextd's database every second.
                if self.installedDexts == nil {
                    self.installedDexts = SystemExtensionInstaller.shared.installedDexts()
                }
                let registrations = self.installedDexts
                // During a DriverKit replacement macOS can expose the new
                // registration before the outgoing user-server releases the
                // PCI function. Tolerate failed probes for a bounded window
                // measured from the FIRST FAILED probe while two registrations
                // are listed; a lingering terminating record can sit in the
                // database for 30+ min with every probe live.
                let swapGraceActive: Bool
                if healthy {
                    self.thunderboltExtensionSwapGrace.reset()
                    swapGraceActive = false
                } else {
                    swapGraceActive = self.thunderboltExtensionSwapGrace.update(
                        registrationCount: registrations?.count ?? 0, now: Date())
                }
                self.thunderboltExtensionSwapGraceActive = swapGraceActive
                self.thunderboltHardwareResponsive = healthy
                self.logThunderboltProbe(verdict, audioRunning: audioRunning, linkState: tb.lastLinkState,
                                         registrations: registrations,
                                         swapGrace: swapGraceActive, failures: failures)
                if healthy {
                    self.thunderboltHasHealthyProbe = true
                    self.thunderboltControlReconnectAttempted = false
                    // The order each unit's tables are in (it can change on a
                    // link recovery or when unit B is set up), before anything
                    // below writes routing in it.
                    await self.refreshThunderboltChannelOrder(tb)
                    // A link recovery in place (no disconnect, so no connect
                    // replay) puts the driver's board-order capture table back
                    // on the unit: put the saved input routing back over it.
                    // Every ConfigureSymphonyLink after Start is a recovery and
                    // bumps this count; != also covers a driver restart.
                    if let count = tb.lastLinkState?.recoveryCount {
                        if let seen = self.thunderboltSeenRecoveryCount, count != seen,
                           self.connectionMode == .hardware {
                            print("[Maestro] ThunderBridge link recovery \(seen) → \(count): re-reading cards, replaying output table, mixers and input routing")
                            await self.restoreAfterLinkRecovery(tb, healthPass: true)
                        }
                        self.thunderboltSeenRecoveryCount = count
                    }
                    // A card re-init or a restarted driver without a recovery
                    // count change, a failed write, a deferred route or mixer
                    // edit: the restore runs again until nothing is owed.
                    await self.serviceCardOutputTable(tb)
                    // The volume keys' output, where the driver now serving
                    // has not been told it.
                    await self.serviceKeyboardVolumeOutput()
                    // The VBus size, where the driver now serving has not
                    // been told it (a new driver starts without VBus).
                    await self.serviceVBus()
                    // A4: levels at connect, where the step could not run.
                    await self.serviceMonitorLevels()
                    if self.inputRoutingReplayNeeded, !self.recallInFlight,
                       self.connectionMode == .hardware {
                        self.inputRoutingReplayNeeded = false
                        await self.syncInputRoutingToHardware()
                    }
                    if !self.mixedPort2ConverterRouting, self.converterRoutingReplayNeeded,
                       self.connectionMode == .hardware {
                        self.converterRoutingReplayNeeded = false
                        await self.replayConverterRouting(resetFirst: true)
                    }
                    // Unit B is configured by the driver a moment after 64
                    // channels start, and forgotten when port 2 stops.
                    await self.refreshUnitBOffMain(tb)
                    await self.replayUnitBSettings()
                    await self.serviceConverterRoutingAfterHealth(tb)
                    // D5: a restore still pending on this driver instance.
                    self.rearmCardMixerRestoreIfPending()
                    self.thunderboltHealthyPasses += 1
                    if failures > 0 {
                        print("[Maestro] ThunderBridge health probe recovered")
                        Self.tbLog.notice("probe recovered after \(failures) failures")
                    }
                    failures = 0
                    if self.connectionMode == .disconnected {
                        Self.tbLog.notice("endpoint live while disconnected — reconnecting hardware")
                        // A Symphony coming back is "the device you just
                        // connected": let the reconnect path auto-switch once
                        // the endpoint is live, like a cable plug-in.
                        self.pendingAutoSwitchAfterReconnect = true
                        Task { @MainActor [weak self] in await self?.reconnectHardware() }
                        break
                    }
                } else {
                    failures += 1
                    print("[Maestro] ThunderBridge health probe failed \(failures) times (\(verdict.label))")
                    // 3 samples at the 2 s cadence (≈6 s) once a healthy probe has
                    // been seen: long enough to ride out a re-lock in progress,
                    // short enough that a powered-off unit reads as off promptly.
                    let threshold = self.thunderboltHasHealthyProbe
                        ? 3
                        : self.thunderboltHealthFailureThreshold
                    if failures >= threshold && self.connectionMode == .hardware && !swapGraceActive {
                        print("[Maestro] ThunderBridge health probe failed \(failures) times — marking hardware disconnected")
                        Self.tbLog.notice("marking Symphony disconnected after \(failures) failed probes (\(verdict.label, privacy: .public))")
                        self.cancelCardMixerRestore()
                        self.markHardwareDisconnected()
                        // A powered-off Symphony can leave the PCI/Core Audio
                        // service registered while its existing IOUserClient
                        // has gone stale. Reopen only this private control path;
                        // the next health iterations will promote the device
                        // back to Connected once timing and XLink both answer.
                        if !self.thunderboltControlReconnectAttempted {
                            self.thunderboltControlReconnectAttempted = true
                            if let tb = self.device as? ThunderboltDeviceConnection {
                                Task.detached(priority: .utility) { tb.reconnectDextClient() }
                            }
                        }
                    }
                }
                try? await Task.sleep(for: self.thunderboltHealthPause)
            }
        }
    }

    /// Shared by health failure and wake exhaustion, including the startup settle.
    @MainActor
    func markHardwareDisconnected() {
        stopMeterPolling()
        statusMessage = "Symphony disconnected"
        connectionMode = .disconnected
        awaitingSymphonyReturn = true
        transportPresent = true
        isHardwareInitialized = false
        thunderboltHardwareResponsive = false
        clearMeterState()
        viewReloadToken = UUID()
    }

    /// Persist each probe to the unified log so a power-cycle test leaves
    /// evidence even when the app was launched from Finder and its stdout went
    /// nowhere. Logs on every change of verdict / link word / audio state /
    /// registrations / mode, plus a heartbeat every ten probes.
    @MainActor
    private func logThunderboltProbe(_ verdict: ThunderboltEndpointVerdict, audioRunning: Bool?,
                                     linkState: LinkState? = nil,
                                     registrations: [InstalledDextInfo]?, swapGrace: Bool,
                                     failures: Int) {
        thunderboltProbeCount += 1
        let h = verdict.health
        func hex(_ v: UInt32?) -> String { v.map { "0x" + String($0, radix: 16) } ?? "-" }
        let regs = registrations.map { $0.map(\.displayVersion).joined(separator: "+") } ?? "?"
        let key = "\(verdict.label) xlink=\(hex(h?.xlinkStatus)) audio=\(audioRunning.map(String.init) ?? "?") regs=\(regs) grace=\(swapGrace) mode=\(String(describing: connectionMode))"
        let changed = key != thunderboltLastProbeKey
        guard changed || thunderboltProbeCount % 10 == 0 else { return }
        thunderboltLastProbeKey = key
        let detail = "clk=\(hex(h?.clkCtrl)) int=\(hex(h?.intStatus)) gcsr=\(hex(h?.gcsr)) rate=\(h?.sampleRate ?? 0) frame=\(h?.frameReadback ?? 0)/\(h?.expectedFrame ?? 0) failures=\(failures) n=\(thunderboltProbeCount)"
        let watch = linkState.map {
            " watch=\($0.watchTicks)t/\($0.audioWraps)w irq=\($0.irqCount) recov=\($0.recoveryCount) reinit=\($0.cardReinitCount)"
        } ?? ""
        Self.tbLog.notice("probe \(changed ? "changed" : "heartbeat", privacy: .public): \(key, privacy: .public) \(detail, privacy: .public)\(watch, privacy: .public)")
    }

    @MainActor
    func stopThunderboltHealthCheck() {
        thunderboltHealthTask?.cancel()
        thunderboltHealthTask = nil
        // EXPERIMENT (64 channels): the port selector belongs to the device
        // that is going away. A no-op unless a two-port driver published one.
        stopPortSelectionObservation()
    }

    @MainActor
    func clearMeterState() {
        inputMeterLevels = Array(repeating: -60.0, count: inputMeterLevels.count)
        outputMeterLevels = Array(repeating: -60.0, count: outputMeterLevels.count)
        mixerMeterLevels = Array(repeating: -60.0, count: mixerMeterLevels.count)
        digitalInputMeterLevels = Array(repeating: -60.0, count: digitalInputMeterLevels.count)
        digitalOutputMeterLevels = Array(repeating: -60.0, count: digitalOutputMeterLevels.count)
        inputPeakHold = Array(repeating: -60.0, count: inputPeakHold.count)
        outputPeakHold = Array(repeating: -60.0, count: outputPeakHold.count)
        digitalInputPeakHold = Array(repeating: -60.0, count: digitalInputPeakHold.count)
        digitalOutputPeakHold = Array(repeating: -60.0, count: digitalOutputPeakHold.count)
        port2ConverterInputMeterLevels = Array(repeating: -60.0, count: port2ConverterInputMeterLevels.count)
        port2ConverterOutputMeterLevels = Array(repeating: -60.0, count: port2ConverterOutputMeterLevels.count)
        port2ConverterMixerMeterLevels = Array(repeating: -60.0, count: port2ConverterMixerMeterLevels.count)
        port2ConverterMixerPeakHold = Array(repeating: -60.0, count: port2ConverterMixerPeakHold.count)
    }

    // MARK: - I/O Card Types (P3G-15c)

    /// Primary option board type (slot 0). Read via USB 0xA1.
    var primaryBoardType: IOCardType = .none
    /// Secondary option board type (slot 1). Read via USB 0xA1.
    var secondaryBoardType: IOCardType = .none

    /// Where `primaryBoardType` actually came from this session.
    ///
    /// `0xA1` card detection fails on USB (`kIOReturnNotResponding`; the proxy has
    /// no `0xA1` handler), so the value on screen is very often a `UserDefaults`
    /// restore. Anything that rewrites the routing table from the card complement
    /// - Reset Routing - MUST refuse on a value that was not measured: a WRONG
    /// card (stale cache), not `.none`, is the expected failure mode, and a wrong
    /// card re-points the ADAT outputs.
    var primaryBoardSource: BoardDetectionSource = .unknown
    /// Where `secondaryBoardType` came from. See `primaryBoardSource`.
    var secondaryBoardSource: BoardDetectionSource = .unknown

    /// The Device Info panel's last assembled content, published by Device Settings when it
    /// loads. The About box copies it so a bug report is one Copy button, not two pages;
    /// nil until Device Settings has been opened once, and the About box falls back to what
    /// this object knows on its own.
    var deviceInfoSnapshot: DeviceInfoReport?
    /// ThunderBridge component versions a Device Settings load read, kept for
    /// the connection and identity generation they were read on. See
    /// AppState+DeviceVersions.swift.
    @ObservationIgnored var deviceInfoVersionsCache: DeviceInfoVersionsCache?

    /// What `sysextd` reports about the ThunderBridge driver extension, fetched once at
    /// launch. Empty means nothing is registered; nil means the query itself failed,
    /// which is a different claim and is reported as such.
    var installedDexts: [InstalledDextInfo]?

    /// Apogee's original Symphony I/O MkI drivers found on this Mac, checked at
    /// launch and when Device Settings opens. nil until the first check has run.
    /// See OriginalApogeeDriverCheck.swift.
    var originalApogeeDrivers: OriginalApogeeDriverFinding?
    @ObservationIgnored
    var originalApogeeDriverCheckInFlight = false
    /// A second Symphony I/O on port 2 takes its clock from unit A through
    /// Loop Sync, so unit A cannot take Loop Sync itself.
    var unitBFollowsUnitA: Bool { unitB != nil }

    /// The Clock Source menu's rows for what is connected. One list for the
    /// menu in Device Settings and the name in the status bar, so the two
    /// always read the same ("SPDIF Coax 1-2", not "I/O Board 1").
    func clockSourceChoices(sampleRate: Double?) -> [ClockSourceChoice] {
        // Older converters: their own clock or word clock, as the original
        // offered, written as the converter config's clock bit.
        if convertersIdentified { return ClockSourceMenu.converters }
        guard transportType != .usb else { return ClockSourceMenu.usb }
        return ClockSourceMenu.unitAChoices(
            ClockSourceMenu.thunderbolt(slot1: primaryBoardType,
                                        slot2: secondaryBoardType,
                                        sampleRate: sampleRate,
                                        opticalIsSPDIF: channelNaming.opticalIsSPDIF),
            unitBFollows: unitBFollowsUnitA)
    }

    /// The name of the reported clock source as its menu row reads; the plain
    /// source name when no row matches (a board the menu does not list).
    func reportedClockSourceName(sampleRate: Double?) -> String? {
        guard let key = reportedClockSource else { return nil }
        let choices = clockSourceChoices(sampleRate: sampleRate)
        if let row = ClockSourceMenu.row(for: key, in: choices),
           let choice = choices.first(where: { $0.id == row }) {
            return choice.name
        }
        return ClockSourceMenu.statusName(for: key)
    }
    /// The clock source the connection reports now, as a `ClockSourceMenu`
    /// key, kept current by the front panel sync from the reading it already
    /// takes of the unit (the unit's own answer, no extra traffic) and by
    /// Device Settings when it writes one. A Core Audio change notification
    /// was tried first and showed the old source: it arrives before the unit
    /// reports the change, and nothing re-read it afterwards (2026-11-20).
    /// It follows changes
    /// made outside Maestro (Audio MIDI Setup, a DAW) and by the driver, which
    /// the status bar and the Clock Source menu both showed stale before:
    /// the bar always read "Internal", and the menu kept its last value.
    /// Nil until read, and while converters own the clock.
    var reportedClockSource: UInt32?
    /// Whether the unit is locked to its clock source, by the original's rule
    /// (`ClockSourceMenu.isLocked`): Internal always, otherwise the unit's own
    /// "external clock locked" flag from the front panel sync's reading.
    /// ThunderBridge and PCIe only; nil elsewhere and until the first reading,
    /// where the views keep their Core Audio rate comparison. That comparison
    /// can never report an unlocked external clock there: the card keeps
    /// running at the nominal rate whatever the unit's clock input is doing.
    var reportedClockLocked: Bool?

    /// The build the driver serving the ThunderBridge reports for itself (nil
    /// when no ThunderBridge connection is open). Differs from what sysextd
    /// lists when macOS keeps an old copy on the card until restart.
    var servingDextBuild: ServingDextBuild? {
        didSet {
            // Whose level the driver's volume control holds depends on the
            // build; what was skipped while it was unknown is read now.
            if servingDextBuild != oldValue, transportType == .thunderbolt {
                readASPVolume()
                readASPMute()
            }
        }
    }
    /// A read of `servingDextBuild` is under way (`refreshServingDextBuild`).
    @ObservationIgnored
    var servingDextBuildReadInFlight = false
    @ObservationIgnored
    var driverActivationObserver: Task<Void, Never>?

    /// Board hardware major versions, when read (0xA0). See
    /// `BoardTypeReading.hardwareMajor`.
    var primaryBoardHardwareMajor: UInt8?
    var secondaryBoardHardwareMajor: UInt8?

    /// Slot 0 board type WITH provenance.
    var primaryBoardReading: BoardTypeReading {
        BoardTypeReading(card: primaryBoardType, source: primaryBoardSource,
                         hardwareMajor: primaryBoardHardwareMajor)
    }
    /// Slot 1's card as the ThunderBridge driver lays its capture table out
    /// from it (`SymphonyIODefaultRouting.thunderboltInputRoutes(slot1:)`):
    /// nil until the type has been read from the unit this session by a
    /// driver that packs.
    var thunderboltCaptureSlot1: IOCardType? {
        SymphonyIODefaultRouting.thunderboltCaptureSlot1(
            card: primaryBoardType, source: primaryBoardSource, serving: servingDextBuild)
    }
    /// Slot 2's counterpart of `thunderboltCaptureSlot1`, by the same trust
    /// rule: nil until slot 2's type has been read from the unit this session
    /// by a driver that reports its build.
    var thunderboltCaptureSlot2: IOCardType? {
        SymphonyIODefaultRouting.thunderboltCaptureSlot1(
            card: secondaryBoardType, source: secondaryBoardSource, serving: servingDextBuild)
    }
    /// What the serving driver (build 150+) reports it programmed into each
    /// unit's routing layer (selector 17): read at connect, after each link
    /// recovery and on every healthy probe (`refreshThunderboltChannelOrder`).
    /// Nil from an older driver and off ThunderBridge.
    var thunderboltAppliedChannelOrder: ThunderboltAppliedChannelOrder?
    /// How `unit`'s host channels are laid out on ThunderBridge, and the slot
    /// types to build its tables and names from
    /// (`ThunderboltUnitChannelOrder.resolve`): what the driver reports it
    /// applied (selector 17, build 150 and later), card by card under a
    /// driver that reported an older build (from the app's own trusted slot
    /// types). Nil while neither is known: no routing is written then. Card
    /// by card off ThunderBridge.
    func thunderboltUnitOrder(unit: DeviceUnit = .a) -> ThunderboltUnitChannelOrder? {
        thunderboltUnitOrder(unit: unit, serving: servingDextBuild, applied: thunderboltAppliedChannelOrder)
    }
    /// `thunderboltUnitOrder` as it would be with `serving` and `applied`.
    func thunderboltUnitOrder(unit: DeviceUnit, serving servingDextBuild: ServingDextBuild?,
                              applied thunderboltAppliedChannelOrder: ThunderboltAppliedChannelOrder?) -> ThunderboltUnitChannelOrder? {
        guard transportType == .thunderbolt else {
            return ThunderboltUnitChannelOrder(order: .cardByCard, slot1: nil, slot2: nil)
        }
        let fallback: (slot1: IOCardType?, slot2: IOCardType?) = unit == .a
            ? (thunderboltCaptureSlot1, thunderboltCaptureSlot2)
            : (unitB?.channelOrderSlot1, unitB?.channelOrderSlot2)
        // Simulated cards and units: no driver to ask, the order the build
        // would serve from the simulated types.
        if unit == .a ? primaryBoardSource == .simulated : simulatedUnitB != nil {
            return ThunderboltUnitChannelOrder(order: .serving(servingDextBuild),
                                               slot1: fallback.slot1, slot2: fallback.slot2)
        }
        return ThunderboltUnitChannelOrder.resolve(serving: servingDextBuild,
                                                   applied: thunderboltAppliedChannelOrder?.unit(unit),
                                                   fallback: fallback)
    }
    /// `thunderboltUnitOrder` for drawing: while the order is not known,
    /// the tables the driver keeps for unknown types (card by card).
    func thunderboltDisplayOrder(unit: DeviceUnit = .a) -> ThunderboltUnitChannelOrder {
        thunderboltUnitOrder(unit: unit) ?? ThunderboltUnitChannelOrder(order: .cardByCard, slot1: nil, slot2: nil)
    }
    /// Slot 1 board type WITH provenance.
    var secondaryBoardReading: BoardTypeReading {
        BoardTypeReading(card: secondaryBoardType, source: secondaryBoardSource,
                         hardwareMajor: secondaryBoardHardwareMajor)
    }

    /// Every user-facing channel count in the app, derived from the two slots.
    ///
    /// Views ask this and nothing else: strip counts, routing columns, mixer
    /// channels, digital pairs, headphone sources and the S/PDIF popups all come
    /// from here, so a card change moves them together. See ``CardLayout`` for
    /// why the `*PairsPerBoard` bus-slice counts must never be used for this.
    ///
    /// `isKnown` is false while neither slot has reported a card — see
    /// `CardLayout.readingsDescribeAUnit`. With a card in one slot, an empty
    /// other slot is knowledge and contributes nothing.
    var cardLayout: CardLayout {
        CardLayout(
            slot1: primaryBoardType,
            slot2: secondaryBoardType,
            // Converters on port 1: no Symphony I/O cards, whatever board
            // types an earlier session cached (they made the converter
            // pages show 32/32 and no routing).
            isKnown: converterSystem?.ports.first?.isEmpty == false ? false
                : CardLayout.readingsDescribeAUnit(slot1: primaryBoardType, slot2: secondaryBoardType),
            fallbackChannelCount: device?.identifier.mode.channelCount ?? 16,
            converter: connectedUnit,
            converters: converterSystem,
            naming: channelNaming)
    }

    /// What channel names follow besides the cards: the sample rate (the status
    /// bar's), each slot's optical format and S/PDIF Coax Replaces setting. The
    /// views that read or write those settings keep this current, so routing,
    /// mixer and strip labels re-label as soon as one changes, the way Apogee's
    /// daemon re-named its channels (`OpticalIn_SymphonyIO_Stream.cpp:70-80, 141-153`).
    var channelNaming = CardLayout.ChannelNaming()

    /// The unit's Peripheral Prefix letter, which software channel names start
    /// with ("A Line 1/2"). Read at connect (`refreshChannelNaming`) and set by
    /// Device Settings, so routing labels follow it without opening that tab.
    var peripheralPrefix = CardLayout.defaultPeripheralPrefix

    // MARK: Per-slot digital settings the Mac owns

    /// UserDefaults key for this card pair's remembered optical format,
    /// Replaces and Mirrors (see `SlotDigitalSettings`). Per card pair, as the
    /// daemon kept them per board.
    var digitalSettingsKey: String? {
        cardLayout.savedStateScope.map { unitPreferenceKey(legacy: "slotDigitalSettings.\($0)", category: "slotDigitalSettings") }
    }

    var rememberedDigitalSettings: SlotDigitalSettings {
        guard let key = digitalSettingsKey else { return SlotDigitalSettings() }
        return SlotDigitalSettings.load(key: key)
    }

    /// Remember a value written to (or confirmed by) the unit, so it is put back
    /// at the next connect.
    @MainActor
    func rememberDigitalSetting(_ selector: AudioPropertySelector, slot: Int, value: UInt32) {
        guard let key = digitalSettingsKey else { return }
        SlotDigitalSettings.remember(selector, slot: slot, value: value, key: key)
    }

    /// Put the remembered optical formats, Replaces and Mirrors back on the
    /// unit, as the daemon did at connect. Both drivers start the optical ports
    /// at ADAT/SMUX and the firmware starts Replaces Off, Mirrors Analog 1-2.
    @MainActor
    /// False when one was refused: it stays saved, is not on the unit, and
    /// no owner stamp is left for this connection (`restoreWriteRefused`).
    @discardableResult
    func reapplyDigitalSettings() async -> Bool {
        guard !hardwareWritesSuspended else { return false }
        guard !isControlOnlyUnit else { return true }
        if usesTwoUnitReplay { twoUnitReplayNeeded = true; return false }
        guard let device else { return false }
        var allWritten = true
        for write in rememberedDigitalSettings.writes(layout: cardLayout) {
            do {
                try await device.setProperty(write.address, value: .uint32(write.value))
            } catch {
                allWritten = false
                noteRestoreWriteRefused(on: device, "\(write.address.selector) slot \(write.address.element): \(error)")
                print("[Maestro] reapplyDigitalSettings \(write.address.selector) slot \(write.address.element): \(error)")
            }
        }
        return allWritten
    }

    /// Read each slot's optical format and S/PDIF Coax Replaces from the unit
    /// for `channelNaming`. A read that fails leaves the value as it was.
    @MainActor
    func refreshChannelNaming() async {
        guard let device else { return }
        // The prefix is the Symphony I/O's; a converter is not asked for it.
        if connectedUnit == nil,
           let raw = (try? await device.getProperty(PropertyAddress(selector: .prefix)))?.asString {
            peripheralPrefix = CardLayout.peripheralPrefix(raw)
        }
        for slot in 0..<2 {
            let card = cardLayout.card(atSlot: slot)
            if card.hasOpticalPorts {
                let selector: AudioPropertySelector = card.opticalFormatUsesInput ? .opticalInFormat : .opticalOutFormat
                if let raw = (try? await device.getProperty(
                        PropertyAddress(selector: selector, element: UInt32(slot))))?.asUInt32, raw <= 1 {
                    channelNaming.opticalIsSPDIF[slot] = raw == 1
                }
            } else {
                channelNaming.opticalIsSPDIF[slot] = nil
            }
            if card.hasSPDIFCoax,
               let raw = (try? await device.getProperty(
                    PropertyAddress(selector: .spdifReplaceID, scope: .input, element: UInt32(slot))))?.asUInt32,
               raw <= 8 {
                channelNaming.spdifReplace[slot] = raw
            }
        }
    }

    /// "Connection" as shown in Device Info and the copied details: names the
    /// Symphony 64 PCIe card when that is what the driver is attached to.
    /// The short connection name for the sidebar badge and the status bar.
    var connectionShortName: String {
        ConnectionLabel.shortName(
            transport: transportType,
            pciIdentifier: transportType == .thunderbolt
                ? SystemExtensionInstaller.shared.presentThunderBridgePCIIdentifier() : nil)
    }

    var connectionLabel: String {
        ConnectionLabel.text(
            isThunderbolt: transportType == .thunderbolt,
            pciIdentifier: SystemExtensionInstaller.shared.presentThunderBridgePCIIdentifier())
    }

    /// Set when the ThunderBridge driver found something other than a Symphony
    /// I/O on the cable (an older Apogee converter). Nil for a Symphony I/O.
    var connectedUnit: ConnectedUnit? {
        didSet {
            if connectedUnit != oldValue {
                invalidateUnitAIdentity()
                invalidateUnitBIdentity()
                if connectedUnit != nil {
                    unitAIdentityState = .failed
                    unitBIdentityState = .failed
                }
            }
        }
    }
    /// The driver's raw probe word behind `connectedUnit`, for the copied
    /// Device Info. Zero when the driver did not probe.
    var connectedUnitProbeWord: UInt32 = 0
    /// Every converter unit on both ports (selector 9, dext 131+), or port 1
    /// from the probe word with an older driver, or the converter simulation.
    /// Nil for a Symphony I/O. Lays out, names and meters converter channels.
    var converterSystem: ConverterSystem? {
        didSet {
            if converterSystem != oldValue {
                if converterSystem?.routingSignature != oldValue?.routingSignature {
                    converterMixerTopologyGeneration.invalidate()
                    converterMixerRestoreActivation = nil
                    converterRoutingRestoreActivation = nil
                    converterRoutingRestoreOwed = true
                    scheduleStoredConverterConfig()
                }
                // Converters on port 1 replace any Symphony I/O cards an
                // earlier session cached: the card-type reads do not answer.
                if converterSystem?.ports.first?.isEmpty == false {
                    let defaults = UserDefaults.standard
                    defaults.removeObject(forKey: "cachedPrimaryBoardType")
                    defaults.removeObject(forKey: "cachedSecondaryBoardType")
                    if primaryBoardSource == .cached { primaryBoardType = .none }
                    if secondaryBoardSource == .cached { secondaryBoardType = .none }
                }
                invalidateUnitAIdentity()
                invalidateUnitBIdentity()
                if converterSystem != nil {
                    unitAIdentityState = .failed
                    unitBIdentityState = .failed
                }
                converterSystemChanged()
            }
        }
    }

    var symphonyCardInputNamingRevision = 0
    var symphonyCardInputEdits: [Int: Int] = [:]
    @ObservationIgnored var symphonyCardInputVersion: UInt64 = 0
    @ObservationIgnored var symphonyCardInputTail: Task<Bool, Never>?

    // MARK: Converter routing

    /// The chain the converter routes on screen belong to
    /// (`ConverterSystem.routingSignature`), nil without a converter layout.
    private(set) var converterRoutingSignature: String?
    /// The user's converter routes for that chain (both directions), shared
    /// by the Output and Input Routing pages: Reset Routing (0xB7) clears both.
    var converterRoutingEdits = ConverterRoutingEdits() {
        didSet { invalidateThunderboltOutputMeterMap() }
    }
    /// The chain whose saved routes were last sent to the driver.
    @ObservationIgnored private var converterRoutingReplayedSignature: String?

    /// Port 1 carries converters, so DAW channels are counted unit by unit.
    var convertersOnPort1: Bool { converterSystem?.ports[0].isEmpty == false }

    /// Whether the routing pages are the converters' (port 1 carries
    /// converters, identified or not): the Symphony I/O grids must not show,
    /// since their writes would land on converter channels.
    var converterRoutingSurface: Bool {
        connectedUnit != nil || converterSystem?.ports[0].isEmpty == false
    }

    /// Symphony I/O on port 1 with an identified converter chain on port 2.
    /// The Symphony routing pages remain the primary surface in this layout,
    /// with a separate converter group for host channels 33 and above.
    var mixedPort2ConverterRouting: Bool {
        guard transportType == .thunderbolt, connectedUnit == nil,
              let system = converterSystem else { return false }
        return system.port2Counted && system.ports[0].isEmpty
            && (connectionMode == .simulated || secondPortState?.audioActive == true)
            && !system.ports[1].isEmpty
            && system.ports[1].allSatisfy { $0.kind != .unknown && $0.kind != .none }
            && system.driverSupportsConverterControls
            && servingDextSupportsMixedConverterRouting
    }

    /// Mixed port-2 routing was added with dext build 158. Simulation has no
    /// serving dext, so it keeps the model available for deterministic tests.
    private static let mixedRoutingBuild: UInt32 = 158

    private var servingDextSupportsMixedConverterRouting: Bool {
        if connectionMode == .simulated { return true }
        guard case .build(let build)? = servingDextBuild else { return false }
        return build >= Self.mixedRoutingBuild
    }

    /// Read-only port-2 converter channels behind the Symphony on port 1.
    /// This is independent of card detection, identity restore and the
    /// editable Symphony layout.
    var port2ConverterSection: Port2ConverterSection? {
        Port2ConverterSection(system: converterSystem,
                              port1IsSymphonyIO: transportType == .thunderbolt && connectedUnit == nil
                                && device != nil && connectionMode != .disconnected)
    }

    /// A converter chain on port 1 with a Symphony reported on port 2 is not
    /// a supported mixed layout in the current driver.
    var reverseMixedTopology: Bool {
        ConverterTopologyText.isReverseMixed(system: converterSystem,
                                             port2UnitWords: secondPortState?.units ?? [])
    }

    /// The converter channels the routing pages show, nil unless the layout
    /// follows converters.
    /// Nil too with an older driver (converters from the probe word), which
    /// cannot route converters: nothing is shown, sent or replayed then.
    var converterRoutingLayout: ConverterRoutingLayout? {
        if let system = cardLayout.converterLayout, system.driverSupportsConverterControls {
            return ConverterRoutingLayout(system: system)
        }
        guard mixedPort2ConverterRouting, let system = converterSystem else { return nil }
        return ConverterRoutingLayout(system: system, hostOffset: ConverterRules.channelsPerPort)
    }

    /// Kept per chain; the converter simulation keeps its own (`sim:`).
    var converterRoutingStore: ConverterRoutingStore? {
        converterRoutingSignature.map {
            ConverterRoutingStore(signature: Self.converterRoutingStoreSignature($0, simulated: connectionMode == .simulated))
        }
    }

    static func converterRoutingStoreSignature(_ signature: String, simulated: Bool) -> String {
        simulated ? "sim:" + signature : signature
    }

    private func converterSystemChanged() {
        let signature = converterSystem.flatMap { system in
            (system.layoutKnown || (system.port2Counted && system.ports[0].isEmpty
                && !system.ports[1].isEmpty
                && system.ports[1].allSatisfy { $0.kind != .unknown && $0.kind != .none }))
                ? system.routingSignature : nil
        }
        guard signature != converterRoutingSignature else { return }
        converterRoutingSignature = signature
        converterRoutingEdits = converterRoutingStore?.load() ?? ConverterRoutingEdits()
        // The driver can retain routes for an unchanged unit when its
        // neighbour changes. Write the whole new signature's desired tables.
        if let signature, let system = converterSystem, system.port2Counted, system.ports[0].isEmpty {
            converterRoutingNeedsDefaults.insert(signature)
        }
        if let signature, let replayed = converterRoutingReplayedSignature, replayed != signature,
           connectionMode == .hardware {
            converterRoutingReplayNeeded = true
        }
    }

    /// Set when the chain changed under a connected session; the health loop
    /// replays this chain's saved routes and clears it.
    @ObservationIgnored var converterRoutingReplayNeeded = false

    /// The last converter routing send. Every send waits for the one before
    /// it, so the card gets commands in the order they were made (two quick
    /// clicks, or a click racing a replay); the card has no readback to
    /// correct a reordered pair.
    @ObservationIgnored private var converterRoutingTail: Task<ConverterRoutingResult, Never>?

    private struct ConverterRoutingResult {
        var refused: [ConverterRouting.Command] = []
        var deferred = false
        var complete: Bool { refused.isEmpty && !deferred }
    }

    /// Send converter routing commands to the driver, in order, each batch
    /// off the main thread. True when every command was accepted (always in
    /// the simulation).
    @MainActor
    func sendConverterRouting(_ commands: [ConverterRouting.Command], port2Group: Bool = false) async -> Bool {
        await queueConverterRouting(commands, port2Group: port2Group).value.complete
    }

    /// The same, returning the commands the driver refused (all of them
    /// without a ThunderBridge, none in the simulation).
    @MainActor
    private func queueConverterRouting(_ commands: [ConverterRouting.Command],
                                     port2Group: Bool = false,
                                     editGeneration: MixerEditGeneration? = nil,
                                     expectedEditGeneration: UInt64? = nil) -> Task<ConverterRoutingResult, Never> {
        guard !commands.isEmpty else { return Task { ConverterRoutingResult() } }
        let previous = converterRoutingTail
        let tb = device as? ThunderboltDeviceConnection
        let activation = tb.flatMap { port2Group ? mixedRoutingActivation($0) : nil }
        let topology = converterMixerTopologyGeneration
        let generation = topology.capture()
        let simulated = connectionMode == .simulated
        let send = Task<ConverterRoutingResult, Never> {
            _ = await previous?.value
            guard let tb else { return ConverterRoutingResult(refused: simulated ? [] : commands) }
            guard device === tb, !hardwareWritesSuspended else { return ConverterRoutingResult(refused: commands) }
            let ready = !converterMixerRestoreInFlight && (port2ConverterMixerChannels.isEmpty || converterMixerRestoreActivation == activation)
            return await Task.detached(priority: .userInitiated) {
                var result = ConverterRoutingResult()
                for command in commands {
                    if let editGeneration, let expectedEditGeneration,
                       !editGeneration.isCurrent(expectedEditGeneration) {
                        result.refused.append(command)
                        break
                    }
                    if port2Group {
                        guard let activation, topology.isCurrent(generation),
                              let port = tb.secondPortState(), port.audioActive,
                              port.audioModeChanges == activation.audioModeChanges,
                              tb.linkState()?.mixerInstance?.nonce == activation.mixerInstanceNonce,
                              let report = tb.converterState(), ConverterSystem(state: report)?.routingSignature == activation.signature
                        else { result.refused.append(command); break }
                    }
                    do {
                        try tb.sendConverterRouting(command, port2Group: port2Group, stripsReady: ready)
                    } catch is CardMixerWriteDeferred where port2Group {
                        result.deferred = true
                    } catch {
                        result.refused.append(command)
                        print("[Maestro] Converter routing: \(command) refused: \(error)")
                    }
                }
                return result
            }.value
        }
        converterRoutingTail = send
        return send
    }

    /// A whole converter preset, in the same queue as every routing command.
    @MainActor
    func queueConverterPreset(_ body: @escaping @Sendable () throws -> Void) async throws {
        let previous = converterRoutingTail
        let work = Task<Void, any Error> {
            _ = await previous?.value
            try await Task.detached(priority: .userInitiated) { try body() }.value
        }
        converterRoutingTail = Task {
            _ = await work.result
            return ConverterRoutingResult()
        }
        try await work.value
    }

    /// Whether what is saved for the converters has been put on them since
    /// they were found, so that a setup opened at launch is not overwritten
    /// by it. Nil without converters.
    @MainActor
    func converterRestoreIsReady(_ tb: ThunderboltDeviceConnection) -> Bool? {
        guard converterSystem != nil || converterRoutingSurface else { return nil }
        if converterRoutingSurface {
            guard converterRoutingLayout != nil, let signature = converterRoutingSignature else { return false }
            return converterRoutingReplayedSignature == signature && !converterRoutingReplayNeeded
                && !converterMixerRestoreInFlight
                && (port2ConverterMixerChannels.isEmpty || converterMixerRestoreActivation != nil)
        }
        guard !tb.cardMixers.needsRestore, cardMixerRestoreRun == nil else { return false }
        guard mixedPort2ConverterRouting else { return !cardOutputTableReplayNeeded }
        return converterRoutingRestoreActivation != nil && !converterRoutingRestoreOwed
            && !converterRoutingRestoreInFlight && !converterMixerRestoreInFlight
    }

    /// A Port 2 edit saves both desired channels before queueing their writes.
    /// Port-1 converter layouts retain their per-command rollback behaviour.
    @MainActor
    func changeConverterRouting(_ edits: ConverterRoutingEdits, commands: [ConverterRouting.Command],
                                completion: @escaping @MainActor (Bool) -> Void = { _ in }) {
        guard converterRoutingLayout != nil, !hardwareWritesSuspended, !converterPresetLoading else { completion(false); return }
        markSetupEdited(.routing)
        if mixedPort2ConverterRouting {
            guard let store = converterRoutingStore else { completion(false); return }
            let connection = device
            let generation = converterMixerTopologyGeneration.capture()
            converterRoutingEditGeneration.invalidate()
            converterRoutingPendingEdits += 1
            converterRoutingEdits = edits
            store.save(edits)
            let send = queueConverterRouting(commands, port2Group: true)
            Task { @MainActor in
                defer { converterRoutingPendingEdits -= 1 }
                let result = await send.value
                let ok = result.refused.isEmpty && device === connection && converterMixerTopologyGeneration.isCurrent(generation)
                if !ok || result.deferred {
                    converterRoutingRestoreOwed = true
                }
                completion(ok)
            }
            return
        }
        let previous = converterRoutingEdits
        let store = converterRoutingStore
        converterRoutingEditGeneration.invalidate()
        converterRoutingEdits = edits
        Task { @MainActor [weak self] in
            guard let self else { return }
            let refused = await self.queueConverterRouting(commands).value.refused
            if refused.isEmpty {
                store?.save(edits)
            } else {
                // Only the refused routes go back; the accepted ones stay
                // and are saved, and a newer change to the same route stays.
                store?.save(edits.reverting(refused, attempted: edits, previous: previous))
                if self.converterRoutingStore?.key == store?.key {
                    self.converterRoutingEdits = self.converterRoutingEdits.reverting(
                        refused, attempted: edits, previous: previous)
                }
            }
            completion(refused.isEmpty)
        }
    }

    /// Reset Routing for converters: both tables back on the default
    /// placement (0xB7). Nothing stays saved for this chain, once the driver
    /// has accepted it.
    @MainActor
    @discardableResult
    func resetConverterRouting() async -> Bool {
        let store = converterRoutingStore
        let signature = converterRoutingSignature
        let connection = device as AnyObject?
        guard let signature, converterRoutingLayout != nil, !hardwareWritesSuspended, !converterPresetLoading else { return false }
        markSetupEdited(.routing)
        if mixedPort2ConverterRouting {
            converterRoutingEditGeneration.invalidate()
            converterRoutingPendingEdits += 1
            defer { converterRoutingPendingEdits -= 1 }
            converterRoutingEdits = .init()
            store?.save(.init())
            let ok = await sendConverterRouting([ConverterRouting.resetRoutingCommand], port2Group: true)
            if !ok {
                converterRoutingNeedsDefaults.insert(signature)
                converterRoutingRestoreOwed = true
            }
            return ok && converterRoutingSignature == signature && (device as AnyObject?) === connection
        }
        converterRoutingEditGeneration.invalidate()
        guard await sendConverterRouting([ConverterRouting.resetRoutingCommand]) else { return false }
        guard converterRoutingSignature == signature,
              (device as AnyObject?) === connection else { return false }
        converterRoutingEdits = ConverterRoutingEdits()
        store?.save(ConverterRoutingEdits())
        return true
    }

    /// Confirm a reset against the connection and chain captured when its
    /// prompt was shown. A changed target only dismisses the prompt.
    @MainActor
    @discardableResult
    func resetConverterRouting(capturedConnection: (any DeviceConnection)?,
                               capturedSignature: String?, capturedTopology: UInt64,
                               capturedMixed: Bool) async -> Bool {
        guard device === capturedConnection,
              converterRoutingSignature == capturedSignature,
              converterMixerTopologyGeneration.isCurrent(capturedTopology),
              mixedPort2ConverterRouting == capturedMixed else { return false }
        return await resetConverterRouting()
    }

    /// Put this chain's saved converter routes on the driver (connect, or a
    /// new chain). The driver keeps them over card resets itself.
    /// `resetFirst` (a chain change while connected) starts from the default
    /// placement, so no route made for the previous chain stays on the card,
    /// whatever the driver kept.
    @MainActor
    func replayConverterRouting(resetFirst: Bool = false) async {
        if mixedPort2ConverterRouting, let tb = device as? ThunderboltDeviceConnection {
            await serviceConverterRoutingRestore(tb)
            return
        }
        guard !hardwareWritesSuspended else { return }
        guard let layout = converterRoutingLayout, let signature = converterRoutingSignature else { return }
        converterRoutingReplayedSignature = signature
        converterRoutingReplayNeeded = false
        let edits = converterRoutingStore?.load() ?? ConverterRoutingEdits()
        converterRoutingEdits = edits
        let commands = (resetFirst ? [ConverterRouting.resetRoutingCommand] : []) + layout.replayCommands(edits)
        guard !commands.isEmpty else {
            print("[Maestro] Converter routing: default placement (nothing saved for \(signature))")
            return
        }
        let ok = await sendConverterRouting(commands)
        print("[Maestro] Converter routing: replayed \(commands.count) command(s) for \(signature)"
              + (ok ? "" : " (some refused)"))
    }

    @MainActor
    func serviceConverterRoutingAfterHealth(_ tb: ThunderboltDeviceConnection) async {
        if mixedPort2ConverterRouting {
            await serviceConverterRoutingRestore(tb)
            return
        }
        if converterPresetRestoreOwed, setupRecallDepth == 0 { await serviceConverterPresetRestore(tb) }
        await servicePort2ConverterMixerRestore(tb)
    }

    /// Put the complete converter table on a running mixed-layout driver
    /// before the Symphony card-mixer restore can raise a mixer-fed output.
    @MainActor
    private func preflightMixedConverterRouting(_ tb: ThunderboltDeviceConnection) async {
        guard mixedPort2ConverterRouting, device === tb,
              let activation = mixedRoutingActivation(tb),
              let layout = converterRoutingLayout else { return }
        let owed = converterRoutingRestoreOwed || converterRoutingRestoreActivation != activation
        let firstContact = converterRoutingRestoreNonce != activation.mixerInstanceNonce
        guard owed || firstContact else { return }
        let generation = converterRoutingEditGeneration.capture()
        let edits = converterRoutingStore?.load() ?? .init()
        converterRoutingEdits = edits
        if firstContact { converterRoutingRestoreNonce = activation.mixerInstanceNonce }
        let result = await queueConverterRouting(layout.fullOutputCommands(edits) + layout.fullInputCommands(edits),
                                                 port2Group: true,
                                                 editGeneration: converterRoutingEditGeneration,
                                                 expectedEditGeneration: generation).value
        guard device === tb, mixedRoutingActivation(tb) == activation else { return }
        if result.refused.isEmpty && converterRoutingEditGeneration.isCurrent(generation) {
            converterRoutingNeedsDefaults.remove(activation.signature)
            if !result.deferred { converterRoutingRestoreActivation = activation }
        } else {
            converterRoutingNeedsDefaults.insert(activation.signature)
        }
        converterRoutingRestoreOwed = !result.refused.isEmpty || result.deferred
    }

    private func mixedRoutingActivation(_ tb: ThunderboltDeviceConnection) -> ConverterMixerActivation? {
        guard mixedPort2ConverterRouting, case let .build(build)? = tb.servingDriverBuild(),
              build >= Self.mixedRoutingBuild, let signature = converterRoutingSignature,
              let port = secondPortState, port.audioActive,
              let nonce = tb.linkState()?.mixerInstance?.nonce else { return nil }
        return ConverterMixerActivation(signature: signature, audioModeChanges: port.audioModeChanges,
                                        mixerInstanceNonce: nonce)
    }

    @MainActor
    func serviceConverterRoutingRestore(_ tb: ThunderboltDeviceConnection) async {
        guard device === tb, connectionMode == .hardware, !hardwareWritesSuspended,
              let activation = mixedRoutingActivation(tb), !converterRoutingRestoreInFlight,
              let layout = converterRoutingLayout else { return }
        guard converterRoutingPendingEdits == 0 else { converterRoutingRestoreOwed = true; return }
        converterRoutingRestoreInFlight = true
        defer { converterRoutingRestoreInFlight = false }
        if !port2ConverterMixerChannels.isEmpty && converterMixerRestoreActivation != activation
            && converterRoutingEdits.outputs.values.contains(where: { (128..<132).contains($0) }) {
            converterRoutingRestoreOwed = true
        }
        let stripsReady = await servicePort2ConverterMixerRestore(tb)
        guard device === tb, mixedRoutingActivation(tb) == activation else { return }
        guard converterRoutingPendingEdits == 0 else { converterRoutingRestoreOwed = true; return }
        guard converterRoutingRestoreOwed || converterRoutingRestoreActivation != activation else { return }
        let generation = converterRoutingEditGeneration.capture()
        let edits = converterRoutingStore?.load() ?? .init()
        converterRoutingEdits = edits
        // A fresh driver starts one-to-one. On app launch the same driver may
        // still hold a disabled route. Send each desired value directly.
        if converterRoutingRestoreNonce != activation.mixerInstanceNonce {
            converterRoutingNeedsDefaults.insert(activation.signature)
            converterRoutingRestoreNonce = activation.mixerInstanceNonce
        }
        let commands: [ConverterRouting.Command]
        if converterRoutingNeedsDefaults.contains(activation.signature) {
            commands = layout.fullOutputCommands(edits) + layout.fullInputCommands(edits)
        } else {
            commands = layout.replayCommands(edits)
        }
        let result = await queueConverterRouting(commands, port2Group: true,
                                                 editGeneration: converterRoutingEditGeneration,
                                                 expectedEditGeneration: generation).value
        guard device === tb, mixedRoutingActivation(tb) == activation else { return }
        converterRoutingRestoreOwed = !result.refused.isEmpty || !converterRoutingEditGeneration.isCurrent(generation)
        if !converterRoutingRestoreOwed {
            converterRoutingNeedsDefaults.remove(activation.signature)
            converterRoutingRestoreActivation = activation
        }
        // A deferred mixer route was sent disabled; retry after its strips.
        if result.deferred || (!stripsReady && edits.outputs.values.contains(where: { (128..<132).contains($0) })) {
            converterRoutingRestoreOwed = true
        }
    }

    /// The firmware notices already logged for this connection, so each is
    /// said once.
    private var loggedConverterNotices: Set<String> = []

    /// Whether the clock picker offers only the converters' Internal and
    /// External choices: port-1 converters are identified (or simulated).
    var convertersIdentified: Bool { connectedUnit != nil && converterSystem != nil }

    /// Read the driver's converter report again (no bus access) and rebuild
    /// `converterSystem`. With an older driver it is rebuilt from the probe
    /// word and the stored Device Types.
    func refreshConverterSystem() {
        guard connectionMode != .simulated else { return }
        guard let tb = device as? ThunderboltDeviceConnection else {
            if converterSystem != nil { converterSystem = nil }
            return
        }
        let system = Self.converterSystem(state: tb.converterState(), probeWord: connectedUnitProbeWord)
        if system != converterSystem { converterSystem = system }
        if let unit = system?.connectedUnit { connectedUnit = unit }
        for notice in system?.firmwareNotices ?? [] where !loggedConverterNotices.contains(notice) {
            loggedConverterNotices.insert(notice)
            print("[Maestro] \(notice)")
        }
    }

    /// The driver's converter report when it identifies converters; otherwise
    /// the older probe word (an older driver, or a report taken while the driver
    /// re-identifies the cable). The probe word is 0 once a Symphony I/O
    /// answers, so a Symphony never gets a converter layout from it.
    static func converterSystem(state: ConverterState?, probeWord: UInt32) -> ConverterSystem? {
        // A zero probe is the driver's authoritative indication that port 1
        // answered a Symphony I/O read.  If a stale selector-9 snapshot still
        // carries the old port-1 converter flag from the same transition,
        // prefer the Symphony result so the UI leaves converter mode without
        // requiring a relaunch.  Port-2 converters remain valid because this
        // only rejects the contradictory port-1 flag.
        if probeWord == 0, state?.port1Converters == true {
            return nil
        }
        if let state, state.port1Converters || state.port2Converters {
            return ConverterSystem(state: state)
        }
        return ConverterSystem.withStoredConfig(simulated: false) {
            ConverterSystem(probeWord: probeWord, config: $0)
        }
    }

    private func scheduleStoredConverterConfig(force: Bool = false) {
        guard connectionMode == .hardware, let tb = device as? ThunderboltDeviceConnection else { return }
        Task { @MainActor [weak self] in await self?.sendConverterConfig(to: tb, force: force) }
    }

    /// Discovery, topology changes and Device Type edits share one operation.
    /// Always read the chain after waiting so a queued edit cannot send a
    /// word for a topology that has already gone away.
    @MainActor
    private func sendConverterConfig(to tb: ThunderboltDeviceConnection, publish: Bool = true,
                                     force: Bool = false) async {
        let previous = converterConfigApplyTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.device === tb, self.connectionMode == .hardware else { return }
            let port2 = tb.secondPortState()
            guard var state = tb.converterState(), var system = ConverterSystem(state: state) else {
                self.converterConfigApplyProgress = nil
                return
            }
            if publish, state.port1Converters, self.connectedUnitProbeWord == 0 { return }
            let activation = ConverterConfigActivation(system: system, port2: port2)
            if force || self.converterConfigApplyProgress?.activation != activation {
                self.converterConfigApplyProgress = (activation, 0)
            }
            var sends = self.converterConfigApplyProgress?.sends ?? 0
            while sends < (force ? 1 : 2) {
                var word = ConverterConfig.load(for: system, simulated: false)
                    .word(currentClockExternal: state.clockExternal)
                if !state.port1Converters {
                    word = (word & ~ConverterConfig.clockExternalBit)
                        | (state.clockExternal ? ConverterConfig.clockExternalBit : 0)
                }
                guard force || word != state.config else { break }
                guard ConverterConfigActivation(system: system, port2: tb.secondPortState()) == activation else { return }
                let accepted = tb.setConverterConfig(word)
                let refreshed = tb.converterState()
                guard accepted else {
                    print("[Maestro] Converter config 0x\(String(word, radix: 16)) was not accepted")
                    return
                }
                sends += 1
                self.converterConfigApplyProgress = (activation, sends)
                guard let refreshed, let reported = ConverterSystem(state: refreshed),
                      ConverterConfigActivation(system: reported, port2: tb.secondPortState()) == activation else { return }
                state = refreshed
                system = reported
            }
            if publish, ConverterConfigActivation(system: system, port2: tb.secondPortState()) == activation {
                let refreshed = Self.converterSystem(state: state, probeWord: self.connectedUnitProbeWord)
                if refreshed != self.converterSystem { self.converterSystem = refreshed }
            }
        }
        converterConfigApplyTask = task
        await task.value
    }

    /// The user chose a converter clock source (bit 0 of the converter
    /// config). Never sent as a Symphony I/O ClockMode.
    @discardableResult
    func setConverterClock(external: Bool) -> Bool {
        if let system = converterSystem {
            ConverterConfig.saveClockExternal(external, for: system, simulated: connectionMode == .simulated)
        }
        guard let tb = device as? ThunderboltDeviceConnection else { return connectionMode == .simulated }
        guard converterSystem != nil, let current = tb.converterState() else { return false }
        let clock = external ? ConverterConfig.clockExternalBit : 0
        let ok = tb.setConverterConfig((current.config & ~ConverterConfig.clockExternalBit) | clock)
        refreshConverterSystem()
        return ok
    }

    /// The user chose a Device Type for a unit whose routing does not say
    /// what it is (0x0F or 0x05).
    func setConverterDeviceType(_ type: ConverterDeviceType, port: Int, address: Int) {
        guard let system = converterSystem,
              let unit = (system.ports[0] + system.ports[1]).first(where: { $0.port == port && $0.address == address })
        else { return }
        let simulated = connectionMode == .simulated
        ConverterConfig.saveDeviceType(type, unit: unit, simulated: simulated)
        if simulated {
            // Rebuild the simulated units with the new choice.
            let name = UserDefaults.standard.string(forKey: ConnectedUnit.simulationKey) ?? ""
            converterSystem = ConverterSystem.withStoredConfig(simulated: true) {
                ConverterSystem(simulationName: name, config: $0)
            } ?? system
            return
        }
        scheduleStoredConverterConfig(force: true)
    }
    /// The update channel in effect (mirrored from UpdateController), for the
    /// copied software report.
    var updateChannel: UpdateChannel?
    /// Converters only on the cable (no Symphony I/O): the driver sends the
    /// volume and mute keys to mixer 1, and the speaker and headphone controls
    /// have nothing to control. Also true in the converter simulation.
    var converterVolumeKeys: Bool {
        ConnectedUnit.driverRoutesVolumeKeysToMixer(connectedUnitProbeWord)
            || (connectionMode == .simulated && connectedUnit != nil)
    }

    /// EXPERIMENT (64 channels): the driver's port-2 findings, and only when the
    /// driver reports the two-port experiment on. Nil with every released
    /// driver, with the experiment off, over USB and in simulation, so nothing
    /// is shown or copied in those cases.
    var secondPortState: SecondPortState? {
        didSet {
            if secondPortState?.audioModeChanges != oldValue?.audioModeChanges
                || secondPortState?.audioActive != oldValue?.audioActive {
                converterMixerTopologyGeneration.invalidate()
                converterMixerRestoreActivation = nil
                converterRoutingRestoreActivation = nil
                converterRoutingRestoreOwed = true
                if converterSystem != nil { scheduleStoredConverterConfig() }
            }
        }
    }

    /// EXPERIMENT (64 channels, stage 2): the port selection (32 or 64
    /// channels) as the Core Audio device reports it. Empty (nothing
    /// shown) unless a two-port driver publishes the selector.
    var portSelection = PortSelectionModel()
    private var portSelectionTask: Task<Void, Never>?
    @ObservationIgnored private var portSearchNonce: UInt64?
    @ObservationIgnored private var portSearchTask: Task<Void, Never>?

    // MARK: Unit B (a second Symphony I/O on port 2, while 64 channels run)
    // See AppState+UnitB.swift. All nil / empty with one unit, so nothing
    // about unit A changes then.

    /// Selector 13: requested topology, application validity and measured locks.
    var loopSyncState: LoopSyncState?
    var loopSyncNeedsRestore = false
    var loopSyncBusy = false
    /// True only while a change the user made (Use Loop Sync, master, clock
    /// source) is being applied. The controls are disabled for that, not for
    /// the two-second background read, which greyed the toggle and its info
    /// button out and back every two seconds (owner, 2026-11-23).
    var loopSyncChanging = false
    var loopSyncError: String?
    /// What the driver reports about unit B (selector 11), nil unless it is
    /// configured, which it is only while 64 channels run.
    var unitB: SecondUnitInfo?
    @ObservationIgnored var twoUnitReplayNeeded = false
    @ObservationIgnored var twoUnitReplayRunning = false
    enum HardwareSleepState { case awake, sleeping, validating }
    var hardwareSleepState: HardwareSleepState = .awake {
        // The wake generation advances before sleep, which can last well past the overlay delay.
        didSet {
            if hardwareSleepState != .awake {
                controlOnlyClock = nil
                controlOnlyLevelGesture = nil
                controlOnlyMeterPoll?.stop(self)
                secondControlOnlySession?.meterPoll?.stop(self)
            }
            if hardwareSleepState == .validating && oldValue != .validating { suppressMacVolumeOverlay() }
        }
    }
    var hardwareWritesSuspended: Bool { hardwareSleepState != .awake }
    /// Why hardware edits are unavailable right now, or nil when they are. The
    /// status bar and the note over the device pages show the same words.
    var hardwareSuspendedNote: String? {
        switch hardwareSleepState {
        case .validating: "Validating hardware after wake…"
        case .sleeping: "Hardware sleeping"
        case .awake: nil
        }
    }
    var twoUnitSleeping: Bool { hardwareWritesSuspended }
    @ObservationIgnored var wakeReconnectTask: Task<Void, Never>?
    @ObservationIgnored var wakeFallbackTask: Task<Void, Never>?
    @ObservationIgnored var reconnectRequestedWhileSuspended = false
    @ObservationIgnored var wakeRetryInterval: Duration = .seconds(2)
    @ObservationIgnored var wakeRetryLimit = 30
    @ObservationIgnored var wakeReadTimeout: Duration = .seconds(2)
    @ObservationIgnored var wakeFallbackDelay: Duration = .seconds(10)
    /// No sleep observed this long after willSleep: treat it as an aborted sleep.
    @ObservationIgnored var wakeFallbackAbortLimit: Duration = .seconds(120)
    @ObservationIgnored var wakeFallbackFired = false
    @ObservationIgnored var cardDiscoverySkippedDuringSleep = false
    @ObservationIgnored private var sleepWakeObservers: [NSObjectProtocol] = []
    // Injectable boundaries let tests exercise the real orchestration without hardware.
    @ObservationIgnored var launchDiscoveryOperation: (@MainActor () async -> [CoreAudioDeviceConnection.DiscoveredSymphonyIO])?
    @ObservationIgnored var reconnectOperation: (@MainActor () async -> Void)?
    @ObservationIgnored var wakeLinkProbe: (@Sendable (ThunderboltDeviceConnection) async -> LinkState?)?
    @ObservationIgnored var wakeValidationGeneration = 0 {
        didSet { if wakeValidationGeneration != oldValue { suppressMacVolumeOverlay() } }
    }
    @ObservationIgnored var wakeBaselineWatchTicks: UInt32?
    @ObservationIgnored var wakeBaselineRecoveryCount: UInt32?
    @ObservationIgnored var wakeStableRecoveryCount: UInt32?
    @ObservationIgnored var wakeStableProbeCount = 0
    @ObservationIgnored var wakeDownProbeCount = 0
    @ObservationIgnored var inputRoutingReplayNeeded = false
    @ObservationIgnored var replayDeferral = ReplayDeferral()

    var recallInFlight: Bool { replayDeferral.isInFlight() }

    @MainActor
    func beginRecall() { replayDeferral.beginRecall() }

    @MainActor
    func finishRecall() {
        // An epoch-invalidated two-unit replay re-arms itself when it throws;
        // only a replay that was deferred during the recall is requested here.
        guard replayDeferral.finishRecall() else { return }
        if usesTwoUnitReplay {
            twoUnitReplayNeeded = true
        } else {
            inputRoutingReplayNeeded = true
        }
    }
    /// Unit B's connection: unit A's driver client with port byte 1.
    var unitBDevice: (any DeviceConnection)? {
        willSet {
            if unitBDevice !== newValue {
                identifyB.reset()
                invalidateUnitBIdentity()
            }
        }
    }
    /// The unit the per-unit pages show. Only `.b` while the picker is shown.
    var selectedUnit: DeviceUnit = .a {
        didSet {
            if controlOnlyPair != nil, !placingControlOnlySessions, controlOnlyUnits.count == 2 {
                controlOnlyPreference = controlOnlyUnits[selectedUnit == .a ? 0 : 1]
            }
        }
    }
    /// The unit whose monitor receives Mac volume keys. Unit A is the default;
    /// the picker is only shown for two configured Symphony I/Os at 64 channels.
    var monitorDevice: DeviceUnit = .a
    @ObservationIgnored private var monitorSelectionTask: Task<Void, Never>?
    /// Bumped when a unit's Volume Keys › Audio Output choice changes, so the
    /// pop-up follows (the choice itself lives in the unit's settings store).
    var keyboardVolumeRevision = 0
    /// Unit B's speaker mode, for the name of its Speaker entry; nil until read.
    var unitBSpeakerOutputMode: UInt32?
    /// A choice made while the unit's identity, which its saved settings
    /// hang on, was still being read. Saved once the identity is known
    /// (`flushPendingKeyboardVolumeChoices`); until then the store is a
    /// temporary one that the identity's own replaces.
    @ObservationIgnored var keyboardVolumePending: [DeviceUnit: UInt32] = [:]
    /// The Audio Output that setting Line replaced with Headphone 1, per
    /// unit, until the user leaves Line or picks an Audio Output themselves.
    @ObservationIgnored var keyboardVolumeDisplacedByLine: [DeviceUnit: KeyboardVolumeOutput] = [:]
    /// The USB helper's version, with the connection and helper epoch it was
    /// read for; nil until read.
    @ObservationIgnored weak var lastUSBPlanConnection: XPCDeviceConnection?
    @ObservationIgnored var refusedUSBPlan: (key: USBPairPublicationKey, revision: UInt64, stamp: String?)?
    @ObservationIgnored var usbPlanRetryAttempts = 0
    @ObservationIgnored var usbPlanRetryAfter: Date?
    @ObservationIgnored var usbPlanPublicationSequence: UInt64 = 0
    @ObservationIgnored var usbPlanCompletedRestore: USBPairPublicationKey?
    @ObservationIgnored var usbPlanEditRevision: UInt64 = 0
    @ObservationIgnored var usbPlanDebounce: Task<Void, Never>?
    @ObservationIgnored var usbPairPublication: Task<Void, Never>?
    @ObservationIgnored var usbPairLastSuccess: (key: USBPairPublicationKey, mask: UInt32)?
    @ObservationIgnored var usbPairLastFailure: (update: USBPairPublicationKey, mask: UInt32, retriedAt: UInt64?, revision: UInt64)?
    @ObservationIgnored var usbPairFailureLogged: USBPairPublicationKey?
    var usbHelperVersion: UInt64?
    @ObservationIgnored var usbHelperVersionKnown = false
    @ObservationIgnored var usbHelperVersionKey: (connection: ObjectIdentifier, epoch: UInt64)?
    /// The last value confirmed by the USB helper's atomic state-file write.
    var followFrontPanelHelperValue = false
    var followFrontPanelHelperKnown = false
    var followFrontPanelWriteInProgress = false
    @ObservationIgnored var followFrontPanelWriteTask: Task<Void, Never>?
    /// The choices while no hardware is connected (simulation): not saved.
    @ObservationIgnored var keyboardVolumeSimulated: [DeviceUnit: UInt32] = [:]
    /// What has reached the driver or the helper (`serviceKeyboardVolumeOutput`).
    @ObservationIgnored var keyboardVolumeSent: KeyboardVolumeSent?
    @ObservationIgnored var keyboardVolumeRetryAfter = Date.distantPast
    @ObservationIgnored var keyboardVolumeServiceRunning = false
    /// Bumped when the VBus choice changes, so the pop-up follows (the choice
    /// itself is saved per card, `VBusChannels.saved`).
    var vbusRevision = 0
    /// The VBus size was changed in the pop-up since Maestro opened (not
    /// saved): the note about open applications is shown from then on.
    var vbusChangedThisSession = false
    /// The driver's last VBus report; nil until read, and over USB.
    var vbusState: VBusState?
    /// What has reached the driver (`serviceVBus`).
    @ObservationIgnored var vbusSent: VBusSent?
    @ObservationIgnored var vbusRetryAfter = Date.distantPast
    /// When the size was last sent (`serviceVBus` sends it again a pause later
    /// if the device still does not have it).
    @ObservationIgnored var vbusSentAt = Date.distantPast
    /// How often the size was sent again by itself (`vbusMaxRetries`); the
    /// status line under the pop-up follows it.
    var vbusRetries = 0
    @ObservationIgnored var vbusServiceRunning = false
    /// Where the VBus choice is saved (the app's preferences; tests give their own).
    @ObservationIgnored var vbusDefaults: UserDefaults = .standard
    @ObservationIgnored private var monitorSelectionGeneration = 0
    /// Unit B's naming state (its optical formats and Replaces).
    var unitBChannelNaming = CardLayout.ChannelNaming()
    /// Unit B's prefix letter, as its channels are named.
    var unitBPeripheralPrefix = "B"
    /// Unit B's meters: its input strips (card words 32-63, in its layout's
    /// mixer order), digital input strips, and outputs (words 96-127).
    var unitBInputMeterLevels: [Double] = []
    var unitBInputPeakHold: [Double] = []
    var unitBDigitalInputMeterLevels: [Double] = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
    var unitBDigitalInputPeakHold: [Double] = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
    var unitBOutputMeterLevels: [Double] = []
    var unitBOutputPeakHold: [Double] = []
    var unitBDigitalOutputMeterLevels: [Double] = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
    var unitBDigitalOutputPeakHold: [Double] = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
    /// Debug only: `-MaestroSimulateSecondUnit` (see `SecondUnitSimulation`).
    @ObservationIgnored var simulatedUnitB: SecondUnitInfo?
    /// The unit A connection unit B's connection was made from.
    @ObservationIgnored var unitBOwner: ObjectIdentifier?

    /// Ask the driver again. It costs no bus access, and a chain switched on
    /// after the Mac is only found by the driver's later probe.
    func refreshSecondPortState() {
        let shown = currentSecondPortState()
        if (shown != nil || !portSelection.driverSearching), shown != secondPortState { secondPortState = shown }
        refreshUnitB()
        if let tb = device as? ThunderboltDeviceConnection,
           let selection = portSelection.selection,
           selection == .ports1And2,
           unitB?.setupComplete == true {
            // Not by the restore agent before it has matched the two units.
            guard !headlessTwoUnitHold else { refreshConverterSystem(); return }
            let saved = MonitorDeviceSelectionStore.load(productID: tb.identifier.productID)
            if monitorSelectionTask == nil { requestMonitorDevice(saved, persist: false) }
        } else if monitorDevice != .a || monitorSelectionTask != nil {
            monitorDevice = .a
            requestMonitorDevice(.a, persist: false)
        }
        // The converter report follows 32/64 channels too (port 2 counts only
        // while 64 run), and costs no bus access either.
        refreshConverterSystem()
    }

    /// Follow the device's port selector for as long as this device is
    /// connected: a change made in Audio MIDI Setup, in Sound settings, here, or
    /// by the driver itself all arrive through the same Core Audio listener.
    /// Does nothing unless the driver reports the two-port experiment on.
    @MainActor
    func startPortSelectionObservation() {
        portSearchTask?.cancel()
        portSearchTask = nil
        portSelectionTask?.cancel()
        portSelectionTask = nil
        guard let connection = device as? ThunderboltDeviceConnection,
              currentSecondPortState() != nil,
              connection.portSelectionID() != nil else {
            if portSelection != PortSelectionModel() { portSelection = PortSelectionModel() }
            return
        }
        portSelectionTask = Task { @MainActor [weak self] in
            do {
                let observation = try connection.observePortSelection()
                defer { observation.stop() }
                for await id in observation.selections {
                    guard !Task.isCancelled, let self, self.device === connection else { return }
                    self.applyPortSelection(id: id)
                    // The driver performs the switch a moment after the selector
                    // changes; its verdict (running, or refused and why) is
                    // ready shortly afterwards.
                    try await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, self.device === connection else { return }
                    self.applyPortSelection(id: connection.portSelectionID())
                }
            } catch {
                print("[Maestro] Port selection observation failed: \(error)")
            }
        }
    }

    @MainActor
    func stopPortSelectionObservation() {
        portSearchNonce = nil
        portSearchTask?.cancel()
        portSearchTask = nil
        portSelectionTask?.cancel()
        portSelectionTask = nil
        if portSelection != PortSelectionModel() { portSelection = PortSelectionModel() }
    }

    @MainActor
    func applyPortSelection(id: UInt32?) {
        let was64 = portSelection.selection?.channelCount == 64
        let connection = device as? ThunderboltDeviceConnection
        let shown = currentSecondPortState()
        let nonce = (portSearchNonce != nil || shown?.search == .pending) ? connection?.linkState()?.mixerInstance?.nonce : nil
        if let previous = portSearchNonce, let nonce, previous != nonce {
            portSelection = PortSelectionModel()
            portSearchTask?.cancel()
            portSearchTask = nil
        }
        if let nonce { portSearchNonce = nonce }
        // A failed read is inconclusive. Retain the last valid report so this
        // connection's pending search schedules its next read below.
        if portSelection.driverSearching, let connection, connection.isConnected, shown == nil || id == nil {
            schedulePortSearchRead(connection)
            return
        }
        if shown != secondPortState { secondPortState = shown }
        var model = portSelection
        let supportsSearch: Bool
        if case .build(let number) = (device as? ThunderboltDeviceConnection)?.servingDriverBuild() {
            supportsSearch = number >= SecondPortState.searchDriverBuild
        } else {
            supportsSearch = false
        }
        model.deviceReported(dataSourceID: id, state: secondPortState,
                             card: PortStatusMessage.cardPhrase(
                                pciIdentifier: SystemExtensionInstaller.shared.presentThunderBridgePCIIdentifier()),
                             supportsSearch: supportsSearch)
        if model != portSelection {
            if model.selection != portSelection.selection {
                // The restore agent's two units are matched again before
                // anything follows unit B (and no 64 -> 32 replay below).
                headlessRevokeTwoUnits("the Ports setting changed")
                twoUnitReplayNeeded = model.selection == .ports1And2
                (unitBDevice as? ThunderboltUnitBConnection)?.invalidate()
                applyUnitB(nil, from: nil, confirmedAbsent: model.selection == .port1)
            }
            portSelection = model
            print("[Maestro] Port selection: \(model.selection?.name ?? "none")"
                  + (model.notice.map { " (\($0))" } ?? ""))
        }
        if portSelection.fallBackDue, let connection {
            // 64 was picked here with nothing on port 2: back to 32, with the
            // reason under the picker (owner, 2026-12-20).
            var fallBack = portSelection
            let id = fallBack.fallBackTo32Requested()
            portSelection = fallBack
            do {
                try connection.setPortSelection(PortSelection(dataSourceID: id) ?? .port1)
                print("[Maestro] Port selection: nothing found on port 2, back to 32 channels")
            } catch {
                print("[Maestro] Port selection: going back to 32 failed: \(error)")
                fallBack.writeFailed()
                portSelection = fallBack
            }
        }
        if model.driverSearching, let connection {
            schedulePortSearchRead(connection)
        } else {
            portSearchNonce = nil
            portSearchTask?.cancel()
            portSearchTask = nil
        }
        if was64, model.selection?.channelCount != 64, !(headlessRestore && !headlessTwoUnitWritesAllowed) {
            // No card mixer replay here (D5 runs only on a fresh driver). The
            // driver keeps both mixers across 64 -> 32: DisablePort2Audio,
            // Port2AudioFallBack and LeaveTwoUnit leave mixer[2] and
            // mixerStateValid alone (LeaveTwoUnit resets only a Software Return
            // source above 7, as this app's display does), and the coefficient
            // table is cleared only at Start and card re-init
            // (SymphonyThunderbridge.cpp, step 21d and ReprogramCardAfterReset).
            // Known driver gap: a unit-B strip soloed at 64 keeps unit A's
            // inputs muted until the next mixer command recomputes at 32.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.portSelection.selection?.channelCount == 32 else { return }
                await self.replaySymphonyCardInputs()
            }
        }
        refreshSecondPortState()
    }

    @MainActor
    private func schedulePortSearchRead(_ connection: ThunderboltDeviceConnection) {
        // Expiry leaves the HAL selector at 32, so it need not notify us.
        // Schedule one read at a time, only while this connection is looking.
        if portSearchTask == nil {
            portSearchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                self.portSearchTask = nil
                guard self.device === connection else { return }
                self.applyPortSelection(id: connection.portSelectionID())
            }
        }
    }

    /// The user picked an entry in Maestro: write it to the device, the way
    /// Audio MIDI Setup does. What is shown changes when the device reports it.
    @MainActor
    func choosePortSelection(_ choice: PortSelection) {
        guard let connection = device as? ThunderboltDeviceConnection else { return }
        var model = portSelection
        guard model.userChose(choice) != nil else { return }
        portSelection = model
        do {
            try connection.setPortSelection(choice)
            if model.supportsSearch, choice == .ports1And2 { portSearchNonce = connection.linkState()?.mixerInstance?.nonce }
        } catch {
            print("[Maestro] Port selection write failed: \(error)")
            model.writeFailed()
            portSelection = model
            return
        }
        // If the device never answers, do not leave the picker disabled.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.device === connection else { return }
            self.applyPortSelection(id: connection.portSelectionID())
            if self.portSelection.pending != nil && !self.portSelection.driverSearching {
                var expired = self.portSelection
                expired.requestExpired()
                self.portSelection = expired
            }
        }
    }

    @MainActor
    func chooseMonitorDevice(_ unit: DeviceUnit) {
        requestMonitorDevice(unit, persist: true)
    }

    private func requestMonitorDevice(_ unit: DeviceUnit, persist: Bool) {
        guard SymphonyExtendedSelectors.supported(by: servingDextBuild) else { return }
        guard unit == .a || (unitB?.setupComplete == true &&
                             portSelection.selection == .ports1And2),
              let tb = device as? ThunderboltDeviceConnection else { return }
        monitorSelectionGeneration += 1
        let generation = monitorSelectionGeneration
        let previous = monitorSelectionTask
        let bDevice = unitBDevice
        // AppState lives on the main actor in practice (same pattern as the
        // Loop Sync restore); the task below runs there.
        nonisolated(unsafe) weak var weakSelf = self
        monitorSelectionTask = Task { @MainActor in
            // Preserve request order even if a previous off-main transaction is
            // already in the driver. Stale completions never publish app state.
            await previous?.value
            guard let self = weakSelf, generation == self.monitorSelectionGeneration else { return }
            defer { if generation == self.monitorSelectionGeneration { self.monitorSelectionTask = nil } }
            guard self.device === tb, self.unitBDevice === bDevice,
                  SymphonyExtendedSelectors.supported(by: self.servingDextBuild) else { return }
            let accepted = await tb.setMonitorDevice(unit)
            guard accepted, generation == self.monitorSelectionGeneration,
                  self.device === tb, self.unitBDevice === bDevice,
                  unit == .a || (self.unitB?.setupComplete == true &&
                                  self.portSelection.selection == .ports1And2) else { return }
            self.monitorDevice = unit
            if persist { MonitorDeviceSelectionStore.save(unit, productID: tb.identifier.productID) }
        }
    }

    /// The driver's answer right now, without storing it. Nil unless the
    /// driver reports the experiment on.
    func currentSecondPortState() -> SecondPortState? {
        let state = (device as? ThunderboltDeviceConnection)?.secondPortState()
        return state?.experimentOn == true ? state : nil
    }

    /// Changes whenever the installed cards change, so a view can rebuild its
    /// strip arrays. `initializeChannels()` runs from `.task` before the async
    /// `readCardTypes()` has answered, and `ForEach(0..<min(channels.count, n))`
    /// then pins the pre-detection count permanently.
    var cardLayoutToken: Int {
        Int(primaryBoardType.rawValue) << 8 | Int(secondaryBoardType.rawValue)
            | (connectedUnit?.channels.map { ($0.inputs + 1) << 24 | ($0.outputs + 1) << 16 } ?? 0)
            ^ (converterSystem.map { $0.layoutToken << 32 } ?? 0)
            ^ unitBLayoutToken
    }

    /// Load cached board types from UserDefaults (called at init, before USB reads).
    ///
    /// Everything restored here is marked `.cached` - a restore is not a
    /// measurement, and `readCardTypes()` upgrades a slot to `.detected` only when
    /// a live read actually succeeds.
    func loadCachedBoardTypes() {
        let defaults = stateDefaults
        // Earlier versions cached "both slots empty" whenever the card-type read
        // went unanswered. That pair is not a reading of anything; restoring it
        // would label two failed reads as cached knowledge.
        let cachedPair = (defaults.object(forKey: "cachedPrimaryBoardType") as? Int,
                          defaults.object(forKey: "cachedSecondaryBoardType") as? Int)
        if (cachedPair.0 ?? 0) == 0, (cachedPair.1 ?? 0) == 0 { return }
        if let raw = defaults.object(forKey: "cachedPrimaryBoardType") as? Int,
           raw >= 0, raw <= Int(UInt8.max),
           let card = IOCardType(rawValue: UInt8(raw)) {
            primaryBoardType = card
            primaryBoardSource = .cached
        }
        if let raw = defaults.object(forKey: "cachedSecondaryBoardType") as? Int,
           raw >= 0, raw <= Int(UInt8.max),
           let card = IOCardType(rawValue: UInt8(raw)) {
            secondaryBoardType = card
            secondaryBoardSource = .cached
        }
    }

    /// Persist detected board types to UserDefaults.
    private func saveBoardTypeCache() {
        // Nothing to remember when no card was reported: writing 0/0 here is how
        // a unit that never answered ended up "known" to have no cards.
        guard CardLayout.readingsDescribeAUnit(
            slot1: primaryBoardType, slot2: secondaryBoardType) else { return }
        let defaults = stateDefaults
        defaults.set(Int(primaryBoardType.rawValue), forKey: "cachedPrimaryBoardType")
        defaults.set(Int(secondaryBoardType.rawValue), forKey: "cachedSecondaryBoardType")
    }

    // MARK: - Live Meters (P3F-30)

    /// Real-time meter levels for input channels (dBFS, -60..0).
    var inputMeterLevels: [Double] = []
    /// Real-time meter levels for output channels (dBFS, -60..0).
    var outputMeterLevels: [Double] = []
    /// Read-only port-2 converter levels, in the section's channel order.
    var port2ConverterInputMeterLevels: [Double] = []
    var port2ConverterOutputMeterLevels: [Double] = []
    /// Levels and held peaks for the editable port-2 converter mixer strips.
    var port2ConverterMixerMeterLevels: [Double] = []
    var port2ConverterMixerPeakHold: [Double] = []
    @ObservationIgnored var port2ConverterMeterSection: Port2ConverterSection?
    @ObservationIgnored var port2ConverterMeterSignature: String?
    /// Displayed input peak marks.
    var inputPeakHold: [Double] = []
    /// Displayed output peak marks.
    var outputPeakHold: [Double] = []
    /// Digital input levels in board order.
    var digitalInputMeterLevels: [Double] = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
    /// Peak hold for digital input meters.
    var digitalInputPeakHold: [Double] = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
    /// Digital output levels in board order.
    var digitalOutputMeterLevels: [Double] = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
    /// Peak hold for digital output meters.
    var digitalOutputPeakHold: [Double] = Array(repeating: -60.0, count: CardLayout.digitalMeterSlots)
    /// Mixer TDM meter levels — 8 values from hardware (TDM group 2):
    ///   [0..1] = Mixer 0 SW Return L/R, [2..3] = Mixer 1 SW Return L/R,
    ///   [4..5] = Mixer 0 Master L/R,    [6..7] = Mixer 1 Master L/R.
    /// Evidence: SymphonyIO.cpp:7029-7052, SymphonyIOMixer.h:18-20.
    var mixerMeterLevels: [Double] = Array(repeating: -60.0, count: 8)
    var mixerPeakHold: [Double] = Array(repeating: -60, count: 8)
    var meterOvers: [DisplayMeterBank: Set<Int>] = [:]
    @ObservationIgnored var meterHolds: [DisplayMeterBank: [MeterHold]] = [:]

    /// Meter polling task handle.
    var meterPollingTask: Task<Void, Never>?
    /// Whether TDM hardware metering via XPC is available (set false on first failure).
    private var tdmMeteringAvailable: Bool = true
    /// Latched per connection once the output-group TDM payload has been proven
    /// to be XMOS EP0 stack residue -- the request's own USB setup packet echoed
    /// back at bytes 32-39 -- on 3 consecutive reads. From then on groups 1 and 2
    /// are not requested (they share the firmware path) and output meters are
    /// modelled in software from the proxy's per-channel playback peaks.
    /// Measured on hardware 2026-09-10; see MaestroCore.TDMMeterPayload.
    private(set) var tdmOutputMeteringUnavailable: Bool = false
    private var tdmOutputEchoStreak: Int = 0
    /// The first output-group reply of a USB connection is logged once, so a
    /// diagnostics report shows whether the unit sends real output meters.
    private var tdmOutputReplyLogged = false
    /// Over USB the unit has answered the mixer meter group with real levels
    /// on this connection (measured 2026-11-21 on a Symphony I/O: words 0-3
    /// are each mixer's Software Return before its fader, words 4-7 each
    /// mixer's Master). Only for the log: `usbMixerMeters` combines them with
    /// what the Mac plays.
    private var usbUnitMixerMetersSeen = false
    private var usbMixerMeters = USBMixerMeters()
    /// Playback peaks `startPlaybackMeters` took from the helper, and showed,
    /// since the meter loop's last pass.
    @ObservationIgnored private var shownPlaybackPeaks: [Float]?
    @ObservationIgnored private var playbackMeterTask: Task<Void, Never>?
    /// The meter loop's last pass was on the Mixer page over USB, and the
    /// helper's peaks are of sound played just now.
    @ObservationIgnored private var playbackMetersReady = false
    /// Meter routing state requested on the previous poll (true = Output).
    /// A change means the firmware's next reply is its zeroed/phantom buffer
    /// (SymphonyIOMeterManager.cpp:159-163, :204-207) and must be discarded.
    private var lastMeterPollWantedOutput: Bool? = nil
    /// Cached output routes (destination byte -> source byte) for the software
    /// output meter model; re-read from RoutingStateCache every ~2 s.
    private var softwareOutputRoutes: [UInt8: UInt8] = [:]
    private var softwareOutputRoutesPollStamp: Int = -1
    /// ThunderBridge: the meter word (host input) each input strip reads,
    /// from the unit's capture table (`ThunderboltInputMeterMap`); re-derived
    /// every ~2 s so card detection and Input Routing changes are followed.
    private var thunderboltInputMeterWords = ThunderboltInputMeterMap.Words(channels: [], digital: [])
    private var thunderboltInputMeterWordsPollStamp: Int = -1
    private var thunderboltInputMeterLayout: CardLayout?
    @ObservationIgnored var thunderboltCaptureRoutesCache: [DeviceUnit: (key: ThunderboltCaptureRoutesKey, routes: [ThunderboltInputMeterMap.Route])] = [:]
    @ObservationIgnored var thunderboltInputRoutingWritten = false
    /// One Symphony I/O: a refused route, or a recall that failed partway, left
    /// the unit's input table different from the saved one. Only the whole
    /// table landing clears it (another single route does not), and the mixers
    /// follow the table (`settleThunderboltInputTable`).
    @ObservationIgnored var thunderboltInputTableUncertain = false
    @ObservationIgnored var thunderboltInputTableRetries = 0
    @ObservationIgnored var thunderboltInputTableRetryRunning = false
    /// ThunderBridge: the meter word each analog and digital output strip
    /// reads, from the output table (`ThunderboltOutputMeterMap`), or from
    /// Output Routing with converters only. Nil while the cards or the
    /// table are not known. Re-derived
    /// every ~2 s, and at once when Output Routing is saved.
    private var thunderboltOutputMeterWords: ThunderboltOutputMeterMap.Words?
    @ObservationIgnored var unitBOutputMeterWords: ThunderboltOutputMeterMap.Words?
    @ObservationIgnored var unitBOutputMeterLayout: CardLayout?
    @ObservationIgnored var unitBOutputMeterWordsPollStamp: Int = -1
    /// ThunderBridge: the Symphony's own output meters, read from the unit
    /// while the Output page shows (`UnitOutputMeters`), and when they were
    /// read. The card's snapshot through the routing map is the fallback.
    private var unitOutputMeterStamp: [DeviceUnit: Date] = [:]
    private var unitOutputMeterReadInFlight = false
    private var unitOutputMeterFailures: [DeviceUnit: Int] = [.a: 0, .b: 0]
    private var unitOutputMeterRetryAfter: [DeviceUnit: Date] = [.a: .distantPast, .b: .distantPast]
    private var unitOutputMeterLastStart: [DeviceUnit: Date] = [:]
    private var unitOutputMeterLastEnd: [DeviceUnit: Date] = [:]
    private var unitOutputMeterContext: [DeviceUnit: (DeviceUnit, CardLayout, ObjectIdentifier)] = [:]
    private var unitOutputMeterLevelsByUnit: [DeviceUnit: UnitOutputMeters.Levels] = [:]
    private var unitOutputMeterWindowStart = Date()
    private var unitOutputMeterWindowDurations: [TimeInterval] = []
    private var unitInputMeterReadInFlight = false
    private var unitInputMeterFailures: [DeviceUnit: Int] = [.a: 0, .b: 0]
    private var unitInputMeterRetryAfter: [DeviceUnit: Date] = [.a: .distantPast, .b: .distantPast]
    private var unitInputMeterLastStart: [DeviceUnit: Date] = [:]
    private var unitInputMeterLastEnd: [DeviceUnit: Date] = [:]
    private var unitInputMeterContext: (DeviceUnit, CardLayout, ObjectIdentifier)?
    private var unitInputMeterLevelsByUnit: [DeviceUnit: UnitInputMeterLevels] = [:]
    private var unitInputMeterStamp = Date.distantPast
    private var unitInputMeterPending = false
    private var unitInputMeterDiscardFirst = true
    private var thunderboltOutputMeterWordsPollStamp: Int = -1
    private var thunderboltOutputMeterLayout: CardLayout?
    /// Last update of each independently polled meter bank.
    @ObservationIgnored var meterUpdatedAt: [KeyPath<AppState, [Double]>: TimeInterval] = [:]

    // MARK: - ASP Volume Sync

    /// Exact CoreAudio name of the USB AudioServerPlugin device. Single source of truth so a
    /// rename in ApogeeDriver.cpp (dp.Name) only needs updating here. Must match that value.
    static let aspUSBDeviceName = "Symphony I/O : Maestro USB"

    /// AudioDeviceID of the ASP "Symphony I/O : Maestro USB" virtual device.
    /// Used to listen for volume/mute changes from media keys.
    var aspDeviceID: AudioDeviceID = kAudioObjectUnknown {
        didSet { if aspDeviceID != oldValue { lastMacMonitorWrite = nil } }
    }
    @ObservationIgnored var setUSBMacControl = AudioObjectSetPropertyData
    /// The volume and mute listeners added, removed exactly as added.
    @ObservationIgnored private(set) var aspListeners: ASPListenerRegistration?
    @ObservationIgnored var aspListenerHAL: ASPListenerHAL = TestEnvironment.isRunningTests ? .inert : .live
    private var lastMacMonitorWrite: ObservedMonitorLevel?
    private var macVolumeOverlayAfter = ContinuousClock.now + .seconds(3)

    func suppressMacVolumeOverlay() {
        macVolumeOverlayAfter = ContinuousClock.now + .seconds(3)
    }
    /// The 8MicPre listeners added, removed exactly as added.
    @ObservationIgnored private(set) var micPreDAWListeners: ASPListenerRegistration?
    /// Diagnostics only (`MicPreHALLog`), with the device they were added for.
    private var micPreHALLogListeners: [MicPreHALLog.Listener] = []
    private var micPreHALLogDevice: AudioObjectID = kAudioObjectUnknown
    private var micPreDAWRefreshTask: Task<Void, Never>?
    private var micPreDAWRefreshGate = MicPreDAWRefreshGate()
    var micPreObservationRevision = 0
    /// Timestamp of last ASP write from this app. Used to suppress feedback
    /// loops when our own writes trigger the listener callback.
    private var aspWriteTimestamp: Date = .distantPast

    /// Until this passes, report the clock as locked regardless of what the
    /// hardware says.
    ///
    /// A sample-rate change genuinely unlocks the PLL for a moment while it
    /// re-acquires; showing a red "Unlocked" for that moment is noise, not
    /// information, and it looks like the rate change broke something. Apogee's
    /// own daemon did exactly this -- "Force state to locked so we don't report
    /// unlock from rate change", suppressed for 5 seconds
    /// (og_source/maestrolink/Software/SymphonyIO.cpp:6558-6573) -- so the window
    /// below is theirs, not a guess.
    var clockLockSuppressedUntil: Date = .distantPast

    /// True while a just-requested rate change is still settling.
    var clockLockSuppressed: Bool { Date() < clockLockSuppressedUntil }

    /// Call right after changing the sample rate.
    func suppressClockLockReporting() {
        clockLockSuppressedUntil = Date().addingTimeInterval(5)
    }

    // MARK: - Auto-switch to Symphony on connect

    /// Symphony device IDs present at the last device-list check. Used for rising-edge detection
    /// so we only auto-switch when a Symphony *newly appears* (a plug-in), never on unrelated
    /// device-list changes or while it stays connected — that would fight a deliberate user choice.
    private var knownSymphonyDeviceIDs: Set<AudioDeviceID> = []
    /// What each of them was (UID, transport): a removed device's ID no
    /// longer names anything, so the output-return marker is written from this.
    private var knownSymphonyDevices: [AudioDeviceID: CoreAudioDeviceConnection.DiscoveredSymphonyIO] = [:]
    /// Puts the Mac's output back on a returning ThunderBridge Symphony after
    /// Maestro itself moved it to the built-in device (`OutputReturn`).
    @ObservationIgnored @MainActor lazy var outputReturn = OutputReturn()
    /// The CoreAudio device ID currently backing the app's active hardware connection.
    /// Used to invalidate the UI immediately when that device disappears.
    private(set) var activeAudioDeviceID: AudioDeviceID?
    /// Last default-output ID observed by the device-list listener. Capturing
    /// this before CoreAudio finishes its removal fallback lets us distinguish
    /// "Symphony was the default and vanished" from an unrelated device event.
    private(set) var knownDefaultOutputDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var deviceListenerInstalled = false
    /// The window's own default-output listener (`noteDefaultOutputChanged`),
    /// added once with the device-list listener.
    private var defaultOutputListener: DefaultOutputListener?

    /// What the device-list handler asks of Core Audio, so tests drive
    /// `handleHardwareDeviceListChanged` itself without the Mac's devices.
    struct OutputDeviceSeams {
        var discover: () -> [CoreAudioDeviceConnection.DiscoveredSymphonyIO] = CoreAudioDeviceConnection.discoverAllSymphonyIO
        var currentDefaultOutput: () -> AudioDeviceID = CoreAudioDeviceConnection.currentDefaultOutputDevice
        var builtInOutput: () -> AudioDeviceID? = CoreAudioDeviceConnection.builtInOutputDevice
        var setDefaultOutput: (AudioDeviceID) -> Bool = { CoreAudioDeviceConnection.setDefaultOutputDevice($0) }
        var deviceUID: (AudioDeviceID) -> String? = CoreAudioDeviceConnection.deviceUID(of:)
        /// Nil: the reconnect the handler starts (`reconnectHardware`).
        var reconnect: (@MainActor (Set<AudioDeviceID>?) -> Void)?
    }
    @ObservationIgnored var outputDevices = OutputDeviceSeams()

    /// Install the system device-list listener that powers auto-switch-on-connect. Idempotent.
    @MainActor
    func installHardwareDeviceListener() {
        guard !deviceListenerInstalled else { return }
        // Card simulation: a plug-in must not swap the simulated unit for hardware.
        guard cardSimulation == nil else { return }
        deviceListenerInstalled = true
        seedDeviceTracking()
        // Keep the last default output current: a choice made while the
        // Symphony stays connected is the user's, and an unplug after it
        // must not be taken for "the Symphony was the default".
        let listener = DefaultOutputListener { [weak self] in self?.noteDefaultOutputChanged() }
        if listener.add() { defaultOutputListener = listener }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject), &addr,
            hardwareDevicesChanged, Unmanaged.passUnretained(self).toOpaque()
        )
    }

    /// What the device-list handler compares against: the Symphony devices
    /// present and the default output now. Internal for the tests.
    @MainActor
    func seedDeviceTracking() {
        // Seed the known set so the currently-present device isn't treated as "newly appeared"
        // at launch — we only hijack the default output on an actual plug-in event.
        let present = lastLaunchDiscovered ?? outputDevices.discover()
        knownSymphonyDeviceIDs = Set(present.map { $0.audioDeviceID })
        knownSymphonyDevices = Dictionary(present.map { ($0.audioDeviceID, $0) }, uniquingKeysWith: { first, _ in first })
        knownDefaultOutputDeviceID = outputDevices.currentDefaultOutput()
        // A move made before this launch is still watched for a choice of
        // another output.
        outputReturn.refreshWatching()
    }

    /// When a Symphony audio device last appeared in the system device list.
    /// See `waitForUSBUnitToSettle()`. Internal for the tests.
    var symphonyAppearedAt: Date?
    /// The active unit went away and has not been seen since. The reconnect loop
    /// can find the returning unit by polling before the device-list callback
    /// has stamped `symphonyAppearedAt`, so it stamps it itself.
    var awaitingSymphonyReturn = false

    /// How long after its audio device appears a USB unit is left alone.
    static let usbSettleInterval: TimeInterval = 3.0
    /// How long a Symphony that has just come back over ThunderBridge is left
    /// alone before Maestro writes to it.
    static let thunderboltSettleInterval: Duration = .seconds(2)

    /// Whether a USB recovery should restore Software Return and Master now:
    /// only the 5 s debounce.
    nonisolated static func usbRecoveryRestoreDue(lastRecovery: Date, now: Date) -> Bool {
        now.timeIntervalSince(lastRecovery) > 5.0
    }

    /// Seconds still to wait before a unit that appeared at `appearedAt` may be
    /// written to. Zero for a unit that has been up for a while (launch, Rescan).
    /// How much of the USB settle interval is left for the unit connected now.
    var usbSettleRemainingNow: TimeInterval {
        Self.usbSettleRemaining(appearedAt: symphonyAppearedAt, now: Date())
    }

    nonisolated static func usbSettleRemaining(appearedAt: Date?, now: Date) -> TimeInterval {
        guard let appearedAt else { return 0 }
        let elapsed = now.timeIntervalSince(appearedAt)
        guard elapsed >= 0 else { return 0 }
        return max(0, usbSettleInterval - elapsed)
    }

    /// Hold the app's own reconnect traffic until a freshly powered-up USB unit
    /// has finished starting.
    ///
    /// A power-cycled Symphony reappears, the helper configures it and starts
    /// the audio stream about half a second later, and this app used to follow
    /// within a second of that with 64 mixer writes, its routing table and a
    /// burst of reads from every open view, then meter polling. On 2026-11-13
    /// some of those reconnects were followed by digital clicking that only a
    /// USB replug cleared; reconnects with Maestro closed, where none of this is
    /// sent, were all clean. The cause is not proven, but nothing the app sends
    /// here is urgent: the helper has already muted the hardware inputs and set
    /// the routing it needs for playback.
    @MainActor
    private func waitForUSBUnitToSettle() async {
        if awaitingSymphonyReturn, symphonyAppearedAt == nil { symphonyAppearedAt = Date() }
        let remaining = Self.usbSettleRemaining(appearedAt: symphonyAppearedAt, now: Date())
        awaitingSymphonyReturn = false
        guard remaining > 0 else { return }
        print("[Maestro] reconnect: unit appeared \(String(format: "%.1f", Self.usbSettleInterval - remaining)) s ago — waiting \(String(format: "%.1f", remaining)) s before sending anything")
        statusMessage = "Waiting for the Symphony to finish starting…"
        try? await Task.sleep(for: .milliseconds(Int(remaining * 1000)))
    }

    /// Called on any audio-device-list change. If a Symphony device NEWLY appeared, reconnect the
    /// app to it and (if the preference is on) make it the macOS default output.
    /// The Mac's default output changed. Recorded as the last known
    /// default, except while that was a Symphony that has just left the
    /// device list: that change is Core Audio's own fallback for the
    /// removal, which the device-list handler deals with (it may arrive
    /// first).
    @MainActor
    func noteDefaultOutputChanged() {
        let current = outputDevices.currentDefaultOutput()
        guard current != kAudioObjectUnknown else { return }
        if knownSymphonyDeviceIDs.contains(knownDefaultOutputDeviceID),
           !Set(outputDevices.discover().map(\.audioDeviceID)).contains(knownDefaultOutputDeviceID) {
            return
        }
        knownDefaultOutputDeviceID = current
    }

    @MainActor
    func handleHardwareDeviceListChanged() {
        linkLateASPDevice()
        let discovered = outputDevices.discover()
        let currentIDs = Set(discovered.map { $0.audioDeviceID })
        let previousDefaultOutput = knownDefaultOutputDeviceID == kAudioObjectUnknown
            ? outputDevices.currentDefaultOutput()
            : knownDefaultOutputDeviceID
        let removedSymphonyIDs = knownSymphonyDeviceIDs.subtracting(currentIDs)
        let newlyAppeared = !currentIDs.subtracting(knownSymphonyDeviceIDs).isEmpty
        if newlyAppeared { symphonyAppearedAt = Date() }
        // coreaudiod restart signature: EVERY previously-known Symphony ID vanished (all IDs were
        // reassigned), vs a real plug-in where existing devices keep their IDs. On a restart we must
        // still reconnect (grab the new IDs) but must NOT hijack the default output — that would
        // silently revert a deliberate user output choice on a crash/deploy/screen-share restart.
        let looksLikeCoreAudioRestart = !knownSymphonyDeviceIDs.isEmpty
            && knownSymphonyDeviceIDs.isDisjoint(with: currentIDs)
        let newlyAppearedIDs = currentIDs.subtracting(knownSymphonyDeviceIDs)
        let previouslyKnown = knownSymphonyDevices
        // The driver instance the active ThunderBridge was on, before the
        // removal below forgets the connection's state.
        let activeDriverNonce = lastSeenDriverNonce
        knownSymphonyDeviceIDs = currentIDs
        knownSymphonyDevices = Dictionary(discovered.map { ($0.audioDeviceID, $0) }, uniquingKeysWith: { first, _ in first })

        // A removal notification is the authoritative disconnect signal. Previously we only
        // handled the rising edge (newly appeared), so unplugging ThunderBridge left the UI
        // claiming "Connected" until the user pressed Rescan. Invalidate the visible state now;
        // reconnectHardware() still performs the normal short retry loop for a quick re-enumeration.
        // Honor the removal while the Symphony endpoint is merely marked
        // disconnected too (power-off with the cable in): otherwise pulling the
        // ThunderBridge cable in that state left the transport badge up and the
        // health loop probing a client whose provider was gone.
        if let activeAudioDeviceID,
           removedSymphonyIDs.contains(activeAudioDeviceID),
           connectionMode == .hardware || (connectionMode == .disconnected && transportPresent) {
            print("[Maestro] Active Symphony audio device (activeAudioDeviceID) disappeared")
            // Whatever comes back next is a unit that has just started.
            symphonyAppearedAt = nil
            awaitingSymphonyReturn = true
            Self.tbLog.notice("audio device removed while \(String(describing: self.connectionMode), privacy: .public) — transport gone, reconnect retry starts")
            stopThunderboltHealthCheck()
            statusMessage = "Disconnected"
            connectionMode = .disconnected
            transportType = nil
            transportPresent = false
            isHardwareInitialized = false
            invalidateUnitAIdentity()
            invalidateUnitBIdentity()
            unitBIdentityAttempted = false
            viewReloadToken = UUID()
            if let reconnect = outputDevices.reconnect { reconnect(nil) } else { Task { await reconnectHardware() } }
        }

        // If the Symphony that was actually selected as the system output was
        // unplugged, CoreAudio may choose an arbitrary virtual endpoint. That
        // leaves the menu-bar volume control muted/ineffective (notably with
        // remote-desktop devices). Recover only this narrow case: the old
        // default must have been a removed Symphony. A deliberate non-Symphony
        // output choice is never changed.
        if CoreAudioDeviceConnection.shouldRecoverRemovedDefault(
            removedSymphonyIDs: removedSymphonyIDs,
            previousDefault: previousDefaultOutput),
           let fallback = outputDevices.builtInOutput(),
           outputDevices.setDefaultOutput(fallback) {
            // This is a safety recovery, not the connect-time auto-switch
            // preference. If Symphony was already the user's default and then
            // disappears, leaving CoreAudio's arbitrary virtual fallback can
            // make the menu-bar volume control appear muted/ineffective. The
            // preference still controls whether a newly connected Symphony is
            // selected; it must not prevent recovery from a removed default.
            print("[Maestro] Symphony output disappeared; default output → built-in device \(fallback)")
            knownDefaultOutputDeviceID = fallback
            if let removed = previouslyKnown[previousDefaultOutput] {
                noteOutputMovedToBuiltIn(symphonyUID: removed.identifier.deviceUID,
                                         transport: removed.transportType,
                                         stillListedUIDs: Set(discovered.map(\.identifier.deviceUID)),
                                         builtInUID: outputDevices.deviceUID(fallback),
                                         driverNonce: activeDriverNonce)
            }
        } else {
            // Refresh this snapshot after CoreAudio has processed the event;
            // future removals should compare against the latest user choice.
            knownDefaultOutputDeviceID = outputDevices.currentDefaultOutput()
        }

        guard newlyAppeared else { return }

        // Core Audio ownership supersedes a waiting control-only picker before
        // reconnect work is scheduled.
        clearControlOnlyDiscoveryState()

        // Reconnect the app's own control connection to the best (Thunderbolt-preferred) device.
        if let reconnect = outputDevices.reconnect {
            reconnect(newlyAppearedIDs)
        } else {
            Task { await reconnectHardware(appeared: newlyAppearedIDs) }
        }

        // Then, if enabled, switch the macOS default OUTPUT device — only on a genuine plug-in.
        guard !looksLikeCoreAudioRestart else { return }
        guard UserDefaults.standard.object(forKey: "autoSwitchToSymphony") as? Bool ?? true else { return }
        applyAutoOutputSwitch(discovered, newlyAppearedIDs: newlyAppearedIDs)
    }

    /// Set the macOS default output to the appropriate Symphony device per the user's preference.
    /// Thunderbolt → the ThunderBridge device. USB → the volume-capable "Maestro USB" ASP device by
    /// default, or Apple's raw "USB Audio" device if the user chose that. No-op if already default.
    @MainActor
    private func applyAutoOutputSwitch(_ discovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO],
                                      newlyAppearedIDs: Set<AudioDeviceID>) {
        // THE DEVICE YOU JUST PLUGGED IN WINS. That's the least surprising behavior (you performed a
        // deliberate action; honor it), and it *is* "last one connected" with zero extra state to
        // persist. If BOTH transports appear in the same tick, the reconnect path decides which one
        // is real (ThunderBridge only when its endpoint answers), so defer to it rather than
        // guessing here.
        let justConnected = discovered.filter { newlyAppearedIDs.contains($0.audioDeviceID) }
        let target = justConnected.first(where: { $0.transportType == .thunderbolt })
            ?? justConnected.first
            ?? discovered.first                             // fallback: shouldn't happen (we only get here on a rising edge)
        guard let best = target else { return }
        guard best.transportType == .usb else {
            // ThunderBridge: the audio device exists even while the Symphony is
            // off (dext 108+). Never make a clockless device the default output;
            // the reconnect path switches once it knows which transport is live.
            pendingAutoSwitchAfterReconnect = true
            return
        }
        switchDefaultOutputToUSB()
    }

    /// Make the USB Symphony the default output, preferring "Maestro USB".
    /// The AudioServerPlugin hides "Maestro USB" while the hardware is absent
    /// and un-hides it on its own timer after the class-compliant device has
    /// already arrived, so at the plug-in instant the name lookup can fail
    /// (2026-10-21). Wait briefly for it before settling for the class-compliant
    /// device, which bypasses the proxy's software level / pan / mute.
    @MainActor
    private func switchDefaultOutputToUSB() {
        func switchTo(_ targetID: AudioDeviceID) {
            guard CoreAudioDeviceConnection.currentDefaultOutputDevice() != targetID else { return }
            if CoreAudioDeviceConnection.setDefaultOutputDevice(targetID) {
                print("[Maestro] Auto-switch: default output → device \(targetID) (USB)")
            } else {
                print("[Maestro] Auto-switch: FAILED to set default output to device \(targetID)")
            }
        }
        func classCompliantUSB() -> AudioDeviceID? {
            CoreAudioDeviceConnection.discoverAllSymphonyIO().first(where: { $0.transportType == .usb })?.audioDeviceID
        }
        let preferAppleUSB = UserDefaults.standard.integer(forKey: "preferredUSBOutput") == 1
        if preferAppleUSB {
            if let usb = classCompliantUSB() { switchTo(usb) }
            return
        }
        usbAutoSwitchTask?.cancel()
        usbAutoSwitchTask = Task { @MainActor in
            await USBOutputAutoSwitch(
                maestroUSB: { CoreAudioDeviceConnection.deviceID(named: Self.aspUSBDeviceName) },
                classCompliantUSB: {
                    CoreAudioDeviceConnection.discoverAllSymphonyIO().first(where: { $0.transportType == .usb })?.audioDeviceID
                },
                currentDefault: { CoreAudioDeviceConnection.currentDefaultOutputDevice() },
                setDefault: { CoreAudioDeviceConnection.setDefaultOutputDevice($0) }).run()
        }
    }

    /// The window's removed-default recovery just moved the output from a
    /// Symphony that was unplugged to the built-in device: remember it, so
    /// the output goes back when a ThunderBridge Symphony returns, also with
    /// the window closed (`OutputReturn`). USB is left as it was. A Symphony
    /// still listed under the same UID was not unplugged: Core Audio
    /// restarted and gave it a new ID.
    @MainActor
    func noteOutputMovedToBuiltIn(symphonyUID: String, transport: TransportType,
                                  stillListedUIDs: Set<String>, builtInUID: String?, driverNonce: UInt64?) {
        guard !headlessRestore, transport == .thunderbolt, !stillListedUIDs.contains(symphonyUID),
              let builtInUID else { return }
        outputReturn.record(OutputReturnMarker(builtInUID: builtInUID, symphonyUID: symphonyUID,
                                               driverNonce: driverNonce))
    }

    /// The ThunderBridge driver instance this window last saw: the health
    /// loop's last read, or the instance the card mixer ledger latched (kept
    /// when a read has already failed because the driver went away).
    var lastSeenDriverNonce: UInt64? {
        (device as? ThunderboltDeviceConnection)?.lastLinkState?.mixerInstance?.nonce ?? cardMixerLedger.nonce
    }

    /// The ThunderBridge Symphony this window is connected to, live: use the
    /// output-return marker once (at launch, and when the Symphony returns
    /// while the window is open).
    @MainActor
    func applyOutputReturnIfOwed() {
        guard !headlessRestore, connectionMode == .hardware, transportType == .thunderbolt,
              let tb = device as? ThunderboltDeviceConnection else { return }
        let nonce = (tb.lastLinkState ?? tb.linkState())?.mixerInstance?.nonce
        outputReturn.applyOnSymphonyReturn(symphonyUID: tb.identifier.deviceUID, nonce: nonce)
    }

    /// Complete a deferred auto-switch once the reconnect path has decided
    /// which transport is live: ThunderBridge → its device; USB → Maestro USB.
    @MainActor
    private func applyPendingAutoSwitch() {
        guard pendingAutoSwitchAfterReconnect else { return }
        pendingAutoSwitchAfterReconnect = false
        // The headless restore never changes the Mac's default output here
        // (the agent's own output return is `RestoreAgent`).
        guard !headlessRestore else { return }
        // A ThunderBridge Symphony back after Maestro moved the output away
        // from it: the marker is used (or cleared) whatever the preference.
        applyOutputReturnIfOwed()
        guard UserDefaults.standard.object(forKey: "autoSwitchToSymphony") as? Bool ?? true else { return }
        guard connectionMode == .hardware else { return }
        switch transportType {
        case .thunderbolt:
            guard let id = activeAudioDeviceID else { return }
            guard CoreAudioDeviceConnection.currentDefaultOutputDevice() != id else { return }
            if CoreAudioDeviceConnection.setDefaultOutputDevice(id) {
                print("[Maestro] Auto-switch: default output → device \(id) (ThunderBridge, endpoint live)")
            } else {
                print("[Maestro] Auto-switch: FAILED to set default output to device \(id)")
            }
        case .usb:
            switchDefaultOutputToUSB()
        default:
            break
        }
    }

    /// While connected over USB with a ThunderBridge also present, re-probe its
    /// endpoint every few seconds and move back to it when it becomes live. A
    /// `.unavailable` verdict at selection time can also mean "dext mid-upgrade",
    /// and a dext that comes back keeps its Core Audio ID, so no device-list
    /// change would re-run the selection.
    @MainActor
    func startThunderboltWatchWhileOnUSB(_ discovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO]) {
        guard let tb = discovered.first(where: { $0.transportType == .thunderbolt }) else {
            thunderboltWatchTask?.cancel()
            return
        }
        startThunderboltWatch(identifier: tb.identifier, audioDeviceID: tb.audioDeviceID)
    }

    @MainActor
    private func startThunderboltWatch(identifier: USBDeviceIdentifier, audioDeviceID: AudioDeviceID) {
        thunderboltWatchTask?.cancel()
        thunderboltWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, self.transportType == .usb else { break }
                let probeOverride = self.bridgeWatchProbe
                let live = await Task.detached(priority: .utility) {
                    if let probeOverride { return probeOverride(audioDeviceID) }
                    // A throwaway probe: no settings store to load every tick.
                    let probe = ThunderboltDeviceConnection(identifier: identifier, audioDeviceID: audioDeviceID)
                    let verdict = probe.probeEndpoint()
                    probe.closeDextClient()
                    return verdict.isLive
                }.value
                // Same stale-verdict guard as the health loop: a reconnect
                // may have replaced the session while the probe was in flight.
                guard !Task.isCancelled, self.transportType == .usb else { break }
                if live {
                    Self.tbLog.notice("ThunderBridge endpoint live while on USB — reconnecting to prefer it")
                    self.scheduleThunderboltSwitch()
                    break
                }
            }
        }
    }

    @MainActor
    @discardableResult
    func scheduleThunderboltSwitch() -> Task<Void, Never> {
        pendingAutoSwitchAfterReconnect = true
        return Task { @MainActor [weak self] in await self?.reconnectHardware() }
    }

    // MARK: - Primary output level helpers

    /// Max level across all even-indexed output channels (L of each stereo pair).
    /// Used by the mixer master strip when the active output pair is not channels 0-1.
    var primaryOutputL: Double {
        stride(from: 0, to: outputMeterLevels.count, by: 2).map { outputMeterLevels[$0] }.max() ?? -60.0
    }
    /// Max level across all odd-indexed output channels (R of each stereo pair).
    var primaryOutputR: Double {
        stride(from: 1, to: outputMeterLevels.count, by: 2).map { outputMeterLevels[$0] }.max() ?? -60.0
    }
    /// Peak hold for primary output L.
    var primaryOutputPeakL: Double {
        stride(from: 0, to: outputPeakHold.count, by: 2).map { outputPeakHold[$0] }.max() ?? -60.0
    }
    /// Peak hold for primary output R.
    var primaryOutputPeakR: Double {
        stride(from: 1, to: outputPeakHold.count, by: 2).map { outputPeakHold[$0] }.max() ?? -60.0
    }

    init(arguments: [String] = CommandLine.arguments, defaults: UserDefaults = .standard) {
        stateDefaults = defaults
        currentSetupURL = Self.loadCurrentSetupURL(defaults: defaults)
        do {
            controlOnlySimulation = try ControlOnlySimulation.request(in: arguments)
        } catch {
            print("[Maestro] Invalid control-only simulation request: \(error)")
            exit(EXIT_FAILURE)
        }
        if let simulation = controlOnlySimulation {
            cardSimulation = simulation.cards
            primaryBoardType = simulation.cards.slot1
            secondaryBoardType = simulation.cards.slot2
            primaryBoardSource = .simulated
            secondaryBoardSource = .simulated
            let transport = SimulatedControlOnlyTransport(simulation)
            controlOnlyTransport = { transport.newPeer() }
            controlOnlyDiscovery = { true }
            if simulation.pairEnabled {
                controlOnlyPairEnabled = true
                installSleepWakeObservers()
                launchDiscoveryPending = true
                return
            }
            let report = transport.initialReport
            guard let unit = ControlOnlyConnection(info: report, transport: transport) else {
                preconditionFailure("Invalid simulated attachment")
            }
            bindControlOnly(unit, report: report, session: controlOnlySession)
            launchDiscoveryPending = true
            return
        }
        // The helper must also advertise pair support. Simulations above
        // keep their explicit v16 picker and v17 pair modes.
        controlOnlyPairEnabled = true
        // Pair migration runs only after selecting the physical mixer scope.
        // Load cached board types so routing labels are correct before USB reads complete.
        // Card simulation (debug only). Lets us run the app as hardware we do not
        // physically own -- chiefly a MicPre8, so the mic preamp UI can be seen
        // and screenshotted against the original Maestro. Inert unless a launch
        // argument is present; nothing in the UI writes these keys.
        //
        //   /Applications/Maestro.app/Contents/MacOS/MaestroApp \
        //     -MaestroSimulatePrimaryBoard analogADDA16 \
        //     -MaestroSimulateSecondaryBoard micPre8
        //
        // Applied BEFORE loadCachedBoardTypes so the simulated pair wins over
        // whatever this machine last cached, and marked .simulated so Device Info
        // says so rather than presenting it as a detection.
        // `try?` would be wrong here. An invalid pairing (an 8MicPre in slot 1,
        // say) throws, and swallowing that would leave `simulationRequest` nil —
        // which does not mean "no simulation was asked for", it means discovery
        // runs and the harness talks to whatever real Symphony is plugged in,
        // exactly what the comment below says must not happen. The request was
        // impossible, so fail loudly instead of quietly doing something else.
        // Debug only: `-MaestroSimulateSecondUnit analogADDA16+optical` adds a
        // simulated unit B (port 2, 64 channels). It pins the session to
        // simulation like the card simulation; unit A takes the
        // `-MaestroSimulatePrimaryBoard`/`SecondaryBoard` cards, or unit B's.
        let secondUnitRequest = SecondUnitSimulation.request()
        if UserDefaults.standard.string(forKey: SecondUnitSimulation.key) != nil, secondUnitRequest == nil {
            print("[Maestro] SECOND UNIT SIMULATION: invalid request; exiting.")
            exit(1)
        }
        let simulationRequest: CardConfiguration?
        do {
            simulationRequest = try SimulatedDevice.simulationRequest()
                ?? secondUnitRequest.map { CardConfiguration(slot1: $0.slot1, slot2: $0.slot2) }
        } catch {
            print("[Maestro] CARD SIMULATION: invalid request — \(error)")
            print("[Maestro] CARD SIMULATION: refusing to fall through to real hardware; exiting.")
            exit(1)
        }
        self.cardSimulation = simulationRequest
        if let sim = simulationRequest {
            primaryBoardType   = sim.slot1
            secondaryBoardType = sim.slot2
            primaryBoardSource   = .simulated
            secondaryBoardSource = .simulated
            print("[Maestro] CARD SIMULATION: slot1=\(sim.slot1.productName) slot2=\(sim.slot2.productName)")
        } else {
            loadCachedBoardTypes()
        }

        // Debug only: show the app as it would look with older converters
        // attached. No hardware is discovered or touched.
        if let name = UserDefaults.standard.string(forKey: ConnectedUnit.simulationKey) {
            // One port ("ad16x+da16x") or two ("...|..."), which means 64 channels.
            guard let system = ConverterSystem.withStoredConfig(simulated: true, {
                      ConverterSystem(simulationName: name, config: $0)
                  }),
                  let unit = system.connectedUnit else {
                print("[Maestro] CONVERTER SIMULATION: invalid request '\(name)'; exiting.")
                exit(1)
            }
            print("[Maestro] CONVERTER SIMULATION: \(unit.displayName) — no hardware")
            primaryBoardType = .none
            secondaryBoardType = .none
            primaryBoardSource = .unknown
            secondaryBoardSource = .unknown
            self.connectedUnit = unit
            self.converterSystem = system
            self.device = SimulatedDevice.symphonyIO32ch()
            self.connectionMode = .simulated
            self.transportType = .thunderbolt
            self.statusMessage = "Simulating \(unit.modelName ?? "converters") — no hardware"
            self.isHardwareInitialized = true
            installSleepWakeObservers()
            return
        }

        // Discover hardware via CoreAudio. Prefers Thunderbolt (lower latency PCIe DMA)
        // over USB (via XPC proxy). Both paths connect to the same Symphony IO hardware.
        //
        // NOT under card simulation: a real unit on this machine would otherwise
        // win, `readCardTypes()` would overwrite the forced board types with the
        // detected ones (and cache them), and the harness would push mixer and
        // routing writes at hardware it was never meant to touch.
        // 0.9.8: Core Audio is not asked for its devices here. Asking it on the
        // main thread before the window exists made Maestro bounce in the Dock
        // whenever Core Audio was slow, as it is for a minute or two after every
        // install (the installer restarts it). The window opens now, in the "no
        // device" state below, and completeLaunchDiscovery() asks from a
        // background thread and connects exactly as this did.
        if simulationRequest == nil {
            launchDiscoveryPending = true
            launchRevealed = false
            print("[Maestro] AppState.init: Symphony discovery deferred until the window is up")
        } else {
            print("[Maestro] CARD SIMULATION: hardware discovery skipped — session pinned to the simulated unit")
        }


        // Fall back to simulated device. Under card simulation this must be the
        // device that PRESENTS those cards -- its identifier.mode channel count
        // and per-channel property scoping follow the simulated modules -- or the
        // pages render a 16ch unit's counts over a simulated 32ch card pair and
        // the screenshots prove nothing.
        let simDevice = AppState.makeSimulatedDevice(configuration: simulationRequest)
        self.device = simDevice
        self.connectionMode = cardSimulation != nil ? .simulated : .disconnected
        self.statusMessage = launchDiscoveryPending
            ? "Looking for your Symphony…"
            : AppState.simulatedStatusMessage(configuration: simulationRequest)
        self.isHardwareInitialized = true
        if let secondUnitRequest {
            applySecondUnitSimulation(secondUnitRequest, identifier: simDevice.identifier)
        }
        // Debug only: `-MaestroSimulatePort2Converters dd16x` (with a card
        // simulation) shows the app as it would look with converters on port 2
        // behind the simulated Symphony I/O. No hardware is touched.
        if cardSimulation != nil,
           let name = UserDefaults.standard.string(forKey: "MaestroSimulatePort2Converters") {
            guard let both = ConverterSystem(simulationName: name + "|" + name) else {
                print("[Maestro] PORT 2 CONVERTER SIMULATION: invalid request '\(name)'; exiting.")
                exit(1)
            }
            converterSystem = ConverterSystem(source: .simulation, ports: [[], both.ports[1]], port2Counted: true)
            transportType = .thunderbolt
            syncPort2ConverterMeterLevels()
            port2ConverterInputMeterLevels = port2ConverterInputMeterLevels.indices.map { -40.0 + Double($0) * 2 }
            port2ConverterOutputMeterLevels = port2ConverterOutputMeterLevels.indices.map { -10.0 - Double($0) * 2 }
            port2ConverterMixerMeterLevels = port2ConverterMixerMeterLevels.indices.map { -40.0 + Double($0) * 2 }
        }
        // The restore agent follows sleep and wake through the driver's
        // recovery count (`RestoreAgent`); the app's wake validation would
        // hold its writes and could start the app's health loop.
        if !Self.restoreAgentProcess { installSleepWakeObservers() }
    }

    private func installSleepWakeObservers() {
        let center = NSWorkspace.shared.notificationCenter
        sleepWakeObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspendTwoUnitReplay() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.wakeTwoUnitReplay() }
            }
        ]
    }

    deinit {
        controlOnlyMonitor?.cancel()
        let center = NSWorkspace.shared.notificationCenter
        for observer in sleepWakeObservers { center.removeObserver(observer) }
    }

    /// Device Settings' last reading, for the unit and connection it was read
    /// on (`DeviceSettingsSnapshot`). In memory only.
    @ObservationIgnored var deviceSettingsSnapshot: (key: String, value: DeviceSettingsSnapshot)?

    private var deviceSettingsSnapshotKey: String {
        // The transport and the device's own name too: a device object's
        // identity can be reused, and a USB reading must never seed a
        // ThunderBridge page (owner, 2026-12-19).
        "\(activeUnit)|\(preferenceViewScope(for: activeUnit).generation)|\(device.map { ObjectIdentifier($0).hashValue } ?? 0)"
            + "|\(transportType.map { "\($0)" } ?? "none")|\(device?.identifier.displayName ?? "")|\(unitAGeneration)"
    }

    func deviceSettingsSeed() -> DeviceSettingsSnapshot? {
        guard let deviceSettingsSnapshot, deviceSettingsSnapshot.key == deviceSettingsSnapshotKey else { return nil }
        return deviceSettingsSnapshot.value
    }

    func saveDeviceSettingsSnapshot(_ value: DeviceSettingsSnapshot) {
        guard device != nil, connectionMode == .hardware || connectionMode == .simulated else { return }
        deviceSettingsSnapshot = (deviceSettingsSnapshotKey, value)
    }

    /// Set by init when Core Audio still has to be asked for the Symphony.
    var launchDiscoveryPending = false

    /// False from launch until Maestro has found the Symphony (or found that
    /// there is none). Until then the connection badge says "Connecting…"
    /// and the status bar holds back its values (it says it is looking);
    /// then both show in one short fade, at the moment 0.9.55 turned its
    /// badge green, instead of "Disconnected" and dashes about to be wrong.
    /// It waits neither for the mixer restore nor for the saved settings:
    /// either put the status a second after the page (owner, 2026-12-18).
    /// The pages do not wait for it; see `PageLoading`.
    var launchRevealed = true
    @ObservationIgnored var launchRevealTask: Task<Void, Never>?
    /// The longest the window waits before showing everything anyway.
    static let launchRevealLimit: Duration = .seconds(4)

    /// The transport Device Settings lays its rows out for: the connected
    /// one, or, while Maestro is still looking at launch, the one it was on
    /// last time. Most people use one interface, so the rows that interface
    /// has are there from the first frame and nothing moves when the unit is
    /// found; after a switch the page changes once (owner, 2026-12-19).
    var layoutTransport: TransportType? {
        if let transportType { return transportType }
        if device is ThunderboltDeviceConnection { return .thunderbolt }
        return launchRevealed ? nil : LaunchLayout.lastTransport(in: stateDefaults)
    }

    /// Still settling: at launch, or before the connected unit's first
    /// readings. Rows the layout transport has, not there yet, are kept
    /// with "—" meanwhile.
    var layoutPending: Bool { !launchRevealed || connectionMode != .hardware }

    /// Connected and awake.
    var launchConnectionSettled: Bool {
        connectionMode == .hardware && !hardwareWritesSuspended
    }

    /// Wait for discovery and the connection (or the limit), then
    /// show the held-back parts in one fade.
    @MainActor
    func beginLaunchReveal() {
        guard !launchRevealed, launchRevealTask == nil else { return }
        launchRevealTask = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + Self.launchRevealLimit
            while ContinuousClock.now < deadline, !Task.isCancelled {
                guard let self else { return }
                if !self.launchDiscoveryPending, !self.launchDiscoveryInProgress {
                    // Nothing found: show the window as it is (Disconnected).
                    if self.connectionMode != .hardware { break }
                    if self.launchConnectionSettled { break }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            self?.revealLaunch()
        }
    }

    @MainActor
    func revealLaunch() {
        launchRevealTask = nil
        guard !launchRevealed else { return }
        // No transaction animation: the badge and the status message change
        // as every other message does, at once. Only the status values fade
        // in (`StatusBarView`).
        launchRevealed = true
    }
    /// The background restore agent's state (`RestoreAgent`, issue 70):
    /// ThunderBridge/PCIe only, no window, no meters, no Mac volume sync, no
    /// default-device switch, no reconnect of its own (the agent connects and
    /// writes only through `RestoreAgent`). False in the app.
    @ObservationIgnored var headlessRestore = false
    /// Set once, before any AppState exists, when this process is the
    /// restore agent (`HeadlessRestore.run`).
    nonisolated(unsafe) static var restoreAgentProcess = false
    /// The restore agent saves level and mute changes it observes (the
    /// Volume Keys, the Mac's Sound settings) as the window does. Set by
    /// `RestoreAgent` only while it owns the unit and its own restore has
    /// finished; cleared before any restore, a yield, a fail-safe or a close.
    @ObservationIgnored var headlessRecordsMonitorChanges = false
    /// Values asked of the Mac's mute over ThunderBridge, and the number of
    /// Mac volume writes, in order (tests: the agent behaves as the window).
    @ObservationIgnored var macMuteWrites: [Bool] = []
    @ObservationIgnored var macVolumeWrites = 0
    /// The app's hold on the machine-wide hardware owner lock
    /// (`RestoreOwnershipLock`); nil when it went on without it.
    @ObservationIgnored var restoreOwnership: RestoreOwnershipLock?
    /// Who and what the owner stamp is for (`HardwareOwnerStamp`): this
    /// login's user and this app's build (tests set them).
    @ObservationIgnored var ownerStampUID: uid_t = getuid()
    @ObservationIgnored var ownerStampBuild: String? = HardwareOwnerStamp.currentBuild
    /// The quit's stamp, decided once before the writes are retired
    /// (`retireHardwareWritesForQuit`); nil inside: nothing to stamp.
    @ObservationIgnored var ownerStampAtQuit: HardwareOwnerStamp??
    /// A saved device setting this connection's replay could not write
    /// (no owner stamp while set).
    @ObservationIgnored weak var deviceSettingsOwed: ThunderboltDeviceConnection?
    /// A saved setting a restore on this connection could not write and
    /// does not try again by itself (an optical format, S/PDIF Replace or
    /// Mirror, the clock source, a headphone crosspoint, card inputs, Loop
    /// Sync): no owner stamp on it, so the next window restores in full.
    @ObservationIgnored weak var restoreWriteRefused: ThunderboltDeviceConnection?
    /// The agent's RECOVERY wrote every saved input route (`headlessReplayInputRouting`).
    @ObservationIgnored var headlessInputRoutingWritten = false
    /// Issue 70, two units: both units as the agent saw them the same on
    /// separate looks (`headlessConfirmTwoUnits`), for this connection.
    @ObservationIgnored var headlessTwoUnits: (connection: ObjectIdentifier, match: HeadlessTwoUnitMatch)?
    /// Unit B's generation when the two units were last confirmed. Kept when
    /// the admission ends (`headlessRevokeTwoUnits`), so the agent still
    /// sees that the driver has set unit B up since (`unitBReconfigured`).
    @ObservationIgnored var headlessUnitBWatchedGeneration: UInt32?
    /// Unit B as the driver reported it when the agent last stood down at 64
    /// channels: a change from this is worth one more look.
    @ObservationIgnored var headlessTwoUnitsStoodDownAt: HeadlessUnitBReport?
    /// Unit B's unique ID as the agent read it, for the driver instance and
    /// its set-up of unit B (`headlessReadUnitBIdentity`).
    @ObservationIgnored var headlessUnitBIdentityRead: (generation: UInt32, nonce: UInt64?, id: UInt64)?
    /// The agent has admitted the two units (`headlessAdmitTwoUnits`): what
    /// follows unit B (Loop Sync, the monitor device) may be written.
    @ObservationIgnored var headlessTwoUnitWritesAllowed = false
    /// The agent's last write of unit B's part ran to the end.
    @ObservationIgnored var headlessUnitBWritten = false
    @ObservationIgnored var headlessUnitBReplayRunning = false
    /// The agent at 64 channels before it has admitted the units: finding
    /// unit B reads, and writes nothing (no Loop Sync restore, no monitor
    /// device, no names from its saved settings).
    var headlessTwoUnitHold: Bool {
        headlessRestore && !headlessTwoUnitWritesAllowed && portSelection.selection == .ports1And2
    }
    /// Set when the agent stops writing (`headlessStopWriting`); read off the
    /// main actor by a two-unit replay in flight, which stops at its next write.
    let headlessWriteStop = HeadlessWriteStop()
    /// The stamp as found when the lock was taken at launch
    /// (`takeOwnerStampAtLaunch`), for the launch's decision.
    @ObservationIgnored var launchStampRead: HardwareOwnerStampRead?
    /// How the last window launch went (tests and the log).
    @ObservationIgnored var lastLaunchDecision: LaunchStateDecision?
    private var launchDiscoveryInProgress = false
    /// What the launch discovery found, reused by the device-list listener and the
    /// ThunderBridge watch so they do not ask Core Audio again straight away.
    private(set) var lastLaunchDiscovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO]?

    /// Testing only: `-MaestroDebugDiscoveryDelay 20` makes the launch discovery
    /// wait that many seconds first, as a slow Core Audio would.
    private static var launchDiscoveryTestDelay: Double {
        UserDefaults.standard.double(forKey: "MaestroDebugDiscoveryDelay")
    }

    /// Ask Core Audio for the Symphony from a background thread and connect to it,
    /// as init used to. Called first by the main window's launch task.
    @MainActor
    func completeLaunchDiscovery() async {
        guard launchDiscoveryPending else { return }
        beginLaunchReveal()
        launchDiscoveryPending = false
        if controlOnlySimulation != nil {
            if controlOnlyPairEnabled { _ = await connectControlOnlyIfPresent() }
            else if let unit = controlOnly { await refreshControlOnlySettings(unit) }
            return
        }
        USBPlanRow.retryDiscards(on: (device as? XPCDeviceConnection) ?? lastUSBPlanConnection)
        launchDiscoveryInProgress = true
        defer { launchDiscoveryInProgress = false }
        let generation = wakeValidationGeneration
        print("[Maestro] Launch: discovering Symphony IO via CoreAudio (background)...")
        let slowNotice = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.connectionMode != .hardware else { return }
            self.statusMessage = "Waiting for macOS audio to respond…"
            print("[Maestro] Launch: Core Audio slow to answer — still waiting")
        }
        let delay = Self.launchDiscoveryTestDelay
        let started = Date()
        let discovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO]
        if let launchDiscoveryOperation { discovered = await launchDiscoveryOperation() }
        else {
            discovered = await Task.detached(priority: .userInitiated) {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                return CoreAudioDeviceConnection.discoverAllSymphonyIO()
            }.value
        }
        slowNotice.cancel()
        lastLaunchDiscovered = discovered
        print(String(format: "[Maestro] Launch: discovery took %.2f s", Date().timeIntervalSince(started)))
        guard admitConnectionWork(generation: generation) else {
            replaySuspendedReconnectIfNeeded()
            return
        }
        if connectAtLaunch(discovered) {
            if let usb = device as? XPCDeviceConnection { await refreshUSBRestoreHold(usb) }
            viewReloadToken = UUID()
        } else {
            launchDiscoveryInProgress = false
            await pollControlOnlyPresence()
            if isControlOnlyUnit { viewReloadToken = UUID() }
            else if connectionMode == .disconnected { statusMessage = AppState.simulatedStatusMessage(configuration: nil) }
        }
    }

    /// A single missed probe is inconclusive on a live picker. Keep the
    /// binding for one poll, but detach on a dead peer or repeated absence.
    @MainActor
    private func missedControlOnlyProbe() -> Bool {
        if let pair = controlOnlyPair {
            if pair.live && !pair.missed { pair.missed = true; return true }
            disconnectControlOnlyPair()
            return false
        }
        let firstMiss = controlOnlyWaiting == nil
        endControlOnlyWaiting()
        guard firstMiss, isControlOnlyUnit, controlOnlyUnits.count >= 2,
              controlOnly?.isConnected == true else { return false }
        controlOnlyWaiting = WaitingForControlOnlyUnit(since: controlOnlyNow())
        return true
    }

    /// Control-only PIDs intentionally have no Core Audio object. A helper 8
    /// status reply is therefore the discovery surface for the new app. Older
    /// helpers have no mode fields and remain invisible, preserving the old
    /// app/helper compatibility boundary.
    @MainActor
    func connectControlOnlyIfPresent() async -> Bool {
        if let pair = controlOnlyPair, !pair.live {
            disconnectControlOnlyPair()
        }
        let epoch = controlOnlyDiscoveryEpoch
        let wake = wakeValidationGeneration
        let session = controlOnlySession
        let pending = controlOnlyPending
        let generation = session.generation(in: self)
        let pair = controlOnlyPair
        // An answer that arrives after a Rescan or a change of pair is dropped.
        // With two units, so is one that arrives after sleep. One unit keeps
        // the order of requests it had before there were pairs.
        func current() -> Bool {
            epoch == controlOnlyDiscoveryEpoch && controlOnlyPair === pair
                && (pair == nil || (wake == wakeValidationGeneration && !hardwareWritesSuspended && !Task.isCancelled))
        }
        if pending == nil, controlOnlySimulation != nil, !controlOnlyPairEnabled { return session.isActive(in: self) }
        if let pending, pending.receipt == nil {
            // While the format writes still own the gate, a poll may update
            // the list for the queued pick. It cannot settle an unsent pick.
            if session.formatWrites != nil, let unit = session.connection(in: self),
               let info = await unit.transport.helperVersionInfo(),
               current(), session.formatWrites != nil, controlOnlyPending?.id == pending.id,
               session.connection(in: self) === unit, !info.controlOnlyListingFailed {
                controlOnlyUnits = info.controlOnlyUnits
            }
            return true
        }
        guard controlOnlyDiscovery() else {
            noteControlPresence(present: false, token: nil)
            return missedControlOnlyProbe()
        }
        let previous = device
        let transport: any XPCTransport
        // A pick retires the old gate even if the helper refuses it. Probe on
        // a fresh peer so a same-token result also gets a new, writable gate.
        if pending != nil { transport = controlOnlyTransport() }
        else if let pair = controlOnlyPair { transport = pair.discovery }
        else if let bound = controlOnly?.transport { transport = bound }
        else if let probe = controlOnlyProbe { transport = probe }
        else { transport = controlOnlyTransport(); controlOnlyProbe = transport }
        let peerEpoch = transport.helperEpoch
        let reply = await transport.helperVersionInfo()
        guard current() else { return false }
        // A newer pick owns the next poll. Leave the current attachment alone
        // while that pick is being settled, as the singleton path did before
        // the two-unit picker was added.
        guard pending?.id == controlOnlyPending?.id else { return true }
        guard let info = reply else {
            noteControlPresence(present: true, token: nil)
            // No reply: the helper may have gone. Probe on a new connection next time.
            if controlOnly == nil { controlOnlyProbe = nil }
            return missedControlOnlyProbe()
        }
        guard generation == session.generation(in: self),
              device === previous, admitConnectionWork(), !Task.isCancelled else {
            // The transport binds to the first token it sees; do not reuse it for a later unit.
            if controlOnly == nil, info.token != 0 { controlOnlyProbe = nil }
            return false
        }
        if controlOnlyPairEnabled, pending == nil {
            guard peerEpoch == transport.helperEpoch else { return missedControlOnlyProbe() }
            if let pair = controlOnlyPair, !pair.live || info.controlOnlyListingFailed {
                return missedControlOnlyProbe()
            }
            if let set = info.eligiblePair, set != controlOnlyPairRefusedSet || controlOnlyNow() >= controlOnlyPairRetryAt,
               let discovery = transport as? any ControlOnlyPairDiscovery {
                controlOnlyProbe = nil
                controlOnlyWaiting = nil
                // A pre-existing singleton must keep its own peer if it survives.
                let owner = controlOnlyPair == nil && controlOnly != nil
                    ? controlOnlyTransport() as? any ControlOnlyPairDiscovery : discovery
                guard let owner else { return false }
                let reconcileEpoch = controlOnlyDiscoveryEpoch
                let reconcileWake = wakeValidationGeneration
                if await reconcileControlOnlyPair(info, set: set, discovery: owner) {
                    guard reconcileEpoch == controlOnlyDiscoveryEpoch,
                          reconcileWake == wakeValidationGeneration, !Task.isCancelled else { return false }
                    return true
                }
                // Retry only after an actual refusal. A card owning the
                // display must not send us back through pair discovery.
                guard controlOnlyPairRefusedSet == set, controlOnlyNow() < controlOnlyPairRetryAt else { return false }
                guard reconcileEpoch == controlOnlyDiscoveryEpoch,
                      reconcileWake == wakeValidationGeneration, !Task.isCancelled else { return false }
                return await connectControlOnlyIfPresent()
            }
            if controlOnlyPair != nil {
                if collapseControlOnlyPair(info) { return true }
                disconnectControlOnlyPair()
                // A discovery peer can have latched the previous top-level token.
                // Start legacy discovery on an unbound peer.
                return await connectControlOnlyIfPresent()
            }
        }
        if controlOnly != nil, controlOnlyWaiting != nil { controlOnlyWaiting = nil }
        noteControlPresence(present: true, token: info.token)
        guard info.version >= ControlOnlyConnection.minimumHelperVersion else {
            // Keep the probe peer. A helper upgrade can answer the next poll.
            endControlOnlyWaiting()
            return false
        }
        if info.controlOnlyAudioPresent, pending == nil, controlOnly == nil, info.token != 0 {
            // Refuse only a new fallback bind. A live pair has already been
            // collapsed or disconnected above, while a lone control-only unit
            // keeps the 1.0.9 attachment until its own poll changes it. This
            // peer is bound to a token that is about to end: start afresh.
            controlOnlyProbe = nil
            return false
        }
        var fallback: String?
        if let pending {
            if info.controlOnlyListingFailed {
                // The list in this reply is a cached snapshot. It cannot
                // confirm or reject a pick, so leave the accepted request
                // pending until a fresh enumeration arrives.
                return true
            }
            let units = info.controlOnlyUnits
            guard !units.isEmpty else {
                endControlOnlyWaiting()
                controlOnlyUnits = []
                controlOnlyPending = nil
                return false
            }
            if info.token == 0 && units.count < 2 {
                endControlOnlyWaiting()
                controlOnlyUnits = []
                controlOnlyEndedSelectionLocations = pending.numberedLocations
                controlOnlyPending = nil
                return false
            }
            let wanted = units.first { item in
                pending.unit.locationID != 0 ? item.locationID == pending.unit.locationID :
                    item.registryID == pending.unit.registryID
            }
            let current = info.controlOnlyCurrentRegistryID ?? units.first(where: { $0.isCurrent })?.registryID
            let openedChoice = current != nil && current == wanted?.registryID
            let stillSelected = wanted != nil && info.controlOnlySelectedRegistryID == wanted?.registryID
            if info.token == 0, pending.receipt == .refused || (pending.receipt == .noReply && !stillSelected) {
                // A retired gate cannot become editable again. Return to the
                // unbound picker even when the pick began on a live unit.
                if controlOnly != nil {
                    device = nil
                    markHardwareDisconnected()
                    transportPresent = false
                }
                controlOnlyPending = nil
                controlOnlyUnits = units
                let waiting = WaitingForControlOnlyUnit(since: controlOnlyNow(),
                    selected: info.controlOnlySelectedRegistryID, shown: true, refused: true)
                controlOnlyWaiting = waiting
                statusMessage = waiting.message
                return true
            }
            if info.token == 0 || (!openedChoice && stillSelected && pending.receipt != .refused) {
                controlOnlyUnits = units
                if controlOnly == nil { controlOnlyWaiting?.selected = info.controlOnlySelectedRegistryID }
                if let wanted, wanted.registryID != pending.unit.registryID { controlOnlyPending?.unit = wanted }
                if controlOnlyNow() - pending.started >= 10 {
                    statusMessage = "Symphony \(pending.number) is not answering yet. You can pick the other one."
                }
                return true
            }
            if !openedChoice {
                let open = units.first { $0.registryID == current }
                let index = open.flatMap { actual in
                    pending.numberedLocations.firstIndex { $0 != 0 && $0 == actual.locationID }
                }
                fallback = index.map { "Symphony \($0 + 1) is open." } ?? "The other Symphony is open."
            }
        }
        if pending == nil, info.token == 0 {
            let units = info.controlOnlyUnits
            guard units.count >= 2 else {
                endControlOnlyWaiting()
                return false
            }
            controlOnlyUnits = units
            var waiting = controlOnlyWaiting ?? WaitingForControlOnlyUnit(since: controlOnlyNow())
            waiting.selected = info.controlOnlySelectedRegistryID
            // An ordinary connection must not flash the picker.
            waiting.shown = waiting.refused || controlOnlyNow() - waiting.since >= 3
            if waiting != controlOnlyWaiting { controlOnlyWaiting = waiting }
            if waiting.shown { statusMessage = waiting.message }
            return false
        }
        if controlOnlyWaiting != nil { controlOnlyWaiting = nil }
        if pending == nil, let unit = session.connection(in: self), session.isActive(in: self),
           session.report?.token == info.token, session.connection(in: self)?.identifier.productID == info.controlOnlyProductID,
           session.connection(in: self)?.identifier.mode == info.controlOnlyMode {
            updateControlOnlyReport(info, unit: unit, session: session)
            if !session.busy, session.levelGesture == nil {
                if controlOnlyNow() >= session.retryAt {
                    await refreshControlOnlySettings(unit, session: session)
                    guard current() else { return false }
                }
                else if controlOnlyNow() >= session.panelPollAt, usbMeterWindowVisible() {
                    await refreshControlOnlyFrontPanel(unit, session: session)
                    guard current() else { return false }
                }
            }
            return true
        }
        // A Mach transport binds once to an enumeration. Replacing it also
        // prevents an edit queued for the old unit reaching its successor.
        let reuseProbe = controlOnly == nil || pending != nil
        let fresh = reuseProbe ? transport : controlOnlyTransport()
        let report = reuseProbe ? info : await fresh.helperVersionInfo()
        guard current() else { return false }
        guard pending?.id == controlOnlyPending?.id else { return true }
        guard let report, report.token == info.token, generation == session.generation(in: self), device === previous,
              admitConnectionWork(), !Task.isCancelled,
              let connection = ControlOnlyConnection(info: report, transport: fresh) else {
            if controlOnly == nil, info.token != 0 { controlOnlyProbe = nil }
            return false
        }
        controlOnlyProbe = nil   // now bound to this unit
        if let bridge = device as? ThunderboltDeviceConnection, let id = activeAudioDeviceID {
            startThunderboltWatch(identifier: bridge.identifier, audioDeviceID: id)
        }
        device?.hardwareWriteGate?.retire()
        stopMeterPolling()
        stopASPVolumeSync()
        bindControlOnly(connection, report: report, session: session)
        if let fallback { statusMessage = fallback }
        else if let locations = controlOnlyEndedSelectionLocations {
            let open = report.controlOnlyCurrentRegistryID.flatMap { id in
                report.controlOnlyUnits.first { $0.registryID == id }
            }
            if let open, let number = locations.firstIndex(where: { $0 != 0 && $0 == open.locationID }) {
                statusMessage = "Symphony \(number + 1) is open."
            } else {
                statusMessage = "The other Symphony is open."
            }
        }
        controlOnlyEndedSelectionLocations = nil
        if let pending {
            noteUSBEvent("Symphony choice: " + (fallback ?? "connected to Symphony \(pending.number)")
                         + String(format: " after %.1f s", controlOnlyNow() - pending.started))
        }
        await refreshControlOnlySettings(connection, session: session)
        guard current() else { return false }
        if pending != nil && info.controlOnlyUnits.count < 2 { controlOnlyUnits = [] }
        return session.connection(in: self) === connection
    }

    func bindControlOnly(_ connection: ControlOnlyConnection, report: XPCHelperVersionReply, session: ControlOnlySession) {
        let prior = session.connection(in: self)
        let newAttachment = prior !== connection || session.attachmentToken != report.token
        if newAttachment { session.recordOpened(connection, now: controlOnlyNow()) }
        if firstControlConnect == nil { firstControlConnect = ProcessInfo.processInfo.systemUptime - launchUptime }
        if controlOnlyPair == nil { noteControlPresence(present: true, token: report.token) }
        device = connection
        session.rows = []
        session.busy = false
        session.clock = nil
        session.cards = (nil, nil)
        session.retryDelay = 0
        session.retryAt = .infinity
        controlOnlyPending = nil
        deviceInfoSnapshot = nil
        activeAudioDeviceID = nil
        if controlOnlyPair == nil {
            session.metersUnavailable = false
            session.meterPoll = connection.supportsMeters ? ControlOnlyMeterPoll(attachedAt: controlOnlyNow()) : nil
            inputMeterLevels = []
            outputMeterLevels = []
            digitalInputMeterLevels = []
            digitalOutputMeterLevels = []
            clearDisplayedMeterHolds()
        }
        if session.attachmentToken != report.token {
            session.attachmentToken = report.token
            session.connectBanks = nil
            session.latestBanks = nil
            session.unidentifiedBankEdits.removeAll()
            session.ambiguousMeterIdentities.removeAll()
            session.connectRoutes.removeAll()
            session.appliedRoutes.removeAll()
            session.routingHeadphones.removeAll()
            session.failedEdits.removeAll()
        }
        updateControlOnlyReport(report, unit: connection, session: session)
        transportType = .usb
        transportPresent = true
        connectionMode = controlOnlySimulation == nil ? .hardware : .simulated
        isHardwareInitialized = true
        statusMessage = controlOnlySimulation == nil ? "Connected via USB" : "Simulated"
    }

    @MainActor
    func startControlOnlyMonitoring() {
        guard controlOnlyMonitor == nil, cardSimulation == nil else { return }
        controlOnlyMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollControlOnlyPresence()
                self.updateControlOnlyHealth()
                let session = self.controlOnlySession
                let remaining = self.controlOnlyPair == nil ? session.retryAt - self.controlOnlyNow() : 2
                let delay = session.isActive(in: self) && remaining > 0 ? min(2, remaining) : 2
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    @MainActor
    func updateControlOnlyHealth() {
        let now = controlOnlyNow()
        let sessions = [controlOnlySession, secondControlOnlySession].compactMap { $0 }
        for session in sessions {
            let suppressed = hardwareWritesSuspended || isReconnecting || controlOnlyPending != nil
                || !usbMeterWindowVisible() || !session.isActive(in: self)
                || session.connection(in: self)?.isConnected != true
            switch session.updateNotAnswering(now: now, suppressed: suppressed) {
            case .none: break
            case .entered:
                let snapshot = session.requestHealth?.snapshot(now: now)
                let first = snapshot?.firstFailureOpcode.map { String(format: "0x%02X", $0) } ?? "unknown"
                let inflight = snapshot?.inFlightOpcodes.map { String(format: "0x%02X", $0) }.joined(separator: ",") ?? "none"
                let last = snapshot?.lastSentOpcode.map { String(format: "0x%02X", $0) } ?? "none"
                noteUSBEvent(controlPrefix(session) + "Not answering entered: first failed opcode \(first), seconds since connect \(String(format: "%.1f", snapshot?.firstFailureAfterConnect ?? 0)), in flight \(inflight), last sent \(last)")
            case .left:
                noteUSBEvent(controlPrefix(session) + "Not answering cleared on success")
            }
        }
    }

    @MainActor
    func pollControlOnlyPresence() async {
        if let check = controlOnlyPresenceCheck {
            await check.value
            return
        }
        guard cardSimulation == nil, !isReconnecting, !hardwareWritesSuspended, !Task.isCancelled,
              !launchDiscoveryPending, connectionMode == .disconnected || isControlOnlyUnit else { return }
        // Preserve the existing PCI priority while HAL enumerates its devices.
        guard !launchDiscoveryInProgress || !launchPCIIsPresent() else { return }
        let check = Task { @MainActor in await checkControlOnlyPresence() }
        controlOnlyPresenceCheck = check
        defer { controlOnlyPresenceCheck = nil }
        await check.value
    }

    @MainActor
    private func checkControlOnlyPresence() async {
        let previous = controlOnly
        let epoch = controlOnlyDiscoveryEpoch
        let wake = wakeValidationGeneration
        let pair = controlOnlyPair
        let pendingID = controlOnlyPending?.id
        let generation = controlOnlySession.generation(in: self)
        if await connectControlOnlyIfPresent() { return }
        guard epoch == controlOnlyDiscoveryEpoch, controlOnlyPair === pair,
              controlOnlyPending == nil || controlOnlyPending?.id == pendingID, // no newer pick
              pair == nil || (wake == wakeValidationGeneration && !Task.isCancelled
                  && controlOnlySession.generation(in: self) == generation) else { return }
        if let previous, device === previous, isControlOnlyUnit, !isReconnecting, !Task.isCancelled, !hardwareWritesSuspended {
            // The old attachment is retired on a zero-token restart, but keep
            // the fresh two-unit discovery so the picker can appear once the
            // three-second ordinary-attach delay has elapsed.
            let startupUnits = controlOnlyPending == nil && controlOnlyUnits.count >= 2
                ? controlOnlyUnits : []
            if startupUnits.isEmpty, let pending = controlOnlyPending,
               controlOnlyUnits.count < 2 {
                controlOnlyEndedSelectionLocations = pending.numberedLocations
            }
            previous.hardwareWriteGate?.retire()
            controlOnlySession.recordLost(now: controlOnlyNow())
            device = nil
            markHardwareDisconnected()
            transportPresent = false
            if !startupUnits.isEmpty { controlOnlyUnits = startupUnits }
        }
    }

    /// Connect to the preferred device the launch discovery found: the code that
    /// was the second half of init, unchanged. Returns whether a Symphony was found.
    @MainActor
    func connectAtLaunch(_ discovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO]) -> Bool {
        if let pref = Self.preferredDevice(in: discovered) {
            // A Core Audio unit winning discovery ends a no-token control-only
            // probe. Do not leave its stale picker or list over USB Audio or
            // ThunderBridge pages.
            clearControlOnlyDiscoveryState()
            // A control-only poll can finish while Core Audio is still
            // enumerating. Retire its gate before the discovered audio device
            // replaces it, so queued writes cannot reach the old attachment.
            if device is ControlOnlyConnection {
                device?.hardwareWriteGate?.retire()
            }
            let best = pref.device
            let audioDeviceID = best.audioDeviceID
            let identifier = best.identifier
            print("[Maestro] AppState.init: Found \(best.name) via \(best.transportType.displayName) (AudioDeviceID: \(audioDeviceID), PID: 0x\(String(identifier.productID, radix: 16)))")

            if best.transportType == .thunderbolt {
                // ── Thunderbolt path: standard CoreAudio properties → AudioDriverKit dext
                let tbDevice = pref.tbConnection ?? ThunderboltDeviceConnection(identifier: identifier, audioDeviceID: audioDeviceID,
                        settingsStore: DeviceSettingsStore())
                self.device = tbDevice
                self.connectionMode = .hardware
                self.transportType = .thunderbolt
                self.transportPresent = true
                self.statusMessage = "Connected via \(self.connectionShortName)"
                self.isHardwareInitialized = true
                self.activeAudioDeviceID = audioDeviceID
                // Store TB device ID for volume sync — media keys change this device directly
                self.aspDeviceID = audioDeviceID
                print("[Maestro] AppState.init: Connected to hardware via ThunderBridge (Thunderbolt)")
                let attachProbe = pref.tbVerdict ?? tbDevice.probeEndpoint()
                if case .live(let health) = attachProbe {
                    print("[Maestro] TB timing health: rate=\(health.sampleRate) frame=\(health.frameReadback)/\(health.expectedFrame) latency=\(health.inputLatency)/\(health.outputLatency) safety=\(health.inputSafety)/\(health.outputSafety) int=0x\(String(health.intStatus, radix: 16)) xlink=0x\(String(health.xlinkStatus, radix: 16))")
                } else {
                    print("[Maestro] TB endpoint not live at attach: \(attachProbe.label)")
                    Self.tbLog.notice("attach: endpoint \(attachProbe.label, privacy: .public) — presenting Symphony disconnected")
                    // Core Audio can retain the PCI audio object after the
                    // downstream Symphony powers off. Do not start metering or
                    // issue board/routing reads until the dext proves the FPGA
                    // endpoint is live. Keep the transport visible and let the
                    // health loop promote this connection when power returns.
                    self.connectionMode = .disconnected
                    self.statusMessage = "Symphony disconnected"
                    self.isHardwareInitialized = false
                    self.thunderboltHardwareResponsive = false
                    self.viewReloadToken = UUID()
                    return true
                }
            } else {
                // ── USB path: XPC proxy → USB vendor EP0 commands
                let xpcDevice = makeUSBConnection?(identifier) ?? XPCDeviceConnection(identifier: identifier,
                        settingsStore: DeviceSettingsStore())
                self.device = xpcDevice
                self.connectionMode = .hardware
                self.transportType = .usb
                self.transportPresent = true
                self.statusMessage = "Connected via USB"
                self.isHardwareInitialized = true
                self.activeAudioDeviceID = audioDeviceID
                print("[Maestro] AppState.init: Connected to hardware via XPC proxy (USB)")

                // Mixer restoration follows identity resolution.
            }

            // The Core Audio IOProc is an input tap, so starting it makes macOS treat
            // Maestro as a microphone client (permission prompt, orange indicator).
            // Both transports draw their meters from hardware (FPGA meter DMA on
            // ThunderBridge, TDM 0x30 on USB), so the tap is off unless a user opts in.
            let meterCA = CoreAudioDeviceConnection(identifier: identifier, audioDeviceID: audioDeviceID)
            if Self.softwareMeteringOptedIn && !headlessRestore {
                meterCA.startSoftwareMetering()
                print("[Maestro] AppState.init: Software metering started (\(best.transportType.displayName))")
            }
            self.meterDevice = meterCA

            // Sync volume/mute UI with the ASP device (media keys → app knob).
            startASPVolumeSync()
            return true
        }
        return false
    }

    /// Status-bar text for a session on the in-memory device. Under card
    /// simulation it names the forced cards so a screenshot cannot be mistaken
    /// for a real unit — or for a failure to connect.
    static func simulatedStatusMessage(configuration: CardConfiguration?) -> String {
        guard let configuration else { return "No device connected" }
        return "Simulating \(configuration.slot1.productName) + \(configuration.slot2.productName) — no hardware"
    }

    /// Read I/O card types from hardware via USB 0xA1 (async, fire-and-forget).
    /// Retries the secondary board read with delays — some firmware revisions need
    /// time between sequential EP0 vendor reads to different board slots.
    /// Read identity only after card/converter capabilities are known; this
    /// keeps converter chains away from the Symphony-only 0xC0 command.
    @MainActor
    private func readUnitAIdentityAfterCapabilities() async {
        guard let captured = device else { return }
        guard cardLayout.converter == nil, cardLayout.converterLayout == nil,
              (captured is XPCDeviceConnection || SymphonyIdentityReader.isSupported(layout: cardLayout, unit: .a)) else {
            invalidateUnitAIdentity()
            unitAIdentityState = .failed
            viewReloadToken = UUID()
            return
        }
        await resolveUnitIdentity(for: .a, connection: captured) {
            if let tb = captured as? ThunderboltDeviceConnection { return await tb.readHardwareUniqueID() }
            if let usb = captured as? XPCDeviceConnection { return await usb.readHardwareUniqueID() }
            return nil
        }
    }

    /// Converter (or non-Symphony) verdict: identity is invalidated and marked
    /// failed once, not on every discovery pass. Re-invalidating made a new unit
    /// generation each pass, rebuilding the pages keyed on it (blank window).
    nonisolated static func converterVerdictNeedsInvalidation(isConverter: Bool,
                                                              unitA: UnitIdentityState,
                                                              unitB: UnitIdentityState) -> Bool {
        isConverter && (unitA != .failed || unitB != .failed)
    }

    @MainActor
    func readCardTypes() async {
        guard !isControlOnlyUnit else { return }
        guard hardwareSleepState != .sleeping else { cardDiscoverySkippedDuringSleep = true; return }
        let generation = unitAGeneration
        let connection = device as AnyObject?
        // Loop: after each await another caller may have started a newer task.
        while let old = cardDiscoveryTask {
            if cardDiscoveryTaskGeneration == generation,
               cardDiscoveryTaskConnection === connection {
                await old.value
                return
            }
            old.cancel()
            await old.value
            cardDiscoveryTask = nil
            cardDiscoveryTaskGeneration = nil
            cardDiscoveryTaskConnection = nil
        }
        let task = Task {
            guard self.unitAGeneration == generation, !Task.isCancelled else { return }
            await self.discoverCardsAndIdentity()
        }
        cardDiscoveryTask = task
        cardDiscoveryTaskGeneration = generation
        cardDiscoveryTaskConnection = connection
        await task.value
        startMicPreDAWSync()
        if cardDiscoveryTaskGeneration == generation {
            cardDiscoveryTask = nil
            cardDiscoveryTaskGeneration = nil
            cardDiscoveryTaskConnection = nil
        }
    }

    @MainActor
    private func discoverCardsAndIdentity() async {
        guard let device = self.device else { return }
        var generation = unitAGeneration
        /// Apply a finding of this discovery that may invalidate identity,
        /// then continue under the new generation instead of cancelling.
        func ownChange(_ change: () -> Void) {
            discoveryOwnsInvalidation = true
            change()
            discoveryOwnsInvalidation = false
            generation = unitAGeneration
        }
        // What the driver found on the cable, if it is not a Symphony I/O.
        let probeWord: UInt32
        if let tb = device as? ThunderboltDeviceConnection {
            probeWord = await Task.detached(priority: .utility) { tb.linkState()?.unitProbe ?? 0 }.value
            guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
        } else { probeWord = 0 }
        connectedUnitProbeWord = probeWord
        ownChange { connectedUnit = ConnectedUnit(probeWord: probeWord) }
        // The converter report (dext 131+): the stored Device Types and clock
        // go to the driver first, then both ports are read. Port-1 converters
        // reported there count as identified even without a probe word, so the
        // guards that keep Symphony I/O commands away from them still hold.
        loggedConverterNotices = []
        if let tb = device as? ThunderboltDeviceConnection {
            await sendConverterConfig(to: tb, publish: false)
            guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
            let state = await Task.detached(priority: .utility) { tb.converterState() }.value
            guard self.device === device, !Task.isCancelled else { return }
            let system = Self.converterSystem(state: state, probeWord: probeWord)
            ownChange {
                if system != converterSystem { converterSystem = system }
                connectedUnit = system?.connectedUnit ?? connectedUnit
            }
        } else { ownChange { refreshConverterSystem() } }
        // Only when the verdict changes. Re-running this on every pass made a new
        // unit generation each time, which rebuilt the pages keyed on it on every
        // health-loop recovery (blank window seen by Daniel, 2026-11-19).
        if Self.converterVerdictNeedsInvalidation(isConverter: connectedUnit != nil || converterSystem != nil,
                                                  unitA: unitAIdentityState, unitB: unitBIdentityState) {
            ownChange {
                invalidateUnitAIdentity()
                invalidateUnitBIdentity()
                unitAIdentityState = .failed
                unitBIdentityState = .failed
            }
        }
        // Needed before the input routing is laid out (thunderboltCaptureSlot1),
        // so it is awaited here; read off the main thread like every other
        // user-client call that can wait on the driver.
        if let tb = device as? ThunderboltDeviceConnection {
            let build = await Task.detached(priority: .utility) { tb.servingDriverBuild() }.value
            guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
            // A new connection reads the order afresh, and that is cleared
            // before the build is set (its change handling compares against
            // the order). The same connection found again keeps what it read.
            if thunderboltAppliedChannelOrderConnection !== tb {
                thunderboltAppliedChannelOrder = nil
                thunderboltAppliedChannelOrderConnection = tb
                servingDextBuild = build
            } else {
                noteServingDextBuild(build, from: tb)
            }
            // Which order the driver programmed the tables in, before anything
            // reads the saved routing (and the one-time reset that may follow).
            await refreshThunderboltChannelOrder(tb)
            guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
        } else {
            servingDextBuild = nil
            thunderboltAppliedChannelOrder = nil
            thunderboltAppliedChannelOrderConnection = nil
        }
        if let connectedUnit {
            print("[Maestro] Connected unit is not a Symphony I/O: \(connectedUnit.displayName)")
        }
        // Each slot's hardware version, which tells an 8x8 AES/OPT combo from
        // an AES-only or optical-only 8x8. One read per slot, as the original.
        for slot in 0..<2 {
            let major: UInt8?
            if let usb = device as? XPCDeviceConnection {
                major = await usb.readBoardHardwareMajor(slot: slot)
            } else if let thunderbolt = device as? ThunderboltDeviceConnection, connectedUnit == nil {
                major = await thunderbolt.readBoardHardwareMajor(slot: slot)
            } else {
                major = nil
            }
            guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
            if slot == 0 { primaryBoardHardwareMajor = major } else { secondaryBoardHardwareMajor = major }
        }
        refreshSecondPortState()
        if let secondPortState {
            print("[Maestro] Two-port driver: \(secondPortState.rawText)")
        }
        startPortSelectionObservation()
        // ThunderBridge's dext returns a validity bit alongside each raw
        // OptionBoardType value, so a valid raw zero means the slot was
        // measured empty. USB's proxy cannot make that distinction and keeps
        // the conservative unknown behavior below.
        let thunderboltReadDistinguishesEmptySlot = device is ThunderboltDeviceConnection
        let primaryRaw = try? await device.getProperty(PropertyAddress(selector: .primaryBoardType))
        guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
        if let raw = primaryRaw?.asUInt32,
           raw <= UInt32(UInt8.max),
           let card = IOCardType(rawValue: UInt8(raw)) {
            guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
            self.primaryBoardType = card
            // A live read of 0 means "nothing reported", not "measured empty".
            // The secondary path already refuses to record .none for exactly this
            // reason; the primary lacked the check. Marking a spurious 0 as
            // .detected would unlock Reset Routing, whose plan text promises
            // nothing is written to an empty slot while it actually writes 16
            // silence routes -- on this unit that silences Line 1-8 AND ADAT 1-8.
            self.primaryBoardSource = (card == .none && !thunderboltReadDistinguishesEmptySlot)
                ? .unknown : .detected
            print("[Maestro] Primary board: \(card.digitalLabel) (raw=\(raw))")
            if self.primaryBoardSource == .detected {
                noteBoardRead(slot: 0, card: card, connection: device, generation: generation)
            } else {
                await noteUSBEmptySlotIfAnswered(slot: 0, connection: device, generation: generation)
            }
        }

        guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
        // Secondary board: retry up to 3 times with increasing delays.
        // The XMOS USB controller may need time between sequential slot reads.
        for attempt in 1...3 {
            if attempt > 1 {
                do { try await Task.sleep(for: .milliseconds(100 * attempt)) } catch { return }
                guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
            }
            let secondaryRaw = try? await device.getProperty(PropertyAddress(selector: .secondaryBoardType))
            guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
            if let raw = secondaryRaw?.asUInt32,
               raw <= UInt32(UInt8.max),
               let card = IOCardType(rawValue: UInt8(raw)),
               (card != .none || thunderboltReadDistinguishesEmptySlot) {
                guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
                self.secondaryBoardType = card
                self.secondaryBoardSource = .detected
                noteBoardRead(slot: 1, card: card, connection: device, generation: generation)
                print("[Maestro] Secondary board: \(card.digitalLabel) (raw=\(raw)) [attempt \(attempt)]")
                saveBoardTypeCache()
                await readUnitAIdentityAfterCapabilities()
                return
            }
        }
        guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
        print("[Maestro] Secondary board: not detected after 3 attempts (hardware may have 1 board or slot 1 empty)")
        await noteUSBEmptySlotIfAnswered(slot: 1, connection: device, generation: generation)
        guard self.device === device, unitAGeneration == generation, !Task.isCancelled else { return }
        // Still save whatever we got (primary may have succeeded)
        saveBoardTypeCache()
        await readUnitAIdentityAfterCapabilities()
    }

    /// A ThunderBridge link recovery in place (no disconnect, so no connect
    /// replay): the driver has put its board-order capture table back on the
    /// unit. Everything the Mac owns goes back in the connect order.
    @MainActor
    func restoreAfterLinkRecovery(_ tb: ThunderboltDeviceConnection, healthPass: Bool = false) async {
        // D5 never runs across an in-place recovery.
        cancelCardMixerRestore()
        converterMixerRestoreActivation = nil
        // The recovery itself put the driver's table on
        // the unit, whether or not the replay below can
        // run (cards unread, identity unknown): until a
        // replay lands, strips and meters are numbered
        // from the driver's table, not the saved one.
        thunderboltInputRoutingWritten = false
        invalidateThunderboltInputMeterMap()
        // The strips have just been renumbered: the
        // mixers are owed a complete write whether or
        // not the input replay below succeeds.
        tb.cardMixers.noteOwed()
        // The driver lays its capture table out from the
        // cards it read during the recovery (a Symphony off
        // at Start, or a card swapped while off): read them
        // too, so the grid and the replay use the same table.
        retryFailedIdentityOnRecovery()
        await readCardTypes()
        // The whole ordered sequence, not the input
        // routing alone: the output table, the card
        // mixers, the routes they feed, then the input
        // routing.
        invalidateCardOutputTable(tb)
        // The device settings again, as Apogee's daemon did when a unit
        // came back. They include A4: the unit may have come back at its own
        // start-up levels, so the quieter of those and the saved ones, before
        // the routing and mixer restore below, which takes seconds. A saved
        // Line mode waits for that restore, as at connect.
        var lineDeferred = false
        if device === tb { lineDeferred = await reapplyDeviceSettingsAfterRecovery(tb, deferLine: true) }
        if recallInFlight {
            replayDeferral.request()
        } else if usesTwoUnitReplay {
            twoUnitReplayNeeded = true
        } else {
            await syncInputRoutingToHardware(restoreFollows: true)
            await syncOutputRoutingToHardware(serviceMixedRouting: !healthPass)
        }
        if lineDeferred { await writeDeferredLineMode() }
    }

    /// Sync persisted output routing to hardware on connect/reconnect.
    /// Reads cached dual routing state and writes each (row, col) pair to USB.
    /// Called after readCardTypes() so board types are available for byte mapping.
    @MainActor
    func syncOutputRoutingToHardware(serviceMixedRouting: Bool = true) async {
        guard !hardwareWritesSuspended else { return }
        if usesTwoUnitReplay { twoUnitReplayNeeded = true; return }
        guard let device = self.device else { return }
        // Converters: their own routes, kept per chain, never the Symphony
        // I/O table below (same product ID) and never behind the card
        // detection guard (a converter has no option cards).
        if converterRoutingSurface {
            // The Symphony I/O output table (and the rule that waits for a
            // card mixer to be written) does not apply to converters.
            (device as? ThunderboltDeviceConnection)?.cardMixers.isBypassed = true
            // Nothing is replayed while a unit is not identified (no layout).
            // From the default placement first, so no route the driver kept
            // from before stays on the card.
            await replayConverterRouting(resetFirst: true)
            return
        }
        if mixedPort2ConverterRouting, let tb = device as? ThunderboltDeviceConnection {
            tb.cardMixers.isBypassed = false
            await preflightMixedConverterRouting(tb)
            if cardOutputTableReplayNeeded || tb.cardMixers.needsRestore {
                await restoreThunderboltOutputTable(tb)
            }
            if serviceMixedRouting { await serviceConverterRoutingRestore(tb) }
            return
        }
        // ThunderBridge: the restore checks the unit's identity itself, so
        // that an unidentified unit is retried and said in the status bar.
        guard device is ThunderboltDeviceConnection || connectionMode != .hardware || unitAIdentity != nil else {
            return
        }
        // The cache is keyed by product ID, so ThunderBridge (0x12) and the USB
        // modes keep separate tables. On ThunderBridge the dext replays its
        // default routing on every Start and in-place recovery, so without this
        // replay the user's routes silently revert after each power cycle or
        // replug. Replaying a cached table can target stale board destinations
        // after a card change, so on ThunderBridge require this session's card
        // types to have been detected (the same provenance rule Reset Routing
        // applies) before writing anything.
        if let tb = device as? ThunderboltDeviceConnection, transportType == .thunderbolt {
            // The ordered restore: the table, the card mixers it routes, then
            // the routes they feed (`restoreThunderboltOutputTable`).
            tb.cardMixers.isBypassed = false
            // Nothing owed for the driver state now serving: the restore has
            // already put every route and both mixers on the card. A second
            // one would rewrite them all and show "Restoring" again.
            guard cardOutputTableReplayNeeded || tb.cardMixers.needsRestore else { return }
            await restoreThunderboltOutputTable(tb)
            return
        }
        await syncUSBOutputRouting(device)
    }

    /// USB: the saved Output Routing rows over the helper's direct default
    /// table (it programs that every time it configures the unit). Returns
    /// whether every saved route is on the unit.
    ///
    /// A route fed by a mixer the restore has not written is not skipped: an
    /// earlier session's route may still be on the unit, so its destination
    /// is disabled (the "no source" byte the grid writes when a route is
    /// removed) and the route stays owed until the mixer is written.
    ///
    /// `mixerFedOnly`: the last step of the USB restore. Its first step
    /// (`usbPointRoutesAwayFromMixers`) has already written the direct routes.
    @MainActor
    @discardableResult
    func syncUSBOutputRouting(_ device: any DeviceConnection, mixerFedOnly: Bool = false,
                              recordingTo recorder: XPCDeviceConnection? = nil) async -> Bool {
        let id = device.identifier
        let cache = peripheralRoutingCache(direction: "output")
        let routes = cache.loadMulti() ?? [:]
        guard !routes.isEmpty else {
            if recorder == nil {
                print("[Maestro] syncOutputRouting: no saved routes, the direct default stands")
                syncUSBHelperSoftwareReturn()
            }
            return true
        }
        let board1 = self.primaryBoardType
        let board2 = self.secondaryBoardType
        let swPairs = (id.mode.channelCount) / 2
        var written = 0, failed = 0, withheld = 0
        for (row, cols) in routes.sorted(by: { $0.key < $1.key }) {
            for col in cols.sorted() {
                guard self.device === device, !hardwareWritesSuspended else { return false }
                guard let destByte = IOCardType.columnToRoutingByte(
                    col: col, isInput: false, board1: board1, board2: board2
                ) else { continue }
                let srcLeft: UInt8
                if let pair = TwoUnitOutputRouting.playbackPair(
                    unitARow: row, unitAPairs: swPairs, unitBActive: unitBOnCard) {
                    srcLeft = SymphonyIORoutingAddress.hostPlaybackBase(for: transportType ?? .usb) + UInt8(pair * 2)
                } else if row == swPairs {
                    srcLeft = SymphonyIORoutingAddress.mixer0Base
                } else if row == swPairs + 1 {
                    srcLeft = SymphonyIORoutingAddress.mixer1Base
                } else { continue }
                if mixerFedOnly, CardOutputTableOrder.mixer(ofSource: srcLeft) == nil { continue }
                do {
                    // A mixer is routed only once its strips are on the unit
                    // (`restoreUSBUnit`); `writeOutputRoute` disables the
                    // destination until then and reports it deferred.
                    if try await writeOutputRoutePair(destLeft: destByte, srcLeft: srcLeft, device: device,
                                                      restoring: true, recordingTo: recorder) == .deferred {
                        withheld += 1
                    } else {
                        written += 1
                    }
                } catch {
                    failed += 1
                    print("[Maestro] syncOutputRouting: output \(destByte) ← source \(srcLeft) failed: \(error)")
                }
            }
        }
        if recorder == nil {
            print("[Maestro] syncOutputRouting: wrote \(written) saved routes to hardware"
                + (failed == 0 ? "" : ", \(failed) failed")
                + (withheld == 0 ? "" : ", \(withheld) mixer route(s) owed and their outputs disabled: that mixer's strips are not on the unit yet"))
            syncUSBHelperSoftwareReturn()
        }
        return failed == 0 && withheld == 0
    }

    /// Whether the USB restore has written this mixer in full on this
    /// connection since the unit last came back (`usbMixersWritten`).
    @MainActor
    func usbMixerIsWritten(_ mixer: Int) -> Bool {
        guard let usb = device as? XPCDeviceConnection,
              let record = usbMixersWritten, record.generation == unitAGeneration,
              record.helperEpoch == usb.helperEpoch,
              record.mixers.indices.contains(mixer) else { return false }
        return record.mixers[mixer]
    }

    /// Put the input routing choices saved on this Mac back on a ThunderBridge
    /// unit. The driver programs its board-order capture table every time it
    /// starts, and the Input Routing grid lays saved choices over that same
    /// table, so without this the grid showed choices the unit no longer had.
    /// Only rows the user picked are written; the rest stay at the driver's
    /// table. Card types must have been read this session (Reset Routing's
    /// provenance rule), since a column means a different routing byte on
    /// other cards. Then the unit's 32 capture routes are read back and logged
    /// once, as evidence of what it really carries.
    ///
    /// `restoreFollows`: connect and link recovery, where the output sync
    /// runs next; the mixers are only marked owed for it (see
    /// `thunderboltCaptureTableDidChange`).
    @MainActor
    func syncInputRoutingToHardware(restoreFollows: Bool = false) async {
        guard !hardwareWritesSuspended, connectionMode != .hardware || unitAIdentity != nil else { return }
        if usesTwoUnitReplay { twoUnitReplayNeeded = true; return }
        guard transportType == .thunderbolt, let tb = device as? ThunderboltDeviceConnection else { return await syncUSBInputRoutingToHardware() }
        // Symphony I/O routing. Nothing is sent to a converter unprompted, the
        // read-back included (see syncDeviceSettingsToHardware).
        guard connectedUnit == nil else {
            print("[Maestro] syncInputRouting: skipped — connected unit is not a Symphony I/O")
            return
        }
        // The driver's recovery count this replay is made against. A recovery
        // that completes after this read programs the driver's table over
        // these writes; the health loop then sees the count differ from this
        // one and replays again. Without it a recovery between this replay
        // and the loop's next probe went unnoticed.
        let recoveryCountAtStart = await Task.detached(priority: .utility) {
            tb.linkState()?.recoveryCount
        }.value
        defer { if let recoveryCountAtStart { thunderboltSeenRecoveryCount = recoveryCountAtStart } }
        if let reason = RoutingResetGuard.refusalReason(board1: primaryBoardReading, board2: secondaryBoardReading) {
            print("[Maestro] syncInputRouting: skipped on ThunderBridge — \(reason)")
        } else if let reason = thunderboltChannelOrderUnknownReason {
            // The rows mean other inputs in the other order: nothing is sent
            // until the driver says which one it programmed.
            print("[Maestro] syncInputRouting: skipped on ThunderBridge — \(reason)")
            inputRoutingReplayNeeded = true
        } else {
            let cache = peripheralRoutingCache(direction: "input")
            if ThunderboltInputRoutingMigration.run(routingKey: cache.key) {
                print("[Maestro] syncInputRouting: cleared input routing saved before 0.8.40 (made on the old grid); the driver's default stands")
            }
            // Once after the routing and mixer reset: the default table first,
            // because a driver that kept running still has the unit on the
            // routes the reset removed from this Mac.
            let resetPending = RoutingMixerReset.isPending(.thunderboltInputRouting)
            let wasWritten = thunderboltInputRoutingWritten
            let wasUncertain = thunderboltInputTableUncertain
            // The card input of every strip as the table on the unit numbers
            // them now: the mixers were written, or are owed, with these.
            let stripsBefore = thunderboltStripInputNumbers()
            thunderboltInputRoutingWritten = false
            var writes = resetPending ? thunderboltDefaultInputRoutes(unit: .a) : []
            let saved = cache.load() ?? [:]
            let savedWrites = InputRoutingReplay.writes(
                saved: saved, columns: cardLayout.inputRoutingColumns,
                pairCount: tb.identifier.mode.channelCount / 2)
            if wasUncertain, !resetPending {
                // Channels the saved table leaves alone may have been changed too.
                let covered = Set(savedWrites.map(\.destination))
                writes += thunderboltDefaultInputRoutes(unit: .a).filter { !covered.contains($0.destination) }
            }
            writes += savedWrites
            var written = 0
            var allSucceeded = true
            for write in writes {
                do {
                    try await tb.setProperty(
                        PropertyAddress(selector: .routing, scope: .input, element: UInt32(write.destination)),
                        value: .uint32(UInt32(write.source)))
                    written += 1
                } catch {
                    allSucceeded = false
                    print("[Maestro] syncInputRouting: dest \(write.destination) failed: \(error)")
                }
            }
            print("[Maestro] syncInputRouting: wrote \(written) of \(writes.count) input routes\(resetPending ? " (default table, then saved)" : " (saved)")")
            if resetPending, written == writes.count, self.device === tb {
                var cardReset = true
                if symphonyCardInputs.channelCount > 0 {
                    cardReset = await applySymphonyCardInputs([:], reset: true)
                }
                if cardReset { RoutingMixerReset.clearPending(.thunderboltInputRouting) }
            }
            // A route chosen meanwhile may have been written over: once more.
            if (cache.load() ?? [:]) != saved { allSucceeded = false; thunderboltInputTableUncertain = true }
            let landed = allSucceeded && written == writes.count
            // While the table is uncertain, most of it is still the saved one.
            thunderboltInputRoutingWritten = landed || (wasWritten && thunderboltInputTableUncertain)
            inputRoutingReplayNeeded = !landed
            if landed { thunderboltInputTableUncertain = false; thunderboltInputTableRetries = 0 }
            // The table on the unit is now the saved one, or (after a failed
            // write) not known to be: the strips' card inputs may have moved,
            // so the mixers are owed a complete write with the new numbers. At
            // connect and after a recovery the restore that follows covers
            // it; after a retry here it runs at once. Not when a replay that
            // had failed fails again (nothing changed, and the health loop
            // retries it every cycle), nor when the saved table was on the
            // unit already, was written again and every strip keeps its card
            // input. With the table not known to be the saved one before
            // (connect, recovery, a reset), the mixers are always owed.
            // The same after an uncertain table landed, whatever the numbers
            // say; while it has not, the mixers wait for it.
            let moved = !wasWritten || !thunderboltInputRoutingWritten || wasUncertain
                || thunderboltStripInputNumbers() != stripsBefore
            if landed || (wasWritten && !thunderboltInputTableUncertain), moved {
                thunderboltCaptureTableDidChange(startRestore: !restoreFollows)
            } else {
                invalidateThunderboltInputMeterMap()
            }
        }
        await replaySymphonyCardInputs()
        await tb.logInputRoutes()
    }

    /// Over USB the unit holds its capture table until it is power-cycled, and
    /// comes back at its own default after one. The saved choices are put back
    /// on connect and after a recovery, as the original did
    /// (og_source/maestrolink/Software/SymphonyIO.cpp:4692-4701: the routing
    /// controller's ApplySettingsToHardware in the USB Audio mode). Only rows
    /// the user picked are written, except once after the routing and mixer
    /// reset, when the original's default table
    /// (SymphonyIOUSBAudioRoutingController::ResetInputRouting) goes first so a
    /// unit that was never power-cycled does not keep the removed routes.
    /// Card types must have been read this session, as for Reset Routing.
    /// The default table after a front-panel reset is also written when both
    /// slots were read on this connection, one of them seen empty
    /// (`frontPanelResetCardRefusal`): the reset was applied on that reading.
    @MainActor
    func syncUSBInputRoutingToHardware(recordingTo recorder: XPCDeviceConnection? = nil) async {
        guard let usb = device as? XPCDeviceConnection, connectedUnit == nil else { return }
        let resetPending = RoutingMixerReset.isPending(.usbInputRouting)
        if let reason = RoutingResetGuard.refusalReason(board1: primaryBoardReading, board2: secondaryBoardReading),
           !resetPending || frontPanelResetCardRefusal(connection: usb, generation: unitAGeneration) != nil {
            print("[Maestro] syncInputRouting: skipped over USB — \(reason)")
            return
        }
        let channels = usb.identifier.mode.channelCount
        var writes = resetPending
            ? SymphonyIODefaultRouting.inputRoutes(
                board0: .init(analog: primaryBoardType.analogInputChannels,
                              digital: primaryBoardType.digitalInputChannels),
                board1: .init(analog: secondaryBoardType.analogInputChannels,
                              digital: secondaryBoardType.digitalInputChannels),
                usbChannelCount: channels)
            : []
        writes += InputRoutingReplay.writes(
            saved: peripheralRoutingCache(direction: "input").load() ?? [:],
            columns: cardLayout.inputRoutingColumns, pairCount: channels / 2)
        guard !writes.isEmpty else { return }
        var written = 0
        for write in writes {
            guard self.device === usb, !hardwareWritesSuspended else { return }
            if recorder == nil, written > 0 { try? await Task.sleep(for: .milliseconds(25)) }
            do {
                try await (recorder ?? usb).setProperty(
                    PropertyAddress(selector: .routing, scope: .input, element: UInt32(write.destination)),
                    value: .uint32(UInt32(write.source)))
                written += 1
            } catch {
                print("[Maestro] syncInputRouting: dest \(write.destination) failed: \(error)")
            }
        }
        print("[Maestro] syncInputRouting: \(written) of \(writes.count) input routes on the unit over USB (sent or already there)\(resetPending ? " (default table, then saved)" : " (saved)")")
        if recorder == nil, resetPending, written == writes.count { RoutingMixerReset.clearPending(.usbInputRouting) }
    }

    /// Write one mono output route to whichever routing stage the transport
    /// uses: the Symphony's `0x31` table over USB, the ThunderBridge card's
    /// output routing registers on ThunderBridge (`ThunderboltCardRouting`).
    ///
    /// A mixer is never routed to an output before that mixer is the user's:
    /// over ThunderBridge the connection decides (`setCardOutputRoute`), over
    /// USB the restore's record (`usbMixerIsWritten`). Such a route is
    /// `.deferred`, not an error: the choice is saved and shown, the
    /// destination is disabled meanwhile (never left on a stale route), the
    /// status bar says so, and the restore sends it once the mixer is written.
    @MainActor
    @discardableResult
    func writeOutputRoute(destination: UInt8, source: UInt8, device: any DeviceConnection,
                          restoring: Bool = false, recordingTo recorder: XPCDeviceConnection? = nil) async throws -> CardWriteResult {
        if !restoring { outputRouteEdits &+= 1 }
        if let thunderbolt = device as? ThunderboltDeviceConnection {
            // Converters route through `applyConverterRouting` (their own
            // grid and channels); this path is the Symphony I/O table.
            // The XLink channel depends on the order the driver programmed;
            // nothing is sent while it has not said which.
            if let reason = thunderboltChannelOrderUnknownReason {
                throw DeviceConnectionError.transportError("Output route not sent: \(reason)")
            }
            guard let route = thunderboltCardRoute(destination: destination, source: source, unitBActive: unitBOnCard) else {
                throw DeviceConnectionError.transportError(
                    "No ThunderBridge card route for output \(destination) ← source \(source)")
            }
            let result = try await Task.detached(priority: .userInitiated) {
                let result = try thunderbolt.setCardOutputRoute(route)
                if result == .deferred { _ = try thunderbolt.setCardOutputRoute(CardOutputTableOrder.disabled(route)) }
                return result
            }.value
            if result == .deferred, !restoring {
                outputRouteDeferredSinceSave = true
                cardOutputTableReplayNeeded = true
                cardOutputRetryAfter = .distantPast
                updateRestoreStatus()
            }
            return result
        }
        return try await writeUSBRoute(destination: destination, source: source, device: device, restoring: restoring, recordingTo: recorder)
    }

    /// Write a stereo output route (left + right channel) — see ``writeOutputRoute``.
    @MainActor
    @discardableResult
    func writeOutputRoutePair(destLeft: UInt8, srcLeft: UInt8, device: any DeviceConnection,
                              restoring: Bool = false, recordingTo recorder: XPCDeviceConnection? = nil) async throws -> CardWriteResult {
        let left = try await writeOutputRoute(destination: destLeft, source: srcLeft, device: device,
                                              restoring: restoring, recordingTo: recorder)
        let right = try await writeOutputRoute(destination: destLeft &+ 1,
                                               source: SymphonyIORoutingAddress.rightChannelSource(of: srcLeft),
                                               device: device, restoring: restoring, recordingTo: recorder)
        return left == .deferred || right == .deferred ? .deferred : .written
    }

    /// The software output a speaker-set pair goes back to when sets are
    /// removed (and the source of Line 1-2 when nothing is saved for it):
    /// on ThunderBridge the one the driver's playback table plays on that
    /// output in its channel order (analog first from driver 150, by
    /// position before); over USB by position, as before.
    func speakerSetDefaultSource(forDestination destination: UInt8) -> UInt8 {
        if transportType == .thunderbolt,
           let source = thunderboltDefaultOutputRoutes(unit: .a).first(where: { $0.destination == destination })?.source,
           source != SymphonyIORoutingAddress.none {
            return source
        }
        let hostBase = SymphonyIORoutingAddress.hostPlaybackBase(for: transportType ?? .usb)
        let boardBase = destination >= SymphonyIORoutingAddress.ioBoard1Base
            ? SymphonyIORoutingAddress.ioBoard1Base : SymphonyIORoutingAddress.ioBoard0Base
        let channel = (destination >= SymphonyIORoutingAddress.ioBoard1Base ? 16 : 0)
            + Int(destination - boardBase)
        return hostBase + UInt8(channel)
    }

    /// Match the legacy routing side effect of changing the Analog Out Format.
    /// When speaker sets are added, every new pair repeats the source feeding
    /// Line 1-2. When sets are removed, those pairs return to the defaults the
    /// original routing controller uses (`SymphonyPCIeRoutingController.cpp:2056-2093`,
    /// `SymphonyIORoutingController.cpp:612-664`).
    @MainActor
    func applySpeakerSetRouting(from oldMode: UInt32, to newMode: UInt32,
                                device: (any DeviceConnection)?) async {
        guard !converterRoutingSurface, let device, device === self.device else { return }
        let oldCount = SpeakerOutputLogic.routingSpeakerSetCount(mode: oldMode)
        let newCount = SpeakerOutputLogic.routingSpeakerSetCount(mode: newMode)
        guard oldCount != newCount else { return }
        let analogColumns = cardLayout.outputRoutingColumns.filter { !$0.isDigital }
        guard analogColumns.count >= max(oldCount, newCount) else { return }

        let publish = usbPairEditCompletion()
        var routesWritten = true
        let hostBase = SymphonyIORoutingAddress.hostPlaybackBase(for: transportType ?? .usb)
        let firstDestination = analogColumns[0].routingByte
        let cached = cachedOutputRouteMap()
        func defaultPlaybackSource(for destination: UInt8) -> UInt8 {
            speakerSetDefaultSource(forDestination: destination)
        }
        let source = cached[firstDestination] ?? defaultPlaybackSource(for: firstDestination)
        let sourceRow: Int? = {
            if source == SymphonyIORoutingAddress.mixer0Base { return device.identifier.mode.channelCount / 2 }
            if source == SymphonyIORoutingAddress.mixer1Base { return device.identifier.mode.channelCount / 2 + 1 }
            guard source >= hostBase else { return nil }
            let offset = Int(source - hostBase)
            guard offset.isMultiple(of: 2), offset < device.identifier.mode.channelCount else { return nil }
            return offset / 2
        }()

        var saved = peripheralRoutingCache(direction: "output").loadMulti() ?? [:]
        func removeColumn(_ column: Int) {
            for row in saved.keys {
                saved[row]?.remove(column)
                if saved[row]?.isEmpty == true { saved.removeValue(forKey: row) }
            }
        }
        func addColumn(_ column: Int, to row: Int) {
            removeColumn(column)
            saved[row, default: []].insert(column)
        }

        if newCount > oldCount, let sourceRow {
            for pair in 1..<newCount {
                let destination = analogColumns[pair].routingByte
                guard let column = analogColumns.firstIndex(where: { $0.routingByte == destination }) else { continue }
                do {
                    let result = try await writeOutputRoutePair(destLeft: destination, srcLeft: source,
                                                        device: device)
                    if result != .written { routesWritten = false }
                    addColumn(column, to: sourceRow)
                } catch {
                    routesWritten = false
                    print("[Maestro] speaker-set route (destination) failed: \(error)")
                }
            }
        } else if newCount < oldCount {
            for pair in newCount..<oldCount {
                let destination = analogColumns[pair].routingByte
                let defaultSource = defaultPlaybackSource(for: destination)
                let row = Int(defaultSource - hostBase) / 2
                guard let column = analogColumns.firstIndex(where: { $0.routingByte == destination }) else { continue }
                do {
                    let result = try await writeOutputRoutePair(destLeft: destination, srcLeft: defaultSource,
                                                        device: device)
                    if result != .written { routesWritten = false }
                    addColumn(column, to: row)
                } catch {
                    routesWritten = false
                    print("[Maestro] speaker-set default route (destination) failed: \(error)")
                }
            }
        }
        peripheralRoutingCache(direction: "output").save(saved)
        outputRoutingSaved()
        // Changing the speaker-set count rewrites output pairs. Reapply each
        // saved headphone source after the cache is current so the crosspoint
        // follows the pair's new source. Over USB this goes through the same
        // mixer route gate used by the restore path.
        if let usb = device as? XPCDeviceConnection {
            if await syncUSBHeadphoneCrosspoints(usb), routesWritten { publish?() }
        }
    }

    /// Write the settings saved on this Mac back to the unit on connect/reconnect.
    ///
    /// The original daemon did this on every connect (`ApplySettingsToHardware`),
    /// because in the USB and Symphony interface modes the Mac, not the box, owns
    /// these settings. Without it a power-cycled unit, or a ThunderBridge driver
    /// that restarted, comes back at its own defaults while Maestro shows what
    /// the user last chose. Only settings that were changed through Maestro are
    /// stored, so a unit nobody has configured here is left alone.
    @MainActor
    @discardableResult
    func syncDeviceSettingsToHardware(deferLineSpeakerMode: Bool = false,
                                      recordingTo recorder: XPCDeviceConnection? = nil) async -> Bool {
        guard !hardwareWritesSuspended else { return false }
        if isControlOnlyUnit { return false }
        // Over USB the monitor mode goes first and always, also for a unit
        // whose identity could not be read: the saved mode, or Stereo when
        // none is saved, as the original
        // (og_source/maestrolink/Software/SymphonyIO.cpp:4669, default :128).
        // The helper used to force Stereo each time it configured the unit and
        // no longer writes the mode at all. Over ThunderBridge the driver
        // reads the unit's mode at start and writes it back, so nothing is
        // added there.
        if let xpc = device as? XPCDeviceConnection, connectionMode == .hardware, connectedUnit == nil,
           let mode = await (recorder ?? xpc).applySpeakerOutputMode() {
            guard self.device === xpc else { return false }
            if recorder == nil { speakerOutputMode = mode }
        } else if recorder != nil { return false }
        guard unitAIdentity != nil else { return false }
        if recorder != nil, usesTwoUnitReplay || connectedUnit != nil || !(device is XPCDeviceConnection) { return false }
        if usesTwoUnitReplay {
            // A4: unit A's levels at connect also with two units (the step
            // reads the unit's own speaker mode). Unit B keeps its own.
            if let tb = device as? ThunderboltDeviceConnection { await applyMonitorLevelsAtConnect(tb) }
            twoUnitReplayNeeded = true
            return false
        }
        guard connectionMode == .hardware, isHardwareInitialized, let device else { return false }
        // These are Symphony I/O settings. A converter does not have them, and
        // what its firmware does with Symphony commands is unknown, so nothing
        // is sent to one unprompted.
        guard connectedUnit == nil else {
            print("[Maestro] syncDeviceSettings: skipped — connected unit is not a Symphony I/O")
            return false
        }
        let replay: DeviceSettingsReplay
        var deferredLine = false
        if let tb = device as? ThunderboltDeviceConnection {
            if cardLayout.slot2 == .micPre8 {
                let link = await Task.detached(priority: .utility) { tb.linkState() }.value
                // The read suspends the main actor. Recheck every admission
                // guard before applying a single-unit replay; a converter or
                // two-unit transition must never inherit this target.
                guard unitAIdentity != nil, connectedUnit == nil,
                      connectionMode == .hardware, isHardwareInitialized,
                      !usesTwoUnitReplay, converterSystem == nil,
                      self.device === tb else { return false }
                applyPhantomObservations(link)
            }
            // A saved Line mode takes the monitor level out of the speaker
            // path (full level). On a connect it waits for the routing
            // restore that follows (`syncSavedStateToHardware`), so the
            // speakers never play the unit's old routing at full level.
            deferredLine = deferLineSpeakerMode && tb.storedSpeakerModeIsLine
            replay = await tb.reapplyStoredSettings(
                excluding: deferredLine ? [.speakerOutputMode] : [])
            await replaySavedBoardClock(tb)
            guard self.device === tb else { return false }
            // A4: after the monitor mode, as the original wrote the levels
            // after it (SymphonyIO.cpp:4669-4670).
            await applyMonitorLevelsAtConnect(tb)
            guard self.device === tb else { return false }
            // B7: one unit's Loop Sync output, which the driver starts off
            // each session.
            if loopSyncOneUnit {
                await refreshLoopSync()
                guard self.device === tb else { return false }
            }
            // The monitor mode is shown outside the Output tab too; start from
            // the saved one rather than the built-in default.
            if let mode = tb.settingsStore.value(
                for: PropertyAddress(selector: .speakerOutputMode))?.asUInt32 {
                speakerOutputMode = mode
            }
        } else if let xpc = device as? XPCDeviceConnection {
            // The monitor mode was applied above (`applySpeakerOutputMode`).
            replay = await (recorder ?? xpc).reapplyStoredSettings()
        } else {
            return false
        }
        // `MAESTRO_USB_REPLAY_SETTINGS=0` turns this off over USB too.
        var channelReplay = AnalogChannelSettingsReplay.Result()
        if AnalogChannelSettingsReplay.runs(overUSB: device is XPCDeviceConnection,
                                            usbReplayEnabled: XPCDeviceConnection.replaysOnConnect) {
            let inputStates: [InputChannelState] = channelStateStore.load(ChannelStateStore.inputKey) ?? []
            let outputStates: [OutputChannelState] = channelStateStore.load(ChannelStateStore.outputKey) ?? []
            channelReplay = await AnalogChannelSettingsReplay.apply(
                inputs: inputStates,
                outputs: outputStates,
                layout: cardLayout,
                device: recorder ?? device,
                identity: unitAIdentity,
                spacing: recorder == nil && device is XPCDeviceConnection ? .milliseconds(25) : nil)
        }
        if recorder != nil { return replay.failed.isEmpty && channelReplay.failed == 0 }
        // A refused one stays saved but is not on the unit: no owner stamp
        // (`HardwareOwnerStamp`) until a replay lands them all.
        if let tb = device as? ThunderboltDeviceConnection {
            deviceSettingsOwed = replay.failed.isEmpty && channelReplay.failed == 0 ? nil : tb
        }
        if channelReplay.applied > 0 || channelReplay.failed > 0 {
            print("[Maestro] syncDeviceSettings: " + String(channelReplay.applied)
                + " analog channel setting(s) on the unit (sent or already there)"
                + (channelReplay.skipped == 0 ? "" : ", " + String(channelReplay.skipped) + " already set")
                + (channelReplay.failed == 0 ? "" : ", " + String(channelReplay.failed) + " refused"))
        }
        // The audible half of a saved headphone source: the crosspoint, taken
        // from the saved output routing (never read back from the unit).
        let store = (device as? ThunderboltDeviceConnection)?.settingsStore
            ?? (device as? XPCDeviceConnection)?.settingsStore
        let replaysHeadphones = !(device is XPCDeviceConnection) || XPCDeviceConnection.replaysOnConnect
        // Over USB the restore writes them itself: away from the mixers
        // before any strip, the saved source last (`performUSBRestore`).
        if let store, replaysHeadphones, !usesTwoUnitReplay, !(device is XPCDeviceConnection) {
            let saved: [(SymphonyIOHeadphoneRouting.Headphone, AudioPropertySelector)] =
                [(.headphone1, .headphone1RoutingID), (.headphone2, .headphone2RoutingID)]
            for (headphone, selector) in saved {
                guard let id = store.value(for: PropertyAddress(selector: selector))?.asUInt32 else { continue }
                await HeadphoneCrosspoint.apply(headphone, sourceID: id, device: device,
                                                cachedRoutes: cachedOutputRouteMap(),
                                                transport: transportType ?? .usb, state: self)
            }
        }
        guard replay.applied > 0 || !replay.failed.isEmpty
                || channelReplay.applied > 0 || channelReplay.failed > 0 else { return deferredLine }
        print("[Maestro] syncDeviceSettings: re-applied \(replay.applied) saved setting(s)"
            + (replay.failed.isEmpty ? "" : ", \(replay.failed.count) refused: \(replay.failed)"))
        // On USB the views read these settings from the hardware, and one that
        // loaded before the replay finished may be showing the unit's
        // pre-replay state. ThunderBridge reads come from the store, which the
        // replay does not change, so there is nothing to re-read there.
        if device is XPCDeviceConnection {
            viewReloadToken = UUID()
        }
        return deferredLine
    }

    /// Mark hardware as ready for property access.
    /// XPC connection is ready immediately — proxy handles USB init on boot.
    @MainActor
    func initializeHardwareIfNeeded() async {
        guard !hardwareWritesSuspended else { return }
        guard connectionMode == .hardware else { return }
        if isControlOnlyUnit {
            isHardwareInitialized = true
            return
        }
        if transportType == .thunderbolt {
            statusMessage = "Connected via \(connectionShortName)"
        } else {
            statusMessage = "Connected via USB"
        }
        isHardwareInitialized = true
    }

    /// True while a reconnect is in flight. Coalesces overlapping reconnects: the auto-switch
    /// device-list listener can fire repeatedly during a Thunderbolt flap or a quick unplug/replug,
    /// and two interleaved reconnects would double-install the ASP volume listener and orphan the
    /// software-metering IOProc. The check+set below is atomic (no await between them) on the MainActor.
    var isReconnecting = false
    /// A reconnect was asked for while one was running (a device appeared or
    /// went away meanwhile). It is not dropped: one more runs when the current
    /// one ends. Dropping it once left Maestro "Disconnected" on the old USB
    /// connection after a switch from USB to ThunderBridge (2026-11-22).
    @ObservationIgnored var reconnectRequestedWhileReconnecting = false
    /// Of those requests, the Symphony devices whose appearance asked for
    /// them, and whether any asked for another reason (a device went away, a
    /// switch to ThunderBridge, a wake): only appearances can be already
    /// covered (`reconnectStillNeeded`).
    @ObservationIgnored var reconnectQueuedAppearedIDs: Set<AudioObjectID> = []
    @ObservationIgnored var reconnectQueuedForOtherReason = false
    /// The Symphony devices the running (or last) reconnect's discovery
    /// found, when it found one to connect to.
    @ObservationIgnored var lastReconnectDiscoveredIDs: Set<AudioObjectID>?

    /// Whether the reconnect asked for while the last one ran still has
    /// anything to do. Not when every request came from a device appearing
    /// that the reconnect just finished had already found, and it ended
    /// connected: a USB unit appears in two steps (its "USB Audio" device,
    /// then "Maestro USB" a moment later), the first reconnect's discovery
    /// sees both, and a second one only disconnected the same unit, found it
    /// again and ran a full restore of ~300 reads (1142, 2026-11-23).
    @MainActor
    func reconnectStillNeeded() -> Bool {
        guard !reconnectQueuedForOtherReason, connectionMode == .hardware,
              let seen = lastReconnectDiscoveredIDs,
              reconnectQueuedAppearedIDs.isSubset(of: seen) else { return true }
        return false
    }

    struct PreferredDevice: Sendable {
        let device: CoreAudioDeviceConnection.DiscoveredSymphonyIO
        /// The ThunderBridge connection and verdict already probed while
        /// choosing, so the caller does not open a second user client and read
        /// the link twice. Nil when the choice is USB (the probe was closed).
        let tbConnection: ThunderboltDeviceConnection?
        let tbVerdict: ThunderboltEndpointVerdict?
    }

    /// The unit's front-panel mode decides which transport is real: in a USB
    /// mode the ThunderBridge endpoint never answers, and in Symphony mode the
    /// USB port is a control-only device with no audio class, so no USB
    /// Symphony device exists. Prefer ThunderBridge, but only when its endpoint
    /// is live; with a USB Symphony present and ThunderBridge not answering,
    /// the unit is in a USB mode (2026-10-22: a front-panel switch to USB left
    /// Maestro on "Symphony disconnected" while the system output had correctly
    /// moved to Maestro USB). `.unavailable` can also mean "dext mid-upgrade",
    /// which is why the USB path keeps watching ThunderBridge
    /// (`startThunderboltWatchWhileOnUSB`).
    nonisolated static func preferredDevice(
        in discovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO]
    ) -> PreferredDevice? {
        guard let tb = discovered.first(where: { $0.transportType == .thunderbolt }) else {
            return discovered.first.map { PreferredDevice(device: $0, tbConnection: nil, tbVerdict: nil) }
        }
        let probe = ThunderboltDeviceConnection(identifier: tb.identifier, audioDeviceID: tb.audioDeviceID,
                        settingsStore: DeviceSettingsStore())
        let verdict = probe.probeEndpoint()
        if !verdict.isLive, let usb = discovered.first(where: { $0.transportType == .usb }) {
            probe.closeDextClient()
            print("[Maestro] ThunderBridge endpoint \(verdict.label) while a USB Symphony is present — the unit is in a USB mode; connecting via USB")
            return PreferredDevice(device: usb, tbConnection: nil, tbVerdict: nil)
        }
        return PreferredDevice(device: tb, tbConnection: probe, tbVerdict: verdict)
    }

    /// Reconnect to hardware (called after toggle-driver.sh, plug-in, or USB reset).
    ///
    /// `appeared`: the Symphony devices whose appearance asked for this
    /// (`handleHardwareDeviceListChanged`); nil for any other reason.
    @MainActor
    func reconnectHardware(appeared: Set<AudioObjectID>? = nil,
                           disconnectControlOnly: @MainActor (ControlOnlyConnection) async -> Void = { await $0.disconnect() }) async {
        // The restore agent connects only through `RestoreAgent`.
        guard !headlessRestore else { return }
        if controlOnlySimulation != nil {
            if controlOnlyPairEnabled {
                guard admitConnectionWork() else { return }
                controlOnlyDiscoveryEpoch &+= 1
                invalidateControlOnlySessions()
                _ = await connectControlOnlyIfPresent()
            } else if let unit = controlOnly, !controlOnlyBusy { await refreshControlOnlySettings(unit) }
            return
        }
        if hardwareSleepState == .validating, connectionMode == .disconnected, controlOnlyPair == nil {
            endWakeValidationForReconnect()
        }
        guard admitConnectionWork() else { return }
        if cardSimulation != nil {
            print("[Maestro] CARD SIMULATION: reconnect ignored — session pinned to the simulated unit")
            return
        }
        if controlOnlyPair == nil { clearControlOnlyDiscoveryState() }
        if isReconnecting {
            reconnectRequestedWhileReconnecting = true
            if let appeared { reconnectQueuedAppearedIDs.formUnion(appeared) } else { reconnectQueuedForOtherReason = true }
            return
        }
        isReconnecting = true
        lastReconnectDiscoveredIDs = nil
        let reconnectGeneration = wakeValidationGeneration
        defer {
            isReconnecting = false
            let stillNeeded = reconnectStillNeeded()
            let queuedIDs = reconnectQueuedAppearedIDs
            reconnectQueuedAppearedIDs = []
            reconnectQueuedForOtherReason = false
            if reconnectGeneration != wakeValidationGeneration {
                reconnectRequestedWhileReconnecting = false
                reconnectRequestedWhileSuspended = true
                replaySuspendedReconnectIfNeeded()
            } else if reconnectRequestedWhileReconnecting {
                reconnectRequestedWhileReconnecting = false
                if stillNeeded {
                    Task { @MainActor [weak self] in await self?.reconnectHardware() }
                } else {
                    print("[Maestro] reconnect: device(s) \(queuedIDs.sorted()) appeared during the reconnect, which already found them; not reconnecting again")
                }
            }
        }
        if let pair = controlOnlyPair {
            controlOnlyDiscoveryEpoch &+= 1
            let discovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO]
            if let launchDiscoveryOperation { discovered = await launchDiscoveryOperation() }
            else { discovered = await Task.detached { CoreAudioDeviceConnection.discoverAllSymphonyIO() }.value }
            guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
            if discovered.isEmpty, controlOnlyPair === pair {
                invalidateControlOnlySessions()
                if await connectControlOnlyIfPresent() { return }
            }
            clearControlOnlyDiscoveryState()
        }
        stopThunderboltHealthCheck()
        thunderboltWatchTask?.cancel()
        stopMeterPolling()
        if let existing = controlOnly {
            await disconnectControlOnly(existing)
            // Another connection may have replaced it meanwhile; leave that alone.
            guard device === existing || device == nil else { return }
            device = nil
        }
        // Test seam. Mirrors the real path's cancellation early return below, so
        // a reconnect that runs inside a cancelled task fails the tests too.
        if let reconnectOperation { guard !Task.isCancelled else { return }; await reconnectOperation(); return }
        // Rebuild the AUDIO path too, not just the app's link to the proxy.
        //
        // Reconnecting the app re-establishes app<->proxy and clears stale
        // meters. But audio flows proxy<->hardware, so if the proxy's AudioUnit
        // is bound to a device that has gone away or re-enumerated with a new
        // ID, none of that helps -- which is exactly what a user hits after a
        // replug, and why this button appeared to do nothing. Asking the proxy
        // to rebuild re-resolves the device, re-coerces the sample rate and
        // re-anchors the clock.
        if let xpcDev = device as? XPCDeviceConnection {
            xpcDev.resetAudioOutput()
        }

        let identifyAOff = identifyA.reset()
        let identifyBOff = identifyB.reset()
        await identifyAOff.value
        await identifyBOff.value
        guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }

        // Close existing connection if any
        if let existing = device {
            await existing.disconnect()
        }
        stopASPVolumeSync()
        stopMicPreDAWSync()
        meterDevice = nil

        statusMessage = "Scanning for hardware..."
        connectionMode = .disconnected
        isHardwareInitialized = false

        // Clear meter values carried over from the previous connection. The mixer/digital
        // meter arrays and peak-holds are only written+decayed on the XPC (USB) branch of
        // startMeterPolling; on Thunderbolt nothing resets them. Without this, e.g. SW Return
        // levels captured while on USB stay frozen (permanently lit) after an auto-switch to
        // ThunderBridge, which has no writer for these. Preserve sizes to avoid index shifts.
        // (Fable review 2026-07-14; screenshot showed a stuck-green SW Return meter on TB.)
        mixerMeterLevels = Array(repeating: -60.0, count: mixerMeterLevels.count)
        digitalInputMeterLevels = Array(repeating: -60.0, count: digitalInputMeterLevels.count)
        digitalOutputMeterLevels = Array(repeating: -60.0, count: digitalOutputMeterLevels.count)
        digitalInputPeakHold = Array(repeating: -60.0, count: digitalInputPeakHold.count)
        digitalOutputPeakHold = Array(repeating: -60.0, count: digitalOutputPeakHold.count)
        inputMeterLevels = Array(repeating: -60.0, count: inputMeterLevels.count)
        outputMeterLevels = Array(repeating: -60.0, count: outputMeterLevels.count)
        inputPeakHold = Array(repeating: -60.0, count: inputPeakHold.count)
        outputPeakHold = Array(repeating: -60.0, count: outputPeakHold.count)
        // A new connection gets a fresh verdict on whether the firmware returns
        // output meter data over USB.
        tdmOutputMeteringUnavailable = false
        tdmOutputEchoStreak = 0
        tdmOutputReplyLogged = false
        usbUnitMixerMetersSeen = false
        usbMixerMeters = USBMixerMeters()
        lastMeterPollWantedOutput = nil

        // Retry discovery with delays — XMOS firmware needs time to re-enumerate
        for attempt in 1...5 {
            guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
            // Off the main thread (0.9.8): a slow Core Audio must not freeze the window.
            let discovered: [CoreAudioDeviceConnection.DiscoveredSymphonyIO]
            if let launchDiscoveryOperation { discovered = await launchDiscoveryOperation() }
            else {
                discovered = await Task.detached(priority: .userInitiated) {
                    CoreAudioDeviceConnection.discoverAllSymphonyIO()
                }.value
            }
            guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
            let preferred = await Task.detached(priority: .utility) { Self.preferredDevice(in: discovered) }.value
            guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
            if let pref = preferred {
                lastReconnectDiscoveredIDs = Set(discovered.map(\.audioDeviceID))
                let best = pref.device
                let audioDeviceID = best.audioDeviceID
                let identifier = best.identifier
                print("[Maestro] reconnect: Found \(best.name) via \(best.transportType.displayName)")

                if best.transportType == .thunderbolt {
                    let tbDevice = pref.tbConnection ?? ThunderboltDeviceConnection(identifier: identifier, audioDeviceID: audioDeviceID,
                        settingsStore: DeviceSettingsStore())
                    self.device = tbDevice
                    // Probe before declaring the endpoint ready. A powered-off
                    // Symphony can still be discoverable as a ThunderBridge
                    // Core Audio object, but its dext timing-health selector
                    // now performs the serialized live XLink check.
                    let reconnectProbe: ThunderboltEndpointVerdict
                    if let verdict = pref.tbVerdict { reconnectProbe = verdict }
                    else { reconnectProbe = await Task.detached(priority: .utility) { tbDevice.probeEndpoint() }.value }
                    guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
                    guard case .live(let health) = reconnectProbe else {
                        Self.tbLog.notice("reconnect: endpoint \(reconnectProbe.label, privacy: .public) — staying disconnected, health loop continues")
                        // Remember the Core Audio object so a later cable pull is
                        // recognised as a removal even in this disconnected state.
                        self.activeAudioDeviceID = audioDeviceID
                        self.connectionMode = .disconnected
                        self.invalidateUnitAIdentity()
                        self.invalidateUnitBIdentity()
                        self.unitBIdentityAttempted = false
                        self.transportType = .thunderbolt
                        self.transportPresent = true
                        self.statusMessage = "Symphony disconnected"
                        self.isHardwareInitialized = false
                        self.thunderboltHardwareResponsive = false
                        self.clearMeterState()
                        self.startThunderboltHealthCheck()
                        self.viewReloadToken = UUID()
                        return
                    }
                    // A Symphony that has just powered up over ThunderBridge is
                    // given a moment before Maestro writes saved settings and
                    // routes to it, for the same reason as over USB: nothing
                    // Maestro sends is urgent, and a unit that is still starting
                    // is the wrong moment for a burst of commands. The driver
                    // has already configured the link by the time it reports
                    // the endpoint live.
                    if self.awaitingSymphonyReturn {
                        self.statusMessage = "Waiting for the Symphony to finish starting…"
                        try? await Task.sleep(for: Self.thunderboltSettleInterval)
                    }
                    guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
                    self.awaitingSymphonyReturn = false
                    self.thunderboltHardwareResponsive = true
                    self.connectionMode = .hardware
                    self.transportType = .thunderbolt
                    self.transportPresent = true
                    self.statusMessage = "Connected via \(self.connectionShortName)"
                    self.isHardwareInitialized = !hardwareWritesSuspended
                    self.activeAudioDeviceID = audioDeviceID
                    self.aspDeviceID = audioDeviceID
                    print("[Maestro] reconnect TB timing health: rate=\(health.sampleRate) frame=\(health.frameReadback)/\(health.expectedFrame) latency=\(health.inputLatency)/\(health.outputLatency) safety=\(health.inputSafety)/\(health.outputSafety) int=0x\(String(health.intStatus, radix: 16)) xlink=0x\(String(health.xlinkStatus, radix: 16))")
                    self.applyPendingAutoSwitch()
                } else {
                    // Nothing is sent to a unit that is still starting up.
                    await waitForUSBUnitToSettle()
                    guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
                    let xpcDevice = makeUSBConnection?(identifier) ?? XPCDeviceConnection(identifier: identifier,
                        settingsStore: DeviceSettingsStore())
                    self.device = xpcDevice
                    self.connectionMode = .hardware
                    self.transportType = .usb
                    self.transportPresent = true
                    self.statusMessage = "Connected via USB"
                    self.isHardwareInitialized = true
                    self.activeAudioDeviceID = audioDeviceID
                    self.applyPendingAutoSwitch()
                    self.startThunderboltWatchWhileOnUSB(discovered)
                    await self.refreshUSBRestoreHold(xpcDevice)

                    // Mixer restoration follows identity resolution.
                }

                // Read card types and sync routing (USB-specific but harmless for TB)
                await self.readCardTypes()
                await self.reapplyDigitalSettings()
                await self.refreshChannelNaming()
                // Over ThunderBridge the settings this Mac owns, then the
                // routing and card restore (card mixer writes are held until
                // the output table is on the card); over USB the ordered
                // restore (mixers first, output routing last).
                await self.syncSavedStateToHardware()

                guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
                let meterCA = CoreAudioDeviceConnection(identifier: identifier, audioDeviceID: audioDeviceID)
                if Self.softwareMeteringOptedIn { meterCA.startSoftwareMetering() }
                self.meterDevice = meterCA

                suppressMacVolumeOverlay()
                startASPVolumeSync()

                // Own the polling lifecycle here rather than relying on the view's
                // isHardwareInitialized observer. A reconnect can go true -> false
                // -> true before SwiftUI observes it, including a cold offline
                // launch. Start only after the new meter connection is installed.
                startMeterPolling()
                if transportType == .thunderbolt {
                    startThunderboltHealthCheck()
                    // D5: a stored task; this pipeline does not wait for it.
                    syncCardMixerToHardware()
                }

                // Every value the panels are showing was read over the connection we
                // just tore down, so force them to re-read. Device Info is the visible
                // case: it resolves board types with its own live 0xA1 read, and
                // without this Rescan left it reporting "(cached -- not detected this
                // session)" even after `readCardTypes()` above had just read both
                // slots back off the hardware.
                viewReloadToken = UUID()
                if initialSetupRestoreFinished { scheduleRecentSetupRecall() }
                return
            }

            if discovered.isEmpty, await connectControlOnlyIfPresent() {
                guard admitConnectionWork(generation: reconnectGeneration), !Task.isCancelled else { return }
                viewReloadToken = UUID()
                return
            }

            if attempt < 5 {
                statusMessage = "Scanning for hardware (attempt \(attempt)/5)..."
                try? await Task.sleep(for: .seconds(2))
            }
        }
        statusMessage = "No hardware found"
        connectionMode = .disconnected
        transportType = nil
        transportPresent = false
        activeAudioDeviceID = nil
    }

    /// Build the in-memory device for a session with no hardware.
    ///
    /// With a card-simulation request, `SimulatedDevice.symphonyIO(configuration:)`
    /// publishes the `0xA1` board-type properties, sizes the channel scoping to
    /// the modules and installs mic-pre controls only where a preamp exists.
    /// Without one, the historical plain 16ch unit.
    private static func makeSimulatedDevice(configuration: CardConfiguration?) -> SimulatedDevice {
        if let configuration,
           let configured = try? SimulatedDevice.symphonyIO(configuration: configuration) {
            print("[Maestro] CARD SIMULATION: simulated device presenting "
                  + "\(configuration.slot1.productName) + \(configuration.slot2.productName)")
            return configured
        }
        return SimulatedDevice.symphonyIO16ch()
    }

    /// Switch to simulated device.
    func useSimulatedDevice() {
        let simDevice = AppState.makeSimulatedDevice(configuration: cardSimulation)
        self.device = simDevice
        self.connectionMode = cardSimulation != nil ? .simulated : .disconnected
        self.statusMessage = AppState.simulatedStatusMessage(configuration: cardSimulation)
    }

    /// Start polling real-time meter data from the hardware.
    /// Polls input and output meters at ~33ms intervals (~30 fps).
    @MainActor
    func startMeterPolling() {
        guard !hardwareWritesSuspended else { return }
        guard !isControlOnlyUnit else { return }
        // No window to show meters in.
        guard !headlessRestore else { return }
        meterPollingTask?.cancel()
        syncPort2ConverterMeterLevels()
        startUSBHealthTick()
        refreshSoftwareReturnMeterGains()
        // Use actual stream-derived channel count when available (inputMeterStreamCount × 8).
        // Falls back to identifier.mode.channelCount which is the USB audio class channel count.
        // The stream count reflects actual hardware routing channels (e.g. 32 for 4-stream device).
        // When using XPC path, meterDevice provides CoreAudio metering independently.
        let caDev = (device as? CoreAudioDeviceConnection) ?? meterDevice
        let inChCount = (caDev?.inputMeterChannelCount ?? 0) > 0
            ? caDev!.inputMeterChannelCount
            : (device?.identifier.mode.channelCount ?? 16)
        // Converters on both ThunderBridge ports play up to 64 host outputs.
        let outChCount = ConverterMeterWidth.strips(
            base: (caDev?.outputMeterChannelCount ?? 0) > 0
                ? caDev!.outputMeterChannelCount
                : (device?.identifier.mode.channelCount ?? 16),
            hostChannels: device is ThunderboltDeviceConnection ? cardLayout.converterLayout?.hostOutputCount : nil)
        if inputMeterLevels.count != inChCount {
            inputMeterLevels = Array(repeating: -60.0, count: inChCount)
        }
        if outputMeterLevels.count != outChCount {
            outputMeterLevels = Array(repeating: -60.0, count: outChCount)
        }
        if inputPeakHold.count != inChCount {
            inputPeakHold = Array(repeating: -60.0, count: inChCount)
        }
        if outputPeakHold.count != outChCount {
            outputPeakHold = Array(repeating: -60.0, count: outChCount)
        }
        meterPollingTask = Task { @MainActor [weak self] in
            // One-shot diagnostic: log per-stream meter peaks 3s after start.
            // Helps identify which NonCA stream IDs carry input vs output signal.
            // Play audio and send analog input before this fires to see non-silent streams.
            let diagCaDev = (self?.device as? CoreAudioDeviceConnection) ?? self?.meterDevice
            if let diagCaDev {
                nonisolated(unsafe) let diagDev = diagCaDev
                Task.detached(priority: .background) {
                    try? await Task.sleep(for: .seconds(3))
                    diagDev.logMeterDiagnostics()
                }
            }

            var pollCount = 0
            var cardMeterMissedPolls = 0
            // The helper keeps its peaks until they are read: after a time
            // without reads they are of sound long gone.
            var playbackPeaksStale = true
            // USB, Mixer page: the inputs are read on every other pass. On the
            // one between, the strips go on falling to what was last read, so
            // that they move in even steps.
            var lastInputs: (analog: [Double], digital: [Double])?
            var displayedUnitOutputStamp: [DeviceUnit: Date] = [:]
            // Set while this poll has sized the output bank for converters.
            var converterOutputBankSized = false
            // The poll count starts again here, so the maps stamped with the
            // last task's count are read again at once.
            if let self {
                self.softwareOutputRoutesPollStamp = -1
                self.thunderboltInputMeterWordsPollStamp = -1
                self.thunderboltOutputMeterWordsPollStamp = -1
                self.unitBOutputMeterWordsPollStamp = -1
                // Perhaps another driver, with another frame time.
                self.cardMeterFrames = CardMeterFrames(fallRate: self.meterFallSpeed.rate)
                self.cardMeterWordsFound = nil
            }
            while !Task.isCancelled {
                guard let self, let device = self.device, self.isHardwareInitialized else {
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                let pollStart = ContinuousClock.now
                self.syncPort2ConverterMeterLevels()
                // Hardware TDM metering via XPC (command 0x30) — reads directly from
                // FPGA meter taps. Provides both input AND output levels. More accurate
                // than software metering and shows output from all audio clients.
                var over: [DisplayMeterBank: Set<Int>] = [:]
                // Set while the page shows the ThunderBridge card's own words.
                var cardMetersShown: ThunderboltDeviceConnection?
                var cardPass: (words: [UInt32]?, read: Duration?)?
                var newInput: [Double]
                var newOutput: [Double]
                var inputsRead = true
                // USB: only the meters on screen are read (`USBMeterPlan`).
                let usbPlan: USBMeterPlan? = self.tdmMeteringAvailable && device is XPCDeviceConnection
                    ? USBMeterPlan.plan(area: self.selectedArea, windowVisible: self.usbMeterWindowVisible(),
                                        outputGroupUsable: !self.tdmOutputMeteringUnavailable,
                                        mixerTurn: USBMeterPlan.mixerTurn(
                                            pass: pollCount, unitLeads: self.usbMixerMeters.unitLeads,
                                            inputs: self.inputMeterLevels + self.digitalInputMeterLevels))
                    : nil
                if let usbPlan, usbPlan.active {
                    if let line = self.usbMeterStatistics.tick("USB Audio", now: self.controlOnlyNow()) {
                        self.noteMeterEvent(line)
                    }
                } else { self.usbMeterStatistics = MeterReadStatistics() }
                if let usbPlan, !usbPlan.active {
                    // No meter on screen: nothing is read from the unit. The
                    // unit's health is watched by `startUSBHealthTick`.
                    playbackPeaksStale = true
                    self.stopPlaybackMeters()
                    lastInputs = nil
                    self.usbMixerMeters = USBMixerMeters()
                    newInput = self.inputMeterLevels
                    newOutput = self.outputMeterLevels
                } else if let usbPlan, let xpcDev = device as? XPCDeviceConnection {
                    do {
                        // Poll ONLY the routing group the visible page needs.
                        //
                        // The FPGA has two meter routing states: Output, and
                        // InputAndMixer (groups 0 and 2 share it). The firmware
                        // refreshes its meter buffer ONLY when the routing did
                        // not change since the last request
                        // (SymphonyIOMeterManager.cpp:158-163), and a routing
                        // change zeroes the buffer outright (:204-207).
                        //
                        // We used to read input -> output -> mixer every 50 ms,
                        // which flips the routing on essentially every request.
                        // The refresh was therefore skipped almost every time and
                        // we got back a just-zeroed buffer -- or worse, whatever
                        // the shared packet buffer last held, since the firmware
                        // ships the reply even when it declines to fill it
                        // (SymphonyIOCore3MainController.cpp:2290). That is why
                        // meters showed signal on channels with nothing playing,
                        // and why this loop needed a "skip zero reads" workaround.
                        //
                        // Legacy fetched one routing group per cycle and paired
                        // mixer only with input, for exactly this reason
                        // (SymphonyIO.cpp:6904-7038). Do the same, keyed on what
                        // is actually on screen.
                        let wantsOutput = (self.selectedArea == .output)
                        // Hardware output/mixer groups are requested only until
                        // they have been proven absent for this connection.
                        //
                        // MEASURED 2026-09-10: on the dev unit the group-1/2
                        // replies are not meter data at all. The XMOS EP0 handler
                        // ships the host's full wLength from an uninitialised
                        // stack buffer no matter how few bytes the Core3 returned
                        // (SymphonyIOVendorSpecifics.xc:15,60,109-113); bytes
                        // 32-39 are the request's own setup packet and bytes
                        // 12-31 are identical across unrelated commands. No
                        // polling cadence changes that -- it survived 12+
                        // consecutive same-group reads. Group 0 IS filled by the
                        // Core3 (64 zero bytes when silent), so inputs stay on
                        // hardware metering.
                        let hwOutputUsable = !self.tdmOutputMeteringUnavailable
                        // A change of meter routing state (Output <-> InputAndMixer)
                        // makes the firmware skip its refresh and hand back its
                        // zeroed buffer -- "phantom values from the previous
                        // routing for a few samples" (SymphonyIOMeterManager.cpp:159-163).
                        // Everything read on the switching cycle is discarded.
                        let routingSwitched = (self.lastMeterPollWantedOutput != wantsOutput)

                        var inVal: PropertyValue? = nil
                        var outVal: PropertyValue? = nil
                        var mixVal: PropertyValue? = nil

                        if wantsOutput {
                            if hwOutputUsable {
                                outVal = try await self.readUSBMeter(xpcDev, scope: .output)
                                // Residue check before anything else looks at the bytes.
                                if case .data(let reply)? = outVal, !self.tdmOutputReplyLogged, !routingSwitched {
                                    self.tdmOutputReplyLogged = true
                                    print("[MeterPoll] USB output meter reply (first of this connection, \(reply.count) bytes): "
                                        + reply.map { String(format: "%02x", $0) }.joined(separator: " "))
                                }
                                if case .data(let outBytes)? = outVal,
                                   TDMMeterPayload.isSetupPacketEcho(outBytes, group: 1, requestLength: 64) {
                                    outVal = nil
                                    if await xpcDev.currentUnlockOwed() == true {
                                        self.tdmOutputEchoStreak = 0
                                    } else {
                                        self.tdmOutputEchoStreak += 1
                                    }
                                    if self.tdmOutputEchoStreak >= 3 {
                                        self.tdmOutputMeteringUnavailable = true
                                        print("[MeterPoll] Output TDM payload is the echoed request (XMOS EP0 stack residue) on \(self.tdmOutputEchoStreak) consecutive reads -- firmware returns no output/mixer meter data over USB. Using software output meters; groups 1/2 will not be requested again on this connection.")
                                    }
                                } else {
                                    self.tdmOutputEchoStreak = 0
                                }
                            }
                        } else {
                            // Input and mixer share the InputAndMixer routing
                            // state, so taking turns costs nothing: the routing
                            // does not change between them, which is precisely
                            // what lets each read see a refresh.
                            if usbPlan.input {
                                inVal = try await self.readUSBMeter(xpcDev, scope: .input)
                            } else {
                                inputsRead = lastInputs != nil
                            }
                            // Mixer meters are shown on the Mixer page only.
                            if hwOutputUsable, usbPlan.mixer {
                                mixVal = try await self.readUSBMeter(xpcDev, scope: .global)
                            }
                        }
                        if usbPlan.reads > 0 {
                            self.lastMeterPollWantedOutput = wantsOutput
                            self.noteUSBReadSucceeded()
                        }
                        if routingSwitched {
                            inVal = nil; outVal = nil; mixVal = nil
                        }
                        // One proxy round-trip per cycle for software peaks: the
                        // render callback sees every sample sent to the device.
                        // Reading resets the proxy's accumulators, so the only
                        // other reader, `startPlaybackMeters`, hands on what it
                        // took; SW Return L/R are channels 0/1 of it.
                        var freshPeaks = await xpcDev.getSoftwareOutputPeaks()
                        if playbackPeaksStale { freshPeaks = nil }
                        // All since the last pass, with what the Mixer page
                        // has shown in between (`startPlaybackMeters`).
                        let softwareOutputPeaks = Self.louder(freshPeaks, self.shownPlaybackPeaks)
                        self.shownPlaybackPeaks = nil
                        self.playbackMetersReady = freshPeaks != nil && self.selectedArea == .mixer
                        playbackPeaksStale = false
                        self.startPlaybackMeters()
                        // A valid zero word is silence. Only the routing-switch reply is discarded.
                        if let inVal, case .data(let inBytes) = inVal {
                            let analog = self.tdmMeterReadings(from: inBytes, count: self.inputMeterLevels.count,
                                                               isInput: true)
                            newInput = analog.map(\.level)
                            let digital = TDMMeterPayload.digitalReadings(inBytes, layout: self.cardLayout,
                                                                         isInput: true)
                            lastInputs = (newInput, digital.map(\.level))
                            self.digitalInputMeterLevels = self.smoothMeterLevels(
                                \.digitalInputMeterLevels, raw: digital.map(\.level))
                            over[.input] = Self.overChannels(analog)
                            over[.digitalInput] = Self.overChannels(digital)
                        } else if !usbPlan.input, !wantsOutput, let lastInputs {
                            newInput = lastInputs.analog
                            self.digitalInputMeterLevels = self.smoothMeterLevels(
                                \.digitalInputMeterLevels, raw: lastInputs.digital)
                        } else {
                            newInput = self.inputMeterLevels
                        }
                        if let outVal, case .data(let outBytes) = outVal {
                            let analog = self.tdmMeterReadings(from: outBytes, count: self.outputMeterLevels.count,
                                                               isInput: false)
                            newOutput = analog.map(\.level)
                            let digital = TDMMeterPayload.digitalReadings(outBytes, layout: self.cardLayout,
                                                                         isInput: false)
                            self.digitalOutputMeterLevels = self.smoothMeterLevels(
                                \.digitalOutputMeterLevels, raw: digital.map(\.level))
                            over[.output] = Self.overChannels(analog)
                            over[.digitalOutput] = Self.overChannels(digital)
                        } else {
                            newOutput = self.outputMeterLevels
                        }
                        // Software output meters once the hardware group is known
                        // to be residue: each output shows the level of the source
                        // the app routed to it, exactly as the firmware's own taps
                        // would (SymphonyIOAudioRouteManager.cpp:672-715), using
                        // the proxy's per-USB-channel peaks as the source levels.
                        // Updated on every page so Input/Output tab bars stay live.
                        if !hwOutputUsable, let peaks = softwareOutputPeaks {
                            self.refreshSoftwareOutputRoutesIfNeeded(pollCount: pollCount)
                            newOutput = self.softwareOutputLevels(peaks: peaks, count: self.outputMeterLevels.count)
                            self.digitalOutputMeterLevels = self.smoothMeterLevels(
                                \.digitalOutputMeterLevels,
                                raw: self.softwareDigitalOutputLevels(peaks: peaks))
                        }
                        // Mixer TDM meters (group 2) — SW Return + Master per mixer.
                        // Already fetched above alongside input when the visible
                        // page needs them; only the first 8 words are meaningful
                        // regardless of the length the firmware reports.
                        var rawMixer: [Double]?
                        if let mixVal, case .data(let mixBytes) = mixVal {
                            let readings = TDMMeterPayload.mixerReadings(mixBytes)
                            var hardware = readings.map(\.level)
                            over[.mixer] = Self.overChannels(readings)
                            if !self.usbUnitMixerMetersSeen, mixBytes.contains(where: { $0 != 0 }) {
                                self.usbUnitMixerMetersSeen = true
                                print("[MeterPoll] USB: the unit reports mixer meters; Software Return and Master meters include it. First reply: "
                                    + mixBytes.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " "))
                            }
                            // The unit's Software Return words are taken
                            // before the strip's fader and mute: with
                            // Pre-Mute Metering off, show what the strip
                            // passes on, as the input strips do.
                            if hardware.count >= 4 {
                                for mixer in 0..<2 {
                                    let trim = self.softwareReturnMeterGains[mixer]
                                    for (slot, gain) in [(mixer * 2, trim.left), (mixer * 2 + 1, trim.right)] {
                                        hardware[slot] = gain <= 0 ? -60.0 : max(-60.0, hardware[slot] + 20.0 * log10(gain))
                                    }
                                }
                            }
                            rawMixer = hardware
                        }

                        // The Mac's own playback, measured by the helper and
                        // known on every pass (`USBMixerMeters`).
                        if self.selectedArea != .mixer { self.usbMixerMeters = USBMixerMeters() }
                        self.mixerMeterLevels = self.smoothMeterLevels(
                            \.mixerMeterLevels, raw: self.usbMixerMeters.levels(
                                software: freshPeaks.map { self.playbackMixerLevels($0) },
                                alreadyShown: softwareOutputPeaks.map { self.playbackMixerLevels($0) },
                                unit: rawMixer))
                    } catch {
                        // A failed read: `USBLossDetector` decides whether
                        // it is a unit that went away. Don't permanently
                        // disable TDM; retry each cycle so we see when it is
                        // back (XPC fails fast when USB is down).
                        self.noteUSBReadFailed(error)
                        playbackPeaksStale = true
                        self.stopPlaybackMeters()
                        lastInputs = nil
                        newInput = self.inputMeterLevels
                        newOutput = self.outputMeterLevels
                    }
                } else if let tbDev = device as? ThunderboltDeviceConnection {
                    if selectedArea == .input || selectedArea == .output,
                       usbMeterWindowVisible() {
                        if let line = thunderboltMeterStatistics.tick("ThunderBridge", now: controlOnlyNow()) {
                            noteMeterEvent(line)
                        }
                    } else {
                        thunderboltMeterStatistics = MeterReadStatistics()
                    }
                    // The card meters with or without an audio client, as it
                    // did under the original driver, so the read does not wait
                    // for Core Audio to start the device (`CardMeterReadRule`).
                    // ThunderBridge can remain present on the PCIe link after the
                    // Symphony is powered down, and the meter DMA buffer then
                    // keeps its last coherent frame: the health probe is what
                    // stops the read in that state.
                    let tbAudioRunning = tbDev.isAudioRunning == true
                    // A DriverKit handoff can leave the outgoing dext carrying
                    // audio while the new registration is not yet probeable.
                    // Keep the host-side meter usable during that bounded window,
                    // but never do so when Core Audio has stopped the device.
                    // The window is the health loop's ExtensionSwapGrace. This
                    // used to re-read sysextd's database on every 33 ms poll and
                    // treated a lingering terminating record as a permanent
                    // exception, which kept stale meters moving with the
                    // Symphony powered off.
                    let extensionSwapPending = self.thunderboltExtensionSwapGraceActive
                    let allowMeterRead = CardMeterReadRule.readsCard(
                        hardwareResponsive: self.thunderboltHardwareResponsive,
                        extensionSwapGrace: extensionSwapPending,
                        audioRunning: tbAudioRunning)
                    pollUnitInputMetersIfNeeded(pollCount: pollCount, device: tbDev)
                    self.pollUnitOutputMetersIfNeeded(pollCount: pollCount, device: tbDev)
                    // Converters: the device's streams size the output bank at
                    // 32, but a chain on both ports plays 64 host outputs
                    // (meter words 64-127). The bank follows the outputs in use.
                    if let hostOutputs = self.cardLayout.converterLayout?.hostOutputCount {
                        let streams = self.meterDevice?.outputMeterChannelCount ?? 0
                        let width = ConverterMeterWidth.strips(base: streams > 0 ? streams : 32, hostChannels: hostOutputs)
                        if self.outputMeterLevels.count != width {
                            self.outputMeterLevels = ConverterMeterWidth.resized(self.outputMeterLevels, to: width)
                            self.outputPeakHold = ConverterMeterWidth.resized(self.outputPeakHold, to: width)
                        }
                        converterOutputBankSized = true
                    } else if converterOutputBankSized {
                        // No longer converters (a Symphony I/O took their
                        // place without a reconnect): back to the stream width.
                        converterOutputBankSized = false
                        let streams = self.meterDevice?.outputMeterChannelCount ?? 0
                        let width = streams > 0 ? streams : 32
                        if self.outputMeterLevels.count != width {
                            self.outputMeterLevels = ConverterMeterWidth.resized(self.outputMeterLevels, to: width)
                            self.outputPeakHold = ConverterMeterWidth.resized(self.outputPeakHold, to: width)
                        }
                    }
                    let words: [UInt32]?
                    var cardRead: Duration?
                    defer { cardPass = (words, cardRead) }
                    if !allowMeterRead {
                        words = nil
                    } else if let found = self.cardMeterWordsFound {
                        words = found
                    } else {
                        // Off the main thread: the driver answers after the
                        // command it is busy with, such as a fader's.
                        let asked = ContinuousClock.now
                        words = await Task.detached(priority: .userInitiated) { tbDev.readMeters() }.value
                        cardRead = asked.duration(to: .now)
                        guard !Task.isCancelled, self.device === device else { continue }
                    }
                    self.cardMeterWordsFound = nil
                    if words != nil || !allowMeterRead { cardMeterMissedPolls = 0 }
                    else { cardMeterMissedPolls += 1 }
                    let holdLastLevels = words == nil && CardMeterReadRule.holdsLastLevels(
                        readDue: allowMeterRead, audioRunning: tbAudioRunning,
                        missedPolls: cardMeterMissedPolls)
                    // With the peaks of frames that came since the last pass.
                    let shownWords = words.map {
                        self.cardMeterFrames.note($0, now: ProcessInfo.processInfo.systemUptime)
                    }
                    if let words = shownWords {
                        // Thunderbolt: real hardware meters from the card FPGA meter DMA.
                        // Word peak = bits[31:24] → dB = 20*log10(peak/256). Layout (legacy):
                        // 0-31 = hardware inputs, 64-95 = host playback, 128-131 = mixer0/1 out.
                        let cardReadings = words.map(MeterReading.card(word:))
                        func reading(_ i: Int) -> MeterReading {
                            cardReadings.indices.contains(i) ? cardReadings[i] : .silence
                        }
                        func dbW(_ i: Int) -> Double { reading(i).level }
                        func isOver(_ i: Int) -> Bool { reading(i).isOver }
                        // The port-2 converter section reads its own card
                        // words and does not wait for Symphony identity or
                        // restore state.
                        self.updatePort2ConverterCardMeters(words)
                        // Words 0-31 meter host inputs 1-32: what the unit's
                        // capture table sends over XLink, not the device-wide
                        // input order the strips use. Each strip reads the word
                        // of the host input its hardware channel is routed to
                        // (ThunderboltInputMeterMap).
                        self.refreshThunderboltInputMeterWordsIfNeeded(pollCount: pollCount, device: tbDev)
                        var meterWords = self.thunderboltInputMeterWords
                        // Converters are read by bus slot over both ports (64
                        // words); a Symphony I/O keeps host inputs 0-31.
                        let convertersMetered = self.thunderboltInputMeterLayout?.converterLayout != nil
                        var hostInputs = (0..<(convertersMetered ? ThunderboltInputMeterMap.converterWordCount
                                                : ThunderboltInputMeterMap.hostInputCount)).map { dbW($0) }
                        // Each output strip, analog or digital, reads the word
                        // of what Output Routing plays on it: a software output
                        // (64 + n) or a card mixer (128-131).
                        self.refreshThunderboltOutputMeterWordsIfNeeded(pollCount: pollCount, device: tbDev)
                        let outputWords = self.thunderboltOutputMeterWords
                        let unitInputs = self.freshUnitInputMeterLevels()
                        let unitOutputs = self.freshUnitOutputMeterLevels(.a)
                        let unitBOutputs = self.freshUnitOutputMeterLevels(.b)
                        if self.showsCardMeters(unitInputs: unitInputs != nil, unitOutputs: unitOutputs != nil) {
                            cardMetersShown = tbDev
                        }
                        if selectedArea == .input {
                            thunderboltMeterStatistics.recordSource(unitInputs == nil ? .card : .unit)
                        }
                        if selectedArea == .output {
                            thunderboltMeterStatistics.recordSource(unitOutputs == nil ? .card : .unit)
                        }
                        let overSources = MeterOverSources.available(
                            card: true, build: self.servingDextBuild, unitOutputsFresh: unitOutputs != nil)
                        if overSources.mixer, let section = self.port2ConverterSection {
                            over[.port2ConverterMixer] = Set(section.inputs.enumerated().compactMap {
                                isOver($0.element.meterWord) ? $0.offset : nil
                            })
                        }
                        for (unit, levels) in [(DeviceUnit.a, unitOutputs), (.b, unitBOutputs)] {
                            guard let levels, let stamp = self.unitOutputMeterStamp[unit],
                                  MeterOverSources.available(card: true, build: self.servingDextBuild,
                                                             unitOutputsFresh: true).output,
                                  stamp != displayedUnitOutputStamp[unit] else { continue }
                            displayedUnitOutputStamp[unit] = stamp
                            over[unit == .b ? .unitBOutput : .output] = Self.overChannels(levels.analogReadings)
                            over[unit == .b ? .unitBDigitalOutput : .digitalOutput] = Self.overChannels(levels.digitalReadings)
                        }
                        if let unitBOutputs {
                            self.unitBOutputMeterLevels = self.smoothMeterLevels(
                                \.unitBOutputMeterLevels, raw: unitBOutputs.analog)
                            self.unitBDigitalOutputMeterLevels = self.smoothMeterLevels(
                                \.unitBDigitalOutputMeterLevels, raw: unitBOutputs.digital)
                        }
                        if let unitOutputs {
                            // The Symphony's own meters, taken at each output.
                            newOutput = (0..<self.outputMeterLevels.count).map {
                                $0 < unitOutputs.analog.count ? unitOutputs.analog[$0] : -60.0
                            }
                            self.digitalOutputMeterLevels = self.smoothMeterLevels(
                                \.digitalOutputMeterLevels, raw: unitOutputs.digital)
                        } else if let outputWords {
                            newOutput = ThunderboltOutputMeterMap.levels(
                                outputWords.analog, count: self.outputMeterLevels.count, level: dbW)
                            self.digitalOutputMeterLevels = self.smoothMeterLevels(
                                \.digitalOutputMeterLevels,
                                raw: ThunderboltOutputMeterMap.levels(outputWords.digital, level: dbW))
                        } else {
                            // Cards or table not known yet: strip i is
                            // software output i.
                            var outp = self.outputMeterLevels
                            for i in 0..<outp.count { outp[i] = dbW(64 + i) }
                            newOutput = outp
                        }

                        // If the FPGA input snapshot is unavailable or silent,
                        // use the active Core Audio capture stream. This keeps
                        // Input and Mixer hardware strips useful on cards whose
                        // meter DMA is absent, while preserving real FPGA peaks.
                        // Its channel n is host input n too.
                        if (hostInputs.max() ?? -60.0) <= -60.0,
                           let softwareInputs = self.hardwareSoftwarePeaks(self.meterDevice?.softwareInputPeaks()),
                           !softwareInputs.isEmpty {
                            // Core Audio's channel n is host channel n, not a bus
                            // slot: converter strips read it one to one.
                            if convertersMetered {
                                hostInputs = self.linearMeterLevels(
                                    from: softwareInputs, count: ThunderboltInputMeterMap.converterWordCount)
                                meterWords = ThunderboltInputMeterMap.Words(channels: [], digital: meterWords.digital)
                            } else {
                            hostInputs = self.linearMeterLevels(
                                from: softwareInputs, count: ThunderboltInputMeterMap.hostInputCount)
                            }
                        }
                        // Converters: 32 to 64 channels can change without a
                        // reconnect, so the arrays grow to the host channels in use.
                        if let needed = self.thunderboltInputMeterLayout?.converterLayout?.hostInputCount,
                           self.inputMeterLevels.count < needed {
                            self.inputMeterLevels += [Double](repeating: -60.0, count: needed - self.inputMeterLevels.count)
                            self.inputPeakHold += [Double](repeating: -60.0, count: max(0, needed - self.inputPeakHold.count))
                        }
                        newInput = ThunderboltInputMeterMap.stripLevels(
                            host: hostInputs, words: meterWords, count: self.inputMeterLevels.count)
                        if unitInputs == nil {
                            self.digitalInputMeterLevels = self.smoothMeterLevels(
                                \.digitalInputMeterLevels,
                                raw: ThunderboltInputMeterMap.digitalLevels(host: hostInputs, words: meterWords))
                        }
                        if let unitInputs {
                            newInput = unitInputs.analog.map(\.level)
                            self.digitalInputMeterLevels = self.smoothMeterLevels(
                                \.digitalInputMeterLevels, raw: unitInputs.digital.map(\.level))
                            over[.input] = unitInputs.overAnalog
                            over[.digitalInput] = unitInputs.overDigital
                        }
                        // Keep the clip flag on the same routed word as the Mixer strip.
                        if overSources.mixer, unitInputs == nil {
                            over[.input] = Self.cardMixerInputOvers(
                                meterWords, count: self.inputMeterLevels.count, isOver: isOver)
                        }
                        // Unit B (64 channels, a second Symphony I/O): its own
                        // strips read words 32-63 and 96-127.
                        over[.unitBInput] = self.updateUnitBMeters(
                            dB: dbW, isOver: isOver, pollCount: pollCount,
                            preferUnitRead: unitBOutputs != nil)

                        // The FPGA meter DMA is not available on every
                        // ThunderBridge FPGA revision and may be temporarily
                        // unavailable during a dext handoff. Maestro already
                        // has a Core Audio IOProc on this device, so use its
                        // host-playback peaks as a bounded fallback. This is
                        // also the correct source for SW Return because that
                        // strip represents host playback before the card mixer.
                        let softwarePeaks = self.hardwareSoftwarePeaks(self.meterDevice?.softwareOutputPeaks())
                        if let softwarePeaks, softwarePeaks.count >= 2 {
                            // Prefer the software source when the FPGA snapshot
                            // is all silence. Keep real FPGA values when present.
                            if unitOutputs != nil {
                                // The unit's reading stands.
                            } else if let outputWords {
                                // Only when the snapshot carries no playback at
                                // all; otherwise a silent strip is a true reading.
                                if (64..<128).allSatisfy({ dbW($0) <= -60.0 }) {
                                    let software = self.softwarePlaybackWordLevel(softwarePeaks)
                                    newOutput = ThunderboltOutputMeterMap.levels(
                                        outputWords.analog, count: self.outputMeterLevels.count, level: software)
                                    // Assigned, not smoothed again: this poll's
                                    // smoothing above started from the same levels.
                                    let digital = ThunderboltOutputMeterMap.levels(outputWords.digital, level: software)
                                    self.digitalOutputMeterLevels = zip(self.digitalOutputMeterLevels, digital).map(max)
                                }
                            } else if newOutput.max() ?? -60.0 <= -60.0 {
                                newOutput = self.linearMeterLevels(
                                    from: softwarePeaks, count: self.outputMeterLevels.count)
                            }
                        }
                        // Mixer meters: SW Return (Mix 1) L/R = playback 64/65;
                        // master outputs are two stereo pairs in the FPGA meter
                        // snapshot: mixer 1 at 128/129 and mixer 2 at 130/131.
                        // Keep these on the same smoothing path as the input/output
                        // strips. The FPGA writes the DMA snapshot asynchronously;
                        // assigning these words directly made a one-poll zero or
                        // torn value appear as an intermittent blink in Maestro.
                        if self.mixerMeterLevels.count >= 6 {
                            var rawMixer = Array(repeating: -60.0, count: self.mixerMeterLevels.count)
                            // Playback words 64/65 are the host signal before the
                            // card mixer's level/pan/mute; apply the strip's trims
                            // so the SW Return meters read as they do on USB.
                            // Each mixer's Software Return meters the pair
                            // chosen in its menu, not always playback 1-2.
                            func trimmed(_ dB: Double, _ gain: Double) -> Double {
                                gain <= 0 ? -60.0 : max(-60.0, dB + 20.0 * log10(gain))
                            }
                            rawMixer[4] = dbW(128); rawMixer[5] = dbW(129)
                            if self.mixerMeterLevels.count >= 8 {
                                rawMixer[6] = dbW(130); rawMixer[7] = dbW(131)
                            }
                            var mixerOvers: Set<Int> = []
                            for mixer in 0..<2 {
                                let trim = self.softwareReturnMeterGains[mixer]
                                let selected = self.mixerPreferences.integer(forKey: "mixerSoftwareReturnSource_\(mixer)")
                                let word = SoftwareReturnMeterGain.playbackWord(source: selected)
                                let source = max(0, min(self.softwareReturnPairCount - 1, selected))
                                let post = self.softwareReturnPostFaderGains[mixer]
                                for side in 0..<2 {
                                    let slot = mixer * 2 + side
                                    let gain = side == 0 ? trim.left : trim.right
                                    let masterGain = side == 0 ? post.left : post.right
                                    let index = source * 2 + side
                                    let peak = softwarePeaks.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                                    let hostDB = peak.flatMap { $0.isFinite ? Double($0) : nil } ?? -Double.infinity
                                    rawMixer[slot] = max(trimmed(dbW(word + side), gain),
                                                         trimmed(hostDB, gain))
                                    if rawMixer.indices.contains(4 + slot) {
                                        rawMixer[4 + slot] = max(rawMixer[4 + slot],
                                                                 trimmed(hostDB, masterGain))
                                    }
                                }
                                if isOver(word) { mixerOvers.insert(mixer * 2) }
                                if isOver(word + 1) { mixerOvers.insert(mixer * 2 + 1) }
                            }
                            for index in 4..<rawMixer.count where isOver(128 + index - 4) {
                                mixerOvers.insert(index)
                            }
                            if overSources.mixer { over[.mixer] = mixerOvers }
                            self.mixerMeterLevels = self.smoothMeterLevels(
                                \.mixerMeterLevels, raw: rawMixer)
                        }
                        // Raw-word diagnostic for empirical mapping confirmation (throttled).
                        if pollCount % 60 == 1 {
                            let nz = words.enumerated()
                                .filter { (($0.element >> 24) & 0xFF) > 4 }
                                .prefix(14)
                                .map { "[\($0.offset)]=\((($0.element) >> 24) & 0xFF)" }
                                .joined(separator: " ")
                            print("[MeterPoll] TB raw nonzero peaks: \(nz.isEmpty ? "(silence)" : nz)")
                        }
                    } else if holdLastLevels {
                        // A frame the driver would not hand over, with no audio
                        // client to fall back on: keep what is shown.
                        newInput = self.inputMeterLevels
                        newOutput = self.outputMeterLevels
                    } else {
                        var softwareDigitalOut: [Double]?
                        // FPGA meter DMA may be unavailable on this card revision.
                        // Preserve useful host-playback meters through the Core
                        // Audio IOProc while the device is actively streaming.
                        if allowMeterRead, tbAudioRunning,
                           let softwarePeaks = self.hardwareSoftwarePeaks(self.meterDevice?.softwareOutputPeaks()),
                           softwarePeaks.count >= 2 {
                            let softwareInputs = self.hardwareSoftwarePeaks(self.meterDevice?.softwareInputPeaks())
                            self.updatePort2ConverterSoftwareMeters(
                                inputPeaks: softwareInputs, outputPeaks: softwarePeaks)
                            if let softwareInputs,
                               !softwareInputs.isEmpty {
                                // Core Audio channel n is host input n: map it
                                // to the strips as the FPGA words are.
                                self.refreshThunderboltInputMeterWordsIfNeeded(pollCount: pollCount, device: tbDev)
                                if self.thunderboltInputMeterLayout?.converterLayout != nil {
                                    // Converters: host channel n is strip n.
                                    newInput = ThunderboltInputMeterMap.stripLevels(
                                        host: self.linearMeterLevels(
                                            from: softwareInputs, count: ThunderboltInputMeterMap.converterWordCount),
                                        words: ThunderboltInputMeterMap.Words(channels: [], digital: []),
                                        count: self.inputMeterLevels.count)
                                } else {
                                newInput = ThunderboltInputMeterMap.stripLevels(
                                    host: self.linearMeterLevels(
                                        from: softwareInputs, count: ThunderboltInputMeterMap.hostInputCount),
                                    words: self.thunderboltInputMeterWords,
                                    count: self.inputMeterLevels.count)
                                }
                            } else {
                                newInput = [Double](repeating: -60.0, count: self.inputMeterLevels.count)
                            }
                            self.refreshThunderboltOutputMeterWordsIfNeeded(pollCount: pollCount, device: tbDev)
                            if let outputWords = self.thunderboltOutputMeterWords {
                                let software = self.softwarePlaybackWordLevel(softwarePeaks)
                                newOutput = ThunderboltOutputMeterMap.levels(
                                    outputWords.analog, count: self.outputMeterLevels.count, level: software)
                                softwareDigitalOut = ThunderboltOutputMeterMap.levels(outputWords.digital, level: software)
                            } else {
                                newOutput = self.linearMeterLevels(
                                    from: softwarePeaks, count: self.outputMeterLevels.count)
                            }
                            let sources = [0, 1].map { mixer in
                                let pair = max(0, min(self.softwareReturnPairCount - 1, self.mixerPreferences.integer(forKey: "mixerSoftwareReturnSource_\(mixer)"))) * 2
                                guard pair + 1 < softwarePeaks.count else { return (-60.0, -60.0) }
                                return (
                                    SoftwareOutputMeterMap.dBFS(linearPeak: softwarePeaks[pair]),
                                    SoftwareOutputMeterMap.dBFS(linearPeak: softwarePeaks[pair + 1])
                                )
                            }
                            if self.mixerMeterLevels.count >= 4 {
                                var rawMixer = [Double](repeating: -60.0, count: self.mixerMeterLevels.count)
                                rawMixer[0] = sources[0].0; rawMixer[1] = sources[0].1
                                rawMixer[2] = sources[1].0; rawMixer[3] = sources[1].1
                                if self.mixerMeterLevels.count >= 8 {
                                    rawMixer[4] = sources[0].0; rawMixer[5] = sources[0].1
                                    rawMixer[6] = sources[1].0; rawMixer[7] = sources[1].1
                                }
                                self.mixerMeterLevels = self.smoothMeterLevels(
                                    \.mixerMeterLevels, raw: rawMixer)
                            }
                        } else {
                            let silence = [Double](repeating: -60.0, count: self.inputMeterLevels.count)
                            newInput = silence
                            newOutput = [Double](repeating: -60.0, count: self.outputMeterLevels.count)
                            self.mixerMeterLevels = [Double](repeating: -60.0, count: self.mixerMeterLevels.count)
                        }
                        self.inputPeakHold = [Double](repeating: -60.0, count: self.inputPeakHold.count)
                        self.outputPeakHold = [Double](repeating: -60.0, count: self.outputPeakHold.count)
                        self.digitalInputMeterLevels = [Double](repeating: -60.0, count: self.digitalInputMeterLevels.count)
                        self.digitalOutputMeterLevels = softwareDigitalOut.map {
                            self.smoothMeterLevels(\.digitalOutputMeterLevels, raw: $0)
                        } ?? [Double](repeating: -60.0, count: self.digitalOutputMeterLevels.count)
                        self.digitalInputPeakHold = [Double](repeating: -60.0, count: self.digitalInputPeakHold.count)
                        self.digitalOutputPeakHold = [Double](repeating: -60.0, count: self.digitalOutputPeakHold.count)
                    }
                } else if let caDev = (device as? CoreAudioDeviceConnection) ?? self.meterDevice {
                    // Fallback: software metering via CoreAudio IO proc.
                    // Input works (reads ADC samples), output is always -inf.
                    let inputPeaks = await Task.detached(priority: .userInitiated) {
                        caDev.getStreamMeterLevels(isInput: true)
                    }.value
                    let outputPeaks = await Task.detached(priority: .userInitiated) {
                        caDev.getStreamMeterLevels(isInput: false)
                    }.value
                    newInput = self.linearMeterLevels(from: inputPeaks, count: inputPeaks.count > 0 ? inputPeaks.count : self.inputMeterLevels.count)
                    newOutput = self.linearMeterLevels(from: outputPeaks, count: outputPeaks.count > 0 ? outputPeaks.count : self.outputMeterLevels.count)
                } else {
                    newInput = self.inputMeterLevels
                    newOutput = self.outputMeterLevels
                }

                pollCount += 1
                if pollCount % 200 == 1 {
                    let inMax = newInput.max() ?? -60.0
                    let outMax = newOutput.max() ?? -60.0
                    print("[MeterPoll] poll#\(pollCount): in=\(newInput.count)ch maxIn=\(String(format: "%.1f", inMax)) out=\(newOutput.count)ch maxOut=\(String(format: "%.1f", outMax)) tdm=\(self.tdmMeteringAvailable) swOut=\(self.tdmOutputMeteringUnavailable)")
                }
                // Smooth TDM meter levels: snap up immediately on new peaks, decay gradually
                // when readings drop. Prevents "flashing" caused by polling faster (~20fps)
                // than FPGA meter taps update (~25Hz), which returns stale/zero data between
                // firmware refresh cycles.
                if inputsRead {
                    self.inputMeterLevels = self.smoothMeterLevels(\.inputMeterLevels, raw: newInput)
                }
                self.outputMeterLevels = self.smoothMeterLevels(\.outputMeterLevels, raw: newOutput)
                self.updateMeterHolds(over: over)
                self.noteCardMeterPass(cardPass, since: pollStart)
                // 20 fps while the hardware answers; 1 Hz once it stops.
                //
                // Every cycle in the failed state is a round trip that can only
                // fail again, and at 20 fps that is 1,200 a minute. MEASURED
                // 2026-09-13 with the Symphony powered off for four minutes: 4,647
                // `getProperty: USB device not open` lines in the proxy log, which
                // buried the presence and reconnect lines that explain the outage.
                //
                // Recovery is still noticed inside a second, and the re-sync that
                // follows it is debounced at 5 s anyway (`lastRecoveryTime`), so
                // nothing downstream can tell the difference. Meters are already
                // frozen at their last values in this state — there is nothing on
                // screen for the faster cadence to update.
                // USB: the plan's pace (`USBMeterPlan`), 1 Hz while reads fail.
                let idle = self.usbLoss.isFailing && usbPlan?.active == true
                if let usbPlan, !idle {
                    try? await Task.sleep(for: usbPlan.interval)
                } else {
                    if idle {
                        try? await Task.sleep(for: .milliseconds(1000))
                    } else {
                        // A unit reply is shown when it arrives, not at the
                        // end of this 50 ms wait: the wait was up to a whole
                        // pass of extra delay behind the front panel.
                        self.unitMeterReplyArrived = false
                        // Timed from the start of the poll: counting ten 5 ms
                        // sleeps, each a little late, gave 16 a second, not 20.
                        // At least 10 ms is always left for the interface.
                        let pause: Duration = cardMetersShown == nil
                            ? .milliseconds(50) : .seconds(self.cardMeterFrames.longestPause)
                        let next = max(pollStart + pause, .now + .milliseconds(10))
                        await self.waitForNextMeterPoll(until: next, cardMeters: cardMetersShown)
                    }
                }
            }
        }
    }

    /// The Mixer page's pace, for diagnostics (`CardMeterStatistics`).
    @MainActor
    private func noteCardMeterPass(_ pass: (words: [UInt32]?, read: Duration?)?, since start: ContinuousClock.Instant) {
        guard let pass, selectedArea == .mixer, usbMeterWindowVisible() else {
            cardMeterStatistics = CardMeterStatistics()
            return
        }
        let read = pass.read ?? .zero
        let now = controlOnlyNow()
        cardMeterStatistics.pass(frames: cardMeterFrames.takeCount(), read: pass.read.map { $0 / .seconds(1) },
                                 work: (start.duration(to: .now) - read) / .seconds(1), now: now)
        if let line = cardMeterStatistics.tick(now: now) { noteMeterEvent(line) }
    }

    enum MeterWaitEnd { case deadline, unitReply, cardFrame }

    /// Whether the page on screen shows levels from the card's own words: the
    /// Mixer, converters, a second Symphony's inputs, and any page whose unit
    /// has not answered.
    @MainActor private func showsCardMeters(unitInputs: Bool, unitOutputs: Bool) -> Bool {
        guard usbMeterWindowVisible() else { return false }
        switch selectedArea {
        case .mixer: return true
        case .input: return !unitInputs || unitBOnCard || port2ConverterSection != nil
        case .output: return !unitOutputs || port2ConverterSection != nil
        default: return false
        }
    }

    /// The pause between two passes of the meter loop. It ends early when
    /// there is something new to show: a unit's reply, or, with `cardMeters`,
    /// a new frame in the card's buffer. Looking at that buffer copies the
    /// Mac's own memory and sends nothing to a unit. It is done off the main
    /// thread, because the driver may be busy with a command.
    @MainActor
    @discardableResult
    func waitForNextMeterPoll(until next: ContinuousClock.Instant,
                              cardMeters: ThunderboltDeviceConnection?) async -> MeterWaitEnd {
        while ContinuousClock.now < next, !unitMeterReplyArrived, !Task.isCancelled {
            if let cardMeters, cardMeterFrames.shouldLook(now: ProcessInfo.processInfo.systemUptime) {
                let words = await Task.detached(priority: .userInitiated) { cardMeters.readMeters() }.value
                // Kept even when the wait goes on: the next pass shows its peaks.
                let end = cardMeterFrames.look(words, now: ProcessInfo.processInfo.systemUptime)
                if let words { cardMeterWordsFound = words }
                if end {
                    return .cardFrame
                }
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return unitMeterReplyArrived ? .unitReply : .deadline
    }

    /// Software Return and Master as the Mac's own playback drives them.
    @MainActor private func playbackMixerLevels(_ peaks: [Float]) -> [Double] {
        var levels = [Double](repeating: -60.0, count: USBMixerMeters.slots)
        for mixer in 0..<2 {
            let source = self.mixerPreferences.integer(forKey: "mixerSoftwareReturnSource_\(mixer)")
            guard (0..<(peaks.count / 2)).contains(source) else { continue }
            let trim = self.softwareReturnMeterGains[mixer]
            for (side, gain) in [trim.left, trim.right].enumerated() {
                let peak = peaks[2 * source + side]
                levels[2 * mixer + side] = SoftwareOutputMeterMap.dBFS(linearPeak: peak * Float(gain))
                levels[4 + 2 * mixer + side] = USBMasterMeter.level(
                    unitMaster: -60.0, softwareReturnPeak: peak,
                    gain: self.usbMasterMeterGains[mixer])
            }
        }
        return levels
    }

    private static func louder(_ a: [Float]?, _ b: [Float]?) -> [Float]? {
        guard let a else { return b }
        guard let b, b.count == a.count else { return a }
        return zip(a, b).map(max)
    }

    /// Mixer page over USB: Software Return and Master about 60 times a second,
    /// from the helper's peaks of what the Mac plays. The unit is asked for
    /// nothing here; the meter loop adds what only the unit knows, and starts
    /// this again after it has ended.
    @MainActor private func startPlaybackMeters() {
        guard playbackMetersReady, playbackMeterTask == nil else { return }
        playbackMeterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let began = ContinuousClock.now
                guard let self else { return }
                guard self.playbackMetersReady, self.selectedArea == .mixer, self.usbMeterWindowVisible(),
                      let unit = self.device as? XPCDeviceConnection else { break }
                let peaks = await unit.getSoftwareOutputPeaks()
                guard !Task.isCancelled else { return }
                if let peaks, self.playbackMetersReady, self.selectedArea == .mixer {
                    self.shownPlaybackPeaks = Self.louder(peaks, self.shownPlaybackPeaks)
                    let levels = self.smoothMeterLevels(
                        \.mixerMeterLevels, raw: self.usbMixerMeters.between(software: self.playbackMixerLevels(peaks)))
                    if levels != self.mixerMeterLevels { self.mixerMeterLevels = levels }
                    self.updateMeterHolds(over: [:], session: self.controlOnlySession, mixerOnly: true)
                }
                try? await Task.sleep(until: max(began + .milliseconds(16), .now + .milliseconds(4)),
                                      tolerance: .milliseconds(1), clock: .continuous)
            }
            if !Task.isCancelled { self?.playbackMeterTask = nil }
        }
    }

    @MainActor private func stopPlaybackMeters() {
        playbackMeterTask?.cancel()
        playbackMeterTask = nil
        playbackMetersReady = false
        shownPlaybackPeaks = nil
    }

    func smoothMeterLevels(_ bank: KeyPath<AppState, [Double]>, raw: [Double]) -> [Double] {
        smoothMeterLevels(bank, raw: raw, session: controlOnlySession)
    }

    func smoothMeterLevels(_ bank: KeyPath<AppState, [Double]>, raw: [Double], session: ControlOnlySession) -> [Double] {
        let now = controlOnlyNow()
        let previousTime = meterUpdatedAt.updateValue(now, forKey: bank) ?? now
        let previous = self[keyPath: bank]
        if session.isActive(in: self) && previous.count != raw.count { return raw }
        return MeterFall.levels(previous: previous, raw: raw, elapsed: now - previousTime,
                                rate: meterFallSpeed.rate)
    }

    static func overChannels(_ readings: [MeterReading]) -> Set<Int> {
        Set(readings.indices.filter { readings[$0].isOver })
    }

    static func cardMixerInputOvers(_ words: ThunderboltInputMeterMap.Words, count: Int,
                                   isOver: (Int) -> Bool) -> Set<Int> {
        Set((0..<count).filter { index in
            if words.channels.isEmpty { return isOver(index) }
            guard words.channels.indices.contains(index), let word = words.channels[index] else { return false }
            return isOver(word)
        })
    }

    /// Stop meter polling.
    @MainActor
    func stopMeterPolling() {
        // A rebind can stop the old audio poll while USB Symphony 2 is live.
        if controlOnlyPair == nil { meterUpdatedAt.removeAll() }
        usbMeterStatistics = MeterReadStatistics()
        thunderboltMeterStatistics = MeterReadStatistics()
        unitInputMeterPending = false
        unitInputMeterStamp = .distantPast
        unitInputMeterDiscardFirst = true
        unitOutputMeterStamp = [:]
        unitOutputMeterContext = [:]
        meterPollingTask?.cancel()
        meterPollingTask = nil
        stopPlaybackMeters()
        usbHealthTask?.cancel()
        usbHealthTask = nil
        if controlOnlyPair == nil { clearDisplayedMeterHolds() }
    }

    // MARK: - USB health (0.9.26)

    /// Maestro's window is on screen: not hidden, not minimized, not covered.
    @MainActor
    static func mainWindowIsVisible() -> Bool {
        guard let app = NSApp as NSApplication?, !app.isHidden,
              let window = WindowDocumentBridge.currentWindow ?? app.mainWindow,
              !HelpWindow.contains(window) else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// A USB read succeeded. After a real loss (`USBLossDetector`) the unit
    /// is back at its defaults and everything the Mac owns is put back.
    @MainActor
    func noteUSBReadSucceeded() {
        usbLastReadOutcomeAt = Date()
        let lossBegan = usbLoss.failingSince
        guard usbLoss.succeeded() else { return }
        guard let xpcDev = device as? XPCDeviceConnection else { return }
        recoverUSBUnit(xpcDev, lossBegan: lossBegan)
    }

    /// Whether a USB restore for the current connection generation began
    /// after a loss that began at `lossBegan`: that restore (the connect
    /// restore of the replugged unit, normally) is the one for this return,
    /// and a recovery must not run a second. On 1140 a replug with Maestro
    /// open ran two full restores four seconds apart: the removal started a
    /// new generation whose discovery restored the unit, and the meter loop's
    /// loss (the helper had answered "no unit" while it was unplugged) ended
    /// with the first good read after it and restored it again.
    ///
    /// Only a restore that can still put the unit right counts: one that
    /// completed for this generation, is owed (it will run again), or is
    /// running now; and one that reached the unit (a read answered or a
    /// write landed, `XPCDeviceConnection.restoreReachedUnit`), since a
    /// restore that ran while the helper still had no unit open, and gave
    /// up, did nothing. The meter loop's own reads cannot show that: any
    /// good read ends the loss.
    @MainActor
    func usbRestoreCoversLoss(since lossBegan: Date?) -> Bool {
        guard let started = usbRestoreStarted, started.generation == unitAGeneration else { return false }
        let running = usbRestoreTask != nil
        guard usbRestoredGeneration == unitAGeneration || usbRestoreOwed || running else { return false }
        guard running || started.reachedUnit else { return false }
        guard let lossBegan else { return true }
        return started.at >= lossBegan
    }

    /// A USB read failed.
    @MainActor
    func noteUSBReadFailed(_ error: Error) {
        lastMeterPollWantedOutput = nil
        let now = Date()
        usbLastReadOutcomeAt = now
        let wasFailing = usbLoss.isFailing, wasLost = usbLoss.lost
        usbLoss.failed(USBLossDetector.failure(for: error), at: now)
        if !wasFailing { print("[MeterPoll] USB read failed, watching whether the unit went away: \(error)") }
        if usbLoss.lost, !wasLost {
            monitorMutesSettled = nil
            print("[MeterPoll] USB unit lost (\(error)); everything is put back when it answers again")
        }
    }

    /// The 1 Hz USB tick, for the life of the meter polling. It reads the unit
    /// once (the heartbeat) only when no meter read has in the last interval,
    /// and runs the owed restore and the volume keys' output, which used to
    /// run in every meter cycle and stopped with the meters. With no meter on
    /// screen the unit is asked this one question a second plus the front
    /// panel read (`startFrontPanelSync`: every 300 ms while Maestro's window
    /// is visible, once a second otherwise).
    @MainActor
    func startUSBHealthTick() {
        usbHealthTask?.cancel()
        usbHealthTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.usbHealthInterval else { return }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.usbHealthTick()
            }
        }
    }

    @MainActor
    func usbHealthTick() async {
        guard let xpcDev = device as? XPCDeviceConnection else { return }
        await refreshUSBRestoreHold(xpcDev)
        guard device === xpcDev else { return }
        guard isHardwareInitialized, tdmMeteringAvailable, !hardwareWritesSuspended else {
            if !isReconnecting { await releaseUnusedUSBRestoreHold(xpcDev) }
            if device === xpcDev, !hardwareWritesSuspended { await xpcDev.confirmDeferredMicPreUnlock() }
            return
        }
        let quiet = Date().timeIntervalSince(usbLastReadOutcomeAt)
        let interval = Double(usbHealthInterval.components.seconds)
            + Double(usbHealthInterval.components.attoseconds) / 1e18
        if quiet >= interval * 0.9 {
            do {
                _ = try await xpcDev.getProperty(PropertyAddress(selector: .meterData, scope: .input))
                // The unit's meter routing is InputAndMixer now.
                lastMeterPollWantedOutput = false
                noteUSBReadSucceeded()
            } catch {
                noteUSBReadFailed(error)
            }
        }
        guard device === xpcDev else { return }
        // A USB restore that did not finish, or a helper that restarted
        // under the app, is put right here; not while reads fail, when a
        // try would only fail and lengthen the retry pause.
        if !usbLoss.isFailing {
            await serviceHelperReconfigure(xpcDev)
            guard device === xpcDev else { return }
            serviceUSBRestore(xpcDev)
        }
        if !isReconnecting, !mixerPreferences.isWritable || converterRoutingSurface ||
            (!usbLoss.isFailing && usbRestoredGeneration == unitAGeneration && !usbRestoreOwed) {
            await releaseUnusedUSBRestoreHold(xpcDev)
        }
        if device === xpcDev { await xpcDev.confirmDeferredMicPreUnlock() }
        // The volume keys' output, where the helper now answering has not
        // been told it.
        await serviceKeyboardVolumeOutput()
    }

    /// The unit came back from a real loss: its mixers are at 0 dB, unmuted,
    /// its routing, speaker mode and mixer at defaults, so all of it is put
    /// back, always, as the original restored a returning unit's settings
    /// without asking (SymphonyIO::ApplySettingsToHardware).
    @MainActor
    func recoverUSBUnit(_ xpcDev: XPCDeviceConnection, lossBegan: Date? = nil) {
        // The restore of this connection that began after the loss began is
        // the one for it (`usbRestoreCoversLoss`). Its mute step has run on
        // the returned unit, so mute changes keep being saved.
        if usbRestoreCoversLoss(since: lossBegan ?? .distantFuture) {
            print("[Maestro] USB unit answers again; its restore for this connection already ran, not run twice")
            return
        }
        // A restore follows: nothing is saved until its mute step has run.
        monitorMutesSettled = nil
        // No mixer is routed until the restore has written them again.
        usbMixersWritten = nil
        usbSettingsRestored = nil
        tdmMeteringAvailable = true
        // Re-evaluate the firmware's output-meter verdict after a power
        // cycle rather than trusting the old latch.
        tdmOutputMeteringUnavailable = false
        tdmOutputEchoStreak = 0
        usbUnitMixerMetersSeen = false
        usbMixerMeters = USBMixerMeters()
        tdmOutputReplyLogged = false
        lastMeterPollWantedOutput = nil
        if unitAIdentityState == .pending {
            Task { await self.readCardTypes() }
        }
        let now = Date()
        guard usbRecoveryRestoreDueOrOwed(now: now) else { return }
        lastRecoveryTime = now
        // Like the reconnect path, leave a unit that has just appeared alone
        // until it has settled.
        let recoveryMixer = lastSelectedMixer
        Task { @MainActor [weak self] in
            guard let self, self.device === xpcDev else { return }
            let generation = self.unitAGeneration
            let restoreGenerationAtStart = self.usbIdentityRestoreGeneration
            // A failed connect already consumed its initial restore.
            // Retry identity before this ordinary recovery restore.
            self.retryFailedIdentityOnRecovery()
            if self.unitAIdentityState == .pending { await self.readCardTypes() }
            guard self.device === xpcDev, self.unitAGeneration == generation else { return }
            // Identity discovery owns the first restore. If this recovery
            // joined that pending discovery, do not replay the mixer again.
            if restoreGenerationAtStart != self.usbIdentityRestoreGeneration { return }
            let wait = Self.usbSettleRemaining(appearedAt: self.symphonyAppearedAt, now: Date())
            if wait > 0 { try? await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
            guard self.device === xpcDev, self.unitAGeneration == generation, !Task.isCancelled,
                  self.mixerPreferences.isWritable else { return }
            // A restore that began while this one waited (discovery's) is the
            // one for this return.
            if self.usbRestoreCoversLoss(since: now) { return }
            await self.restoreUSBMixerAfterRecovery(xpcDev, helperMixer: recoveryMixer)
        }
        deviceRecoveryCount += 1
        print("[Maestro] USB recovery detected — re-syncing mixer state (count: \(deviceRecoveryCount))")
    }

    // MARK: - Front Panel Sync

    private var frontPanelSyncTask: Task<Void, Never>?
    private var lastFrontPanelSpeakerPush: (output: KeyboardVolumeOutput, dB: Double)?

    /// Off only with `MAESTRO_FRONT_PANEL_SYNC=0`.
    static let frontPanelSyncEnabled: Bool =
        ProcessInfo.processInfo.environment["MAESTRO_FRONT_PANEL_SYNC"] != "0"

    /// How often the unit is asked what its front panel is doing. The original
    /// daemon polled continuously; this is deliberately gentle, and still fast
    /// enough that a turning encoder looks live.
    static let frontPanelSyncInterval: Duration = .milliseconds(300)
    /// The USB front panel read while no Maestro window is visible: nobody
    /// is watching the levels move, so once a second is enough to keep them
    /// current, and the unit is asked a third as often.
    static let frontPanelSyncHiddenInterval: Duration = .seconds(1)

    /// How long the USB front panel sync waits between reads.
    nonisolated static func usbFrontPanelSyncInterval(windowVisible: Bool) -> Duration {
        windowVisible ? frontPanelSyncInterval : frontPanelSyncHiddenInterval
    }

    /// Keep the on-screen speaker and headphone levels and mutes in step with
    /// the unit's front panel encoder (USB).
    ///
    /// Nothing on the unit notifies the host, so this asks it (`0x28`), as the
    /// original software did; see `FrontPanelSync` for the rules. One task for
    /// the life of the app: it idles while there is no USB unit, never reads a
    /// unit that is still starting up, and backs off when a read fails.
    @MainActor
    func startFrontPanelSync() {
        guard Self.frontPanelSyncEnabled, frontPanelSyncTask == nil else { return }
        frontPanelSyncTask = Task { @MainActor [weak self] in
            var sync = FrontPanelSync()
            var syncB = FrontPanelSync()
            var ownerA: ObjectIdentifier?
            var ownerB: ObjectIdentifier?
            var baselinePending = true
            var baselineBPending = true
            var observationEpoch: (wake: Int, recall: Int)?
            while !Task.isCancelled {
                guard let self else { return }
                guard !self.hardwareWritesSuspended, !self.isControlOnlyUnit, self.setupRecallDepth == 0,
                      self.connectionMode == .hardware, self.isHardwareInitialized,
                      let device = self.device else {
                    sync.reset(); syncB.reset()
                    baselinePending = true; baselineBPending = true
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                let epoch = (wake: self.wakeValidationGeneration, recall: self.setupRecallRevision)
                if ownerA != ObjectIdentifier(device) || observationEpoch?.wake != epoch.wake
                    || observationEpoch?.recall != epoch.recall {
                    observationEpoch = epoch
                    baselinePending = true; baselineBPending = true
                    sync.reset(); syncB.reset()
                    ownerA = ObjectIdentifier(device); ownerB = nil
                }
                let update: SymphonyIOParameterUpdates?
                let interval: Duration
                if let usb = device as? XPCDeviceConnection,
                   Self.usbSettleRemaining(appearedAt: self.symphonyAppearedAt, now: Date()) == 0 {
                    update = await usb.readParameterUpdates()
                    interval = Self.usbFrontPanelSyncInterval(windowVisible: Self.mainWindowIsVisible())
                } else if let thunderbolt = device as? ThunderboltDeviceConnection,
                          self.thunderboltHardwareResponsive, self.connectedUnit == nil {
                    // Same question, asked through the driver. A converter has
                    // no Symphony front panel to ask. Slower than USB: each read
                    // is a round trip on the link the driver also uses.
                    update = await thunderbolt.readParameterUpdates()
                    interval = Self.thunderboltFrontPanelSyncInterval
                } else {
                    sync.reset(); syncB.reset()
                    await MainActor.run {
                        if self.reportedClockSource != nil { self.reportedClockSource = nil }
                        if self.reportedClockLocked != nil { self.reportedClockLocked = nil }
                    }
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                // The clock source came with this read, whatever the reading's
                // rate says: on an external source with no signal the unit
                // reports a rate of 0, the reading is rejected below, and that
                // is exactly when the source must still be shown (found on
                // Daniel's unit 2026-11-20: Word Clock with nothing connected
                // left the status bar on "Internal"). Asked of the connection,
                // so a board input keeps its row and USB's cached value is used.
                if device === self.device {
                    let reported = (try? await device.getProperty(PropertyAddress(selector: .clockSource)))?.asUInt32
                    let key = reported.flatMap { ClockSourceMenu.decode($0) != nil ? $0 : nil }
                    let flag = (device as? ThunderboltDeviceConnection)?.lastExternalClockLocked
                    let locked = key.flatMap { k in flag.map { ClockSourceMenu.isLocked(sourceKey: k, externalClockLocked: $0) } }
                    await MainActor.run {
                        guard device === self.device else { return }
                        if self.reportedClockSource != key || self.reportedClockLocked != locked {
                            // In the diagnostics report as it happens, not only
                            // at the next five-second snapshot.
                            print("[Maestro] clock: source key=\(key.map { String(format: "0x%04x", $0) } ?? "none")"
                                + " unit lock flag=\(flag.map { $0 ? "locked" : "not locked" } ?? "none")"
                                + " status=\(locked.map { PortStatusMessage.clock(locked: $0) } ?? "not reported")")
                        }
                        if self.reportedClockSource != key { self.reportedClockSource = key }
                        if self.reportedClockLocked != locked { self.reportedClockLocked = locked }
                    }
                }
                guard let update else {
                    sync.reset(); syncB.reset()
                    try? await Task.sleep(for: .seconds(5))
                    continue
                }
                // The connection may have been replaced while the read was out.
                guard self.wakeValidationGeneration == epoch.wake,
                      self.setupRecallRevision == epoch.recall else { continue }
                if device === self.device {
                    (device as? XPCDeviceConnection)?.seedClockSource(reported: update.clockSource)
                    for change in sync.changes(for: update) {
                        guard device === self.device, !Task.isCancelled else { break }
                        await self.applyFrontPanelChange(change, isUserChange: !baselinePending, selection: update.selection)
                    }
                    baselinePending = false
                }
                // B shares this bounded owner/cadence; never spawn another timer.
                if !Task.isCancelled, self.connectionMode == .hardware, self.isHardwareInitialized,
                   self.thunderboltHardwareResponsive,
                   device === self.device, device is ThunderboltDeviceConnection,
                   self.portSelection.selection == .ports1And2, self.unitB?.setupComplete == true,
                   let b = self.unitBDevice as? ThunderboltUnitBConnection {
                    if ownerB != ObjectIdentifier(b) {
                        syncB.reset(); ownerB = ObjectIdentifier(b); baselineBPending = true
                    }
                    let bUpdate = await b.readParameterUpdates()
                    if device === self.device, b === self.unitBDevice,
                       self.portSelection.selection == .ports1And2, self.unitB?.setupComplete == true,
                       self.wakeValidationGeneration == epoch.wake,
                       self.setupRecallRevision == epoch.recall,
                       let bUpdate {
                        for change in syncB.changes(for: bUpdate) {
                            if case .micPreGain = change {
                                await self.applyFrontPanelChange(change, unit: .b, isUserChange: !baselineBPending)
                            }
                        }
                        baselineBPending = false
                    } else { syncB.reset() }
                } else {
                    syncB.reset(); ownerB = nil
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    static let thunderboltFrontPanelSyncInterval: Duration = .milliseconds(500)

    /// True when the serving ThunderBridge/PCIe driver predates build 132.
    /// Those builds do not consume the front panel's 0x28 report themselves, so
    /// the app must tell the Mac's volume and mute controls about a front-panel
    /// change, as 0.9.9 did. Unknown (not read yet) counts as new: pushing to a
    /// 132+ driver could reach the wrong unit's monitor (4ca8d90).
    var frontPanelNeedsHALEcho: Bool {
        transportType == .thunderbolt && servingDextBuild != nil
            && !SymphonyExtendedSelectors.supported(by: servingDextBuild)
    }

    @MainActor
    func applyFrontPanelChange(_ change: FrontPanelSync.Change, unit: DeviceUnit = .a,
                               isUserChange: Bool = true,
                               selection: SymphonyIOParameterUpdates.Selection? = nil) async {
        guard !hardwareWritesSuspended, setupRecallDepth == 0 else { return }
        switch change {
        case .micPreGain(let channel, let gain, _):
            guard channel >= 0, channel < InputChannelLogic.micPreChannelCount else { return }
            // Each physical unit owns its saved group offsets, regardless of the
            // visible page. Firmware already applied the hardware change.
            let store = unit == .b ? unitBChannelStateStore : channelStateStore
            var saved = store.load(ChannelStateStore.inputKey, as: [InputChannelState].self) ?? []
            let previous = saved.indices.contains(channel) ? saved[channel].gain : nil
            let gains = FrontPanelSync.applyGain(gain, channel: channel, to: &saved)
            if !gains.isEmpty { store.save(saved, for: ChannelStateStore.inputKey) }
            frontPanelMicPreRevision += 1
            frontPanelMicPreUpdate = FrontPanelMicPreUpdate(
                unit: unit, channel: channel, gain: gain, revision: frontPanelMicPreRevision)
            let channelState = saved.indices.contains(channel) ? saved[channel] : nil
            if isUserChange, previous != (channelState?.gain ?? gain) {
                showLevelOverlay(source: .micPre(channel: channel, state: channelState),
                                 level: channelState?.gain ?? gain, change: .frontPanel)
                markSetupEdited(.inputChannelSettings)
            }
            if let tb = device as? ThunderboltDeviceConnection {
                if SymphonyExtendedSelectors.supported(by: servingDextBuild) {
                    await tb.publishObservedMicGains(gains, port: unit.portByte)
                }
            }
        // Physical monitor changes edit the level and mute stored in the setup file.
        case .level(.speaker, let dB, _):
            if speakerLevel != dB {
                speakerLevel = dB
                if isUserChange {
                    showLevelOverlay(source: .speaker, level: dB, muted: speakerMuted, change: .frontPanel)
                    markSetupEdited(.monitorControls)
                }
            }
            if transportType != .thunderbolt || frontPanelNeedsHALEcho { scheduleSpeakerLevelPush(dB) }
        // Over USB a headphone that is the volume keys' output is passed on
        // to the Mac's control too, with the same wait as the speaker.
        case .level(.headphone1, let dB, _):
            if hp1Level != dB {
                hp1Level = dB
                if isUserChange {
                    showLevelOverlay(source: .headphone1, level: dB, muted: hp1Muted, change: .frontPanel)
                    markSetupEdited(.monitorControls)
                }
            }
            if unit == .a, isUserChange, let attenuation = MonitorLevelsAtConnect.attenuation(dB: dB) {
                sendUSBHeadphoneObservation(.headphone1, attenuation: UInt64(attenuation), muted: nil)
            }
            if transportType != .thunderbolt { scheduleSpeakerLevelPush(dB, output: .headphone1) }
        case .level(.headphone2, let dB, _):
            if hp2Level != dB {
                hp2Level = dB
                if isUserChange {
                    showLevelOverlay(source: .headphone2, level: dB, muted: hp2Muted, change: .frontPanel)
                    markSetupEdited(.monitorControls)
                }
            }
            if unit == .a, isUserChange, let attenuation = MonitorLevelsAtConnect.attenuation(dB: dB) {
                sendUSBHeadphoneObservation(.headphone2, attenuation: UInt64(attenuation), muted: nil)
            }
            if transportType != .thunderbolt { scheduleSpeakerLevelPush(dB, output: .headphone2) }
        case .level: break   // MicPre selections arrive as .micPreGain
        case .muteAll(let muted):
            // The front-panel firmware updates all three output mute states
            // together, including outputs at minimum and the speaker in Line
            // mode (`SymphonyIOFrontPanel.cpp:773-783`). Keep the app's own
            // MonitorOutputToggle rule for direct clicks, but mirror this
            // hardware event in every output's copy.
            let targets = SymphonyIORequestBuilder.MonitorOutput.allCases
            let changed = targets.contains { output in
                switch output {
                case .speaker: return speakerMuted != muted
                case .headphone1: return hp1Muted != muted
                case .headphone2: return hp2Muted != muted
                }
            }
            for output in targets {
                switch output {
                case .speaker: speakerMuted = muted
                case .headphone1:
                    if unit == .a, hp1Muted == muted { noteMonitorMute(.headphone1, muted: muted) }
                    hp1Muted = muted
                    if unit == .a, isUserChange {
                        sendUSBHeadphoneObservation(.headphone1, attenuation: nil, muted: muted)
                    }
                case .headphone2:
                    if unit == .a, hp2Muted == muted { noteMonitorMute(.headphone2, muted: muted) }
                    hp2Muted = muted
                    if unit == .a, isUserChange {
                        sendUSBHeadphoneObservation(.headphone2, attenuation: nil, muted: muted)
                    }
                }
            }
            if isUserChange, changed {
                switch selection {
                case .headphone1: showLevelOverlay(source: .headphone1, level: hp1Level, muted: muted, change: .frontPanel)
                case .headphone2: showLevelOverlay(source: .headphone2, level: hp2Level, muted: muted, change: .frontPanel)
                default: showLevelOverlay(source: .speaker, level: speakerLevel, muted: muted, change: .frontPanel)
                }
                markSetupEdited(.monitorControls)
            }
            // Driver build 132+ consumes the physical observation itself; no
            // echo through the card's selected-monitor HAL control. An older
            // driver knows nothing of a front-panel mute: Maestro reads that
            // control whenever the Mac's volume changes, so without the echo
            // the speaker flipped back to "unmuted" on screen while the unit
            // stayed muted (2026-11-13). Setting it sends the unit the state
            // it is already in.
            if frontPanelNeedsHALEcho, let device {
                Task { try? await device.setProperty(
                    PropertyAddress(selector: .outputMute), value: .bool(muted)) }
            }
        case .metersCleared:
            clearDisplayedMeterHolds()
        }
    }

    /// How long the speaker encoder must be still before its level is passed on
    /// to the Mac's volume control.
    static let frontPanelPushQuietInterval: Duration = .milliseconds(1500)
    @ObservationIgnored var frontPanelPushQuietInterval: Duration = AppState.frontPanelPushQuietInterval

    private var speakerPushGeneration = 0

    /// Tell the Mac's volume control about a level set on the front panel, once
    /// the encoder has been still for a while.
    ///
    /// The Mac's control has to learn the level: it is what the volume keys step
    /// from, and what the audio helper restores after a reconnect, which would
    /// otherwise bring back an older and possibly louder level. But setting it
    /// sends that level to the unit, so it must never happen while the encoder
    /// may still be turning. The first version pushed as soon as the unit's
    /// "change in progress" flag dropped, which it does between clicks; stale
    /// levels were written back mid-turn and the volume jumped around
    /// (2026-11-13). Each new front panel reading restarts the wait.
    @MainActor
    private func scheduleSpeakerLevelPush(_ dB: Double, output: KeyboardVolumeOutput = .speakers) {
        guard !hardwareWritesSuspended else { return }
        speakerPushGeneration += 1
        let generation = speakerPushGeneration
        let sourceDevice = device
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: self?.frontPanelPushQuietInterval ?? Self.frontPanelPushQuietInterval)
            guard let self, !self.hardwareWritesSuspended, generation == self.speakerPushGeneration, self.device === sourceDevice,
                  self.keyboardVolumeLevel(of: output)?.dB == dB,
                  self.lastFrontPanelSpeakerPush.map({ $0.output != output || $0.dB != dB }) ?? true else { return }
            if self.transportType != .thunderbolt {
                self.lastFrontPanelSpeakerPush = (output, dB)
                // Only the output the keys move is shown on the Mac's control.
                self.writeASPVolume(dB, output: output)
            } else if output == .speakers, self.frontPanelNeedsHALEcho {
                // Driver before build 132 (re-checked: a handover may have
                // happened during the wait). Its volume control is the
                // driver's own; setting the level through the connection
                // updates it, as 0.9.9 did.
                self.lastFrontPanelSpeakerPush = (output, dB)
                let attenuation = UInt32(max(0, min(64, -dB)))
                try? await self.device?.setProperty(
                    PropertyAddress(selector: .outputLevel), value: .uint32(attenuation))
            }
        }
    }

    // MARK: - ASP Volume Sync

    /// Find the "Symphony I/O : Maestro" ASP device and install CoreAudio property
    /// listeners for volume and mute changes. When the user presses media volume
    /// keys, the ASP handles them. This listener syncs those changes back to the
    /// Maestro app UI so the volume knob reflects the current hardware state.
    /// `adoptMacLevel` false: the device turned up after the connection
    /// was made (`retryASPVolumeSync`). The Mac's control may hold a level
    /// from before (it read -28 dB with the unit at -52, 2026-11-25), so it is
    /// given Maestro's level rather than the other way round.
    func startASPVolumeSync(adoptMacLevel: Bool = true) {
        // Tests never listen to or set a real device's volume, nor does the
        // background restore agent.
        guard !TestEnvironment.isRunningTests, !isControlOnlyUnit, !headlessRestore else { return }
        if transportType == .thunderbolt {
            // Thunderbolt: aspDeviceID was set to the ThunderBridge device in init().
            // Media keys change this device's volume directly — listen to VolumeDecibels.
            guard aspDeviceID != kAudioObjectUnknown else {
                print("[Maestro] TB volume sync: ThunderBridge device ID not set")
                return
            }
            print("[Maestro] TB volume sync: listening to ThunderBridge device \(aspDeviceID)")
        } else {
            // USB: find the ASP virtual device ("Symphony I/O : Maestro USB").
            // An ID from before is not reused: after Core Audio restarts (an
            // install does that) it names nothing, and listening to it left
            // the keys and Maestro's knob unlinked (2026-11).
            aspVolumeSyncRetryTask?.cancel()
            aspVolumeSyncRetryTask = nil
            aspVolumeAwaitingDevice = false
            removeASPListeners()
            aspDeviceID = kAudioObjectUnknown
            var propAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var dataSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject),
                &propAddress, 0, nil, &dataSize
            ) == noErr, dataSize > 0 else { retryASPVolumeSync(); return }

            let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
            var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
            guard AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &propAddress, 0, nil, &dataSize, &deviceIDs
            ) == noErr else { retryASPVolumeSync(); return }

            for devID in deviceIDs {
                var nameAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceNameCFString,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var name: CFString = "" as CFString
                var nameSize = UInt32(MemoryLayout<CFString>.size)
                if AudioObjectGetPropertyData(devID, &nameAddr, 0, nil, &nameSize, &name) == noErr,
                   (name as String) == Self.aspUSBDeviceName {
                    aspDeviceID = devID
                    break
                }
            }

            guard aspDeviceID != kAudioObjectUnknown else {
                print("[Maestro] ASP volume sync: '\(Self.aspUSBDeviceName)' device not found yet; looking again")
                retryASPVolumeSync()
                return
            }
            print("[Maestro] ASP volume sync: found device ID \(aspDeviceID)")
        }

        if adoptMacLevel {
            // Read initial volume.
            readASPVolume()
            readASPMute()
        } else {
            let sourceDevice = device
            Task { @MainActor [weak self] in
                guard let self, self.device === sourceDevice else { return }
                await self.giveMacVolumeMaestroLevel()
            }
        }

        installASPListeners()
    }

    /// The listeners on the Mac's volume and mute controls of `aspDeviceID`
    /// (a listen, never a write). The restore agent installs them too
    /// (`headlessStartRecordingMonitorChanges`) and removes them before its
    /// state is let go (`removeASPListeners`). What was added is recorded
    /// (`aspListeners`) and exactly that is removed; adding again for the
    /// same device adds nothing.
    func installASPListeners() {
        guard aspDeviceID != kAudioObjectUnknown else { return }
        if let current = aspListeners {
            if current.device == aspDeviceID { return }
            removeASPListeners()
        }
        // VolumeDecibels for Thunderbolt, VolumeScalar for USB/ASP; mute on
        // the output scope for both.
        let volumeSelector = transportType == .thunderbolt
            ? kAudioDevicePropertyVolumeDecibels
            : kAudioDevicePropertyVolumeScalar
        let context = Unmanaged.passRetained(ASPListenerContext(self))
        var added: [(address: AudioObjectPropertyAddress, proc: AudioObjectPropertyListenerProc)] = []
        for (selector, proc) in [(volumeSelector, aspVolumeChanged as AudioObjectPropertyListenerProc),
                                 (kAudioDevicePropertyMute, aspMuteChanged as AudioObjectPropertyListenerProc)] {
            let address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            if aspListenerHAL.add(aspDeviceID, address, proc, context.toOpaque()) == noErr {
                added.append((address, proc))
            }
        }
        aspListeners = ASPListenerRegistration(device: aspDeviceID, listeners: added, context: context)
    }

    /// Observe the standard HAL controls that a DAW edits on an installed 8MicPre
    /// (polarity, high-pass, input type, the input-scope gain and phantom). Installed only
    /// when a unit has the board, so rigs without it add no listeners or reads.
    /// A notification is only a prompt to read the driver's host-edit records
    /// sooner than the next health poll: the HAL element is a host input whose
    /// MicPre (unit A or B, any channel) depends on routing, so its value is
    /// never written to a strip here. The records are already resolved to a
    /// physical unit and channel by the driver (`MicPreDAWObservation`).
    @MainActor
    func startMicPreDAWSync() {
        stopMicPreDAWSync()
        // Card discovery can end after the restore agent let the unit go.
        guard !headlessWriteStop.isStopped else { return }
        guard transportType == .thunderbolt,
              cardLayout.slot2 == .micPre8 || unitBLayout?.slot2 == .micPre8,
              aspDeviceID != kAudioObjectUnknown else { return }
        let selectors: [AudioObjectPropertySelector] = [
            kAudioDevicePropertyPhaseInvert,
            kAudioDevicePropertyHighPassFilterSetting,
            kAudioDevicePropertyChannelNominalLineLevel,
            kAudioDevicePropertyVolumeDecibels,
            // dext 153: a DAW's 48V, shown on the button (display only).
            kAudioDevicePropertyPhantomPower,
        ]
        // Never the state itself: the restore agent's is let go at every
        // hand-over, and a notification after that read freed memory (1.0.3).
        let context = Unmanaged.passRetained(ASPListenerContext(self))
        var added: [(address: AudioObjectPropertyAddress, proc: AudioObjectPropertyListenerProc)] = []
        for element in 1...8 {
            for selector in selectors {
                let address = AudioObjectPropertyAddress(mSelector: selector,
                    mScope: kAudioObjectPropertyScopeInput,
                    mElement: AudioObjectPropertyElement(element))
                if aspListenerHAL.add(aspDeviceID, address, micPreDAWPropertyChanged, context.toOpaque()) == noErr {
                    added.append((address, micPreDAWPropertyChanged))
                }
            }
        }
        micPreDAWListeners = ASPListenerRegistration(device: aspDeviceID, listeners: added, context: context)
        micPreHALLogDevice = aspDeviceID
        micPreHALLogListeners = MicPreHALLog.install(device: aspDeviceID)
    }

    @MainActor
    func stopMicPreDAWSync() {
        micPreDAWRefreshTask?.cancel()
        micPreDAWRefreshTask = nil
        micPreDAWRefreshGate.cancel()
        if !micPreHALLogListeners.isEmpty, aspListenerHAL.deviceExists(micPreHALLogDevice) {
            MicPreHALLog.remove(micPreHALLogListeners, device: micPreHALLogDevice)
        }
        micPreHALLogListeners.removeAll()
        micPreHALLogDevice = kAudioObjectUnknown
        guard let registration = micPreDAWListeners else { return }
        micPreDAWListeners = nil
        removeListeners(registration, named: "8MicPre")
    }

    /// Coalesce a burst of HAL notifications (a fader drag, a DAW recall) into
    /// one selector-5 read, made off the main actor, then apply the records.
    @MainActor
    func scheduleMicPreDAWRefresh(objectID: AudioObjectID) {
        guard objectID == aspDeviceID, let tb = device as? ThunderboltDeviceConnection,
              let token = micPreDAWRefreshGate.begin() else { return }
        micPreDAWRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            let link = await Task.detached(priority: .utility) { tb.linkState() }.value
            guard let self else { return }
            // A cancelled task leaves a newer task's slot alone.
            guard self.micPreDAWRefreshGate.isCurrent(token) else { return }
            self.micPreDAWRefreshGate.finish(token)
            self.micPreDAWRefreshTask = nil
            guard !Task.isCancelled, (self.device as? ThunderboltDeviceConnection) === tb else { return }
            self.applyPhantomObservations(link)
        }
    }

    /// Read current volume from the synced audio device and update speakerLevel.
    func readASPVolume() {
        if transportType == .thunderbolt && (monitorDevice != .a || monitorSelectionTask != nil) { return }
        guard aspDeviceID != kAudioObjectUnknown else { return }
        // Skip if we just wrote — avoids feedback loop where our own write
        // triggers the listener which re-reads the same value.
        if Date().timeIntervalSince(aspWriteTimestamp) < 0.2 { return }

        if transportType == .thunderbolt {
            // Thunderbolt: read VolumeDecibels directly (-64..0 dB range)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeDecibels,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var dB: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(aspDeviceID, &addr, 0, nil, &size, &dB) == noErr {
                adoptObservedThunderboltMacVolume(Double(dB))
            }
        } else {
            // USB/ASP: read VolumeScalar and convert to dB
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var scalar: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(aspDeviceID, &addr, 0, nil, &size, &scalar) == noErr {
                // The plug-in's control is not linear in dB (libASPL's
                // pow-2 curve): `USBMacVolume` undoes it exactly.
                let dB = USBMacVolume.dB(forScalar: scalar)
                // Whose level the control holds (`macVolumeAdoption`). With
                // Speaker chosen in Line mode the helper ignored the change:
                // the Mac's control is put back to the speaker level, so the
                // next key press after leaving Line does not step from a
                // level that was never applied.
                switch currentMacVolumeAdoption() {
                case .level(let output): setKeyboardVolumeLevel(dB, of: output)
                case .legacySpeaker, .legacyHeadphone1: speakerLevel = dB
                case .putBack: if abs(dB - speakerLevel) > 0.5 { showSpeakerLevelOnMacVolume() }
                case .ignore: break
                }
            }
        }
    }

    /// Read current mute state from the ASP device and update speakerMuted.
    func readASPMute() {
        if transportType == .thunderbolt && (monitorDevice != .a || monitorSelectionTask != nil) { return }
        guard aspDeviceID != kAudioObjectUnknown else { return }
        if Date().timeIntervalSince(aspWriteTimestamp) < 0.2 { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(aspDeviceID, &addr, 0, nil, &size, &muted) == noErr {
            adoptObservedMacMute(muted != 0)
        }
    }

    /// ThunderBridge: the driver's volume control now reads `dB`. It holds
    /// the level of the output the Volume Keys move (`macVolumeAdoption`):
    /// that output's shown level follows, and is saved by its `didSet`
    /// (`noteMonitorLevel`). The window and the restore agent both come here
    /// from the control's listener.
    func adoptObservedThunderboltMacVolume(_ dB: Double) {
        switch currentMacVolumeAdoption() {
        case .level(let output): setKeyboardVolumeLevel(dB, of: output)
        case .legacyHeadphone1: hp1Level = dB
        case .legacySpeaker: speakerLevel = dB
        case .ignore, .putBack: break
        }
    }

    /// The Mac's mute control now reads `muted` (see above).
    func adoptObservedMacMute(_ muted: Bool) {
        // Whose mute the control holds (`macVolumeAdoption`).
        switch currentMacVolumeAdoption(mute: true) {
        case .level(let output): setKeyboardVolumeMute(muted, of: output)
        case .legacyHeadphone1: hp1Muted = muted
        case .legacySpeaker: speakerMuted = muted
        case .putBack: if muted != speakerMuted { writeMacMute(speakerMuted) }
        case .ignore: break
        }
    }

    private struct ObservedMonitorLevel: Equatable {
        let output: LevelOverlaySource
        let level: Double
        let muted: Bool

        func matches(_ other: Self) -> Bool {
            output == other.output && abs(level - other.level) <= 0.5 && muted == other.muted
        }

        static func source(for output: KeyboardVolumeOutput) -> LevelOverlaySource? {
            switch output {
            case .speakers, .mixer1Level: .speaker
            case .headphone1: .headphone1
            case .headphone2: .headphone2
            case .none: nil
            }
        }
    }

    private func rememberMacMonitorWrite(for output: KeyboardVolumeOutput, level: Double? = nil, muted: Bool? = nil) {
        guard let source = ObservedMonitorLevel.source(for: output),
              let current = keyboardVolumeLevel(of: output) else { return }
        lastMacMonitorWrite = .init(output: source, level: level ?? current.dB,
                                   muted: muted ?? current.muted)
    }

    private func observedMonitorLevels() -> [ObservedMonitorLevel] {
        [
            .init(output: .speaker, level: speakerLevel, muted: speakerMuted),
            .init(output: .headphone1, level: hp1Level, muted: hp1Muted),
            .init(output: .headphone2, level: hp2Level, muted: hp2Muted)
        ]
    }

    @MainActor
    func adoptMacMonitorChange(mute: Bool) {
        let previous = observedMonitorLevels()
        if mute { readASPMute() } else { readASPVolume() }
        guard initialSetupRestoreFinished, connectionMode == .hardware, isHardwareInitialized,
              !hardwareWritesSuspended, setupRecallDepth == 0, usbRestoreTask == nil else { return }
        for (before, after) in zip(previous, observedMonitorLevels()) where before != after {
            if let lastMacMonitorWrite, after.matches(lastMacMonitorWrite) { continue }
            if mute, let xpc = device as? XPCDeviceConnection,
               let settled = monitorMutesSettled, settled.connection === xpc,
               let configuration = settled.usbConfiguration {
                Task { @MainActor [weak self] in
                    // A configure can also move the Mac's control. Only retain
                    // a key change from the configuration we settled on.
                    guard await xpc.helperHeadphoneConfiguration() == configuration,
                          let self, self.device === xpc, self.monitorMutesSettled?.id == settled.id,
                          self.unitAGeneration == settled.generation, xpc.helperEpoch == settled.usbHelperEpoch
                    else { return }
                    switch after.output {
                    case .headphone1 where self.hp1Muted == after.muted:
                        self.saveUSBMonitorMute(xpc, .headphone1, muted: after.muted)
                    case .headphone2 where self.hp2Muted == after.muted:
                        self.saveUSBMonitorMute(xpc, .headphone2, muted: after.muted)
                    default: break
                    }
                }
            }
            // Like front-panel changes, Mac volume changes edit levels stored in the setup file.
            markSetupEdited(.monitorControls)
            if ContinuousClock.now >= macVolumeOverlayAfter {
                showLevelOverlay(source: after.output, level: after.level, muted: after.muted,
                                 change: transportType == .usb ? .maestroUSBVolume : .macVolume)
            }
        }
    }

    /// What a change of the Mac's volume or mute control means right now.
    private func currentMacVolumeAdoption(mute: Bool = false) -> MacVolumeAdoption {
        let output = keyboardVolumeOutput(for: .a)
        return Self.macVolumeAdoption(
            thunderbolt: transportType == .thunderbolt, servingBuild: servingDextBuild,
            helperOutdated: usbKeysMoveSpeakerOnly, output: output,
            settled: keyboardVolumeSettled(output), speakerMode: speakerOutputMode, mute: mute)
    }

    /// USB, Speaker chosen in Line mode: put the Mac's "Maestro USB" volume
    /// and mute back to the speaker's (the helper ignores both there).
    func showSpeakerLevelOnMacVolume() {
        guard transportType != .thunderbolt else { return }
        writeMacVolume(speakerLevel)
    }

    /// Write the current speakerLevel to the synced audio device.
    /// For USB: writes VolumeScalar to ASP so macOS Sound slider reflects the change.
    /// For Thunderbolt: no-op — ThunderboltDeviceConnection already writes VolumeDecibels
    /// directly, and the listener callback keeps the UI in sync.
    ///
    /// `output` is the output whose level changed: only the one chosen under
    /// Volume Keys › Audio Output is shown on the Mac's control (a helper
    /// before version 3 always moves the speakers).
    func writeASPVolume(_ dB: Double, output: KeyboardVolumeOutput = .speakers) {
        guard !isControlOnlyUnit else { return }
        if transportType == .thunderbolt {
            // ThunderboltDeviceConnection.setProperty already wrote VolumeDecibels
            // to this same device. Remember the value for its HAL notification.
            if ObservedMonitorLevel.source(for: keyboardVolumeOutput(for: .a)) == ObservedMonitorLevel.source(for: output) {
                rememberMacMonitorWrite(for: output, level: dB)
            }
            return
        }
        guard (usbKeysMoveSpeakerOnly ? .speakers : keyboardVolumeOutput(for: .a)) == output else { return }
        guard transportType != .usb || unitAIdentityState != .pending || usbKeysMoveSpeakerOnly else {
            print("[Maestro] Skipping Mac volume write for \(output) while USB unit A identity is pending")
            // The settle step gives the Mac's control the unit's own values.
            macVolumeOwedMaestroLevel = true
            return
        }
        writeMacVolume(dB)
    }

    private func writeMacVolume(_ dB: Double) {
        macVolumeWrites += 1
        guard !hardwareWritesSuspended else { return }
        guard aspDeviceID != kAudioObjectUnknown, transportType != .thunderbolt else { return }
        aspWriteTimestamp = Date()
        // The scalar libASPL turns back into exactly this level (its pow-2
        // curve; a linear (dB + 64) / 64 was louder: -52 dB played at -36).
        let scalar = USBMacVolume.scalar(forDB: dB)
        let targetID = aspDeviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = scalar
        if setUSBMacControl(targetID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr {
            let output = usbKeysMoveSpeakerOnly ? .speakers : keyboardVolumeOutput(for: .a)
            rememberMacMonitorWrite(for: output, level: USBMacVolume.dB(forScalar: scalar))
        }
    }

    /// Write mute state to the synced audio device.
    /// For Thunderbolt: no-op (same reason as writeASPVolume).
    func writeASPMute(_ muted: Bool, output: KeyboardVolumeOutput = .speakers) {
        guard !isControlOnlyUnit else { return }
        if transportType == .thunderbolt {
            guard monitorDevice == .a, monitorSelectionTask == nil else { return }
            if ObservedMonitorLevel.source(for: keyboardVolumeOutput(for: .a)) == ObservedMonitorLevel.source(for: output) {
                rememberMacMonitorWrite(for: output, muted: muted)
                // Also set the driver's Core Audio mute control, so macOS saves
                // the mute with the device and restores it within the driver's
                // start-up hold after a replug (it saved "unmuted" before, and
                // the speakers played for a few seconds; 2026-11-22 21:53).
                writeThunderboltMacMute(muted)
            }
            return
        }
        guard (usbKeysMoveSpeakerOnly ? .speakers : keyboardVolumeOutput(for: .a)) == output else { return }
        guard transportType != .usb || unitAIdentityState != .pending || usbKeysMoveSpeakerOnly else {
            print("[Maestro] Skipping Mac mute write for \(output) while USB unit A identity is pending")
            // The settle step gives the Mac's control the unit's own values.
            macVolumeOwedMaestroLevel = true
            return
        }
        writeMacMute(muted)
    }

    @MainActor
    func syncSettledUSBHeadphoneMute(_ output: KeyboardVolumeOutput, on xpc: XPCDeviceConnection) async {
        guard device === xpc, !hardwareWritesSuspended, keyboardVolumeSettled(output),
              keyboardVolumeSent?.epoch == xpc.helperEpoch,
              let settled = monitorMutesSettled, settled.connection === xpc,
              settled.generation == unitAGeneration, settled.usbHelperEpoch == xpc.helperEpoch,
              let configuration = settled.usbConfiguration, configuration.unitIdentity == unitAIdentity else { return }
        let headphone: MonitorMutesAtConnect.Output
        switch output {
        case .headphone1: headphone = .headphone1
        case .headphone2: headphone = .headphone2
        default: return
        }
        guard let muted = settled.usbMacMutes[headphone],
              keyboardVolumeLevel(of: output)?.muted == muted else { return }
        aspWriteTimestamp = Date()
        rememberMacMonitorWrite(for: output, muted: muted)
        await xpc.syncHeadphoneMuteAtConnect(configuration, index: headphone == .headphone1 ? 0 : 1,
                                             muted: muted)
    }

    @MainActor
    func writeMonitorPanelHeadphoneMute(_ output: MonitorMutesAtConnect.Output, muted: Bool) async {
        let source = device
        let settled = monitorMutesSettled
        let selector: AudioPropertySelector = output == .headphone1 ? .headphone1Mute : .headphone2Mute
        do {
            try await source?.setProperty(PropertyAddress(selector: selector), value: .bool(muted))
            if let xpc = source as? XPCDeviceConnection, device === xpc,
               let settled, settled.id == monitorMutesSettled?.id, settled.usbHelperEpoch == xpc.helperEpoch {
                recordMonitorMuteWritten(output, muted: muted)
            }
        } catch {
            print("[Maestro] ERROR: writeProperty \(selector) failed: \(error)")
        }
    }

    @MainActor
    func recordMonitorMuteWritten(_ output: MonitorMutesAtConnect.Output, muted: Bool) {
        // Callers have checked that unit A was the one written (the unit the
        // Mac's keys go to does not matter). Never a converter's store, and
        // over USB never the speaker, which the helper owns.
        guard connectedUnit == nil, converterSystem == nil, unitAIdentity != nil,
              connectionMode == .hardware, isHardwareInitialized, !hardwareWritesSuspended else { return }
        switch device {
        case let tb as ThunderboltDeviceConnection: tb.recordSavedMonitorMute(output, muted: muted)
        case let xpc as XPCDeviceConnection:
            if output != .speakers { saveUSBMonitorMute(xpc, output, muted: muted) }
        default: break
        }
    }

    private func writeThunderboltMacMute(_ muted: Bool) {
        macMuteWrites.append(muted)
        guard !hardwareWritesSuspended, let targetID = activeAudioDeviceID,
              targetID != kAudioObjectUnknown else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        // Always set, even when the control already shows this value: the
        // driver mirrors the unit's mute onto its control itself, and macOS
        // saves only what a client sets (diagnostics 2026-11-23 09-59: the
        // control showed muted, Maestro skipped, macOS restored "unmuted").
        var value: UInt32 = muted ? 1 : 0
        _ = AudioObjectSetPropertyData(targetID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }

    private func writeMacMute(_ muted: Bool) {
        guard !hardwareWritesSuspended else { return }
        guard aspDeviceID != kAudioObjectUnknown, transportType != .thunderbolt else { return }
        aspWriteTimestamp = Date()
        let targetID = aspDeviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = muted ? 1 : 0
        if setUSBMacControl(targetID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr {
            let output = usbKeysMoveSpeakerOnly ? .speakers : keyboardVolumeOutput(for: .a)
            if transportType == .usb {
                print("[Maestro] Mac mute control ← \(muted ? "muted" : "unmuted") for \(output)")
            }
            rememberMacMonitorWrite(for: output, muted: muted)
        }
    }

    /// USB: "Maestro USB" is not there yet. Maestro can start, or connect,
    /// before the audio plug-in has published it (an install restarts Core
    /// Audio and opens Maestro seconds later). Without it the volume keys
    /// never move Maestro's knob and Maestro's levels never reach the Mac's
    /// volume, until the next connection. Look again for a while.
    private func retryASPVolumeSync() {
        aspVolumeSyncRetryTask?.cancel()
        aspVolumeAwaitingDevice = true
        let sourceDevice = device
        aspVolumeSyncRetryTask = Task { @MainActor [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.device === sourceDevice,
                      self.transportType != .thunderbolt else { return }
                if self.linkLateASPDevice() { return }
            }
            print("[Maestro] ASP volume sync: '\(Self.aspUSBDeviceName)' still not found after 30 s; waiting for the Mac's device list to change")
        }
    }

    /// USB: link "Maestro USB" if the sync is waiting for it and it is there
    /// now. From the retry and from a change of the Mac's device list (the
    /// plug-in hides the device while the helper reports no unit).
    @discardableResult
    func linkLateASPDevice() -> Bool {
        guard aspVolumeAwaitingDevice, transportType != .thunderbolt,
              device is XPCDeviceConnection,
              CoreAudioDeviceConnection.deviceID(named: Self.aspUSBDeviceName) != nil else { return false }
        print("[Maestro] ASP volume sync: '\(Self.aspUSBDeviceName)' appeared after the connection")
        aspVolumeSyncRetryTask?.cancel()
        aspVolumeSyncRetryTask = nil
        startASPVolumeSync(adoptMacLevel: false)
        return true
    }

    /// USB, "Maestro USB" found late: the Mac's control may hold a level from
    /// before, so it is given the unit's own level and mute for the output the
    /// keys move (read from the unit, never a default or older cached value).
    /// Until the helper has been told that output (`keyboardVolumeSettled`)
    /// this is left to the settle step (`macVolumeOwedMaestroLevel`).
    @MainActor
    func giveMacVolumeMaestroLevel() async {
        guard transportType != .thunderbolt, aspDeviceID != kAudioObjectUnknown else { return }
        let output = usbKeysMoveSpeakerOnly ? .speakers : keyboardVolumeOutput(for: .a)
        guard usbKeysMoveSpeakerOnly || keyboardVolumeSettled(output) else {
            macVolumeOwedMaestroLevel = true
            return
        }
        macVolumeOwedMaestroLevel = false
        let sourceDevice = device
        await refreshAfterRecall()
        guard device === sourceDevice, aspDeviceID != kAudioObjectUnknown else { return }
        showKeyboardVolumeLevelOnMacVolume()
    }

    /// USB: put the level and mute Maestro shows for the output the keys
    /// move on the Mac's "Maestro USB" control. Until the helper has been
    /// told that output (`keyboardVolumeSettled`) nothing is written: that
    /// step sets the control itself.
    private func showKeyboardVolumeLevelOnMacVolume() {
        guard transportType != .thunderbolt else { return }
        let output = usbKeysMoveSpeakerOnly ? .speakers : keyboardVolumeOutput(for: .a)
        guard usbKeysMoveSpeakerOnly || keyboardVolumeSettled(output),
              let level = keyboardVolumeLevel(of: output) else { return }
        writeASPVolume(level.dB, output: output)
        writeASPMute(level.muted, output: output)
    }

    func stopASPVolumeSync() {
        aspVolumeSyncRetryTask?.cancel()
        aspVolumeSyncRetryTask = nil
        aspVolumeAwaitingDevice = false
        macVolumeOwedMaestroLevel = false
        removeASPListeners()
    }

    /// Remove the volume/mute listeners: exactly the ones added, from the
    /// device they were added to (not the current `aspDeviceID` or
    /// transport, which can have changed since). A device that has left
    /// Core Audio's device list took its listeners with it: nothing is asked
    /// of Core Audio about an object it has dropped (issue 70: the restore
    /// agent's device list stopped updating after a replug that removed
    /// listeners from the departed device). Either way the context stops
    /// reaching this state, so a late call does nothing.
    func removeASPListeners() {
        guard let registration = aspListeners else { return }
        aspListeners = nil
        removeListeners(registration, named: "Mac volume")
    }

    private func removeListeners(_ registration: ASPListenerRegistration, named name: String) {
        let context = registration.context
        context.takeUnretainedValue().state = nil
        guard aspListenerHAL.deviceExists(registration.device) else {
            // Left allocated: Core Audio may still hold the pointer.
            print("[Maestro] \(name) listeners: device \(registration.device) is gone; its listeners went with it")
            return
        }
        for listener in registration.listeners {
            _ = aspListenerHAL.remove(registration.device, listener.address, listener.proc, context.toOpaque())
        }
        // A call already under way on Core Audio's queue finishes with it first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { context.release() }
    }

    /// Parse raw USB meter data (UInt8 bytes) into dBFS array.
    /// Each byte is a linear 0-255 value representing signal level.
    private func parseMeterData(_ data: Data, into levels: inout [Double], count: Int) {
        for i in 0..<min(count, data.count) {
            let raw = data[i]
            if raw == 0 {
                levels[i] = -60
            } else {
                // Convert 0-255 linear to dBFS: 20 * log10(value / 255)
                let linear = Double(raw) / 255.0
                levels[i] = 20.0 * log10(max(linear, 0.0001))
            }
        }
    }

    /// Build a [Double] dBFS array from TDM hardware meter data.
    /// TDM meter data: 16-bit little-endian pairs per channel (64 bytes → 32 channels).
    /// Bits 0-13 = 14-bit level (0-16383), bit 15 = over/clip flag (0x8000).
    /// Evidence: SymphonyIO_Stream.cpp:563 — 20*log10(val/16383.0)
    /// Parse TDM meter data from firmware into dBFS levels.
    ///
    /// TDM layout for input/output (64 bytes = 32 words):
    ///   Board 1: words 0-15  (8 analog + 8 digital per AnalogOptical board)
    ///   Board 2: words 16-31 (8 analog + 8 digital)
    /// User-visible channels 1-8 = Board 1 analog (words 0-7)
    /// User-visible channels 9-16 = Board 2 analog (words 16-23)
    ///
    /// Mixer TDM (32 bytes = 16 words) has no board structure — linear layout.
    ///
    /// Evidence: `SymphonyIO.cpp` line 7010 — `SetBoardMeterData(true, rawTDMMeterData+16*nBrdIdx, 16)`
    /// Evidence: `SymphonyIOBoard_AnalogOptical.cpp` — 8 analog + 8 optical streams per board
    func tdmMeterReadings(from data: Data, count: Int, isInput: Bool, layout supplied: CardLayout? = nil) -> [MeterReading] {
        let layout = supplied ?? cardLayout
        if layout.isKnown {
            let analog = TDMMeterPayload.stripReadings(data, layout: layout, isInput: isInput).analog
            return Array(analog.prefix(count)) + Array(repeating: .silence, count: max(0, count - analog.count))
        }
        return (0..<count).map { index in
            let word = MeterSlotMap.analogWordIndex(channel: index, analogOnBoard0: 8,
                                                    twoBoards: data.count >= 64 && count > 8)
            return TDMMeterPayload.reading(data, word: word)
        }
    }

    // MARK: Software output meters (hardware output group proven absent)

    /// Re-read the app's persisted output routing for the software output meter
    /// model. Cheap (UserDefaults) but not free at 20 fps, so throttled to ~2 s.
    private func refreshSoftwareOutputRoutesIfNeeded(pollCount: Int) {
        guard softwareOutputRoutesPollStamp < 0 || pollCount < softwareOutputRoutesPollStamp
                || pollCount - softwareOutputRoutesPollStamp >= 40 else { return }
        softwareOutputRoutesPollStamp = pollCount
        softwareOutputRoutes = cachedOutputRouteMap()
    }

    /// Re-derive `thunderboltInputMeterWords` every ~2 s, and at once when the
    /// card layout changes. The table is the driver's board-order table with
    /// the saved Input Routing choices that `syncInputRoutingToHardware`
    /// writes over it (only when the cards were read this session, as there).
    func invalidateThunderboltInputMeterMap() {
        thunderboltInputMeterWordsPollStamp = -1
        thunderboltCaptureRoutesCache.removeAll()
    }

    /// Output Routing changed: read the output meter map again at the next poll.
    func invalidateThunderboltOutputMeterMap() {
        thunderboltOutputMeterWordsPollStamp = -1
        unitBOutputMeterWordsPollStamp = -1
    }

    @MainActor
    private func refreshThunderboltOutputMeterWordsIfNeeded(pollCount: Int, device tb: ThunderboltDeviceConnection) {
        let layout = cardLayout
        guard thunderboltOutputMeterWordsPollStamp < 0
                || pollCount < thunderboltOutputMeterWordsPollStamp
                || pollCount - thunderboltOutputMeterWordsPollStamp >= 40
                || thunderboltOutputMeterLayout != layout else { return }
        thunderboltOutputMeterWordsPollStamp = pollCount
        thunderboltOutputMeterLayout = layout
        // Converters: each strip meters what Output Routing plays on it, as
        // the original did (SymphonyPeripheralDeviceStream.cpp, the output side
        // of kMaestroPropertymAEstroStreamMeter asks GetRoutedToStream).
        if layout.converterLayout != nil {
            thunderboltOutputMeterWords = converterRoutingLayout.map {
                ThunderboltOutputMeterMap.Words(
                    analog: $0.outputMeterWords(converterRoutingEdits),
                    digital: [Int?](repeating: nil, count: digitalOutputMeterLevels.count))
            }
            return
        }
        // Unit A's table needs its cards and identity read (as the restore does).
        guard cardTableUnreadableReason() == nil else {
            thunderboltOutputMeterWords = nil
            return
        }
        thunderboltOutputMeterWords = ThunderboltOutputMeterMap.words(
            layout: layout, table: thunderboltOutputTable(for: tb, quiet: true), unitBActive: unitBOnCard,
            order: thunderboltDisplayOrder(unit: .a))
    }

    /// A level per meter word from Core Audio's playback peaks, for when the
    /// card's snapshot has none: word 64 + n is software output n. The card
    /// mixers' outputs cannot be measured this way and read as silence.
    /// `peaks` are already dBFS (`softwareOutputPeaks()`).
    func softwarePlaybackWordLevel(_ peaks: [Float]) -> (Int) -> Double {
        let levels = linearMeterLevels(from: peaks, count: peaks.count)
        let mixerBase = Int(ThunderboltCardRouting.mixerOutBase)
        // A card mixer's output cannot be measured this way: show its
        // Software Return source, as the Mixer page's fallback does.
        let pairs = softwareReturnPairCount
        let returns = [0, 1].map { max(0, min(pairs - 1, mixerPreferences.integer(forKey: "mixerSoftwareReturnSource_\($0)"))) * 2 }
        return { word in
            var channel = word - Int(ThunderboltCardRouting.pciOutBase)
            if word >= mixerBase, word < mixerBase + 4 {
                channel = returns[(word - mixerBase) / 2] + (word - mixerBase) % 2
            }
            guard channel >= 0, channel < levels.count else { return -60.0 }
            return levels[channel]
        }
    }

    /// Read the input group from the active Symphony I/O. Card-buffer words
    /// remain the per-poll fallback while this asynchronous XLink read is
    /// paced, in flight, unavailable or failed.
    @MainActor
    private func pollUnitInputMetersIfNeeded(pollCount: Int, device tb: ThunderboltDeviceConnection) {
        guard selectedArea == .input, usbMeterWindowVisible(), !hardwareWritesSuspended,
              CardMeterReadRule.readsUnit(
                  hardwareResponsive: thunderboltHardwareResponsive,
                  extensionSwapGrace: thunderboltExtensionSwapGraceActive,
                  pageVisible: usbMeterWindowVisible()),
              UnitOutputMeters.driverSupports(servingDextBuild) else {
            unitInputMeterDiscardFirst = true
            if CardMeterReadRule.shouldClearPendingUnitReply(
                pageVisible: selectedArea == .input && usbMeterWindowVisible()) {
                unitInputMeterPending = false
                unitInputMeterStamp = .distantPast
            }
            return
        }
        guard !unitInputMeterReadInFlight else {
            thunderboltMeterStatistics.skipped += 1
            return
        }
        let unit = DeviceUnit.a
        let layout = cardLayout
        guard layout.isKnown, layout.converterLayout == nil else {
            thunderboltMeterStatistics.skipped += 1
            return
        }
        let contextID = ObjectIdentifier(tb)
        let now = Date()
        let next = MeterPollPacing.nextStart(
            now: now.timeIntervalSinceReferenceDate,
            previousStart: unitInputMeterLastStart[unit]?.timeIntervalSinceReferenceDate,
            previousEnd: unitInputMeterLastEnd[unit]?.timeIntervalSinceReferenceDate,
            backoffUntil: (unitInputMeterRetryAfter[unit] ?? .distantPast).timeIntervalSinceReferenceDate)
        guard now.timeIntervalSinceReferenceDate >= next else {
            thunderboltMeterStatistics.skipped += 1
            return
        }
        unitInputMeterReadInFlight = true
        unitInputMeterLastStart[unit] = now
        let context = (unit, layout, contextID)
        thunderboltMeterStatistics.begin(group: "input")
        Task.detached(priority: .userInitiated) { [weak self] in
            let payload = try? tb.readUnitMeters(group: .input)
            let end = Date()
            await MainActor.run {
                guard let self else { return }
                self.unitInputMeterReadInFlight = false
                self.unitInputMeterLastEnd[unit] = end
                let valid = payload.map {
                    $0.count >= UnitOutputMeters.payloadLength
                        && !TDMMeterPayload.isSetupPacketEcho($0, group: SymphonyIOMeterGroup.input.rawValue, requestLength: 64)
                } ?? false
                self.thunderboltMeterStatistics.finish(success: valid, elapsed: end.timeIntervalSince(now))
                guard valid, let payload else {
                    self.unitInputMeterFailures[unit, default: 0] += 1
                    self.unitInputMeterRetryAfter[unit] = end.addingTimeInterval(
                        MeterPollPacing.backoff(consecutiveFailures: self.unitInputMeterFailures[unit] ?? 0))
                    self.unitInputMeterPending = false
                    return
                }
                self.unitInputMeterFailures[unit] = 0
                let activeLayout = context.0 == .b ? self.unitBLayout : self.cardLayout
                let activeConnection = (context.0 == .b ? self.unitBDevice : self.device).map { ObjectIdentifier($0) }
                guard self.selectedArea == .input, self.usbMeterWindowVisible(),
                      !self.hardwareWritesSuspended,
                      CardMeterReadRule.readsUnit(
                          hardwareResponsive: self.thunderboltHardwareResponsive,
                          extensionSwapGrace: self.thunderboltExtensionSwapGraceActive,
                          pageVisible: true),
                      UnitOutputMeters.replyBelongs(unit: context.0, layout: context.1,
                                                    connection: context.2, activeUnit: unit,
                                                    activeLayout: activeLayout, activeConnection: activeConnection) else { return }
                if self.unitInputMeterDiscardFirst {
                    self.unitInputMeterDiscardFirst = false
                    self.unitInputMeterPending = false
                    return
                }
                let readings = TDMMeterPayload.stripReadings(payload, layout: layout, isInput: true)
                self.unitInputMeterLevelsByUnit[unit] = UnitInputMeterLevels(
                    analog: readings.analog, digital: readings.digital,
                    overAnalog: Self.overChannels(readings.analog),
                    overDigital: Self.overChannels(readings.digital))
                self.unitInputMeterContext = context
                self.unitInputMeterStamp = end
                self.unitInputMeterPending = true
                self.unitMeterReplyArrived = true
            }
            await self?.continueUnitMeterReads(input: true, unit: unit, device: tb)
        }
    }

    /// Start the next unit read from the completion of the previous one, as
    /// the original's worker did (one pass after another with a 1 ms sleep).
    /// The display loop's own period would otherwise be added to every read.
    /// The poll functions apply every gate and the pacing rule again.
    @MainActor
    private func continueUnitMeterReads(input: Bool, unit: DeviceUnit, device tb: ThunderboltDeviceConnection) async {
        guard let polling = meterPollingTask, !polling.isCancelled else { return }
        let now = Date().timeIntervalSinceReferenceDate
        let delay = input
            ? MeterPollPacing.delayAfterCompletion(
                now: now,
                previousStart: unitInputMeterLastStart[unit]?.timeIntervalSinceReferenceDate,
                previousEnd: unitInputMeterLastEnd[unit]?.timeIntervalSinceReferenceDate,
                backoffUntil: (unitInputMeterRetryAfter[unit] ?? .distantPast).timeIntervalSinceReferenceDate)
            : MeterPollPacing.delayAfterCompletion(
                now: now,
                previousStart: lastUnitOutputMeterRead.start, previousEnd: lastUnitOutputMeterRead.end,
                // With two units the other one's turn comes next; the poll
                // function applies its own backoff.
                backoffUntil: shownSymphonyUnits.count > 1 ? 0
                    : (unitOutputMeterRetryAfter[unit] ?? .distantPast).timeIntervalSinceReferenceDate)
        if delay > 0 { try? await Task.sleep(for: .microseconds(Int(delay * 1_000_000) + 100)) }
        guard let current = meterPollingTask, current == polling, !current.isCancelled,
              (device as? ThunderboltDeviceConnection) === tb else { return }
        if input {
            pollUnitInputMetersIfNeeded(pollCount: 0, device: tb)
        } else {
            pollUnitOutputMetersIfNeeded(pollCount: 0, device: tb)
        }
    }

    @MainActor
    private func freshUnitInputMeterLevels() -> UnitInputMeterLevels? {
        guard selectedArea == .input, usbMeterWindowVisible(),
              thunderboltHardwareResponsive, !thunderboltExtensionSwapGraceActive,
              Date().timeIntervalSince(unitInputMeterStamp) < 0.5,
              let context = unitInputMeterContext else { return nil }
        // Only unit A's inputs are read from the unit (unit B's come from the card).
        let currentID = device.map { ObjectIdentifier($0) }
        guard UnitOutputMeters.replyBelongs(unit: context.0, layout: context.1,
                                            connection: context.2, activeUnit: .a,
                                            activeLayout: cardLayout,
                                            activeConnection: currentID) else {
            return nil
        }
        guard let levels = unitInputMeterLevelsByUnit[.a] else { return nil }
        let age = max(0, Date().timeIntervalSince(unitInputMeterStamp))
        let drop = meterFallSpeed.rate * age
        func decay(_ readings: [MeterReading]) -> [MeterReading] {
            readings.map { MeterReading(level: max(-60.0, $0.level - drop), isOver: $0.isOver) }
        }
        return UnitInputMeterLevels(
            analog: decay(levels.analog), digital: decay(levels.digital),
            overAnalog: levels.overAnalog, overDigital: levels.overDigital)
    }

    /// The Symphonys the Input and Output pages show: both while unit B is
    /// there to show.
    var shownSymphonyUnits: [DeviceUnit] { unitPickerVisible ? [.a, .b] : [.a] }

    /// The latest output meter read of either unit, which paces the next one.
    private var lastUnitOutputMeterRead: (start: TimeInterval?, end: TimeInterval?) {
        (unitOutputMeterLastStart.values.max()?.timeIntervalSinceReferenceDate,
         unitOutputMeterLastEnd.values.max()?.timeIntervalSinceReferenceDate)
    }

    /// Read the units shown on the Output page, one read at a time over both:
    /// two units take turns, so there is no more meter traffic than with one.
    /// The context captured before the worker starts is required again before
    /// its reply can be displayed.
    @MainActor
    private func pollUnitOutputMetersIfNeeded(pollCount: Int, device tb: ThunderboltDeviceConnection) {
        guard selectedArea == .output, !hardwareWritesSuspended,
              CardMeterReadRule.readsUnit(
                  hardwareResponsive: thunderboltHardwareResponsive,
                  extensionSwapGrace: thunderboltExtensionSwapGraceActive,
                  pageVisible: usbMeterWindowVisible()),
              UnitOutputMeters.driverSupports(servingDextBuild),
              !unitOutputMeterReadInFlight else {
            if selectedArea == .output { thunderboltMeterStatistics.skipped += 1 }
            if CardMeterReadRule.shouldClearPendingUnitReply(
                pageVisible: selectedArea == .output && usbMeterWindowVisible()) {
                unitOutputMeterStamp = [:]
                unitOutputMeterContext = [:]
            }
            return
        }
        let now = Date()
        guard let unit = MeterPollPacing.nextUnit(
            shown: shownSymphonyUnits,
            lastStart: unitOutputMeterLastStart.mapValues(\.timeIntervalSinceReferenceDate)) else {
            thunderboltMeterStatistics.skipped += 1
            return
        }
        let layout = unit == .b ? unitBLayout : cardLayout
        guard let layout, layout.isKnown, layout.converterLayout == nil else {
            thunderboltMeterStatistics.skipped += 1
            return
        }
        let bConnection = unit == .b ? unitBDevice as? ThunderboltUnitBConnection : nil
        guard unit == .a || bConnection != nil else {
            thunderboltMeterStatistics.skipped += 1
            return
        }
        let contextID: ObjectIdentifier = unit == .a ? ObjectIdentifier(tb) : ObjectIdentifier(bConnection!)
        let next = MeterPollPacing.nextStart(
            now: now.timeIntervalSinceReferenceDate,
            previousStart: lastUnitOutputMeterRead.start, previousEnd: lastUnitOutputMeterRead.end,
            backoffUntil: (unitOutputMeterRetryAfter[unit] ?? .distantPast).timeIntervalSinceReferenceDate)
        guard now.timeIntervalSinceReferenceDate >= next else {
            thunderboltMeterStatistics.skipped += 1
            return
        }
        unitOutputMeterReadInFlight = true
        unitOutputMeterLastStart[unit] = now
        let context = (unit, layout, contextID)
        thunderboltMeterStatistics.begin(group: "output")
        Task.detached(priority: .userInitiated) { [weak self] in
            let payload: Data?
            if unit == .a {
                payload = try? tb.readUnitOutputMeters()
            } else {
                payload = try? bConnection!.readUnitOutputMeters()
            }
            let end = Date()
            await MainActor.run {
                guard let self else { return }
                self.unitOutputMeterReadInFlight = false
                self.unitOutputMeterLastEnd[unit] = end
                self.thunderboltMeterStatistics.finish(success: payload != nil, elapsed: end.timeIntervalSince(now))
                if self.unitOutputMeterWindowDurations.isEmpty { self.unitOutputMeterWindowStart = now }
                self.unitOutputMeterWindowDurations.append(end.timeIntervalSince(now))
                if end.timeIntervalSince(self.unitOutputMeterWindowStart) >= 30 {
                    let sorted = self.unitOutputMeterWindowDurations.sorted()
                    let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
                    let worst = sorted.max() ?? 0
                    let medianText = String(format: "%.3f", median)
                    let worstText = String(format: "%.3f", worst)
                    print("[MeterPoll] reads=\(self.unitOutputMeterWindowDurations.count) median=\(medianText)s worst=\(worstText)s")
                    self.unitOutputMeterWindowStart = end
                    self.unitOutputMeterWindowDurations.removeAll(keepingCapacity: true)
                }
                guard let payload else {
                    let failures = (self.unitOutputMeterFailures[unit] ?? 0) + 1
                    self.unitOutputMeterFailures[unit] = failures
                    self.unitOutputMeterRetryAfter[unit] = end.addingTimeInterval(MeterPollPacing.backoff(consecutiveFailures: failures))
                    return
                }
                self.unitOutputMeterFailures[unit] = 0
                let activeLayout = context.0 == .b ? self.unitBLayout : self.cardLayout
                let activeConnection = (context.0 == .b ? self.unitBDevice : self.device).map { ObjectIdentifier($0) }
                guard self.selectedArea == .output, self.usbMeterWindowVisible(),
                      !self.hardwareWritesSuspended,
                      CardMeterReadRule.readsUnit(
                          hardwareResponsive: self.thunderboltHardwareResponsive,
                          extensionSwapGrace: self.thunderboltExtensionSwapGraceActive,
                          pageVisible: true),
                      UnitOutputMeters.replyBelongs(unit: context.0, layout: context.1,
                                                    connection: context.2,
                                                    activeUnit: self.shownSymphonyUnits.contains(unit) ? unit : .a,
                                                    activeLayout: activeLayout, activeConnection: activeConnection) else { return }
                if let levels = UnitOutputMeters.levels(payload: payload, layout: layout) {
                    self.unitOutputMeterLevelsByUnit[unit] = levels
                    self.unitOutputMeterStamp[unit] = Date()
                    self.unitOutputMeterContext[unit] = context
                    self.unitMeterReplyArrived = true
                }
            }
            await self?.continueUnitMeterReads(input: false, unit: unit, device: tb)
        }
    }

    /// Keep our last reading for 500 ms when a read fails. The 500 ms fallback
    /// is Maestro's rule. Apogee cleared a stream's meters after that interval.
    @MainActor
    private func freshUnitOutputMeterLevels(_ unit: DeviceUnit) -> UnitOutputMeters.Levels? {
        guard selectedArea == .output, usbMeterWindowVisible(),
              thunderboltHardwareResponsive, !thunderboltExtensionSwapGraceActive,
              shownSymphonyUnits.contains(unit), let stamp = unitOutputMeterStamp[unit],
              Date().timeIntervalSince(stamp) < 0.5,
              let context = unitOutputMeterContext[unit] else { return nil }
        let currentID = scope(unit).device.map { ObjectIdentifier($0) }
        guard UnitOutputMeters.replyBelongs(unit: context.0, layout: context.1,
                                            connection: context.2, activeUnit: unit,
                                            activeLayout: unit == .b ? unitBLayout : cardLayout,
                                            activeConnection: currentID) else { return nil }
        guard let levels = unitOutputMeterLevelsByUnit[unit] else { return nil }
        let age = max(0, Date().timeIntervalSince(stamp))
        let drop = meterFallSpeed.rate * age
        func decay(_ readings: [MeterReading]) -> [MeterReading] {
            readings.map { MeterReading(level: max(-60.0, $0.level - drop), isOver: $0.isOver) }
        }
        return UnitOutputMeters.Levels(
            analogReadings: decay(levels.analogReadings), digitalReadings: decay(levels.digitalReadings))
    }

    private func refreshThunderboltInputMeterWordsIfNeeded(pollCount: Int, device tb: ThunderboltDeviceConnection) {
        let layout = cardLayout
        guard thunderboltInputMeterWordsPollStamp < 0
                || pollCount < thunderboltInputMeterWordsPollStamp
                || pollCount - thunderboltInputMeterWordsPollStamp >= 40
                || thunderboltInputMeterLayout != layout else { return }
        thunderboltInputMeterWordsPollStamp = pollCount
        thunderboltInputMeterLayout = layout
        // Converters: each host input reads its bus slot's word (port * 32 +
        // slot), over both ports while 64 channels run.
        if let system = layout.converterLayout {
            thunderboltInputMeterWords = ThunderboltInputMeterMap.converterWords(system)
            return
        }
        let routes = thunderboltCaptureRoutes(unit: .a)
        thunderboltInputMeterWords = ThunderboltInputMeterMap.words(layout: layout, routes: routes)
    }

    /// The output routes the app has persisted, as destination byte -> source
    /// byte. Mirrors the encoding in `syncOutputRoutingToHardware` exactly, but
    /// READS ONLY -- nothing here touches the device.
    func cachedOutputRouteMap() -> [UInt8: UInt8] {
        guard let device = self.device else { return [:] }
        let id = device.identifier
        let cache = peripheralRoutingCache(direction: "output")
        guard let routes = cache.loadMulti(), !routes.isEmpty else { return [:] }
        let board1 = self.primaryBoardType
        let board2 = self.secondaryBoardType
        let swPairs = id.mode.channelCount / 2
        var map: [UInt8: UInt8] = [:]
        for (row, cols) in routes {
            for col in cols {
                guard let destByte = IOCardType.columnToRoutingByte(
                    col: col, isInput: false, board1: board1, board2: board2
                ) else { continue }
                let srcLeft: UInt8
                if let pair = TwoUnitOutputRouting.playbackPair(
                    unitARow: row, unitAPairs: swPairs, unitBActive: unitBOnCard) {
                    srcLeft = SymphonyIORoutingAddress.hostPlaybackBase(for: transportType ?? .usb) + UInt8(pair * 2)
                } else if row == swPairs {
                    srcLeft = SymphonyIORoutingAddress.mixer0Base
                } else if row == swPairs + 1 {
                    srcLeft = SymphonyIORoutingAddress.mixer1Base
                } else { continue }
                map[destByte] = srcLeft
                map[destByte &+ 1] = srcLeft &+ 1
            }
        }
        return map
    }

    /// Persisted USB pair selected as each mixer's Software Return source.
    /// Source IDs are pair indices: 0 = USB 1–2, ..., 7 = USB 15–16.
    private func cachedMixerSoftwareReturnSources() -> [Int] {
        [0, 1].map { mixer in
            max(0, min(7, self.mixerPreferences.integer(forKey: "mixerSoftwareReturnSource_\(mixer)")))
        }
    }

    /// Analog output levels from the proxy's per-USB-channel peaks, laid out
    /// through the same slot map as the hardware payload so a `.none` card
    /// degrades identically (MeterSlotMap falls back to 8 analog per board).
    private func softwareOutputLevels(peaks: [Float], count: Int) -> [Double] {
        var result = [Double](repeating: -60.0, count: count)
        let hasTwoBoards = count > 8
        let analogOnBoard0 = self.primaryBoardType.analogOutputChannels
        let mixerSources = cachedMixerSoftwareReturnSources()
        for i in 0..<count {
            let word = MeterSlotMap.analogWordIndex(
                channel: i, analogOnBoard0: analogOnBoard0, twoBoards: hasTwoBoards)
            let source = SoftwareOutputMeterMap.source(forWord: word, routes: softwareOutputRoutes)
            result[i] = SoftwareOutputMeterMap.level(
                for: source, usbPeaks: peaks,
                mixerSoftwareReturnSources: mixerSources)
        }
        return result
    }

    /// Digital output levels follow the routed sources, in board order.
    private func softwareDigitalOutputLevels(peaks: [Float]) -> [Double] {
        let mixerSources = cachedMixerSoftwareReturnSources()
        return MeterSlotMap.digitalWords(layout: cardLayout, isInput: false).map { word in
            guard let word else { return -60 }
            let source = SoftwareOutputMeterMap.source(forWord: word, routes: softwareOutputRoutes)
            return SoftwareOutputMeterMap.level(for: source, usbPeaks: peaks,
                                                mixerSoftwareReturnSources: mixerSources)
        }
    }

    /// Build a fresh [Double] dBFS array from Float32 mAEstroStreamMeter peaks.
    /// Returns a full-length array so @Observable detects the property assignment.
    /// Evidence: SymphonyIO_Stream.cpp:563 — m_aPeaks are already dBFS (20*log10(val/16383))
    /// Evidence: SymphonyIO_Stream.cpp:571 — silent channels store -INFINITY
    private func linearMeterLevels(from peaks: [Float], count: Int) -> [Double] {
        var result = [Double](repeating: -60.0, count: count)
        for i in 0..<min(count, peaks.count) {
            let peak = peaks[i]
            result[i] = (peak.isNaN || peak.isInfinite || peak < -60.0) ? -60.0 : Double(peak)
        }
        return result
    }

    // MARK: - Preset Save / Load (P3F-31)

    /// Snapshot the current device state into a `MaestroPreset`.
    ///
    /// Reads device properties via daemon IPC where available. Input channel states
    /// come from UserDefaults (per-channel reads are blocked on Symphony IO MKI — P3G-31).
    /// Properties unavailable on this hardware are left at preset defaults.
    ///
    /// Evidence: `og_source/maestro2/App/APDocument.m` — storeMaestroPreferenceFile:
    @MainActor
    private func makePreset(reading captureDevice: (any DeviceConnection)?) async -> MaestroPreset {
        var preset = MaestroPreset()

        // Output level + mute: kept in sync by volume key handler + loadMonitorState
        preset.outputLevel = speakerLevel
        preset.outputMuted = speakerMuted

        if let dev = captureDevice {
            // Output dim + sum-to-mono
            if let dim = (try? await dev.getProperty(PropertyAddress(selector: .outputDim)))?.asBool {
                preset.outputDimmed = dim
            }
            if let mono = (try? await dev.getProperty(PropertyAddress(selector: .outputSumToMono)))?.asBool {
                preset.outputSumToMono = mono
            }
            // Headphone 1 — use AppState values (synced from output tab/monitor panel)
            preset.hp1Level = hp1Level
            preset.hp1Muted = hp1Muted
            if let rid = (try? await dev.getProperty(PropertyAddress(selector: .headphone1RoutingID)))?.asUInt32 {
                preset.hp1RoutingID = rid
            }
            // Headphone 2 — use AppState values
            preset.hp2Level = hp2Level
            preset.hp2Muted = hp2Muted
            if let rid = (try? await dev.getProperty(PropertyAddress(selector: .headphone2RoutingID)))?.asUInt32 {
                preset.hp2RoutingID = rid
            }
            // Device settings
            // Per slot, as the daemon saved them. The optical format is read
            // through the direction the card has (an A16 IP has optical outputs
            // only), and only for a card with optical ports or coax jacks.
            for slot in 0..<2 {
                let card = cardLayout.card(atSlot: slot)
                let element = UInt32(slot)
                var fmt: UInt32?
                if card.hasOpticalPorts {
                    let selector: AudioPropertySelector = card.opticalFormatUsesInput ? .opticalInFormat : .opticalOutFormat
                    fmt = (try? await dev.getProperty(PropertyAddress(selector: selector, element: element)))?.asUInt32
                }
                var rep: UInt32?, mir: UInt32?
                if card.hasSPDIFCoax {
                    rep = (try? await dev.getProperty(
                        PropertyAddress(selector: .spdifReplaceID, scope: .input, element: element)))?.asUInt32
                    mir = (try? await dev.getProperty(
                        PropertyAddress(selector: .spdifMirrorID, scope: .output, element: element)))?.asUInt32
                }
                if slot == 0 {
                    if let fmt { preset.opticalInFormat = fmt }
                    if let rep { preset.spdifReplaceID = rep }
                    if let mir { preset.spdifMirrorID = mir }
                } else {
                    preset.slot2OpticalFormat = fmt
                    preset.slot2SPDIFReplaceID = rep
                    preset.slot2SPDIFMirrorID = mir
                }
            }
            if let pk = (try? await dev.getProperty(PropertyAddress(selector: .peakHoldMode)))?.asUInt32 {
                preset.peakHoldMode = pk
            }
            if let ov = (try? await dev.getProperty(PropertyAddress(selector: .oversHoldMode)))?.asUInt32 {
                preset.overHoldMode = ov
            }
            if let mb1 = (try? await dev.getProperty(PropertyAddress(selector: .metersShowInput, element: 1)))?.asUInt32 {
                preset.meterBank1Source = mb1
            }
            if let mb2 = (try? await dev.getProperty(PropertyAddress(selector: .metersShowInput, element: 2)))?.asUInt32 {
                preset.meterBank2Source = mb2
            }
        }

        // Input channel states from UserDefaults (device reads blocked on MKI — P3G-31)
        let store = channelStateStore
        if let states: [InputChannelState] = store.load(ChannelStateStore.inputKey) {
            preset.inputChannelStates = states
        }

        // Output channel states from UserDefaults (device reads blocked on MKI — P3G-31)
        if let states: [OutputChannelState] = store.load(ChannelStateStore.outputKey) {
            preset.outputChannelStates = states
        }

        // Mixer channel names (app-side labels, not hardware state — P3F-39)
        if let str = UserDefaults.standard.string(forKey: mixerNamesKey()),
           let names = try? JSONDecoder().decode([String].self, from: Data(str.utf8)) {
            preset.channelNames = names
        }

        return preset
    }

    // MARK: - Bundle Preset Save/Recall (daemon-native format)

    /// Save all current device state to an `.mst2` bundle (daemon-native format).
    ///
    /// Creates a macOS package bundle at `url` containing:
    /// - A device plist written by the daemon via `'AESP'`, capturing the full hardware
    ///   state: output/headphone levels, routing (RoutingSourceToIOBoard0/1/USBStream),
    ///   mixer faders/pans/mutes/solos, per-stream trim/refLevel/softLimit, and all other
    ///   device properties. This is identical to what the original Maestro 2 app saves.
    /// - `MaestroApp.plist` — app-level state (channel names, output level snapshot).
    ///
    /// Evidence: storeMaestroPreferenceFile (APMaestroFullViewWindow.m:445)
    ///           kmAEstroPropertyStorePreferenceFile = 'AESP' (mAEstro.h:1197)
    @MainActor
    func savePresetBundle(to url: URL, associateWithDocument: Bool = true) async throws {
        guard !isControlOnlyUnit else { throw DeviceConnectionError.notConnected }
        let editRevision = setupEditRevision
        // Core Audio can keep the ThunderBridge device around while the Symphony is off.
        let captureDevice = connectionMode == .disconnected ? nil : device
        if let connection = captureDevice as? ThunderboltDeviceConnection {
            if converterRoutingSurface {
                try saveConverterPresetBundle(to: url, connection: connection)
            } else {
                try await saveThunderboltPresetBundle(to: url, connection: connection)
            }
            if associateWithDocument {
                currentSetupURL = url
                setupDocumentEdited = setupEditRevision != editRevision
                WindowDocumentBridge.updateEditedState()
            }
            return
        }
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".maestro-\(UUID().uuidString).mst2", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }

        // 1. Ask daemon to write the full hardware state plist inside the bundle.
        //    The daemon uses 'AESP' (AudioObjectSetPropertyData) to write a file like
        //    "USBAudio_Symphony I_O_<UID>.plist". This goes through the Apogee HAL plugin
        //    which converts the CFString path to a C string and forwards to the daemon.
        //    Non-fatal: if the daemon can't write (HAL plugin missing, permission issue),
        //    we still save our own MaestroApp.plist so presets aren't empty.
        var wroteHardware = false
        if let conn = captureDevice as? CoreAudioDeviceConnection {
            let fileName = conn.getPreferenceFileName()
                ?? "USBAudio_Symphony_IO.plist"  // fallback if HAL plugin absent
            let plistURL = temporary.appendingPathComponent(fileName)
            do {
                try conn.storePreferenceFile(at: plistURL.path)
                wroteHardware = fm.fileExists(atPath: plistURL.path)
                if wroteHardware { print("[Maestro] savePresetBundle: daemon plist written to \(fileName)") }
            } catch {
                if fm.fileExists(atPath: plistURL.path) { try fm.removeItem(at: plistURL) }
                print("[Maestro] savePresetBundle: daemon AESP failed (\(error)) — saving app metadata")
            }
        } else {
            print("[Maestro] savePresetBundle: no CoreAudioDeviceConnection — daemon plist skipped")
        }

        // 2. Save app-level metadata alongside the daemon plist.
        //    This always runs regardless of daemon AESP success, ensuring the preset
        //    bundle is never empty. Contains all device state our app can read/write.
        let appMeta = await makePreset(reading: captureDevice)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let metaData = try encoder.encode(appMeta)
        try metaData.write(to: temporary.appendingPathComponent("MaestroApp.plist"))
        try SetupPackage.replace(at: url, with: temporary, preserveUnwrittenItems: !wroteHardware)
        print("[Maestro] savePresetBundle: bundle saved to \(url.lastPathComponent)")
        if associateWithDocument {
            currentSetupURL = url
            setupDocumentEdited = setupEditRevision != editRevision
            WindowDocumentBridge.updateEditedState()
        }
    }

    /// Load and apply an `.mst2` preset from disk, supporting both bundle and flat formats.
    ///
    /// **Bundle format** (directory): Passes the device plist path to the daemon via `'AERP'`.
    /// The daemon calls SetSettingsFromDictionary() + ApplySettingsToHardware(), restoring
    /// the full hardware state. Also reads `MaestroApp.plist` for channel names. Supports
    /// original Maestro 2 bundles created by the legacy app.
    ///
    /// **Flat format** (file): Applies via the existing `applyPreset()` path (our old format).
    ///
    /// Evidence: recallMaestroPreferenceFile (APMaestroFullViewWindow.m:497)
    ///           kmAEstroPropertyRecallPreferenceFile = 'AERP' (mAEstro.h:1199)
    ///           ONEv2DeviceController.cpp:3239–3331 — daemon recall implementation
    @MainActor
    @discardableResult
    func loadPresetBundle(from url: URL, associateWithDocument: Bool = true,
                          recallsMonitorLevels: Bool = true) async throws -> String? {
        guard !isControlOnlyUnit else { throw DeviceConnectionError.notConnected }
        guard !hardwareWritesSuspended else { throw DeviceConnectionError.notConnected }
        // A setup file from Apogee's Maestro 2 holds nothing this app can
        // apply, on any connection: say so instead of failing oddly or silently.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: url.path),
           PresetPackageKind.classify(fileNames: names) == .maestro2 {
            throw PresetOpenError.maestro2
        }
        guard setupRecallDepth == 0 else {
            throw DeviceConnectionError.transportError("A setup recall is already in progress.")
        }
        setupRecallDepth += 1
        setupRecallRevision &+= 1
        defer {
            setupRecallDepth -= 1
            setupRecallRevision &+= 1
            suppressMacVolumeOverlay()
        }
        var notice: String?
        if let connection = device as? ThunderboltDeviceConnection {
            if converterRoutingSurface {
                try await loadConverterPresetBundle(from: url, connection: connection)
            } else {
                try await loadThunderboltPresetBundle(from: url, connection: connection,
                                                      recallsMonitorLevels: recallsMonitorLevels)
            }
            if associateWithDocument {
                currentSetupURL = url
                setupDocumentEdited = false
                WindowDocumentBridge.updateEditedState()
            }
            return nil
        }
        if FileManager.default.fileExists(atPath: url.appendingPathComponent(ThunderboltPreset.fileName).path) {
            throw ThunderboltPreset.RecallError.unsupported("this hardware preset requires a ThunderBridge connection.")
        }
        if ConverterPreset.isBundle(url) { throw ThunderboltPreset.RecallError.unsupported(ThunderboltPreset.convertersOnlyReason) }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)

        if isDir.boolValue {
            // Bundle format — delegate hardware state recall to daemon
            let contents = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil)

            // Find the device plist (any .plist that isn't our app metadata)
            let devicePlist = contents.first(where: {
                $0.pathExtension == "plist" && $0.lastPathComponent != "MaestroApp.plist"
            })
            if let plist = devicePlist, let conn = device as? CoreAudioDeviceConnection {
                try conn.recallPreferenceFile(from: plist.path)
                // Give the daemon time to apply all settings before re-reading state.
                // The daemon call is synchronous in the HAL plugin dispatch but hardware
                // writes are USB round-trips that may take a few frames.
                try? await Task.sleep(for: .milliseconds(300))
                await refreshAfterRecall()
            } else if devicePlist == nil {
                print("[Maestro] loadPresetBundle: no device plist found in bundle — app-only recall")
            }

            if device == nil { usbSavedPlanChanged() }
            // Read app-level metadata (channel names)
            let metaURL = url.appendingPathComponent("MaestroApp.plist")
            var namesRestored = false
            if FileManager.default.fileExists(atPath: metaURL.path),
               let data = try? Data(contentsOf: metaURL),
               let meta = try? PropertyListDecoder().decode(MaestroPreset.self, from: data) {
                if !meta.channelNames.isEmpty,
                   let encoded = try? JSONEncoder().encode(meta.channelNames),
                   let str = String(data: encoded, encoding: .utf8) {
                    UserDefaults.standard.set(str, forKey: mixerNamesKey())
                    namesRestored = true
                }
            }
            // Over USB a package holds nothing else that is applied.
            if device is XPCDeviceConnection {
                notice = namesRestored ? PresetOpenError.usbNamesOnlyNotice : PresetOpenError.usbNothingNotice
            }
            print("[Maestro] loadPresetBundle: bundle loaded from \(url.lastPathComponent)")
        } else {
            // Flat format — our legacy single-file format
            let preset = try MaestroPreset.load(from: url)
            await applyPreset(preset)
            print("[Maestro] loadPresetBundle: flat preset loaded from \(url.lastPathComponent)")
        }
        viewReloadToken = UUID()
        if associateWithDocument {
            currentSetupURL = url
            setupDocumentEdited = false
            WindowDocumentBridge.updateEditedState()
        }
        return notice
    }

    /// Re-read hardware-tracked state into AppState after a daemon preset recall.
    ///
    /// The daemon has just applied a preset, which may have changed output level, mute,
    /// and other properties that AppState caches. Re-reading ensures the volume HUD,
    /// menu bar level indicator, and volume keys stay in sync with hardware.
    @MainActor
    func refreshAfterRecall() async {
        guard let dev = device else { return }
        let inLine = await Self.speakersInLine(dev, known: speakerOutputMode)
        if !inLine, let att = (try? await dev.getProperty(PropertyAddress(selector: .outputLevel)))?.asUInt32 {
            speakerLevel = -Double(att)
        }
        if !inLine, let muted = (try? await dev.getProperty(PropertyAddress(selector: .outputMute)))?.asBool {
            speakerMuted = muted
        }
        if let level = (try? await dev.getProperty(PropertyAddress(selector: .headphone1Level)))?.asUInt32 { hp1Level = -Double(level) }
        if let muted = (try? await dev.getProperty(PropertyAddress(selector: .headphone1Mute)))?.asBool { hp1Muted = muted }
        if let level = (try? await dev.getProperty(PropertyAddress(selector: .headphone2Level)))?.asUInt32 { hp2Level = -Double(level) }
        if let muted = (try? await dev.getProperty(PropertyAddress(selector: .headphone2Mute)))?.asBool { hp2Muted = muted }
    }

    /// Whether a preset's speaker, headphone and device settings are sent:
    /// only to a Symphony I/O on port 1 (converters on port 2 behind it do
    /// not change that).
    static func presetWritesSymphonySettings(connectedUnit: ConnectedUnit?) -> Bool {
        connectedUnit == nil
    }

    /// Apply a `MaestroPreset` to the current device and update AppState.
    ///
    /// Writes all preset fields to the device via daemon IPC. Updates AppState speaker
    /// level/mute immediately so the volume key handler stays in sync. Sets
    /// `viewReloadToken` to trigger `.task(id:)` view reloads.
    ///
    /// Evidence: `og_source/maestro2/App/Views/APMaestroFullViewWindow.m` lines 497-650
    @MainActor
    func applyPreset(_ preset: MaestroPreset) async {
        usbSavedPlanChanged()
        // Update AppState immediately so volume key + menu bar extra reflect new state
        speakerLevel = preset.outputLevel
        speakerMuted = preset.outputMuted

        if let dev = device {
            let writeAndReport: (PropertyAddress, PropertyValue) async -> Bool = { addr, value in
                do {
                    try await dev.setProperty(addr, value: value)
                    return true
                } catch {
                    print("[Maestro] applyPreset: \(addr.selector) write failed: \(error)")
                    return false
                }
            }
            // Output (the Mac's volume and mute: on converters the driver
            // gives these to Mixer 1).
            _ = await writeAndReport(PropertyAddress(selector: .outputLevel), .uint32(UInt32(max(0, -preset.outputLevel))))
            if await writeAndReport(PropertyAddress(selector: .outputMute), .bool(preset.outputMuted)) {
                recordMonitorMuteWritten(.speakers, muted: preset.outputMuted)
            }
        }

        // The rest are Symphony I/O commands: never to converters on port 1.
        if let dev = device, Self.presetWritesSymphonySettings(connectedUnit: connectedUnit) {
            let publish = usbPairEditCompletion()
            var selectorsWritten = true
            let write: (PropertyAddress, PropertyValue) async -> Void = { addr, value in
                do { try await dev.setProperty(addr, value: value) } catch {
                    if addr.selector == .headphone1RoutingID || addr.selector == .headphone2RoutingID {
                        selectorsWritten = false
                    }
                    print("[Maestro] applyPreset: \(addr.selector) write failed: \(error)")
                }
            }
            await write(PropertyAddress(selector: .outputDim), .bool(preset.outputDimmed))
            await write(PropertyAddress(selector: .outputSumToMono), .bool(preset.outputSumToMono))
            // HP1
            await write(PropertyAddress(selector: .headphone1Level), .uint32(UInt32(max(0, -preset.hp1Level))))
            do {
                try await dev.setProperty(PropertyAddress(selector: .headphone1Mute), value: .bool(preset.hp1Muted))
                recordMonitorMuteWritten(.headphone1, muted: preset.hp1Muted)
            } catch { print("[Maestro] applyPreset: headphone1Mute write failed: \(error)") }
            await write(PropertyAddress(selector: .headphone1RoutingID), .uint32(preset.hp1RoutingID))
            // HP2
            await write(PropertyAddress(selector: .headphone2Level), .uint32(UInt32(max(0, -preset.hp2Level))))
            do {
                try await dev.setProperty(PropertyAddress(selector: .headphone2Mute), value: .bool(preset.hp2Muted))
                recordMonitorMuteWritten(.headphone2, muted: preset.hp2Muted)
            } catch { print("[Maestro] applyPreset: headphone2Mute write failed: \(error)") }
            await write(PropertyAddress(selector: .headphone2RoutingID), .uint32(preset.hp2RoutingID))
            if selectorsWritten { publish?() }
            // Device settings
            for digital in PresetDigitalWrites.writes(for: preset, layout: cardLayout) {
                await write(digital.address, .uint32(digital.value))
                rememberDigitalSetting(digital.address.selector, slot: Int(digital.address.element),
                                       value: digital.value)
            }
            await refreshChannelNaming()
            await write(PropertyAddress(selector: .peakHoldMode), .uint32(preset.peakHoldMode))
            let overHold = MeterDisplaySettings.OverHoldMode.allCases
                .first { $0.wireValue == preset.overHoldMode }?.userFacingValue.wireValue
                ?? MeterDisplaySettings.OverHoldMode.twoSeconds.wireValue
            await write(PropertyAddress(selector: .oversHoldMode), .uint32(overHold))
            if preset.meterBank1SourceCaptured {
                await write(PropertyAddress(selector: .metersShowInput, element: 1), .uint32(preset.meterBank1Source))
            }
            if preset.meterBank2SourceCaptured {
                await write(PropertyAddress(selector: .metersShowInput, element: 2), .uint32(preset.meterBank2Source))
            }
        }

        // Restore input channel states to UserDefaults (applied by InputControlsView on reload)
        let store = channelStateStore
        if !preset.inputChannelStates.isEmpty {
            store.save(preset.inputChannelStates.enumerated().map { $0.element.recalled(identity: nil, boardSlot: 1, channel: $0.offset) }, for: ChannelStateStore.inputKey)
        }

        // Restore output channel states to UserDefaults (applied by OutputControlsView on reload)
        if !preset.outputChannelStates.isEmpty {
            store.save(preset.outputChannelStates, for: ChannelStateStore.outputKey)
        }

        // Restore mixer channel names to UserDefaults (P3F-39).
        // @AppStorage("mixerChannelNames") in MixerView observes UserDefaults — updates automatically.
        if !preset.channelNames.isEmpty,
           let data = try? JSONEncoder().encode(preset.channelNames),
           let str = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(str, forKey: mixerNamesKey())
        }

        // Trigger view reloads (.task(id: appState.viewReloadToken) re-runs on UUID change)
        viewReloadToken = UUID()
        print("[Maestro] applyPreset: applied \(preset.inputChannelStates.count) input channels, \(preset.channelNames.count) channel names, output level \(preset.outputLevel) dB")
    }
}
