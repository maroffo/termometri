// ABOUTME: What the heater did in the 24-hour charts' window: when it was on, for how long, how many times, how much energy
// ABOUTME: Built from the stored sessions; an open session runs until now, but never past the hub's safety switch-off
import Foundation

public struct HeaterActivity: Equatable, Sendable {
    /// When the heater was on, cut to the window; sessions that overlap (two outlets) make one period.
    public let periods: [DateInterval]
    /// The sessions with some time on inside the window.
    public let count: Int
    /// Time on inside the window, overlaps counted once.
    public let duration: TimeInterval
    /// kWh, only when there is a session and every one is closed, metered at both ends with a counter that did not go
    /// back, and wholly inside the window: a session cut by the window cannot have its consumption cut without inventing it.
    public let energy: Double?

    /// An open session is drawn until `now`, and every session at most until the first safety switch-off on the hub
    /// (scene B, with the current maximum duration, or scene C at the end of the window): a session left open by mistake,
    /// or closed only at a wake after a switch-off that failed before the sleep, does not show hours that never happened.
    public init(sessions: [HeaterSessionRecord], window: DateInterval, now: Date, rule: HeaterRuleConfiguration,
                calendar: Calendar = .current) {
        self.init(sessions: sessions, window: window, now: now) {
            HeaterPolicy.safetySwitchOff(after: $0, sceneBAfter: nil, rule, calendar: calendar)
        }
    }

    /// The same with the cap given directly, `openLimit` after each session began.
    public init(sessions: [HeaterSessionRecord], window: DateInterval, now: Date, openLimit: TimeInterval) {
        self.init(sessions: sessions, window: window, now: now) { $0.addingTimeInterval(openLimit) }
    }

    /// `latestEnd` gives, for a session's start, the moment the hub had switched it off at the latest. The energy keeps
    /// the recorded ends: the end counter is the highest one read while the outlet stayed off after the close.
    private init(sessions: [HeaterSessionRecord], window: DateInterval, now: Date, latestEnd: (Date) -> Date) {
        var cut: [DateInterval] = []
        var total = 0.0
        var energyKnown = true
        for session in sessions {
            let end = min(session.endedAt ?? now, latestEnd(session.startedAt))
            let lower = max(session.startedAt, window.start)
            let upper = min(end, window.end)
            guard upper > lower else { continue }
            cut.append(DateInterval(start: lower, end: upper))
            if let endedAt = session.endedAt, session.startedAt >= window.start, endedAt <= window.end,
               let first = session.start.energy, let last = session.end?.energy, last >= first {
                total += last - first
            } else {
                energyKnown = false
            }
        }
        var merged: [DateInterval] = []
        for period in cut.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, period.start <= last.end {
                merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, period.end))
            } else {
                merged.append(period)
            }
        }
        periods = merged
        count = cut.count
        duration = merged.reduce(0) { $0 + $1.duration }
        energy = !cut.isEmpty && energyKnown ? total : nil
    }

    /// For the chart's header, for example "Termoventilatore acceso per 33 min in 2 accensioni · 0,44 kWh"; nil with no
    /// session. The kWh follow the number format of `locale`, like the rest of the window.
    public func summary(locale: Locale = .current) -> String? {
        guard count > 0 else { return nil }
        let minutes = Int((duration / 60).rounded())
        let time: String
        if minutes == 0 {
            time = "meno di 1 min"
        } else if minutes < 60 {
            time = "\(minutes) min"
        } else if minutes % 60 == 0 {
            time = "\(minutes / 60) h"
        } else {
            time = "\(minutes / 60) h \(minutes % 60) min"
        }
        var text = "Termoventilatore acceso per \(time) in \(count) \(count == 1 ? "accensione" : "accensioni")"
        if let energy {
            text += " · " + energy.formatted(.number.precision(.fractionLength(2)).locale(locale)) + " kWh"
        }
        return text
    }

    /// The summary; with no session, a line only for the thermometer that leads the rule now. It says what the history
    /// shows: sessions are filed under the thermometer that led them, so the rule may have run under another one.
    public func headline(leadsRule: Bool, locale: Locale = .current) -> String? {
        summary(locale: locale) ?? (leadsRule ? "Nessuna accensione con questo termometro nelle ultime 24 ore" : nil)
    }
}
