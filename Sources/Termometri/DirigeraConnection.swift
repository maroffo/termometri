// ABOUTME: Keeps the pairing with the DIRIGERA hub, its pinned certificate and the outlet chosen for the heater
// ABOUTME: The Keychain holds token, host and certificate together; the preferences hold a copy for display and the outlet
import Combine
import Foundation
import ThermometerCore

@MainActor
final class DirigeraConnection: ObservableObject {
    /// A certificate that differs from the expected one, waiting for the user to accept or refuse it.
    struct ChangedCertificate: Equatable {
        let host: String
        /// The certificate in the Keychain item, which the hub was paired with.
        let paired: String
        /// The certificate the hub presents now.
        let fingerprint: String
    }

    @Published private(set) var configuration: DirigeraConfiguration
    @Published private(set) var devices: [DirigeraDevice] = []
    @Published private(set) var devicesFetchedAt: Date?
    @Published private(set) var isPairing = false
    @Published private(set) var isLoading = false
    @Published private(set) var changedCertificate: ChangedCertificate?
    @Published private(set) var message: String

    static let clientName = "Termometri"
    nonisolated static let preferenceKey = "dirigera.v1"
    private let defaults: UserDefaults
    private let secrets: any DirigeraSecretStoring
    private let makePairingAPI: (String) throws -> any DirigeraPairingAPI
    private let makeHubAPI: (_ host: String, _ pin: String, _ token: String) throws -> any DirigeraHubAPI
    private let pairingTimeout: TimeInterval
    private let pollInterval: TimeInterval
    /// One client per pairing: it owns the URLSession, so it is reused until the pairing changes.
    private var hub: (any DirigeraHubAPI)?
    private var task: Task<Void, Never>?
    private var generation = UUID()

    init(defaults: UserDefaults = .standard, secrets: (any DirigeraSecretStoring)? = nil,
         makePairingAPI: ((String) throws -> any DirigeraPairingAPI)? = nil,
         makeHubAPI: ((String, String, String) throws -> any DirigeraHubAPI)? = nil,
         pairingTimeout: TimeInterval = 120, pollInterval: TimeInterval = 2) {
        self.defaults = defaults
        self.secrets = secrets ?? DirigeraKeychain()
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

    /// First pairing: the hub's certificate is trusted on first use.
    func pair(host: String) {
        pair(host: host, expectedCertificate: nil, pairedCertificate: nil)
    }

    /// Pairs again with the hub of the Keychain item, keeping the outlet. A certificate other than the paired one
    /// stops before any token request and waits for the user's decision. Without a readable item there is no
    /// trusted certificate to compare with, so nothing starts: the message points to forgetting the hub.
    func repair() {
        let saved: DirigeraSecret?
        do {
            saved = try secrets.read()
        } catch {
            message = Self.describe(error)
            return
        }
        guard let saved else {
            message = DirigeraSecretError.missing.errorDescription ?? ""
            return
        }
        pair(host: saved.host, expectedCertificate: saved.certificateSHA256, pairedCertificate: saved.certificateSHA256)
    }

    /// The user compared the fingerprints and accepts the new certificate: pair with exactly that one.
    func acceptChangedCertificate() {
        guard let changed = changedCertificate else { return }
        pair(host: changed.host, expectedCertificate: changed.fingerprint, pairedCertificate: changed.paired)
    }

    func refuseChangedCertificate() {
        guard changedCertificate != nil else { return }
        changedCertificate = nil
        message = "Abbinamento annullato: il nuovo certificato non è stato accettato. Termometri continua a usare solo quello abbinato."
    }

    /// `pairedCertificate` is the one in the Keychain item, shown next to a changed certificate.
    private func pair(host: String, expectedCertificate: String?, pairedCertificate: String?) {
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
        changedCertificate = nil
        isPairing = true
        message = "Premi il pulsante sotto il DIRIGERA entro due minuti."
        let generation = generation
        let timeout = pairingTimeout
        let pollInterval = pollInterval
        task = Task { [weak self] in
            let credentials: DirigeraCredentials
            do {
                credentials = try await DirigeraPairing.pair(api: api, name: Self.clientName,
                                                             expectedCertificate: expectedCertificate,
                                                             timeout: timeout, pollInterval: pollInterval)
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.isPairing = false
                self.task = nil
                if case .certificateChanged(let fingerprint)? = error as? DirigeraError, let pairedCertificate {
                    self.changedCertificate = ChangedCertificate(host: validHost, paired: pairedCertificate,
                                                                 fingerprint: fingerprint)
                }
                self.message = Self.describe(error)
                return
            }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.isPairing = false
            self.task = nil
            do {
                try self.secrets.save(DirigeraSecret(token: credentials.token, host: validHost,
                                                     certificateSHA256: credentials.certificateSHA256))
            } catch {
                self.message = Self.describe(error)
                return
            }
            // The outlet stays chosen: the next refresh tells whether the paired hub still has it.
            self.configuration = DirigeraConfiguration(host: validHost, certificateSHA256: credentials.certificateSHA256,
                                                       outletID: self.configuration.outletID)
            self.devices = []
            self.devicesFetchedAt = nil
            self.hub = nil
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

    /// Does nothing while a pairing runs or a changed certificate waits for the user's decision.
    func refresh() {
        guard isPaired, !isPairing, changedCertificate == nil else { return }
        let api: any DirigeraHubAPI
        let host: String
        if let hub, let current = configuration.host {
            api = hub
            host = current
        } else {
            do {
                guard let secret = try secrets.read() else {
                    message = DirigeraSecretError.missing.errorDescription ?? ""
                    return
                }
                // Host and certificate come from the Keychain item, never from the editable preferences.
                api = try makeHubAPI(secret.host, secret.certificateSHA256, secret.token)
                host = secret.host
                // The copy in the preferences, shown in the panel, follows the item.
                if configuration.host != secret.host || configuration.certificateSHA256 != secret.certificateSHA256 {
                    configuration = DirigeraConfiguration(host: secret.host, certificateSHA256: secret.certificateSHA256,
                                                          outletID: configuration.outletID)
                    persist()
                }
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
            try secrets.delete()
        } catch {
            message = Self.describe(error)
            return
        }
        configuration = DirigeraConfiguration()
        devices = []
        devicesFetchedAt = nil
        changedCertificate = nil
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
