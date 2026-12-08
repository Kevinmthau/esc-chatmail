import Foundation

// MARK: - Rate Limit Tracker

/// Tracks cumulative rate limit backoff time to prevent API exhaustion.
/// If we spend too much time in rate-limited backoff, we should stop making requests
/// temporarily rather than continuing to hammer the API.
actor RateLimitTracker {
    private var cumulativeBackoffTime: TimeInterval = 0
    private var windowStartTime: Date = Date()

    /// Maximum cumulative backoff time allowed in the window before circuit breaking
    private let maxCumulativeBackoff: TimeInterval = 120 // 2 minutes

    /// Time window for tracking cumulative backoff
    private let windowDuration: TimeInterval = 300 // 5 minutes

    /// Records time spent in rate limit backoff
    func recordBackoff(_ duration: TimeInterval) {
        resetWindowIfNeeded()
        cumulativeBackoffTime += duration
    }

    /// Returns true if we should abort due to excessive rate limiting
    func shouldAbort() -> Bool {
        resetWindowIfNeeded()
        return cumulativeBackoffTime >= maxCumulativeBackoff
    }

    /// Resets tracking after successful request
    func recordSuccess() {
        // Mitigation, not a fix: this credit-per-success accounting is
        // structurally wrong for a concurrent client — credit scales with
        // request concurrency while debit doesn't, and a success is causally
        // unrelated to 429 recovery. At the previous 30s credit, 4 interleaved
        // successes (out of 15 concurrent requests) wiped a fully tripped
        // 120s breaker. 2s keeps recovery possible on genuinely healthy
        // traffic without letting one concurrent batch erase the breaker.
        // A structural rewrite (time-decay/leaky bucket) is tracked as
        // deferred work in the performance plan (C4).
        cumulativeBackoffTime = max(0, cumulativeBackoffTime - 2)
    }

    /// Returns current cumulative backoff for monitoring
    var currentCumulativeBackoff: TimeInterval {
        cumulativeBackoffTime
    }

    private func resetWindowIfNeeded() {
        let now = Date()
        if now.timeIntervalSince(windowStartTime) >= windowDuration {
            windowStartTime = now
            cumulativeBackoffTime = 0
        }
    }
}

// MARK: - Gmail API Client

/// Client for Gmail API operations.
///
/// The client is split across multiple files for organization:
/// - `GmailAPIClient.swift` - Core infrastructure and shared helpers
/// - `GmailAPIClient+Messages.swift` - Message listing, fetching, and modification
/// - `GmailAPIClient+Labels.swift` - Profile, labels, and aliases
/// - `GmailAPIClient+History.swift` - History API with specialized error handling
/// - `GmailAPIClient+Attachments.swift` - Attachment downloading
final class GmailAPIClient: GmailAPIClientProtocol, @unchecked Sendable {
    @MainActor static let shared = GmailAPIClient(tokenManager: TokenManager.shared)

    let session: URLSession
    /// Carries only messages.send (`sendMessage`); every other read, sync, and
    /// label request stays on `session`, except a received attachment's download to a file and
    /// Developer Tools' raw fetch (`getRawMessage`), on `transferSession`. See
    /// `createSendSession(basedOn:)`.
    let sendSession: URLSession
    /// Carries only a received attachment's download to a file (`downloadAttachmentFile`), for
    /// the downloader, and Developer Tools' `format=raw` fetch (`getRawMessage`), whose answer
    /// can be tens of megabytes. See `createTransferSession(basedOn:)`.
    let transferSession: URLSession
    let tokenManager: TokenManagerProtocol
    let retryStrategy: RetryStrategy
    /// Sleep source for the retry engine's backoff waits only. The circuit
    /// breaker and time-budget checks read `circuitBreakerClock` instead, so a
    /// `FakeSyncClock` here makes backoff instant without tripping them.
    let retryClock: any SyncClock
    /// Time source for the retry engine's circuit breaker and time-budget
    /// checks (`NetworkConfig.maxTotalRetryTime`). Separate from `retryClock`
    /// so that a test can advance the breaker's time without the backoff
    /// sleeps advancing it too, and the reverse.
    let circuitBreakerClock: any SyncClock
    /// Spreads every wait the retry engine sleeps by up to a quarter, never
    /// below it (`RetryJitter`). `.system` in the app; a test pins a sample.
    let retryJitter: RetryJitter
    /// Where a read's response date goes (`ServerClockEstimate`), for the `after:` floors
    /// sync draws from Gmail's time. Never fed by messages.send.
    let serverClock: ServerClockEstimate
    /// Where messages.send writes the body it streams (`GmailMultipartSendUpload`):
    /// one file for each send, removed when the send ends.
    let sendUploadDirectory: URL

    /// Tracks cumulative rate limit backoff time to prevent API exhaustion
    let rateLimitTracker = RateLimitTracker()

    // MARK: - Initialization

