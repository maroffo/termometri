// ABOUTME: Tests for the app's heater automation: switching through a scripted hub, safety scenes, sessions, sleep and quit
// ABOUTME: No hub, Bluetooth or preferences on disk: the hub is a fake, preferences live in memory, the history in a temp file
import AppKit
import Combine
import Foundation
@testable import ThermometerCore

private struct HeaterTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw HeaterTestFailure(description: message) }
}

/// The outlet, its meter and the scenes, as a hub would keep them. Every call is logged in order.
private final class FakeHeaterHub: DirigeraHubAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var on: [String: Bool] = [:]
    private var energy = 12.5
    /// The counter of `meter_2`, another outlet's meter.
    private let secondEnergy = 340.0
    private var list: [DirigeraScene] = []
    private var created = 0
    private var calls: [String] = []
    private var switchErrors: [Bool: DirigeraError] = [:]
    private var switchDelays: [Bool: UInt64] = [:]
    private var deviceError: DirigeraError?
    private var meterError: DirigeraError?
    private var scenesError: DirigeraError?
    private var deleteError: DirigeraError?
    private var scenesDelay: UInt64 = 0
    private var meterDelay: UInt64 = 0
    private var unreachable: Set<String> = []

    /// The outlet the tests mostly use.
    var outletIsOn: Bool {
        get { isOn("plug_1") }
        set { set("plug_1", on: newValue) }
    }
    func isOn(_ id: String) -> Bool { lock.withLock { on[id] ?? false } }
    func set(_ id: String, on value: Bool) { lock.withLock { on[id] = value } }
    var meter: Double {
        get { lock.withLock { energy } }
        set { lock.withLock { energy = newValue } }
    }
    var scenesOnHub: [DirigeraScene] { lock.withLock { list } }
    var log: [String] { lock.withLock { calls } }
    func clearLog() { lock.withLock { calls = [] } }
    /// Both directions, or only switching on or off.
    func failSwitch(_ error: DirigeraError?, isOn: Bool? = nil) {
        lock.withLock {
            for direction in isOn.map({ [$0] }) ?? [true, false] { switchErrors[direction] = error }
        }
    }
    func delaySwitch(seconds: Double, isOn: Bool? = nil) {
        lock.withLock {
            for direction in isOn.map({ [$0] }) ?? [true, false] { switchDelays[direction] = UInt64(seconds * 1_000_000_000) }
        }
    }
    func failDevice(_ error: DirigeraError?) { lock.withLock { deviceError = error } }
    /// Only the meter fails; the outlet still answers.
    func failMeter(_ error: DirigeraError?) { lock.withLock { meterError = error } }
    func failScenes(_ error: DirigeraError?) { lock.withLock { scenesError = error } }
    func failDelete(_ error: DirigeraError?) { lock.withLock { deleteError = error } }
    func delayScenes(seconds: Double) { lock.withLock { scenesDelay = UInt64(seconds * 1_000_000_000) } }
    func delayMeter(seconds: Double) { lock.withLock { meterDelay = UInt64(seconds * 1_000_000_000) } }
    func add(_ scene: DirigeraScene) { lock.withLock { list.append(scene) } }
    func remove(scene id: String) { lock.withLock { list.removeAll { $0.id == id } } }
    func setReachable(_ value: Bool, id: String = "plug_1") {
        lock.withLock { if value { unreachable.remove(id) } else { unreachable.insert(id) } }
    }

    func devices() async throws -> [DirigeraDevice] { [] }

    func device(id: String) async throws -> DirigeraDevice {
        let delay = lock.withLock { () -> UInt64 in
            calls.append("device \(id)")
            return id == "meter_1" ? meterDelay : 0
        }
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        return try lock.withLock {
            if let deviceError { throw deviceError }
            if id == "meter_1" || id == "meter_2" {
                if let meterError { throw meterError }
                let plug = id == "meter_1" ? "plug_1" : "plug_2"
                return DirigeraDevice(id: id, type: "electricalSensor", name: "Stufa", relationID: "plug",
                                      isReachable: !unreachable.contains(id), isOn: nil,
                                      activePower: on[plug] == true ? 900 : 0,
                                      totalEnergy: id == "meter_1" ? energy : secondEnergy)
            }
            return DirigeraDevice(id: id, type: "outlet", name: "Stufa", relationID: "plug", isReachable: !unreachable.contains(id),
                                  isOn: on[id] ?? false, activePower: nil, totalEnergy: nil)
        }
    }

    func setOutlet(id: String, isOn: Bool) async throws {
        let (error, delay) = lock.withLock { () -> (DirigeraError?, UInt64) in
            calls.append("switch \(isOn ? "on" : "off")")
            return (switchErrors[isOn], switchDelays[isOn] ?? 0)
        }
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        if let error { throw error }
        lock.withLock {
            on[id] = isOn
            calls.append("landed \(isOn ? "on" : "off")")
        }
    }

    func scenes() async throws -> [DirigeraScene] {
        let delay = lock.withLock { () -> UInt64 in
            calls.append("scenes")
            return scenesDelay
        }
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        return try lock.withLock {
            if let scenesError { throw scenesError }
            return list
        }
    }

    func createScene(_ scene: DirigeraSafetyScene) async throws {
        try lock.withLock {
            calls.append("create \(scene.kind)")
            if let scenesError { throw scenesError }
            created += 1
            list.append(DirigeraScene(id: "s\(created)", name: scene.name, safety: scene))
        }
    }

    func deleteScene(id: String) async throws {
        try lock.withLock {
            calls.append("delete \(id)")
            if let deleteError { throw deleteError }
            list.removeAll { $0.id == id }
        }
    }
}

/// Everything around one automation: clock, thermometer, presence, hub, history.
@MainActor
private final class Rig {
    let hub = FakeHeaterHub()
    let defaults = MemoryDefaults()
    let sensor = UUID()
    let store: HistoryStore
    let calendar: Calendar
    var now: Date
    var temperature: Double? = 17.0
    var readingAt: Date?
    var present = true
    var outletID: String? = "plug_1"
    var meterID: String? = "meter_1"
    var hubAvailable = true
    var reads: [UUID] = []
    var hubFailures: [DirigeraError] = []
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("termometri-heater-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try HistoryStore(url: directory.appendingPathComponent("history.sqlite"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
        self.calendar = calendar
        // Wednesday 9 December 2026, 10:00, inside the 7:30-20:00 window.
        now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))!
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    var reading: SensorReading? {
        guard let temperature else { return nil }
        let bits = UInt16(bitPattern: Int16((temperature * 100).rounded()))
        return try? SensorReading.decode(Data([UInt8(truncatingIfNeeded: bits), UInt8(truncatingIfNeeded: bits >> 8), 50, 0xB8, 0x0B]),
                                         at: readingAt ?? now)
    }

    /// The closures hold the rig: an automation started by a test may still tick after the test returns.
    func make() -> HeaterAutomation {
        HeaterAutomation(defaults: defaults, environment: HeaterAutomation.Environment(
            hub: { self.hubAvailable ? self.hub : nil },
            outletID: { self.outletID },
            meterID: { self.meterID },
            reading: { id in id == self.sensor ? self.reading : nil },
            outdoorTemperature: { 6.0 },
            isPresent: { self.present },
            readNow: { id in self.reads.append(id) },
            hubFailed: { error in self.hubFailures.append(error) },
            store: { self.store },
            now: { self.now },
            calendar: calendar
        ))
    }

    /// Moves the clock, with a reading taken just now.
    func advance(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        readingAt = now
    }

    func sessions() throws -> [HeaterSessionRecord] {
        try store.heaterSessions(since: .distantPast)
    }

    /// The same, for checks: a failed read shows up as no sessions.
    var recorded: [HeaterSessionRecord] {
        (try? sessions()) ?? []
    }
}

@main
struct HeaterAutomationTests {
    @MainActor
    static func main() async {
        do {
            try await switchesOnOnlyWithSafetyScenes()
            try await switchesOffAndRecords()
            try await failedCommandKeepsState()
            try await resumesAfterRestart()
            try await manualSwitching()
            try await switchesOffBeforeStopping()
            try await disablingCleansUp()
            try await settings()
            try await hubProblems()
            try await scenesComeBack()
            try await cleansUpWhenDisabled()
            try await scenesStayWhileOn()
            try await scenesCheckedBeforeSwitchingOn()
            try await stopDuringSwitchOn()
            try await lateSleepSwitchOff()
            try await outletGone()
            try await stopNotifications()
            try await stopBeforeTheCommand()
            try await switchOnAfterTheStop()
            try await outletChangeWaitsForOff()
            try await unknownOutletKeepsScenes()
            try await olderSavedState()
            try await unrecognizedScene()
            try await hygiene()
            try await outletOnlySavedState()
            try await outletMoves()
            try await oldOutletNotAnswering()
            try await pendingOffIsFollowed()
            try await forgetDuringSwitchOn()
            try await sceneListSettles()
            try await scenesWhileOpen()
            try await settledSwitchOn()
            try await leadingSensorMenu()
            try await sessionsSignal()
            try await meterOfTheChosenOutlet()
            try await quitSessionMeteredAfterRestart()
            try await endCounterSettles()
            try await sleepSessionMeteredAtWake()
            try await followUpStopsWhenOnAgain()
            try await followUpWaitsAndExpires()
            try await restartBeforeDeviceList()
            try await followUpRetriesTheMeter()
            try await nextSessionNotTaken()
            try await disabledRuleGivesUpTheCounter()
            try await outletBackBeforeMove()
            try await meterGoneFromHub()
            try await lateReportBeforeMove()
            try await forgottenHubGivesUpTheCounter()
            try await outletUnchosenGivesUpTheCounter()
            try await interruptedSwitchOnNotTaken()
            try await meterMissingInARow()
            print("51 test automazione superati, nessun hub e nessun Bluetooth.")
        } catch {
            print("Test automazione non superato: \(error)")
            exit(1)
        }
    }

    /// Enabled on a thermometer at 17 °C, with the user near the Mac: on at the second minute, once the scenes exist.
    @MainActor
    fileprivate static func enabledRig() throws -> (Rig, HeaterAutomation) {
        let rig = try Rig()
        let automation = rig.make()
        automation.setRule(on: rig.sensor, true)
        return (rig, automation)
    }

    /// Enabled and switched on at 10:01: the first minute reads the outlet and creates the scenes, the second switches on.
    @MainActor
    fileprivate static func switchedOnRig() async throws -> (Rig, HeaterAutomation) {
        let (rig, automation) = try enabledRig()
        await automation.tick()
        rig.advance(60)
        await automation.tick()
        do {
            try check(rig.hub.outletIsOn && automation.state.session?.startedAt == rig.now, "switched on at 10:01: \(rig.hub.log)")
        } catch {
            rig.cleanUp()
            throw error
        }
        return (rig, automation)
    }

