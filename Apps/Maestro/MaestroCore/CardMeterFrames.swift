import Foundation

/// When to look in the ThunderBridge / PCIe card's meter buffer for a new frame.
///
/// The card writes a frame about ten times a second (its meter timer is set to
/// 100 ms, as the original driver set it). The meter loop runs every 50 ms at
/// no particular moment within that, so a finished frame waited up to 50 ms,
/// about 27 ms on average, before it was shown. Looking for it when it is due
/// shows it within about 10 ms.
public struct CardMeterFrames: Sendable {
    /// No look this soon after a frame: the next one is not due yet. It also
    /// bounds the extra passes of the loop, whatever the card writes.
    public static let quietAfterFrame: TimeInterval = 0.08
    /// Between two looks, including while the inputs are silent and every
    /// frame is the same.
    public static let lookSpacing: TimeInterval = 0.01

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
        frameAt = now
    }

    public func shouldLook(now: TimeInterval) -> Bool {
        now - frameAt >= Self.quietAfterFrame && now - lookedAt >= Self.lookSpacing
    }

    /// The words a look found; true for a new frame. Nil (the driver was
    /// caught mid-frame) is not one. The frame is left for the loop's next
    /// pass to `note`, which reads the buffer itself.
    public mutating func look(_ words: [UInt32]?, now: TimeInterval) -> Bool {
        lookedAt = now
        guard let words, words != self.words else { return false }
        caughtEarly += 1
        return true
    }
}
