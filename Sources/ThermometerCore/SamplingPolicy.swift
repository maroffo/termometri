import Foundation

public enum SamplingPolicy {
    public static let refreshInterval: TimeInterval = 15 * 60
    public static let staleInterval: TimeInterval = 2 * refreshInterval

    /// The next quarter of an hour strictly after `date`. Every time zone in use today is offset from UTC by
    /// a multiple of 15 minutes, so quarters counted from the epoch fall on :00, :15, :30 and :45 locally.
    public static func nextRefresh(after date: Date) -> Date {
        let quarters = (date.timeIntervalSince1970 / refreshInterval).rounded(.down) + 1
        return Date(timeIntervalSince1970: quarters * refreshInterval)
    }
}
