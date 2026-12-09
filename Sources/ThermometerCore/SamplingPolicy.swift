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

    /// An automatic check needs half an interval since the last check started, manual or automatic.
    /// Readings arrive within about a minute of a check, so an automatic check's uploads come at least
    /// six and a half minutes after the previous ones. A check started with Aggiorna is never delayed.
    public static func runsScheduledCheck(lastCheckStartedAt: Date?, at date: Date) -> Bool {
        guard let lastCheckStartedAt else { return true }
        return date.timeIntervalSince(lastCheckStartedAt) >= refreshInterval / 2
    }

    /// The first quarter after `date` that an automatic check will use. Half an interval is shorter than a
    /// quarter, so at most one quarter is skipped, and the gap between checks stays under the stale interval.
    public static func nextScheduledCheck(after date: Date, lastCheckStartedAt: Date?) -> Date {
        let next = nextRefresh(after: date)
        return runsScheduledCheck(lastCheckStartedAt: lastCheckStartedAt, at: next) ? next : nextRefresh(after: next)
    }

    public static let sessionReadInterval: TimeInterval = 5 * 60

    /// While the heater runs in an automatic session, the rule's thermometer alone is also read every five minutes.
    /// Five minutes divides a quarter, so these reads fall locally on :05, :10, :20, :25 and so on; the quarters
    /// stay with the regular check, which reads every thermometer. A skipped quarter leaves a ten-minute gap.
    public static func nextSessionRead(after date: Date) -> Date {
        var slot = (date.timeIntervalSince1970 / sessionReadInterval).rounded(.down) + 1
        let perQuarter = (refreshInterval / sessionReadInterval).rounded()
        if slot.truncatingRemainder(dividingBy: perQuarter) == 0 { slot += 1 }
        return Date(timeIntervalSince1970: slot * sessionReadInterval)
    }
}
