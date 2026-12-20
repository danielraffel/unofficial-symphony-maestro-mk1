import Foundation

/// EXPERIMENT (64 channels, stage 2): the ThunderBridge port selection.
///
/// A two-port build of the driver publishes Apogee's original data-source
/// selector on the Core Audio device, on the input and the output side: Audio
/// MIDI Setup shows it as "Source", and macOS also offers it in Sound settings.
/// The two entries and their order are the original's
/// (`og_source/symphonymk1/ext/Symphony64/SymphonyAPI/SymphonyCommon.h:182`,
/// `Driver/Symphony64AudioEngine.cpp:38-93`), and the raw value is the entry's
/// index, which is the Core Audio data-source ID
/// (`kSymphonyPortSource*` in `SymphonyThunderbridgeShared.h`).
///
/// The names are not the original's ("Port 1: 32ch" / "Port 1-2: 64ch"), on
/// purpose: the macOS menu-bar Sound menu shows the selected entry's name in
/// place of the device name (Apple names its built-in sources after the
/// device, e.g. "MacBook Pro Speakers"), while Logic shows only the device
/// name. Naming the default entry after the device keeps "Symphony I/O:
/// ThunderBridge" on screen everywhere in normal use. A test checks `name`
/// against the driver's header. Inside Maestro the picker uses plain labels
/// (`pickerLabel`).
///
/// A released driver publishes no such selector, so none of this is shown.
public enum PortSelection: UInt32, CaseIterable, Sendable, Identifiable {
    /// One Symphony I/O (or converter chain) on port 1: channels 1-32.
    case port1 = 0
    /// Both ports: channels 1-32 are port 1, 33-64 are port 2.
    case ports1And2 = 1

    public var id: UInt32 { rawValue }

    /// The name the driver publishes and Audio MIDI Setup and the Sound menu
    /// show (`kSymphonyPortSourceName32` / `kSymphonyPortSourceName64`).
    public var name: String {
        switch self {
        case .port1: return "Symphony I/O: ThunderBridge"
        case .ports1And2: return "Symphony I/O: ThunderBridge 64"
        }
    }

    /// What Apogee's own software called the entry.
    public var apogeeName: String {
        switch self {
        case .port1: return "Port 1: 32ch"
        case .ports1And2: return "Port 1-2: 64ch"
        }
    }

    /// The sentence that ties the names back to Apogee's.
    public static var apogeeNamesSentence: String {
        "Apogee's software called these \"\(PortSelection.port1.apogeeName)\" "
            + "and \"\(PortSelection.ports1And2.apogeeName)\"."
    }

    /// What Maestro's own Ports picker says.
    public var pickerLabel: String {
        switch self {
        case .port1: return "32 channels"
        case .ports1And2: return "64 channels (two units)"
        }
    }

    /// The two grey lines under the picker.
    public static let explanationLines = [
        "32 channels: one Symphony I/O on ThunderBridge port 1.",
        "64 channels: adds a second unit on port 2 as channels 33–64.",
    ]

    /// The ⓘ popover next to the picker.
    public static var infoText: String {
        "In Audio MIDI Setup (Source) and the macOS Sound menu, these choices are named:\n"
            + "• \(PortSelection.port1.name) — 32 channels\n"
            + "• \(PortSelection.ports1And2.name) — 64 channels (two units)\n"
            + "\(apogeeNamesSentence)"
    }

    public static func infoText(convertersOnPort1: Bool) -> String {
        guard convertersOnPort1 else { return infoText }
        return "In Audio MIDI Setup (Source) and the macOS Sound menu, these choices are named:\n"
            + "• \(PortSelection.port1.name) — 32 channels\n"
            + "• \(PortSelection.ports1And2.name) — 64 channels (two units)\n"
            + "Converter DAW channels are listed for each unit in Device Settings."
    }

    public static func explanationLines(convertersOnPort1: Bool) -> [String] {
        guard convertersOnPort1 else { return explanationLines }
        return [
            "32 channels: the first converter port is active.",
            "64 channels: both converter ports are active and DAW channels are listed for each unit.",
        ]
    }

    /// The Help answer for the two-unit setup (HelpView). Nothing here may
    /// call the build a test or a beta: the same package becomes stable when
    /// it is promoted.
    public static var helpText: [String] {
        [
            "Connect the first Symphony I/O to ThunderBridge port 1 and the second unit to port 2. "
                + "Choose **64 channels (two units)** under **Ports** in Device Settings › Connection, "
                + "or pick **\(PortSelection.ports1And2.name)** in Audio MIDI Setup's **Source** menu "
                + "or the macOS Sound menu. **\(PortSelection.port1.name)** is the usual 32 channels. "
                + "With a Symphony I/O on port 1, the unit on port 2 is channels 33–64. With converters on port 1, "
                + "channels are counted unit by unit and Device Settings › Info lists them. \(apogeeNamesSentence)",
            "If the unit on port 2 hasn’t answered, audio stays at 32 channels. "
                + "When you choose 64 channels in Maestro and nothing is on port 2 (no clock), the choice returns to 32 within a few seconds and a message tells you what to check. "
                + "When port 2 has a clock but the unit isn’t ready yet, or 64 channels were already chosen when the ThunderBridge connected, Device Settings shows 64 channels while the driver looks for up to 10 minutes and 30 seconds. "
                + "If the search ends, the choice returns to 32 and a message tells you what to check. Choose 64 again to retry.",
        ]
    }

