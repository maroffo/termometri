// ABOUTME: Tests of the app's Apple Weather object: setup, Keychain key, hourly requests, errors, history writes
// ABOUTME: A fake WeatherKit client and Keychain, preferences in memory, history in a temporary file; no request reaches Apple
import CryptoKit
import Foundation
import SQLite3
import ThermometerCore

private struct WeatherAppTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw WeatherAppTestFailure(description: message) }
}

final class FakeKeys: WeatherKeyStoring {
    var pem: String?
    var failRead = false
    var failSave = false
    var failDelete = false
    var reads = 0
    func read() throws -> String? {
        reads += 1
        if failRead { throw WeatherKeyError.unavailable }
        return pem
    }
    func save(_ pem: String) throws {
        if failSave { throw WeatherKeyError.saveFailed }
        self.pem = pem
    }
    func delete() throws {
        if failDelete { throw WeatherKeyError.deleteFailed }
        pem = nil
    }
}

actor FakeClient: WeatherKitFetching {
    struct Call { let token: String; let location: WeatherKitLocation; let now: Date; let timeZone: TimeZone }
    private(set) var calls: [Call] = []
    /// Requests that have answered or failed, so a test can wait for a late answer instead of sleeping.
    private(set) var completed = 0
    private var failure: Error?
    private var paused = false
    private var gates: [CheckedContinuation<Void, Never>] = []

    func fail(with error: Error?) { failure = error }
    func pause() { paused = true }
    func resume() {
        paused = false
        gates.forEach { $0.resume() }
        gates = []
    }
    var count: Int { calls.count }

    func hours(token: String, location: WeatherKitLocation, now: Date, timeZone: TimeZone) async throws -> [WeatherHour] {
        calls.append(Call(token: token, location: location, now: now, timeZone: timeZone))
        // Only the first call waits: a second one that should never start then fails its check instead of hanging.
        if paused {
            paused = false
            await withCheckedContinuation { gates.append($0) }
        }
        defer { completed += 1 }
        if let failure { throw failure }
        let hour = (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600
        return (-2...2).map { offset in
            WeatherHour(start: Date(timeIntervalSince1970: hour + Double(offset) * 3600), temperature: 10 + Double(offset),
                        humidity: 80, cloudCover: 50, windSpeed: 4, precipitation: 0)
        }
    }
}

final class Clock {
    var now: Date
    init(_ now: Date) { self.now = now }
}

/// The Mac's position as the test wants it, optionally held until released.
@MainActor
final class FakeLocator {
    var result: Result<(latitude: Double, longitude: Double), Error>
    private(set) var calls = 0
    var paused = false
    private var gate: CheckedContinuation<Void, Never>?

    init(_ result: Result<(latitude: Double, longitude: Double), Error>) { self.result = result }

    func locate() async throws -> (latitude: Double, longitude: Double) {
        calls += 1
        if paused {
            paused = false
            await withCheckedContinuation { gate = $0 }
        }
        return try result.get()
    }

    func release() {
        paused = false
        gate?.resume()
        gate = nil
    }
}

private struct LocationFailure: Error, LocalizedError {
    var errorDescription: String? { "localizzazione negata" }
}

private struct OddFailure: Error {}

@main
struct AppleWeatherTests {
    @MainActor
    static func main() async {
        do {
            try await disabledByDefault()
            try await setupAndFirstRequest()
            try await hourlyRequests()
            try await tokenLifetime()
            try await clockBack()
            try await tokenAfterErrors()
            try await failedRequests()
            try await keychainProblems()
            try await disableDuringRequest()
            try await locationDuringRequest()
            try await credentialsDuringRequest()
            try await locationFailure()
            try await oneAtATime()
            try await startAsksWhenDue()
            print("14 test Apple Meteo superati, nessuna richiesta ad Apple, nessun accesso al Portachiavi reale e nessuna preferenza su disco.")
        } catch {
            fputs("Test Apple Meteo fallito: \(error)\n", stderr)
            exit(1)
        }
    }

    static let rome = TimeZone(identifier: "Europe/Rome")!

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = rome
        return calendar
    }

    static func at(_ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: hour, minute: minute, second: second))!
    }

    static let milan = WeatherKitLocation(latitude: 45.46, longitude: 9.19)

    struct Fixture {
        let weather: AppleWeather
        let keys: FakeKeys
        let client: FakeClient
        let clock: Clock
        let locator: FakeLocator
        let defaults: MemoryDefaults
        let store: HistoryStore
        let url: URL
    }

    @MainActor
    static func withWeather(location: Result<(latitude: Double, longitude: Double), Error> = .success((45.46427, 9.18951)),
                            storeAvailable: Bool = true,
                            _ body: @MainActor (Fixture) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("apple-weather-\(UUID().uuidString).sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let store = try HistoryStore(url: url)
        let keys = FakeKeys()
        let client = FakeClient()
        let clock = Clock(at(16, 20))
        let locator = FakeLocator(location)
        let defaults = MemoryDefaults()
        let weather = AppleWeather(defaults: defaults, environment: environment(keys: keys, client: client, clock: clock,
                                                                                 locator: locator,
                                                                                 store: storeAvailable ? store : nil))
        try await body(Fixture(weather: weather, keys: keys, client: client, clock: clock, locator: locator,
                               defaults: defaults, store: store, url: url))
    }

    @MainActor
    static func environment(keys: FakeKeys, client: FakeClient, clock: Clock, locator: FakeLocator,
                            store: HistoryStore?) -> AppleWeather.Environment {
        AppleWeather.Environment(client: client, keys: keys, locate: { try await locator.locate() }, store: { store },
                                 now: { clock.now }, timeZone: rome, calendar: calendar)
    }

    /// Another object on the same preferences and Keychain, as after a restart.
    @MainActor
    static func restart(_ fixture: Fixture) -> AppleWeather {
        AppleWeather(defaults: fixture.defaults,
                     environment: environment(keys: fixture.keys, client: fixture.client, clock: fixture.clock,
                                              locator: FakeLocator(.success((0, 0))), store: fixture.store))
    }

    @MainActor
    static func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw WeatherAppTestFailure(description: "Condizione non raggiunta in 3 s")
    }

    static func claims(of token: String) throws -> [String: Any] {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { throw WeatherAppTestFailure(description: "Token non in tre parti") }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WeatherAppTestFailure(description: "Dati del token non leggibili")
        }
        return object
    }

    /// Credentials, key and position, then the first request, answered at 16:20 with a token issued then.
    @MainActor
    static func enable(_ fixture: Fixture) async throws {
        try check(fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation), "Chiave accettata")
        await fixture.weather.locate()
        try check(fixture.weather.saveAndEnable(teamID: "TEAM123456", serviceID: "com.example.weather", keyID: "KEY1234567"),
                  "Attivazione con tutto pronto")
        try await waitUntil { await fixture.client.completed == 1 && !fixture.weather.isFetching }
    }

    /// A forced request at the clock's time; returns its token.
    @MainActor
    static func requestNow(_ fixture: Fixture) async throws -> String {
        let before = await fixture.client.count
        await fixture.weather.refresh()
        let calls = await fixture.client.calls
        try check(calls.count == before + 1, "Richiesta forzata partita")
        return calls[calls.count - 1].token
    }

    /// The request times written to the history, read straight from the file.
    static func fetchedAt(_ fixture: Fixture) throws -> [Double] {
        var database: OpaquePointer?
        guard sqlite3_open(fixture.url.path, &database) == SQLITE_OK else { throw WeatherAppTestFailure(description: "Storico") }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT DISTINCT fetched_at FROM weather_hours ORDER BY fetched_at", -1,
                                 &statement, nil) == SQLITE_OK else { throw WeatherAppTestFailure(description: "Query") }
        defer { sqlite3_finalize(statement) }
        var values: [Double] = []
        while sqlite3_step(statement) == SQLITE_ROW { values.append(sqlite3_column_double(statement, 0)) }
        return values
    }

    @MainActor
    static func disabledByDefault() async throws {
        try await withWeather { fixture in
            await fixture.weather.tick()
            await fixture.weather.refresh()
            let count = await fixture.client.count
            try check(count == 0 && !fixture.weather.configuration.isEnabled, "Nessuna richiesta senza attivazione")
            try check(!fixture.weather.hasKey && fixture.weather.message == "Meteo disattivato.", "Stato iniziale")
        }
    }

    @MainActor
    static func setupAndFirstRequest() async throws {
        try await withWeather { fixture in
            let weather = fixture.weather
            try check(!weather.saveAndEnable(teamID: "TEAM123456", serviceID: "", keyID: "KEY1234567"), "Services ID mancante")
            try check(weather.message.contains("Services ID"), "Spiega cosa manca: \(weather.message)")
            try check(!weather.saveAndEnable(teamID: "TEAM123456", serviceID: "com.example.weather", keyID: "KEY1234567"),
                      "Senza chiave non si attiva")
            try check(weather.message.contains(".p8"), "Chiede il file .p8: \(weather.message)")
            try check(!weather.importKey(pem: P384.Signing.PrivateKey().pemRepresentation) && fixture.keys.pem == nil,
                      "Una chiave non P-256 non arriva nel Portachiavi")
            let pem = P256.Signing.PrivateKey().pemRepresentation
            try check(weather.importKey(pem: "\n\(pem)\n  ") && weather.hasKey, "Chiave nel Portachiavi")
            try check(fixture.keys.pem == pem.trimmingCharacters(in: .whitespacesAndNewlines), "Salvata senza spazi intorno")
            try check(!weather.saveAndEnable(teamID: "TEAM123456", serviceID: "com.example.weather", keyID: "KEY1234567"),
                      "Senza posizione non si attiva")
            try check(weather.message.contains("posizione"), "Chiede la posizione: \(weather.message)")
            await weather.locate()
            try check(weather.configuration.location == milan && weather.message == "Posizione salvata.",
                      "Posizione del Mac arrotondata e salvata")
            try check(restart(fixture).configuration.location == milan, "Posizione salvata nelle preferenze")
            var count = await fixture.client.count
            try check(count == 0, "Nessuna richiesta prima dell'attivazione")
            try check(weather.saveAndEnable(teamID: " TEAM123456 ", serviceID: "com.example.weather", keyID: "KEY1234567"),
                      "Attivazione")
            try await waitUntil { await fixture.client.completed == 1 && !weather.isFetching }
            let call = await fixture.client.calls[0]
            let claims = try claims(of: call.token)
            try check(claims["iss"] as? String == "TEAM123456" && claims["sub"] as? String == "com.example.weather",
                      "Token del team e del Services ID")
            try check((claims["exp"] as? NSNumber)?.intValue == (claims["iat"] as? NSNumber).map { $0.intValue + 3600 },
                      "Token valido un'ora")
            try check(call.location == milan && call.now == at(16, 20) && call.timeZone == rome,
                      "Richiesta per la posizione salvata, con il fuso del Mac")
            let written = try fetchedAt(fixture)
            try check(written == [at(16, 20).timeIntervalSince1970], "Ora della richiesta nello storico")
            let stored = try fixture.store.weatherHours(startingIn: DateInterval(start: at(14, 0), end: at(18, 0)))
            try check(stored.map(\.temperature) == [8, 9, 10, 11, 12], "Ore scritte nello storico")
            try check(weather.revision == 1 && weather.configuration.lastSuccessAt == at(16, 20), "Revisione e ultima riuscita")
            try check(weather.message.contains("5 ore") && weather.message.contains(at(16, 20).formatted(date: .omitted, time: .shortened)),
                      "Dice quante ore sono arrivate e a che ora: \(weather.message)")
            let saved = String(data: fixture.defaults.data(forKey: AppleWeather.preferenceKey) ?? Data(), encoding: .utf8) ?? ""
            try check(saved.contains("TEAM123456") && !saved.contains("PRIVATE KEY") && !saved.contains(call.token),
                      "Identificativi nelle preferenze, chiave e token no")
            let restored = restart(fixture)
            try check(restored.configuration == weather.configuration && restored.hasKey, "Configurazione ripresa al riavvio")
            try check(restored.message == "Meteo attivo.", "Al riavvio dice che il meteo è attivo")
            await restored.tick()
            count = await fixture.client.count
            try check(count == 1, "Riavvio nella stessa ora: nessuna richiesta in più")
            restored.disable()
            weather.disable()
        }
    }

    @MainActor
    static func hourlyRequests() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            let reads = fixture.keys.reads
            fixture.clock.now = at(16, 59)
            await fixture.weather.tick()
            var count = await fixture.client.count
            try check(count == 1, "Nella stessa ora nessuna richiesta")
            fixture.clock.now = at(17, 0)
            await fixture.weather.tick()
            count = await fixture.client.count
            var calls = await fixture.client.calls
            try check(count == 2 && calls[1].token == calls[0].token && fixture.keys.reads == reads,
                      "Ora piena: richiesta con lo stesso token, senza rileggere il Portachiavi")
            fixture.clock.now = at(18, 0)
            await fixture.weather.tick()
            calls = await fixture.client.calls
            try check(calls.count == 3 && calls[2].token != calls[1].token && fixture.keys.reads == reads + 1,
                      "Token scaduto: rifatto con la chiave riletta")
            try check(fixture.weather.revision == 3, "Una revisione per ogni scrittura")
            fixture.weather.disable()
            let restarted = restart(fixture)
            try check(!restarted.configuration.isEnabled, "Disattivato resta disattivato dopo un riavvio")
            fixture.clock.now = at(19, 0)
            await restarted.tick()
            count = await fixture.client.count
            try check(count == 3, "Dopo il riavvio, disattivato non chiede nulla")
            fixture.locator.result = .success((41.9028, 12.4964))
            await fixture.weather.locate()
            count = await fixture.client.count
            try check(count == 3 && fixture.weather.message == "Posizione salvata.",
                      "Con il meteo spento la nuova posizione si salva senza chiedere nulla")
        }
    }

    /// A token lasts an hour and is made again when five minutes or less are left: at 55 minutes exactly.
    @MainActor
    static func tokenLifetime() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            let first = await fixture.client.calls[0].token
            let reads = fixture.keys.reads
            fixture.clock.now = at(17, 14, 59)
            let reused = try await requestNow(fixture)
            try check(reused == first && fixture.keys.reads == reads, "A 54:59 dallo stesso token, nessuna rilettura")
            fixture.clock.now = at(17, 15)
            let renewed = try await requestNow(fixture)
            try check(renewed != first && fixture.keys.reads == reads + 1, "A 55:00 un token nuovo, con la chiave riletta")
            fixture.weather.disable()
        }
    }

    /// A token issued in the future of the clock (the clock went back) is not reused.
    @MainActor
    static func clockBack() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            let reads = fixture.keys.reads
            fixture.clock.now = at(16, 10)
            let token = try await requestNow(fixture)
            let claims = try claims(of: token)
            try check(fixture.keys.reads == reads + 1
                      && (claims["iat"] as? NSNumber)?.doubleValue == at(16, 10).timeIntervalSince1970,
                      "Orologio indietro: token nuovo con l'ora attuale")
            fixture.weather.disable()
        }
    }

    /// Apple refusing the token makes a new one at the next request; a network error keeps it.
    @MainActor
    static func tokenAfterErrors() async throws {
        for (error, renewed) in [(WeatherKitError.unauthorized, true), (.notEnabled, true), (.network, false),
                                 (.httpStatus(500), false)] {
            try await withWeather { fixture in
                try await enable(fixture)
                await fixture.client.fail(with: error)
                fixture.clock.now = at(16, 30)
                _ = try await requestNow(fixture)
                await fixture.client.fail(with: nil)
                let reads = fixture.keys.reads
                fixture.clock.now = at(16, 45)
                _ = try await requestNow(fixture)
                try check(fixture.keys.reads == reads + (renewed ? 1 : 0),
                          "Dopo \(error) il token \(renewed ? "si rifà" : "resta")")
                fixture.weather.disable()
            }
        }
    }

    @MainActor
    static func failedRequests() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            await fixture.client.fail(with: WeatherKitError.notEnabled)
            fixture.clock.now = at(17, 0)
            await fixture.weather.tick()
            try check(fixture.weather.message.contains("App Services"), "NOT_ENABLED spiegato: \(fixture.weather.message)")
            fixture.clock.now = at(17, 14)
            await fixture.weather.tick()
            var count = await fixture.client.count
            try check(count == 2, "Dopo un errore niente richieste nello stesso quarto d'ora")
            await fixture.client.fail(with: WeatherKitError.network)
            fixture.clock.now = at(17, 15)
            await fixture.weather.tick()
            count = await fixture.client.count
            try check(count == 3, "Quarto d'ora dopo: di nuovo")
            try check(fixture.weather.message == WeatherKitError.network.localizedDescription, "Rete assente spiegata")
            await fixture.client.pause()
            fixture.clock.now = at(17, 29, 59)
            let slow = Task { await fixture.weather.refresh() }
            try await waitUntil { await fixture.client.count == 4 }
            fixture.clock.now = at(17, 30, 1)
            await fixture.weather.tick()
            count = await fixture.client.count
            try check(count == 4, "Una richiesta che passa il quarto d'ora non ne fa partire un'altra")
            await fixture.client.resume()
            await slow.value
            await fixture.client.fail(with: OddFailure())
            fixture.clock.now = at(17, 45)
            await fixture.weather.tick()
            try check(fixture.weather.message == WeatherKitError.network.localizedDescription,
                      "Un errore imprevisto si spiega come rete assente")
            try check(fixture.weather.configuration.lastSuccessAt == at(16, 20) && fixture.weather.revision == 1,
                      "Gli errori non toccano l'ultima riuscita né lo storico")
            fixture.weather.disable()
        }
        try await withWeather { fixture in
            await fixture.client.fail(with: WeatherKitError.network)
            try await enable(fixture)
            try check(restart(fixture).configuration.isEnabled, "Attivo anche se la prima richiesta fallisce, dopo un riavvio")
            fixture.weather.disable()
        }
        try await withWeather(storeAvailable: false) { fixture in
            try await enable(fixture)
            try check(fixture.weather.configuration.lastSuccessAt == nil && fixture.weather.revision == 0,
                      "Senza storico la richiesta non conta come riuscita")
            try check(fixture.weather.message.contains("Storico"), "Storico mancante spiegato: \(fixture.weather.message)")
            fixture.weather.disable()
        }
    }

    @MainActor
    static func keychainProblems() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            fixture.keys.failRead = true
            fixture.clock.now = at(18, 0)
            await fixture.weather.tick()
            var count = await fixture.client.count
            try check(count == 1 && fixture.weather.message.contains("Portachiavi"), "Portachiavi illeggibile spiegato")
            let readsAfterFailure = fixture.keys.reads
            for minute in [1, 14] {
                fixture.clock.now = at(18, minute)
                await fixture.weather.tick()
            }
            try check(fixture.keys.reads == readsAfterFailure,
                      "Dopo un errore del Portachiavi nessuna rilettura nello stesso quarto d'ora")
            fixture.keys.failRead = false
            fixture.keys.pem = nil
            fixture.clock.now = at(18, 15)
            await fixture.weather.tick()
            count = await fixture.client.count
            try check(count == 1 && fixture.weather.message.contains("non è più nel Portachiavi") && !fixture.weather.hasKey
                      && fixture.keys.reads == readsAfterFailure + 1, "Chiave sparita spiegata e segnata, al quarto d'ora dopo")
            fixture.keys.failSave = true
            try check(!fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation)
                      && fixture.weather.message.contains("Portachiavi"), "Salvataggio nel Portachiavi non riuscito")
            fixture.keys.failSave = false
            try check(fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation), "Chiave scelta di nuovo")
            fixture.keys.failDelete = true
            fixture.weather.forgetKey()
            try check(fixture.keys.pem != nil && fixture.weather.hasKey && !fixture.weather.configuration.isEnabled
                      && fixture.weather.message.contains("Accesso Portachiavi"), "Cancellazione non riuscita spiegata")
            fixture.keys.failDelete = false
            fixture.weather.forgetKey()
            try check(fixture.keys.pem == nil && !fixture.weather.hasKey && !fixture.weather.configuration.isEnabled,
                      "Dimentica: chiave cancellata e meteo spento")
        }
        try await withWeather { fixture in
            try await enable(fixture)
            let reads = fixture.keys.reads
            try check(fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation), "Chiave nuova")
            fixture.clock.now = at(16, 30)
            _ = try await requestNow(fixture)
            try check(fixture.keys.reads == reads + 1, "Una chiave nuova firma subito il token seguente")
            fixture.weather.disable()
        }
    }

    /// An answer, or a failure, that arrives after Disattiva changes nothing.
    @MainActor
    static func disableDuringRequest() async throws {
        for failure in [nil, WeatherKitError.unauthorized] {
            try await withWeather { fixture in
                try await enable(fixture)
                await fixture.client.pause()
                await fixture.client.fail(with: failure)
                fixture.clock.now = at(17, 0)
                let tick = Task { await fixture.weather.tick() }
                try await waitUntil { await fixture.client.count == 2 }
                try check(fixture.weather.isFetching, "Richiesta in corso")
                fixture.weather.disable()
                try check(!fixture.weather.isFetching, "Disattivare chiude la richiesta in corso")
                await fixture.client.resume()
                await tick.value
                let stored = try fixture.store.weatherHours(startingIn: DateInterval(start: at(18, 30), end: at(19, 30)))
                try check(stored.isEmpty && fixture.weather.revision == 1 && fixture.weather.configuration.lastSuccessAt == at(16, 20)
                          && fixture.weather.message == "Meteo disattivato.",
                          "La risposta arrivata dopo viene ignorata (\(failure.map { "\($0)" } ?? "riuscita")): \(fixture.weather.message)")
            }
        }
    }

    /// A new position while a request runs: the old answer is dropped and the new place is asked at once.
    @MainActor
    static func locationDuringRequest() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            await fixture.client.pause()
            fixture.clock.now = at(17, 0)
            let tick = Task { await fixture.weather.tick() }
            try await waitUntil { await fixture.client.count == 2 }
            fixture.locator.result = .success((41.9028, 12.4964))
            let locate = Task { await fixture.weather.locate() }
            try await waitUntil { await fixture.client.count == 3 }
            await fixture.client.resume()
            await tick.value
            await locate.value
            let calls = await fixture.client.calls
            let rome = WeatherKitLocation(latitude: 41.9, longitude: 12.5)
            try check(calls[1].location == milan && calls[2].location == rome, "Prima Milano, poi subito Roma")
            try check(fixture.weather.revision == 2 && fixture.weather.configuration.location == rome,
                      "Solo la risposta per Roma finisce nello storico")
            fixture.weather.disable()
        }
    }

    /// New credentials while a request runs: the old answer is dropped and the new identifiers are used at once.
    @MainActor
    static func credentialsDuringRequest() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            await fixture.client.pause()
            fixture.clock.now = at(17, 0)
            let tick = Task { await fixture.weather.tick() }
            try await waitUntil { await fixture.client.count == 2 }
            try check(fixture.weather.saveAndEnable(teamID: "TEAM123456", serviceID: "com.example.other", keyID: "KEY1234567"),
                      "Nuovo Services ID")
            try await waitUntil { await fixture.client.count == 3 }
            await fixture.client.resume()
            await tick.value
            try await waitUntil { await fixture.client.completed == 3 && !fixture.weather.isFetching }
            let calls = await fixture.client.calls
            let subject = try claims(of: calls[2].token)["sub"] as? String
            try check(subject == "com.example.other", "Subito con il nuovo Services ID")
            try check(fixture.weather.revision == 2, "La risposta con i vecchi identificativi non finisce nello storico")
            fixture.weather.disable()
        }
    }

    @MainActor
    static func locationFailure() async throws {
        try await withWeather(location: .failure(LocationFailure())) { fixture in
            await fixture.weather.locate()
            try check(fixture.weather.configuration.location == nil
                      && fixture.weather.message == "Posizione non disponibile: localizzazione negata",
                      "Posizione negata spiegata: \(fixture.weather.message)")
            try check(!fixture.weather.isLocating, "Ricerca della posizione conclusa")
        }
        try await withWeather(location: .success((123, 9))) { fixture in
            await fixture.weather.locate()
            try check(fixture.weather.configuration.location == nil && fixture.weather.message.contains("non valida"),
                      "Coordinate impossibili rifiutate")
        }
    }

    /// Starting asks at once when a request is due, as after a launch in a new hour.
    @MainActor
    static func startAsksWhenDue() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            fixture.clock.now = at(17, 0)
            fixture.weather.start()
            try await waitUntil { await fixture.client.completed == 2 && !fixture.weather.isFetching }
            let calls = await fixture.client.calls
            try check(calls.count == 2 && calls[1].now == at(17, 0), "All'avvio, nell'ora nuova, una richiesta subito")
            fixture.weather.disable()
        }
    }

    /// A second press while the position is being found, or a second request while one runs, starts nothing.
    @MainActor
    static func oneAtATime() async throws {
        try await withWeather { fixture in
            fixture.locator.paused = true
            let first = Task { await fixture.weather.locate() }
            try await waitUntil { fixture.locator.calls == 1 }
            try check(fixture.weather.message == "Cerco la posizione del Mac…", "Dice che sta cercando la posizione")
            await fixture.weather.locate()
            try check(fixture.locator.calls == 1, "Una sola ricerca della posizione alla volta")
            fixture.locator.release()
            await first.value
            try check(fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation), "Chiave")
            await fixture.client.pause()
            try check(fixture.weather.saveAndEnable(teamID: "TEAM123456", serviceID: "com.example.weather",
                                                    keyID: "KEY1234567"), "Attivazione")
            try await waitUntil { await fixture.client.count == 1 }
            try check(fixture.weather.message.hasPrefix("Meteo attivo. Chiedo"), "Dice che sta chiedendo le ore")
            await fixture.weather.refresh()
            let count = await fixture.client.count
            try check(count == 1, "Una sola richiesta alla volta")
            await fixture.client.resume()
            try await waitUntil { await fixture.client.completed == 1 && !fixture.weather.isFetching }
            fixture.weather.disable()
        }
    }
}
