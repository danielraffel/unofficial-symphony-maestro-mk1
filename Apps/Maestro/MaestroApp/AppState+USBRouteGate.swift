import Foundation
import MaestroCore
import MaestroDevice

// USB: the one gate for every audible destination of the unit's routing table
// (`0x31`): the I/O board outputs (32-63) and the two headphone crosspoints
// (224-227). A destination plays a mixer only when the restore wrote that
// mixer in full on this connection (`usbMixerIsWritten`); until then it is
// direct or disabled, the real route is owed, and the restore sends it.
//
// The headphone crosspoints were written past this gate until 0.9.21. A
// headphone following Line 1/2 had been pointed at Mixer 1 by an earlier
// version (Mixer 1 was then the default for Line 1/2), the unit keeps its
// routing until it is power-cycled, and the restore then wrote every strip of
// that mixer at 0 dB, unmuted: live inputs in the headphones.
extension AppState {
    /// One route of the unit's table over USB. A mixer source is written
    /// only when that mixer is written; otherwise the destination is disabled
    /// (the "no source" byte), the route is owed and `.deferred` is returned.
    @MainActor
    @discardableResult
    func writeUSBRoute(destination: UInt8, source: UInt8, device: any DeviceConnection,
                       restoring: Bool = false, recordingTo recorder: XPCDeviceConnection? = nil) async throws -> CardWriteResult {
        let address = PropertyAddress(selector: .routing, scope: .output, element: UInt32(destination))
        let generation = unitAGeneration
        do {
            if let mixer = CardOutputTableOrder.mixer(ofSource: source),
               recorder == nil, device is XPCDeviceConnection, !usbMixerIsWritten(mixer) {
                try await device.setProperty(address, value: .uint32(UInt32(SymphonyIORoutingAddress.none)))
                usbRestoreOwed = true
                if !restoring {
                    outputRouteDeferredSinceSave = true
                    usbRestoreRetryAfter = .distantPast
                }
                updateRestoreStatus()
                return .deferred
            }
            try await (recorder ?? device).setProperty(address, value: .uint32(UInt32(source)))
            return .written
        } catch {
            if !restoring, self.device === device, unitAGeneration == generation,
               device is XPCDeviceConnection, (usbHelperVersion ?? 0) >= XPCDeviceConnection.protectedPairsHelperVersion {
                usbRestoreOwed = true
                usbRestoreRetryAfter = .distantPast
            }
            throw error
        }
    }

    /// Whether the Mixer page may send a mixer's strips to the unit. Over
    /// USB never for a recall (the page opening, Mix 1/2, a card layout
    /// change), and for a reset only once the connection's restore has
    /// written that mixer. On ThunderBridge and PCIe not for a recall once
    /// the card restore is complete for the driver state now serving: it
    /// wrote both mixers in full, and a layout change owes it again
    /// (`serviceCardOutputTable`). A reset is always written there, and in
    /// simulation everything is.
    @MainActor
    func mixerPageMayWriteStrips(mixer: Int, recalling: Bool) -> Bool {
        if recalling, mixerResetsInFlight > 0 { return false }
        if let tb = device as? ThunderboltDeviceConnection {
            return !(recalling && !tb.cardMixers.isBypassed && tb.cardMixers.isRestored)
        }
        guard device is XPCDeviceConnection else { return true }
        return !recalling && usbMixerIsWritten(mixer)
    }

