import Foundation
import ThermometerCore

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(description: message) }
}

@main
struct ThermometerCoreTests {
    static func main() {
        do {
            try observedReading()
            try negativeTemperature()
            try invalidPayloads()
            try cachedReading()
            try threeSensors()
            try failureAndLateCallbacks()
            try customNamesAndMigration()
            try historyPersistence()
            try historyDateBounds()
            try historyAggregation()
            try dailyTemperatureExtremes()
            try periodTemperatureExtremes()
            try isolatedDays()
            try periodCalendarDays()
            try thermalScale()
            try todayRangePosition()
            try menuBarTemperature()
            try batteryReplacement()
            try quarterHourRefresh()
            try recentCheckSkipsQuarter()
            try nextScheduledCheckShown()
            try sessionReads()
            try heaterSessions()
            try heaterSessionsOverlapping()
            try heaterSessionSettling()
            try heaterActivity()
            try heaterActivityEdges()
            try historyGaps()
            try historyStorageError()
            try sharingPolicy()
            try uploadRequest()
            try uploadAcknowledgement()
            try sunPosition()
            try presenceIntervals()
            try lightReadings()
            print("35 test superati.")
        } catch {
            fputs("Test fallito: \(error)\n", stderr)
            exit(1)
        }
    }

    static func observedReading() throws {
        let timestamp = Date(timeIntervalSince1970: 1_000)
        let reading = try SensorReading.decode(Data([0xEB, 0x07, 62, 0x33, 0x0B]), at: timestamp)
        try expect(abs(reading.temperature - 20.27) < 0.001, "Temperatura del sensore osservato")
        try expect(reading.humidity == 62, "Umidità del sensore osservato")
        try expect(abs(reading.batteryVoltage - 2.867) < 0.0001, "Tensione della batteria")
        try expect(reading.timestamp == timestamp, "Data della lettura")
    }

    static func negativeTemperature() throws {
        let reading = try SensorReading.decode(Data([0xF3, 0xFD, 40, 0xB8, 0x0B]))
        try expect(abs(reading.temperature - (-5.25)) < 0.001, "Temperature sotto zero")
    }

    static func invalidPayloads() throws {
        for bytes: [UInt8] in [[], [0, 0, 50, 0], [0, 0, 50, 0, 0, 0], [0, 0, 101, 0, 0]] {
            do {
                _ = try SensorReading.decode(Data(bytes))
                throw TestFailure(description: "Pacchetto non valido accettato: \(bytes)")
            } catch is SensorReading.DecodingError {
                // Expected: malformed packets must never become displayed readings.
            }
        }
    }

    static func cachedReading() throws {
        let timestamp = Date(timeIntervalSince1970: 1_000)
        let reading = try SensorReading.decode(Data([0xEB, 0x07, 62, 0x33, 0x0B]), at: timestamp)
        try expect(SamplingPolicy.refreshInterval == 900, "Intervallo di 15 minuti")
        try expect(!reading.isStale(at: timestamp.addingTimeInterval(1799)), "Lettura recente tra due controlli")
        try expect(reading.isStale(at: timestamp.addingTimeInterval(1800)), "Lettura vecchia dopo due controlli mancati")
        let snapshot = SensorSnapshot(id: UUID(), name: "LYWSD03MMC", measurement: reading)
        let restored = try JSONDecoder().decode(SensorSnapshot.self, from: JSONEncoder().encode(snapshot))
        try expect(restored.id == snapshot.id, "Identità conservata nel salvataggio")
        try expect(restored.measurement == reading, "Misura conservata nel salvataggio")
    }

    static func threeSensors() throws {
        var queue = ReadQueue()
        let ids = [UUID(), UUID(), UUID()]
        for id in ids { queue.enqueue(id) }
        for id in ids {
            queue.enqueue(id)
            try expect(queue.next() == id, "Ordine dei tre sensori")
            try expect(queue.next() == nil, "Una connessione alla volta")
            try expect(queue.complete(id), "Completamento lettura")
        }
        for id in ids { queue.enqueue(id) }
        try expect(queue.next() == nil, "Gli annunci ripetuti non duplicano le letture")
    }

    static func failureAndLateCallbacks() throws {
        var queue = ReadQueue()
        let ids = [UUID(), UUID(), UUID()]
        for id in ids { queue.enqueue(id) }
        try expect(queue.next() == ids[0], "Primo sensore in lettura")
        try expect(queue.complete(ids[0]), "Rilascio dopo errore o timeout")
        try expect(queue.next() == ids[1], "Passaggio al secondo sensore dopo errore")
        try expect(!queue.complete(ids[0]), "Callback in ritardo ignorata")
        try expect(queue.current == ids[1], "La callback vecchia non interrompe la lettura corrente")
        try expect(queue.complete(ids[1]), "Secondo sensore completato")
        try expect(queue.next() == ids[2], "Il terzo sensore resta raggiungibile")
    }

    static func customNamesAndMigration() throws {
        let id = UUID()
        let legacy = Data("{\"id\":\"\(id)\",\"name\":\"LYWSD03MMC\",\"measurement\":null}".utf8)
        var sensor = try JSONDecoder().decode(SensorSnapshot.self, from: legacy)
        try expect(sensor.customName == nil, "Compatibilità con i sensori già salvati")
        sensor.rename("  Soggiorno\n")
        try expect(sensor.displayName == "Soggiorno", "Pulizia del nome personalizzato")
        let restored = try JSONDecoder().decode(SensorSnapshot.self, from: JSONEncoder().encode(sensor))
        try expect(restored.displayName == "Soggiorno" && restored.id == id, "Nome persistente, identità invariata")
        sensor.rename(" \n")
        try expect(sensor.displayName == "LYWSD03MMC", "Nome originale ripristinato dal campo vuoto")
    }

    /// Reference values from an independent astronomy library (astral, without refraction like `elevation`), for three
    /// latitudes and seasons.
    static func sunPosition() throws {
        func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
        let cases: [(String, Double, Double, String, Double)] = [
            ("Roma", 41.9028, 12.4964, "2026-12-16T11:00:00Z", 24.761),
            ("Roma", 41.9028, 12.4964, "2026-06-21T10:00:00Z", 66.243),
            ("Roma", 41.9028, 12.4964, "2026-03-20T06:00:00Z", 7.788),
            ("Oslo", 59.9139, 10.7522, "2026-12-16T11:00:00Z", 6.723),
            ("Oslo", 59.9139, 10.7522, "2026-03-20T06:00:00Z", 4.313),
            ("Sydney", -33.8688, 151.2093, "2026-03-20T06:00:00Z", 25.144),
            ("Sydney", -33.8688, 151.2093, "2026-06-21T10:00:00Z", -37.681),
            // West of Greenwich, early in the UTC day: the local solar time wraps below midnight.
            ("New York", 40.7128, -74.006, "2026-06-21T00:30:00Z", -0.745),
            ("Los Angeles", 34.0522, -118.2437, "2026-12-16T23:00:00Z", 16.807),
            ("Honolulu", 21.3069, -157.8583, "2026-03-20T02:00:00Z", 36.468),
        ]
        for (name, latitude, longitude, time, expected) in cases {
            let elevation = SunPosition.elevation(at: utc(time), latitude: latitude, longitude: longitude)
            try expect(abs(elevation - expected) < 0.003, "Altezza del sole a \(name) alle \(time): \(elevation), attesa \(expected)")
        }
        // Sunrise and sunset as almanacs give them: Rome 06:31:33 and 15:39:37 UTC on 16 December 2026. The formula crosses
        // the horizon at 06:31:17 and 15:39:54: the points bracket both within seconds, so a horizon off by 0.08° fails.
        let rome = (latitude: 41.9028, longitude: 12.4964)
        try expect(!SunPosition.isUp(at: utc("2026-12-16T06:31:10Z"), latitude: rome.latitude, longitude: rome.longitude),
                   "Poco prima dell'alba il sole non è sorto")
        try expect(SunPosition.isUp(at: utc("2026-12-16T06:31:40Z"), latitude: rome.latitude, longitude: rome.longitude),
                   "Poco dopo l'alba il sole è sorto")
        try expect(SunPosition.isUp(at: utc("2026-12-16T15:39:30Z"), latitude: rome.latitude, longitude: rome.longitude),
                   "Poco prima del tramonto il sole è ancora su")
        try expect(!SunPosition.isUp(at: utc("2026-12-16T15:40:00Z"), latitude: rome.latitude, longitude: rome.longitude),
                   "Poco dopo il tramonto il sole è tramontato")
        // Polar night: in Tromsø the sun stays below the horizon all day in mid December.
        for hour in stride(from: 0, through: 23, by: 1) {
            let time = utc(String(format: "2026-12-16T%02d:00:00Z", hour))
            try expect(!SunPosition.isUp(at: time, latitude: 69.6492, longitude: 18.9553), "Notte polare a Tromsø alle \(hour)")
        }
    }

