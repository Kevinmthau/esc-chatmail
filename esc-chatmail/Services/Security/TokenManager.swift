import Foundation
import GoogleSignIn
import Combine

/// What a refresh was started for, which decides who may join it.
enum TokenRefreshPurpose: Equatable, Sendable {
    /// Any token that is fresh by the device's clock: `getCurrentToken`'s
    /// refresh of a token that is missing or about to expire.
    case freshToken
    /// A token other than this one, which Gmail has just answered with 401
    /// (`TokenManager.refreshToken(rejecting:)`). Its refresh asks Google
    /// again, past GoogleSignIn's device-clock check, when GoogleSignIn hands
    /// back this very token.
    case replacing(rejectedAccessToken: String)
}

struct TokenRefreshTaskHandle: Sendable {
    let id: UUID
    let purpose: TokenRefreshPurpose
    let task: Task<String, Error>
}

/// How a caller's wait for a refresh ended (`TokenManager.awaitRefresh`).
private enum TokenRefreshWait: Sendable {
    case settled(Result<String, Error>)
    case pastDeadline
    case cancelled
}

actor TokenRefreshCoordinator {
    private struct Entry {
        let generation: UInt64
        let handle: TokenRefreshTaskHandle
    }

    private var currentEntry: Entry?
    private var latestGeneration: UInt64?

    func getOrCreateTask(
        forGeneration generation: UInt64,
        factory: () -> Task<String, Error>
    ) -> TokenRefreshTaskHandle {
        getOrCreateTask(forGeneration: generation, purpose: .freshToken, factory: factory)
    }

    /// Single-flight per generation. A caller joins the generation's refresh
    /// in flight whatever it was started for, unless `joinsOnlySamePurpose`
    /// is set, when it joins only a refresh started for the same purpose and
    /// otherwise starts its own in the entry's place. That is the second look
    /// of `refreshToken(rejecting:)`: a `.freshToken` refresh it joined first
    /// handed back the rejected token, and joining it again would hand that
    /// token back again.
    func getOrCreateTask(
        forGeneration generation: UInt64,
        purpose: TokenRefreshPurpose,
        joinsOnlySamePurpose: Bool = false,
        factory: () -> Task<String, Error>
    ) -> TokenRefreshTaskHandle {
        if let latestGeneration {
            if generation < latestGeneration {
                // A caller can snapshot an old generation, suspend before
                // reaching this actor, then arrive after a replacement
                // account has installed its task. Never let that stale caller
                // evict the newer single-flight entry.
                return TokenRefreshTaskHandle(
                    id: UUID(),
                    purpose: purpose,
                    task: Task { throw CancellationError() }
                )
            }

            if generation == latestGeneration,
               let currentEntry,
               !joinsOnlySamePurpose || currentEntry.handle.purpose == purpose {
                return currentEntry.handle
            }
        }

        let handle = TokenRefreshTaskHandle(id: UUID(), purpose: purpose, task: factory())
        latestGeneration = generation
        currentEntry = Entry(generation: generation, handle: handle)
        return handle
    }

    /// Returns true only when this handle still owns the active generation.
    func clearTask(id: UUID) -> Bool {
        guard currentEntry?.handle.id == id else { return false }
        currentEntry = nil
        return true
    }
}

// MARK: - Token Manager Error

enum TokenManagerError: LocalizedError {
    case noValidToken
    case refreshFailed(Error)
    case networkUnavailable
    case rateLimitExceeded
    case invalidCredentials
    case tokenExpired
    /// Google answered a token refresh, GoogleSignIn's own or the forced one,
    /// but AppAuth refused the ID token in that answer
    /// (`OIDErrorCodeIDTokenFailedValidationError`, -15): above all because
    /// its issue time is more than 600 s from the device's clock, or its
    /// expiry has passed by that clock (a clock set ahead). Not
    /// `refreshFailed`, which is retried: asking again cannot change the
    /// device's clock, so it cost three token requests for nothing. Not
    /// `invalidCredentials` either: the grant is fine, and nothing may ask
    /// the user to sign in again or clear the credentials for it. The client
    /// maps it to `APIError.authenticationError`, as before, at a request's
    /// token preflight and on a 401 (`GoogleTokenRefreshFailure`;
    /// architecture review 2026-11, `gap-wall-clock-time#2`).
    case refreshedIDTokenRefused(Error)

