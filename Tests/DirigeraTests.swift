// ABOUTME: Tests for the DIRIGERA client (PKCE, requests, certificate pin, pairing) and the app's hub connection
// ABOUTME: No network or Keychain: HTTP goes through a URLProtocol stub, the token store lives in memory
import Foundation
import ThermometerCore

private struct DirigeraTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw DirigeraTestFailure(description: message) }
}

/// Synthetic hub reply shaped like GET /v1/devices: a gateway, an outlet and its energy meter.
private let devicesJSON = """
[
  {"id": "aaaa_1", "type": "gateway", "deviceType": "gateway", "relationId": "aaaa", "isReachable": true,
   "attributes": {"customName": "Casa", "model": "DIRIGERA Hub for smart products"}},
  {"id": "bbbb_1", "type": "outlet", "deviceType": "outlet", "relationId": "bbbb", "isReachable": true,
   "attributes": {"customName": "Stufetta", "isOn": true, "model": "MSS315"}, "room": {"name": "Studio"}},
  {"id": "bbbb_2", "type": "unknown", "deviceType": "electricalSensor", "relationId": "bbbb", "isReachable": false,
   "attributes": {"customName": "Stufetta", "currentActivePower": 880.25, "totalEnergyConsumed": 0.125}}
]
"""

private final class StubState: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [(Int, Data)] = []
    private var failTransport = false
    private var requests: [URLRequest] = []

    func reset(replies: [(Int, String)], failTransport: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        self.replies = replies.map { ($0.0, Data($0.1.utf8)) }
        self.failTransport = failTransport
        requests = []
    }
    func next(for request: URLRequest) -> (Int, Data)? {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        if failTransport { return nil }
        return replies.isEmpty ? (500, Data()) : replies.removeFirst()
    }
    func recorded() -> [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }
}

private final class DirigeraHTTPStub: URLProtocol, @unchecked Sendable {
    static let state = StubState()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let (status, body) = Self.state.next(for: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func stubbedClient(host: String = "hub.local", pinned: String? = nil) throws -> DirigeraClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DirigeraHTTPStub.self]
    return try DirigeraClient(host: host, pinnedFingerprint: pinned, configuration: configuration)
}

/// Scripted hub for pairing and for the app connection: no HTTP at all.
private final class FakeAPI: DirigeraAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var tokenReplies: [String?]
    private var deviceReply: Result<[DirigeraDevice], DirigeraError>
    private let fingerprint: String?
    private(set) var codeRequests = 0

    init(tokenReplies: [String?], devices: Result<[DirigeraDevice], DirigeraError> = .success([]),
         fingerprint: String? = "ab12") {
        self.tokenReplies = tokenReplies
        self.deviceReply = devices
        self.fingerprint = fingerprint
    }
    var observedFingerprint: String? { fingerprint }
    func setDevices(_ reply: Result<[DirigeraDevice], DirigeraError>) {
        lock.withLock { deviceReply = reply }
    }
    func requestCode(challenge: String) async throws -> String {
        lock.withLock { codeRequests += 1 }
        return "code-1"
    }
    func requestToken(code: String, verifier: String, name: String) async throws -> String? {
        lock.withLock { tokenReplies.isEmpty ? nil : tokenReplies.removeFirst() }
    }
    func devices(token: String) async throws -> [DirigeraDevice] {
        try lock.withLock { try deviceReply.get() }
    }
}

private final class MemoryTokens: DirigeraTokenStoring {
    var token: String?
    var fail = false
    func read() throws -> String? {
        if fail { throw DirigeraTokenError.unavailable }
        return token
    }
    func save(_ token: String) throws {
        if fail { throw DirigeraTokenError.unavailable }
        self.token = token
    }
    func delete() throws {
        if fail { throw DirigeraTokenError.unavailable }
        token = nil
    }
}

@main
struct DirigeraTests {
    static func main() async {
        do {
            try pkce()
            try deviceDecoding()
            try requestShapes()
            try hostValidation()
            try certificatePin()
            try await clientStatusMapping()
            try await pairing()
            try await connectionPairing()
            try await connectionFailures()
            try await connectionOutletAndForget()
            print("10 test DIRIGERA superati, nessuna rete e nessun accesso al Portachiavi reale.")
        } catch {
            print("Test DIRIGERA non superato: \(error)")
            exit(1)
        }
    }

