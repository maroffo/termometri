// ABOUTME: Tests for the room log: stays near the Mac and daytime light readings written to the history
// ABOUTME: No Bluetooth, light sensor or location service: presence, sensor and clock are fakes, the history a temp file
import AppKit
import Foundation
import SQLite3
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
    /// When set, a read waits until the test resumes it: a sensor that answers late.
    var holdsReads = false
    var heldRead: CheckedContinuation<Void, Never>?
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
                if self.holdsReads {
                    // Only the first read waits: a second one, if the log ever started it, answers at once.
                    self.holdsReads = false
                    await withCheckedContinuation { self.heldRead = $0 }
                }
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

    /// Renames a table away through a second connection, so the log's writes to it fail until `restore`.
    func hide(_ table: String) throws { try execute("ALTER TABLE \(table) RENAME TO hidden_\(table)") }
    func restore(_ table: String) throws { try execute("ALTER TABLE hidden_\(table) RENAME TO \(table)") }
    /// Makes every change to a stay fail, through a second connection, until `allowStayChanges`: new stays still go in.
    func refuseStayChanges() throws {
        try execute("CREATE TRIGGER refuse BEFORE UPDATE ON presence_intervals BEGIN SELECT RAISE(ABORT, 'refused'); END")
    }
    func allowStayChanges() throws { try execute("DROP TRIGGER refuse") }
    /// What another copy of the app does when it starts: ends every open stay at its last sighting.
    func closeStaysElsewhere() throws { try execute("UPDATE presence_intervals SET ended_at = last_seen WHERE ended_at IS NULL") }

    private func execute(_ sql: String) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open(url.path, &database) == SQLITE_OK, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw RoomLogTestFailure(description: "SQL di prova non riuscito: \(sql)")
        }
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
            try leftoversClosedOnceTheHistoryAllows()
            try stayClosedElsewhereStartsAgain()
            try quitClosesTheStay()
            try noDevicesNoStays()
            try missingStoreRetries()
            try powerOffKeepsTheStay()
            try sleepBreaksTheStay()
            try sleepWithAbsenceEndsAtLastSighting()
            try sleepWithoutStoreStillBreaksTheStay()
            try arrivalAtWake()
            try arrivalAtTheLastLookBeforeSleep()
            try shortSleepWithNobodyNear()
            try lastMinuteBeforeSleep()
            try sleepNoticeKeepsTheStayOpen()
            try sightingsAfterTheSleepNotice()
            try sleepWithoutNoticeAfterACancelledShutdown()
            try clockBackThenSleep()
            try reopenFromTheLookBefore()
            try gapThreshold()
            try deselectEndsAtLastSighting()
            try clockBackKeepsTheLastSighting()
            try failedWritesAreRetried()
            try stopNotifications()
            try secondStartKeepsTheStay()
            try quitAfterClockBack()
            try powerOffThenNewStay()
            try powerOffAfterClockBack()
            try presenceFromTheCheck()
            try await tickWritesSightingAndLight()
            try await timerRunsTheTick()
            try await slowReadIsNotRepeated()
            try await lightOncePerQuarterByDay()
            try await noLightAtNight()
            try await noLightWithoutLocation()
            try await sensorProblemsWaitForTheNextQuarter()
            try await lightWithoutStore()
            try await failedLightWrite()
            print("40 test del registro della stanza superati, niente Bluetooth, sensore o posizione veri.")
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
        let beforeArrival = log.revision
        log.presenceChanged()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(0), end: nil)], "Permanenza aperta all'arrivo")
        try check(log.revision > beforeArrival, "Il grafico sa che è cominciata una permanenza")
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
        // Away and back between two looks, less than five minutes apart: the log only sees a stay that began later.
        rig.now = at(240)
        rig.presence = .init(isPresent: true, since: at(230), lastNear: at(240))
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(0), lastSeen: at(120), end: at(120)),
                            PresenceInterval(start: at(230), lastSeen: at(240), end: nil)],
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

    /// Stays a crash left open that the history refuses to end at launch are ended at a later look; until then no stay
    /// opens, so none is ended by mistake.
    @MainActor
    static func leftoversClosedOnceTheHistoryAllows() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        try rig.store?.openPresence(at: at(-600))
        try rig.store?.touchPresence(startedAt: at(-600), lastSeen: at(-300))
        try rig.refuseStayChanges()
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        try check(try rig.stays() == [PresenceInterval(start: at(-600), lastSeen: at(-300), end: nil)],
                  "Finché quelle rimaste aperte non si chiudono, nessuna permanenza si apre: \(try rig.stays())")
        try rig.allowStayChanges()
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(-600), lastSeen: at(-300), end: at(-300)),
                            PresenceInterval(start: at(0), lastSeen: at(60), end: nil)],
                  "La permanenza rimasta aperta si chiude al controllo dopo, poi si apre quella in corso: \(stays)")
    }

    /// Another copy of the app ended the stay: the log lets it go, and the next sighting starts a new one from the look
    /// that found it ended.
    @MainActor
    static func stayClosedElsewhereStartsAgain() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        try rig.closeStaysElsewhere()
        rig.now = at(120)
        rig.presence.lastNear = at(120)
        log.syncPresence()
        rig.now = at(180)
        rig.presence.lastNear = at(180)
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(0), lastSeen: at(60), end: at(60)),
                            PresenceInterval(start: at(120), lastSeen: at(180), end: nil)],
                  "Una permanenza chiusa altrove riparte dal controllo che lo ha scoperto: \(stays)")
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

    /// A logout or shutdown can be cancelled: the stay must survive the notice and end at its real last sighting.
    @MainActor
    static func powerOffKeepsTheStay() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(100)
        rig.presence.lastNear = at(100)
        log.saveLastSighting()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(100), end: nil)],
                  "All'avviso di spegnimento la permanenza resta aperta con l'ultimo momento visto")
        // Shutdown cancelled: the user stays an hour, then leaves.
        for minute in 1...60 {
            rig.now = at(100 + Double(minute) * 60)
            rig.presence.lastNear = rig.now
            log.syncPresence()
        }
        rig.presence = .init(isPresent: false, since: at(3_700 + 600), lastNear: at(3_700))
        rig.now = at(3_700 + 600)
        log.presenceChanged()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(3_700), end: at(3_700))],
                  "Dopo uno spegnimento annullato la permanenza arriva all'ultimo momento visto: \(try rig.stays())")
    }

    /// The Mac slept an hour and the device was heard again before the first look: the tracker still holds the old start.
    @MainActor
    static func sleepBreaksTheStay() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        rig.now = at(3_660)
        rig.presence.lastNear = at(3_655)
        log.syncPresence()
        rig.now = at(3_720)
        rig.presence.lastNear = at(3_720)
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(0), lastSeen: at(60), end: at(60)),
                            PresenceInterval(start: at(3_660), lastSeen: at(3_720), end: nil)],
                  "Il sonno del Mac interrompe la permanenza; la nuova comincia al risveglio: \(stays)")
    }

    @MainActor
    static func sleepWithAbsenceEndsAtLastSighting() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        // Woken an hour later with nobody near: the tracker turns absent at the first look.
        rig.now = at(3_660)
        rig.presence = .init(isPresent: false, since: at(660), lastNear: at(60))
        log.presenceChanged()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(60), end: at(60))],
                  "Dopo il sonno senza nessuno vicino la permanenza finisce all'ultimo momento visto")
    }

    /// The first look after the sleep finds no history: the break is not lost, the next look still makes it.
    @MainActor
    static func sleepWithoutStoreStillBreaksTheStay() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        let store = rig.store
        rig.store = nil
        rig.now = at(3_660)
        rig.presence.lastNear = at(3_660)
        log.syncPresence()
        rig.store = store
        rig.now = at(3_720)
        rig.presence.lastNear = at(3_720)
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(0), lastSeen: at(60), end: at(60)),
                            PresenceInterval(start: at(3_660), lastSeen: at(3_720), end: nil)],
                  "Il taglio del sonno arriva anche se al primo controllo lo storico mancava: \(stays)")
    }

    /// Nobody near before the sleep; the device is heard right after the wake, before the log's first look.
    @MainActor
    static func arrivalAtWake() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.now = at(60)
        log.syncPresence()
        rig.now = at(3_660.01)
        rig.presence = .init(isPresent: true, since: at(3_660), lastNear: at(3_660))
        log.presenceChanged()
        for minute in 1...3 {
            rig.now = at(3_660 + Double(minute) * 60)
            rig.presence.lastNear = rig.now
            log.syncPresence()
        }
        rig.now = at(3_900 + 600)
        rig.presence = .init(isPresent: false, since: at(4_500), lastNear: at(3_900))
        log.presenceChanged()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(3_660), lastSeen: at(3_900), end: at(3_900))],
                  "Un arrivo dopo il risveglio non è una permanenza portata a cavallo del sonno: \(stays)")
    }

    /// The arrival comes at the very look before the sleep: it began no later than the gap, so it is carried.
    @MainActor
    static func arrivalAtTheLastLookBeforeSleep() throws {
        let rig = try Rig(now: at(60))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(60), lastNear: at(60))
        log.presenceChanged()
        rig.now = at(3_660)
        rig.presence.lastNear = at(3_655)
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(60), lastSeen: at(60), end: at(60)),
                            PresenceInterval(start: at(3_660), lastSeen: at(3_660), end: nil)],
                  "Un arrivo all'ultimo controllo prima del sonno viene interrotto dal sonno: \(stays)")
    }

    /// Asleep longer than the gap but shorter than the absence delay, with nobody near at the wake: no stay is reopened,
    /// unless a device is heard again before the absence comes.
    @MainActor
    static func shortSleepWithNobodyNear() throws {
        for comesBack in [false, true] {
            let rig = try Rig(now: at(0))
            defer { rig.removeFiles() }
            let log = rig.makeLog()
            log.start()
            rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
            log.presenceChanged()
            rig.now = at(60)
            rig.presence.lastNear = at(60)
            log.syncPresence()
            rig.now = at(420)
            log.syncPresence()
            try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(60), end: at(60))],
                      "Dopo il sonno senza nuovi avvistamenti nessuna permanenza si riapre: \(try rig.stays())")
            if comesBack {
                // Heard again a minute later, still within the delay: the stay reopens from the look before.
                rig.now = at(480)
                rig.presence.lastNear = at(475)
                log.syncPresence()
                try check(try rig.stays().last == PresenceInterval(start: at(420), lastSeen: at(475), end: nil),
                          "Un avvistamento dopo il buco riapre la permanenza: \(try rig.stays())")
            } else {
                rig.now = at(660)
                rig.presence = .init(isPresent: false, since: at(660), lastNear: at(60))
                log.presenceChanged()
                try check(try rig.stays().count == 1, "Nessuna riga vuota quando arriva l'assenza")
            }
        }
    }

    /// The sleep notice writes the last sighting, so the stay ends there and not at the last minute's look.
    @MainActor
    static func lastMinuteBeforeSleep() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        rig.now = at(110)
        rig.presence.lastNear = at(110)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        rig.now = at(3_700)
        rig.presence.lastNear = at(3_690)
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(0), lastSeen: at(110), end: at(110)),
                            PresenceInterval(start: at(3_700), lastSeen: at(3_700), end: nil)],
                  "La permanenza prima del sonno arriva all'ultimo avvistamento: \(stays)")
    }

    /// The sleep notice only writes the last sighting: the stay stays open, and after a short sleep the same row goes on.
    @MainActor
    static func sleepNoticeKeepsTheStayOpen() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(50)
        rig.presence.lastNear = at(50)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(50), end: nil)],
                  "Dopo l'avviso di sonno la permanenza resta aperta: \(try rig.stays())")
        rig.now = at(120)
        rig.presence.lastNear = at(120)
        log.syncPresence()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(120), end: nil)],
                  "Dopo un sonno breve continua la stessa permanenza: \(try rig.stays())")
    }

    /// The presence check still hears devices for a moment after the sleep notice: at wake those sightings, from before the
    /// gap, open nothing, whether the notice wrote a sighting or had none new to write, up to a minute after it; a device
    /// heard after the wake reopens the stay from the look before.
    @MainActor
    static func sightingsAfterTheSleepNotice() throws {
        for (notice, lastBefore, heardAfter) in [(110.0, 110.0, 112.0), (119, 60, 121), (110, 110, 170)] {
            let rig = try Rig(now: at(0))
            defer { rig.removeFiles() }
            let log = rig.makeLog()
            log.start()
            rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
            log.presenceChanged()
            rig.now = at(60)
            rig.presence.lastNear = at(60)
            log.syncPresence()
            rig.now = at(notice)
            rig.presence.lastNear = at(lastBefore)
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
            rig.presence.lastNear = at(heardAfter)
            rig.now = at(500)
            log.syncPresence()
            try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(lastBefore), end: at(lastBefore))],
                      "Gli avvistamenti di dopo l'avviso di sonno delle \(notice) non riaprono la permanenza: \(try rig.stays())")
            rig.now = at(560)
            rig.presence.lastNear = at(555)
            log.syncPresence()
            try check(try rig.stays().last == PresenceInterval(start: at(500), lastSeen: at(555), end: nil),
                      "Un avvistamento dopo il risveglio la riapre: \(try rig.stays())")
        }
    }

    /// A sleep with no notice, after a shutdown that was cancelled and a look with no new sighting: a device heard just
    /// before the sleep, up to a minute after the last look, opens nothing at wake, however old the notice and the sighting.
    @MainActor
    static func sleepWithoutNoticeAfterACancelledShutdown() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(10)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willPowerOffNotification, object: nil)
        rig.now = at(60)
        log.syncPresence()
        rig.presence.lastNear = at(100)
        rig.now = at(500)
        log.syncPresence()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(0), end: at(0))],
                  "Un avvistamento di prima del sonno non riapre la permanenza: \(try rig.stays())")
        rig.now = at(560)
        rig.presence.lastNear = at(555)
        log.syncPresence()
        try check(try rig.stays().last == PresenceInterval(start: at(500), lastSeen: at(555), end: nil),
                  "Un avvistamento dopo il risveglio la riapre: \(try rig.stays())")
    }

    /// After the clock went back, the stay's last sighting is later than the last look before the gap: at wake that
    /// sighting, repeated by the presence check, opens nothing.
    @MainActor
    static func clockBackThenSleep() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(240)
        rig.presence.lastNear = at(240)
        log.syncPresence()
        rig.now = at(40)
        log.syncPresence()
        rig.now = at(400)
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(0), lastSeen: at(240), end: at(240))],
                  "Nessuna permanenza dall'ultimo avvistamento scritto prima del buco: \(stays)")
    }

    /// Heard again only two looks after the wake: the stay reopens from the look before that sighting, not from the wake.
    @MainActor
    static func reopenFromTheLookBefore() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        for look in [420.0, 480] {
            rig.now = at(look)
            log.syncPresence()
        }
        rig.now = at(540)
        rig.presence.lastNear = at(535)
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays == [PresenceInterval(start: at(0), lastSeen: at(60), end: at(60)),
                            PresenceInterval(start: at(480), lastSeen: at(535), end: nil)],
                  "La permanenza riparte dal controllo prima dell'avvistamento: \(stays)")
    }

    /// Five minutes between two looks are not a gap; a second more is.
    @MainActor
    static func gapThreshold() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(300)
        rig.presence.lastNear = at(300)
        log.syncPresence()
        try check(try rig.stays().count == 1, "Cinque minuti esatti tra due controlli non interrompono la permanenza")
        rig.now = at(601)
        rig.presence.lastNear = at(601)
        log.syncPresence()
        try check(try rig.stays().count == 2, "Cinque minuti e un secondo la interrompono")
    }

    @MainActor
    static func deselectEndsAtLastSighting() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(120)
        rig.presence.lastNear = at(120)
        log.syncPresence()
        // The device is removed from the choice: the tracker forgets the start and the last sighting.
        rig.now = at(600)
        rig.presence = .init(isPresent: false, since: nil, lastNear: nil)
        log.presenceChanged()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(120), end: at(120))],
                  "Togliendo il dispositivo la permanenza finisce all'ultimo momento visto")
    }

    @MainActor
    static func clockBackKeepsTheLastSighting() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(240)
        rig.presence.lastNear = at(240)
        log.syncPresence()
        // The clock went back: the absence reports an earlier sighting than the one already written.
        rig.now = at(480)
        rig.presence = .init(isPresent: false, since: at(480), lastNear: at(100))
        log.presenceChanged()
        try check(try rig.stays().first?.end == at(240), "La fine non torna prima dell'ultimo momento già scritto")
    }

    @MainActor
    static func failedWritesAreRetried() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        // The arrival cannot be written: the next look writes it, with its real start.
        try rig.hide("presence_intervals")
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        try rig.restore("presence_intervals")
        try check(try rig.stays().isEmpty, "Arrivo non scritto")
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(60), end: nil)], "Arrivo scritto al giro dopo")
        // A sighting that cannot be written is written at the next look, even with no newer one.
        try rig.hide("presence_intervals")
        rig.now = at(120)
        rig.presence.lastNear = at(120)
        log.syncPresence()
        try rig.restore("presence_intervals")
        rig.now = at(180)
        log.syncPresence()
        try check(try rig.stays().first?.lastSeen == at(120), "Ultimo momento visto scritto al giro dopo")
        // The absence cannot be written: the next look closes the stay at the same sighting.
        try rig.hide("presence_intervals")
        rig.now = at(900)
        rig.presence = .init(isPresent: false, since: at(720), lastNear: at(120))
        log.presenceChanged()
        try rig.restore("presence_intervals")
        rig.now = at(960)
        log.syncPresence()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(120), end: at(120))],
                  "Fine scritta al giro dopo: \(try rig.stays())")
    }

    /// After start(), a logout or shutdown notice keeps the stay open with its last sighting; the app's quit ends it.
    @MainActor
    static func stopNotifications() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(50)
        rig.presence.lastNear = at(50)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willPowerOffNotification, object: nil)
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(50), end: nil)],
                  "Avviso di spegnimento: permanenza aperta, ultimo momento scritto")
        rig.now = at(70)
        rig.presence.lastNear = at(70)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(70), end: at(70))],
                  "Uscita dall'app: permanenza chiusa all'ultimo momento visto")
    }

    /// Starting again, as a second call would, must not end the stay in progress.
    @MainActor
    static func secondStartKeepsTheStay() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        try check(log.timer == nil, "Nessun timer prima dell'avvio")
        log.start()
        try check(log.timer?.timeInterval == 60, "Un controllo al minuto dopo l'avvio")
        try check(log.timer.map { CFRunLoopContainsTimer(CFRunLoopGetMain(), $0, .commonModes) } == true,
                  "Il timer gira anche mentre un menu è aperto")
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        log.start()
        rig.now = at(60)
        rig.presence.lastNear = at(60)
        log.syncPresence()
        try check(try rig.stays() == [PresenceInterval(start: at(0), lastSeen: at(60), end: nil)],
                  "Un secondo avvio lascia aperta la permanenza in corso")
    }

    @MainActor
    static func quitAfterClockBack() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(240)
        rig.presence.lastNear = at(240)
        log.syncPresence()
        rig.presence.lastNear = at(100)
        log.stop()
        try check(try rig.stays().first?.end == at(240), "All'uscita la fine non torna prima dell'ultimo momento scritto")
    }

    /// The shutdown notice's sighting is the stay's last one if the next look finds a different stay.
    @MainActor
    static func powerOffThenNewStay() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(100)
        rig.presence.lastNear = at(100)
        log.saveLastSighting()
        rig.now = at(2_000)
        rig.presence = .init(isPresent: true, since: at(1_990), lastNear: at(2_000))
        log.syncPresence()
        let stays = try rig.stays()
        try check(stays.first == PresenceInterval(start: at(0), lastSeen: at(100), end: at(100)),
                  "La permanenza finisce al momento scritto all'avviso di spegnimento: \(stays)")
    }

    @MainActor
    static func powerOffAfterClockBack() throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(240)
        rig.presence.lastNear = at(240)
        log.syncPresence()
        rig.presence.lastNear = at(100)
        log.saveLastSighting()
        log.stop()
        try check(try rig.stays().first?.end == at(240), "Un avviso dopo che l'orologio è tornato indietro non sposta la fine")
    }

    /// The presence check's state and last sighting, as the app hands them to the log.
    @MainActor
    static func presenceFromTheCheck() throws {
        let presence = RoomLog.Presence(PresenceState(isPresent: true, since: at(0)), lastNear: at(42))
        try check(presence == RoomLog.Presence(isPresent: true, since: at(0), lastNear: at(42)), "Stato, inizio e ultimo avvistamento")
    }

    /// The minute timer's work: the sighting moves and the light is read.
    @MainActor
    static func tickWritesSightingAndLight() async throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(60)
        rig.presence.lastNear = at(58)
        await log.tick()
        try check(try rig.stays().first?.lastSeen == at(58), "Il controllo al minuto scrive l'ultimo momento visto")
        try check(try rig.light().count == 1, "Il controllo al minuto legge la luce")
    }

    /// The scheduled timer does the minute's work.
    @MainActor
    static func timerRunsTheTick() async throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        rig.presence = .init(isPresent: true, since: at(0), lastNear: at(0))
        log.presenceChanged()
        rig.now = at(60)
        rig.presence.lastNear = at(59)
        log.timer?.fire()
        for _ in 0..<200 where rig.reads == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        try check(rig.reads == 1 && (try rig.light()).count == 1, "Il timer legge la luce")
        try check(try rig.stays().first?.lastSeen == at(59), "Il timer scrive l'ultimo avvistamento")
    }

    /// A read still waiting for the sensor when the next quarter starts is not doubled.
    @MainActor
    static func slowReadIsNotRepeated() async throws {
        let rig = try Rig(now: at(890))
        defer { rig.removeFiles() }
        rig.holdsReads = true
        let log = rig.makeLog()
        log.start()
        let first = Task { await log.readLightIfDue() }
        while rig.heldRead == nil { await Task.yield() }
        rig.now = at(900)
        await log.readLightIfDue()
        try check(rig.reads == 1, "Nessuna seconda lettura mentre la prima aspetta il sensore")
        rig.heldRead?.resume()
        await first.value
        try check(rig.reads == 1 && (try rig.light()).count == 1, "Una sola lettura salvata")
    }

    @MainActor
    static func lightOncePerQuarterByDay() async throws {
        let rig = try Rig(now: at(30))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        let before = log.revision
        await log.readLightIfDue()
        try check(try rig.light() == [LightReading(timestamp: at(30), lux: 250)], "Una lettura a mezzogiorno")
        try check(log.revision > before, "Il grafico sa che c'è una lettura nuova")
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
        // 07:00 in Rome, before its 07:31 sunrise: still night there, already day 2,8 hours further east.
        let morning = try Rig(now: at(-5 * 3_600))
        defer { morning.removeFiles() }
        let early = morning.makeLog()
        early.start()
        await early.readLightIfDue()
        try check(morning.reads == 0 && early.lightStatus == .night, "Prima dell'alba di Roma è ancora notte")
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
        // The position arrives a minute later: the reading does not wait for the next quarter.
        rig.location = WeatherKitLocation(latitude: 41.9, longitude: 12.5)
        rig.now = at(60)
        await log.readLightIfDue()
        try check(rig.reads == 1 && log.lightStatus == .recorded(at(60)), "Con la posizione si legge subito")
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
    static func failedLightWrite() async throws {
        let rig = try Rig(now: at(0))
        defer { rig.removeFiles() }
        let log = rig.makeLog()
        log.start()
        try rig.hide("light_readings")
        await log.readLightIfDue()
        try rig.restore("light_readings")
        try check(log.lightStatus == .storageFailed && (try rig.light()).isEmpty,
                  "Una lettura che non si salva è un problema dello storico, non del sensore")
        rig.now = at(60)
        await log.readLightIfDue()
        try check(rig.reads == 1, "Dopo un salvataggio fallito si riprova al quarto successivo, non subito")
        rig.now = at(900)
        await log.readLightIfDue()
        try check(try rig.light().count == 1, "Al quarto successivo la lettura si salva")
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
