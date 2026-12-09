// ABOUTME: Tests for the DIRIGERA client (PKCE, requests, certificate pin, pairing) and the app's hub connection
// ABOUTME: No network, Keychain or preferences on disk: HTTP goes through a URLProtocol stub, secrets and preferences live in memory
import Foundation
import Security
@testable import ThermometerCore

private struct DirigeraTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw DirigeraTestFailure(description: message) }
}

private func expectError<T>(_ expected: DirigeraError, _ label: String, _ body: () async throws -> T) async throws {
    do {
        _ = try await body()
        throw DirigeraTestFailure(description: "\(label): no error, expected \(expected)")
    } catch let error as DirigeraError {
        try check(error == expected, "\(label): got \(error), expected \(expected)")
    }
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

/// Two self-signed certificates (openssl, P-256) and their SHA-256 as computed by `shasum -a 256` on the DER.
private let certificateA = Data(base64Encoded: "MIIBYTCCAQagAwIBAgIUIeLwu7ZJbqny9e3kC3mk0pKbTpEwCgYIKoZIzj0EAwIwFjEUMBIGA1UEAwwLaHViLWEubG9jYWwwHhcNMjYxMjA5MTMzOTAwWhcNMzYxMjA2MTMzOTAwWjAWMRQwEgYDVQQDDAtodWItYS5sb2NhbDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABK3CIX5RJkQpgLVNbFW73ZZ6NRwluRB1tRUh0sOMtxm0YM0fmI91M4RJL288uDWiZWb2RiYFUbRwGyxHPCW+NKqjMjAwMB0GA1UdDgQWBBQNQVQJnSjXqdxQ2iCExZMiuT79HzAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0kAMEYCIQC8ZTN3HUobjwQyeqtbiPCIvRQfXZUiyYj/+3v+Vq5ERQIhAPqQSpjCw1khPCc8/ECMg9UpzG+OYEbGB/T6MQrI4HdH")!
private let certificateB = Data(base64Encoded: "MIIBXzCCAQagAwIBAgIUS+Jdz03mBgCOTO4sI3GyuatqT6gwCgYIKoZIzj0EAwIwFjEUMBIGA1UEAwwLaHViLWIubG9jYWwwHhcNMjYxMjA5MTMzOTAwWhcNMzYxMjA2MTMzOTAwWjAWMRQwEgYDVQQDDAtodWItYi5sb2NhbDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABBBdQcWN7CaSDctj8RSSRwDrc/rNs6gCp77OttZxKaxwbgfCBr+rLQSpyP5NKsMJiDE7OUvzdr5GRnoe/IXMwMejMjAwMB0GA1UdDgQWBBQYaFS5Tbj6dpOjRnAGAmLQBqYujDAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCIEYrWk26usU5KfMZKwxtQnIjYKqCIcBg6ZgEiJz1+94ZAiAYUHtn9Ne9HgoPv6Mw1z4ul1CJ49vG+qQQXPQzgpXcQA==")!
private let fingerprintA = "2e5986a13ad1af3d1697048da39ade20a694b229bed46dad5d7f87008127ee2a"

private let outletID = "af4875a3-6644-4953-a72f-169d20c124b9_1"

/// GET /v1/devices/{id} for one outlet, shaped like the entries of the list.
private let outletJSON = """
{"id": "af4875a3-6644-4953-a72f-169d20c124b9_1", "type": "outlet", "deviceType": "outlet",
 "relationId": "af4875a3-6644-4953-a72f-169d20c124b9", "isReachable": true,
 "attributes": {"customName": "TermoVentilatore", "isOn": false}}
"""

/// Triggers and actions as the hub returned them on 2026-12-09 for a scene created like scene B with 120 s
/// (it adds trigger ids, an `endTrigger` copy, an `app` trigger and the action's `deviceId`); id and info added here.
private let sceneBReply = """
{"id":"f137fd19-f0bc-4e8e-a77b-c58d90e3b192","info":{"name":"Termometri: spegne dopo 2 min","icon":"scenes_clean_sparkles"},\
"type":"customScene","triggers":[{"id":"b55331dc-70a3-4c36-82ea-27f7192c6a19","type":"event","disabled":false,\
"trigger":{"days":["Mon","Tue","Wed","Thu","Fri","Sat","Sun"],"deviceId":"af4875a3-6644-4953-a72f-169d20c124b9_1",\
"filter":{"attribute":{"isOn":true}}},"endTrigger":{"type":"duration","trigger":{"duration":120}},\
"endTriggerEvent":{"type":"duration","trigger":{"duration":120}}},\
{"id":"ffd3a1da-2bc0-4ffd-bf37-5ce3efbd1a26","type":"app","disabled":false}],\
"actions":[{"id":"af4875a3-6644-4953-a72f-169d20c124b9_1","type":"device",\
"deviceId":"af4875a3-6644-4953-a72f-169d20c124b9_1","enabled":true,"attributes":{"isOn":true}}]}
"""

/// Scene C with the same hub additions as scene B. Only `nextTriggerAt` was printed for C on 2026-12-09.
private let sceneCReply = """
{"id":"60610e1a-9661-47dd-8615-b50ac5dfc1f6","info":{"name":"Termometri: spegne alle 20:00","icon":"scenes_moon"},\
"type":"customScene","triggers":[{"id":"c1","type":"time","disabled":false,\
"trigger":{"days":["Mon","Tue","Wed","Thu","Fri","Sat","Sun"],"time":"20:00"}},\
{"id":"c2","type":"app","disabled":false}],\
"actions":[{"id":"af4875a3-6644-4953-a72f-169d20c124b9_1","type":"device",\
"deviceId":"af4875a3-6644-4953-a72f-169d20c124b9_1","enabled":true,"attributes":{"isOn":false}}]}
"""

/// A scene the user made in the IKEA app, with a trigger and an action Termometri does not know.
private let userSceneReply = """
{"id":"u-1","info":{"name":"Buonanotte","icon":"scenes_moon"},"type":"userScene",\
"triggers":[{"id":"t1","type":"sunriseSunset","trigger":{"days":["Mon"],"type":"sunset","offset":-30}}],\
"actions":[{"id":"lamp_1","type":"device","enabled":true,"attributes":{"lightLevel":40}}]}
"""

/// Same JSON value, whatever the key order.
private func sameJSON(_ data: Data?, _ expected: String) -> Bool {
    guard let data, let actual = try? JSONSerialization.jsonObject(with: data) as? NSObject,
          let wanted = try? JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSObject else { return false }
    return actual.isEqual(wanted)
}

// MARK: HTTP stub

private enum StubReply {
    case status(Int, String)
    case transportFailure
    case redirect(toHost: String)
    /// Asks the task's delegate to judge the server, as a TLS handshake does, then answers 200 only if accepted.
    case serverTrustChallenge
    /// Hands this certificate to the guard of the request itself and answers `[]` only if it is accepted.
    /// URLSession drops the trust object of a challenge sent through a URLProtocol, so the guard is called directly.
    case trustedChallenge(Data)
    /// Never answers: the request ends only when its task is cancelled.
    case hang
}

private final class StubState: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [StubReply] = []
    private var requests: [URLRequest] = []

    func reset(_ replies: [StubReply]) {
        lock.withLock {
            self.replies = replies
            requests = []
        }
    }
    func next(for request: URLRequest) -> StubReply {
        lock.withLock {
            requests.append(request)
            return replies.isEmpty ? .status(500, "") : replies.removeFirst()
        }
    }
    func recorded() -> [URLRequest] {
        lock.withLock { requests }
    }
}

private final class DirigeraHTTPStub: URLProtocol, URLAuthenticationChallengeSender, @unchecked Sendable {
    static let state = StubState()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func respond(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func startLoading() {
        switch Self.state.next(for: request) {
        case .transportFailure:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        case .status(let status, let body):
            respond(status, body)
        case .redirect(let host):
            var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            components.host = host
            var next = request
            next.url = components.url
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": components.url!.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // Refused redirects end with the 302 itself, which the protocol must still deliver.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .serverTrustChallenge:
            let space = URLProtectionSpace(host: request.url?.host ?? "", port: 8443, protocol: "https", realm: nil,
                                           authenticationMethod: NSURLAuthenticationMethodServerTrust)
            client?.urlProtocol(self, didReceive: URLAuthenticationChallenge(
                protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                failureResponse: nil, error: nil, sender: self))
        case .hang:
            break
        case .trustedChallenge(let certificate):
            guard let requestGuard = task?.delegate as? DirigeraRequestGuard else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            if judge(requestGuard, TrustSpace(certificate: certificate)).0 == .useCredential {
                respond(200, "[]")
            } else {
                client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            }
        }
    }
    override func stopLoading() {}

    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) { respond(200, "[]") }
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { respond(200, "[]") }
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) { respond(200, "[]") }
    func cancel(_ challenge: URLAuthenticationChallenge) {
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
    }
}

private func stubConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DirigeraHTTPStub.self]
    return configuration
}

// MARK: TLS challenge fixtures

private final class TrustSpace: URLProtectionSpace, @unchecked Sendable {
    private let trust: SecTrust?
    init(certificate: Data?, method: String = NSURLAuthenticationMethodServerTrust) {
        if let certificate, let parsed = SecCertificateCreateWithData(nil, certificate as CFData) {
            var made: SecTrust?
            SecTrustCreateWithCertificates(parsed, SecPolicyCreateSSL(true, "hub.local" as CFString), &made)
            trust = made
        } else {
            trust = nil
        }
        super.init(host: "hub.local", port: 8443, protocol: "https", realm: nil, authenticationMethod: method)
    }
    required init?(coder: NSCoder) { nil }
    override var serverTrust: SecTrust? { trust }
}

private final class ChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

