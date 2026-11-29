import XCTest
@testable import esc_chatmail

final class MessageFetcherTests: XCTestCase {

    func testFetchBatch_separatesExhaustedFailuresFromGoneMessages() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageResponses["ok"] = GmailMessageBuilder().withId("ok").build()
        mockAPI.getMessageErrors["transient"] = APIError.timeout
        mockAPI.getMessageErrors["missing"] = APIError.notFound("missing")

        let clock = FakeSyncClock()
        let fetcher = MessageFetcher(apiClient: mockAPI, clock: clock)
        let successes = SuccessCollector()

        let outcome = try await fetcher.fetchBatch(["ok", "transient", "missing"]) { messages in
            for message in messages {
                await successes.append(message.id)
            }
            return .empty
        }

        let successfulIds = await successes.values()
        XCTAssertEqual(Set(successfulIds), Set(["ok"]))
        XCTAssertEqual(
            outcome.fetchFailedIds, ["transient"],
            "Only exhausted/permanent fetch errors block the cursor"
        )
        XCTAssertEqual(
            outcome.goneIds, ["missing"],
            "A 404 is a terminal outcome — it must not freeze the cursor as a failure"
        )
        XCTAssertEqual(mockAPI.getMessageCallCount, 6) // ok(1) + missing(1) + transient(4)
        XCTAssertEqual(clock.sleeps.count, 3, "One backoff sleep per retry attempt")
    }

    /// A run learns that Gmail was still limiting it from the IDs whose last GET was refused
    /// for a rate limit (`MessageBatchOutcome.rateLimitedFetchFailedIds`, which
    /// `SyncRateLimitBackoff` waits on). An ID that timed out last is not one, even if a 429
    /// refused it earlier: the limit had lifted for it.
    ///
    /// Revert-check: the `.filter(retryResult.rateLimitedIds.contains)` after each retry pass in
    /// `MessageFetcher.fetchBatch` (every exhausted ID is then reported).
    func testFetchBatch_reportsTheFailuresWhoseLastGETWasRateLimited() async throws {
        let mockAPI = MockGmailAPIClient()
        let attempts = AttemptCounter()
        mockAPI.getMessageOperation = { id, _ in
            let attempt = await attempts.next(for: id)
            switch id {
            case "limited":
                throw APIError.rateLimited(retryAfter: nil)
            case "slow":
                throw APIError.timeout
            default:
                // Refused for a rate limit once, then timing out.
                throw attempt == 1 ? APIError.rateLimited(retryAfter: nil) : APIError.timeout
            }
        }
        let fetcher = MessageFetcher(apiClient: mockAPI, clock: FakeSyncClock())

        let outcome = try await fetcher.fetchBatch(["limited", "slow", "lifted"]) { _ in .empty }

        XCTAssertEqual(Set(outcome.fetchFailedIds), ["limited", "slow", "lifted"])
        XCTAssertEqual(outcome.rateLimitedFetchFailedIds, ["limited"])
    }

    // MARK: - History listing

    func testListHistoryPassesMaxResultsThroughToTheClient() async throws {
        let mockAPI = MockGmailAPIClient()
        let fetcher = MessageFetcher(apiClient: mockAPI, clock: FakeSyncClock())

        _ = try await fetcher.listHistory(startHistoryId: "100", maxResults: 25)
        XCTAssertEqual(mockAPI.listHistoryLastMaxResults, 25)

        _ = try await fetcher.listHistory(startHistoryId: "100")
        XCTAssertNil(
            mockAPI.listHistoryLastMaxResults,
            "Omitting the cap must leave the server default in effect"
        )
    }

    // MARK: - Quota exhaustion

    func testFetchBatch_quotaExhaustionThrowsInsteadOfRecordingPerMessageFailures() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageErrors["quota"] = APIError.quotaExhausted("Daily Limit Exceeded")

        let clock = FakeSyncClock()
        let fetcher = MessageFetcher(apiClient: mockAPI, clock: clock)

        do {
            _ = try await fetcher.fetchBatch(["quota"]) { _ in .empty }
            XCTFail("Quota exhaustion must abort the run, not return the ID as a per-message failure")
        } catch let APIError.quotaExhausted(message) {
            XCTAssertTrue(message.contains("Daily Limit Exceeded"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mockAPI.getMessageCallCount, 1, "Quota exhaustion cannot recover within the run - no retry passes")
        XCTAssertTrue(clock.sleeps.isEmpty, "No retry backoff for an aborted run")
    }

    func testFetchBatch_authenticationErrorAbortsInsteadOfRecordingPerMessageFailure() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageErrors["auth"] = APIError.authenticationError

        let clock = FakeSyncClock()
        let fetcher = MessageFetcher(apiClient: mockAPI, clock: clock)

        do {
            _ = try await fetcher.fetchBatch(["auth"]) { _ in
                XCTFail("An authentication failure cannot produce messages to persist")
                return .empty
            }
            XCTFail("Authentication failure must abort the sync run")
        } catch let error as APIError {
            guard case .authenticationError = error else {
                return XCTFail("Expected authenticationError, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mockAPI.getMessageCallCount, 1)
        XCTAssertTrue(clock.sleeps.isEmpty, "Account auth recovery happens outside the per-message retry loop")
    }

    func testFetchBatch_revokedCredentialsAbortInsteadOfRecordingPerMessageFailure() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageErrors["revoked"] = APIError.credentialsRevoked

        let clock = FakeSyncClock()
        let fetcher = MessageFetcher(apiClient: mockAPI, clock: clock)

        do {
            _ = try await fetcher.fetchBatch(["revoked"]) { _ in
                XCTFail("Revoked credentials cannot produce messages to persist")
                return .empty
            }
            XCTFail("Revoked credentials must abort the sync run")
        } catch let error as APIError {
            guard case .credentialsRevoked = error else {
                return XCTFail("Expected credentialsRevoked, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(mockAPI.getMessageCallCount, 1)
        XCTAssertTrue(clock.sleeps.isEmpty)
    }

    // MARK: - Cancellation completeness

    func testFetchBatch_cancellationDuringMessageFanoutThrows() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageResponses["slow"] = GmailMessageBuilder().withId("slow").build()
        mockAPI.artificialDelay = 10
        let fetcher = MessageFetcher(apiClient: mockAPI, clock: FakeSyncClock())

        let task = Task {
            try await fetcher.fetchBatch(["slow"]) { _ in .empty }
        }
        await waitUntil { mockAPI.getMessageCallCountSnapshot() > 0 }
        XCTAssertEqual(mockAPI.getMessageCallCountSnapshot(), 1)

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("An incomplete fan-out must not return a normal batch outcome")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testFetchBatch_cancellationDuringRetryBackoffThrows() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageErrors["retry"] = APIError.timeout
        let clock = LongSuspendingSyncClock()
        let fetcher = MessageFetcher(apiClient: mockAPI, clock: clock)

        let task = Task {
            try await fetcher.fetchBatch(["retry"]) { _ in .empty }
        }
        await waitUntil { clock.hasStartedSleeping }

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelling retry backoff must abort the batch")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    // MARK: - fetchAbandonedMessages

    /// A timeout, network error, 5xx or 429 is no verdict on the message: it
    /// goes to `transientlyFailedIds`, which spend none of the drain's retries
    /// (architecture review 2026-11, sync-persist-path#6). A message-scoped
    /// error stays in `failedIds`.
    ///
    /// Revert-check: `exhaustedRetryIds` moved back into `failedIds` in
    /// `MessageFetcher.fetchAbandonedMessages`.
    func testFetchAbandonedMessages_classifiesOutcomes() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageResponses["ok"] = GmailMessageBuilder().withId("ok").build()
        mockAPI.getMessageErrors["gone"] = APIError.notFound("gone")
        mockAPI.getMessageErrors["transient"] = APIError.timeout
        mockAPI.getMessageErrors["undecodable"] = APIError.decodingError(
            NSError(domain: "MessageFetcherTests", code: 1)
        )

        let fetcher = await MainActor.run { MessageFetcher(apiClient: mockAPI) }
        let result = try await fetcher.fetchAbandonedMessages(["ok", "gone", "transient", "undecodable"])

        XCTAssertEqual(result.fetched.map(\.id), ["ok"])
        XCTAssertEqual(result.goneIds, ["gone"])
        XCTAssertEqual(result.failedIds, ["undecodable"])
        XCTAssertEqual(result.transientlyFailedIds, ["transient"])
        XCTAssertEqual(mockAPI.getMessageCallCount, 4, "Abandoned retries make a single attempt per ID, no retry loop")
    }

    func testFetchAbandonedMessages_messageScopedPermanentErrorIsFailedNotGone() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageErrors["forbidden"] = APIError.invalidData("Gmail API 403: rate limited")

        let fetcher = await MainActor.run { MessageFetcher(apiClient: mockAPI) }
        let result = try await fetcher.fetchAbandonedMessages(["forbidden"])

        XCTAssertTrue(result.goneIds.isEmpty, "Only a 404 proves the message is gone")
        XCTAssertEqual(result.failedIds, ["forbidden"])
    }

    func testFetchAbandonedMessages_authenticationErrorAbortsTheDrain() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageErrors["auth"] = APIError.authenticationError

        let fetcher = await MainActor.run { MessageFetcher(apiClient: mockAPI) }
        do {
            _ = try await fetcher.fetchAbandonedMessages(["auth"])
            XCTFail("Authentication failure must abort without spending the abandoned retry budget")
        } catch let error as APIError {
            guard case .authenticationError = error else {
                return XCTFail("Expected authenticationError, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFetchAbandonedMessages_revokedCredentialsAbortTheDrain() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageErrors["revoked"] = APIError.credentialsRevoked

        let fetcher = await MainActor.run { MessageFetcher(apiClient: mockAPI) }
        do {
            _ = try await fetcher.fetchAbandonedMessages(["revoked"])
            XCTFail("Revoked credentials must abort without aging out the abandoned pointer")
        } catch let error as APIError {
            guard case .credentialsRevoked = error else {
                return XCTFail("Expected credentialsRevoked, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFetchAbandonedMessages_quotaExhaustionAbortsTheDrain() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.getMessageErrors["stuck"] = APIError.quotaExhausted("Daily Limit Exceeded")

        let fetcher = await MainActor.run { MessageFetcher(apiClient: mockAPI) }
        do {
            _ = try await fetcher.fetchAbandonedMessages(["stuck"])
            XCTFail("Quota exhaustion must abort without spending the abandoned retry budget")
        } catch let APIError.quotaExhausted(message) {
            XCTAssertTrue(message.contains("Daily Limit Exceeded"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFetchAbandonedMessages_emptyInput_returnsEmpty() async throws {
        let mockAPI = MockGmailAPIClient()

        let fetcher = await MainActor.run { MessageFetcher(apiClient: mockAPI) }
        let result = try await fetcher.fetchAbandonedMessages([])

        XCTAssertTrue(result.fetched.isEmpty)
        XCTAssertTrue(result.goneIds.isEmpty)
        XCTAssertTrue(result.failedIds.isEmpty)
        XCTAssertEqual(mockAPI.getMessageCallCount, 0)
    }

    // MARK: - Helpers

    /// Polls `condition` until it holds or `timeout` elapses. The cancellation
    /// tests wait here for the background fetch to reach the suspension point
    /// they cancel at: a fixed number of `Task.yield()`s ran out on a loaded
    /// CI VM before the task got there, so the wait is bounded by wall clock.
    /// The condition is checked before the deadline on every pass, so a stall
    /// longer than the timeout cannot fail a condition that came true during
    /// the stall.
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

}

private actor AttemptCounter {
    private var counts: [String: Int] = [:]

    func next(for id: String) -> Int {
        counts[id, default: 0] += 1
        return counts[id, default: 0]
    }
}

private actor SuccessCollector {
    private var ids: [String] = []

    func append(_ id: String) {
        ids.append(id)
    }

    func values() -> [String] {
        ids
    }
}

private final class LongSuspendingSyncClock: SyncClock, @unchecked Sendable {
    private let lock = NSLock()
    private var startedSleeping = false

    var hasStartedSleeping: Bool {
        lock.withLock { startedSleeping }
    }

    func now() -> Date { Date(timeIntervalSince1970: 1_700_000_000) }

    func sleep(nanoseconds: UInt64) async throws {
        lock.withLock { startedSleeping = true }
        try await Task.sleep(nanoseconds: 60_000_000_000)
    }
}
