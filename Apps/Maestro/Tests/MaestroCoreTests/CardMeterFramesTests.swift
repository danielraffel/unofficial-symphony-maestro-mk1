import Foundation
import Testing
@testable import MaestroCore

@Suite("Card meter frames")
struct CardMeterFramesTests {
    @Test("no look before the next frame is due, then one every 10 ms")
    func spacing() {
        var frames = CardMeterFrames()
        frames.note([1], now: 10)
        #expect(!frames.shouldLook(now: 10.013))
        #expect(frames.shouldLook(now: 10.045))
        let same = frames.look([1], now: 10.045)
        #expect(!same && !frames.shouldLook(now: 10.05))
        #expect(frames.shouldLook(now: 10.056))
    }

    @Test("a new frame is found; a refused one is not a frame")
    func found() {
        var frames = CardMeterFrames()
        frames.note([1], now: 10)
        let refused = frames.look(nil, now: 10.09)
        let new = frames.look([2], now: 10.1)
        #expect(!refused && new && frames.caughtEarly == 1)
    }

    @Test("silence, where every frame is the same, keeps being looked at")
    func silence() {
        var frames = CardMeterFrames()
        frames.note([0], now: 10)
        frames.note([0], now: 15)
        #expect(!frames.shouldLook(now: 15.005) && frames.shouldLook(now: 15.011))
    }

    @Test("steady sound in every frame adds at most one pass per 40 ms")
    func bounded() {
        var frames = CardMeterFrames(), passes = 0, now = 0.0, word: UInt32 = 100 << 24
        while now < 10 {
            word += 1
            if frames.shouldLook(now: now), frames.look([word], now: now) {
                frames.note([word], now: now)
                passes += 1
            }
            now += 0.005
        }
        #expect(passes <= 251)
    }

    /// The meter loop against a card that writes a frame every `period`, with
    /// `level` the peak byte of frame n: when each pass ran and what it showed.
    private func run(period: Double, level: (Int) -> UInt32) -> (passes: [(at: Double, peak: UInt32)], frames: Int) {
        var frames = CardMeterFrames(), now = 0.0, passes: [(at: Double, peak: UInt32)] = [(0, 0)]
        while now < 20 {
            now += 0.0055   // the loop's 5 ms sleep, a little late
            let n = Int(now / period)
            // The low bits make every frame different, as real sound does.
            let words = [level(n) << 24 | UInt32(n)]
            let early = frames.shouldLook(now: now) && frames.look(words, now: now)
            guard early || now - passes.last!.at >= frames.longestPause else { continue }
            passes.append((now, frames.note(words, now: now)[0] >> 24))
        }
        return (passes, frames.takeCount())
    }

    @Test("all three card speeds: every frame counts, in even steps, about 20 passes a second",
          arguments: [0.0262, 0.0525, 0.105])
    func paces(period: Double) {
        let result = run(period: period) { _ in 100 }
        let gaps = zip(result.passes.dropFirst(), result.passes).map { $0.at - $1.at }.dropFirst(10)
        let mean = gaps.reduce(0, +) / Double(gaps.count)
        let uneven = (gaps.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(gaps.count)).squareRoot()
        #expect(Double(result.frames) >= 20 / period - 3, "\(result.frames)")
        #expect(Double(result.passes.count) / 20 < 21.5 && uneven < 0.008, "\(result.passes.count) \(uneven)")
    }

    @Test("a click in one frame is shown, at once, at all three card speeds", arguments: [0.0262, 0.0525, 0.105])
    func click(period: Double) {
        for frame in 100..<140 {
            let result = run(period: period) { $0 == frame ? 128 : 2 }
            let written = Double(frame) * period
            let shown = result.passes.first { $0.peak == 128 }
            #expect(shown != nil && shown!.at - written < 0.02, "frame \(frame): \(shown?.at ?? -1) after \(written)")
            #expect(result.passes.filter { $0.peak == 128 }.count <= (period > 0.1 ? 3 : 2))
        }
    }

    @Test("music on 32 channels does not start a pass for every frame", arguments: [0.0262, 0.0525])
    func music(period: Double) {
        var random = SystemRandomNumberGenerator()
        // Each channel: a beat of its own, 6 dB of movement around its decay.
        let beats = (0..<32).map { _ in Double.random(in: 0.3...0.9, using: &random) }
        var frames = CardMeterFrames(), now = 0.0, last = 0.0, passes = 0, written = -1, words = [UInt32](repeating: 0, count: 32)
        while now < 30 {
            now += 0.0055
            if Int(now / period) != written {
                written = Int(now / period)
                words = beats.map { beat in
                    let since = (Double(written) * period).truncatingRemainder(dividingBy: beat)
                    return UInt32(200 * pow(10, -3 * since) * Double.random(in: 0.5...1, using: &random)) << 24
                }
            }
            let early = frames.shouldLook(now: now) && frames.look(words, now: now)
            guard early || now - last >= frames.longestPause else { continue }
            frames.note(words, now: now); passes += 1; last = now
        }
        #expect(passes < 30 * 26, "\(Double(passes) / 30) a second")
        print("music: \(Double(passes) / 30) passes a second at \(period)")
    }

    @Test("a pass shows the highest of the frames before it, once")
    func keepsPeaks() {
        var frames = CardMeterFrames()
        frames.note([200 << 24, 9 << 24], now: 10)
        let first = frames.look([150 << 24, 5 << 24], now: 10.02)
        #expect(!first, "no clear rise: it waits for the steady pace")
        let second = frames.look([90 << 24, 12 << 24], now: 10.041)
        #expect(second)
        #expect(frames.note([90 << 24, 12 << 24], now: 10.042) == [150 << 24, 12 << 24])
        #expect(frames.note([80 << 24, 1 << 24], now: 10.09) == [80 << 24, 1 << 24])
    }

    @Test("silence between two sounds does not slow the pace down again")
    func paceStays() {
        var frames = CardMeterFrames()
        #expect(frames.longestPause == 0.05)
        for (i, at) in [1.0, 1.0525, 1.105].enumerated() { frames.note([UInt32(i)], now: at) }
        #expect(frames.longestPause == 0.065)
        frames.note([9], now: 30)
        #expect(frames.longestPause == 0.065)
    }

    @Test("the Mixer line counts redraws, new frames and the longest gap")
    func statistics() throws {
        var statistics = CardMeterStatistics(), line: String?
        for i in 0...200 {
            let now = Double(i) * 0.05 + (i > 100 ? 0.25 : 0)
            statistics.pass(frames: 1 - i % 2, read: i % 2 == 0 ? 0.002 : nil, work: 0.001, now: now)
            line = line ?? statistics.tick(now: now)
        }
        let text = try #require(line)
        #expect(text.hasPrefix("Mixer card meters (10.0 s): redraws=19.6/s new frames=9.8/s longest gap=300 ms pass mean=1.0 ms max=1.0 ms card read mean=2.0 ms"), "\(text)")
    }
}