    static func pkce() throws {
        // RFC 7636, Appendix B
        try check(DirigeraPKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
                  == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", "PKCE challenge differs from RFC 7636")
        let verifier = DirigeraPKCE.verifier()
        try check(verifier.count == 128, "verifier length \(verifier.count)")
        try check(verifier.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }, "verifier alphabet")
        try check(DirigeraPKCE.verifier() != verifier, "verifier repeated")
    }

    static func deviceDecoding() throws {
        let devices = try DirigeraDevice.decodeList(Data(devicesJSON.utf8))
        try check(devices.count == 3, "decoded \(devices.count) devices")
        let outlets = devices.outlets
        try check(outlets.map(\.id) == ["bbbb_1"], "outlets \(outlets.map(\.id))")
        let outlet = outlets[0]
        try check(outlet.name == "Stufetta" && outlet.isOn == true && outlet.isReachable, "outlet fields")
        let meter = devices.meter(for: outlet)
        try check(meter?.id == "bbbb_2", "meter for outlet")
        try check(meter?.activePower == 880.25 && meter?.totalEnergy == 0.125, "meter readings")
        try check(meter?.isReachable == false, "meter reachability")
        try check(devices[0].isOn == nil && devices[0].activePower == nil, "gateway has no switch or meter")
        do {
            _ = try DirigeraDevice.decodeList(Data("{\"not\":\"a list\"}".utf8))
            throw DirigeraTestFailure(description: "an object must not decode as a device list")
        } catch DirigeraError.unexpectedResponse {}
    }