/// Runs one challenge through a guard and returns its decision.
private func judge(_ requestGuard: DirigeraRequestGuard, _ space: URLProtectionSpace)
    -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: URL(string: "https://hub.local:8443/v1/devices")!)
    let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
                                               failureResponse: nil, error: nil, sender: ChallengeSender())
    var outcome: (URLSession.AuthChallengeDisposition, URLCredential?) = (.rejectProtectionSpace, nil)
    requestGuard.urlSession(session, task: task, didReceive: challenge) { outcome = ($0, $1) }
    return outcome
}

private final class InvalidationWatch: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var invalidatedFlag = false
    var invalidated: Bool { lock.withLock { invalidatedFlag } }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.withLock { invalidatedFlag = true }
    }
}

// MARK: Fakes

private actor Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private struct TokenPoll: Equatable {
    let code: String
    let verifier: String
    let name: String
}

/// Scripted hub during pairing: records what the pairing sends.
private final class FakePairing: DirigeraPairingAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [Result<DirigeraCredentials?, DirigeraError>]
    private let gate: Gate?
    private let presented: String
    private var recordedChallenges: [String] = []
    private var recordedPolls: [TokenPoll] = []
    private var finishedCount = 0

    /// `presented` is the certificate the fake hub shows while issuing the code.
    init(_ replies: [Result<DirigeraCredentials?, DirigeraError>], gate: Gate? = nil, presented: String = "ab12") {
        self.replies = replies
        self.gate = gate
        self.presented = presented
    }
    var challenges: [String] { lock.withLock { recordedChallenges } }
    var polls: [TokenPoll] { lock.withLock { recordedPolls } }
    var finished: Int { lock.withLock { finishedCount } }

    func requestCode(challenge: String) async throws -> DirigeraAuthorization {
        lock.withLock { recordedChallenges.append(challenge) }
        return DirigeraAuthorization(code: "code-1", certificateSHA256: presented)
    }
    func requestToken(code: String, verifier: String, name: String) async throws -> DirigeraCredentials? {
        lock.withLock { recordedPolls.append(TokenPoll(code: code, verifier: verifier, name: name)) }
        if let gate { await gate.wait() }
        let reply = lock.withLock { () -> Result<DirigeraCredentials?, DirigeraError> in
            finishedCount += 1
            return replies.isEmpty ? .success(nil) : replies.removeFirst()
        }
        return try reply.get()
    }
}

/// Scripted hub after pairing. A request answers with the reply set when it started, even if it waits on a gate.
private final class FakeHub: DirigeraHubAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var reply: Result<[DirigeraDevice], DirigeraError>
    private var gate: Gate?
    private var startedCount = 0
    init(_ reply: Result<[DirigeraDevice], DirigeraError>) { self.reply = reply }
    var started: Int { lock.withLock { startedCount } }
    func set(_ reply: Result<[DirigeraDevice], DirigeraError>, gate: Gate? = nil) {
        lock.withLock {
            self.reply = reply
            self.gate = gate
        }
    }
    func devices() async throws -> [DirigeraDevice] {
        let (startReply, startGate) = lock.withLock { () -> (Result<[DirigeraDevice], DirigeraError>, Gate?) in
            startedCount += 1
            return (self.reply, self.gate)
        }
        if let startGate { await startGate.wait() }
        return try startReply.get()
    }
    // The connection never switches the outlet nor touches scenes.
    func device(id: String) async throws -> DirigeraDevice { throw DirigeraError.unexpectedResponse(501) }
    func setOutlet(id: String, isOn: Bool) async throws { throw DirigeraError.unexpectedResponse(501) }
    func scenes() async throws -> [DirigeraScene] { throw DirigeraError.unexpectedResponse(501) }
    func createScene(_ scene: DirigeraSafetyScene) async throws { throw DirigeraError.unexpectedResponse(501) }
    func deleteScene(id: String) async throws { throw DirigeraError.unexpectedResponse(501) }
}

private struct HubCall: Equatable {
    let host: String
    let pin: String
    let token: String
}

/// Hands out the scripted pairing and hub, and records what the connection asked for.
private final class Factories {
    var pairing: FakePairing
    let hub: FakeHub
    var pairingHosts: [String] = []
    var hubCalls: [HubCall] = []

    init(pairing: FakePairing, hub: FakeHub = FakeHub(.success([]))) {
        self.pairing = pairing
        self.hub = hub
    }
}