    var errorDescription: String? {
        switch self {
        case .noValidToken:
            return "No valid authentication token available"
        case .refreshFailed(let error):
            return "Failed to refresh token: \(error.localizedDescription)"
        case .networkUnavailable:
            return "Network connection unavailable"
        case .rateLimitExceeded:
            return "Rate limit exceeded. Please try again later"
        case .invalidCredentials:
            return "Invalid credentials. Please sign in again"
        case .tokenExpired:
            return "Authentication token has expired"
        case .refreshedIDTokenRefused(let error):
            return "The refreshed sign-in token was refused: \(error.localizedDescription)"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .noValidToken, .invalidCredentials, .tokenExpired:
            return "Please sign in again to continue"
        case .refreshFailed:
            return "Check your internet connection and try again"
        case .networkUnavailable:
            return "Please check your internet connection"
        case .rateLimitExceeded:
            return "Wait a few minutes before trying again"
        case .refreshedIDTokenRefused:
            return "Check that the device's date and time are set automatically"
        }
    }
}

// MARK: - Token Manager Protocol

protocol TokenManagerProtocol: Sendable {
    func getCurrentToken() async throws -> String
    func refreshToken() async throws -> String
    /// A token to send in place of `rejectedAccessToken`, which Gmail has
    /// just answered with 401: the cached one where another refresh already
    /// replaced it, else a refresh that asks Google past GoogleSignIn's
    /// device-clock check when GoogleSignIn hands back the rejected token.
    /// Required, with no default: one that forwarded to `refreshToken()`
    /// would bring back the outage it exists for (architecture review
    /// 2026-11, `gap-wall-clock-time#2`).
    func refreshToken(rejecting rejectedAccessToken: String) async throws -> String
    /// Makes a session's access token the one requests are given: the token a
    /// restore or an interactive sign-in got from GoogleSignIn. In memory only,
    /// and it retires every refresh begun under the previous credentials.
    /// Nothing of it is written to the keychain: GoogleSignIn's own keychain
    /// item is what a later launch restores from, and until 2026-11-28 each
    /// launch rewrote the app's copies of both tokens, of which only the
    /// access token was ever read, and only by a cold cache that a restore
    /// had already filled (architecture review 2026-11, `account-boundary-auth#4`).
    func adoptTokens(access: String, expirationDate: Date)
    func clearTokens() throws
    func isAuthenticated() -> Bool
}

// MARK: - Token Manager Implementation

/// TokenManager uses @unchecked Sendable because:
/// - All @Published properties are explicitly @MainActor isolated
/// - Internal coordination uses a dedicated actor (TokenRefreshCoordinator)
/// - Nonisolated methods are carefully designed to not access mutable state directly
/// - ObservableObject pattern requires class semantics with Sendable conformance
final class TokenManager: ObservableObject, TokenManagerProtocol, @unchecked Sendable {
    @MainActor static let shared: TokenManager = TokenManager()

    @MainActor @Published var isRefreshing = false
    @MainActor @Published var lastRefreshError: Error?

    let keychainService: KeychainServiceProtocol
    private let authSession: AuthSession
    private let refreshCoordinator = TokenRefreshCoordinator()
    let tokenRefresher: TokenRefresherProtocol

    // Token refresh configuration
    let maxRetryAttempts = 3
    /// How long a caller waits for a refresh in flight before it stops waiting
    /// (`awaitRefresh`): 15 s in the app. The refresh goes on, for the callers
    /// after it.
    let refreshWaitDeadline: TimeInterval
    /// The pause between a refresh's attempts; a test replaces it. It ends
    /// with its refresh when the epoch retires (`takeRefreshesRetiredByTheEpoch`).
    let refreshRetrySleep: @Sendable (UInt64) async throws -> Void

