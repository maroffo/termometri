// ABOUTME: Heater rule: the outlet goes on when the studio is cold, the user is near and it is inside the daily window
// ABOUTME: Pure decision table with its saved state: sessions, minimum times, manual changes, the hub's safety scenes,
// ABOUTME: and the end counter read again after a close
import Foundation

/// Hours of the day, on chosen weekdays, in which the rule may heat. The start is included, the end is not.
public struct DailyWindow: Codable, Equatable, Sendable {
    /// Minutes after local midnight.
    public var startMinute: Int
    public var endMinute: Int
    /// Calendar weekdays, 1 for Sunday through 7 for Saturday.
    public var weekdays: Set<Int>

    public init(startMinute: Int, endMinute: Int, weekdays: Set<Int>) {
        self.startMinute = startMinute
        self.endMinute = endMinute
        self.weekdays = weekdays
    }

    var isValid: Bool {
        (0 ..< 24 * 60).contains(startMinute) && startMinute < endMinute && endMinute <= 24 * 60
            && !weekdays.isEmpty && weekdays.isSubset(of: Set(1...7))
    }

    public func contains(_ date: Date, calendar: Calendar) -> Bool {
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = parts.weekday, weekdays.contains(weekday) else { return false }
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return minute >= startMinute && minute < endMinute
    }

    /// Where the window ends on the day of `date`, in local time. 24:00 is the next day's midnight.
    public func end(on date: Date, calendar: Calendar) -> Date {
        let day = calendar.startOfDay(for: date)
        if endMinute >= 24 * 60 { return calendar.date(byAdding: .day, value: 1, to: day) ?? date }
        return calendar.date(bySettingHour: endMinute / 60, minute: endMinute % 60, second: 0, of: day) ?? date
    }
}

public struct HeaterRuleConfiguration: Codable, Equatable, Sendable {
    public static let onBelowRange: ClosedRange<Double> = 10 ... 25
    public static let hysteresisRange: ClosedRange<Double> = 0.5 ... 5
    public static let maxOnRange: ClosedRange<TimeInterval> = 10 * 60 ... 4 * 3600
    public static let pauseRange: ClosedRange<TimeInterval> = 10 * 60 ... 24 * 3600
    public static let defaultWindow = DailyWindow(startMinute: 7 * 60 + 30, endMinute: 20 * 60, weekdays: Set(1...7))

    /// Fixed parts of the rule: ten minutes off before switching on again, ten minutes on before stopping for the
    /// temperature reached, no decisions on old readings, patience with the hub after a command, and the hub's safety
    /// scene five minutes after the maximum duration.
    public static let minimumOn: TimeInterval = 10 * 60
    public static let minimumOff: TimeInterval = 10 * 60
    public static let readingMaxAge: TimeInterval = 20 * 60
    public static let commandGrace: TimeInterval = 30
    public static let safetyMargin: TimeInterval = 90
    public static let sceneExtra: TimeInterval = 5 * 60

    public var isEnabled: Bool
    /// The indoor thermometer whose readings decide.
    public var sensorID: UUID?
    /// Switch on below this temperature, in °C.
    public var onBelow: Double {
        didSet { onBelow = Self.clamped(onBelow, Self.onBelowRange) }
    }
    /// Switch off at `onBelow + hysteresis`.
    public var hysteresis: Double {
        didSet { hysteresis = Self.clamped(hysteresis, Self.hysteresisRange) }
    }
    /// The longest a single switch-on lasts before the rule looks again.
    public var maxOnDuration: TimeInterval {
        didSet { maxOnDuration = Self.clamped(maxOnDuration, Self.maxOnRange) }
    }
    /// When the hub's safety scene B switches off after a switch-on, with the current maximum duration.
    public var safetyOffAfter: TimeInterval { maxOnDuration + Self.sceneExtra }
    public var window: DailyWindow {
        didSet { if !window.isValid { window = Self.defaultWindow } }
    }
    /// How long a manual change keeps the rule away, at most until the window ends.
    public var manualPause: TimeInterval {
        didSet { manualPause = Self.clamped(manualPause, Self.pauseRange) }
    }

    public init(isEnabled: Bool = false, sensorID: UUID? = nil, onBelow: Double = 18, hysteresis: Double = 1,
                maxOnDuration: TimeInterval = 3600, window: DailyWindow = defaultWindow, manualPause: TimeInterval = 7200) {
        self.isEnabled = isEnabled
        self.sensorID = sensorID
        self.onBelow = Self.clamped(onBelow, Self.onBelowRange)
        self.hysteresis = Self.clamped(hysteresis, Self.hysteresisRange)
        self.maxOnDuration = Self.clamped(maxOnDuration, Self.maxOnRange)
        self.window = window.isValid ? window : Self.defaultWindow
        self.manualPause = Self.clamped(manualPause, Self.pauseRange)
    }

