// ABOUTME: Keeps the pairing with the DIRIGERA hub, its pinned certificate and the outlet chosen for the heater
// ABOUTME: Host, certificate fingerprint and outlet live in the preferences; the token stays in the Keychain
import Combine
import Foundation
import ThermometerCore

@MainActor
final class DirigeraConnection: ObservableObject {
    @Published private(set) var configuration: DirigeraConfiguration
    @Published private(set) var devices: [DirigeraDevice] = []
    @Published private(set) var isPairing = false
    @Published private(set) var isLoading = false
    @Published private(set) var message: String

    static let clientName = "Termometri"
    private let preferenceKey = "dirigera.v1"
    private let defaults: UserDefaults
    private let tokens: any DirigeraTokenStoring
    private let makeAPI: (String, String?) throws -> any DirigeraAPI
    private let pairingTimeout: TimeInterval
    private let pollInterval: TimeInterval
    private var task: Task<Void, Never>?
    private var generation = UUID()

    init(defaults: UserDefaults = .standard, tokens: (any DirigeraTokenStoring)? = nil,
         makeAPI: ((String, String?) throws -> any DirigeraAPI)? = nil,
         pairingTimeout: TimeInterval = 120, pollInterval: TimeInterval = 2) {
        self.defaults = defaults
        self.tokens = tokens ?? DirigeraKeychain()
        self.makeAPI = makeAPI ?? { host, pin in try DirigeraClient(host: host, pinnedFingerprint: pin) }
        self.pairingTimeout = pairingTimeout
        self.pollInterval = pollInterval
        var saved = DirigeraConfiguration()
        if let data = defaults.data(forKey: "dirigera.v1"),
           let decoded = try? JSONDecoder().decode(DirigeraConfiguration.self, from: data) {
            saved = decoded
        }
        configuration = saved
        message = saved.host.map { "Abbinato al DIRIGERA \($0)." } ?? "Nessun DIRIGERA abbinato."
    }

    var isPaired: Bool { configuration.host != nil && configuration.certificateSHA256 != nil }
    var outlets: [DirigeraDevice] { devices.outlets }
    var outlet: DirigeraDevice? { devices.first { $0.id == configuration.outletID } }
    var meter: DirigeraDevice? { outlet.flatMap { devices.meter(for: $0) } }

    func pair(host: String) {
        let api: any DirigeraAPI
        let validHost: String
        do {
            validHost = try DirigeraClient.validatedHost(host)
            api = try makeAPI(validHost, nil)
        } catch {
            message = Self.describe(error)
            return
        }
        stopTask()
        isPairing = true
        message = "Premi il pulsante sotto il DIRIGERA: hai \(Int(pairingTimeout)) secondi."
        let generation = generation
        let timeout = pairingTimeout
        let pollInterval = pollInterval
        task = Task { [weak self] in
            let credentials: DirigeraCredentials
            do {
                credentials = try await DirigeraPairing.pair(api: api, name: Self.clientName,
                                                             timeout: timeout, pollInterval: pollInterval)
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.isPairing = false
                self.task = nil
                self.message = Self.describe(error)
                return
            }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.isPairing = false
            self.task = nil
            do {
                try self.tokens.save(credentials.token)
            } catch {
                self.message = Self.describe(error)
                return
            }
            let sameHub = self.configuration.host == validHost
            self.configuration = DirigeraConfiguration(host: validHost, certificateSHA256: credentials.certificateSHA256,
                                                       outletID: sameHub ? self.configuration.outletID : nil)
            self.persist()
            self.message = "Abbinato al DIRIGERA \(validHost)."
            self.refresh()
        }
    }

    func cancelPairing() {
        guard isPairing else { return }
        stopTask()
        message = "Abbinamento annullato."
    }

    func refresh() {
        guard isPaired, let host = configuration.host, !isPairing else { return }
        let token: String
        let api: any DirigeraAPI
        do {
            guard let saved = try tokens.read() else {
                message = DirigeraError.unauthorized.errorDescription ?? ""
                return
            }
            token = saved
            api = try makeAPI(host, configuration.certificateSHA256)
        } catch {
            message = Self.describe(error)
            return
        }
        stopTask()
        isLoading = true
        let generation = generation
        task = Task { [weak self] in
            do {
                let devices = try await api.devices(token: token)
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.devices = devices
                self.message = "Abbinato al DIRIGERA \(host)."
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.message = Self.describe(error)
            }
            self?.isLoading = false
            self?.task = nil
        }
    }

    func selectOutlet(_ id: String?) {
        configuration.outletID = id
        persist()
    }

    func forget() {
        stopTask()
        do {
            try tokens.delete()
        } catch {
            message = Self.describe(error)
            return
        }
        configuration = DirigeraConfiguration()
        devices = []
        defaults.removeObject(forKey: preferenceKey)
        message = "Nessun DIRIGERA abbinato."
    }

    private func stopTask() {
        generation = UUID()
        task?.cancel()
        task = nil
        isPairing = false
        isLoading = false
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: preferenceKey)
        }
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? LocalizedError, let text = error.errorDescription { return text }
        return DirigeraError.unreachable.errorDescription ?? ""
    }
}
