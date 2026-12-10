// ABOUTME: Apple Weather for the outdoor charts and the history: configuration, Keychain key, the Mac's position, hourly requests
// ABOUTME: Asks once an hour (after a failure, at the next quarter), writes the hours to the history, says what went wrong
import AppKit
import Foundation
import ThermometerCore

@MainActor
final class AppleWeather: ObservableObject {
    struct Configuration: Codable, Equatable {
        var credentials = WeatherKitCredentials()
        var location: WeatherKitLocation?
        var isEnabled = false
        var lastSuccessAt: Date?
    }

    struct Environment {
        var client: any WeatherKitFetching
        var keys: any WeatherKeyStoring
        /// The Mac's position, asked once when the user presses the button.
        var locate: @MainActor () async throws -> (latitude: Double, longitude: Double)
        var store: @MainActor () -> HistoryStore?
        var now: () -> Date
        var timeZone: TimeZone
        var calendar: Calendar
    }

    static let preferenceKey = "weatherkit.v1"
    /// A token lasts an hour and is made again when tokenMargin (5 minutes) or less of it is left.
    private static let tokenLifetime: TimeInterval = 60 * 60
    private static let tokenMargin: TimeInterval = 5 * 60

    @Published private(set) var configuration: Configuration
    @Published private(set) var message: String
    @Published private(set) var isFetching = false
    @Published private(set) var isLocating = false
    @Published private(set) var hasKey: Bool
    /// Bumped after each write to the history, so the charts reload.
    @Published private(set) var revision = 0

