import XCTest
@testable import esc_chatmail

/// The wait after a run Gmail limited (`SyncRateLimitBackoff`, architecture review 2026-11,
/// sync-engine#3, step 3): its lengths, its wall-clock deadline, and the errors that open it.
final class SyncRateLimitBackoffTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// Revert-check: `min(runs - 1, 5)` in `SyncRateLimitBackoff.delay` set to `0` leaves every
    /// wait at a minute.
    func testDelay_doublesFromAMinuteToFifteen() {
        let delays = (0...7).map { SyncRateLimitBackoff.delay(afterConsecutiveLimitedRuns: $0) }

        XCTAssertEqual(delays, [0, 60, 120, 240, 480, 900, 900, 900])
    }

    /// A guard for a later change of the client's cap: today it hands on no Retry-After over
    /// `NetworkConfig.maxRetryAfterSeconds` (60 s), no longer than the first wait, so the floor
    /// moves no wait the app makes.
    ///
    /// Revert-check: the `max(backoff, …)` in `SyncRateLimitBackoff.delay` replaced by `backoff`
    /// waits a minute after Gmail asked for five.
    func testDelay_isNeverLessThanARetryAfter_upToTheMaximum() {
        XCTAssertEqual(SyncRateLimitBackoff.delay(afterConsecutiveLimitedRuns: 1, retryAfter: 300), 300)
        XCTAssertEqual(SyncRateLimitBackoff.delay(afterConsecutiveLimitedRuns: 1, retryAfter: 10), 60)
        XCTAssertEqual(
            SyncRateLimitBackoff.delay(afterConsecutiveLimitedRuns: 1, retryAfter: 86_400),
            SyncRateLimitBackoff.maximumDelay
        )
        XCTAssertEqual(SyncRateLimitBackoff.delay(afterConsecutiveLimitedRuns: 1, retryAfter: 0), 60)
    }

    /// Revert-check: `remaining <= 0` in `SyncRateLimitBackoff.admitsRun` set to `false` keeps
    /// refusing after the deadline.
    func testAdmitsRun_refusesUntilTheDeadline_thenAdmits() {
        var backoff = SyncRateLimitBackoff()
        XCTAssertTrue(backoff.admitsRun(now: now))

        backoff.recordLimitedRun(now: now)

        XCTAssertFalse(backoff.admitsRun(now: now))
        XCTAssertFalse(backoff.admitsRun(now: now.addingTimeInterval(59)))
        XCTAssertTrue(backoff.admitsRun(now: now.addingTimeInterval(60)))
    }

    /// A deadline further off than the longest wait was written by a clock that has since been
    /// set back, and gating on it would hold sync for as long as the clock was off.
    ///
    /// Revert-check: the `remaining > Self.maximumDelay` term in `SyncRateLimitBackoff.admitsRun`.
    func testAdmitsRun_aDeadlineFurtherThanTheMaximum_admits() {
        var backoff = SyncRateLimitBackoff()
        backoff.recordLimitedRun(now: now)

        let clockSetBackAnHour = now.addingTimeInterval(-3_600)

        XCTAssertTrue(backoff.admitsRun(now: clockSetBackAnHour))
    }

    /// Revert-check: `recordUnlimitedRun` made a no-op leaves the second limited run's wait at
    /// four minutes.
    func testRecordUnlimitedRun_startsTheWaitsOver() {
        var backoff = SyncRateLimitBackoff()
        backoff.recordLimitedRun(now: now)
        backoff.recordLimitedRun(now: now)
        XCTAssertEqual(backoff.consecutiveLimitedRuns, 2)

        backoff.recordUnlimitedRun()
        XCTAssertTrue(backoff.admitsRun(now: now))
        backoff.recordLimitedRun(now: now)

        XCTAssertEqual(backoff.retryNotBefore, now.addingTimeInterval(60))
    }

    /// Only a rate limit and a quota refusal name a limit; a timeout, a 5xx or an account error
    /// proves nothing about one.
    ///
    /// Revert-check: the `.quotaExhausted` arm of `SyncRateLimitBackoff.limit(namedBy:)` removed.
    func testLimitNamedBy_rateLimitAndQuota_only() {
        XCTAssertEqual(
            SyncRateLimitBackoff.limit(namedBy: APIError.rateLimited(retryAfter: 30)),
            SyncRateLimitBackoff.Limit(retryAfter: 30)
        )
        XCTAssertEqual(
            SyncRateLimitBackoff.limit(namedBy: APIError.quotaExhausted("dailyLimitExceeded")),
            SyncRateLimitBackoff.Limit(retryAfter: nil)
        )
        XCTAssertNil(SyncRateLimitBackoff.limit(namedBy: APIError.timeout))
        XCTAssertNil(SyncRateLimitBackoff.limit(namedBy: APIError.serverError(503)))
        XCTAssertNil(SyncRateLimitBackoff.limit(namedBy: APIError.authenticationError))
        XCTAssertNil(SyncRateLimitBackoff.limit(namedBy: URLError(.timedOut)))
        XCTAssertNil(SyncRateLimitBackoff.limit(namedBy: CancellationError()))
    }

    /// A rate limit stays a per-message verdict and never an account-scoped abort, or every
    /// throttled fetch would abort its run and record nothing.
    func testRateLimited_isNotAnAccountScopedAbort() {
        XCTAssertFalse(APIError.rateLimited(retryAfter: nil).isAccountScopedSyncAbort)
        XCTAssertTrue(APIError.quotaExhausted("quotaExceeded").isAccountScopedSyncAbort)
    }
}
