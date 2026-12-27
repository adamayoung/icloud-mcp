public import Foundation
import Synchronization

/// Remembers ids of single-use tokens (authorization codes, rotated refresh tokens, confirm
/// tokens) until they expire, so each can be redeemed once.
///
/// This holds random ids and expiry times only, never credentials. It's in memory, so a restart
/// forgets it: a code (60 s) or refresh token used just before a restart could be redeemed once
/// more after it. That's the trade-off for keeping the server free of a database.
public final class UsedTokens: Sendable {
    private struct State {
        var expiry: [String: Date] = [:]
        /// Ids in the order they were first used, for dropping the oldest when full.
        var order: [String] = []
    }

    private let state = Mutex(State())
    private let maxEntries: Int
    private let now: @Sendable () -> Date

    public init(maxEntries: Int = 50_000, now: @escaping @Sendable () -> Date = { Date() }) {
        self.maxEntries = max(1, maxEntries)
        self.now = now
    }

    /// Marks `id` used until `expiresAt`. False if it was already used.
    public func consume(_ id: String, expiresAt: Date) -> Bool {
        let now = now()
        return state.withLock { state in
            if let seen = state.expiry[id], seen > now { return false }
            if state.expiry.count >= maxEntries { sweep(&state, now: now) }
            if state.expiry.updateValue(expiresAt, forKey: id) == nil { state.order.append(id) }
            return true
        }
    }

    private func sweep(_ state: inout State, now: Date) {
        var expiry = state.expiry
        var order = state.order.filter { id in
            if let expiresAt = expiry[id], expiresAt > now { return true }
            expiry[id] = nil
            return false
        }
        // Still full: drop the oldest rather than grow without bound.
        let excess = expiry.count - maxEntries + 1
        if excess > 0 {
            for id in order.prefix(excess) { expiry[id] = nil }
            order.removeFirst(min(excess, order.count))
        }
        state = State(expiry: expiry, order: order)
    }
}
