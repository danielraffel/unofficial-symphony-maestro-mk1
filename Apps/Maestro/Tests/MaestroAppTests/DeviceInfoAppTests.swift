import Foundation
import Testing
@testable import MaestroApp
@testable import MaestroDevice
@testable import MaestroCore

@Suite("Device Info in the app", .serialized)
@MainActor
struct DeviceInfoAppTests {
    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    private func swiftSources() throws -> [(name: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var result: [(String, String)] = []
        for folder in ["MaestroApp", "MaestroDevice", "MaestroCore"] {
            let dir = root.appendingPathComponent(folder)
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
            for name in names {
                let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
                result.append(("\(folder)/\(name)", text))
            }
        }
        return result
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// Audio-mode 0xA0 reads have two triggers: Device Settings' properties
    /// load and the start of Diagnostics. Never connect, recovery or a timer.
    @Test func versionReadsOnlyFromTheDeviceSettingsLoad() throws {
        var readCallers: [String] = []
        var loadCallers: [String] = []
        for file in try swiftSources() {
            let reads = occurrences(of: ".readSymphonyVersions(", in: file.text)
            if reads > 0 { readCallers.append("\(file.name)×\(reads)") }
            let loads = occurrences(of: ".loadUnitVersions(", in: file.text)
            if loads > 0 { loadCallers.append("\(file.name)×\(loads)") }
        }
        #expect(readCallers == ["MaestroApp/AppState+DeviceVersions.swift×2"])
        #expect(loadCallers.sorted() == ["MaestroApp/DiagnosticsRecorder.swift×1", "MaestroApp/SettingsViews.swift×1"])

        let settings = try source("MaestroApp/SettingsViews.swift")
        let load = try #require(settings.range(of: "private func loadProperties() async {"))
        let call = try #require(settings.range(of: ".loadUnitVersions("))
        let after = settings[load.upperBound...]
        let nextFunction = after.range(of: "\n    private func ")?.lowerBound ?? settings.endIndex
        #expect(call.lowerBound > load.upperBound)
        #expect(call.lowerBound < nextFunction)
        // Its only trigger is the page's `.task(id: appState.viewReloadToken)`.
        let triggers = occurrences(of: "await loadProperties()", in: settings)
        #expect(triggers == 1)

        // Nothing on the connect, recovery or timer paths names it.
        let appState = try source("MaestroApp/AppState.swift")
        #expect(!appState.contains("loadUnitVersions"))
        #expect(!appState.contains("readSymphonyVersions"))
    }

    /// Audio-mode Device Info's Copy button copies the same Device-then-Software text
    /// as the About box, from this page's report.
    @Test func deviceInfoCopyIsTheAboutBoxText() throws {
        let settings = try source("MaestroApp/SettingsViews.swift")
        #expect(settings.contains("appState.deviceInfoSnapshot = currentDeviceReport()\n"
            + "                    return appState.copyText"))
        #expect(settings.contains("infoCopyButton { page.infoText }"))
        #expect(settings.contains("let text = copy()\n"
            + "                NSPasteboard.general.clearContents()\n"
            + "                NSPasteboard.general.setString(text, forType: .string)"))
        let about = try source("MaestroApp/Misc.swift")
        #expect(about.contains("NSPasteboard.general.setString(appState.copyText, forType: .string)"))
        #expect(!about.contains("setString(appState.diagnosticsText"))
        #expect(!settings.contains("setString(currentDeviceReport().clipboardText"))
    }

    /// A simulated connection is never a ThunderBridge, whatever the transport says.
    @Test func noReadsWithoutAThunderBridgeConnection() {
        let state = AppState()
        state.device = SimulatedDevice.symphonyIO32ch()
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        #expect(!state.thunderboltVersionReadsAllowed)
        state.transportType = .usb
        #expect(!state.thunderboltVersionReadsAllowed)
    }

    /// The gate opens for a ThunderBridge Symphony I/O with known cards, and
    /// closes for a converter on the cable or while two units sleep.
    @Test func gateOpensOnlyForAnAwakeThunderBridgeSymphony() {
        let state = AppState()
        state.device = ThunderboltDeviceConnection(identifier: SimulatedDevice.symphonyIO32ch().identifier,
                                                   audioDeviceID: 0, settingsStore: DeviceSettingsStore())
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.primaryBoardType = .analogADDA16
        state.secondaryBoardType = .optical
        let open = state.thunderboltVersionReadsAllowed
        #expect(open)
        state.hardwareSleepState = .sleeping
        let asleep = state.thunderboltVersionReadsAllowed
        #expect(!asleep)
        state.hardwareSleepState = .awake
        state.connectedUnit = .da16x
        let converter = state.thunderboltVersionReadsAllowed
        #expect(!converter)
    }

    /// The About box's copy: Device then Software, with the hardware ID even
    /// before Device Settings has been opened, and no XMOS line over ThunderBridge.
    @Test func aboutCopyOrderAndFallbackHardwareID() {
        let state = AppState()
        state.device = SimulatedDevice.symphonyIO32ch()
        state.connectionMode = .hardware
        state.transportType = .thunderbolt
        state.unitAIdentity = 0xFF01_0203_0405_06AB
        let text = state.copyText
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let order = ["Device Name:", "Connection:", "Channel Count:", "Hardware ID: 10203040506AB",
                     "Firmware:", "FPGA version:", "IOBoard1:", "IOBoard2:",
                     "Maestro:", "macOS:", "Audio path:", "Driver extension:", "App path:"]
        let found = order.map { prefix in lines.firstIndex { $0.hasPrefix(prefix) } ?? -1 }
        #expect(!found.contains(-1), "\(text)")
        #expect(found == found.sorted(), "\(text)")
        #expect(!text.contains("XMOS"))
        #expect(!text.contains("Device Model"))
        #expect(!text.contains("Mode:"))
    }

    /// Copy gives the device, the software and the Apogee-driver line only.
    /// The saved mixer state and USB launch log stay in the Diagnostics
    /// report, which still has everything Copy has.
    @Test func copyLeavesDiagnosisDetailToDiagnostics() {
        let state = AppState()
        state.device = SimulatedDevice.symphonyIO32ch()
        state.connectionMode = .hardware
        state.transportType = .usb
        state.unitAIdentity = 0xABC
        let copy = state.copyText
        let full = state.diagnosticsText
        for detail in ["Saved mixer state", "Storage key:", "Migration owner:", "Control-only first connect"] {
            #expect(!copy.contains(detail), "\(detail)")
            #expect(full.contains(detail), "\(detail)")
        }
        for line in copy.split(separator: "\n") where !line.isEmpty {
            #expect(full.contains(line), "\(line)")
        }
        #expect(copy.contains("Device Name:") && copy.contains("Maestro:") && copy.contains("App path:"))
    }

    @Test func snapshotGetsTheIdentityToo() {
        let state = AppState()
        state.device = SimulatedDevice.symphonyIO32ch()
        state.connectionMode = .hardware
        state.transportType = .usb
        state.deviceInfoSnapshot = DeviceInfoReport(connection: "USB Hardware")
        state.unitAIdentity = 0xABC
        let report = state.deviceInfoReportForDiagnostics
        #expect(report?.hardwareID == "ABC")
        #expect(report?.showsXMOS == true)
    }
}
