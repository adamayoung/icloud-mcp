import Crypto
public import Foundation
import Synchronization

/// Reads are tools marked read-only; every other tool call counts as a write, a preview too.
/// `login` is an attempt on the sign-in page.
public enum CallKind: String, Sendable, Hashable {
    case read
    case write
    case login
}

/// How many calls are allowed in a window of time.
public struct CallWindow: Sendable, Equatable {
    public var limit: Int
    public var seconds: TimeInterval

    public init(limit: Int, seconds: TimeInterval) {
        self.limit = limit
        self.seconds = seconds
    }

    public static func perMinute(_ limit: Int) -> CallWindow { CallWindow(limit: limit, seconds: 60) }
    public static func perHour(_ limit: Int) -> CallWindow { CallWindow(limit: limit, seconds: 3600) }
}

/// Which limit a refused call hit, and when it may try again.
public struct CallRefusal: Sendable, Equatable {
    public var kind: CallKind
    public var window: CallWindow
    public var retryAfter: TimeInterval

    /// The tool error for a refused call. Says nothing was done, and when to try again.
    public func message(tool: String) -> String {
        let per =
            switch window.seconds {
            case 60: "per minute"
            case 3600: "per hour"
            case 86_400: "per day"
            default: "per \(Int(window.seconds.rounded())) seconds"
            }
        let wait = max(1, Int(retryAfter.rounded(.up)))
        let what = kind == .write ? "write tool calls" : "read tool calls"
        return "Rate limit reached: this account is allowed \(window.limit) \(what) \(per), so \(tool) "
            + "was not run and nothing was changed. Try again in \(wait) seconds. If you are repeating "
            + "the same call in a loop, stop and check with the user instead."
    }
}

/// Limits per account: a safety net against an agent stuck in a loop, not a quota. Also caps sign-in
/// attempts per account, whichever addresses they come from.
///
/// Fixed windows per account, kind and window length. A refused call isn't counted. Accounts are
/// keyed by a hash of the Apple ID, which itself is never held between requests. In memory only.
public final class ToolCallLimiter: Sendable {
    private struct Key: Hashable {
        let account: String
        let kind: CallKind
        let seconds: TimeInterval
    }

    private let windows: [CallKind: [CallWindow]]
    private let now: @Sendable () -> Date
    private let counters: Mutex<ExpiringCounters<Key>>

    /// A kind with no windows is not limited.
    public init(
        windows: [CallKind: [CallWindow]],
        maxEntries: Int = 10_000,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.windows = windows
        self.now = now
        counters = Mutex(ExpiringCounters(maxEntries: maxEntries))
    }

    /// Counts one call, or refuses it and counts nothing when any of its windows is full.
    public func take(appleID: String, kind: CallKind) -> CallRefusal? {
        let account = Self.accountKey(appleID)
        let now = now()
        let windows = windows[kind] ?? []
        return counters.withLock { counters in
            var refusal: CallRefusal?
            for window in windows {
                let key = Key(account: account, kind: kind, seconds: window.seconds)
                guard let counter = counters.current(key, at: now), counter.count >= window.limit else {
                    continue
                }
                let retryAfter = counter.resetAt.timeIntervalSince(now)
                if retryAfter > refusal?.retryAfter ?? -1 {
                    refusal = CallRefusal(kind: kind, window: window, retryAfter: retryAfter)
                }
            }
            if let refusal { return refusal }
            for window in windows {
                let key = Key(account: account, kind: kind, seconds: window.seconds)
                counters.increment(key, at: now, window: window.seconds)
            }
            return nil
        }
    }

    private static func accountKey(_ appleID: String) -> String {
        let normalised = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Data(SHA256.hash(data: Data(normalised.utf8))).base64EncodedString()
    }
}
