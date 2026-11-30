import XCTest
@testable import esc_chatmail

/// An attempt of the retry engine that ends in a cancellation is logged at info, not as a failed
/// attempt at error level (architecture review 2026-11, networking#4).
final class GmailAPIClientAttemptLogTests: XCTestCase {
    // Revert-check, one at a time: the `error is CancellationError` and the
    // `error is RetryCancelledBeforeRetransmission` terms in
    // `GmailAPIClient.isCancellationOfTheAttempt`. Without the first a cancelled token wait inside
    // an attempt is logged as "failed (attempt 1/3): CancellationError" at error level again;
    // without the second, so is a send whose wait after a 429 was cancelled.
    func testIsCancellationOfTheAttempt_cancellations_areTrue() {
        XCTAssertTrue(GmailAPIClient.isCancellationOfTheAttempt(CancellationError()))
        XCTAssertTrue(GmailAPIClient.isCancellationOfTheAttempt(URLError(.cancelled)))
        XCTAssertTrue(GmailAPIClient.isCancellationOfTheAttempt(
            GmailAPIClient.RetryCancelledBeforeRetransmission(lastFailure: APIError.rateLimited(retryAfter: nil))
        ))
    }

    func testIsCancellationOfTheAttempt_failures_areFalse() {
        XCTAssertFalse(GmailAPIClient.isCancellationOfTheAttempt(URLError(.timedOut)))
        XCTAssertFalse(GmailAPIClient.isCancellationOfTheAttempt(URLError(.notConnectedToInternet)))
        XCTAssertFalse(GmailAPIClient.isCancellationOfTheAttempt(APIError.authenticationError))
        XCTAssertFalse(GmailAPIClient.isCancellationOfTheAttempt(TokenManagerError.refreshFailed(URLError(.timedOut))))
    }

    /// `Log` keeps no record a test can read, so the engine's use of the classifier is pinned from
    /// source: its one error-level "failed (attempt" line is the other branch of the classifier.
    ///
    /// Revert-check: log every attempt's error at error level again, without asking
    /// `isCancellationOfTheAttempt`.
    func testRetryEngine_logsAnAttemptsFailureAtErrorOnlyWhenItIsNoCancellation() throws {
        let source = try repositorySource("esc-chatmail/Services/API/GmailAPIClient.swift")
        let failedLine = "failed (attempt \\(attempt)/\\(allowedAttempts))"
        XCTAssertEqual(source.components(separatedBy: failedLine).count - 1, 1, "one attempt-failure line")
        let classifier = try XCTUnwrap(source.range(of: "if Self.isCancellationOfTheAttempt(error) {"))
        let failure = try XCTUnwrap(source.range(of: failedLine))
        let between = source[classifier.upperBound..<failure.lowerBound]
        XCTAssertTrue(between.contains("} else {"), "The failure line is the classifier's other branch")
        XCTAssertLessThan(between.count, 400, "The failure line sits right under the classifier")
    }
}
