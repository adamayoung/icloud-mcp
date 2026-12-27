import Foundation
import Synchronization

/// A fixed-window count of requests per client key, for the limits on `/authorize`, `/token` and
/// `/register`. In memory and bounded; it holds IP addresses and counts, nothing else.
final class RequestLimiter: Sendable {
    struct Verdict {
        var allowed: Bool
        var remaining: Int
        /// Whole seconds until the window ends, rounded up.
        var resetSeconds: Int
    }

    private struct Window {
        var hits: Int
        var resetAt: Date
    }

    let limit: Int
    let windowSeconds: Int
    private let maxEntries: Int
    private let windows = Mutex<[String: Window]>([:])

    init(limit: Int, windowSeconds: Int = 900, maxEntries: Int = 10_000) {
        self.limit = limit
        self.windowSeconds = windowSeconds
        self.maxEntries = maxEntries
    }

    /// Counts one request from `key`.
    func hit(_ key: String, now: Date) -> Verdict {
        windows.withLock { windows in
            var window = windows[key] ?? Window(hits: 0, resetAt: now)
            if window.resetAt <= now {
                if windows[key] == nil, windows.count >= maxEntries { sweep(&windows, now: now) }
                window = Window(hits: 0, resetAt: now.addingTimeInterval(Double(windowSeconds)))
            }
            window.hits += 1
            windows[key] = window
            return Verdict(
                allowed: window.hits <= limit,
                remaining: max(limit - window.hits, 0),
                resetSeconds: Int(window.resetAt.timeIntervalSince(now).rounded(.up))
            )
        }
    }

    private func sweep(_ windows: inout [String: Window], now: Date) {
        windows = windows.filter { $0.value.resetAt > now }
        // Still full (requests from many addresses): start again rather than grow without bound.
        if windows.count >= maxEntries { windows.removeAll() }
    }
}
