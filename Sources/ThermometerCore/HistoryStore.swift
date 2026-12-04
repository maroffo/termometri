import Foundation
import SQLite3

public enum HistoryPeriod: String, CaseIterable, Identifiable {
    case day, month, year

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .day: return "24 ore"
        case .month: return "30 giorni"
        case .year: return "12 mesi"
        }
    }

    public var summary: String {
        switch self {
        case .day: return "Singole letture"
        case .month: return "Medie orarie"
        case .year: return "Medie giornaliere"
        }
    }

    public func startDate(relativeTo date: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .day: return date.addingTimeInterval(-24 * 60 * 60)
        case .month: return calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: date))!
        case .year: return calendar.date(byAdding: .month, value: -12, to: date)!
        }
    }

    /// Local calendar days entirely inside the period, today included.
    public func calendarDays(relativeTo date: Date, calendar: Calendar = .current) -> Int {
        let start = startDate(relativeTo: date, calendar: calendar)
        var firstDay = calendar.startOfDay(for: start)
        if firstDay < start { firstDay = calendar.date(byAdding: .day, value: 1, to: firstDay)! }
        let days = calendar.dateComponents([.day], from: firstDay, to: calendar.startOfDay(for: date)).day ?? 0
        return days + 1
    }

    fileprivate var grouping: String? {
        switch self {
        case .day: return nil
        case .month: return "CAST(recorded_at / 3600 AS INTEGER)"
        case .year: return "date(recorded_at, 'unixepoch', 'localtime')"
        }
    }

    fileprivate var maximumGap: TimeInterval {
        switch self {
        case .day: return 3 * SamplingPolicy.refreshInterval
        case .month: return 2 * 60 * 60
        case .year: return 2 * 24 * 60 * 60
        }
    }
}

public struct DailyTemperature: Identifiable {
    public var id: Date { day }
    public let day: Date
    public let minimum: Double
    public let maximum: Double
    public let segment: Int
}

extension Array where Element == DailyTemperature {
    /// Days with no neighbour on either side: a band needs two days, so these are drawn on their own.
    public var isolatedDays: [DailyTemperature] {
        let lengths = Dictionary(grouping: self, by: \.segment).mapValues(\.count)
        return filter { lengths[$0.segment] == 1 }
    }
}

public struct TemperatureExtremes {
    public struct Reading {
        public let temperature: Double
        public let timestamp: Date
    }

    public let minimum: Reading
    public let maximum: Reading
}

public struct HistoryPoint: Identifiable {
    public var id: Date { timestamp }
    public let timestamp: Date
    public let temperature: Double
    public let humidity: Double
    public let batteryVoltage: Double
    public let sampleCount: Int
    public let segment: Int
}

public final class HistoryStore {
    public struct StoreError: Error, CustomStringConvertible {
        public let description: String
        public init(description: String) { self.description = description }
    }

