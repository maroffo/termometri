// ABOUTME: Keeps the pairing with the DIRIGERA hub, its pinned certificate and the outlet chosen for the heater
// ABOUTME: Host, certificate fingerprint and outlet live in the preferences; the token stays in the Keychain
import Combine
import Foundation
import ThermometerCore

@MainActor
final class DirigeraConnection: ObservableObject {
    @Published private(set) var configuration: DirigeraConfiguration
    @Published private(set) var devices: [DirigeraDevice] = []
    @Published private(set) var devicesFetchedAt: Date?
    @Published private(set) var isPairing = false
    @Published private(set) var isLoading = false
    @Published private(set) var message: String

    static let clientName = "Termometri"
    static let preferenceKey = "dirigera.v1"
    private let defaults: UserDefaults
    private let tokens: any DirigeraTokenStoring
    private let makePairingAPI: (String) throws -> any DirigeraPairingAPI
    private let makeHubAPI: (_ host: String, _ pin: String, _ token: String) throws -> any DirigeraHubAPI
    private let pairingTimeout: TimeInterval
    private let pollInterval: TimeInterval
    /// One client per pairing: it owns the URLSession, so it is reused until the pairing changes.
    private var hub: (any DirigeraHubAPI)?
    private var task: Task<Void, Never>?
    private var generation = UUID()

    init(defaults: UserDefaults = .standard, tokens: (any DirigeraTokenStoring)? = nil,
         makePairingAPI: ((String) throws -> any DirigeraPairingAPI)? = nil,
         makeHubAPI: ((String, String, String) throws -> any DirigeraHubAPI)? = nil,
         pairingTimeout: TimeInterval = 120, pollInterval: TimeInterval = 2) {
        self.defaults = defaults
        self.tokens = tokens ?? DirigeraKeychain()
        self.makePairingAPI = makePairingAPI ?? { host in try DirigeraPairingClient(host: host) }
        self.makeHubAPI = makeHubAPI ?? { host, pin, token in
            try DirigeraHubClient(host: host, pinnedFingerprint: pin, token: token)
        }
        self.pairingTimeout = pairingTimeout
        self.pollInterval = pollInterval
        var saved = DirigeraConfiguration()
        if let data = defaults.data(forKey: Self.preferenceKey),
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
    /// The chosen outlet is not among the devices of the last successful refresh.
    var isOutletMissing: Bool { configuration.outletID != nil && devicesFetchedAt != nil && outlet == nil }

    func pair(host: String) {
        let api: any DirigeraPairingAPI
        let validHost: String
        do {
            validHost = try DirigeraRequests.validatedHost(host)
            api = try makePairingAPI(validHost)
        } catch {
            message = Self.describe(error)
            return
        }
        stopTask()
        isPairing = true
        message = "Premi il pulsante sotto il DIRIGERA entro due minuti."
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
            // The outlet stays chosen: the next refresh tells whether the paired hub still has it.
            self.configuration = DirigeraConfiguration(host: validHost, certificateSHA256: credentials.certificateSHA256,
                                                       outletID: self.configuration.outletID)
            self.hub = nil
            self.persist()
            self.message = "Abbinato al DIRIGERA \(validHost)."
            self.refresh()
        }
    }

    /// Pairs again with the saved address, keeping the chosen outlet: for a new certificate or a revoked token.
    func repair() {
        guard let host = configuration.host else { return }
        pair(host: host)
    }

    func cancelPairing() {
        guard isPairing else { return }
        stopTask()
        message = "Abbinamento annullato."
    }

    func refresh() {
        guard isPaired, !isPairing, let host = configuration.host, let pin = configuration.certificateSHA256 else { return }
        let api: any DirigeraHubAPI
        if let hub {
            api = hub
        } else {
            do {
                guard let token = try tokens.read() else {
                    message = DirigeraTokenError.missing.errorDescription ?? ""
                    return
                }
                api = try makeHubAPI(host, pin, token)
            } catch {
                message = Self.describe(error)
                return
            }
            hub = api
        }
        stopTask()
        isLoading = true
        let generation = generation
        task = Task { [weak self] in
            do {
                let devices = try await api.devices()
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.devices = devices
                self.devicesFetchedAt = Date()
                self.message = "Abbinato al DIRIGERA \(host)."
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                if error as? DirigeraError == .unauthorized || error as? DirigeraError == .certificateMismatch {
                    // What was listed no longer comes from a trusted, authorized hub.
                    self.devices = []
                    self.devicesFetchedAt = nil
                    self.hub = nil
                }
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

    /// Forgets the hub on this Mac only: the hub is not told.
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
        devicesFetchedAt = nil
        hub = nil
        defaults.removeObject(forKey: Self.preferenceKey)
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
            defaults.set(data, forKey: Self.preferenceKey)
        }
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? LocalizedError, let text = error.errorDescription { return text }
        return DirigeraError.unreachable.errorDescription ?? ""
    }
}