    // MARK: - In-memory token cache

    /// Validated (token, expiry) pair for the request fast path.
    private struct CachedToken {
        let accessToken: String
        let expirationDate: Date

        var isExpiringSoon: Bool {
            // GoogleSignIn returns its existing token until it is within 60 seconds of expiry.
            Date().addingTimeInterval(60) >= expirationDate
        }
    }

    /// The access token requests are given, and the only copy of it the app
    /// keeps: a restore or a sign-in adopts the token GoogleSignIn handed it
    /// (`adoptTokens`), each refresh replaces it, and a sign-out clears it.
    /// Across launches GoogleSignIn's own keychain item holds the session,
    /// and a restore runs before anything asks for a token. Lock-protected so
    /// getCurrentToken serves requests without a keychain round-trip or a
    /// MainActor hop.
    ///
    /// Writer discipline (sign-out consistency):
    /// - The lock guards the cached pair, a sign-out epoch, AND the deletes of
    ///   the token items earlier builds wrote (clearTokens, and the first
    ///   ungated adopt in a process), so no writer's keychain operation
    ///   interleaves with another's.
    /// - BOTH writers bump the epoch under the lock: clearTokens always, and
    ///   the ungated adoptTokens (sign-in/restore via
    ///   persistSessionForBackgroundAccess) so in-flight refreshes for the
    ///   prior credentials cancel instead of publishing. Cache populates are
    ///   epoch-gated: refreshToken() and refreshToken(rejecting:) snapshot
    ///   the epoch before entering the coordinator and pass it into
    ///   performTokenRefresh's network calls (the forced refresh's included),
    ///   so a token obtained under a generation that a sign-out or replacement
    ///   sign-in has since retired is dropped instead of cached.
    private let cacheLock = NSLock()
    private var _cachedToken: CachedToken?
    private var _cacheEpoch: UInt64 = 0
    /// Whether this process has deleted the token items earlier builds
    /// wrote (`KeychainService.Key.googleAccessToken`, `.googleRefreshToken`).
    /// Read and set under `cacheLock`. Per process, not per install: a launch
    /// after a downgrade to a build that wrote them removes them again.
    private var _legacyTokenItemsRemoved = false
    /// Every refresh task in flight, with the generation it was started for.
    /// Read and changed under `cacheLock`. Each epoch bump takes the ones of
    /// the generation it retired and cancels them
    /// (`takeRefreshesRetiredByTheEpoch`).
    private var _refreshesInFlight: [UUID: (generation: UInt64, task: Task<String, Error>)] = [:]

    private func cachedToken() -> CachedToken? {
        cacheLock.withLock { _cachedToken }
    }

    /// Non-private so the refresh extension (TokenManager+Refresh) can
    /// snapshot the sign-out generation before its network call.
    func cacheEpoch() -> UInt64 {
        cacheLock.withLock { _cacheEpoch }
    }

    func cacheEpochMatches(_ epoch: UInt64) -> Bool {
        cacheLock.withLock { _cacheEpoch == epoch }
    }

    /// The cached token, where it is not `rejectedAccessToken` and its
    /// device-clock expiry is not near: another 401's refresh has already
    /// replaced the token this caller sent, and asking Google again would
    /// cost a token request for nothing. Non-private so the refresh
    /// extension asks it again as its task starts, with its generation: a
    /// refresh whose generation was retired is answered with nothing here
    /// (and then cancelled), never with the replacement session's token.
    func cachedReplacement(
        for rejectedAccessToken: String,
        ifCacheEpochMatches epoch: UInt64? = nil
    ) -> String? {
        cacheLock.withLock {
            if let epoch, _cacheEpoch != epoch {
                return nil
            }
            guard let cached = _cachedToken,
                  cached.accessToken != rejectedAccessToken,
                  !cached.isExpiringSoon else {
                return nil
            }
            return cached.accessToken
        }
    }