    /// The first step of the USB restore, before any mixer strip is written:
    /// no audible destination may be left on a mixer that is about to be
    /// written. In order:
    ///
    /// 1. both headphone crosspoints: the saved source's direct route as it
    ///    is, disabled when the pair it follows is fed by a mixer; a
    ///    headphone nobody chose a source for on USB 1-2, the firmware's
    ///    default (and what the helper writes when it configures the unit);
    /// 2. every saved output route: direct as saved, disabled when fed by a
    ///    mixer;
    /// 3. once after the routing and mixer reset (the saved copy is gone, so
    ///    what the unit holds is unknown): every other output on the helper's
    ///    direct default.
    ///
    /// A mixer in `kept` is already written on this connection and stays in
    /// step: its routes are left alone, so a retry does not silence it.
    /// Returns whether every write landed; when one did not, the caller
    /// writes no mixer.
    @MainActor
    func usbPointRoutesAwayFromMixers(_ device: XPCDeviceConnection, keeping kept: Set<Int>,
                                     recordingTo recorder: XPCDeviceConnection? = nil) async -> Bool {
        // An older helper puts Line 1/2 back on Mixer 1 at every configure,
        // so under it every output is written, every time.
        let unknown = RoutingMixerReset.isPending(.usbOutputRouting) || usbHelperOutdated
        let saved = cachedOutputRouteMap()
        var writes: [(destination: UInt8, source: UInt8)] = []
        func add(_ destination: UInt8, _ source: UInt8) {
            if let mixer = CardOutputTableOrder.mixer(ofSource: source) {
                if !kept.contains(mixer) { writes.append((destination, SymphonyIORoutingAddress.none)) }
            } else {
                writes.append((destination, source))
            }
        }
        for headphone in SymphonyIOHeadphoneRouting.Headphone.allCases {
            let destinations = headphone.destinations
            if let sources = usbHeadphoneSources(headphone, cachedRoutes: saved) {
                add(destinations.left, sources.left)
                add(destinations.right, sources.right)
            } else {
                add(destinations.left, SymphonyIORoutingAddress.p2pBase)
                add(destinations.right, SymphonyIORoutingAddress.p2pBase &+ 1)
            }
        }
        let outputs = SymphonyIORoutingAddress.ioBoard0Base..<(SymphonyIORoutingAddress.ioBoard1Base
            &+ UInt8(SymphonyIORoutingAddress.channelsPerIOBoard))
        let silenced = recorder == nil ? device.restoreSilencedPairs : usbProtectedPairMask()
        for destination in outputs {
            let pair = (destination - outputs.lowerBound) / 2
            if let source = saved[destination] {
                add(destination, source)
            } else if unknown || silenced & (1 << pair) != 0, let direct = SymphonyIOHeadphoneRouting.bootTableSource(
                forDestination: destination, transport: .usb) {
                // With no saved route, helper 6 already left this output on boot direct.
                add(destination, direct)
            }
        }
        var failed = 0
        for write in writes {
            guard self.device === device, !hardwareWritesSuspended else { return false }
            do {
                try await (recorder ?? device).setProperty(
                    PropertyAddress(selector: .routing, scope: .output, element: UInt32(write.destination)),
                    value: .uint32(UInt32(write.source)))
            } catch {
                failed += 1
                print("[Maestro] USB restore: destination \(write.destination) ← source \(write.source) failed: \(error)")
            }
        }
        if recorder == nil { print("[Maestro] USB restore: \(writes.count - failed) of \(writes.count) routes on the unit before the mixers (sent or already there; see the sent/held line); no output or headphone is on a mixer that is not set") }
        if recorder == nil, unknown, failed == 0 { RoutingMixerReset.clearPending(.usbOutputRouting) }
        return failed == 0
    }

    /// A headphone with no Output Source saved on this Mac follows the one
    /// the Symphony holds (0x54, kept by the unit across power cycles, and
    /// what the Output page shows), as Apogee's software did at every connect
    /// (og_source/symphonymk1/ext/maestrolink/Software/SymphonyIO_Stream.cpp:103-117,
    /// RecallSettingsFromHardware routes each headphone from it). It is read
    /// at each connect and not saved, so a choice made on the unit or another
    /// Mac is followed too; choosing a source on the Output page saves it, as
    /// before.
    ///
    /// Without this, a Mac with nothing saved (a new install, a fresh macOS)
    /// left both headphones where the helper's configure puts them, on USB
    /// 1-2, while the page showed the unit's choice, say Line 1-2 fed by
    /// Mixer 1: the headphones played the wrong thing, or nothing, until that
    /// Output Source was chosen again (tester, 0.9.54, 2026-12-19).
    ///
    /// One read, checked against an echo of the transfer before it. A failed
    /// read, or 0xFF (both nibbles 15, what a read that did not reach the unit
    /// returns), leaves the headphones as before. Returns the headphones that
    /// now follow the unit.
    @MainActor
    @discardableResult
    func followUnitHeadphoneSources(_ device: XPCDeviceConnection) async -> [SymphonyIOHeadphoneRouting.Headphone] {
        usbUnitHeadphoneSources = nil
        let missing = SymphonyIOHeadphoneRouting.Headphone.allCases.filter {
            device.settingsStore.value(for: PropertyAddress(selector: Self.usbHeadphoneSelector($0))) == nil
        }
        guard !missing.isEmpty, self.device === device, !hardwareWritesSuspended,
              let byte = await device.restoreReadBelievedByte(PropertyAddress(selector: .headphone1RoutingID),
                                                              independently: true),
              byte != 0xFF, self.device === device else { return [] }
        device.noteUnitHeadphoneAssignments(byte)
        var ids: [Int: UInt32] = [:]
        for headphone in missing {
            let id = UInt32(headphone == .headphone1 ? byte & 15 : byte >> 4)
            ids[headphone.rawValue] = id
            print("[Maestro] USB restore: Headphone \(headphone.rawValue + 1) Output Source not saved on this Mac; following the unit's (source ID \(id))")
        }
        usbUnitHeadphoneSources = (unitAGeneration, ids)
        return missing
    }

