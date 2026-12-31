import Foundation
import Testing
@testable import MaestroCore

/// The Mixer page's Software Return and Master over USB, 50 ms a pass.
@Suite("USB mixer meters")
struct USBMixerMetersTests {
    /// What the bars show for playback and an input that reaches the Masters.
    /// The unit is read on odd passes and reports the highest level since its
    /// last read, `late` seconds behind the Mac.
    private func bars(passes: Int, late: Double = 0.03, helper: Bool = true,
                      input: (Double) -> Double = { _ in -60 },
                      playback: (Double) -> Double) -> [[Double]] {
        func peak(_ level: (Double) -> Double, _ from: Double, _ to: Double) -> Double {
            stride(from: from, to: to, by: 0.001).map(level).max() ?? -60
        }
        var meters = USBMixerMeters(), shown = [Double](repeating: -60, count: 8), result: [[Double]] = []
        for pass in 0..<passes {
            let now = Double(pass) * 0.05
            let mac = peak(playback, now - 0.05, now)
            var unit: [Double]?
            if pass % 2 == 1 {
                let played = peak(playback, now - 0.1 - late, now - late)
                let master = max(played, peak(input, now - 0.1 - late, now - late))
                unit = Array(repeating: played, count: 4) + Array(repeating: master, count: 4)
            }
            let raw = meters.levels(software: helper ? Array(repeating: mac, count: 8) : nil, unit: unit)
            shown = MeterFall.levels(previous: shown, raw: raw, elapsed: 0.05)
            result.append(shown)
        }
        return result
    }

    @Test("a click shows on the next pass and then falls evenly, never up again", arguments: [0.0, 0.03, 0.06])
    func click(late: Double) {
        for at in [0.501, 0.512, 0.537, 0.551, 0.576, 0.597] {
            let bars = bars(passes: 40, late: late) { $0 >= at && $0 < at + 0.002 ? -6 : -60 }
            let first = Int((at / 0.05).rounded(.up))
            for slot in 0..<8 {
                #expect(bars[first][slot] == -6, "at \(at), slot \(slot)")
                for pass in first + 1..<min(first + 20, 40) {
                    #expect(abs(bars[pass - 1][slot] - bars[pass][slot] - 2) < 0.001 || bars[pass][slot] == -60,
                            "at \(at), pass \(pass): \(bars[pass][slot])")
                }
            }
        }
    }

    @Test("a steady input holds the Master still between the unit's reads, also under clicks")
    func steadyInput() {
        let quiet = bars(passes: 40, input: { _ in -20 }) { _ in -60 }
        for pass in 4..<40 { #expect(quiet[pass][4] == -20 && quiet[pass][0] == -60) }
        let clicks = bars(passes: 80, input: { _ in -20 }) { $0.truncatingRemainder(dividingBy: 0.5) < 0.002 ? -6 : -60 }
        for pass in 4..<80 { #expect(clicks[pass][4] >= -20, "pass \(pass)") }
    }

    @Test("an input that stops falls after the next read")
    func inputStops() {
        let bars = bars(passes: 40, input: { $0 < 1 ? -10 : -60 }) { _ in -60 }
        #expect(bars[20][4] == -10 && bars[26][4] < -15)
    }

    @Test("sound the helper does not see, or no helper: the unit's levels")
    func unitOnly() {
        let bars = bars(passes: 10, helper: false) { _ in -12 }
        for pass in 2..<10 { #expect(bars[pass][0] == -12 && bars[pass][4] == -12) }
    }
}
