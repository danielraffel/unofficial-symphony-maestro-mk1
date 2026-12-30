import AppKit
import SwiftUI
import Testing
@testable import MaestroApp

/// The cells keep their views while the pointer moves; a click must still
/// reach the right cell and the page's current action.
@Suite("Routing grid clicks", .serialized)
@MainActor
struct RoutingGridClickTests {
    @Observable final class Model { var active = 0; var version = 1; var enabled = true }
    final class Log { var taps: [String] = [] }

    private struct Page: View {
        let model: Model; let log: Log; let hover: RoutingHover
        var body: some View {
            let version = model.version, active = model.active
            RoutingGridView(rowCount: 4, columnCount: 4,
                            rowLabels: (0..<4).map { ("\($0)", "Row \($0)") },
                            columnLabels: (0..<4).map { ("Line", "\($0)") },
                            rowGroupLabel: "R", colGroupLabel: "C",
                            isActiveCell: { row, column in row == 0 && column == active },
                            hover: hover, isEnabled: model.enabled) { row, column in
                log.taps.append("v\(version) \(row),\(column)")
            }
        }
    }

    @Test func clickReachesTheCellAndTheCurrentAction() async throws {
        let model = Model(), log = Log(), hover = RoutingHover()
        let host = NSHostingView(rootView: Page(model: model, log: log, hover: hover))
        host.frame.size = host.fittingSize
        let window = OffscreenWindow(contentRect: NSRect(origin: NSPoint(x: -5000, y: 0), size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
        }
        func click(_ row: Int, _ column: Int) async throws {
            // Labels 164 wide, two header rows of 44, cells 44 by 24.
            let x = 164 + (CGFloat(column) + 0.5) * 44, y = 88 + (CGFloat(row) + 0.5) * 24
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: host.bounds.height - y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await settle()
        }
        try await settle()
        try await click(2, 3)
        #expect(log.taps == ["v1 2,3"])

        // The page changed but this row did not: not the old action.
        model.version = 2
        hover.move(row: 2, column: 1)
        try await settle()
        try await click(2, 1)
        #expect(log.taps.last == "v2 2,1")

        model.enabled = false
        try await settle()
        try await click(1, 1)
        #expect(log.taps.count == 2, "a read-only grid took a click")
        #expect(hover.row == nil && hover.column == nil, "the crosshair stayed on a read-only grid")
    }
}