    // MARK: - Initialization

    init(keychainService: KeychainServiceProtocol,
         authSession: AuthSession,
         tokenRefresher: TokenRefresherProtocol? = nil,
         refreshWaitDeadline: TimeInterval = 15,
         refreshRetrySleep: @escaping @Sendable (UInt64) async throws -> Void = { nanoseconds in
             try await Task.sleep(nanoseconds: nanoseconds)
         }) {
        self.keychainService = keychainService
        self.authSession = authSession
        self.tokenRefresher = tokenRefresher ?? GoogleTokenRefresher(authSession: authSession)
        self.refreshWaitDeadline = refreshWaitDeadline
        self.refreshRetrySleep = refreshRetrySleep
    }

    @MainActor
    convenience init() {
        self.init(keychainService: KeychainService.shared, authSession: .shared)
    }

    // MARK: - Public Methods

    nonisolated func getCurrentToken() async throws -> String {
        // Fast path: validated in-memory (token, expiry) — no keychain read,
        // no MainActor hop.
        if let cached = cachedToken(), !cached.isExpiringSoon {
            return cached.accessToken
        }

        // Expired, expiring soon, or none adopted: refresh, which asks
        // GoogleSignIn for the session's token. There is no keychain copy to
        // read first: the cache was the only reader of the item earlier builds
        // wrote, and a restore had always filled the cache with the same token
        // before anything asked (architecture review 2026-11,
        // `account-boundary-auth#4`).
        return try await refreshToken()
    }

    nonisolated func refreshToken() async throws -> String {
        // Refreshes are single-flight only within one credential generation.
        // A replacement sign-in must never join the retired account's task.
        let generation = cacheEpoch()
        let handle = await refreshCoordinator.getOrCreateTask(
            forGeneration: generation,
            purpose: .freshToken
        ) { [weak self] in
            self?.makeRefreshTask(forGeneration: generation, rejecting: nil)
                ?? Task<String, Error> { throw TokenManagerError.noValidToken }
        }
        return try await awaitRefresh(handle)
    }

    /// The 401 path's refresh (architecture review 2026-11,
    /// `gap-wall-clock-time#2`). `refreshToken()` goes through
    /// `GIDGoogleUser.refreshTokensIfNeeded`, which asks Google only when the
    /// access token's device-clock expiry (or the ID token's `exp`) is within
    /// 60 s, so with the clock set back it handed back the very token Gmail
    /// had rejected, and every request drew two 401s and failed as
    /// `authenticationError` until the token's real expiry passed.
    ///
    /// Three answers, cheapest first. A cached token other than the rejected
    /// one, fresh by the device's clock, is returned at once: another 401
    /// already replaced it. Otherwise this joins the generation's refresh in
    /// flight, whatever it was started for, or starts one for this token
    /// (`TokenRefreshPurpose.replacing`), whose task asks GoogleSignIn and
    /// then, if GoogleSignIn handed back the rejected token, forces a refresh
    /// (`performTokenRefresh`). So a burst of 401s on one token sends one token
    /// request. A refresh it joined that was not started for this token may
    /// hand the rejected token back (a `.freshToken` refresh of the same
    /// stale token); then, and only then, it looks once more and joins only a
    /// refresh for this token, or starts one. The token is adopted only
    /// through the epoch-gated adoption, so a sign-out during either look is a
    /// `CancellationError` like any retired refresh. The result can still be
    /// the rejected token, if Google itself handed it back; the caller decides
    /// what that means (`GmailAPIClient` sends nothing more).
    nonisolated func refreshToken(rejecting rejectedAccessToken: String) async throws -> String {
        if let replacement = cachedReplacement(for: rejectedAccessToken) {
            return replacement
        }

        let generation = cacheEpoch()
        let purpose = TokenRefreshPurpose.replacing(rejectedAccessToken: rejectedAccessToken)
        let joined = await refreshCoordinator.getOrCreateTask(
            forGeneration: generation,
            purpose: purpose
        ) { [weak self] in
            self?.makeRefreshTask(forGeneration: generation, rejecting: rejectedAccessToken)
                ?? Task<String, Error> { throw TokenManagerError.noValidToken }
        }
        let token = try await awaitRefresh(joined)
        guard token == rejectedAccessToken, joined.purpose != purpose else {
            return token
        }

        Log.info("A refresh joined after a 401 returned the rejected token; forcing one", category: .auth)
        let forcing = await refreshCoordinator.getOrCreateTask(
            forGeneration: generation,
            purpose: purpose,
            joinsOnlySamePurpose: true
        ) { [weak self] in
            self?.makeRefreshTask(forGeneration: generation, rejecting: rejectedAccessToken)
                ?? Task<String, Error> { throw TokenManagerError.noValidToken }
        }
        return try await awaitRefresh(forcing)
    }

