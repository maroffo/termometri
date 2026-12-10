// ABOUTME: Preferences kept in memory for the test executables that build app objects (sharing, DIRIGERA, presence, heater)
// ABOUTME: Nothing reaches cfprefsd or ~/Library/Preferences, so concurrent runs never meet and no file stays behind
import Foundation

/// Covers the calls the app objects under test make: data, set and removeObject.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var writeCount = 0
    init() { super.init(suiteName: nil)! }
    /// Every set and removeObject so far, for tests that check a call saved nothing.
    var writes: Int { lock.withLock { writeCount } }
    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value; writeCount += 1 } }
    override func removeObject(forKey key: String) { lock.withLock { values[key] = nil; writeCount += 1 } }
}
