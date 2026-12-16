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

/// The result of opening the history on another thread.
private final class OpenOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ error: String?) { lock.withLock { value = error } }
    var error: String? { lock.withLock { value } }
}

/// What the fake Apple server answers next, and every request it received.
private final class StubState: @unchecked Sendable {
    enum Reply { case status(Int, String), transportFailure, redirect(toHost: String), notHTTP }
    private let lock = NSLock()
    private var replies: [Reply] = []
    private var requests: [URLRequest] = []
    func reset(_ replies: [Reply]) { lock.withLock { self.replies = replies; requests = [] } }
    func next(for request: URLRequest) -> Reply {
        lock.withLock {
            requests.append(request)
            return replies.isEmpty ? .status(500, "") : replies.removeFirst()
        }
    }
    func recorded() -> [URLRequest] { lock.withLock { requests } }
}

private final class WeatherKitStub: URLProtocol, @unchecked Sendable {
    static let state = StubState()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        switch Self.state.next(for: request) {
        case .transportFailure:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .notHTTP:
            let response = URLResponse(url: request.url!, mimeType: "application/json", expectedContentLength: 2,
                                       textEncodingName: nil)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .status(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let host):
            var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            components.host = host
            var next = request
            next.url = components.url
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": components.url!.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // A refused redirect ends with the 302 itself, which the protocol must still deliver.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

@main
struct WeatherKitTests {
    static func main() async {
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
            try await clientTransport()
            print("12 test meteo superati, nessuna richiesta ad Apple.")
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
        try expect(WeatherKitCredentials(teamID: "T", serviceID: "S", keyID: " KEY \n").keyID == "KEY",
                   "Spazi tolti dall'ID della chiave")
        try expect(!WeatherKitCredentials(teamID: "", serviceID: "S", keyID: "K").isComplete, "Team ID vuoto: incomplete")
        try expect(!WeatherKitCredentials(teamID: "T", serviceID: "S", keyID: "").isComplete, "ID della chiave vuoto: incomplete")
    }

    static func roundedLocation() throws {
        let location = try unwrap(WeatherKitLocation(latitude: 45.46427, longitude: 9.18951), "Coordinate valide")
        try expect(location.latitude == 45.46 && location.longitude == 9.19, "Coordinate arrotondate a due decimali")
        let nearZero = try unwrap(WeatherKitLocation(latitude: -0.004, longitude: -0.001), "Coordinate vicino a zero")
        try expect(nearZero.latitude.sign == .plus && nearZero.longitude.sign == .plus, "Nessuno zero negativo")
        try expect(WeatherKitLocation(latitude: 91, longitude: 0) == nil, "Latitudine fuori scala rifiutata")
        try expect(WeatherKitLocation(latitude: 0, longitude: -180.5) == nil, "Longitudine fuori scala rifiutata")
        try expect(WeatherKitLocation(latitude: .nan, longitude: 0) == nil, "Coordinate non numeriche rifiutate")
        for (latitude, longitude) in [(90.0, 180.0), (-90.0, -180.0)] {
            try expect(WeatherKitLocation(latitude: latitude, longitude: longitude) != nil, "Estremi \(latitude), \(longitude) accettati")
        }
        for (latitude, longitude) in [(90.01, 0.0), (-90.01, 0.0), (0.0, 180.01), (0.0, -180.01)] {
            try expect(WeatherKitLocation(latitude: latitude, longitude: longitude) == nil,
                       "Appena fuori scala rifiutato: \(latitude), \(longitude)")
        }
        let decoded = try JSONDecoder().decode(WeatherKitLocation.self, from: JSONEncoder().encode(location))
        try expect(decoded == location, "Posizione salvata e riletta uguale")
        let unrounded = try JSONDecoder().decode(WeatherKitLocation.self, from: Data(#"{"latitude":45.4567,"longitude":9.1234}"#.utf8))
        try expect(unrounded.latitude == 45.46 && unrounded.longitude == 9.12, "Preferenze modificate a mano: riarrotondate")
        do {
            _ = try JSONDecoder().decode(WeatherKitLocation.self, from: Data(#"{"latitude":123,"longitude":9}"#.utf8))
            throw WeatherTestFailure(description: "Posizione impossibile accettata dalle preferenze")
        } catch is DecodingError {
            // Expected: an edited preference cannot put an impossible position in the request.
        }
        let italian = Locale(identifier: "it_IT")
        try expect(location.formatted(locale: italian) == "45,46° N, 9,19° E", "Posizione scritta in italiano")
        let southWest = try unwrap(WeatherKitLocation(latitude: -33.87, longitude: -70.65), "Coordinate valide")
        try expect(southWest.formatted(locale: italian) == "33,87° S, 70,65° O", "Sud e ovest")
        let round = try unwrap(WeatherKitLocation(latitude: 45.5, longitude: 9), "Coordinate valide")
        try expect(round.formatted(locale: italian) == "45,50° N, 9,00° E", "Sempre due decimali")
        try expect(location.formatted(locale: Locale(identifier: "en_US_POSIX")) == "45.46° N, 9.19° E",
                   "Separatore della lingua scelta")
        let equator = try unwrap(WeatherKitLocation(latitude: 0, longitude: 0), "Coordinate valide")
        try expect(equator.formatted(locale: italian) == "0,00° N, 0,00° E", "Equatore e Greenwich: nord ed est")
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
        // A 64-byte signature in plain base64 almost always has a + or a /: ten tokens make missing both unlikely.
        for _ in 0..<10 {
            let other = try WeatherKit.token(credentials: credentials, privateKey: P256.Signing.PrivateKey(), issuedAt: now)
            try expect(other.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) },
                       "Solo l'alfabeto base64url: \(other)")
        }
        let short = try WeatherKit.token(credentials: credentials, privateKey: parsed, issuedAt: now, lifetime: 1800)
        let shortClaims = try json(short.split(separator: ".")[1])
        try expect((shortClaims["exp"] as? NSNumber)?.int64Value == Int64(now.timeIntervalSince1970) + 1800,
                   "Durata scelta rispettata")
        let standard = try WeatherKit.token(credentials: credentials, privateKey: parsed, issuedAt: now)
        let standardClaims = try json(standard.split(separator: ".")[1])
        try expect((standardClaims["exp"] as? NSNumber)?.int64Value == Int64(now.timeIntervalSince1970) + 3600,
                   "Senza durata: un'ora")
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
        try expect(request.cachePolicy == .reloadIgnoringLocalCacheData && request.timeoutInterval == 20,
                   "Nessuna cache, attesa massima 20 secondi")
        try expect(request.value(forHTTPHeaderField: "User-Agent") == "Termometri/1.2", "Si presenta come Termometri")
        let later = WeatherKit.request(location: location, token: "TOKEN", now: now.addingTimeInterval(20 * 60), timeZone: rome)
        let laterItems = URLComponents(url: later.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        try expect(laterItems.first { $0.name == "hourlyStart" }?.value == "2026-12-09T15:00:00Z",
                   "Alle 16:40 l'ora di partenza resta quella delle 16")
    }

    static let sample = """
        {"forecastHourly": {"name": "HourlyForecast", "metadata": {"expireTime": "2026-12-10T16:20:00Z"}, "hours": [
          {"forecastStart": "2026-12-10T16:00:00Z", "temperature": 9.5, "humidity": 0.8, "cloudCover": 0.25,
           "windSpeed": 7.2, "precipitationAmount": 0.4, "uvIndex": 2, "conditionCode": "Cloudy"},
          {"forecastStart": "2026-12-10T15:00:00Z", "temperature": 10.25, "humidity": 0.75, "cloudCover": 1,
           "windSpeed": 5, "precipitationAmount": 0, "uvIndex": 0},
          {"forecastStart": "2026-12-10T17:00:00.000Z", "temperature": -1.5, "humidity": 0.9}
        ]}}
        """

    static func decodedHours() throws {
        let hours = try WeatherKit.hours(from: Data(sample.utf8), statusCode: 200)
        try expect(hours.count == 3, "Tre ore lette")
        let other = try WeatherKit.hours(from: Data(sample.utf8), statusCode: 203)
        try expect(other.count == 3, "Ogni risposta 2xx si legge")
        try expect(hours.map(\.start) == [1_796_914_800, 1_796_918_400, 1_796_922_000].map { Date(timeIntervalSince1970: $0) },
                   "Ore in ordine di tempo, anche con i millisecondi")
        let first = hours[0]
        try expect(first.temperature == 10.25 && first.humidity == 75 && first.cloudCover == 100 && first.windSpeed == 5
                   && first.precipitation == 0, "Unità: °C, umidità e nuvolosità in percentuale, km/h, mm")
        try expect(hours[1].humidity == 80 && hours[1].cloudCover == 25 && hours[1].precipitation == 0.4, "Seconda ora")
        try expect(first.uvIndex == 0 && hours[1].uvIndex == 2, "Indice UV letto così com'è, zero compreso")
        try expect(hours[2].temperature == -1.5 && hours[2].cloudCover == nil && hours[2].windSpeed == nil
                   && hours[2].precipitation == nil && hours[2].uvIndex == nil, "Dati extra mancanti restano vuoti")
    }

    static func responseErrors() throws {
        let cases: [(Int, String, WeatherKitError)] = [
            (401, #"{"reason": "NOT_ENABLED"}"#, .notEnabled),
            (401, "", .unauthorized),
            (403, #"{"reason": "NOT_ENABLED"}"#, .notEnabled),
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
        try expect(WeatherKitError.httpStatus(503).localizedDescription.contains("503"), "L'errore dice il codice di Apple")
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
        try expect(WeatherKit.isDue(now: at(16, 20), lastSuccessAt: nil, lastAttemptAt: at(18, 0), calendar: calendar),
                   "Orologio tornato indietro: un tentativo nel futuro non blocca le richieste")
        try expect(!WeatherKit.isDue(now: at(16, 30), lastSuccessAt: at(16, 0), lastAttemptAt: at(16, 0), calendar: calendar),
                   "Riuscita esattamente all'ora piena: vale per tutta l'ora")
        // India is 5:30 ahead of UTC: the hour is the local one, not UTC's.
        var kolkata = Calendar(identifier: .gregorian)
        kolkata.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        let local = { (hour: Int, minute: Int) in
            kolkata.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: hour, minute: minute))!
        }
        try expect(!WeatherKit.isDue(now: local(16, 50), lastSuccessAt: local(16, 5), lastAttemptAt: local(16, 5),
                                     calendar: kolkata), "Fuso con la mezz'ora: stessa ora locale, nessuna richiesta")
    }

    static func storedHours() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("weatherkit-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let location = try unwrap(WeatherKitLocation(latitude: 45.46, longitude: 9.19), "Coordinate valide")
        let hour = { (offset: Double) in Date(timeIntervalSince1970: 1_796_914_800 + offset * 3600) }
        // Every field differs from the others, so a column read or written in the wrong place shows.
        let first: [WeatherHour] = [0.0, 1.0, 2.0].map { (offset: Double) -> WeatherHour in
            WeatherHour(start: hour(offset), temperature: 10 + offset, humidity: 70 + offset, cloudCover: 50 + offset,
                        windSpeed: 3 + offset, precipitation: 0.4 + offset, uvIndex: 6 + offset)
        }
        do {
            let store = try HistoryStore(url: url)
            try store.saveWeatherHours(first, location: location, fetchedAt: hour(0.5))
            let updated = [WeatherHour(start: hour(2), temperature: 8, humidity: 90, cloudCover: nil, windSpeed: nil,
                                       precipitation: nil),
                           WeatherHour(start: hour(3), temperature: 7, humidity: 95, cloudCover: 100, windSpeed: 12,
                                       precipitation: 1.5, uvIndex: 0)]
            try store.saveWeatherHours(updated, location: location, fetchedAt: hour(2.5))
            let all = try store.weatherHours(startingIn: DateInterval(start: hour(0), end: hour(3)))
            try expect(all == [first[0], first[1]] + updated, "Ore sovrascritte dall'ultima richiesta, ogni campo al suo posto")
            try expect(all[2].cloudCover == nil && all[2].uvIndex == nil && all[3].precipitation == 1.5 && all[3].uvIndex == 0,
                       "Dati extra salvati anche vuoti")
            let inside = try store.weatherHours(startingIn: DateInterval(start: hour(1), end: hour(2)))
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
        try legacyWeatherGainsUVIndex()
        try concurrentUVIndexMigration()
        try currentHistoryOpensWhileAnotherWrites()
        try failedMigrationLeavesNoLock()
        try failedSaveWritesNothing()
    }

    static func failedSaveWritesNothing() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rollback-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let store = try HistoryStore(url: url)
        let location = try unwrap(WeatherKitLocation(latitude: 1, longitude: 2), "Coordinate valide")
        let good = WeatherHour(start: now, temperature: 1, humidity: 2, cloudCover: nil, windSpeed: nil, precipitation: nil)
        // NaN is stored as NULL, which the table refuses: the second hour fails after the first was written.
        let bad = WeatherHour(start: now.addingTimeInterval(3600), temperature: .nan, humidity: 2, cloudCover: nil,
                              windSpeed: nil, precipitation: nil)
        do {
            try store.saveWeatherHours([good, bad], location: location, fetchedAt: now)
            throw WeatherTestFailure(description: "Ora non valida accettata")
        } catch is HistoryStore.StoreError {
            // Expected.
        }
        let window = DateInterval(start: now, duration: 7200)
        let afterFailure = try store.weatherHours(startingIn: window)
        try expect(afterFailure.isEmpty, "Una richiesta fallita a metà non lascia ore: tutte o nessuna")
        try store.saveWeatherHours([good], location: location, fetchedAt: now)
        let afterRetry = try store.weatherHours(startingIn: window)
        try expect(afterRetry.count == 1, "Dopo l'errore lo storico resta scrivibile")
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
        let saved = try store.weatherHours(startingIn: DateInterval(start: now, duration: 1))
        try expect(saved.count == 1, "Uno storico senza tabella meteo la riceve all'apertura")
    }

    /// A weather table written before the UV index gains the column on opening; its hours stay as they were.
    static func legacyWeatherGainsUVIndex() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-uv-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        var database: OpaquePointer?
        try expect(sqlite3_open(url.path, &database) == SQLITE_OK, "Storico vecchio creato")
        let legacy = """
            CREATE TABLE weather_hours (hour REAL NOT NULL PRIMARY KEY, latitude REAL NOT NULL, longitude REAL NOT NULL,
                temperature REAL NOT NULL, humidity REAL NOT NULL, cloud_cover REAL, wind_speed REAL, precipitation REAL,
                fetched_at REAL NOT NULL) WITHOUT ROWID;
            INSERT INTO weather_hours VALUES (\(now.timeIntervalSince1970), 1, 2, 9.5, 80, 25, 7.2, 0.4, \(now.timeIntervalSince1970));
            """
        try expect(sqlite3_exec(database, legacy, nil, nil, nil) == SQLITE_OK, "Tabella meteo senza indice UV")
        sqlite3_close(database)
        let old = WeatherHour(start: now, temperature: 9.5, humidity: 80, cloudCover: 25, windSpeed: 7.2, precipitation: 0.4)
        let store = try HistoryStore(url: url)
        let kept = try store.weatherHours(startingIn: DateInterval(start: now, duration: 1))
        try expect(kept == [old] && kept[0].uvIndex == nil, "Le ore già salvate restano, senza indice UV")
        let location = try unwrap(WeatherKitLocation(latitude: 1, longitude: 2), "Coordinate valide")
        let next = WeatherHour(start: now.addingTimeInterval(3600), temperature: 8, humidity: 85, cloudCover: nil, windSpeed: nil,
                               precipitation: nil, uvIndex: 3)
        try store.saveWeatherHours([next], location: location, fetchedAt: now)
        // Opening it again finds the column there and leaves everything as it is.
        let reopened = try HistoryStore(url: url)
        let all = try reopened.weatherHours(startingIn: DateInterval(start: now, duration: 3600))
        try expect(all == [old, next], "La colonna nuova si riempie dalle ore successive")
    }

    /// Another process adds the column while this one is opening: this one waits for its lock, then finds the column and
    /// does not add it again.
    static func concurrentUVIndexMigration() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("concurrent-uv-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        // A current history without the column: every other table is there already.
        do { _ = try HistoryStore(url: url) }
        var other: OpaquePointer?
        try expect(sqlite3_open(url.path, &other) == SQLITE_OK, "Seconda connessione")
        defer { sqlite3_close(other) }
        try expect(sqlite3_exec(other, "ALTER TABLE weather_hours DROP COLUMN uv_index", nil, nil, nil) == SQLITE_OK,
                   "Colonna tolta per simulare uno storico vecchio")
        try expect(sqlite3_exec(other, "BEGIN IMMEDIATE; ALTER TABLE weather_hours ADD COLUMN uv_index REAL", nil, nil, nil)
                   == SQLITE_OK, "L'altro processo aggiunge la colonna senza ancora confermare")
        let opened = DispatchSemaphore(value: 0)
        let opening = DispatchSemaphore(value: 0)
        let outcome = OpenOutcome()
        DispatchQueue.global().async {
            opening.signal()
            do {
                _ = try HistoryStore(url: url)
                outcome.set(nil)
            } catch {
                outcome.set(String(describing: error))
            }
            opened.signal()
        }
        // The commit comes well after the open started, and well inside its one-second wait.
        opening.wait()
        Thread.sleep(forTimeInterval: 0.2)
        try expect(sqlite3_exec(other, "COMMIT", nil, nil, nil) == SQLITE_OK, "L'altro processo conferma")
        opened.wait()
        try expect(outcome.error == nil, "Apertura riuscita dopo l'attesa: \(outcome.error ?? "")")
        var statement: OpaquePointer?
        try expect(sqlite3_prepare_v2(other, "SELECT count(*) FROM pragma_table_info('weather_hours') WHERE name = 'uv_index'",
                                      -1, &statement, nil) == SQLITE_OK, "Lettura delle colonne")
        defer { sqlite3_finalize(statement) }
        try expect(sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 1, "Una sola colonna uv_index")
    }

    /// A history with the column opens at once while another connection writes: only a missing column takes the lock.
    static func currentHistoryOpensWhileAnotherWrites() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("busy-uv-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        do { _ = try HistoryStore(url: url) }
        var other: OpaquePointer?
        try expect(sqlite3_open(url.path, &other) == SQLITE_OK, "Seconda connessione")
        defer { sqlite3_close(other) }
        try expect(sqlite3_exec(other, "BEGIN IMMEDIATE; INSERT INTO light_readings VALUES (1, 2)", nil, nil, nil) == SQLITE_OK,
                   "L'altra connessione scrive senza confermare")
        do {
            _ = try HistoryStore(url: url)
        } catch {
            throw WeatherTestFailure(description: "Uno storico aggiornato deve aprirsi anche mentre un altro scrive: \(error)")
        }
        try expect(sqlite3_exec(other, "COMMIT", nil, nil, nil) == SQLITE_OK, "L'altra connessione conferma")
    }

    /// A migration that fails stops the opening and leaves no lock behind: the next writer goes ahead at once.
    static func failedMigrationLeavesNoLock() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("view-uv-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        var other: OpaquePointer?
        try expect(sqlite3_open(url.path, &other) == SQLITE_OK, "Storico preparato")
        defer { sqlite3_close(other) }
        // A view takes the table's place: a column cannot be added to it.
        try expect(sqlite3_exec(other, "PRAGMA journal_mode = WAL; CREATE VIEW weather_hours AS SELECT 1 AS hour", nil, nil, nil)
                   == SQLITE_OK, "Vista al posto della tabella meteo")
        do {
            _ = try HistoryStore(url: url)
            throw WeatherTestFailure(description: "Migrazione impossibile accettata")
        } catch is HistoryStore.StoreError {
            // Expected.
        }
        sqlite3_busy_timeout(other, 0)
        try expect(sqlite3_exec(other, "BEGIN IMMEDIATE; COMMIT", nil, nil, nil) == SQLITE_OK, "Nessun blocco rimasto")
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
        let window = try unwrap(WeatherKit.weatherWindow(period: .day, end: now, isOutdoor: true), "Esterno, 24 ore: ore da leggere")
        try expect(window.start == outdoorDay.lowerBound && window.end == outdoorDay.upperBound,
                   "Le ore lette coprono esattamente l'asse con la previsione")
        try expect(WeatherKit.weatherWindow(period: .day, end: now, isOutdoor: false) == nil, "Interno: nessuna ora")
        try expect(WeatherKit.weatherWindow(period: .month, end: now, isOutdoor: true) == nil, "30 giorni: nessuna ora")
        let hour = { (offset: Double) in
            WeatherHour(start: now.addingTimeInterval(offset * 3600), temperature: 0, humidity: 0, cloudCover: nil,
                        windSpeed: nil, precipitation: nil)
        }
        try expect(WeatherKit.hasForecast([hour(-2), hour(-1), hour(0.5)], after: now), "Un'ora dopo adesso: c'è previsione")
        try expect(!WeatherKit.hasForecast([hour(-2), hour(-1)], after: now), "Solo ore passate: nessuna previsione")
        try expect(!WeatherKit.hasForecast([hour(0)], after: now), "L'ora di adesso non è una previsione")
        try expect(!WeatherKit.hasForecast([], after: now), "Nessuna ora, nessuna previsione")
        let past = [hour(-2), hour(-1)]
        let ahead = past + [hour(1)]
        // Plain booleans, not WeatherLayers values, so a mix-up inside WeatherLayers itself shows.
        let cases: [(HistoryPeriod, Bool, Bool, [WeatherHour], line: Bool, forecast: Bool, String)] = [
            (.day, true, true, ahead, true, true, "Esterno, 24 ore, attivo, con previsione"),
            (.day, true, true, past, true, false, "Solo ore passate: linea senza previsione"),
            (.day, true, true, [hour(-1)], true, false, "Una sola ora: la linea c'è"),
            (.day, true, true, [hour(-1), hour(-0.25), hour(0)], true, false, "Fino ad adesso compreso: nessuna previsione"),
            (.day, true, true, [], false, false, "Nessuna ora: niente"),
            (.day, true, false, ahead, false, false, "Meteo disattivato: niente"),
            (.day, false, true, ahead, false, false, "Interno: niente"),
            (.month, true, true, ahead, false, false, "30 giorni: niente"),
        ]
        for (period, isOutdoor, isEnabled, hours, line, forecast, message) in cases {
            let layers = WeatherKit.layers(period: period, end: now, isOutdoor: isOutdoor, isEnabled: isEnabled, hours: hours)
            try expect(layers.line == line && layers.forecast == forecast, "\(message): \(layers)")
        }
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

    /// The client through a fake server: answers, transport errors, refused redirects, the token's header.
    static func clientTransport() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WeatherKitStub.self]
        let client = WeatherKitClient(configuration: configuration)
        let location = try unwrap(WeatherKitLocation(latitude: 45.46, longitude: 9.19), "Coordinate valide")
        let state = WeatherKitStub.state
        state.reset([.status(200, sample)])
        let hours = try await client.hours(token: "TOKEN", location: location, now: now, timeZone: rome)
        try expect(hours.count == 3, "Risposta letta dal client")
        let sent = state.recorded()
        try expect(sent.count == 1 && sent[0].value(forHTTPHeaderField: "Authorization") == "Bearer TOKEN"
                   && sent[0].url?.host == "weatherkit.apple.com", "Token nell'intestazione, solo verso Apple")
        for (reply, expected) in [(StubState.Reply.transportFailure, WeatherKitError.network),
                                  (.notHTTP, .unreadable),
                                  (.redirect(toHost: "evil.example"), .httpStatus(302)),
                                  (.status(401, #"{"reason":"NOT_ENABLED"}"#), .notEnabled)] {
            state.reset([reply, .status(200, sample)])
            do {
                _ = try await client.hours(token: "TOKEN", location: location, now: now, timeZone: rome)
                throw WeatherTestFailure(description: "Risposta \(reply) accettata")
            } catch let error as WeatherKitError {
                try expect(error == expected, "Risposta \(reply): \(error) invece di \(expected)")
            }
            try expect(state.recorded().compactMap { $0.url?.host } == ["weatherkit.apple.com"],
                       "Nessuna richiesta altrove dopo \(reply)")
        }
    }

    static func unwrap<Value>(_ value: Value?, _ message: String) throws -> Value {
        guard let value else { throw WeatherTestFailure(description: message) }
        return value
    }
}
