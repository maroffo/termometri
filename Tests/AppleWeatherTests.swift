// ABOUTME: Tests of the app's Apple Weather object: setup, Keychain key, hourly requests, errors, history writes
// ABOUTME: A fake WeatherKit client and Keychain, preferences in memory, history in a temporary file; no request reaches Apple
import CryptoKit
import Foundation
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
    func delete() throws { pem = nil }
}

actor FakeClient: WeatherKitFetching {
    struct Call { let token: String; let location: WeatherKitLocation; let now: Date }
    private(set) var calls: [Call] = []
    private var failure: WeatherKitError?
    private var paused = false
    private var gate: CheckedContinuation<Void, Never>?

    func fail(with error: WeatherKitError?) { failure = error }
    func pause() { paused = true }
    func resume() { paused = false; gate?.resume(); gate = nil }
    var count: Int { calls.count }

    func hours(token: String, location: WeatherKitLocation, now: Date, timeZone: TimeZone) async throws -> [WeatherHour] {
        calls.append(Call(token: token, location: location, now: now))
        if paused { await withCheckedContinuation { gate = $0 } }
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

private struct LocationFailure: Error, LocalizedError {
    var errorDescription: String? { "localizzazione negata" }
}

@main
struct AppleWeatherTests {
    @MainActor
    static func main() async {
        do {
            try await disabledByDefault()
            try await setupAndFirstRequest()
            try await hourlyRequests()
            try await failedRequests()
            try await keychainProblems()
            try await disableDuringRequest()
            try await locationFailure()
            print("7 test Apple Meteo superati, nessuna richiesta ad Apple, nessun accesso al Portachiavi reale e nessuna preferenza su disco.")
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

    static func at(_ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: hour, minute: minute))!
    }

    struct Fixture {
        let weather: AppleWeather
        let keys: FakeKeys
        let client: FakeClient
        let clock: Clock
        let defaults: MemoryDefaults
        let store: HistoryStore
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
        let defaults = MemoryDefaults()
        let weather = AppleWeather(defaults: defaults, environment: environment(keys: keys, client: client, clock: clock,
                                                                                 location: location,
                                                                                 store: storeAvailable ? store : nil))
        try await body(Fixture(weather: weather, keys: keys, client: client, clock: clock, defaults: defaults, store: store))
    }

    @MainActor
    static func environment(keys: FakeKeys, client: FakeClient, clock: Clock,
                            location: Result<(latitude: Double, longitude: Double), Error>,
                            store: HistoryStore?) -> AppleWeather.Environment {
        AppleWeather.Environment(client: client, keys: keys, locate: { try location.get() }, store: { store },
                                 now: { clock.now }, timeZone: rome, calendar: calendar)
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

    /// Credentials, key and position, then the first request.
    @MainActor
    static func enable(_ fixture: Fixture) async throws {
        try check(fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation), "Chiave accettata")
        await fixture.weather.locate()
        try check(fixture.weather.saveAndEnable(teamID: "TEAM123456", serviceID: "com.example.weather", keyID: "KEY1234567"),
                  "Attivazione con tutto pronto")
        try await waitUntil { await fixture.client.count == 1 && !fixture.weather.isFetching }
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
            try check(weather.importKey(pem: pem) && fixture.keys.pem == pem && weather.hasKey, "Chiave nel Portachiavi")
            try check(!weather.saveAndEnable(teamID: "TEAM123456", serviceID: "com.example.weather", keyID: "KEY1234567"),
                      "Senza posizione non si attiva")
            try check(weather.message.contains("posizione"), "Chiede la posizione: \(weather.message)")
            await weather.locate()
            try check(weather.configuration.location == WeatherKitLocation(latitude: 45.46, longitude: 9.19),
                      "Posizione del Mac arrotondata")
            var count = await fixture.client.count
            try check(count == 0, "Nessuna richiesta prima dell'attivazione")
            try check(weather.saveAndEnable(teamID: " TEAM123456 ", serviceID: "com.example.weather", keyID: "KEY1234567"),
                      "Attivazione")
            try await waitUntil { await fixture.client.count == 1 && !weather.isFetching }
            let call = await fixture.client.calls[0]
            let claims = try claims(of: call.token)
            try check(claims["iss"] as? String == "TEAM123456" && claims["sub"] as? String == "com.example.weather",
                      "Token del team e del Services ID")
            try check(call.location == WeatherKitLocation(latitude: 45.46, longitude: 9.19) && call.now == at(16, 20),
                      "Richiesta per la posizione salvata")
            let stored = try fixture.store.weatherHours(overlapping: DateInterval(start: at(14, 0), end: at(18, 0)))
            try check(stored.map(\.temperature) == [8, 9, 10, 11, 12], "Ore scritte nello storico")
            try check(weather.revision == 1 && weather.configuration.lastSuccessAt == at(16, 20), "Revisione e ultima riuscita")
            try check(weather.message.contains("5 ore"), "Dice quante ore sono arrivate: \(weather.message)")
            let saved = String(data: fixture.defaults.data(forKey: AppleWeather.preferenceKey) ?? Data(), encoding: .utf8) ?? ""
            try check(saved.contains("TEAM123456") && !saved.contains("PRIVATE KEY") && !saved.contains(call.token),
                      "Identificativi nelle preferenze, chiave e token no")
            let restored = AppleWeather(defaults: fixture.defaults,
                                        environment: environment(keys: fixture.keys, client: fixture.client, clock: fixture.clock,
                                                                 location: .success((0, 0)), store: fixture.store))
            try check(restored.configuration == weather.configuration && restored.hasKey, "Configurazione ripresa al riavvio")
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
        }
    }

    @MainActor
    static func failedRequests() async throws {
        try await withWeather { fixture in
            try await enable(fixture)
            await fixture.client.fail(with: .notEnabled)
            fixture.clock.now = at(17, 0)
            await fixture.weather.tick()
            try check(fixture.weather.message.contains("App Services"), "NOT_ENABLED spiegato: \(fixture.weather.message)")
            let reads = fixture.keys.reads
            fixture.clock.now = at(17, 14)
            await fixture.weather.tick()
            var count = await fixture.client.count
            try check(count == 2, "Dopo un errore niente richieste nello stesso quarto d'ora")
            await fixture.client.fail(with: .network)
            fixture.clock.now = at(17, 15)
            await fixture.weather.tick()
            count = await fixture.client.count
            try check(count == 3 && fixture.keys.reads == reads + 1, "Quarto d'ora dopo: di nuovo, con un token rifatto")
            try check(fixture.weather.message == WeatherKitError.network.localizedDescription, "Rete assente spiegata")
            try check(fixture.weather.configuration.lastSuccessAt == at(16, 20) && fixture.weather.revision == 1,
                      "Gli errori non toccano l'ultima riuscita né lo storico")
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
            fixture.keys.failRead = false
            fixture.keys.pem = nil
            fixture.clock.now = at(18, 15)
            await fixture.weather.tick()
            count = await fixture.client.count
            try check(count == 1 && fixture.weather.message.contains("non è più nel Portachiavi"), "Chiave sparita spiegata")
            fixture.keys.failSave = true
            try check(!fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation)
                      && fixture.weather.message.contains("Portachiavi"), "Salvataggio nel Portachiavi non riuscito")
            fixture.keys.failSave = false
            try check(fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation), "Chiave scelta di nuovo")
            fixture.weather.forgetKey()
            try check(fixture.keys.pem == nil && !fixture.weather.hasKey && !fixture.weather.configuration.isEnabled,
                      "Dimentica: chiave cancellata e meteo spento")
        }
    }

    @MainActor
    static func disableDuringRequest() async throws {
        try await withWeather { fixture in
            await fixture.client.pause()
            try check(fixture.weather.importKey(pem: P256.Signing.PrivateKey().pemRepresentation), "Chiave")
            await fixture.weather.locate()
            try check(fixture.weather.saveAndEnable(teamID: "TEAM123456", serviceID: "com.example.weather",
                                                    keyID: "KEY1234567"), "Attivazione")
            try await waitUntil { await fixture.client.count == 1 }
            try check(fixture.weather.isFetching, "Richiesta in corso")
            fixture.weather.disable()
            try check(!fixture.weather.isFetching, "Disattivare chiude la richiesta in corso")
            await fixture.client.resume()
            try await Task.sleep(nanoseconds: 50_000_000)
            let stored = try fixture.store.weatherHours(overlapping: DateInterval(start: at(14, 0), end: at(18, 0)))
            try check(stored.isEmpty && fixture.weather.configuration.lastSuccessAt == nil
                      && fixture.weather.message == "Meteo disattivato.", "La risposta arrivata dopo viene ignorata")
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
}