    static func presenceIntervals() throws {
        try withStore { store, url in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let written = try store.openPresence(at: start)
            // Opening it again, as after a restart that finds the user still near, changes nothing and says so.
            let writtenAgain = try store.openPresence(at: start)
            try expect(written && !writtenAgain, "La prima apertura scrive, la seconda no")
            let window = DateInterval(start: start.addingTimeInterval(-3_600), duration: 6 * 3_600)
            var intervals = try store.presenceIntervals(overlapping: window)
            try expect(intervals == [PresenceInterval(start: start, lastSeen: start, end: nil)], "Permanenza aperta")

            let touched = try store.touchPresence(startedAt: start, lastSeen: start.addingTimeInterval(60))
            try store.touchPresence(startedAt: start, lastSeen: start.addingTimeInterval(120))
            // A late, older sighting never moves the last one back.
            let movedBack = try store.touchPresence(startedAt: start, lastSeen: start.addingTimeInterval(90))
            let sameAgain = try store.touchPresence(startedAt: start, lastSeen: start.addingTimeInterval(120))
            try expect(touched && !movedBack && !sameAgain, "Un avvistamento più vecchio o uguale non cambia nulla e lo dice")
            intervals = try store.presenceIntervals(overlapping: window)
            try expect(intervals.first?.lastSeen == start.addingTimeInterval(120) && intervals.first?.end == nil,
                       "Ultimo momento visto aggiornato, permanenza ancora aperta")

            let end = start.addingTimeInterval(45 * 60)
            let firstClose = try store.closePresence(startedAt: start, at: end)
            // A second close keeps the first end, and a sighting after the close is ignored; both say so.
            let secondClose = try store.closePresence(startedAt: start, at: end.addingTimeInterval(600))
            let touchedAfter = try store.touchPresence(startedAt: start, lastSeen: end.addingTimeInterval(900))
            try expect(firstClose && !secondClose && !touchedAfter, "Chiusura e avvistamenti dicono se hanno cambiato la riga")
            intervals = try store.presenceIntervals(overlapping: window)
            try expect(intervals == [PresenceInterval(start: start, lastSeen: end, end: end)],
                       "Permanenza chiusa una volta sola, alla fine data")
            // Opening a closed stay again changes nothing: it is not reopened, its sighting and end stay.
            try store.openPresence(at: start)
            intervals = try store.presenceIntervals(overlapping: window)
            try expect(intervals == [PresenceInterval(start: start, lastSeen: end, end: end)], "Una permanenza chiusa non si riapre")

            // A close dated before the last sighting, after the clock went back, keeps the sighting.
            let early = start.addingTimeInterval(20 * 3_600)
            try store.openPresence(at: early)
            try store.touchPresence(startedAt: early, lastSeen: early.addingTimeInterval(600))
            try store.closePresence(startedAt: early, at: early.addingTimeInterval(300))
            let clockBack = try store.presenceIntervals(overlapping: DateInterval(start: early, duration: 3_600))
            try expect(clockBack.first?.lastSeen == early.addingTimeInterval(600), "L'ultimo momento visto non torna indietro")

            // An interval left open by a crash closes at its last sighting when the app starts again.
            let second = start.addingTimeInterval(3 * 3_600)
            try store.openPresence(at: second)
            try store.touchPresence(startedAt: second, lastSeen: second.addingTimeInterval(300))
            let reopened = try HistoryStore(url: url)
            let closed = try reopened.closeOpenPresence()
            try expect(closed == 1, "Una permanenza rimasta aperta")
            let closedAgain = try reopened.closeOpenPresence()
            try expect(closedAgain == 0, "Nessuna permanenza da chiudere la seconda volta")
            intervals = try reopened.presenceIntervals(overlapping: window)
            try expect(intervals.count == 2 && intervals[1] == PresenceInterval(start: second, lastSeen: second.addingTimeInterval(300),
                                                                                  end: second.addingTimeInterval(300)),
                       "La permanenza interrotta finisce all'ultimo momento visto")

            // Only intervals that touch the window, oldest first: one ending before it or starting after it is left out.
            let narrow = DateInterval(start: start.addingTimeInterval(30 * 60), end: start.addingTimeInterval(2 * 3_600))
            let inNarrow = try reopened.presenceIntervals(overlapping: narrow)
            try expect(inNarrow == [intervals[0]], "Solo le permanenze nella finestra")
            let inBetween = try reopened.presenceIntervals(overlapping: DateInterval(start: end, end: second))
            try expect(inBetween.isEmpty, "Estremi esclusi")
            let open = start.addingTimeInterval(5 * 3_600)
            try reopened.openPresence(at: open)
            let late = DateInterval(start: open.addingTimeInterval(3_600), duration: 3_600)
            let inLate = try reopened.presenceIntervals(overlapping: late)
            try expect(inLate.map(\.start) == [open], "Una permanenza aperta copre la finestra successiva al suo inizio")

            // Each write changes only the stay it names, even with another one open; a stay never opened is left alone.
            let other = open.addingTimeInterval(600)
            try reopened.openPresence(at: other)
            try reopened.touchPresence(startedAt: open, lastSeen: open.addingTimeInterval(1_200))
            try reopened.closePresence(startedAt: open, at: open.addingTimeInterval(1_200))
            let both = try reopened.presenceIntervals(overlapping: DateInterval(start: open, duration: 3_600))
            try expect(both == [PresenceInterval(start: open, lastSeen: open.addingTimeInterval(1_200), end: open.addingTimeInterval(1_200)),
                                PresenceInterval(start: other, lastSeen: other, end: nil)],
                       "Avvistamento e chiusura cambiano solo la loro permanenza: \(both)")
            let never = open.addingTimeInterval(300)
            let touchedNever = try reopened.touchPresence(startedAt: never, lastSeen: open.addingTimeInterval(1_800))
            let closedNever = try reopened.closePresence(startedAt: never, at: open.addingTimeInterval(1_800))
            try expect(!touchedNever && !closedNever, "Una permanenza mai aperta non cambia nulla e lo dice")
        }
    }

    static func lightReadings() throws {
        try withStore { store, _ in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            try store.recordLight(300, at: start.addingTimeInterval(900))
            try store.recordLight(120.5, at: start)
            try store.recordLight(4_000, at: start.addingTimeInterval(1_800))
            // The same quarter read again keeps the latest value.
            try store.recordLight(310, at: start.addingTimeInterval(900))
            let all = try store.lightReadings(in: DateInterval(start: start, duration: 1_800))
            try expect(all == [LightReading(timestamp: start, lux: 120.5), LightReading(timestamp: start.addingTimeInterval(900), lux: 310),
                               LightReading(timestamp: start.addingTimeInterval(1_800), lux: 4_000)],
                       "Letture della luce in ordine, estremi inclusi, l'ultima per quarto")
            let inside = try store.lightReadings(in: DateInterval(start: start.addingTimeInterval(1), duration: 900))
            try expect(inside.map(\.lux) == [310], "Solo le letture nell'intervallo")

            // The chart draws one line per run: a night or a missed quarter breaks it.
            let day = { (quarters: Double, lux: Double) in LightReading(timestamp: start.addingTimeInterval(quarters * 900), lux: lux) }
            let readings = [day(0, 10), day(1, 20), day(2.05, 30), day(20, 40), day(22, 50), day(23, 60)]
            let runs = LightReading.runs(readings)
            try expect(runs.map { $0.map(\.lux) } == [[10, 20, 30], [40], [50, 60]],
                       "Letture divise dove manca almeno un quarto d'ora: \(runs.map { $0.map(\.lux) })")
            try expect(LightReading.runs([]).isEmpty, "Nessuna lettura, nessuna linea")
            // Twenty minutes apart is still one line; a second more breaks it.
            let edge = { (seconds: Double) in [LightReading(timestamp: start, lux: 1), LightReading(timestamp: start.addingTimeInterval(seconds), lux: 2)] }
            try expect(LightReading.runs(edge(1_200)).count == 1 && LightReading.runs(edge(1_201)).count == 2,
                       "Linea spezzata solo oltre venti minuti")
        }
    }

