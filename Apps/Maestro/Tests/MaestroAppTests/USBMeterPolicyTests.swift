import Foundation
import Testing
@testable import MaestroApp
import MaestroCore
@testable import MaestroDevice

/// A fake unit that answers every read with silent meters (or a failure) and
/// counts the reads per vendor request and meter group.
private final class UnitReadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class MeterReadUnit: XPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var reads: [(request: UInt8, group: UInt16)] = []
    private var writeCount = 0
    /// Status the next reads answer with (0 = a good read).
    var status: Int64 = 0
    var payload: Data?
    var peaks: [Float]?
    /// The highest since the last read, as the helper keeps it.
    var heldPeaks: [Float]?
    /// How long each answer of the helper, and of the unit, takes.
    var helperDelay: Duration = .zero, unitDelay: Duration = .zero
    private var peakReadCount = 0
    var peakReads: Int { lock.withLock { peakReadCount } }
    func getSoftwareOutputPeaks() async -> [Float]? {
        lock.withLock { peakReadCount += 1 }
        let answer = heldPeaks ?? peaks
        if heldPeaks != nil { heldPeaks = [0, 0] }
        if helperDelay > .zero { try? await Task.sleep(for: helperDelay) }
        return answer
    }

    var meterReads: [UInt16] { lock.withLock { reads.filter { $0.request == 0x30 }.map(\.group) } }
    var writes: Int { lock.withLock { writeCount } }
    var isConnected: Bool { true }

    func sendSetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, data: Data) async throws {
        lock.withLock { writeCount += 1 }
    }
    func sendGetProperty(bRequest: UInt8, wValue: UInt16, wIndex: UInt16, dataLength: UInt16) async throws -> XPCPropertyReply {
        let status = lock.withLock { () -> Int64 in reads.append((bRequest, wIndex)); return self.status }
        if unitDelay > .zero { try? await Task.sleep(for: unitDelay) }
        return XPCPropertyReply(status: status, data: status == 0 ? (payload ?? Data(count: Int(dataLength))) : Data())
    }
    func getSoftwareMeterLevels() async -> (Float, Float)? { (0, 0) }
    func setSwReturnMute(_ muted: Bool) {}
    func setSwReturnLevel(_ dB: Double) {}
    func setSwReturnProcessing(_ enabled: Bool) {}
    func resetAudioOutput() {}
    func sendMixerParam(usbCmd: UInt8, mixer: UInt16, channel: UInt16, value: UInt8) {}
}

@Suite("USB meter plan")
struct USBMeterPlanTests {
    private static let meterPages: [NavigationArea] = [.input, .output, .mixer]

    @Test("nothing is read while Maestro's window cannot be seen, on any page")
    func hiddenWindowReadsNothing() {
        for area in NavigationArea.allCases {
            let plan = USBMeterPlan.plan(area: area, windowVisible: false, outputGroupUsable: true, mixerTurn: false)
            #expect(!plan.active && plan.reads == 0, "\(area)")
        }
    }

    @Test("pages without meters read nothing")
    func pagesWithoutMeters() {
        for area in NavigationArea.allCases where !Self.meterPages.contains(area) {
            let plan = USBMeterPlan.plan(area: area, windowVisible: true, outputGroupUsable: true, mixerTurn: false)
            #expect(!plan.active && plan.reads == 0, "\(area)")
        }
    }