    private nonisolated func makeRefreshTask(
        forGeneration generation: UInt64,
        rejecting rejectedAccessToken: String?
    ) -> Task<String, Error> {
        let task = Task<String, Error> { [weak self] in
            guard let self = self else {
                throw TokenManagerError.noValidToken
            }

            await MainActor.run {
                self.isRefreshing = true
                self.lastRefreshError = nil
            }

            return try await self.performTokenRefresh(
                ifCacheEpochMatches: generation,
                rejecting: rejectedAccessToken
            )
        }
        trackUntilFinished(task, generation: generation)
        return task
    }

    /// Waits for the refresh `handle` names, and stops waiting when the caller is cancelled or
    /// once `refreshWaitDeadline` has passed (architecture review 2026-11, networking#4): a plain
    /// `await handle.task.value` held a cancelled caller (a sign-out's drain, a cancelled sync, an
    /// expired background task) for the whole refresh, up to three attempts and their backoff,
    /// and held a caller nothing cancelled as long behind a token endpoint that stalls. A
    /// cancelled caller throws `CancellationError` at once. One past the deadline throws
    /// `TokenManagerError.refreshFailed(URLError(.timedOut))`, which the client makes
    /// `authenticationError`, at the preflight (`apiError(forTokenAcquisitionFailure:)`) and on a
    /// 401: never a cancellation, which a send would read as "Delivery unknown", and never
    /// `invalidCredentials`, since nothing says the grant is gone.
    ///
    /// The refresh itself is never cancelled here: other callers may be waiting for it, and it is
    /// the epoch's single flight, which the next caller joins. So a caller that leaves early hands
    /// on what a waiter does when the refresh ends, clearing its entry in the coordinator
    /// (`clearWhenFinished`): left in place, a refresh that ended in an error would answer the
    /// next caller with that error. Only the epoch's retirement cancels a refresh
    /// (`takeRefreshesRetiredByTheEpoch`).
    private nonisolated func awaitRefresh(_ handle: TokenRefreshTaskHandle) async throws -> String {
        let deadline = refreshWaitDeadline
        let outcome: TokenRefreshWait = await awaitValueUnlessCancelled(
            of: Task { () -> TokenRefreshWait in
                // Soft: the deadline ends this wait and nothing else.
                let settled = await withSoftTimeout(seconds: deadline) { () -> Result<String, Error> in
                    do {
                        return .success(try await handle.task.value)
                    } catch {
                        return .failure(error)
                    }
                }
                return settled.map(TokenRefreshWait.settled) ?? .pastDeadline
            },
            cancellationValue: .cancelled
        )
        switch outcome {
        case .cancelled:
            clearWhenFinished(handle)
            throw CancellationError()
        case .pastDeadline:
            clearWhenFinished(handle)
            Log.warning("Stopped waiting for a token refresh past its deadline; the refresh goes on", category: .auth)
            throw TokenManagerError.refreshFailed(URLError(.timedOut))
        case .settled(let result):
            if await refreshCoordinator.clearTask(id: handle.id) {
                await MainActor.run { self.isRefreshing = false }
            }
            return try result.get()
        }
    }

