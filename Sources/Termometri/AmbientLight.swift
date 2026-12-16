// ABOUTME: Reads the MacBook's ambient light sensor in lux, also with the display asleep, and the lid's state
// ABOUTME: Needs one IOKit function missing from the public headers, looked up by name: without it, no light is read
import Foundation
import IOKit
import IOKit.hidsystem

/// The sensor reports only to a client that asks for reports, and macOS refuses that request from the public simple
/// client: the full client comes from `IOHIDEventSystemClientCreate`, exported by IOKit but not declared in its headers.
/// Everything else is public. The report interval belongs to this client and ends when it is released.
@MainActor
enum AmbientLight {
    private typealias CreateClient = @convention(c) (CFAllocator?) -> Unmanaged<IOHIDEventSystemClient>?

    /// Apple's vendor page and the sensor's usage, as the registry lists it (product "als").
    private static let usagePage: UInt32 = 0xff00
    private static let usage: UInt32 = 4
    /// How often the sensor reports while the client waits, in microseconds.
    private static let reportInterval = 1_000_000
    private static let patience: TimeInterval = 3

    private static let createClient: CreateClient? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let symbol = dlsym(handle, "IOHIDEventSystemClientCreate") else { return nil }
        return unsafeBitCast(symbol, to: CreateClient.self)
    }()

    static func read() async -> RoomLog.SensorAnswer {
        if isLidClosed() { return .lidClosed }
        guard let createClient, let client = createClient(kCFAllocatorDefault)?.takeRetainedValue(),
              let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient],
              let sensor = services.first(where: { IOHIDServiceClientConformsTo($0, usagePage, usage) != 0 }),
              IOHIDServiceClientSetProperty(sensor, "ReportInterval" as CFString, reportInterval as CFNumber) else {
            return .unavailable
        }
        // Until the first report the sensor answers -1.
        var answer = RoomLog.SensorAnswer.unavailable
        let deadline = Date().addingTimeInterval(patience)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let lux = (IOHIDServiceClientCopyProperty(sensor, "CurrentLux" as CFString) as? NSNumber)?.doubleValue,
               lux >= 0, lux.isFinite {
                answer = .lux(lux)
                break
            }
        }
        // The reports last as long as the client: it must outlive the wait.
        withExtendedLifetime(client) {}
        return answer
    }

    /// A closed lid covers the sensor: it would read the dark of a sunny day.
    private static func isLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let state = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (state as? Bool) ?? false
    }
}
