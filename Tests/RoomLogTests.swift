// ABOUTME: Tests for the room log: stays near the Mac and daytime light readings written to the history
// ABOUTME: No Bluetooth, light sensor or location service: presence, sensor and clock are fakes, the history a temp file
import Foundation
import ThermometerCore

private struct RoomLogTestFailure: Error, CustomStringConvertible {
    let description: String
}

/// The condition and the message may read the history, so both can throw.
private func check(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () throws -> String) throws {
    if try !condition() { throw RoomLogTestFailure(description: try message()) }
}

/// What the fakes answer, changed by the tests between calls.
@MainActor
private final class Rig {
    var presence = RoomLog.Presence(isPresent: false, since: nil, lastNear: nil)
    var answer: RoomLog.SensorAnswer = .lux(250)
    var reads = 0
    var location = WeatherKitLocation(latitude: 41.9, longitude: 12.5)
    var now: Date
    var store: HistoryStore?
    let url: URL

    init(now: Date) throws {
        self.now = now
        url = FileManager.default.temporaryDirectory.appendingPathComponent("roomlog-\(UUID().uuidString).sqlite")
        store = try HistoryStore(url: url)
    }

    func makeLog() -> RoomLog {
        RoomLog(environment: RoomLog.Environment(
            presence: { [unowned self] in self.presence },
            readLight: { [unowned self] in
                self.reads += 1
                return self.answer
            },
            location: { [unowned self] in self.location },
            store: { [unowned self] in self.store },
            now: { [unowned self] in self.now }
        ))
    }

    func stays() throws -> [PresenceInterval] {
        try store?.presenceIntervals(overlapping: DateInterval(start: .distantPast, end: .distantFuture)) ?? []
    }

    func light() throws -> [LightReading] {
        try store?.lightReadings(in: DateInterval(start: .distantPast, end: .distantFuture)) ?? []
    }

    func removeFiles() {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }
}

@main
struct RoomLogTests {
    /// 16 December 2026, 11:00 UTC: midday in Rome, where the tests place the Mac.
    static let noon = Date(timeIntervalSince1970: 1_797_418_800)
    static func at(_ seconds: TimeInterval) -> Date { noon.addingTimeInterval(seconds) }