    /// Initializer with injectable dependencies.
    ///
    /// When `sendSession` is nil it is derived from the resolved `session`'s
    /// configuration, so a test that injects only a `StubURLProtocol` session
    /// still routes sends through the stub, and no caller can end up with a
    /// send path that waits for connectivity by forgetting the second session.
    /// The derivation copies the **configuration only**: a delegate or
    /// delegate queue on an injected `session` (certificate pinning, auth
    /// challenges, task metrics) does not carry over, because a delegate that
    /// keys state by task identifier could not tell two sessions' tasks apart.
    /// A caller that injects a delegate-backed `session` must pass a matching
    /// `sendSession` too, or messages.send silently bypasses that delegate.
    init(
        tokenManager: TokenManagerProtocol,
        retryStrategy: RetryStrategy = NetworkRetryStrategy(),
        session: URLSession? = nil,
        sendSession: URLSession? = nil,
        transferSession: URLSession? = nil,
        retryClock: any SyncClock = SystemSyncClock(),
        circuitBreakerClock: any SyncClock = SystemSyncClock(),
        retryJitter: RetryJitter = .system,
        serverClock: ServerClockEstimate = .shared,
        sendUploadDirectory: URL = GmailMultipartSendUpload.defaultDirectory
    ) {
        self.tokenManager = tokenManager
        self.serverClock = serverClock
        self.sendUploadDirectory = sendUploadDirectory
        self.retryStrategy = retryStrategy
        self.retryClock = retryClock
        self.circuitBreakerClock = circuitBreakerClock
        self.retryJitter = retryJitter
        let resolvedSession = session ?? Self.createSession()
        self.session = resolvedSession
        self.sendSession = sendSession ?? Self.createSendSession(basedOn: resolvedSession)
        self.transferSession = transferSession ?? Self.createTransferSession(basedOn: resolvedSession)
    }

    private static func createSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = max(NetworkConfig.requestTimeout, 30.0)
        configuration.timeoutIntervalForResource = NetworkConfig.resourceTimeout
        configuration.waitsForConnectivity = true
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Gmail responses can be private yet still stored despite ignoring cached reads.
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    /// messages.send must fail fast when there is no network path. With
    /// `waitsForConnectivity = true` an offline send sat in URLSession until
    /// the 60 s resource timeout and then surfaced `NSURLErrorTimedOut`, which
    /// is (correctly) ambiguous for a non-idempotent request — so a message
    /// that never left the device ended as "Delivery unknown" with no resend.
    /// Without the wait, URLSession fails immediately with
    /// `NSURLErrorNotConnectedToInternet`, which
    /// `ConnectionErrorDetector.isPreTransmissionError` already proves was
    /// never transmitted: the retry engine gives it its bounded
    /// pre-transmission retries (about 3 s of backoff at the default
    /// strategy) and the orchestrator then retains the message as a definite
    /// "Not sent" with Edit and resend. No error classification changes here;
    /// timeouts and dropped connections stay ambiguous. Short outages are
    /// ridden out before the transmission barrier instead, by the send
    /// worker's bounded `OutboundConnectivityGate` wait, where waiting is
    /// duplicate-safe.
    ///
    /// The whole-request cap is the send's own, `NetworkConfig.sendResourceTimeout`
    /// (300 s), not the read session's 60 s: a send is one request carrying
    /// every attachment, and a few photos on a slow uplink took longer than
    /// 60 s, timed out after the barrier and ended as a permanent "Delivery
    /// unknown" for a message Gmail never received. A stalled upload is still
    /// caught by the 30 s request timeout, which is an idle timer: measured on
    /// macOS 27.2 against a throttled loopback server, an upload that kept
    /// writing ran 40 s under a 15 s request timeout, and timed out only once
    /// nothing more could be written for 15 s (not measured on iOS). The cap
    /// also sets how long a sign-out can wait: an admitted send is drain-only,
    /// and `OutboundTaskRegistry.cancelAndAwaitAll` waits for it with the
    /// auth-transition gate held, as the next chat reply to the same
    /// conversation waits for its turn. It bounds one attempt, not the send:
    /// the breaker is checked only before an attempt, so a retry (a 401, a
    /// 429 or a pre-transmission failure) just inside its 120 s can start a
    /// second attempt of up to 300 s (about
    /// 420 s in all). Never raise it without weighing that.
    ///
    /// Every other setting (the request timeout, cache policy, and any
    /// injected protocol classes) is copied from `session`;
    /// `URLSession.configuration` already returns a copy, so the read session
    /// is untouched. The delegate is not copied (see `init`). The trade-off
    /// is a separate connection pool, so the first send after launch, or
    /// after the pool has gone idle, may pay
    /// its own TCP+TLS handshake instead of reusing the sync session's warm
    /// connection; the optimistic bubble hides it, but it adds to the time
    /// until the bubble reads Delivered.
    private static func createSendSession(basedOn session: URLSession) -> URLSession {
        let configuration = session.configuration
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForResource = NetworkConfig.sendResourceTimeout
        return URLSession(configuration: configuration)
    }

