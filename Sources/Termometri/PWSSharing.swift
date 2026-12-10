import Combine
import Foundation
import ThermometerCore

enum WeatherService: String {
    case pwsweather, windy

    var title: String { self == .windy ? "Windy.com" : "PWSweather" }
    var credential: String { self == .windy ? "Password della stazione" : "Chiave API della stazione" }
    var setupURL: URL {
        URL(string: self == .windy ? "https://stations.windy.com/" : "https://www.pwsweather.com/")!
    }
}

@MainActor
final class PWSSharing: ObservableObject {
    @Published private(set) var configuration: PWSConfiguration
    @Published private(set) var isSending = false
    @Published private(set) var message = "Condivisione disattivata."

    private let defaults: UserDefaults
    private let keys: any StationKeyStoring
    private let uploader: any PWSUploading
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var lastAttemptAt: Date?
    let service: WeatherService
    private var preferenceKey: String { "\(service.rawValue).sharing.v1" }

    init(service: WeatherService = .pwsweather, defaults: UserDefaults = .standard,
         keys: (any StationKeyStoring)? = nil, uploader: (any PWSUploading)? = nil) {
        self.service = service
        self.defaults = defaults
        self.keys = keys ?? StationKeychain(service: service)
        self.uploader = uploader ?? (service == .windy ? WindyClient() as any PWSUploading : PWSWeatherClient())
        if let data = defaults.data(forKey: "\(service.rawValue).sharing.v1"),
           let saved = try? JSONDecoder().decode(PWSConfiguration.self, from: data) {
            configuration = saved
        } else {
            configuration = PWSConfiguration()
        }
        if configuration.isEnabled { message = "In attesa della prossima lettura del sensore esterno." }
    }

    @discardableResult
    func saveAndEnable(sensor: SensorSnapshot, stationID: String, apiKey: String) -> Bool {
        let station = stationID.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sensor.placement == .outdoor else {
            message = "La condivisione è disponibile solo per un termometro esterno."
            return false
        }
        guard !station.isEmpty else { message = "Inserisci l’identificativo della stazione \(service.title)."; return false }
        do {
            if key.isEmpty {
                guard let saved = try keys.read(stationID: station), !saved.isEmpty else {
                    message = "Inserisci le credenziali della stazione \(service.title)."
                    return false
                }
            } else {
                try keys.save(key, stationID: station)
            }
        } catch {
            message = StationKeyError.unavailable.localizedDescription
            return false
        }
        cancelPending()
        let sameStation = configuration.stationID == station && configuration.sensorID == sensor.id
        configuration = PWSConfiguration(
            sensorID: sensor.id, stationID: station, isEnabled: true,
            lastSuccessAt: sameStation ? configuration.lastSuccessAt : nil,
            lastObservationAt: sameStation ? configuration.lastObservationAt : nil
        )
        persist()
        message = "Condivisione attiva. Invierò i dati dalla prossima lettura."
        return true
    }

    /// The thermometer the settings menu shows: the user's choice while it is outdoor, else the one last shared while it
    /// is outdoor, else the first outdoor one.
    func proposedSensor(among sensors: [SensorSnapshot], preferring choice: UUID? = nil) -> UUID? {
        let outdoor = sensors.filter { $0.placement == .outdoor }
        for candidate in [choice, configuration.sensorID] {
            if let candidate, outdoor.contains(where: { $0.id == candidate }) { return candidate }
        }
        return outdoor.first?.id
    }

    /// Whether the readings of this thermometer are being shared now.
    func shares(_ sensorID: UUID) -> Bool {
        configuration.isEnabled && configuration.sensorID == sensorID
    }

    func disable() {
        cancelPending()
        configuration.isEnabled = false
        persist()
        message = "Condivisione disattivata."
    }

    func receive(_ reading: SensorReading, from sensor: SensorSnapshot, now: Date = Date()) {
        guard configuration.allows(sensor, reading: reading, now: now),
              lastAttemptAt.map({ reading.timestamp > $0 }) ?? true, !isSending else { return }
        let key: String
        do {
            guard let saved = try keys.read(stationID: configuration.stationID), !saved.isEmpty else {
                message = "Credenziali non trovate. Inseriscile in Impostazioni › \(service.title)."
                return
            }
            key = saved
        } catch {
            message = StationKeyError.unavailable.localizedDescription
            return
        }
        lastAttemptAt = reading.timestamp
        isSending = true
        message = "Invio a \(service.title)…"
        let stationID = configuration.stationID
        let generation = generation
        task = Task { [weak self, uploader] in
            do {
                try Task.checkCancellation()
                try await uploader.upload(stationID: stationID, apiKey: key, reading: reading, now: now)
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.configuration.lastSuccessAt = Date()
                self.configuration.lastObservationAt = reading.timestamp
                self.persist()
                self.message = "Ultimo invio riuscito."
                self.isSending = false
                self.task = nil
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                if case .credentials? = error as? PWSUploadError {
                    self.message = "Controlla identificativo e credenziali della stazione \(self.service.title)."
                } else {
                    self.message = (error as? PWSUploadError)?.localizedDescription ?? PWSUploadError.network.localizedDescription
                }
                self.isSending = false
                self.task = nil
            }
        }
    }

    private func cancelPending() {
        generation = UUID()
        task?.cancel()
        task = nil
        lastAttemptAt = nil
        isSending = false
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: preferenceKey)
        }
    }
}
