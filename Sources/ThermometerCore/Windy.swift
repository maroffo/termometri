import Foundation

public struct WindyClient: PWSUploading {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        session = StationUploadSession.make(configuration)
    }

    public static func request(stationID: String, password: String, reading: SensorReading, now: Date) throws -> URLRequest {
        guard !stationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !password.isEmpty, password.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw PWSUploadError.credentials
        }
        let age = now.timeIntervalSince(reading.timestamp)
        guard age >= 0, age < SamplingPolicy.refreshInterval, reading.temperature.isFinite,
              (0...100).contains(reading.humidity) else { throw PWSUploadError.invalidReading }

        var url = URLComponents(string: "https://stations.windy.com/api/v2/observation/update")!
        url.queryItems = [
            URLQueryItem(name: "id", value: stationID),
            URLQueryItem(name: "ts", value: String(Int64(reading.timestamp.timeIntervalSince1970))),
            URLQueryItem(name: "temp", value: String(reading.temperature)),
            URLQueryItem(name: "rh", value: String(reading.humidity)),
            URLQueryItem(name: "softwaretype", value: "Termometri")
        ]
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: url.url!, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(password)", forHTTPHeaderField: "Authorization")
        return request
    }

    public func upload(stationID: String, apiKey: String, reading: SensorReading, now: Date) async throws {
        let request = try Self.request(stationID: stationID, password: apiKey, reading: reading, now: now)
        let response: URLResponse
        do {
            (_, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw PWSUploadError.network
        }
        guard let response = response as? HTTPURLResponse else { throw PWSUploadError.network }
        switch response.statusCode {
        case 200...299: return
        case 401, 403: throw PWSUploadError.credentials
        default: throw PWSUploadError.httpStatus(response.statusCode)
        }
    }
}
