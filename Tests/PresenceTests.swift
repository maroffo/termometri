// ABOUTME: Tests for presence from the Bluetooth signal of chosen Apple devices: the core tracker and the app's monitor
// ABOUTME: No Bluetooth: sightings are fed by hand, the scanner is a fake, preferences live in memory
import Foundation
import ThermometerCore

private struct PresenceTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw PresenceTestFailure(description: message) }
}

private let saiph = UUID(uuidString: "762A9E6F-0000-4000-8000-000000000001")!
private let wezen = UUID(uuidString: "F52A21B4-0000-4000-8000-000000000002")!
private let neighbour = UUID(uuidString: "0BAD0000-0000-4000-8000-000000000003")!
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

private func chosen(_ ids: UUID...) -> PresenceConfiguration {
    PresenceConfiguration(devices: ids.map { PresenceDevice(id: $0, name: $0 == saiph ? "saiph" : "wezen") })
}

// MARK: Fakes

private final class FakeScanner: PresenceScanner {
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var isRunning = false
    func start() {
        starts += 1
        isRunning = true
    }
    func stop() {
        stops += 1
        isRunning = false
    }
}

private final class Clock {
    var now = start
}

@main
struct PresenceTests {
    static func main() async {
        do {
            try neverSeen()
            try arrivalUsesTheMinuteAverage()
            try oldSamplesLeaveTheWindow()
            try oneDeviceIsEnough()
            try absenceAfterTheDelay()
            try ignoredSightings()
            try configurationDefaults()
            try await monitorScansOnlyWhenNeeded()
            try await monitorListsNamedDevices()
            try await monitorPresence()
            try await monitorSettingsPersist()
            try await monitorReselect()
            print("12 test presenza superati, nessun Bluetooth e nessuna preferenza su disco.")
        } catch {
            print("Test presenza non superato: \(error)")
            exit(1)
        }
    }

    // MARK: Tracker

    static func neverSeen() throws {
        var tracker = PresenceTracker()
        let state = tracker.update(chosen(saiph), now: at(0))
        try check(state == PresenceState(isPresent: false, since: nil), "a device never seen is not present: \(state)")
    }

    static func arrivalUsesTheMinuteAverage() throws {
        var tracker = PresenceTracker()
        // From the next room (-71, -73), then at the desk (-50): the average over the minute decides.
        tracker.record(saiph, rssi: -71, at: at(0))
        tracker.record(saiph, rssi: -73, at: at(10))
        try check(tracker.update(chosen(saiph), now: at(10)).isPresent == false, "next room is not presence")
        try check(tracker.averageSignal(of: saiph, now: at(10)) == -72, "average \(String(describing: tracker.averageSignal(of: saiph, now: at(10))))")
        tracker.record(saiph, rssi: -50, at: at(20))
        tracker.record(saiph, rssi: -50, at: at(30))
        tracker.record(saiph, rssi: -50, at: at(40))
        // (-71 - 73 - 50 * 3) / 5 = -58.8, rounded to -59: at or above -62.
        let state = tracker.update(chosen(saiph), now: at(40))
        try check(state == PresenceState(isPresent: true, since: at(40)), "present at once when the average reaches the threshold: \(state)")
        // Exactly at the threshold counts as near.
        var edge = PresenceTracker()
        edge.record(saiph, rssi: -62, at: at(0))
        try check(edge.update(chosen(saiph), now: at(0)).isPresent, "the threshold itself counts as near")
    }

    static func oldSamplesLeaveTheWindow() throws {
        var tracker = PresenceTracker()
        tracker.record(saiph, rssi: -40, at: at(0))
        tracker.record(saiph, rssi: -80, at: at(61))
        try check(tracker.averageSignal(of: saiph, now: at(61)) == -80, "a sample older than a minute no longer counts")
        try check(tracker.averageSignal(of: saiph, now: at(200)) == nil, "no sample in the last minute: no signal")
    }

    static func oneDeviceIsEnough() throws {
        var tracker = PresenceTracker()
        tracker.record(saiph, rssi: -85, at: at(0))
        tracker.record(wezen, rssi: -55, at: at(0))
        try check(tracker.update(chosen(saiph, wezen), now: at(0)).isPresent, "the Watch near, the iPhone far: present")
    }

