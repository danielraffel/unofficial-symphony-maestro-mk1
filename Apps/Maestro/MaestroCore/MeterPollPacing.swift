import Foundation

/// Timing policy for the optional ThunderBridge unit-meter read.
public enum MeterPollPacing {
    /// Twenty Hertz matches the original app's meter timer.
    public static let minimumInterval: TimeInterval = 0.05
    /// The original worker sleeps one millisecond between passes. This is a
    /// gap between transaction completion and the next transaction start.
    public static let passGap: TimeInterval = 0.001
    /// A failed or timed-out unit transaction uses a 10 Hz floor briefly.
    public static let failureInterval: TimeInterval = 0.1
    public static let failureBackoffDuration: TimeInterval = 2

    /// The next attempt starts after the original pass gap, subject to the
    /// normal minimum start interval and the temporary failure floor.
    public static func nextStart(now: TimeInterval, previousStart: TimeInterval?, previousEnd: TimeInterval?, backoffUntil: TimeInterval) -> TimeInterval {
        var result = now
        let interval = now < backoffUntil ? failureInterval : minimumInterval
        if let start = previousStart { result = max(result, start + interval) }
        if let end = previousEnd {
            result = max(result, end + passGap)
        }
        return result
    }

    /// Whose turn it is when the page shows more than one unit: the one read
    /// longest ago. There is still one read at a time, at the rate one unit
    /// had, because faster traffic on the link has corrupted input audio.
    public static func nextUnit(shown: [DeviceUnit], lastStart: [DeviceUnit: TimeInterval]) -> DeviceUnit? {
        shown.min { (lastStart[$0] ?? -.infinity) < (lastStart[$1] ?? -.infinity) }
    }

    /// How long a completed read waits before the next one starts. The read
    /// loop continues from the completion itself, as the original's worker
    /// did, so its rate does not depend on the display loop's own period.
    public static func delayAfterCompletion(now: TimeInterval, previousStart: TimeInterval?, previousEnd: TimeInterval?, backoffUntil: TimeInterval) -> TimeInterval {
        max(0, nextStart(now: now, previousStart: previousStart, previousEnd: previousEnd, backoffUntil: backoffUntil) - now)
    }

    /// Every failed transaction gets the temporary 10 Hz floor. The duration
    /// is independent of the number of consecutive failures because a failure
    /// already means the unit link needs time to settle.
    public static func backoff(consecutiveFailures: Int) -> TimeInterval {
        consecutiveFailures > 0 ? failureBackoffDuration : 0
    }
}
