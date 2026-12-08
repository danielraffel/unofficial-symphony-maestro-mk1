import Foundation
import MaestroCore
import MaestroDevice

struct USBPairPublicationKey: Equatable {
    let connection: ObjectIdentifier
    let generation: UUID
    let epoch, identity: UInt64
    let card0, card1: IOCardType
}

extension AppState {
    @MainActor
    func usbProtectedPairMask() -> UInt32 {
        let routes = cachedOutputRouteMap()
        var mask: UInt32 = 0
        let first = SymphonyIORoutingAddress.ioBoard0Base
        for (destination, source) in routes where (first..<first + 32).contains(destination) {
            if CardOutputTableOrder.mixer(ofSource: source) != nil {
                mask |= 1 << ((destination - first) / 2)
            }
        }
        for hp in SymphonyIOHeadphoneRouting.Headphone.allCases {
            if let sources = usbHeadphoneSources(hp, cachedRoutes: routes),
               CardOutputTableOrder.mixer(ofSource: sources.left) != nil ||
               CardOutputTableOrder.mixer(ofSource: sources.right) != nil {
                mask |= 1 << (16 + hp.rawValue)
            }
        }
        return mask
    }

    @MainActor
    private func canPublishPairs(_ usb: XPCDeviceConnection) -> Bool {
        device === usb && !hardwareWritesSuspended && !converterRoutingSurface && connectedUnit == nil &&
            usbHelperVersionKey?.connection == ObjectIdentifier(usb) && usbHelperVersionKey?.epoch == usb.helperEpoch &&
            (usbHelperVersion ?? 0) >= XPCDeviceConnection.protectedPairsHelperVersion &&
            unitAIdentity != nil
    }

    /// Capture the old saved mask before the edit. Call only once its route writes succeed.
    @MainActor
    func usbPairEditCompletion() -> (@MainActor () -> Void)? {
        guard let usb = device as? XPCDeviceConnection, canPublishPairs(usb) else { return nil }
        let old = usbProtectedPairMask(), generation = unitAGeneration, epoch = usb.helperEpoch
        let cards = (primaryBoardType, secondaryBoardType)
        return { [weak self] in
            guard let self, self.unitAGeneration == generation, usb.helperEpoch == epoch,
                  (self.primaryBoardType, self.secondaryBoardType) == cards, self.canPublishPairs(usb) else { return }
            self.publishUSBProtectedPairs(on: usb, ifChangedFrom: old)
        }
    }

    @MainActor
    func publishUSBProtectedPairs(on usb: XPCDeviceConnection, ifChangedFrom previousMask: UInt32? = nil) {
        guard canPublishPairs(usb), let identity = unitAIdentity else { return }
        let saved = usbProtectedPairMask(), cards = (primaryBoardType, secondaryBoardType)
        guard saved != previousMask else { return }
        let completedRestore = previousMask == nil ? usbRestoreTask : nil
        let clearOnly = usbRestoreOwed || usbRestoreTask != completedRestore
        let generation = unitAGeneration, key = (ObjectIdentifier(usb), usb.helperEpoch)
        let update = USBPairPublicationKey(connection: key.0, generation: generation, epoch: key.1,
                                           identity: identity, card0: cards.0, card1: cards.1)
        let configure = usbRestoredHelperConfigures
        let previous = usbPairPublication
        usbPairPublication = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.canPublishPairs(usb), self.unitAGeneration == generation,
                  self.unitAIdentity == identity, usb.helperEpoch == key.1,
                  (self.primaryBoardType, self.secondaryBoardType) == cards else { return }
            let intersect = saved != 0 && (clearOnly || self.usbRestoreOwed ||
                (self.usbRestoreTask != nil && self.usbRestoreTask != completedRestore))
            let mask = saved
            if intersect, mask != 0, let last = self.usbPairLastSuccess,
               last.key == update, last.mask == 0 { return }
            if intersect, let last = self.usbPairLastSuccess, last.key == update, mask == last.mask { return }
            let retry = self.usbPairLastFailure?.update == update && self.usbPairLastFailure?.mask == mask
            if retry, previousMask == nil, let configure, self.usbPairLastFailure?.retriedAt == configure { return }
            // The nonisolated transport sends off actor. Only publications wait on one another.
            if await usb.setProtectedPairs(identity: identity, card0: cards.0.rawValue,
                                           card1: cards.1.rawValue, mask: mask, intersect: intersect) {
                self.usbPairLastSuccess = (update, mask)
                self.usbPairLastFailure = nil
                return
            }
            // A refused narrowing is not a failed save: leave the retry state alone.
            if intersect { return }
            self.usbPairLastFailure = (update, mask, retry ? configure : nil)
            if self.usbPairFailureLogged.map({ $0 == key }) != true {
                self.usbPairFailureLogged = key
                print("[Maestro] USB helper did not save the mixer-fed output pairs")
            }
        }
    }
}
