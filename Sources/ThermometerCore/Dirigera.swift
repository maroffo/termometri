// ABOUTME: Client for the IKEA DIRIGERA hub's local REST API: PKCE pairing, pinned certificate, devices, outlet, scenes
// ABOUTME: The API is unofficial; request and reply shapes follow what the hub answered on 2026-12-09
import CryptoKit
import Foundation
import Security

public enum DirigeraError: Error, LocalizedError, Equatable {
    case invalidAddress
    case unreachable
    case certificateMismatch
    case missingCertificate
    case unauthorized
    case pairingTimeout
    case certificateChanged(String)
    case unexpectedResponse(Int)
    case malformedResponse
    case deviceNotFound

    public var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Indirizzo del DIRIGERA non valido. Usa il nome, per esempio gw2-….local, oppure l’indirizzo IPv4."
        case .unreachable:
            return "DIRIGERA non raggiungibile. Controlla che sia acceso e sulla stessa rete del Mac; su macOS 15 e successivi, anche che Termometri possa accedere alla rete locale (Impostazioni di Sistema › Privacy e sicurezza › Rete locale)."
        case .certificateMismatch:
            return "Il DIRIGERA ha presentato un certificato diverso da quello dell’abbinamento: potrebbe essere un altro dispositivo che si spaccia per l’hub. Se hai aggiornato o sostituito il DIRIGERA, premi Abbina di nuovo in Impostazioni › DIRIGERA e confronta le impronte."
        case .missingCertificate:
            return "Il DIRIGERA non ha presentato un certificato: abbinamento annullato. Riprova."
        case .unauthorized:
            return "Il DIRIGERA non riconosce più Termometri. Premi Abbina di nuovo in Impostazioni › DIRIGERA."
        case .pairingTimeout:
            return "Il pulsante del DIRIGERA non è stato premuto in tempo. Riprova l’abbinamento."
        case .certificateChanged:
            return "Il certificato del DIRIGERA è cambiato dall’ultimo abbinamento. Accettalo solo se hai appena aggiornato o sostituito l’hub; altrimenti premi Non accettare."
        case .unexpectedResponse(let status):
            return "Risposta inattesa dal DIRIGERA (codice \(status)). Riprova; se l’errore resta, un aggiornamento dell’hub potrebbe aver cambiato l’API."
        case .malformedResponse:
            return "Il DIRIGERA ha risposto in un formato che Termometri non riconosce. Un aggiornamento dell’hub potrebbe aver cambiato l’API."
        case .deviceNotFound:
            return "La presa scelta non è più sul DIRIGERA. Scegline un’altra in Impostazioni › DIRIGERA."
        }
    }
}

/// Proof Key for Code Exchange (RFC 7636, S256), as the hub's pairing requires.
public enum DirigeraPKCE {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")

    /// 128 random characters: the length and alphabet the hub accepts.
    public static func verifier() -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<128).map { _ in alphabet.randomElement(using: &generator)! })
    }

    public static func challenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What the app remembers about the hub. The token is kept apart, in the Keychain.
public struct DirigeraConfiguration: Codable, Equatable {
    public var host: String?
    public var certificateSHA256: String?
    public var outletID: String?

    public init(host: String? = nil, certificateSHA256: String? = nil, outletID: String? = nil) {
        self.host = host
        self.certificateSHA256 = certificateSHA256
        self.outletID = outletID
    }
}

public struct DirigeraDevice: Equatable, Sendable {
    public let id: String
    public let type: String
    public let name: String
    public let relationID: String?
    public let isReachable: Bool
    public let isOn: Bool?
    public let activePower: Double?
    public let totalEnergy: Double?

    private struct Raw: Decodable {
        struct Attributes: Decodable {
            let customName: String?
            let model: String?
            let isOn: Bool?
            let currentActivePower: Double?
            let totalEnergyConsumed: Double?
        }
        let id: String
        let deviceType: String
        let relationId: String?
        let isReachable: Bool?
        let attributes: Attributes?
    }

    public static func decodeList(_ data: Data) throws -> [DirigeraDevice] {
        try decoded([Raw].self, from: data).map(from)
    }

    /// GET /v1/devices/{id}: one device, shaped like the entries of the list.
    public static func decode(_ data: Data) throws -> DirigeraDevice {
        try from(decoded(Raw.self, from: data))
    }

    private static func decoded<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw DirigeraError.malformedResponse
        }
    }

    private static func from(_ device: Raw) -> DirigeraDevice {
        let customName = device.attributes?.customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DirigeraDevice(
            id: device.id,
            type: device.deviceType,
            name: customName.isEmpty ? (device.attributes?.model ?? device.deviceType) : customName,
            relationID: device.relationId,
            isReachable: device.isReachable ?? false,
            isOn: device.attributes?.isOn,
            activePower: device.attributes?.currentActivePower,
            totalEnergy: device.attributes?.totalEnergyConsumed
        )
    }
}

