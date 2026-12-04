import Foundation

public enum SamplingPolicy {
    public static let refreshInterval: TimeInterval = 15 * 60
    public static let staleInterval: TimeInterval = 2 * refreshInterval

    /// The next quarter of an hour strictly after `date`. Every time zone in use today is offset from UTC by
    /// a multiple of 15 minutes, so quarters counted from the epoch fall on :00, :15, :30 and :45 locally.
    /// This holds only while `refreshInterval` is 15 minutes: 20 minutes, for example, would drift in UTC+5:45.
    public static func nextRefresh(after date: Date) -> Date {
        let quarters = (date.timeIntervalSince1970 / refreshInterval).rounded(.down) + 1
        return Date(timeIntervalSince1970: quarters * refreshInterval)
    }

    /// A scheduled quarter is skipped when the last check, manual or at launch, started less than half an
    /// interval earlier. Readings arrive within about a minute of a check, so uploads to the weather services
    /// stay at least six and a half minutes apart, and the gap between checks stays under the stale interval.
    public static func runsScheduledCheck(lastCheckStartedAt: Date?, at date: Date) -> Bool {
        guard let lastCheckStartedAt else { return true }
        return date.timeIntervalSince(lastCheckStartedAt) >= refreshInterval / 2
    }
}
