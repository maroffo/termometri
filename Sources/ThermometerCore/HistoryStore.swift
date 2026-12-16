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

/// One switch-on of the heater, from the moment the outlet was seen on to the moment it was seen off.
public struct HeaterSessionRecord: Equatable, Sendable {
    public enum Origin: String, Sendable {
        case automatic, manual
    }

    /// What was measured at one end of the session. Any of it may be missing: an outlet without a meter,
    /// no recent reading.
    public struct Conditions: Equatable, Sendable {
        /// The outlet meter's counter, in kWh.
        public let energy: Double?
        /// The rule's thermometer, in °C.
        public let indoor: Double?
        /// The outdoor thermometer, in °C.
        public let outdoor: Double?

        public init(energy: Double?, indoor: Double?, outdoor: Double?) {
            self.energy = energy
            self.indoor = indoor
            self.outdoor = outdoor
        }
    }

    public let outletID: String
    public let sensorID: UUID
    public let origin: Origin
    public let startedAt: Date
    public let start: Conditions
    /// Nil while the session is open.
    public let endedAt: Date?
    /// Nil while open, or for a reason this version does not know.
    public let endReason: HeaterOffReason?
    public let end: Conditions?

    /// In watts, from the meter's counter at both ends.
    public var averagePower: Double? {
        guard let endedAt, let first = start.energy, let last = end?.energy, last >= first else { return nil }
        let seconds = endedAt.timeIntervalSince(startedAt)
        return seconds > 0 ? (last - first) * 3_600_000 / seconds : nil
    }
}

/// A stay near the Mac: from when the presence check found the user near, or the end of a gap the stay was carried
/// across, to the last sighting.
public struct PresenceInterval: Equatable, Sendable {
    public let start: Date
    /// The last moment the device was seen near; it is the end once the stay is over.
    public let lastSeen: Date
    /// Nil while the user is still near.
    public let end: Date?

    public init(start: Date, lastSeen: Date, end: Date?) {
        self.start = start
        self.lastSeen = lastSeen
        self.end = end
    }
}

/// The light measured by the Mac's ambient light sensor, in lux.
public struct LightReading: Equatable, Sendable {
    public let timestamp: Date
    public let lux: Double

    public init(timestamp: Date, lux: Double) {
        self.timestamp = timestamp
        self.lux = lux
    }

