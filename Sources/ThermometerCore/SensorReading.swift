import Foundation

public struct SensorReading: Codable, Equatable {
    public let temperature: Double
    public let humidity: Int
    public let batteryVoltage: Double
    public let timestamp: Date

    public enum DecodingError: Error {
        case invalidPayload
    }

    // LYWSD03MMC: signed little-endian centidegrees, humidity, millivolts.
    public static func decode(_ data: Data, at timestamp: Date = Date()) throws -> SensorReading {
        let bytes = [UInt8](data)
        guard bytes.count == 5, bytes[2] <= 100 else {
            throw DecodingError.invalidPayload
        }
        let temperature = Int16(bitPattern: UInt16(bytes[0]) | (UInt16(bytes[1]) << 8))
        let voltage = UInt16(bytes[3]) | (UInt16(bytes[4]) << 8)
        return SensorReading(
            temperature: Double(temperature) / 100,
            humidity: Int(bytes[2]),
            batteryVoltage: Double(voltage) / 1000,
            timestamp: timestamp
        )
    }

    public func isStale(at date: Date = Date()) -> Bool {
        date.timeIntervalSince(timestamp) >= SamplingPolicy.staleInterval
    }
}

public enum SensorPlacement: String, Codable, CaseIterable {
    case indoor, outdoor
    public var title: String { self == .indoor ? "Interno" : "Esterno" }
}

public struct SensorSnapshot: Codable, Identifiable {
    public let id: UUID
    public var name: String
    public var customName: String?
    public var placement: SensorPlacement?
    public var measurement: SensorReading?

    public init(id: UUID, name: String, measurement: SensorReading? = nil) {
        self.id = id
        self.name = name
        self.measurement = measurement
    }

    public var shortID: String { String(id.uuidString.prefix(8)) }
    public var displayName: String { customName ?? name }

    public mutating func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        customName = trimmed.isEmpty ? nil : trimmed
    }
}