    static func withStore(_ body: (HistoryStore, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("termometri-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.sqlite")
        try body(HistoryStore(url: url), url)
    }

    static func reading(_ temperature: Int16 = 2000, humidity: UInt8 = 50,
                        voltage: UInt16 = 3000, at date: Date) throws -> SensorReading {
        let bits = UInt16(bitPattern: temperature)
        return try SensorReading.decode(Data([
            UInt8(truncatingIfNeeded: bits), UInt8(truncatingIfNeeded: bits >> 8), humidity,
            UInt8(truncatingIfNeeded: voltage), UInt8(truncatingIfNeeded: voltage >> 8)
        ]), at: date)
    }

    static func historyPersistence() throws {
        try withStore { store, url in
            let id = UUID()
            let now = Date()
            let measurement = try reading(at: now)
            try store.record(measurement, for: id)
            try store.record(measurement, for: id)
            let reopened = try HistoryStore(url: url)
            let points = try reopened.points(for: id, period: .day, now: now)
            try expect(points.count == 1 && points[0].sampleCount == 1, "Salvataggio su disco senza duplicati alla migrazione")
            try expect(abs(points[0].batteryVoltage - 3) < 0.0001, "Tensione della batteria conservata")
            let other = try reopened.points(for: UUID(), period: .day, now: now)
            try expect(other.isEmpty, "Storici separati per termometro")
        }
    }

    static func historyDateBounds() throws {
        try withStore { store, _ in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let now = calendar.date(from: DateComponents(year: 2024, month: 3, day: 1, hour: 12))!
            let start = HistoryPeriod.year.startDate(relativeTo: now, calendar: calendar)
            try expect(calendar.component(.year, from: start) == 2023, "Dodici mesi di calendario")
            try expect(now.timeIntervalSince(start) == 366 * 86400, "Anno bisestile incluso")
            for period in HistoryPeriod.allCases {
                let id = UUID()
                let boundary = period.startDate(relativeTo: now, calendar: calendar)
                for time in [boundary.addingTimeInterval(-1), boundary, now, now.addingTimeInterval(1)] {
                    try store.record(reading(at: time), for: id)
                }
                let points = try store.points(for: id, period: period, now: now, calendar: calendar)
                try expect(points.reduce(0) { $0 + $1.sampleCount } == 2, "Confini inclusivi e dati futuri esclusi: \(period)")
            }
        }
    }

    static func historyAggregation() throws {
        try withStore { store, _ in
            let id = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000) // Exact hour.
            try store.record(reading(2000, humidity: 40, voltage: 3000, at: now.addingTimeInterval(-7200)), for: id)
            try store.record(reading(2400, humidity: 60, voltage: 2800, at: now.addingTimeInterval(-6300)), for: id)
            try store.record(reading(1800, humidity: 70, voltage: 2600, at: now.addingTimeInterval(-3600)), for: id)
            let raw = try store.points(for: id, period: .day, now: now)
            try expect(raw.count == 3, "Tutte le letture originali nelle 24 ore")
            let hourly = try store.points(for: id, period: .month, now: now)
            try expect(hourly.count == 2 && hourly[0].sampleCount == 2, "Raggruppamento orario")
            try expect(abs(hourly[0].temperature - 22) < 0.001, "Media oraria della temperatura")
            try expect(abs(hourly[0].humidity - 50) < 0.001, "Media oraria dell’umidità")
            try expect(abs(hourly[0].batteryVoltage - 2.9) < 0.0001, "Media oraria della batteria")
            let daily = try store.points(for: id, period: .year, now: now)
            try expect(daily.reduce(0) { $0 + $1.sampleCount } == 3, "Le medie giornaliere conservano il numero di letture")
        }
    }