    public var channelCount: Int {
        switch self {
        case .port1: return 32
        case .ports1And2: return 64
        }
    }

    /// The selection a Core Audio data-source ID stands for. Nil for anything
    /// else, including the optical-format IDs of other elements.
    public init?(dataSourceID: UInt32?) {
        guard let dataSourceID, let value = PortSelection(rawValue: dataSourceID) else { return nil }
        self = value
    }
}

/// What Maestro shows for the port selection, kept in step with Core Audio.
///
/// The device is the only owner of the selection: Maestro writes the same
/// property Audio MIDI Setup writes and shows whatever the device reports,
/// whoever changed it. The driver may also change it by itself (a request for
/// 64 channels it has to refuse, or port 2 going away), which arrives here the
/// same way, together with the driver's reason.
public struct PortSelectionModel: Sendable, Equatable {
    /// The selection the device reports. Nil when it has no port selector
    /// (every released driver), and then nothing is shown.
    public private(set) var selection: PortSelection?
    /// Why 64 channels are not running although they were asked for, in the
    /// driver's words. Nil when there is nothing to say.
    public private(set) var notice: String?
    /// A choice made in Maestro that the device has not confirmed yet.
    public private(set) var pending: PortSelection?
    /// The driver keeps its last refusal or fallback until the ThunderBridge
    /// is reconnected, so a Maestro opened later would show a warning about a
    /// request made in an earlier session. When the first report this model
    /// receives already carries one, its audio word is kept here and that
    /// same, unchanged answer is not shown. A new request from Maestro, or
    /// any change in the driver's answer, clears it.
    private var inheritedProblemAudio: UInt32?
    private var hasReport = false
    public private(set) var supportsSearch = false
    public private(set) var driverSearching = false
    /// 64 channels were asked for in Maestro and the driver has not answered
    /// yet. Only such a request goes back to 32 at the first miss; 64 that was
    /// already set when the ThunderBridge connected keeps the driver's long
    /// search, so a second unit that powers up later is still found.
    private var requestedHere = false
    /// The first look on port 2 found nothing for Maestro's own request:
    /// write 32 (`fallBackTo32Requested`). Owner, 2026-12-20: picking 64 with
    /// one unit goes back to 32, as it did before build 160.
    public private(set) var fallBackDue = false
    /// Why that request went back to 32, shown under the picker until the
    /// next choice.
    private var fallBackNotice: String?
    /// 32 was written for that reason and the driver may still report its
    /// search until it reads it. The selector already says 32 then, so
    /// nothing is pending and the picker stays usable.
    private var fallingBack = false

    public init() {}

    /// Build 160 keeps the requested choice visible while its search is pending.
    public var displayedSelection: PortSelection? { supportsSearch && pending == .ports1And2 ? pending : selection }

    /// A pending driver search can be cancelled by choosing 32.
    public var canChoose: Bool { selection != nil && (pending == nil || (driverSearching && pending == .ports1And2)) }

    /// The device did not confirm the request in time: stop waiting.
    public mutating func requestExpired() {
        pending = nil
    }

    /// True when the picker should be shown at all.
    public var isAvailable: Bool { selection != nil }

    /// The user picked an entry in Maestro. Returns the data-source ID to write
    /// to the device, or nil when there is nothing to write (no selector, or
    /// the entry is the one already selected).
    public mutating func userChose(_ choice: PortSelection) -> UInt32? {
        guard canChoose, displayedSelection != choice else { return nil }
        pending = choice
        inheritedProblemAudio = nil   // whatever comes back now answers this request
        requestedHere = choice == .ports1And2
        fallBackDue = false
        fallBackNotice = nil
        fallingBack = false
        return choice.rawValue
    }

    /// The write to the device failed: nothing changed.
    public mutating func writeFailed() {
        pending = nil
        requestedHere = false
    }

    /// Maestro's own 64-channel request found nothing on port 2: the
    /// data-source ID for 32 to write, which also ends the driver's search.
    public mutating func fallBackTo32Requested() -> UInt32 {
        fallBackDue = false
        fallingBack = true
        pending = nil
        selection = .port1
        notice = fallBackNotice
        return PortSelection.port1.rawValue
    }