public extension Array where Element == DirigeraDevice {
    var outlets: [DirigeraDevice] { filter { $0.type == "outlet" } }

    /// A plug with energy monitoring appears twice: the outlet and an electricalSensor with the same relation.
    func meter(for outlet: DirigeraDevice) -> DirigeraDevice? {
        guard let relation = outlet.relationID else { return nil }
        return first { $0.type == "electricalSensor" && $0.relationID == relation }
    }
}

public struct DirigeraCredentials: Equatable, Sendable {
    public let token: String
    public let certificateSHA256: String

    public init(token: String, certificateSHA256: String) {
        self.token = token
        self.certificateSHA256 = certificateSHA256
    }
}

/// The pairing code and the certificate the hub presented while issuing it.
public struct DirigeraAuthorization: Equatable, Sendable {
    public let code: String
    public let certificateSHA256: String

    public init(code: String, certificateSHA256: String) {
        self.code = code
        self.certificateSHA256 = certificateSHA256
    }
}

/// Pairing only: no request here carries a token.
public protocol DirigeraPairingAPI: Sendable {
    func requestCode(challenge: String) async throws -> DirigeraAuthorization
    /// Nil until someone presses the action button on the hub. The credentials carry the certificate
    /// that this client accepted during the pairing.
    func requestToken(code: String, verifier: String, name: String) async throws -> DirigeraCredentials?
}

/// Requests that carry the token, always on a connection checked against the pinned certificate.
public protocol DirigeraHubAPI: Sendable {
    func devices() async throws -> [DirigeraDevice]
    func device(id: String) async throws -> DirigeraDevice
    func setOutlet(id: String, isOn: Bool) async throws
    func scenes() async throws -> [DirigeraScene]
    func createScene(_ scene: DirigeraSafetyScene) async throws
    /// A scene already gone counts as deleted.
    func deleteScene(id: String) async throws
}

/// Pure decisions about the hub certificate and failed requests.
public enum DirigeraTrust {
    public static func fingerprint(of certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }

    /// With a pin, only the pinned certificate. Without one (pairing), the first certificate seen and then only that one,
    /// so the code and the token are exchanged with the same hub.
    public static func evaluate(fingerprint: String, pinned: String?, observed: String?) -> (accept: Bool, observed: String?) {
        let fingerprint = fingerprint.lowercased()
        if let pinned {
            return (fingerprint == pinned.lowercased(), observed ?? fingerprint)
        }
        guard let observed else { return (true, fingerprint) }
        return (fingerprint == observed, observed)
    }

    /// What a failed request means. Transport errors carry the request, which may include the token: never pass them on.
    public static func transportError(refusedCertificate: Bool, cancelled: Bool) -> Error {
        if refusedCertificate { return DirigeraError.certificateMismatch }
        if cancelled { return CancellationError() }
        return DirigeraError.unreachable
    }
}

/// The certificate state shared by all the requests of one client.
public final class DirigeraPin: @unchecked Sendable {
    private let lock = NSLock()
    private let pinned: String?
    private var observed: String?

    public init(pinned: String?) {
        self.pinned = pinned?.lowercased()
    }

    public var observedFingerprint: String? {
        lock.withLock { observed }
    }

    func admit(_ fingerprint: String) -> Bool {
        lock.withLock {
            let decision = DirigeraTrust.evaluate(fingerprint: fingerprint, pinned: pinned, observed: observed)
            observed = decision.observed
            return decision.accept
        }
    }
}

/// Delegate of a single request: checks the hub certificate against the pin and never follows a redirect.
public final class DirigeraRequestGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let pin: DirigeraPin
    private let lock = NSLock()
    private var refused = false

    public init(pin: DirigeraPin) {
        self.pin = pin
    }

    public var refusedCertificate: Bool {
        lock.withLock { refused }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // No trust object, no certificate to check: refuse rather than fall back to the system's decision.
        var accepted = false
        if let trust = challenge.protectionSpace.serverTrust,
           let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
            accepted = pin.admit(DirigeraTrust.fingerprint(of: SecCertificateCopyData(leaf) as Data))
        }
        // The hub's certificate is self-signed: the pin replaces the usual chain evaluation.
        if accepted, let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            lock.withLock { refused = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward the token to another address.
        completionHandler(nil)
    }
}