    /// Saved settings drive a 900 W heater: out-of-range values come back inside the limits.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = HeaterRuleConfiguration()
        self.init(isEnabled: try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? defaults.isEnabled,
                  sensorID: try container.decodeIfPresent(UUID.self, forKey: .sensorID),
                  onBelow: try container.decodeIfPresent(Double.self, forKey: .onBelow) ?? defaults.onBelow,
                  hysteresis: try container.decodeIfPresent(Double.self, forKey: .hysteresis) ?? defaults.hysteresis,
                  maxOnDuration: try container.decodeIfPresent(TimeInterval.self, forKey: .maxOnDuration) ?? defaults.maxOnDuration,
                  window: try container.decodeIfPresent(DailyWindow.self, forKey: .window) ?? defaults.window,
                  manualPause: try container.decodeIfPresent(TimeInterval.self, forKey: .manualPause) ?? defaults.manualPause)
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, sensorID, onBelow, hysteresis, maxOnDuration, window, manualPause
    }

    private static func clamped(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return value > 0 ? range.upperBound : range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

public struct HeaterSession: Codable, Equatable, Sendable {
    public let startedAt: Date

    public init(startedAt: Date) {
        self.startedAt = startedAt
    }
}

/// What the rule remembers between decisions, saved so that a restart resumes an automatic session.
public struct HeaterRuleState: Codable, Equatable, Sendable {
    /// An automatic switch-on still running. A heater on without a session belongs to someone else.
    public var session: HeaterSession?
    /// The outlet state the rule expects; nil until it has been read once.
    public var expectedIsOn: Bool?
    public var lastCommandAt: Date?
    /// The last time the outlet changed, by the rule or by hand.
    public var lastSwitchAt: Date?
    public var pausedUntil: Date?
    /// When a reading first disagreed with `expectedIsOn`.
    public var mismatchAt: Date?
    /// Since when the heater runs after a switch-on by hand, while it lasts.
    public var manualSince: Date?
    /// A switch-off sent before sleep or quit that may not have held: the next reading that finds the outlet off ends
    /// the on-period with this reason, not as a change by hand; one that finds it on, with nothing running, switches
    /// it off again.
    public var pendingOff: HeaterOffReason?
    /// How long after the current on-period's start scene B switches the outlet off: the scene in force when it began,
    /// which stays on the hub until the outlet is off even if the maximum duration changes meanwhile.
    public var sceneBAfter: TimeInterval?

    public init() {}
}

public struct HeaterOutletReading: Equatable, Sendable {
    public let isOn: Bool
    public let at: Date

    public init(isOn: Bool, at: Date) {
        self.isOn = isOn
        self.at = at
    }
}

public struct HeaterInputs: Equatable, Sendable {
    public var now: Date
    /// The rule thermometer's last reading, in °C, and when it was taken.
    public var temperature: Double?
    public var temperatureAt: Date?
    /// Presence as the Bluetooth signal says; unknown counts as absent.
    public var isPresent: Bool
    /// The outlet as the hub last reported it; nil when the hub could not be read.
    public var outlet: HeaterOutletReading?

    public init(now: Date, temperature: Double?, temperatureAt: Date?, isPresent: Bool, outlet: HeaterOutletReading?) {
        self.now = now
        self.temperature = temperature
        self.temperatureAt = temperatureAt
        self.isPresent = isPresent
        self.outlet = outlet
    }
}

public enum HeaterOffReason: String, Codable, Sendable {
    case temperatureReached, outsideWindow, presenceLost, maxDuration, staleReading, sleep, quit, disabled, failsafe, manual
    /// The outlet is no longer on the hub: the on-period is closed without a command.
    case outletRemoved
    /// The hub was forgotten on this Mac: the on-period is closed without a command.
    case hubForgotten
}

/// A session the app closed whose end counter may still grow. The outlet reports its counter to the hub with a delay,
/// so a reading taken at the switch-off misses the last part of the consumption, and the close before sleep or quit
/// takes none. The meter is read again while the outlet stays off: every minute for `settle` after the close, or once,
/// at the first step after a sleep or a restart, if that comes later but within `expiry`. The meter's id is kept from
/// the close, so a restart reads it before the hub's device list is back.
public struct HeaterMeterFollowUp: Codable, Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// The outlet's state is unknown: nothing to read yet.
        case wait
        /// Read the meter; with `last`, the follow-up ends once a reading arrives.
        case read(last: Bool)
        /// The counter would include other consumption, another outlet is followed, or `expiry` has passed: the
        /// follow-up ends unread.
        case drop
    }

    public static let settle: TimeInterval = 10 * 60
    /// Beyond this the heater may have been switched on by hand while the app could not see it.
    public static let expiry: TimeInterval = 24 * 60 * 60

    public let outletID: String
    public let meterID: String
    public let startedAt: Date
    public let closedAt: Date

    public init(outletID: String, meterID: String, startedAt: Date, closedAt: Date) {
        self.outletID = outletID
        self.meterID = meterID
        self.startedAt = startedAt
        self.closedAt = closedAt
    }

    /// `outlet` is the outlet the rule follows now, `outletIsOn` its state as just read (nil when unknown), `isOpen`
    /// whether an on-period runs on it. A clock moved back before the close counts as past `settle`: one last reading.
    public func step(at date: Date, outlet: String?, outletIsOn: Bool?, isOpen: Bool) -> Step {
        let elapsed = date.timeIntervalSince(closedAt)
        guard outlet == outletID, !isOpen, outletIsOn != true, elapsed < Self.expiry else { return .drop }
        guard outletIsOn == false else { return .wait }
        return .read(last: elapsed >= Self.settle || elapsed < 0)
    }
}

