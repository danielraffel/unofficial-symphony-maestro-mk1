import AppKit
import MaestroCore
import MaestroDevice
import SwiftUI
import Testing
@testable import MaestroApp

// Other suites put the shared defaults back as they found them, so these take
// turns with them.
extension StandardDefaultsSuites {
/// Two Symphony I/Os, or one with converters behind it, on the Input and
/// Output pages.
@Suite("Several units on a page", .serialized)
@MainActor
struct UnitRackPageTests {
    final class Device: DeviceConnection, @unchecked Sendable {
        let identifier = USBDeviceIdentifier(vendorID: ApogeeUSB.vendorID, productID: 0x12, deviceUID: "rack")!
        var isConnected = true
        var writes: [PropertyAddress] = []
        var reads = 0
        /// What it answers; anything else fails, as on a unit without it.
        var values: [AudioPropertySelector: PropertyValue] = [:]
        /// Writes wait while set.
        var held = false
        /// Shared by both devices, to see whether two reads were ever under way.
        final class Traffic: @unchecked Sendable { var now = 0; var most = 0 }
        let traffic: Traffic
        init(_ traffic: Traffic = Traffic()) { self.traffic = traffic }

        @MainActor private func begin() { traffic.now += 1; traffic.most = max(traffic.most, traffic.now); reads += 1 }
        @MainActor private func end() { traffic.now -= 1 }
        func getProperty(_ address: PropertyAddress) async throws -> PropertyValue {
            await begin()
            try? await Task.sleep(for: .milliseconds(1))
            await end()
            if let value = values[address.selector] { return value }
            throw DeviceConnectionError.unsupportedProperty(address.selector)
        }
        @MainActor private func record(_ address: PropertyAddress) { writes.append(address) }
        func setProperty(_ address: PropertyAddress, value: PropertyValue) async throws {
            await record(address)
            while held { try await Task.sleep(for: .milliseconds(2)) }
        }
        func hasProperty(_ address: PropertyAddress) async -> Bool { true }
        func isPropertySettable(_ address: PropertyAddress) async -> Bool { true }
        func addListener(_ listener: PropertyListener, for address: PropertyAddress) async {}
        func removeListener(_ listener: PropertyListener, for address: PropertyAddress) async {}
        func disconnect() async { isConnected = false }
    }

