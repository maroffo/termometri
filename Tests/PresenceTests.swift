// ABOUTME: Tests for presence from the Bluetooth signal of chosen Apple devices: the core tracker and the app's monitor
// ABOUTME: No Bluetooth: sightings are fed by hand, the scanner is a fake, preferences live in memory
import Combine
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
private let renewed = UUID(uuidString: "762A9E6F-0000-4000-8000-0000000000FF")!
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

private func chosen(_ ids: UUID...) -> PresenceConfiguration {
    PresenceConfiguration(devices: ids.map { PresenceDevice(id: $0, name: $0 == saiph ? "saiph" : "wezen") })
}

/// Five readings, one a second, ending at `end`: the fewest that can count as near.
private func burst(_ tracker: inout PresenceTracker, _ device: UUID, _ rssi: Int, endingAt end: TimeInterval) {
    for offset in stride(from: 4.0, through: 0, by: -1) { tracker.record(device, rssi: rssi, at: at(end - offset)) }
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
            try averageBoundaries()
            try oneDeviceIsEnough()
            try absenceAfterTheDelay()
            try ignoredSightings()
            try configurationLimits()
            try await monitorScansOnlyWhenNeeded()
            try await monitorListsNamedDevices()
            try await monitorKeepsOnlyChosenWhileClosed()
            try await monitorPresence()
            try await monitorSettingsPersist()
            try await monitorReselect()
            print("13 test presenza superati, nessun Bluetooth e nessuna preferenza su disco.")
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
        // From the next room, then at the desk: the average over the minute decides.
        burst(&tracker, saiph, -72, endingAt: 4)
        try check(!tracker.update(chosen(saiph), now: at(4)).isPresent, "next room is not presence")
        try check(tracker.averageSignal(of: saiph, now: at(4)) == -72, "average of the next room")
        for second in 20...22 { tracker.record(saiph, rssi: -50, at: at(TimeInterval(second))) }
        // (5 * -72 + 3 * -50) / 8 = -63.75, rounded to -64: still below -62.
        try check(!tracker.update(chosen(saiph), now: at(22)).isPresent, "the average has not reached the threshold yet")
        tracker.record(saiph, rssi: -50, at: at(23))
        tracker.record(saiph, rssi: -50, at: at(24))
        // (5 * -72 + 5 * -50) / 10 = -61.
        let state = tracker.update(chosen(saiph), now: at(24))
        try check(state == PresenceState(isPresent: true, since: at(24)), "present once the average reaches the threshold: \(state)")

        // One strong packet, or four, is not presence; the fifth is.
        var spike = PresenceTracker()
        for second in 0..<4 {
            spike.record(saiph, rssi: -45, at: at(TimeInterval(second)))
            try check(!spike.update(chosen(saiph), now: at(TimeInterval(second))).isPresent, "\(second + 1) readings are not enough")
        }
        spike.record(saiph, rssi: -45, at: at(4))
        try check(spike.update(chosen(saiph), now: at(4)).isPresent, "five readings are enough")

        var edge = PresenceTracker()
        burst(&edge, saiph, -62, endingAt: 4)
        try check(edge.update(chosen(saiph), now: at(4)).isPresent, "the threshold itself counts as near")
    }

    static func averageBoundaries() throws {
        // -62.5 rounds to -63, below the threshold; -62.33 rounds to -62, at the threshold.
        var half = PresenceTracker()
        for (second, rssi) in [-62, -63, -62, -63, -62, -63].enumerated() { half.record(saiph, rssi: rssi, at: at(TimeInterval(second))) }
        try check(half.averageSignal(of: saiph, now: at(5)) == -63 && !half.update(chosen(saiph), now: at(5)).isPresent,
                  "-62.5 is below -62")
        var third = PresenceTracker()
        for (second, rssi) in [-62, -62, -63, -62, -62, -63].enumerated() { third.record(saiph, rssi: rssi, at: at(TimeInterval(second))) }
        try check(third.averageSignal(of: saiph, now: at(5)) == -62 && third.update(chosen(saiph), now: at(5)).isPresent,
                  "-62.33 is at -62")

        // A reading exactly a minute old still counts; one a second older does not.
        var window = PresenceTracker()
        window.record(saiph, rssi: -40, at: at(0))
        window.record(saiph, rssi: -80, at: at(60))
        try check(window.averageSignal(of: saiph, now: at(60)) == -60, "a reading 60 s old counts")
        try check(window.averageSignal(of: saiph, now: at(61)) == -80, "a reading 61 s old does not")
        window.record(saiph, rssi: -70, at: at(62))
        try check(window.averageSignal(of: saiph, now: at(62)) == -75, "recording drops the expired readings")
        try check(window.averageSignal(of: saiph, now: at(200)) == nil, "no reading in the last minute: no signal")
    }

    static func oneDeviceIsEnough() throws {
        var tracker = PresenceTracker()
        burst(&tracker, saiph, -85, endingAt: 4)
        burst(&tracker, wezen, -55, endingAt: 4)
        try check(tracker.update(chosen(saiph, wezen), now: at(4)).isPresent, "the Watch near, the iPhone far: present")
    }

    static func absenceAfterTheDelay() throws {
        var tracker = PresenceTracker()
        let configuration = chosen(saiph)
        burst(&tracker, saiph, -50, endingAt: 0)
        try check(tracker.update(configuration, now: at(0)) == PresenceState(isPresent: true, since: at(0)), "present")
        // Still near half a minute later: the start of the presence does not move.
        burst(&tracker, saiph, -50, endingAt: 30)
        try check(tracker.update(configuration, now: at(30)) == PresenceState(isPresent: true, since: at(0)), "since kept while near")
        try check(tracker.lastNear == at(30), "last near moves while near: \(String(describing: tracker.lastNear))")
        // The signal drops for a moment: still present.
        burst(&tracker, saiph, -75, endingAt: 95)
        try check(tracker.update(configuration, now: at(95)) == PresenceState(isPresent: true, since: at(0)), "a dip is not an absence")
        try check(tracker.lastNear == at(30), "a dip does not count as near")
        // Back near at 100 s: (5 * -75 + 5 * -45) / 10 = -60.
        burst(&tracker, saiph, -45, endingAt: 100)
        _ = tracker.update(configuration, now: at(100))
        // Last near at 100 s: absent exactly ten minutes later, not before.
        try check(tracker.update(configuration, now: at(100 + 599)).isPresent, "still present before the delay")
        let gone = tracker.update(configuration, now: at(100 + 600))
        try check(gone == PresenceState(isPresent: false, since: at(100 + 600)), "absent at the delay: \(gone)")
        try check(tracker.lastNear == at(100), "the stay ended when the device was last near, not at the delay")
        // Back at the desk: present again.
        burst(&tracker, saiph, -52, endingAt: 900)
        try check(tracker.update(configuration, now: at(900)) == PresenceState(isPresent: true, since: at(900)), "back")
        // A stricter threshold does not make the user absent before the delay.
        var strict = configuration
        strict.threshold = -40
        try check(tracker.update(strict, now: at(901)) == PresenceState(isPresent: true, since: at(900)), "threshold raised")
        // A shorter delay takes effect at the next update.
        var short = configuration
        short.absenceDelay = 120
        try check(tracker.update(short, now: at(900 + 130)) == PresenceState(isPresent: false, since: at(900 + 120)),
                  "delay changed")
    }

    static func ignoredSightings() throws {
        var tracker = PresenceTracker()
        burst(&tracker, neighbour, -40, endingAt: 4)
        try check(!tracker.update(chosen(saiph), now: at(4)).isPresent, "a device not chosen does not count")
        tracker.record(saiph, rssi: 127, at: at(5))
        try check(tracker.averageSignal(of: saiph, now: at(5)) == nil, "127 means no reading")
        burst(&tracker, saiph, -50, endingAt: 10)
        try check(tracker.update(chosen(saiph), now: at(10)).isPresent, "present")
        try check(tracker.update(PresenceConfiguration(), now: at(11)) == PresenceState(isPresent: false, since: nil),
                  "no device chosen: no presence")
        try check(tracker.lastNear == nil, "no device chosen: never near")
    }

    static func configurationLimits() throws {
        let defaults = PresenceConfiguration()
        try check(defaults.devices.isEmpty && defaults.threshold == -62 && defaults.absenceDelay == 600, "defaults")
        let empty = try JSONDecoder().decode(PresenceConfiguration.self, from: Data("{}".utf8))
        try check(empty == defaults, "missing keys take the defaults")
        let saved = PresenceConfiguration(devices: [PresenceDevice(id: saiph, name: "saiph")], threshold: -65, absenceDelay: 900)
        let decoded = try JSONDecoder().decode(PresenceConfiguration.self, from: JSONEncoder().encode(saved))
        try check(decoded == saved, "round trip")
        // Saved settings are a heating input: out-of-range values come back inside the limits.
        let absurd = try JSONDecoder().decode(PresenceConfiguration.self,
                                              from: Data("{\"threshold\":-127,\"absenceDelay\":1e12}".utf8))
        try check(absurd.threshold == -100 && absurd.absenceDelay == 3600, "decoded values clamped: \(absurd)")
        let low = PresenceConfiguration(threshold: -10, absenceDelay: 0)
        try check(low.threshold == -30 && low.absenceDelay == 60, "initial values clamped: \(low)")
        var edited = PresenceConfiguration()
        edited.threshold = -200
        edited.absenceDelay = 7200
        try check(edited.threshold == -100 && edited.absenceDelay == 3600, "edited values clamped: \(edited)")
    }

    // MARK: Monitor

    @MainActor
    fileprivate static func makeMonitor(_ defaults: UserDefaults, _ clock: Clock, _ scanner: FakeScanner) -> PresenceMonitor {
        PresenceMonitor(defaults: defaults, now: { clock.now }, makeScanner: { _ in scanner })
    }

    @MainActor
    static func recordFive(_ monitor: PresenceMonitor, _ id: UUID, _ name: String, _ rssi: Int) {
        for _ in 0..<5 { monitor.record(id: id, name: name, rssi: rssi) }
    }

    @MainActor
    static func monitorScansOnlyWhenNeeded() async throws {
        let scanner = FakeScanner()
        var made = 0
        let monitor = PresenceMonitor(defaults: MemoryDefaults(), now: { start },
                                      makeScanner: { _ in made += 1; return scanner })
        try check(made == 0 && scanner.stops == 0 && !monitor.isTicking, "nothing chosen, list closed: no scanner at all")
        monitor.setListing(true)
        monitor.setListing(true)
        try check(made == 1 && scanner.starts == 1 && monitor.isTicking, "the list needs one scan: \(scanner.starts)")
        // Opening the list fills it at once, without waiting for the timer.
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.setListing(true)
        try check(monitor.nearby.map(\.id) == [saiph], "list filled when it opens: \(monitor.nearby)")
        monitor.toggle(monitor.nearby[0])
        monitor.setListing(false)
        try check(scanner.isRunning && scanner.starts == 1 && monitor.isTicking, "a chosen device keeps the scan on")
        monitor.toggle(monitor.nearby[0])
        try check(!scanner.isRunning && scanner.stops == 1 && !monitor.isTicking && monitor.configuration.devices.isEmpty,
                  "nothing chosen and list closed: scan and timer stop")
        try check(monitor.state == PresenceState(isPresent: false, since: nil), "no device: no presence")
    }

    @MainActor
    static func monitorListsNamedDevices() async throws {
        let clock = Clock()
        let monitor = makeMonitor(MemoryDefaults(), clock, FakeScanner())
        monitor.setListing(true)
        monitor.record(id: wezen, name: "wezen", rssi: -50)
        monitor.record(id: neighbour, name: nil, rssi: -40)
        monitor.record(id: renewed, name: "", rssi: -40)
        monitor.record(id: saiph, name: "saiph", rssi: -70)
        try check(monitor.nearby.isEmpty, "the list refreshes on the timer, not on every packet")
        monitor.tick()
        // By name, not by signal: rows must not move under the pointer.
        try check(monitor.nearby == [.init(id: saiph, name: "saiph", signal: -70, isChosen: false),
                                     .init(id: wezen, name: "wezen", signal: -50, isChosen: false)],
                  "named devices only, by name: \(monitor.nearby)")
        // Chosen devices first; a chosen device out of range stays, without a signal.
        monitor.toggle(monitor.nearby[1])
        try check(monitor.nearby.map(\.id) == [wezen, saiph], "chosen first: \(monitor.nearby)")
        clock.now = at(120)
        monitor.record(id: saiph, name: "saiph-2", rssi: -70)
        monitor.tick()
        try check(monitor.nearby == [.init(id: wezen, name: "wezen", signal: nil, isChosen: true),
                                     .init(id: saiph, name: "saiph-2", signal: -70, isChosen: false)],
                  "chosen and silent first, a new name shown: \(monitor.nearby)")
    }

    @MainActor
    static func monitorKeepsOnlyChosenWhileClosed() async throws {
        let monitor = makeMonitor(MemoryDefaults(), Clock(), FakeScanner())
        monitor.setListing(true)
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.tick()
        monitor.toggle(monitor.nearby[0])
        monitor.setListing(false)
        // With the list closed, other devices' packets are not kept; the chosen one still counts.
        recordFive(monitor, wezen, "wezen", -40)
        recordFive(monitor, saiph, "saiph", -50)
        monitor.tick()
        try check(monitor.state.isPresent, "the chosen device counts with the list closed")
        monitor.setListing(true)
        try check(monitor.nearby.map(\.id) == [saiph], "no other device kept while closed: \(monitor.nearby)")
    }

    @MainActor
    static func monitorPresence() async throws {
        let clock = Clock()
        let monitor = makeMonitor(MemoryDefaults(), clock, FakeScanner())
        monitor.setListing(true)
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.tick()
        monitor.toggle(monitor.nearby[0])
        recordFive(monitor, saiph, "saiph", -50)
        monitor.tick()
        try check(monitor.state == PresenceState(isPresent: true, since: start), "present: \(monitor.state)")
        // Nothing changed: no new value for whoever listens, such as the heater rule.
        var changes = 0
        let subscription = monitor.$state.dropFirst().sink { _ in changes += 1 }
        var listChanges = 0
        let listSubscription = monitor.$nearby.dropFirst().sink { _ in listChanges += 1 }
        monitor.tick()
        monitor.tick()
        try check(changes == 0 && listChanges == 0, "ticks without changes publish nothing: \(changes), \(listChanges)")
        clock.now = at(30)
        recordFive(monitor, saiph, "saiph", -50)
        monitor.tick()
        clock.now = at(30 + 601)
        monitor.tick()
        try check(monitor.state == PresenceState(isPresent: false, since: at(30 + 600)), "absent: \(monitor.state)")
        try check(monitor.lastNear == at(30), "last near kept after the absence: \(String(describing: monitor.lastNear))")
        try check(changes == 1, "one change published: \(changes)")
        subscription.cancel()
        listSubscription.cancel()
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
        // Not heard since launch, the chosen device is still listed, so it can be removed.
        restarted.tick()
        try check(restarted.nearby == [.init(id: wezen, name: "wezen", signal: nil, isChosen: true)],
                  "chosen listed after a restart: \(restarted.nearby)")
        restarted.setThreshold(-200)
        restarted.setAbsenceDelay(minutes: 0)
        try check(restarted.configuration.threshold == -100 && restarted.configuration.absenceDelay == 60,
                  "lower limits: \(restarted.configuration)")
        restarted.setThreshold(-10)
        restarted.setAbsenceDelay(minutes: 120)
        try check(restarted.configuration.threshold == -30 && restarted.configuration.absenceDelay == 3600,
                  "upper limits: \(restarted.configuration)")
        let corrupt = MemoryDefaults()
        corrupt.set(Data("garbage".utf8), forKey: PresenceMonitor.preferenceKey)
        try check(makeMonitor(corrupt, Clock(), FakeScanner()).configuration == PresenceConfiguration(),
                  "unreadable settings fall back to the defaults")
    }

    @MainActor
    static func monitorReselect() async throws {
        // After a macOS update the iPhone may come back with another identifier.
        let defaults = MemoryDefaults()
        let saved = PresenceConfiguration(devices: [PresenceDevice(id: saiph, name: "saiph")])
        defaults.set(try JSONEncoder().encode(saved), forKey: PresenceMonitor.preferenceKey)
        let clock = Clock()
        let monitor = makeMonitor(defaults, clock, FakeScanner())
        monitor.setListing(true)
        // The chosen one is still heard: nothing to offer.
        monitor.record(id: saiph, name: "saiph", rssi: -50)
        monitor.record(id: renewed, name: "saiph", rssi: -55)
        monitor.tick()
        try check(monitor.replacement(for: saved.devices[0]) == nil, "chosen still heard: no replacement")
        // Silent, and only another name heard: nothing to offer.
        clock.now = at(120)
        monitor.record(id: wezen, name: "wezen", rssi: -50)
        monitor.tick()
        try check(monitor.replacement(for: saved.devices[0]) == nil, "another name: no replacement")
        // Silent, and the same name heard with a new identifier.
        monitor.record(id: renewed, name: "saiph", rssi: -50)
        monitor.tick()
        try check(monitor.replacement(for: saved.devices[0])?.id == renewed, "same name, new identifier offered")
        monitor.reselect(saved.devices[0], with: monitor.replacement(for: saved.devices[0])!)
        try check(monitor.configuration.devices == [PresenceDevice(id: renewed, name: "saiph")], "reselected")
        try check(monitor.replacement(for: monitor.configuration.devices[0]) == nil, "nothing more to offer")
        // A candidate already chosen is never offered.
        let both = makeMonitor(MemoryDefaults(), clock, FakeScanner())
        both.setListing(true)
        both.record(id: renewed, name: "saiph", rssi: -55)
        both.tick()
        both.toggle(both.nearby[0])
        try check(both.replacement(for: PresenceDevice(id: saiph, name: "saiph")) == nil, "candidate already chosen")
    }
}