    static func requestShapes() throws {
        let authorize = try DirigeraClient.authorizeRequest(host: "hub.local", challenge: "abc-_")
        try check(authorize.httpMethod == "GET", "authorize method")
        try check(authorize.url?.absoluteString ==
                  "https://hub.local:8443/v1/oauth/authorize?audience=homesmart.local&response_type=code&code_challenge=abc-_&code_challenge_method=S256",
                  "authorize URL \(authorize.url?.absoluteString ?? "-")")

        let token = try DirigeraClient.tokenRequest(host: "hub.local", code: "c+d", verifier: "v1", name: "Termometri")
        try check(token.httpMethod == "POST", "token method")
        try check(token.url?.absoluteString == "https://hub.local:8443/v1/oauth/token", "token URL")
        try check(token.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded", "token content type")
        let body = String(data: token.httpBody ?? Data(), encoding: .utf8) ?? ""
        try check(body == "code=c%2Bd&name=Termometri&grant_type=authorization_code&code_verifier=v1", "token body \(body)")

        let devices = try DirigeraClient.devicesRequest(host: "192.168.1.19", token: "secret-token")
        try check(devices.httpMethod == "GET", "devices method")
        try check(devices.url?.absoluteString == "https://192.168.1.19:8443/v1/devices", "devices URL")
        try check(devices.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token", "devices authorization")
        for request in [authorize, token, devices] {
            try check(request.cachePolicy == .reloadIgnoringLocalCacheData, "requests bypass the cache")
        }
    }

    static func hostValidation() throws {
        for host in ["hub.local", "gw2-abc123.local", "192.168.1.19", " hub.local "] {
            _ = try DirigeraClient.authorizeRequest(host: host, challenge: "x")
        }
        for host in ["", "https://hub.local", "hub.local/v1", "hub.local:8443", "hub local", "hub.local?x=1", "user@hub"] {
            do {
                _ = try DirigeraClient.authorizeRequest(host: host, challenge: "x")
                throw DirigeraTestFailure(description: "host \"\(host)\" must be rejected")
            } catch DirigeraError.invalidAddress {}
        }
    }

    static func certificatePin() throws {
        let fingerprint = DirigeraTrust.fingerprint(of: Data("abc".utf8))
        try check(fingerprint == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 hex")

        // Pairing: the first certificate is remembered, every later one must match it.
        var decision = DirigeraTrust.evaluate(fingerprint: "aa", pinned: nil, observed: nil)
        try check(decision.accept && decision.observed == "aa", "first certificate during pairing")
        decision = DirigeraTrust.evaluate(fingerprint: "aa", pinned: nil, observed: "aa")
        try check(decision.accept, "same certificate during pairing")
        decision = DirigeraTrust.evaluate(fingerprint: "bb", pinned: nil, observed: "aa")
        try check(!decision.accept && decision.observed == "aa", "a second certificate during pairing is refused")
        // Paired: only the pinned certificate.
        try check(DirigeraTrust.evaluate(fingerprint: "aa", pinned: "aa", observed: nil).accept, "pinned certificate")
        try check(!DirigeraTrust.evaluate(fingerprint: "bb", pinned: "aa", observed: nil).accept, "other certificate")
        try check(DirigeraTrust.evaluate(fingerprint: "AA", pinned: "aa", observed: nil).accept, "hex case is irrelevant")
    }

    static func clientStatusMapping() async throws {
        let state = DirigeraHTTPStub.state
        let client = try stubbedClient()

        state.reset(replies: [(200, "{\"code\":\"code-9\"}")])
        let code = try await client.requestCode(challenge: "abc")
        try check(code == "code-9", "authorization code")

        state.reset(replies: [(403, "{\"error\":\"Forbidden\"}"), (200, "{\"access_token\":\"secret-token\"}")])
        let waiting = try await client.requestToken(code: "code-9", verifier: "v", name: "Termometri")
        try check(waiting == nil, "403 means the button was not pressed yet")
        let token = try await client.requestToken(code: "code-9", verifier: "v", name: "Termometri")
        try check(token == "secret-token", "token after the button")

        state.reset(replies: [(200, devicesJSON)])
        let devices = try await client.devices(token: "secret-token")
        try check(devices.count == 3, "devices through the client")
        try check(state.recorded().first?.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token",
                  "bearer token sent")

        for (status, expected) in [(401, DirigeraError.unauthorized), (500, .unexpectedResponse(500))] {
            state.reset(replies: [(status, "")])
            do {
                _ = try await client.devices(token: "secret-token")
                throw DirigeraTestFailure(description: "HTTP \(status) must fail")
            } catch let error as DirigeraError {
                try check(error == expected, "HTTP \(status) maps to \(expected), got \(error)")
                try check(!(error.errorDescription ?? "").contains("secret-token"), "token in error text")
            }
        }

        state.reset(replies: [], failTransport: true)
        do {
            _ = try await client.devices(token: "secret-token")
            throw DirigeraTestFailure(description: "transport failure must fail")
        } catch let error as DirigeraError {
            try check(error == .unreachable, "transport failure maps to unreachable, got \(error)")
        }

        state.reset(replies: [(200, "{\"code\":5}")])
        do {
            _ = try await client.requestCode(challenge: "abc")
            throw DirigeraTestFailure(description: "a malformed code must fail")
        } catch DirigeraError.unexpectedResponse {}
    }

    static func pairing() async throws {
        let api = FakeAPI(tokenReplies: [nil, nil, "secret-token"])
        let credentials = try await DirigeraPairing.pair(api: api, name: "Termometri", timeout: 2, pollInterval: 0.01)
        try check(credentials.token == "secret-token" && credentials.certificateSHA256 == "ab12", "pairing result")
        try check(api.codeRequests == 1, "one authorization code per pairing")

        do {
            _ = try await DirigeraPairing.pair(api: FakeAPI(tokenReplies: []), name: "Termometri",
                                               timeout: 0.1, pollInterval: 0.01)
            throw DirigeraTestFailure(description: "pairing without the button must time out")
        } catch DirigeraError.pairingTimeout {}

        do {
            _ = try await DirigeraPairing.pair(api: FakeAPI(tokenReplies: ["secret-token"], fingerprint: nil),
                                               name: "Termometri", timeout: 1, pollInterval: 0.01)
            throw DirigeraTestFailure(description: "pairing without a certificate must fail")
        } catch DirigeraError.missingCertificate {}
    }

    @MainActor
    fileprivate static func makeConnection(api: FakeAPI, tokens: MemoryTokens, defaults: UserDefaults) -> DirigeraConnection {
        DirigeraConnection(defaults: defaults, tokens: tokens, makeAPI: { _, _ in api },
                           pairingTimeout: 1, pollInterval: 0.01)
    }

    static func freshDefaults() -> UserDefaults {
        let name = "DirigeraTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    static func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw DirigeraTestFailure(description: "condition not reached in 3 s")
    }

    @MainActor
    static func connectionPairing() async throws {
        let devices = try DirigeraDevice.decodeList(Data(devicesJSON.utf8))
        let api = FakeAPI(tokenReplies: [nil, "secret-token"], devices: .success(devices))
        let tokens = MemoryTokens()
        let defaults = freshDefaults()
        let connection = makeConnection(api: api, tokens: tokens, defaults: defaults)
        try check(!connection.isPaired, "a new connection is not paired")

        connection.pair(host: " hub.local ")
        try check(connection.isPairing, "pairing in progress")
        try await waitUntil { !connection.isPairing && !connection.devices.isEmpty }
        try check(connection.isPaired, "paired after the button")
        try check(connection.configuration.host == "hub.local", "host trimmed and saved")
        try check(connection.configuration.certificateSHA256 == "ab12", "certificate pinned")
        try check(tokens.token == "secret-token", "token in the store")
        try check(connection.outlets.map(\.id) == ["bbbb_1"], "outlets listed")
        try check(!connection.message.contains("secret-token"), "token never shown")

        let reloaded = makeConnection(api: api, tokens: tokens, defaults: defaults)
        try check(reloaded.isPaired && reloaded.configuration.host == "hub.local", "configuration survives a restart")
    }

    @MainActor
    static func connectionFailures() async throws {
        // Button never pressed: nothing is saved.
        let tokens = MemoryTokens()
        let defaults = freshDefaults()
        let silent = makeConnection(api: FakeAPI(tokenReplies: []), tokens: tokens, defaults: defaults)
        silent.pair(host: "hub.local")
        try await waitUntil { !silent.isPairing }
        try check(!silent.isPaired && tokens.token == nil, "timeout saves nothing")
        try check(silent.message == DirigeraError.pairingTimeout.errorDescription, "timeout message")

        // Invalid address: refused before any request.
        let api = FakeAPI(tokenReplies: ["secret-token"])
        let invalid = makeConnection(api: api, tokens: tokens, defaults: defaults)
        invalid.pair(host: "https://hub.local")
        try check(!invalid.isPairing && api.codeRequests == 0, "invalid address refused at once")
        try check(invalid.message == DirigeraError.invalidAddress.errorDescription, "invalid address message")

        // Keychain refuses the token: the pairing is not kept.
        let lockedTokens = MemoryTokens()
        lockedTokens.fail = true
        let locked = makeConnection(api: FakeAPI(tokenReplies: ["secret-token"]), tokens: lockedTokens, defaults: defaults)
        locked.pair(host: "hub.local")
        try await waitUntil { !locked.isPairing }
        try check(!locked.isPaired, "no pairing without a stored token")
        try check(locked.message == DirigeraTokenError.unavailable.errorDescription, "keychain message")

        // A revoked token keeps the configuration and asks for a new pairing.
        let revokedAPI = FakeAPI(tokenReplies: ["secret-token"])
        let revokedTokens = MemoryTokens()
        let revoked = makeConnection(api: revokedAPI, tokens: revokedTokens, defaults: freshDefaults())
        revoked.pair(host: "hub.local")
        try await waitUntil { !revoked.isPairing && !revoked.isLoading }
        revokedAPI.setDevices(.failure(.unauthorized))
        revoked.refresh()
        try await waitUntil { !revoked.isLoading }
        try check(revoked.isPaired, "configuration kept after 401")
        try check(revoked.message == DirigeraError.unauthorized.errorDescription, "401 message")
    }

    @MainActor
    static func connectionOutletAndForget() async throws {
        let devices = try DirigeraDevice.decodeList(Data(devicesJSON.utf8))
        let api = FakeAPI(tokenReplies: ["secret-token"], devices: .success(devices))
        let tokens = MemoryTokens()
        let defaults = freshDefaults()
        let connection = makeConnection(api: api, tokens: tokens, defaults: defaults)
        connection.pair(host: "hub.local")
        try await waitUntil { !connection.isPairing && !connection.devices.isEmpty }

        connection.selectOutlet("bbbb_1")
        try check(connection.outlet?.name == "Stufetta" && connection.meter?.activePower == 880.25, "selected outlet")
        let reloaded = makeConnection(api: api, tokens: tokens, defaults: defaults)
        try check(reloaded.configuration.outletID == "bbbb_1", "outlet survives a restart")

        connection.forget()
        try check(!connection.isPaired && connection.devices.isEmpty, "forget clears the hub")
        try check(connection.configuration.outletID == nil, "forget clears the outlet")
        try check(tokens.token == nil, "forget deletes the token")
        let afterForget = makeConnection(api: api, tokens: tokens, defaults: defaults)
        try check(!afterForget.isPaired, "forget survives a restart")
    }
}
