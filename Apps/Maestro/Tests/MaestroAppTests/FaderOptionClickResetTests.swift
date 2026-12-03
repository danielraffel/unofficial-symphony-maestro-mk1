import Foundation
import Testing

/// The fader's drag starts at distance 0, so an Option-click has already
/// opened an Option-drag (a group move) when its reset fires, and the mixer
/// ignores single level changes while one is open: the fader showed 0 dB but
/// nothing was sent to the unit (reported 2026-12-03, Software Return on two
/// units). Gestures are not driven in tests, so this checks the source: the
/// reset closes the group move before it reports the new value.
@Suite("Fader Option-click reset reaches the unit")
struct FaderOptionClickResetTests {
    private static let appDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("MaestroApp")

    @Test func resetClosesTheGroupMoveFirst() throws {
        let controls = try String(contentsOf: Self.appDir.appendingPathComponent("Controls.swift"), encoding: .utf8)
        // The fader's Option-tap (the one that reports through reportUserChange).
        let report = try #require(controls.range(of: "reportUserChange(oldValue: oldValue, newValue: defaultValue)"))
        let before = controls[..<report.lowerBound]
        let tap = try #require(before.range(of: ".modifiers(.option)", options: .backwards))
        let body = controls[tap.upperBound..<report.lowerBound]
        #expect(body.contains("onBatchDragEnd?()"))

        // What the mixer does with a single change while a group move is open.
        let mixer = try String(contentsOf: Self.appDir.appendingPathComponent("MixerViews.swift"), encoding: .utf8)
        #expect(mixer.contains("if NSEvent.modifierFlags.contains(.option), !batchDragStartLevels.isEmpty { return }"))
        #expect(mixer.contains("onBatchDragEnd: { batchDragStartLevels.removeAll() }"))
    }
}
