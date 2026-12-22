import AppKit
import SwiftUI
import Testing
import MaestroCore
@testable import MaestroApp

/// A meter update must not rebuild the strips around the meters (tester report
/// 2026-12-22: pages sluggish while audio plays, 48 outputs).
@Suite("Meter updates redraw only meters on screen", .serialized)
@MainActor
struct MeterScopeTests {
    @Observable final class Bank { var levels = Array(repeating: -60.0, count: 48) }
    final class Counts { var strips = 0; var meters: [Int: Int] = [:]; var live: [Int: Bool] = [:] }

    private struct Strip: View {
        let index: Int; let bank: Bank; let counts: Counts
        var body: some View {
            counts.strips += 1
            return VStack {
                Text("Strip \(index)")
                MeterScope { live in
                    let _ = counts.meters[index, default: 0] += 1
                    let _ = counts.live[index] = live
                    Color.red.opacity(live ? min(1, bank.levels[index] / -60) : 1).frame(width: 14, height: 200)
                }
            }
            .frame(width: 112)
        }
    }

    private func settle(_ host: NSView, _ seconds: Double = 0.3) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
        host.layoutSubtreeIfNeeded()
    }

    @Test func updatesStayInsideVisibleMeters() throws {
        let bank = Bank(), counts = Counts()
        let host = NSHostingView(rootView: ScrollView(.horizontal) {
            HStack(spacing: 0) { ForEach(0..<48, id: \.self) { Strip(index: $0, bank: bank, counts: counts) } }
        })
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 1120, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        settle(host)
        #expect(counts.live[0] == true)
        #expect(counts.live[47] == false)

        // Every meter starts live, so one that is out of view answers the
        // first change after that and none from then on.
        bank.levels[0] = -50
        settle(host, 0.05)
        let strips = counts.strips, first = counts.meters[0]!, last = counts.meters[47]!
        for i in 0..<5 { bank.levels[0] = -40 + Double(i); settle(host, 0.03) }
        #expect(counts.strips == strips, "a level change rebuilt a strip")
        #expect(counts.meters[0]! > first)
        #expect(counts.meters[47]! == last, "a meter out of view was updated")

        // Scrolled into view it must come alive again.
        func scrollView(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
        }
        let scroll = try #require(scrollView(host))
        let end = scroll.documentView!.frame.width - scroll.contentView.bounds.width
        scroll.contentView.scroll(to: NSPoint(x: end, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        settle(host)
        #expect(counts.live[47] == true)
        #expect(counts.live[0] == false)
        let shown = counts.meters[47]!
        bank.levels[47] = -10
        settle(host, 0.05)
        #expect(counts.meters[47]! > shown)
    }

    @Test("Converter output meters follow Output Routing")
    func converterOutputMeterWords() throws {
        let system = try #require(ConverterSystem(simulationName: "ad16x+da16x+ad16x+da16x|da16x"))
        let layout = ConverterRoutingLayout(system: system)
        #expect(layout.outputs.count == 48)
        // Untouched routing: strip n is software output n, as before.
        #expect(Array(layout.outputMeterWords(.init()).prefix(48)) == (0..<48).map { 64 + $0 })

        var edits = ConverterRoutingEdits()
        edits.outputs[layout.outputs[0].bus] = 128   // Mixer 1 left
        edits.outputs[layout.outputs[1].bus] = -1    // nothing
        edits.outputs[layout.outputs[40].bus] = 66   // software output 3
        let words = layout.outputMeterWords(edits)
        #expect(words[0] == 128)
        #expect(words[1] == nil)
        #expect(words[2] == 66)
        #expect(words[40] == 66)
    }
}
