import Crypto
public import Foundation
import Synchronization

/// Counts failed sign-ins per client address, in memory, in fixed windows. The only protection the
/// server has against password guessing.
///
/// Only iCloud can say a password is wrong, so tools report failures through
/// `ToolContext.reportAuthFailure()`, which lands here. iCloud takes a moment to answer, so
/// credentials still being checked count as possible failures: see ``begin(_:appleID:appPassword:)``.
public final class FailedAuthLimiter: Sendable {
    /// Whether credentials may be tried now.
    public enum Attempt: Sendable {
        /// Call ``Hold/release()`` once iCloud has answered.
        case allowed(Hold)
        case refused(retryAfter: TimeInterval)
    }

    /// A place taken by credentials that are being checked. Given up once, by `release()` or when the
    /// last reference goes.
    public final class Hold: Sendable {
        private let onRelease: Mutex<(@Sendable () -> Void)?>

        fileprivate init(_ onRelease: @escaping @Sendable () -> Void) {
            self.onRelease = Mutex(onRelease)
        }

        deinit { release() }

        public func release() {
            let action = onRelease.withLock { action in
                defer { action = nil }
                return action
            }
            action?()
        }
    }

    private struct State {
        var failures: ExpiringCounters<String>
        /// Per address: the credentials being checked, as keyed hashes, and how many uses each has.
        var pending: [String: [Data: Int]] = [:]
    }

    /// Suggested wait when only unanswered attempts, not failures, are in the way.
    private static let pendingRetry: TimeInterval = 1

    private let limit: Int
    private let window: TimeInterval
    private let now: @Sendable () -> Date
    /// Per process, so what is held says nothing about the credentials.
    private let hashKey = SymmetricKey(size: .bits256)
    private let state: Mutex<State>

    public init(
        limit: Int,
        window: TimeInterval,
        maxEntries: Int = 10_000,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.limit = limit
        self.window = window
        self.now = now
        state = Mutex(State(failures: ExpiringCounters(maxEntries: maxEntries)))
    }

    /// Seconds until `address` may try again, or nil when it isn't blocked.
    public func retryAfter(_ address: String) -> TimeInterval? {
        let now = now()
        return state.withLock { retryAfter(address, now, &$0) }
    }

    private func retryAfter(_ address: String, _ now: Date, _ state: inout State) -> TimeInterval? {
        guard let counter = state.failures.current(address, at: now), counter.count >= limit else {
            return nil
        }
        return counter.resetAt.timeIntervalSince(now)
    }

    /// Starts trying credentials for `address`, unless its failures and the other credentials still
    /// being checked already fill the limit. Parallel requests with the same credentials share one
    /// place, so a client making many calls at once isn't held back.
    public func begin(_ address: String, appleID: String, appPassword: String) -> Attempt {
        let hash = hash(appleID, appPassword)
        let now = now()
        return state.withLock { state in
            if let wait = retryAfter(address, now, &state) { return .refused(retryAfter: wait) }
            if let pending = state.pending[address], pending[hash] == nil {
                let failures = state.failures.current(address, at: now)?.count ?? 0
                if failures + pending.count >= limit { return .refused(retryAfter: Self.pendingRetry) }
            }
            return .allowed(hold(address, hash, &state))
        }
    }

    /// Keeps credentials that were already let in counted as being checked. For work that can outlive
    /// the request that `begin` admitted, such as a tool call whose client hung up.
    public func hold(_ address: String, appleID: String, appPassword: String) -> Hold {
        let hash = hash(appleID, appPassword)
        return state.withLock { hold(address, hash, &$0) }
    }

    private func hold(_ address: String, _ hash: Data, _ state: inout State) -> Hold {
        state.pending[address, default: [:]][hash, default: 0] += 1
        return Hold { [weak self] in
            self?.state.withLock { state in
                let uses = (state.pending[address]?[hash] ?? 1) - 1
                state.pending[address]?[hash] = uses > 0 ? uses : nil
                if state.pending[address]?.isEmpty == true { state.pending[address] = nil }
            }
        }
    }

    public func recordFailure(_ address: String) {
        let now = now()
        state.withLock { $0.failures.increment(address, at: now, window: window) }
    }

    private func hash(_ appleID: String, _ appPassword: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("\(appleID)\0\(appPassword)".utf8), using: hashKey))
    }
}
