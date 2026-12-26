import Testing
@testable import MaestroCore

@Suite("Card meter frames")
struct CardMeterFramesTests {
    @Test("no look before the next frame is due, then one every 10 ms")
    func spacing() {
        var frames = CardMeterFrames()
        frames.note([1], now: 10)
        #expect(!frames.shouldLook(now: 10.05))
        #expect(frames.shouldLook(now: 10.085))
        let same = frames.look([1], now: 10.085)
        #expect(!same && !frames.shouldLook(now: 10.09))
        #expect(frames.shouldLook(now: 10.096))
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

    @Test("a buffer that changes all the time adds at most one pass per 80 ms")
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
        #expect(passes <= 126)
    }
}
