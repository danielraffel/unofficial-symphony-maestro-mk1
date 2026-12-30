import AppKit
import SwiftUI
import Testing
import MaestroCore
@testable import MaestroApp

@Suite("Meter colours and sources", .serialized)
@MainActor
struct MeterAppearanceTests {
    private func runLoopSlice() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }

    /// In short slices, so tests with time limits running beside this one get
    /// the main actor too.
    private func settle(_ host: NSView, _ seconds: Double = 0.3) async {
        let end = Date(timeIntervalSinceNow: seconds)
        repeat {
            runLoopSlice()
            try? await Task.sleep(for: .milliseconds(5))
        } while Date() < end
        host.layoutSubtreeIfNeeded()
    }

    @Test("A resting meter follows a switch between light and dark")
    func meterFollowsAppearance() async throws {
        func picture(_ view: NSView) throws -> Data {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return try #require(rep.tiffRepresentation)
        }
        func meter(_ name: NSAppearance.Name) async -> (NSWindow, NSView) {
            let host = NSHostingView(rootView: LEDMeterView(read: { (-10, -10) }, label: "", height: 200, width: 20))
            let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 60, height: 240),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: name)
            window.contentView = host
            window.orderFrontRegardless()
            await settle(host)
            return (window, host)
        }
        let (window, host) = await meter(.darkAqua), (lightWindow, lightHost) = await meter(.aqua)
        defer { window.close(); lightWindow.close() }
        let dark = try picture(host), light = try picture(lightHost)
        #expect(dark != light)
        window.appearance = NSAppearance(named: .aqua)
        await settle(host)
        #expect(try picture(host) == light, "the meter kept its dark colours")
    }

    @Test("Core Audio playback peaks are read as dBFS")
    func playbackPeaksAreDecibels() {
        let level = AppState().softwarePlaybackWordLevel([-12, -.infinity, -75])
        #expect(level(64) == -12)
        #expect(level(65) == -60)
        #expect(level(66) == -60)
        #expect(level(67) == -60)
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
