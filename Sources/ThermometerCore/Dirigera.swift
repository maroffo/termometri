// ABOUTME: Client for the IKEA DIRIGERA hub's local REST API: PKCE pairing, pinned certificate, device list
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
    case unexpectedResponse(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Indirizzo del hub non valido. Usa il nome, per esempio gw2-….local, oppure l’indirizzo IP."
        case .unreachable:
            return "DIRIGERA non raggiungibile. Controlla che sia acceso e sulla stessa rete del Mac."
        case .certificateMismatch:
            return "Il certificato del DIRIGERA non è quello dell’abbinamento. Se il hub è stato aggiornato o sostituito, abbinalo di nuovo."
        case .missingCertificate:
            return "Il DIRIGERA non ha presentato un certificato: abbinamento annullato."
        case .unauthorized:
            return "Il DIRIGERA non riconosce più Termometri. Abbinalo di nuovo."
        case .pairingTimeout:
            return "Il pulsante del DIRIGERA non è stato premuto in tempo. Riprova l’abbinamento."
        case .unexpectedResponse(let status):
            return "Risposta inattesa dal DIRIGERA (codice \(status))."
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
        let raw: [Raw]
        do {
            raw = try JSONDecoder().decode([Raw].self, from: data)
        } catch {
            throw DirigeraError.unexpectedResponse(200)
        }
        return raw.map { device in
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
}

public protocol DirigeraAPI: Sendable {
    /// The hub certificate seen by this client so far, as a lowercase SHA-256 hex string.
    var observedFingerprint: String? { get }
    func requestCode(challenge: String) async throws -> String
    /// Nil until someone presses the action button on the hub.
    func requestToken(code: String, verifier: String, name: String) async throws -> String?
    func devices(token: String) async throws -> [DirigeraDevice]
}

/// Accepts only the hub certificate pinned at pairing. During pairing it accepts the first certificate it sees
/// and then only that one, so the code and the token are exchanged with the same hub.
public final class DirigeraTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let pinned: String?
    private var observed: String?
    private var refused = false

    init(pinned: String?) {
        self.pinned = pinned?.lowercased()
    }

    var observedFingerprint: String? {
        lock.lock()
        defer { lock.unlock() }
        return observed
    }

    var refusedCertificate: Bool {
        lock.lock()
        defer { lock.unlock() }
        return refused
    }

    public static func fingerprint(of certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }

    public static func evaluate(fingerprint: String, pinned: String?, observed: String?) -> (accept: Bool, observed: String?) {
        let fingerprint = fingerprint.lowercased()
        if let pinned {
            return (fingerprint == pinned.lowercased(), observed ?? fingerprint)
        }
        guard let observed else { return (true, fingerprint) }
        return (fingerprint == observed, observed)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            lock.lock()
            refused = true
            lock.unlock()
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let fingerprint = Self.fingerprint(of: SecCertificateCopyData(leaf) as Data)
        lock.lock()
        let decision = Self.evaluate(fingerprint: fingerprint, pinned: pinned, observed: observed)
        observed = decision.observed
        if !decision.accept { refused = true }
        lock.unlock()
        // The hub's certificate is self-signed: the pin replaces the usual chain evaluation.
        if decision.accept {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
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

public struct DirigeraClient: DirigeraAPI {
    public let host: String
    private let session: URLSession
    private let trust: DirigeraTrust

    public init(host: String, pinnedFingerprint: String?, configuration: URLSessionConfiguration = .ephemeral) throws {
        self.host = try Self.validatedHost(host)
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        trust = DirigeraTrust(pinned: pinnedFingerprint)
        session = URLSession(configuration: configuration, delegate: trust, delegateQueue: nil)
    }

    public var observedFingerprint: String? { trust.observedFingerprint }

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

    public static func authorizeRequest(host: String, challenge: String) throws -> URLRequest {
        var request = try request(host: host, path: "/v1/oauth/authorize", query: [
            URLQueryItem(name: "audience", value: "homesmart.local"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ])
        request.httpMethod = "GET"
        return request
    }

    public static func tokenRequest(host: String, code: String, verifier: String, name: String) throws -> URLRequest {
        var request = try request(host: host, path: "/v1/oauth/token")
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let fields = [("code", code), ("name", name), ("grant_type", "authorization_code"), ("code_verifier", verifier)]
        request.httpBody = Data(fields.map { "\($0.0)=\(formEncoded($0.1))" }.joined(separator: "&").utf8)
        return request
    }

    public static func devicesRequest(host: String, token: String) throws -> URLRequest {
        var request = try request(host: host, path: "/v1/devices")
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func formEncoded(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw DirigeraError.unexpectedResponse(0) }
            return (response.statusCode, data)
        } catch let error as DirigeraError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Transport errors carry the request, which may include the token: never pass them on.
            if trust.refusedCertificate { throw DirigeraError.certificateMismatch }
            if Task.isCancelled { throw CancellationError() }
            throw DirigeraError.unreachable
        }
    }

    public func requestCode(challenge: String) async throws -> String {
        let reply = try await send(Self.authorizeRequest(host: host, challenge: challenge))
        guard reply.status == 200 else { throw DirigeraError.unexpectedResponse(reply.status) }
        guard let json = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let code = json["code"] as? String, !code.isEmpty else { throw DirigeraError.unexpectedResponse(200) }
        return code
    }

    public func requestToken(code: String, verifier: String, name: String) async throws -> String? {
        let reply = try await send(Self.tokenRequest(host: host, code: code, verifier: verifier, name: name))
        // The hub answers 403 until its action button is pressed.
        if reply.status == 403 { return nil }
        guard reply.status == 200 else { throw DirigeraError.unexpectedResponse(reply.status) }
        guard let json = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let token = json["access_token"] as? String, !token.isEmpty else { throw DirigeraError.unexpectedResponse(200) }
        return token
    }

    public func devices(token: String) async throws -> [DirigeraDevice] {
        let reply = try await send(Self.devicesRequest(host: host, token: token))
        if reply.status == 401 { throw DirigeraError.unauthorized }
        guard reply.status == 200 else { throw DirigeraError.unexpectedResponse(reply.status) }
        return try DirigeraDevice.decodeList(reply.body)
    }
}

public enum DirigeraPairing {
    /// Asks the hub for a code, then waits for its action button until `timeout`.
    public static func pair(api: any DirigeraAPI, name: String, timeout: TimeInterval = 120,
                            pollInterval: TimeInterval = 2) async throws -> DirigeraCredentials {
        let verifier = DirigeraPKCE.verifier()
        let code = try await api.requestCode(challenge: DirigeraPKCE.challenge(for: verifier))
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let token = try await api.requestToken(code: code, verifier: verifier, name: name) {
                guard let fingerprint = api.observedFingerprint else { throw DirigeraError.missingCertificate }
                return DirigeraCredentials(token: token, certificateSHA256: fingerprint)
            }
            guard Date() < deadline else { throw DirigeraError.pairingTimeout }
            try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }
}
