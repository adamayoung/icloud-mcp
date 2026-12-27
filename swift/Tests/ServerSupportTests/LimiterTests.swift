import Foundation

import Synchronization
import Testing

@testable import ServerSupport

/// A clock the test moves.
final class TestClock: Sendable {
    private let time = Mutex(Date(timeIntervalSince1970: 1_000_000))
    var now: @Sendable () -> Date { { self.time.withLock { $0 } } }
    func advance(_ seconds: TimeInterval) { time.withLock { $0 += seconds } }
}

@Suite struct ToolCallLimiterTests {
    let clock = TestClock()

    @Test func refusesOverAnyWindowAndCountsNothingWhenItDoes() {
        let limiter = ToolCallLimiter(windows: [.write: [.perMinute(2), .perHour(3)]], now: clock.now)
        #expect(limiter.take(appleID: "a", kind: .write) == nil)
        #expect(limiter.take(appleID: " A ", kind: .write) == nil)
        clock.advance(10)
        let refusal = limiter.take(appleID: "a", kind: .write)
        #expect(refusal == CallRefusal(kind: .write, window: .perMinute(2), retryAfter: 50))
        #expect(limiter.take(appleID: "b", kind: .write) == nil)
        #expect(limiter.take(appleID: "a", kind: .read) == nil)

        clock.advance(51)
        #expect(limiter.take(appleID: "a", kind: .write) == nil)
        #expect(limiter.take(appleID: "a", kind: .write)?.window == .perHour(3))
    }

    @Test func saysWhenToTryAgain() {
        let refusal = CallRefusal(kind: .read, window: .perMinute(120), retryAfter: 0.2)
        #expect(
            refusal.message(tool: "mail_search")
                == "Rate limit reached: this account is allowed 120 read tool calls "
                + "per minute, so mail_search was not run and nothing was changed. Try again in 1 seconds. If you "
                + "are repeating the same call in a loop, stop and check with the user instead.")
    }

    @Test func forgetsTheOldestAccountsWhenFull() {
        let limiter = ToolCallLimiter(windows: [.read: [.perMinute(1)]], maxEntries: 10, now: clock.now)
        for account in 0..<11 {
            #expect(limiter.take(appleID: "\(account)", kind: .read) == nil)
            clock.advance(0.1)
        }
        #expect(limiter.take(appleID: "10", kind: .read) != nil)
        #expect(limiter.take(appleID: "0", kind: .read) == nil)
    }
}

@Suite struct FailedAuthLimiterTests {
    let clock = TestClock()

    func begin(_ limiter: FailedAuthLimiter, _ password: String) -> FailedAuthLimiter.Hold? {
        if case .allowed(let hold) = limiter.begin("ip", appleID: "me", appPassword: password) {
            hold
        } else {
            nil
        }
    }

    @Test func blocksAnAddressUntilItsWindowEnds() {
        let limiter = FailedAuthLimiter(limit: 2, window: 60, now: clock.now)
        limiter.recordFailure("ip")
        #expect(limiter.retryAfter("ip") == nil)
        clock.advance(20)
        limiter.recordFailure("ip")
        #expect(limiter.retryAfter("ip") == 40)
        #expect(begin(limiter, "a") == nil)
        #expect(limiter.retryAfter("other") == nil)
        clock.advance(40)
        #expect(limiter.retryAfter("ip") == nil)
    }

    @Test func countsPasswordsStillBeingChecked() throws {
        let limiter = FailedAuthLimiter(limit: 2, window: 60, now: clock.now)
        let first = try #require(begin(limiter, "a"))
        let second = try #require(begin(limiter, "b"))
        #expect(begin(limiter, "c") == nil)
        // The same credentials share a place.
        let again = try #require(begin(limiter, "a"))
        first.release()
        first.release()
        #expect(begin(limiter, "c") == nil)
        again.release()
        #expect(begin(limiter, "c") != nil)
        second.release()
    }

    @Test func aHoldIsGivenUpWhenItIsDropped() {
        let limiter = FailedAuthLimiter(limit: 1, window: 60, now: clock.now)
        #expect(begin(limiter, "a") != nil)
        #expect(begin(limiter, "b") != nil)
    }
}
