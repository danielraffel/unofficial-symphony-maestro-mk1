import Foundation
import Testing
@testable import MaestroApp
import MaestroCore

@Suite("Control-only not-answering state")
struct ControlOnlyHealthTests {
    @Test("not entered or left while suppressed; each period is recorded once")
    @MainActor
    func suppressionAndPeriods() {
        let session = ControlOnlySession()
        let health = ControlOnlyRequestHealth(connectedAt: 100)
        session.requestHealth = health
        health.finish(opcode: 0x28, started: 100, success: true, at: 101)
        health.finish(opcode: 0x28, started: 101, success: false, at: 102)
        health.finish(opcode: 0x30, started: 107, success: false, at: 108)
        #expect(session.updateNotAnswering(now: 108, suppressed: true) == .none && !session.notAnswering)
        #expect(session.updateNotAnswering(now: 112, suppressed: false) == .entered && session.notAnswering)
        #expect(session.updateNotAnswering(now: 113, suppressed: false) == .none)
        health.finish(opcode: 0x28, started: 112, success: true, at: 113)
        #expect(session.updateNotAnswering(now: 113, suppressed: true) == .none && session.notAnswering)
        #expect(session.updateNotAnswering(now: 113, suppressed: false) == .left && !session.notAnswering)
        #expect(session.notAnsweringPeriods.count == 1 && session.notAnsweringPeriods[0].end == 113)
    }

    @Test("environment lines keep card facts, and a tool that timed out is not \"none found\"")
    func environmentText() {
        let profile = """
        PCI:

            Avid HDX:

              Name: pci11af,1
              Type: Audio
              Driver Installed: Yes
              Vendor ID: 0x11af
              Serial Number: SECRET

        Thunderbolt/USB4 Bus 0:

              Vendor Name: Apple Inc.
              Device Name: Mac
              UID: 0xSECRET
        """
        let cards = DiagnosticsRecorder.cardLines(profile)
        #expect(cards.contains("Avid HDX:") && cards.contains("Vendor ID: 0x11af") && cards.contains("Driver Installed: Yes"))
        #expect(!cards.contains("SECRET"))
        #expect(DiagnosticsRecorder.avidLines("(kmutil took longer than 10 s)") == "(kmutil took longer than 10 s)")
        #expect(DiagnosticsRecorder.avidLines("com.apogeedigital.digital.driver") == "none found")
        #expect(DiagnosticsRecorder.avidLines("*  *  T1  com.avid.dext (1.0) [activated enabled]").contains("com.avid.dext"))
    }
}