    static func absenceAfterTheDelay() throws {
        var tracker = PresenceTracker()
        let configuration = chosen(saiph)
        tracker.record(saiph, rssi: -50, at: at(0))
        _ = tracker.update(configuration, now: at(0))
        // The signal drops for a moment: still present, the start of the presence does not move.
        tracker.record(saiph, rssi: -70, at: at(70))
        try check(tracker.update(configuration, now: at(70)) == PresenceState(isPresent: true, since: at(0)), "a dip is not an absence")
        // (-70 - 50) / 2 = -60: near again.
        tracker.record(saiph, rssi: -50, at: at(80))
        _ = tracker.update(configuration, now: at(80))
        // Last near at 80 s: absent ten minutes later, not before.
        try check(tracker.update(configuration, now: at(80 + 599)).isPresent, "still present before the delay")
        let gone = tracker.update(configuration, now: at(80 + 650))
        try check(gone == PresenceState(isPresent: false, since: at(80 + 600)), "absent since the delay elapsed: \(gone)")
        // Back at the desk: present again at once.
        tracker.record(saiph, rssi: -52, at: at(900))
        try check(tracker.update(configuration, now: at(900)) == PresenceState(isPresent: true, since: at(900)), "back")
        // A shorter delay takes effect at the next update.
        var short = configuration
        short.absenceDelay = 120
        try check(tracker.update(short, now: at(900 + 130)) == PresenceState(isPresent: false, since: at(900 + 120)),
                  "delay changed")
    }

    static func ignoredSightings() throws {
        var tracker = PresenceTracker()
        tracker.record(neighbour, rssi: -40, at: at(0))
        try check(!tracker.update(chosen(saiph), now: at(0)).isPresent, "a device not chosen does not count")
        tracker.record(saiph, rssi: 127, at: at(1))
        try check(tracker.averageSignal(of: saiph, now: at(1)) == nil, "127 means no reading")
        tracker.record(saiph, rssi: -50, at: at(2))
        try check(tracker.update(chosen(saiph), now: at(2)).isPresent, "present")
        try check(tracker.update(PresenceConfiguration(), now: at(3)) == PresenceState(isPresent: false, since: nil),
                  "no device chosen: no presence")
    }

    static func configurationDefaults() throws {
        let defaults = PresenceConfiguration()
        try check(defaults.devices.isEmpty && defaults.threshold == -62 && defaults.absenceDelay == 600, "defaults")
        let older = try JSONDecoder().decode(PresenceConfiguration.self, from: Data("{}".utf8))
        try check(older == defaults, "missing keys take the defaults")
        let saved = PresenceConfiguration(devices: [PresenceDevice(id: saiph, name: "saiph")], threshold: -65, absenceDelay: 900)
        let decoded = try JSONDecoder().decode(PresenceConfiguration.self, from: JSONEncoder().encode(saved))
        try check(decoded == saved, "round trip")
    }

    // MARK: Monitor

    @MainActor
    fileprivate static func makeMonitor(_ defaults: UserDefaults, _ clock: Clock, _ scanner: FakeScanner) -> PresenceMonitor {
        PresenceMonitor(defaults: defaults, now: { clock.now }, makeScanner: { _ in scanner })
    }

    @MainActor
    static func monitorScansOnlyWhenNeeded() async throws {
        let scanner = FakeScanner()
        let monitor = makeMonitor(MemoryDefaults(), Clock(), scanner)
        try check(!scanner.isRunning && scanner.starts == 0, "nothing chosen, list closed: no scan")
        monitor.setListing(true)
        try check(scanner.isRunning, "the list needs the scan")
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.tick()
        monitor.toggle(monitor.nearby[0])
        monitor.setListing(false)
        try check(scanner.isRunning, "a chosen device keeps the scan on")
        monitor.toggle(monitor.nearby[0])
        try check(!scanner.isRunning && monitor.configuration.devices.isEmpty, "nothing chosen and list closed: scan stops")
        try check(monitor.state == PresenceState(isPresent: false, since: nil), "no device: no presence")
    }

