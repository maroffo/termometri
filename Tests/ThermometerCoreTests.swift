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
            try historyGaps()
            try historyStorageError()
            try sharingPolicy()
            try uploadRequest()
            try uploadAcknowledgement()
            print("26 test superati.")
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
