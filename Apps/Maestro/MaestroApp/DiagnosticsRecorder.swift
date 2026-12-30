import AppKit
import CoreAudio
import Foundation
import MaestroCore
import MaestroDevice

/// Diagnostics: while it is on, Maestro records what it and the driver are
/// doing into a working folder, and on stop saves one redacted text file to the
/// Desktop for the user to share.
///
/// Rules this follows:
/// - Read-only. Nothing here changes the hardware, routing or audio. The
///   driver's timing health (a bus round trip) is read only at start, at stop
///   and with each note; the link state, which costs no bus traffic, every few
///   seconds.
/// - Never blocks the app: every system call runs off the main actor with a
///   time limit, so a wedged Core Audio cannot stop the recording or the save.
/// - Written as it goes, to ~/Library/Logs/Maestro/Diagnostics In Progress,
///   so a freeze, force quit or crash keeps what was recorded; the next launch
///   offers to save it.
/// - The system log is recorded live (`log stream`): the stored log keeps few
///   of the driver's lines (checked on a test Mac: none over three days).
@MainActor
@Observable
final class DiagnosticsRecorder {
    nonisolated static let maxDuration: TimeInterval = 60 * 60
    nonisolated static let snapshotInterval: TimeInterval = 5
    nonisolated static let sizeCapBytes = 20 * 1024 * 1024
    nonisolated static let sendTo = "thegenerouscorp@gmail.com"
    nonisolated static let ourTeamID = "95CX6P84C4"

    private(set) var isRecording = false
    private(set) var isSaving = false
    private(set) var startedAt: Date?
    /// A working folder left by a session that did not finish (crash, force quit).
    private(set) var hasUnfinishedSession = false
    /// Set after a save, for the confirmation.
    var lastSaved: URL?

    @ObservationIgnored weak var appState: AppState?
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var meterWordsTask: Task<Void, Never>?
    @ObservationIgnored private var logStream: Process?
    @ObservationIgnored private var stdoutTee: StdoutTee?
    @ObservationIgnored private var lastLink: (irq: UInt64, wraps: UInt32)?
    @ObservationIgnored private var lastSnapshotText = ""
    @ObservationIgnored private var lastFullSnapshot = Date.distantPast
    @ObservationIgnored var proxyLogOffset: UInt64 = 0
    @ObservationIgnored private var controlOnlySeen = false

