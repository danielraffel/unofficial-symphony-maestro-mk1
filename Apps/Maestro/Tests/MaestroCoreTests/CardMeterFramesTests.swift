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
    /// passes per second, and how late the frames were picked up.
    private func run(period: Double) -> (passes: Double, late: Double, seen: Int) {
        var frames = CardMeterFrames(), passes = 0, now = 0.0, passAt = 0.0, shown: UInt32 = 0
        var late: [Double] = []
        while now < 20 {
            now += 0.0055   // the loop's 5 ms sleep, a little late
            let word = UInt32(now / period)
            let early = frames.shouldLook(now: now) && frames.look([word], now: now)
            guard early || now - passAt >= CardMeterFrames.longestPause else { continue }
            frames.note([word], now: now)
            passes += 1; passAt = now
            if word != shown { late.append(now - Double(word) * period); shown = word }
        }
        return (Double(passes) / 20, late.reduce(0, +) / Double(late.count), late.count)
    }

    @Test("both card speeds: every frame is shown, soon, without doubling the passes")
    func paces() {
        let fast = run(period: 0.0525), slow = run(period: 0.105)
        #expect(fast.seen >= 378 && fast.late < 0.010 && fast.passes < 21)
        #expect(slow.seen >= 188 && slow.late < 0.010 && slow.passes < 21)
    }
}
