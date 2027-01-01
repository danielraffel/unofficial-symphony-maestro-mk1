import Foundation

/// When to look in the ThunderBridge / PCIe card's meter buffer for a new
/// frame, and when a frame is worth a redraw.
///
/// The card writes a frame about every 26 ms with driver 178 or later, 52 ms
/// with 171 to 177 (the PCIe card: 177 only) and 105 ms with older drivers
/// (macOS can keep one running after an update). A frame holds the peaks of its
/// own time only, so none may be skipped: a click can be in just one. A pass
/// shows the highest of all the frames since the pass before. The times below
/// suit all three speeds.
public struct CardMeterFrames: Sendable {
    /// No look this soon after a frame: the next one is not due yet.
    public static let quietAfterFrame: TimeInterval = 0.015
    /// Between two looks, including while the inputs are silent and every
    /// frame is the same.
    public static let lookSpacing: TimeInterval = 0.01
    /// A new frame starts a pass this long after the last one, which keeps the
    /// pace near 20 a second. A rise to four times what the falling bar shows (12 dB),
    /// such as a click, starts one at once, but never twice in a row: at most
    /// about 25 passes a second, whatever plays.
    public static let steadyPass: TimeInterval = 0.04

    /// The longest pause between two passes while card meters are shown, so
    /// that falling meters move in even steps. With 105 ms frames, 50 ms puts
    /// one pass halfway. With faster frames it is a little longer than the
    /// time to the frame that starts the pass (52 ms), so that the frame, not
    /// this limit, does; at 50 ms nearly every frame would cost two. 65 ms for
    /// both (1.0.7 to 1.0.9) gave the slower card steps of 65 and 40 ms in turn.
    public var longestPause: TimeInterval { quickFrames >= 2 ? 0.065 : 0.05 }
    /// Frames in a row that came less than 80 ms apart; two settle it. Silent
    /// inputs write equal frames, so a long gap says nothing afterwards.
    private var quickFrames = 0

    private var words: [UInt32]?
    /// The highest of each word since the last pass (the peak is its top byte).
    private var peaks: [UInt32] = []
    /// The bars' levels at the last pass, 0 to 255: they fall
    /// `fallRate` dB a second, so a frame below them changes nothing on screen.
    private var bars: [Double] = []
    private var frameAt = -TimeInterval.infinity
    private var lookedAt = -TimeInterval.infinity
    private var passAt = -TimeInterval.infinity
    private var frames = 0
    private var early = false
    /// Frames found by a look, before the loop's own next pass.
    public private(set) var caughtEarly = 0

    /// dB a second (`MeterFallSpeed`).
    public var fallRate: Double

    public init(fallRate: Double = MeterFallSpeed.standard.rate) { self.fallRate = fallRate }

    /// A pass of the loop read these words. Returns the words to show.
    @discardableResult
    public mutating func note(_ words: [UInt32], now: TimeInterval) -> [UInt32] {
        lookedAt = now
        add(words, now: now)
        let shown = peaks.count == words.count ? zip(peaks, words).map(max) : words
        let left = fallen(by: now)
        bars = shown.enumerated().map { max(Double($1 >> 24), bars.count == shown.count ? bars[$0] * left : 0) }
        early = now - passAt < Self.steadyPass
        passAt = now
        peaks = []
        return shown
    }

    public func shouldLook(now: TimeInterval) -> Bool {
        now - frameAt >= Self.quietAfterFrame && now - lookedAt >= Self.lookSpacing
    }

    /// The words a look found; true when they should be shown now. Nil (the
    /// driver was caught mid-frame) is not a frame. The loop's next pass gives
    /// the last words found to `note`, which adds the peaks before them.
    public mutating func look(_ words: [UInt32]?, now: TimeInterval) -> Bool {
        lookedAt = now
        guard let words, add(words, now: now) else { return false }
        caughtEarly += 1
        peaks = peaks.count == words.count ? zip(peaks, words).map(max) : words
        return now - passAt >= Self.steadyPass || (!early && rises(words, now: now))
    }

    /// New frames since the last call.
    public mutating func takeCount() -> Int {
        defer { frames = 0 }
        return frames
    }

    @discardableResult
    private mutating func add(_ words: [UInt32], now: TimeInterval) -> Bool {
        guard words != self.words else { return false }
        self.words = words
        frames += 1
        if quickFrames < 2 { quickFrames = now - frameAt < 0.08 ? quickFrames + 1 : 0 }
        frameAt = now
        return true
    }

    private func fallen(by now: TimeInterval) -> Double {
        pow(10, -fallRate / 20 * max(0, min(now - passAt, 1)))
    }

    private func rises(_ words: [UInt32], now: TimeInterval) -> Bool {
        guard bars.count == words.count else { return true }
        let left = fallen(by: now)
        // Below 8 of 256 (-30 dB) a rise can wait for the steady pace.
        return zip(bars, words).contains { $1 >> 24 >= 8 && Double($1 >> 24) >= 4 * $0 * left }
    }
}

/// How the card's meters keep pace on the Mixer page, for diagnostics.
public struct CardMeterStatistics: Sendable {
    private var started: TimeInterval?
    private var shownAt: TimeInterval?
    private var passes = 0, frames = 0, reads = 0
    private var longestGap = 0.0, work = 0.0, longestWork = 0.0, read = 0.0, longestRead = 0.0

    public init() {}

    /// One pass at `now`: the frames that came since the last, the seconds the read took (nil: the
    /// wait had the words already) and the seconds of the pass itself.
    public mutating func pass(frames: Int, read: TimeInterval?, work: TimeInterval, now: TimeInterval) {
        passes += 1
        self.frames += frames
        if let shownAt { longestGap = max(longestGap, now - shownAt) }
        shownAt = now
        self.work += work; longestWork = max(longestWork, work)
        if let read { reads += 1; self.read += read; longestRead = max(longestRead, read) }
    }

    /// A line about every 10 s while the page is shown.
    public mutating func tick(now: TimeInterval) -> String? {
        guard let started else { self.started = now; return nil }
        let time = now - started
        guard time >= 10 else { return nil }
        let line = String(format: "Mixer card meters (%.1f s): redraws=%.1f/s new frames=%.1f/s longest gap=%.0f ms pass mean=%.1f ms max=%.1f ms card read mean=%.1f ms max=%.1f ms",
                          time, Double(passes) / time, Double(frames) / time, longestGap * 1000,
                          work * 1000 / Double(max(1, passes)), longestWork * 1000,
                          read * 1000 / Double(max(1, reads)), longestRead * 1000)
        let shownAt = shownAt
        self = Self()
        (self.started, self.shownAt) = (now, shownAt)
        return line
    }
}
