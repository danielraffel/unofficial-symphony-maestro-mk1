import AppKit
import SwiftUI
import Testing
import MaestroCore
@testable import MaestroDevice
@testable import MaestroApp

/// What one meter update costs the main thread on a 32-in, 48-out converter
/// system (tester report 2026-12-22: pages sluggish while audio plays).
/// Timing only, so it runs on request: MAESTRO_METER_BENCHMARK=1 swift test
/// --filter MeterRedrawBenchmark
private extension RunLoop {
    func runSlice() { run(until: Date(timeIntervalSinceNow: 0.005)) }
}

extension StandardDefaultsSuites {
@Suite("MeterRedrawBenchmark", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["MAESTRO_METER_BENCHMARK"] != nil))
@MainActor
struct MeterRedrawBenchmark {
    private func state() throws -> AppState {
        let s = AppState()
        s.primaryBoardType = .none; s.secondaryBoardType = .none
        let system = try #require(ConverterSystem(simulationName: "ad16x+da16x+ad16x+da16x|da16x"))
        s.converterSystem = system
        s.connectedUnit = system.connectedUnit
        s.inputMeterLevels = Array(repeating: -60, count: 32)
        s.inputPeakHold = s.inputMeterLevels
        s.outputMeterLevels = Array(repeating: -60, count: 48)
        s.outputPeakHold = s.outputMeterLevels
        return s
    }

    private func measure(_ name: String, _ s: AppState, _ view: AnyView,
                         update: (Int) -> Void) {
        let host = NSHostingView(rootView: view)
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 1440, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func flush() {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            CATransaction.flush()
        }
        for _ in 0..<50 { flush() }
        func cpu() -> Double {
            var t = timespec(); clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
            return Double(t.tv_sec) * 1000 + Double(t.tv_nsec) / 1e6
        }
        let rounds = 60
        var start = cpu()
        for _ in 0..<rounds { flush() }
        let idle = (cpu() - start) / Double(rounds)
        start = cpu()
        for i in 0..<rounds { update(i); flush() }
        let busy = (cpu() - start) / Double(rounds)
        print(String(format: "METERBENCH %@: %.2f ms per update (idle %.2f ms)", name, busy - idle, idle))
    }