    @Test("each meter page reads only the groups it shows")
    func groupsPerPage() {
        let input = USBMeterPlan.plan(area: .input, windowVisible: true, outputGroupUsable: true, mixerTurn: false)
        #expect(input.active && input.input && !input.output && !input.mixer)
        let output = USBMeterPlan.plan(area: .output, windowVisible: true, outputGroupUsable: true, mixerTurn: false)
        #expect(output.active && output.output && !output.input && !output.mixer)
        // The Mixer page's two groups in turn.
        for pass in 0..<4 {
            let mixer = USBMeterPlan.plan(area: .mixer, windowVisible: true, outputGroupUsable: true, mixerTurn: pass % 2 == 1)
            #expect(mixer.active && mixer.input == (pass % 2 == 0) && mixer.mixer == (pass % 2 == 1) && !mixer.output)
            let inputs = USBMeterPlan.plan(area: .mixer, windowVisible: true, outputGroupUsable: false, mixerTurn: pass % 2 == 1)
            #expect(inputs.active && inputs.input && !inputs.mixer)
        }
        // Output group known to be residue: software output meters, no unit read.
        let software = USBMeterPlan.plan(area: .output, windowVisible: true, outputGroupUsable: false, mixerTurn: false)
        #expect(software.active && software.reads == 0)
    }

    @Test("the Mixer page's turns: even, or mostly the mixer group for playback only the unit reports")
    func turns() {
        func mixerPasses(_ leads: Bool, _ input: Double) -> [Int] {
            (0..<8).filter { USBMeterPlan.mixerTurn(pass: $0, unitLeads: leads, inputs: [-60, input]) }
        }
        #expect(mixerPasses(false, -60) == [1, 3, 5, 7])
        #expect(mixerPasses(true, -50) == [1, 2, 3, 5, 6, 7])
        #expect(mixerPasses(true, -20) == [1, 3, 5, 7], "an input that shows keeps its pace")
    }

    @Test("no page asks the unit for more than 20 groups a second")
    func readRate() {
        for area in Self.meterPages {
            let plans = (0..<20).map {
                USBMeterPlan.plan(area: area, windowVisible: true, outputGroupUsable: true, mixerTurn: $0 % 4 != 0)
            }
            let time = plans.reduce(Duration.zero) { $0 + $1.interval } / .seconds(1)
            #expect(Double(plans.map(\.reads).reduce(0, +)) / time <= 20, "\(area)")
        }
    }
}

@Suite("USB loss detector")
struct USBLossDetectorTests {
    @Test("one failed read, then a good one, is not a loss")
    func oneFailure() {
        var detector = USBLossDetector()
        let t = Date()
        detector.failed(.readFailed, at: t)
        #expect(detector.isFailing && !detector.lost)
        let r1 = detector.succeeded()
        #expect(!r1)
        #expect(!detector.isFailing)
    }

    @Test("the helper's 2 s meter backoff alone is not a loss")
    func backoffIsNotALoss() {
        var detector = USBLossDetector()
        let t = Date()
        for ms in stride(from: 0, through: 2000, by: 50) {
            detector.failed(.readFailed, at: t.addingTimeInterval(Double(ms) / 1000))
        }
        let r2 = detector.succeeded()
        #expect(!r2)
    }

    @Test("reads failing for longer than the backoff are a loss")
    func sustainedFailure() {
        var detector = USBLossDetector()
        let t = Date()
        detector.failed(.readFailed, at: t)
        detector.failed(.readFailed, at: t.addingTimeInterval(2.6))
        #expect(detector.lost)
        let r3 = detector.succeeded()
        #expect(r3)
        let r4 = detector.succeeded()
        #expect(!r4, "a loss is reported once")
    }

    @Test("the helper saying it has no unit open is a loss at once")
    func unitGone() {
        var detector = USBLossDetector()
        detector.failed(USBLossDetector.failure(for: DeviceConnectionError.notConnected), at: Date())
        let r5 = detector.succeeded()
        #expect(r5)
        #expect(USBLossDetector.failure(for: DeviceConnectionError.transportError("timeout")) == .readFailed)
    }
}

