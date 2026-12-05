import XCTest
@testable import esc_chatmail

private actor GmailSendAdmissionProbe {
    private(set) var callCount = 0

    func record() {
        callCount += 1
    }
}

/// Stands in for the client's read session: counts requests and refuses each
/// one with a non-retryable error, so a send routed here instead of through
/// `sendSession` fails visibly. Static state is lock-guarded, like
/// `StubURLProtocol`.
private final class ReadSessionProbeURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _requestCount = 0

    static var requestCount: Int {
        lock.withLock { _requestCount }
    }

    static func reset() {
        lock.withLock { _requestCount = 0 }
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReadSessionProbeURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self._requestCount += 1 }
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }

    override func stopLoading() {}
}

/// A `SyncClock` whose `now()` returns a scripted sequence of offsets from a
/// fixed start, repeating the last one: lets a test place the circuit
/// breaker's reads without sleeping. `sleep` is never expected.
private final class ScriptedNowClock: SyncClock, @unchecked Sendable {
    /// Guards `offsets`; `now()` is called from the retry engine's task.
    private let lock = NSLock()
    private var offsets: [TimeInterval]
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    init(offsets: [TimeInterval]) {
        self.offsets = offsets
    }

    func now() -> Date {
        lock.withLock {
            let offset = offsets.count > 1 ? offsets.removeFirst() : (offsets.first ?? 0)
            return start.addingTimeInterval(offset)
        }
    }

    func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
    }
}

private final class ProbedNetworkRetryStrategy: RetryStrategy, @unchecked Sendable {
    let maxRetries: Int
    let initialDelay: TimeInterval
    let maxDelay: TimeInterval

    private let base: NetworkRetryStrategy
    private let lock = NSLock()
    private var _retryDecisionCount = 0

    init(maxRetries: Int, initialDelay: TimeInterval, maxDelay: TimeInterval) {
        self.maxRetries = maxRetries
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.base = NetworkRetryStrategy(
            maxRetries: maxRetries,
            initialDelay: initialDelay,
            maxDelay: maxDelay
        )
    }

    var retryDecisionCount: Int {
        lock.withLock { _retryDecisionCount }
    }

    func shouldRetry(error: Error, attempt: Int) -> Bool {
        let shouldRetry = base.shouldRetry(error: error, attempt: attempt)
        if shouldRetry {
            lock.withLock { _retryDecisionCount += 1 }
        }
        return shouldRetry
    }
}

/// Verifies that non-idempotent requests (messages.send) are never retransmitted
/// after ambiguous failures, while idempotent requests keep full retry behavior.
final class GmailAPIClientRetransmissionTests: XCTestCase {

    private var tokenManager: MockTokenManager!
    private var client: GmailAPIClient!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()

        let session = StubURLProtocol.makeSession()