    @MainActor
    static func main() async {
        do {
            try stayFromArrivalToLastSighting()
            try newStayWithoutSeenAbsence()
            try restartClosesLeftovers()
            try quitClosesTheStay()
            try noDevicesNoStays()
            try missingStoreRetries()
            try await lightOncePerQuarterByDay()
            try await noLightAtNight()
            try await noLightWithoutLocation()
            try await sensorProblemsWaitForTheNextQuarter()
            try await lightWithoutStore()
            print("11 test del registro della stanza superati, niente Bluetooth, sensore o posizione veri.")
        } catch {
            fputs("Test del registro della stanza fallito: \(error)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    static func stayFromArrivalToLastSighting() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(0), end: nil)], "Permanenza aperta all'arrivo")
        let revision = log.revision
        rig.now = at(60)
        rig.presence.lastNear = at(58)
        log.syncPresence()
        try check(try rig.stays().first?.lastSeen == at(58), "Ogni minuto l'ultimo momento visto vicino")
        // Absent ten minutes after the last sighting: the stay ends at that sighting.
        rig.now = at(900)
        rig.presence = .init(isPresent: false, since: at(890), lastNear: at(290))
        log.presenceChanged()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(290), end: at(290))],
                  "La permanenza finisce all'ultimo momento visto vicino: \(try rig.stays())")
        try check(log.revision > revision, "Il grafico sa che le permanenze sono cambiate")
        // Further ticks while absent write nothing.
        rig.now = at(960)
        log.syncPresence()
        try check(try rig.stays().count == 1, "Nessuna nuova permanenza mentre si è lontani")
    }

    @MainActor
    static func newStayWithoutSeenAbsence() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(120)
        rig.presence.lastNear = at(120)
        log.syncPresence()
        // Away and back between two looks: the log only sees a stay that began later.
        rig.now = at(2_000)
        rig.presence = .init(isPresent: true, since: at(1_990), lastNear: at(2_000))
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(0), lastSeen: at(120), end: at(120)),
                            PresenceInterval(start: at(1_990), lastSeen: at(2_000), end: nil)],
                  "La prima permanenza finisce all'ultimo momento registrato, la seconda si apre: \(stays)")
    }

    @MainActor
    static func restartClosesLeftovers() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        try rig.store?.openPresence(at: at(-3_600))
        try rig.store?.touchPresence(startedAt: at(-3_600), lastSeen: at(-1_800))
        let log = rig.makeLog()
        log.start()
        try check(try rig.stays() == [PresenceInterval(start: at(-3_600), lastSeen: at(-1_800), end: at(-1_800))],
                  "Una permanenza lasciata aperta da un'uscita improvvisa finisce all'ultimo momento visto")
    }

    @MainActor
    static func quitClosesTheStay() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(300)
        rig.presence.lastNear = at(298)
        log.stop()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(298), end: at(298))],
                  "All'uscita dall'app la permanenza finisce all'ultimo momento visto")
        // Stopping again, as quit after sleep may do, changes nothing.
        rig.now = at(400)
        log.stop()
        try check(try rig.stays().first?.end == at(298), "Una seconda chiusura non sposta la fine")
    }

    @MainActor
    static func noDevicesNoStays() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        log.presenceChanged()
        log.syncPresence()
        try check(try rig.stays().isEmpty, "Senza dispositivi scelti nessuna permanenza")
    }

    @MainActor
    static func missingStoreRetries() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let store = rig.store
        rig.store = nil
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        // The history comes back: the stay opens at its real start.
        rig.store = store
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(60), end: nil)],
                  "Senza storico niente si perde: la permanenza si apre al primo giro utile")
    }

    @MainActor
    static func lightOncePerQuarterByDay() async throws {
        let rig = try Rig(now: at(30))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        await log.readLightIfDue()
        try check(try rig.light() == [LightReading(timestamp: at(30), lux: 250)], "Una lettura a mezzogiorno")
        try check(log.lightStatus == .recorded(at(30)), "Stato: registrata")
        // Later in the same quarter: no second read.
        rig.now = at(600)
        await log.readLightIfDue()
        try check(rig.reads == 1, "Una sola lettura per quarto d'ora")
        rig.now = at(900)
        rig.answer = .lux(1_200)
        await log.readLightIfDue()
        try check(try rig.light().map(\.lux) == [250, 1_200] && rig.reads == 2, "Nuova lettura nel quarto successivo")
    }

    @MainActor
    static func noLightAtNight() async throws {
        // 22:00 in Rome.
        let rig = try Rig(now: at(10 * 3_600))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        await log.readLightIfDue()
        try check(rig.reads == 0 && (try rig.light()).isEmpty, "Di notte il sensore non si legge")
        try check(log.lightStatus == .night, "Stato: notte")
    }

    @MainActor
    static func noLightWithoutLocation() async throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        rig.location = nil
        let log = rig.makeLog()
        log.start()
        await log.readLightIfDue()
        try check(rig.reads == 0 && log.lightStatus == .noLocation, "Senza posizione non si sa quando è giorno")
    }

    @MainActor
    static func sensorProblemsWaitForTheNextQuarter() async throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        rig.answer = .lidClosed
        let log = rig.makeLog()
        log.start()
        await log.readLightIfDue()
        try check(log.lightStatus == .lidClosed && (try rig.light()).isEmpty, "Coperchio chiuso: nessuna lettura salvata")
        rig.now = at(60)
        await log.readLightIfDue()
        try check(rig.reads == 1, "Si riprova al quarto successivo, non ogni minuto")
        rig.now = at(900)
        rig.answer = .unavailable
        await log.readLightIfDue()
        try check(log.lightStatus == .unavailable && (try rig.light()).isEmpty, "Sensore non disponibile")
        rig.now = at(1_800)
        rig.answer = .lux(80)
        await log.readLightIfDue()
        try check(log.lightStatus == .recorded(at(1_800)) && (try rig.light()).count == 1, "Il sensore torna: lettura salvata")
    }

    @MainActor
    static func lightWithoutStore() async throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        rig.store = nil
        let log = rig.makeLog()
        log.start()
        await log.readLightIfDue()
        try check(log.lightStatus == .storageFailed, "Senza storico la luce non si può salvare e lo stato lo dice")
    }
}