extension StandardDefaultsSuites {
@Suite("USB meter polling and recovery", .serialized)
@MainActor
struct USBMeterPollingTests {
    private func makeState(visible: Bool, area: NavigationArea) throws -> (AppState, XPCDeviceConnection, MeterReadUnit) {
        let state = AppState()
        state.connectionMode = .hardware
        state.transportType = .usb
        state.isHardwareInitialized = true
        state.selectedArea = area
        state.usbMeterWindowVisible = { visible }
        // No heartbeat inside these short runs unless a test asks for one.
        state.usbHealthInterval = .seconds(60)
        let unit = MeterReadUnit()
        let id = try #require(USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID,
            productID: ApogeeUSB.SymphonyIO.pid16ch, deviceUID: "meter-policy-\(UUID())"))
        let usb = XPCDeviceConnection(identifier: id, transport: unit)
        state.device = usb
        // A known unit, so its mixer state can be restored.
        state.primaryBoardType = .optical
        state.primaryBoardSource = .detected
        state.secondaryBoardType = .none
        state.secondaryBoardSource = .detected
        state.unitAIdentity = 0x4D45_5445_5201
        state.unitAIdentityState = .known(0x4D45_5445_5201)
        return (state, usb, unit)
    }

    @Test func cardMixerFallsWithSimultaneousDMAAndSoftware() async throws {
        let (state, usb, _) = try makeState(visible: true, area: .mixer)
        let driver = FakeThunderboltDriver()
        var words = [UInt32](repeating: 0, count: 132)
        words[129] = 128 << 24
        driver.meterWords = words
        state.device = ThunderboltDeviceConnection(identifier: usb.identifier, audioDeviceID: 0, driver: driver)
        let host = CoreAudioDeviceConnection(identifier: usb.identifier, audioDeviceID: 0)
        host.testInjectSoftwareMeterData(inputPeaks: [], outputPeaks: [-3, -.infinity])
        state.meterDevice = host
        var now = 10.0
        state.controlOnlyNow = { now }
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        try await Task.sleep(for: .milliseconds(130))
        let peak = state.mixerMeterLevels
        try #require(peak[0] > -20 && peak[5] > -20)
        host.testInjectSoftwareMeterData(inputPeaks: [], outputPeaks: [-.infinity, -.infinity])
        driver.meterWords = Array(repeating: 0, count: 132)
        now += 0.125
        try await Task.sleep(for: .milliseconds(130))
        for i in [0, 5] { #expect(abs(state.mixerMeterLevels[i] - (peak[i] - 10)) < 0.001) }
    }

    private func makeCardState(visible: Bool = true) throws -> (AppState, ThunderboltDeviceConnection, FakeThunderboltDriver) {
        let (state, usb, _) = try makeState(visible: visible, area: .mixer)
        let driver = FakeThunderboltDriver()
        driver.meterWords = Array(repeating: 0, count: 132)
        let device = ThunderboltDeviceConnection(identifier: usb.identifier, audioDeviceID: 0, driver: driver)
        state.device = device
        return (state, device, driver)
    }

    /// The card writes a frame every 100 ms; one that is ready must not wait
    /// for the loop's next 50 ms pass.
    @Test func newCardFrameEndsTheWait() async throws {
        let (state, device, driver) = try makeCardState()
        let silent = [UInt32](repeating: 0, count: 132)
        state.cardMeterFrames.note(silent, now: ProcessInfo.processInfo.systemUptime - 1)
        // Long deadline: a busy Mac must not decide this.
        #expect(await state.waitForNextMeterPoll(until: .now + .milliseconds(150), cardMeters: device) == .deadline)
        driver.meterWords = silent.map { _ in 128 << 24 }
        #expect(await state.waitForNextMeterPoll(until: .now + .seconds(20), cardMeters: device) == .cardFrame)
        // A page that shows the unit's own meters never looks at the card.
        let reads = driver.meterReadCount
        #expect(await state.waitForNextMeterPoll(until: .now + .milliseconds(60), cardMeters: nil) == .deadline)
        #expect(driver.meterReadCount == reads)
    }

    @Test(arguments: [true, false])
    func meterLoopCatchesCardFramesOnlyWhileVisible(visible: Bool) async throws {
        let (state, _, driver) = try makeCardState(visible: visible)
        let unitReads = UnitReadCount()
        driver.onRead = { if $0 == 0x30 { unitReads.add() } }
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        let limit = ContinuousClock.now + (visible ? .seconds(20) : .milliseconds(800))
        var level: UInt32 = 1
        while state.cardMeterFrames.caughtEarly == 0, ContinuousClock.now < limit {
            level = level % 200 + 1
            driver.meterWords = Array(repeating: level << 24, count: 132)
            try await Task.sleep(for: .milliseconds(97))
        }
        #expect((state.cardMeterFrames.caughtEarly > 0) == visible)
        #expect(unitReads.count == 0, "no meter read goes to the unit for this")
    }

    /// The driver answers a meter read after the command it is busy with. That
    /// wait must not hold up the interface, and the frame the loop's wait
    /// found is shown without reading it again (until 1.0.9 it did both).
    @Test func cardReadsStayOffTheMainThread() async throws {
        let (state, _, driver) = try makeCardState()
        let onMain = UnitReadCount()
        driver.onMeterRead = {
            if Thread.isMainThread { onMain.add() }
            usleep(12_000)
        }
        let shown = Array(repeating: UInt32(128) << 24, count: 132)
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        try await Task.sleep(for: .milliseconds(400))
        driver.meterWords = shown
        let limit = ContinuousClock.now + .seconds(20)
        while state.mixerMeterLevels[5] < -10, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        #expect(state.mixerMeterLevels[5] > -10 && onMain.count == 0)

        // The words the wait found are the ones the next pass shows.
        state.stopMeterPolling()
        let device = try #require(state.device as? ThunderboltDeviceConnection)
        state.cardMeterFrames.note(shown, now: ProcessInfo.processInfo.systemUptime - 1)
        driver.meterWords = shown.map { $0 / 2 }
        #expect(await state.waitForNextMeterPoll(until: .now + .seconds(20), cardMeters: device) == .cardFrame)
        #expect(state.cardMeterWordsFound == driver.meterWords)
    }

    @Test func usbMixerFallsWhenHardwareMasterUnavailable() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .output)
        var echo = Data(count: 64)
        echo.replaceSubrange(32..<40, with: [0xc0, 0x30, 0, 0, 1, 0, 64, 0])
        unit.payload = echo
        var now = 10.0
        state.controlOnlyNow = { now }
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        let limit = ContinuousClock.now + .seconds(2)
        while !state.tdmOutputMeteringUnavailable && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(state.tdmOutputMeteringUnavailable)
        state.selectedArea = .mixer
        state.usbMasterMeterGains = [1, 1]
        unit.payload = nil
        unit.peaks = [1, 1]
        try await Task.sleep(for: .milliseconds(150))
        let peak = state.mixerMeterLevels
        try #require(peak.allSatisfy { $0 > -20 })
        unit.peaks = [0, 0]
        now += 0.125
        try await Task.sleep(for: .milliseconds(150))
        for i in peak.indices { #expect(abs(state.mixerMeterLevels[i] - (peak[i] - 10)) < 0.001) }
    }

    /// The unit has reported mixer meters, and a click plays from the Mac: the
    /// Mixer page shows it without waiting for the unit, asks it for one group
    /// at a time, and the input strips keep their pace.
    @Test func usbMixerShowsPlaybackBetweenUnitReads() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .mixer)
        unit.payload = Data(repeating: 0x01, count: 64)   // about -36 dBFS everywhere
        state.startMeterPolling()
        state.usbMasterMeterGains = [0.5, 0]   // starting works them out from saved settings
        defer { state.stopMeterPolling() }
        let limit = ContinuousClock.now + .seconds(20)
        while !(state.mixerMeterLevels[4] > -40 && state.inputMeterLevels[0] > -40), ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(state.mixerMeterLevels[4] > -40)
        unit.peaks = [1, 1]
        while state.mixerMeterLevels[0] < -1, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        #expect(state.mixerMeterLevels[0] == 0 && abs(state.mixerMeterLevels[4] + 6.02) < 0.1)
        #expect(state.mixerMeterLevels[6] < -30, "mixer 2's Master does not take it")
        // In turn once the inputs show (the first reads settle that).
        let settled = unit.meterReads.count + 2
        while unit.meterReads.count < settled + 6, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        let reads = unit.meterReads.dropFirst(settled)
        #expect(zip(reads, reads.dropFirst()).allSatisfy { $0 != $1 } && Set(reads) == [0, 2], "reads \(unit.meterReads)")
    }

    /// The helper keeps a peak until it is read, and no other page reads it.
    @Test func soundPlayedOnAnotherPageDoesNotShowLater() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .mixer)
        unit.heldPeaks = [1, 1]   // from before the meters started
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        try await Task.sleep(for: .milliseconds(300))
        #expect(state.mixerMeterLevels.allSatisfy { $0 == -60 }, "\(state.mixerMeterLevels)")
        state.selectedArea = .deviceSettings
        try await Task.sleep(for: .milliseconds(400))
        unit.heldPeaks = [1, 1]
        let reads = unit.meterReads.count
        state.selectedArea = .mixer
        let limit = ContinuousClock.now + .seconds(20)
        while unit.meterReads.count < reads + 3, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        #expect(state.mixerMeterLevels.allSatisfy { $0 == -60 }, "\(state.mixerMeterLevels)")
        unit.heldPeaks = [1, 1]
        while state.mixerMeterLevels[0] < -20, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        #expect(state.mixerMeterLevels[0] > -20, "a sound played now shows")
    }

    /// Also with the window hidden, which the quick reads must notice too.
    @Test func soundPlayedWhileHiddenDoesNotShowLater() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .mixer)
        unit.heldPeaks = [0, 0]
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        try await Task.sleep(for: .milliseconds(300))
        state.usbMeterWindowVisible = { false }
        try await Task.sleep(for: .milliseconds(400))
        let hidden = unit.peakReads
        unit.heldPeaks = [1, 1]
        try await Task.sleep(for: .milliseconds(300))
        #expect(unit.peakReads == hidden, "nobody asks the helper while hidden")
        state.usbMeterWindowVisible = { true }
        let limit = ContinuousClock.now + .seconds(20)
        while unit.peakReads < hidden + 6, ContinuousClock.now < limit {
            #expect(state.mixerMeterLevels.allSatisfy { $0 == -60 })
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A slow unit, and a helper that takes a moment: a click shows while the
    /// unit has not answered, rises once and is not lost.
    @Test func aClickShowsWhileTheUnitIsSlow() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .mixer)
        unit.heldPeaks = [0, 0]
        unit.helperDelay = .milliseconds(5); unit.unitDelay = .milliseconds(400)
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        let limit = ContinuousClock.now + .seconds(20)
        while unit.peakReads < 4, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<3 {
            while state.mixerMeterLevels[0] > -60, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
            let reads = unit.meterReads.count, before = unit.peakReads
            unit.heldPeaks = [1, 1]
            var rises = 0, last = -60.0, shownAfter: Int?
            let end = ContinuousClock.now + .milliseconds(600)
            while ContinuousClock.now < end {
                let level = state.mixerMeterLevels[0]
                if level > last { rises += 1; shownAfter = shownAfter ?? unit.meterReads.count - reads }
                last = level
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(rises == 1, "rises \(rises)")
            #expect((shownAfter ?? 9) <= 1 && unit.peakReads - before > 6, "after \(String(describing: shownAfter)) unit reads")
        }
    }

    /// The Mixer page reads the inputs on every other pass; the strips fall on
    /// each, and never below what was last read.
    @Test func usbMixerStripsFallOnEveryPass() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .mixer)
        unit.payload = Data(repeating: 0x01, count: 64)   // about -36 dBFS everywhere
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        let limit = ContinuousClock.now + .seconds(20)
        while state.inputMeterLevels[0] < -40, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        let steady = state.inputMeterLevels[0]
        for _ in 0..<40 {
            #expect(state.inputMeterLevels[0] == steady)
            try await Task.sleep(for: .milliseconds(5))
        }
        unit.payload = Data(count: 64)
        var levels: Set<Double> = [steady]
        let reads = unit.meterReads.count
        while state.inputMeterLevels[0] > -60, ContinuousClock.now < limit {
            levels.insert(state.inputMeterLevels[0])
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(state.inputMeterLevels[0] == -60)
        let inputReads = unit.meterReads.dropFirst(reads).filter { $0 == 0 }.count
        #expect(levels.count > inputReads, "\(levels.count) steps in \(inputReads) reads")
    }

    @Test func usbDiscardsFirstReplyAfterFailedSwitch() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .input)
        unit.status = -1
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        let limit = ContinuousClock.now + .seconds(3)
        while !state.usbLoss.isFailing && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        try #require(state.usbLoss.isFailing)
        unit.payload = Data(repeating: 0x3f, count: 64)
        unit.status = 0
        while state.usbLoss.isFailing && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!state.usbLoss.isFailing)
        #expect(state.inputMeterLevels.allSatisfy { $0 == -60 })
        try await Task.sleep(for: .milliseconds(110))
        #expect(state.inputMeterLevels.contains { $0 > -20 })
    }

    @Test func zeroUSBReplyStartsFallingImmediately() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .input)
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        let deadline = ContinuousClock.now + .seconds(2)
        while unit.meterReads.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!unit.meterReads.isEmpty)
        state.inputMeterLevels = Array(repeating: -5, count: 8)
        try await Task.sleep(for: .milliseconds(160))
        #expect(state.inputMeterLevels[0] < -7 && state.inputMeterLevels[0] > -18)
    }

    @Test func usbMeterStatsIncludeReadFailures() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .input)
        var now = 100.0
        state.controlOnlyNow = { now }
        state.startMeterPolling()
        defer { state.stopMeterPolling() }
        try await Task.sleep(for: .milliseconds(160))
        unit.status = -1
        now += 5
        try await Task.sleep(for: .milliseconds(140))
        unit.status = 0
        now += 6
        try await Task.sleep(for: .milliseconds(1050))
        let line = state.diagnosticsText.components(separatedBy: "\n").last { $0.contains("USB Audio meter reads") }
        #expect(line?.contains("failed=1") == true && line?.contains("skipped=0") == true)
    }

    @Test("with the window hidden the meter loop reads nothing from the unit")
    func hiddenWindowPollsNothing() async throws {
        let (state, _, unit) = try makeState(visible: false, area: .input)
        state.startMeterPolling()
        try await Task.sleep(for: .milliseconds(400))
        state.stopMeterPolling()
        #expect(unit.meterReads.isEmpty)
    }

    @Test("a page without meters reads nothing; the Input page reads the input group only")
    func pageDecidesReads() async throws {
        let (state, _, unit) = try makeState(visible: true, area: .outputRouting)
        state.startMeterPolling()
        try await Task.sleep(for: .milliseconds(300))
        #expect(unit.meterReads.isEmpty)
        state.selectedArea = .input
        try await Task.sleep(for: .milliseconds(500))
        state.stopMeterPolling()
        let reads = unit.meterReads
        #expect(!reads.isEmpty)
        #expect(reads.allSatisfy { $0 == 0 }, "Input page: no mixer or output group: \(reads)")
    }

    @Test("the heartbeat asks once while nothing else has, and not at all right after a meter read")
    func heartbeat() async throws {
        let (state, _, unit) = try makeState(visible: false, area: .input)
        await state.usbHealthTick()
        #expect(unit.meterReads.count == 1)
        state.usbLastReadOutcomeAt = Date()
        await state.usbHealthTick()
        #expect(unit.meterReads.count == 1)
    }

    @Test("one failed read does not restore the unit")
    func oneFailedReadDoesNotRestore() async throws {
        let (state, _, unit) = try makeState(visible: false, area: .input)
        unit.status = -1
        await state.usbHealthTick()
        unit.status = 0
        state.usbLastReadOutcomeAt = .distantPast
        await state.usbHealthTick()
        #expect(state.deviceRecoveryCount == 0)
        #expect(!state.usbLoss.isFailing)
    }

    @Test("the helper with no unit open, then a good read: the unit is restored")
    func realLossRestores() async throws {
        let (state, _, unit) = try makeState(visible: false, area: .input)
        unit.status = XPCDeviceConnection.helperStatusUnitNotOpen
        await state.usbHealthTick()
        #expect(state.usbLoss.lost)
        unit.status = 0
        state.usbLastReadOutcomeAt = .distantPast
        await state.usbHealthTick()
        #expect(state.deviceRecoveryCount == 1)
    }

    @Test("USB recovery invalidates the mute settle boundary")
    func recoveryInvalidatesMuteSettled() async throws {
        let (state, usb, _) = try makeState(visible: false, area: .input)
        state.monitorMutesSettled = MonitorMutesSettled(
            connection: usb, generation: state.unitAGeneration, recoveryCount: nil,
            outputs: [.headphone1])
        state.recoverUSBUnit(usb)
        #expect(state.monitorMutesSettled == nil)
    }

    @Test("an older helper (-1 for everything): reads failing past the backoff are a loss")
    func sustainedFailureRestores() async throws {
        let (state, _, _) = try makeState(visible: false, area: .input)
        state.noteUSBReadFailed(DeviceConnectionError.transportError("x"))
        state.usbLoss.failed(.readFailed, at: Date().addingTimeInterval(3))
        state.noteUSBReadSucceeded()
        #expect(state.deviceRecoveryCount == 1)
    }

    @Test("a replug with Maestro open: the loss ends after this connection's restore began, and the unit is restored once")
    func replugRestoresOnce() async throws {
        let (state, usb, unit) = try makeState(visible: false, area: .input)
        // Unplugged: the helper has no unit open.
        unit.status = XPCDeviceConnection.helperStatusUnitNotOpen
        await state.usbHealthTick()
        #expect(state.usbLoss.lost)
        // Plugged back in: the connect restore runs for this connection...
        unit.status = 0
        await state.restoreUSBUnit(usb, helperMixer: 0)
        #expect(state.usbRestoreRuns == 1)
        // Its mute step settled; the covered recovery below must not undo it.
        state.monitorMutesSettled = MonitorMutesSettled(
            connection: usb, generation: state.unitAGeneration, recoveryCount: nil,
            outputs: [.headphone1, .headphone2])
        // ...and the meter loop's first good read after it ends the loss.
        state.usbLastReadOutcomeAt = .distantPast
        await state.usbHealthTick()
        await state.usbRestoreServiceTask?.value
        await state.usbRestoreTask?.value
        #expect(!state.usbLoss.lost)
        #expect(state.deviceRecoveryCount == 0)
        #expect(state.usbRestoreRuns == 1, "not a second restore for the same connection")
        #expect(state.monitorMutesSettled != nil, "mute changes are still saved after the covered recovery")
        state.hp1Muted = true
        #expect(usb.savedMonitorMute(.headphone1) == true)
    }

    @Test("the removal of the unit forgets the loss the old connection saw")
    func removalForgetsLoss() async throws {
        let (state, _, unit) = try makeState(visible: false, area: .input)
        unit.status = XPCDeviceConnection.helperStatusUnitNotOpen
        await state.usbHealthTick()
        #expect(state.usbLoss.lost)
        state.invalidateUnitAIdentity()
        #expect(!state.usbLoss.lost && !state.usbLoss.isFailing)
    }

    @Test("a restore of an earlier connection does not cover a loss on this one")
    func earlierRestoreDoesNotCover() async throws {
        let (state, _, _) = try makeState(visible: false, area: .input)
        state.usbRestoredGeneration = state.unitAGeneration
        state.usbRestoreStarted = USBRestoreStart(generation: UUID(), at: Date(), reachedUnit: true)
        #expect(!state.usbRestoreCoversLoss(since: Date().addingTimeInterval(-10)))
        // This connection's, but begun before the loss: the unit came back
        // from a power cycle after it, and is restored.
        state.usbRestoreStarted = USBRestoreStart(generation: state.unitAGeneration,
                                                  at: Date().addingTimeInterval(-10), reachedUnit: true)
        #expect(!state.usbRestoreCoversLoss(since: Date()))
        state.usbRestoreStarted = USBRestoreStart(generation: state.unitAGeneration, at: Date(), reachedUnit: true)
        #expect(state.usbRestoreCoversLoss(since: Date().addingTimeInterval(-1)))
    }

    @Test("a loss is covered only by a restore that completed, is owed or is running, and reached the unit")
    func coveringRestoreMustCount() async throws {
        let (state, _, _) = try makeState(visible: false, area: .input)
        let lossBegan = Date().addingTimeInterval(-1)
        state.usbRestoreStarted = USBRestoreStart(generation: state.unitAGeneration, at: Date(), reachedUnit: true)
        // Began after the loss but neither completed, owed nor running: it
        // stopped part way (the connection went away under it, say).
        state.usbRestoredGeneration = nil
        state.usbRestoreOwed = false
        #expect(!state.usbRestoreCoversLoss(since: lossBegan))
        state.usbRestoreOwed = true
        #expect(state.usbRestoreCoversLoss(since: lossBegan), "owed: it runs again")
        state.usbRestoreOwed = false
        state.usbRestoredGeneration = state.unitAGeneration
        #expect(state.usbRestoreCoversLoss(since: lossBegan), "completed")
        // Completed, but nothing it sent or read reached a unit.
        state.usbRestoreStarted?.reachedUnit = false
        #expect(!state.usbRestoreCoversLoss(since: lossBegan))
        // Running now: it is the one for this return.
        state.usbRestoredGeneration = nil
        state.usbRestoreTask = Task { @MainActor in }
        #expect(state.usbRestoreCoversLoss(since: lossBegan))
        state.usbRestoreTask = nil
    }

    @Test("while reads fail the tick does not retry an owed restore")
    func noRetryWhileFailing() async throws {
        let (state, _, unit) = try makeState(visible: false, area: .input)
        state.usbRestoreOwed = true
        state.usbRestoreRetryAfter = .distantPast
        unit.status = -1
        await state.usbHealthTick()
        #expect(state.usbLoss.isFailing)
        #expect(state.usbRestoreServiceTask == nil)
        #expect(state.usbRestoreRetryAttempts == 0)
    }

    @Test("the front panel is read every 300 ms with Maestro's window visible, once a second without")
    func frontPanelInterval() {
        #expect(AppState.usbFrontPanelSyncInterval(windowVisible: true) == .milliseconds(300))
        #expect(AppState.usbFrontPanelSyncInterval(windowVisible: false) == .seconds(1))
    }

    @Test("over USB the Mixer page never re-sends a mixer it shows, and resends on reset only once it is written")
    func mixerPageWrites() throws {
        let (state, usb, _) = try makeState(visible: true, area: .mixer)
        #expect(!state.mixerPageMayWriteStrips(mixer: 0, recalling: true), "before the restore")
        #expect(!state.mixerPageMayWriteStrips(mixer: 0, recalling: false), "a reset before the restore")
        state.usbMixersWritten = (state.unitAGeneration, usb.helperEpoch, [true, false])
        #expect(!state.mixerPageMayWriteStrips(mixer: 0, recalling: true), "page open after the restore")
        #expect(state.mixerPageMayWriteStrips(mixer: 0, recalling: false), "a reset after the restore")
        #expect(!state.mixerPageMayWriteStrips(mixer: 1, recalling: false), "a mixer not written")
    }

    @Test("not USB: the Mixer page writes as before")
    func mixerPageWritesOffUSB() {
        let state = AppState()
        state.device = nil
        #expect(state.mixerPageMayWriteStrips(mixer: 0, recalling: true))
    }
}
}