    /// A received attachment's download to a file (`downloadAttachmentFile`) runs here, never
    /// on `session`, whose 60 s whole-request cap and connectivity wait are sync's contract:
    /// sync's body parts still use `getAttachment` on `session`, and its errors decide their
    /// verdicts. On the read session a large attachment on a slow link could never arrive: each
    /// attempt timed out at 60 s and began again at byte zero (architecture review 2026-11,
    /// attachments-storage-disk#2, networking#2).
    ///
    /// Derived from `session`'s configuration, as `sendSession` is, so an injected
    /// `StubURLProtocol` session keeps its protocol classes and no test reaches the network. Its
    /// idle timer is `NetworkConfig.attachmentTransferIdleTimeout` and its whole-transfer cap
    /// `attachmentTransferResourceTimeout`, one number: a resource timeout belongs to a session's
    /// configuration, so scaling it would take a session, and its connection pool, for every
    /// download. The cap scaled to an attachment's size is the downloader's, a deadline around
    /// each transfer under this one (`AttachmentTransferDeadline`). It does not wait
    /// for connectivity, so an attachment
    /// shown offline fails at once and is asked for again at its next showing. Never a
    /// background configuration: a sign-out drains every download
    /// (`AttachmentDownloader.cancelAndAwaitAllDownloads`) before it removes `Attachments`, and
    /// a background session's transfer would outlive that drain and deliver the old account's
    /// bytes after the next sign-in.
    static func createTransferSession(basedOn session: URLSession) -> URLSession {
        let configuration = session.configuration
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = NetworkConfig.attachmentTransferIdleTimeout
        configuration.timeoutIntervalForResource = NetworkConfig.attachmentTransferResourceTimeout
        return URLSession(configuration: configuration)
    }

    // MARK: - URL Building

