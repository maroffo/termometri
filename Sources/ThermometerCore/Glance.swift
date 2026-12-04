// ABOUTME: Rules behind the menu bar panel: thermal colours, position on today's range, menu bar reading
// ABOUTME: Battery replacement alarm: a silent sensor whose last voltage was below the reliable-connection level

import Foundation

/// Colours tied to real temperatures, so a cold range looks cold wherever it is drawn.
public enum ThermalScale {
    private static let stops: [(temperature: Double, rgb: UInt32)] = [
        (0, 0x4A7FD6), (10, 0x3FA7B5), (15, 0x62B36F), (20, 0xE3C04A), (25, 0xE8833A), (32, 0xCF3F33)
    ]

    public static func rgb(at temperature: Double) -> (red: Double, green: Double, blue: Double) {
        guard let upper = stops.firstIndex(where: { $0.temperature >= temperature }) else { return components(stops[stops.count - 1].rgb) }
        guard upper > 0 else { return components(stops[0].rgb) }
        let low = stops[upper - 1], high = stops[upper]
        let fraction = (temperature - low.temperature) / (high.temperature - low.temperature)
        let from = components(low.rgb), to = components(high.rgb)
        return (from.red + (to.red - from.red) * fraction,
                from.green + (to.green - from.green) * fraction,
                from.blue + (to.blue - from.blue) * fraction)
    }

    private static func components(_ rgb: UInt32) -> (red: Double, green: Double, blue: Double) {
        (Double((rgb >> 16) & 0xFF) / 255, Double((rgb >> 8) & 0xFF) / 255, Double(rgb & 0xFF) / 255)
    }
}

public enum TodayRange {
    /// Where a temperature sits between today's minimum and maximum, from 0 to 1.
    public static func position(of temperature: Double, minimum: Double, maximum: Double) -> Double {
        guard maximum > minimum else { return 0.5 }
        return min(max((temperature - minimum) / (maximum - minimum), 0), 1)
    }
}

public enum BatteryPolicy {
    /// pvvx firmware maps a CR2032 from 2200 mV (0%) to 3000 mV (100%) and states that the LYWSD03MMC
    /// needs more than 40% for a reliable connection: 2200 + 0.4 × 800 = 2520 mV.
    public static let replacementVoltage = 2.52
}

extension SensorSnapshot {
    /// A sensor that stopped answering right after reporting a low voltage most likely has a flat battery.
    /// Silence alone is not enough (Bluetooth, distance), and neither is voltage alone (cold lowers it).
    public func needsBatteryReplacement(lastCheckFailed: Bool, at date: Date = Date()) -> Bool {
        guard lastCheckFailed, let measurement, measurement.isStale(at: date) else { return false }
        return measurement.batteryVoltage < BatteryPolicy.replacementVoltage
    }
}

extension Array where Element == SensorSnapshot {
    /// The sensor the panel features: the first outdoor one.
    public var featuredOutdoor: SensorSnapshot? { first { $0.placement == .outdoor } }

    /// The reading shown next to the menu bar icon: the featured sensor's, while it is up to date.
    public func menuBarReading(at date: Date = Date()) -> SensorReading? {
        guard let measurement = featuredOutdoor?.measurement, !measurement.isStale(at: date) else { return nil }
        return measurement
    }
}
