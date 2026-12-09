// ABOUTME: Tests for the heater rule's decision table: when to switch the outlet on or off and why
// ABOUTME: Pure logic with a fixed calendar and clock; no hub, no Bluetooth, no preferences
import Foundation
import ThermometerCore

private struct RuleTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw RuleTestFailure(description: message) }
}

private let studio = UUID(uuidString: "5D5D5D5D-0000-4000-8000-000000000001")!

private let rome: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
    return calendar
}()

/// A Wednesday in December, at the given local time.
private func wednesday(_ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
    rome.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: hour, minute: minute, second: second))!
}

private func enabled() -> HeaterRuleConfiguration {
    var configuration = HeaterRuleConfiguration()
    configuration.isEnabled = true
    configuration.sensorID = studio
    return configuration
}

/// Cold, present, outlet seen off a moment ago, reading taken a minute ago.
private func cold(at now: Date, temperature: Double = 17.5, present: Bool = true, outlet: Bool? = false) -> HeaterInputs {
    HeaterInputs(now: now, temperature: temperature, temperatureAt: now.addingTimeInterval(-60), isPresent: present,
                 outlet: outlet.map { HeaterOutletReading(isOn: $0, at: now) })
}

private func decide(_ configuration: HeaterRuleConfiguration, _ state: inout HeaterRuleState,
                    _ inputs: HeaterInputs) -> HeaterDecision {
    HeaterPolicy.decide(configuration, &state, inputs, calendar: rome)
}

/// A state with an automatic session started at `start`.
private func heating(since start: Date) -> HeaterRuleState {
    var state = HeaterRuleState()
    state.session = HeaterSession(startedAt: start)
    state.expectedIsOn = true
    state.lastCommandAt = start
    state.lastSwitchAt = start
    return state
}

@main
struct HeaterRuleTests {
    static func main() {
        do {
            try turnsOnWhenEverythingHolds()
            try staysOffOtherwise()
            try turnsOffAndWhy()
            try minimumTimes()
            try disabling()
            try manualOffPauses()
            try manualOnIsLeftAlone()
            try hubLagIsNotManual()
            try failsafeIsNotManual()
            try firstObservation()
            try windowAndPause()
            try configurationLimits()
            print("12 test regola superati, nessun hub e nessun Bluetooth.")
        } catch {
            print("Test regola non superato: \(error)")
            exit(1)
        }
    }

    static func turnsOnWhenEverythingHolds() throws {
        var state = HeaterRuleState()
        state.expectedIsOn = false
        let now = wednesday(9)
        let decision = decide(enabled(), &state, cold(at: now))
        try check(decision == HeaterDecision(command: .turnOn), "cold, present, in the window: \(decision)")
        try check(state.session == HeaterSession(startedAt: now) && state.expectedIsOn == true
                  && state.lastCommandAt == now && state.lastSwitchAt == now, "session started: \(state)")
    }

    static func staysOffOtherwise() throws {
        let now = wednesday(9)
        let cases: [(String, HeaterRuleConfiguration, HeaterInputs)] = [
            ("at the threshold", enabled(), cold(at: now, temperature: 18.0)),
            ("absent", enabled(), cold(at: now, present: false)),
            ("before the window", enabled(), cold(at: wednesday(7, 29))),
            ("at the window end", enabled(), cold(at: wednesday(20))),
            ("outlet state unknown", enabled(), cold(at: now, outlet: nil)),
            ("no reading", enabled(), HeaterInputs(now: now, temperature: nil, temperatureAt: nil, isPresent: true,
                                                   outlet: HeaterOutletReading(isOn: false, at: now))),
            ("reading 21 minutes old", enabled(), HeaterInputs(now: now, temperature: 15, temperatureAt: now.addingTimeInterval(-21 * 60),
                                                               isPresent: true, outlet: HeaterOutletReading(isOn: false, at: now))),
            ("disabled", HeaterRuleConfiguration(), cold(at: now)),
            ("no thermometer", { var c = enabled(); c.sensorID = nil; return c }(), cold(at: now)),
        ]
        for (label, configuration, inputs) in cases {
            var state = HeaterRuleState()
            state.expectedIsOn = false
            let decision = decide(configuration, &state, inputs)
            try check(decision == HeaterDecision(), "\(label): \(decision)")
            try check(state.session == nil, "\(label): no session")
        }
        // Weekdays come from the configuration: with Wednesday left out, nothing happens on a Wednesday.
        var weekend = enabled()
        weekend.window.weekdays = [1, 7]
        var state = HeaterRuleState()
        state.expectedIsOn = false
        try check(decide(weekend, &state, cold(at: now)) == HeaterDecision(), "a day outside the window")
    }

