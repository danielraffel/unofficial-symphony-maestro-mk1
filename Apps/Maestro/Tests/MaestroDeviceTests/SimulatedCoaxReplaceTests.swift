import Testing
import MaestroCore
@testable import MaestroDevice

@Suite("Simulated S/PDIF Coax Replaces")
struct SimulatedCoaxReplaceTests {
    @Test("A slot whose card has the coax input can be set; a Mic Pre slot has none")
    func coaxReplace() async throws {
        let device = try SimulatedDevice.symphonyIO(
            configuration: CardConfiguration(slot1: .analogAES, slot2: .micPre8))
        let slot1 = PropertyAddress(selector: .spdifReplaceID, scope: .input, element: 0)
        #expect(try await device.getProperty(slot1).asUInt32 == 0)
        try await device.setProperty(slot1, value: .uint32(1))
        #expect(try await device.getProperty(slot1).asUInt32 == 1)
        await #expect(throws: (any Error).self) {
            try await device.getProperty(PropertyAddress(selector: .spdifReplaceID, scope: .input, element: 1))
        }
    }
}
