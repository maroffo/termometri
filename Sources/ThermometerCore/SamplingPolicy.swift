import Foundation

public enum SamplingPolicy {
    public static let refreshInterval: TimeInterval = 15 * 60
    public static let staleInterval: TimeInterval = 2 * refreshInterval
}
