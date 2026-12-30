import AppKit
import SwiftUI
import Testing
import MaestroCore
@testable import MaestroDevice
@testable import MaestroApp

/// Long racks open with the strips in view and build the rest right after.
@Suite("Strips in view are built first", .serialized)
@MainActor
struct StripBuildOrderTests {
    @Observable final class Page { var offset: CGFloat = 0; var height: CGFloat = 200 }
    final class Counts { var built: [Int: Int] = [:] }
    struct Item: Identifiable { let id: Int }

    private struct Built: View {
        let index: Int; let counts: Counts; let height: CGFloat
        var body: some View {
            Color.red.frame(width: StripBuildOrder.stripWidth, height: height).onAppear { counts.built[index, default: 0] += 1 }
        }
    }
    private struct Rack: View {
        let page: Page; let counts: Counts
        var body: some View {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    AnalogChannelStrips(indices: (0..<48).map(Item.init), openingOffset: page.offset,
                                        stripHeight: page.height, before: { _ in EmptyView() }) {
                        Built(index: $0.id, counts: counts, height: page.height)
                    }
                }
            }
        }
    }

    private func slice() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    private func settle(_ seconds: Double) async throws {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end { slice(); try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func order() {
        let ids = Array(0..<48)
        #expect(StripBuildOrder.steps(Array(0..<24), openingOffset: 0, viewportWidth: 500).isEmpty)
        let start = StripBuildOrder.steps(ids, openingOffset: 0, viewportWidth: 1220)
        #expect((0..<10).allSatisfy { start[$0] == nil })
        #expect((10..<48).allSatisfy { start[$0] != nil })
        #expect(start[10] == 1 && start[47] == 19)
        let end = StripBuildOrder.steps(ids, openingOffset: 38 * StripBuildOrder.stripWidth, viewportWidth: 1220)
        #expect((38..<48).allSatisfy { end[$0] == nil })
        #expect(end[0] != nil)
        #expect(StripBuildOrder.steps(ids, openingOffset: 99_999, viewportWidth: 1220)[47] == nil)
        #expect(StripBuildOrder.steps(ids, openingOffset: 0, viewportWidth: 9_000).isEmpty)
    }

    /// The held places must be exactly as wide as the strips that fill them.
    @Test func placesAreAsWideAsRealStrips() {
        let s = AppState()
        let entry = LevelReadoutEntry<Int>(id: 0, editing: .constant(nil), focus: FocusState<Int?>().projectedValue) { _, _ in nil }
        let output = NSHostingView(rootView: OutputChannelStripView(
            channel: .constant(OutputChannelState()), label: "Line 1", appState: s, meterIndex: 0, trimEntry: entry).environment(s))
        let input = NSHostingView(rootView: InputChannelStripView(
            channel: .constant(InputChannelState()), label: "Line 1", appState: s, meterIndex: 0, trimEntry: entry).environment(s))
        #expect(output.fittingSize.width == StripBuildOrder.stripWidth)
        #expect(input.fittingSize.width == StripBuildOrder.stripWidth)
    }

    @Test("Every strip is built once, in its final place, and a redraw keeps it")
    func buildsAll() async throws {
        let page = Page(), counts = Counts()
        let host = NSHostingView(rootView: Rack(page: page, counts: counts))
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 1220, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        slice(); host.layoutSubtreeIfNeeded()
        func scrollView(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
        }
        let scroll = try #require(scrollView(host))
        let width = scroll.documentView!.frame.width
        #expect(counts.built[0] == 1)
        #expect(counts.built[47] == nil, "opened with every strip")

        try await settle(1.2)
        #expect(counts.built == Dictionary(uniqueKeysWithValues: (0..<48).map { ($0, 1) }))
        #expect(scroll.documentView!.frame.width == width, "the rack changed width while filling")

        // The page redraws after being scrolled to the end.
        page.offset = 38 * StripBuildOrder.stripWidth; page.height = 220
        try await settle(0.2)
        #expect(counts.built.values.allSatisfy { $0 == 1 }, "a built strip was built again")
    }
}
