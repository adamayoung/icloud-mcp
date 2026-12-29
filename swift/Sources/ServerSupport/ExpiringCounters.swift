import Foundation

/// Counters that start again when their window ends, bounded in number.
struct ExpiringCounters<Key: Hashable> {
    struct Counter {
        var count: Int
        let resetAt: Date
    }

    private let maxEntries: Int
    private var counters: [Key: Counter] = [:]

    init(maxEntries: Int) {
        self.maxEntries = maxEntries
    }

    var count: Int { counters.count }

    mutating func current(_ key: Key, at now: Date) -> Counter? {
        guard let counter = counters[key] else { return nil }
        if counter.resetAt <= now {
            counters[key] = nil
            return nil
        }
        return counter
    }

    mutating func increment(_ key: Key, at now: Date, window: TimeInterval) {
        if var counter = current(key, at: now) {
            counter.count += 1
            counters[key] = counter
            return
        }
        if counters.count >= maxEntries { makeRoom(at: now) }
        counters[key] = Counter(count: 1, resetAt: now.addingTimeInterval(window))
    }

    /// Drops ended windows. When that isn't enough (an attack from many addresses), drops the tenth
    /// that ends soonest rather than grow, so the next inserts don't each have to look again.
    private mutating func makeRoom(at now: Date) {
        counters = counters.filter { $0.value.resetAt > now }
        guard counters.count >= maxEntries else { return }
        let excess = counters.count - maxEntries + max(1, maxEntries / 10)
        for (key, _) in counters.sorted(by: { $0.value.resetAt < $1.value.resetAt }).prefix(excess) {
            counters[key] = nil
        }
    }
}
