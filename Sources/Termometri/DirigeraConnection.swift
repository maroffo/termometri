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
        let store = secrets ?? DirigeraKeychain()
        self.secrets = store
        self.makePairingAPI = makePairingAPI ?? { host in try DirigeraPairingClient(host: host) }
        self.makeHubAPI = makeHubAPI ?? { host, pin, token in
            try DirigeraHubClient(host: host, pinnedFingerprint: pin, token: token)
        }
        self.pairingTimeout = pairingTimeout
        self.pollInterval = pollInterval
        let stored = defaults.data(forKey: Self.preferenceKey)
            .flatMap { try? JSONDecoder().decode(DirigeraConfiguration.self, from: $0) } ?? DirigeraConfiguration()
        // The Keychain item decides whether the hub is paired, and with which address and certificate;
        // the preferences add the outlet.
        var saved = stored
        var unreadable = false
        do {
            let secret = try store.read()
            saved.host = secret?.host
            saved.certificateSHA256 = secret?.certificateSHA256
        } catch {
            // The preferences copy stands: when it is complete, the panel offers Dimentica.
            unreadable = true
        }
        configuration = saved
        message = Self.startMessage(saved: saved, stored: stored, unreadable: unreadable)
        if saved != stored { persist() }
    }

    /// Says why the hub is not paired when a pairing was saved, or that its token cannot be read.
    private static func startMessage(saved: DirigeraConfiguration, stored: DirigeraConfiguration,
                                     unreadable: Bool) -> String {
        if let host = saved.host, saved.certificateSHA256 != nil {
            return unreadable ? DirigeraSecretError.unavailable.errorDescription ?? "" : "Abbinato al DIRIGERA \(host)."
        }
        if unreadable {
            return "Il token del DIRIGERA nel Portachiavi non si riesce a leggere: abbina l’hub come la prima volta."
        }
        if stored.host != nil {
            return "Il token del DIRIGERA non è più nel Portachiavi: abbina l’hub come la prima volta."
        }
        return "Nessun DIRIGERA abbinato."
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

    /// Pairs again, keeping the outlet, at `host` or else at the address of the Keychain item: a hub that moved
    /// keeps its pairing. Always compared with the certificate of the item: a different one stops before any token
    /// request and waits for the user's decision. Without a readable item there is no trusted certificate to
    /// compare with, so nothing starts: the message points to forgetting the hub.
    func repair(host: String? = nil) {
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
        pair(host: host ?? saved.host, expectedCertificate: saved.certificateSHA256, pairedCertificate: saved.certificateSHA256)
    }

    /// The user accepts the new certificate (the hub was just updated or replaced): pair with exactly that one.
    func acceptChangedCertificate() {
        guard let changed = changedCertificate else { return }
        pair(host: changed.host, expectedCertificate: changed.fingerprint, pairedCertificate: changed.paired)
    }

    func refuseChangedCertificate() {
        guard changedCertificate != nil else { return }
        changedCertificate = nil
        message = "Abbinamento annullato: il nuovo certificato non è stato accettato e Termometri continua a usare solo quello abbinato. Se scopri che il DIRIGERA è stato aggiornato o sostituito, premi Abbina di nuovo e accettalo."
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
                    // Different from the expected one after an accept: yet another certificate answered.
                    self.message = expectedCertificate == pairedCertificate ? Self.describe(error) : Self.changedAgain
                } else {
                    self.message = Self.describe(error, paired: pairedCertificate != nil)
                }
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

    /// The client for requests that carry the token, shared by the panel and the heater automation. Nil while a pairing
    /// runs, while a changed certificate waits for the user's decision, or when the Keychain item cannot be read.
    func hubAPI() -> (any DirigeraHubAPI)? {
        guard isPaired, !isPairing, changedCertificate == nil else { return nil }
        if let hub { return hub }
        do {
            guard let secret = try secrets.read() else {
                message = DirigeraSecretError.missing.errorDescription ?? ""
                return nil
            }
            // Host and certificate come from the Keychain item, never from the editable preferences.
            let api = try makeHubAPI(secret.host, secret.certificateSHA256, secret.token)
            // The item may have been unreadable at start: the copy shown in the panel follows it now.
            if configuration.host != secret.host || configuration.certificateSHA256 != secret.certificateSHA256 {
                configuration = DirigeraConfiguration(host: secret.host, certificateSHA256: secret.certificateSHA256,
                                                      outletID: configuration.outletID)
                persist()
            }
            hub = api
            return api
        } catch {
            message = Self.describe(error)
            return nil
        }
    }

    /// Does nothing while a pairing runs or a changed certificate waits for the user's decision.
    func refresh() {
        guard let api = hubAPI(), let host = configuration.host else { return }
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
                if let error = error as? DirigeraError { self.hubFailed(error) }
                self.message = Self.describe(error, paired: true)
            }
            self?.isLoading = false
            self?.task = nil
        }
    }

    /// A refused token or another certificate: what was listed no longer comes from a trusted, authorized hub,
    /// and the next request builds the client again from the Keychain.
    func hubFailed(_ error: DirigeraError) {
        guard error == .unauthorized || error == .certificateMismatch else { return }
        devices = []
        devicesFetchedAt = nil
        hub = nil
        message = Self.describe(error, paired: true)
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

    /// Added when a paired hub does not answer: it may have a new address, which re-pair checks against the pin.
    static let movedHint = "Se il DIRIGERA ha cambiato indirizzo o l’hai sostituito, scrivi l’indirizzo nuovo e premi Abbina di nuovo: Termometri confronta il certificato con quello abbinato."
    static let changedAgain = "Il DIRIGERA presenta ora un terzo certificato, diverso sia da quello abbinato sia da quello appena accettato. Premi Non accettare, a meno che tu non sappia perché è cambiato di nuovo."

    private static func describe(_ error: Error, paired: Bool = false) -> String {
        guard let error = error as? LocalizedError, let text = error.errorDescription else {
            return DirigeraError.unreachable.errorDescription ?? ""
        }
        if paired, error as? DirigeraError == .unreachable { return text + " " + movedHint }
        return text
    }
}