    static func turnsOffAndWhy() throws {
        let start = wednesday(9)
        let cases: [(String, HeaterInputs, HeaterOffReason)] = [
            ("warm again", cold(at: start.addingTimeInterval(15 * 60), temperature: 19.0, outlet: true), .temperatureReached),
            ("gone", cold(at: start.addingTimeInterval(5 * 60), present: false, outlet: true), .presenceLost),
            ("an hour on", cold(at: start.addingTimeInterval(3600), outlet: true), .maxDuration),
            ("window over", cold(at: wednesday(20), outlet: true), .outsideWindow),
            ("old reading", HeaterInputs(now: start.addingTimeInterval(25 * 60), temperature: 17, temperatureAt: start,
                                         isPresent: true, outlet: HeaterOutletReading(isOn: true, at: start.addingTimeInterval(25 * 60))),
             .staleReading),
        ]
        for (label, inputs, reason) in cases {
            var state = heating(since: start)
            let decision = decide(enabled(), &state, inputs)
            try check(decision == HeaterDecision(command: .turnOff(reason), endedSession: reason), "\(label): \(decision)")
            try check(state.session == nil && state.expectedIsOn == false && state.lastSwitchAt == inputs.now
                      && state.lastCommandAt == inputs.now, "\(label): session over: \(state)")
        }
        // Still cold, present, in the window, within the hour: nothing to do.
        var state = heating(since: start)
        try check(decide(enabled(), &state, cold(at: start.addingTimeInterval(3599), outlet: true)) == HeaterDecision(),
                  "keeps heating")
        // Between the threshold and threshold plus hysteresis: keeps heating.
        try check(decide(enabled(), &state, cold(at: start.addingTimeInterval(20 * 60), temperature: 18.9, outlet: true))
                  == HeaterDecision(), "inside the hysteresis")
    }

    static func minimumTimes() throws {
        let start = wednesday(9)
        // Warm again after five minutes: the outlet stays on until ten minutes have passed.
        var state = heating(since: start)
        try check(decide(enabled(), &state, cold(at: start.addingTimeInterval(5 * 60), temperature: 19.5, outlet: true))
                  == HeaterDecision(), "at least ten minutes on")
        try check(decide(enabled(), &state, cold(at: start.addingTimeInterval(10 * 60), temperature: 19.5, outlet: true))
                  == HeaterDecision(command: .turnOff(.temperatureReached), endedSession: .temperatureReached), "ten minutes on")
        // Off at 9:10, cold again at 9:15: it waits until 9:20.
        try check(decide(enabled(), &state, cold(at: wednesday(9, 15))) == HeaterDecision(), "at least ten minutes off")
        try check(decide(enabled(), &state, cold(at: wednesday(9, 20))) == HeaterDecision(command: .turnOn), "ten minutes off")
    }

    static func disabling() throws {
        var state = heating(since: wednesday(9))
        let decision = decide(HeaterRuleConfiguration(), &state, cold(at: wednesday(9, 5), outlet: true))
        try check(decision == HeaterDecision(command: .turnOff(.disabled), endedSession: .disabled), "disabled while heating")
        try check(decide(HeaterRuleConfiguration(), &state, cold(at: wednesday(9, 6))) == HeaterDecision(), "disabled and off")
    }