    private func state(second: String? = "16x16", converters: String? = nil) throws -> AppState {
        let s = AppState()
        s.primaryBoardType = .analogADDA16
        s.secondaryBoardType = .optical
        s.primaryBoardSource = .simulated
        s.secondaryBoardSource = .simulated
        s.device = Device()
        s.connectionMode = .simulated
        if let second {
            s.applySecondUnitSimulation(try #require(SecondUnitSimulation.parse(second)), identifier: s.device!.identifier)
        }
        if let converters {
            let both = try #require(ConverterSystem(simulationName: converters + "|" + converters))
            s.converterSystem = ConverterSystem(source: .simulation, ports: [[], both.ports[1]], port2Counted: true)
            s.transportType = .thunderbolt
            s.syncPort2ConverterMeterLevels()
        }
        return s
    }

    /// Folding choices are kept in the test process's own defaults.
    private func forgetLayout() {
        for key in [ConverterDisplay.key, ConverterDisplay.stackedKey, ConverterDisplay.unitsStackedKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Puts the test process's defaults back as they are now.
    private func keepDefaults() -> () -> Void {
        let defaults = UserDefaults.standard, before = defaults.dictionaryRepresentation()
        return {
            for key in defaults.dictionaryRepresentation().keys where before[key] == nil { defaults.removeObject(forKey: key) }
            for (key, value) in before { defaults.set(value, forKey: key) }
        }
    }

    // MARK: Which units

    @Test("One Symphony I/O, or converters alone, keep their own page")
    func singleUnitPagesStay() throws {
        let one = try state(second: nil)
        #expect(one.rackSections(input: true) == [.symphony(.a)])
        #expect(!one.showsUnitRack(input: true) && !one.showsUnitRack(input: false))
        #expect(one.foldableUnits(input: true).isEmpty)
        let converters = AppState()
        converters.converterSystem = try #require(ConverterSystem(simulationName: "ad16x+da16x+ad16x"))
        converters.connectedUnit = converters.converterSystem?.connectedUnit
        #expect(converters.rackSections(input: true).isEmpty && !converters.showsUnitRack(input: true))
        #expect(converters.foldableUnits(input: true).count == 2)
    }

    @Test("Both Symphony I/Os, whichever is chosen elsewhere, and only while there are two")
    func twoSymphonies() throws {
        let s = try state()
        for chosen in [DeviceUnit.a, .b] {
            s.selectedUnit = chosen
            for input in [true, false] { #expect(s.rackSections(input: input) == [.symphony(.a), .symphony(.b)]) }
        }
        #expect(s.foldableUnits(input: true).map(\.title) == ["Unit A (Symphony I/O)", "Unit B (Symphony I/O)"])
        for page in ["Input", "Output"] { #expect(!UnitPicker.isPerUnit(page: page)) }
        for page in ["Input Routing", "Device Settings"] { #expect(UnitPicker.isPerUnit(page: page)) }
        s.unitBDevice = nil
        #expect(s.rackSections(input: true) == [.symphony(.a)])
    }

    @Test("The most Apogee allows: a Symphony I/O and four converters, in shortcut order")
    func symphonyAndFourConverters() throws {
        let s = try state(second: nil, converters: "ad16x+da16x+ad16x+da16x")
        #expect(s.port2ConverterSection?.units.count == 4)
        // Each page has the converters with channels on it.
        #expect(s.rackSections(input: true) == [.symphony(.a), .converter(0), .converter(2)])
        #expect(s.rackSections(input: false) == [.symphony(.a), .converter(1), .converter(3)])
        #expect(s.foldableUnits(input: true).map(\.title)
                == ["Unit A (Symphony I/O)", "Unit B (AD-16X)", "Unit D (AD-16X)"])
        // Nothing to choose between where the converter has no channels.
        let player = try state(second: nil, converters: "da16x")
        #expect(!player.showsUnitRack(input: true) && player.showsUnitRack(input: false))
    }

    // MARK: Layout and folding

    @Test("Two Symphony I/Os open stacked, converters beside theirs, and the choice is kept")
    func layoutChoice() throws {
        let store = ScratchUserDefaults(suiteName: "UnitRackPageTests.layout.\(UUID().uuidString)")!
        let display = ConverterDisplay(defaults: store)
        #expect(display.unitsAreStacked(symphonies: 2) && !display.unitsAreStacked(symphonies: 1))
        display.stackUnits(false)
        let next = ConverterDisplay(defaults: store)
        #expect(!next.unitsAreStacked(symphonies: 2))
        // Converters alone have their own.
        #expect(!next.isStacked)
        next.isStacked = true
        #expect(!ConverterDisplay(defaults: store).unitsAreStacked(symphonies: 2))
    }

    @Test("Folding, and the clicks with keys held, go across Symphony I/Os and converters")
    func foldingAcrossKinds() throws {
        defer { forgetLayout() }
        let s = try state(second: nil, converters: "ad16x+ad16x")
        let page = s.foldableUnits(input: true).map(\.id), display = s.converterDisplay
        #expect(page.count == 3 && Set(page).count == 3)
        func folded() -> [Bool] { page.map { display.isFolded($0, page: page) } }
        display.setAll(page, folded: false)
        display.click(page[2], page: page, keys: .command)
        #expect(folded() == [true, true, false])
        display.click(page[0], page: page, keys: [])
        #expect(folded() == [false, true, false])
        display.click(page[2], page: page, keys: .shift)
        #expect(folded() == [true, true, true])
        display.click(page[0], page: page, keys: .option)
        #expect(folded() == [false, false, false])
        // The Symphony I/O shows again once it is alone.
        #expect(!display.isFolded(page[0], page: [page[0]]))
    }

    @Test("A unit further along a long row waits for the strips in view")
    func buildOrder() {
        let ids = Array(0..<16)
        let visible = StripBuildOrder.steps(ids, openingOffset: 0, viewportWidth: 1220, deferAbove: 0)
        #expect((0..<10).allSatisfy { visible[$0] == nil } && (10..<16).allSatisfy { visible[$0] != nil })
        let away = StripBuildOrder.steps(ids, openingOffset: -3000, viewportWidth: 1220, deferAbove: 0)
        #expect(ids.allSatisfy { away[$0] != nil })
        #expect(StripBuildOrder.steps(ids, openingOffset: 0, viewportWidth: 1220).isEmpty)
    }

    /// Opened with the Symphony I/O folded, the converters' meters were cut off.
    @Test("With the Symphony I/O folded from the start, its converters are as tall as when it was open",
          arguments: [true, false])
    func foldedHeightMatchesStrips(input: Bool) async throws {
        defer { forgetLayout() }
        var heights: [CGFloat] = []
        for folded in [false, true] {
            forgetLayout()
            let s = try state(second: nil, converters: "dd16x")
            s.setShowTrims(false, input: input, unit: .a)
            let ids = s.foldableUnits(input: input).map(\.id)
            s.converterDisplay.stackUnits(true)
            s.converterDisplay.setAll([ids[0]], folded: folded)
            // Shorter than the rows, so the page is as tall as they are.
            let window = window(UnitRackPage(appState: s, input: input).environment(s), width: 1400, height: 200)
            defer { window.close() }
            try await settle(window, 30)
            func scroll(_ view: NSView) -> NSScrollView? {
                (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroll).first
            }
            let rack = try #require(scroll(window.contentView!)?.documentView)
            heights.append(rack.frame.height)
        }
        #expect(heights[0] - heights[1] == ConverterUnitPanel.symphonyStripHeight(input: input) - ConverterUnitPanel.foldedRowHeight)
    }

    #if DEBUG
    /// A preamp card's extra rows once made its unit end lower than the other,
    /// and took room under every strip with no input at Mic or Instrument.
    @Test("Strips grow together while an input is at Mic or Instrument, and only then",
          arguments: [nil, .a, .b] as [DeviceUnit?], [false, true])
    func stripsGrowOnlyForMicInputs(micPreOn unit: DeviceUnit?, trims: Bool) async throws {
        let putBack = keepDefaults()
        defer { putBack(); DrawnControls.record = nil; DrawnControls.frame = nil }
        let s = try state(second: unit == nil ? nil : unit == .b ? "optical+micPre8" : "16x16")
        if unit != .b { s.primaryBoardType = .optical; s.secondaryBoardType = .micPre8 }
        s.isHardwareInitialized = true
        for shown in [DeviceUnit.a, .b] { s.setShowTrims(trims, input: true, unit: shown) }
        for store in [s.channelStateStore, s.unitBChannelStateStore] {
            store.save((0..<16).map { _ in InputChannelState() }, for: ChannelStateStore.inputKey)
        }
        s.converterDisplay.setAll(s.foldableUnits(input: true).map(\.id), folded: false)
        s.converterDisplay.stackUnits(false)
        var levels: [[(String, () -> Void)]] = [], frames: [String: CGRect] = [:]
        DrawnControls.record = { help, control in
            if help.hasPrefix("Analog Level"), case .menu(let options) = control, options.contains(where: { $0.0 == "Mic" }) {
                levels.append(options)
            }
        }
        DrawnControls.frame = { frames[$0] = $1 }
        let window = unit == nil ? window(AudioInputControlsView(appState: s, unit: .a).environment(s), width: 2200)
            : window(UnitRackPage(appState: s, input: true).environment(s))
        defer { window.close() }
        func settled(_ name: String) async throws -> (first: CGRect, heights: Set<CGFloat>) {
            try await settle(window, 60)
            if let folder = ProcessInfo.processInfo.environment["MAESTRO_PAIR_SHOTS"] {
                let host = try #require(window.contentView)
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder)
                    .appendingPathComponent("normal-\(unit?.name ?? "one")-\(trims ? "trims" : "plain")-\(name).png"))
            }
            return (try #require(frames["0.0"]), Set(frames.values.map { $0.height.rounded() }))
        }
        let line = try await settled("line")
        levels = levels.suffix(1) // the same strip throughout
        let strip = levels[0]
        try #require(strip.first { $0.0 == "Mic" }).1()
        let mic = try await settled("mic")
        try #require(strip.first { $0.0 == "+4 dBu" }).1()
        let back = try await settled("back")
        #expect(frames.count == (unit == nil ? 8 : unit == .a ? 24 : 32), "\(frames.keys.sorted())")
        #expect(line.heights.count == 1 && mic.heights.count == 1 && back.heights == line.heights, "\(line) \(mic) \(back)")
        // What a strip not built yet takes, so the row does not move as it opens.
        #expect(line.first.height == ConverterUnitPanel.symphonyStripHeight(input: true, trims: trims))
        #expect(mic.first.height == ConverterUnitPanel.symphonyStripHeight(input: true, trims: trims, preampRows: true))
        #expect(mic.first.minX == line.first.minX && mic.first.minY == line.first.minY, "\(line.first) \(mic.first)")
    }
    #endif

    #if DEBUG
    private func slice() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }

    /// Every kind of row, for looking at. By hand.
    @Test("Pictures of converter and folded rows", .enabled(if: ProcessInfo.processInfo.environment["MAESTRO_ROW_SHOTS"] != nil),
          arguments: [true, false])
    func drawRows(input: Bool) async throws {
        defer { forgetLayout() }
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MAESTRO_ROW_SHOTS"]))
        for (kind, folds, stacked) in [("converters", 0, false), ("converters", 1, false), ("converters", 9, false), ("converters", 1, true),
                                       ("mixed", 0, false), ("mixed", 1, false), ("mixed", 1, true), ("two", 1, false), ("two", 9, false), ("two", 1, true)] {
            forgetLayout()
            let s: AppState
            if kind == "converters" {
                s = AppState()
                s.converterSystem = try #require(ConverterSystem(simulationName: "ad16x+da16x+ad16x+da16x"))
                s.connectedUnit = s.converterSystem?.connectedUnit
                s.converterDisplay.isStacked = stacked
            } else {
                s = try state(second: kind == "two" ? "16x16" : nil, converters: kind == "two" ? nil : "ad16x+da16x")
                s.primaryBoardType = .optical
                s.secondaryBoardType = .micPre8
                s.converterDisplay.stackUnits(stacked)
            }
            let ids = s.foldableUnits(input: input).map(\.id)
            s.converterDisplay.setAll(ids, folded: false)
            s.converterDisplay.setAll(Array(ids.prefix(folds)), folded: true)
            let window = input ? window(InputControlsView(appState: s).environment(s), width: 3000)
                : window(OutputControlsView(appState: s).environment(s), width: 3000)
            defer { window.close() }
            try await settle(window, 60)
            let host = try #require(window.contentView)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(
                "\(input ? "in" : "out")-\(kind)-\(folds)-\(stacked ? "stacked" : "row").png"))
        }
    }

    /// Draws the page many times while Show Trims changes its height, and finds
    /// where a strip and each column beside it end. By hand: it needs an idle Mac.
    @Test("The strips and the columns beside them change height together", .enabled(if:
        ProcessInfo.processInfo.environment["MAESTRO_HEIGHT_STEPS"] != nil), arguments: (ProcessInfo.processInfo.environment["MAESTRO_HEIGHT_STEPS"] ?? "").split(separator: ",").map(String.init))
    func columnsFollowTheStrips(_ change: String) async throws {
        let input = change != "output", mic = change.hasSuffix("mic")
        let putBack = keepDefaults()
        let seconds = Animation.stripHeightSeconds
        defer { putBack(); DrawnControls.frame = nil; DrawnControls.record = nil; Animation.stripHeightSeconds = seconds }
        Animation.stripHeightSeconds = 3
        let s = try state(second: nil)
        s.primaryBoardType = .optical
        s.secondaryBoardType = .micPre8
        s.isHardwareInitialized = true
        s.setShowTrims(false, input: input, unit: .a)
        var frames: [String: CGRect] = [:]
        DrawnControls.frame = { frames[$0] = $1 }
        var levels: [(String, () -> Void)] = []
        DrawnControls.record = { help, control in
            if help.hasPrefix("Analog Level"), case .menu(let options) = control, options.contains(where: { $0.0 == "Mic" }) {
                levels = options
            }
        }
        var hd: AppState?
        func set(_ level: AnalogInputLevel, _ channel: Int) async throws {
            let page = try #require(hd.flatMap { ControlOnlyPage($0) })
            await page.edit(try #require(page.settings[.channel(.input, channel, .level)]), to: UInt8(level.rawValue)).value
        }
        if change == "hd mic" {
            let simulated = AppState(arguments: ["--simulate-control-only", "hd", "--simulate-cards", "3,1"])
            await simulated.completeLaunchDiscovery()
            simulated.selectedArea = .input
            hd = simulated
            try await set(.plus4dBu, 0)
            try await set(.plus4dBu, 1)
        }
        let window = hd != nil ? window(InputControlsView(appState: hd!).environment(hd!), width: 1700)
            : input ? window(AudioInputControlsView(appState: s, unit: .a).environment(s), width: 1700)
            : window(AudioOutputControlsView(appState: s, unit: .a).environment(s), width: 1700)
        defer { window.close() }
        try await settle(window, 60)
        let host = try #require(window.contentView)
        let last = try #require(frames["0.7"])
        // Inside the last strip, the panel after it, and an ADAT column.
        let columns = [last.minX + 3, last.maxX + 30, last.maxX + (input ? 250 : 420)].map { Int($0) }
        var taken: [(Duration, NSBitmapImageRep)] = []
        func take(_ time: Duration) throws {
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            taken.append((time, rep))
        }
        func ends(_ rep: NSBitmapImageRep) -> [Int] {
            let scale = rep.pixelsWide / Int(host.bounds.width)
            return columns.map { x in
                let ground = rep.colorAt(x: x * scale, y: rep.pixelsHigh - 60)
                return (0..<rep.pixelsHigh - 60).last { rep.colorAt(x: x * scale, y: $0) != ground }.map { $0 / scale } ?? -1
            }
        }
        for shown in [true, false] {
            taken = []
            try take(.zero)
            if hd != nil {
                try await set(shown ? .mic : .plus4dBu, 2)
            } else if mic {
                try #require(levels.first { $0.0 == (shown ? "Mic" : "+4 dBu") }).1()
            } else {
                s.setShowTrims(shown, input: input, unit: .a)
            }
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .milliseconds(3600) {
                for _ in 0..<12 { slice(); try await Task.sleep(for: .milliseconds(5)) }
                try take(ContinuousClock.now - start)
            }
            print("steps", change, shown ? "grow" : "shrink", frames["0.7"]!.height)
            for (index, (time, rep)) in taken.enumerated() {
                print("steps", time, ends(rep))
                if let folder = ProcessInfo.processInfo.environment["MAESTRO_PAIR_SHOTS"] {
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder)
                        .appendingPathComponent("step-\(change)-\(shown ? "grow" : "shrink")-\(index).png"))
                }
            }
        }
    }
    #endif

