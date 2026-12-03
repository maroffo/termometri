import Foundation

public struct PWSConfiguration: Codable, Equatable {
    public var sensorID: UUID?
    public var stationID: String
    public var isEnabled: Bool
    public var lastSuccessAt: Date?
    public var lastObservationAt: Date?

    public init(sensorID: UUID? = nil, stationID: String = "", isEnabled: Bool = false,
                lastSuccessAt: Date? = nil, lastObservationAt: Date? = nil) {
        self.sensorID = sensorID
        self.stationID = stationID
        self.isEnabled = isEnabled
        self.lastSuccessAt = lastSuccessAt
        self.lastObservationAt = lastObservationAt
    }

    public func allows(_ sensor: SensorSnapshot, reading: SensorReading, now: Date) -> Bool {
        isEnabled && sensorID == sensor.id && sensor.placement == .outdoor
            && !stationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && now.timeIntervalSince(reading.timestamp) >= -60
            && now.timeIntervalSince(reading.timestamp) < SamplingPolicy.refreshInterval
            && (lastObservationAt.map { reading.timestamp > $0 } ?? true)
    }
}

public enum PWSUploadError: Error, LocalizedError {
    case credentials, invalidReading, httpStatus(Int), rejected, unconfirmed, network

    public var errorDescription: String? {
        switch self {
        case .credentials: return "Controlla l’identificativo della stazione e la chiave API."
        case .invalidReading: return "La lettura non è recente o non è valida."
        case .httpStatus(let code): return "Il servizio ha risposto con errore \(code)."
        case .rejected: return "PWSweather ha rifiutato i dati. Controlla stazione e chiave API."
        case .unconfirmed: return "PWSweather non ha confermato la ricezione dei dati."
        case .network: return "Invio non riuscito. Riproverò con la prossima lettura."
        }
    }
}

public protocol PWSUploading: Sendable {
    func upload(stationID: String, apiKey: String, reading: SensorReading, now: Date) async throws
}

final class StationUploadSession: NSObject, URLSessionTaskDelegate {
    static func make(_ configuration: URLSessionConfiguration) -> URLSession {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        return URLSession(configuration: configuration, delegate: StationUploadSession(), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward the station key or measurements to another URL.
        completionHandler(nil)
    }
}

public struct PWSWeatherClient: PWSUploading {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        session = StationUploadSession.make(configuration)
    }

    public static func request(stationID: String, apiKey: String, reading: SensorReading, now: Date) throws -> URLRequest {
        guard !stationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !apiKey.isEmpty else {
            throw PWSUploadError.credentials
        }
        let age = now.timeIntervalSince(reading.timestamp)
        guard age >= -60, age < SamplingPolicy.refreshInterval, reading.temperature.isFinite,
              (0...100).contains(reading.humidity) else { throw PWSUploadError.invalidReading }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var url = URLComponents(string: "https://pwsupdate.pwsweather.com/api/v1/submitwx")!
        url.queryItems = [
            URLQueryItem(name: "ID", value: stationID),
            URLQueryItem(name: "PASSWORD", value: apiKey),
            URLQueryItem(name: "dateutc", value: formatter.string(from: reading.timestamp)),
            URLQueryItem(name: "tempf", value: String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), reading.temperature * 9 / 5 + 32)),
            URLQueryItem(name: "humidity", value: String(reading.humidity)),
            URLQueryItem(name: "softwaretype", value: "Termometri/1.2"),
            URLQueryItem(name: "action", value: "updateraw")
        ]
        // A literal + is interpreted as a space by form-style query decoders.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: url.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("Termometri/1.2", forHTTPHeaderField: "User-Agent")
        return request
    }

    public static func validateResponse(_ data: Data, statusCode: Int) throws {
        guard (200...299).contains(statusCode) else { throw PWSUploadError.httpStatus(statusCode) }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if text == "success" { return }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if json["success"] as? Bool == false || (json["error"] != nil && !(json["error"] is NSNull)) {
                throw PWSUploadError.rejected
            }
            if json["success"] as? Bool == true || (json["status"] as? String)?.lowercased() == "success" { return }
        }
        if text.hasPrefix("error") || text.contains("invalidpasswordid") { throw PWSUploadError.rejected }
        throw PWSUploadError.unconfirmed
    }

    public func upload(stationID: String, apiKey: String, reading: SensorReading, now: Date) async throws {
        let request = try Self.request(stationID: stationID, apiKey: apiKey, reading: reading, now: now)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Transport errors may contain the request URL, including its secret.
            throw PWSUploadError.network
        }
        guard let response = response as? HTTPURLResponse else { throw PWSUploadError.unconfirmed }
        try Self.validateResponse(data, statusCode: response.statusCode)
    }
}
