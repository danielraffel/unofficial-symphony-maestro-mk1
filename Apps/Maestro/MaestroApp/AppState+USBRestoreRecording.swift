import Foundation
import MaestroCore
import MaestroDevice

extension AppState {
    /// Compile the live restore's vendor-write phases with independent caches,
    /// no held values, and an endpoint that can never send a hardware request.
    @MainActor
    func recordedUSBRestorePlan(on usb: XPCDeviceConnection) async -> USBRecordedRestorePlan? {
        guard device === usb, let identity = unitAIdentity, connectedUnit == nil,
              connectionMode == .hardware, transportType == .usb, isHardwareInitialized,
              !hardwareWritesSuspended, !converterRoutingSurface, !usesTwoUnitReplay, !isControlOnlyUnit,
              cardLayout.isKnown, mixerPreferences.isWritable, !usbHelperOutdated,
              !RoutingMixerReset.isPending(.usbInputRouting), !RoutingMixerReset.isPending(.usbOutputRouting),
              FrontPanelResetMarker.stage(for: identity) == nil else { return nil }
        // The vendor plan cannot restore a host-renderer mute or perform the
        // Mic Pre's live phantom/unlock transaction. Keep those pairs protected.
        let mixes = USBMixerSavedState.load(preferences: mixerPreferences)
        guard !mixes.helper(routedToOutput: mixersRoutedToOutput()).muted, cardLayout.slot1 != .micPre8, cardLayout.slot2 != .micPre8,
              mixes.mixes.allSatisfy({ $0.softwareReturnSource < 8 }) else { return nil }
        guard usb.savedMonitorMute(.headphone1) != true, usb.savedMonitorMute(.headphone2) != true else { return nil }
        if let saved = peripheralRoutingCache(direction: "input").load(), !saved.isEmpty,
           RoutingResetGuard.refusalReason(board1: primaryBoardReading, board2: secondaryBoardReading) != nil {
            return nil
        }
        let generation = unitAGeneration, epoch = usb.helperEpoch
        let cards = (primaryBoardType, secondaryBoardType)
        let revision = usbPlanEditRevision, edits = outputRouteEdits
        let recording = USBRestoreRecording()
        let settings = DeviceSettingsStore()
        for entry in usb.settingsStore.entries() { settings.record(entry.value, for: entry.address) }
        let endpoint = XPCDeviceConnection(identifier: usb.identifier, transport: recording, settingsStore: settings)
        return await recording.withHeadphoneRegister { @MainActor in
            func current() -> Bool {
                self.device === usb && self.unitAGeneration == generation && self.unitAIdentity == identity
                    && self.usbPlanEditRevision == revision && self.outputRouteEdits == edits
                    && (self.primaryBoardType, self.secondaryBoardType) == cards && usb.helperEpoch == epoch
                    && !self.hardwareWritesSuspended && !self.converterRoutingSurface && !self.usesTwoUnitReplay
                    && self.connectedUnit == nil
                    && !Task.isCancelled
            }
            guard current(), let result = await self.applyUSBRestorePhases(usb, helperMixer: 0, kept: [],
                includeSettings: true, helperEpoch: epoch, recordingTo: endpoint, isCurrent: current, phase: { _ in }),
                  result.0 == [true, true], result.1, current() else { return nil }
            let mask = self.usbProtectedPairMask()
            var writes: [USBControlRequest] = []
            for write in recording.writes {
                if write.request == 0x31, write.data.count == 2 {
                    let dst = write.data[0], src = write.data[1]
                    let channel = (32..<64).contains(dst) ? Int(dst)-32 : (224..<228).contains(dst) ? Int(dst)-192 : -1
                    if channel >= 0 {
                        let protected = mask & (1 << (channel/2)) != 0
                        // The configure table already sent this exact silence.
                        if protected && src == SymphonyIORoutingAddress.none { continue }
                        let direct = 192 + (channel < 32 ? channel % 16 : channel % 2)
                        guard protected ? CardOutputTableOrder.mixer(ofSource: src) != nil : Int(src) == direct else {
                            print("[Maestro] Restore plan not published: non-default direct route at destination \(dst)")
                            return nil
                        }
                    }
                }
                writes.append(write)
            }
            return USBRecordedRestorePlan(writes)
        }
    }
}