public enum DirigeraRequests {
    /// A host name or an IPv4 address, nothing else: no scheme, port, path or credentials.
    public static func validatedHost(_ host: String) throws -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard !trimmed.isEmpty, trimmed.count <= 253,
              trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              !trimmed.hasPrefix("."), !trimmed.hasPrefix("-") else { throw DirigeraError.invalidAddress }
        return trimmed
    }

    private static func request(host: String, path: String, query: [URLQueryItem]? = nil) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = try validatedHost(host)
        components.port = 8443
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw DirigeraError.invalidAddress }
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
    }

    public static func authorize(host: String, challenge: String) throws -> URLRequest {
        var request = try request(host: host, path: "/v1/oauth/authorize", query: [
            URLQueryItem(name: "audience", value: "homesmart.local"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ])
        request.httpMethod = "GET"
        return request
    }

    public static func token(host: String, code: String, verifier: String, name: String) throws -> URLRequest {
        var request = try request(host: host, path: "/v1/oauth/token")
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let fields = [("code", code), ("name", name), ("grant_type", "authorization_code"), ("code_verifier", verifier)]
        request.httpBody = Data(fields.map { "\($0.0)=\(formEncoded($0.1))" }.joined(separator: "&").utf8)
        return request
    }

    public static func devices(host: String, token: String) throws -> URLRequest {
        try authorized(host: host, token: token, method: "GET", path: "/v1/devices")
    }

    public static func device(host: String, token: String, id: String) throws -> URLRequest {
        try authorized(host: host, token: token, method: "GET", path: "/v1/devices/\(identifier(id))")
    }

    public static func setOutlet(host: String, token: String, id: String, isOn: Bool) throws -> URLRequest {
        try authorized(host: host, token: token, method: "PATCH", path: "/v1/devices/\(identifier(id))",
                       json: Data("[{\"attributes\":{\"isOn\":\(isOn)}}]".utf8))
    }

    public static func scenes(host: String, token: String) throws -> URLRequest {
        try authorized(host: host, token: token, method: "GET", path: "/v1/scenes")
    }

    public static func createScene(host: String, token: String, scene: DirigeraSafetyScene) throws -> URLRequest {
        _ = try identifier(scene.outletID)
        return try authorized(host: host, token: token, method: "POST", path: "/v1/scenes", json: scene.body())
    }

    public static func deleteScene(host: String, token: String, id: String) throws -> URLRequest {
        try authorized(host: host, token: token, method: "DELETE", path: "/v1/scenes/\(identifier(id))")
    }

    private static func authorized(host: String, token: String, method: String, path: String,
                                   json: Data? = nil) throws -> URLRequest {
        var request = try request(host: host, path: path)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = json
        }
        return request
    }

    /// Device and scene identifiers come from the hub's replies and go into a path: letters, digits, `-` and `_` only,
    /// so none can leave its path segment.
    private static func identifier(_ id: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard !id.isEmpty, id.count <= 128, id.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw DirigeraError.malformedResponse
        }
        return id
    }

    private static func formEncoded(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}

/// One URLSession per client, invalidated with it. Every request gets its own guard sharing the client's pin.
final class DirigeraTransport: Sendable {
    let host: String
    let pin: DirigeraPin
    private let session: URLSession

    /// `sessionDelegate` exists for the tests, which watch the session being invalidated.
    init(host: String, pinned: String?, configuration: URLSessionConfiguration,
         sessionDelegate: URLSessionDelegate? = nil) throws {
        self.host = try DirigeraRequests.validatedHost(host)
        pin = DirigeraPin(pinned: pinned)
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration, delegate: sessionDelegate, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let requestGuard = DirigeraRequestGuard(pin: pin)
        do {
            let (data, response) = try await session.data(for: request, delegate: requestGuard)
            guard let response = response as? HTTPURLResponse else { throw DirigeraError.unexpectedResponse(0) }
            return (response.statusCode, data)
        } catch let error as DirigeraError {
            throw error
        } catch {
            throw DirigeraTrust.transportError(refusedCertificate: requestGuard.refusedCertificate,
                                               cancelled: error is CancellationError || Task.isCancelled)
        }
    }

    static func json(_ body: Data, key: String) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let value = json[key] as? String, !value.isEmpty else { throw DirigeraError.malformedResponse }
        return value
    }
}

/// Talks to a hub that is not paired yet: it pins the first certificate it sees and never sends a token.
public final class DirigeraPairingClient: DirigeraPairingAPI {
    let transport: DirigeraTransport

    public init(host: String, configuration: URLSessionConfiguration = .ephemeral) throws {
        transport = try DirigeraTransport(host: host, pinned: nil, configuration: configuration)
    }

    public func requestCode(challenge: String) async throws -> DirigeraAuthorization {
        let reply = try await transport.send(DirigeraRequests.authorize(host: transport.host, challenge: challenge))
        guard reply.status == 200 else { throw DirigeraError.unexpectedResponse(reply.status) }
        let code = try DirigeraTransport.json(reply.body, key: "code")
        guard let fingerprint = transport.pin.observedFingerprint else { throw DirigeraError.missingCertificate }
        return DirigeraAuthorization(code: code, certificateSHA256: fingerprint)
    }

