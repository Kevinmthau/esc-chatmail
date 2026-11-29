import XCTest
@testable import esc_chatmail

/// `MailboxHealthPolicy` (architecture review 2026-11, observability-errors#2): quiet on one
/// transient failure and on a burst, failing after three failed runs over ten minutes, and
/// yielding to the storage banner and the reconnect screen.
final class MailboxHealthPolicyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_794_972_600)

    func testVerdict_oneFailedRun_isHealthy() {
        var health = MailboxHealth()
        health.recordFailedRun(.server, at: start)

        XCTAssertEqual(verdict(health, at: start.addingTimeInterval(3600)), .healthy)
    }

    /// Three in a minute: a forced run and its follow-ups.
    func testVerdict_threeFailedRunsWithinTheSpan_isHealthy() {
        let health = failing(.server, runs: 3, every: 30)

        XCTAssertEqual(verdict(health, at: start.addingTimeInterval(60)), .healthy)
    }

    /// Revert-check: dropping the `minimumFailingSpan` term from `MailboxHealthPolicy.verdict`
    /// fails the burst test above; dropping the `failedRunsBeforeVerdict` term fails
    /// `testVerdict_twoFailedRunsOverTheSpan_isHealthy`.
    func testVerdict_threeFailedRunsOverTheSpan_isFailingWithTheLastClass() {
        var health = failing(.server, runs: 2, every: 300)
        health.recordFailedRun(.network, at: start.addingTimeInterval(600))

        XCTAssertEqual(verdict(health, at: start.addingTimeInterval(600)), .syncFailing(.network))
    }

    func testVerdict_twoFailedRunsOverTheSpan_isHealthy() {
        let health = failing(.server, runs: 2, every: 900)

        XCTAssertEqual(verdict(health, at: start.addingTimeInterval(900)), .healthy)
    }

    func testVerdict_aFinishedRun_clearsTheStreak() {
        var health = failing(.server, runs: 3, every: 300)
        health.recordFinishedRun(at: start.addingTimeInterval(900))
        health.recordFailedRun(.server, at: start.addingTimeInterval(960))

        XCTAssertEqual(health.consecutiveFailedRuns, 1)
        XCTAssertEqual(verdict(health, at: start.addingTimeInterval(960)), .healthy)
    }

    /// Revert-check: dropping the `isBlockedByInsufficientStorage` guard fails the first
    /// assertion; dropping the `credentialsRevoked` one fails the second.
    func testVerdict_yieldsToTheStorageBannerAndTheReconnectScreen() {
        let serverFailures = failing(.server, runs: 3, every: 300)
        XCTAssertEqual(
            MailboxHealthPolicy.verdict(for: serverFailures, isBlockedByInsufficientStorage: true),
            .healthy
        )

        let revoked = failing(.credentialsRevoked, runs: 3, every: 300)
        XCTAssertEqual(verdict(revoked, at: start.addingTimeInterval(900)), .healthy)
    }

    func testFailureClass_mapsTheRunLevelErrors() {
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: APIError.timeout), .network)
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: APIError.networkError(URLError(.notConnectedToInternet))), .network)
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: URLError(.timedOut)), .network)
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: APIError.rateLimited(retryAfter: 30)), .rateLimited)
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: APIError.quotaExhausted("q")), .rateLimited)
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: APIError.serverError(503)), .server)
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: APIError.authenticationError), .authentication)
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: APIError.credentialsRevoked), .credentialsRevoked)
        XCTAssertEqual(MailboxHealthPolicy.failureClass(of: CoreDataError.stackDestroyed), .other)
    }

    /// A held run neither ends a streak of run-level failures nor adds to it.
    ///
    /// Revert-check: `recordHeldRun` resetting the streak as `recordFinishedRun` does fails this.
    func testVerdict_aHeldRunInTheStreak_neitherResetsNorCounts() {
        var health = MailboxHealth()
        health.recordFailedRun(.server, at: start)
        health.recordHeldRun()
        health.recordFailedRun(.server, at: start.addingTimeInterval(300))
        health.recordFailedRun(.server, at: start.addingTimeInterval(600))

        XCTAssertEqual(health.consecutiveFailedRuns, 3)
        XCTAssertEqual(verdict(health, at: start.addingTimeInterval(600)), .syncFailing(.server))

        health.recordFinishedRun(at: start.addingTimeInterval(660))
        XCTAssertEqual(health.consecutiveFailedRuns, 0, "An advanced run resets it")
        XCTAssertEqual(verdict(health, at: start.addingTimeInterval(660)), .healthy)
    }

    /// The span is from the first failure to the latest, so the same health reads the same
    /// whenever it is asked.
    ///
    /// Revert-check: measuring the span to the device's now in place of the latest failure
    /// fails this (a burst read long after is no longer a burst).
    func testVerdict_theSpan_isBetweenTheFirstAndTheLatestFailure() {
        let burst = failing(.server, runs: 3, every: 30)

        XCTAssertEqual(burst.latestConsecutiveFailureAt, start.addingTimeInterval(60))
        XCTAssertEqual(verdict(burst, at: start.addingTimeInterval(86_400)), .healthy)
    }

    /// A cancelled in-flight `URLSession` call throws `URLError(.cancelled)`, not
    /// `CancellationError`.
    func testIsCancellation_readsAURLSessionCancellationInAnyWrapper() {
        XCTAssertTrue(MailboxHealthPolicy.isCancellation(URLError(.cancelled)))
        XCTAssertTrue(MailboxHealthPolicy.isCancellation(APIError.networkError(URLError(.cancelled))))
        XCTAssertTrue(MailboxHealthPolicy.isCancellation(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        XCTAssertFalse(MailboxHealthPolicy.isCancellation(URLError(.timedOut)))
        XCTAssertFalse(MailboxHealthPolicy.isCancellation(APIError.serverError(503)))
    }

    func testAbandonedMessages_areCountedOnly() {
        var health = MailboxHealth()
        health.recordAbandonments(3)
        health.recordAbandonments(0)
        health.recordAbandonments(2)

        XCTAssertEqual(health.abandonmentCount, 5)
        XCTAssertEqual(verdict(health, at: start), .healthy, "Abandonment changes no verdict")
    }

    // MARK: - Helpers

    private func failing(_ failureClass: MailboxHealth.FailureClass, runs: Int, every interval: TimeInterval) -> MailboxHealth {
        var health = MailboxHealth()
        for run in 0..<runs {
            health.recordFailedRun(failureClass, at: start.addingTimeInterval(Double(run) * interval))
        }
        return health
    }

    /// `now` is when the verdict is asked, which must not matter (`MailboxHealthPolicy` reads the
    /// recorded span alone).
    private func verdict(_ health: MailboxHealth, at now: Date) -> MailboxHealthPolicy.Verdict {
        _ = now
        return MailboxHealthPolicy.verdict(for: health, isBlockedByInsufficientStorage: false)
    }
}
