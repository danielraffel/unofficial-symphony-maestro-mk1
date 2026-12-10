import Foundation

/// Timing policy for the optional ThunderBridge unit-meter read.
public enum MeterPollPacing {
    /// Twenty Hertz matches the original app's meter timer.
    public static let minimumInterval: TimeInterval = 0.05
    /// A failed or timed-out unit transaction uses a 10 Hz floor briefly.
    public static let failureInterval: TimeInterval = 0.1
    public static let failureBackoffDuration: TimeInterval = 2

    /// The next attempt is governed by the latest of the three safety bounds.
    public static func nextStart(now: TimeInterval, previousStart: TimeInterval?, previousEnd: TimeInterval?, backoffUntil: TimeInterval) -> TimeInterval {
        var result = now
        let interval = now < backoffUntil ? failureInterval : minimumInterval
        if let start = previousStart { result = max(result, start + interval) }
        if let start = previousStart, let end = previousEnd {
            result = max(result, end + max(0, end - start) * 4)
        }
        return result
    }

    /// Every failed transaction gets the temporary 10 Hz floor. The duration
    /// is independent of the number of consecutive failures because a failure
    /// already means the unit link needs time to settle.
    public static func backoff(consecutiveFailures: Int) -> TimeInterval {
        consecutiveFailures > 0 ? failureBackoffDuration : 0
    }
}
