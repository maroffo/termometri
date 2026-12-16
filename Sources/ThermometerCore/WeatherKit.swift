// ABOUTME: Apple WeatherKit web API: the ES256 token, the hourly request from 24 hours ago to 12 ahead, the decoded hours
// ABOUTME: Also when to ask again (once an hour, after a failure at the next quarter) and the chart's axis with the forecast
import CryptoKit
import Foundation

/// The three identifiers of the developer account; the private key they go with stays in the Keychain.
public struct WeatherKitCredentials: Codable, Equatable, Sendable {
    public let teamID: String
    public let serviceID: String
    public let keyID: String

    public init(teamID: String = "", serviceID: String = "", keyID: String = "") {
        self.teamID = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.serviceID = serviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keyID = keyID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isComplete: Bool { !teamID.isEmpty && !serviceID.isEmpty && !keyID.isEmpty }
}

/// Where the weather is asked for, rounded to two decimals (about a kilometre): the forecast grid is coarser, and the
/// preferences and Apple get a less precise position of the house.
public struct WeatherKitLocation: Codable, Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init?(latitude: Double, longitude: Double) {
        guard latitude.isFinite, longitude.isFinite, (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            return nil
        }
        // Adding zero turns a rounded -0.0 into 0.0, so the request never says "-0.00".
        self.latitude = (latitude * 100).rounded() / 100 + 0
        self.longitude = (longitude * 100).rounded() / 100 + 0
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let location = WeatherKitLocation(latitude: try container.decode(Double.self, forKey: .latitude),
                                                longitude: try container.decode(Double.self, forKey: .longitude)) else {
            throw DecodingError.dataCorruptedError(forKey: .latitude, in: container, debugDescription: "Coordinate non valide")
        }
        self = location
    }

    /// "45,46° N, 9,19° E", with the decimal separator of the locale and O for west, as in Italian.
    public func formatted(locale: Locale = .current) -> String {
        let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(2)).locale(locale)
        return "\(abs(latitude).formatted(number))° \(latitude < 0 ? "S" : "N"), "
            + "\(abs(longitude).formatted(number))° \(longitude < 0 ? "O" : "E")"
    }
}

/// One hour of Apple Weather, in the units of the history: °C, percentages, km/h, mm.
public struct WeatherHour: Equatable, Sendable {
    public let start: Date
    public let temperature: Double
    public let humidity: Double
    public let cloudCover: Double?
    public let windSpeed: Double?
    public let precipitation: Double?
    /// Apple's UV index, 0 at night; nil in hours saved before it was recorded.
    public let uvIndex: Double?

    public init(start: Date, temperature: Double, humidity: Double, cloudCover: Double?, windSpeed: Double?,
                precipitation: Double?, uvIndex: Double? = nil) {
        self.start = start
        self.temperature = temperature
        self.humidity = humidity
        self.cloudCover = cloudCover
        self.windSpeed = windSpeed
        self.precipitation = precipitation
        self.uvIndex = uvIndex
    }
}

/// What a history chart draws of Apple Weather: its line, and the 12 forecast hours on the axis.
public struct WeatherLayers: Equatable, Sendable {
    public let line: Bool
    public let forecast: Bool

    public init(line: Bool, forecast: Bool) {
        self.line = line
        self.forecast = forecast
    }
}

/// A point of the service's line in a chart: a missing hour starts a new segment.
public struct WeatherLinePoint: Identifiable, Equatable, Sendable {
    public var id: Date { hour.start }
    public let hour: WeatherHour
    public let segment: Int
}

public enum WeatherKitError: Error, Equatable, LocalizedError {
    case credentials, invalidKey, notEnabled, unauthorized, httpStatus(Int), unreadable, noHours, network

    public var errorDescription: String? {
        switch self {
        case .credentials: return "Inserisci Team ID, Services ID e ID della chiave."
        case .invalidKey: return "Il file non contiene una chiave privata WeatherKit (P-256, file .p8)."
        case .notEnabled:
            return "Apple dice che WeatherKit non è attivo: nell’App ID spunta WeatherKit nella scheda App Services, non solo in Capabilities."
        case .unauthorized: return "Apple ha rifiutato la richiesta: controlla Team ID, Services ID, ID della chiave e il file .p8."
        case .httpStatus(let code): return "Apple Meteo ha risposto con errore \(code). Riproverò al prossimo quarto d’ora."
        case .unreadable: return "Risposta di Apple Meteo non leggibile. Riproverò al prossimo quarto d’ora."
        case .noHours: return "Apple Meteo non ha restituito ore per questa posizione. Riproverò al prossimo quarto d’ora."
        case .network: return "Apple Meteo non raggiungibile. Riproverò al prossimo quarto d’ora."
        }
    }
}

