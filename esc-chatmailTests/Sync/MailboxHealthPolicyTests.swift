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
            MailboxHealthPolicy.verdict(for: serverFailures, now: start.addingTimeInterval(900), isBlockedByInsufficientStorage: true),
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

    func testAbandonedMessages_areCountedOnly() {
        var health = MailboxHealth()
        health.recordAbandonedMessages(3)
        health.recordAbandonedMessages(0)
        health.recordAbandonedMessages(2)

        XCTAssertEqual(health.abandonedMessageCount, 5)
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

    private func verdict(_ health: MailboxHealth, at now: Date) -> MailboxHealthPolicy.Verdict {
        MailboxHealthPolicy.verdict(for: health, now: now, isBlockedByInsufficientStorage: false)
    }
}