    nonisolated static var workDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Maestro/Diagnostics In Progress", isDirectory: true)
    }
    private var sessionFile: URL { Self.workDir.appendingPathComponent("session.txt") }
    private var systemLogFile: URL { Self.workDir.appendingPathComponent("system-log.txt") }
    private var appOutputFile: URL { Self.workDir.appendingPathComponent("maestro-output.txt") }
    private var metaFile: URL { Self.workDir.appendingPathComponent("started-at.txt") }

    init() {
        hasUnfinishedSession = FileManager.default.fileExists(atPath: Self.workDir.path)
    }

    // MARK: - Start / stop

    func start() {
        guard appState?.controlOnlySimulation == nil, !isRecording, !isSaving else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: Self.workDir)
        try? fm.createDirectory(at: Self.workDir, withIntermediateDirectories: true)
        let now = Date()
        startedAt = now
        isRecording = true
        controlOnlySeen = appState?.isControlOnlyUnit == true
        hasUnfinishedSession = false
        lastLink = nil
        lastSnapshotText = ""
        lastFullSnapshot = .distantPast
        try? String(now.timeIntervalSince1970).write(to: metaFile, atomically: true, encoding: .utf8)
        fm.createFile(atPath: sessionFile.path, contents: nil)
        fm.createFile(atPath: systemLogFile.path, contents: nil)
        fm.createFile(atPath: appOutputFile.path, contents: nil)
        proxyLogOffset = (try? fm.attributesOfItem(atPath: Self.proxyLogPath)[.size] as? UInt64) ?? 0

        append("Maestro diagnostics\nStarted: \(Self.stamp(now))\n")
        startLogStream(since: now)
        stdoutTee = StdoutTee(file: appOutputFile)
        print("[Maestro] Diagnostics started")

        let report = appState?.diagnosticsText ?? ""
        append(section("Maestro and device (at start)", report))
        Task {
            // The firmware and card versions (0xA0), so the report carries them
            // even when Device Settings was not opened; the end block shows them.
            // Nothing is sent to a unit in Pro Tools HD or Standalone mode.
            if let appState {
                let cards = appState.installedCards
                _ = await appState.loadUnitVersions(slot1: cards.0, slot2: cards.1)
            }
            await runChecks()
        }
        meterWordsTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    self.recordThunderboltMeterWords()
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // What happened just before: people often turn this on right after
        // a crash or a jam. Read off the main actor (about 20 s), into its own
        // file so it lands in order in the saved report.
        let beforeFile = Self.workDir.appendingPathComponent("before-log.txt")
        Task.detached(priority: .utility) {
            let text = Self.systemLog(minutesBefore: Self.beforeMinutes, until: now)
            try? text.write(to: beforeFile, atomically: true, encoding: .utf8)
        }
        if let appState {
            Task { if let t = await Self.timingHealthText(appState) { append(section("Driver timing health (at start)", t)) } }
        }
        snapshotTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.snapshot()
                if let started = self.startedAt, Date().timeIntervalSince(started) >= Self.maxDuration {
                    self.append("\n[\(Self.stamp(Date()))] One hour reached; diagnostics stopped automatically.\n")
                    await self.stopAndSave()
                    return
                }
                try? await Task.sleep(for: .seconds(Self.snapshotInterval))
            }
        }
    }

    /// Stop recording and save the file to the Desktop.
    func stopAndSave() async {
        guard isRecording else { return }
        isRecording = false
        // Show "Saving diagnostics…" on the click, before the final checks
        // and the save below make the file; save() clears it at the end.
        isSaving = true
        snapshotTask?.cancel()
        snapshotTask = nil
        meterWordsTask?.cancel()
        meterWordsTask = nil
        if let appState, let t = await Self.timingHealthText(appState) {
            append(section("Driver timing health (at end)", t))
        }
        // What is installed and connected, again, so the file shows the
        // start and the end without anyone pressing anything.
        await runChecks()
        append(section("Maestro and device (at end)", appState?.diagnosticsText ?? ""))
        print("[Maestro] Diagnostics stopped")
        stdoutTee?.stop()
        stdoutTee = nil
        logStream?.terminate()
        logStream = nil
        await save()
    }

    /// Save what an unfinished session left behind.
    func saveUnfinished() async {
        guard hasUnfinishedSession, !isRecording else { return }
        append("\n[\(Self.stamp(Date()))] This session did not finish (Maestro quit, froze or crashed). Saved on the next launch.\n")
        if let appState, !appState.isControlOnlyUnit {
            append(section("Mixer preferences when saving this unfinished session", appState.savedMixerDiagnostics))
        }
        if let appState { append(section("USB activity on this launch", appState.usbLaunchDiagnostics)) }
        await save()
    }

    func discardUnfinished() {
        try? FileManager.default.removeItem(at: Self.workDir)
        hasUnfinishedSession = false
    }

    func addNote(_ text: String) {
        guard isRecording else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        append("\n[\(Self.stamp(Date()))] NOTE: \(trimmed)\n")
        print("[Maestro] Diagnostics note: \(trimmed)")
        if let appState {
            Task { if let t = await Self.timingHealthText(appState) { append(section("Driver timing health (at note)", t)) } }
        }
    }

    func runChecksNow() {
        guard isRecording else { return }
        Task { await runChecks() }
    }

    // MARK: - Writing

    private func append(_ text: String) {
        guard let data = text.data(using: .utf8),
              let h = try? FileHandle(forWritingTo: sessionFile) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: data)
    }

    /// Formats the card's raw meter words for the diagnostics report.
    /// The card layout is fixed by the ThunderBridge/PCIe dext ABI.
    nonisolated static func meterWordsLine(_ words: [UInt32]) -> String? {
        let indexes = [64, 65, 66, 67, 128, 129, 130, 131]
        guard indexes.allSatisfy({ words.indices.contains($0) }) else { return nil }
        func word(_ index: Int) -> String {
            let value = words[index]
            let peak = (value >> 24) & 0xff
            let clip = (value & 0x2) != 0 ? 1 : 0
            return String(format: "%d=0x%08X peak=%u clip=%d", index, value, peak, clip)
        }
        // The loudest word of each 32-channel block, so a 64-channel report
        // says whether the second half is metered at all.
        func loudest(_ range: Range<Int>) -> UInt32 {
            range.filter { words.indices.contains($0) }.map { (words[$0] >> 24) & 0xff }.max() ?? 0
        }
        let blocks = "inputs 0-31 max=\(loudest(0..<32)) 32-63 max=\(loudest(32..<64)); playback 64-95 max=\(loudest(64..<96)) 96-127 max=\(loudest(96..<128))"
        return "[MeterWords] playback \(word(64)) \(word(65)) \(word(66)) \(word(67)); mixer \(word(128)) \(word(129)) \(word(130)) \(word(131)); \(blocks)"
    }

    private func recordThunderboltMeterWords() {
        guard isRecording,
              appState?.transportType == .thunderbolt,
              let connection = appState?.device as? ThunderboltDeviceConnection,
              let words = connection.readMeters(),
              let line = Self.meterWordsLine(words) else { return }
        append("[\(Self.stamp(Date()))] \(line)\n")
    }

    private func section(_ title: String, _ body: String) -> String {
        "\n== \(title) — \(Self.stamp(Date())) ==\n\(body.trimmingCharacters(in: .newlines))\n"
    }

    func save(work: URL = DiagnosticsRecorder.workDir, desktop destination: URL? = nil,
              helperPath: String = DiagnosticsRecorder.proxyLogPath, helperOwner: uid_t = 0,
              query: @escaping @Sendable (String, [String], TimeInterval) -> String = DiagnosticsRecorder.kernelQuery) async {
        isSaving = true
        defer { isSaving = false }
        let started = (try? String(contentsOf: work.appendingPathComponent("started-at.txt"), encoding: .utf8)).flatMap(Double.init)
            .map(Date.init(timeIntervalSince1970:)) ?? Date()
        let proxyOffset = proxyLogOffset
        let url = await Task.detached(priority: .utility) { () -> URL? in
            let fm = FileManager.default
            func read(_ name: String) -> String {
                (try? String(contentsOf: work.appendingPathComponent(name), encoding: .utf8)) ?? ""
            }
            var parts: [String] = [read("session.txt")]
            parts.append("\n== Maestro's own output ==\n" + Self.capped(read("maestro-output.txt"), 2 * 1024 * 1024))
            let helper = Self.helperExcerpts(path: helperPath, before: proxyOffset, owner: helperOwner)
            parts.append("\n" + Self.restartEvidence(history: helper.history, query: query))
            parts.append("\n== USB helper log (this session) ==\n" + helper.session)
            parts.append("\n== Crash, hang and CPU reports (last 7 days) ==\n" + Self.crashReports(since: started))
            let before = read("before-log.txt")
            parts.append("\n== System log, \(Self.beforeMinutes) minutes before diagnostics started (driver, USB helper, Maestro, Core Audio about our devices) ==\n"
                         + (before.isEmpty ? "not read yet (diagnostics was stopped within about 20 seconds of starting)" : Self.capped(before, 4 * 1024 * 1024)))
            parts.append("\n== System log, this session ==\n"
                         + Self.capped(read("system-log.txt"), 12 * 1024 * 1024))
            parts.append("\n== Not included ==\nAnything inside your DAW, fields macOS marks <private>, card state the driver does not report, and, apart from kernel USB enumeration, system log lines older than \(Self.beforeMinutes) minutes before diagnostics was turned on.\n")
            let text = Self.redactor().redact(parts.joined())
            let desktop = destination ?? fm.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
            var dest = desktop.appendingPathComponent(DiagnosticsRedactor.fileName(for: started))
            var n = 2
            while fm.fileExists(atPath: dest.path) {
                dest = desktop.appendingPathComponent(
                    DiagnosticsRedactor.fileName(for: started).replacingOccurrences(of: ".txt", with: " \(n).txt"))
                n += 1
            }
            do {
                try text.write(to: dest, atomically: true, encoding: .utf8)
                try? fm.removeItem(at: work)
                return dest
            } catch {
                return nil
            }
        }.value
        hasUnfinishedSession = url == nil && FileManager.default.fileExists(atPath: work.path)
        lastSaved = url
    }

    // MARK: - Snapshots

    private func snapshot() async {
        guard let appState else { return }
        var lines: [String] = []
        lines.append("connection=\(appState.connectionMode) transport=\(appState.transportType.map { "\($0)" } ?? "none") present=\(appState.transportPresent) status=\"\(appState.statusMessage)\"")
        if let report = appState.controlOnlyDiagnostics { lines.append(report) }
        // The monitor controls as the app holds them, and whether it treats the
        // cable as converters only (which greys out speaker and headphones), with
        // the driver's probe word behind that, so a speaker or headphone report
        // can be checked against what the unit and Core Audio say.
        if !appState.isControlOnlyUnit {
            lines.append(String(format: "monitor (app): speaker=%.1f dB muted=%@ mode=%u, HP1=%.1f dB muted=%@, HP2=%.1f dB muted=%@; converter mode=%@ (probe 0x%08x)",
                                appState.speakerLevel, appState.speakerMuted ? "yes" : "no", appState.speakerOutputMode,
                                appState.hp1Level, appState.hp1Muted ? "yes" : "no",
                                appState.hp2Level, appState.hp2Muted ? "yes" : "no",
                                appState.converterVolumeKeys ? "yes" : "no", appState.connectedUnitProbeWord))
            // The clock as Maestro shows it: the source the unit reports, the
            // unit's own lock flag (ThunderBridge and PCIe), the driver's Clock
            // Source selector, and the Clock Status wording on screen. Snapshots
            // are written when they change, so a change of source is timestamped.
            do {
                let key = appState.reportedClockSource
                let name = key.flatMap { _ in appState.reportedClockSourceName(sampleRate: nil) } ?? "not reported"
                let flag = (appState.device as? ThunderboltDeviceConnection)?.lastExternalClockLocked
                let selector = (appState.device as? ThunderboltDeviceConnection).flatMap { $0.clockSelectorValue }
                let shown = appState.reportedClockLocked.map { PortStatusMessage.clock(locked: $0) } ?? "from Core Audio rates"
                lines.append("clock (app): source=\(name) key=\(key.map { String(format: "0x%04x", $0) } ?? "none")"
                    + " unit lock flag=\(flag.map { $0 ? "locked" : "not locked" } ?? "none")"
                    + " driver selector=\(selector.map(String.init) ?? "none") status=\(shown)")
            }
        }
        if let tb = appState.device as? ThunderboltDeviceConnection, appState.connectedUnit != nil {
            // Converters (dext 131+): flags, phase and health counters, so an
            // unlock or recovery shows when it happened.
            if let cs = await Self.withTimeout(2) { tb.converterState() } ?? nil {
                lines.append(String(format: "converters flags=0x%02x units=%d+%d phase=0x%08x/0x%08x checks=%u phaseErrors=%u unlocks=%u recoveries=%u latency=%u/%u host=%u/%u config=0x%08x",
                                    cs.flags, cs.unitCount[0], cs.unitCount[1], cs.phase[0], cs.phase[1],
                                    cs.healthTicks, cs.phaseErrors, cs.unlocks, cs.recoveries,
                                    cs.latencyIn, cs.latencyOut, cs.hostInputs, cs.hostOutputs, cs.config))
            }
        }
        if let tb = appState.device as? ThunderboltDeviceConnection {
            let ls = await Self.withTimeout(2) { tb.linkState() } ?? nil
            if let ls {
                var delta = ""
                if let last = lastLink {
                    // A replug or driver upgrade starts a new driver instance whose
                    // counters begin at 0: say so instead of printing a wrapped delta.
                    delta = (ls.irqCount < last.irq || ls.audioWraps < last.wraps)
                        ? " counters reset (driver restarted) irq=\(ls.irqCount) wraps=\(ls.audioWraps)"
                        : " irq+\(ls.irqCount - last.irq) wraps+\(ls.audioWraps - last.wraps)"
                }
                lastLink = (ls.irqCount, ls.audioWraps)
                lines.append("link state=\(ls.state) clock=\(ls.clockPresent) ioRunning=\(ls.ioRunning) configured=\(ls.linkConfigured) suspended=\(ls.hwSuspended) recoveries=\(ls.recoveryCount) cardReinits=\(ls.cardReinitCount)\(delta) gcsr=0x\(String(ls.lastGcsr, radix: 16)) xlink=0x\(String(ls.lastXlinkStatus, radix: 16))")
            } else {
                lines.append("link state: no answer from the driver (or it took longer than 2 s)")
            }
        }
        let audio = await Self.withTimeout(2) { Self.coreAudioSummary() } ?? "Core Audio: no answer within 2 s"
        lines.append(audio)
        // Only record what changed, plus a full line every minute, so a long
        // session stays readable. The irq/wrap counts change every time while
        // audio runs, so compare without them (and without the converter
        // health check count, which also rises every time).
        let comparable = lines.map { $0.replacingOccurrences(of: #" irq\+\d+ wraps\+\d+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #" checks=\d+"#, with: "", options: .regularExpression) }
            .joined(separator: "\n")
        let now = Date()
        let changed = comparable != lastSnapshotText
        let ioLine = lines.contains { $0.contains("ioRunning=true") }
        if changed || ioLine || now.timeIntervalSince(lastFullSnapshot) >= 60 {
            append("\n[\(Self.stamp(now))]\(changed ? " (changed)" : "")\n" + lines.joined(separator: "\n") + "\n")
            lastSnapshotText = comparable
            lastFullSnapshot = now
        }
    }

    // MARK: - Checks

    private func runChecks() async {
        let pciPresent = SystemExtensionInstaller.shared.isThunderBridgePresent()
        let includeControlOnlyEnvironment = controlOnlySeen || appState?.isControlOnlyUnit == true
        if includeControlOnlyEnvironment { controlOnlySeen = true }
        // Each tool call has its own limit; Core Audio's device list does not,
        // so the whole set gets one: a stuck Core Audio must never hold up
        // Stop Diagnostics or the save.
        let text = await Self.withTimeout(45) { () -> String in
            var out: [String] = []
            out.append(Self.systemBlock())
            out.append(Self.installedBlock())
            out.append(Self.leftoverApogeeBlock())
            out.append(Self.usbBlock())
            out.append(pciPresent ? Self.pciBlock() : "ThunderBridge / PCIe card: not present")
            out.append(Self.thunderboltBlock())
            out.append(Self.audioAppsBlock())
            out.append(Self.coreAudioHealth())
            out.append(Self.coreAudioSummary())
            if includeControlOnlyEnvironment {
                out.append(Self.controlOnlyEnvironmentBlock(pciPresent: pciPresent))
            }
            return out.joined(separator: "\n\n")
        } ?? "\(Self.coreAudioHealth())\nThe checks did not finish within 45 s (Core Audio or a system tool not answering)."
        append(section("Checks", text))
    }

    /// What else a Pro Tools HD system has, for a report about a unit in
    /// Pro Tools HD or Standalone mode. Reads only; every probe has a deadline,
    /// and one that did not finish says so instead of "none found".
    nonisolated static func controlOnlyEnvironmentBlock(pciPresent: Bool) -> String {
        let profile = run("/usr/sbin/system_profiler", ["-detailLevel", "mini", "SPPCIDataType", "SPThunderboltDataType"], timeout: 20)
        let extensions = run("/usr/bin/systemextensionsctl", ["list"], timeout: 10)
        let loaded = run("/usr/bin/kmutil", ["showloaded", "--list-only"], timeout: 10)
        let running = NSWorkspace.shared.runningApplications.contains { $0.localizedName?.hasPrefix("Pro Tools") == true }
        func avidFiles(_ folder: String) -> String {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return "folder not read" }
            return listed(names.filter(isAvid).sorted())
        }
        let apps = ((try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? [])
            .filter { $0.hasPrefix("Pro Tools") && $0.hasSuffix(".app") }.sorted()
            .map { name -> String in
                let info = NSDictionary(contentsOfFile: "/Applications/\(name)/Contents/Info.plist")
                return "\(name.dropLast(4)) \(info?["CFBundleShortVersionString"] as? String ?? "(version not read)")"
            }
        return """
        Pro Tools HD environment
        PCIe and Thunderbolt cards:
        \(cardLines(profile))
        Avid driver extensions: \(avidLines(extensions))
        Avid kernel extensions loaded: \(avidLines(loaded))
        Avid kernel extensions installed: \(avidFiles("/Library/Extensions"))
        Avid audio plug-ins: \(avidFiles("/Library/Audio/Plug-Ins/HAL"))
        Avid audio devices: \(avidAudioDevices())
        Pro Tools: \(listed(apps)); running: \(running ? "yes" : "no")
        ThunderBridge or Symphony 64 card also attached: \(pciPresent ? "yes" : "no")
        """
    }

    nonisolated static func isAvid(_ text: String) -> Bool {
        ["avid", "digidesign", "digidal"].contains { text.localizedCaseInsensitiveContains($0) }
    }

    nonisolated private static func listed(_ items: [String]) -> String {
        items.isEmpty ? "none found" : items.joined(separator: ", ")
    }

    /// The lines of a tool's output that name Avid; `run`'s own note when the
    /// tool did not finish.
    nonisolated static func avidLines(_ output: String) -> String {
        if output.hasPrefix("(") { return output }
        return listed(output.split(separator: "\n").filter { isAvid(String($0)) }
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") })
    }

    /// Card names, makers and driver state from System Information. All cards,
    /// because an Avid card need not have "Avid" in its name.
    nonisolated static func cardLines(_ profile: String) -> String {
        if profile.hasPrefix("(") { return "  " + profile }
        let keep = ["Type:", "Driver Installed:", "Vendor ID:", "Device ID:", "Subsystem ID:", "Subsystem Vendor ID:",
                    "Tunnel Compatible:", "Link Width:", "Link Speed:", "Slot:", "Status:", "Vendor Name:", "Device Name:"]
        let lines = profile.split(separator: "\n").map(String.init).filter { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            return text.hasSuffix(":") || keep.contains { text.hasPrefix($0) }
        }
        return lines.isEmpty ? "  none found" : lines.map { "  " + $0 }.joined(separator: "\n")
    }

    /// Avid's audio devices only: other devices' names can be personal.
    nonisolated private static func avidAudioDevices() -> String {
        func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var devices = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &devices, 0, nil, &size) == noErr else { return "device list not read" }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &devices, 0, nil, &size, &ids) == noErr else { return "device list not read" }
        func text(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
            var where_ = address(selector), value: Unmanaged<CFString>?
            var bytes = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &where_, 0, nil, &bytes, &value) == noErr, let value else { return "" }
            return value.takeRetainedValue() as String
        }
        return listed(ids.compactMap { id in
            let name = text(id, kAudioObjectPropertyName)
            guard isAvid(name) || isAvid(text(id, kAudioObjectPropertyManufacturer)) else { return nil }
            var where_ = address(kAudioDevicePropertyNominalSampleRate), rate: Float64 = 0
            var bytes = UInt32(MemoryLayout<Float64>.size)
            let read = AudioObjectGetPropertyData(id, &where_, 0, nil, &bytes, &rate) == noErr
            return "\(name) (\(read ? String(format: "%.0f Hz", rate) : "rate not read"))"
        })
    }

    nonisolated private static func systemBlock() -> String {
        let p = ProcessInfo.processInfo
        let mem = Double(p.physicalMemory) / 1_073_741_824
        return """
        Mac model: \(sysctl("hw.model") ?? "?")
        Chip: \(sysctl("machdep.cpu.brand_string") ?? "?")
        Memory: \(String(format: "%.0f", mem)) GB
        macOS: \(p.operatingSystemVersionString)
        """
    }

    nonisolated private static func installedBlock() -> String {
        let fm = FileManager.default
        var out = ["Installed:"]
        for (label, path) in [("USB helper", "/usr/local/bin/MaestroVolumeProxy"),
                              ("USB helper launch daemon", "/Library/LaunchDaemons/com.danielraffel.Maestro.volumeproxy.plist"),
                              ("Audio plug-in", "/Library/Audio/Plug-Ins/HAL/ApogeeSymIO.driver")] {
            out.append("  \(label): \(fm.fileExists(atPath: path) ? "yes" : "NO") (\(path))")
        }
        let running = run("/usr/bin/pgrep", ["-x", "MaestroVolumeProxy"], timeout: 5)
        out.append("  USB helper running: \(running.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "NO" : "yes")")
        out.append("Driver extensions:\n" + run("/usr/bin/systemextensionsctl", ["list"], timeout: 10)
            .split(separator: "\n").filter { $0.localizedCaseInsensitiveContains("maestro") || $0.localizedCaseInsensitiveContains("symphony") }
            .map { "  " + $0 }.joined(separator: "\n"))
        return out.joined(separator: "\n")
    }

    /// The original Apogee software conflicts with Maestro (the installer's
    /// warning page). Anything Apogee-named that is not signed by us.
    nonisolated private static func leftoverApogeeBlock() -> String {
        let fm = FileManager.default
        var found: [String] = []
        let dirs = ["/Library/Audio/Plug-Ins/HAL", "/Library/Extensions",
                    OriginalApogeeDrivers.stagedExtensionsDirectory, "/Library/LaunchDaemons",
                    "/Library/LaunchAgents", "/Applications", "/Library/Application Support"]
        for dir in dirs {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where
                name.localizedCaseInsensitiveContains("apogee") || name.localizedCaseInsensitiveContains("symphony") {
                let path = dir + "/" + name
                if path == "/Applications/Maestro.app" { continue }
                let team = teamID(path)
                if team == ourTeamID { continue }
                found.append("  \(path)\(team.map { " (signed by team \($0))" } ?? "")")
            }
        }
        // Core Audio hosts our own plug-in in a process named
        // "Core Audio Driver (ApogeeSymIO.driver)"; that is Maestro's, not
        // Apogee's, when the installed plug-in carries our signature (the
        // file check above reports it when it does not).
        // Match the program's name or path only, never its arguments: our own
        // `log stream` has "apogee" in its filter.
        let ourPlugIn = teamID("/Library/Audio/Plug-Ins/HAL/ApogeeSymIO.driver") == ourTeamID
        let procs = run("/bin/ps", ["-axo", "pid=,comm="], timeout: 5)
            .split(separator: "\n")
            .filter { $0.localizedCaseInsensitiveContains("apogee") || $0.localizedCaseInsensitiveContains("symphony") }
            .filter { !$0.localizedCaseInsensitiveContains("maestro") }
            .filter { !(ourPlugIn && $0.contains("Core Audio Driver (ApogeeSymIO.driver)")) }
            .map { "  running: " + $0.trimmingCharacters(in: .whitespaces) }
        found.append(contentsOf: procs)
        // A legacy Apogee kernel extension still loaded is what makes some
        // Macs restart instead of shutting down; the installer warns about it.
        let kexts = run("/usr/bin/kmutil", ["showloaded", "--list-only"], timeout: 10)
            .split(separator: "\n")
            .filter { $0.localizedCaseInsensitiveContains("apogee") || $0.localizedCaseInsensitiveContains("symphony") }
            .filter { !$0.localizedCaseInsensitiveContains("maestro") }
            .map { "  loaded kernel extension: " + $0.trimmingCharacters(in: .whitespaces) }
        found.append(contentsOf: kexts)
        // Still in macOS's auxiliary kernel collection, loaded or not: where a
        // user found Apogee's three kexts after uninstalling and after the
        // staged folder was empty (GitHub issue 32, 2026-11-20). Read-only and
        // needs no administrator rights.
        let aux = run("/usr/bin/kmutil", ["showloaded", "--collection", "aux", "--show", "all", "--list-only"], timeout: 10)
            .split(separator: "\n")
            .filter { $0.localizedCaseInsensitiveContains("apogee") || $0.localizedCaseInsensitiveContains("symphony") }
            .filter { !$0.localizedCaseInsensitiveContains("maestro") }
            .map { "  in macOS's boot collection (loaded or not): " + $0.trimmingCharacters(in: .whitespaces) }
        found.append(contentsOf: aux)
        return "Original Apogee software (conflicts with Maestro if present):\n"
            + (found.isEmpty ? "  none found" : found.joined(separator: "\n"))
    }

    /// What is on the Thunderbolt ports: names the chassis a PCIe card sits
    /// in, and a ThunderBridge, with link speed. Identifiers are left out.
    nonisolated static func thunderboltBlock() -> String {
        let raw = run("/usr/sbin/system_profiler", ["SPThunderboltDataType"], timeout: 15)
        let keep = ["Vendor Name:", "Device Name:", "Firmware Version:", "Speed:", "Link Status:", "Status:", "Receptacle:"]
        let lines = raw.split(separator: "\n")
            .filter { line in keep.contains { line.trimmingCharacters(in: .whitespaces).hasPrefix($0) } }
            .map { "  " + $0.trimmingCharacters(in: .whitespaces) }
        return "Thunderbolt:\n" + (lines.isEmpty ? "  nothing reported" : lines.joined(separator: "\n"))
    }

    /// DAWs and audio apps that are open, since nobody remembers to say.
    nonisolated static let knownAudioApps = ["Logic Pro", "MainStage", "Ableton Live", "Live", "Pro Tools", "Cubase", "Nuendo",
                                             "REAPER", "Studio One", "Bitwig Studio", "GarageBand", "Digital Performer",
                                             "Reason", "FL Studio", "Audio MIDI Setup", "Apogee Maestro"]

    nonisolated static func audioAppsBlock() -> String {
        let names = Set(run("/bin/ps", ["-axo", "comm="], timeout: 5)
            .split(separator: "\n")
            .map { String($0.split(separator: "/").last ?? "") })
        let open = knownAudioApps.filter { app in names.contains { $0 == app || $0.hasPrefix(app + " ") } }
        return "Audio apps open: " + (open.isEmpty ? "none of the common DAWs" : open.joined(separator: ", "))
    }

    nonisolated private static func usbBlock() -> String {
        let raw = run("/usr/sbin/ioreg", ["-p", "IOUSB", "-l", "-w0", "-r", "-c", "IOUSBHostDevice"], timeout: 10)
        // Keep the Apogee devices (vendor 0x0C60 = 3168), without serial numbers.
        let blocks = raw.components(separatedBy: "+-o ").filter { $0.contains("\"idVendor\" = 3168") }
        guard !blocks.isEmpty else { return "Symphony over USB: not present" }
        let keep = ["USB Product Name", "idProduct", "bcdDevice", "Device Speed", "UsbLinkSpeed", "kUSBCurrentConfiguration"]
        let tree = run("/usr/sbin/ioreg", ["-p", "IOUSB", "-w0"], timeout: 10)
        let paths = usbPaths(tree: tree, matching: "Symphony I/O")
        return "Symphony over USB:\n" + paths.map { "  USB path: " + $0 + "\n" }.joined() + blocks.map { b in
            b.split(separator: "\n").filter { line in keep.contains { line.contains($0) } }
                .map { "  " + $0.trimmingCharacters(in: CharacterSet(charactersIn: " |")) }.joined(separator: "\n")
        }.joined(separator: "\n  --\n")
    }

    /// Each device whose name contains `name`, with the hubs between it and
    /// the Mac, from `ioreg -p IOUSB` (indentation is the tree). A hub or dock
    /// in the path matters for a unit that is not found at start-up
    /// (2026-12-20). Names only: no serial numbers or IDs.
    nonisolated static func usbPaths(tree: String, matching name: String) -> [String] {
        var stack: [(depth: Int, name: String)] = []
        var paths: [String] = []
        for line in tree.split(separator: "\n") {
            guard let marker = line.range(of: "+-o ") else { continue }
            let depth = line.distance(from: line.startIndex, to: marker.lowerBound)
            var entry = String(line[marker.upperBound...])
            if let cut = entry.range(of: "  <class") { entry = String(entry[..<cut.lowerBound]) }
            if let at = entry.lastIndex(of: "@") { entry = String(entry[..<at]) }
            while let last = stack.last, last.depth >= depth { stack.removeLast() }
            stack.append((depth, entry))
            if entry.contains(name) {
                // "Root", then the Mac's own USB controller; what follows is
                // the hubs and the device.
                let hops = stack.dropFirst(2).map(\.name)
                paths.append((["Mac"] + hops).joined(separator: " → ")
                             + (hops.count > 1 ? " (through \(hops.count - 1) hub\(hops.count == 2 ? "" : "s"))" : " (directly)"))
            }
        }
        return paths
    }

    nonisolated private static func pciBlock() -> String {
        var out = ["ThunderBridge / PCIe card:"]
        let raw = run("/usr/sbin/ioreg", ["-r", "-c", "IOPCIDevice", "-l", "-w0"], timeout: 10)
        let blocks = raw.components(separatedBy: "+-o ").filter { $0.contains("\"vendor-id\" = <c2190000>") }
        let keep = ["IOName", "device-id", "revision-id", "subsystem", "IOPCIMSIMode", "IOInterruptSpecifiers", "IOPCIExpressLinkStatus", "IOPCIExpressLinkCapabilities", "pcidebug", "IOPCITunnelled", "assigned-addresses"]
        for b in blocks {
            out.append(b.split(separator: "\n").prefix(1).map { "  " + $0 }.joined())
            out.append(contentsOf: b.split(separator: "\n").filter { line in keep.contains { line.contains($0) } }
                .map { "  " + $0.trimmingCharacters(in: CharacterSet(charactersIn: " |")) })
        }
        // Chassis and link details; -detailLevel mini leaves out serial numbers,
        // and any line that still names one is dropped.
        let profile = run("/usr/sbin/system_profiler", ["-detailLevel", "mini", "SPThunderboltDataType", "SPPCIDataType"], timeout: 30)
        out.append("System report (Thunderbolt and PCI):")
        out.append(contentsOf: profile.split(separator: "\n")
            .filter { !$0.localizedCaseInsensitiveContains("serial") && !$0.contains("UID") && !$0.contains("UUID") }
            .map { "  " + $0 })
        return out.joined(separator: "\n")
    }

    // MARK: - Core Audio (our devices only)

    /// Our devices only (name contains Symphony or Maestro): other devices'
    /// names can be personal ("Jane's AirPods"). For the defaults, only
    /// whether they are ours.
    nonisolated static func coreAudioSummary() -> String {
        var size: UInt32 = 0
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else {
            return "Core Audio: could not list devices"
        }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return "Core Audio: could not list devices"
        }
        func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var cf: Unmanaged<CFString>?
            var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, &cf) == noErr, let cf else { return nil }
            return cf.takeRetainedValue() as String
        }
        func u32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0; var s = UInt32(4)
            return AudioObjectGetPropertyData(id, &a, 0, nil, &s, &v) == noErr ? v : nil
        }
        func f64(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Double? {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var v: Float64 = 0; var s = UInt32(8)
            return AudioObjectGetPropertyData(id, &a, 0, nil, &s, &v) == noErr ? v : nil
        }
        /// The channels of each of the device's streams, in order.
        func channels(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [Int] {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var s: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &s) == noErr, s > 0 else { return [] }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(s), alignment: 16)
            defer { raw.deallocate() }
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, raw) == noErr else { return [] }
            let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            return list.map { Int($0.mNumberChannels) }
        }
        var ours: [AudioDeviceID: String] = [:]
        var lines: [String] = []
        for id in ids {
            guard let name = string(id, kAudioObjectPropertyName),
                  name.localizedCaseInsensitiveContains("symphony") || name.localizedCaseInsensitiveContains("maestro") else { continue }
            ours[id] = name
            let rate = f64(id, kAudioDevicePropertyNominalSampleRate).map { String(format: "%.0f", $0) } ?? "?"
            let buffer = u32(id, kAudioDevicePropertyBufferFrameSize).map(String.init) ?? "?"
            let running = u32(id, kAudioDevicePropertyDeviceIsRunningSomewhere).map { $0 != 0 ? "yes" : "no" } ?? "?"
            let alive = u32(id, kAudioDevicePropertyDeviceIsAlive).map { $0 != 0 ? "yes" : "no" } ?? "?"
            // The device's own output volume and mute (over ThunderBridge/PCIe the
            // driver's control, which it forwards to the Symphony's speaker output).
            var va = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeDecibels,
                                                mScope: kAudioObjectPropertyScopeOutput,
                                                mElement: kAudioObjectPropertyElementMain)
            var vdb: Float32 = 0; var vs = UInt32(4)
            let volume = AudioObjectGetPropertyData(id, &va, 0, nil, &vs, &vdb) == noErr
                ? String(format: "%.1f dB", vdb) : "none"
            let muted = u32(id, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
                .map { $0 != 0 ? "yes" : "no" } ?? "none"
            // With VBus on, the ThunderBridge device has a second stream in
            // each direction after the hardware one: "40 (streams 32+8)".
            let inCount = VBusState.channelCountText(streams: channels(id, kAudioObjectPropertyScopeInput))
            let outCount = VBusState.channelCountText(streams: channels(id, kAudioObjectPropertyScopeOutput))
            lines.append("  \"\(name)\" rate=\(rate) buffer=\(buffer) in=\(inCount) out=\(outCount) runningSomewhere=\(running) alive=\(alive) volume=\(volume) muted=\(muted)")
        }
        func defaultIs(_ sel: AudioObjectPropertySelector) -> String {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var id = AudioDeviceID(0); var s = UInt32(4)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &id) == noErr else { return "?" }
            return ours[id].map { "\"\($0)\"" } ?? "another device"
        }
        lines.append("  default output: \(defaultIs(kAudioHardwarePropertyDefaultOutputDevice)), default input: \(defaultIs(kAudioHardwarePropertyDefaultInputDevice))")
        return "Core Audio (our devices):\n" + (lines.count > 1 ? "" : "  none found\n") + lines.joined(separator: "\n")
    }

    // MARK: - Timing health

    private static func timingHealthText(_ appState: AppState) async -> String? {
        guard let tb = appState.device as? ThunderboltDeviceConnection else { return nil }
        guard let th = await withTimeout(3, { tb.readTimingHealth() }) ?? nil else {
            return "no answer from the driver (or it took longer than 3 s)"
        }
        return "clkCtrl=0x\(String(th.clkCtrl, radix: 16)) intStatus=0x\(String(th.intStatus, radix: 16)) xlinkStatus=0x\(String(th.xlinkStatus, radix: 16)) gcsr=0x\(String(th.gcsr, radix: 16)) frame=\(th.frameReadback)/\(th.expectedFrame) rate=\(th.sampleRate) latency in/out=\(th.inputLatency)/\(th.outputLatency) safety in/out=\(th.inputSafety)/\(th.outputSafety)"
    }

    // MARK: - System log, USB helper log, crash reports

    private struct KernelUSBLines {
        static let location = try! NSRegularExpression(pattern: #"(?i)\b(?:port|location(?:ID)?)[ @:=#-]*(?:0x)?[0-9a-f]*[0-9]|@[0-9a-f]{6,}"#)
        private var matches: [String] = []
        private var line = Data()
        private var oversized = false
        private var error: String?

        mutating func append(_ bytes: UnsafeRawBufferPointer) {
            var rest = bytes[...]
            while !rest.isEmpty {
                let newline = rest.firstIndex(of: 10)
                let part = rest[..<(newline ?? rest.endIndex)]
                if !oversized {
                    if line.count + part.count <= 8192 { line.append(contentsOf: part) }
                    else { oversized = true }
                }
                guard let newline else { return }
                finishLine()
                rest = rest[(newline + 1)...]
            }
        }

        mutating func finishLine() {
            defer { line.removeAll(keepingCapacity: true); oversized = false }
            guard !oversized, !line.isEmpty else { return }
            let text = String(decoding: line, as: UTF8.self)
            if text.hasPrefix("log:") { error = String(text.prefix(300)); return }
            let lower = text.lowercased()
            guard lower.contains("0x0c60") || (lower.contains("enumerat") &&
                (lower.contains("symphony") || Self.location.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil))
            else { return }
            if matches.count == 200 { matches.removeFirst() }
            matches.append(text)
        }

        mutating func result(stopped: String? = nil) -> String {
            if stopped == nil { finishLine() }
            if let stopped { return (matches + [stopped]).joined(separator: "\n") }
            if let error { return "not available: " + error }
            return matches.isEmpty ? "no matching lines" : matches.joined(separator: "\n")
        }
    }

    nonisolated static func kernelQuery(_ tool: String, _ args: [String], _ timeout: TimeInterval) -> String {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: tool)
        child.arguments = args
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return "not available: could not configure log pipe" }
        child.standardOutput = pipe
        child.standardError = pipe
        let exited = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in exited.signal() }
        let deadline = DispatchTime.now() + timeout
        do { try child.run() } catch { return "not available: " + error.localizedDescription }
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }

        var lines = KernelUSBLines()
        var bytesRemaining = 64 * 1024 * 1024
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { break }
            let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            let ready = poll(&descriptor, 1, Int32(clamping: remaining + 1))
            if ready < 0 && errno == EINTR { continue }
            if ready == 0 { break }
            guard ready > 0 else { return "not available: could not poll log pipe" }
            let count = read(fd, &buffer, min(buffer.count, bytesRemaining))
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count >= 0 else { return "not available: could not read log pipe" }
            if count == 0 {
                guard exited.wait(timeout: deadline) == .success else { break }
                return lines.result()
            }
            buffer.withUnsafeBytes { lines.append(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            bytesRemaining -= count
            if bytesRemaining == 0 { return lines.result(stopped: "(log stopped at the 64 MiB read limit)") }
        }
        return lines.result(stopped: "not available: timed out (log took longer than \(timeout) s)")
    }

    nonisolated static func restartEvidence(history: String,
                                            query: (String, [String], TimeInterval) -> String = kernelQuery) -> String {
        var boot = timeval()
        var size = MemoryLayout.size(ofValue: boot)
        let known = sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0
        let bootDate = Date(timeIntervalSince1970: TimeInterval(boot.tv_sec))
        let time = known ? stamp(bootDate) : "not available"
        let predicate = #"process == "kernel" AND subsystem BEGINSWITH[c] "com.apple.usb" AND (eventMessage CONTAINS[c] "enumerat" OR eventMessage CONTAINS[c] "0x0c60")"#
        let since = known ? ["--start", String(time.prefix(19))] : ["--last", "boot"]
        let args = ["show", "--style", "compact", "--info"] + since + ["--predicate", predicate]
        let usb = query("/usr/bin/log", args, 10)
        return "Mac boot time (kern.boottime): " + time + "\n" + history
            + "\n== Kernel USB since boot (Apogee 0x0c60, Symphony, or enumeration with a port/location; last 200 matches) ==\n" + usb
    }

    /// The startup, pre-recording and session excerpts refer to one inode and size.
    nonisolated static func helperExcerpts(path: String, before offset: UInt64, owner: uid_t = 0) -> (history: String, session: String) {
        let unavailable = ("Helper start: unknown (helper log unavailable)", "not readable or not present")
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return unavailable }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == owner else { return unavailable }
        let end = Int(status.st_size)
        let boundary = offset == 0 || offset > end ? end : Int(offset)
        func read(_ range: Range<Int>) -> Data {
            var data = Data(count: range.count)
            var count = 0
            data.withUnsafeMutableBytes { buffer in
                while count < range.count {
                    let n = pread(fd, buffer.baseAddress! + count, range.count - count, off_t(range.lowerBound + count))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { break }
                    count += n
                }
            }
            return data.prefix(count)
        }

        // Search backward up to the helper's 64 MiB rotation size. Overlap
        // blocks so a startup marker split across a read is still recognized.
        let marker = Data("[proxy] MaestroVolumeProxy starting (pid ".utf8)
        var upper = end
        var startup = 0..<0
        var first: [String] = []
        let floor = max(0, end - 64 * 1024 * 1024)
        while upper > floor {
            let lower = max(floor, upper - 128 * 1024)
            let block = read(lower..<upper)
            if let match = block.range(of: marker, options: .backwards) {
                let at = lower + match.lowerBound
                let prefix = read(max(0, at - 1024)..<at)
                let start = at - prefix.count + (prefix.lastIndex(of: 10).map { $0 + 1 } ?? 0)
                let bytes = read(start..<(start + min(end - start, 128 * 1024)))
                var length = 0
                while length < bytes.count && first.count < 100 {
                    let next = bytes[length...].firstIndex(of: 10) ?? bytes.count
                    first.append(String(decoding: bytes[length..<next], as: UTF8.self))
                    length = min(next + 1, bytes.count)
                }
                startup = start..<(start + length)
                break
            }
            if lower == floor { break }
            upper = lower + marker.count - 1
        }

        let lower = max(0, boundary - 512 * 1024)
        // Include the preceding byte to distinguish a complete first line.
        let base = max(0, lower - 1)
        let tail = read(base..<boundary)
        var pos = lower - base
        if pos > 0 && tail.first != 10 {
            pos = tail.firstIndex(of: 10).map { $0 + 1 } ?? tail.count
        }
        var last: [String] = []
        if pos < tail.count {
            let lines = tail[pos...].split(separator: 10, omittingEmptySubsequences: false)
            let complete = tail.last == 10 ? lines.dropLast() : lines[...]
            for line in complete.suffix(proxyLinesBefore) {
                let range = (base + line.startIndex)..<(base + line.endIndex)
                if !range.overlaps(startup) {
                    if !line.isEmpty || !startup.contains(range.lowerBound) {
                        last.append(String(decoding: line, as: UTF8.self))
                    }
                } else {
                    let left = line.prefix(max(0, startup.lowerBound - range.lowerBound))
                    let right = line.suffix(max(0, range.upperBound - startup.upperBound))
                    if !left.isEmpty || !right.isEmpty { last.append(String(decoding: left + right, as: UTF8.self)) }
                }
            }
        }
        let startTime = first.first.map { line in
            line.range(of: ") at ").map { String(line[$0.upperBound...]) } ?? line.components(separatedBy: " [proxy]")[0]
        }
        let history = "Helper start: " + (startTime ?? "unknown")
            + "\n== USB helper log (first 100 lines since last start) ==\n" + (first.isEmpty ? "not available" : first.joined(separator: "\n"))
            + "\n== USB helper log (last 300 before diagnostics, overlapping lines above omitted) ==\n"
            + dropRepeatedMeterDumps(last.joined(separator: "\n"))
        let start = max(offset <= end ? Int(offset) : 0, end - 2_000_000)
        let session = dropRepeatedMeterDumps(String(decoding: read(start..<end), as: UTF8.self))
        return (history, session.isEmpty ? "nothing new during this session" : session)
    }

    nonisolated static let proxyLogPath = "/tmp/MaestroVolumeProxy.log"

    /// Our own lines only: Maestro's and the USB helper's log subsystems (not
    /// the frameworks inside them, which are mostly window and Spotlight
    /// chatter), the USB audio plug-in's subsystem (ApogeeDriver.cpp; it runs
    /// in its own Core Audio driver process, not coreaudiod, so the volume it
    /// sends the helper was missing), the driver's "SymphonyTB" lines, and
    /// what the kernel, system extension daemon and Core Audio say about our
    /// hardware. The helper's
    /// once-a-second meter dump is left out (its own log keeps the changes).
    nonisolated static let logPredicate = #"(eventMessage CONTAINS "SymphonyTB" OR subsystem BEGINSWITH[c] "com.danielraffel." OR subsystem == "com.apogee.audio.symphonyio-asp" OR ((process == "kernel" OR process == "sysextd" OR process == "coreaudiod") AND (eventMessage CONTAINS[c] "symphony" OR eventMessage CONTAINS[c] "thunderbridge" OR eventMessage CONTAINS[c] "maestro" OR eventMessage CONTAINS[c] "apogee"))) AND NOT eventMessage BEGINSWITH "METERDUMP" AND NOT eventMessage BEGINSWITH "Sandbox:" AND NOT (eventMessage CONTAINS "cmd=0x30" AND NOT eventMessage CONTAINS "ERROR")"#

    private func startLogStream(since: Date) {
        // Through a small shell that ends `log stream` when Maestro goes away
        // (quit, crash or force quit), so it can never run on by itself, and
        // when Maestro stops it (terminate sends TERM to the shell).
        // (The shell's own stderr is silenced on the way out, so its
        // "Terminated" job notice does not land in the file.)
        let watcher = #"/usr/bin/log "$@" & L=$!; trap 'exec 2>/dev/null; kill $L; exit 0' TERM INT; while kill -0 "$MAESTRO_PID" 2>/dev/null && kill -0 $L 2>/dev/null; do sleep 2; done; exec 2>/dev/null; kill $L"#
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.environment = ["MAESTRO_PID": String(ProcessInfo.processInfo.processIdentifier), "PATH": "/usr/bin:/bin"]
        p.arguments = ["-c", watcher, "sh", "stream", "--style", "compact", "--level", "info", "--predicate", Self.logPredicate]
        guard let h = try? FileHandle(forWritingTo: systemLogFile) else { return }
        p.standardOutput = h
        p.standardError = h
        do {
            try p.run()
            logStream = p
        } catch {
            append("\nSystem log: could not start recording (\(error.localizedDescription)).\n")
        }
    }

    nonisolated static let beforeMinutes = 30
    nonisolated static let proxyLinesBefore = 300

    /// Our lines from the stored system log for the minutes before `until`
    /// (the same filter as the live recording). Slow: run it off the main actor.
    nonisolated static func systemLog(minutesBefore minutes: Int, until end: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let out = run("/usr/bin/log", ["show", "--style", "compact", "--info",
                                       "--start", f.string(from: end.addingTimeInterval(TimeInterval(-minutes * 60))),
                                       "--end", f.string(from: end),
                                       "--predicate", logPredicate], timeout: 90)
        return out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "nothing logged" : out
    }

    /// The helper logs its meter readings once a second, mostly unchanged:
    /// keep a reading only when it differs from the one before.
    nonisolated static func dropRepeatedMeterDumps(_ text: String) -> String {
        var last: [String: String] = [:]  // per meter group ("grp=0")
        var dropped = 0
        var out: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let r = line.range(of: "METERDUMP ") {
                let reading = String(line[r.upperBound...])
                let group = String(reading.prefix { $0 != ":" })
                if last[group] == reading { dropped += 1; continue }
                last[group] = reading
            }
            out.append(line)
        }
        let joined = out.joined(separator: "\n")
        return dropped == 0 ? joined : joined + "\n(\(dropped) unchanged meter readings left out)\n"
    }

    /// Crash, hang, spin and CPU reports from the last week for Maestro, the
    /// USB helper, Core Audio and its plug-in hosts, our driver, and kernel
    /// panics: often the problem happened just before diagnostics was turned
    /// on. The newest few are included in full, the rest listed.
    nonisolated static let crashReportWindow: TimeInterval = 7 * 24 * 60 * 60
    /// "Maestro" also takes a hang or spin report named after the app itself
    /// ("Maestro_…hang"): a beachball on 2026-12-03 left "none" here.
    nonisolated static let crashReportPrefixes = ["Maestro", "coreaudiod", "Core Audio Driver",
                                                  "com.danielraffel", "panic", "Kernel"]

    nonisolated private static func crashReports(since sessionStart: Date) -> String {
        let fm = FileManager.default
        let dirs = [fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports").path,
                    "/Library/Logs/DiagnosticReports"]
        let oldest = sessionStart.addingTimeInterval(-crashReportWindow)
        var found: [(path: String, name: String, date: Date)] = []
        for dir in dirs {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? []
            where crashReportPrefixes.contains(where: { name.hasPrefix($0) }) {
                let path = dir + "/" + name
                guard let date = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                      date >= oldest else { continue }
                found.append((path, name, date))
            }
        }
        guard !found.isEmpty else { return "none in the last 7 days" }
        found.sort { $0.date > $1.date }
        let when = { (d: Date) in d >= sessionStart ? "during this session" : "before diagnostics started" }
        var out = ["\(found.count) in the last 7 days, newest first:"]
        out += found.map { "  \(stamp($0.date))  \($0.name)  (\(when($0.date)))" }
        for report in found.prefix(5) {
            let text = (try? String(contentsOfFile: report.path, encoding: .utf8))
                ?? "(not readable by this account)"
            out.append("\n--- \(report.name) (\(when(report.date))) ---\n"
                       + text.split(separator: "\n", omittingEmptySubsequences: false).prefix(300).joined(separator: "\n"))
        }
        return out.joined(separator: "\n")
    }

    /// Core Audio's uptime and CPU: a recent restart, or one stuck near
    /// 100%, explains apps (Maestro included) waiting at launch.
    nonisolated static func coreAudioHealth() -> String {
        let pid = run("/usr/bin/pgrep", ["-x", "coreaudiod"], timeout: 5)
            .split(separator: "\n").first.map(String.init) ?? ""
        guard !pid.isEmpty else { return "Core Audio daemon: not running" }
        let ps = run("/bin/ps", ["-o", "etime=,%cpu=", "-p", pid], timeout: 5)
            .split(whereSeparator: \.isWhitespace)
        guard ps.count >= 2 else { return "Core Audio daemon: running (no details)" }
        return "Core Audio daemon: running for \(ps[0]), CPU \(ps[1])%"
    }

    // MARK: - Redaction

    nonisolated static func redactor() -> DiagnosticsRedactor {
        var r = DiagnosticsRedactor()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        r.add(home, as: "~")
        r.add(NSUserName(), as: "<user>", wholeWord: true)
        r.add(NSFullUserName(), as: "<full name>", wholeWord: true)
        r.add(Host.current().localizedName, as: "<computer>", wholeWord: true)
        r.add(ProcessInfo.processInfo.hostName, as: "<computer>", wholeWord: true)
        let local = run("/usr/sbin/scutil", ["--get", "LocalHostName"], timeout: 5).trimmingCharacters(in: .whitespacesAndNewlines)
        r.add(local, as: "<computer>", wholeWord: true)
        r.add(local.isEmpty ? nil : local + ".local", as: "<computer>", wholeWord: true)
        let platform = run("/usr/sbin/ioreg", ["-rd1", "-c", "IOPlatformExpertDevice"], timeout: 5)
        for key in ["IOPlatformSerialNumber", "IOPlatformUUID", "provisioning-UDID"] {
            if let line = platform.split(separator: "\n").first(where: { $0.contains("\"\(key)\"") }),
               let value = line.split(separator: "\"").dropLast().last {
                r.add(String(value), as: key == "IOPlatformSerialNumber" ? "<serial>" : "<hardware id>")
            }
        }
        return r
    }

    // MARK: - Helpers

    nonisolated static func capped(_ text: String, _ limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        let tail = String(decoding: Data(text.utf8).suffix(limit), as: UTF8.self)
        return "[Earlier lines left out to keep the file under \(limit / 1_048_576) MB.]\n" + tail
    }

    nonisolated static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f.string(from: date)
    }

    nonisolated private static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    nonisolated private static func teamID(_ path: String) -> String? {
        let out = run("/usr/bin/codesign", ["-dv", "--verbose=2", path], timeout: 10)
        return out.split(separator: "\n").first { $0.hasPrefix("TeamIdentifier=") }
            .map { String($0.dropFirst("TeamIdentifier=".count)) }
            .flatMap { $0 == "not set" ? nil : $0 }
    }

    /// Run a tool and return its output (stdout and stderr), or a note if it
    /// failed or took too long. Never throws.
    nonisolated static func run(_ tool: String, _ args: [String], timeout: TimeInterval) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return "(\(tool) could not run: \(error.localizedDescription))" }
        var data = Data()
        let reader = DispatchQueue.global(qos: .utility)
        let done = DispatchSemaphore(value: 0)
        reader.async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        let deadline = DispatchTime.now() + timeout
        if done.wait(timeout: deadline) == .timedOut || exited.wait(timeout: deadline) == .timedOut {
            if p.isRunning { p.terminate() }
            return "(\(URL(fileURLWithPath: tool).lastPathComponent) took longer than \(Int(timeout)) s)"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Run blocking work off the main actor; nil if it takes longer than
    /// `seconds` (the work is left to finish on its own).
    nonisolated static func withTimeout<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () -> T) async -> T? {
        await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let lock = NSLock()
            var resumed = false
            func finish(_ value: T?) {
                lock.lock(); defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(returning: value)
            }
            DispatchQueue.global(qos: .utility).async { finish(work()) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { finish(nil) }
        }
    }
}

