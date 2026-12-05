import XCTest
@testable import esc_chatmail

/// Jitter on the retry engine's waits (architecture review 2026-11, networking#5),
/// against the real `GmailAPIClient` through `StubURLProtocol`: a mock client would
/// replace the engine whose waits these are. The waits are read off a `FakeSyncClock`,
/// and the jitter's random source is injected, so every expected wait is exact.
final class GmailAPIClientRetryJitterTests: XCTestCase {
    private var tokenManager: MockTokenManager!
    private var retryClock: FakeSyncClock!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        tokenManager = MockTokenManager()
        retryClock = FakeSyncClock()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        retryClock = nil
        tokenManager = nil
        super.tearDown()
    }

    private static let messageBody = Data(#"{"id":"m1","threadId":"t1"}"#.utf8)
    private static let sendResponseBody = Data(#"{"id":"sent-1","threadId":"thread-1"}"#.utf8)
    private static let rateLimit403Body = Data(
        #"{"error":{"code":403,"message":"Rate Limit Exceeded","errors":[{"reason":"rateLimitExceeded"}]}}"#.utf8
    )

    /// A client whose backoff starts at 1 s, with the jitter's sample fixed.
    private func makeClient(sample: Double) -> GmailAPIClient {
        GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 1, maxDelay: 8),
            session: StubURLProtocol.makeSession(),
            retryClock: retryClock,
            retryJitter: RetryJitter(unitSample: { sample })
        )
    }

    private var sleptSeconds: [TimeInterval] {
        retryClock.sleeps.map { TimeInterval($0) / 1_000_000_000 }
    }

    // MARK: - The waits

    func testDroppedRead_retriesImmediately() async throws {
        StubURLProtocol.script = [.error(URLError(.networkConnectionLost)), .data(200, Self.messageBody)]
        let client = makeClient(sample: 1)

        _ = try await client.getMessage(id: "m1")

        XCTAssertEqual(StubURLProtocol.requestCount, 2)
        XCTAssertEqual(sleptSeconds, [])
    }

    func testDroppedReadTwice_secondFailureWaitsInitialBackoff() async throws {
        StubURLProtocol.script = [.error(URLError(.networkConnectionLost)), .error(URLError(.networkConnectionLost)), .data(200, Self.messageBody)]
        let client = makeClient(sample: 1)

        _ = try await client.getMessage(id: "m1")

        XCTAssertEqual(StubURLProtocol.requestCount, 3)
        XCTAssertEqual(sleptSeconds, [1.25])
    }

    func testDroppedLabelPost_keepsBackoff() async throws {
        StubURLProtocol.script = [.error(URLError(.networkConnectionLost)), .data(200, Self.messageBody)]
        let client = makeClient(sample: 1)

        _ = try await client.modifyMessage(id: "m1", addLabelIds: ["INBOX"])

        XCTAssertEqual(StubURLProtocol.requestCount, 2)
        XCTAssertEqual(sleptSeconds, [1.25])
    }

    func testDroppedRead_oneAttemptBudgetDoesNotRetry() async {
        StubURLProtocol.script = [.error(URLError(.networkConnectionLost))]
        let client = makeClient(sample: 1)

        do {
            _ = try await client.getMessage(id: "m1", format: "full", maxRetries: 1)
            XCTFail("Expected a dropped connection")
        } catch {}
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertEqual(sleptSeconds, [])
    }

    func testDroppedGetOnOtherSession_keepsBackoff() async throws {
        StubURLProtocol.script = [.error(URLError(.networkConnectionLost)), .data(200, Self.messageBody)]
        let client = makeClient(sample: 1)
        let request = URLRequest(url: URL(string: "https://example.invalid/message")!)

        let _: GmailMessage = try await client.performRequestWithRetry(
            request, allowsRetransmission: true, session: StubURLProtocol.makeSession()
        )

        XCTAssertEqual(StubURLProtocol.requestCount, 2)
        XCTAssertEqual(sleptSeconds, [1.25])
    }

    func testDroppedReadWhenCancelled_doesNotResend() async throws {
        StubURLProtocol.script = [.data(200, Self.messageBody)]
        let client = makeClient(sample: 1)
        let entered = expectation(description: "status handler entered")
        let request = URLRequest(url: URL(string: "https://example.invalid/message")!)
        let task = Task {
            try await client.performRetryingRequest(
                request, behavior: GmailAPIClient.GmailRetryPathBehavior(allowsRetransmission: true)
            ) { _, _ -> GmailMessage in
                entered.fulfill()
                while !Task.isCancelled { await Task.yield() }
                throw URLError(.networkConnectionLost)
            }
        }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertEqual(sleptSeconds, [])
    }

    /// A Retry-After is a floor: jitter adds up to a quarter of it and never takes
    /// anything off.
    ///
    /// Revert-check: the `retryJitter.spread(delay)` of the engine's 429 branch
    /// (`GmailAPIClient.performRetryingRequest`; put back as `delay`, the wait is 4).
    func testRateLimited_withRetryAfter_waitsAtLeastItAndAtMostAQuarterMore() async throws {
        for (sample, expected) in [(0.0, 4.0), (0.5, 4.5), (1.0, 5.0)] {
            StubURLProtocol.reset()
            StubURLProtocol.script = [
                .dataWithHeaders(429, Data(), ["Retry-After": "4"]),
                .data(200, Self.messageBody)
            ]
            retryClock = FakeSyncClock()
            let client = makeClient(sample: sample)

            _ = try await client.getMessage(id: "m1")

            XCTAssertEqual(sleptSeconds, [expected], "sample \(sample)")
        }
    }

    /// A 5xx on a read waits its backoff plus jitter, and the next backoff doubles
    /// from the unjittered value: jitter never compounds.
    ///
    /// Revert-check: the `retryJitter.spread(retryDelay)` of the engine's 5xx branch
    /// (put back as `retryDelay`, the waits are 1 and 2).
    func testServerError_onARead_waitsItsBackoffPlusJitterWithoutCompounding() async throws {
        StubURLProtocol.script = [.status(503), .status(503), .data(200, Self.messageBody)]
        let client = makeClient(sample: 1)

        _ = try await client.getMessage(id: "m1")

        XCTAssertEqual(sleptSeconds, [1.25, 2.5])
    }

    /// The 403 Gmail names a rate limit is retried through the engine's catch, not
    /// its 429 branch, and is spread the same way.
    ///
    /// Revert-check: the `retryJitter.spread(retryDelay)` of the engine's catch
    /// (put back as `retryDelay`, the wait is 1).
    func testRateLimit403_onARead_waitsItsBackoffPlusJitter() async throws {
        StubURLProtocol.script = [.data(403, Self.rateLimit403Body), .data(200, Self.messageBody)]
        let client = makeClient(sample: 1)

        _ = try await client.getMessage(id: "m1")

        XCTAssertEqual(sleptSeconds, [1.25])
    }

    /// A send that Gmail refused with a 429 is retried after a jittered wait, as a
    /// definite rejection always was; a 5xx on a send is still never resent, so no
    /// wait is slept for it.
    ///
    /// HONEST SCOPE: the 5xx half passes without the jitter too; it pins that jitter
    /// opened no retry for an ambiguous send.
    func testSend_rateLimitedIsRetriedAfterAJitteredWait_serverErrorIsNeverResent() async throws {
        StubURLProtocol.script = [
            .dataWithHeaders(429, Data(), ["Retry-After": "2"]),
            .data(200, Self.sendResponseBody)
        ]
        var client = makeClient(sample: 1)
        _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
        XCTAssertEqual(sleptSeconds, [2.5])
        XCTAssertEqual(StubURLProtocol.requestCount, 2)

        StubURLProtocol.reset()
        retryClock = FakeSyncClock()
        StubURLProtocol.script = [.status(503), .data(200, Self.sendResponseBody)]
        client = makeClient(sample: 1)
        do {
            _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
            XCTFail("A 5xx on a send is ambiguous and never resent")
        } catch GmailMessageSendError.ambiguousDelivery {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertEqual(sleptSeconds, [])
    }

    // MARK: - The jitter

    func testSpread_isNeverBelowTheDelay_andAddsAtMostAQuarter() {
        XCTAssertEqual(RetryJitter(unitSample: { 0 }).spread(8), 8)
        XCTAssertEqual(RetryJitter(unitSample: { 1 }).spread(8), 10)
        XCTAssertEqual(RetryJitter(unitSample: { -3 }).spread(8), 8, "clamped up to 0")
        XCTAssertEqual(RetryJitter(unitSample: { 7 }).spread(8), 10, "clamped down to 1")
        XCTAssertEqual(RetryJitter(unitSample: { .nan }).spread(8), 8, "a NaN adds nothing")
        XCTAssertEqual(RetryJitter(unitSample: { .infinity }).spread(8), 8)
        XCTAssertEqual(RetryJitter(unitSample: { 1 }).spread(0), 0)
        for _ in 0..<200 {
            let spread = RetryJitter.system.spread(8)
            XCTAssertGreaterThanOrEqual(spread, 8)
            XCTAssertLessThanOrEqual(spread, 10)
        }
    }
}