public protocol WeatherKitFetching: Sendable {
    func hours(token: String, location: WeatherKitLocation, now: Date, timeZone: TimeZone) async throws -> [WeatherHour]
}

public enum WeatherKit {
    /// How far the charts of outdoor thermometers look ahead.
    public static let forecastAhead: TimeInterval = 12 * 60 * 60
    /// Apple's page of the other data sources, which must be linked next to the data.
    public static let attributionURL = URL(string: "https://developer.apple.com/weatherkit/data-source-attribution/")!
    /// The Apple Weather mark as Apple writes it, with the Apple logo character the system font draws.
    public static let trademark = "\u{F8FF} Weather"

    /// The developer account's private key, from the text of the downloaded .p8 file.
    public static func privateKey(pem: String) throws -> P256.Signing.PrivateKey {
        do {
            return try P256.Signing.PrivateKey(pemRepresentation: pem.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            throw WeatherKitError.invalidKey
        }
    }

    /// The JSON Web Token every request carries: ES256, with only the header fields and claims Apple allows.
    public static func token(credentials: WeatherKitCredentials, privateKey: P256.Signing.PrivateKey, issuedAt: Date,
                             lifetime: TimeInterval = 60 * 60) throws -> String {
        guard credentials.isComplete else { throw WeatherKitError.credentials }
        struct Header: Encodable { let alg: String, kid: String, id: String }
        struct Claims: Encodable { let iss: String, iat: Int, exp: Int, sub: String }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let issued = Int(issuedAt.timeIntervalSince1970)
        let header = try encoder.encode(Header(alg: "ES256", kid: credentials.keyID,
                                               id: "\(credentials.teamID).\(credentials.serviceID)"))
        let claims = try encoder.encode(Claims(iss: credentials.teamID, iat: issued, exp: issued + Int(lifetime),
                                               sub: credentials.serviceID))
        let signingInput = "\(base64URL(header)).\(base64URL(claims))"
        let signature = try privateKey.signature(for: Data(signingInput.utf8))
        return "\(signingInput).\(base64URL(signature.rawRepresentation))"
    }

    /// The hours from 24 hours before the current one to 12 after now, for the history and the chart.
    public static func request(location: WeatherKitLocation, token: String, now: Date, timeZone: TimeZone) -> URLRequest {
        let hour = (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var url = URLComponents()
        url.scheme = "https"
        url.host = "weatherkit.apple.com"
        url.path = "/api/v1/weather/it/\(coordinate(location.latitude))/\(coordinate(location.longitude))"
        url.queryItems = [
            URLQueryItem(name: "dataSets", value: "forecastHourly"),
            URLQueryItem(name: "hourlyStart", value: formatter.string(from: Date(timeIntervalSince1970: hour - 24 * 3600))),
            URLQueryItem(name: "hourlyEnd", value: formatter.string(from: Date(timeIntervalSince1970: hour + 13 * 3600))),
            URLQueryItem(name: "timezone", value: timeZone.identifier)
        ]
        var request = URLRequest(url: url.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("Termometri/1.2", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The hours of a response, oldest first, or why there are none.
    public static func hours(from data: Data, statusCode: Int) throws -> [WeatherHour] {
        switch statusCode {
        case 200...299: break
        case 401, 403:
            let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String
            throw reason == "NOT_ENABLED" ? WeatherKitError.notEnabled : WeatherKitError.unauthorized
        default: throw WeatherKitError.httpStatus(statusCode)
        }
        struct Response: Decodable {
            struct Forecast: Decodable { let hours: [Hour] }
            struct Hour: Decodable {
                let forecastStart: String
                let temperature: Double
                let humidity: Double
                let cloudCover: Double?
                let windSpeed: Double?
                let precipitationAmount: Double?
                let uvIndex: Double?
            }
            let forecastHourly: Forecast?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { throw WeatherKitError.unreadable }
        guard let forecast = response.forecastHourly, !forecast.hours.isEmpty else { throw WeatherKitError.noHours }
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try forecast.hours.map { hour in
            guard let start = plain.date(from: hour.forecastStart) ?? fractional.date(from: hour.forecastStart) else {
                throw WeatherKitError.unreadable
            }
            return WeatherHour(start: start, temperature: hour.temperature, humidity: hour.humidity * 100,
                               cloudCover: hour.cloudCover.map { $0 * 100 }, windSpeed: hour.windSpeed,
                               precipitation: hour.precipitationAmount, uvIndex: hour.uvIndex)
        }
        .sorted { $0.start < $1.start }
    }

    /// Once an hour, at the first check after the full hour; after a failure, at the next quarter. A success or
    /// an attempt in the future, after the clock went back, does not hold the requests up.
    public static func isDue(now: Date, lastSuccessAt: Date?, lastAttemptAt: Date?, calendar: Calendar = .current) -> Bool {
        guard let hour = calendar.dateInterval(of: .hour, for: now)?.start else { return true }
        let minutes = calendar.component(.minute, from: now)
        let quarter = hour.addingTimeInterval(TimeInterval(minutes / 15 * 15 * 60))
        if let lastAttemptAt, lastAttemptAt >= quarter, lastAttemptAt <= now { return false }
        if let lastSuccessAt, lastSuccessAt >= hour, lastSuccessAt <= now { return false }
        return true
    }

    /// The time axis of a history chart: the period up to now, plus the forecast hours on a 24-hour chart when
    /// `forecast` is set (see `layers`: Apple Weather on, with hours after now).
    public static func chartDomain(period: HistoryPeriod, end: Date, forecast: Bool) -> ClosedRange<Date> {
        let ahead = period == .day && forecast ? forecastAhead : 0
        return period.startDate(relativeTo: end)...end.addingTimeInterval(ahead)
    }

    /// The hours to read for a chart: the whole axis with the forecast, on an outdoor thermometer's 24 hours; nil elsewhere.
    public static func weatherWindow(period: HistoryPeriod, end: Date, isOutdoor: Bool) -> DateInterval? {
        guard period == .day, isOutdoor else { return nil }
        let domain = chartDomain(period: period, end: end, forecast: true)
        return DateInterval(start: domain.lowerBound, end: domain.upperBound)
    }

    /// The line on an outdoor thermometer's 24 hours with the weather on and hours to draw; the forecast hours only when
    /// some hour comes after now.
    public static func layers(period: HistoryPeriod, end: Date, isOutdoor: Bool, isEnabled: Bool,
                              hours: [WeatherHour]) -> WeatherLayers {
        let line = weatherWindow(period: period, end: end, isOutdoor: isOutdoor) != nil && isEnabled && !hours.isEmpty
        return WeatherLayers(line: line, forecast: line && hasForecast(hours, after: end))
    }

    /// Whether the hours reach past now: only then does a chart grow the forecast hours.
    public static func hasForecast(_ hours: [WeatherHour], after now: Date) -> Bool {
        hours.contains { $0.start > now }
    }

    /// The service's line, broken where an hour is missing, as the readings break where a check is missing.
    public static func line(_ hours: [WeatherHour]) -> [WeatherLinePoint] {
        var points: [WeatherLinePoint] = []
        var segment = 0
        for hour in hours {
            if let previous = points.last, hour.start.timeIntervalSince(previous.hour.start) > 3600 { segment += 1 }
            points.append(WeatherLinePoint(hour: hour, segment: segment))
        }
        return points
    }

    private static func coordinate(_ value: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Asks Apple for the hours; never follows a redirect, so the token goes to weatherkit.apple.com only.
public struct WeatherKitClient: WeatherKitFetching {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        session = StationUploadSession.make(configuration)
    }

    public func hours(token: String, location: WeatherKitLocation, now: Date, timeZone: TimeZone) async throws -> [WeatherHour] {
        let request = WeatherKit.request(location: location, token: token, now: now, timeZone: timeZone)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw WeatherKitError.network
        }
        guard let response = response as? HTTPURLResponse else { throw WeatherKitError.unreadable }
        return try WeatherKit.hours(from: data, statusCode: response.statusCode)
    }
}
