import Testing
@testable import MaestroCore

@Suite("Card meter frames")
struct CardMeterFramesTests {
    @Test("no look before the next frame is due, then one every 10 ms")
    func spacing() {
        var frames = CardMeterFrames()
        frames.note([1], now: 10)
        #expect(!frames.shouldLook(now: 10.035))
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

    @Test("a buffer that changes all the time adds at most one pass per 40 ms")
    func bounded() {
        var frames = CardMeterFrames(), passes = 0, now = 0.0, word: UInt32 = 0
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

    /// The meter loop against a card that writes a frame every `period`:
    /// passes per second, how late the frames were picked up, and how much
    /// the time between two passes varies.
    private func run(period: Double) -> (passes: Double, late: Double, seen: Int, uneven: Double) {
        var frames = CardMeterFrames(), now = 0.0, shown: UInt32 = 0
        var late: [Double] = [], passes = [0.0]
        while now < 20 {
            now += 0.0055   // the loop's 5 ms sleep, a little late
            let word = UInt32(now / period)
            let early = frames.shouldLook(now: now) && frames.look([word], now: now)
            guard early || now - passes.last! >= frames.longestPause else { continue }
            frames.note([word], now: now)
            passes.append(now)
            if word != shown { late.append(now - Double(word) * period); shown = word }
        }
        let gaps = zip(passes.dropFirst(), passes).map { $0 - $1 }.dropFirst(10)
        let mean = gaps.reduce(0, +) / Double(gaps.count)
        let uneven = (gaps.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(gaps.count)).squareRoot()
        return (Double(passes.count) / 20, late.reduce(0, +) / Double(late.count), late.count, uneven)
    }

    @Test("both card speeds: every frame is shown, soon, in even steps, without doubling the passes")
    func paces() {
        let fast = run(period: 0.0525), slow = run(period: 0.105)
        #expect(fast.seen >= 378 && fast.late < 0.010 && fast.passes < 21, "\(fast)")
        #expect(slow.seen >= 188 && slow.late < 0.010 && slow.passes < 21, "\(slow)")
        #expect(fast.uneven < 0.008 && slow.uneven < 0.008, "\(fast.uneven) \(slow.uneven)")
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
            statistics.pass([UInt32(i / 2)], read: i % 2 == 0 ? 0.002 : nil, work: 0.001, now: now)
            line = line ?? statistics.tick(now: now)
        }
        let text = try #require(line)
        #expect(text.hasPrefix("Mixer card meters (10.0 s): redraws=19.6/s new frames=9.8/s longest gap=300 ms pass mean=1.0 ms max=1.0 ms card read mean=2.0 ms"), "\(text)")
    }
}