private final class MemorySecrets: DirigeraSecretStoring {
    var secret: DirigeraSecret?
    var fail = false
    var failDelete = false
    func read() throws -> DirigeraSecret? {
        if fail { throw DirigeraSecretError.unavailable }
        return secret
    }
    func save(_ secret: DirigeraSecret) throws {
        if fail { throw DirigeraSecretError.saveFailed }
        self.secret = secret
    }
    func delete() throws {
        if fail || failDelete { throw DirigeraSecretError.deleteFailed }
        secret = nil
    }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

private let credentials = DirigeraCredentials(token: "secret-token", certificateSHA256: "ab12")
private let pairedSecret = DirigeraSecret(token: "secret-token", host: "hub.local", certificateSHA256: "ab12")

@main
struct DirigeraTests {
    static func main() async {
        do {
            try pkce()
            try deviceDecoding()
            try requestShapes()
            try hostValidation()
            try certificatePin()
            try requestGuard()
            try await pairingClientStatus()
            try await hubClientStatus()
            try heaterRequestShapes()
            try safetyScenes()
            try await heaterClientStatus()
            try await sessionInvalidation()
            try await pairingFlow()
            try await connectionPairing()
            try await connectionFailures()
            try await connectionRepairAndOutlet()
            try await connectionChangedCertificate()
            try await connectionCancellation()
            try await connectionForget()
            try await connectionKeychainAtStart()
            print("20 test DIRIGERA superati, nessuna rete e nessun accesso al Portachiavi reale.")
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

        let sparse = try DirigeraDevice.decodeList(Data("""
        [{"id": "c_1", "deviceType": "outlet", "attributes": {"customName": "  ", "model": "MSS315"}},
         {"id": "c_2", "deviceType": "electricalSensor", "attributes": {}}]
        """.utf8))
        try check(sparse[0].name == "MSS315", "blank name falls back to the model, got \(sparse[0].name)")
        try check(sparse[1].name == "electricalSensor", "no name nor model falls back to the type")
        try check(!sparse[0].isReachable, "missing reachability means unreachable")
        try check(sparse.meter(for: sparse[0]) == nil, "an outlet without relation has no meter")

        do {
            _ = try DirigeraDevice.decodeList(Data("{\"not\":\"a list\"}".utf8))
            throw DirigeraTestFailure(description: "an object must not decode as a device list")
        } catch DirigeraError.malformedResponse {}
    }

    static func requestShapes() throws {
        let authorize = try DirigeraRequests.authorize(host: "hub.local", challenge: "abc-_")
        try check(authorize.httpMethod == "GET", "authorize method")
        try check(authorize.url?.absoluteString ==
                  "https://hub.local:8443/v1/oauth/authorize?audience=homesmart.local&response_type=code&code_challenge=abc-_&code_challenge_method=S256",
                  "authorize URL \(authorize.url?.absoluteString ?? "-")")

        let token = try DirigeraRequests.token(host: "hub.local", code: "c+d", verifier: "v1", name: "Termometri")
        try check(token.httpMethod == "POST", "token method")
        try check(token.url?.absoluteString == "https://hub.local:8443/v1/oauth/token", "token URL")
        try check(token.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded", "token content type")
        let body = String(data: token.httpBody ?? Data(), encoding: .utf8) ?? ""
        try check(body == "code=c%2Bd&name=Termometri&grant_type=authorization_code&code_verifier=v1", "token body \(body)")
        try check(token.value(forHTTPHeaderField: "Authorization") == nil, "pairing requests carry no token")

        let devices = try DirigeraRequests.devices(host: "192.168.1.19", token: "secret-token")
        try check(devices.httpMethod == "GET", "devices method")
        try check(devices.url?.absoluteString == "https://192.168.1.19:8443/v1/devices", "devices URL")
        try check(devices.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token", "devices authorization")
        for request in [authorize, token, devices] {
            try check(request.cachePolicy == .reloadIgnoringLocalCacheData, "requests bypass the cache")
            try check(request.timeoutInterval == 10, "request timeout \(request.timeoutInterval)")
        }
    }

    static func hostValidation() throws {
        for host in ["hub.local", "gw2-abc123.local", "192.168.1.19", " hub.local "] {
            _ = try DirigeraRequests.authorize(host: host, challenge: "x")
        }
        let rejected = ["", "https://hub.local", "hub.local/v1", "hub.local:8443", "hub local", "hub.local?x=1",
                        "user@hub", ".hub", "-hub", String(repeating: "a", count: 254)]
        for host in rejected {
            do {
                _ = try DirigeraRequests.validatedHost(host)
                throw DirigeraTestFailure(description: "host \"\(host.prefix(20))\" must be rejected")
            } catch DirigeraError.invalidAddress {}
        }
        _ = try DirigeraRequests.validatedHost(String(repeating: "a", count: 253))
    }

    static func certificatePin() throws {
        try check(DirigeraTrust.fingerprint(of: Data("abc".utf8))
                  == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 hex")
        try check(DirigeraTrust.fingerprint(of: certificateA) == fingerprintA, "fixture A fingerprint matches shasum")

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

        // A failed request: a refused certificate always wins, then cancellation, then "unreachable".
        try check(DirigeraTrust.transportError(refusedCertificate: true, cancelled: false) as? DirigeraError
                  == .certificateMismatch, "refused certificate")
        try check(DirigeraTrust.transportError(refusedCertificate: true, cancelled: true) as? DirigeraError
                  == .certificateMismatch, "refused certificate while cancelled")
        try check(DirigeraTrust.transportError(refusedCertificate: false, cancelled: true) is CancellationError,
                  "cancellation")
        try check(DirigeraTrust.transportError(refusedCertificate: false, cancelled: false) as? DirigeraError
                  == .unreachable, "plain transport failure")
    }

    /// The delegate that guards every request, called directly with real certificates: no TLS, no Keychain.
    static func requestGuard() throws {
        let pinned = DirigeraPin(pinned: fingerprintA)
        let match = DirigeraRequestGuard(pin: pinned)
        var outcome = judge(match, TrustSpace(certificate: certificateA))
        try check(outcome.0 == .useCredential && outcome.1 != nil && !match.refusedCertificate, "pinned certificate accepted")
        let mismatch = DirigeraRequestGuard(pin: pinned)
        outcome = judge(mismatch, TrustSpace(certificate: certificateB))
        try check(outcome.0 == .cancelAuthenticationChallenge && outcome.1 == nil, "other certificate refused")
        try check(mismatch.refusedCertificate && !match.refusedCertificate, "refusal belongs to its own request")

        // Pairing: the first certificate seen becomes the only acceptable one for this client.
        let pairing = DirigeraPin(pinned: nil)
        let first = DirigeraRequestGuard(pin: pairing)
        outcome = judge(first, TrustSpace(certificate: certificateA))
        try check(outcome.0 == .useCredential && pairing.observedFingerprint == fingerprintA, "first certificate pinned")
        let second = DirigeraRequestGuard(pin: pairing)
        outcome = judge(second, TrustSpace(certificate: certificateB))
        try check(outcome.0 == .cancelAuthenticationChallenge && second.refusedCertificate, "second certificate refused")
        try check(pairing.observedFingerprint == fingerprintA, "the first certificate stays pinned")

        // A server-trust challenge with nothing to check is refused, not handed to the system.
        let noTrust = DirigeraRequestGuard(pin: pinned)
        outcome = judge(noTrust, TrustSpace(certificate: nil))
        try check(outcome.0 == .cancelAuthenticationChallenge && noTrust.refusedCertificate, "no trust object refused")
        let basic = DirigeraRequestGuard(pin: pinned)
        outcome = judge(basic, TrustSpace(certificate: certificateA, method: NSURLAuthenticationMethodHTTPBasic))
        try check(outcome.0 == .performDefaultHandling && !basic.refusedCertificate, "other challenges use the default")
    }

    static func pairingClientStatus() async throws {
        let state = DirigeraHTTPStub.state
        // The stub has no TLS: the client sees a certificate only when the test admits one into its pin.
        let client = try DirigeraPairingClient(host: "hub.local", configuration: stubConfiguration())
        _ = client.transport.pin.admit(fingerprintA)

        state.reset([.status(200, "{\"code\":\"code-9\"}")])
        let authorization = try await client.requestCode(challenge: "abc")
        try check(authorization == DirigeraAuthorization(code: "code-9", certificateSHA256: fingerprintA),
                  "authorization carries the certificate seen: \(authorization)")
        for status in [500, 204] {
            state.reset([.status(status, "{\"code\":\"x\"}")])
            try await expectError(.unexpectedResponse(status), "authorize \(status)") {
                try await client.requestCode(challenge: "abc")
            }
        }
        state.reset([.status(200, "{\"code\":5}")])
        try await expectError(.malformedResponse, "authorize malformed") { try await client.requestCode(challenge: "abc") }

        state.reset([.status(403, "{\"error\":\"Forbidden\"}")])
        let waiting = try await client.requestToken(code: "code-9", verifier: "v", name: "Termometri")
        try check(waiting == nil, "403 means the button was not pressed yet")
        for status in [400, 500] {
            state.reset([.status(status, "")])
            try await expectError(.unexpectedResponse(status), "token \(status)") {
                try await client.requestToken(code: "code-9", verifier: "v", name: "Termometri")
            }
        }
        for body in ["{}", "{\"access_token\":\"\"}"] {
            state.reset([.status(200, body)])
            try await expectError(.malformedResponse, "token body \(body)") {
                try await client.requestToken(code: "code-9", verifier: "v", name: "Termometri")
            }
        }
        state.reset([.status(200, "{\"access_token\":\"t-1\"}")])
        let issued = try await client.requestToken(code: "code-9", verifier: "v", name: "Termometri")
        try check(issued == DirigeraCredentials(token: "t-1", certificateSHA256: fingerprintA), "credentials \(String(describing: issued))")

        // A new pairing client trusts the first certificate the handshake shows, and keeps it.
        let fresh = try DirigeraPairingClient(host: "hub.local", configuration: stubConfiguration())
        state.reset([.trustedChallenge(certificateA)])
        try await expectError(.malformedResponse, "code request through the handshake") {
            try await fresh.requestCode(challenge: "abc")
        }
        try check(fresh.transport.pin.observedFingerprint == fingerprintA, "the pairing client pins what the handshake showed")

        // Without any certificate seen, neither a code nor a token becomes part of a pairing.
        let blind = try DirigeraPairingClient(host: "hub.local", configuration: stubConfiguration())
        state.reset([.status(200, "{\"code\":\"code-9\"}"), .status(200, "{\"access_token\":\"t-1\"}")])
        try await expectError(.missingCertificate, "code without certificate") { try await blind.requestCode(challenge: "abc") }
        try await expectError(.missingCertificate, "token without certificate") {
            try await blind.requestToken(code: "code-9", verifier: "v", name: "Termometri")
        }
    }

    static func hubClientStatus() async throws {
        let state = DirigeraHTTPStub.state
        let client = try DirigeraHubClient(host: "hub.local", pinnedFingerprint: fingerprintA, token: "secret-token",
                                           configuration: stubConfiguration())

        // The client's transport carries the pin it was built with. Another certificate comes first:
        // an unpinned client would trust it on first use.
        try check(judge(DirigeraRequestGuard(pin: client.transport.pin), TrustSpace(certificate: certificateB)).0
                  == .cancelAuthenticationChallenge, "hub client refuses another certificate, even as the first one")
        try check(judge(DirigeraRequestGuard(pin: client.transport.pin), TrustSpace(certificate: certificateA)).0
                  == .useCredential, "hub client admits its pinned certificate")

        // The guard of each request carries that pin too.
        state.reset([.trustedChallenge(certificateB)])
        try await expectError(.certificateMismatch, "request answered with another certificate") { try await client.devices() }
        state.reset([.trustedChallenge(certificateA)])
        _ = try await client.devices()

        // No cache, cookies or stored credentials, and short timeouts, on the session the client builds.
        let configuration = stubConfiguration()
        _ = try DirigeraHubClient(host: "hub.local", pinnedFingerprint: fingerprintA, token: "t", configuration: configuration)
        try check(configuration.urlCache == nil && configuration.httpCookieStorage == nil
                  && !configuration.httpShouldSetCookies && configuration.urlCredentialStorage == nil,
                  "session keeps no cache, cookies or credentials")
        try check(configuration.timeoutIntervalForRequest == 10 && configuration.timeoutIntervalForResource == 15,
                  "session timeouts")

        state.reset([.status(200, devicesJSON)])
        let devices = try await client.devices()
        try check(devices.count == 3, "devices through the client")
        try check(state.recorded().first?.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token",
                  "bearer token sent")

        for (reply, expected) in [(StubReply.status(401, ""), DirigeraError.unauthorized),
                                  (.status(500, ""), .unexpectedResponse(500)),
                                  (.status(200, "{}"), .malformedResponse),
                                  (.transportFailure, .unreachable),
                                  (.serverTrustChallenge, .certificateMismatch)] {
            state.reset([reply])
            try await expectError(expected, "devices \(reply)") { try await client.devices() }
        }

        // A request cancelled while waiting for the hub ends as a cancellation, not as "unreachable".
        state.reset([.hang])
        let waiting = Task { try await client.devices() }
        for _ in 0..<300 where state.recorded().isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        waiting.cancel()
        do {
            _ = try await waiting.value
            throw DirigeraTestFailure(description: "a cancelled request returned devices")
        } catch is CancellationError {
        } catch {
            throw DirigeraTestFailure(description: "a cancelled request ended as \(error)")
        }

        state.reset([.redirect(toHost: "evil.example"), .status(200, devicesJSON)])
        try await expectError(.unexpectedResponse(302), "redirect") { try await client.devices() }
        try check(state.recorded().compactMap { $0.url?.host } == ["hub.local"], "the redirect was followed")
    }

    static func heaterRequestShapes() throws {
        let on = try DirigeraRequests.setOutlet(host: "hub.local", token: "secret-token", id: outletID, isOn: true)
        try check(on.httpMethod == "PATCH", "switch method")
        try check(on.url?.absoluteString == "https://hub.local:8443/v1/devices/\(outletID)", "switch URL")
        try check(on.value(forHTTPHeaderField: "Content-Type") == "application/json", "switch content type")
        try check(String(data: on.httpBody ?? Data(), encoding: .utf8) == #"[{"attributes":{"isOn":true}}]"#, "switch on body")
        let off = try DirigeraRequests.setOutlet(host: "hub.local", token: "secret-token", id: outletID, isOn: false)
        try check(String(data: off.httpBody ?? Data(), encoding: .utf8) == #"[{"attributes":{"isOn":false}}]"#, "switch off body")

        let device = try DirigeraRequests.device(host: "hub.local", token: "secret-token", id: outletID)
        try check(device.httpMethod == "GET" && device.url?.absoluteString == "https://hub.local:8443/v1/devices/\(outletID)",
                  "device request \(device.url?.absoluteString ?? "-")")

        let scenes = try DirigeraRequests.scenes(host: "hub.local", token: "secret-token")
        try check(scenes.httpMethod == "GET" && scenes.url?.absoluteString == "https://hub.local:8443/v1/scenes", "scenes request")

        // The bodies of the two scenes as the hub accepted them on 2026-12-09.
        let days = #"["Mon","Tue","Wed","Thu","Fri","Sat","Sun"]"#
        let maxDuration = try DirigeraRequests.createScene(host: "hub.local", token: "secret-token",
                                                           scene: .maxDuration(outletID: outletID, seconds: 3900))
        try check(maxDuration.httpMethod == "POST" && maxDuration.url?.absoluteString == "https://hub.local:8443/v1/scenes",
                  "create scene request")
        try check(maxDuration.value(forHTTPHeaderField: "Content-Type") == "application/json", "create scene content type")
        try check(sameJSON(maxDuration.httpBody, """
        {"info":{"name":"Termometri: spegne dopo 65 min","icon":"scenes_clean_sparkles"},"type":"customScene",
         "triggers":[{"type":"event","trigger":{"days":\(days),"deviceId":"\(outletID)","filter":{"attribute":{"isOn":true}}},
                      "endTriggerEvent":{"type":"duration","trigger":{"duration":3900}}}],
         "actions":[{"id":"\(outletID)","type":"device","enabled":true,"attributes":{"isOn":true}}]}
        """), "scene B body \(String(data: maxDuration.httpBody ?? Data(), encoding: .utf8) ?? "-")")
        let dailyOff = try DirigeraRequests.createScene(host: "hub.local", token: "secret-token",
                                                        scene: .dailyOff(outletID: outletID, minute: 7 * 60 + 5))
        try check(sameJSON(dailyOff.httpBody, """
        {"info":{"name":"Termometri: spegne alle 07:05","icon":"scenes_moon"},"type":"customScene",
         "triggers":[{"type":"time","trigger":{"days":\(days),"time":"07:05"}}],
         "actions":[{"id":"\(outletID)","type":"device","enabled":true,"attributes":{"isOn":false}}]}
        """), "scene C body \(String(data: dailyOff.httpBody ?? Data(), encoding: .utf8) ?? "-")")

        let delete = try DirigeraRequests.deleteScene(host: "hub.local", token: "secret-token", id: "f137fd19-f0bc")
        try check(delete.httpMethod == "DELETE" && delete.url?.absoluteString == "https://hub.local:8443/v1/scenes/f137fd19-f0bc",
                  "delete scene request")

        for request in [on, off, device, scenes, maxDuration, dailyOff, delete] {
            try check(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token", "token on \(request.url!)")
            try check(request.cachePolicy == .reloadIgnoringLocalCacheData && request.timeoutInterval == 10,
                      "cache and timeout on \(request.url!)")
        }

        // Identifiers go into the path: nothing that could leave it or reach another endpoint.
        for id in ["", "../scenes", "a/b", "x?y", "x#y", "a b", "%2e%2e", String(repeating: "a", count: 129)] {
            for build in [{ try DirigeraRequests.setOutlet(host: "hub.local", token: "t", id: id, isOn: true) },
                          { try DirigeraRequests.device(host: "hub.local", token: "t", id: id) },
                          { try DirigeraRequests.deleteScene(host: "hub.local", token: "t", id: id) }] {
                do {
                    _ = try build()
                    throw DirigeraTestFailure(description: "identifier \(id) accepted")
                } catch DirigeraError.malformedResponse {}
            }
        }
        do {
            _ = try DirigeraRequests.createScene(host: "hub.local", token: "t", scene: .dailyOff(outletID: "../x", minute: 0))
            throw DirigeraTestFailure(description: "scene for an invalid outlet accepted")
        } catch DirigeraError.malformedResponse {}
    }

    static func safetyScenes() throws {
        // Values the app hands over are brought into the hub's range.
        try check(DirigeraSafetyScene.maxDuration(outletID: outletID, seconds: 3600.2)
                  == .maxDuration(outletID: outletID, seconds: 3601), "durations round up to whole seconds")
        try check(DirigeraSafetyScene.dailyOff(outletID: outletID, minute: 24 * 60)
                  == .dailyOff(outletID: outletID, minute: 0), "24:00 is midnight")

        try check(DirigeraSafetyScene.parse(Data(sceneBReply.utf8)) == .maxDuration(outletID: outletID, seconds: 120),
                  "the hub's reply for scene B")
        try check(DirigeraSafetyScene.parse(Data(sceneCReply.utf8)) == .dailyOff(outletID: outletID, minute: 20 * 60),
                  "scene C")
        try check(DirigeraSafetyScene.parse(Data(userSceneReply.utf8)) == nil, "a scene of the user")
        try check(DirigeraSafetyScene.parse(Data("[]".utf8)) == nil, "not a scene")
        for scene in [DirigeraSafetyScene.maxDuration(outletID: outletID, seconds: 3900),
                      .dailyOff(outletID: outletID, minute: 0), .dailyOff(outletID: outletID, minute: 23 * 60 + 59)] {
            let body = try DirigeraRequests.createScene(host: "hub.local", token: "t", scene: scene).httpBody ?? Data()
            try check(DirigeraSafetyScene.parse(body) == scene, "what Termometri sends reads back as \(scene)")
        }

        // Changes made in the IKEA app, or a format this version does not know: no longer a safety scene.
        let changedB = [
            ("trigger disabled", #""type":"event","disabled":false"#, #""type":"event","disabled":true"#),
            ("a day less", #""days":["Mon","Tue","#, #""days":["Tue","#),
            ("no end", #""endTriggerEvent":{"type":"duration","trigger":{"duration":120}}"#, #""endTriggerEvent":null"#),
            ("end at a time", #""endTriggerEvent":{"type":"duration","trigger":{"duration":120}}"#,
             #""endTriggerEvent":{"type":"time","trigger":{"time":"10:00"}}"#),
            ("end of another kind", #""endTriggerEvent":{"type":"duration","trigger":{"duration":120}}"#,
             #""endTriggerEvent":{"type":"sunriseSunset","trigger":{"duration":120}}"#),
            ("zero duration", #""endTriggerEvent":{"type":"duration","trigger":{"duration":120}}"#,
             #""endTriggerEvent":{"type":"duration","trigger":{"duration":0}}"#),
            ("started by switching off", #""filter":{"attribute":{"isOn":true}}"#, #""filter":{"attribute":{"isOn":false}}"#),
            ("started by another device", #""deviceId":"af4875a3-6644-4953-a72f-169d20c124b9_1","filter""#,
             #""deviceId":"lamp_1","filter""#),
            ("action disabled", #""enabled":true"#, #""enabled":false"#),
            ("action switches off", #""attributes":{"isOn":true}}]"#, #""attributes":{"isOn":false}}]"#),
            ("isOn as a number", #""attributes":{"isOn":true}}]"#, #""attributes":{"isOn":1}}]"#),
            ("second action", #""attributes":{"isOn":true}}]"#,
             #""attributes":{"isOn":true}},{"id":"lamp_1","type":"device","enabled":true,"attributes":{"isOn":true}}]"#),
            ("second trigger", #"{"id":"ffd3a1da-2bc0-4ffd-bf37-5ce3efbd1a26","type":"app","disabled":false}"#,
             #"{"id":"x","type":"time","trigger":{"days":["Mon"],"time":"10:00"}}"#)
        ]
        let changedC = [
            ("time out of range", #""time":"20:00""#, #""time":"24:00""#),
            ("time with seconds", #""time":"20:00""#, #""time":"20:00:00""#),
            ("time without a leading zero", #""time":"20:00""#, #""time":"7:05""#),
            ("action switches on", #""attributes":{"isOn":false}}]"#, #""attributes":{"isOn":true}}]"#),
            ("with an end", #""time":"20:00"}}"#, #""time":"20:00"},"endTriggerEvent":{"type":"duration","trigger":{"duration":60}}}"#)
        ]
        for (fixture, changes) in [(sceneBReply, changedB), (sceneCReply, changedC)] {
            for (label, from, to) in changes {
                try check(fixture.components(separatedBy: from).count == 2, "\(label): \(from) appears once")
                let changed = fixture.replacingOccurrences(of: from, with: to)
                try check(DirigeraSafetyScene.parse(Data(changed.utf8)) == nil, "\(label) is not a safety scene")
            }
        }

        let list = try DirigeraScene.decodeList(Data("[\(sceneBReply),\(userSceneReply),\(sceneCReply)]".utf8))
        try check(list.map(\.id) == ["f137fd19-f0bc-4e8e-a77b-c58d90e3b192", "u-1", "60610e1a-9661-47dd-8615-b50ac5dfc1f6"],
                  "scene ids \(list.map(\.id))")
        try check(list.map(\.name) == ["Termometri: spegne dopo 2 min", "Buonanotte", "Termometri: spegne alle 20:00"],
                  "scene names")
        try check(list.map(\.safety) == [.maxDuration(outletID: outletID, seconds: 120), nil,
                                         .dailyOff(outletID: outletID, minute: 20 * 60)], "safety scenes in the list")
        // One scene in an unexpected shape does not hide the others.
        let odd = #"{"id":"odd","info":{"name":"Strana"},"triggers":"none","actions":7}"#
        let withOdd = try DirigeraScene.decodeList(Data("[\(odd),\(sceneCReply)]".utf8))
        try check(withOdd.map(\.safety) == [nil, .dailyOff(outletID: outletID, minute: 20 * 60)], "an odd scene")
        for body in [#"{"id":"x"}"#, #"[{"info":{"name":"no id"}}]"#, "not json"] {
            do {
                _ = try DirigeraScene.decodeList(Data(body.utf8))
                throw DirigeraTestFailure(description: "\(body) decoded as a scene list")
            } catch DirigeraError.malformedResponse {}
        }

        // Only Termometri's scenes, by name and shape, are deleted; one per wanted scene stays.
        func scene(_ id: String, _ name: String, _ safety: DirigeraSafetyScene?) -> DirigeraScene {
            DirigeraScene(id: id, name: name, safety: safety)
        }
        let hourB = DirigeraSafetyScene.maxDuration(outletID: outletID, seconds: 3900)
        let eightC = DirigeraSafetyScene.dailyOff(outletID: outletID, minute: 20 * 60)
        let current = [
            scene("s1", "Termometri: spegne dopo 65 min", hourB),
            scene("u1", "Buonanotte", nil),
            scene("u2", "Spegni la stufa", eightC),
            scene("s2", "Termometri: spegne alle 20:00", eightC),
            scene("s3", "Termometri: spegne dopo 65 min", hourB),
            scene("s4", "Termometri: spegne dopo 2 min", .maxDuration(outletID: outletID, seconds: 120)),
            scene("s5", "Termometri: spegne alle 20:00", nil)
        ]
        var plan = DirigeraSafetyScene.changes(current: current, wanted: [hourB, eightC])
        try check(plan.create.isEmpty && plan.delete == ["s3", "s4"],
                  "duplicates and old settings go; one edited into another shape is the user's now: \(plan)")
        let twoHours = DirigeraSafetyScene.maxDuration(outletID: outletID, seconds: 7500)
        plan = DirigeraSafetyScene.changes(current: current, wanted: [twoHours, eightC])
        try check(plan.create == [twoHours] && plan.delete == ["s1", "s3", "s4"], "a new duration: \(plan)")
        plan = DirigeraSafetyScene.changes(current: current, wanted: [])
        try check(plan.create.isEmpty && plan.delete == ["s1", "s2", "s3", "s4"], "automation off: \(plan)")
        // A scene under Termometri's name for a device Termometri never followed is the user's.
        let lamp = scene("lamp", "Termometri: lampada", .dailyOff(outletID: "lamp_9", minute: 1200))
        plan = DirigeraSafetyScene.changes(current: current + [lamp], wanted: [hourB, eightC], outlets: [outletID])
        try check(plan.create.isEmpty && plan.delete == ["s3", "s4"], "only scenes of outlets Termometri followed: \(plan)")
        plan = DirigeraSafetyScene.changes(current: [lamp], wanted: [], outlets: [outletID, "lamp_9"])
        try check(plan.delete == ["lamp"], "a followed outlet's scene goes: \(plan)")
        let other = [DirigeraSafetyScene.maxDuration(outletID: "other_1", seconds: 3900), .dailyOff(outletID: "other_1", minute: 1200)]
        plan = DirigeraSafetyScene.changes(current: current, wanted: other)
        try check(plan.create == other && plan.delete == ["s1", "s2", "s3", "s4"], "another outlet: \(plan)")
    }

    static func heaterClientStatus() async throws {
        let state = DirigeraHTTPStub.state
        let client = try DirigeraHubClient(host: "hub.local", pinnedFingerprint: fingerprintA, token: "secret-token",
                                           configuration: stubConfiguration())
        let scene = DirigeraSafetyScene.maxDuration(outletID: outletID, seconds: 3900)

        state.reset([.status(202, "")])
        try await client.setOutlet(id: outletID, isOn: true)
        state.reset([.status(200, outletJSON)])
        let outlet = try await client.device(id: outletID)
        try check(outlet.id == outletID && outlet.name == "TermoVentilatore" && outlet.isOn == false, "one device: \(outlet)")
        state.reset([.status(200, "[\(sceneBReply),\(userSceneReply)]")])
        let listed = try await client.scenes()
        try check(listed.map(\.safety) == [.maxDuration(outletID: outletID, seconds: 120), nil], "scene list")
        state.reset([.status(201, #"{"id":"6e991868-c687-4c71-9288-4dab33f0ba0e"}"#)])
        try await client.createScene(scene)
        state.reset([.status(204, "")])
        try await client.deleteScene(id: "6e991868-c687-4c71-9288-4dab33f0ba0e")
        state.reset([.status(404, "")])
        try await client.deleteScene(id: "6e991868-c687-4c71-9288-4dab33f0ba0e")

        // Every request goes through the same authorized send: same token, same pin, same meaning of a failure.
        let calls: [(String, () async throws -> Void)] = [
            ("switch", { try await client.setOutlet(id: outletID, isOn: false) }),
            ("device", { _ = try await client.device(id: outletID) }),
            ("scenes", { _ = try await client.scenes() }),
            ("create scene", { try await client.createScene(scene) }),
            ("delete scene", { try await client.deleteScene(id: "s-1") })
        ]
        for (label, call) in calls {
            for (reply, expected) in [(StubReply.status(401, ""), DirigeraError.unauthorized),
                                      (.status(500, ""), .unexpectedResponse(500)),
                                      (.transportFailure, .unreachable),
                                      (.trustedChallenge(certificateB), .certificateMismatch),
                                      (.redirect(toHost: "evil.example"), .unexpectedResponse(302))] {
                state.reset([reply])
                try await expectError(expected, "\(label) \(reply)", call)
                let sent = state.recorded()
                try check(sent.count == 1 && sent[0].url?.host == "hub.local"
                          && sent[0].value(forHTTPHeaderField: "Authorization") == "Bearer secret-token",
                          "\(label): one request to the hub, with the token")
            }
        }

        for (label, call) in calls.prefix(2) {
            state.reset([.status(404, "")])
            try await expectError(.deviceNotFound, "\(label) of an outlet that is gone", call)
        }
        state.reset([.status(404, "")])
        try await expectError(.unexpectedResponse(404), "scene list not found") { try await client.scenes() }
        state.reset([.status(404, "")])
        try await expectError(.unexpectedResponse(404), "scene creation not found") { try await client.createScene(scene) }
        state.reset([.status(200, "[]")])
        try await expectError(.malformedResponse, "a list for one device") { try await client.device(id: outletID) }
        state.reset([.status(200, "{}")])
        try await expectError(.malformedResponse, "an object for the scene list") { try await client.scenes() }

        // An invalid identifier never reaches the hub.
        state.reset([.status(202, "")])
        try await expectError(.malformedResponse, "invalid outlet") { try await client.setOutlet(id: "../scenes", isOn: true) }
        try check(state.recorded().isEmpty, "nothing sent for an invalid identifier")
    }

    /// Dropping a client closes its URLSession.
    static func sessionInvalidation() async throws {
        let watch = InvalidationWatch()
        do {
            _ = try DirigeraTransport(host: "hub.local", pinned: nil, configuration: stubConfiguration(), sessionDelegate: watch)
        }
        for _ in 0..<200 where !watch.invalidated {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try check(watch.invalidated, "the session of a released transport is invalidated")
    }

    static func pairingFlow() async throws {
        let api = FakePairing([.success(nil), .success(nil), .success(credentials)])
        let result = try await DirigeraPairing.pair(api: api, name: "Termometri", timeout: 2, pollInterval: 0.001)
        try check(result == credentials, "pairing result")
        try check(api.challenges.count == 1 && api.polls.count == 3, "one code, three polls")
        let verifier = api.polls[0].verifier
        try check(api.challenges[0] == DirigeraPKCE.challenge(for: verifier), "challenge derived from the verifier")
        try check(api.polls.allSatisfy { $0 == TokenPoll(code: "code-1", verifier: verifier, name: "Termometri") },
                  "every poll sends the hub's code, the same verifier and the app name")

        // Pairing again: the expected certificate lets it go on, a different one stops it before any token request.
        let same = FakePairing([.success(credentials)])
        _ = try await DirigeraPairing.pair(api: same, name: "Termometri", expectedCertificate: "AB12", timeout: 1, pollInterval: 0.001)
        try check(same.polls.count == 1, "same certificate: pairing continues")
        let other = FakePairing([.success(credentials)], presented: "cd34")
        try await expectError(.certificateChanged("cd34"), "changed certificate") {
            try await DirigeraPairing.pair(api: other, name: "Termometri", expectedCertificate: "ab12",
                                           timeout: 1, pollInterval: 0.001)
        }
        try check(other.polls.isEmpty, "no token request after a certificate change")

        // Ten seconds, a poll every two: attempts at 0, 2, 4, 6, 8 and 10, then the timeout.
        let clock = FakeClock()
        let silent = FakePairing([])
        do {
            _ = try await DirigeraPairing.pair(api: silent, name: "Termometri", timeout: 10, pollInterval: 2,
                                               now: { clock.now }, sleep: { clock.advance($0) })
            throw DirigeraTestFailure(description: "pairing without the button must time out")
        } catch DirigeraError.pairingTimeout {}
        try check(silent.polls.count == 6, "polls before the timeout: \(silent.polls.count)")

        // The default sleep counts seconds: one second at 0.2 s gives about six polls, not thousands.
        let real = FakePairing([])
        do {
            _ = try await DirigeraPairing.pair(api: real, name: "Termometri", timeout: 1, pollInterval: 0.2)
        } catch DirigeraError.pairingTimeout {}
        try check((5...8).contains(real.polls.count), "polls with the default sleep: \(real.polls.count)")

        try await expectError(.unexpectedResponse(500), "hub error during pairing") {
            try await DirigeraPairing.pair(api: FakePairing([.failure(.unexpectedResponse(500))]),
                                           name: "Termometri", timeout: 10, pollInterval: 0.001)
        }
    }

    // MARK: Connection

    @MainActor
    fileprivate static func makeConnection(_ factories: Factories, secrets: MemorySecrets,
                                           defaults: UserDefaults) -> DirigeraConnection {
        DirigeraConnection(
            defaults: defaults, secrets: secrets,
            makePairingAPI: { host in
                factories.pairingHosts.append(host)
                return factories.pairing
            },
            makeHubAPI: { host, pin, token in
                factories.hubCalls.append(HubCall(host: host, pin: pin, token: token))
                return factories.hub
            },
            pairingTimeout: 1, pollInterval: 0.01)
    }

    /// Empty preferences for one scenario, kept in memory.
    static func withDefaults(_ body: (UserDefaults) async throws -> Void) async throws {
        try await body(MemoryDefaults())
    }

    static func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw DirigeraTestFailure(description: "condition not reached in 3 s")
    }

    static func save(_ configuration: DirigeraConfiguration, in defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(configuration), forKey: DirigeraConnection.preferenceKey)
    }

    @MainActor
    static func connectionPairing() async throws {
        let devices = try DirigeraDevice.decodeList(Data(devicesJSON.utf8))
        try await withDefaults { defaults in
            let factories = Factories(pairing: FakePairing([.success(nil), .success(credentials)]),
                                      hub: FakeHub(.success(devices)))
            let secrets = MemorySecrets()
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            try check(!connection.isPaired, "a new connection is not paired")

            connection.pair(host: " hub.local ")
            try check(connection.isPairing, "pairing in progress")
            try await waitUntil { !connection.isPairing && connection.devicesFetchedAt != nil }
            try check(factories.pairingHosts == ["hub.local"], "pairing client for the trimmed host")
            try check(factories.hubCalls == [HubCall(host: "hub.local", pin: "ab12", token: "secret-token")],
                      "hub client bound to the pinned certificate and the new token: \(factories.hubCalls)")
            try check(secrets.secret == pairedSecret, "token, host and certificate stored together")
            try check(connection.isPaired && connection.configuration.host == "hub.local", "host saved")
            try check(connection.configuration.certificateSHA256 == "ab12", "certificate pinned")
            try check(connection.outlets.map(\.id) == ["bbbb_1"], "outlets listed")
            try check(!connection.isOutletMissing, "no outlet chosen, nothing missing")
            try check(makeConnection(factories, secrets: secrets, defaults: defaults).isPaired, "the pairing survives a restart")

            connection.refresh()
            try await waitUntil { !connection.isLoading }
            try check(factories.hubCalls.count == 1, "the hub client is reused between refreshes")

            // Edited preferences are replaced at start by the Keychain item (a late unlock: connectionKeychainAtStart).
            try save(DirigeraConfiguration(host: "evil.local", certificateSHA256: "ff"), in: defaults)
            let tampered = makeConnection(factories, secrets: secrets, defaults: defaults)
            tampered.refresh()
            try await waitUntil { !tampered.isLoading }
            try check(factories.hubCalls.last == HubCall(host: "hub.local", pin: "ab12", token: "secret-token"),
                      "client built from the Keychain item: \(factories.hubCalls)")
            try check(tampered.message == "Abbinato al DIRIGERA hub.local.", "message names the Keychain host: \(tampered.message)")
            try check(tampered.configuration.host == "hub.local" && tampered.configuration.certificateSHA256 == "ab12",
                      "the preferences copy follows the Keychain item")

            // At start the copy is realigned field by field, keeps the outlet and is saved.
            let aligned = DirigeraConfiguration(host: "hub.local", certificateSHA256: "ab12", outletID: "bbbb_1")
            for stale in [DirigeraConfiguration(host: "hub.local", certificateSHA256: "ff", outletID: "bbbb_1"),
                          DirigeraConfiguration(host: "evil.local", certificateSHA256: "ab12", outletID: "bbbb_1")] {
                try save(stale, in: defaults)
                let restarted = makeConnection(factories, secrets: secrets, defaults: defaults)
                try check(restarted.configuration == aligned, "\(stale) realigned to \(restarted.configuration)")
                let saved = try defaults.data(forKey: DirigeraConnection.preferenceKey)
                    .map { try JSONDecoder().decode(DirigeraConfiguration.self, from: $0) }
                try check(saved == aligned, "the realigned copy is saved: \(String(describing: saved))")
            }
        }
    }

    @MainActor
    static func connectionFailures() async throws {
        try await withDefaults { defaults in
            // Button never pressed: nothing is saved.
            let secrets = MemorySecrets()
            let silent = makeConnection(Factories(pairing: FakePairing([])), secrets: secrets, defaults: defaults)
            silent.pair(host: "hub.local")
            try await waitUntil { !silent.isPairing }
            try check(!silent.isPaired && secrets.secret == nil, "timeout saves nothing")
            try check(silent.message == DirigeraError.pairingTimeout.errorDescription, "timeout message")
            try check(silent.changedCertificate == nil, "a timeout is not a certificate change")

            // Invalid address: refused before any client exists.
            let factories = Factories(pairing: FakePairing([.success(credentials)]))
            let invalid = makeConnection(factories, secrets: secrets, defaults: defaults)
            invalid.pair(host: "https://hub.local")
            try check(!invalid.isPairing && factories.pairingHosts.isEmpty, "invalid address refused at once")
            try check(invalid.message == DirigeraError.invalidAddress.errorDescription, "invalid address message")

            // Keychain refuses the token: the pairing is not kept.
            let lockedSecrets = MemorySecrets()
            lockedSecrets.fail = true
            let locked = makeConnection(Factories(pairing: FakePairing([.success(credentials)])),
                                        secrets: lockedSecrets, defaults: defaults)
            locked.pair(host: "hub.local")
            try await waitUntil { !locked.isPairing }
            try check(!locked.isPaired, "no pairing without a stored token")
            try check(locked.message == DirigeraSecretError.saveFailed.errorDescription, "keychain save message")
        }

        try await withDefaults { defaults in
            // A paired hub that does not answer may have moved: the message adds the way out, a first pairing does not.
            let unreachable = DirigeraError.unreachable.errorDescription ?? ""
            let factories = Factories(pairing: FakePairing([.failure(.unreachable)]))
            let connection = makeConnection(factories, secrets: MemorySecrets(), defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !connection.isPairing }
            try check(connection.message == unreachable, "first pairing: \(connection.message)")
            factories.pairing = FakePairing([.success(credentials)])
            connection.pair(host: "hub.local")
            try await waitUntil { !connection.isPairing && !connection.isLoading }
            let moved = unreachable + " " + DirigeraConnection.movedHint
            factories.hub.set(.failure(.unreachable))
            connection.refresh()
            try await waitUntil { !connection.isLoading }
            try check(connection.message == moved, "refresh of a paired hub: \(connection.message)")
            factories.pairing = FakePairing([.failure(.unreachable)])
            connection.repair()
            try await waitUntil { !connection.isPairing }
            try check(connection.message == moved, "re-pair: \(connection.message)")
        }

        for failure in [DirigeraError.unauthorized, .certificateMismatch] {
            try await withDefaults { defaults in
                // The list goes, the configuration stays, the next refresh builds a new client.
                let devices = try DirigeraDevice.decodeList(Data(devicesJSON.utf8))
                let factories = Factories(pairing: FakePairing([.success(credentials)]), hub: FakeHub(.success(devices)))
                let connection = makeConnection(factories, secrets: MemorySecrets(), defaults: defaults)
                connection.pair(host: "hub.local")
                try await waitUntil { !connection.isPairing && connection.devicesFetchedAt != nil }
                factories.hub.set(.failure(failure))
                connection.refresh()
                try await waitUntil { !connection.isLoading }
                try check(connection.isPaired, "configuration kept after \(failure)")
                try check(connection.devices.isEmpty && connection.devicesFetchedAt == nil, "devices cleared after \(failure)")
                try check(connection.message == failure.errorDescription, "\(failure) message")
                factories.hub.set(.success(devices))
                connection.refresh()
                try await waitUntil { !connection.isLoading }
                try check(factories.hubCalls.count == 2, "a new hub client after \(failure)")
            }
        }

        try await withDefaults { defaults in
            // Paired in the preferences only: without the Keychain item there is no pairing, the outlet stays.
            try save(DirigeraConfiguration(host: "hub.local", certificateSHA256: "ab12", outletID: "bbbb_1"), in: defaults)
            let factories = Factories(pairing: FakePairing([]))
            let secrets = MemorySecrets()
            let orphan = makeConnection(factories, secrets: secrets, defaults: defaults)
            try check(!orphan.isPaired && orphan.configuration == DirigeraConfiguration(outletID: "bbbb_1"),
                      "no Keychain item, no pairing: \(orphan.configuration)")
            try check(orphan.message == "Il token del DIRIGERA non è più nel Portachiavi: abbina l’hub come la prima volta.",
                      "no Keychain item message: \(orphan.message)")

            // The token goes away while the app runs, or the Keychain refuses: no client, and the message says so.
            secrets.secret = pairedSecret
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            try check(connection.isPaired && connection.configuration.host == "hub.local", "pairing read from the Keychain")
            secrets.secret = nil
            connection.refresh()
            try check(!connection.isLoading && factories.hubCalls.isEmpty, "no client without a token")
            try check(connection.message == DirigeraSecretError.missing.errorDescription, "missing token message")
            secrets.secret = pairedSecret
            secrets.fail = true
            connection.refresh()
            try check(!connection.isLoading && factories.hubCalls.isEmpty, "no client when the Keychain refuses")
            try check(connection.message == DirigeraSecretError.unavailable.errorDescription, "keychain read message")

            // Unreadable at start: the preferences copy stands, so the panel can offer Dimentica.
            try save(DirigeraConfiguration(host: "hub.local", certificateSHA256: "ab12"), in: defaults)
            let unreadable = makeConnection(factories, secrets: secrets, defaults: defaults)
            try check(unreadable.isPaired, "an unreadable item keeps the preferences copy")
            try check(unreadable.message == DirigeraSecretError.unavailable.errorDescription,
                      "unreadable item message at start: \(unreadable.message)")
            try save(DirigeraConfiguration(host: "hub.local"), in: defaults)
            let incomplete = makeConnection(factories, secrets: secrets, defaults: defaults)
            try check(!incomplete.isPaired, "a host without a certificate is not a pairing")
            try check(incomplete.message == "Il token del DIRIGERA nel Portachiavi non si riesce a leggere: abbina l’hub come la prima volta.",
                      "unreadable item without a pairing: \(incomplete.message)")
        }
    }

    @MainActor
    static func connectionRepairAndOutlet() async throws {
        let devices = try DirigeraDevice.decodeList(Data(devicesJSON.utf8))
        try await withDefaults { defaults in
            let factories = Factories(pairing: FakePairing([.success(credentials)]), hub: FakeHub(.success(devices)))
            let secrets = MemorySecrets()
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !connection.isPairing && connection.devicesFetchedAt != nil }

            connection.selectOutlet("bbbb_1")
            try check(connection.outlet?.name == "Stufetta" && connection.meter?.activePower == 880.25, "selected outlet")
            try check(!connection.isOutletMissing, "the outlet is on the hub")
            try check(makeConnection(factories, secrets: secrets, defaults: defaults).configuration.outletID == "bbbb_1",
                      "outlet survives a restart")
            try check(!makeConnection(factories, secrets: secrets, defaults: defaults).isOutletMissing,
                      "not missing before the first refresh")

            // A revoked token: pairing again with the same certificate keeps the outlet and builds a new client.
            factories.pairing = FakePairing([.success(DirigeraCredentials(token: "secret-2", certificateSHA256: "ab12"))])
            factories.hub.set(.failure(.unreachable))
            connection.repair()
            try check(connection.isPairing && factories.pairingHosts == ["hub.local", "hub.local"], "repair uses the stored host")
            try await waitUntil { !connection.isPairing && !connection.isLoading }
            try check(connection.configuration.outletID == "bbbb_1", "repair keeps the outlet")
            try check(factories.hubCalls.last == HubCall(host: "hub.local", pin: "ab12", token: "secret-2"),
                      "new client after repair: \(factories.hubCalls)")
            try check(connection.devices.isEmpty && connection.devicesFetchedAt == nil,
                      "nothing from before the repair is shown while the hub cannot be read")
            try check(!connection.isOutletMissing, "an unread hub does not report the outlet missing")

            factories.hub.set(.success(Array(devices.prefix(1))))
            connection.refresh()
            try await waitUntil { !connection.isLoading }
            try check(connection.isOutletMissing, "an outlet the paired hub does not list is reported")
        }
    }

    @MainActor
    static func connectionChangedCertificate() async throws {
        try await withDefaults { defaults in
            let factories = Factories(pairing: FakePairing([.success(credentials)]))
            let secrets = MemorySecrets()
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !connection.isPairing && !connection.isLoading }

            // A hub error during the re-pair is reported as such, not as a certificate change.
            factories.pairing = FakePairing([.failure(.unexpectedResponse(500))])
            connection.repair()
            try await waitUntil { !connection.isPairing }
            try check(connection.changedCertificate == nil && connection.message == DirigeraError.unexpectedResponse(500).errorDescription,
                      "a hub error is not a certificate change")

            // Something else answers with another certificate: nothing is requested, nothing changes.
            let impostor = FakePairing([.success(DirigeraCredentials(token: "stolen", certificateSHA256: "cd34"))],
                                       presented: "cd34")
            factories.pairing = impostor
            connection.repair()
            try await waitUntil { !connection.isPairing }
            try check(connection.changedCertificate == .init(host: "hub.local", paired: "ab12", fingerprint: "cd34"),
                      "change reported next to the paired certificate")
            try check(connection.message == DirigeraError.certificateChanged("cd34").errorDescription,
                      "first change message: \(connection.message)")
            try check(impostor.polls.isEmpty, "no token request to a different certificate")
            try check(secrets.secret == pairedSecret && connection.configuration.certificateSHA256 == "ab12",
                      "pairing untouched until the user decides")
            let pending = connection.message
            let hubCalls = factories.hubCalls.count
            connection.refresh()
            try check(!connection.isLoading && factories.hubCalls.count == hubCalls && connection.message == pending,
                      "no refresh while the change waits for a decision")
            connection.refuseChangedCertificate()
            try check(connection.changedCertificate == nil && secrets.secret == pairedSecret, "refused")
            try check(connection.message.contains("non è stato accettato"), "refusal message: \(connection.message)")

            // The user compared the fingerprints and accepts: the pairing goes on with exactly that certificate.
            connection.repair()
            try await waitUntil { !connection.isPairing }
            connection.acceptChangedCertificate()
            try await waitUntil { !connection.isPairing && !connection.isLoading }
            try check(impostor.polls.count == 1, "token requested once accepted")
            try check(connection.changedCertificate == nil && connection.configuration.certificateSHA256 == "cd34",
                      "new certificate pinned")
            try check(secrets.secret == DirigeraSecret(token: "stolen", host: "hub.local", certificateSHA256: "cd34"),
                      "Keychain item follows the accepted pairing")
        }

        try await withDefaults { defaults in
            // Edited preferences, replaced at start: re-pair, accept and the screen follow the Keychain item.
            try save(DirigeraConfiguration(host: "evil.local", certificateSHA256: "ff"), in: defaults)
            let secrets = MemorySecrets()
            secrets.secret = pairedSecret
            let factories = Factories(pairing: FakePairing([], presented: "cd34"))
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            connection.repair()
            try await waitUntil { !connection.isPairing }
            try check(factories.pairingHosts == ["hub.local"], "re-pair with the Keychain host: \(factories.pairingHosts)")
            try check(connection.changedCertificate == .init(host: "hub.local", paired: "ab12", fingerprint: "cd34"),
                      "compared with the Keychain certificate: \(String(describing: connection.changedCertificate))")

            // Accepting, a third certificate answers: the pairing stops again, before any token request.
            let third = FakePairing([.success(DirigeraCredentials(token: "t3", certificateSHA256: "ef56"))], presented: "ef56")
            factories.pairing = third
            connection.acceptChangedCertificate()
            try await waitUntil { !connection.isPairing }
            try check(factories.pairingHosts == ["hub.local", "hub.local"], "accept uses the host shown: \(factories.pairingHosts)")
            try check(third.polls.isEmpty && secrets.secret == pairedSecret, "accept pins exactly the certificate shown")
            try check(connection.changedCertificate == .init(host: "hub.local", paired: "ab12", fingerprint: "ef56"),
                      "the third certificate is reported against the paired one")
            try check(connection.message == DirigeraConnection.changedAgain, "third certificate message: \(connection.message)")

            connection.forget()
            try check(connection.changedCertificate == nil, "forget drops a pending change")
        }

        try await withDefaults { defaults in
            // Preferences lost, Keychain item kept: still paired, and a re-pair compares with the Keychain certificate.
            let secrets = MemorySecrets()
            secrets.secret = pairedSecret
            let impostor = FakePairing([.success(DirigeraCredentials(token: "stolen", certificateSHA256: "cd34"))],
                                       presented: "cd34")
            let connection = makeConnection(Factories(pairing: impostor), secrets: secrets, defaults: defaults)
            try check(connection.isPaired && connection.configuration.certificateSHA256 == "ab12",
                      "the Keychain item decides the pairing")
            connection.repair()
            try await waitUntil { !connection.isPairing }
            try check(connection.changedCertificate == .init(host: "hub.local", paired: "ab12", fingerprint: "cd34")
                      && impostor.polls.isEmpty && secrets.secret == pairedSecret, "no trust on first use over a kept pairing")
        }

        try await withDefaults { defaults in
            // The hub moved: re-pair at the address typed keeps the pin and the outlet.
            try save(DirigeraConfiguration(outletID: "bbbb_1"), in: defaults)
            let secrets = MemorySecrets()
            secrets.secret = pairedSecret
            let factories = Factories(pairing: FakePairing([.success(DirigeraCredentials(token: "t2", certificateSHA256: "ab12"))]))
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            connection.repair(host: " hub2.local ")
            try await waitUntil { !connection.isPairing && !connection.isLoading }
            try check(factories.pairingHosts == ["hub2.local"], "re-pair at the new address: \(factories.pairingHosts)")
            try check(secrets.secret == DirigeraSecret(token: "t2", host: "hub2.local", certificateSHA256: "ab12"),
                      "same certificate at the new address: \(String(describing: secrets.secret))")
            try check(connection.configuration == DirigeraConfiguration(host: "hub2.local", certificateSHA256: "ab12", outletID: "bbbb_1"),
                      "the outlet stays: \(connection.configuration)")

            // Something else at the address typed: compared with the paired certificate, then accepted there.
            let other = FakePairing([.success(DirigeraCredentials(token: "t3", certificateSHA256: "cd34"))], presented: "cd34")
            factories.pairing = other
            connection.repair(host: "hub3.local")
            try await waitUntil { !connection.isPairing }
            try check(other.polls.isEmpty
                      && connection.changedCertificate == .init(host: "hub3.local", paired: "ab12", fingerprint: "cd34"),
                      "a new address is still compared: \(String(describing: connection.changedCertificate))")
            connection.acceptChangedCertificate()
            try await waitUntil { !connection.isPairing && !connection.isLoading }
            try check(factories.pairingHosts.last == "hub3.local"
                      && secrets.secret == DirigeraSecret(token: "t3", host: "hub3.local", certificateSHA256: "cd34"),
                      "accepted at the address typed: \(String(describing: secrets.secret))")

            connection.repair(host: "https://hub.local")
            try check(!connection.isPairing && connection.message == DirigeraError.invalidAddress.errorDescription,
                      "an invalid address starts nothing")
        }

        try await withDefaults { defaults in
            // No trusted certificate to compare with: re-pair does not start, and points to forgetting the hub.
            try save(DirigeraConfiguration(host: "hub.local", certificateSHA256: "ab12"), in: defaults)
            let secrets = MemorySecrets()
            let factories = Factories(pairing: FakePairing([.success(credentials)]))
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            connection.repair()
            try check(!connection.isPairing && factories.pairingHosts.isEmpty, "no re-pair without the Keychain item")
            try check(connection.message == DirigeraSecretError.missing.errorDescription, "missing item message")
            secrets.secret = pairedSecret
            secrets.fail = true
            connection.repair()
            try check(!connection.isPairing && factories.pairingHosts.isEmpty, "no re-pair when the Keychain refuses")
            try check(connection.message == DirigeraSecretError.unavailable.errorDescription, "unreadable item message")
        }
    }

    @MainActor
    static func connectionCancellation() async throws {
        try await withDefaults { defaults in
            // The button is pressed after the user cancelled: the late token is thrown away.
            let gate = Gate()
            let pairing = FakePairing([.success(credentials)], gate: gate)
            let secrets = MemorySecrets()
            let connection = makeConnection(Factories(pairing: pairing), secrets: secrets, defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !pairing.polls.isEmpty }
            connection.cancelPairing()
            try check(!connection.isPairing && connection.message == "Abbinamento annullato.", "cancelled")
            await gate.open()
            try await waitUntil { pairing.finished == 1 }
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(!connection.isPaired && secrets.secret == nil, "a late token after cancel is not kept")
            try check(connection.message == "Abbinamento annullato.", "message unchanged by the late token")
        }

        try await withDefaults { defaults in
            // A late hub error after cancel changes nothing either.
            let gate = Gate()
            let pairing = FakePairing([.failure(.unexpectedResponse(500))], gate: gate)
            let connection = makeConnection(Factories(pairing: pairing), secrets: MemorySecrets(), defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !pairing.polls.isEmpty }
            connection.cancelPairing()
            await gate.open()
            try await waitUntil { pairing.finished == 1 }
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(connection.message == "Abbinamento annullato.", "late error after cancel ignored")
        }

        try await withDefaults { defaults in
            // Forgetting during a pairing: the late token must not pair the hub again.
            let gate = Gate()
            let pairing = FakePairing([.success(credentials)], gate: gate)
            let secrets = MemorySecrets()
            let connection = makeConnection(Factories(pairing: pairing), secrets: secrets, defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !pairing.polls.isEmpty }
            connection.forget()
            await gate.open()
            try await waitUntil { pairing.finished == 1 }
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(!connection.isPaired && secrets.secret == nil, "forget during pairing wins")
            try check(defaults.data(forKey: DirigeraConnection.preferenceKey) == nil, "no preferences after forget")
        }

        try await withDefaults { defaults in
            // Cancelling stops the polling, not only its effect.
            let pairing = FakePairing([])
            let connection = makeConnection(Factories(pairing: pairing), secrets: MemorySecrets(), defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { pairing.polls.count >= 2 }
            connection.cancelPairing()
            let polled = pairing.polls.count
            try await Task.sleep(nanoseconds: 100_000_000)
            try check(pairing.polls.count <= polled + 1, "polling went on after cancel: \(polled) → \(pairing.polls.count)")
        }

        for late in [Result<[DirigeraDevice], DirigeraError>.success(try DirigeraDevice.decodeList(Data(devicesJSON.utf8))),
                     .failure(.unauthorized)] {
            try await withDefaults { defaults in
                // A refresh answer that arrives after forget changes nothing.
                let factories = Factories(pairing: FakePairing([.success(credentials)]))
                let connection = makeConnection(factories, secrets: MemorySecrets(), defaults: defaults)
                connection.pair(host: "hub.local")
                try await waitUntil { !connection.isPairing && !connection.isLoading }
                let gate = Gate()
                factories.hub.set(late, gate: gate)
                connection.refresh()
                try check(connection.isLoading, "refresh started")
                connection.forget()
                await gate.open()
                try await Task.sleep(nanoseconds: 50_000_000)
                try check(connection.devices.isEmpty && connection.devicesFetchedAt == nil, "late \(late) ignored")
                try check(connection.message == "Nessun DIRIGERA abbinato.", "message after forget kept")
            }
        }

        try await withDefaults { defaults in
            // A second refresh replaces the first: the older answer, arriving last, is dropped.
            let devices = try DirigeraDevice.decodeList(Data(devicesJSON.utf8))
            let factories = Factories(pairing: FakePairing([.success(credentials)]))
            let connection = makeConnection(factories, secrets: MemorySecrets(), defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !connection.isPairing && !connection.isLoading }
            let started = factories.hub.started
            let gate = Gate()
            factories.hub.set(.success(devices), gate: gate)
            connection.refresh()
            try await waitUntil { factories.hub.started == started + 1 }

            // Cancel belongs to pairing: it leaves a refresh alone.
            let loadingMessage = connection.message
            connection.cancelPairing()
            try check(connection.isLoading && connection.message == loadingMessage, "cancel without a pairing changes nothing")

            factories.hub.set(.success(Array(devices.prefix(1))))
            connection.refresh()
            try await waitUntil { !connection.isLoading }
            try check(connection.devices.count == 1, "the newer answer is shown")
            await gate.open()
            try await Task.sleep(nanoseconds: 50_000_000)
            try check(connection.devices.count == 1, "the older answer, arriving last, is dropped: \(connection.devices.count)")
        }

        try await withDefaults { defaults in
            // A refresh during a re-pair must not cancel it, nor build a client.
            try save(DirigeraConfiguration(host: "hub.local", certificateSHA256: "ab12"), in: defaults)
            let secrets = MemorySecrets()
            secrets.secret = pairedSecret
            let gate = Gate()
            let factories = Factories(pairing: FakePairing([.success(credentials)], gate: gate))
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            connection.repair()
            connection.refresh()
            try check(connection.isPairing && !connection.isLoading, "the re-pair is still running")
            try check(factories.hubCalls.isEmpty, "no refresh during a re-pair")
            connection.cancelPairing()
            await gate.open()
        }
    }

    @MainActor
    static func connectionForget() async throws {
        try await withDefaults { defaults in
            let factories = Factories(pairing: FakePairing([.success(credentials)]),
                                      hub: FakeHub(.success(try DirigeraDevice.decodeList(Data(devicesJSON.utf8)))))
            let secrets = MemorySecrets()
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !connection.isPairing && connection.devicesFetchedAt != nil }
            connection.selectOutlet("bbbb_1")

            // The Keychain refuses to delete: nothing is forgotten.
            secrets.failDelete = true
            let before = defaults.data(forKey: DirigeraConnection.preferenceKey)
            connection.forget()
            try check(connection.isPaired && secrets.secret == pairedSecret, "kept when the token cannot be deleted")
            try check(defaults.data(forKey: DirigeraConnection.preferenceKey) == before, "preferences untouched")
            try check(connection.message == DirigeraSecretError.deleteFailed.errorDescription, "delete failure message")

            secrets.failDelete = false
            connection.forget()
            try check(!connection.isPaired && connection.devices.isEmpty, "forget clears the hub")
            try check(connection.configuration.outletID == nil && connection.devicesFetchedAt == nil, "forget clears the outlet")
            try check(secrets.secret == nil, "forget deletes the token")
            try check(!makeConnection(factories, secrets: secrets, defaults: defaults).isPaired, "forget survives a restart")
            try check(defaults.data(forKey: DirigeraConnection.preferenceKey) == nil, "forget removes the saved outlet")
        }
    }

    /// The Keychain item read at start, and read again when it was unreadable at start.
    @MainActor
    static func connectionKeychainAtStart() async throws {
        try await withDefaults { defaults in
            // Unreadable at start over edited preferences, readable later: refresh, re-pair and the panel follow the item.
            try save(DirigeraConfiguration(host: "evil.local", certificateSHA256: "ff"), in: defaults)
            let secrets = MemorySecrets()
            secrets.secret = pairedSecret
            secrets.fail = true
            let factories = Factories(pairing: FakePairing([], presented: "cd34"))
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            secrets.fail = false
            connection.refresh()
            try await waitUntil { !connection.isLoading }
            try check(factories.hubCalls.last == HubCall(host: "hub.local", pin: "ab12", token: "secret-token"),
                      "client from the item after a late unlock: \(factories.hubCalls)")
            let aligned = DirigeraConfiguration(host: "hub.local", certificateSHA256: "ab12")
            try check(connection.configuration == aligned, "the panel follows the item: \(connection.configuration)")
            let saved = try defaults.data(forKey: DirigeraConnection.preferenceKey)
                .map { try JSONDecoder().decode(DirigeraConfiguration.self, from: $0) }
            try check(saved == aligned, "the realigned copy is saved: \(String(describing: saved))")
            connection.refresh()
            try await waitUntil { !connection.isLoading }
            try check(connection.message == "Abbinato al DIRIGERA hub.local.", "second refresh: \(connection.message)")
            connection.repair()
            try await waitUntil { !connection.isPairing }
            try check(factories.pairingHosts == ["hub.local"]
                      && connection.changedCertificate == .init(host: "hub.local", paired: "ab12", fingerprint: "cd34"),
                      "re-pair from the item: \(factories.pairingHosts) \(String(describing: connection.changedCertificate))")
        }

        try await withDefaults { defaults in
            // The same, with re-pair as the first thing after the unlock: compared with the item, at its address.
            try save(DirigeraConfiguration(host: "evil.local", certificateSHA256: "ff"), in: defaults)
            let secrets = MemorySecrets()
            secrets.secret = pairedSecret
            secrets.fail = true
            let factories = Factories(pairing: FakePairing([], presented: "cd34"))
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            secrets.fail = false
            connection.repair()
            try await waitUntil { !connection.isPairing }
            try check(factories.pairingHosts == ["hub.local"]
                      && connection.changedCertificate == .init(host: "hub.local", paired: "ab12", fingerprint: "cd34"),
                      "first re-pair after the unlock: \(factories.pairingHosts) \(String(describing: connection.changedCertificate))")
        }

        try await withDefaults { defaults in
            // A pairing is saved in the preferences too: with the item unreadable at the next start, Dimentica is offered.
            let secrets = MemorySecrets()
            let factories = Factories(pairing: FakePairing([.success(credentials)]))
            let connection = makeConnection(factories, secrets: secrets, defaults: defaults)
            connection.pair(host: "hub.local")
            try await waitUntil { !connection.isPairing && !connection.isLoading }
            secrets.fail = true
            try check(makeConnection(factories, secrets: secrets, defaults: defaults).isPaired,
                      "the pairing is in the preferences for an unreadable restart")
        }

        try await withDefaults { defaults in
            // At start the copy on disk follows the item: cleared without it, written from it.
            try save(DirigeraConfiguration(host: "hub.local", certificateSHA256: "ab12", outletID: "bbbb_1"), in: defaults)
            let secrets = MemorySecrets()
            let factories = Factories(pairing: FakePairing([]))
            _ = makeConnection(factories, secrets: secrets, defaults: defaults)
            secrets.fail = true
            try check(!makeConnection(factories, secrets: secrets, defaults: defaults).isPaired, "orphan copy cleared on disk")
        }
        try await withDefaults { defaults in
            let secrets = MemorySecrets()
            secrets.secret = pairedSecret
            let factories = Factories(pairing: FakePairing([]))
            _ = makeConnection(factories, secrets: secrets, defaults: defaults)
            secrets.fail = true
            try check(makeConnection(factories, secrets: secrets, defaults: defaults).isPaired, "copy written from the item")
        }
    }
}