    static func manualOffPauses() throws {
        let start = wednesday(9)
        var state = heating(since: start)
        // The first reading that disagrees is not enough.
        try check(decide(enabled(), &state, cold(at: wednesday(9, 5), outlet: false)) == HeaterDecision(), "one reading")
        try check(state.session != nil, "session kept after one reading")
        // The same reading again proves nothing: a second, later one does.
        try check(decide(enabled(), &state, HeaterInputs(now: wednesday(9, 5, 30), temperature: 17, temperatureAt: wednesday(9, 5),
                                                         isPresent: true, outlet: HeaterOutletReading(isOn: false, at: wednesday(9, 5))))
                  == HeaterDecision(), "the same reading twice")
        let decision = decide(enabled(), &state, cold(at: wednesday(9, 6), outlet: false))
        try check(decision == HeaterDecision(endedSession: .manual, manualChange: true), "two readings: manual off: \(decision)")
        try check(state.session == nil && state.expectedIsOn == false && state.pausedUntil == wednesday(11, 6),
                  "paused for two hours: \(state)")
        // Paused: cold and present, still nothing.
        try check(decide(enabled(), &state, cold(at: wednesday(10))) == HeaterDecision(), "paused")
        try check(decide(enabled(), &state, cold(at: wednesday(11, 6))) == HeaterDecision(command: .turnOn), "pause over")
    }

    static func manualOnIsLeftAlone() throws {
        var state = HeaterRuleState()
        state.expectedIsOn = false
        state.lastSwitchAt = wednesday(8)
        // Switched on by hand while it is warm: two readings, then paused; the rule never switches it off.
        try check(decide(enabled(), &state, cold(at: wednesday(19), temperature: 21, outlet: true)) == HeaterDecision(), "one reading")
        try check(decide(enabled(), &state, cold(at: wednesday(19, 1), temperature: 21, outlet: true))
                  == HeaterDecision(manualChange: true), "manual on")
        try check(state.session == nil && state.expectedIsOn == true, "not a session: \(state)")
        // Two hours would end at 21:01: the pause ends with the window at 20:00.
        try check(state.pausedUntil == wednesday(20), "pause until the window end: \(String(describing: state.pausedUntil))")
        try check(decide(enabled(), &state, cold(at: wednesday(19, 30), temperature: 22, present: false, outlet: true))
                  == HeaterDecision(), "a manual heater is not switched off by the rule")
    }

    static func hubLagIsNotManual() throws {
        // Within 30 s of our command the hub may still report the old state.
        var state = HeaterRuleState()
        state.expectedIsOn = false
        _ = decide(enabled(), &state, cold(at: wednesday(9)))
        try check(decide(enabled(), &state, cold(at: wednesday(9, 0, 10), outlet: false)) == HeaterDecision(), "lag 1")
        try check(decide(enabled(), &state, cold(at: wednesday(9, 0, 25), outlet: false)) == HeaterDecision(), "lag 2")
        try check(state.session != nil && state.mismatchAt == nil, "lag readings not counted: \(state)")
        // A reading back to the expected state clears a pending disagreement.
        _ = decide(enabled(), &state, cold(at: wednesday(9, 2), outlet: false))
        try check(state.mismatchAt != nil, "one disagreeing reading")
        _ = decide(enabled(), &state, cold(at: wednesday(9, 3), outlet: true))
        try check(state.mismatchAt == nil && state.session != nil, "agreement clears it")
    }