    /// The device's current data-source ID (read after a property-listener
    /// callback, or at connect) and the driver's port-2 state. Either can be
    /// nil: no selector, or a driver that does not report the state.
    public mutating func deviceReported(dataSourceID: UInt32?, state: SecondPortState?,
                                        card: String = PortStatusMessage.defaultCard,
                                        supportsSearch: Bool = false) {
        let wasSearching = driverSearching
        self.supportsSearch = supportsSearch && state?.search != nil && dataSourceID != nil
        driverSearching = self.supportsSearch && state?.search == .pending
        selection = PortSelection(dataSourceID: dataSourceID)
        guard let selection else {
            // No selector: back to a model that has seen nothing.
            pending = nil
            notice = nil
            inheritedProblemAudio = nil
            hasReport = false
            return
        }
        // Only "no clock": nothing on port 2, or it is off. A clock with the
        // link or the unit not ready yet keeps the driver looking, so a
        // second unit that is slow to answer does not cost two-unit owners 64.
        if requestedHere, driverSearching, let miss = state?.lastMiss, miss == .noClock {
            requestedHere = false
            fallBackDue = true
            fallBackNotice = miss.message
        }
        if selection == .ports1And2, state?.audioActive == true { requestedHere = false }
        if !driverSearching { fallingBack = false }
        if driverSearching {
            // HAL can echo the request before it publishes the new streams.
            self.selection = .port1
            // Going back to 32 (`fallBackTo32Requested`): the driver may
            // still report the search until it has read that write.
            if fallingBack {
                pending = nil
                notice = fallBackNotice
                hasReport = true
                return
            }
            pending = .ports1And2
            notice = nil
            inheritedProblemAudio = nil
            hasReport = true
            return
        }
        if self.supportsSearch, state?.search == .expired {
            if wasSearching || pending == .ports1And2 { notice = state?.lastMiss?.message }
            else if notice != state?.lastMiss?.message { notice = nil }
            self.selection = .port1
            pending = nil
            hasReport = true
            return
        }
        if pending == selection || wasSearching { pending = nil }
        let firstReport = !hasReport
        hasReport = true
        // The driver's explanation is only worth showing while 32 is what runs,
        // in plain words (the copied details keep the driver's own).
        if selection == .port1, let state, !state.audioActive {
            let problem = state.plainProblemText(card: card)
            if firstReport, problem != nil, pending == nil { inheritedProblemAudio = state.audio }
            if inheritedProblemAudio != state.audio { inheritedProblemAudio = nil }
            notice = fallBackNotice ?? (inheritedProblemAudio == nil ? problem : nil)
            // A refusal is the answer to the pending request.
            if state.audioRefused || state.audioFellBack { pending = nil }
        } else {
            inheritedProblemAudio = nil
            notice = nil
        }
    }
}

extension PortSelectionModel {
    /// 64 channels are selected, or a switch to 64 is being tried.
    public var sixtyFourSelected: Bool { selection == .ports1And2 || pending == .ports1And2 }
}

/// What Device Settings › Connection shows around the Ports picker. At 32 channels port 2 is
/// off and nothing is looked at, so there is nothing to report about it: the
/// picker, its explanation and, after a refused request, the plain reason once
/// under the picker. The port-2 detail rows
/// appear only while 64 channels are selected and actually running. The copied
/// details keep everything (`SecondPortState.reportLines`).
public struct PortsPresentation: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public var label: String
        public var value: String
    }

    public static let switchingText = "Looking for a unit on port 2…"

    /// Build 160 shows the 64-channel request while it searches. With an
    /// older driver the menu shows 32 until port 2 starts carrying audio.
    public var shownSelection: PortSelection
    /// True while a switch to 64 is being tried: the menu is disabled and a
    /// spinner shows next to it.
    public var isChecking: Bool

    /// The line under the picker: switching, or why 64 is not running.
    public var statusLine: String?
    /// True when `statusLine` is the reason a request was refused. The view
    /// then draws it as a warning; as grey caption text it read like part of
    /// the explanation above it.
    public var statusIsRefusal: Bool
    /// The rows after the picker.
    public var rows: [Row]

    public init(model: PortSelectionModel, state: SecondPortState, convertersOnPort1: Bool = false) {
        let selection = model.selection
        let switching = model.pending == .ports1And2
            || (selection == .ports1And2 && model.pending == nil && !state.audioActive)
        let running = selection == .ports1And2 && model.pending == nil && state.audioActive
        isChecking = switching
        shownSelection = switching ? (model.supportsSearch ? .ports1And2 : .port1) : (selection ?? .port1)
        if switching {
            statusLine = Self.switchingText
            statusIsRefusal = false
        } else if selection == .port1 {
            statusLine = model.notice
            statusIsRefusal = model.notice != nil
        } else {
            statusLine = nil
            statusIsRefusal = false
        }
        rows = running
            ? [Row(label: SecondPortState.notInUseLabel,
                   value: convertersOnPort1 ? SecondPortState.convertersInUseValue : SecondPortState.port2InUseValue)]
                + state.port2DetailRows.map { Row(label: $0.label, value: $0.value) }
            : []
    }
}