    @Test("Show Trims covers both units")
    func trimsButton() throws {
        let s = try state()
        s.setShowTrims(false, input: true, unit: .a)
        s.setShowTrims(true, input: true, unit: .b)
        #expect(!s.showsTrims(input: true))
        s.toggleTrims(input: true)
        #expect(s.showTrims(input: true, unit: .a) && s.showTrims(input: true, unit: .b))
        s.toggleTrims(input: true)
        #expect(!s.showTrims(input: true, unit: .a) && !s.showTrims(input: true, unit: .b))
    }

    // MARK: The page itself

    @Observable final class Harness { var reset: RackReset? }

    /// Both units' sections, as `UnitRackPage` makes them.
    private struct Sections: View {
        let state: AppState, input: Bool, harness: Harness
        let loads = SerialLoads()
        var body: some View {
            HStack(alignment: .top, spacing: 0) {
                ForEach([DeviceUnit.a, .b], id: \.self) { unit in
                    let section = SymphonyRackSection(
                        foldIDs: ["symphony.a", "symphony.b"], isStacked: false, startsRow: unit == .a, foldedHeight: .fixed(260),
                        openingOffset: 0, namesUnit: true, reset: harness.reset?.unit == unit ? harness.reset : nil,
                        loads: loads, scrollTo: { _ in }, report: { _ in })
                    if input {
                        AudioInputControlsView(appState: state, unit: unit, section: section)
                    } else {
                        AudioOutputControlsView(appState: state, unit: unit, section: section)
                    }
                }
            }
            .environment(state)
        }
    }