    @MainActor
    static func monitorListsNamedDevices() async throws {
        let clock = Clock()
        let monitor = makeMonitor(MemoryDefaults(), clock, FakeScanner())
        monitor.setListing(true)
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.record(id: neighbour, name: nil, rssi: -40)
        monitor.record(id: wezen, name: "wezen", rssi: -70)
        try check(monitor.nearby.isEmpty, "the list refreshes on the timer, not on every packet")
        monitor.tick()
        try check(monitor.nearby == [.init(id: saiph, name: "saiph", signal: -50, isChosen: false),
                                     .init(id: wezen, name: "wezen", signal: -70, isChosen: false)],
                  "named devices only, strongest first: \(monitor.nearby)")
        // A chosen device out of range stays in the list, without a signal.
        monitor.toggle(monitor.nearby[1])
        clock.now = at(120)
        monitor.tick()
        try check(monitor.nearby == [.init(id: wezen, name: "wezen", signal: nil, isChosen: true)],
                  "chosen and silent: \(monitor.nearby)")
    }

    @MainActor
    static func monitorPresence() async throws {
        let clock = Clock()
        let monitor = makeMonitor(MemoryDefaults(), clock, FakeScanner())
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.setListing(true)
        monitor.tick()
        monitor.toggle(monitor.nearby[0])
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.tick()
        try check(monitor.state == PresenceState(isPresent: true, since: start), "present: \(monitor.state)")
        clock.now = at(30)
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.tick()
        clock.now = at(30 + 601)
        monitor.tick()
        try check(monitor.state == PresenceState(isPresent: false, since: at(30 + 600)), "absent: \(monitor.state)")
        monitor.bluetoothChanged("Attiva il Bluetooth del Mac.")
        try check(monitor.bluetoothMessage == "Attiva il Bluetooth del Mac.", "Bluetooth message")
    }

    @MainActor
    static func monitorSettingsPersist() async throws {
        let defaults = MemoryDefaults()
        let monitor = makeMonitor(defaults, Clock(), FakeScanner())
        monitor.setListing(true)
        monitor.record(id: wezen, name: "wezen", rssi: -55)
        monitor.tick()
        monitor.toggle(monitor.nearby[0])
        monitor.setThreshold(-65)
        monitor.setAbsenceDelay(minutes: 15)
        let scanner = FakeScanner()
        let restarted = makeMonitor(defaults, Clock(), scanner)
        try check(restarted.configuration == PresenceConfiguration(devices: [PresenceDevice(id: wezen, name: "wezen")],
                                                                   threshold: -65, absenceDelay: 900),
                  "settings survive a restart: \(restarted.configuration)")
        try check(scanner.isRunning, "a chosen device starts the scan at launch")
        restarted.setThreshold(-200)
        restarted.setAbsenceDelay(minutes: 0)
        try check(restarted.configuration.threshold == -100 && restarted.configuration.absenceDelay == 60,
                  "limits: \(restarted.configuration)")
    }

    @MainActor
    static func monitorReselect() async throws {
        // After a macOS update the iPhone may come back with another identifier.
        let defaults = MemoryDefaults()
        let saved = PresenceConfiguration(devices: [PresenceDevice(id: saiph, name: "saiph")])
        defaults.set(try JSONEncoder().encode(saved), forKey: PresenceMonitor.preferenceKey)
        let monitor = makeMonitor(defaults, Clock(), FakeScanner())
        let renewed = UUID(uuidString: "762A9E6F-0000-4000-8000-0000000000FF")!
        monitor.setListing(true)
        monitor.record(id: renewed, name: "saiph", rssi: -50)
        monitor.tick()
        try check(monitor.replacement(for: saved.devices[0])?.id == renewed, "same name, new identifier offered")
        monitor.reselect(saved.devices[0], with: monitor.replacement(for: saved.devices[0])!)
        try check(monitor.configuration.devices == [PresenceDevice(id: renewed, name: "saiph")], "reselected")
        try check(monitor.replacement(for: monitor.configuration.devices[0]) == nil, "nothing more to offer")
    }
}
