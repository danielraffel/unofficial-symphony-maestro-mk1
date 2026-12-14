import CoreAudio
import Foundation
import os
import MaestroCore
import MaestroDevice

/// "Maestro moved the Mac's sound output from the Symphony to the built-in
/// device because the Symphony was unplugged" (the window's removed-default
/// recovery, `AppState.handleHardwareDeviceListChanged`). Kept in Maestro's
/// own defaults domain, so the background restore agent reads what the
/// window wrote. Devices are named by their Core Audio UID, never by an
/// AudioDeviceID (those change with every coreaudiod restart).
///
/// Stored under `OutputReturn.markerKey` as a dictionary:
/// `builtInUID` (String), `symphonyUID` (String), `driverNonce` (16 hex
/// digits, absent when unknown) and `movedAt` (Date).
struct OutputReturnMarker: Equatable {
    var builtInUID: String
    var symphonyUID: String
    /// The ThunderBridge driver instance the Symphony was on when it was
    /// unplugged. A replug starts a new instance (the driver's start nonce
    /// is set in `init`); the same instance means it never went away.
    var driverNonce: UInt64?
    var movedAt: Date

    var plist: [String: Any] {
        var value: [String: Any] = ["builtInUID": builtInUID, "symphonyUID": symphonyUID, "movedAt": movedAt]
        // Hex text: a UInt64 above Int64.max is not a property-list integer.
        if let driverNonce { value["driverNonce"] = String(format: "%016llx", driverNonce) }
        return value
    }

    init(builtInUID: String, symphonyUID: String, driverNonce: UInt64?, movedAt: Date = Date()) {
        self.builtInUID = builtInUID
        self.symphonyUID = symphonyUID
        self.driverNonce = driverNonce
        self.movedAt = movedAt
    }

    init?(plist: Any?) {
        guard let value = plist as? [String: Any],
              let builtIn = value["builtInUID"] as? String, !builtIn.isEmpty,
              let symphony = value["symphonyUID"] as? String else { return nil }
        var nonce: UInt64?
        if let text = value["driverNonce"] as? String {
            guard let parsed = UInt64(text, radix: 16) else { return nil }
            nonce = parsed
        }
        self.init(builtInUID: builtIn, symphonyUID: symphony, driverNonce: nonce,
                  movedAt: value["movedAt"] as? Date ?? .distantPast)
    }
}

/// Putting the Mac's sound output back on the Symphony after Maestro itself
/// moved it away (Daniel, 2026-12-13): "if Thunderbolt was selected and then
/// I unplugged and then replugged, it would go back to Thunderbolt. But if I
/// switched to MacBook and then switched to something different manually,
/// it would stay on that even when I replugged it."
///
/// The rule, the same in the window and the background restore agent:
/// - the marker is written only by the window's removed-default recovery,
///   for a ThunderBridge Symphony that really left (not a coreaudiod restart);
/// - it is cleared, with no switch, as soon as any Maestro process sees the
///   default output become anything but that built-in device;
/// - when a ThunderBridge Symphony returns live, whichever process owns the
///   unit uses it once (`applyOnSymphonyReturn`): the output goes back to the
///   Symphony only when the auto-switch preference is on and the default
///   output is still exactly the marker's built-in device. Either way the
///   marker is cleared.
/// Only the default output is set, as the window's auto-switch does: never
/// the alert output, the Mac's volume or its sample rate.
@MainActor
final class OutputReturn {
    /// Everything asked of Core Audio, so tests never touch the Mac's output.
    struct System {
        var defaultOutputUID: () -> String?
        var setDefaultOutput: (_ uid: String) -> Bool
        /// Adds a listener for default-output changes; the token removes it.
        var addDefaultOutputListener: (_ handler: @escaping @MainActor () -> Void) -> AnyObject?
        var removeDefaultOutputListener: (_ token: AnyObject) -> Void

