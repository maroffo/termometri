// ABOUTME: What the heater did in a window of the charts: the periods it was on, how long, how many times, how much energy
// ABOUTME: Built from the stored sessions; an open session runs until now, but never past the hub's safety switch-off
import Foundation

public struct HeaterActivity: Equatable, Sendable {
    /// When the heater was on, cut to the window, in the order the sessions began.
    public let periods: [DateInterval]
    /// The sessions with some time on inside the window.
    public let count: Int
    /// Time on inside the window.
    public let duration: TimeInterval
    /// kWh, only when every session is closed, metered at both ends and wholly inside the window: a session cut by the
    /// window cannot have its consumption cut without inventing it.
    public let energy: Double?

    /// An open session is drawn until `now`, but at most `openLimit` after it began: by then the safety scene on the hub
    /// has switched the outlet off, so a session left open by mistake does not colour the whole window.
    public init(sessions: [HeaterSessionRecord], window: DateInterval, now: Date, openLimit: TimeInterval) {
        var periods: [DateInterval] = []
        var total = 0.0
        var energyKnown = true
        for session in sessions {
            let end = session.endedAt ?? min(now, session.startedAt.addingTimeInterval(openLimit))
            let lower = max(session.startedAt, window.start)
            let upper = min(end, window.end)
            guard upper > lower else { continue }
            periods.append(DateInterval(start: lower, end: upper))
            if let endedAt = session.endedAt, session.startedAt >= window.start, endedAt <= window.end,
               let first = session.start.energy, let last = session.end?.energy, last >= first {
                total += last - first
            } else {
                energyKnown = false
            }
        }
        self.periods = periods
        count = periods.count
        duration = periods.reduce(0) { $0 + $1.duration }
        energy = !periods.isEmpty && energyKnown ? total : nil
    }

    /// For the chart's header, for example "Termoventilatore acceso 33 min in 2 accensioni · 0,44 kWh"; nil with no session.
    public var summary: String? {
        guard count > 0 else { return nil }
        let minutes = Int((duration / 60).rounded())
        let time: String
        if minutes == 0 {
            time = "meno di 1 min"
        } else if minutes < 60 {
            time = "\(minutes) min"
        } else {
            time = String(format: "%d h %02d min", minutes / 60, minutes % 60)
        }
        var text = "Termoventilatore acceso \(time) in \(count) \(count == 1 ? "accensione" : "accensioni")"
        if let energy {
            text += " · " + energy.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "it_IT"))) + " kWh"
        }
        return text
    }
}
