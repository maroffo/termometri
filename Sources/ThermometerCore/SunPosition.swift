// ABOUTME: The sun's height above the horizon for a date and a place, from the NOAA solar calculator formulas
// ABOUTME: Tells whether the sun is up, sunrise to sunset as almanacs define them, to read the room's light by day
import Foundation

public enum SunPosition {
    /// Almanacs put sunrise and sunset when the sun's centre is this far below the horizon: refraction plus half the disc.
    public static let horizon = -0.833

    /// Degrees above the horizon, geometric (without refraction); negative below it. Accurate to a few hundredths of a
    /// degree for dates in this century.
    public static func elevation(at date: Date, latitude: Double, longitude: Double) -> Double {
        let seconds = date.timeIntervalSince1970
        let julianCentury = (seconds / 86_400 + 2_440_587.5 - 2_451_545) / 36_525
        let t = julianCentury
        let meanLongitude = (280.46646 + t * (36_000.76983 + t * 0.0003032)).truncatingRemainder(dividingBy: 360)
        let meanAnomaly = 357.52911 + t * (35_999.05029 - 0.0001537 * t)
        let eccentricity = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
        let centre = sin(radians(meanAnomaly)) * (1.914602 - t * (0.004817 + 0.000014 * t))
            + sin(radians(2 * meanAnomaly)) * (0.019993 - 0.000101 * t)
            + sin(radians(3 * meanAnomaly)) * 0.000289
        let nutation = radians(125.04 - 1_934.136 * t)
        let apparentLongitude = meanLongitude + centre - 0.00569 - 0.00478 * sin(nutation)
        let meanObliquity = 23 + (26 + (21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))) / 60) / 60
        let obliquity = meanObliquity + 0.00256 * cos(nutation)
        let declination = asin(sin(radians(obliquity)) * sin(radians(apparentLongitude)))
        let y = pow(tan(radians(obliquity / 2)), 2)
        let equationOfTime = 4 * degrees(
            y * sin(2 * radians(meanLongitude))
                - 2 * eccentricity * sin(radians(meanAnomaly))
                + 4 * eccentricity * y * sin(radians(meanAnomaly)) * cos(2 * radians(meanLongitude))
                - 0.5 * y * y * sin(4 * radians(meanLongitude))
                - 1.25 * eccentricity * eccentricity * sin(2 * radians(meanAnomaly))
        )
        let minutesOfDay = seconds.truncatingRemainder(dividingBy: 86_400) / 60
        var solarTime = (minutesOfDay + equationOfTime + 4 * longitude).truncatingRemainder(dividingBy: 1_440)
        if solarTime < 0 { solarTime += 1_440 }
        // Minutes from 0 to 1440, so the hour angle runs from -180° at solar midnight through 0° at solar noon.
        let hourAngle = solarTime / 4 - 180
        let cosZenith = sin(radians(latitude)) * sin(declination)
            + cos(radians(latitude)) * cos(declination) * cos(radians(hourAngle))
        return 90 - degrees(acos(min(1, max(-1, cosZenith))))
    }

    /// From sunrise to sunset.
    public static func isUp(at date: Date, latitude: Double, longitude: Double) -> Bool {
        elevation(at: date, latitude: latitude, longitude: longitude) > horizon
    }

    private static func radians(_ degrees: Double) -> Double { degrees * .pi / 180 }
    private static func degrees(_ radians: Double) -> Double { radians * 180 / .pi }
}
