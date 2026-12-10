import Foundation
import ThermometerCore

private struct SharingTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw SharingTestFailure(description: message) }
}

private final class TestKeys: StationKeyStoring {
    var values: [String: String] = [:]
    var readCount = 0
    var fail = false
    func read(stationID: String) throws -> String? {
        readCount += 1
        if fail { throw StationKeyError.unavailable }
        return values[stationID]
    }
    func save(_ key: String, stationID: String) throws {
        if fail { throw StationKeyError.unavailable }
        values[stationID] = key
    }
}

private actor TestUploader: PWSUploading {
    private(set) var count = 0
    private var fail = false
    private var pause = false
    private var gate: CheckedContinuation<Void, Never>?

    func setFailure(_ value: Bool) { fail = value }
    func setPaused(_ value: Bool) { pause = value }
    func resume() { gate?.resume(); gate = nil }
    func upload(stationID: String, apiKey: String, reading: SensorReading, now: Date) async throws {
        count += 1
        if pause { await withCheckedContinuation { gate = $0 } }
        if fail { throw PWSUploadError.network }
    }
}

private final class HTTPStubState: @unchecked Sendable {
    private let lock = NSLock()
    private var status = 200
    private var body = Data("success".utf8)
    private var calls = 0
    func set(status: Int, body: String) {
        lock.lock()
        defer { lock.unlock() }
        self.status = status
        self.body = Data(body.utf8)
    }
    func reply() -> (Int, Data) {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        return (status, body)
    }
    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

private final class PWSHTTPStub: URLProtocol, @unchecked Sendable {
    static let state = HTTPStubState()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, body) = Self.state.reply()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct PWSSharingTests {
    @MainActor
    static func main() async {
        do {
            try await disabledByDefault()
            try await selectedOutdoorSensor()
            try await keychainFailure()
            try await failedUpload()
            try await cancellation()
            try await transport()
            try await windyTransport()
            try await independentDestinations()
            try await proposedSensor()
            print("9 test condivisione superati, nessun invio esterno e nessun accesso al Portachiavi reale.")
        } catch {
            fputs("Test condivisione fallito: \(error)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    private static func withSharing(_ body: @MainActor (PWSSharing, TestKeys, TestUploader, UserDefaults) async throws -> Void) async throws {
        let domain = "TermometriSharingTests.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let keys = TestKeys()
        let uploader = TestUploader()
        let sharing = PWSSharing(defaults: defaults, keys: keys, uploader: uploader)
        try await body(sharing, keys, uploader, defaults)
        sharing.disable()
    }

    static func sample(at date: Date) throws -> SensorReading {
        try SensorReading.decode(Data([0xEB, 0x07, 62, 0x33, 0x0B]), at: date)
    }

    static func outdoor() -> SensorSnapshot {
        var sensor = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
        sensor.placement = .outdoor
        return sensor
    }

    @MainActor
    static func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw SharingTestFailure(description: "Timeout del test asincrono")
    }

    @MainActor
    static func disabledByDefault() async throws {
        try await withSharing { sharing, keys, uploader, _ in
            let now = Date()
            sharing.receive(try sample(at: now), from: outdoor(), now: now)
            await Task.yield()
            let count = await uploader.count
            try check(!sharing.configuration.isEnabled && count == 0 && keys.readCount == 0,
                      "Nessuna rete o lettura di credenziali senza attivazione")
        }
    }

    @MainActor
    static func selectedOutdoorSensor() async throws {
        try await withSharing { sharing, keys, uploader, defaults in
            let now = Date()
            let sensor = outdoor()
            let inside = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
            try check(!sharing.saveAndEnable(sensor: inside, stationID: "TEST", apiKey: "FAKE_SECRET"), "Interni non attivabili")
            try check(sharing.saveAndEnable(sensor: sensor, stationID: " TEST ", apiKey: "FAKE_SECRET"), "Attivazione esplicita")
            var count = await uploader.count
            try check(count == 0, "Attivare non pubblica misure pregresse")
            sharing.receive(try sample(at: now), from: inside, now: now)
            sharing.receive(try sample(at: now), from: outdoor(), now: now)
            sharing.receive(try sample(at: now.addingTimeInterval(-900)), from: sensor, now: now)
            sharing.receive(try sample(at: now), from: sensor, now: now)
            try await waitUntil { !sharing.isSending }
            count = await uploader.count
            try check(count == 1 && sharing.configuration.lastObservationAt == now && sharing.configuration.lastSuccessAt != nil,
                      "Un solo invio del sensore selezionato, confermato")
            sharing.receive(try sample(at: now), from: sensor, now: now)
            count = await uploader.count
            try check(count == 1, "Duplicati già inviati bloccati")
            let data = defaults.data(forKey: "pwsweather.sharing.v1")!
            let json = String(data: data, encoding: .utf8)!
            try check(!json.contains("FAKE_SECRET"), "La chiave non finisce nelle preferenze")
            let restored = PWSSharing(defaults: defaults, keys: keys, uploader: uploader)
            try check(restored.configuration == sharing.configuration, "Configurazione e ultimo invio persistenti")
            restored.disable()
            sharing.disable()
            sharing.receive(try sample(at: now.addingTimeInterval(1)), from: sensor, now: now)
            count = await uploader.count
            try check(count == 1, "Disattivare interrompe gli invii")
        }
    }

    /// Il menu delle impostazioni propone il termometro condiviso finché è esterno, altrimenti il primo esterno.
    @MainActor
    static func proposedSensor() async throws {
        try await withSharing { sharing, _, _, _ in
            let inside = SensorSnapshot(id: UUID(), name: "LYWSD03MMC")
            let first = outdoor()
            let second = outdoor()
            try check(sharing.proposedSensor(among: [inside]) == nil, "Nessun termometro esterno, nessuna proposta")
            try check(sharing.proposedSensor(among: [inside, first, second]) == first.id, "Senza scelta, il primo esterno")
            try check(sharing.saveAndEnable(sensor: second, stationID: "TEST", apiKey: "FAKE_SECRET"), "Attivazione")
            try check(sharing.proposedSensor(among: [inside, first, second]) == second.id, "Il termometro condiviso")
            sharing.disable()
            try check(sharing.proposedSensor(among: [inside, first, second]) == second.id, "Anche a condivisione disattivata")
            var moved = second
            moved.placement = .indoor
            try check(sharing.proposedSensor(among: [inside, first, moved]) == first.id, "Diventato interno: il primo esterno")
            try check(sharing.proposedSensor(among: [inside, first]) == first.id, "Sparito dall’elenco: il primo esterno")
            let third = outdoor()
            try check(sharing.proposedSensor(among: [first, second, third], preferring: third.id) == third.id,
                      "La scelta nel menu resta finché è esterna")
            try check(sharing.proposedSensor(among: [first, moved, third], preferring: moved.id) == first.id,
                      "Scelta diventata interna: si torna alla proposta")
            try check(sharing.proposedSensor(among: [first, second], preferring: third.id) == second.id,
                      "Scelta sparita: il termometro condiviso")
            try check(!sharing.shares(second.id), "Condivisione disattivata: non condivide")
            try check(sharing.saveAndEnable(sensor: second, stationID: "TEST", apiKey: ""), "Riattivazione")
            try check(sharing.shares(second.id) && !sharing.shares(first.id), "Condivide solo il termometro scelto")
        }
    }

    @MainActor
    static func keychainFailure() async throws {
        try await withSharing { sharing, keys, uploader, _ in
            let sensor = outdoor()
            try check(!sharing.saveAndEnable(sensor: sensor, stationID: "TEST", apiKey: ""), "Una chiave mancante non attiva la pubblicazione")
            keys.fail = true
            try check(!sharing.saveAndEnable(sensor: sensor, stationID: "TEST", apiKey: "FAKE_SECRET"), "Errore nel salvataggio non ignorato")
            try check(!sharing.configuration.isEnabled, "Consenso non salvato senza credenziali sicure")
            keys.fail = false
            keys.values["TEST"] = "FAKE_SAVED_SECRET"
            try check(sharing.saveAndEnable(sensor: sensor, stationID: "TEST", apiKey: ""), "Riutilizzo della chiave salvata senza esporla")
            keys.fail = true
            let now = Date()
            sharing.receive(try sample(at: now), from: sensor, now: now)
            let count = await uploader.count
            try check(count == 0 && !sharing.isSending, "Nessun invio se il Portachiavi diventa inaccessibile")
        }
    }

    @MainActor
    static func failedUpload() async throws {
        try await withSharing { sharing, _, uploader, _ in
            let sensor = outdoor()
            let now = Date()
            try check(sharing.saveAndEnable(sensor: sensor, stationID: "TEST", apiKey: "FAKE_SECRET"), "Configurazione del test")
            await uploader.setFailure(true)
            sharing.receive(try sample(at: now), from: sensor, now: now)
            try await waitUntil { !sharing.isSending }
            try check(sharing.configuration.lastSuccessAt == nil && sharing.message.contains("prossima lettura"), "Errore visibile, nessun falso successo")
            await uploader.setFailure(false)
            let later = now.addingTimeInterval(900)
            sharing.receive(try sample(at: later), from: sensor, now: later)
            try await waitUntil { !sharing.isSending }
            let count = await uploader.count
            try check(count == 2 && sharing.configuration.lastObservationAt == later, "Recupero alla successiva lettura senza letture Bluetooth aggiuntive")
        }
    }

    @MainActor
    static func cancellation() async throws {
        try await withSharing { sharing, _, uploader, _ in
            let sensor = outdoor()
            let now = Date()
            _ = sharing.saveAndEnable(sensor: sensor, stationID: "TEST", apiKey: "FAKE_SECRET")
            await uploader.setPaused(true)
            sharing.receive(try sample(at: now), from: sensor, now: now)
            try await waitUntil { await uploader.count == 1 }
            sharing.disable()
            await uploader.resume()
            for _ in 0..<10 { await Task.yield() }
            try check(!sharing.configuration.isEnabled && !sharing.isSending && sharing.configuration.lastSuccessAt == nil,
                      "Una risposta tardiva non riattiva la condivisione o aggiorna lo stato")
        }
    }

    static func transport() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PWSHTTPStub.self]
        let client = PWSWeatherClient(configuration: configuration)
        let now = Date()
        let reading = try sample(at: now)
        PWSHTTPStub.state.set(status: 200, body: "success")
        try await client.upload(stationID: "TEST", apiKey: "FAKE_SECRET", reading: reading, now: now)
        for (status, body) in [(200, "ERROR: rejected"), (503, "success")] {
            PWSHTTPStub.state.set(status: status, body: body)
            do {
                try await client.upload(stationID: "TEST", apiKey: "FAKE_SECRET", reading: reading, now: now)
                throw SharingTestFailure(description: "Errore HTTP non rilevato dal trasporto")
            } catch is PWSUploadError {}
        }
        try check(PWSHTTPStub.state.count() == 3, "Tre richieste intercettate localmente, nessuna rete esterna")
    }

