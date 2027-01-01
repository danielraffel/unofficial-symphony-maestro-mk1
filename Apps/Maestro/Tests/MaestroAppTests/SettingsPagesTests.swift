import Foundation
import Testing
@testable import MaestroApp
import MaestroCore

/// The two settings pages: Device Settings (the Symphony I/O) and App Settings
/// (Maestro itself), their sidebar entries, their section order, and the words
/// the rest of the app uses to point at them.
@Suite("Settings pages")
struct SettingsPagesTests {
    private static let appRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // MaestroAppTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // Apps/Maestro

    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.appRoot.appendingPathComponent(path), encoding: .utf8)
    }

    /// The text of one top-level declaration, from its line to the next top-level one.
    private func declaration(_ start: String, in text: String) throws -> Substring {
        let begin = try #require(text.range(of: start))
        let tail = text[begin.upperBound...]
        let end = tail.range(of: "\n}\n")?.upperBound ?? tail.endIndex
        return text[begin.lowerBound..<end]
    }

    /// Section titles in source order: `Section("X")` and the first `Text("X")`
    /// of a `header:` closure.
    private func sectionTitles(_ text: Substring) throws -> [String] {
        let pattern = #"Section\("([^"]+)"\)|\} header: \{\s*(?:HStack \{\s*)?Text\("([^"]+)"\)"#
        let regex = try NSRegularExpression(pattern: pattern)
        let string = String(text)
        let range = NSRange(string.startIndex..., in: string)
        return regex.matches(in: string, range: range).compactMap { match in
            for group in 1...2 {
                if let r = Range(match.range(at: group), in: string) { return String(string[r]) }
            }
            return nil
        }
    }

    @Test("The sidebar has Device Settings and App Settings, with their icons")
    func navigationAreas() {
        let device = NavigationArea.deviceSettings
        let app = NavigationArea.appSettings
        #expect(device.rawValue == "Device Settings")
        #expect(device.systemImage == "hifireceiver")
        #expect(app.rawValue == "App Settings")
        #expect(app.systemImage == "gearshape")
        let names = NavigationArea.allCases.map(\.rawValue)
        #expect(names.suffix(2) == ["Device Settings", "App Settings"])
        for retired in ["System Setup", "Hardware", "Preferences"] {
            #expect(!names.contains(retired), "\(retired)")
        }
    }

    @Test("A launch argument naming a retired page opens the page that replaced it")
    func formerNamesMigrate() {
        for old in ["systemSetup", "System Setup", "hardware", "Hardware", "deviceSettings", "Device Settings"] {
            let area = NavigationArea.named(old)
            #expect(area == .deviceSettings, "\(old)")
        }
        for old in ["preferences", "Preferences", "appSettings", "App Settings"] {
            let area = NavigationArea.named(old)
            #expect(area == .appSettings, "\(old)")
        }
        let routing = NavigationArea.named("outputRouting")
        #expect(routing == .outputRouting)
        let unknown = NavigationArea.named("nonsense")
        #expect(unknown == nil)
    }

    @Test("Device Settings is one form with its sections in the owner's order")
    func deviceSettingsSections() throws {
        let text = try source("MaestroApp/SettingsViews.swift")
        let view = try declaration("struct DeviceSettingsView: View {", in: text)
        // Each section is a property, declared in page order; the body adds Status last.
        let sections = try #require(view.range(of: "// MARK: - Sections, in page order"))
        let titles = try sectionTitles(view[sections.upperBound...])
        // No "Input Monitoring": Apogee had no such setting, and it was removed in 0.9.21.
        // VBus (ThunderBridge and PCIe only) comes directly after Connection.
        // The second VBus is the same section kept with "—" while the page
        // settles at launch (`reservesThunderboltRows`).
        let expected = ["Clock", "Connection", "VBus", "VBus", "Volume Keys", "Front Panel",
                        "Cards", "Naming", "Info", "Info"]   // the second Info is the Pro Tools HD / Standalone one
        #expect(titles == expected)
        let bodyTitles = try sectionTitles(view[..<sections.lowerBound])
        #expect(bodyTitles == ["Status"])
        let forms = view.components(separatedBy: "Form {").count - 1
        #expect(forms == 1)
        #expect(view.contains(".formStyle(.grouped)"))
        #expect(view.contains(".navigationTitle(\"Device Settings\")"))
        // The body lays the sections out in the same order.
        let body = try #require(view.range(of: "var body: some View {"))
        #expect(!text.contains("inputMonitoringSection") && !text.contains("Monitoring Mode"))
        let calls = ["clockSection", "connectionSection", "volumeKeysSection",
                     "frontPanelSection", "cardsSection", "namingSection", "infoSection", "Section(\"Status\")"]
        var cursor = body.upperBound
        for call in calls {
            let found = try #require(view.range(of: call, range: cursor..<view.endIndex), "\(call)")
            cursor = found.upperBound
        }
    }

    @Test("\"Applies to both units.\" is a section footer, shown only with two units")
    func bothUnitsFooter() throws {
        let text = try source("MaestroApp/SettingsViews.swift")
        let view = String(try declaration("struct DeviceSettingsView: View {", in: text))
        let lines = view.components(separatedBy: "\n")
        let notes = lines.indices.filter { lines[$0].contains("Applies to both units.") }
        // Volume Keys no longer says it: its Audio Output is each unit's own.
        #expect(notes.count == 1)
        for index in notes {
            #expect(lines[index].contains("if showsBothUnitsFooter"))
            // In Pro Tools HD and Standalone modes the footer is the note about
            // who controls the clock, as text under the section, not a box.
            #expect(lines[index - 1].contains("if page != nil { controlOnlyNote }"))
            #expect(lines[index - 2].contains("} footer: {"))
        }
        #expect(view.contains("private var showsBothUnitsFooter: Bool { appState.unitPickerVisible }"))
    }

    @Test("Symphony Source: no lines under the row, and the row is kept while loading")
    func symphonySourceSteady() throws {
        let text = try source("MaestroApp/SettingsViews.swift")
        let view = String(try declaration("struct DeviceSettingsView: View {", in: text))
        // No explanation lines under the row; the popover explains the choices.
        #expect(!view.contains("PortSelection.explanationLines("))
        #expect(view.contains("Text(PortSelection.infoText(convertersOnPort1: appState.convertersOnPort1))"))
        #expect(view.contains("} else if reservesSymphonySource {"))
        let reserve = String(try declaration("private var reservesSymphonySource: Bool {", in: view))
        #expect(reserve.contains("appState.transportType == .thunderbolt") && reserve.contains("isLoading"))
    }

    @Test("Device Settings' last reading is kept per transport and device, not only per object")
    func snapshotKeyedByTransport() throws {
        let text = try source("MaestroApp/AppState.swift")
        let key = String(try declaration("private var deviceSettingsSnapshotKey: String {", in: text))
        #expect(key.contains("transportType"))
        #expect(key.contains("device?.identifier.displayName"))
        #expect(key.contains("unitAGeneration"))
    }

    @Test("Meter bank sources list inputs before outputs, each with its own value")
    func meterSourceOrder() throws {
        let text = try source("MaestroApp/SettingsViews.swift")
        let rows = ["(1, \"Analog In 1-8\")", "(0, \"Analog Out 1-8\")", "(3, \"Digital In 1-8\")",
                    "(2, \"Digital Out 1-8\")", "(5, \"Analog In 9-16\")", "(4, \"Analog Out 9-16\")",
                    "(7, \"Digital In 9-16\")", "(6, \"Digital Out 9-16\")"]
        var cursor = text.startIndex
        for row in rows {
            let found = try #require(text.range(of: row, range: cursor..<text.endIndex))
            cursor = found.upperBound
        }
    }

    @Test("A value the load sets is never written back to the unit by its picker")
    func loadedValuesNotWrittenBack() throws {
        let text = try source("MaestroApp/SettingsViews.swift")
        let view = String(try declaration("struct DeviceSettingsView: View {", in: text))
        for (key, value) in [("bank1", "meterBank1Source"), ("bank2", "meterBank2Source"),
                             ("peak", "peakHoldMode"), ("over", "overHoldMode"), ("prefix", "peripheralPrefix")] {
            // The load marks it,
            #expect(view.contains("load(\"\(key)\", &\(value),"))
            // and the picker's onChange checks the mark before anything else.
            let start = try #require(view.range(of: ".onChange(of: \(value)) { _, newValue in"))
            let body = view[start.upperBound...].prefix(400)
            let mark = try #require(body.range(of: "guard loadedByRead.removeValue(forKey: \"\(key)\") != AnyHashable(newValue) else { return }"))
            let loading = try #require(body.range(of: "guard !isLoading else { return }"))
            #expect(mark.lowerBound < loading.lowerBound)
        }
    }

    @Test("Unit A's Device Name is known when the page opens, not after the firmware read")
    func deviceNameKnownAtOpen() throws {
        let text = try source("MaestroApp/SettingsViews.swift")
        let view = String(try declaration("struct DeviceSettingsView: View {", in: text))
        #expect(view.contains("LabeledContent(\"Device Name\", value: unitADeviceName)"))
        // Falls back to the name the read will give, not "—", once a device is there.
        let name = String(try declaration("var unitADeviceName: String {", in: view))
        #expect(name.contains("guard let device = appState.device else { return parsedFirmware?.deviceName ?? \"—\" }"))
        #expect(name.contains("if appState.transportType == .thunderbolt || device is ThunderboltDeviceConnection { return \"Symphony I/O\" }"))
        #expect(name.contains("device.identifier.displayName"))
        #expect(!view.contains("parsedFirmware.map { $0.deviceName ?? \"Symphony I/O\" } ?? \"—\""))
        // Over ThunderBridge the read sets the same name before it is shown.
        #expect(view.contains("if appState.transportType == .thunderbolt { readFirmware?.deviceName = \"Symphony I/O\" }"))
    }

    @Test("Each hardware value is read by exactly one of the page's two loads")
    func noDuplicateReads() throws {
        let text = try source("MaestroApp/SettingsViews.swift")
        let view = String(try declaration("struct DeviceSettingsView: View {", in: text))
        for selector in [".deviceMode", ".peakHoldMode", ".oversHoldMode", ".prefix", ".clockSource",
                         ".versionString"] {
            let reads = view.components(separatedBy: "readSetting(\(selector)").count - 1
                + view.components(separatedBy: "PropertyAddress(selector: \(selector)))").count - 1
            #expect(reads == 1, "\(selector) is read \(reads) times")
        }
        // Word Clock Divide was an Ensemble setting; the Symphony I/O has none,
        // so the page neither shows nor reads it.
        #expect(!view.contains("Word Clock Divide"))
        #expect(!view.contains("PropertyAddress(selector: .wordClockDivide)"))
        let tasks = view.components(separatedBy: ".task(id: settingsLoadID)").count - 1
        #expect(tasks == 1)
        let propertyTasks = view.components(separatedBy: ".task(id: appState.viewReloadToken)").count - 1
        #expect(propertyTasks == 1)
        #expect(view.contains("private var isLoading: Bool { settingsLoading || propertiesLoading || !appState.routingHardwareAvailable }"))
    }

    @Test("App Settings is one form with its sections in the owner's order")
    func appSettingsSections() throws {
        let text = try source("MaestroApp/SettingsViews.swift")
        let view = try declaration("struct AppSettingsView: View {", in: text)
        let titles = try sectionTitles(view)
        let expected = ["General", "When a Device Connects", "Updates", "Diagnostics", "Feedback & Support", "About"]
        #expect(titles == expected)
        let forms = view.components(separatedBy: "Form {").count - 1
        #expect(forms == 1)
        #expect(view.contains(".navigationTitle(\"App Settings\")"))
        // Two switches that did nothing a user could reason about are gone:
        // the mixer is always restored after a USB reconnect, as the original
        // restored a returning unit, and the health check was redundant.
        #expect(!view.contains("autoRecoverMixerState") && !view.contains("usbHealthCheckEnabled"))
        // The driver extension stays with the hardware.
        #expect(!view.contains("ThunderBridge Driver Extension"))
        // Nothing on this page talks to the Symphony I/O.
        #expect(!view.contains("setProperty(") && !view.contains("getProperty("))
    }

    @Test("The Help menu links to bug reports and the Gearspace discussion")
    func helpMenuItems() throws {
        let app = try source("MaestroApp/MaestroApp.swift")
        // The menu opens Help's own section, which asks for diagnostics first and links to GitHub.
        // The Help menu opens the GitHub bug form directly (2026-11-22, no email).
        #expect(app.contains("Button(\"Report a Bug…\") { NSWorkspace.shared.open(appState.reportBugURL) }"))
        #expect(app.contains("Button(\"Discuss on Gearspace…\") { NSWorkspace.shared.open(FeedbackLinks.discussion) }"))
    }

    @Test("App Settings: one row under Update channel; Gearspace is a button like Report a Bug")
    func updatesAndFeedbackRows() throws {
        let settings = try source("MaestroApp/SettingsViews.swift")
        let channel = try source("MaestroApp/UpdateChannelViews.swift")
        #expect(!settings.contains("Updates download from the"))
        #expect(channel.contains("+ \"\\n\" + UpdateChannelCopy.downloadSource"))
        #expect(channel.contains("static let downloadSource = \"Updates download from the [Unofficial Symphony Maestro GitHub repository](https://github.com/danielraffel/unofficial-symphony-maestro-mk1).\""))
        #expect(settings.contains("Button(\"Report a Bug ↗\")"))
        #expect(settings.contains("Button(\"Discuss on Gearspace ↗\") { NSWorkspace.shared.open(FeedbackLinks.discussion) }"))
        #expect(!settings.contains("Link(\"Discuss on Gearspace"))
    }

    @Test("No user-facing text names a retired page")
    func noRetiredPageNames() throws {
        let fm = FileManager.default
        var files: [URL] = []
        for dir in ["MaestroApp", "MaestroCore", "MaestroDevice"] {
            let url = Self.appRoot.appendingPathComponent(dir)
            let found = try #require(fm.enumerator(at: url, includingPropertiesForKeys: nil))
            for case let file as URL in found where ["swift", "html"].contains(file.pathExtension) {
                files.append(file)
            }
        }
        #expect(files.count > 20)
        // macOS System Information's own categories, not Maestro pages.
        let allowed = ["Hardware › Thunderbolt/USB4", "Hardware › PCI"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                var visible = line
                for phrase in allowed { visible = visible.replacingOccurrences(of: phrase, with: "") }
                for retired in ["System Setup", "Hardware ›", "Preferences ›", "Device Settings › Preferences",
                                "Device Settings › Updates", "Device Settings › Diagnostics"] {
                    #expect(!visible.contains(retired), "\(file.lastPathComponent):\(number + 1) says \(retired)")
                }
            }
        }
    }

    @Test("The Unit A / Unit B picker help names Device Settings, never App Settings")
    func unitPickerPages() {
        let text = SecondUnitHelp.lines.joined(separator: " ")
        #expect(text.contains("Input Routing and Device Settings show a **Unit A / Unit B** picker"))
        #expect(!text.contains("App Settings"))
    }

    @Test("Per-unit preferences publish changes and legacy Auto Clear is read without a write")
    func preferenceAndAutoClearState() throws {
        let appState = try source("MaestroApp/AppState.swift")
        #expect(appState.contains("var unitPreferenceRevision = 0"))
        #expect(appState.contains("_ = unitPreferenceRevision"))
        #expect(appState.contains("unitPreferenceRevision &+= 1"))
        let settings = try source("MaestroApp/SettingsViews.swift")
        let overBlock = try #require(settings.range(of: "if let over ="))
        let tail = settings[overBlock.lowerBound...]
        let end = tail.range(of: "\n        } catch is CancellationError")?.lowerBound ?? tail.endIndex
        #expect(!settings[overBlock.lowerBound..<end].contains("writeProperty(.oversHoldMode"))
        #expect(appState.contains("userFacingValue.wireValue"))
    }

    @Test("Headroom notice is test-safe and dismissable")
    func headroomNoticeGuard() throws {
        let state = try source("MaestroApp/AppState+CardOutputTable.swift")
        #expect(state.contains("!TestEnvironment.isRunningTests"))
        let mixer = try source("MaestroApp/MixerViews.swift")
        #expect(mixer.contains("Button(\"Dismiss\") { appState.mixerHeadroomNotice = nil }"))
    }
}
