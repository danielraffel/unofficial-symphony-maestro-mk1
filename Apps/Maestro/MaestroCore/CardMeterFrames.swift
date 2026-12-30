import Foundation

/// When to look in the ThunderBridge / PCIe card's meter buffer for a new frame.
///
/// The card writes a frame about every 52 ms with driver 171 or later on a
/// ThunderBridge and 177 on the PCIe card, and every 105 ms with older drivers
/// (macOS can keep one running after an update). A loop that runs at its own pace shows a
/// finished frame late, by up to its whole period; looking for the frame when
/// it is due shows it within about 10 ms. The times below suit both.
public struct CardMeterFrames: Sendable {
    /// No look this soon after a frame: the next one is not due yet. It also
    /// bounds the extra passes of the loop, whatever the card writes.
    public static let quietAfterFrame: TimeInterval = 0.04
    /// Between two looks, including while the inputs are silent and every
    /// frame is the same.
    public static let lookSpacing: TimeInterval = 0.01

    /// The longest pause between two passes while card meters are shown, so
    /// that falling meters move in even steps. With 105 ms frames, 50 ms puts
    /// one pass halfway. With 52 ms frames it is a little longer than a frame,
    /// so that the frame, not this limit, starts the pass; at 50 ms nearly
    /// every frame would cost two. 65 ms for both (1.0.7 to 1.0.9) gave the
    /// slower card steps of 65 and 40 ms in turn.
    public var longestPause: TimeInterval { quickFrames >= 2 ? 0.065 : 0.05 }
    /// Frames in a row that came less than 80 ms apart; two settle it. Silent
    /// inputs write equal frames, so a long gap says nothing afterwards.
    private var quickFrames = 0

    private var words: [UInt32]?
    private var frameAt = -TimeInterval.infinity
    private var lookedAt = -TimeInterval.infinity
    /// Frames found by a look, before the loop's own next pass.
    public private(set) var caughtEarly = 0

    public init() {}

    /// A pass of the loop read these words.
    public mutating func note(_ words: [UInt32], now: TimeInterval) {
        lookedAt = now
        guard words != self.words else { return }
        self.words = words
        if quickFrames < 2 { quickFrames = now - frameAt < 0.08 ? quickFrames + 1 : 0 }
        frameAt = now
    }

    public func shouldLook(now: TimeInterval) -> Bool {
        now - frameAt >= Self.quietAfterFrame && now - lookedAt >= Self.lookSpacing
    }

    /// The words a look found; true for a new frame. Nil (the driver was
    /// caught mid-frame) is not one. The loop's next pass shows
    /// the words and gives them to `note`.
    public mutating func look(_ words: [UInt32]?, now: TimeInterval) -> Bool {
        lookedAt = now
        guard let words, words != self.words else { return false }
        caughtEarly += 1
        return true
    }
}

/// How the card's meters keep pace on the Mixer page, for diagnostics.
public struct CardMeterStatistics: Sendable {
    private var started: TimeInterval?
    private var shownAt: TimeInterval?
    private var passes = 0, frames = 0, reads = 0
    private var longestGap = 0.0, work = 0.0, longestWork = 0.0, read = 0.0, longestRead = 0.0
    private var words: [UInt32]?

    public init() {}

    /// One pass at `now`: its card words, the seconds the read took (nil: the
    /// wait had the words already) and the seconds of the pass itself.
    public mutating func pass(_ words: [UInt32]?, read: TimeInterval?, work: TimeInterval, now: TimeInterval) {
        passes += 1
        if let words, words != self.words { frames += 1; self.words = words }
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
        let (words, shownAt) = (words, shownAt)
        self = Self()
        (self.started, self.words, self.shownAt) = (now, words, shownAt)
        return line
    }
}
