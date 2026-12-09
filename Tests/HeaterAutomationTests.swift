// ABOUTME: Tests for the app's heater automation: switching through a scripted hub, safety scenes, sessions, sleep and quit
// ABOUTME: No hub, Bluetooth or preferences on disk: the hub is a fake, preferences live in memory, the history in a temp file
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
    private var isOn = false
    private var energy = 12.5
    private var list: [DirigeraScene] = []
    private var created = 0
    private var calls: [String] = []
    private var switchError: DirigeraError?
    private var deviceError: DirigeraError?
    private var scenesError: DirigeraError?
    private var switchDelay: UInt64 = 0
    private var reachable = true

    var outletIsOn: Bool {
        get { lock.withLock { isOn } }
        set { lock.withLock { isOn = newValue } }
    }
    var meter: Double {
        get { lock.withLock { energy } }
        set { lock.withLock { energy = newValue } }
    }
    var scenesOnHub: [DirigeraScene] { lock.withLock { list } }
    var log: [String] { lock.withLock { calls } }
    func clearLog() { lock.withLock { calls = [] } }
    func failSwitch(_ error: DirigeraError?) { lock.withLock { switchError = error } }
    func failDevice(_ error: DirigeraError?) { lock.withLock { deviceError = error } }
    func failScenes(_ error: DirigeraError?) { lock.withLock { scenesError = error } }
    func delaySwitch(seconds: Double) { lock.withLock { switchDelay = UInt64(seconds * 1_000_000_000) } }
    func add(_ scene: DirigeraScene) { lock.withLock { list.append(scene) } }
    func remove(scene id: String) { lock.withLock { list.removeAll { $0.id == id } } }
    func setReachable(_ value: Bool) { lock.withLock { reachable = value } }

    func devices() async throws -> [DirigeraDevice] { [] }

    func device(id: String) async throws -> DirigeraDevice {
        try lock.withLock {
            calls.append("device \(id)")
            if let deviceError { throw deviceError }
            if id == "meter_1" {
                return DirigeraDevice(id: id, type: "electricalSensor", name: "Stufa", relationID: "plug", isReachable: true,
                                      isOn: nil, activePower: isOn ? 900 : 0, totalEnergy: energy)
            }
            return DirigeraDevice(id: id, type: "outlet", name: "Stufa", relationID: "plug", isReachable: reachable,
                                  isOn: isOn, activePower: nil, totalEnergy: nil)
        }
    }

    func setOutlet(id: String, isOn: Bool) async throws {
        let (error, delay) = lock.withLock { () -> (DirigeraError?, UInt64) in
            calls.append("switch \(isOn ? "on" : "off")")
            return (switchError, switchDelay)
        }
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        if let error { throw error }
        lock.withLock { self.isOn = isOn }
    }

    func scenes() async throws -> [DirigeraScene] {
        try lock.withLock {
            calls.append("scenes")
            if let scenesError { throw scenesError }
            return list
        }
    }

    func createScene(_ scene: DirigeraSafetyScene) async throws {
        try lock.withLock {
            calls.append("create \(scene.kind)")
            if let scenesError { throw scenesError }
            created += 1
            list.append(DirigeraScene(id: "s\(created)", name: DirigeraSafetyScene.namePrefix + "\(scene.kind)", safety: scene))
        }
    }

    func deleteScene(id: String) async throws {
        lock.withLock {
            calls.append("delete \(id)")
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

    func make() -> HeaterAutomation {
        HeaterAutomation(defaults: defaults, environment: HeaterAutomation.Environment(
            hub: { [unowned self] in self.hubAvailable ? self.hub : nil },
            outletID: { [unowned self] in self.outletID },
            meterID: { "meter_1" },
            reading: { [unowned self] id in id == self.sensor ? self.reading : nil },
            outdoorTemperature: { 6.0 },
            isPresent: { [unowned self] in self.present },
            readNow: { [unowned self] id in self.reads.append(id) },
            hubFailed: { [unowned self] error in self.hubFailures.append(error) },
            store: { [unowned self] in self.store },
            now: { [unowned self] in self.now },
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
            print("11 test automazione superati, nessun hub e nessun Bluetooth.")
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
        try check(rig.hub.outletIsOn && automation.state.session?.startedAt == rig.now, "switched on at 10:01: \(rig.hub.log)")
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
        rig.advance(60)
        await automation.tick()
        let onAt = rig.now
        var sessions = try rig.sessions()
        try check(sessions.count == 1 && sessions[0].origin == .manual && sessions[0].startedAt == onAt && sessions[0].endedAt == nil,
                  "manual session opened: \(sessions)")
        try check(automation.state.pausedUntil != nil && automation.lastAction?.contains("a mano") == true,
                  "paused: \(automation.lastAction ?? "-")")
        try check(automation.state.session == nil, "a manual switch-on is not the rule's")

        rig.hub.outletIsOn = false
        rig.advance(60)
        await automation.tick()
        rig.advance(60)
        await automation.tick()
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
        try check(!rig.hub.outletIsOn && automation.state.session == nil, "off before sleep")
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

        // Disabled and clean: the next minutes do not touch the hub.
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

    @MainActor
    static func hubProblems() async throws {
        let (rig, automation) = try enabledRig()
        defer { rig.cleanUp() }
        rig.hub.failDevice(.unauthorized)
        await automation.tick()
        try check(rig.hubFailures == [.unauthorized], "the connection hears about a token the hub refuses")
        try check(automation.problem == DirigeraError.unauthorized.errorDescription, "problem shown")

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
        rig.hub.setReachable(true)
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.outletIsOn, "on once the outlet answers again: \(rig.hub.log)")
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

    /// With the rule off, the first minute removes Termometri's scenes left on the hub; then the hub is left alone.
    @MainActor
    static func cleansUpWhenDisabled() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.hub.add(DirigeraScene(id: "old", name: "Termometri: spegne alle 20:00", safety: .dailyOff(outletID: "plug_1", minute: 1200)))
        rig.hub.add(DirigeraScene(id: "u1", name: "Buonanotte", safety: nil))
        let automation = rig.make()
        await automation.tick()
        try check(rig.hub.scenesOnHub.map(\.id) == ["u1"], "leftover removed, user's kept: \(rig.hub.scenesOnHub.map(\.id))")
        try check(!rig.hub.log.contains { $0.hasPrefix("device") || $0.hasPrefix("switch") },
                  "the outlet is neither read nor switched with the rule off: \(rig.hub.log)")
        rig.hub.clearLog()
        rig.advance(60)
        await automation.tick()
        try check(rig.hub.log.isEmpty, "then nothing: \(rig.hub.log)")
    }
}
