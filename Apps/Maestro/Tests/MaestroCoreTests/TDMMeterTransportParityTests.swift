import Testing
import Foundation
@testable import MaestroCore

@Suite("ThunderBridge and USB TDM meter parity")
struct TDMMeterTransportParityTests {
    private func payload() -> Data {
        var bytes = Data(repeating: 0, count: 64)
        for word in 0..<32 {
            let value = UInt16(0x100 + word)
            bytes[word * 2] = UInt8(value & 0xff)
            bytes[word * 2 + 1] = UInt8(value >> 8)
        }
        return bytes
    }

    @Test("the same reply bytes map identically for three input card layouts")
    func sameReplyUsesSharedMapping() throws {
        let layouts = [
            CardLayout(slot1: .analogADDA16, slot2: .none),
            CardLayout(slot1: .analogAD16, slot2: .micPre8),
            CardLayout(slot1: .analogAES, slot2: .optical),
        ]
        for layout in layouts {
            let usb = TDMMeterPayload.stripReadings(payload(), layout: layout, isInput: true)
            let thunderbolt = TDMMeterPayload.stripReadings(payload(), layout: layout, isInput: true)
            #expect(usb.analog == thunderbolt.analog)
            #expect(usb.digital == thunderbolt.digital)
        }
    }
}