    /// Opening a page, and scrolling it while every meter moves: main-thread
    /// time per page open and per scroll frame.
    @Test func openAndScroll() async throws {
        func ms() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
        // MAESTRO_METER_LAYOUT=stacked or folded; side by side without it. symphony is
        // one Symphony I/O; units-side and units-stacked are two, with 64 channels.
        let layout = ProcessInfo.processInfo.environment["MAESTRO_METER_LAYOUT"]
        defer { AppState().converterDisplay.isStacked = false; UserDefaults.standard.removeObject(forKey: ConverterDisplay.key)
            UserDefaults.standard.removeObject(forKey: ConverterDisplay.unitsStackedKey) }
        for (name, page) in [("Output", { s in AnyView(OutputControlsView(appState: s).environment(s)) }),
                             ("Input", { s in AnyView(InputControlsView(appState: s).environment(s)) }),
                             ("Mixer", { s in AnyView(MixerView(appState: s).environment(s)) })]
            as [(String, (AppState) -> AnyView)] {
            let s = try state()
            if layout == "symphony" || layout?.hasPrefix("units") == true {
                s.converterSystem = nil; s.connectedUnit = nil
                s.primaryBoardType = .analogADDA16; s.secondaryBoardType = .analogADDA16
                s.connectionMode = .simulated
                if layout != "symphony" {
                    s.applySecondUnitSimulation(SecondUnitInfo(slot1: .analogADDA16, slot2: .analogADDA16), identifier: s.device!.identifier)
                    s.converterDisplay.stackUnits(layout == "units-stacked")
                    s.setShowTrims(true, input: true, unit: .b); s.setShowTrims(true, input: false, unit: .b)
                }
            }
            s.showInputTrims = true; s.showOutputTrims = true
            s.converterDisplay.isStacked = layout == "stacked"
            if layout == "folded" {
                let ids = s.converterSystem!.channelRanges(input: false).map(\.foldID)
                if !s.converterDisplay.isFolded(ids[0], page: ids) { s.converterDisplay.toggle(ids[0], page: ids, all: false) }
            }
            let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 1440, height: 700),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            defer { window.close() }
            func flush() {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
                CATransaction.flush()
            }
            var opens: [Double] = [], shown: [Double] = [], pauses: [Double] = []
            for _ in 0..<4 {
                window.contentView = NSView(); flush()
                let start = ms()
                window.contentView = NSHostingView(rootView: page(s))
                flush()
                shown.append(ms() - start)
                var longest = 0.0; var late: [String] = []; let opened = Date()
                let end = Date(timeIntervalSinceNow: 1)
                while Date() < end {
                    // The sleep lets waiting strips build; their time counts.
                    let slice = ms()
                    try await Task.sleep(for: .milliseconds(1)); flush()
                    longest = max(longest, ms() - slice)
                    if ms() - slice > 17 { late.append(String(format: "%.0f@%.0f", ms() - slice, -opened.timeIntervalSinceNow * 1000)) }
                }
                pauses.append(longest)
                print("METERBENCH pauses over a frame, \(name): \(late.joined(separator: " "))")
                opens.append(ms() - start)
            }
            func scrollView(_ view: NSView) -> NSScrollView? {
                (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
            }
            let scroll = try #require(scrollView(window.contentView!))
            var frames: [Double] = []
            for i in 0..<150 {
                let start = ms()
                if i % 3 == 0 {   // 60 frames a second, 20 meter updates
                    let levels = (0..<48).map { -40 + Double((i * 7 + $0 * 3) % 38) }
                    s.outputMeterLevels = levels; s.outputPeakHold = levels
                    s.inputMeterLevels = Array(levels.prefix(32)); s.inputPeakHold = s.inputMeterLevels
                    if s.unitB != nil {
                        s.unitBOutputMeterLevels = levels; s.unitBOutputPeakHold = levels
                        s.unitBInputMeterLevels = s.inputMeterLevels; s.unitBInputPeakHold = s.inputMeterLevels
                    }
                }
                scroll.contentView.scroll(to: NSPoint(x: Double(i) * 14, y: 0))
                scroll.reflectScrolledClipView(scroll.contentView)
                flush()
                frames.append(ms() - start)
            }
            if layout?.hasSuffix("stacked") == true, name != "Mixer" {
                var down: [Double] = []
                for i in 0..<60 {
                    let start = ms()
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: Double(i) * 4))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    flush()
                    down.append(ms() - start)
                }
                down.sort()
                print(String(format: "METERBENCH %@ down: median %.1f ms, 95%% %.1f, worst %.1f", name, down[30], down[56], down[59]))
            }
            frames.sort()
            print(String(format: "METERBENCH %@: shown %.0f ms, then longest pause %.0f ms, 1 s total %.0f ms (first %.0f), scroll frame median %.1f ms, 95%% %.1f, worst %.1f",
                         name, shown.dropFirst().min()!, pauses.dropFirst().min()!, opens.dropFirst().min()!, opens[0], frames[75], frames[142], frames[149]))
        }
    }

    /// Scrolling a converter routing grid with the pointer resting on it: each
    /// row that passes moves the crosshair.
    @Test func routingScroll() throws {
        func ms() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
        struct Page: View {
            let hover: RoutingHover
            let layout: ConverterRoutingLayout
            var body: some View {
                ScrollView([.horizontal, .vertical]) {
                    RoutingGridView(rowCount: 26, columnCount: 24,
                                    rowLabels: (0..<26).map { ("\($0)", "B Line \($0)") },
                                    columnLabels: (0..<24).map { ("B Line", "\($0)") },
                                    rowGroupLabel: "Software Outputs", colGroupLabel: "Converter Outputs",
                                    isActiveCell: { $0 == $1 }, hover: hover) { _, _ in }
                }
            }
        }
        let hover = RoutingHover()
        let start = ms()
        let host = NSHostingView(rootView: Page(hover: hover, layout: ConverterRoutingLayout(system: try #require(
            ConverterSystem(simulationName: "ad16x+da16x+ad16x+da16x|da16x")))))
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 1100, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func flush() {
            RunLoop.main.runSlice(); host.layoutSubtreeIfNeeded(); host.displayIfNeeded(); CATransaction.flush()
        }
        for _ in 0..<5 { flush() }
        let open = ms() - start
        func scrollView(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
        }
        let scroll = try #require(scrollView(host))
        for pointer in [false, true] {
            var frames: [Double] = []
            for i in 0..<100 {
                let start = ms()
                let y = Double(i % 40) * 8
                if pointer { hover.move(row: Int(y / 24) + 4, column: 5) }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                flush()
                frames.append(ms() - start)
            }
            frames.sort()
            print(String(format: "METERBENCH routing, pointer \(pointer ? "on" : "off") the grid: open %.0f ms, frame median %.1f, 95%% %.1f, worst %.1f",
                         open, frames[50], frames[95], frames[99]))
        }
    }

    /// MAESTRO_METER_CAPTURE=<folder>: the same pages as images, to compare
    /// two builds pixel for pixel.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAESTRO_METER_CAPTURE"] != nil))
    func captures() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MAESTRO_METER_CAPTURE"]!)
        for trims in [false, true] {
            let s = try state()
            s.showInputTrims = trims; s.showOutputTrims = trims
            s.inputMeterLevels = (0..<32).map { -48 + Double($0) * 1.55 }
            s.inputPeakHold = s.inputMeterLevels.map { min(0, $0 + 6) }
            s.outputMeterLevels = (0..<48).map { -50 + Double($0) * 1.06 }
            s.outputPeakHold = s.outputMeterLevels.map { min(0, $0 + 5) }
            s.meterOvers = [.input: [2, 5], .output: [1, 4]]
            for (name, view) in [("output", AnyView(OutputControlsView(appState: s).environment(s))),
                                 ("input", AnyView(InputControlsView(appState: s).environment(s))),
                                 ("mixer", AnyView(MixerView(appState: s).environment(s)))] {
                let host = NSHostingView(rootView: view)
                let window = OffscreenWindow(contentRect: NSRect(x: -9000, y: 0, width: 4000, height: 760),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFrontRegardless()
                func settle() async throws {
                    for _ in 0..<60 {
                        RunLoop.main.runSlice()
                        try await Task.sleep(for: .milliseconds(12))
                    }
                }
                try await settle()
                // Shown and hidden (or the reverse), so heights changed twice.
                s.showInputTrims.toggle(); s.showOutputTrims.toggle()
                try await settle()
                s.showInputTrims.toggle(); s.showOutputTrims.toggle()
                try await settle()
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?
                    .write(to: folder.appendingPathComponent("\(name)-trims-\(trims).png"))
                window.close()
            }
        }
    }

    /// MAESTRO_METER_SHOW=<seconds>: the pages in a window with every meter
    /// moving at 20 a second, to look at. Close the window to end it early.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAESTRO_METER_SHOW"] != nil))
    func show() async throws {
        let seconds = Double(ProcessInfo.processInfo.environment["MAESTRO_METER_SHOW"]!) ?? 60
        let s = try state()
        s.showInputTrims = true; s.showOutputTrims = true
        NSApplication.shared.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 120, y: 160, width: 1440, height: 700),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Meter test: 5 simulated converters"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TabView {
            Tab("Output", systemImage: "speaker.wave.2") { OutputControlsView(appState: s) }
            Tab("Input", systemImage: "mic") { InputControlsView(appState: s) }
            Tab("Mixer", systemImage: "slider.vertical.3") { MixerView(appState: s) }
        }.environment(s))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        let end = Date(timeIntervalSinceNow: seconds)
        var t = 0.0
        while Date() < end, window.isVisible {
            t += 0.05
            func level(_ i: Int) -> Double { -22 + 18 * sin(t * (1.3 + Double(i % 7) * 0.4) + Double(i)) }
            s.inputMeterLevels = (0..<32).map(level)
            s.outputMeterLevels = (0..<48).map(level)
            s.mixerMeterLevels = s.mixerMeterLevels.indices.map(level)
            s.updateMeterHolds(over: [:])
            // Dispatches clicks and scrolls: a test process has no event loop.
            let frame = Date(timeIntervalSinceNow: 0.05)
            while let event = NSApp.nextEvent(matching: .any, until: frame, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
        window.close()
    }

    @Test func pages() throws {
        for (label, active) in [("2 channels", 2), ("all channels", 48)] {
            func levels(_ count: Int, _ i: Int) -> [Double] {
                (0..<count).map { $0 < active ? -40 + Double((i * 7 + $0 * 3) % 38) : -60 }
            }
            for trims in [false, true] {
                let s = try state()
                s.showInputTrims = trims; s.showOutputTrims = trims
                let suffix = "\(label), trims \(trims ? "on" : "off")"
                measure("Output, \(suffix)", s, AnyView(OutputControlsView(appState: s).environment(s))) { i in
                    s.outputMeterLevels = levels(48, i); s.outputPeakHold = levels(48, i / 4)
                }
                measure("Input, \(suffix)", s, AnyView(InputControlsView(appState: s).environment(s))) { i in
                    s.inputMeterLevels = levels(32, i); s.inputPeakHold = levels(32, i / 4)
                }
            }
            let s = try state()
            measure("Mixer, \(label)", s, AnyView(MixerView(appState: s).environment(s))) { i in
                s.inputMeterLevels = levels(32, i); s.inputPeakHold = levels(32, i / 4)
            }
        }
    }
}
}