/// Copies Maestro's own output (its `print` lines) into the diagnostics folder
/// while recording, and still to wherever it went before.
///
/// The copy runs on Foundation's file-handle queue while `stop()` runs on the
/// main actor. They share the two descriptors, so both go through one lock and
/// the copy does nothing once stopped. The file is written with `write(2)`,
/// not `FileHandle.write`: on a closed handle that raises an Objective-C
/// exception, which `try?` does not catch, and it aborted Maestro when Stop
/// Diagnostics was pressed while output was in flight (report 04CB0C0D,
/// 2026-11-21: `closure #1 in StdoutTee.init(file:)` under
/// `_NSFileHandleRaiseOperationExceptionWhileReading`).
private final class StdoutTee: @unchecked Sendable {
    private let pipe = Pipe()
    private let lock = NSLock()
    private var original: Int32
    private var fileFD: Int32
    private var stopped = false

    init(file url: URL) {
        fileFD = open(url.path, O_WRONLY | O_APPEND)
        original = dup(STDOUT_FILENO)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty, let self else { return }
            self.copy(data)
        }
    }

    private func copy(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        data.withUnsafeBytes { bytes in
            if original >= 0 { _ = write(original, bytes.baseAddress, bytes.count) }
        }
        guard fileFD >= 0 else { return }
        // The report's copy gets the time at the start of each line, so a
        // stall can be placed without the helper's log (2026-12-03).
        let stamped = Self.stamped(data, atLineStart: &atLineStart, now: Date())
        stamped.withUnsafeBytes { bytes in _ = write(fileFD, bytes.baseAddress, bytes.count) }
    }

    private var atLineStart = true

    /// `data` with "HH:mm:ss.SSS " before each line that starts in it.
    static func stamped(_ data: Data, atLineStart: inout Bool, now: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS "
        let stamp = Data(formatter.string(from: now).utf8)
        var out = Data(capacity: data.count + 64)
        for byte in data {
            if atLineStart, byte != 0x0A { out.append(stamp) }
            out.append(byte)
            atLineStart = byte == 0x0A
        }
        return out
    }

    func stop() {
        fflush(stdout)
        pipe.fileHandleForReading.readabilityHandler = nil
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        if original >= 0 { dup2(original, STDOUT_FILENO); close(original); original = -1 }
        if fileFD >= 0 { close(fileFD); fileFD = -1 }
        lock.unlock()
        try? pipe.fileHandleForWriting.close()
    }
}