        /// Inert while tests run (no Core Audio read, set or listener).
        nonisolated static var live: System {
            if TestEnvironment.isRunningTests {
                return System(defaultOutputUID: { nil }, setDefaultOutput: { _ in false },
                              addDefaultOutputListener: { _ in nil }, removeDefaultOutputListener: { _ in })
            }
            return System(
                defaultOutputUID: {
                    CoreAudioDeviceConnection.deviceUID(of: CoreAudioDeviceConnection.currentDefaultOutputDevice())
                },
                setDefaultOutput: { uid in
                    guard let id = CoreAudioDeviceConnection.deviceID(forUID: uid) else { return false }
                    return CoreAudioDeviceConnection.setDefaultOutputDevice(id)
                },
                addDefaultOutputListener: { handler in
                    let listener = DefaultOutputListener(handler)
                    return listener.add() ? listener : nil
                },
                removeDefaultOutputListener: { token in (token as? DefaultOutputListener)?.remove() })
        }
    }

    static let markerKey = "outputMovedFromSymphony"
    /// The window's "switch to Symphony when connected" preference (default on).
    static let autoSwitchKey = "autoSwitchToSymphony"

    let defaults: UserDefaults
    let system: System
    private var listener: AnyObject?
    /// Every decision, at notice level: in the agent through
    /// `AppState.restoreNote` (category restore-agent, and
    /// ~/Library/Logs/Maestro/restore-agent.log), in the window in the
    /// category "output". Tests replace it.
    var note: (String) -> Void = OutputReturn.log

    nonisolated static let outputLog = Logger(subsystem: "com.danielraffel.maestro", category: "output")

    nonisolated static func log(_ message: String) {
        let line = "output return: \(message)"
        if AppState.restoreAgentProcess {
            AppState.restoreNote(line)
        } else {
            outputLog.notice("\(line, privacy: .public)")
            print("[Maestro] \(line)")
        }
    }

    init(defaults: UserDefaults = .standard, system: System = .live) {
        self.defaults = defaults
        self.system = system
    }

