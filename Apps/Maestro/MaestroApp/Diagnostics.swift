// Diagnostics.swift — the one report a bug report needs, assembled in one place.
//
// Two panels show this material: Device Info ("what hardware is this") and Software Info
// ("what code is running"). Telling someone to press two Copy buttons on a settings page
// loses half the report half the time, so the About box copies both at once and Help
// points at that single button.

import Foundation
import MaestroCore
import MaestroDevice

extension AppState {

    /// Re-read which driver extensions are registered.
    ///
    /// Cheap — a 3 KB plist — so the panels that show it refresh on appear rather than
    /// trusting a launch-time snapshot taken before an activation had finished.
    @MainActor
    func refreshInstalledDexts() {
        guard controlOnlySimulation == nil else { return }
        installedDexts = SystemExtensionInstaller.shared.installedDexts()
        refreshServingDextBuild()
    }

    /// Ask the driver on the card for its build, off the main thread. This
    /// runs every two seconds while the window is open, and a user-client call
    /// waits behind whatever the driver is doing for another call (a vendor
    /// read during a link recovery takes seconds), so it must not be made on
    /// the main thread. One request at a time; an answer for a connection
    /// that has been replaced meanwhile is dropped.
    @MainActor
    func refreshServingDextBuild() {
        guard let tb = device as? ThunderboltDeviceConnection else {
            servingDextBuild = nil
            return
        }
        guard !servingDextBuildReadInFlight else { return }
        servingDextBuildReadInFlight = true
        Task { @MainActor [weak self] in
            let build = await Task.detached(priority: .utility) { tb.servingDriverBuild() }.value
            guard let self else { return }
            self.servingDextBuildReadInFlight = false
            if (self.device as? ThunderboltDeviceConnection) === tb { self.noteServingDextBuild(build, from: tb) }
        }
    }

    /// The GitHub bug form with this Mac's Maestro version, model and macOS
    /// version, and the connection in use, filled in (`BugReportLink`).
    var reportBugURL: URL {
        let info = softwareInfoReport
        var version = info.versionLine
        if let channel = info.updateChannel { version += channel == .beta ? ", Beta" : ", Stable" }
        if let dext = info.installedDextVersion { version += ", ThunderBridge driver \(dext)" }
        let rate: String?
        if isControlOnlyUnit {
            rate = controlReportLines { session in
                session.clock?.measuredRate.map { "Sample rate " + BugReportLink.rateText(Double($0)) }
            }
        } else {
            rate = connectionMode == .hardware ? channelNaming.sampleRate.map { "Sample rate " + BugReportLink.rateText($0) } : nil
        }
        return BugReportLink.url(
            version: version,
            macAndOS: BugReportLink.macAndOS(model: BugReportLink.modelIdentifier, osVersion: info.osVersion),
            connection: connectionMode == .hardware ? connectionShortName : nil,
            hardware: bugReportHardware,
            doing: rate.map { "\($0). DAW: " })
    }

