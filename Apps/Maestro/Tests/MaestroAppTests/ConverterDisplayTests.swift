import AppKit
import MaestroCore
import SwiftUI
import Testing
@testable import MaestroApp

@Suite("Folded and stacked converters", .serialized)
@MainActor
struct ConverterDisplayTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "converter-display-\(UUID().uuidString)")! }

    @Test func foldingIsRememberedAndAloneShows() {
        let store = defaults(), page = ["1.1.DA-16X", "1.2.DA-16X", "2.1.DA-16X"]
        let display = ConverterDisplay(defaults: store)
        #expect(page.allSatisfy { !display.isFolded($0, page: page) })
        display.toggle(page[0], page: page, all: false)
        display.isStacked = true
        let next = ConverterDisplay(defaults: store)
        #expect(next.isStacked)
        #expect(page.map { next.isFolded($0, page: page) } == [true, false, false])
        // Left as the only converter, it shows again.
        #expect(!next.isFolded(page[0], page: [page[0]]))
        // Another model in its place starts unfolded.
        #expect(!next.isFolded("1.1.DD-16X", page: ["1.1.DD-16X", page[1]]))
    }

    @Test("Option-click follows the converter that was clicked")
    func foldAll() {
        let page = ["a", "b", "c"], display = ConverterDisplay(defaults: defaults())
        display.toggle("a", page: page, all: false)
        display.toggle("b", page: page, all: true)
        #expect(page.allSatisfy { display.isFolded($0, page: page) })
        display.toggle("a", page: page, all: true)
        #expect(page.allSatisfy { !display.isFolded($0, page: page) })
        // Another page's converter is left alone.
        display.toggle("z", page: ["y", "z"], all: false)
        display.toggle("a", page: page, all: true)
        display.toggle("a", page: page, all: true)
        #expect(display.isFolded("z", page: ["y", "z"]))
    }

    @Test func stackedBuildOrder() {
        let rows = [Array(0..<16), Array(16..<32), Array(32..<48)]
        let steps = StripBuildOrder.steps(rows: rows, openingOffset: 0, viewport: CGSize(width: 1220, height: 500))
        // Two rows fit: their first ten strips at once, nothing else.
        #expect((0..<10).allSatisfy { steps[$0] == nil } && (16..<26).allSatisfy { steps[$0] == nil })
        #expect((10..<16).allSatisfy { steps[$0] != nil } && (32..<48).allSatisfy { steps[$0] != nil })
        // Folded rows leave room for the next.
        let folded = StripBuildOrder.steps(rows: [[], Array(0..<16), Array(16..<32)], openingOffset: 0,
                                           viewport: CGSize(width: 1220, height: 500))
        #expect(folded[16] == nil)
    }

    @Test("An unfolded converter does not send built strips back to waiting")
    func unfoldingKeepsBuiltStrips() {
        let memory = StripBuildOrder.Memory<Int>()
        #expect(memory.steps(Array(0..<16), openingOffset: 0).isEmpty)
        let more = memory.steps(Array(0..<48), openingOffset: 0)
        #expect((0..<26).allSatisfy { more[$0] == nil })
        #expect((26..<48).allSatisfy { more[$0] != nil })
        #expect(memory.steps(Array(0..<48), openingOffset: 9_000) == more)
        // Folded and unfolded again: new strips, so they take their turn anew.
        _ = memory.steps(Array(0..<32), openingOffset: 0)
        #expect(memory.steps(Array(0..<48), openingOffset: 0)[47] == 3)
    }

    @Test("The height used when every converter is folded is a real strip's")
    func foldedHeightMatchesStrips() throws {
        let s = AppState()
        s.converterSystem = try #require(ConverterSystem(simulationName: "ad16x+da16x+ad16x+da16x"))
        s.connectedUnit = s.converterSystem?.connectedUnit
        #expect(s.converterRoutingSurface)
        let entry = LevelReadoutEntry<Int>(id: 0, editing: .constant(nil), focus: FocusState<Int?>().projectedValue) { _, _ in nil }
        let output = NSHostingView(rootView: OutputChannelStripView(
            channel: .constant(OutputChannelState()), label: "Line 1", appState: s, meterIndex: 0, trimEntry: entry).environment(s))
        let input = NSHostingView(rootView: InputChannelStripView(
            channel: .constant(InputChannelState()), label: "Line 1", appState: s, meterIndex: 0, trimEntry: entry).environment(s))
        #expect(output.fittingSize.height == ConverterUnitPanel.stripHeight)
        #expect(input.fittingSize.height == ConverterUnitPanel.stripHeight)
    }

    /// The panel follows the page's edge, and its triangle takes clicks there.
    @Test func pinnedPanelTakesClicksAfterScrolling() async throws {
        final class Log { var clicks = 0 }
        let log = Log()
        let host = NSHostingView(rootView: ScrollView([.horizontal, .vertical]) {
            HStack(spacing: 0) {
                Button { log.clicks += 1 } label: { Color.red.frame(width: 100, height: 200) }
                    .buttonStyle(.plain)
                    .pinnedToPageEdge(true)
                Color.blue.frame(width: 3000, height: 200)
            }
            .padding(.horizontal, ChannelRackStyle.sectionGap)
        }.defaultScrollAnchor(.topLeading))
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 600, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func settle() async throws { for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) } }
        func click() async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: 50, y: 100), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await settle()
        }
        try await settle()
        try await click()
        #expect(log.clicks == 1)
        func scrollView(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
        }
        let scroll = try #require(scrollView(host))
        scroll.contentView.scroll(to: NSPoint(x: 900, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        try await click()
        #expect(log.clicks == 2, "the pinned panel did not take the click")
    }

    @Test("Folding all from the menu, then unfolding")
    func setAll() {
        let display = ConverterDisplay(defaults: UserDefaults(suiteName: "ConverterDisplayTests.setAll")!)
        display.setAll(["a", "b"], folded: true)
        #expect(display.isFolded("a", page: ["a", "b"]) && display.isFolded("b", page: ["a", "b"]))
        display.setAll(["a", "b"], folded: false)
        #expect(!display.isFolded("a", page: ["a", "b"]))
    }

    @Test("Command-click shows one converter, then all again")
    func showOnly() {
        let display = ConverterDisplay(defaults: UserDefaults(suiteName: "ConverterDisplayTests.showOnly")!), page = ["a", "b", "c"]
        display.setAll(page, folded: false)
        display.toggle("b", page: page, all: false)
        display.showOnly("b", page: page)
        #expect(page.map { display.isFolded($0, page: page) } == [true, false, true])
        display.showOnly("b", page: page)
        #expect(page.map { display.isFolded($0, page: page) } == [false, false, false])
    }

    @Test("Shift-click folds from the last one clicked to this one")
    func range() {
        let display = ConverterDisplay(defaults: UserDefaults(suiteName: "ConverterDisplayTests.range")!), page = ["a", "b", "c", "d"]
        display.setAll(page, folded: false)
        display.click("b", page: page, keys: [])
        display.click("d", page: page, keys: .shift)
        #expect(page.map { display.isFolded($0, page: page) } == [false, true, true, true])
        display.click("c", page: page, keys: .shift)
        #expect(page.map { display.isFolded($0, page: page) } == [false, true, false, false])
    }

    @Test("Help lists only the shortcuts that apply")
    func helpShortcuts() {
        func text(_ shortcuts: HelpShortcuts) -> String { String(describing: shortcuts.blocks) }
        let symphony = text(HelpShortcuts())
        #expect(symphony.contains("⇧⌘T") && symphony.contains("⇧⌘M") && !symphony.contains("⌥⌘"))
        let converters = text(HelpShortcuts(hasTrims: false, foldsUnits: true))
        #expect(converters.contains("⌥⌘0") && converters.contains("⌥⌘L") && !converters.contains("⇧⌘T"))
        #expect(converters.contains("first converter") && converters.contains("the converters between"))
        let units = text(HelpShortcuts(foldsUnits: true, unitNoun: "unit"))
        #expect(units.contains("first unit") && units.contains("the units between") && units.contains("⇧⌘T"))
        #expect(!text(HelpShortcuts(isControlOnly: true, hasTrims: false)).contains("Mix 1"))
    }
}