    static func failsafeIsNotManual() throws {
        let start = wednesday(9)
        // The hub's scene switched it off at the maximum duration plus five minutes (the Mac did not, for instance asleep).
        var state = heating(since: start)
        let decision = decide(enabled(), &state, cold(at: start.addingTimeInterval(3600 + 300), outlet: false))
        try check(decision == HeaterDecision(endedSession: .failsafe), "scene B: \(decision)")
        try check(state.pausedUntil == nil && state.expectedIsOn == false, "no pause after the safety scene")
        // Hours later, after a long sleep, the same.
        var asleep = heating(since: start)
        try check(decide(enabled(), &asleep, cold(at: wednesday(15), outlet: false)) == HeaterDecision(endedSession: .failsafe),
                  "found off after sleeping")
        // The end of the window (scene C) explains it too.
        var evening = heating(since: wednesday(19, 30))
        try check(decide(enabled(), &evening, cold(at: wednesday(19, 59), outlet: false)) == HeaterDecision(endedSession: .failsafe),
                  "scene C at the window end")
    }

    static func firstObservation() throws {
        // Never observed: the first reading is taken as it is, on or off.
        var state = HeaterRuleState()
        try check(decide(enabled(), &state, cold(at: wednesday(9), temperature: 21, outlet: true)) == HeaterDecision(),
                  "first reading on")
        try check(state.expectedIsOn == true && state.session == nil && state.pausedUntil == nil, "on by someone else: \(state)")
        var off = HeaterRuleState()
        try check(decide(enabled(), &off, cold(at: wednesday(9))) == HeaterDecision(), "first reading off: nothing yet")
        try check(off.expectedIsOn == false, "now known off")
        try check(decide(enabled(), &off, cold(at: wednesday(9, 1))) == HeaterDecision(command: .turnOn), "then on")
    }

    static func windowAndPause() throws {
        let window = HeaterRuleConfiguration().window
        try check(window.contains(wednesday(7, 30), calendar: rome) && !window.contains(wednesday(7, 29, 59), calendar: rome)
                  && window.contains(wednesday(19, 59, 59), calendar: rome) && !window.contains(wednesday(20), calendar: rome),
                  "7:30 included, 20:00 excluded")
        try check(window.end(on: wednesday(9), calendar: rome) == wednesday(20), "end of today's window")
        // A manual change outside the window pauses for the full two hours.
        var state = HeaterRuleState()
        state.expectedIsOn = false
        _ = decide(enabled(), &state, cold(at: wednesday(21), outlet: true))
        _ = decide(enabled(), &state, cold(at: wednesday(21, 1), outlet: true))
        try check(state.pausedUntil == wednesday(23, 1), "pause outside the window: \(String(describing: state.pausedUntil))")
    }

    static func configurationLimits() throws {
        let defaults = HeaterRuleConfiguration()
        try check(!defaults.isEnabled && defaults.sensorID == nil && defaults.onBelow == 18 && defaults.hysteresis == 1
                  && defaults.maxOnDuration == 3600 && defaults.manualPause == 7200, "defaults: \(defaults)")
        try check(defaults.window == DailyWindow(startMinute: 450, endMinute: 1200, weekdays: Set(1...7)), "window")
        let empty = try JSONDecoder().decode(HeaterRuleConfiguration.self, from: Data("{}".utf8))
        try check(empty == defaults, "missing keys take the defaults")
        let absurd = try JSONDecoder().decode(HeaterRuleConfiguration.self, from: Data(
            "{\"onBelow\":40,\"hysteresis\":0,\"maxOnDuration\":1e9,\"manualPause\":-5}".utf8))
        try check(absurd.onBelow == 25 && absurd.hysteresis == 0.5 && absurd.maxOnDuration == 4 * 3600
                  && absurd.manualPause == 600, "saved values clamped: \(absurd)")
        var edited = HeaterRuleConfiguration()
        edited.onBelow = 2
        edited.maxOnDuration = 60
        try check(edited.onBelow == 10 && edited.maxOnDuration == 10 * 60, "edited values clamped: \(edited)")
        let saved = enabled()
        let decoded = try JSONDecoder().decode(HeaterRuleConfiguration.self, from: JSONEncoder().encode(saved))
        try check(decoded == saved, "round trip")
        let state = heating(since: wednesday(9))
        let restored = try JSONDecoder().decode(HeaterRuleState.self, from: JSONEncoder().encode(state))
        try check(restored == state, "the session survives a restart")
    }
}
