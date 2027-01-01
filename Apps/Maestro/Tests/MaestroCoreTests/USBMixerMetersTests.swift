import Foundation
import Testing
@testable import MaestroCore

/// The Mixer page's Software Return and Master over USB, 50 ms a pass.
@Suite("USB mixer meters")
struct USBMixerMetersTests {
    /// What the bars show for playback and an input that reaches the Masters.
    /// The unit is read on odd passes and reports the highest level since its
    /// last read, `late` seconds behind the Mac.
    private func bars(passes: Int, late: Double = 0.03, helper: Bool = true, mostlyMixer: Bool = false,
                      input: (Double) -> Double = { _ in -60 },
                      playback: (Double) -> Double) -> [[Double]] {
        func peak(_ level: (Double) -> Double, _ from: Double, _ to: Double) -> Double {
            stride(from: from, to: to, by: 0.001).map(level).max() ?? -60
        }
        var lastRead = -0.05
        var meters = USBMixerMeters(), shown = [Double](repeating: -60, count: 8), result: [[Double]] = []
        for pass in 0..<passes {
            let now = Double(pass) * 0.05
            let mac = peak(playback, now - 0.05, now)
            var unit: [Double]?
            if meters.unitLeads && mostlyMixer ? pass % 4 != 0 : pass % 2 == 1 {
                let played = peak(playback, lastRead - late, now - late)
                let master = max(played, peak(input, lastRead - late, now - late))
                lastRead = now
                unit = Array(repeating: played, count: 4) + Array(repeating: master, count: 4)
            }
            let raw = meters.levels(software: helper ? Array(repeating: mac, count: 8) : nil, unit: unit)
            shown = MeterFall.levels(previous: shown, raw: raw, elapsed: 0.05, rate: 40)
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

    /// The same with the Mac's playback shown every 10 ms between the passes.
    private func quickBars(seconds: Double, late: Double = 0.03, unitOnly: @escaping (Double) -> Double = { _ in -60 },
                           playback: @escaping (Double) -> Double) -> [(at: Double, bars: [Double])] {
        func peak(_ level: (Double) -> Double, _ from: Double, _ to: Double) -> Double {
            stride(from: from, to: to, by: 0.001).map(level).max() ?? -60
        }
        var meters = USBMixerMeters(), shown = [Double](repeating: -60, count: 8), earlier: [Double]?
        var lastRead = -0.05, result: [(at: Double, bars: [Double])] = []
        for step in 0..<Int(seconds * 100) {
            let now = Double(step) * 0.01
            let mac = [Double](repeating: peak(playback, now - 0.01, now), count: 8)
            let raw: [Double]
            if step % 5 == 0 {
                var unit: [Double]?
                if step % 10 == 0 {
                    unit = Array(repeating: max(peak(playback, lastRead - late, now - late),
                                                peak(unitOnly, lastRead - late, now - late)), count: 8)
                    lastRead = now
                }
                raw = meters.levels(software: mac, alreadyShown: earlier, unit: unit)
                earlier = nil
            } else {
                raw = meters.between(software: mac)
                earlier = zip(earlier ?? mac, mac).map(max)
            }
            shown = MeterFall.levels(previous: shown, raw: raw, elapsed: 0.01, rate: 80)
            result.append((now, shown))
        }
        return result
    }

    @Test("between passes: a click shows within 10 ms, then only falls", arguments: [0.0, 0.03, 0.06])
    func quickClick(late: Double) {
        for at in stride(from: 0.501, to: 0.6, by: 0.007) {
            let bars = quickBars(seconds: 1.5, late: late) { $0 >= at && $0 < at + 0.002 ? -6 : -60 }
            let after = bars.filter { $0.at >= at + 0.002 }
            #expect(after[0].at < at + 0.0121 && after[0].bars.allSatisfy { $0 == -6 }, "at \(at)")
            for (a, b) in zip(after, after.dropFirst()) {
                #expect(zip(a.bars, b.bars).allSatisfy { $0 - $1 > 0.79 || $1 == -60 }, "at \(at), \(b.at)")
            }
        }
    }

    @Test("between passes: a click only the unit reports still shows, and a steady one holds")
    func quickUnitOnly() {
        for at in stride(from: 0.501, to: 0.6, by: 0.007) {
            let bars = quickBars(seconds: 1, unitOnly: { $0 >= at && $0 < at + 0.002 ? -6 : -60 }) { _ in -60 }
            #expect(bars.contains { $0.bars[0] == -6 }, "at \(at)")
        }
        let steady = quickBars(seconds: 1, unitOnly: { _ in -12 }) { _ in -60 }
        #expect(steady.filter { $0.at > 0.3 }.allSatisfy { $0.bars[4] == -12 })
    }

    @Test("sound the helper does not see, or no helper: the unit's levels")
    func unitOnly() {
        let bars = bars(passes: 10, helper: false) { _ in -12 }
        for pass in 4..<10 { #expect(bars[pass][0] == -12 && bars[pass][4] == -12) }
    }

    /// An app that plays to the Symphony's own USB device. Up to 1.0.10 a click
    /// showed up to 100 ms after the unit had it, on every click.
    @Test("clicks only the unit reports: soon, and falling from the next pass on")
    func unitClicks() {
        var delays: [Int] = []
        let bars = bars(passes: 400, helper: false, mostlyMixer: true) { $0.truncatingRemainder(dividingBy: 0.487) < 0.002 ? -6 : -60 }
        for click in 3..<38 {
            let first = Int((Double(click) * 0.487 + 0.03) / 0.05) + 1
            guard let seen = (first..<first + 4).first(where: { bars[$0][0] == -6 }) else {
                Issue.record("click \(click) never showed"); continue
            }
            delays.append(seen - first)
            for pass in seen + 1..<seen + 6 { #expect(abs(bars[pass - 1][0] - bars[pass][0] - 2) < 0.001, "click \(click)") }
        }
        #expect(delays.filter { $0 == 0 }.count * 10 > delays.count * 6 && delays.max()! <= 1, "\(delays)")
    }
}
