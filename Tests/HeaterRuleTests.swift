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
            try manualOnPeriods()
            try lateSwitchOff()
            try sceneMarginIsPinned()
            try windowEndingAtMidnight()
            try invalidWindows()
            try boundaries()
            try sceneBInForce()
            try pendingOffWithoutSession()
            try observationEdges()
            try sceneTimingEdges()
            try meterFollowUp()
            print("23 test regola superati, nessun hub e nessun Bluetooth.")
        } catch {
            print("Test regola non superato: \(error)")
            exit(1)
        }
    }

    /// After a close, the meter is read again while the outlet stays off: every step for ten minutes, or once after a
    /// longer absence within a day; never with the heater on, on another outlet or with the state unknown.
    static func meterFollowUp() throws {
        let closed = wednesday(10)
        let followUp = HeaterMeterFollowUp(outletID: "plug_1", meterID: "meter_1", startedAt: wednesday(9, 40), closedAt: closed)
        func step(_ seconds: TimeInterval, outlet: String? = "plug_1", isOn: Bool? = false, isOpen: Bool = false)
            -> HeaterMeterFollowUp.Step {
            followUp.step(at: closed.addingTimeInterval(seconds), outlet: outlet, outletIsOn: isOn, isOpen: isOpen)
        }
        try check(HeaterMeterFollowUp.settle == 600 && HeaterMeterFollowUp.expiry == 86_400, "ten minutes, one day")
        try check(step(0) == .read(last: false) && step(60) == .read(last: false) && step(599) == .read(last: false),
                  "read again every step for ten minutes")
        try check(step(600) == .read(last: true) && step(8 * 3600) == .read(last: true) && step(86_399) == .read(last: true),
                  "from ten minutes on, one last reading: after a wake or a restart too")
        try check(step(86_400) == .drop && step(3 * 86_400) == .drop, "a day later the heater may have run by hand meanwhile")
        try check(step(-60) == .read(last: true), "a clock moved back: one last reading")
        try check(step(60, isOn: nil) == .wait, "the outlet's state unknown: wait")
        try check(step(60, isOn: true) == .drop, "the heater on again: the counter now holds other consumption")
        try check(step(60, isOpen: true) == .drop, "an on-period running: the same")
        try check(step(60, outlet: "plug_2") == .drop && step(60, outlet: nil) == .drop,
                  "another outlet followed, or none: not this session's meter")
        try check(step(86_400, isOn: nil) == .drop, "expired even with the state unknown")
        let decoded = try JSONDecoder().decode(HeaterMeterFollowUp.self, from: JSONEncoder().encode(followUp))
        try check(decoded == followUp, "saved and read back across a restart")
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

    /// A switch-on by hand is followed to its end: scene B ends it without a new pause, a hand ends it with one.
    static func manualOnPeriods() throws {
        var state = HeaterRuleState()
        state.expectedIsOn = false
        state.lastSwitchAt = wednesday(8)
        _ = decide(enabled(), &state, cold(at: wednesday(10), temperature: 21, outlet: true))
        _ = decide(enabled(), &state, cold(at: wednesday(10, 1), temperature: 21, outlet: true))
        try check(state.manualSince == wednesday(10) && state.pausedUntil == wednesday(12, 1),
                  "on by hand since the first reading: \(state)")
        try check(state.sceneBAfter == 3900, "a manual on-period remembers scene B too: \(state)")
        var bySceneB = state
        let decision = decide(enabled(), &bySceneB, cold(at: wednesday(11, 4), temperature: 21, outlet: false))
        try check(decision == HeaterDecision(endedSession: .failsafe), "scene B ends a manual on-period: \(decision)")
        try check(bySceneB.manualSince == nil && bySceneB.pausedUntil == wednesday(12, 1) && bySceneB.expectedIsOn == false,
                  "no new pause: \(bySceneB)")
        var byHand = state
        _ = decide(enabled(), &byHand, cold(at: wednesday(10, 30), temperature: 21, outlet: false))
        let off = decide(enabled(), &byHand, cold(at: wednesday(10, 31), temperature: 21, outlet: false))
        try check(off == HeaterDecision(endedSession: .manual, manualChange: true), "off by hand: \(off)")
        try check(byHand.manualSince == nil && byHand.pausedUntil == wednesday(12, 31), "paused again: \(byHand)")
        // One off reading of a heater switched on by hand never switches it on, even cold and no longer paused.
        var cooled = state
        cooled.pausedUntil = nil
        try check(decide(enabled(), &cooled, cold(at: wednesday(10, 20), outlet: false)) == HeaterDecision(),
                  "one off reading: nothing")
        // On by hand after the window: scene C is tomorrow's, so a switch-off by hand tonight is still by hand.
        var evening = HeaterRuleState()
        evening.expectedIsOn = false
        _ = decide(enabled(), &evening, cold(at: wednesday(21), temperature: 21, outlet: true))
        _ = decide(enabled(), &evening, cold(at: wednesday(21, 1), temperature: 21, outlet: true))
        _ = decide(enabled(), &evening, cold(at: wednesday(21, 30), temperature: 21, outlet: false))
        let night = decide(enabled(), &evening, cold(at: wednesday(21, 31), temperature: 21, outlet: false))
        try check(night == HeaterDecision(endedSession: .manual, manualChange: true), "off by hand at night: \(night)")
    }

    /// A switch-off sent before sleep and answered too late for the Mac: found off on wake, it ends the session as sleep.
    static func lateSwitchOff() throws {
        var state = heating(since: wednesday(9))
        state.pendingOff = .sleep
        state.lastCommandAt = wednesday(9, 20)
        let decision = decide(enabled(), &state, cold(at: wednesday(9, 40), outlet: false))
        try check(decision == HeaterDecision(endedSession: .sleep), "closed as sleep: \(decision)")
        try check(state.pausedUntil == nil && state.session == nil && state.pendingOff == nil, "no pause: \(state)")
        var stillOn = heating(since: wednesday(9))
        stillOn.pendingOff = .sleep
        stillOn.lastCommandAt = wednesday(9, 20)
        try check(decide(enabled(), &stillOn, cold(at: wednesday(9, 40), outlet: true)) == HeaterDecision(), "found still on")
        try check(stillOn.session != nil && stillOn.pendingOff == nil, "the switch-off never arrived: \(stillOn)")
        // The rule's own switch-off settles a pending one: the next session starts clean.
        var unread = heating(since: wednesday(9))
        unread.pendingOff = .sleep
        unread.lastCommandAt = wednesday(9, 20)
        let off = decide(enabled(), &unread, cold(at: wednesday(9, 40), present: false, outlet: nil))
        try check(off == HeaterDecision(command: .turnOff(.presenceLost), endedSession: .presenceLost) && unread.pendingOff == nil,
                  "switched off by the rule: \(unread)")
    }

    /// Scene B comes five minutes after the maximum duration: a switch-off by hand just before is still by hand.
    static func sceneMarginIsPinned() throws {
        var state = heating(since: wednesday(9))
        _ = decide(enabled(), &state, cold(at: wednesday(9, 59), outlet: false))
        let decision = decide(enabled(), &state, cold(at: wednesday(9, 59, 30), outlet: false))
        try check(decision == HeaterDecision(endedSession: .manual, manualChange: true), "off by hand at 9:59: \(decision)")
    }

    /// A window to midnight: 24:00 is the start of the next day, not of this one.
    static func windowEndingAtMidnight() throws {
        let late = DailyWindow(startMinute: 7 * 60 + 30, endMinute: 24 * 60, weekdays: Set(1...7))
        let midnight = rome.date(from: DateComponents(year: 2026, month: 12, day: 10))!
        try check(late.end(on: wednesday(9), calendar: rome) == midnight, "24:00 is the next midnight")
        var configuration = enabled()
        configuration.window = late
        try check(configuration.window == late, "a window to midnight is valid")
        var state = heating(since: wednesday(9))
        _ = HeaterPolicy.decide(configuration, &state, cold(at: wednesday(9, 20), outlet: false), calendar: rome)
        let decision = HeaterPolicy.decide(configuration, &state, cold(at: wednesday(9, 21), outlet: false), calendar: rome)
        try check(decision == HeaterDecision(endedSession: .manual, manualChange: true), "by hand, not by a scene: \(decision)")
        try check(state.pausedUntil == wednesday(11, 21), "paused two hours: \(String(describing: state.pausedUntil))")
    }

    /// Saved or edited windows that make no sense fall back to the default one.
    static func invalidWindows() throws {
        for json in [#"{"startMinute":1300,"endMinute":600,"weekdays":[1]}"#,
                     #"{"startMinute":450,"endMinute":1200,"weekdays":[]}"#,
                     #"{"startMinute":450,"endMinute":1200,"weekdays":[9]}"#,
                     #"{"startMinute":-60,"endMinute":1200,"weekdays":[1]}"#,
                     #"{"startMinute":450,"endMinute":1500,"weekdays":[1]}"#] {
            let saved = try JSONDecoder().decode(HeaterRuleConfiguration.self, from: Data("{\"window\":\(json)}".utf8))
            try check(saved.window == HeaterRuleConfiguration.defaultWindow, "saved \(json)")
        }
        var edited = HeaterRuleConfiguration()
        edited.window = DailyWindow(startMinute: 600, endMinute: 500, weekdays: [2])
        try check(edited.window == HeaterRuleConfiguration.defaultWindow, "edited backwards")
        let valid = DailyWindow(startMinute: 600, endMinute: 900, weekdays: [2, 3])
        edited.window = valid
        try check(edited.window == valid, "a valid window is kept")
    }

    /// The edges: 30 s of patience after a command, readings up to exactly 20 minutes old, setters inside their limits.
    static func boundaries() throws {
        var state = heating(since: wednesday(9))
        state.lastCommandAt = wednesday(9, 10)
        _ = decide(enabled(), &state, cold(at: wednesday(9, 10, 29), outlet: false))
        try check(state.mismatchAt == nil, "29 s after a command: the hub's lag")
        _ = decide(enabled(), &state, cold(at: wednesday(9, 10, 30), outlet: false))
        try check(state.mismatchAt == wednesday(9, 10, 30), "30 s: it counts")

        func reading(ageInSeconds age: TimeInterval) -> HeaterInputs {
            HeaterInputs(now: wednesday(9, 20), temperature: 17, temperatureAt: wednesday(9, 20).addingTimeInterval(-age),
                         isPresent: true, outlet: HeaterOutletReading(isOn: false, at: wednesday(9, 20)))
        }
        var fresh = HeaterRuleState()
        fresh.expectedIsOn = false
        try check(decide(enabled(), &fresh, reading(ageInSeconds: 1200)) == HeaterDecision(command: .turnOn), "20 minutes old: fresh")
        var stale = HeaterRuleState()
        stale.expectedIsOn = false
        try check(decide(enabled(), &stale, reading(ageInSeconds: 1201)) == HeaterDecision(), "a second more: stale")

        var configuration = HeaterRuleConfiguration()
        configuration.hysteresis = 0
        configuration.manualPause = 1e9
        configuration.onBelow = .infinity
        try check(configuration.hysteresis == 0.5 && configuration.manualPause == 24 * 3600 && configuration.onBelow == 25,
                  "setters clamp: \(configuration)")
        configuration.onBelow = -.infinity
        configuration.maxOnDuration = .nan
        try check(configuration.onBelow == 10 && configuration.maxOnDuration == 600, "infinities and NaN: \(configuration)")
    }

    /// Scene B is the one in force when the on-period began: a longer maximum set meanwhile does not move it.
    static func sceneBInForce() throws {
        var fresh = HeaterRuleState()
        fresh.expectedIsOn = false
        _ = decide(enabled(), &fresh, cold(at: wednesday(9)))
        try check(fresh.session != nil && fresh.sceneBAfter == 3900, "switch-on remembers scene B: \(fresh)")
        var state = heating(since: wednesday(9))
        state.sceneBAfter = 3900
        var longer = enabled()
        longer.maxOnDuration = 7200
        let decision = HeaterPolicy.decide(longer, &state, cold(at: wednesday(10, 5), outlet: false), calendar: rome)
        try check(decision == HeaterDecision(endedSession: .failsafe), "the old scene B switched it off: \(decision)")
        try check(state.pausedUntil == nil, "no pause")
    }

    /// A switch-off before a stop that did not hold, with nothing running: the heater found on is switched off again.
    static func pendingOffWithoutSession() throws {
        var state = HeaterRuleState()
        state.expectedIsOn = false
        state.pendingOff = .sleep
        state.lastCommandAt = wednesday(9)
        state.mismatchAt = wednesday(9, 29)
        let decision = decide(enabled(), &state, cold(at: wednesday(9, 30), outlet: true))
        try check(decision == HeaterDecision(command: .turnOff(.sleep)), "off again: \(decision)")
        try check(state.pendingOff == nil && state.manualSince == nil && state.pausedUntil == nil, "not by hand: \(state)")
        try check(state.lastCommandAt == wednesday(9, 30) && state.lastSwitchAt == wednesday(9, 30) && state.mismatchAt == nil,
                  "a new command, nothing pending: \(state)")
        // Later than scene B's delay after the stop (60 + 5 minutes, less the margin): found on, it is by hand.
        for (minute, offAgain) in [(6, true), (7, false)] {
            var late = HeaterRuleState()
            late.expectedIsOn = false
            late.pendingOff = .sleep
            late.lastCommandAt = wednesday(9)
            let found = decide(enabled(), &late, cold(at: wednesday(10, minute), outlet: true))
            try check((found == HeaterDecision(command: .turnOff(.sleep))) == offAgain && (late.mismatchAt != nil) == !offAgain,
                      "found on at 10:0\(minute): \(found) \(late)")
        }
        // Found off: the switch-off held.
        var held = HeaterRuleState()
        held.expectedIsOn = false
        held.pendingOff = .sleep
        _ = decide(enabled(), &held, cold(at: wednesday(9, 30), temperature: 21, outlet: false))
        try check(held.pendingOff == nil, "settled")
    }

    /// What a reading leaves behind after the rule acted, and readings without a temperature.
    static func observationEdges() throws {
        // Off for presence lost while a disagreeing reading was pending: that reading is not kept for later.
        var state = heating(since: wednesday(10, 10))
        _ = decide(enabled(), &state, cold(at: wednesday(10, 15), present: false, outlet: false))
        try check(state.session == nil && state.mismatchAt == nil, "nothing pending after the switch-off: \(state)")
        let later = decide(enabled(), &state, cold(at: wednesday(10, 40), temperature: 21, outlet: true))
        try check(!later.manualChange, "one reading does not confirm a switch-on by hand: \(later)")
        // The same after the safety scene.
        var scene = heating(since: wednesday(9))
        _ = decide(enabled(), &scene, cold(at: wednesday(9, 50), outlet: false))
        _ = decide(enabled(), &scene, cold(at: wednesday(10, 5), outlet: false))
        try check(scene.mismatchAt == nil, "nothing pending after the scene: \(scene)")
        // On from the first reading, by nobody the rule knows: switched off by hand, nothing to close.
        var foreign = HeaterRuleState()
        _ = decide(enabled(), &foreign, cold(at: wednesday(9), temperature: 21, outlet: true))
        _ = decide(enabled(), &foreign, cold(at: wednesday(9, 5), temperature: 21, outlet: false))
        let off = decide(enabled(), &foreign, cold(at: wednesday(9, 6), temperature: 21, outlet: false))
        try check(off == HeaterDecision(manualChange: true), "by hand, nothing ended: \(off)")
        // A switch-off by hand just before midnight, with a window to midnight: ten minutes before switching on again.
        var allDay = enabled()
        allDay.window = DailyWindow(startMinute: 0, endMinute: 24 * 60, weekdays: Set(1...7))
        var late = heating(since: wednesday(23, 30))
        _ = HeaterPolicy.decide(allDay, &late, cold(at: wednesday(23, 54), outlet: false), calendar: rome)
        _ = HeaterPolicy.decide(allDay, &late, cold(at: wednesday(23, 55), outlet: false), calendar: rome)
        let thursday = { (minute: Int) in rome.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 0, minute: minute))! }
        try check(HeaterPolicy.decide(allDay, &late, cold(at: thursday(1)), calendar: rome) == HeaterDecision(),
                  "not at 00:01: \(late)")
        try check(HeaterPolicy.decide(allDay, &late, cold(at: thursday(5)), calendar: rome) == HeaterDecision(command: .turnOn),
                  "at 00:05")
        // A reading time without a temperature is no reading.
        var blank = heating(since: wednesday(9))
        let none = decide(enabled(), &blank, HeaterInputs(now: wednesday(9, 20), temperature: nil, temperatureAt: wednesday(9, 20),
                                                         isPresent: true, outlet: HeaterOutletReading(isOn: true, at: wednesday(9, 20))))
        try check(none == HeaterDecision(command: .turnOff(.staleReading), endedSession: .staleReading), "no temperature: \(none)")
    }

    /// The safety scenes' moments, to the second.
    static func sceneTimingEdges() throws {
        func offAt(_ date: Date, since start: Date, _ configuration: HeaterRuleConfiguration = enabled()) -> Bool {
            HeaterPolicy.switchedOffBySafetyScene(since: start, sceneBAfter: nil, at: date, configuration, calendar: rome)
        }
        try check(offAt(wednesday(10, 3, 30), since: wednesday(9)) && !offAt(wednesday(10, 3, 29), since: wednesday(9)),
                  "scene B from 90 s before 10:05")
        try check(offAt(wednesday(19, 58, 30), since: wednesday(19, 30)) && !offAt(wednesday(19, 58, 29), since: wednesday(19, 30)),
                  "scene C from 90 s before 20:00")
        // On at 20:00 sharp: today's scene C has gone, tomorrow's counts.
        try check(!offAt(wednesday(20, 30), since: wednesday(20)), "on at 20:00, off by hand at 20:30")
        // A window to midnight: an on-period from 23:00 ends with scene C at midnight.
        var allDay = enabled()
        allDay.window = DailyWindow(startMinute: 0, endMinute: 24 * 60, weekdays: Set(1...7))
        allDay.maxOnDuration = 4 * 3600
        let afterMidnight = rome.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 0, minute: 1))!
        try check(offAt(afterMidnight, since: wednesday(23), allDay), "scene C at midnight")
    }

    static func configurationLimits() throws {
        let defaults = HeaterRuleConfiguration()
        try check(!defaults.isEnabled && defaults.sensorID == nil && defaults.onBelow == 18 && defaults.hysteresis == 1
                  && defaults.maxOnDuration == 3600 && defaults.manualPause == 7200, "defaults: \(defaults)")
        try check(defaults.window == DailyWindow(startMinute: 450, endMinute: 1200, weekdays: Set(1...7)), "window")
        var longer = defaults
        longer.maxOnDuration = 5400
        try check(defaults.safetyOffAfter == 3900 && longer.safetyOffAfter == 5700,
                  "the hub's scene B switches off 5 minutes after the maximum duration")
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