    static func usbHeadphoneSelector(_ headphone: SymphonyIOHeadphoneRouting.Headphone) -> AudioPropertySelector {
        headphone == .headphone1 ? .headphone1RoutingID : .headphone2RoutingID
    }

    /// The Output Source a headphone is restored to: saved on this Mac, or
    /// else followed from the unit on this connection.
    @MainActor
    func usbHeadphoneSourceID(_ headphone: SymphonyIOHeadphoneRouting.Headphone, device: XPCDeviceConnection) -> UInt32? {
        if let saved = device.settingsStore.value(for: PropertyAddress(selector: Self.usbHeadphoneSelector(headphone)))?.asUInt32 {
            return saved
        }
        guard let followed = usbUnitHeadphoneSources, followed.generation == unitAGeneration else { return nil }
        return followed.ids[headphone.rawValue]
    }

    /// The crosspoint sources of a headphone whose Output Source is saved:
    /// what Output Routing feeds the pair it follows. Nil when no source is
    /// saved or none can be determined (nothing is then written).
    @MainActor
    func usbHeadphoneSources(_ headphone: SymphonyIOHeadphoneRouting.Headphone,
                             cachedRoutes: [UInt8: UInt8]) -> (left: UInt8, right: UInt8)? {
        guard let usb = device as? XPCDeviceConnection else { return nil }
        guard let id = usbHeadphoneSourceID(headphone, device: usb),
              let pair = SymphonyIOHeadphoneRouting.outputPairDestinations(sourceID: id),
              let left = SymphonyIOHeadphoneRouting.inheritedSource(
                forDestination: pair.left, cachedRoutes: cachedRoutes, transport: .usb),
              let right = SymphonyIOHeadphoneRouting.inheritedSource(
                forDestination: pair.right, cachedRoutes: cachedRoutes, transport: .usb) else { return nil }
        return (left, right)
    }

    /// The last step of the USB restore: both headphones' saved sources,
    /// through the gate. Returns whether nothing failed or is still owed.
    @MainActor
    func syncUSBHeadphoneCrosspoints(_ device: XPCDeviceConnection, recordingTo recorder: XPCDeviceConnection? = nil,
                                     only: [SymphonyIOHeadphoneRouting.Headphone] = SymphonyIOHeadphoneRouting.Headphone.allCases) async -> Bool {
        var done = true
        for headphone in only {
            guard self.device === device, !hardwareWritesSuspended else { return false }
            // A recording holds what the restore writes: the saved source, or
            // the unit's when none is saved (read before the plan is recorded,
            // so the plan is the same at every launch).
            guard let id = usbHeadphoneSourceID(headphone, device: device),
                  SymphonyIOHeadphoneRouting.isValidSourceID(id) else { continue }
            // No source for the pair it follows: nothing is written (as a
            // user's own choice would do), and nothing is owed.
            guard usbHeadphoneSources(headphone, cachedRoutes: cachedOutputRouteMap()) != nil else { continue }
            if await !HeadphoneCrosspoint.apply(headphone, sourceID: id, device: device,
                                                cachedRoutes: cachedOutputRouteMap(), transport: .usb,
                                                state: self, restoring: true, recordingTo: recorder) {
                done = false
            }
        }
        return done
    }
}
