// AppState+DeviceVersions.swift — unit A's 0xA0 component versions over
// ThunderBridge and USB.
//
// Read only when Device Settings loads (`loadProperties`) or Diagnostics
// starts, never at connect, recovery or on a timer.

import Foundation
import MaestroCore
import MaestroDevice

/// Versions read on one connection and identity generation.
struct DeviceInfoVersionsCache {
    let device: ObjectIdentifier
    let generation: UUID
    let components: [SymphonyVersionComponent]
    let versions: SymphonyVersions
}

extension AppState {
    /// Whether a Device Settings load may send the 0xA0 version reads: a
    /// ThunderBridge Symphony I/O (no converter on the cable, a known Symphony
    /// card layout) that is not asleep. The connection rechecks the driver's
    /// converter and link state before every read.
    var thunderboltVersionReadsAllowed: Bool {
        connectionMode == .hardware && transportType == .thunderbolt && device is ThunderboltDeviceConnection
            && connectedUnit == nil && converterSystem == nil
            && SymphonyIdentityReader.isSupported(layout: cardLayout, unit: .a)
            && !twoUnitSleeping
    }

    /// The versions for Device Settings › Info, read at most once per
    /// connection and identity generation: a load that runs again on the same
    /// connection (a preset load, Rescan, reopening the page) reuses a complete
    /// earlier reading. Nil when the reads are not allowed. A partial reading
    /// is shown but not kept, so the next load asks again.
    @MainActor
    func loadUnitVersions(slot1: IOCardType?, slot2: IOCardType?) async -> SymphonyVersions? {
        let tb = thunderboltVersionReadsAllowed ? device as? ThunderboltDeviceConnection : nil
        let usb = usbVersionReadsAllowed ? device as? XPCDeviceConnection : nil
        guard let connection: AnyObject = tb ?? usb else { return nil }
        let components = SymphonyVersions.componentsToRead(slot1: slot1, slot2: slot2)
        let key = ObjectIdentifier(connection)
        let generation = unitAGeneration
        if let cache = deviceInfoVersionsCache, cache.device == key, cache.generation == generation,
           cache.components == components {
            return cache.versions
        }
        let versions = if let tb { await tb.readSymphonyVersions(components) }
                       else { await usb!.readSymphonyVersions(components) }
        guard (device as AnyObject?) === connection, unitAGeneration == generation else { return nil }
        if versions.replies.count == components.count {
            deviceInfoVersionsCache = DeviceInfoVersionsCache(device: key, generation: generation,
                                                              components: components, versions: versions)
        }
        return versions
    }

    /// Whether the 0xA0 version reads may go to a Symphony I/O over USB in
    /// its audio mode (Pro Tools HD and Standalone modes report the firmware
    /// from the helper). The same 0xA0 command already reads each slot's
    /// hardware version at connect.
    var usbVersionReadsAllowed: Bool {
        connectionMode == .hardware && transportType == .usb && device is XPCDeviceConnection
            && connectedUnit == nil && SymphonyIdentityReader.isSupported(layout: cardLayout, unit: .a)
    }

    /// The installed card in each slot, for `loadUnitVersions`.
    var installedCards: (IOCardType?, IOCardType?) {
        func installed(_ reading: BoardTypeReading) -> IOCardType? {
            reading.source == .detected || reading.source == .cached ? reading.card : nil
        }
        return (installed(primaryBoardReading), installed(secondaryBoardReading))
    }

    /// This connection's versions, when a load has read them.
    var cachedUnitVersions: SymphonyVersions? {
        guard let device, let cache = deviceInfoVersionsCache, cache.device == ObjectIdentifier(device as AnyObject),
              cache.generation == unitAGeneration else { return nil }
        return cache.versions
    }

    /// Unit A's identity (0xC0, read at connect) as Device Info shows it.
    var unitAHardwareIDText: String? {
        unitAIdentity.map(SymphonyHardwareID.text)
    }
}
