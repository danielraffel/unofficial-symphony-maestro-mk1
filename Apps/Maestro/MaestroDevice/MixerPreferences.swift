import Foundation
import OSLog

/// Mixer-wide values share the channel store's physical UID/layout scope.
/// Original: og_source/maestrolink/Software/SymphonyIOMixer.cpp:1000-1075
/// looks up master/return/source by DeviceUIDCFStringRef (:1372-1389).
/// One immutable migration receipt captures *all* old keys, including absence,
/// so later edits to global keys can never leak into an identified unit.
// UserDefaults is thread-safe; the app serializes mutations on MainActor.
// Transport tasks receive this immutable handle only to read a restore snapshot.
public struct MixerPreferences: @unchecked Sendable {
    private let defaults: UserDefaults
    private let enabled: Bool
    private let readOnly: Bool
    public let storageKey: String?

    public var isWritable: Bool { enabled && !readOnly }

    public static let legacyKeys = ["mixerState_swReturn",
        "mixerMasterFadersLinked", "mixerSWReturnFadersLinked"] + (0..<2).flatMap { mixer in
        ["mixerMasterLevel", "mixerMasterLeftLevel", "mixerMasterRightLevel",
         "mixerSWReturnLeftLevel", "mixerSWReturnRightLevel", "mixerSoftwareReturnSource",
         "mixerState_swReturn"].map { "\($0)_\(mixer)" }
    }

    /// Legacy adapter for old-format tools and read-only failed-identity restore.
    /// Read-only handles cannot write global keys or create ownership receipts.
    public init(legacyDefaults: UserDefaults, readOnly: Bool = false) {
        self.readOnly = readOnly
        enabled = true
        defaults = legacyDefaults
        storageKey = nil
    }

    init(defaults: UserDefaults, scope: String, migrate: Bool) {
        readOnly = false
        enabled = scope != "pending"
        self.defaults = defaults
        let destination = "mixerWideState.\(scope)"
        storageKey = destination
        guard defaults.dictionary(forKey: destination) == nil, migrate else { return }
        // Once claimed, never even read the old global keys. The receipt is
        // the immutable source if destination materialization was interrupted.
        if let owner = defaults.string(forKey: "mixerWideState.migratedTo"), owner != scope { return }
        var data: Data?
        if defaults.dictionary(forKey: "mixerWideState.migrationReceipt") == nil {
            let legacy = Self.legacyKeys.reduce(into: [String: Any]()) { values, key in
                values[key] = defaults.object(forKey: key)
            }
            data = try? PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        }
        if let snapshot = UnitStateMigration.copyData(defaults: defaults, source: "mixerWideState",
                destination: destination + ".snapshot", owner: scope, data: data),
           let values = try? PropertyListSerialization.propertyList(from: snapshot, options: [], format: nil) as? [String: Any] {
            defaults.set(values, forKey: destination)
            // Expected once per unit and card layout. Seen again at a later
            // launch, the levels saved since were lost and this older copy
            // has replaced them (a tester's Software Return, 2026-12-17).
            let level = (values["mixerSWReturnLeftLevel_0"] as? NSNumber)?.stringValue ?? "unset"
            Self.record("Mixer state \(destination) was missing: filled from the copy made when this unit was "
                + "first seen (Mix 1 Software Return \(level) dB)", restore: true)
        }
    }

    public func object(forKey key: String) -> Any? {
        guard enabled else { return nil }
        if let storageKey { return defaults.dictionary(forKey: storageKey)?[key] }
        return defaults.object(forKey: key)
    }
    public func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    public func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    public func set(_ value: Any?, forKey key: String) {
        guard enabled, !readOnly else { return }
        if let storageKey {
            var values = defaults.dictionary(forKey: storageKey) ?? [:]
            values[key] = value
            defaults.set(values, forKey: storageKey)
        } else { defaults.set(value, forKey: key) }
    }

    // Captured by Diagnostics both while recording and in its pre-session log.
    private static let log = Logger(subsystem: "com.danielraffel.maestro", category: "mixer-state")

    private static let logLock = NSLock()
    private nonisolated(unsafe) static var saves: [String] = []
    private nonisolated(unsafe) static var restores: [String] = []
    public static var launchLog: [String] { logLock.withLock { (restores + saves).sorted() } }

    private static func record(_ text: String, restore: Bool) {
        log.notice("\(text, privacy: .public)")
        let line = "[\(Date().ISO8601Format())] " + text
        logLock.withLock {
            if restore {
                // Preserve the first restore even after several recoveries.
                if restores.count == 16 { restores.remove(at: 1) }
                restores.append(line)
            } else {
                if saves.count == 64 { saves.removeFirst() }
                saves.append(line)
            }
        }
    }

    public func logMixerSave(mixer: Int) {
        // Whether macOS accepted the write for storing, then what it holds.
        let stored = defaults.synchronize() ? "stored" : "NOT stored"
        let saved = (object(forKey: "mixerSWReturnLeftLevel_\(mixer)") as? NSNumber)?.stringValue ?? "unset"
        Self.record("Mixer save \(storageKey ?? "legacy global keys") Mix \(mixer + 1) Software Return \(saved) dB (\(stored))", restore: false)
    }

    func logUSBRestore(_ state: USBMixerSavedState) {
        let levels = state.mixes.enumerated().map { index, mix in
            let level = MixerPairLink.usbUnitLevel(left: mix.softwareReturnLeft, right: mix.softwareReturnRight,
                savedLinked: state.softwareReturnLinked, linkedLevel: mix.softwareReturnLeft)
            return "Mix \(index + 1) \(level) dB"
        }.joined(separator: ", ")
        Self.record("USB mixer restore \(storageKey ?? "legacy global keys") Software Return \(levels)", restore: true)
    }
}