    @MainActor
    static func switchesOnOnlyWithSafetyScenes() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.hub.failScenes(.unreachable)
        await automation.tick()
        rig.advance(60)
        await automation.tick()
        try check(!rig.hub.log.contains("switch on"), "no switch-on without the safety scenes: \(rig.hub.log)")
        try check(automation.problem?.contains("scene di sicurezza") == true, "the reason is shown: \(automation.problem ?? "-")")
        try check(automation.state.session == nil && rig.hub.outletIsOn == false, "the heater stays off")

        rig.hub.failScenes(nil)
        rig.hub.clearLog()
        rig.advance(60)
        await automation.tick()
        let wanted = [DirigeraSafetyScene.maxDuration(outletID: "plug_1", seconds: 3900),
                      DirigeraSafetyScene.dailyOff(outletID: "plug_1", minute: 20 * 60)]
        try check(rig.hub.scenesOnHub.compactMap(\.safety) == wanted, "scene B (1 h 5 min) and C (20:00) on the hub")
        try check(!rig.hub.log.contains("switch on"), "the scenes come first, the switch-on at the next minute")

        rig.advance(60)
        await automation.tick()
        try check(rig.hub.outletIsOn, "switched on: \(rig.hub.log)")
        try check(automation.state.session?.startedAt == rig.now, "session started now")
        let sessions = try rig.sessions()
        try check(sessions.count == 1 && sessions[0].origin == .automatic && sessions[0].endedAt == nil
                  && sessions[0].start == HeaterSessionRecord.Conditions(energy: 12.5, indoor: 17.0, outdoor: 6.0)
                  && sessions[0].sensorID == rig.sensor && sessions[0].outletID == "plug_1", "session recorded: \(sessions)")
        try check(automation.lastAction?.hasPrefix("Acceso alle 10:03") == true, "last action: \(automation.lastAction ?? "-")")
        try check(automation.problem == nil, "no problem left: \(automation.problem ?? "-")")
        try check(automation.nextSessionRead == SamplingPolicy.nextSessionRead(after: rig.now), "five-minute reads during the session")
        automation.requestSessionRead()
        try check(rig.reads == [rig.sensor], "the rule's thermometer is read")
    }

    @MainActor
    static func switchesOffAndRecords() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        let started = rig.now

        rig.advance(11 * 60)
        rig.temperature = 19.2
        rig.hub.meter = 12.65
        await automation.tick()
        try check(!rig.hub.outletIsOn && automation.state.session == nil, "off at 19.2 °C")
        let sessions = try rig.sessions()
        try check(sessions.count == 1 && sessions[0].endedAt == rig.now && sessions[0].endReason == .temperatureReached
                  && sessions[0].end == HeaterSessionRecord.Conditions(energy: 12.65, indoor: 19.2, outdoor: 6.0)
                  && sessions[0].startedAt == started, "session closed: \(sessions)")
        try check(automation.lastAction?.contains("temperatura raggiunta") == true, "reason shown: \(automation.lastAction ?? "-")")
        try check(automation.nextSessionRead == nil, "no five-minute reads outside a session")
        automation.requestSessionRead()
        try check(rig.reads.isEmpty, "no thermometer read outside a session")
    }

    @MainActor
    static func failedCommandKeepsState() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        let before = automation.state
        rig.hub.failSwitch(.unreachable)
        rig.advance(60)
        await automation.tick()
        try check(automation.state == before, "a failed switch-on changes nothing")
        try check(rig.recorded.isEmpty, "no session for a failed switch-on")
        try check(automation.problem == DirigeraError.unreachable.errorDescription, "problem: \(automation.problem ?? "-")")

        rig.hub.failSwitch(nil)
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.outletIsOn && automation.state.session != nil && automation.problem == nil, "on at the next minute")

        // A failed switch-off keeps the session: the next minute tries again, scene B is there anyway.
        rig.hub.failSwitch(.unreachable)
        rig.present = false
        rig.advance(60)
        await automation.tick()
        try check(automation.state.session != nil && rig.hub.outletIsOn, "session kept after a failed switch-off")
        rig.hub.failSwitch(nil)
        rig.advance(60)
        await automation.tick()
        try check(automation.state.session == nil && !rig.hub.outletIsOn, "off at the next minute")
        try check(rig.recorded.first?.endReason == .presenceLost, "closed for presence lost")
    }

    @MainActor
    static func resumesAfterRestart() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        let session = automation.state.session

        let restarted = rig.make()
        try check(restarted.configuration == automation.configuration, "settings restored")
        try check(restarted.state.session == session, "session restored")
        rig.advance(60)
        await restarted.tick()
        try check(rig.hub.outletIsOn && restarted.state.session == session, "the session goes on after the restart")
        try check(rig.recorded.count == 1, "the restart does not add a session")

        // Past the maximum duration the resumed session ends like any other.
        rig.advance(3600)
        await restarted.tick()
        try check(!rig.hub.outletIsOn && rig.recorded.first?.endReason == .maxDuration, "maximum duration")
    }

    @MainActor
    static func manualSwitching() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.temperature = 20
        await automation.tick()
        rig.advance(60)
        await automation.tick()

        // Switched on by hand: two readings confirm it, the rule pauses and records a manual session.
        rig.hub.outletIsOn = true
        rig.advance(60)
        await automation.tick()
        let onAt = rig.now
        rig.advance(60)
        await automation.tick()
        var sessions = try rig.sessions()
        try check(sessions.count == 1 && sessions[0].origin == .manual && sessions[0].startedAt == onAt && sessions[0].endedAt == nil,
                  "manual session opened: \(sessions)")
        try check(automation.state.pausedUntil != nil && automation.lastAction?.contains("a mano") == true,
                  "paused: \(automation.lastAction ?? "-")")
        try check(automation.state.session == nil, "a manual switch-on is not the rule's")

        // A restart keeps following it.
        let restarted = rig.make()
        rig.hub.outletIsOn = false
        rig.advance(60)
        await restarted.tick()
        rig.advance(60)
        await restarted.tick()
        sessions = try rig.sessions()
        try check(sessions.count == 1 && sessions[0].endedAt == rig.now && sessions[0].endReason == .manual,
                  "manual session closed: \(sessions)")

        // A manual switch-off ends an automatic session as manual.
        let (rig2, automation2) = try await switchedOnRig()
        defer { rig2.cleanUp() }
        rig2.hub.outletIsOn = false
        rig2.advance(60)
        await automation2.tick()
        rig2.advance(60)
        await automation2.tick()
        let automatic = try rig2.sessions()
        try check(automatic.count == 1 && automatic[0].origin == .automatic && automatic[0].endReason == .manual,
                  "automatic session ended by hand: \(automatic)")
        try check(!rig2.hub.log.contains("switch off"), "the rule never switches off what the user did")
    }

    @MainActor
    static func switchesOffBeforeStopping() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }

        // The hub never answers in time: the session stays, scene B switches the heater off later.
        rig.hub.delaySwitch(seconds: 3)
        let start = Date()
        automation.switchOffBeforeStopping(.sleep, limit: 0.3)
        try check(Date().timeIntervalSince(start) < 1, "waits at most the limit")
        try check(automation.state.session != nil, "session kept when the hub does not answer")

        rig.hub.delaySwitch(seconds: 0)
        rig.advance(30)
        automation.switchOffBeforeStopping(.sleep, limit: 2)
        try check(!rig.hub.outletIsOn && automation.state.session == nil && automation.state.lastSwitchAt == rig.now,
                  "off before sleep")
        let sessions = try rig.sessions()
        try check(sessions.count == 1 && sessions[0].endReason == .sleep && sessions[0].endedAt == rig.now, "closed for sleep")

        // Nothing to do without an automatic session, or for a heater switched on by hand.
        rig.hub.clearLog()
        automation.switchOffBeforeStopping(.quit, limit: 2)
        try check(rig.hub.log.isEmpty, "no request without a session: \(rig.hub.log)")
    }

    @MainActor
    static func disablingCleansUp() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        // A scene the user made, and an old one of Termometri.
        rig.hub.add(DirigeraScene(id: "u1", name: "Buonanotte", safety: nil))
        rig.hub.add(DirigeraScene(id: "old", name: "Termometri: spegne dopo 2 min",
                                  safety: .maxDuration(outletID: "plug_1", seconds: 120)))
        await automation.tick()
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.scenesOnHub.map(\.id) == ["u1", "s1", "s2"], "old scene replaced, user's kept: \(rig.hub.scenesOnHub.map(\.id))")

        rig.hub.clearLog()
        automation.setRule(on: rig.sensor, false)
        rig.advance(60)
        await automation.tick()
        try check(!rig.hub.outletIsOn && rig.recorded.first?.endReason == .disabled, "off when disabled")
        let log = rig.hub.log
        guard let off = log.firstIndex(of: "switch off"), let delete = log.firstIndex(where: { $0.hasPrefix("delete") }) else {
            throw HeaterTestFailure(description: "switch-off and scene removal expected: \(log)")
        }
        try check(off < delete, "the heater goes off before its safety scenes go: \(log)")
        try check(rig.hub.scenesOnHub.map(\.id) == ["u1"], "only the user's scene stays")

        // Disabled and clean: the next minutes do not touch the hub, not even to read the counter again.
        rig.hub.clearLog()
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.log.isEmpty, "no requests while disabled: \(rig.hub.log)")
    }

    @MainActor
    static func settings() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        let other = UUID()
        automation.setRule(on: other, true)
        try check(automation.configuration.sensorID == other && automation.configuration.isEnabled, "the rule moves to the other thermometer")
        automation.setRule(on: rig.sensor, false)
        try check(automation.configuration.isEnabled, "switching off a thermometer that does not lead changes nothing")
        automation.setOnBelow(16.5)
        automation.setHysteresis(1.5)
        automation.setMaxOnMinutes(90)
        try check(automation.configuration.onBelow == 16.5 && automation.configuration.hysteresis == 1.5
                  && automation.configuration.maxOnDuration == 5400, "values set")
        automation.setOnBelow(40)
        automation.setMaxOnMinutes(1)
        try check(automation.configuration.onBelow == 25 && automation.configuration.maxOnDuration == 600, "values kept in range")
        try check(rig.make().configuration == automation.configuration, "settings saved")

        // A new maximum duration replaces scene B, creating the new one first.
        automation.setRule(on: rig.sensor, true)
        automation.setMaxOnMinutes(60)
        await automation.tick()
        rig.hub.clearLog()
        automation.setMaxOnMinutes(90)
        rig.advance(60)
        await automation.tick()
        let log = rig.hub.log
        try check(log.filter { $0.hasPrefix("create") } == ["create maxDuration(seconds: 5700)"]
                  && log.firstIndex(of: "create maxDuration(seconds: 5700)")! < log.firstIndex { $0.hasPrefix("delete") }!,
                  "new scene B before the old one goes: \(log)")
    }

    /// The settings menu: a thermometer moves the rule there and turns it on, "none" turns it off and keeps the rest.
    @MainActor
    static func leadingSensorMenu() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let automation = rig.make()
        try check(automation.leadingSensorID == nil, "off by default: no thermometer leads")
        automation.setLeadingSensor(rig.sensor)
        try check(automation.leadingSensorID == rig.sensor && automation.configuration.isEnabled,
                  "a thermometer turns the rule on there")
        let other = UUID()
        automation.setLeadingSensor(other)
        try check(automation.leadingSensorID == other, "another thermometer moves it")
        try check(rig.make().leadingSensorID == other, "the move is saved")
        var writes = rig.defaults.writes
        automation.setLeadingSensor(other)
        for _ in 0..<5 { await Task.yield() }
        try check(rig.defaults.writes == writes && automation.leadingSensorID == other,
                  "picking the leading thermometer again saves nothing")
        automation.setOnBelow(16.5)
        automation.setLeadingSensor(nil)
        try check(automation.leadingSensorID == nil && !automation.configuration.isEnabled
                  && automation.configuration.sensorID == other && automation.configuration.onBelow == 16.5,
                  "none turns it off and keeps the thermometer and the thresholds")
        try check(rig.make().leadingSensorID == nil, "the choice is saved")
        writes = rig.defaults.writes
        automation.setLeadingSensor(nil)
        for _ in 0..<5 { await Task.yield() }
        try check(rig.defaults.writes == writes && !automation.configuration.isEnabled
                  && automation.configuration.sensorID == other, "none twice saves nothing")

        // The menu lists the indoor thermometers and the leading one even if set outdoor since;
        // with no outlet, only the leading one, so the rule can be turned off but not moved.
        var inside = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
        inside.placement = .indoor
        let unplaced = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
        var outside = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
        outside.placement = .outdoor
        var leader = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
        leader.placement = .outdoor
        let sensors = [inside, unplaced, outside, leader]
        try check(automation.menuChoices(among: sensors, hasOutlet: true).map(\.id) == [inside.id, unplaced.id],
                  "rule off: the indoor thermometers")
        try check(automation.menuChoices(among: sensors, hasOutlet: false).isEmpty, "rule off, no outlet: none to pick")
        automation.setLeadingSensor(leader.id)
        try check(automation.menuChoices(among: sensors, hasOutlet: true).map(\.id) == [inside.id, unplaced.id, leader.id],
                  "an outdoor leader stays in the menu")
        try check(automation.menuChoices(among: sensors, hasOutlet: false).map(\.id) == [leader.id],
                  "no outlet: only the leader, so the rule is not moved")
        automation.setLeadingSensor(nil)
        try check(automation.menuChoices(among: sensors, hasOutlet: true).map(\.id) == [inside.id, unplaced.id]
                  && automation.menuChoices(among: sensors, hasOutlet: false).isEmpty,
                  "rule off again: the old outdoor leader leaves the menu")
        automation.setLeadingSensor(leader.id)
        try check(automation.leadingSensorID == leader.id && rig.make().leadingSensorID == leader.id,
                  "picking the old leader again turns the rule back on")
    }

    /// The charts reload on this signal: it comes after the history write, so a reload finds the session as it is now.
    @MainActor
    static func sessionsSignal() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        final class Seen { var sessions: [[HeaterSessionRecord]] = [] }
        let seen = Seen()
        let watch = automation.$sessionsRevision.dropFirst().sink { _ in seen.sessions.append(rig.recorded) }
        defer { watch.cancel() }
        await automation.tick()
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.outletIsOn && seen.sessions.count == 1 && seen.sessions[0].count == 1
                  && seen.sessions[0][0].endedAt == nil, "one signal, after the open session is written: \(seen.sessions)")
        rig.advance(11 * 60)
        rig.temperature = 19.2
        await automation.tick()
        try check(seen.sessions.count == 2 && seen.sessions[1].first?.endedAt == rig.now,
                  "another one, after the close is written: \(seen.sessions)")

        // The other writes: a switch-on by hand, the close before quitting, the close when the hub is forgotten.
        rig.advance(11 * 60)
        rig.temperature = 21
        rig.hub.outletIsOn = true
        for _ in 0..<2 {
            rig.advance(60)
            await automation.tick()
        }
        try check(seen.sessions.count == 3 && seen.sessions[2].last?.origin == .manual && seen.sessions[2].last?.endedAt == nil,
                  "after a manual switch-on is written: \(seen.sessions.last ?? [])")
        automation.forgetHub()
        try check(seen.sessions.count == 4 && seen.sessions[3].last?.endReason == .hubForgotten,
                  "after the close for a forgotten hub: \(seen.sessions.last ?? [])")

        let (rig2, automation2) = try await switchedOnRig()
        defer { rig2.cleanUp() }
        let seen2 = Seen()
        let watch2 = automation2.$sessionsRevision.dropFirst().sink { _ in seen2.sessions.append(rig2.recorded) }
        defer { watch2.cancel() }
        rig2.advance(30)
        automation2.switchOffBeforeStopping(.quit, limit: 2)
        try check(seen2.sessions.count == 1 && seen2.sessions[0].first?.endReason == .quit,
                  "after the close before quitting: \(seen2.sessions)")
    }

    /// The meter is the chosen outlet's: a session closed on the outlet chosen before gets no end counter, never the new
    /// outlet's, which would make up its consumption.
    @MainActor
    static func meterOfTheChosenOutlet() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        try check(rig.recorded.first?.start.energy == 12.5, "the start counter of the chosen outlet: \(rig.recorded)")
        rig.hub.meter = 340
        rig.outletID = "plug_2"
        for _ in 0..<3 {
            rig.advance(60)
            await automation.tick()
        }
        let session = rig.recorded.first
        try check(session?.endedAt != nil && session?.end?.energy == nil,
                  "closed on the old outlet without the new outlet's counter: \(rig.recorded)")
    }

    /// The close before quitting has no time for the meter: the first reading after the restart, with the heater off,
    /// gives the session its end counter.
    @MainActor
    static func quitSessionMeteredAfterRestart() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(5 * 60)
        rig.hub.meter = 12.6
        automation.switchOffBeforeStopping(.quit, limit: 2)
        try check(rig.recorded.first?.endReason == .quit && rig.recorded.first?.end?.energy == nil,
                  "closed for quit without a counter: \(rig.recorded)")

        // The outlet's late report reaches the hub while the app is closed.
        rig.hub.meter = 12.62
        rig.advance(3 * 60)
        let restarted = rig.make()
        await restarted.tick()
        try check(rig.recorded.first?.end?.energy == 12.62,
                  "end counter from the first reading after the restart: \(rig.recorded)")
    }

    /// After a switch-off the meter is read again every minute while the heater stays off: the outlet's late report
    /// raises the end counter. Ten minutes after the close the meter is left alone; the charts reload only on a change.
    @MainActor
    static func endCounterSettles() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(11 * 60)
        rig.temperature = 19.2
        rig.hub.meter = 12.65
        await automation.tick()
        let closed = rig.now
        try check(rig.recorded.first?.end?.energy == 12.65, "read at the switch-off: \(rig.recorded)")
        let revision = automation.sessionsRevision

        rig.hub.clearLog()
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.log.contains("device meter_1") && automation.sessionsRevision == revision,
                  "read again, the same counter: no reload: \(rig.hub.log)")
        rig.hub.meter = 12.67
        rig.advance(60)
        await automation.tick()
        try check(rig.recorded.first?.end?.energy == 12.67 && automation.sessionsRevision == revision + 1,
                  "the late report raises the end counter, and the charts reload: \(rig.recorded)")
        rig.hub.meter = 12.68
        rig.now = closed.addingTimeInterval(HeaterMeterFollowUp.settle)
        rig.readingAt = rig.now
        await automation.tick()
        try check(rig.recorded.first?.end?.energy == 12.68, "the last reading, ten minutes after the close: \(rig.recorded)")
        rig.hub.meter = 12.9
        rig.hub.clearLog()
        rig.advance(60)
        await automation.tick()
        try check(rig.recorded.first?.end?.energy == 12.68 && !rig.hub.log.contains("device meter_1"),
                  "then the meter is left alone: \(rig.hub.log)")
    }

    /// The switch-off before sleep takes no counter. The first step after the wake, hours later, reads it once, before
    /// the rule may switch the heater on again: the new session starts from the same counter.
    @MainActor
    static func sleepSessionMeteredAtWake() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(5 * 60)
        automation.switchOffBeforeStopping(.sleep, limit: 2)
        try check(rig.recorded.first?.endReason == .sleep && rig.recorded.first?.end?.energy == nil,
                  "no counter before sleep: \(rig.recorded)")
        rig.hub.meter = 12.61
        rig.hub.clearLog()
        rig.advance(8 * 3600)
        await automation.tick()
        let log = rig.hub.log
        try check(rig.recorded.first?.end?.energy == 12.61, "the counter read at the wake: \(rig.recorded)")
        guard let read = log.firstIndex(of: "device meter_1"), let on = log.firstIndex(of: "switch on") else {
            throw HeaterTestFailure(description: "a reading and a new switch-on expected: \(log)")
        }
        try check(read < on && rig.recorded.count == 2 && rig.recorded[1].start.energy == 12.61,
                  "read before the switch-on: \(log) \(rig.recorded)")
    }

    /// The heater switched on by hand while the counter settles: the counter now holds that consumption too, so the
    /// closed session keeps the end it had, also once the heater is off again.
    @MainActor
    static func followUpStopsWhenOnAgain() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(11 * 60)
        rig.temperature = 19.2
        rig.hub.meter = 12.65
        await automation.tick()
        rig.hub.outletIsOn = true
        rig.hub.meter = 12.8
        rig.advance(60)
        await automation.tick()
        rig.hub.outletIsOn = false
        for _ in 0..<3 {
            rig.advance(60)
            await automation.tick()
        }
        try check(rig.recorded.first?.end?.energy == 12.65 && rig.recorded.first?.endReason == .temperatureReached,
                  "the closed session keeps its end: \(rig.recorded)")
    }

    /// After a quit, a hub that does not answer only delays the reading; a restart more than a day after the close
    /// leaves the session without an end counter, since the heater may have run by hand meanwhile.
    @MainActor
    static func followUpWaitsAndExpires() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(5 * 60)
        automation.switchOffBeforeStopping(.quit, limit: 2)
        rig.temperature = 19.5
        rig.hub.meter = 12.61
        rig.hub.failDevice(.unreachable)
        rig.advance(30 * 60)
        let restarted = rig.make()
        await restarted.tick()
        try check(rig.recorded.first?.end?.energy == nil, "no answer, no counter: \(rig.recorded)")
        rig.hub.failDevice(nil)
        rig.advance(60)
        await restarted.tick()
        try check(rig.recorded.first?.end?.energy == 12.61, "read once the hub answers: \(rig.recorded)")

        let (late, lateAutomation) = try await switchedOnRig()
        defer { late.cleanUp() }
        late.advance(5 * 60)
        lateAutomation.switchOffBeforeStopping(.quit, limit: 2)
        late.temperature = 19.5
        late.hub.meter = 14
        late.hub.clearLog()
        late.advance(HeaterMeterFollowUp.expiry + 3600)
        let lateRestart = late.make()
        await lateRestart.tick()
        late.advance(60)
        await lateRestart.tick()
        try check(late.recorded.first?.end?.energy == nil && !late.hub.log.contains("device meter_1"),
                  "a day later the meter is not read for it: \(late.hub.log)")
    }

    /// At a restart the hub's device list may not be back yet, so the chosen outlet has no meter: the follow-up reads the
    /// meter it kept from the close, before the rule switches the heater on again in the same step.
    @MainActor
    static func restartBeforeDeviceList() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(5 * 60)
        automation.switchOffBeforeStopping(.quit, limit: 2)
        rig.hub.meter = 12.61
        rig.meterID = nil
        rig.hub.clearLog()
        rig.advance(22 * 3600)
        let restarted = rig.make()
        await restarted.tick()
        let log = rig.hub.log
        try check(rig.recorded.first?.end?.energy == 12.61, "the kept meter is read: \(log) \(rig.recorded)")
        guard let read = log.firstIndex(of: "device meter_1"), let on = log.firstIndex(of: "switch on") else {
            throw HeaterTestFailure(description: "a reading and a new switch-on expected: \(log)")
        }
        try check(read < on, "read before the switch-on: \(log)")
    }

    /// A meter that does not answer, or that the hub cannot reach and so reports an old counter, while the outlet answers
    /// off: nothing is taken, and the next step tries again.
    @MainActor
    static func followUpRetriesTheMeter() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(5 * 60)
        automation.switchOffBeforeStopping(.quit, limit: 2)
        rig.temperature = 19.5
        rig.hub.meter = 12.61
        rig.hub.failMeter(.unreachable)
        rig.advance(30 * 60)
        let restarted = rig.make()
        await restarted.tick()
        try check(rig.hub.log.contains("device plug_1") && rig.recorded.first?.end?.energy == nil,
                  "the outlet answers, the meter does not: \(rig.recorded)")
        rig.hub.failMeter(nil)
        rig.hub.setReachable(false, id: "meter_1")
        rig.advance(60)
        await restarted.tick()
        try check(rig.recorded.first?.end?.energy == nil, "an unreachable meter's counter is not taken: \(rig.recorded)")
        rig.hub.setReachable(true, id: "meter_1")
        rig.advance(60)
        await restarted.tick()
        try check(rig.recorded.first?.end?.energy == 12.61, "read once the meter answers: \(rig.recorded)")
    }

    /// A follow-up still waiting for its meter when the rule starts another session: the counter then holds the new
    /// session's draw, even once that is switched off by hand, so the earlier session is left without an end counter.
    @MainActor
    static func nextSessionNotTaken() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        let first = rig.now
        rig.advance(5 * 60)
        automation.switchOffBeforeStopping(.sleep, limit: 2)
        rig.hub.failMeter(.unreachable)
        rig.advance(8 * 3600)
        await automation.tick()
        try check(rig.hub.outletIsOn && automation.state.session != nil, "on again at the wake: \(rig.hub.log)")
        rig.hub.outletIsOn = false
        rig.hub.failMeter(nil)
        rig.hub.meter = 12.9
        rig.advance(60)
        await automation.tick()
        rig.advance(60)
        await automation.tick()
        let earlier = rig.recorded.first { $0.startedAt == first }
        try check(earlier?.endReason == .sleep && earlier?.end?.energy == nil,
                  "the earlier session does not take the next one's draw: \(rig.recorded)")
    }

    /// Turning the rule off gives up a counter still settling: the minute reads stop, so a switch-on by hand meanwhile
    /// would go unseen. Turned on again later, the closed session keeps the end it had.
    @MainActor
    static func disabledRuleGivesUpTheCounter() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(11 * 60)
        rig.hub.meter = 12.65
        automation.setRule(on: rig.sensor, false)
        await automation.tick()
        try check(rig.recorded.first?.endReason == .disabled && rig.recorded.first?.end?.energy == 12.65,
                  "closed with its switch-off counter: \(rig.recorded)")
        rig.advance(60)
        await automation.tick()
        // The heater on and off again by hand while the rule is off: the app does not see it.
        rig.hub.meter = 14.0
        rig.temperature = 19.5
        rig.advance(3 * 3600)
        automation.setRule(on: rig.sensor, true)
        for _ in 0..<2 {
            rig.advance(60)
            await automation.tick()
        }
        try check(rig.recorded.first?.end?.energy == 12.65,
                  "the counter from the time the rule was off is not taken: \(rig.recorded)")
    }

    /// A session closed while another outlet is chosen gets no follow-up, so it never takes that outlet's meter, even if
    /// the first outlet is chosen again before the rule has moved.
    @MainActor
    static func outletBackBeforeMove() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.outletID = "plug_2"
        rig.meterID = "meter_2"
        rig.advance(60)
        await automation.tick()
        try check(rig.recorded.first?.endedAt != nil && rig.recorded.first?.end?.energy == nil,
                  "closed on the old outlet without a counter: \(rig.recorded)")
        rig.outletID = "plug_1"
        rig.meterID = "meter_1"
        rig.temperature = 19.5
        for _ in 0..<2 {
            rig.advance(60)
            await automation.tick()
        }
        try check(rig.recorded.first?.end?.energy == nil, "never the other outlet's counter: \(rig.recorded)")
    }

    /// A meter the hub says is missing twice in a row, as for the outlet, ends the follow-up: it is not asked for again
    /// every minute for a day. A single such answer is not enough.
    @MainActor
    static func meterGoneFromHub() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(5 * 60)
        automation.switchOffBeforeStopping(.quit, limit: 2)
        rig.temperature = 19.5
        rig.hub.failMeter(.deviceNotFound)
        rig.advance(30 * 60)
        let restarted = rig.make()
        await restarted.tick()
        rig.hub.failMeter(nil)
        rig.hub.meter = 12.61
        rig.advance(60)
        await restarted.tick()
        try check(rig.recorded.first?.end?.energy == 12.61, "one missing answer, then read: \(rig.recorded)")

        let (gone, goneAutomation) = try await switchedOnRig()
        defer { gone.cleanUp() }
        gone.advance(5 * 60)
        goneAutomation.switchOffBeforeStopping(.quit, limit: 2)
        gone.temperature = 19.5
        gone.hub.failMeter(.deviceNotFound)
        gone.advance(30 * 60)
        let goneRestart = gone.make()
        for _ in 0..<2 {
            await goneRestart.tick()
            gone.advance(60)
        }
        gone.hub.failMeter(nil)
        gone.hub.clearLog()
        await goneRestart.tick()
        try check(!gone.hub.log.contains("device meter_1") && gone.recorded.first?.end?.energy == nil,
                  "missing twice in a row, not asked again: \(gone.hub.log)")
    }

    /// "Missing twice in a row" means with nothing in between: a reading that answers, or a new follow-up, starts the
    /// count again.
    @MainActor
    static func meterMissingInARow() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(11 * 60)
        rig.temperature = 19.2
        rig.hub.meter = 12.65
        await automation.tick()
        func minute(missing: Bool, meter: Double, outletOn: Bool = false) async {
            rig.hub.failMeter(missing ? .deviceNotFound : nil)
            rig.hub.meter = meter
            rig.hub.outletIsOn = outletOn
            rig.advance(60)
            await automation.tick()
        }
        // Missing, read, missing again: not twice in a row, so the meter is still read.
        await minute(missing: true, meter: 12.65)
        await minute(missing: false, meter: 12.66)
        await minute(missing: true, meter: 12.66)
        await minute(missing: false, meter: 12.67)
        try check(rig.recorded.first?.end?.energy == 12.67, "a reading in between starts the count again: \(rig.recorded)")

        // Missing once more, then switched on and off by hand: the manual session's follow-up starts its own count.
        await minute(missing: true, meter: 12.67)
        await minute(missing: false, meter: 12.70, outletOn: true)
        await minute(missing: false, meter: 12.70, outletOn: true)
        await minute(missing: false, meter: 12.80)
        await minute(missing: false, meter: 12.80)
        let manual = rig.recorded.last
        try check(rig.recorded.count == 2 && manual?.origin == .manual && manual?.end?.energy == 12.80,
                  "manual session closed with its counter: \(rig.recorded)")
        await minute(missing: true, meter: 12.81)
        await minute(missing: false, meter: 12.81)
        try check(rig.recorded.last?.end?.energy == 12.81, "one missing answer for the new follow-up: \(rig.recorded)")
    }

    /// Forgetting the hub gives up a counter still settling: until it is paired again nothing would see a switch-on by
    /// hand, so the closed session keeps the end it had.
    @MainActor
    static func forgottenHubGivesUpTheCounter() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(11 * 60)
        rig.temperature = 19.2
        rig.hub.meter = 12.65
        await automation.tick()
        automation.forgetHub()
        rig.hubAvailable = false
        rig.advance(60)
        await automation.tick()
        rig.hub.meter = 14.0
        rig.advance(3 * 3600)
        rig.hubAvailable = true
        for _ in 0..<2 {
            rig.advance(60)
            await automation.tick()
        }
        try check(rig.recorded.first?.end?.energy == 12.65,
                  "the counter from the time without a hub is not taken: \(rig.recorded)")
    }

    /// No outlet chosen any more while the counter settles: the minute reads stop, so the follow-up is given up, and
    /// choosing the outlet again later does not bring it back.
    @MainActor
    static func outletUnchosenGivesUpTheCounter() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(11 * 60)
        rig.temperature = 19.2
        rig.hub.meter = 12.65
        await automation.tick()
        rig.outletID = nil
        for _ in 0..<2 {
            rig.advance(60)
            await automation.tick()
        }
        rig.hub.meter = 14.0
        rig.advance(3 * 3600)
        rig.outletID = "plug_1"
        for _ in 0..<2 {
            rig.advance(60)
            await automation.tick()
        }
        try check(rig.recorded.first?.end?.energy == 12.65,
                  "the counter from the time without an outlet is not taken: \(rig.recorded)")
    }

    /// A switch-on cut short by sleep while the previous session's counter settles: it may have drawn for a moment, so
    /// the previous session keeps the end it had.
    @MainActor
    static func interruptedSwitchOnNotTaken() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(11 * 60)
        rig.temperature = 19.2
        rig.hub.meter = 12.65
        await automation.tick()
        // The meter stops answering, so the follow-up waits; the room cools and the rule switches on again.
        rig.hub.failMeter(.unreachable)
        rig.temperature = 17
        rig.hub.delaySwitch(seconds: 0.5)
        rig.advance(15 * 60)
        let pending = Task { await automation.tick() }
        try await Task.sleep(nanoseconds: 150_000_000)
        try check(rig.hub.log.contains("switch on"), "the switch-on is on its way: \(rig.hub.log)")
        automation.switchOffBeforeStopping(.sleep, limit: 2)
        await pending.value
        try check(automation.state.session == nil && automation.state.pendingOff == .sleep,
                  "cut short by sleep: \(automation.state)")
        rig.hub.delaySwitch(seconds: 0)
        rig.hub.failMeter(nil)
        rig.hub.meter = 12.66
        rig.temperature = 19.5
        rig.advance(8 * 3600)
        await automation.tick()
        try check(rig.recorded.first?.end?.energy == 12.65,
                  "the cut-short switch-on's draw is not taken: \(rig.recorded)")
    }

    /// Another outlet chosen right after a close: the step that finds the old outlet off still reads its meter, before
    /// the rule moves to the new one.
    @MainActor
    static func lateReportBeforeMove() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.advance(11 * 60)
        rig.temperature = 19.2
        rig.hub.meter = 12.65
        await automation.tick()
        rig.hub.meter = 12.67
        rig.outletID = "plug_2"
        rig.meterID = "meter_2"
        rig.advance(60)
        await automation.tick()
        try check(automation.outletID == "plug_2" && rig.recorded.first?.end?.energy == 12.67,
                  "the old outlet's late report, read before the move: \(rig.recorded)")
    }

    @MainActor
    static func hubProblems() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.hub.failDevice(.unauthorized)
        await automation.tick()
        try check(rig.hubFailures == [.unauthorized], "the connection hears about a token the hub refuses")
        try check(automation.problem == DirigeraError.unauthorized.errorDescription! + " Abbina di nuovo è in Impostazioni › DIRIGERA.",
                  "problem shown, with where to pair again: \(automation.problem ?? "-")")

        rig.hub.failDevice(.certificateMismatch)
        rig.advance(60)
        await automation.tick()
        try check(rig.hubFailures == [.unauthorized, .certificateMismatch], "and about another certificate")
        try check(automation.problem == DirigeraError.certificateMismatch.errorDescription! + " Abbina di nuovo è in Impostazioni › DIRIGERA.",
                  "the certificate problem says where too: \(automation.problem ?? "-")")

        rig.hub.failDevice(nil)
        rig.hubAvailable = false
        rig.advance(60)
        await automation.tick()
        try check(automation.problem?.contains("DIRIGERA") == true, "no hub: \(automation.problem ?? "-")")
        try check(rig.hub.log.filter { $0.hasPrefix("switch") }.isEmpty, "nothing switched without a hub")

        // An old reading never switches the heater on.
        rig.hubAvailable = true
        rig.advance(60)
        await automation.tick()
        rig.now = rig.now.addingTimeInterval(21 * 60)
        await automation.tick()
        rig.now = rig.now.addingTimeInterval(60)
        await automation.tick()
        try check(!rig.hub.outletIsOn, "no switch-on on a reading older than 20 minutes")

        // An outlet the hub cannot reach reports an old state: nothing is decided on it.
        rig.hub.setReachable(false)
        rig.advance(60)
        await automation.tick()
        rig.advance(60)
        await automation.tick()
        try check(!rig.hub.log.contains("switch on"), "no switch-on while the outlet is unreachable")
        try check(automation.problem?.contains("non risponde") == true, "said: \(automation.problem ?? "-")")
        try check(automation.outletIsOn == nil, "unknown, not the last state read")
        rig.hub.setReachable(true)
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.outletIsOn, "on once the outlet answers again: \(rig.hub.log)")
        // An outlet that cannot be read is unknown too.
        rig.hub.failDevice(.unexpectedResponse(500))
        rig.advance(60)
        await automation.tick()
        try check(automation.outletIsOn == nil, "unknown after a failed read")
    }

    /// Scenes leave the hub only once the heater is known to be off.
    @MainActor
    static func scenesStayWhileOn() async throws {
        // The rule turned off while the switch-off fails: the heater is still on, so are its scenes.
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.hub.failSwitch(.unexpectedResponse(500))
        automation.setRule(on: rig.sensor, false)
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.outletIsOn && automation.state.session != nil && rig.hub.scenesOnHub.count == 2,
                  "scenes kept while on: \(rig.hub.log)")
        rig.hub.failSwitch(nil)
        rig.advance(60)
        await automation.tick()
        try check(!rig.hub.outletIsOn && rig.hub.scenesOnHub.isEmpty, "off, then the scenes go: \(rig.hub.log)")

        // A new maximum while on: the running scene B stays next to the new one, and goes once the heater is off.
        let (rig2, automation2) = try await switchedOnRig()
        defer { rig2.cleanUp() }
        func durations() -> [Int] {
            rig2.hub.scenesOnHub.compactMap {
                if case .maxDuration(let seconds)? = $0.safety?.kind { return seconds }
                return nil
            }
        }
        automation2.setMaxOnMinutes(90)
        rig2.advance(60)
        await automation2.tick()
        try check(durations() == [3900, 5700], "both scenes B while on: \(durations())")
        rig2.temperature = 19.5
        rig2.advance(10 * 60)
        await automation2.tick()
        try check(!rig2.hub.outletIsOn && durations() == [5700], "the old one goes once off: \(durations())")

        // Switched on by hand, then the rule turned off: the scenes keep covering the heater until it is off.
        let (rig3, automation3) = try enabledRig()
        defer { rig3.cleanUp() }
        rig3.temperature = 21
        await automation3.tick()
        rig3.hub.outletIsOn = true
        for _ in 0..<2 {
            rig3.advance(60)
            await automation3.tick()
        }
        try check(automation3.state.manualSince != nil, "on by hand")
        automation3.setRule(on: rig3.sensor, false)
        rig3.advance(60)
        await automation3.tick()
        try check(rig3.hub.scenesOnHub.count == 2, "scenes kept for the manual on-period")
        rig3.hub.outletIsOn = false
        for _ in 0..<2 {
            rig3.advance(60)
            await automation3.tick()
        }
        try check(rig3.hub.scenesOnHub.isEmpty && rig3.recorded.first?.endReason == .manual, "off by hand, scenes gone")
    }

    /// The scenes are listed right before switching on: deleted in the IKEA app, they come back first.
    @MainActor
    static func scenesCheckedBeforeSwitchingOn() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        rig.hub.remove(scene: "s1")
        rig.hub.remove(scene: "s2")
        rig.advance(60)
        await automation.tick()
        try check(!rig.hub.outletIsOn && rig.hub.scenesOnHub.count == 2, "no switch-on, scenes back: \(rig.hub.log)")
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.outletIsOn, "on once they are there")
    }

    /// Sleep while the switch-on is on its way: the heater is switched off and no session starts.
    @MainActor
    static func stopDuringSwitchOn() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        rig.hub.delaySwitch(seconds: 0.5)
        rig.advance(60)
        let pending = Task { await automation.tick() }
        try await Task.sleep(nanoseconds: 150_000_000)
        try check(rig.hub.log.contains("switch on"), "the switch-on is on its way: \(rig.hub.log)")
        automation.switchOffBeforeStopping(.sleep, limit: 2)
        await pending.value
        try check(!rig.hub.outletIsOn && automation.state.session == nil && automation.state.expectedIsOn == false
                  && rig.recorded.isEmpty, "off, and no session: \(rig.hub.log)")
    }

    /// A switch-off before sleep answered too late for the Mac still counts as the rule's, not as a hand's.
    @MainActor
    static func lateSleepSwitchOff() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.hub.delaySwitch(seconds: 0.6)
        automation.switchOffBeforeStopping(.sleep, limit: 0.2)
        try check(automation.state.session != nil && automation.state.pendingOff == .sleep, "waiting for the hub")
        try await Task.sleep(nanoseconds: 900_000_000)
        rig.hub.delaySwitch(seconds: 0)
        rig.advance(20 * 60)
        await automation.tick()
        try check(rig.recorded.first?.endReason == .sleep && automation.state.pausedUntil == nil
                  && automation.state.session == nil, "closed for sleep, no pause: \(rig.recorded)")
    }

    /// An outlet no longer on the hub, or a hub forgotten, closes what runs without a command.
    @MainActor
    static func outletGone() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.hub.failDevice(.deviceNotFound)
        rig.advance(60)
        await automation.tick()
        try check(automation.state.session != nil, "one answer that the outlet is missing is not enough")
        rig.advance(60)
        await automation.tick()
        try check(automation.state.session == nil && rig.recorded.first?.endReason == .outletRemoved,
                  "closed at the second: \(rig.recorded)")
        try check(automation.problem == DirigeraError.deviceNotFound.errorDescription, "said: \(automation.problem ?? "-")")
        try check(automation.lastAction?.contains("spegnila a mano") == true, "and what to do: \(automation.lastAction ?? "-")")

        let (rig2, automation2) = try await switchedOnRig()
        defer { rig2.cleanUp() }
        rig2.hub.failDevice(.unreachable)
        rig2.advance(60)
        await automation2.tick()
        try check(automation2.problem != nil, "a problem before forgetting")
        automation2.forgetHub()
        try check(automation2.state.session == nil && rig2.recorded.first?.endReason == .hubForgotten && automation2.problem == nil,
                  "closed when forgetting")

        // The same for a switch-on by hand.
        for removed in [true, false] {
            let (rig4, automation4) = try enabledRig()
            defer { rig4.cleanUp() }
            rig4.temperature = 21
            await automation4.tick()
            rig4.hub.outletIsOn = true
            for _ in 0..<2 {
                rig4.advance(60)
                await automation4.tick()
            }
            if removed {
                rig4.hub.failDevice(.deviceNotFound)
                for _ in 0..<2 {
                    rig4.advance(60)
                    await automation4.tick()
                }
            } else {
                automation4.forgetHub()
            }
            try check(automation4.state.manualSince == nil && rig4.recorded.first?.origin == .manual
                      && rig4.recorded.first?.endReason == (removed ? .outletRemoved : .hubForgotten),
                      "manual on-period closed: \(rig4.recorded)")
        }

        // No outlet chosen any more during a session: the rule still switches off the one it switched on.
        let (rig3, automation3) = try await switchedOnRig()
        defer { rig3.cleanUp() }
        rig3.outletID = nil
        rig3.advance(60)
        await automation3.tick()
        try check(!rig3.hub.outletIsOn && rig3.recorded.first?.endReason == .disabled && rig3.recorded.first?.outletID == "plug_1",
                  "switched off: \(rig3.hub.log)")
    }

    /// After start(), the system's sleep and the app's quit switch the heater off.
    @MainActor
    static func stopNotifications() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        automation.start()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        try check(!rig.hub.outletIsOn && rig.recorded.first?.endReason == .sleep, "sleep: \(rig.recorded)")

        let (rig2, automation2) = try await switchedOnRig()
        defer { rig2.cleanUp() }
        automation2.start()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        try check(!rig2.hub.outletIsOn && rig2.recorded.first?.endReason == .quit, "quit: \(rig2.recorded)")
    }

    /// Sleep while the rule lists the scenes or reads the meter before switching on: nothing goes on.
    @MainActor
    static func stopBeforeTheCommand() async throws {
        for slowScenes in [true, false] {
            let (rig, automation) = try enabledRig()
            defer { rig.cleanUp() }
            await automation.tick()
            if slowScenes { rig.hub.delayScenes(seconds: 0.5) } else { rig.hub.delayMeter(seconds: 0.5) }
            rig.advance(60)
            let pending = Task { await automation.tick() }
            try await Task.sleep(nanoseconds: 150_000_000)
            automation.switchOffBeforeStopping(.sleep, limit: 2)
            await pending.value
            try check(!rig.hub.log.contains("switch on") && !rig.hub.outletIsOn && automation.state.session == nil
                      && rig.recorded.isEmpty, "slow \(slowScenes ? "scenes" : "meter"): nothing on: \(rig.hub.log)")
        }
    }

    /// A switch-on that lands after the stop's switch-off, or a stop whose switch-off fails: the heater ends up off.
    @MainActor
    static func switchOnAfterTheStop() async throws {
        // The hub applies the stop's switch-off first, then the switch-on: Termometri switches off again.
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        rig.hub.delaySwitch(seconds: 0.5, isOn: true)
        rig.hub.delaySwitch(seconds: 0.05, isOn: false)
        rig.advance(60)
        let pending = Task { await automation.tick() }
        try await Task.sleep(nanoseconds: 150_000_000)
        automation.switchOffBeforeStopping(.sleep, limit: 2)
        await pending.value
        try check(!rig.hub.outletIsOn && rig.recorded.isEmpty && rig.hub.log.last == "landed off", "off at the end: \(rig.hub.log)")
        try check(automation.state.lastSwitchAt == rig.now, "the stop switched it off now")

        // The stop's switch-off fails: on wake the heater found on is switched off, not adopted as a switch-on by hand.
        let (rig2, automation2) = try enabledRig()
        defer { rig2.cleanUp() }
        await automation2.tick()
        rig2.hub.delaySwitch(seconds: 0.3, isOn: true)
        rig2.hub.failSwitch(.unexpectedResponse(503), isOn: false)
        rig2.advance(60)
        let pending2 = Task { await automation2.tick() }
        try await Task.sleep(nanoseconds: 100_000_000)
        automation2.switchOffBeforeStopping(.sleep, limit: 2)
        await pending2.value
        try check(rig2.hub.outletIsOn && automation2.state.pendingOff == .sleep, "still on, switch-off pending")
        rig2.hub.failSwitch(nil)
        rig2.advance(30 * 60)
        await automation2.tick()
        try check(!rig2.hub.outletIsOn && automation2.state.manualSince == nil && automation2.state.pausedUntil == nil
                  && rig2.recorded.isEmpty, "switched off on wake: \(rig2.hub.log)")

        // The stop's switch-off does not answer in time; the switch-on lands; Termometri switches off again.
        let (rig3, automation3) = try enabledRig()
        defer { rig3.cleanUp() }
        await automation3.tick()
        rig3.hub.delaySwitch(seconds: 0.4)
        rig3.advance(60)
        let pending3 = Task { await automation3.tick() }
        try await Task.sleep(nanoseconds: 100_000_000)
        automation3.switchOffBeforeStopping(.sleep, limit: 0.05)
        await pending3.value
        try await Task.sleep(nanoseconds: 600_000_000)
        try check(!rig3.hub.outletIsOn && automation3.state.session == nil && rig3.recorded.isEmpty, "off, no session: \(rig3.hub.log)")
    }

    /// A new outlet is followed only once the old one is seen off; until then its scenes stay.
    @MainActor
    static func outletChangeWaitsForOff() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.temperature = 21
        rig.hub.outletIsOn = true
        await automation.tick()
        try check(rig.hub.scenesOnHub.count == 2 && automation.state.expectedIsOn == true, "on from the first reading")
        rig.outletID = "plug_2"
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.scenesOnHub.allSatisfy { $0.safety?.outletID == "plug_1" } && rig.hub.scenesOnHub.count == 2,
                  "the old outlet keeps its scenes while on: \(rig.hub.scenesOnHub.map(\.name))")
        rig.hub.outletIsOn = false
        rig.advance(60)
        await automation.tick()
        rig.advance(60)
        await automation.tick()
        let outlets = Set(rig.hub.scenesOnHub.compactMap { $0.safety?.outletID })
        try check(outlets == ["plug_2"] && rig.hub.scenesOnHub.count == 2, "moved once the old one is off: \(rig.hub.log)")
        try check(automation.state.pausedUntil == nil && rig.recorded.isEmpty, "no change by hand on either outlet")

        // Nessuna: the old outlet's scenes go once it is off.
        rig.outletID = nil
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.scenesOnHub.isEmpty, "no outlet chosen, scenes gone: \(rig.hub.scenesOnHub.map(\.name))")
    }

    /// An outlet in an unknown state keeps the scenes: unreachable, or not readable.
    @MainActor
    static func unknownOutletKeepsScenes() async throws {
        for unreachable in [true, false] {
            let rig = try Rig()
            defer { rig.cleanUp() }
            rig.hub.add(DirigeraScene(id: "old", name: "Termometri: spegne alle 20:00", safety: .dailyOff(outletID: "plug_1", minute: 1200)))
            if unreachable { rig.hub.setReachable(false) } else { rig.hub.failDevice(.unexpectedResponse(500)) }
            let automation = rig.make()
            await automation.tick()
            try check(rig.hub.scenesOnHub.map(\.id) == ["old"], "scene kept, outlet \(unreachable ? "unreachable" : "unreadable")")
        }
        // Read off once, then unreadable when the scenes would go: they stay.
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        rig.hub.failDevice(.unexpectedResponse(500))
        automation.setRule(on: rig.sensor, false)
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.scenesOnHub.count == 2, "a reading that failed is not an outlet off")
    }

    /// A session saved without the outlet it ran on (an older version), or with a follow-up it cannot read, still ends.
    @MainActor
    static func olderSavedState() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        _ = automation
        guard let data = rig.defaults.data(forKey: HeaterAutomation.stateKey),
              var saved = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HeaterTestFailure(description: "no saved state")
        }
        saved["outletID"] = nil
        saved["outlets"] = nil
        saved["meterFollowUp"] = "not a follow-up"
        rig.defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: HeaterAutomation.stateKey)
        let restarted = rig.make()
        try check(restarted.state.session != nil, "session restored")
        rig.temperature = 19.5
        rig.advance(15 * 60)
        await restarted.tick()
        try check(!rig.hub.outletIsOn && rig.recorded.first?.endReason == .temperatureReached, "ended: \(rig.hub.log)")
    }

    /// A scene under Termometri's name that it no longer recognizes: no copies, a visible problem, nothing on.
    @MainActor
    static func unrecognizedScene() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.hub.add(DirigeraScene(id: "changed", name: "Termometri: spegne dopo 65 min", safety: nil))
        for _ in 0..<3 {
            await automation.tick()
            rig.advance(60)
        }
        try check(rig.hub.log.filter { $0.hasPrefix("create maxDuration") }.isEmpty, "no copy of scene B: \(rig.hub.log)")
        try check(!rig.hub.outletIsOn && automation.problem?.contains("non riconosce") == true, "said: \(automation.problem ?? "-")")
        // With nothing to switch on, the scenes are still listed every minute, and the problem stays said.
        rig.temperature = 21
        rig.hub.clearLog()
        await automation.tick()
        try check(rig.hub.log.contains("scenes") && automation.problem?.contains("non riconosce") == true,
                  "checked again: \(rig.hub.log) \(automation.problem ?? "-")")
        rig.temperature = 17
        rig.advance(60)
        rig.hub.remove(scene: "changed")
        for _ in 0..<2 {
            await automation.tick()
            rig.advance(60)
        }
        try check(rig.hub.outletIsOn, "on once it is gone and recreated")
    }

    /// State left clean by every path.
    @MainActor
    static func hygiene() async throws {
        // A failed switch-on leaves nothing on its way: a stop afterwards sends nothing.
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        rig.hub.failSwitch(.unreachable)
        rig.advance(60)
        await automation.tick()
        rig.hub.clearLog()
        automation.switchOffBeforeStopping(.sleep)
        try check(rig.hub.log.isEmpty, "nothing to switch off: \(rig.hub.log)")
        // Switch-on, then on the same minute a second step: no switch-on right after the scenes were written.
        let (rig2, automation2) = try enabledRig()
        defer { rig2.cleanUp() }
        await automation2.tick()
        await automation2.tick()
        try check(!rig2.hub.outletIsOn, "not right after the scene writes")
        // A timed-out stop, then one that succeeds: nothing pending afterwards, a later change by hand is by hand.
        let (rig3, automation3) = try await switchedOnRig()
        defer { rig3.cleanUp() }
        rig3.hub.delaySwitch(seconds: 0.3, isOn: false)
        automation3.switchOffBeforeStopping(.sleep, limit: 0.05)
        rig3.hub.delaySwitch(seconds: 0, isOn: false)
        try await Task.sleep(nanoseconds: 400_000_000)
        automation3.switchOffBeforeStopping(.sleep, limit: 2)
        try check(automation3.state.pendingOff == nil && automation3.state.session == nil, "settled: \(automation3.state)")
        // The outlet gone for the reading and for the switch-off of the same minute: one answer, not two in a row.
        let (rig4, automation4) = try await switchedOnRig()
        defer { rig4.cleanUp() }
        rig4.hub.failSwitch(.deviceNotFound, isOn: false)
        rig4.hub.failDevice(.deviceNotFound)
        rig4.present = false
        rig4.advance(60)
        await automation4.tick()
        try check(automation4.state.session != nil && rig4.recorded.first?.endedAt == nil,
                  "one minute is one answer: \(rig4.recorded)")
        rig4.advance(60)
        await automation4.tick()
        try check(automation4.state.session == nil && rig4.recorded.first?.endReason == .outletRemoved,
                  "closed at the second reading: \(rig4.recorded)")
        // Scene errors are retried at the next minute, deletions included.
        let rig5 = try Rig()
        defer { rig5.cleanUp() }
        rig5.hub.add(DirigeraScene(id: "old", name: "Termometri: spegne alle 20:00", safety: .dailyOff(outletID: "plug_1", minute: 1200)))
        rig5.hub.failDelete(.unreachable)
        let automation5 = rig5.make()
        await automation5.tick()
        rig5.hub.failDelete(nil)
        rig5.advance(60)
        await automation5.tick()
        try check(rig5.hub.scenesOnHub.isEmpty, "deleted at the next minute")
        // With the rule off and a manual on-period, no hub: the problem is said.
        let (rig6, automation6) = try enabledRig()
        defer { rig6.cleanUp() }
        rig6.temperature = 21
        await automation6.tick()
        rig6.hub.outletIsOn = true
        for _ in 0..<2 {
            rig6.advance(60)
            await automation6.tick()
        }
        automation6.setRule(on: rig6.sensor, false)
        rig6.hubAvailable = false
        rig6.advance(60)
        await automation6.tick()
        try check(automation6.problem?.contains("DIRIGERA non disponibile") == true, "said: \(automation6.problem ?? "-")")
    }

    /// The scenes are listed again every ten minutes: one deleted in the IKEA app comes back.
    @MainActor
    static func scenesComeBack() async throws {
        let (rig, automation) = try await switchedOnRig()
        defer { rig.cleanUp() }
        rig.hub.clearLog()
        rig.advance(60)
        await automation.tick()
        try check(!rig.hub.log.contains("scenes"), "no new list within ten minutes: \(rig.hub.log)")
        rig.hub.remove(scene: "s1")
        rig.advance(8 * 60)
        await automation.tick()
        try check(rig.hub.scenesOnHub.compactMap(\.safety).contains(.maxDuration(outletID: "plug_1", seconds: 3900)),
                  "scene B is back: \(rig.hub.scenesOnHub)")
    }

    /// With the rule off, the first minute removes Termometri's scenes left on the hub, once the outlet is seen off;
    /// then the hub is left alone.
    @MainActor
    static func cleansUpWhenDisabled() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.hub.add(DirigeraScene(id: "old", name: "Termometri: spegne alle 20:00", safety: .dailyOff(outletID: "plug_1", minute: 1200)))
        rig.hub.add(DirigeraScene(id: "u1", name: "Buonanotte", safety: nil))
        // Named like Termometri's and shaped like a safety scene, but for a device Termometri never followed.
        rig.hub.add(DirigeraScene(id: "lamp", name: "Termometri: lampada", safety: .dailyOff(outletID: "lamp_9", minute: 1200)))
        let automation = rig.make()
        await automation.tick()
        try check(rig.hub.scenesOnHub.map(\.id) == ["u1", "lamp"], "leftover removed, user's kept: \(rig.hub.scenesOnHub.map(\.id))")
        // The outlet is read, to know it is off before its scenes go, but never switched.
        try check(rig.hub.log.contains("device plug_1") && !rig.hub.log.contains { $0.hasPrefix("switch") },
                  "the outlet is not switched with the rule off: \(rig.hub.log)")
        rig.hub.clearLog()
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.log.isEmpty, "then nothing: \(rig.hub.log)")

        // An outlet found on, by whoever, keeps the scenes until it is off.
        let rig2 = try Rig()
        defer { rig2.cleanUp() }
        rig2.hub.add(DirigeraScene(id: "old", name: "Termometri: spegne alle 20:00", safety: .dailyOff(outletID: "plug_1", minute: 1200)))
        rig2.hub.outletIsOn = true
        let automation2 = rig2.make()
        await automation2.tick()
        try check(rig2.hub.scenesOnHub.map(\.id) == ["old"], "kept while the outlet is on")
        rig2.hub.outletIsOn = false
        rig2.advance(60)
        await automation2.tick()
        try check(rig2.hub.scenesOnHub.isEmpty, "removed once off")

        // Turned off and on again: what happened in between is not taken for a change by hand.
        let (rig3, automation3) = try enabledRig()
        defer { rig3.cleanUp() }
        rig3.temperature = 21
        await automation3.tick()
        automation3.setRule(on: rig3.sensor, false)
        rig3.advance(60)
        await automation3.tick()
        rig3.hub.outletIsOn = true
        rig3.advance(3600)
        automation3.setRule(on: rig3.sensor, true)
        for _ in 0..<2 {
            rig3.advance(60)
            await automation3.tick()
        }
        try check(automation3.state.pausedUntil == nil && rig3.recorded.isEmpty && automation3.state.expectedIsOn == true,
                  "a fresh start, no pause: \(automation3.state)")
    }

    /// State saved when only the followed outlet was kept: its scenes are Termometri's, so no copies, it switches on,
    /// and disabling the rule deletes them.
    @MainActor
    static func outletOnlySavedState() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.temperature = 21
        await automation.tick()
        guard let data = rig.defaults.data(forKey: HeaterAutomation.stateKey),
              var saved = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HeaterTestFailure(description: "no saved state")
        }
        try check(saved["outletID"] as? String == "plug_1", "the outlet is saved")
        saved["outlets"] = nil
        rig.defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: HeaterAutomation.stateKey)
        let restarted = rig.make()
        rig.temperature = 17
        rig.hub.clearLog()
        for _ in 0..<3 {
            rig.advance(60)
            await restarted.tick()
        }
        try check(!rig.hub.log.contains { $0.hasPrefix("create") } && rig.hub.scenesOnHub.count == 2, "no copies: \(rig.hub.log)")
        try check(rig.hub.outletIsOn && restarted.state.session != nil, "on: \(rig.hub.log)")
        restarted.setRule(on: rig.sensor, false)
        rig.advance(60)
        await restarted.tick()
        try check(!rig.hub.outletIsOn && rig.hub.scenesOnHub.isEmpty, "off and deleted: \(rig.hub.log)")
    }

    /// Changing outlet: the rule moves only once nothing runs on the old one and it is seen off, and the old outlet's
    /// session, observations and scenes stay its own until then, across a restart too.
    @MainActor
    static func outletMoves() async throws {
        // The old outlet unknown, then on by hand: no move, its scenes stay.
        for unreachable in [true, false] {
            let (rig, automation) = try enabledRig()
            defer { rig.cleanUp() }
            rig.temperature = 21
            await automation.tick()
            rig.outletID = "plug_2"
            if unreachable { rig.hub.setReachable(false) } else { rig.hub.failDevice(.unexpectedResponse(500)) }
            rig.advance(60)
            await automation.tick()
            rig.hub.setReachable(true)
            rig.hub.failDevice(nil)
            rig.hub.set("plug_1", on: true)
            rig.advance(60)
            await automation.tick()
            let outlets = Set(rig.hub.scenesOnHub.compactMap { $0.safety?.outletID })
            try check(outlets.contains("plug_1") && automation.outletID == "plug_1",
                      "\(unreachable ? "unreachable" : "unreadable"): plug_1 keeps the rule and its scenes: \(rig.hub.log)")
        }
        // The old outlet seen off: in the same minute the new outlet is read, its scenes made, the old ones deleted.
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.temperature = 21
        await automation.tick()
        rig.outletID = "plug_2"
        rig.advance(60)
        await automation.tick()
        let outlets = Set(rig.hub.scenesOnHub.compactMap { $0.safety?.outletID })
        try check(outlets == ["plug_2"] && rig.hub.scenesOnHub.count == 2 && automation.problem == nil
                  && rig.hub.log.contains("device plug_2"), "moved in one minute: \(rig.hub.log) \(automation.problem ?? "-")")
        // Old scenes the hub would not delete stay Termometri's after a restart, and go.
        let (rig2, automation2) = try enabledRig()
        defer { rig2.cleanUp() }
        rig2.temperature = 21
        await automation2.tick()
        rig2.outletID = "plug_2"
        rig2.hub.failDelete(.unreachable)
        rig2.advance(60)
        await automation2.tick()
        let restarted2 = rig2.make()
        rig2.hub.failDelete(nil)
        rig2.advance(60)
        await restarted2.tick()
        let outlets2 = Set(rig2.hub.scenesOnHub.compactMap { $0.safety?.outletID })
        try check(outlets2 == ["plug_2"] && rig2.hub.scenesOnHub.count == 2, "old scenes deleted after the restart: \(rig2.hub.log)")
        // A session on plug_1 and plug_2 chosen: switched off on plug_1, after a restart too, and recorded there.
        let (rig3, automation3) = try await switchedOnRig()
        defer { rig3.cleanUp() }
        _ = automation3
        rig3.outletID = "plug_2"
        let restarted3 = rig3.make()
        rig3.advance(60)
        await restarted3.tick()
        try check(!rig3.hub.isOn("plug_1") && rig3.recorded.first?.outletID == "plug_1" && rig3.recorded.first?.endedAt != nil,
                  "plug_1 switched off after the restart: \(rig3.hub.log) \(rig3.recorded)")
        // The same, switched off by hand: the session is plug_1's to close.
        let (rig4, automation4) = try await switchedOnRig()
        defer { rig4.cleanUp() }
        rig4.outletID = "plug_2"
        rig4.hub.outletIsOn = false
        for _ in 0..<3 {
            rig4.advance(60)
            await automation4.tick()
        }
        try check(automation4.state.session == nil && rig4.recorded.first?.outletID == "plug_1"
                  && rig4.recorded.first?.endReason == .disabled, "plug_1's session closed: \(rig4.recorded)")
        // The outlet changed with the rule off, then the rule enabled: the new outlet is switched on.
        let rig5 = try Rig()
        defer { rig5.cleanUp() }
        let automation5 = rig5.make()
        await automation5.tick()
        rig5.outletID = "plug_2"
        automation5.setRule(on: rig5.sensor, true)
        for _ in 0..<3 {
            rig5.advance(60)
            await automation5.tick()
        }
        try check(rig5.hub.isOn("plug_2") && !rig5.hub.isOn("plug_1"), "on on the new outlet: \(rig5.hub.log)")
        // Two answers that the outlet is missing, with a good reading in between, are not two in a row.
        for between in ["read", "timeout", "unreachable"] {
            let (rig6, automation6) = try await switchedOnRig()
            defer { rig6.cleanUp() }
            for step in ["missing", between, "missing"] {
                rig6.hub.failDevice(step == "missing" ? .deviceNotFound : step == "timeout" ? .unreachable : nil)
                rig6.hub.setReachable(step != "unreachable")
                rig6.advance(60)
                await automation6.tick()
            }
            try check(automation6.state.session != nil, "\(between) in between: not two in a row: \(rig6.recorded)")
        }
        // Disabled and moved in one go, the old outlet not answering, then chosen again and enabled with the heater on:
        // a fresh reading, not a sighting by hand.
        let (rig7, automation7) = try enabledRig()
        defer { rig7.cleanUp() }
        rig7.temperature = 21
        await automation7.tick()
        automation7.setRule(on: rig7.sensor, false)
        rig7.outletID = "plug_2"
        rig7.hub.setReachable(false)
        rig7.advance(60)
        await automation7.tick()
        rig7.hub.setReachable(true)
        rig7.hub.outletIsOn = true
        rig7.outletID = "plug_1"
        automation7.setRule(on: rig7.sensor, true)
        rig7.advance(60)
        await automation7.tick()
        try check(automation7.state.mismatchAt == nil && automation7.state.expectedIsOn == true,
                  "a fresh reading after moving back: \(automation7.state)")
    }

    /// The old outlet not answering when another is chosen: the rule stays on it and says which outlet is meant; it
    /// moves once the hub answers twice in a row that the old one is gone.
    @MainActor
    static func oldOutletNotAnswering() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        try check(!automation.followsAnother(than: "plug_1"), "no outlet followed yet: no caption")
        await automation.tick()
        rig.hub.setReachable(false)
        rig.outletID = "plug_2"
        for _ in 0..<3 {
            rig.advance(60)
            await automation.tick()
        }
        try check(automation.outletID == "plug_1" && !rig.hub.log.contains("device plug_2"), "stays on plug_1: \(rig.hub.log)")
        try check(automation.problem?.contains("scelta prima") == true, "the old outlet is meant: \(automation.problem ?? "-")")
        // The panel: a caption for the old outlet, and the rule's reading never shown as the chosen outlet's.
        try check(automation.followsAnother(than: "plug_2") && !automation.followsAnother(than: "plug_1"), "follows plug_1")
        try check(automation.reading(of: "plug_2", newerThan: nil) == nil && automation.reading(of: "plug_1", newerThan: nil) == rig.now
                  && automation.reading(of: "plug_1", newerThan: rig.now) == nil, "the reading is plug_1's, made now")
        rig.hub.failDevice(.deviceNotFound)
        rig.advance(60)
        await automation.tick()
        try check(automation.outletID == "plug_1" && automation.problem?.contains("scelta prima") == true,
                  "one answer: still plug_1, the old outlet meant: \(automation.problem ?? "-")")
        rig.advance(60)
        await automation.tick()
        try check(automation.outletID == "plug_2", "moved at the second answer: \(rig.hub.log)")
        rig.hub.failDevice(nil)
        for _ in 0..<2 {
            rig.advance(60)
            await automation.tick()
        }
        try check(rig.hub.isOn("plug_2") && automation.state.session != nil, "the new outlet switched on: \(rig.hub.log)")
        try check(!automation.followsAnother(than: "plug_2") && automation.reading(of: "plug_2", newerThan: nil) == rig.now,
                  "the panel shows plug_2's reading")
        // Nessuna chosen with the outlet not answering: the text does not speak of a new outlet.
        rig.hub.setReachable(false, id: "plug_2")
        rig.outletID = nil
        rig.advance(60)
        await automation.tick()
        try check(automation.problem?.contains("la lascia") == true && automation.problem?.contains("nuova") == false,
                  "Nessuna: \(automation.problem ?? "-")")
    }

    /// A switch-off before a stop, still to confirm: the next reading that finds the heater off settles it even when
    /// the switch-on then stops; it keeps the outlet watched with the rule off; the hub's late answer is not a hand.
    @MainActor
    static func pendingOffIsFollowed() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        rig.hub.delayScenes(seconds: 0.5)
        rig.advance(60)
        let pending = Task { await automation.tick() }
        try await Task.sleep(nanoseconds: 150_000_000)
        automation.switchOffBeforeStopping(.sleep, limit: 2)
        await pending.value
        rig.hub.delayScenes(seconds: 0)
        try check(automation.state.pendingOff == .sleep, "a switch-off to confirm: \(automation.state)")
        rig.hub.remove(scene: "s1")
        rig.advance(11 * 60)
        await automation.tick()
        try check(automation.state.pendingOff == nil && !rig.hub.outletIsOn, "settled by the reading: \(automation.state)")
        rig.hub.outletIsOn = true
        for _ in 0..<2 {
            rig.advance(60)
            await automation.tick()
        }
        try check(rig.hub.outletIsOn && automation.state.manualSince != nil, "on by hand, left on: \(rig.hub.log)")

        // The stop's switch-off fails, the switch-on lands, the rule is disabled: the heater is still switched off.
        let (rig2, automation2) = try enabledRig()
        defer { rig2.cleanUp() }
        await automation2.tick()
        rig2.hub.delaySwitch(seconds: 0.3, isOn: true)
        rig2.hub.failSwitch(.unexpectedResponse(503), isOn: false)
        rig2.advance(60)
        let pending2 = Task { await automation2.tick() }
        try await Task.sleep(nanoseconds: 100_000_000)
        automation2.switchOffBeforeStopping(.sleep, limit: 2)
        await pending2.value
        try check(rig2.hub.outletIsOn && automation2.state.pendingOff == .sleep, "still on, switch-off pending")
        automation2.setRule(on: rig2.sensor, false)
        rig2.hub.failSwitch(nil)
        rig2.advance(60)
        await automation2.tick()
        try check(!rig2.hub.outletIsOn && automation2.state.pendingOff == nil, "off with the rule off: \(rig2.hub.log)")

        // A stop that succeeded, the hub still reporting on within the grace: not a change by hand.
        let (rig3, automation3) = try await switchedOnRig()
        defer { rig3.cleanUp() }
        rig3.advance(4 * 60)
        automation3.switchOffBeforeStopping(.sleep, limit: 2)
        rig3.hub.outletIsOn = true
        for seconds in [5.0, 10.0] {
            rig3.advance(seconds)
            await automation3.tick()
        }
        try check(automation3.state.pausedUntil == nil && automation3.state.manualSince == nil,
                  "a late report is not by hand: \(automation3.state)")
    }

    /// Forgetting the hub while a switch-on is on its way: it stops, or is undone, and nothing stays open.
    @MainActor
    static func forgetDuringSwitchOn() async throws {
        for slowScenes in [true, false] {
            let (rig, automation) = try enabledRig()
            defer { rig.cleanUp() }
            await automation.tick()
            if slowScenes { rig.hub.delayScenes(seconds: 0.4) } else { rig.hub.delaySwitch(seconds: 0.4, isOn: true) }
            rig.advance(60)
            rig.hub.clearLog()
            let pending = Task { await automation.tick() }
            try await Task.sleep(nanoseconds: 150_000_000)
            let inFlight = slowScenes ? rig.hub.log.last == "scenes" : rig.hub.log.last == "switch on"
            try check(inFlight, "slow \(slowScenes ? "scenes" : "switch-on"): on its way at the forget: \(rig.hub.log)")
            rig.hubAvailable = false
            automation.forgetHub()
            await pending.value
            try check(!rig.hub.outletIsOn && automation.state.session == nil && rig.recorded.isEmpty,
                      "slow \(slowScenes ? "scenes" : "switch-on"): nothing left on: \(rig.hub.log)")
            let log = rig.hub.log
            try check(slowScenes ? !log.contains("switch on")
                      : (log.firstIndex(of: "landed on") ?? .max) < (log.firstIndex(of: "landed off") ?? -1),
                      "slow \(slowScenes ? "scenes: never sent" : "switch-on: undone"): \(log)")
        }
    }

    /// The scene list is read only when it can show Termometri's last change: never within the settle time of a write.
    @MainActor
    static func sceneListSettles() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        automation.setMaxOnMinutes(70)
        rig.hub.clearLog()
        await automation.tick()
        try check(!rig.hub.log.contains("scenes"), "no list right after the writes: \(rig.hub.log)")
        rig.advance(60)
        await automation.tick()
        try check(!rig.hub.outletIsOn && rig.hub.scenesOnHub.contains { $0.safety == .maxDuration(outletID: "plug_1", seconds: 4500) },
                  "the new scene B written, not on yet: \(rig.hub.log)")
        rig.advance(20)
        rig.hub.clearLog()
        await automation.tick()
        try check(!rig.hub.outletIsOn && !rig.hub.log.contains("scenes"), "still settling: \(rig.hub.log)")
        rig.advance(40)
        await automation.tick()
        try check(rig.hub.outletIsOn, "on once the list can be trusted: \(rig.hub.log)")
        // The switch-on: not 29 s after the writes, at 30 s.
        let (rig2, automation2) = try enabledRig()
        defer { rig2.cleanUp() }
        await automation2.tick()
        rig2.advance(29)
        await automation2.tick()
        try check(!rig2.hub.outletIsOn, "not on at 29 s: \(rig2.hub.log)")
        rig2.advance(1)
        await automation2.tick()
        try check(rig2.hub.outletIsOn, "on at 30 s: \(rig2.hub.log)")
        // The check itself: no list 10 s after the writes, a list at 30 s.
        for (seconds, lists) in [(10.0, false), (30.0, true)] {
            let (rig3, automation3) = try enabledRig()
            defer { rig3.cleanUp() }
            rig3.temperature = 21
            await automation3.tick()
            rig3.advance(seconds)
            automation3.setMaxOnMinutes(70)
            rig3.hub.clearLog()
            await automation3.tick()
            try check(rig3.hub.log.contains("scenes") == lists, "\(Int(seconds)) s after the writes: \(rig3.hub.log)")
        }
    }

    /// Scenes stay while something runs on the outlet and leave once it is known off and nothing runs.
    @MainActor
    static func scenesWhileOpen() async throws {
        // Disabled with the heater off, never switched on: the scenes leave the hub.
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.temperature = 21
        await automation.tick()
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.scenesOnHub.count == 2, "scenes made: \(rig.hub.log)")
        automation.setRule(on: rig.sensor, false)
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.scenesOnHub.isEmpty, "disabled while off: scenes deleted: \(rig.hub.log)")
        try check(automation.reading(of: "plug_1", newerThan: nil) == nil, "no rule reading shown once it stops reading")
        // A session, the maximum changed, one reading that finds the outlet off: the old scene B stays.
        let (rig2, automation2) = try await switchedOnRig()
        defer { rig2.cleanUp() }
        rig2.advance(4 * 60)
        automation2.setMaxOnMinutes(70)
        rig2.hub.outletIsOn = false
        await automation2.tick()
        try check(automation2.state.session != nil, "session still open: \(automation2.state)")
        try check(rig2.hub.scenesOnHub.contains { $0.safety == .maxDuration(outletID: "plug_1", seconds: 3900) },
                  "old scene B kept while the session is open: \(rig2.hub.log)")
    }

    /// A switch-on that starts from a reading settling something (a switch-off to confirm, one disagreeing reading):
    /// it goes out when the scenes are there, and what the reading settled holds when it stops.
    @MainActor
    static func settledSwitchOn() async throws {
        // A switch-off still to confirm, then the outlet read off with the scenes in place: on in that minute, not undone.
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        await automation.tick()
        rig.hub.delayScenes(seconds: 0.5)
        rig.advance(60)
        let pending = Task { await automation.tick() }
        try await Task.sleep(nanoseconds: 150_000_000)
        automation.switchOffBeforeStopping(.sleep, limit: 2)
        await pending.value
        rig.hub.delayScenes(seconds: 0)
        try check(automation.state.pendingOff == .sleep, "a switch-off to confirm: \(automation.state)")
        rig.advance(11 * 60)
        rig.hub.clearLog()
        await automation.tick()
        try check(rig.hub.outletIsOn && !rig.hub.log.contains("switch off") && automation.state.session != nil,
                  "on at once, never undone: \(rig.hub.log)")
        // A switch-on by hand seen once, the outlet off again, a switch-on stopped by a missing scene: the next reading
        // that finds it on is a first sighting, not a confirmed change by hand.
        let (rig2, automation2) = try enabledRig()
        defer { rig2.cleanUp() }
        rig2.temperature = 21
        await automation2.tick()
        rig2.hub.outletIsOn = true
        rig2.advance(60)
        await automation2.tick()
        try check(automation2.state.mismatchAt != nil, "one sighting: \(automation2.state)")
        rig2.hub.outletIsOn = false
        rig2.hub.remove(scene: "s1")
        rig2.temperature = 17
        rig2.advance(60)
        await automation2.tick()
        try check(!rig2.hub.outletIsOn, "stopped by the missing scene: \(rig2.hub.log)")
        rig2.hub.outletIsOn = true
        rig2.advance(60)
        await automation2.tick()
        try check(automation2.state.manualSince == nil && automation2.state.pausedUntil == nil,
                  "one reading is not two: \(automation2.state)")
    }
}
