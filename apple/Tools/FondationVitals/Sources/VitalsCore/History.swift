public struct History<T: Sendable>: Sendable {
    public let capacity: Int
    private var storage: [T]
    private var head = 0

    public init(capacity: Int = 3600) {
        self.capacity = max(1, capacity)
        storage = []
        storage.reserveCapacity(self.capacity)
    }

    public mutating func append(_ v: T) {
        if storage.count < capacity {
            storage.append(v)
        } else {
            storage[head] = v
            head = (head + 1) % capacity
        }
    }

    public var count: Int { storage.count }

    /// Oldest first.
    public var values: [T] {
        head == 0 ? storage : Array(storage[head...] + storage[..<head])
    }

    /// Last `n` values, oldest first, read in place (no copy of the whole buffer once it wraps).
    public func suffix(_ n: Int) -> [T] {
        let k = min(max(0, n), storage.count)
        guard k > 0 else { return [] }
        let start = (head + storage.count - k) % storage.count
        if start + k <= storage.count { return Array(storage[start..<(start + k)]) }
        return Array(storage[start...]) + Array(storage[..<(start + k - storage.count)])
    }

    public var last: T? {
        storage.isEmpty ? nil : storage[(head + storage.count - 1) % storage.count]
    }
}