    /// Read what another Maestro process wrote (the window and the agent
    /// share this domain).
    private func synchronize() {
        if defaults === UserDefaults.standard { CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication) }
    }

    var marker: OutputReturnMarker? {
        synchronize()
        return OutputReturnMarker(plist: defaults.object(forKey: Self.markerKey))
    }

    var autoSwitchOn: Bool { defaults.object(forKey: Self.autoSwitchKey) as? Bool ?? true }

    var watching: Bool { listener != nil }

    func record(_ marker: OutputReturnMarker) {
        defaults.set(marker.plist, forKey: Self.markerKey)
        synchronize()
        note("marker recorded: Maestro moved the output from \(marker.symphonyUID) to \(marker.builtInUID)"
             + " (driver \(marker.driverNonce.map { String($0, radix: 16) } ?? "unknown")); it goes back when the Symphony returns")
        refreshWatching()
    }

    func clear(_ reason: String) {
        guard defaults.object(forKey: Self.markerKey) != nil else { return }
        defaults.removeObject(forKey: Self.markerKey)
        synchronize()
        note("marker cleared: \(reason)")
    }

    enum Decision: Equatable {
        case none
        /// Another Symphony returned: the marker waits for its own.
        case keep(String)
        case clearOnly(String)
        case switchBack(OutputReturnMarker)
    }

    /// What a ThunderBridge Symphony (`returningUID`) returning live on
    /// driver instance `returningNonce` does with the marker. A switch needs
    /// the marker's own Symphony, and a driver instance known on both sides
    /// and different (a replug starts a new instance): an instance that
    /// cannot be read is no proof that the Symphony left, and such a marker
    /// is cleared so that it never lingers.
    nonisolated static func decide(marker: OutputReturnMarker?, autoSwitch: Bool, currentDefaultUID: String?,
                                   returningUID: String, returningNonce: UInt64?) -> Decision {
        guard let marker else { return .none }
        guard returningUID == marker.symphonyUID else {
            return .keep("another ThunderBridge device returned (\(returningUID), not \(marker.symphonyUID))")
        }
        guard let moved = marker.driverNonce else {
            return .clearOnly("driver instance unknown at the move; no proof the Symphony left")
        }
        guard let returningNonce else {
            return .clearOnly("driver instance of the returning Symphony unknown; no proof it left")
        }
        if moved == returningNonce {
            return .clearOnly("same driver instance as at the move (\(String(moved, radix: 16))); the Symphony never left")
        }
        guard autoSwitch else { return .clearOnly("preference off (Automatically switch to Symphony when connected)") }
        guard let currentDefaultUID, currentDefaultUID == marker.builtInUID else {
            return .clearOnly("not built-in any more: the output is \(currentDefaultUID ?? "unknown"), not \(marker.builtInUID)")
        }
        return .switchBack(marker)
    }

    /// A ThunderBridge Symphony (`symphonyUID`) has returned and its endpoint
    /// is live: use the marker once. True when the output was moved back.
    @discardableResult
    func applyOnSymphonyReturn(symphonyUID: String, nonce: UInt64?) -> Bool {
        let decision = Self.decide(marker: marker, autoSwitch: autoSwitchOn, currentDefaultUID: system.defaultOutputUID(),
                                   returningUID: symphonyUID, returningNonce: nonce)
        defer { refreshWatching() }
        switch decision {
        case .none:
            return false
        case .keep(let reason):
            note("marker kept: \(reason)")
            return false
        case .clearOnly(let reason):
            clear(reason)
            return false
        case .switchBack(let marker):
            clear("used")
            let moved = system.setDefaultOutput(symphonyUID)
            note(moved ? "switched back: default output \(marker.builtInUID) → \(symphonyUID)"
                       : "switch back FAILED: the default output could not be set to \(symphonyUID); it stays \(marker.builtInUID)")
            return moved
        }
    }

    /// The default output changed: someone else's choice clears the marker.
    /// The marker is read before the device (Maestro writes it only after it
    /// set the built-in device), and the device is read now, not taken from
    /// the event (an interim device Core Audio picked first is not a choice).
    func defaultOutputChanged() {
        defer {
            // Not from inside the listener's own call: the removal waits for
            // calls in progress.
            Task { @MainActor [weak self] in self?.refreshWatching() }
        }
        guard let marker else { return }
        guard let current = system.defaultOutputUID() else { return }
        if current != marker.builtInUID {
            clear("another output chosen: \(current)")
        }
    }

    /// Listen for default-output changes while a marker exists, and only then.
    func refreshWatching() {
        if let marker {
            guard listener == nil else { return }
            // Starting to watch (a process that finds a marker, or one just
            // recorded): a choice made while nobody watched, and not undone,
            // clears it now.
            if let current = system.defaultOutputUID(), current != marker.builtInUID {
                clear("another output chosen: \(current)")
                return
            }
            listener = system.addDefaultOutputListener { [weak self] in self?.defaultOutputChanged() }
        } else {
            stopWatching()
        }
    }

    func stopWatching() {
        guard let token = listener else { return }
        listener = nil
        system.removeDefaultOutputListener(token)
    }
}

/// One default-output listener block, removed exactly as it was added.
final class DefaultOutputListener {
    private let block: AudioObjectPropertyListenerBlock
    private var added = false
    private static var address: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    init(_ handler: @escaping @MainActor () -> Void) {
        block = { _, _ in MainActor.assumeIsolated { handler() } }
    }

    func add() -> Bool {
        var address = Self.address
        added = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                                    DispatchQueue.main, block) == noErr
        return added
    }

    func remove() {
        guard added else { return }
        added = false
        var address = Self.address
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                               DispatchQueue.main, block)
    }
}