    private func window(_ view: some View, width: CGFloat = 5200, height: CGFloat = 700) -> NSWindow {
        let window = OffscreenWindow(contentRect: NSRect(x: -9000, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        return window
    }

    private func settle(_ window: NSWindow, _ turns: Int = 20) async throws {
        for _ in 0..<turns {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func button(_ title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { self.button(title, in: $0) }.first
    }

    /// Both units drawn, unit `other` chosen elsewhere, and what `unit` drew.
    @MainActor private final class Drawn {
        var controls: [(help: String, control: DrawnControls.Control)] = []
        func menu(_ help: String) -> [(String, () -> Void)]? {
            controls.lazy.reversed().compactMap { item -> [(String, () -> Void)]? in
                if item.help.hasPrefix(help), case .menu(let options) = item.control { return options }
                return nil
            }.first
        }
        func toggle(_ help: String) -> (() -> Void)? {
            controls.lazy.reversed().compactMap { item -> (() -> Void)? in
                if item.help.hasPrefix(help), case .toggle(let press) = item.control { return press }
                return nil
            }.first
        }
        var level: Binding<Double>? {
            controls.lazy.reversed().compactMap { item -> Binding<Double>? in
                // Knobs are recorded too, under their own names.
                if item.help == "level", case .level(let value) = item.control { return value }
                return nil
            }.first
        }
    }

    /// One unit's section with real readings, and the devices of both.
    private func open(_ unit: DeviceUnit, input: Bool) async throws
        -> (state: AppState, a: Device, b: Device, drawn: Drawn, window: NSWindow) {
        let s = try state(second: "analogADDA16+optical")
        let a = Device(), b = Device()
        for device in [a, b] { device.values = Self.readings }
        s.device = a
        s.unitBDevice = b
        s.isHardwareInitialized = true
        s.selectedUnit = unit == .a ? .b : .a
        s.setShowTrims(true, input: input, unit: unit)
        for store in [s.channelStateStore, s.unitBChannelStateStore] {
            store.save((0..<16).map { _ in InputChannelState() }, for: ChannelStateStore.inputKey)
            store.save((0..<16).map { _ in OutputChannelState() }, for: ChannelStateStore.outputKey)
        }
        let drawn = Drawn(), loads = SerialLoads()
        DrawnControls.record = { drawn.controls.append(($0, $1)) }
        let section = SymphonyRackSection(
            foldIDs: ["symphony.a", "symphony.b"], isStacked: true, startsRow: true, foldedHeight: .fixed(260),
            openingOffset: 0, namesUnit: true, reset: nil, loads: loads, scrollTo: { _ in }, report: { _ in })
        let window = input
            ? window(AudioInputControlsView(appState: s, unit: unit, section: section).environment(s))
            : window(AudioOutputControlsView(appState: s, unit: unit, section: section).environment(s))
        try await settle(window, 40)
        a.writes = []; b.writes = []
        return (s, a, b, drawn, window)
    }

    private static let readings: [AudioPropertySelector: PropertyValue] = [
        .outputLevel: .uint32(12), .outputMute: .bool(false), .outputDim: .bool(false),
        .outputSumToMono: .bool(false), .speakerOutputMode: .uint32(2), .activeSpeakerSet: .uint32(1),
        .headphone1Level: .uint32(20), .headphone1Mute: .bool(false), .headphone1RoutingID: .uint32(1),
        .headphone2Level: .uint32(21), .headphone2Mute: .bool(false), .headphone2RoutingID: .uint32(1),
    ]

    /// Every kind of control on the pages: what it is, and what it writes.
    private nonisolated static let edits: [(input: Bool, help: String, choice: String?, selector: AudioPropertySelector)] = [
        (true, "Analog Level", "-10 dBV", .analogIOType),
        (true, "Digital Ref", "-12 dBfs", .digitalRefLevel),
        (true, "Soft Limit", nil, .softLimit),
        (true, "SPDIF Replace", nil, .spdifReplaceID),
        (true, "level", nil, .analogIOType),
        (false, "Analog Ref Level", "-10 dBV", .analogIOType),
        (false, "Digital Ref Level", "-12 dBfs", .digitalRefLevel),
        (false, "level", nil, .analogIOType),
        (false, "S/PDIF Coax Mirrors", nil, .spdifMirrorID),
        (false, "Headphone 1 Routing", nil, .headphone1RoutingID),
        (false, "Mute — silences Headphone 1", nil, .headphone1Mute),
        (false, "Dim — lowers the speaker", nil, .outputDim),
    ]

    @Test("Each control changes its own unit only, whichever unit is chosen elsewhere",
          arguments: Array(edits.indices), [DeviceUnit.a, .b])
    func editReachesItsUnit(edit: Int, unit: DeviceUnit) async throws {
        let putBack = keepDefaults()
        defer { putBack(); DrawnControls.record = nil }
        let (input, help, choice, selector) = Self.edits[edit]
        let (s, a, b, drawn, window) = try await open(unit, input: input)
        defer { window.close() }
        let other: DeviceUnit = unit == .a ? .b : .a
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func saved(_ unit: DeviceUnit) -> Data? {
            let store = s.scope(unit).channelStore
            return input ? (store.load(ChannelStateStore.inputKey) as [InputChannelState]?).flatMap { try? encoder.encode($0) }
                : (store.load(ChannelStateStore.outputKey) as [OutputChannelState]?).flatMap { try? encoder.encode($0) }
        }
        let before = (own: saved(unit), other: saved(other))
        if help == "level" {
            let trim = try #require(drawn.level, "no trim readout")
            trim.wrappedValue = -1.5
        } else if let options = drawn.menu(help) {
            let option = choice == nil ? options.last : options.first { $0.0 == choice }
            let (_, choose) = try #require(option, "\(help) offers \(options.map(\.0))")
            choose()
        } else {
            let press = try #require(drawn.toggle(help), "no control: \(help)")
            press()
        }
        try await settle(window, 30)
        let (asked, spared) = unit == .a ? (a, b) : (b, a)
        #expect(asked.writes.contains { $0.selector == selector }, "\(help) wrote \(asked.writes.map(\.selector))")
        #expect(spared.writes.isEmpty, "\(help) also reached unit \(other.name)")
        #expect(saved(other) == before.other)
        if [.analogIOType, .digitalRefLevel, .softLimit].contains(selector) { #expect(saved(unit) != before.own) }
    }

    @Test("Unit B leaving or being replaced while a change is on its way touches nothing else",
          arguments: [true, false], [true, false])
    func unitBChangesDuringWrite(input: Bool, replaced: Bool) async throws {
        let putBack = keepDefaults()
        defer { putBack(); DrawnControls.record = nil }
        let (s, a, b, drawn, window) = try await open(.b, input: input)
        defer { window.close() }
        let names = try #require(s.digitalSettingsKey)
        let savedA = UserDefaults.standard.dictionary(forKey: names)?.description
        b.held = true
        let menu = try #require(drawn.menu(input ? "SPDIF Replace" : "S/PDIF Coax Mirrors"))
        let (_, choose) = try #require(menu.last)
        choose()
        for _ in 0..<100 where b.writes.isEmpty { try await settle(window, 1) }
        #expect(b.writes.count == 1)
        let next = Device()
        next.values = Self.readings
        s.unitBDevice = replaced ? next : nil
        b.held = false
        try await settle(window, 30)
        #expect(a.writes.isEmpty && next.writes.isEmpty)
        #expect(UserDefaults.standard.dictionary(forKey: names)?.description == savedA)
    }

    /// Its headphone and speaker controls are dimmed until they are read.
    @Test("Unit B's speaker and headphone settings are read and shown on the page")
    func unitBMonitorFillsIn() async throws {
        let putBack = keepDefaults()
        defer { putBack(); DrawnControls.record = nil }
        let s = try state()
        let a = Device(), b = Device()
        a.values = Self.readings
        b.values = Self.readings
        s.device = a
        s.unitBDevice = b
        s.isHardwareInitialized = true
        let window = window(UnitRackPage(appState: s, input: false).environment(s), width: 1400)
        defer { window.close() }
        try await settle(window, 60)
        for selector in [AudioPropertySelector.outputLevel, .headphone1Level, .headphone1RoutingID, .headphone2Level] {
            #expect(s.unitBMonitor.values[selector] == Self.readings[selector])
        }
    }

    @Test("A reset reaches the unit it names, not the other nor the one chosen elsewhere",
          arguments: [true, false], [DeviceUnit.a, .b])
    func resetReachesItsUnit(input: Bool, unit: DeviceUnit) async throws {
        let putBack = keepDefaults()
        defer { putBack() }
        let s = try state()
        let a = Device(), b = Device()
        s.device = a
        s.unitBDevice = b
        s.selectedUnit = unit == .a ? .b : .a
        // Both units have a trim to reset.
        let key = input ? ChannelStateStore.inputKey : ChannelStateStore.outputKey
        for store in [s.channelStateStore, s.unitBChannelStateStore] {
            if input {
                var saved = (0..<16).map { _ in InputChannelState() }
                saved[3].trim = -2
                store.save(saved, for: key)
            } else {
                var saved = (0..<16).map { _ in OutputChannelState() }
                saved[3].trim = -2
                store.save(saved, for: key)
            }
        }
        func trim(_ unit: DeviceUnit) -> Double? {
            let store = s.scope(unit).channelStore
            if input { return (store.load(key) as [InputChannelState]?)?[3].trim }
            return (store.load(key) as [OutputChannelState]?)?[3].trim
        }
        #expect(trim(.a) == -2 && trim(.b) == -2)
        let harness = Harness()
        let window = window(Sections(state: s, input: input, harness: harness))
        defer { window.close() }
        try await settle(window)
        a.writes = []; b.writes = []
        harness.reset = RackReset(unit: unit, kind: .trims)
        for _ in 0..<100 where window.attachedSheet == nil { try await settle(window, 1) }
        let sheet = try #require(window.attachedSheet, "no confirmation was shown")
        try #require(button("Reset All Trims", in: sheet.contentView)).performClick(nil)
        try await settle(window, 40)
        let (asked, other) = unit == .a ? (a, b) : (b, a)
        // Input sends every line channel again, Output only what changed.
        #expect(asked.writes.map(\.element).sorted() == (input ? Array(0..<(unit == .a ? 24 : 16)) : [3]))
        #expect(asked.writes.allSatisfy { $0.selector == .analogIOType && $0.scope == (input ? .input : .output) })
        #expect(other.writes.isEmpty)
        #expect(trim(unit) == 0)
        #expect(trim(unit == .a ? .b : .a) == -2)
    }

    @Test("Opening the page reads one unit at a time", arguments: [true, false])
    func opensOneUnitAtATime(input: Bool) async throws {
        defer { forgetLayout() }
        let s = try state()
        let traffic = Device.Traffic()
        let a = Device(traffic), b = Device(traffic)
        s.device = a
        s.unitBDevice = b
        s.isHardwareInitialized = true
        let window = window(UnitRackPage(appState: s, input: input).environment(s), width: 1400)
        defer { window.close() }
        try await settle(window, 60)
        #expect(a.reads > 0 && b.reads > 0)
        #expect(traffic.most == 1, "\(traffic.most) reads at once")
    }

    @Test("Every setup draws, side by side and stacked, folded and open, and survives unit B leaving",
          arguments: [true, false])
    func draws(input: Bool) async throws {
        defer { forgetLayout() }
        for s in [try state(second: "16x16"), try state(second: "analogADDA16+optical"),
                  try state(second: nil, converters: "ad16x+da16x+ad16x+da16x"),
                  try state(second: nil, converters: "dd16x")] {
            let ids = s.foldableUnits(input: input).map(\.id)
            #expect(ids.count > 1)
            let window = window(DetailView(area: input ? .input : .output).environment(s), width: 1400)
            defer { window.close() }
            for stacked in [false, true] {
                s.converterDisplay.stackUnits(stacked)
                for folded in [false, true] {
                    s.converterDisplay.setAll(ids, folded: folded)
                    try await settle(window, 8)
                    func scroll(_ view: NSView) -> NSScrollView? {
                        (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroll).first
                    }
                    let content = try #require(scroll(window.contentView!)?.documentView?.frame.size)
                    #expect(content.width > 100 && content.height > 100)
                    if folded { #expect(content.width <= 1400, "folded units should fit the window: \(content.width)") }
                }
            }
            if s.unitB != nil {
                s.unitBDevice = nil
                s.unitB = nil
                try await settle(window, 8)
                #expect(!s.showsUnitRack(input: input))
            }
        }
    }
}
}