    private var database: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL) throws {
        let result = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK else {
            let error = storeError()
            sqlite3_close(database)
            database = nil
            throw error
        }
        do {
            sqlite3_busy_timeout(database, 1_000)
            try execute("PRAGMA journal_mode = WAL")
            try execute("""
                CREATE TABLE IF NOT EXISTS sensor_readings (
                    sensor_id TEXT NOT NULL,
                    recorded_at REAL NOT NULL,
                    temperature REAL NOT NULL,
                    humidity INTEGER NOT NULL,
                    battery_voltage REAL NOT NULL,
                    PRIMARY KEY (sensor_id, recorded_at)
                ) WITHOUT ROWID
                """)
        } catch {
            sqlite3_close(database)
            database = nil
            throw error
        }
    }

    deinit { sqlite3_close(database) }

    public func record(_ reading: SensorReading, for sensorID: UUID) throws {
        let statement = try prepare("""
            INSERT OR IGNORE INTO sensor_readings
                (sensor_id, recorded_at, temperature, humidity, battery_voltage)
            VALUES (?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, sensorID.uuidString, -1, transient))
        try check(sqlite3_bind_double(statement, 2, reading.timestamp.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 3, reading.temperature))
        try check(sqlite3_bind_int(statement, 4, Int32(reading.humidity)))
        try check(sqlite3_bind_double(statement, 5, reading.batteryVoltage))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
    }

    public func dailyTemperatures(for sensorID: UUID, days: Int, now: Date = Date(),
                                  calendar: Calendar = .current) throws -> [DailyTemperature] {
        guard days > 0 else { return [] }
        let statement = try prepare("""
            SELECT MIN(temperature), MAX(temperature)
            FROM sensor_readings
            WHERE sensor_id = ? AND recorded_at >= ? AND recorded_at < ? AND recorded_at <= ?
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, sensorID.uuidString, -1, transient))
        try check(sqlite3_bind_double(statement, 4, now.timeIntervalSince1970))
        let today = calendar.startOfDay(for: now)
        var temperatures: [DailyTemperature] = []
        var segment = 0
        var missedDay = false
        for offset in (0..<days).reversed() {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today),
                  let day = calendar.dateInterval(of: .day, for: date) else { continue }
            try check(sqlite3_reset(statement))
            try check(sqlite3_bind_double(statement, 2, day.start.timeIntervalSince1970))
            try check(sqlite3_bind_double(statement, 3, day.end.timeIntervalSince1970))
            guard sqlite3_step(statement) == SQLITE_ROW else { throw storeError() }
            guard sqlite3_column_type(statement, 0) != SQLITE_NULL else {
                missedDay = true
                continue
            }
            if missedDay, !temperatures.isEmpty { segment += 1 }
            missedDay = false
            temperatures.append(DailyTemperature(day: day.start, minimum: sqlite3_column_double(statement, 0),
                                                 maximum: sqlite3_column_double(statement, 1), segment: segment))
        }
        return temperatures
    }

    /// Coldest and warmest single readings of the period; on ties, the earliest one.
    public func temperatureExtremes(for sensorID: UUID, period: HistoryPeriod, now: Date = Date(),
                                    calendar: Calendar = .current) throws -> TemperatureExtremes? {
        let start = period.startDate(relativeTo: now, calendar: calendar)
        guard let minimum = try extremeReading(for: sensorID, from: start, to: now, coldest: true),
              let maximum = try extremeReading(for: sensorID, from: start, to: now, coldest: false) else { return nil }
        return TemperatureExtremes(minimum: minimum, maximum: maximum)
    }

    public func points(for sensorID: UUID, period: HistoryPeriod, now: Date = Date(),
                       calendar: Calendar = .current) throws -> [HistoryPoint] {
        let grouping = period.grouping.map { " GROUP BY \($0)" } ?? " GROUP BY recorded_at"
        let statement = try prepare("""
            SELECT AVG(recorded_at), AVG(temperature), AVG(humidity), AVG(battery_voltage), COUNT(*)
            FROM sensor_readings
            WHERE sensor_id = ? AND recorded_at >= ? AND recorded_at <= ?
            \(grouping)
            ORDER BY AVG(recorded_at)
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, sensorID.uuidString, -1, transient))
        try check(sqlite3_bind_double(statement, 2, period.startDate(relativeTo: now, calendar: calendar).timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 3, now.timeIntervalSince1970))
        var points: [HistoryPoint] = []
        var segment = 0
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return points }
            guard result == SQLITE_ROW else { throw storeError() }
            let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
            if let previous = points.last, timestamp.timeIntervalSince(previous.timestamp) > period.maximumGap {
                segment += 1
            }
            points.append(HistoryPoint(
                timestamp: timestamp,
                temperature: sqlite3_column_double(statement, 1),
                humidity: sqlite3_column_double(statement, 2),
                batteryVoltage: sqlite3_column_double(statement, 3),
                sampleCount: Int(sqlite3_column_int(statement, 4)),
                segment: segment
            ))
        }
    }

    private func extremeReading(for sensorID: UUID, from start: Date, to end: Date,
                                coldest: Bool) throws -> TemperatureExtremes.Reading? {
        let statement = try prepare("""
            SELECT temperature, recorded_at
            FROM sensor_readings
            WHERE sensor_id = ? AND recorded_at >= ? AND recorded_at <= ?
            ORDER BY temperature \(coldest ? "ASC" : "DESC"), recorded_at ASC
            LIMIT 1
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, sensorID.uuidString, -1, transient))
        try check(sqlite3_bind_double(statement, 2, start.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 3, end.timeIntervalSince1970))
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            return TemperatureExtremes.Reading(temperature: sqlite3_column_double(statement, 0),
                                               timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)))
        default: throw storeError()
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw storeError()
        }
        return statement
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw storeError() }
    }

    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK else { throw storeError() }
    }

    private func storeError() -> StoreError {
        StoreError(description: database.map { String(cString: sqlite3_errmsg($0)) } ?? "Impossibile aprire lo storico.")
    }
}