        tokenManager = MockTokenManager()
        client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: session
        )
    }

    override func tearDown() {
        StubURLProtocol.reset()
        client = nil
        tokenManager = nil
        super.tearDown()
    }

    private static let sendResponseBody = Data(#"{"id":"sent-1","threadId":"thread-1"}"#.utf8)
    private static let messageResponseBody = Data(#"{"id":"m1","threadId":"t1"}"#.utf8)
    private static let userRateLimitBody = Data(
        #"{"error":{"code":403,"message":"User rate limit exceeded","status":"PERMISSION_DENIED","errors":[{"message":"User rate limit exceeded","domain":"usageLimits","reason":"userRateLimitExceeded"}]}}"#.utf8
    )

    // MARK: - Send is not retransmitted on ambiguous failures

    func testSendMessage_authPreflightFailure_doesNotCrossAdmissionBarrier() async {
        tokenManager.getTokenError = TokenManagerError.noValidToken
        let admissionProbe = GmailSendAdmissionProbe()

        do {
            _ = try await client.sendMessage(
                mimeData: Data("raw".utf8),
                beforeTransmission: {
                    await admissionProbe.record()
                }
            )
            XCTFail("Expected authentication preflight failure")
        } catch GmailMessageSendError.transmissionNotStarted(let underlying) {
            // The preflight's failure leaves the client as an `APIError`
            // (`GmailAPIClient.apiError(forTokenAcquisitionFailure:)`), still
            // before the barrier.
            guard case .authenticationError? = underlying as? APIError else {
                return XCTFail("Expected authenticationError, got \(underlying)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let admissionCallCount = await admissionProbe.callCount
        XCTAssertEqual(admissionCallCount, 0)
        XCTAssertEqual(StubURLProtocol.requestCount, 0)
    }

    func testSendMessage_serverError_isNotRetransmitted() async {
        StubURLProtocol.script = [.status(500)]

        do {
            _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
            XCTFail("Expected ambiguous delivery")
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            guard case APIError.serverError(let code) = underlying else {
                return XCTFail("Expected underlying serverError, got \(underlying)")
            }
            XCTAssertEqual(code, 500)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1, "A 5xx is ambiguous for send; it must not be retransmitted")
    }

    func testSendMessage_timeout_isNotRetransmitted() async {
        StubURLProtocol.script = [.error(URLError(.timedOut))]

        do {
            _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
            XCTFail("Expected ambiguous delivery")
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            XCTAssertEqual((underlying as? URLError)?.code, .timedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1, "A timeout is ambiguous for send; it must not be retransmitted")
    }

    func testSendMessage_connectionLost_isNotRetransmitted() async {
        StubURLProtocol.script = [.error(URLError(.networkConnectionLost))]

        do {
            _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
            XCTFail("Expected ambiguous delivery")
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            XCTAssertEqual((underlying as? URLError)?.code, .networkConnectionLost)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1, "A dropped connection is ambiguous for send; it must not be retransmitted")
    }

    // MARK: - Send is still retried when the request provably never went through

    func testSendMessage_cannotConnect_isRetried() async throws {
        StubURLProtocol.script = [
            .error(URLError(.cannotConnectToHost)),
            .data(200, Self.sendResponseBody)
        ]

        let response = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})

        XCTAssertEqual(response.id, "sent-1")
        XCTAssertEqual(StubURLProtocol.requestCount, 2, "Connect failures prove the request was never delivered; retry is safe")
    }

    func testSendMessage_tlsHandshakeFailure_isRetried() async throws {
        StubURLProtocol.script = [
            .error(URLError(.secureConnectionFailed)),
            .data(200, Self.sendResponseBody)
        ]

        let response = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})

        XCTAssertEqual(response.id, "sent-1")
        XCTAssertEqual(StubURLProtocol.requestCount, 2, "A TLS handshake failure proves no application data was sent; retry is safe")
    }

    /// The system refuses to bring up a data path for these before any
    /// connection opens: roaming off (-1018), voice call on a network without
    /// simultaneous voice and data (-1019), cellular data off (-1020).
    private static let noDataPathCodes: [URLError.Code] = [
        .internationalRoamingOff,
        .callIsActive,
        .dataNotAllowed
    ]

    // Revert-check: fails if `ConnectionErrorDetector.isPreTransmissionError`
    // stops listing NSURLErrorInternationalRoamingOff / NSURLErrorCallIsActive /
    // NSURLErrorDataNotAllowed — the retry engine blocks retransmission after
    // the first attempt and the send never reaches the scripted 200.
    func testSendMessage_noDataPathRefusal_isRetriedAsPreTransmission() async throws {
        for code in Self.noDataPathCodes {
            StubURLProtocol.reset()
            client = GmailAPIClient(
                tokenManager: tokenManager,
                session: StubURLProtocol.makeSession(),
                retryClock: FakeSyncClock()
            )
            StubURLProtocol.script = [
                .error(URLError(code)),
                .data(200, Self.sendResponseBody)
            ]

            let response = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})

            XCTAssertEqual(response.id, "sent-1", "\(code.rawValue)")
            XCTAssertEqual(
                StubURLProtocol.requestCount,
                2,
                "\(code.rawValue) proves the request never left the device; retry is safe"
            )
        }
    }

    // Revert-check: fails if `ConnectionErrorDetector.isPreTransmissionError`
    // stops listing any of the three no-data-path codes — `isAmbiguousSendFailure`
    // then wraps the refusal as `ambiguousDelivery` after one attempt, and the
    // bubble reads "Delivery unknown" with no resend for a message that never
    // left the device.
    func testSendMessage_persistentNoDataPathRefusal_failsDefinitelyNotAmbiguous() async {
        for code in Self.noDataPathCodes {
            StubURLProtocol.reset()
            let retryClock = FakeSyncClock()
            client = GmailAPIClient(
                tokenManager: tokenManager,
                session: StubURLProtocol.makeSession(),
                retryClock: retryClock
            )
            StubURLProtocol.script = [.error(URLError(code))]

            do {
                _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
                XCTFail("Expected a definite failure for \(code.rawValue)")
            } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
                XCTFail("\(code.rawValue) never reached Gmail; it must not be ambiguous: \(underlying)")
            } catch let error as URLError {
                XCTAssertEqual(error.code, code)
            } catch {
                XCTFail("Unexpected error for \(code.rawValue): \(error)")
            }

            XCTAssertEqual(
                StubURLProtocol.requestCount,
                NetworkConfig.maxRetries,
                "\(code.rawValue) keeps the same bounded pre-transmission retries as -1009"
            )
            XCTAssertEqual(retryClock.sleeps.count, NetworkConfig.maxRetries - 1)
        }
    }

    func testSendMessage_definiteClientRejection_isNotAmbiguous() async {
        StubURLProtocol.script = [.status(400)]

        do {
            _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
            XCTFail("Expected definite client rejection")
        } catch is GmailMessageSendError {
            XCTFail("A 400 response proves Gmail rejected the send")
        } catch {
            // Expected ordinary API error; optimistic failure cleanup remains enabled.
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testSendMessage_rateLimited_isRetried() async throws {
        StubURLProtocol.script = [
            .status(429),
            .data(200, Self.sendResponseBody)
        ]

        let response = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})

        XCTAssertEqual(response.id, "sent-1")
        XCTAssertEqual(StubURLProtocol.requestCount, 2, "A 429 proves the request was rejected; retry is safe")
    }

    func testSendMessage_userRateLimit403_isRetried() async throws {
        StubURLProtocol.script = [
            .data(403, Self.userRateLimitBody),
            .data(200, Self.sendResponseBody)
        ]

        let response = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})

        XCTAssertEqual(response.id, "sent-1")
        XCTAssertEqual(
            StubURLProtocol.requestCount,
            2,
            "A rate-limit 403 proves the send was rejected and is safe to retry"
        )
    }

    // Revert-check: fails if `GmailAPIClient.sleepBeforeRetry()` stops throwing
    // `RetryCancelledBeforeRetransmission` on the `allowsRetransmission: false` backoff
    // path — cancellation during the 429 backoff would surface as `ambiguousDelivery` again.
    func testSendMessage_cancellationDuring429Backoff_isDefinite() async {
        installLongBackoffClient()
        StubURLProtocol.script = [
            .status(429),
            .data(200, Self.sendResponseBody)
        ]

        let task = Task {
            try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
        }

        let enteredBackoff = await waitUntil {
            await self.client.rateLimitTracker.currentCumulativeBackoff > 0
        }
        guard enteredBackoff else {
            task.cancel()
            _ = try? await task.value
            return XCTFail("Timed out waiting for the 429 backoff")
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation before retransmission")
        } catch let error as GmailAPIClient.RetryCancelledBeforeRetransmission {
            guard let apiError = error.lastFailure as? APIError,
                  case .rateLimited = apiError else {
                return XCTFail("Expected a definite rate-limit rejection, got \(error.lastFailure)")
            }
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            XCTFail("Cancellation during a definite backoff is not ambiguous: \(underlying)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    // Revert-check: fails if `GmailAPIClient.sleepBeforeRetry()` no longer covers the
    // rate-limit-403 sleep site reached via `isDefiniteRetryableRejection` — that backoff
    // follows a provably rejected send, so cancellation there must stay definite.
    func testSendMessage_cancellationDuringRateLimit403Backoff_isDefinite() async {
        let retryProbe = installLongBackoffClient()
        StubURLProtocol.script = [
            .data(403, Self.userRateLimitBody),
            .data(200, Self.sendResponseBody)
        ]

        let task = Task {
            try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
        }

        let enteredBackoff = await waitUntil {
            retryProbe.retryDecisionCount > 0
        }
        guard enteredBackoff else {
            task.cancel()
            _ = try? await task.value
            return XCTFail("Timed out waiting for the 403 backoff")
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation before retransmission")
        } catch let error as GmailAPIClient.RetryCancelledBeforeRetransmission {
            guard let apiError = error.lastFailure as? APIError,
                  case .rateLimited = apiError else {
                return XCTFail("Expected a definite rate-limit rejection, got \(error.lastFailure)")
            }
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            XCTFail("Cancellation during a definite backoff is not ambiguous: \(underlying)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    // Revert-check: fails if `GmailAPIClient.sleepBeforeRetry()` no longer covers the
    // pre-transmission connection-failure sleep site (`ConnectionErrorDetector.isPreTransmissionError`)
    // — the request never reached the wire, so cancellation there must stay definite.
    func testSendMessage_cancellationDuringPreTransmissionBackoff_isDefinite() async {
        let retryProbe = installLongBackoffClient()
        StubURLProtocol.script = [
            .error(URLError(.cannotConnectToHost)),
            .data(200, Self.sendResponseBody)
        ]

        let task = Task {
            try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
        }

        let enteredBackoff = await waitUntil {
            retryProbe.retryDecisionCount > 0
        }
        guard enteredBackoff else {
            task.cancel()
            _ = try? await task.value
            return XCTFail("Timed out waiting for the connection-failure backoff")
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation before retransmission")
        } catch let error as GmailAPIClient.RetryCancelledBeforeRetransmission {
            XCTAssertEqual((error.lastFailure as? URLError)?.code, .cannotConnectToHost)
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            XCTFail("Cancellation before a safe retransmission is not ambiguous: \(underlying)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    // Pins session configuration, not Gmail headers or CFNetwork's cache decisions.
    func testProductionSessions_keepNoURLCache() {
        let client = GmailAPIClient(tokenManager: MockTokenManager())
        XCTAssertNil(client.session.configuration.urlCache)
        XCTAssertNil(client.sendSession.configuration.urlCache)
        XCTAssertNil(client.transferSession.configuration.urlCache)
    }

    // MARK: - Offline sends fail fast and definitely

    // Revert-check: fails if `GmailAPIClient.createSendSession(basedOn:)` stops
    // turning `waitsForConnectivity` off — an offline send would again wait out
    // the resource timeout and end as an ambiguous `NSURLErrorTimedOut`.
    func testSendSession_productionClient_doesNotWaitForConnectivityButKeepsReadSettings() {
        let productionClient = GmailAPIClient(tokenManager: MockTokenManager())
        let readConfiguration = productionClient.session.configuration
        let sendConfiguration = productionClient.sendSession.configuration

        XCTAssertFalse(productionClient.sendSession === productionClient.session)
        XCTAssertFalse(sendConfiguration.waitsForConnectivity)
        XCTAssertTrue(
            readConfiguration.waitsForConnectivity,
            "Reads and sync keep riding out short connectivity gaps"
        )
        XCTAssertEqual(sendConfiguration.timeoutIntervalForRequest, readConfiguration.timeoutIntervalForRequest)
        XCTAssertEqual(sendConfiguration.requestCachePolicy, readConfiguration.requestCachePolicy)
    }

    // Revert-check: fails if `GmailAPIClient.createSendSession(basedOn:)` stops
    // setting `timeoutIntervalForResource` from `NetworkConfig.sendResourceTimeout`
    // — the send would again inherit the read session's 60 s whole-request cap,
    // and a few photos on a slow uplink would time out after the barrier into a
    // permanent "Delivery unknown".
    func testSendSession_productionClient_hasItsOwnLongerResourceTimeoutAndTheReadIdleTimeout() {
        let productionClient = GmailAPIClient(tokenManager: MockTokenManager())
        let readConfiguration = productionClient.session.configuration
        let sendConfiguration = productionClient.sendSession.configuration

        XCTAssertEqual(sendConfiguration.timeoutIntervalForResource, NetworkConfig.sendResourceTimeout)
        XCTAssertEqual(
            readConfiguration.timeoutIntervalForResource,
            NetworkConfig.resourceTimeout,
            "Reads keep their 60 s cap"
        )
        XCTAssertGreaterThan(
            sendConfiguration.timeoutIntervalForResource,
            readConfiguration.timeoutIntervalForResource
        )
        XCTAssertEqual(
            sendConfiguration.timeoutIntervalForRequest,
            readConfiguration.timeoutIntervalForRequest,
            "The idle timeout stays the stall detector"
        )
        XCTAssertLessThanOrEqual(
            NetworkConfig.sendResourceTimeout,
            300,
            "The cap sets how long a sign-out's drain of an admitted send can take; raising it is a decision, not a tweak"
        )
    }

    // MARK: - The circuit breaker never turns a definite rejection into a timeout

    // Revert-check: fails if the 401 path of `GmailAPIClient.performRetryingRequest`
    // stops recording `lastError` before its `continue` — the breaker would throw
    // `APIError.timeout`, which `sendMessage` classifies as ambiguous, so a send
    // Gmail refused would end as "Delivery unknown" instead of "Not sent".
    func testSendMessage_unauthorizedAfterAnUploadPastTheBreakerWindow_failsDefinitelyWithoutResending() async {
        // now() is read at the start, at the top of attempt 1, then at the top
        // of attempt 2: the first upload is taken to have lasted 150 s, past
        // `NetworkConfig.maxTotalRetryTime`, which the send's own resource
        // timeout now allows.
        let breakerClock = ScriptedNowClock(offsets: [0, 0, 150])
        client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: StubURLProtocol.makeSession(),
            circuitBreakerClock: breakerClock
        )
        StubURLProtocol.script = [.status(401), .data(200, Self.sendResponseBody)]

        do {
            _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
            XCTFail("Expected the breaker to stop the refreshed attempt")
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            XCTFail("A 401 proves Gmail refused the send; it must not be ambiguous: \(underlying)")
        } catch let error as APIError {
            guard case .authenticationError = error else {
                return XCTFail("Expected the 401's own error, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1, "The breaker tripped before the refreshed request")
        XCTAssertEqual(tokenManager.refreshTokenCallCount, 1)
    }

    // Revert-check: fails if the 401 path's `lastError` assignment in
    // `GmailAPIClient.performRetryingRequest` loses its
    // `!behavior.allowsRetransmission` guard — a read whose token refresh
    // succeeded would report `authenticationError`, which aborts a sync run as
    // an account-scoped failure.
    func testGetMessage_unauthorizedThenBreakerTrips_keepsReportingATimeoutNotAnAuthFailure() async {
        let breakerClock = ScriptedNowClock(offsets: [0, 0, 150])
        client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: StubURLProtocol.makeSession(),
            circuitBreakerClock: breakerClock
        )
        StubURLProtocol.script = [.status(401), .data(200, Self.messageResponseBody)]

        do {
            _ = try await client.getMessage(id: "m1")
            XCTFail("Expected the breaker to stop the refreshed attempt")
        } catch let error as APIError {
            guard case .timeout = error else {
                return XCTFail("A read keeps its old breaker error, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    // Revert-check: fails if the 429 path of `GmailAPIClient.performRetryingRequest`
    // stops recording `lastError` before it sleeps — a breaker trip at the top of
    // the next attempt would throw `APIError.timeout`, an ambiguous send outcome
    // for a request Gmail refused.
    func testSendMessage_rateLimitedThenBreakerTrips_failsDefinitelyWithoutResending() async {
        // Start, top of attempt 1, the 429 path's budget check, top of attempt 2.
        let breakerClock = ScriptedNowClock(offsets: [0, 0, 0, 150])
        client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: StubURLProtocol.makeSession(),
            retryClock: FakeSyncClock(),
            circuitBreakerClock: breakerClock
        )
        StubURLProtocol.script = [.status(429), .data(200, Self.sendResponseBody)]

        do {
            _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
            XCTFail("Expected the breaker to stop the second attempt")
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            XCTFail("A 429 proves Gmail refused the send; it must not be ambiguous: \(underlying)")
        } catch let error as APIError {
            guard case .rateLimited = error else {
                return XCTFail("Expected the 429's own error, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    // Revert-check: fails if `GmailAPIClient.sendMessage` stops passing
    // `session: sendSession` to `performRequestWithRetry` — the send would ride
    // the read session (which waits for connectivity in production), here the
    // refusing probe.
    func testSendMessage_injectedSendSession_carriesSendWhileReadsStayOnReadSession() async throws {
        ReadSessionProbeURLProtocol.reset()
        defer { ReadSessionProbeURLProtocol.reset() }
        client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: ReadSessionProbeURLProtocol.makeSession(),
            sendSession: StubURLProtocol.makeSession()
        )
        StubURLProtocol.script = [.data(200, Self.sendResponseBody)]

        let response = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})

        XCTAssertEqual(response.id, "sent-1")
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
        XCTAssertEqual(ReadSessionProbeURLProtocol.requestCount, 0)

        _ = try? await client.getMessage(id: "m1")
        XCTAssertEqual(ReadSessionProbeURLProtocol.requestCount, 1, "Reads must stay on the read session")
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    // Revert-check: fails if `ConnectionErrorDetector.isPreTransmissionError` stops
    // listing `NSURLErrorNotConnectedToInternet` — the offline failure would be
    // rethrown as `ambiguousDelivery` after one attempt ("Delivery unknown").
    // Also fails if the production retry budget for a pre-transmission failure
    // (`NetworkConfig.maxRetries` / `initialRetryDelay` / `maxRetryDelay`) grows
    // past a few seconds of backoff, or if `GmailAPIClient.sleepBeforeRetry`
    // stops sleeping through `retryClock` (no backoff would be recorded, and this
    // test would go back to burning the real backoff in wall time).
    // HONEST SCOPE: StubURLProtocol answers at once, so this cannot observe
    // URLSession waiting for connectivity; the session-configuration test above
    // pins that half. The budget is the backoff the engine requests, not a
    // wall-clock measurement: the fake clock returns at once.
    func testSendMessage_offlineAtDefaultRetryStrategy_failsDefinitelyWithinSeconds() async {
        let retryClock = FakeSyncClock()
        // No `retryStrategy:` argument: this pins the production default
        // (`NetworkRetryStrategy()`), not the short-delay strategy from setUp.
        client = GmailAPIClient(
            tokenManager: tokenManager,
            session: StubURLProtocol.makeSession(),
            retryClock: retryClock
        )
        StubURLProtocol.script = [.error(URLError(.notConnectedToInternet))]

        do {
            _ = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})
            XCTFail("Expected a definite offline failure")
        } catch GmailMessageSendError.ambiguousDelivery(let underlying) {
            XCTFail("An offline send never left the device; it must not be ambiguous: \(underlying)")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(
            StubURLProtocol.requestCount,
            NetworkConfig.maxRetries,
            "A never-transmitted send keeps its bounded pre-transmission retries"
        )
        let backoffs = retryClock.sleeps.map { TimeInterval($0) / 1_000_000_000 }
        XCTAssertEqual(
            backoffs.count,
            NetworkConfig.maxRetries - 1,
            "Every retry waits out its backoff on the injected clock"
        )
        let totalBackoff = backoffs.reduce(0, +)
        XCTAssertGreaterThan(totalBackoff, 0)
        XCTAssertLessThanOrEqual(
            totalBackoff,
            5,
            "Offline must fail in seconds, far below the \(NetworkConfig.resourceTimeout) s resource timeout"
        )
    }

    func testSendMessage_unauthorized_refreshesTokenAndRetries() async throws {
        StubURLProtocol.script = [
            .status(401),
            .data(200, Self.sendResponseBody)
        ]

        let response = try await client.sendMessage(mimeData: Data("raw".utf8), beforeTransmission: {})

        XCTAssertEqual(response.id, "sent-1")
        XCTAssertEqual(StubURLProtocol.requestCount, 2, "A 401 proves the request was rejected; refresh + retry is safe")
        XCTAssertEqual(tokenManager.refreshTokenCallCount, 1)
    }

    // MARK: - Idempotent requests keep full retry behavior

    func testGetMessage_serverError_isRetried() async throws {
        StubURLProtocol.script = [
            .status(500),
            .data(200, Self.messageResponseBody)
        ]

        let message = try await client.getMessage(id: "m1")

        XCTAssertEqual(message.id, "m1")
        XCTAssertEqual(StubURLProtocol.requestCount, 2, "Idempotent requests must keep retrying 5xx responses")
    }

    func testGetMessage_timeout_isRetried() async throws {
        StubURLProtocol.script = [
            .error(URLError(.timedOut)),
            .data(200, Self.messageResponseBody)
        ]

        let message = try await client.getMessage(id: "m1")

        XCTAssertEqual(message.id, "m1")
        XCTAssertEqual(StubURLProtocol.requestCount, 2, "Idempotent requests must keep retrying timeouts")
    }

    @discardableResult
    private func installLongBackoffClient() -> ProbedNetworkRetryStrategy {
        let retryStrategy = ProbedNetworkRetryStrategy(
            maxRetries: 3,
            initialDelay: 30,
            maxDelay: 30
        )
        client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: retryStrategy,
            session: StubURLProtocol.makeSession()
        )
        return retryStrategy
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return await condition()
    }
}
