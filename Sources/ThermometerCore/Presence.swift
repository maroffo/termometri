// ABOUTME: Presence from the Bluetooth signal of the user's chosen iPhone or Apple Watch, for the heater rule
// ABOUTME: Averages each device's signal over the last minute: present at once when near, absent only after a delay
import Foundation

public struct PresenceDevice: Codable, Equatable, Hashable, Sendable {
    /// Core Bluetooth's identifier for the device on this Mac.
    public let id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

public struct PresenceConfiguration: Codable, Equatable, Sendable {
    /// The signal is averaged over this many seconds.
    public static let window: TimeInterval = 60

    public var devices: [PresenceDevice]
    /// Average signal, in dBm, at or above which a device counts as near.
    public var threshold: Int
    /// Seconds without any chosen device near before the user counts as gone.
    public var absenceDelay: TimeInterval

    public init(devices: [PresenceDevice] = [], threshold: Int = -62, absenceDelay: TimeInterval = 600) {
        self.devices = devices
        self.threshold = threshold
        self.absenceDelay = absenceDelay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PresenceConfiguration()
        devices = try container.decodeIfPresent([PresenceDevice].self, forKey: .devices) ?? defaults.devices
        threshold = try container.decodeIfPresent(Int.self, forKey: .threshold) ?? defaults.threshold
        absenceDelay = try container.decodeIfPresent(TimeInterval.self, forKey: .absenceDelay) ?? defaults.absenceDelay
    }
}

public struct PresenceState: Equatable, Sendable {
    public var isPresent: Bool
    /// When the current state began; nil until the user has been present once.
    public var since: Date?

    public init(isPresent: Bool, since: Date?) {
        self.isPresent = isPresent
        self.since = since
    }
}

/// Keeps the last minute of signal readings per device and derives presence from the chosen ones.
public struct PresenceTracker: Sendable {
    private struct Sample: Sendable {
        let at: Date
        let rssi: Int
    }

    private var samples: [UUID: [Sample]] = [:]
    private var lastNear: Date?
    public private(set) var state = PresenceState(isPresent: false, since: nil)

    public init() {}

    /// Core Bluetooth reports 127 when it has no reading; such sightings carry no signal.
    public mutating func record(_ device: UUID, rssi: Int, at date: Date) {
        guard rssi < 0 else { return }
        var kept = (samples[device] ?? []).filter { date.timeIntervalSince($0.at) <= PresenceConfiguration.window }
        kept.append(Sample(at: date, rssi: rssi))
        samples[device] = kept
    }

    /// Average signal over the last minute, rounded to whole dBm; nil without readings in that minute.
    public func averageSignal(of device: UUID, now: Date) -> Int? {
        let recent = (samples[device] ?? []).filter { now.timeIntervalSince($0.at) <= PresenceConfiguration.window }
        guard !recent.isEmpty else { return nil }
        let total = recent.reduce(0) { $0 + $1.rssi }
        return Int((Double(total) / Double(recent.count)).rounded())
    }

    @discardableResult
    public mutating func update(_ configuration: PresenceConfiguration, now: Date) -> PresenceState {
        guard !configuration.devices.isEmpty else {
            lastNear = nil
            state = PresenceState(isPresent: false, since: nil)
            return state
        }
        let near = configuration.devices.contains { device in
            averageSignal(of: device.id, now: now).map { $0 >= configuration.threshold } ?? false
        }
        if near {
            lastNear = now
            if !state.isPresent { state = PresenceState(isPresent: true, since: now) }
        } else if state.isPresent, let lastNear, now.timeIntervalSince(lastNear) >= configuration.absenceDelay {
            state = PresenceState(isPresent: false, since: lastNear.addingTimeInterval(configuration.absenceDelay))
        }
        for device in samples.keys where averageSignal(of: device, now: now) == nil {
            samples[device] = nil
        }
        return state
    }
}