    /// Clears the refresh's entry once it ends, for a caller that stopped waiting for it. Only the
    /// handle that still owns the entry clears it (`clearTask`), so this and a waiter that saw the
    /// end clear it once between them.
    private nonisolated func clearWhenFinished(_ handle: TokenRefreshTaskHandle) {
        let refreshCoordinator = self.refreshCoordinator
        Task { [weak self] in
            _ = try? await handle.task.value
            guard await refreshCoordinator.clearTask(id: handle.id), let self else { return }
            await MainActor.run { self.isRefreshing = false }
        }
    }

    /// Keeps `task`, a refresh started for `generation`, where an epoch bump can cancel it, until
    /// it ends. A generation already retired when it is kept is cancelled at once: the bump came
    /// between its caller's snapshot of the epoch and the task's start.
    private nonisolated func trackUntilFinished(_ task: Task<String, Error>, generation: UInt64) {
        let id = UUID()
        let isRetired: Bool = cacheLock.withLock {
            guard _cacheEpoch == generation else { return true }
            _refreshesInFlight[id] = (generation: generation, task: task)
            return false
        }
        guard !isRetired else {
            // Defence: no test can reach this branch to pin it. A task kept after its
            // generation retired throws `CancellationError` at its first epoch guard anyway.
            task.cancel()
            return
        }
        Task { [weak self] in
            _ = try? await task.value
            self?.forgetRefresh(id)
        }
    }

    private nonisolated func forgetRefresh(_ id: UUID) {
        cacheLock.withLock { _refreshesInFlight[id] = nil }
    }

    /// The refresh tasks of every generation but the current one, taken out of the ones in
    /// flight. The caller holds `cacheLock`, has just bumped the epoch, and cancels them once it
    /// has released it. Cancelling ends a refresh's backoff sleep at once, and its attempt loop then
    /// throws `CancellationError`, as it did only once the sleep had run out. What that buys: the
    /// retired refresh stops pausing, and a waiter of the retired generation that nothing
    /// cancelled (`ChatViewModel`'s reply prewarm, `WebKitPrewarmer`) is answered then rather than
    /// after the pause. A sign-out's own drain never waited on the pause: `beginQuiescence()` and
    /// `cancelAndAwaitAll()` have cancelled every waiter of its work before `clearTokens` runs. The
    /// token request in flight is GoogleSignIn's and is not cancellable: it runs to its own bound
    /// (`GoogleAuthTransport`), and its answer is dropped by the epoch-gated adoption. This is the
    /// only cancellation of a refresh: every caller of the retired generation would have been
    /// answered `CancellationError` anyway (architecture review 2026-11, networking#4).
    private func takeRefreshesRetiredByTheEpoch() -> [Task<String, Error>] {
        // Defence, like the cancel in `trackUntilFinished`: no test can tell this filter from
        // taking every entry, since only the generation just retired has entries at a bump.
        let retired = _refreshesInFlight.filter { $0.value.generation != _cacheEpoch }
        for id in retired.keys {
            _refreshesInFlight[id] = nil
        }
        return retired.values.map(\.task)
    }

    nonisolated func adoptTokens(access: String, expirationDate: Date) {
        // Direct adoptions (sign-in and restore) are ungated: they establish
        // the new sign-in generation rather than racing an old one.
        adoptTokens(access: access, expirationDate: expirationDate, ifCacheEpochMatches: nil)
    }