    /// Builds a URL from an endpoint string with optional query parameters.
    /// Uses URLComponents to ensure proper escaping of special characters.
    /// - Parameters:
    ///   - endpoint: The API endpoint URL string
    ///   - queryItems: Optional array of query parameters
    /// - Returns: The constructed URL
    /// - Throws: APIError.invalidURL if the URL cannot be constructed
    nonisolated func buildURL(endpoint: String, queryItems: [URLQueryItem]? = nil) throws -> URL {
        guard var components = URLComponents(string: endpoint) else {
            throw APIError.invalidURL(endpoint)
        }
        if let queryItems = queryItems, !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw APIError.invalidURL(endpoint)
        }
        return url
    }

    // MARK: - Request Helpers

    /// Performs a simple GET request to an endpoint with optional query parameters.
    /// Consolidates the common pattern: buildURL → authenticatedRequest → performRequestWithRetry
    nonisolated func performGET<T: Decodable>(
        endpoint: String,
        queryItems: [URLQueryItem]? = nil
    ) async throws -> T {
        let url = try buildURL(endpoint: endpoint, queryItems: queryItems)
        let request = try await authenticatedRequest(url: url)
        return try await performRequestWithRetry(request, allowsRetransmission: true)
    }

    /// Creates an authenticated request with the current access token.
    nonisolated func authenticatedRequest(url: URL) async throws -> URLRequest {
        guard isValidURL(url) else {
            throw APIError.invalidURL(url.absoluteString)
        }

        var request = URLRequest(url: url)

        // Disable HTTP/3 (QUIC) to avoid connection errors
        if #available(iOS 14.5, *) {
            request.assumesHTTP3Capable = false
        }

        // The preflight's failure leaves here as an `APIError`, never a raw
        // `TokenManagerError`, which no caller classifies: see
        // `apiError(forTokenAcquisitionFailure:)`.
        let token: String
        do {
            token = try await tokenManager.getCurrentToken()
        } catch {
            throw Self.apiError(forTokenAcquisitionFailure: error)
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    /// Validates a URL for API requests.
    nonisolated func isValidURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else {
            return false
        }

        guard let host = url.host, !host.isEmpty else {
            return false
        }

        let urlString = url.absoluteString
        return !urlString.isEmpty && !urlString.contains(" ")
    }

    /// Performs a request with automatic retry handling and circuit breaker.
    ///
    /// The circuit breaker prevents indefinite waiting by:
    /// - Capping individual Retry-After delays to `NetworkConfig.maxRetryAfterSeconds`
    /// - Aborting if total elapsed time exceeds `NetworkConfig.maxTotalRetryTime`
    ///
    /// Set `allowsRetransmission` to false for non-idempotent requests (messages.send):
    /// the request is never resent after an ambiguous failure (5xx, timeout, dropped
    /// connection), because the server may have already processed it. Retries are still
    /// performed when the failure proves the request was rejected or never delivered
    /// (401 after token refresh, 429, DNS/connect failures).
    ///
    /// `allowsRetransmission` has no default, so every caller says which kind of
    /// request it makes: a read or a label change passes true, and only
    /// messages.send passes false. Defaulted, a new non-idempotent caller that
    /// left it out was retried after a 5xx or a timeout; defaulted the other way,
    /// every read would lose its retries (architecture review 2026-11,
    /// invariant-enforcement#4).
    ///
    /// `session` overrides the transport for every attempt; nil means the
    /// client's `session`. `sendMessage` passes `sendSession`, and the raw
    /// fetch (`getRawMessage`) `transferSession` for its large answer.
    /// `bodyFile`, when given, is the request's body, streamed from disk on every
    /// attempt; only `sendMessage` passes one.
    nonisolated func performRequestWithRetry<T: Decodable>(
        _ request: URLRequest,
        maxRetries: Int? = nil,
        allowsRetransmission: Bool,
        session requestSession: URLSession? = nil,
        uploadingBodyFrom bodyFile: URL? = nil
    ) async throws -> T {
        try await performRetryingRequest(
            request,
            maxRetries: maxRetries,
            session: requestSession,
            uploadingBodyFrom: bodyFile,
            behavior: GmailRetryPathBehavior(
                allowsRetransmission: allowsRetransmission,
                thrownAPIErrorsAbortImmediately: false,
                wrapsDecodingErrors: true,
                logContext: "Request"
            )
        ) { statusCode, data in
            if let statusCode {
                switch statusCode {
                case 403:
                    throw self.classifyAndLog403(from: data)

                case 404:
                    throw APIError.notFound(self.gmailErrorMessage(from: data) ?? "resource")

                case 400...499:
                    self.logClientErrorStatus(statusCode)
                    let errorMessage = self.gmailErrorMessage(from: data) ?? HTTPURLResponse.localizedString(forStatusCode: statusCode)
                    throw APIError.invalidData("Gmail API \(statusCode): \(errorMessage)")

                case 200...299 where data.isEmpty:
                    if let empty = EmptyResponse() as? T {
                        return empty
                    }

                case 200...299:
                    if let detail = self.gmailErrorDetail(from: data) {
                        throw APIError.invalidData("Gmail API error \(detail.code): \(detail.message)")
                    }

                default:
                    break
                }
            }

            // Record success to help recover from rate limiting
            await self.rateLimitTracker.recordSuccess()
            return try JSONDecoder().decode(T.self, from: data)
        }
    }

    // MARK: - Shared Retry Engine

    /// Per-path parameterization of `performRetryingRequest`. The message and
    /// history paths share one engine; these knobs hold their intentional
    /// divergences (everything else — attempt accounting, the once-only 401
    /// refresh grant, 429 pacing with capped Retry-After, 5xx backoff, and the
    /// time-budget circuit breaker — is engine-owned and identical).
    struct GmailRetryPathBehavior {
        /// Non-idempotent sends set false: the request is never resent after
        /// an ambiguous failure (5xx, timeout, dropped connection). No
        /// default, as on `performRequestWithRetry`: every path says which.
        var allowsRetransmission: Bool
        /// History aborts immediately on any APIError thrown by status
        /// handling; the message path lets `RetryStrategy.shouldRetry`
        /// mediate (so a breaker-tripped `rateLimited` keeps consuming
        /// attempts with synthetic backoff instead of aborting outright).
        var thrownAPIErrorsAbortImmediately = false
        /// The message path wraps DecodingError into APIError.decodingError
        /// when aborting; history propagates it raw.
        var wrapsDecodingErrors = false
        /// Prefix for retry-failure log lines ("Request" / "History request").
        var logContext = "Request"
    }

    /// Cancellation while waiting to retry a request whose prior attempt was
    /// definitively rejected or never transmitted. No request is in flight at
    /// this point, so non-idempotent callers must not treat it as ambiguous.
    struct RetryCancelledBeforeRetransmission: LocalizedError {
        let lastFailure: Error

        var errorDescription: String? {
            "Retry cancelled before retransmission: \(lastFailure.localizedDescription)"
        }
    }

    /// One retry engine for both Gmail request paths.
    ///
    /// `handleStatus` receives every status the engine does not own (anything
    /// other than 429/401/5xx, plus `nil` for non-HTTP responses) and either
    /// returns the decoded value or throws the path's error mapping — this is
    /// where the intentional 404 divergence lives (`notFound` for messages,
    /// `historyIdExpired` for history).
    ///
    /// Every attempt, including a retransmission after a pre-transmission
    /// failure, uses the same transport: `requestSession` when given,
    /// otherwise the client's `session`. With a `bodyFile` every attempt is an
    /// upload of that file (`URLSession.upload(for:fromFile:)`), never a data
    /// task: the request's own `httpBody` is not sent.
    ///
    /// With a `downloadFile` every attempt streams its body (`URLSession.bytes(for:)`): a 2xx's
    /// straight into `downloadFile`, 64 KB at a time, replacing what an earlier attempt left
    /// there, so a large body never passes through memory; any other status's first 64 KB into
    /// memory, which is all an error body's message needs (`classify403`, `gmailErrorMessage`),
    /// and `handleStatus` is given an empty body for a 2xx, whose bytes are the file's. Never
    /// `download(for:)`: it writes the body into URLSession's own `CFNetworkDownload_*.tmp` in the
    /// temporary directory until the attempt completes, and a process killed mid-transfer left
    /// up to the whole attachment's JSON there, account data that no sign-out, sweep or drain
    /// removed (measured on macOS 27.2: a SIGKILL left 5.9 MB). Streamed, a kill leaves only
    /// `downloadFile`, in `Attachments`, which a sign-out takes out of use whole and the orphan
    /// sweep removes after its grace period. A write to the file that fails (a full disk) ends
    /// the request at once and is never retried (`DownloadFileWriteError`). Only
    /// `downloadAttachmentFile` passes one. A body and a download file are never both given.
    nonisolated func performRetryingRequest<T>(
        _ request: URLRequest,
        maxRetries: Int? = nil,
        session requestSession: URLSession? = nil,
        uploadingBodyFrom bodyFile: URL? = nil,
        downloadingTo downloadFile: URL? = nil,
        behavior: GmailRetryPathBehavior,
        handleStatus: (Int?, Data) async throws -> T
    ) async throws -> T {
        let transport = requestSession ?? session
        // The task's limit, where it sets a lower one (`GmailRequestAttemptLimit`: a
        // background task's drain of the pending-action queue makes one attempt).
        let retries = GmailRequestAttemptLimit.attempts(requested: maxRetries ?? retryStrategy.maxRetries)
        let startTime = circuitBreakerClock.now()
        var lastError: Error?
        var retryDelay = retryStrategy.initialDelay
        var currentRequest = request
        var hasAttemptedTokenRefresh = false

        // 1-based attempt counter, incremented at the TOP of the loop body so
        // every `continue` (429/5xx/401 paths) advances it. `allowedAttempts`
        // grows by one on a successful 401 token refresh: the refresh consumed
        // that attempt's request slot, and without the grant a refresh on the
        // final attempt would exit the loop as `URLError(.unknown)` — a
        // non-retriable error — even though the new token was never tried.
        var attempt = 0
        var allowedAttempts = retries

        while attempt < allowedAttempts {
            attempt += 1

            // Circuit breaker: check if we've exceeded max total retry time
            let elapsedTime = circuitBreakerClock.now().timeIntervalSince(startTime)
            if elapsedTime >= NetworkConfig.maxTotalRetryTime {
                Log.warning("Circuit breaker triggered: exceeded max total retry time (\(NetworkConfig.maxTotalRetryTime)s)", category: .api)
                throw lastError ?? APIError.timeout
            }

            do {
                let data: Data
                let response: URLResponse
                if let bodyFile {
                    (data, response) = try await transport.upload(for: currentRequest, fromFile: bodyFile)
                } else if let downloadFile {
                    let (bytes, streamResponse) = try await transport.bytes(for: currentRequest)
                    response = streamResponse
                    let statusCode = (streamResponse as? HTTPURLResponse)?.statusCode ?? 0
                    if (200..<300).contains(statusCode) {
                        try await Self.writeStreamedBody(bytes, to: downloadFile)
                        data = Data()
                    } else {
                        data = try await Self.leadingBytes(of: bytes, maxCount: 64 * 1024)
                    }
                } else {
                    (data, response) = try await transport.data(for: currentRequest)
                }
                guard let httpResponse = response as? HTTPURLResponse else {
                    return try await handleStatus(nil, data)
                }

                switch httpResponse.statusCode {
                case 429:
                    // Respect Retry-After header if present, but cap it.
                    // The (capped) header value rides on the thrown error
                    // so outer retry owners can honor server pacing.
                    let headerRetryAfter: TimeInterval? = httpResponse
                        .value(forHTTPHeaderField: "Retry-After")
                        .flatMap(TimeInterval.init)
                        .map { min($0, NetworkConfig.maxRetryAfterSeconds) }

                    let delay: TimeInterval
                    if let headerRetryAfter {
                        Log.warning("Rate limited, Retry-After requests \(headerRetryAfter)s (capped)", category: .api)
                        delay = headerRetryAfter
                    } else {
                        delay = retryDelay * 2
                        Log.warning("Rate limited, using exponential backoff: \(delay) seconds", category: .api)
                    }
                    // What is slept: the delay plus jitter, never less, so a
                    // Retry-After stays the floor (architecture review 2026-11,
                    // networking#5). The budget check and the tracker read it;
                    // the next backoff doubles from `delay`, so jitter never
                    // compounds.
                    let sleptDelay = retryJitter.spread(delay)

                    // Breaker/budget checks precede recordBackoff so only
                    // delays actually slept are recorded — otherwise N
                    // concurrent 429s at maxRetries 1 would trip the 120s
                    // breaker without anyone waiting at all.
                    if await rateLimitTracker.shouldAbort() {
                        Log.warning("Circuit breaker: excessive cumulative rate limiting, aborting", category: .api)
                        throw APIError.rateLimited(retryAfter: headerRetryAfter)
                    }

                    // Check if delay would exceed remaining time budget
                    let remainingTime = NetworkConfig.maxTotalRetryTime - circuitBreakerClock.now().timeIntervalSince(startTime)
                    if sleptDelay > remainingTime {
                        Log.warning("Circuit breaker: delay (\(sleptDelay)s) exceeds remaining time budget (\(remainingTime)s)", category: .api)
                        throw APIError.rateLimited(retryAfter: headerRetryAfter)
                    }

                    if attempt >= allowedAttempts {
                        throw APIError.rateLimited(retryAfter: headerRetryAfter)
                    }

                    // Recorded so that a breaker trip at the top of the
                    // loop reports the rejection, not `APIError.timeout`
                    // (see the 401 path).
                    lastError = lastError ?? APIError.rateLimited(retryAfter: headerRetryAfter)
                    await rateLimitTracker.recordBackoff(sleptDelay)
                    try await sleepBeforeRetry(
                        delay: sleptDelay,
                        behavior: behavior,
                        lastFailure: APIError.rateLimited(retryAfter: headerRetryAfter)
                    )
                    retryDelay = min(delay * 2, retryStrategy.maxDelay)
                    continue

                case 500...599:
                    Log.warning("Server error \(httpResponse.statusCode), attempt \(attempt)/\(allowedAttempts)", category: .api)
                    // A 5xx is ambiguous for non-idempotent requests: the server may
                    // have processed the request before failing. Never resend.
                    if behavior.allowsRetransmission, attempt < allowedAttempts {
                        let sleptDelay = retryJitter.spread(retryDelay)
                        // Check time budget before sleeping
                        let remainingTime = NetworkConfig.maxTotalRetryTime - circuitBreakerClock.now().timeIntervalSince(startTime)
                        if sleptDelay > remainingTime {
                            Log.warning("Circuit breaker: retry delay exceeds remaining time budget", category: .api)
                            throw APIError.serverError(httpResponse.statusCode)
                        }
                        try await sleepBeforeRetry(
                            delay: sleptDelay,
                            behavior: behavior,
                            lastFailure: APIError.serverError(httpResponse.statusCode)
                        )
                        retryDelay = min(retryDelay * 2, retryStrategy.maxDelay)
                        continue
                    }
                    throw APIError.serverError(httpResponse.statusCode)

                case 401:
                    // Attempt reactive token refresh on 401
                    // Only retry once to avoid infinite loops if refresh also fails
                    if !hasAttemptedTokenRefresh {
                        hasAttemptedTokenRefresh = true
                        Log.info("Received 401, attempting token refresh", category: .api)
                        // The bearer this attempt sent, which Gmail has just
                        // rejected. Passed down so that a refresh which hands
                        // it back is not taken for a new token: GoogleSignIn's
                        // refresh asks Google only by the device's clock, and
                        // with the clock set back it returned this token, so
                        // every request drew two 401s until the token's real
                        // expiry (architecture review 2026-11,
                        // `gap-wall-clock-time#2`). Every request here is
                        // built by `authenticatedRequest`, so there is always
                        // one; without it any fresh token answers.
                        let rejectedToken = Self.bearerToken(of: currentRequest) ?? ""
                        let newToken: String
                        do {
                            newToken = try await tokenManager.refreshToken(rejecting: rejectedToken)
                        } catch TokenManagerError.invalidCredentials {
                            Log.error("Refresh token revoked, user must re-authenticate", category: .api)
                            throw APIError.credentialsRevoked
                        } catch let cancellation as CancellationError
                                    where behavior.allowsRetransmission && Task.isCancelled {
                            // The caller was cancelled while it waited for the
                            // refresh, which no longer holds it to the end
                            // (`TokenManager.awaitRefresh`, architecture review
                            // 2026-11, networking#4): a read says so, as the
                            // preflight does (`apiError(forTokenAcquisitionFailure:)`),
                            // so a cancelled sync is not an authentication
                            // failure. Never a send: its 401 proves Gmail
                            // refused it, and as a cancellation it would be
                            // ambiguous, "Delivery unknown" for mail never sent.
                            // Keyed on the caller's cancellation: a retired
                            // generation's `CancellationError`, with the caller
                            // still running (a sign-out mid-refresh), stays
                            // `authenticationError` below.
                            throw cancellation
                        } catch {
                            Log.error("Token refresh failed during 401 recovery: \(error: error)", category: .api)
                            throw APIError.authenticationError
                        }
                        // Even a forced refresh can come back with the token
                        // Gmail refused; sending it again could only draw the
                        // same 401, so this attempt's rejection stands.
                        guard newToken != rejectedToken else {
                            Log.warning("Token refresh after 401 returned the rejected token; not resending", category: .api)
                            throw APIError.authenticationError
                        }
                        // Update request with refreshed token
                        currentRequest.setValue("Bearer \(newToken)", forHTTPHeaderField: "Authorization")
                        // The refresh consumed this attempt; grant one more so
                        // the refreshed token always gets its request (bounded:
                        // hasAttemptedTokenRefresh makes this once-only, and a
                        // forced refresh is inside that one round, never a
                        // second refresh-and-resend for messages.send).
                        allowedAttempts += 1
                        // A 401 proves the server rejected this attempt.
                        // Recorded so that, if the breaker trips before
                        // the refreshed request goes out, it throws that
                        // definite rejection and not `APIError.timeout`:
                        // a send's first attempt can now outlast the
                        // breaker's 120 s by itself (`sendResourceTimeout`),
                        // and `sendMessage` classifies a timeout as
                        // ambiguous, so a send Gmail refused ended as
                        // "Delivery unknown" instead of "Not sent". Only
                        // for a request that may not be retransmitted: a
                        // read whose refresh succeeded keeps reporting what
                        // it reported before, because `authenticationError`
                        // aborts a sync run and parks the pending-action
                        // queue as if the credentials had failed.
                        if !behavior.allowsRetransmission {
                            lastError = lastError ?? APIError.authenticationError
                        }
                        continue
                    }
                    throw APIError.authenticationError

                default:
                    // Gmail's time, for sync's `after:` floors (`ServerClockEstimate`).
                    // Only a request that may be retransmitted, so never messages.send:
                    // its outcome classification is a duplicate-send hazard, and nothing
                    // on that path may depend on a header. Recording never throws.
                    if behavior.allowsRetransmission, (200..<300).contains(httpResponse.statusCode) {
                        serverClock.recordResponseDate(
                            httpDateHeader: httpResponse.value(forHTTPHeaderField: "Date")
                        )
                    }
                    return try await handleStatus(httpResponse.statusCode, data)
                }

            } catch {
                if behavior.thrownAPIErrorsAbortImmediately, let apiError = error as? APIError {
                    throw apiError
                }
                // The download's own file could not be written (a full disk): no attempt can
                // write it either, and the caller classifies the cause.
                if let writeFailure = error as? DownloadFileWriteError {
                    throw writeFailure.underlying
                }

                lastError = error
                if Self.isCancellationOfTheAttempt(error) {
                    Log.info("\(behavior.logContext) was cancelled (attempt \(attempt)/\(allowedAttempts))", category: .api)
                } else {
                    Log.error("\(unredacted: behavior.logContext) failed (attempt \(attempt)/\(allowedAttempts)): \(error: error)", category: .api)
                }

                // Non-idempotent requests may only be resent when a response proves the
                // server rejected them (rate limiting), or when transport proves they
                // never reached it (DNS/connect/TLS failures). Timeouts and dropped
                // connections are ambiguous — the send may have gone through.
                let isDefiniteRetryableRejection = (error as? APIError)?.isDefiniteRetryableRejection == true
                let blocksRetransmission = !behavior.allowsRetransmission
                    && !isDefiniteRetryableRejection
                    && !ConnectionErrorDetector.isPreTransmissionError(error)
                if blocksRetransmission || !retryStrategy.shouldRetry(error: error, attempt: attempt - 1) {
                    if behavior.wrapsDecodingErrors, error is DecodingError {
                        throw APIError.decodingError(error)
                    }
                    throw error
                }

                if attempt < allowedAttempts {
                    if attempt == 1, behavior.allowsRetransmission,
                       requestSession == nil, bodyFile == nil, downloadFile == nil,
                       (currentRequest.httpMethod ?? "GET") == "GET",
                       (error as? URLError)?.code == .networkConnectionLost {
                        try Task.checkCancellation()
                        Log.info("Retrying at once after a dropped connection", category: .api)
                        continue
                    }
                    // Other retried errors, including Gmail's rate-limit 403,
                    // wait their backoff plus jitter.
                    let sleptDelay = retryJitter.spread(retryDelay)
                    // Check time budget before sleeping
                    let remainingTime = NetworkConfig.maxTotalRetryTime - circuitBreakerClock.now().timeIntervalSince(startTime)
                    if sleptDelay > remainingTime {
                        Log.warning("Circuit breaker: retry delay exceeds remaining time budget", category: .api)
                        throw lastError ?? URLError(.timedOut)
                    }
                    Log.info("Retrying in \(sleptDelay) seconds...", category: .api)
                    try await sleepBeforeRetry(
                        delay: sleptDelay,
                        behavior: behavior,
                        lastFailure: error
                    )
                    retryDelay = min(retryDelay * 2, retryStrategy.maxDelay)
                }
            }
        }

        throw lastError ?? URLError(.unknown)
    }

    /// A failed write of a streamed body to its file, told apart from the transfer's own errors
    /// so the engine does not retry it.
    struct DownloadFileWriteError: Error {
        let underlying: Error
    }

    /// Streams a 2xx body into `destination`, a new file that replaces an earlier attempt's,
    /// 64 KB at a time. Errors of the stream (a dropped connection, cancellation) pass as they
    /// are; errors of the file are `DownloadFileWriteError`.
    private nonisolated static func writeStreamedBody(_ bytes: URLSession.AsyncBytes, to destination: URL) async throws {
        let output: FileHandle
        do {
            try Data().write(to: destination)
            output = try FileHandle(forWritingTo: destination)
        } catch {
            throw DownloadFileWriteError(underlying: error)
        }
        defer { try? output.close() }
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                do { try output.write(contentsOf: buffer) } catch { throw DownloadFileWriteError(underlying: error) }
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            do { try output.write(contentsOf: buffer) } catch { throw DownloadFileWriteError(underlying: error) }
        }
    }

    /// At most `maxCount` bytes from the start of an error body.
    private nonisolated static func leadingBytes(of bytes: URLSession.AsyncBytes, maxCount: Int) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= maxCount { break }
        }
        return data
    }

    private nonisolated func sleepBeforeRetry(
        delay: TimeInterval,
        behavior: GmailRetryPathBehavior,
        lastFailure: Error
    ) async throws {
        do {
            try await retryClock.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        } catch is CancellationError {
            guard !behavior.allowsRetransmission else {
                throw CancellationError()
            }
            throw RetryCancelledBeforeRetransmission(lastFailure: lastFailure)
        }
    }

    /// Gmail uses 403 for both retryable rate limiting and terminal
    /// policy/scope failures; the nested `errors[].reason` disambiguates.
    /// See https://developers.google.com/workspace/gmail/api/guides/handle-errors
    /// `classify403(from:)`, and the status logged where it is thrown: the thrown error's message
    /// is never logged, and its case alone does not say which 4xx it was (architecture review
    /// 2026-11, observability-errors#4). A 403 Gmail names a rate limit is not logged here:
    /// the retry engine retries it, and logs each attempt with its case, so a line here would
    /// be one per attempt. Every other 403 is thrown once per request.
    nonisolated func classifyAndLog403(from data: Data) -> APIError {
        let error = classify403(from: data)
        if case .rateLimited = error {
            return error
        }
        logClientErrorStatus(403)
        return error
    }

    /// The status of a 4xx thrown as an error that carries it only in its message, which is
    /// never logged. Called once per request: these statuses are not retried.
    nonisolated func logClientErrorStatus(_ statusCode: Int) {
        Log.warning("Gmail API returned HTTP \(statusCode)", category: .api)
    }

    nonisolated func classify403(from data: Data) -> APIError {
        let message = gmailErrorMessage(from: data) ?? "Missing required OAuth permissions"
        switch gmailErrorDetail(from: data)?.primaryReason {
        case "rateLimitExceeded", "userRateLimitExceeded":
            return .rateLimited(retryAfter: nil)
        case "dailyLimitExceeded", "quotaExceeded":
            return .quotaExhausted(message)
        default:
            // Policy/scope failures (insufficientPermissions, domainPolicy,
            // accessNotConfigured, …) and reason-less bodies stay terminal.
            return .invalidData("Gmail API 403: \(message)")
        }
    }

    /// The token preflight's failure as the account-scoped `APIError` the
    /// callers classify. `authenticatedRequest` runs ahead of every request,
    /// and until 2026-11 it let `TokenManagerError` out raw: only the 401
    /// branch mapped to `APIError`, so a refresh token revoked and found by
    /// the proactive refresh (the cached token within five minutes of expiry)
    /// was no `isAccountScopedSyncAbort`. `MessageFetcher` bucketed the IDs it
    /// was fetching as permanently failed, which staged deferred rows and an
    /// escape-hatch strike, and `PendingActionProcessor` spent one unit of the
    /// head's budget where `.credentialsRevoked` parks the queue until
    /// `authenticationDidRecover` (architecture review 2026-11, `networking#3`;
    /// the first step of `concurrency-model#1`).
    ///
    /// `invalidCredentials` is `.credentialsRevoked`: `TokenManager` has already
    /// published `requireReauthentication`, so the parked queue is released by
    /// the sign-in that follows. Every other failure (`noValidToken`,
    /// `tokenExpired`, `refreshFailed`, `networkUnavailable`,
    /// `refreshedIDTokenRefused`, an unknown error) is `.authenticationError`:
    /// an account-scoped abort that sync records no verdicts for, and that the
    /// pending-action queue retries behind its bounded authentication timer,
    /// never a park, because nothing has asked the user to sign in again. Not
    /// `.networkError`: `MessageFetcher` would run the refresh again on each of
    /// its retry passes and still stage per-message failures. A
    /// `CancellationError` (a refresh whose epoch a sign-out retired) passes
    /// through unchanged, and so does an `APIError`. Mapped here, at the
    /// client's boundary, never inside `TokenManager`: its errors are its own
    /// contract (`GoogleTokenRefresher` throws them, and a retired generation is
    /// a `CancellationError` that must stay one), and the client is where
    /// `APIError` is the language every caller classifies. Nothing else consumes
    /// `TokenManagerError`: the other callers of `getCurrentToken`
    /// (`WebKitPrewarmer`, `ChatViewModel`) catch generically or `try?`.
    /// The 401 branch of `performRetryingRequest` keeps its own mapping, which
    /// passes a cancellation through only for a request that may be retransmitted
    /// (`allowsRetransmission`: the reads and label changes) whose caller was
    /// cancelled while it waited for the refresh (since PR 583), never for a
    /// send: a `CancellationError` there would reach `isAmbiguousSendFailure`,
    /// and a send Gmail refused with 401 would show as "Delivery unknown". A
    /// retired generation's `CancellationError` with the caller still running is
    /// `.authenticationError` there, whatever the request.
    nonisolated static func apiError(forTokenAcquisitionFailure error: Error) -> Error {
        if error is CancellationError || error is APIError {
            return error
        }
        if case .invalidCredentials? = error as? TokenManagerError {
            return APIError.credentialsRevoked
        }
        return APIError.authenticationError
    }

    /// Whether an error thrown inside an attempt of `performRetryingRequest` is
    /// the request's cancellation, not a failure of it: a `CancellationError`
    /// (the caller's, or the token wait it left on the 401 branch), URLSession's
    /// `URLError(.cancelled)` for a request cancelled in flight, or
    /// `RetryCancelledBeforeRetransmission`, a send whose wait after a 429 was
    /// cancelled. Such an attempt is logged at info: until 2026-11-29 it was
    /// logged at error as "failed", which says something went wrong where
    /// nothing had (architecture review 2026-11, networking#4). Only the log:
    /// what the engine does with the error is unchanged.
    nonisolated static func isCancellationOfTheAttempt(_ error: Error) -> Bool {
        error is CancellationError
            || error is RetryCancelledBeforeRetransmission
            || (error as? URLError)?.code == .cancelled
    }

    /// The access token a request carries, as `authenticatedRequest` and the
    /// 401 branch write it (`Bearer <token>`); nil for a request with no
    /// bearer.
    nonisolated static func bearerToken(of request: URLRequest) -> String? {
        let prefix = "Bearer "
        guard let value = request.value(forHTTPHeaderField: "Authorization"),
              value.hasPrefix(prefix) else {
            return nil
        }
        return String(value.dropFirst(prefix.count))
    }

    private nonisolated func gmailErrorDetail(from data: Data) -> GmailErrorResponse.GmailErrorDetail? {
        guard !data.isEmpty else { return nil }
        return (try? JSONDecoder().decode(GmailErrorResponse.self, from: data))?.error
    }

    nonisolated func gmailErrorMessage(from data: Data) -> String? {
        if let detail = gmailErrorDetail(from: data) {
            if let status = detail.status, !status.isEmpty {
                return "\(detail.message) (\(status))"
            }
            return detail.message
        }

        guard let body = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !body.isEmpty else {
            return nil
        }

        // Keep fallback bodies short to avoid log/UI spam.
        return String(body.prefix(300))
    }
}
