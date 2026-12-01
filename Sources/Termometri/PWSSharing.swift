import Combine
import Foundation
import ThermometerCore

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
    private let preferenceKey = "pwsweather.sharing.v1"

    init(defaults: UserDefaults = .standard, keys: any StationKeyStoring = StationKeychain(),
         uploader: any PWSUploading = PWSWeatherClient()) {
        self.defaults = defaults
        self.keys = keys
        self.uploader = uploader
        if let data = defaults.data(forKey: preferenceKey),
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
        guard !station.isEmpty else { message = "Inserisci l’identificativo della stazione PWSweather."; return false }
        do {
            if key.isEmpty {
                guard let saved = try keys.read(stationID: station), !saved.isEmpty else {
                    message = "Inserisci la chiave API della stazione PWSweather."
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
                message = "Chiave API non trovata. Inseriscila nelle impostazioni di condivisione."
                return
            }
            key = saved
        } catch {
            message = StationKeyError.unavailable.localizedDescription
            return
        }
        lastAttemptAt = reading.timestamp
        isSending = true
        message = "Invio a PWSweather…"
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
                self.message = (error as? PWSUploadError)?.localizedDescription ?? PWSUploadError.network.localizedDescription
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
