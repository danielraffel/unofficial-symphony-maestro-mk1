import AppKit
import SwiftUI
import Testing
@testable import MaestroApp

/// A link into Help shows its section, both as Help opens and while it is open.
@Suite("Help opens at a section", .serialized)
@MainActor
struct HelpJumpTests {
    /// The tallest scroll view: the page, not the section list.
    private func page(in view: NSView) -> NSScrollView? {
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found.max { $0.frame.width < $1.frame.width }
    }

    private func settled(_ host: NSView, until done: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(20)
        while !done(), ContinuousClock.now < limit {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test(arguments: [HelpSectionID.meters, .clock, .volumeKeys, .usbOutput, .troubleshooting, .routing], [true, false])
    func lands(on section: HelpSectionID, alreadyOpen: Bool) async throws {
        let state = AppState()
        var tops: [HelpSectionID: CGFloat] = [:]
        if !alreadyOpen { state.openHelp(at: section) }
        let host = NSHostingView(rootView: HelpView(onTops: { tops = $0 }).environment(state))
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 760, height: 620),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        try await settled(host) { page(in: host) != nil }
        if alreadyOpen {
            #expect(try #require(page(in: host)).contentView.bounds.minY < 10)
            state.openHelp(at: section)
        }
        try await settled(host) { abs(tops[section] ?? .infinity) < 2 }
        #expect(abs(try #require(tops[section])) < 2, "\(tops)")
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let folder = ProcessInfo.processInfo.environment["MAESTRO_HELP_PICTURES"] {
            try bitmap.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("help-\(section)-\(alreadyOpen).png"))
        }
    }
}