    private func controlReportLines(_ describe: (ControlOnlySession) -> String?) -> String? {
        guard connectionMode == .hardware, controlOnlyPending == nil else { return nil }
        let lines = [controlOnlySession, secondControlOnlySession].compactMap { session -> String? in
            guard let session, session.connection(in: self) != nil, let text = describe(session) else { return nil }
            return controlPrefix(session) + text
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The I/O modules of each Symphony I/O, a second unit and any converters,
    /// as detected, for the bug form's Hardware field.
    var bugReportHardware: String? {
        guard connectionMode == .hardware else { return nil }
        if isControlOnlyUnit {
            return controlReportLines { session in
                let (first, second) = session.cards
                guard first != nil || second != nil else { return nil }
                return "Symphony I/O: slot 1 \(first?.productName ?? "not read"), slot 2 \(second?.productName ?? "not read")"
            }
        }
        // Converter rows carry each unit's firmware; no serial numbers,
        // hardware IDs or paths go into the form.
        let ports = converterSystem?.ports.map { $0.map(\.rowValue) } ?? []
        let symphonyOnPort1 = ports.first?.isEmpty ?? true
        let unitA: (slot1: String, slot2: String)? =
            symphonyOnPort1 && (primaryBoardType != .none || secondaryBoardType != .none)
            ? (primaryBoardType.productName, secondaryBoardType.productName) : nil
        let b: (slot1: String, slot2: String)? = unitB.map {
            ($0.slotValid[0] ? $0.slot1.productName : "not read", $0.slotValid[1] ? $0.slot2.productName : "not read")
        }
        let device = deviceInfoReportForDiagnostics
        return BugReportLink.hardwareText(unitA: unitA, unitB: b, converterPorts: ports,
                                          firmware: unitA == nil ? nil : device?.firmwareVersion,
                                          fpga: unitA == nil ? nil : device?.fpgaVersion)
    }

    /// Everything the Software Info panel shows, assembled from what the process can see
    /// about itself plus the dext properties `sysextd` handed back.
    var softwareInfoReport: SoftwareInfoReport {
        // "Version 26.0 (Build 25A123)" reads better without the redundant prefix.
        let os = ProcessInfo.processInfo.operatingSystemVersionString
            .replacingOccurrences(of: "Version ", with: "")

        let audioPath: String
        switch connectionMode {
        case .hardware where isControlOnlyUnit:
            audioPath = "USB control only"
        case .hardware:
            audioPath = transportType == .thunderbolt
                ? "Thunderbolt (ThunderBridge driver extension)"
                : "USB (audio plug-in and helper)"
        case .simulated where controlOnlySimulation != nil:
            audioPath = "Control-only simulation"
        case .simulated:
            audioPath = cardSimulation != nil ? "Card simulation — no hardware" : "Not connected"
        default:
            audioPath = "Not connected"
        }

        // Prefer the enabled copy. During a half-applied upgrade both the outgoing and
        // incoming versions come back, and the enabled one is the one that will win.
        let dexts = installedDexts ?? []
        let primary = dexts.first(where: { $0.isEnabled }) ?? dexts.first

        return SoftwareInfoReport(
            appVersion: MaestroCore.version,
            buildNumber: MaestroCore.buildNumber,
            gitHash: MaestroCore.gitHash,
            appPath: Bundle.main.bundlePath,
            osVersion: os,
            audioPath: audioPath,
            installedDextVersion: primary?.displayVersion,
            registeredDextCount: dexts.count,
            bundledDextBuild: SystemExtensionInstaller.shared.bundledDextBuildVersion,
            installedDextBuild: primary?.bundleVersion,
            dextLookupFailed: installedDexts == nil,
            dextEnabled: primary?.isEnabled ?? false,
            dextAwaitingApproval: primary?.isAwaitingUserApproval ?? false,
            dextAwaitingReboot: primary?.isAwaitingReboot ?? false,
            thunderBridgePresent: controlOnlySimulation == nil && SystemExtensionInstaller.shared.isThunderBridgePresent(),
            pciDeviceIdentifier: controlOnlySimulation == nil ? SystemExtensionInstaller.shared.presentThunderBridgePCIIdentifier() : nil,
            servingDextBuild: transportType == .thunderbolt ? servingDextBuild : nil,
            updateChannel: updateChannel
        )
    }

    /// The hardware half of the report.
    ///
    /// Device Settings publishes the real thing into ``deviceInfoSnapshot`` when it loads,
    /// because that page resolves board provenance against the firmware XML and knows
    /// the firmware, FPGA and XMOS versions. Before that page has been opened, fall back
    /// to what this object knows first-hand — identity, transport and the two board
    /// readings — rather than reporting nothing.
    var deviceInfoReportForDiagnostics: DeviceInfoReport? {
        guard connectionMode == .hardware else { return nil }
        var report: DeviceInfoReport
        if let deviceInfoSnapshot {
            report = deviceInfoSnapshot
        } else {
            guard let device else { return nil }
            // Over ThunderBridge the USB channel mode says nothing; the Ports
            // selection says how many channels run.
            let thunderbolt = transportType == .thunderbolt
            report = DeviceInfoReport(
                deviceName: thunderbolt ? "Symphony I/O" : device.identifier.displayName,
                connection: connectionLabel,
                board1: primaryBoardReading,
                board2: secondaryBoardReading,
                deviceModel: device.identifier.displayName,
                mode: thunderbolt ? nil : device.identifier.mode.displayName,
                channelCount: thunderbolt ? (portSelection.selection?.channelCount ?? 32)
                    : device.identifier.mode.channelCount
            )
            report.showsXMOS = false
            report.board1HardwareVersion = DeviceInfoReport.hardwareVersionText(primaryBoardReading)
            report.board2HardwareVersion = DeviceInfoReport.hardwareVersionText(secondaryBoardReading)
            // The versions Diagnostics or Device Settings read on this connection.
            if let versions = cachedUnitVersions {
                report.firmwareVersion = versions.text(.overall)
                report.fpgaVersion = versions.text(.mainFPGA)
                report.board1Version = versions.text(.primaryFPGA)
                report.board2Version = versions.text(.secondaryFPGA)
            }
        }
        // Read now, so a snapshot from before the versions were read still gets it.
        report.firmwareCheckLine = SymphonyLatestFirmware.checkLine(
            cachedUnitVersions, card1: primaryBoardReading.card, card2: secondaryBoardReading.card)
        // The identity read at connect, whichever source the report came from:
        // the snapshot can predate it.
        if let id = unitAHardwareIDText, connectedUnit == nil { report.hardwareID = id }
        // Whichever source the report came from, say what is on the cable when
        // it is not a Symphony I/O. This is the block testers paste to us, and
        // it must carry the unit list even if Device Settings was never opened.
        if let unit = connectedUnit {
            report.deviceName = unit.modelName ?? report.deviceName
            report.connection = connectionLabel
            report.connectedUnit = unit.displayName
            report.connectedUnitLines = unit.unitRows.map { "\($0.label): \($0.value)" }
            if let system = converterSystem {
                // Both ports, raw words, firmware, authentication, the driver's
                // flags, phase, health counters, latency and host counts.
                report.connectedUnitLines = system.reportLines(twoPortDriver: currentSecondPortState() != nil)
            } else if let channels = unit.channels {
                report.connectedUnitLines.append("Inputs: \(channels.inputs)")
                report.connectedUnitLines.append("Outputs: \(channels.outputs)")
            }
            if let raw = ConnectedUnit.rawProbeLine(connectedUnitProbeWord) {
                report.connectedUnitLines.append(raw)
            }
        }
        // EXPERIMENT (64 channels): read now, not from the snapshot, so the copy
        // carries what the driver knows at this moment. Empty unless the driver
        // reports the two-port experiment on.
        report.port2Lines = (currentSecondPortState()?.reportLines(
            sixtyFourSelected: portSelection.sixtyFourSelected,
            convertersOnPort1: convertersOnPort1) ?? [])
            .map { SecondPortState.portLine($0, convertersOnPort1: convertersOnPort1) }
        // VBus: the size chosen for this card and what the driver last reported.
        report.vbusLine = vbusReportLine
        // A second Symphony I/O (unit B) on port 2, as the driver reports it now.
        report.unitBLines = unitBDeviceInfoReportLines
        return report
    }

    // Read the handle already selected by the mixer. Opening a new one here
    // could claim legacy preferences just because someone opened Diagnostics.
    var savedMixerDiagnostics: String {
        var lines = ["Saved mixer state (levels in dB)"]
        let legacy = MixerPreferences(legacyDefaults: stateDefaults, readOnly: true)
        if let cached = cachedMixerPreferences, cached.key == mixerPreferencesCacheKey {
            lines.append("Storage key: " + (cached.value.storageKey ?? "legacy global keys"))
            lines += Self.savedMixerLevels(cached.value)
        } else {
            lines.append("Storage key: no mixer scope active for this connection")
        }
        if MixerPreferences.legacyKeys.contains(where: { legacy.object(forKey: $0) != nil }) {
            lines += Self.savedMixerLevels(legacy).map { "Legacy " + $0 }
        }
        let owner = stateDefaults.string(forKey: "mixerWideState.migratedTo") ?? "none"
        let receipt = stateDefaults.dictionary(forKey: "mixerWideState.migrationReceipt") != nil
        lines.append("Migration owner: \(owner), receipt: \(receipt ? "present" : "absent")")
        let recall = stateDefaults.bool(forKey: "openMostRecentSetupAtLaunch")
        let exists = currentSetupURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        lines.append("Open most recent setup at launch: \(recall ? "on" : "off"), current setup file: \(exists ? "present" : "absent")")
        return lines.joined(separator: "\n")
    }

    /// The saved per-channel settings, as Maestro last wrote them: a channel
    /// on another reference level, gain or insert explains a level that
    /// differs from its neighbours (2026-12-20, "insert 8 is lower").
    var savedChannelDiagnostics: String {
        let inputs: [InputChannelState] = channelStateStore.load(ChannelStateStore.inputKey) ?? []
        let outputs: [OutputChannelState] = channelStateStore.load(ChannelStateStore.outputKey) ?? []
        return Self.channelSettingsLines(inputs: inputs, outputs: outputs).joined(separator: "\n")
    }

    static func channelSettingsLines(inputs: [InputChannelState], outputs: [OutputChannelState]) -> [String] {
        func dB(_ value: Double) -> String { String(format: "%.1f", value) }
        func level(_ raw: UInt32) -> String { AnalogInputLevel(rawValue: raw)?.displayName ?? "unknown (\(raw))" }
        var lines = ["Saved channel settings (as Maestro last set them)"]
        if inputs.isEmpty { lines.append("Inputs: none saved") }
        for (i, input) in inputs.enumerated() {
            var parts = ["In \(i + 1): \(level(input.inputType))"]
            if AnalogInputLevel(rawValue: input.inputType)?.isPreampLevel == true {
                parts.append("gain \(dB(input.gain))")
                if input.phantom { parts.append("48V") }
                if input.group != 0 { parts.append("group \(input.group)") }
                if input.insert != 0 { parts.append("insert \(input.insert)" + (input.insertReturn ? " (return on)" : " (return off)")) }
            } else {
                parts.append("trim \(dB(input.trim))")
            }
            lines.append(parts.joined(separator: ", "))
        }
        if outputs.isEmpty { lines.append("Outputs: none saved") }
        for (i, output) in outputs.enumerated() {
            lines.append("Out \(i + 1): \(level(output.analogRefLevel)), trim \(dB(output.trim))")
        }
        return lines
    }

    private static func savedMixerLevels(_ preferences: MixerPreferences) -> [String] {
        func strip(_ key: String) -> String? {
            guard let data = preferences.data(forKey: key) else { return nil }
            guard let value = try? JSONDecoder().decode(MixerChannelState.self, from: data) else { return "undecodable" }
            return String(value.level)
        }
        var lines = (0..<2).map { mixer in
            func number(_ key: String) -> String {
                (preferences.object(forKey: "\(key)_\(mixer)") as? NSNumber)?.stringValue ?? "unset"
            }
            let indexed = strip(MixerStateSnapshot.softwareReturnKey(mixer: mixer)) ?? "unset"
            return "Mixer \(mixer + 1): Software Return L \(number("mixerSWReturnLeftLevel")), R \(number("mixerSWReturnRightLevel")), strip \(indexed)"
                + " | Master \(number("mixerMasterLevel")), L \(number("mixerMasterLeftLevel")), R \(number("mixerMasterRightLevel"))"
        }
        var pairSettings: [String] = []
        if let shared = strip(MixerStateSnapshot.sharedSoftwareReturnKey) {
            pairSettings.append("Shared Software Return strip: " + shared)
        }
        for (label, key) in [("Software Return", "mixerSWReturnFadersLinked"), ("Master", "mixerMasterFadersLinked")] {
            if let linked = preferences.object(forKey: key) as? Bool {
                pairSettings.append("\(label) linked: \(linked ? "yes" : "no")")
            }
        }
        if !pairSettings.isEmpty { lines.append(pairSettings.joined(separator: ", ")) }
        return lines
    }

    func noteUSBEvent(_ message: String) {
        let line = "[\(Date().ISO8601Format())] \(message)"
        print("[Maestro] " + line)
        usbDiagnosticEvents.append(line)
        if usbDiagnosticEvents.count > 128 { usbDiagnosticEvents.removeFirst() }
    }

    func noteMeterEvent(_ message: String) {
        let line = "[\(Date().ISO8601Format())] \(message)"
        print("[Maestro] " + line)
        Self.meterLog.notice("\(message, privacy: .public)")
        usbMeterEvents.append(line)
        if usbMeterEvents.count > 60 { usbMeterEvents.removeFirst() }
    }

    func noteControlPresence(present: Bool, token: UInt64?) {
        if controlOnlyPair != nil {
            noteUSBEvent("System · Control-only listing unavailable")
            return
        }
        let result = "registry " + (present ? "present" : "absent") + ", helper token "
            + (token.map { $0 == 0 ? "zero" : "non-zero" } ?? "not read")
        guard result != lastControlPresence else { return }
        lastControlPresence = result
        noteUSBEvent("Control-only presence: " + result)
    }

    var usbLaunchDiagnostics: String {
        let delay = firstControlConnect.map { String(format: "%.3f s after app launch", $0) } ?? "none"
        let label = controlOnlyPair == nil ? "Control-only first connect: " : "System · Control-only first connect: "
        return ([label + delay] + usbDiagnosticEvents + usbMeterEvents + MixerPreferences.launchLog).joined(separator: "\n")
    }

    /// Hardware then software, in the shape someone can paste into a bug report:
    /// Device (name, connection, hardware ID, firmware, FPGA, cards, unit B,
    /// port 2), then Software (Maestro, macOS, audio path, driver extension,
    /// app path), then whether Apogee's original Symphony I/O drivers are installed.
    /// What the Copy buttons (Device Settings › Info and the About box) put on
    /// the clipboard: the device, the software and whether Apogee's original
    /// drivers are installed. The saved mixer state, the USB launch log and the
    /// helper detail are for diagnosis and stay in `diagnosticsText`, which
    /// every Diagnostics recording includes (owner, 2026-12-17: the copy should
    /// not surprise people with more than they expect).
    var copyText: String {
        var blocks: [String] = [deviceBlock(controlOnly: controlOnlySummary)]
        blocks.append(softwareInfoReport.clipboardText)
        if let originalApogeeDrivers { blocks.append(originalApogeeDrivers.reportText) }
        return blocks.joined(separator: "\n\n")
    }

    private func deviceBlock(controlOnly: String?) -> String {
        if let controlOnly { return controlOnly }
        if let hardware = deviceInfoReportForDiagnostics { return hardware.clipboardText }
        if connectionMode == .simulated, cardSimulation != nil { return "Device: card simulation — no hardware connected" }
        return "Device: not connected"
    }

    var diagnosticsText: String {
        var blocks: [String] = []
        if let controlOnlyDiagnostics {
            blocks.append(controlOnlyDiagnostics)
            if let details = controlOnlyDiagnosticDetails { blocks.append(details) }
        } else if let hardware = deviceInfoReportForDiagnostics {
            blocks.append(hardware.clipboardText)
        } else if connectionMode == .simulated, cardSimulation != nil {
            blocks.append("Device: card simulation — no hardware connected")
        } else {
            blocks.append("Device: not connected")
        }
        if !isControlOnlyUnit, let phantom = micPrePhantomDiagnostics { blocks.append(phantom) }
        blocks.append(softwareInfoReport.clipboardText)
        if !isControlOnlyUnit { blocks.append(savedMixerDiagnostics) }
        if !isControlOnlyUnit { blocks.append(savedChannelDiagnostics) }
        blocks.append(usbLaunchDiagnostics)
        // Not supported alongside Maestro (issue 31), so every report says
        // whether they are there. Omitted until the launch check has run.
        if let originalApogeeDrivers {
            blocks.append(originalApogeeDrivers.reportText)
        }
        return blocks.joined(separator: "\n\n")
    }
}
