import Foundation

public struct ReadQueue {
    public private(set) var current: UUID?
    private var pending: [UUID] = []
    private var scheduled = Set<UUID>()

    public init() {}

    public mutating func enqueue(_ id: UUID) {
        guard scheduled.insert(id).inserted else { return }
        pending.append(id)
    }

    public mutating func next() -> UUID? {
        guard current == nil, !pending.isEmpty else { return nil }
        current = pending.removeFirst()
        return current
    }

    // Ignore late callbacks belonging to a previous connection.
    @discardableResult
    public mutating func complete(_ id: UUID) -> Bool {
        guard current == id else { return false }
        current = nil
        return true
    }
}
