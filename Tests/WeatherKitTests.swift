// ABOUTME: Tests of the WeatherKit core: signed token, hourly request, decoded hours, request schedule, history rows
// ABOUTME: Also the chart's time axis with the forecast; no network, keys made on the spot, history in a temporary file
import CryptoKit
import Foundation
import SQLite3
import ThermometerCore

private struct WeatherTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw WeatherTestFailure(description: message) }
}

@main
struct WeatherKitTests {
    static func main() {
        do {
            try credentials()
            try roundedLocation()
            try signedToken()
            try rejectedKeys()
            try hourlyRequest()
            try decodedHours()
            try responseErrors()
            try requestSchedule()
            try storedHours()
            try chartDomain()
            try forecastLine()
            print("11 test meteo superati, nessuna richiesta ad Apple.")
        } catch {
            fputs("Test meteo fallito: \(error)\n", stderr)
            exit(1)
        }
    }

    static let rome = TimeZone(identifier: "Europe/Rome")!

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = rome
        return calendar
    }

    /// 10 December 2026, 16:20:30 in Rome (15:20:30 UTC).
    static let now = Date(timeIntervalSince1970: 1_796_916_030)

    static func base64URLDecoded(_ text: Substring) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64)
    }

    static func json(_ text: Substring) throws -> [String: Any] {
        guard let data = base64URLDecoded(text),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WeatherTestFailure(description: "Parte del token non leggibile")
        }
        return object
    }

    static func credentials() throws {
        let complete = WeatherKitCredentials(teamID: " TEAM123456 ", serviceID: "com.example.weather\n", keyID: "KEY1234567")
        try expect(complete.teamID == "TEAM123456" && complete.serviceID == "com.example.weather", "Spazi tolti dagli identificativi")
        try expect(complete.isComplete, "Tre identificativi: credenziali complete")
        try expect(!WeatherKitCredentials(teamID: "TEAM123456", serviceID: " ", keyID: "KEY1234567").isComplete,
                   "Un identificativo vuoto: credenziali incomplete")
        try expect(!WeatherKitCredentials().isComplete, "Credenziali vuote incomplete")
    }

    static func roundedLocation() throws {
        let location = try unwrap(WeatherKitLocation(latitude: 45.46427, longitude: 9.18951), "Coordinate valide")
        try expect(location.latitude == 45.46 && location.longitude == 9.19, "Coordinate arrotondate a due decimali")
        let nearZero = try unwrap(WeatherKitLocation(latitude: -0.004, longitude: -0.001), "Coordinate vicino a zero")
        try expect(nearZero.latitude.sign == .plus && nearZero.longitude.sign == .plus, "Nessuno zero negativo")
        try expect(WeatherKitLocation(latitude: 91, longitude: 0) == nil, "Latitudine fuori scala rifiutata")
        try expect(WeatherKitLocation(latitude: 0, longitude: -180.5) == nil, "Longitudine fuori scala rifiutata")
        try expect(WeatherKitLocation(latitude: .nan, longitude: 0) == nil, "Coordinate non numeriche rifiutate")
        let decoded = try JSONDecoder().decode(WeatherKitLocation.self, from: JSONEncoder().encode(location))
        try expect(decoded == location, "Posizione salvata e riletta uguale")
    }

    static func signedToken() throws {
        let key = P256.Signing.PrivateKey()
        let parsed = try WeatherKit.privateKey(pem: "\n" + key.pemRepresentation + "\n")
        try expect(parsed.publicKey.rawRepresentation == key.publicKey.rawRepresentation, "Chiave .p8 letta dal PEM")
        let credentials = WeatherKitCredentials(teamID: "TEAM123456", serviceID: "com.example.weather", keyID: "KEY1234567")
        let token = try WeatherKit.token(credentials: credentials, privateKey: parsed, issuedAt: now, lifetime: 3600)
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        try expect(parts.count == 3, "Token in tre parti")
        let header = try json(parts[0])
        try expect(header.count == 3 && header["alg"] as? String == "ES256" && header["kid"] as? String == "KEY1234567"
                   && header["id"] as? String == "TEAM123456.com.example.weather", "Intestazione del token")
        let claims = try json(parts[1])
        try expect(claims.count == 4 && claims["iss"] as? String == "TEAM123456"
                   && claims["sub"] as? String == "com.example.weather", "Dati del token: solo i quattro ammessi")
        try expect((claims["iat"] as? NSNumber)?.int64Value == Int64(now.timeIntervalSince1970)
                   && (claims["exp"] as? NSNumber)?.int64Value == Int64(now.timeIntervalSince1970) + 3600, "Validità di un'ora")
        let signature = try unwrap(base64URLDecoded(parts[2]), "Firma leggibile")
        try expect(signature.count == 64, "Firma ES256 in 64 byte")
        let ecdsa = try P256.Signing.ECDSASignature(rawRepresentation: signature)
        try expect(key.publicKey.isValidSignature(ecdsa, for: Data("\(parts[0]).\(parts[1])".utf8)), "Firma verificata")
        try expect(!token.contains("="), "Base64 senza riempimento")
    }

    static func rejectedKeys() throws {
        for pem in ["", "not a key", P384.Signing.PrivateKey().pemRepresentation,
                    "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----"] {
            do {
                _ = try WeatherKit.privateKey(pem: pem)
                throw WeatherTestFailure(description: "Chiave non valida accettata: \(pem.prefix(30))")
            } catch WeatherKitError.invalidKey {
                // Expected: only a P-256 private key can sign the token.
            }
        }
        let incomplete = WeatherKitCredentials(teamID: "TEAM123456", serviceID: "", keyID: "KEY1234567")
        do {
            _ = try WeatherKit.token(credentials: incomplete, privateKey: P256.Signing.PrivateKey(), issuedAt: now)
            throw WeatherTestFailure(description: "Token firmato con credenziali incomplete")
        } catch WeatherKitError.credentials {
            // Expected.
        }
    }

    static func hourlyRequest() throws {
        let location = try unwrap(WeatherKitLocation(latitude: 45.464, longitude: 9.19), "Coordinate valide")
        let request = WeatherKit.request(location: location, token: "TOKEN", now: now, timeZone: rome)
        let url = try unwrap(request.url, "Indirizzo della richiesta")
        try expect(url.scheme == "https" && url.host == "weatherkit.apple.com"
                   && url.path == "/api/v1/weather/it/45.46/9.19", "Percorso con lingua e coordinate arrotondate")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        try expect(query == ["dataSets": "forecastHourly", "hourlyStart": "2026-12-09T15:00:00Z",
                             "hourlyEnd": "2026-12-11T04:00:00Z", "timezone": "Europe/Rome"],
                   "Ore da 24 ore fa a 12 ore avanti, fuso del Mac: \(query)")
        try expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer TOKEN", "Token nell'intestazione")
        try expect(request.httpMethod == "GET" && !request.httpShouldHandleCookies, "GET senza cookie")
    }

    static let sample = """
        {"forecastHourly": {"name": "HourlyForecast", "metadata": {"expireTime": "2026-12-10T16:20:00Z"}, "hours": [
          {"forecastStart": "2026-12-10T16:00:00Z", "temperature": 9.5, "humidity": 0.8, "cloudCover": 0.25,
           "windSpeed": 7.2, "precipitationAmount": 0.4, "conditionCode": "Cloudy"},
          {"forecastStart": "2026-12-10T15:00:00Z", "temperature": 10.25, "humidity": 0.75, "cloudCover": 1,
           "windSpeed": 5, "precipitationAmount": 0},
          {"forecastStart": "2026-12-10T17:00:00.000Z", "temperature": -1.5, "humidity": 0.9}
        ]}}
        """

    static func decodedHours() throws {
        let hours = try WeatherKit.hours(from: Data(sample.utf8), statusCode: 200)
        try expect(hours.count == 3, "Tre ore lette")
        try expect(hours.map(\.start) == [1_796_914_800, 1_796_918_400, 1_796_922_000].map { Date(timeIntervalSince1970: $0) },
                   "Ore in ordine di tempo, anche con i millisecondi")
        let first = hours[0]
        try expect(first.temperature == 10.25 && first.humidity == 75 && first.cloudCover == 100 && first.windSpeed == 5
                   && first.precipitation == 0, "Unità: °C, umidità e nuvolosità in percentuale, km/h, mm")
        try expect(hours[1].humidity == 80 && hours[1].cloudCover == 25 && hours[1].precipitation == 0.4, "Seconda ora")
        try expect(hours[2].temperature == -1.5 && hours[2].cloudCover == nil && hours[2].windSpeed == nil
                   && hours[2].precipitation == nil, "Dati extra mancanti restano vuoti")
    }

    static func responseErrors() throws {
        let cases: [(Int, String, WeatherKitError)] = [
            (401, #"{"reason": "NOT_ENABLED"}"#, .notEnabled),
            (401, "", .unauthorized),
            (403, "{}", .unauthorized),
            (500, "oops", .httpStatus(500)),
            (200, "not json", .unreadable),
            (200, "{}", .noHours),
            (200, #"{"forecastHourly": {"hours": []}}"#, .noHours),
            (200, #"{"forecastHourly": {"hours": [{"forecastStart": "yesterday", "temperature": 1, "humidity": 0.5}]}}"#, .unreadable)
        ]
        for (status, body, expected) in cases {
            do {
                _ = try WeatherKit.hours(from: Data(body.utf8), statusCode: status)
                throw WeatherTestFailure(description: "Risposta \(status) \(body) accettata")
            } catch let error as WeatherKitError {
                try expect(error == expected, "Risposta \(status) \(body): \(error) invece di \(expected)")
            }
        }
        try expect(WeatherKitError.notEnabled.localizedDescription.contains("App Services"),
                   "L'errore NOT_ENABLED dice dove spuntare WeatherKit")
    }

    static func requestSchedule() throws {
        func at(_ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: hour, minute: minute))!
        }
        try expect(WeatherKit.isDue(now: at(16, 20), lastSuccessAt: nil, lastAttemptAt: nil, calendar: calendar),
                   "Mai riuscita: subito")
        try expect(!WeatherKit.isDue(now: at(16, 59), lastSuccessAt: at(16, 5), lastAttemptAt: at(16, 5), calendar: calendar),
                   "Riuscita in quest'ora: si aspetta l'ora piena")
        try expect(WeatherKit.isDue(now: at(17, 0), lastSuccessAt: at(16, 5), lastAttemptAt: at(16, 5), calendar: calendar),
                   "Ora piena: di nuovo")
        try expect(!WeatherKit.isDue(now: at(17, 14), lastSuccessAt: at(16, 5), lastAttemptAt: at(17, 0), calendar: calendar),
                   "Fallita alle 17:00: non prima del quarto d'ora dopo")
        try expect(WeatherKit.isDue(now: at(17, 15), lastSuccessAt: at(16, 5), lastAttemptAt: at(17, 0), calendar: calendar),
                   "Fallita alle 17:00: di nuovo alle 17:15")
        try expect(WeatherKit.isDue(now: at(16, 20), lastSuccessAt: at(18, 0), lastAttemptAt: nil, calendar: calendar),
                   "Orologio tornato indietro: l'ultima riuscita nel futuro non blocca le richieste")
        try expect(!WeatherKit.isDue(now: at(16, 20), lastSuccessAt: at(18, 0), lastAttemptAt: at(16, 16), calendar: calendar),
                   "Orologio tornato indietro: una richiesta per quarto d'ora")
    }

    static func storedHours() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("weatherkit-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let location = try unwrap(WeatherKitLocation(latitude: 45.46, longitude: 9.19), "Coordinate valide")
        let hour = { (offset: Double) in Date(timeIntervalSince1970: 1_796_914_800 + offset * 3600) }
        let first = (0..<3).map { WeatherHour(start: hour(Double($0)), temperature: 10 + Double($0), humidity: 70,
                                              cloudCover: 50, windSpeed: 3, precipitation: 0) }
        do {
            let store = try HistoryStore(url: url)
            try store.saveWeatherHours(first, location: location, fetchedAt: hour(0.5))
            let updated = [WeatherHour(start: hour(2), temperature: 8, humidity: 90, cloudCover: nil, windSpeed: nil,
                                       precipitation: nil),
                           WeatherHour(start: hour(3), temperature: 7, humidity: 95, cloudCover: 100, windSpeed: 12,
                                       precipitation: 1.5)]
            try store.saveWeatherHours(updated, location: location, fetchedAt: hour(2.5))
            let all = try store.weatherHours(overlapping: DateInterval(start: hour(0), end: hour(3)))
            try expect(all.map(\.temperature) == [10, 11, 8, 7], "Ore sovrascritte dall'ultima richiesta, in ordine")
            try expect(all[2].cloudCover == nil && all[3].precipitation == 1.5, "Dati extra salvati anche vuoti")
            let inside = try store.weatherHours(overlapping: DateInterval(start: hour(1), end: hour(2)))
            try expect(inside.map(\.start) == [hour(1), hour(2)], "Solo le ore dell'intervallo, estremi compresi")
        }
        // A history written by an earlier version, without the weather table, opens and gains it.
        var database: OpaquePointer?
        try expect(sqlite3_open(url.path, &database) == SQLITE_OK, "Storico apribile")
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        try expect(sqlite3_prepare_v2(database, "SELECT hour, latitude, longitude, fetched_at FROM weather_hours ORDER BY hour",
                                      -1, &statement, nil) == SQLITE_OK, "Colonne della tabella meteo")
        defer { sqlite3_finalize(statement) }
        var rows: [(Double, Double, Double, Double)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((sqlite3_column_double(statement, 0), sqlite3_column_double(statement, 1),
                         sqlite3_column_double(statement, 2), sqlite3_column_double(statement, 3)))
        }
        try expect(rows.count == 4 && rows.allSatisfy { $0.1 == 45.46 && $0.2 == 9.19 }, "Posizione salvata in ogni ora")
        try expect(rows.map { $0.3 } == [hour(0.5), hour(0.5), hour(2.5), hour(2.5)].map(\.timeIntervalSince1970),
                   "Ora della richiesta: dice se il valore è una previsione o arrivato dopo")
        try legacyHistoryGainsWeather()
    }

    static func legacyHistoryGainsWeather() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        var database: OpaquePointer?
        try expect(sqlite3_open(url.path, &database) == SQLITE_OK, "Storico vecchio creato")
        let legacy = """
            CREATE TABLE sensor_readings (sensor_id TEXT NOT NULL, recorded_at REAL NOT NULL, temperature REAL NOT NULL,
                humidity INTEGER NOT NULL, battery_voltage REAL NOT NULL, PRIMARY KEY (sensor_id, recorded_at)) WITHOUT ROWID
            """
        try expect(sqlite3_exec(database, legacy, nil, nil, nil) == SQLITE_OK, "Tabella delle letture vecchia")
        sqlite3_close(database)
        let store = try HistoryStore(url: url)
        let location = try unwrap(WeatherKitLocation(latitude: 1, longitude: 2), "Coordinate valide")
        try store.saveWeatherHours([WeatherHour(start: now, temperature: 1, humidity: 2, cloudCover: nil, windSpeed: nil,
                                                precipitation: nil)], location: location, fetchedAt: now)
        let saved = try store.weatherHours(overlapping: DateInterval(start: now, duration: 1))
        try expect(saved.count == 1, "Uno storico senza tabella meteo la riceve all'apertura")
    }

    static func chartDomain() throws {
        let outdoorDay = WeatherKit.chartDomain(period: .day, end: now, forecast: true)
        try expect(outdoorDay.lowerBound == now.addingTimeInterval(-24 * 3600)
                   && outdoorDay.upperBound == now.addingTimeInterval(12 * 3600), "24 ore con il meteo: 12 ore di previsione")
        let indoorDay = WeatherKit.chartDomain(period: .day, end: now, forecast: false)
        try expect(indoorDay.lowerBound == now.addingTimeInterval(-24 * 3600) && indoorDay.upperBound == now,
                   "Senza meteo: fino ad adesso")
        let outdoorMonth = WeatherKit.chartDomain(period: .month, end: now, forecast: true)
        try expect(outdoorMonth.lowerBound == HistoryPeriod.month.startDate(relativeTo: now) && outdoorMonth.upperBound == now,
                   "30 giorni: nessuna previsione anche con il meteo")
    }

    static func forecastLine() throws {
        let hour = { (offset: Double) in Date(timeIntervalSince1970: 1_796_914_800 + offset * 3600) }
        let hours = [0, 1, 2, 4, 5, 7].map {
            WeatherHour(start: hour($0), temperature: 0, humidity: 0, cloudCover: nil, windSpeed: nil, precipitation: nil)
        }
        let line = WeatherKit.line(hours)
        try expect(line.map(\.segment) == [0, 0, 0, 1, 1, 2], "Un'ora mancante interrompe la linea")
        try expect(line.map(\.id) == hours.map(\.start), "Un punto per ora")
        try expect(WeatherKit.line([]).isEmpty, "Nessuna ora, nessuna linea")
    }

    static func unwrap<Value>(_ value: Value?, _ message: String) throws -> Value {
        guard let value else { throw WeatherTestFailure(description: message) }
        return value
    }
}