public enum HeaterCommand: Equatable, Sendable {
    case turnOn
    case turnOff(HeaterOffReason)
}

public struct HeaterDecision: Equatable, Sendable {
    /// What to send to the outlet, if anything.
    public var command: HeaterCommand?
    /// An on-period that ended, the rule's session or one switched on by hand, by our command or as observed.
    public var endedSession: HeaterOffReason?
    /// Someone switched the outlet by hand: the rule pauses.
    public var manualChange: Bool

    public init(command: HeaterCommand? = nil, endedSession: HeaterOffReason? = nil, manualChange: Bool = false) {
        self.command = command
        self.endedSession = endedSession
        self.manualChange = manualChange
    }
}

public enum HeaterPolicy {
    /// One step of the rule. `state` changes as if the command succeeds: callers keep the old state when it fails.
    public static func decide(_ configuration: HeaterRuleConfiguration, _ state: inout HeaterRuleState,
                              _ inputs: HeaterInputs, calendar: Calendar) -> HeaterDecision {
        typealias Rule = HeaterRuleConfiguration
        let now = inputs.now
        var decision = HeaterDecision()

        if let outlet = inputs.outlet {
            guard let expected = state.expectedIsOn else {
                // First reading: taken as it is.
                state.expectedIsOn = outlet.isOn
                return decision
            }
            let onSince = state.session?.startedAt ?? state.manualSince
            if outlet.isOn == expected {
                agree(&state)
            } else if let command = state.lastCommandAt, outlet.at.timeIntervalSince(command) < Rule.commandGrace {
                // The hub may still report the state from before our command.
            } else if outlet.isOn, onSince == nil, let reason = state.pendingOff,
                      outlet.at.timeIntervalSince(state.lastCommandAt ?? .distantPast)
                        < configuration.safetyOffAfter + Rule.safetyMargin {
                // Our switch-off before a stop did not hold, or a switch-on landed after it: off again. Later than
                // scene B's delay after the stop, the hub would have switched that one off: found on, it is by hand.
                state.pendingOff = nil
                state.lastCommandAt = now
                state.lastSwitchAt = now
                state.mismatchAt = nil
                decision.command = .turnOff(reason)
                return decision
            } else if !outlet.isOn, let since = onSince,
                      let reason = state.pendingOff
                        ?? (switchedOffBySafetyScene(since: since, sceneBAfter: state.sceneBAfter, at: outlet.at, configuration,
                                                     calendar: calendar) ? .failsafe : nil) {
                // Our own late switch-off, or the hub's safety scene: the on-period ends, nobody touched the outlet.
                state.session = nil
                state.manualSince = nil
                state.pendingOff = nil
                state.expectedIsOn = false
                state.lastSwitchAt = outlet.at
                state.mismatchAt = nil
                decision.endedSession = reason
            } else if let first = state.mismatchAt {
                if outlet.at > first {
                    // A second, later reading confirms it: switched by hand, at about the first reading.
                    if outlet.isOn {
                        state.manualSince = first
                        state.sceneBAfter = configuration.safetyOffAfter
                    } else if onSince != nil {
                        decision.endedSession = .manual
                        state.session = nil
                        state.manualSince = nil
                    }
                    state.expectedIsOn = outlet.isOn
                    state.lastSwitchAt = outlet.at
                    state.mismatchAt = nil
                    state.pendingOff = nil
                    state.pausedUntil = pauseEnd(after: now, configuration, calendar: calendar)
                    decision.manualChange = true
                }
            } else {
                state.mismatchAt = outlet.at
            }
        }

        let isActive = configuration.isEnabled && configuration.sensorID != nil
        let isFresh = inputs.temperatureAt.map { now.timeIntervalSince($0) <= Rule.readingMaxAge } ?? false
        if let session = state.session {
            let onFor = now.timeIntervalSince(session.startedAt)
            let reason: HeaterOffReason?
            if !isActive {
                reason = .disabled
            } else if !configuration.window.contains(now, calendar: calendar) {
                reason = .outsideWindow
            } else if onFor >= configuration.maxOnDuration {
                reason = .maxDuration
            } else if !inputs.isPresent {
                reason = .presenceLost
            } else if !isFresh || inputs.temperature == nil {
                reason = .staleReading
            } else if let temperature = inputs.temperature, temperature >= configuration.onBelow + configuration.hysteresis,
                      onFor >= Rule.minimumOn {
                reason = .temperatureReached
            } else {
                reason = nil
            }
            if let reason {
                state.session = nil
                state.pendingOff = nil
                state.expectedIsOn = false
                state.lastCommandAt = now
                state.lastSwitchAt = now
                state.mismatchAt = nil
                decision.command = .turnOff(reason)
                decision.endedSession = reason
            }
            return decision
        }

        guard isActive, state.expectedIsOn == false, inputs.outlet?.isOn == false,
              state.pausedUntil.map({ now >= $0 }) ?? true,
              configuration.window.contains(now, calendar: calendar), inputs.isPresent, isFresh,
              let temperature = inputs.temperature, temperature < configuration.onBelow,
              state.lastSwitchAt.map({ now.timeIntervalSince($0) >= Rule.minimumOff }) ?? true else { return decision }
        state.session = HeaterSession(startedAt: now)
        state.sceneBAfter = configuration.safetyOffAfter
        state.expectedIsOn = true
        state.lastCommandAt = now
        state.lastSwitchAt = now
        state.mismatchAt = nil
        decision.command = .turnOn
        return decision
    }