    /// Readings in time order, split where at least one quarter hour is missing (a night, the lid closed, a failed read),
    /// so a chart never draws light that was not measured. Reads drift by up to a minute inside their quarter.
    public static func runs(_ readings: [LightReading], gap: TimeInterval = 20 * 60) -> [[LightReading]] {
        var runs: [[LightReading]] = []
        for reading in readings {
            if let last = runs.last?.last, reading.timestamp.timeIntervalSince(last.timestamp) <= gap {
                runs[runs.count - 1].append(reading)
            } else {
                runs.append([reading])
            }
        }
        return runs
    }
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
            try execute("""
                CREATE TABLE IF NOT EXISTS heater_sessions (
                    outlet_id TEXT NOT NULL,
                    started_at REAL NOT NULL,
                    sensor_id TEXT NOT NULL,
                    origin TEXT NOT NULL,
                    start_energy REAL,
                    start_indoor REAL,
                    start_outdoor REAL,
                    ended_at REAL,
                    end_reason TEXT,
                    end_energy REAL,
                    end_indoor REAL,
                    end_outdoor REAL,
                    PRIMARY KEY (outlet_id, started_at)
                ) WITHOUT ROWID
                """)
            // One row per hour of Apple Weather, the latest answer for it. A row whose fetched_at comes before the end
            // of its hour (hour + 3600) was at least partly a forecast; one written later is a value after the fact.
            try execute("""
                CREATE TABLE IF NOT EXISTS weather_hours (
                    hour REAL NOT NULL PRIMARY KEY,
                    latitude REAL NOT NULL,
                    longitude REAL NOT NULL,
                    temperature REAL NOT NULL,
                    humidity REAL NOT NULL,
                    cloud_cover REAL,
                    wind_speed REAL,
                    precipitation REAL,
                    fetched_at REAL NOT NULL,
                    uv_index REAL
                ) WITHOUT ROWID
                """)
            // Tables made before the UV index get the column; their hours keep it empty. Only a table without it takes the
            // write lock, and looks again under it: a second process adding it at the same moment is waited for, not repeated.
            if try !columns(of: "weather_hours").contains("uv_index") {
                try execute("BEGIN IMMEDIATE")
                do {
                    if try !columns(of: "weather_hours").contains("uv_index") {
                        try execute("ALTER TABLE weather_hours ADD COLUMN uv_index REAL")
                    }
                    try execute("COMMIT")
                } catch {
                    try? execute("ROLLBACK")
                    throw error
                }
            }
            // One row per stay near the Mac. last_seen moves every minute while the user is near, so a stay that a crash
            // or a power cut leaves open can still end close to the truth.
            try execute("""
                CREATE TABLE IF NOT EXISTS presence_intervals (
                    started_at REAL NOT NULL PRIMARY KEY,
                    last_seen REAL NOT NULL,
                    ended_at REAL
                ) WITHOUT ROWID
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS light_readings (
                    recorded_at REAL NOT NULL PRIMARY KEY,
                    lux REAL NOT NULL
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

    /// Opening a session that is already there, as when the app resumes it after a restart, changes nothing.
    public func openHeaterSession(outletID: String, sensorID: UUID, origin: HeaterSessionRecord.Origin, at date: Date,
                                  conditions: HeaterSessionRecord.Conditions) throws {
        let statement = try prepare("""
            INSERT OR IGNORE INTO heater_sessions
                (outlet_id, started_at, sensor_id, origin, start_energy, start_indoor, start_outdoor)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, outletID, -1, transient))
        try check(sqlite3_bind_double(statement, 2, date.timeIntervalSince1970))
        try check(sqlite3_bind_text(statement, 3, sensorID.uuidString, -1, transient))
        try check(sqlite3_bind_text(statement, 4, origin.rawValue, -1, transient))
        try bind(conditions, to: statement, from: 5)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
    }

    /// Only an open session is closed: a later close of the same session keeps the first end.
    public func closeHeaterSession(outletID: String, startedAt: Date, at date: Date, reason: HeaterOffReason,
                                   conditions: HeaterSessionRecord.Conditions) throws {
        let statement = try prepare("""
            UPDATE heater_sessions
            SET ended_at = ?, end_reason = ?, end_energy = ?, end_indoor = ?, end_outdoor = ?
            WHERE outlet_id = ? AND started_at = ? AND ended_at IS NULL
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, date.timeIntervalSince1970))
        try check(sqlite3_bind_text(statement, 2, reason.rawValue, -1, transient))
        try bind(conditions, to: statement, from: 3)
        try check(sqlite3_bind_text(statement, 6, outletID, -1, transient))
        try check(sqlite3_bind_double(statement, 7, startedAt.timeIntervalSince1970))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
    }

    /// A later reading of the meter for a closed session with a start counter. It becomes the end counter only if it is
    /// not below the start and above the end recorded so far: a counter that went back changes nothing. Returns whether
    /// the end counter changed.
    public func settleHeaterSessionEnergy(outletID: String, startedAt: Date, energy: Double) throws -> Bool {
        let statement = try prepare("""
            UPDATE heater_sessions
            SET end_energy = ?1
            WHERE outlet_id = ?2 AND started_at = ?3 AND ended_at IS NOT NULL AND start_energy IS NOT NULL
              AND ?1 >= start_energy AND (end_energy IS NULL OR ?1 > end_energy)
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, energy))
        try check(sqlite3_bind_text(statement, 2, outletID, -1, transient))
        try check(sqlite3_bind_double(statement, 3, startedAt.timeIntervalSince1970))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
        return sqlite3_changes(database) > 0
    }

    /// Sessions started at `date` or later, oldest first.
    public func heaterSessions(since date: Date) throws -> [HeaterSessionRecord] {
        let statement = try prepare("""
            SELECT outlet_id, started_at, sensor_id, origin, start_energy, start_indoor, start_outdoor,
                   ended_at, end_reason, end_energy, end_indoor, end_outdoor
            FROM heater_sessions
            WHERE started_at >= ?
            ORDER BY started_at, outlet_id
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, date.timeIntervalSince1970))
        return try sessions(from: statement)
    }

    /// The sessions led by one thermometer that touch the interval: begun before its end, and still open or ended after
    /// its start; oldest first.
    public func heaterSessions(for sensorID: UUID, overlapping interval: DateInterval) throws -> [HeaterSessionRecord] {
        let statement = try prepare("""
            SELECT outlet_id, started_at, sensor_id, origin, start_energy, start_indoor, start_outdoor,
                   ended_at, end_reason, end_energy, end_indoor, end_outdoor
            FROM heater_sessions
            WHERE sensor_id = ? AND started_at < ? AND (ended_at IS NULL OR ended_at > ?)
            ORDER BY started_at, outlet_id
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, sensorID.uuidString, -1, transient))
        try check(sqlite3_bind_double(statement, 2, interval.end.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 3, interval.start.timeIntervalSince1970))
        return try sessions(from: statement)
    }

    private func sessions(from statement: OpaquePointer) throws -> [HeaterSessionRecord] {
        var sessions: [HeaterSessionRecord] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return sessions }
            guard result == SQLITE_ROW else { throw storeError() }
            let endedAt = optionalDouble(statement, 7).map(Date.init(timeIntervalSince1970:))
            sessions.append(HeaterSessionRecord(
                outletID: text(statement, 0) ?? "",
                sensorID: text(statement, 2).flatMap(UUID.init(uuidString:)) ?? UUID(),
                origin: text(statement, 3).flatMap(HeaterSessionRecord.Origin.init(rawValue:)) ?? .manual,
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                start: conditions(statement, from: 4),
                endedAt: endedAt,
                endReason: text(statement, 8).flatMap(HeaterOffReason.init(rawValue:)),
                end: endedAt == nil ? nil : conditions(statement, from: 9)
            ))
        }
    }

    /// Opening a stay that is already there changes nothing, open or closed. Returns whether this call wrote it.
    @discardableResult
    public func openPresence(at date: Date) throws -> Bool {
        let statement = try prepare("INSERT OR IGNORE INTO presence_intervals (started_at, last_seen) VALUES (?1, ?1)")
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, date.timeIntervalSince1970))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
        return sqlite3_changes(database) > 0
    }

    /// Moves the last sighting of an open stay forward; never back, and never on a closed stay. Returns whether it did.
    @discardableResult
    public func touchPresence(startedAt: Date, lastSeen: Date) throws -> Bool {
        let statement = try prepare("""
            UPDATE presence_intervals SET last_seen = ?1
            WHERE started_at = ?2 AND ended_at IS NULL AND ?1 > last_seen
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, lastSeen.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 2, startedAt.timeIntervalSince1970))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
        return sqlite3_changes(database) > 0
    }

    /// Only an open stay is closed: a later close keeps the first end. Returns whether it closed one.
    @discardableResult
    public func closePresence(startedAt: Date, at date: Date) throws -> Bool {
        let statement = try prepare("""
            UPDATE presence_intervals SET ended_at = ?1, last_seen = MAX(last_seen, ?1)
            WHERE started_at = ?2 AND ended_at IS NULL
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, date.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 2, startedAt.timeIntervalSince1970))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
        return sqlite3_changes(database) > 0
    }

    /// Ends every stay still open at its last sighting, for the app starting after a crash. Returns how many.
    @discardableResult
    public func closeOpenPresence() throws -> Int {
        try execute("UPDATE presence_intervals SET ended_at = last_seen WHERE ended_at IS NULL")
        return Int(sqlite3_changes(database))
    }

    /// The stays that touch the interval: begun before its end, and still open or ended after its start; oldest first.
    public func presenceIntervals(overlapping interval: DateInterval) throws -> [PresenceInterval] {
        let statement = try prepare("""
            SELECT started_at, last_seen, ended_at FROM presence_intervals
            WHERE started_at < ? AND (ended_at IS NULL OR ended_at > ?)
            ORDER BY started_at
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, interval.end.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 2, interval.start.timeIntervalSince1970))
        var intervals: [PresenceInterval] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return intervals }
            guard result == SQLITE_ROW else { throw storeError() }
            intervals.append(PresenceInterval(start: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                                              lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                                              end: optionalDouble(statement, 2).map(Date.init(timeIntervalSince1970:))))
        }
    }

    /// A second reading at the same moment replaces the first.
    public func recordLight(_ lux: Double, at date: Date) throws {
        let statement = try prepare("INSERT OR REPLACE INTO light_readings (recorded_at, lux) VALUES (?, ?)")
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, date.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 2, lux))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
    }

    /// The light readings inside the interval, its ends included, oldest first.
    public func lightReadings(in interval: DateInterval) throws -> [LightReading] {
        let statement = try prepare("""
            SELECT recorded_at, lux FROM light_readings WHERE recorded_at >= ? AND recorded_at <= ? ORDER BY recorded_at
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, interval.start.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 2, interval.end.timeIntervalSince1970))
        var readings: [LightReading] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return readings }
            guard result == SQLITE_ROW else { throw storeError() }
            readings.append(LightReading(timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                                         lux: sqlite3_column_double(statement, 1)))
        }
    }

    /// Each hour received replaces what was stored for it, all of them or none.
    public func saveWeatherHours(_ hours: [WeatherHour], location: WeatherKitLocation, fetchedAt: Date) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            let statement = try prepare("""
                INSERT OR REPLACE INTO weather_hours
                    (hour, latitude, longitude, temperature, humidity, cloud_cover, wind_speed, precipitation, fetched_at,
                     uv_index)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            defer { sqlite3_finalize(statement) }
            for hour in hours {
                try check(sqlite3_reset(statement))
                try check(sqlite3_bind_double(statement, 1, hour.start.timeIntervalSince1970))
                try check(sqlite3_bind_double(statement, 2, location.latitude))
                try check(sqlite3_bind_double(statement, 3, location.longitude))
                try check(sqlite3_bind_double(statement, 4, hour.temperature))
                try check(sqlite3_bind_double(statement, 5, hour.humidity))
                try bind([hour.cloudCover, hour.windSpeed, hour.precipitation], to: statement, from: 6)
                try check(sqlite3_bind_double(statement, 9, fetchedAt.timeIntervalSince1970))
                try bind([hour.uvIndex], to: statement, from: 10)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// The hours of Apple Weather that start inside the interval, its ends included, oldest first.
    public func weatherHours(startingIn interval: DateInterval) throws -> [WeatherHour] {
        let statement = try prepare("""
            SELECT hour, temperature, humidity, cloud_cover, wind_speed, precipitation, uv_index
            FROM weather_hours
            WHERE hour >= ? AND hour <= ?
            ORDER BY hour
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_double(statement, 1, interval.start.timeIntervalSince1970))
        try check(sqlite3_bind_double(statement, 2, interval.end.timeIntervalSince1970))
        var hours: [WeatherHour] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return hours }
            guard result == SQLITE_ROW else { throw storeError() }
            hours.append(WeatherHour(start: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                                     temperature: sqlite3_column_double(statement, 1),
                                     humidity: sqlite3_column_double(statement, 2),
                                     cloudCover: optionalDouble(statement, 3), windSpeed: optionalDouble(statement, 4),
                                     precipitation: optionalDouble(statement, 5), uvIndex: optionalDouble(statement, 6)))
        }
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

    private func bind(_ conditions: HeaterSessionRecord.Conditions, to statement: OpaquePointer, from index: Int32) throws {
        try bind([conditions.energy, conditions.indoor, conditions.outdoor], to: statement, from: index)
    }

    /// Binds the values to consecutive parameters, a missing one as NULL.
    private func bind(_ values: [Double?], to statement: OpaquePointer, from index: Int32) throws {
        for (offset, value) in values.enumerated() {
            let position = index + Int32(offset)
            if let value {
                try check(sqlite3_bind_double(statement, position, value))
            } else {
                try check(sqlite3_bind_null(statement, position))
            }
        }
    }

    private func conditions(_ statement: OpaquePointer, from index: Int32) -> HeaterSessionRecord.Conditions {
        HeaterSessionRecord.Conditions(energy: optionalDouble(statement, index), indoor: optionalDouble(statement, index + 1),
                                       outdoor: optionalDouble(statement, index + 2))
    }

    private func optionalDouble(_ statement: OpaquePointer, _ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    private func columns(of table: String) throws -> Set<String> {
        let statement = try prepare("SELECT name FROM pragma_table_info(?)")
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, table, -1, transient))
        var names = Set<String>()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return names }
            guard result == SQLITE_ROW else { throw storeError() }
            if let name = text(statement, 0) { names.insert(name) }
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