    static func windyTransport() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PWSHTTPStub.self]
        let client = WindyClient(configuration: configuration)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reading = try sample(at: now)
        let request = try WindyClient.request(stationID: "WINDY_TEST", password: "FAKE_SECRET", reading: reading, now: now)
        let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let parameters = Dictionary(uniqueKeysWithValues: url.queryItems!.map { ($0.name, $0.value!) })
        try check(url.scheme == "https" && url.host == "stations.windy.com" && url.path == "/api/v2/observation/update",
                  "Endpoint ufficiale Windy v2")
        try check(request.value(forHTTPHeaderField: "Authorization") == "Bearer FAKE_SECRET", "Password solo nell’header")
        try check(parameters == ["id": "WINDY_TEST", "ts": "1800000000", "temp": "20.27", "rh": "62", "softwaretype": "Termometri"],
                  "Temperatura in Celsius, umidità e ora, senza misure inventate o dati privati")
        PWSHTTPStub.state.set(status: 200, body: "")
        try await client.upload(stationID: "WINDY_TEST", apiKey: "FAKE_SECRET", reading: reading, now: now)
        for status in [302, 401, 429, 503] {
            PWSHTTPStub.state.set(status: status, body: "")
            do {
                try await client.upload(stationID: "WINDY_TEST", apiKey: "FAKE_SECRET", reading: reading, now: now)
                throw SharingTestFailure(description: "Errore Windy non rilevato")
            } catch is PWSUploadError {}
        }
    }

    @MainActor
    static func independentDestinations() async throws {
        try await withSharing { pws, keys, pwsUploader, defaults in
            let windyUploader = TestUploader()
            let windy = PWSSharing(service: .windy, defaults: defaults, keys: keys, uploader: windyUploader)
            let sensor = outdoor()
            let now = Date()
            try check(pws.saveAndEnable(sensor: sensor, stationID: "PWS", apiKey: "FAKE_PWS"), "PWS configurato")
            let reading = try sample(at: now)
            windy.receive(reading, from: sensor, now: now)
            let initialWindyCount = await windyUploader.count
            try check(initialWindyCount == 0, "Windy richiede attivazione separata")
            try check(windy.saveAndEnable(sensor: sensor, stationID: "WINDY", apiKey: "FAKE_WINDY"), "Windy configurato")
            await windyUploader.setFailure(true)
            pws.receive(reading, from: sensor, now: now)
            windy.receive(reading, from: sensor, now: now)
            try await waitUntil { !pws.isSending && !windy.isSending }
            try check(pws.configuration.lastSuccessAt != nil && windy.configuration.lastSuccessAt == nil,
                      "Un errore Windy non blocca PWSweather")
            let restored = PWSSharing(service: .windy, defaults: defaults, keys: keys, uploader: windyUploader)
            try check(restored.configuration.stationID == "WINDY" && pws.configuration.stationID == "PWS", "Preferenze separate")
            windy.disable()
            try check(pws.configuration.isEnabled, "Disattivare Windy non disattiva PWSweather")
        }
    }
}
