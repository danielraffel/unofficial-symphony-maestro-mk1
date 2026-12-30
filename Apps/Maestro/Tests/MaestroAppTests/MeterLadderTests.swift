import AppKit
import SwiftUI
import Testing
@testable import MaestroApp

/// Meters follow their levels without SwiftUI laying out the page
/// (tester report 2026-12-22).
@Suite("Meters draw themselves", .serialized)
@MainActor
struct MeterLadderTests {
    @Observable final class Bank { var level = -60.0; var peak = -60.0; var over = false; var muted = false }
    final class Counts { var bodies = 0; var reads = 0 }

    private struct Strip: View {
        let bank: Bank, counts: Counts
        var body: some View {
            counts.bodies += 1
            let muted = bank.muted
            return LEDMeterView(read: { counts.reads += 1; return muted ? (-60, -60) : (bank.level, bank.peak) },
                                label: "", height: 200, width: 14, rangeDB: 48,
                                isOver: { bank.over }, onClear: {})
        }
    }

    private func runLoopSlice() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }

    private func settle(_ seconds: Double = 0.1) async {
        let end = Date(timeIntervalSinceNow: seconds)
        repeat {
            runLoopSlice()
            try? await Task.sleep(for: .milliseconds(5))
        } while Date() < end
    }

    private func window(_ view: some View, height: CGFloat = 240) -> NSWindow {
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 60, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        return window
    }

    private func ladders(_ view: NSView?) -> [MeterLadderNSView] {
        guard let view else { return [] }
        return (view as? MeterLadderNSView).map { [$0] } ?? view.subviews.flatMap(ladders)
    }

    /// The picture on screen now. (Not `cacheDisplay`, which draws a new one.)
    private func picture(_ window: NSWindow) throws -> CFTypeRef {
        let ladder = try #require(ladders(window.contentView).first)
        return try #require(ladder.picture.contents) as CFTypeRef
    }

    @Test("A level change swaps the picture and rebuilds nothing")
    func levelsBypassSwiftUI() async throws {
        let bank = Bank(), counts = Counts()
        let window = window(Strip(bank: bank, counts: counts))
        defer { window.close() }
        await settle(0.3)
        let bodies = counts.bodies
        var last = try picture(window)
        for step in 1...5 {
            bank.level = -48 + Double(step) * 9
            bank.peak = bank.level
            await settle(0.05)
            let now = try picture(window)
            #expect(now !== last, "step \(step) did not move the meter")
            last = now
        }
        #expect(counts.bodies == bodies)

        // The same lights: the same picture.
        bank.level += 0.001
        await settle(0.05)
        #expect(try picture(window) === last)
    }

    /// AppKit follows what a view reads while it draws, so reading levels there
    /// drew every meter twice.
    @Test("A level change does not make AppKit draw the view again")
    func levelsBypassAppKitDrawing() async throws {
        final class Probe: MeterLevelNSView {
            var drawings = 0, shows = 0
            override func updateLayer() { drawings += 1; super.updateLayer() }
            override func showPicture(pixels: CGFloat) { shows += 1; picture.contents = levels.level }
        }
        let bank = Bank()
        let probe = Probe(read: { (bank.level, bank.peak) })
        let window = window(EmptyView())
        defer { window.close() }
        window.contentView = probe
        await settle(0.3)
        #expect(probe.drawings > 0)
        let drawings = probe.drawings, shows = probe.shows
        for step in 1...4 { bank.level = -40 + Double(step); await settle(0.03) }
        #expect(probe.shows >= shows + 4)
        #expect(probe.levels.level == -36)
        #expect(probe.drawings == drawings)
    }

    @Test("A setting the meter depends on applies without a new level")
    func capturedValuesRefresh() async throws {
        let bank = Bank(), counts = Counts()
        bank.level = -6
        let window = window(Strip(bank: bank, counts: counts))
        defer { window.close() }
        await settle(0.3)
        let playing = try picture(window)
        bank.muted = true
        await settle()
        #expect(try picture(window) !== playing)
        bank.muted = false
        await settle()
        #expect(try picture(window) === playing)
    }

    @Test("The Over light follows its own state")
    func overLight() async throws {
        let bank = Bank(), counts = Counts()
        let window = window(Strip(bank: bank, counts: counts))
        defer { window.close() }
        await settle(0.3)
        func shot() throws -> Data {
            let view = try #require(window.contentView)
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return try #require(rep.tiffRepresentation)
        }
        let off = try shot(), bodies = counts.bodies
        bank.over = true
        await settle()
        #expect(try shot() != off)
        #expect(counts.bodies == bodies)
        bank.over = false
        await settle()
        #expect(try shot() == off)
    }

    @Test("A meter that has gone is no longer read")
    func removedMetersStop() async throws {
        let bank = Bank(), counts = Counts()
        let window = window(Strip(bank: bank, counts: counts))
        await settle(0.3)
        weak var ladder = ladders(window.contentView).first
        #expect(ladder != nil)
        window.contentView = nil
        window.close()
        await settle()
        let reads = counts.reads
        bank.level = -3
        await settle()
        #expect(counts.reads == reads)
        #expect(ladder?.window == nil)
    }

    @Test("The number under a meter looks like the app's other text", arguments: [NSAppearance.Name.aqua, .darkAqua])
    func readoutMatchesText(_ name: NSAppearance.Name) async throws {
        func pixels(_ view: some View) async throws -> NSBitmapImageRep {
            let window = window(view.frame(width: 53).frame(width: 60, height: 40), height: 40)
            defer { window.close() }
            window.appearance = NSAppearance(named: name)
            await settle(0.2)
            let host = try #require(window.contentView)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        for level in [-60.0, -12.3, -7.8, 0] {
            let drawn = try await pixels(MeterLevelReadout(read: { (level, -60) }))
            let text = try await pixels(Text("0").font(ReadoutType.meter).hidden().frame(maxWidth: .infinity)
                .overlay { Text(String(format: "%.1f", level)).font(ReadoutType.meter).foregroundStyle(.secondary) }
                .padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 4).fill(RackPalette.well)))
            #expect(drawn.pixelsWide == text.pixelsWide && drawn.pixelsHigh == text.pixelsHigh)
            var worst = 0.0
            for x in 0..<drawn.pixelsWide { for y in 0..<drawn.pixelsHigh {
                let a = try #require(drawn.colorAt(x: x, y: y)), b = try #require(text.colorAt(x: x, y: y))
                worst = max(worst, abs(a.redComponent - b.redComponent), abs(a.alphaComponent - b.alphaComponent))
            } }
            if let folder = ProcessInfo.processInfo.environment["MAESTRO_METER_CAPTURE"] {
                for (rep, kind) in [(drawn, "drawn"), (text, "text")] {
                    try rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: "\(folder)/readout-\(name.rawValue)-\(level)-\(kind).png"))
                }
            }
            #expect(worst < 0.1, "\(level) differs by \(worst)")
        }
    }

    @Test("The number follows its level and is read out")
    func readoutFollowsLevel() async throws {
        let bank = Bank()
        let window = window(MeterLevelReadout(read: { (bank.level, -60) }))
        defer { window.close() }
        await settle(0.3)
        func number(_ view: NSView?) -> MeterNumberNSView? {
            (view as? MeterNumberNSView) ?? view?.subviews.lazy.compactMap(number).first
        }
        let view = try #require(number(window.contentView))
        #expect(view.accessibilityValue() as? String == "-60.0")
        let before = try #require(view.picture.contents) as CFTypeRef
        bank.level = -12.34
        await settle(0.05)
        #expect(view.accessibilityValue() as? String == "-12.3")
        #expect(try #require(view.picture.contents) as CFTypeRef !== before)
    }

    @Test("A click on a meter reaches the strip, and on the Over light clears")
    func clicksReachTheStrip() async throws {
        final class Log { var strip = 0; var clear = 0 }
        let log = Log()
        let window = window(LEDMeterView(read: { (-6, -6) }, label: "", height: 200, width: 14, rangeDB: 48,
                                         onClear: { log.clear += 1 })
            .frame(width: 60, height: 240)
            .background(Color.gray)
            .contentShape(Rectangle())
            .onTapGesture { log.strip += 1 })
        defer { window.close() }
        await settle(0.3)
        func click(y: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: 30, y: y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            await settle(0.1)
        }
        try await click(y: 120)              // the lights
        #expect(log.strip == 1)
        #expect(log.clear == 0)
        try await click(y: 240 - 20 - 3.5)   // the Over light, at the top of the 200 pt meter
        #expect(log.clear == 1)
    }

    @Test("Clicks pass through to the views around a meter")
    func meterTakesNoClicks() {
        let view = MeterLadderNSView(read: { (-60, -60) },
                                     style: MeterLadderStyle(rangeDB: 48, segmentCount: 24, width: 14,
                                                             segmentHeight: 7, segmentGap: 1, showZoneColoring: false))
        view.frame = NSRect(x: 0, y: 0, width: 14, height: 200)
        #expect(view.hitTest(NSPoint(x: 5, y: 5)) == nil)
    }
}
