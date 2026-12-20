import Foundation
import Testing
import MaestroCore
@testable import MaestroApp

/// 2026-12-20: a tester's reports needed the hub between the Symphony and the
/// Mac, and each channel's level and insert, to answer their questions.
@Suite("Diagnostics detail")
struct DiagnosticsDetailTests {
    static let tree = """
    +-o Root  <class IORegistryEntry, id 0x100000100, retain 45>
      +-o AppleT8132USBXHCI@02000000  <class AppleT8132USBXHCI, id 1>
      | +-o USB2 Hub@02100000  <class IOUSBHostDevice, id 2>
      |   +-o Symphony I/O : USB Audio@02110000  <class IOUSBHostDevice, id 3>
      +-o AppleT8132USBXHCI@03000000  <class AppleT8132USBXHCI, id 4>
        +-o Groove@03113000  <class IOUSBHostDevice, id 5>
        +-o Symphony I/O : Pro Tools HD@03200000  <class IOUSBHostDevice, id 6>
    """

    @Test("the USB path names each hub between the Mac and the Symphony")
    func usbPath() {
        let paths = DiagnosticsRecorder.usbPaths(tree: Self.tree, matching: "Symphony I/O")
        #expect(paths == [
            "Mac → USB2 Hub → Symphony I/O : USB Audio (through 1 hub)",
            "Mac → Symphony I/O : Pro Tools HD (directly)",
        ])
        #expect(DiagnosticsRecorder.usbPaths(tree: Self.tree, matching: "Nothing").isEmpty)
    }

    @Test("saved channel settings list each input's level, gain and insert, and each output's level")
    func channelSettings() {
        var line = InputChannelState()
        line.inputType = AnalogInputLevel.minus10dBV.rawValue
        line.trim = -1.5
        var mic = InputChannelState()
        mic.inputType = AnalogInputLevel.mic.rawValue
        mic.gain = 30
        mic.insert = 8
        mic.insertReturn = true
        let output = OutputChannelState(analogRefLevel: AnalogInputLevel.minus10dBV.rawValue, trim: 0.5)
        let lines = AppState.channelSettingsLines(inputs: [line, mic], outputs: [output])
        #expect(lines == [
            "Saved channel settings (as Maestro last set them)",
            "In 1: -10 dBV, trim -1.5",
            "In 2: Mic, gain 30.0, insert 8 (return on)",
            "Out 1: -10 dBV, trim 0.5",
        ])
        #expect(AppState.channelSettingsLines(inputs: [], outputs: []).contains("Inputs: none saved"))
    }
}