    /// What a reading that agrees with the expected outlet state settles: no disagreeing reading is pending, and a
    /// switch-off sent before a stop either held (off as expected) or never arrived (still on as expected). It holds
    /// even when the switch-on the same reading leads to does not go out.
    public static func agree(_ state: inout HeaterRuleState) {
        state.mismatchAt = nil
        state.pendingOff = nil
    }

    /// The hub's scenes switch the outlet off five minutes after the maximum duration (B) and every day at the end of
    /// the window (C). An outlet found off at or after the first of those moments after `start`, give or take the
    /// margin, was switched off by them.
    public static func switchedOffBySafetyScene(since start: Date, sceneBAfter: TimeInterval?, at date: Date,
                                         _ configuration: HeaterRuleConfiguration, calendar: Calendar) -> Bool {
        let first = safetySwitchOff(after: start, sceneBAfter: sceneBAfter, configuration, calendar: calendar)
        return date >= first.addingTimeInterval(-HeaterRuleConfiguration.safetyMargin)
    }

    /// The first of the scenes' switch-offs after a switch-on at `start`: B, `sceneBAfter` later (by default the
    /// current maximum duration plus five minutes), or C, at the next end of the window.
    public static func safetySwitchOff(after start: Date, sceneBAfter: TimeInterval?, _ configuration: HeaterRuleConfiguration,
                                       calendar: Calendar) -> Date {
        let sceneB = start.addingTimeInterval(sceneBAfter ?? configuration.safetyOffAfter)
        var sceneC = configuration.window.end(on: start, calendar: calendar)
        if sceneC <= start { sceneC = calendar.date(byAdding: .day, value: 1, to: sceneC) ?? sceneC }
        return min(sceneB, sceneC)
    }

    /// A manual change pauses the rule, but never past the end of the current window.
    static func pauseEnd(after date: Date, _ configuration: HeaterRuleConfiguration, calendar: Calendar) -> Date {
        let full = date.addingTimeInterval(configuration.manualPause)
        guard configuration.window.contains(date, calendar: calendar) else { return full }
        return min(full, configuration.window.end(on: date, calendar: calendar))
    }
}