    private let defaults: UserDefaults
    private let environment: Environment
    private var lastAttemptAt: Date?
    private var token: (value: String, credentials: WeatherKitCredentials, issuedAt: Date)?
    private var generation = UUID()
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard, environment: Environment) {
        self.defaults = defaults
        self.environment = environment
        let saved = defaults.data(forKey: Self.preferenceKey)
            .flatMap { try? JSONDecoder().decode(Configuration.self, from: $0) } ?? Configuration()
        configuration = saved
        hasKey = (try? environment.keys.read()) != nil
        message = saved.isEnabled ? "Meteo attivo." : "Meteo disattivato."
    }

    /// Checks every minute and on wake whether a request is due.
    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        Task { await tick() }
    }

    // MARK: Settings

    /// Checks that the text of the .p8 file is a P-256 private key before it reaches the Keychain.
    @discardableResult
    func importKey(pem: String) -> Bool {
        do {
            _ = try WeatherKit.privateKey(pem: pem)
        } catch {
            message = WeatherKitError.invalidKey.localizedDescription
            return false
        }
        do {
            try environment.keys.save(pem.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            message = WeatherKeyError.saveFailed.localizedDescription
            return false
        }
        hasKey = true
        token = nil
        message = "Chiave salvata nel Portachiavi."
        return true
    }

    func locate() async {
        guard !isLocating else { return }
        isLocating = true
        defer { isLocating = false }
        message = "Cerco la posizione del Mac…"
        let coordinate: (latitude: Double, longitude: Double)
        do {
            coordinate = try await environment.locate()
        } catch {
            message = "Posizione non disponibile: \(error.localizedDescription)"
            return
        }
        guard let location = WeatherKitLocation(latitude: coordinate.latitude, longitude: coordinate.longitude) else {
            message = "Posizione non valida. Riprova."
            return
        }
        // A request still running asks for the old place: drop its answer and ask for the new one now.
        cancelPending()
        configuration.location = location
        persist()
        message = "Posizione salvata."
        if configuration.isEnabled { await refresh() }
    }

    @discardableResult
    func saveAndEnable(teamID: String, serviceID: String, keyID: String) -> Bool {
        let credentials = WeatherKitCredentials(teamID: teamID, serviceID: serviceID, keyID: keyID)
        guard credentials.isComplete else {
            message = WeatherKitError.credentials.localizedDescription
            return false
        }
        guard hasKey else {
            message = "Scegli il file .p8 della chiave WeatherKit."
            return false
        }
        guard configuration.location != nil else {
            message = "Premi Usa la posizione del Mac: serve la posizione per chiedere il meteo."
            return false
        }
        cancelPending()
        configuration.credentials = credentials
        configuration.isEnabled = true
        persist()
        token = nil
        message = "Meteo attivo. Chiedo le ore ad Apple…"
        Task { await refresh() }
        return true
    }

    func disable() {
        cancelPending()
        configuration.isEnabled = false
        persist()
        message = "Meteo disattivato."
    }

    /// Turns the weather off and deletes the private key from the Keychain.
    func forgetKey() {
        disable()
        token = nil
        do {
            try environment.keys.delete()
            hasKey = false
            message = "Chiave cancellata dal Portachiavi. Meteo disattivato."
        } catch {
            message = WeatherKeyError.deleteFailed.localizedDescription
        }
    }

    // MARK: Requests

    /// A request when one is due: see WeatherKit.isDue.
    func tick() async {
        guard configuration.isEnabled, !isFetching else { return }
        let now = environment.now()
        guard WeatherKit.isDue(now: now, lastSuccessAt: configuration.lastSuccessAt, lastAttemptAt: lastAttemptAt,
                               calendar: environment.calendar) else { return }
        await fetch(now: now)
    }

    /// A request now, after the settings changed.
    func refresh() async {
        guard configuration.isEnabled, !isFetching else { return }
        await fetch(now: environment.now())
    }

    private func fetch(now: Date) async {
        let credentials = configuration.credentials
        guard credentials.isComplete else {
            message = WeatherKitError.credentials.localizedDescription
            return
        }
        guard let location = configuration.location else {
            message = "Premi Usa la posizione del Mac: serve la posizione per chiedere il meteo."
            return
        }
        lastAttemptAt = now
        let signed: String
        do {
            signed = try currentToken(credentials, now: now)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? WeatherKeyError.unavailable.localizedDescription
            return
        }
        isFetching = true
        let generation = generation
        do {
            let hours = try await environment.client.hours(token: signed, location: location, now: now,
                                                           timeZone: environment.timeZone)
            guard generation == self.generation else { return }
            guard let store = environment.store() else {
                throw HistoryStore.StoreError(description: "Storico non disponibile.")
            }
            try store.saveWeatherHours(hours, location: location, fetchedAt: now)
            configuration.lastSuccessAt = now
            persist()
            revision += 1
            message = "Aggiornato alle \(now.formatted(date: .omitted, time: .shortened)) con \(hours.count) ore di Apple Meteo."
        } catch {
            guard generation == self.generation else { return }
            switch error {
            case let error as WeatherKitError:
                if error == .notEnabled || error == .unauthorized { token = nil }
                message = error.localizedDescription
            case is HistoryStore.StoreError:
                message = "Storico non disponibile: le ore di Apple Meteo non sono state salvate. Riproverò al prossimo quarto d’ora."
            default:
                message = WeatherKitError.network.localizedDescription
            }
        }
        isFetching = false
    }

    /// The token of these credentials while more than the margin is left, else a new one signed with the Keychain's key.
    private func currentToken(_ credentials: WeatherKitCredentials, now: Date) throws -> String {
        if let token, token.credentials == credentials, token.issuedAt <= now,
           now.timeIntervalSince(token.issuedAt) < Self.tokenLifetime - Self.tokenMargin {
            return token.value
        }
        guard let pem = try environment.keys.read() else {
            hasKey = false
            throw MissingKey()
        }
        let value = try WeatherKit.token(credentials: credentials, privateKey: try WeatherKit.privateKey(pem: pem),
                                         issuedAt: now, lifetime: Self.tokenLifetime)
        token = (value, credentials, now)
        return value
    }

    private struct MissingKey: LocalizedError {
        var errorDescription: String? { "La chiave WeatherKit non è più nel Portachiavi: scegli di nuovo il file .p8." }
    }

    private func cancelPending() {
        generation = UUID()
        isFetching = false
        lastAttemptAt = nil
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: Self.preferenceKey)
        }
    }
}
