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

    /// The longest pause between two passes while card meters are shown. A
    /// little longer than the shorter frame, so that a new frame, not this
    /// limit, starts the pass; at 50 ms nearly every frame would cost two.
    public static let longestPause: TimeInterval = 0.065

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