    /// Writer core. When `epoch` is non-nil and a clearTokens (sign-out) or an
    /// ungated adoption has bumped the epoch since the caller snapshotted it,
    /// NOTHING is changed (no cache, no AuthSession publish) and the method
    /// returns false: the token belongs to a retired sign-in generation, and
    /// caching it would hand the signed-out or replaced account's token to
    /// the next request. Nothing is written to the keychain either way.
    @discardableResult
    nonisolated func adoptTokens(
        access: String,
        expirationDate: Date,
        ifCacheEpochMatches epoch: UInt64?
    ) -> Bool {
        var retiredRefreshes: [Task<String, Error>] = []
        let appliedGeneration: UInt64? = cacheLock.withLock {
            if let epoch, _cacheEpoch != epoch {
                return nil
            }

            // An ungated adoption establishes a new interactive/restore
            // session. Retire every refresh that began under the previous
            // credentials before the replacement token is cached.
            if epoch == nil {
                _cacheEpoch &+= 1
                retiredRefreshes = takeRefreshesRetiredByTheEpoch()
                removeLegacyTokenItemsIfNeeded()
            }

            // Validate the cache synchronously — this is what getCurrentToken's
            // fast path reads.
            _cachedToken = CachedToken(accessToken: access, expirationDate: expirationDate)
            return _cacheEpoch
        }
        retiredRefreshes.forEach { $0.cancel() }

        guard let appliedGeneration else { return false }

        // The AuthSession publish stays fire-and-forget by design: it only
        // feeds UI observers, and making it synchronous would require
        // blocking on MainActor, which could deadlock when called from
        // background contexts. It re-reads the cache so a clear that lands
        // before the hop is not overwritten with the stale token.
        Task { @MainActor in
            if self.cacheEpochMatches(appliedGeneration),
               self.cachedToken()?.accessToken == access {
                self.authSession.accessToken = access
            }
        }

        return true
    }

    /// Deletes the token items earlier builds wrote at every launch, once a
    /// process. The caller holds `cacheLock`. A failure is logged and asked
    /// again at the next ungated adoption: nothing reads the items (they stay
    /// in `AuthSession`'s probe for credential remnants, which reads their
    /// presence only), and a sign-out's `clearTokens` deletes them too, so it
    /// must not fail the restore or sign-in that adopts the new token.
    private func removeLegacyTokenItemsIfNeeded() {
        guard !_legacyTokenItemsRemoved else { return }
        do {
            try keychainService.delete(for: KeychainService.Key.googleAccessToken.rawValue)
            try keychainService.delete(for: KeychainService.Key.googleRefreshToken.rawValue)
            _legacyTokenItemsRemoved = true
        } catch {
            Log.warning("Could not delete the token items of earlier builds; will try again", category: .auth)
        }
    }

    nonisolated func clearTokens() throws {
        // One critical section retires the sign-in generation: bump the
        // epoch (dropping every in-flight epoch-gated populate), clear the
        // fast path, and delete the token items earlier builds wrote, before
        // any other writer can run. A refresh's populate is epoch-gated and
        // cannot land mid-section, so a refresh that began before the clear
        // can never re-cache the signed-out token.
        var retiredRefreshes: [Task<String, Error>] = []
        // Cancelled once the lock is released, whether or not a delete below
        // throws: the epoch is retired either way.
        defer { retiredRefreshes.forEach { $0.cancel() } }
        try cacheLock.withLock {
            _cacheEpoch &+= 1
            _cachedToken = nil
            retiredRefreshes = takeRefreshesRetiredByTheEpoch()

            try keychainService.delete(for: KeychainService.Key.googleAccessToken.rawValue)
            try keychainService.delete(for: KeychainService.Key.googleRefreshToken.rawValue)
        }

        // Clear from memory
        Task { @MainActor in
            authSession.accessToken = nil
        }
    }

    /// Whether a token is adopted and has not expired by the device's clock.
    /// It reads the cache, the only copy of the token the app keeps, so it is
    /// false in a process that has not restored or signed in yet.
    nonisolated func isAuthenticated() -> Bool {
        guard let cached = cachedToken() else { return false }
        return Date() < cached.expirationDate
    }

    /// Publishes a terminal refresh-token verdict without signing out or
    /// deleting the isolated local mailbox. Interactive authentication can
    /// then repair the session while preserving durable pending actions.
    func publishCredentialRevocation(ifCacheEpochMatches epoch: UInt64) async {
        await MainActor.run {
            guard self.cacheEpochMatches(epoch) else { return }
            authSession.requireReauthentication()
        }
    }

}
