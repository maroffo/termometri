// ABOUTME: Presence from the Bluetooth signal of the user's chosen iPhone or Apple Watch, for the heater rule
// ABOUTME: Averages each device's signal over the last minute: present once near, absent only after a delay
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
    /// Readings needed in the window before a device can count as near: one strong packet is not presence.
    public static let minimumSamples = 5
    public static let thresholdRange = -100 ... -30
    public static let delayRange: ClosedRange<TimeInterval> = 60 ... 3600

    public var devices: [PresenceDevice]
    /// Average signal, in dBm, at or above which a device counts as near. Kept inside `thresholdRange`.
    public var threshold: Int {
        didSet { threshold = Self.clamped(threshold) }
    }
    /// Seconds without any chosen device near before the user counts as gone. Kept inside `delayRange`.
    public var absenceDelay: TimeInterval {
        didSet { absenceDelay = Self.clamped(absenceDelay) }
    }

    public init(devices: [PresenceDevice] = [], threshold: Int = -62, absenceDelay: TimeInterval = 600) {
        self.devices = devices
        self.threshold = Self.clamped(threshold)
        self.absenceDelay = Self.clamped(absenceDelay)
    }

    /// Saved settings are a heating input: out-of-range values are brought back inside the limits.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PresenceConfiguration()
        self.init(devices: try container.decodeIfPresent([PresenceDevice].self, forKey: .devices) ?? defaults.devices,
                  threshold: try container.decodeIfPresent(Int.self, forKey: .threshold) ?? defaults.threshold,
                  absenceDelay: try container.decodeIfPresent(TimeInterval.self, forKey: .absenceDelay) ?? defaults.absenceDelay)
    }

    private enum CodingKeys: String, CodingKey {
        case devices, threshold, absenceDelay
    }

    private static func clamped(_ threshold: Int) -> Int {
        min(max(threshold, thresholdRange.lowerBound), thresholdRange.upperBound)
    }

    private static func clamped(_ delay: TimeInterval) -> TimeInterval {
        min(max(delay.isFinite ? delay : delayRange.upperBound, delayRange.lowerBound), delayRange.upperBound)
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
    /// The last moment a chosen device was near: where a stay ends, since the absence comes only after the delay.
    public private(set) var lastNear: Date?
    public private(set) var state = PresenceState(isPresent: false, since: nil)

    public init() {}

    /// Core Bluetooth reports 127 when it has no reading; such sightings carry no signal. Readings arrive in time
    /// order, so only the expired ones at the front are dropped.
    public mutating func record(_ device: UUID, rssi: Int, at date: Date) {
        guard rssi < 0 else { return }
        var kept = samples[device] ?? []
        let expired = kept.prefix { date.timeIntervalSince($0.at) > PresenceConfiguration.window }.count
        kept.removeFirst(expired)
        kept.append(Sample(at: date, rssi: rssi))
        samples[device] = kept
    }

    /// Average signal over the last minute, rounded to whole dBm; nil without readings in that minute.
    public func averageSignal(of device: UUID, now: Date) -> Int? {
        recentSignal(of: device, now: now)?.average
    }

    private func recentSignal(of device: UUID, now: Date) -> (average: Int, count: Int)? {
        let recent = (samples[device] ?? []).filter { now.timeIntervalSince($0.at) <= PresenceConfiguration.window }
        guard !recent.isEmpty else { return nil }
        let total = recent.reduce(0) { $0 + $1.rssi }
        return (Int((Double(total) / Double(recent.count)).rounded()), recent.count)
    }

    @discardableResult
    public mutating func update(_ configuration: PresenceConfiguration, now: Date) -> PresenceState {
        guard !configuration.devices.isEmpty else {
            lastNear = nil
            state = PresenceState(isPresent: false, since: nil)
            return state
        }
        let near = configuration.devices.contains { device in
            guard let signal = recentSignal(of: device.id, now: now) else { return false }
            return signal.count >= PresenceConfiguration.minimumSamples && signal.average >= configuration.threshold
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