    static func dailyTemperatureExtremes() throws {
        try withStore { store, _ in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
            func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
                calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour, minute: minute))!
            }
            // March 29 is a 23-hour local day. Midnight must belong to March 30.
            let id = UUID()
            let other = UUID()
            let now = date(30, 12)
            for (temperature, timestamp): (Int16, Date) in [
                (600, date(27, 8)), (1000, date(29, 0)), (2200, date(29, 23, 59)),
                (800, date(30, 0)), (1400, date(30, 11)), (3000, date(30, 13))
            ] {
                try store.record(reading(temperature, at: timestamp), for: id)
            }
            try store.record(reading(-100, at: date(30, 9)), for: other)
            let days = try store.dailyTemperatures(for: id, days: 3, now: now, calendar: calendar)
            try expect(days.map(\.day) == [date(29, 0), date(30, 0)], "Giorni locali, con assenze e confini rispettati")
            try expect(days.map(\.segment) == [0, 0], "Un vuoto prima del primo giorno con letture non interrompe la banda")
            try expect(days.map(\.minimum) == [10, 8] && days.map(\.maximum) == [22, 14], "Estremi delle letture reali")
            let withGap = try store.dailyTemperatures(for: id, days: 4, now: now, calendar: calendar)
            try expect(withGap.map(\.day) == [date(27, 0), date(29, 0), date(30, 0)] && withGap.map(\.segment) == [0, 1, 1],
                       "Un giorno senza letture interrompe la banda")
            let today = try store.dailyTemperatures(for: id, days: 1, now: now, calendar: calendar)
            try expect(today.count == 1 && today.first?.minimum == 8 && today.first?.maximum == 14,
                       "La lista mostra solo gli estremi di oggi")
            let start = HistoryPeriod.month.startDate(relativeTo: now, calendar: calendar)
            try expect(start == calendar.date(byAdding: .day, value: -29, to: date(30, 0)), "30 date di calendario inclusa oggi")
        }
    }

    static func periodTemperatureExtremes() throws {
        try withStore { store, _ in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
            let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 10))!
            let start = HistoryPeriod.month.startDate(relativeTo: now, calendar: calendar)
            let id = UUID()
            let empty = try store.temperatureExtremes(for: id, period: .month, now: now, calendar: calendar)
            try expect(empty == nil, "Nessun estremo senza letture")
            for (temperature, timestamp): (Int16, Date) in [
                (-900, start.addingTimeInterval(-1)), (4000, now.addingTimeInterval(1)),
                (-250, start), (-250, start.addingTimeInterval(3600)),
                (2700, now.addingTimeInterval(-7200)), (2700, now.addingTimeInterval(-3600)), (1200, now)
            ] {
                try store.record(reading(temperature, at: timestamp), for: id)
            }
            try store.record(reading(-3000, at: now.addingTimeInterval(-3600)), for: UUID())
            let extremes = try store.temperatureExtremes(for: id, period: .month, now: now, calendar: calendar)
            try expect(extremes?.minimum.temperature == -2.5 && extremes?.maximum.temperature == 27,
                       "Estremi delle letture reali nel periodo, altri sensori esclusi")
            try expect(extremes?.minimum.timestamp == start, "Confine iniziale incluso e, a parità, la lettura più vecchia")
            try expect(extremes?.maximum.timestamp == now.addingTimeInterval(-7200), "A parità di massima, la lettura più vecchia")
            let edge = UUID()
            try store.record(reading(1900, at: now), for: edge)
            try store.record(reading(2500, at: now.addingTimeInterval(1)), for: edge)
            let edgeExtremes = try store.temperatureExtremes(for: edge, period: .month, now: now, calendar: calendar)
            try expect(edgeExtremes?.maximum.temperature == 19 && edgeExtremes?.maximum.timestamp == now,
                       "Confine finale incluso e letture future escluse")
        }
    }

    static func isolatedDays() throws {
        try withStore { store, _ in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
            func date(_ day: Int, _ hour: Int) -> Date {
                calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour))!
            }
            let id = UUID()
            for day in [25, 27, 28, 30] { try store.record(reading(at: date(day, 9)), for: id) }
            let days = try store.dailyTemperatures(for: id, days: 6, now: date(30, 12), calendar: calendar)
            try expect(days.map(\.segment) == [0, 1, 1, 2], "Tratti separati dai giorni senza letture")
            try expect(days.isolatedDays.map(\.day) == [date(25, 0), date(30, 0)],
                       "Un giorno tra due vuoti è isolato, due giorni consecutivi no")
        }
    }

    static func periodCalendarDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
        func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
        }
        // March 29, 2026 is a 23-hour local day.
        try expect(HistoryPeriod.month.calendarDays(relativeTo: date(2026, 3, 30), calendar: calendar) == 30,
                   "30 giorni di calendario inclusa oggi")
        try expect(HistoryPeriod.year.calendarDays(relativeTo: date(2026, 3, 30), calendar: calendar) == 365,
                   "12 mesi dal primo giorno intero a oggi")
        try expect(HistoryPeriod.year.calendarDays(relativeTo: date(2024, 3, 30), calendar: calendar) == 366,
                   "Anno bisestile incluso")
        try expect(HistoryPeriod.day.calendarDays(relativeTo: date(2026, 3, 30), calendar: calendar) == 1,
                   "Le 24 ore contengono un solo giorno intero")
    }

    static func thermalScale() throws {
        func close(_ a: (red: Double, green: Double, blue: Double), _ hex: (Double, Double, Double)) -> Bool {
            abs(a.red - hex.0 / 255) < 0.001 && abs(a.green - hex.1 / 255) < 0.001 && abs(a.blue - hex.2 / 255) < 0.001
        }
        try expect(close(ThermalScale.rgb(at: -20), (0x4A, 0x7F, 0xD6)) && close(ThermalScale.rgb(at: 0), (0x4A, 0x7F, 0xD6)),
                   "Sotto lo zero il colore resta quello del gelo")
        try expect(close(ThermalScale.rgb(at: 32), (0xCF, 0x3F, 0x33)) && close(ThermalScale.rgb(at: 50), (0xCF, 0x3F, 0x33)),
                   "Da 32 gradi in su il colore resta quello torrido")
        try expect(close(ThermalScale.rgb(at: 15), (0x62, 0xB3, 0x6F)), "Le temperature di casa partono dal verde")
        try expect(close(ThermalScale.rgb(at: 12.5), (Double(0x3F + 0x62) / 2, Double(0xA7 + 0xB3) / 2, Double(0xB5 + 0x6F) / 2)),
                   "Tra due soglie il colore è interpolato")
    }

    static func todayRangePosition() throws {
        try expect(TodayRange.position(of: 9, minimum: 6, maximum: 12) == 0.5, "Posizione proporzionale nella giornata")
        try expect(TodayRange.position(of: 4, minimum: 6, maximum: 12) == 0 && TodayRange.position(of: 20, minimum: 6, maximum: 12) == 1,
                   "Valori fuori dall'intervallo restano sulla barra")
        try expect(TodayRange.position(of: 7, minimum: 7, maximum: 7) == 0.5, "Minima uguale alla massima: indicatore al centro")
    }

    static func menuBarTemperature() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func sensor(_ placement: SensorPlacement?, temperature: Int16, age: TimeInterval) throws -> SensorSnapshot {
            var snapshot = SensorSnapshot(id: UUID(), name: "LYWSD03MMC",
                                          measurement: try reading(temperature, at: now.addingTimeInterval(-age)))
            snapshot.placement = placement
            return snapshot
        }
        let indoor = try sensor(.indoor, temperature: 2100, age: 60)
        let unplaced = try sensor(nil, temperature: 2200, age: 60)
        let staleOutdoor = try sensor(.outdoor, temperature: 500, age: SamplingPolicy.staleInterval)
        let outdoor = try sensor(.outdoor, temperature: 940, age: 60)
        let otherOutdoor = try sensor(.outdoor, temperature: 1200, age: 60)
        try expect([indoor, unplaced, outdoor, otherOutdoor].menuBarReading(at: now)?.temperature == 9.4,
                   "Nella barra la temperatura del sensore esterno in evidenza, il primo")
        try expect([indoor, staleOutdoor, outdoor].menuBarReading(at: now) == nil,
                   "Nessun valore vecchio nella barra, anche se un altro esterno è aggiornato")
        try expect([indoor, unplaced].menuBarReading(at: now) == nil, "Solo l'icona senza sensori esterni")
    }

    static func batteryReplacement() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func sensor(voltage: UInt16, age: TimeInterval) throws -> SensorSnapshot {
            SensorSnapshot(id: UUID(), name: "LYWSD03MMC",
                           measurement: try reading(voltage: voltage, at: now.addingTimeInterval(-age)))
        }
        let silentLow = try sensor(voltage: 2510, age: SamplingPolicy.staleInterval)
        try expect(silentLow.needsBatteryReplacement(lastCheckFailed: true, at: now),
                   "Sensore muto con batteria sotto la soglia: allarme")
        try expect(!silentLow.needsBatteryReplacement(lastCheckFailed: false, at: now),
                   "Nessun allarme se non c'è stato un controllo fallito")
        let silentAtThreshold = try sensor(voltage: 2520, age: SamplingPolicy.staleInterval)
        try expect(!silentAtThreshold.needsBatteryReplacement(lastCheckFailed: true, at: now), "Alla soglia esatta nessun allarme")
        let answeringLow = try sensor(voltage: 2300, age: 60)
        try expect(!answeringLow.needsBatteryReplacement(lastCheckFailed: true, at: now),
                   "Nessun allarme finché il sensore risponde, anche al freddo")
        try expect(!SensorSnapshot(id: UUID(), name: "LYWSD03MMC").needsBatteryReplacement(lastCheckFailed: true, at: now),
                   "Nessun allarme senza misure")
    }

    static func quarterHourRefresh() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
        func local(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0, month: Int = 12) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute, second: second))!
        }
        try expect(SamplingPolicy.nextRefresh(after: local(4, 10, 7, 30)) == local(4, 10, 15), "Prossimo quarto d'ora")
        try expect(SamplingPolicy.nextRefresh(after: local(4, 10, 15)) == local(4, 10, 30), "Esattamente su un quarto: il successivo")
        try expect(SamplingPolicy.nextRefresh(after: local(4, 10, 59, 59)) == local(4, 11, 0), "Cambio d'ora")
        try expect(SamplingPolicy.nextRefresh(after: local(4, 23, 50)) == local(5, 0, 0), "Cambio di giorno")
        // On March 29, 2026 local time jumps from 02:00 to 03:00.
        try expect(SamplingPolicy.nextRefresh(after: local(29, 1, 50, month: 3)) == local(29, 3, 0, month: 3), "Cambio dell'ora legale")
        var kathmandu = Calendar(identifier: .gregorian)
        kathmandu.timeZone = TimeZone(identifier: "Asia/Kathmandu")!
        let next = SamplingPolicy.nextRefresh(after: Date(timeIntervalSince1970: 1_800_000_123))
        try expect(kathmandu.component(.minute, from: next) % 15 == 0 && kathmandu.component(.second, from: next) == 0,
                   "Quarti d'ora locali anche con fusi spostati di 45 minuti")
    }

    static func recentCheckSkipsQuarter() throws {
        let quarter = Date(timeIntervalSince1970: 1_800_000_000)
        try expect(SamplingPolicy.runsScheduledCheck(lastCheckStartedAt: nil, at: quarter), "Senza controlli precedenti si parte")
        try expect(!SamplingPolicy.runsScheduledCheck(lastCheckStartedAt: quarter.addingTimeInterval(-449), at: quarter),
                   "Un controllo partito da meno di 7 minuti e mezzo fa salta il quarto d'ora")
        try expect(SamplingPolicy.runsScheduledCheck(lastCheckStartedAt: quarter.addingTimeInterval(-450), at: quarter),
                   "Da 7 minuti e mezzo in su il quarto d'ora parte")
    }

    static func nextScheduledCheckShown() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
        func local(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: hour, minute: minute, second: second))!
        }
        try expect(SamplingPolicy.nextScheduledCheck(after: local(10, 7), lastCheckStartedAt: nil) == local(10, 15),
                   "Senza controlli recenti, il prossimo quarto d'ora")
        try expect(SamplingPolicy.nextScheduledCheck(after: local(10, 10), lastCheckStartedAt: local(10, 10)) == local(10, 30),
                   "Dopo Aggiorna alle 10:10 il controllo delle 10:15 salta: si mostra quello delle 10:30")
        try expect(SamplingPolicy.nextScheduledCheck(after: local(10, 7, 30), lastCheckStartedAt: local(10, 7, 30)) == local(10, 15),
                   "Da 7 minuti e mezzo prima, il quarto d'ora resta")
        try expect(SamplingPolicy.nextScheduledCheck(after: local(10, 15), lastCheckStartedAt: local(10, 15)) == local(10, 30),
                   "Dopo un controllo programmato, il quarto d'ora successivo")
    }

    static func sessionReads() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome")!
        func local(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
        }
        // The quarters stay with the regular check, which reads every thermometer.
        let cases: [(Date, Date, String)] = [
            (local(9, 10, 7, 30), local(9, 10, 10), "Prossimi cinque minuti"),
            (local(9, 10, 10), local(9, 10, 20), "Esattamente su una lettura: la successiva, saltando il quarto d'ora"),
            (local(9, 10, 12), local(9, 10, 20), "Il quarto d'ora resta al controllo di tutti i termometri"),
            (local(9, 10, 20), local(9, 10, 25), "Due letture tra un quarto e l'altro"),
            (local(9, 10, 55), local(9, 11, 5), "Cambio d'ora"),
            (local(9, 23, 57), local(10, 0, 5), "Cambio di giorno")
        ]
        for (date, expected, label) in cases {
            try expect(SamplingPolicy.nextSessionRead(after: date) == expected, label)
        }
        var kathmandu = Calendar(identifier: .gregorian)
        kathmandu.timeZone = TimeZone(identifier: "Asia/Kathmandu")!
        var date = Date(timeIntervalSince1970: 1_800_000_123)
        for _ in 0..<12 {
            date = SamplingPolicy.nextSessionRead(after: date)
            let minute = kathmandu.component(.minute, from: date)
            try expect(minute % 5 == 0 && minute % 15 != 0 && kathmandu.component(.second, from: date) == 0,
                       "Letture ogni cinque minuti locali, fuori dai quarti, anche con fusi spostati di 45 minuti")
        }
    }

    /// A later meter reading becomes a closed session's end counter only if it grew, and never below the start.
    static func heaterSessionSettling() throws {
        try withStore { store, _ in
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let end = start.addingTimeInterval(15 * 60)
            let metered = HeaterSessionRecord.Conditions(energy: 12.5, indoor: nil, outdoor: nil)
            let unknown = HeaterSessionRecord.Conditions(energy: nil, indoor: nil, outdoor: nil)
            // An earlier session on the same outlet, closed with its own counters.
            let earlier = start.addingTimeInterval(-3600)
            try store.openHeaterSession(outletID: "plug_1", sensorID: UUID(), origin: .automatic, at: earlier,
                                        conditions: .init(energy: 10.0, indoor: nil, outdoor: nil))
            try store.closeHeaterSession(outletID: "plug_1", startedAt: earlier, at: earlier.addingTimeInterval(600),
                                         reason: .temperatureReached, conditions: .init(energy: 10.3, indoor: nil, outdoor: nil))
            /// Settles `energy` on `outlet`'s session: whether the row changed, and its end counter afterwards.
            func settle(_ outlet: String, _ energy: Double) throws -> (changed: Bool, end: Double?) {
                let changed = try store.settleHeaterSessionEnergy(outletID: outlet, startedAt: start, energy: energy)
                return (changed, try store.heaterSessions(since: start).first { $0.outletID == outlet }?.end?.energy)
            }
            try store.openHeaterSession(outletID: "plug_1", sensorID: UUID(), origin: .automatic, at: start, conditions: metered)
            let open = try settle("plug_1", 12.7)
            let stillOpen = try store.heaterSessions(since: start)[0]
            try expect(!open.changed && stillOpen.end == nil && stillOpen.endedAt == nil,
                       "Una sessione aperta non prende una lettura finale")
            try store.closeHeaterSession(outletID: "plug_1", startedAt: start, at: end, reason: .quit,
                                         conditions: .init(energy: nil, indoor: 19, outdoor: 6))
            let missing = try settle("plug_1", 12.7)
            try expect(missing.changed && missing.end == 12.7, "La lettura mancante arriva più tardi")
            let grown = try settle("plug_1", 12.72)
            try expect(grown.changed && grown.end == 12.72, "Un contatore salito la sostituisce")
            let same = try settle("plug_1", 12.72)
            let lower = try settle("plug_1", 12.6)
            try expect(!same.changed && !lower.changed && lower.end == 12.72, "Uguale o più basso: nessun cambiamento")
            let before = try store.heaterSessions(since: earlier).first { $0.startedAt == earlier }
            try expect(before?.end?.energy == 10.3 && before?.start.energy == 10.0,
                       "Un'accensione precedente sulla stessa presa resta com'era")
            let closed = try store.heaterSessions(since: start)[0]
            try expect(closed.end?.indoor == 19 && closed.end?.outdoor == 6 && closed.endedAt == end && closed.endReason == .quit,
                       "Il resto della chiusura resta com'era")

            // Below the start (meter reset), without a start counter, or a session never opened: nothing.
            try store.openHeaterSession(outletID: "plug_2", sensorID: UUID(), origin: .manual, at: start, conditions: metered)
            try store.closeHeaterSession(outletID: "plug_2", startedAt: start, at: end, reason: .sleep, conditions: unknown)
            let reset = try settle("plug_2", 3.0)
            try expect(!reset.changed && reset.end == nil, "Un contatore sotto l'inizio non vale")
            let idle = try settle("plug_2", 12.5)
            try expect(idle.changed && idle.end == 12.5, "Uguale all'inizio: zero consumo, valido")
            try store.openHeaterSession(outletID: "plug_3", sensorID: UUID(), origin: .manual, at: start, conditions: unknown)
            try store.closeHeaterSession(outletID: "plug_3", startedAt: start, at: end, reason: .manual, conditions: unknown)
            let unmetered = try settle("plug_3", 13)
            try expect(!unmetered.changed && unmetered.end == nil, "Senza contatore all'inizio non serve la fine")
            let absent = try settle("plug_9", 13)
            try expect(!absent.changed && absent.end == nil, "Nessuna sessione, nessun cambiamento")
        }
    }

    static func heaterSessions() throws {
        try withStore { store, url in
            let sensor = UUID()
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let atStart = HeaterSessionRecord.Conditions(energy: 12.5, indoor: 17.4, outdoor: 6.1)
            try store.openHeaterSession(outletID: "plug_1", sensorID: sensor, origin: .automatic, at: start, conditions: atStart)
            var sessions = try store.heaterSessions(since: start)
            try expect(sessions.count == 1 && sessions[0].endedAt == nil && sessions[0].endReason == nil && sessions[0].end == nil,
                       "Sessione aperta")
            try expect(sessions[0].outletID == "plug_1" && sessions[0].sensorID == sensor && sessions[0].origin == .automatic
                       && sessions[0].startedAt == start && sessions[0].start == atStart, "Dati di inizio conservati")
            try expect(sessions[0].averagePower == nil, "Nessuna potenza media prima della fine")

            // A restart resumes the session: opening it again changes nothing.
            try store.openHeaterSession(outletID: "plug_1", sensorID: UUID(), origin: .manual, at: start,
                                        conditions: .init(energy: 99, indoor: nil, outdoor: nil))
            sessions = try store.heaterSessions(since: start)
            try expect(sessions.count == 1 && sessions[0].sensorID == sensor && sessions[0].start == atStart,
                       "Riaprire la stessa sessione non la duplica né la cambia")

            let end = start.addingTimeInterval(40 * 60)
            let atEnd = HeaterSessionRecord.Conditions(energy: 12.9, indoor: 19.1, outdoor: 5.8)
            try store.closeHeaterSession(outletID: "plug_1", startedAt: start, at: end, reason: .temperatureReached,
                                         conditions: atEnd)
            // A second close, for example after a late reading of the outlet, keeps the first end.
            try store.closeHeaterSession(outletID: "plug_1", startedAt: start, at: end.addingTimeInterval(60), reason: .failsafe,
                                         conditions: .init(energy: 13, indoor: nil, outdoor: nil))
            // Closing a session that was never opened records nothing.
            try store.closeHeaterSession(outletID: "plug_2", startedAt: start, at: end, reason: .manual, conditions: atEnd)

            // A manual session, on an outlet without a meter.
            let manualStart = end.addingTimeInterval(3600)
            let unknown = HeaterSessionRecord.Conditions(energy: nil, indoor: nil, outdoor: nil)
            try store.openHeaterSession(outletID: "plug_1", sensorID: sensor, origin: .manual, at: manualStart, conditions: unknown)
            try store.closeHeaterSession(outletID: "plug_1", startedAt: manualStart, at: manualStart.addingTimeInterval(600),
                                         reason: .manual, conditions: unknown)

            // No average power when the counter went back (meter reset) or no time passed.
            for (outlet, seconds, last) in [("plug_3", 600.0, 12.0), ("plug_4", 0.0, 12.6)] {
                try store.openHeaterSession(outletID: outlet, sensorID: sensor, origin: .manual, at: end,
                                            conditions: .init(energy: 12.5, indoor: nil, outdoor: nil))
                try store.closeHeaterSession(outletID: outlet, startedAt: end, at: end.addingTimeInterval(seconds), reason: .manual,
                                             conditions: .init(energy: last, indoor: nil, outdoor: nil))
            }
            let odd = try store.heaterSessions(since: end).filter { $0.startedAt == end }
            try expect(odd.map(\.outletID) == ["plug_3", "plug_4"] && odd.allSatisfy { $0.endedAt != nil && $0.averagePower == nil },
                       "Potenza media assente se il contatore torna indietro o la durata è zero")

            let reopened = try HistoryStore(url: url)
            sessions = try reopened.heaterSessions(since: start).filter { $0.outletID == "plug_1" }
            try expect(sessions.count == 2, "Due sessioni salvate su disco, \(sessions.count)")
            try expect(sessions[0].endedAt == end && sessions[0].endReason == .temperatureReached && sessions[0].end == atEnd,
                       "Fine della sessione: la prima chiusura resta")
            try expect(abs((sessions[0].averagePower ?? 0) - 600) < 0.001,
                       "0,4 kWh in 40 minuti sono 600 W, \(sessions[0].averagePower ?? -1)")
            try expect(sessions[1].origin == .manual && sessions[1].start == unknown && sessions[1].end == unknown
                       && sessions[1].averagePower == nil, "Sessione manuale senza misuratore")
            let later = try reopened.heaterSessions(since: end.addingTimeInterval(1))
            try expect(later.map(\.startedAt) == [manualStart], "Solo le sessioni iniziate dal momento richiesto")
            let all = try reopened.heaterSessions(since: start.addingTimeInterval(-1))
            try expect(all.map(\.startedAt) == [start, end, end, manualStart], "Dalla più vecchia")
        }
    }

    /// The sessions of one thermometer that touch a window: also those begun before it and those still open.
    static func heaterSessionsOverlapping() throws {
        try withStore { store, _ in
            let studio = UUID()
            let camera = UUID()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            let window = DateInterval(start: t0, duration: 86_400)
            let none = HeaterSessionRecord.Conditions(energy: nil, indoor: nil, outdoor: nil)
            func session(_ sensor: UUID, _ start: TimeInterval, _ end: TimeInterval?, outlet: String = "plug_1") throws {
                let begin = t0.addingTimeInterval(start)
                try store.openHeaterSession(outletID: outlet, sensorID: sensor, origin: .automatic, at: begin, conditions: none)
                if let end {
                    try store.closeHeaterSession(outletID: outlet, startedAt: begin, at: t0.addingTimeInterval(end),
                                                 reason: .temperatureReached, conditions: none)
                }
            }
            try session(studio, -7200, -3600)            // ended before the window
            try session(studio, -600, 0, outlet: "plug_2") // ended exactly at its start
            try session(studio, -3600, 600)              // across its start
            try session(studio, 3600, 4500)              // inside
            try session(camera, 3600, 4500, outlet: "plug_3") // another thermometer
            try session(studio, 80_000, nil)             // still open
            try session(studio, 86_400, 87_000)          // begun exactly at its end
            let found = try store.heaterSessions(for: studio, overlapping: window)
            try expect(found.map { $0.startedAt.timeIntervalSince(t0) } == [-3600, 3600, 80_000],
                       "Solo le accensioni del termometro che toccano la finestra, dalla più vecchia: \(found.map { $0.startedAt.timeIntervalSince(t0) })")
            let other = try store.heaterSessions(for: camera, overlapping: window)
            try expect(other.count == 1, "Ogni termometro le sue")
        }
    }

    static let italian = Locale(identifier: "it_IT")

    /// Bands cut to the window, open sessions up to now but not past the hub's safety scene, energy only when whole.
    static func heaterActivity() throws {
        try withStore { store, _ in
            let sensor = UUID()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            let window = DateInterval(start: t0, duration: 86_400)
            let now = window.end
            let limit: TimeInterval = 65 * 60
            func session(_ start: TimeInterval, _ end: TimeInterval?, energy: (Double?, Double?) = (nil, nil),
                         outlet: String = "plug_1") throws {
                let begin = t0.addingTimeInterval(start)
                try store.openHeaterSession(outletID: outlet, sensorID: sensor, origin: .automatic, at: begin,
                                            conditions: .init(energy: energy.0, indoor: nil, outdoor: nil))
                if let end {
                    try store.closeHeaterSession(outletID: outlet, startedAt: begin, at: t0.addingTimeInterval(end),
                                                 reason: .temperatureReached,
                                                 conditions: .init(energy: energy.1, indoor: nil, outdoor: nil))
                }
            }
            func activity() throws -> HeaterActivity {
                HeaterActivity(sessions: try store.heaterSessions(for: sensor, overlapping: window), window: window,
                               now: now, openLimit: limit)
            }
            let empty = try activity()
            try expect(empty == HeaterActivity(sessions: [], window: window, now: now, openLimit: limit)
                       && empty.periods.isEmpty && empty.count == 0 && empty.energy == nil && empty.summary(locale: italian) == nil,
                       "Nessuna accensione: nessuna fascia e nessun riepilogo")

            // This morning's two sessions: 18 and 15 minutes, 0,238 and 0,201 kWh.
            try session(1000, 1000 + 18 * 60, energy: (0.0, 0.238))
            try session(4000, 4000 + 15 * 60, energy: (0.254, 0.455))
            var result = try activity()
            try expect(result.periods == [DateInterval(start: t0.addingTimeInterval(1000), duration: 18 * 60),
                                          DateInterval(start: t0.addingTimeInterval(4000), duration: 15 * 60)],
                       "Una fascia per accensione: \(result.periods)")
            try expect(result.count == 2 && result.duration == 33 * 60, "Due accensioni, 33 minuti")
            try expect(abs((result.energy ?? 0) - 0.439) < 0.000_001, "Energia sommata, \(result.energy ?? -1)")
            try expect(result.summary(locale: italian) == "Termoventilatore acceso per 33 min in 2 accensioni · 0,44 kWh",
                       "Riepilogo: \(result.summary(locale: italian) ?? "-")")
            try expect(result.summary(locale: Locale(identifier: "en_US"))?.hasSuffix("· 0.44 kWh") == true,
                       "I kWh seguono la lingua del Mac")

            // A session without a meter: time still counts, the energy is no longer known.
            try session(8000, 8000 + 60 * 60, outlet: "plug_2")
            result = try activity()
            try expect(result.count == 3 && result.duration == 93 * 60 && result.energy == nil
                       && result.summary(locale: italian) == "Termoventilatore acceso per 1 h 33 min in 3 accensioni",
                       "Senza contatore niente kWh: \(result.summary(locale: italian) ?? "-")")
        }
        try withStore { store, _ in
            let sensor = UUID()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            let window = DateInterval(start: t0, duration: 86_400)
            let limit: TimeInterval = 65 * 60
            let metered = HeaterSessionRecord.Conditions(energy: 1.0, indoor: nil, outdoor: nil)
            // Across the start of the window: the band and the minutes are cut, the energy cannot be.
            try store.openHeaterSession(outletID: "plug_1", sensorID: sensor, origin: .manual, at: t0.addingTimeInterval(-600),
                                        conditions: metered)
            try store.closeHeaterSession(outletID: "plug_1", startedAt: t0.addingTimeInterval(-600), at: t0.addingTimeInterval(300),
                                         reason: .manual, conditions: .init(energy: 1.2, indoor: nil, outdoor: nil))
            // Still open and running now.
            try store.openHeaterSession(outletID: "plug_1", sensorID: sensor, origin: .automatic, at: t0.addingTimeInterval(3600),
                                        conditions: metered)
            // Open but forgotten long ago: drawn only up to the safety scene's switch-off.
            try store.openHeaterSession(outletID: "plug_2", sensorID: sensor, origin: .automatic, at: t0.addingTimeInterval(-3600),
                                        conditions: metered)
            let now = t0.addingTimeInterval(3600 + 20 * 60)
            let result = HeaterActivity(sessions: try store.heaterSessions(for: sensor, overlapping: window), window: window,
                                        now: now, openLimit: limit)
            // The cut session and the forgotten one cover the same five minutes: one band, counted once.
            try expect(result.periods == [DateInterval(start: t0, duration: 5 * 60),
                                          DateInterval(start: t0.addingTimeInterval(3600), duration: 20 * 60)],
                       "Tagliate alla finestra, sovrapposte unite, aperta fino a ora, dimenticata fino alla scena: \(result.periods)")
            try expect(result.count == 3 && result.duration == 25 * 60 && result.energy == nil,
                       "Minuti nella finestra contati una volta, energia sconosciuta")
            try expect(result.summary(locale: italian) == "Termoventilatore acceso per 25 min in 3 accensioni",
                       "Riepilogo: \(result.summary(locale: italian) ?? "-")")
            let past = HeaterActivity(sessions: try store.heaterSessions(for: sensor, overlapping: window), window: window,
                                      now: t0.addingTimeInterval(-7200), openLimit: limit)
            try expect(past.periods == [DateInterval(start: t0, duration: 5 * 60)],
                       "Prima delle aperte resta solo quella chiusa: \(past.periods)")
        }
        // One session, one minute and less.
        try withStore { store, _ in
            let sensor = UUID()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            let window = DateInterval(start: t0, duration: 86_400)
            let none = HeaterSessionRecord.Conditions(energy: nil, indoor: nil, outdoor: nil)
            try store.openHeaterSession(outletID: "plug_1", sensorID: sensor, origin: .automatic, at: t0.addingTimeInterval(60),
                                        conditions: none)
            try store.closeHeaterSession(outletID: "plug_1", startedAt: t0.addingTimeInterval(60), at: t0.addingTimeInterval(80),
                                         reason: .presenceLost, conditions: none)
            let result = HeaterActivity(sessions: try store.heaterSessions(for: sensor, overlapping: window), window: window,
                                        now: window.end, openLimit: 3900)
            try expect(result.summary(locale: italian) == "Termoventilatore acceso per meno di 1 min in 1 accensione",
                       "Riepilogo: \(result.summary(locale: italian) ?? "-")")
        }
    }

    /// One case per store: each energy condition alone, the window's edges, the text formats, the headline.
    static func heaterActivityEdges() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let day = DateInterval(start: t0, duration: 86_400)
        // Closed sessions only. Sums are written with a decimal (600.0 + …): the older Swift on the CI reads plain integer sums
        // inside these tuple literals as Int.
        typealias Session = (start: TimeInterval, end: TimeInterval, energy: (Double?, Double?), outlet: String)
        func activity(_ sessions: [Session], window: DateInterval = day, now: Date? = nil) throws -> HeaterActivity {
            var result: HeaterActivity?
            try withStore { store, _ in
                let sensor = UUID()
                for session in sessions {
                    let begin = t0.addingTimeInterval(session.start)
                    try store.openHeaterSession(outletID: session.outlet, sensorID: sensor, origin: .automatic, at: begin,
                                                conditions: .init(energy: session.energy.0, indoor: nil, outdoor: nil))
                    try store.closeHeaterSession(outletID: session.outlet, startedAt: begin, at: t0.addingTimeInterval(session.end),
                                                 reason: .temperatureReached,
                                                 conditions: .init(energy: session.energy.1, indoor: nil, outdoor: nil))
                }
                // A cap far away: the safety switch-off has its own cases below.
                result = HeaterActivity(sessions: try store.heaterSessions(for: sensor, overlapping: window), window: window,
                                        now: now ?? window.end, openLimit: 4 * 3600)
            }
            return result!
        }
        var result = try activity([(-600, 300, (1.0, 1.2), "plug_1")])
        try expect(result.energy == nil && result.summary(locale: italian) == "Termoventilatore acceso per 5 min in 1 accensione",
                   "Cominciata prima della finestra: niente kWh, \(result.summary(locale: italian) ?? "-")")
        result = try activity([(600, 600.0 + 66 * 60, (5.0, 0.1), "plug_1")])
        try expect(result.count == 1 && result.energy == nil, "Contatore tornato indietro: niente kWh")
        result = try activity([(600, 600.0 + 60 * 60, (0.3, 0.3), "plug_1")])
        try expect(result.summary(locale: italian) == "Termoventilatore acceso per 1 h in 1 accensione · 0,00 kWh",
                   "Un’ora esatta, contatore fermo: \(result.summary(locale: italian) ?? "-")")
        result = try activity([(600, 600.0 + 65 * 60 + 40, (1.0, 1.4), "plug_1")])
        try expect(result.summary(locale: italian) == "Termoventilatore acceso per 1 h 6 min in 1 accensione · 0,40 kWh",
                   "Minuti arrotondati, due decimali: \(result.summary(locale: italian) ?? "-")")
        result = try activity([(600, 600.0 + 59 * 60 + 20, (nil, nil), "plug_1")])
        try expect(result.summary(locale: italian) == "Termoventilatore acceso per 59 min in 1 accensione",
                   "Sotto l’ora: \(result.summary(locale: italian) ?? "-")")
        result = try activity([(5000, 5000, (1.0, 1.0), "plug_1")])
        try expect(result.count == 0 && result.periods.isEmpty && result.summary(locale: italian) == nil,
                   "Un’accensione di durata zero non conta")
        let hour = DateInterval(start: t0, duration: 3600)
        result = try activity([(600, 1200, (1.0, 1.1), "plug_1"), (3000, 4000, (1.1, 1.3), "plug_2")], window: hour,
                              now: t0.addingTimeInterval(5000))
        try expect(result.periods == [DateInterval(start: t0.addingTimeInterval(600), duration: 600),
                                      DateInterval(start: t0.addingTimeInterval(3000), duration: 600)] && result.energy == nil,
                   "Tagliata alla fine della finestra, niente kWh: \(result.periods)")
        result = try activity([(3000, 3600, (1.0, 1.25), "plug_1")], window: hour)
        try expect(abs((result.energy ?? 0) - 0.25) < 0.000_001, "Finita esattamente alla fine della finestra: i kWh contano")
        result = try activity([(0, 600, (1.0, 1.1), "plug_1")])
        try expect(abs((result.energy ?? 0) - 0.1) < 0.000_001, "Cominciata esattamente all’inizio della finestra: i kWh contano")
        result = try activity([(0, 600, (nil, 1.2), "plug_1")])
        try expect(result.energy == nil, "Senza lettura all’inizio: niente kWh, non l’intero contatore")
        result = try activity([(0, 600, (0, nil), "plug_1")])
        try expect(result.energy == nil, "Senza lettura alla fine: niente kWh")
        result = try activity([(0, 3600, (nil, nil), "plug_1"), (600, 1200, (nil, nil), "plug_2")])
        try expect(result.periods == [DateInterval(start: t0, duration: 3600)] && result.duration == 3600 && result.count == 2,
                   "Un’accensione dentro un’altra: una fascia, la più lunga: \(result.periods)")
        result = try activity([(0, 600, (nil, nil), "plug_1"), (600, 1200, (nil, nil), "plug_2")])
        try expect(result.periods == [DateInterval(start: t0, duration: 1200)], "Due accensioni che si toccano: una fascia")
        result = try activity([(1000, 2800, (1.0, 1.2), "plug_1"), (1600, 3400, (2.0, 2.3), "plug_2")])
        try expect(result.periods == [DateInterval(start: t0.addingTimeInterval(1000), end: t0.addingTimeInterval(3400))]
                   && result.count == 2 && result.duration == 40 * 60 && abs((result.energy ?? 0) - 0.5) < 0.000_001,
                   "Due prese sovrapposte: una fascia, minuti una volta, kWh di entrambe: \(result.periods)")

        // Sessions in any order: the bands come out sorted.
        try withStore { store, _ in
            let sensor = UUID()
            let none = HeaterSessionRecord.Conditions(energy: nil, indoor: nil, outdoor: nil)
            for (outlet, start) in [("plug_1", 600.0), ("plug_2", 4000.0)] {
                let begin = t0.addingTimeInterval(start)
                try store.openHeaterSession(outletID: outlet, sensorID: sensor, origin: .automatic, at: begin, conditions: none)
                try store.closeHeaterSession(outletID: outlet, startedAt: begin, at: begin.addingTimeInterval(600),
                                             reason: .temperatureReached, conditions: none)
            }
            let reversed = HeaterActivity(sessions: Array(try store.heaterSessions(for: sensor, overlapping: day).reversed()),
                                          window: day, now: day.end, openLimit: 3900)
            try expect(reversed.periods.map { $0.start.timeIntervalSince(t0) } == [600, 4000], "Fasce in ordine: \(reversed.periods)")
        }

        // Every session ends in the chart by the first safety switch-off: scene B after the maximum duration plus five
        // minutes (65 minutes by default, 95 with a 90-minute maximum), or scene C at the end of the window.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        try withStore { store, _ in
            let sensor = UUID()
            try store.openHeaterSession(outletID: "plug_1", sensorID: sensor, origin: .manual, at: t0,
                                        conditions: .init(energy: nil, indoor: nil, outdoor: nil))
            var rule = HeaterRuleConfiguration()
            var forgotten = HeaterActivity(sessions: try store.heaterSessions(for: sensor, overlapping: day), window: day,
                                           now: day.end, rule: rule, calendar: utc)
            try expect(forgotten.duration == 65 * 60, "Aperta per errore: fino alla scena B, \(forgotten.duration)")
            rule.maxOnDuration = 90 * 60
            forgotten = HeaterActivity(sessions: try store.heaterSessions(for: sensor, overlapping: day), window: day,
                                       now: day.end, rule: rule, calendar: utc)
            try expect(forgotten.duration == 95 * 60, "Con la durata massima attuale: \(forgotten.duration)")
        }
        try withStore { store, _ in
            // Closed late, at a wake eight hours on, after a switch-off before the sleep that failed: at 09:00 UTC scene
            // B ends it at 10:05; at 19:30 UTC scene C, at the window's 20:00, comes first.
            let sensor = UUID()
            let none = HeaterSessionRecord.Conditions(energy: nil, indoor: nil, outdoor: nil)
            for (outlet, start) in [("plug_1", 3600.0), ("plug_2", 11.5 * 3600)] {
                let begin = t0.addingTimeInterval(start)
                try store.openHeaterSession(outletID: outlet, sensorID: sensor, origin: .automatic, at: begin, conditions: none)
                try store.closeHeaterSession(outletID: outlet, startedAt: begin, at: begin.addingTimeInterval(8 * 3600),
                                             reason: .sleep, conditions: none)
            }
            let late = HeaterActivity(sessions: try store.heaterSessions(for: sensor, overlapping: day), window: day,
                                      now: day.end, rule: HeaterRuleConfiguration(), calendar: utc)
            try expect(late.periods == [DateInterval(start: t0.addingTimeInterval(3600), duration: 65 * 60),
                                        DateInterval(start: t0.addingTimeInterval(11.5 * 3600), duration: 30 * 60)],
                       "Chiuse in ritardo: fino alla scena B o alla scena C, \(late.periods)")
        }

        // The headline: the summary when there is one; with no session, a line only for the thermometer leading the rule.
        let none = try activity([])
        try expect(none.headline(leadsRule: true, locale: italian) == "Nessuna accensione con questo termometro nelle ultime 24 ore"
                   && none.headline(leadsRule: false, locale: italian) == nil, "Senza accensioni")
        try expect(result.headline(leadsRule: true, locale: italian) == result.summary(locale: italian)
                   && result.headline(leadsRule: false, locale: italian) == result.summary(locale: italian), "Con accensioni, il riepilogo")
    }

    static func historyGaps() throws {
        try withStore { store, _ in
            let id = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            for offset: Double in [-14400, -13500, -3600] {
                try store.record(reading(at: now.addingTimeInterval(offset)), for: id)
            }
            let points = try store.points(for: id, period: .day, now: now)
            try expect(points.count == 3, "Non vengono inventati campioni nei vuoti")
            try expect(points[0].segment == points[1].segment, "Campioni consecutivi collegati")
            try expect(points[1].segment != points[2].segment, "Il grafico interrompe la linea durante le assenze")
        }
    }

    static func historyStorageError() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("termometri-error-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try HistoryStore(url: directory)
            throw TestFailure(description: "Errore di archiviazione ignorato")
        } catch is HistoryStore.StoreError {
            // Opening a directory as a database must fail without replacing it.
        }
    }

    static func sharingPolicy() throws {
        let now = Date()
        var sensor = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
        let sample = try reading(at: now)
        try expect(!PWSConfiguration().allows(sensor, reading: sample, now: now), "Nessuna condivisione senza consenso")
        var configuration = PWSConfiguration(sensorID: sensor.id, stationID: "TEST", isEnabled: true)
        try expect(!configuration.allows(sensor, reading: sample, now: now), "I sensori esistenti non diventano esterni")
        sensor.placement = .outdoor
        try expect(configuration.allows(sensor, reading: sample, now: now), "Solo il riferimento esterno selezionato")
        let other = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
        try expect(!configuration.allows(other, reading: sample, now: now), "Gli altri termometri restano locali")
        try expect(!configuration.allows(sensor, reading: sample, now: now.addingTimeInterval(900)), "Dati vecchi esclusi dalla pubblicazione")
        try expect(!configuration.allows(sensor, reading: sample, now: now.addingTimeInterval(-61)), "Date future non valide escluse")
        configuration.lastObservationAt = now
        try expect(!configuration.allows(sensor, reading: sample, now: now), "Dati già pubblicati non reinviati")
        let restored = try JSONDecoder().decode(SensorSnapshot.self, from: JSONEncoder().encode(sensor))
        try expect(restored.placement == .outdoor, "Posizione persistente")
    }

    static func uploadRequest() throws {
        let date = Date(timeIntervalSince1970: 0)
        let sample = try SensorReading.decode(Data([0xEB, 0x07, 62, 0x33, 0x0B]), at: date)
        let key = "FAKE+KEY&?=%"
        let request = try PWSWeatherClient.request(stationID: "TEST", apiKey: key, reading: sample, now: date)
        let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let fields = Dictionary(uniqueKeysWithValues: url.queryItems!.map { ($0.name, $0.value!) })
        try expect(url.scheme == "https" && url.host == "pwsupdate.pwsweather.com", "Destinazione HTTPS fissa")
        try expect(fields["PASSWORD"] == key && fields["ID"] == "TEST", "Credenziali codificate senza alterazioni")
        try expect(!(url.percentEncodedQuery?.contains("+") ?? true), "Il segno più non diventa uno spazio")
        try expect(fields["tempf"] == "68.49" && fields["humidity"] == "62", "Conversione Fahrenheit e umidità")
        try expect(fields["dateutc"] == "1970-01-01 00:00:00", "Data della misura in UTC")
        try expect(Set(fields.keys) == ["ID", "PASSWORD", "dateutc", "tempf", "humidity", "softwaretype", "action"],
                   "Nome, identificativo Bluetooth, batteria e coordinate non sono inviati")
        do {
            _ = try PWSWeatherClient.request(stationID: "TEST", apiKey: key, reading: sample, now: date.addingTimeInterval(900))
            throw TestFailure(description: "Invio di lettura vecchia consentito")
        } catch is PWSUploadError {}
    }

    static func uploadAcknowledgement() throws {
        try PWSWeatherClient.validateResponse(Data("success\n".utf8), statusCode: 200)
        try PWSWeatherClient.validateResponse(Data("{\"success\":true,\"error\":null}".utf8), statusCode: 200)
        for (code, body) in [(500, "success"), (302, "success"), (200, "ERROR: bad login"),
                             (200, "<html>login</html>"), (200, ""), (200, "{\"success\":false}")] {
            do {
                try PWSWeatherClient.validateResponse(Data(body.utf8), statusCode: code)
                throw TestFailure(description: "Risposta non confermata trattata come successo")
            } catch is PWSUploadError {}
        }
    }
}