    public func requestToken(code: String, verifier: String, name: String) async throws -> DirigeraCredentials? {
        let reply = try await transport.send(DirigeraRequests.token(host: transport.host, code: code,
                                                                    verifier: verifier, name: name))
        // The hub answers 403 until its action button is pressed.
        if reply.status == 403 { return nil }
        guard reply.status == 200 else { throw DirigeraError.unexpectedResponse(reply.status) }
        let token = try DirigeraTransport.json(reply.body, key: "access_token")
        guard let fingerprint = transport.pin.observedFingerprint else { throw DirigeraError.missingCertificate }
        return DirigeraCredentials(token: token, certificateSHA256: fingerprint)
    }
}

/// Talks to a paired hub: every connection must present the pinned certificate before the token is sent.
public final class DirigeraHubClient: DirigeraHubAPI {
    let transport: DirigeraTransport
    private let token: String

    public init(host: String, pinnedFingerprint: String, token: String,
                configuration: URLSessionConfiguration = .ephemeral) throws {
        transport = try DirigeraTransport(host: host, pinned: pinnedFingerprint, configuration: configuration)
        self.token = token
    }

    public func devices() async throws -> [DirigeraDevice] {
        let reply = try await send(DirigeraRequests.devices(host: transport.host, token: token))
        guard reply.status == 200 else { throw DirigeraError.unexpectedResponse(reply.status) }
        return try DirigeraDevice.decodeList(reply.body)
    }

    public func device(id: String) async throws -> DirigeraDevice {
        let reply = try await send(DirigeraRequests.device(host: transport.host, token: token, id: id))
        if reply.status == 404 { throw DirigeraError.deviceNotFound }
        guard reply.status == 200 else { throw DirigeraError.unexpectedResponse(reply.status) }
        return try DirigeraDevice.decode(reply.body)
    }

    /// The hub takes the command and the outlet follows a moment later: read it back to know its state.
    public func setOutlet(id: String, isOn: Bool) async throws {
        let reply = try await send(DirigeraRequests.setOutlet(host: transport.host, token: token, id: id, isOn: isOn))
        if reply.status == 404 { throw DirigeraError.deviceNotFound }
        guard (200 ..< 300).contains(reply.status) else { throw DirigeraError.unexpectedResponse(reply.status) }
    }

    public func scenes() async throws -> [DirigeraScene] {
        let reply = try await send(DirigeraRequests.scenes(host: transport.host, token: token))
        guard reply.status == 200 else { throw DirigeraError.unexpectedResponse(reply.status) }
        return try DirigeraScene.decodeList(reply.body)
    }

    public func createScene(_ scene: DirigeraSafetyScene) async throws {
        let reply = try await send(DirigeraRequests.createScene(host: transport.host, token: token, scene: scene))
        guard (200 ..< 300).contains(reply.status) else { throw DirigeraError.unexpectedResponse(reply.status) }
    }

    public func deleteScene(id: String) async throws {
        let reply = try await send(DirigeraRequests.deleteScene(host: transport.host, token: token, id: id))
        guard (200 ..< 300).contains(reply.status) || reply.status == 404 else {
            throw DirigeraError.unexpectedResponse(reply.status)
        }
    }

    /// Every request that carries the token goes through here: a 401 always means the hub no longer knows Termometri.
    private func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let reply = try await transport.send(request)
        if reply.status == 401 { throw DirigeraError.unauthorized }
        return reply
    }
}

public enum DirigeraPairing {
    /// Asks the hub for a code, then waits for its action button until `timeout`. With `expectedCertificate`
    /// (pairing again, or a change the user confirmed) a different certificate stops the pairing before any
    /// token request, so an impostor that triggered the re-pair never sees the verifier.
    public static func pair(api: any DirigeraPairingAPI, name: String, expectedCertificate: String? = nil,
                            timeout: TimeInterval = 120,
                            pollInterval: TimeInterval = 2, now: @Sendable () -> Date = { Date() },
                            sleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
                                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                            }) async throws -> DirigeraCredentials {
        let verifier = DirigeraPKCE.verifier()
        let authorization = try await api.requestCode(challenge: DirigeraPKCE.challenge(for: verifier))
        if let expectedCertificate, authorization.certificateSHA256.lowercased() != expectedCertificate.lowercased() {
            throw DirigeraError.certificateChanged(authorization.certificateSHA256)
        }
        let deadline = now().addingTimeInterval(timeout)
        while true {
            if let credentials = try await api.requestToken(code: authorization.code, verifier: verifier, name: name) {
                return credentials
            }
            guard now() < deadline else { throw DirigeraError.pairingTimeout }
            try await sleep(pollInterval)
        }
    }
}
