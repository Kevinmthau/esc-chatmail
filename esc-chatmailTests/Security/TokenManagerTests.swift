import XCTest
@testable import esc_chatmail

@MainActor
final class TokenManagerTests: XCTestCase {

    private var mockKeychain: MockKeychainService!
    private var mockRefresher: MockTokenRefresher!
    private var authSession: AuthSession!
    private var sut: TokenManager!

    override func setUp() async throws {
        try await super.setUp()
        mockKeychain = MockKeychainService()
        mockRefresher = MockTokenRefresher()
        let testDefaults = UserDefaults(suiteName: "TokenManagerTests-\(UUID().uuidString)")!
        let placeholderTokenManager = MockTokenManager()
        authSession = AuthSession(
            tokenManagerProvider: { placeholderTokenManager },
            keychainService: mockKeychain,
            userDefaults: testDefaults,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        sut = TokenManager(
            keychainService: mockKeychain,
            authSession: authSession,
            tokenRefresher: mockRefresher
        )
    }

    override func tearDown() async throws {
        sut = nil
        authSession = nil
        mockRefresher = nil
        mockKeychain = nil
        try await super.tearDown()
    }

    private func waitForAccessToken(
        _ expected: String?,
        timeout: TimeInterval = 1.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if authSession.accessToken == expected {
                return
            }

            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let expectedDescription = expected.map { String(reflecting: $0) } ?? "nil"
        let actualDescription = authSession.accessToken.map { String(reflecting: $0) } ?? "nil"
        XCTFail(
            "Timed out waiting for authSession.accessToken to become \(expectedDescription); current value was \(actualDescription)",
            file: file,
            line: line
        )
    }

    // MARK: - adoptTokens

    // Revert-check: fails if `adoptTokens(access:expirationDate:ifCacheEpochMatches:)`
    // writes the token to the keychain again, as `saveTokens` did at every
    // launch until 2026-11-28 (architecture review 2026-11, `account-boundary-auth#4`).
    func testAdoptTokens_writesNothingToTheKeychain() async throws {
        sut.adoptTokens(access: "access-1", expirationDate: Date().addingTimeInterval(3600))

        XCTAssertEqual(mockKeychain.saveCallCount, 0)
        XCTAssertFalse(LegacyTokenItems.anyStored(in: mockKeychain))
        let token = try await sut.getCurrentToken()
        XCTAssertEqual(token, "access-1", "The adopted token is the one requests are given")
        XCTAssertEqual(mockRefresher.callCount, 0)
    }

    // Revert-check: fails if the ungated `adoptTokens` stops calling
    // `removeLegacyTokenItemsIfNeeded()`: the items an earlier build wrote, the
    // refresh token's copy among them, would stay in the keychain until a sign-out.
    func testAdoptTokens_ungated_deletesTheItemsEarlierBuildsWrote() throws {
        try LegacyTokenItems.seed(in: mockKeychain)

        sut.adoptTokens(access: "access-1", expirationDate: Date().addingTimeInterval(3600))

        XCTAssertFalse(LegacyTokenItems.anyStored(in: mockKeychain))
    }

    // Revert-check: fails if `removeLegacyTokenItemsIfNeeded()` drops its
    // `_legacyTokenItemsRemoved` guard: every restore and sign-in in the
    // process would delete them again.
    func testAdoptTokens_ungatedTwice_deletesTheLegacyItemsOnce() {
        sut.adoptTokens(access: "a", expirationDate: Date().addingTimeInterval(3600))
        let deletesAfterFirst = mockKeychain.deleteCallCount
        sut.adoptTokens(access: "b", expirationDate: Date().addingTimeInterval(3600))

        XCTAssertEqual(deletesAfterFirst, 2)
        XCTAssertEqual(mockKeychain.deleteCallCount, 2, "The process deletes them once")
    }

    // Revert-check: fails if `removeLegacyTokenItemsIfNeeded()` sets
    // `_legacyTokenItemsRemoved` before its deletes have succeeded: a failed
    // delete would never be asked again in the process.
    func testAdoptTokens_legacyDeleteFails_adoptsTheTokenAndDeletesNextTime() async throws {
        struct DeleteFailure: Error {}
        try LegacyTokenItems.seed(in: mockKeychain)
        mockKeychain.failNextDelete(
            for: KeychainService.Key.googleAccessToken.rawValue,
            with: DeleteFailure()
        )

        sut.adoptTokens(access: "first", expirationDate: Date().addingTimeInterval(3600))

        XCTAssertTrue(LegacyTokenItems.anyStored(in: mockKeychain))
        let adopted = try await sut.getCurrentToken()
        XCTAssertEqual(adopted, "first", "A failed cleanup does not fail the adoption")

        sut.adoptTokens(access: "second", expirationDate: Date().addingTimeInterval(3600))

        XCTAssertFalse(LegacyTokenItems.anyStored(in: mockKeychain))
    }

    func testAdoptTokens_updatesInMemoryAuthSessionAccessToken() async throws {
        sut.adoptTokens(access: "memory-cached", expirationDate: Date().addingTimeInterval(3600))

        await waitForAccessToken("memory-cached")
        XCTAssertEqual(authSession.accessToken, "memory-cached")
    }

    // MARK: - clearTokens

    func testClearTokens_deletesTheItemsEarlierBuildsWrote() throws {
        try LegacyTokenItems.seed(in: mockKeychain)

        try sut.clearTokens()

        XCTAssertFalse(LegacyTokenItems.anyStored(in: mockKeychain))
    }

    func testClearTokens_clearsInMemoryAuthSessionAccessToken() async throws {
        authSession.accessToken = "cached"
        sut.adoptTokens(access: "cached", expirationDate: Date().addingTimeInterval(3600))
        await waitForAccessToken("cached")

        try sut.clearTokens()

        await waitForAccessToken(nil)
        XCTAssertNil(authSession.accessToken)
    }

    // MARK: - isAuthenticated

    func testIsAuthenticated_nothingAdopted_returnsFalse() {
        XCTAssertFalse(sut.isAuthenticated())
    }

    // Revert-check: fails if `isAuthenticated()` reads the access-token item
    // an earlier build wrote in place of the cache.
    func testIsAuthenticated_onlyAnEarlierBuildsItem_returnsFalse() throws {
        try LegacyTokenItems.seed(in: mockKeychain)

        XCTAssertFalse(sut.isAuthenticated())
    }

    func testIsAuthenticated_validToken_returnsTrue() throws {
        sut.adoptTokens(access: "a", expirationDate: Date().addingTimeInterval(3600))
        XCTAssertTrue(sut.isAuthenticated())
    }

    func testIsAuthenticated_expiredToken_returnsFalse() throws {
        sut.adoptTokens(access: "a", expirationDate: Date().addingTimeInterval(-60))
        XCTAssertFalse(sut.isAuthenticated())
    }

    // MARK: - getCurrentToken

    func testGetCurrentToken_adoptedToken_returnsItWithoutRefresh() async throws {
        sut.adoptTokens(access: "stored", expirationDate: Date().addingTimeInterval(3600))

        let token = try await sut.getCurrentToken()

        XCTAssertEqual(token, "stored")
        XCTAssertEqual(mockRefresher.callCount, 0)
    }

    func testGetCurrentToken_nothingAdopted_triggersRefresh() async throws {
        mockRefresher.accessToken = "fresh-after-refresh"
        mockRefresher.expirationDate = Date().addingTimeInterval(3600)

        let token = try await sut.getCurrentToken()

        XCTAssertEqual(token, "fresh-after-refresh")
        XCTAssertEqual(mockRefresher.callCount, 1)
    }

    // Revert-check: fails if `getCurrentToken` reads the access-token item an
    // earlier build wrote before it refreshes: a process that adopted nothing
    // would be handed a token GoogleSignIn did not give it.
    func testGetCurrentToken_nothingAdoptedBesideAnEarlierBuildsItem_refreshesWithoutReadingIt() async throws {
        try LegacyTokenItems.seed(in: mockKeychain, accessToken: "legacy-access")
        mockRefresher.accessToken = "from-google-sign-in"
        mockRefresher.expirationDate = Date().addingTimeInterval(3600)
        let loadsBefore = mockKeychain.loadCallCount

        let token = try await sut.getCurrentToken()

        XCTAssertEqual(token, "from-google-sign-in")
        XCTAssertEqual(mockRefresher.callCount, 1)
        XCTAssertEqual(mockKeychain.loadCallCount, loadsBefore, "No keychain read")
    }

    func testGetCurrentToken_expiringSoonToken_triggersRefresh() async throws {
        // Token expires in 1 minute — inside the 5-minute "expiring soon" window.
        sut.adoptTokens(access: "soon-expiring", expirationDate: Date().addingTimeInterval(60))

        mockRefresher.accessToken = "refreshed"
        mockRefresher.expirationDate = Date().addingTimeInterval(3600)

        let token = try await sut.getCurrentToken()

        XCTAssertEqual(token, "refreshed")
        XCTAssertEqual(mockRefresher.callCount, 1)
    }

    // MARK: - refreshToken (single-flight)

    func testRefreshToken_concurrentCallers_shareSingleRefreshRequest() async throws {
        mockRefresher.accessToken = "shared"
        mockRefresher.expirationDate = Date().addingTimeInterval(3600)
        mockRefresher.artificialDelay = 0.1 // Hold refresh open long enough for coordinator to dedup

        async let a = sut.refreshToken()
        async let b = sut.refreshToken()
        async let c = sut.refreshToken()

        let tokenA = try await a
        let tokenB = try await b
        let tokenC = try await c

        XCTAssertEqual([tokenA, tokenB, tokenC], ["shared", "shared", "shared"])
        XCTAssertEqual(mockRefresher.callCount, 1, "Three concurrent callers must share one refresh")
    }

    func testRefreshToken_adoptsTheNewTokenAndWritesNothingToTheKeychain() async throws {
        mockRefresher.accessToken = "brand-new"
        mockRefresher.refreshToken = "new-refresh"
        mockRefresher.expirationDate = Date().addingTimeInterval(3600)

        _ = try await sut.refreshToken()

        XCTAssertEqual(mockKeychain.saveCallCount, 0)
        XCTAssertFalse(LegacyTokenItems.anyStored(in: mockKeychain))
        let current = try await sut.getCurrentToken()
        XCTAssertEqual(current, "brand-new")
        XCTAssertEqual(mockRefresher.callCount, 1, "The refreshed token is served from the cache")
    }

    // MARK: - refreshToken error classification

    func testRefreshToken_invalidCredentialsError_doesNotRetry() async {
        authSession.isAuthenticated = true
        mockRefresher.errorToThrow = TokenManagerError.invalidCredentials

        do {
            _ = try await sut.refreshToken()
            XCTFail("Expected throw")
        } catch let error as TokenManagerError {
            guard case .invalidCredentials = error else {
                return XCTFail("Expected .invalidCredentials, got \(error)")
            }
            XCTAssertEqual(mockRefresher.callCount, 1, "Non-retryable errors should not retry")
            XCTAssertTrue(authSession.requiresReauthentication)
            XCTAssertFalse(authSession.canAccessMailbox)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // Revert-check: fails if performTokenRefresh's non-retryable branch stops
    // unwrapping `TokenManagerError.refreshFailed(underlying)` before asking
    // isInvalidGrantError, or stops calling publishCredentialRevocation. The
    // old code classified the wrapper itself, which carries neither code 400
    // nor the userInfo, so a revoked grant surfaced as a generic .refreshFailed
    // and the mailbox kept retrying instead of asking for reauthentication.
    func testRefreshToken_invalidGrantRequiresReauthenticationWithoutRetry() async {
        authSession.isAuthenticated = true
        let underlying = NSError(
            domain: "GTMSessionFetcher",
            code: 400,
            userInfo: ["error": "invalid_grant"]
        )
        mockRefresher.errorToThrow = TokenManagerError.refreshFailed(underlying)

        do {
            _ = try await sut.refreshToken()
            XCTFail("Expected throw")
        } catch let error as TokenManagerError {
            guard case .invalidCredentials = error else {
                return XCTFail("Expected .invalidCredentials, got \(error)")
            }
            XCTAssertEqual(mockRefresher.callCount, 1)
            XCTAssertTrue(authSession.requiresReauthentication)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // Revert-check: fails if TokenManager.isInvalidGrantError loses its AppAuth
    // handling — the `org.openid.appauth.oauth_token` / code -10 pair and the
    // nested OIDOAuthErrorResponseErrorKey lookup. The legacy `code == 400`
    // check matches neither shape, so an AppAuth-reported revocation would
    // never park the mailbox.
    // HONEST SCOPE: the fixture carries both shapes, so removing either branch
    // alone still passes; this pins that detection exists, not which branch does it.
    func testRefreshToken_appAuthInvalidGrantRequiresReauthenticationWithoutRetry() async {
        authSession.isAuthenticated = true
        let underlying = NSError(
            domain: "org.openid.appauth.oauth_token",
            code: -10,
            userInfo: [
                "OIDOAuthErrorResponseErrorKey": ["error": "invalid_grant"]
            ]
        )
        mockRefresher.errorToThrow = TokenManagerError.refreshFailed(underlying)

        do {
            _ = try await sut.refreshToken()
            XCTFail("Expected throw")
        } catch let error as TokenManagerError {
            guard case .invalidCredentials = error else {
                return XCTFail("Expected .invalidCredentials, got \(error)")
            }
            XCTAssertEqual(mockRefresher.callCount, 1)
            XCTAssertTrue(authSession.requiresReauthentication)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // Revert-check: fails if adoptTokens drops the ungated-adoption epoch bump
    // (`if epoch == nil { _cacheEpoch &+= 1 }`) that retires refreshes begun
    // under the previous credentials — the retired refresh's invalid_grant
    // verdict is then published into the replacement session, parking a
    // mailbox whose credentials are fine. Also fails (on the CancellationError
    // expectation, not the requiresReauthentication assert — the publish
    // helper's own epoch re-check still no-ops) if performTokenRefresh drops
    // the `guard cacheEpochMatches(epochAtStart)` at the head of its catch.
    func testRetiredRefreshCannotRequireReauthenticationForReplacementSession() async throws {
        let staleRefresher = ControlledFailingTokenRefresher(
            error: TokenManagerError.invalidCredentials
        )
        let manager = TokenManager(
            keychainService: mockKeychain,
            authSession: authSession,
            tokenRefresher: staleRefresher
        )
        authSession.isAuthenticated = true

        let staleRefresh = Task {
            try await manager.refreshToken()
        }
        await staleRefresher.waitUntilStarted()

        // A direct adoption establishes the replacement sign-in generation.
        manager.adoptTokens(
            access: "replacement-access",
            expirationDate: Date().addingTimeInterval(3_600)
        )
        await staleRefresher.resumeWithFailure()

        do {
            _ = try await staleRefresh.value
            XCTFail("Expected the retired refresh to be cancelled")
        } catch is CancellationError {
            // Expected: a retired generation cannot return a usable token or
            // publish an authentication verdict into the replacement session.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertFalse(authSession.requiresReauthentication)
        XCTAssertTrue(authSession.canAccessMailbox)
        let currentToken = try await manager.getCurrentToken()
        XCTAssertEqual(currentToken, "replacement-access")
    }

    // Revert-check: fails if TokenRefreshCoordinator.getOrCreateTask stops
    // keying single-flight on `forGeneration:` (i.e. reverts to TaskCoordinator's
    // unconditional reuse of the live task). The replacement caller would join
    // the retired account's suspended refresh instead of issuing its own, so
    // waitUntilCallCount(2) times out at its 5s deadline and the assertions
    // below fail — the replacement inherits the retired task's
    // CancellationError rather than a usable token.
    func testReplacementGenerationDoesNotJoinRetiredRefreshTask() async throws {
        let refresher = ControlledFailingTokenRefresher(
            error: TokenManagerError.invalidCredentials,
            succeedingAccessToken: "replacement-refreshed-access"
        )
        let manager = TokenManager(
            keychainService: mockKeychain,
            authSession: authSession,
            tokenRefresher: refresher
        )
        authSession.isAuthenticated = true

        let staleRefresh = Task {
            try await manager.refreshToken()
        }
        await refresher.waitUntilStarted()
        manager.adoptTokens(
            access: "replacement-access",
            expirationDate: Date().addingTimeInterval(3_600)
        )

        let replacementRefresh = Task {
            try await manager.refreshToken()
        }
        await refresher.waitUntilCallCount(2)
        let replacementToken = try await replacementRefresh.value
        XCTAssertEqual(replacementToken, "replacement-refreshed-access")

        await refresher.resumeWithFailure()
        do {
            _ = try await staleRefresh.value
            XCTFail("Expected the retired refresh to be cancelled")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertFalse(authSession.requiresReauthentication)
        XCTAssertTrue(authSession.canAccessMailbox)
        let currentToken = try await manager.getCurrentToken()
        XCTAssertEqual(currentToken, "replacement-refreshed-access")
    }

    // Revert-check: fails if getOrCreateTask's `generation < latestGeneration`
    // early return (the throwaway cancelled handle) is removed. A caller that
    // snapshotted an old epoch and reached the actor late would then overwrite
    // currentEntry/latestGeneration, so the still-live newer generation loses
    // its single-flight entry — the reuse call gets a fresh id and runs the
    // "duplicate" factory instead of returning "replacement".
    func testRefreshCoordinatorRejectsDelayedRetiredGenerationWithoutEvictingNewTask() async throws {
        let coordinator = TokenRefreshCoordinator()
        let replacementHandle = await coordinator.getOrCreateTask(forGeneration: 2) {
            Task<String, Error> { "replacement" }
        }
        let retiredHandle = await coordinator.getOrCreateTask(forGeneration: 1) {
            Task<String, Error> { "retired" }
        }

        do {
            _ = try await retiredHandle.task.value
            XCTFail("Expected the delayed retired registration to be cancelled")
        } catch is CancellationError {
            // Expected.
        }

        let reusedReplacementHandle = await coordinator.getOrCreateTask(forGeneration: 2) {
            Task<String, Error> { "duplicate" }
        }
        XCTAssertEqual(reusedReplacementHandle.id, replacementHandle.id)
        let replacementToken = try await reusedReplacementHandle.task.value
        XCTAssertEqual(replacementToken, "replacement")
    }

    // MARK: - refreshToken(rejecting:) (architecture review 2026-11, gap-wall-clock-time#2)

    // Revert-check: fails if `TokenRefreshCoordinator.getOrCreateTask` loses
    // its `joinsOnlySamePurpose` term (the second look of
    // `refreshToken(rejecting:)` would join the `.freshToken` refresh that had
    // just handed the rejected token back), or stops letting a caller join an
    // entry started for another purpose (a burst of 401s would start one
    // refresh each).
    func testRefreshCoordinator_joinRules_shareAcrossPurposesUntilASecondLookAsksForTheSameOne() async throws {
        let coordinator = TokenRefreshCoordinator()
        let replacing = TokenRefreshPurpose.replacing(rejectedAccessToken: "rejected")

        let plain = await coordinator.getOrCreateTask(forGeneration: 1) {
            Task<String, Error> { "rejected" }
        }
        let firstLook = await coordinator.getOrCreateTask(forGeneration: 1, purpose: replacing) {
            Task<String, Error> { "unexpected" }
        }
        XCTAssertEqual(firstLook.id, plain.id, "A 401's first look joins the refresh in flight")
        XCTAssertEqual(firstLook.purpose, .freshToken)

        let secondLook = await coordinator.getOrCreateTask(
            forGeneration: 1,
            purpose: replacing,
            joinsOnlySamePurpose: true
        ) {
            Task<String, Error> { "forced" }
        }
        XCTAssertNotEqual(secondLook.id, plain.id, "The second look never joins a plain refresh")
        XCTAssertEqual(secondLook.purpose, replacing)
        let forced = try await secondLook.task.value
        XCTAssertEqual(forced, "forced")

        let anotherForcingCaller = await coordinator.getOrCreateTask(
            forGeneration: 1,
            purpose: replacing,
            joinsOnlySamePurpose: true
        ) {
            Task<String, Error> { "duplicate" }
        }
        XCTAssertEqual(anotherForcingCaller.id, secondLook.id, "Forcing callers for one token share one refresh")
        let plainCaller = await coordinator.getOrCreateTask(forGeneration: 1) {
            Task<String, Error> { "duplicate" }
        }
        XCTAssertEqual(plainCaller.id, secondLook.id, "A plain caller joins a forcing refresh")
    }

    // Revert-check: fails if `TokenManager.cachedReplacement(for:ifCacheEpochMatches:)`
    // stops answering with a cached token other than the rejected one: a 401
    // that arrives after another one's refresh already replaced the token
    // would ask Google again.
    // HONEST SCOPE: it is asked twice, by `refreshToken(rejecting:)` and again
    // as `performTokenRefresh` starts, and either call alone answers this, so
    // removing just one of them still passes.
    func testRefreshTokenRejecting_cacheHoldsAnotherFreshToken_returnsItWithoutRefreshing() async throws {
        sut.adoptTokens(access: "replacement", expirationDate: Date().addingTimeInterval(3_600))

        let token = try await sut.refreshToken(rejecting: "rejected")

        XCTAssertEqual(token, "replacement")
        XCTAssertEqual(mockRefresher.callCount, 0)
        XCTAssertEqual(mockRefresher.forcedCallCount, 0)
    }

    // Revert-check: fails if `performTokenRefresh`'s opening
    // `cachedReplacement(for:ifCacheEpochMatches:)` drops its `epochAtStart`:
    // a refresh whose generation a replacement sign-in retired would return
    // the replacement session's token instead of a `CancellationError`.
    func testPerformTokenRefreshRejecting_retiredGeneration_isCancelledNotHandedTheReplacementToken() async throws {
        let retiredEpoch = sut.cacheEpoch()
        sut.adoptTokens(
            access: "replacement-access",
            expirationDate: Date().addingTimeInterval(3_600)
        )

        do {
            let token = try await sut.performTokenRefresh(
                ifCacheEpochMatches: retiredEpoch,
                rejecting: "rejected"
            )
            XCTFail("Expected the retired refresh to be cancelled, got \(token)")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(mockRefresher.callCount, 0)
        XCTAssertEqual(mockRefresher.forcedCallCount, 0)
    }

    // Revert-check: fails if `TokenManager.refreshToken(rejecting:)` returns
    // what the refresh it joined returned without its second look (`guard
    // token == rejectedAccessToken, joined.purpose != purpose`): a 401 caller
    // that joins a plain refresh of the same stale token is handed that token.
    // HONEST SCOPE: the plain refresh is held open for 0.3 s for the 401 caller
    // to join it, which nothing outside the coordinator can confirm; a caller
    // that arrives late starts its own refresh and gets the same answer, so a
    // slow run can pass with the second look removed. The join rule itself is
    // pinned deterministically by the coordinator test above.
    func testRefreshTokenRejecting_joinsAPlainRefreshThatHandsBackTheRejectedToken_forcesANewOne() async throws {
        sut.adoptTokens(access: "rejected", expirationDate: Date().addingTimeInterval(3_600))
        mockRefresher.accessToken = "rejected"
        mockRefresher.forcedAccessToken = "forced"
        mockRefresher.artificialDelay = 0.3

        let manager = sut!
        let plainRefresh = Task { try await manager.refreshToken() }
        // The mock counts a call only after its delay, so the plain refresh's
        // start is read from `isRefreshing`, which its task sets first.
        let deadline = Date().addingTimeInterval(5)
        while !sut.isRefreshing, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let rejecting = try await sut.refreshToken(rejecting: "rejected")
        let plain = try await plainRefresh.value

        XCTAssertEqual(plain, "rejected", "The plain refresh hands back what GoogleSignIn holds")
        XCTAssertEqual(rejecting, "forced", "The 401 caller is never handed the rejected token")
        XCTAssertEqual(mockRefresher.forcedCallCount, 1)
        let current = try await sut.getCurrentToken()
        XCTAssertEqual(current, "forced")
    }

    func testRefreshToken_noValidTokenError_doesNotRetry() async {
        authSession.isAuthenticated = true
        mockRefresher.errorToThrow = TokenManagerError.noValidToken

        do {
            _ = try await sut.refreshToken()
            XCTFail("Expected throw")
        } catch let error as TokenManagerError {
            guard case .noValidToken = error else {
                return XCTFail("Expected .noValidToken, got \(error)")
            }
            XCTAssertEqual(mockRefresher.callCount, 1, "Non-retryable errors should not retry")
            XCTAssertFalse(authSession.requiresReauthentication)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testRefreshToken_updatesMemoryCacheBeforeReturning() async throws {
        mockRefresher.accessToken = "in-memory"
        mockRefresher.expirationDate = Date().addingTimeInterval(3600)

        _ = try await sut.refreshToken()

        XCTAssertEqual(authSession.accessToken, "in-memory")
    }

    // MARK: - isRetryableError

    func testIsRetryableError_networkUnavailable_isRetryable() {
        XCTAssertTrue(sut.isRetryableError(TokenManagerError.networkUnavailable))
    }

    func testIsRetryableError_rateLimitExceeded_isRetryable() {
        XCTAssertTrue(sut.isRetryableError(TokenManagerError.rateLimitExceeded))
    }

    func testIsRetryableError_noValidToken_isNotRetryable() {
        XCTAssertFalse(sut.isRetryableError(TokenManagerError.noValidToken))
    }

    func testIsRetryableError_invalidCredentials_isNotRetryable() {
        XCTAssertFalse(sut.isRetryableError(TokenManagerError.invalidCredentials))
    }

    // Revert-check: fails if `isRetryableError` moves
    // `.refreshedIDTokenRefused` to its retryable cases: a refusal by the
    // device's clock would cost three token requests.
    func testIsRetryableError_refreshedIDTokenRefused_isNotRetryable() {
        let underlying = NSError(domain: "org.openid.appauth.general", code: -15)
        XCTAssertFalse(sut.isRetryableError(TokenManagerError.refreshedIDTokenRefused(underlying)))
    }

    func testIsRetryableError_tokenExpired_isNotRetryable() {
        XCTAssertFalse(sut.isRetryableError(TokenManagerError.tokenExpired))
    }

    func testIsRetryableError_invalidGrantUnderlying_isNotRetryable() {
        let underlying = NSError(domain: "GTMSessionFetcher", code: 400, userInfo: ["error": "invalid_grant"])
        let wrapped = TokenManagerError.refreshFailed(underlying)
        XCTAssertFalse(sut.isRetryableError(wrapped),
                       "Refresh tokens revoked (invalid_grant) must not be retried")
    }

    func testIsRetryableError_genericRefreshFailed_isRetryable() {
        let underlying = NSError(domain: "Transient", code: 503)
        let wrapped = TokenManagerError.refreshFailed(underlying)
        XCTAssertTrue(sut.isRetryableError(wrapped))
    }

    func testIsRetryableError_urlErrorTimedOut_isRetryable() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertTrue(sut.isRetryableError(error))
    }

    func testIsRetryableError_urlErrorNotConnected_isRetryable() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(sut.isRetryableError(error))
    }

    func testIsRetryableError_unknownDomainCode_isNotRetryable() {
        let error = NSError(domain: "Unknown", code: 9999)
        XCTAssertFalse(sut.isRetryableError(error))
    }

    // MARK: - isAuthError

    func testIsAuthError_401_returnsTrue() {
        let error = NSError(domain: "HTTP", code: 401)
        XCTAssertTrue(sut.isAuthError(error))
    }

    func testIsAuthError_403_returnsTrue() {
        let error = NSError(domain: "HTTP", code: 403)
        XCTAssertTrue(sut.isAuthError(error))
    }

    /// A caller cancelled while a refresh is in flight stops waiting at once, and the refresh,
    /// which other callers share, goes on: the waiter that came before the cancellation and the
    /// one that came after it, while the refresh was still held, both get its token, from one
    /// refresh (architecture review 2026-11, networking#4).
    ///
    /// Revert-check: `awaitRefresh` waiting on `handle.task.value` alone again holds the cancelled
    /// caller until the refresh ends, which here is the five-second fallback release, and it then
    /// returns the token instead of throwing. Cancelling the shared task on the early-leave path
    /// (`handle.task.cancel()` beside `clearWhenFinished(handle)` in `awaitRefresh`) fails the
    /// refresher's `wasCancelledAfterRelease`: the refresh would stop for every other waiter, at
    /// its backoff sleep or its next cancellation check. Clearing the entry in `clearWhenFinished`
    /// without first awaiting `handle.task.value` lets the third caller, which arrives after the
    /// cancelled one has left, start a second refresh.
    func testGetCurrentToken_cancelledWhileARefreshRuns_throwsAtOnce_andTheOtherWaiterGetsTheToken() async throws {
        let refresher = HeldTokenRefresher(token: "held-access-token")
        let sut = TokenManager(keychainService: mockKeychain, authSession: authSession, tokenRefresher: refresher)
        let cancelled = Task { try await sut.getCurrentToken() }
        await refresher.waitUntilHolding()
        let other = Task { try await sut.getCurrentToken() }
        // Bounds a regression: nothing else releases the refresh before the assertions below.
        let fallbackRelease = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await refresher.releaseFirstRefresh()
        }
        defer { fallbackRelease.cancel() }

        cancelled.cancel()
        let cancelledResult = await cancelled.result
        let releasedBeforeItReturned = await refresher.isReleased

        XCTAssertThrowsError(try cancelledResult.get()) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(releasedBeforeItReturned, "It returned while the refresh was still held")

        // A caller that comes after the cancelled one has left, while the refresh is still held,
        // joins the refresh too: the early leave did not clear the entry before the refresh ended.
        // Each wait is a bound for a condition only a regression makes true, so in a passing run
        // it lasts its whole quarter second: it gives an early clear time to land before the third
        // caller starts, and that caller time to start a second refresh before the release.
        await pollBriefly { !sut.isRefreshing }
        let third = Task { try await sut.getCurrentToken() }
        await pollBriefly { await refresher.refreshCount >= 2 }

        await refresher.releaseFirstRefresh()
        let token = try await other.value
        let thirdToken = try await third.value
        XCTAssertEqual(token, "held-access-token")
        XCTAssertEqual(thirdToken, "held-access-token")
        let refreshCount = await refresher.refreshCount
        XCTAssertEqual(refreshCount, 1, "The cancelled caller cancelled nothing: one refresh served all three")
        let cancelledInside = await refresher.wasCancelledAfterRelease
        XCTAssertEqual(cancelledInside, false, "The refresh the others share was cancelled with the caller that left")
    }

    /// Every waiter cancelled, and the refresh then fails: its entry is still cleared, so a later
    /// caller starts a refresh of its own rather than being handed the old one's error.
    ///
    /// Revert-check: dropping `clearWhenFinished(handle)` from `awaitRefresh`'s cancelled path
    /// leaves the failed refresh in the coordinator, and the later call throws its error. And
    /// `awaitRefresh` waiting on `handle.task.value` alone again holds the cancelled caller until
    /// the five-second fallback release, after which it throws the refresh's error, not
    /// `CancellationError`, so a revert fails within seconds rather than leaving the run stuck.
    func testGetCurrentToken_everyWaiterCancelledThenTheRefreshFails_aLaterCallRefreshesAgain() async throws {
        let refresher = HeldTokenRefresher(token: "second-access-token", firstError: TokenManagerError.invalidCredentials)
        let sut = TokenManager(keychainService: mockKeychain, authSession: authSession, tokenRefresher: refresher)
        let cancelled = Task { try await sut.getCurrentToken() }
        await refresher.waitUntilHolding()
        // Bounds a regression: nothing else releases the refresh before the cancelled call returns.
        let fallbackRelease = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await refresher.releaseFirstRefresh()
        }
        defer { fallbackRelease.cancel() }
        cancelled.cancel()
        let cancelledResult = await cancelled.result
        let releasedBeforeItReturned = await refresher.isReleased
        XCTAssertThrowsError(try cancelledResult.get()) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(releasedBeforeItReturned, "It returned while the refresh was still held")

        await refresher.releaseFirstRefresh()
        let deadline = Date().addingTimeInterval(5)
        while sut.isRefreshing, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let token = try await sut.getCurrentToken()
        XCTAssertEqual(token, "second-access-token")
        let refreshCount = await refresher.refreshCount
        XCTAssertEqual(refreshCount, 2)
    }

    /// A caller nothing cancels stops waiting once the wait deadline has passed, with a timed-out
    /// refresh failure, and the refresh goes on: released later, it adopts its token, which the
    /// next caller is handed with no second refresh (architecture review 2026-11, networking#4).
    ///
    /// Revert-check, one at a time: the deadline in `awaitRefresh` (`withSoftTimeout` around the
    /// wait; without it the caller waits for the refresh, here until the five-second fallback
    /// release, and is handed the token rather than throwing), and a `handle.task.cancel()` added
    /// on its `.pastDeadline` path (the shared refresh is cancelled: `wasCancelledAfterRelease`).
    func testGetCurrentToken_refreshPastTheWaitDeadline_throwsTimedOut_andTheRefreshGoesOn() async throws {
        let refresher = HeldTokenRefresher(token: "slow-access-token")
        let sut = TokenManager(
            keychainService: mockKeychain,
            authSession: authSession,
            tokenRefresher: refresher,
            refreshWaitDeadline: 0.2
        )
        // Bounds a regression: nothing else releases the refresh before the first call returns.
        let fallbackRelease = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await refresher.releaseFirstRefresh()
        }
        defer { fallbackRelease.cancel() }

        let result = await Task { try await sut.getCurrentToken() }.result
        let releasedBeforeItReturned = await refresher.isReleased

        XCTAssertThrowsError(try result.get()) { error in
            guard case .refreshFailed(let underlying)? = error as? TokenManagerError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual((underlying as? URLError)?.code, .timedOut)
        }
        XCTAssertFalse(releasedBeforeItReturned, "It waited for the refresh to end")

        await refresher.releaseFirstRefresh()
        let deadline = Date().addingTimeInterval(5)
        while sut.isRefreshing, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let token = try await sut.getCurrentToken()
        XCTAssertEqual(token, "slow-access-token")
        let refreshCount = await refresher.refreshCount
        XCTAssertEqual(refreshCount, 1, "The refresh the first caller left went on and served the next one")
        // The refresher answers whether it was cancelled, which it ignores: a waiter past its
        // deadline must not cancel the refresh every caller of the generation shares.
        let cancelledInside = await refresher.wasCancelledAfterRelease
        XCTAssertEqual(cancelledInside, false, "The waiter past its deadline cancelled the shared refresh")
    }

    /// A sign-out while a refresh waits between its attempts ends the wait at once: the retired
    /// refresh is cancelled, its pause with it, and its waiter is answered `CancellationError`
    /// without a second attempt (architecture review 2026-11, networking#4).
    ///
    /// Revert-check: the cancel of the tasks `takeRefreshesRetiredByTheEpoch` hands `clearTokens`.
    /// Without it the pause runs on, here for a minute, and the waiter gives up at its five-second
    /// deadline with a timed-out failure, not `CancellationError`.
    func testClearTokens_duringARefreshsPauseBetweenAttempts_endsTheRefreshAtOnce() async throws {
        let pause = RetryPause()
        mockRefresher.errorToThrow = TokenManagerError.refreshFailed(URLError(.timedOut))
        let sut = TokenManager(
            keychainService: mockKeychain,
            authSession: authSession,
            tokenRefresher: mockRefresher,
            refreshWaitDeadline: 5,
            refreshRetrySleep: { _ in try await pause.sleep() }
        )
        let waiter = Task { try await sut.getCurrentToken() }
        await pause.waitUntilPausing()

        try sut.clearTokens()
        let result = await waiter.result

        XCTAssertThrowsError(try result.get()) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(pause.wasCancelled, "The pause ran on after the sign-out")
        XCTAssertEqual(mockRefresher.callCount, 1, "No attempt after the sign-out")
    }

    /// A restore or a sign-in (an ungated adoption) retires the epoch as a sign-out does, and ends
    /// the old generation's pause between attempts the same way.
    ///
    /// Revert-check: the cancel of the tasks `takeRefreshesRetiredByTheEpoch` hands the ungated
    /// `adoptTokens`. Without it the old refresh's waiter gives up at its deadline instead.
    func testUngatedAdoption_duringARefreshsPauseBetweenAttempts_endsTheOldRefreshAtOnce() async throws {
        let pause = RetryPause()
        mockRefresher.errorToThrow = TokenManagerError.refreshFailed(URLError(.timedOut))
        let sut = TokenManager(
            keychainService: mockKeychain,
            authSession: authSession,
            tokenRefresher: mockRefresher,
            refreshWaitDeadline: 5,
            refreshRetrySleep: { _ in try await pause.sleep() }
        )
        let waiter = Task { try await sut.getCurrentToken() }
        await pause.waitUntilPausing()

        sut.adoptTokens(access: "restored-access-token", expirationDate: Date().addingTimeInterval(3_600))
        let result = await waiter.result

        XCTAssertThrowsError(try result.get()) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(pause.wasCancelled)
        let token = try await sut.getCurrentToken()
        XCTAssertEqual(token, "restored-access-token")
        XCTAssertEqual(mockRefresher.callCount, 1)
    }

    /// Polls `condition` for at most a quarter second, on a wall-clock bound (house rule), for a
    /// condition that only a regression makes true.
    private func pollBriefly(_ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(0.25)
        while !(await condition()), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testIsAuthError_500_returnsFalse() {
        let error = NSError(domain: "HTTP", code: 500)
        XCTAssertFalse(sut.isAuthError(error))
    }

    func testIsAuthError_urlErrorUserAuthRequired_returnsTrue() {
        let error = URLError(.userAuthenticationRequired)
        XCTAssertTrue(sut.isAuthError(error))
    }
}

/// A refresher whose refresh is held until the test releases it, so a test can cancel one waiter
/// while the refresh is in flight. Its first refresh throws `firstError` on release, or answers
/// `token`; any later one answers `token` at once.
private actor HeldTokenRefresher: TokenRefresherProtocol {
    private let token: String
    private let firstError: Error?
    private var callCount = 0
    private var isHolding = false
    private(set) var isReleased = false
    /// Whether the task running the first refresh was cancelled by the time it was released:
    /// nil until then. Read here, where the refresh resumes, because nothing in
    /// `performTokenRefresh` after the refresher's answer checks for cancellation, so a
    /// cancelled refresh would otherwise still hand every waiter its token.
    private(set) var wasCancelledAfterRelease: Bool?
    private var release: CheckedContinuation<Void, Never>?

    init(token: String, firstError: Error? = nil) {
        self.token = token
        self.firstError = firstError
    }

    func refreshTokens() async throws -> (accessToken: String, refreshToken: String?, expirationDate: Date) {
        callCount += 1
        if callCount == 1 {
            isHolding = true
            if !isReleased {
                await withCheckedContinuation { release = $0 }
            }
            wasCancelledAfterRelease = Task.isCancelled
            if let firstError {
                throw firstError
            }
        }
        return (accessToken: token, refreshToken: nil, expirationDate: Date().addingTimeInterval(3_600))
    }

    func forceRefreshTokens() async throws -> (accessToken: String, refreshToken: String?, expirationDate: Date) {
        XCTFail("HeldTokenRefresher is not asked for a forced refresh")
        throw TokenManagerError.noValidToken
    }

    func releaseFirstRefresh() {
        isReleased = true
        release?.resume()
        release = nil
    }

    var refreshCount: Int { callCount }

    /// Deadline-bounded (house rule).
    func waitUntilHolding() async {
        let deadline = Date().addingTimeInterval(5)
        while !isHolding, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private actor ControlledFailingTokenRefresher: TokenRefresherProtocol {
    private let error: Error
    private let succeedingAccessToken: String?
    private var callCount = 0
    private var didStart = false
    private var failureContinuation: CheckedContinuation<Void, Never>?

    init(error: Error, succeedingAccessToken: String? = nil) {
        self.error = error
        self.succeedingAccessToken = succeedingAccessToken
    }

    func refreshTokens() async throws -> (
        accessToken: String,
        refreshToken: String?,
        expirationDate: Date
    ) {
        callCount += 1
        let currentCall = callCount
        didStart = true

        if currentCall > 1, let succeedingAccessToken {
            return (
                accessToken: succeedingAccessToken,
                refreshToken: "replacement-refreshed-refresh",
                expirationDate: Date().addingTimeInterval(3_600)
            )
        }

        await withCheckedContinuation { continuation in
            failureContinuation = continuation
        }
        throw error
    }

    /// Deadline-bounded (house rule) so a regression fails the calling
    /// test's next assertion instead of hanging the whole suite.
    func waitUntilStarted() async {
        let deadline = Date().addingTimeInterval(5)
        while !didStart, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Never asked for: these tests' refreshes reject no token.
    func forceRefreshTokens() async throws -> (
        accessToken: String,
        refreshToken: String?,
        expirationDate: Date
    ) {
        XCTFail("ControlledFailingTokenRefresher is not asked for a forced refresh")
        throw TokenManagerError.noValidToken
    }

    func waitUntilCallCount(_ expectedCount: Int) async {
        let deadline = Date().addingTimeInterval(5)
        while callCount < expectedCount, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func resumeWithFailure() {
        failureContinuation?.resume()
        failureContinuation = nil
    }
}

/// The pause between a refresh's attempts, as a test sees it: it says when it began and whether it
/// ended by cancellation, and it lasts a minute otherwise, far past any of these tests' bounds.
/// Lock-guarded because the refresh runs off the main actor.
private final class RetryPause: @unchecked Sendable {
    private let lock = NSLock()
    private var _isPausing = false
    private var _wasCancelled = false

    var wasCancelled: Bool { lock.withLock { _wasCancelled } }

    func sleep() async throws {
        lock.withLock { _isPausing = true }
        do {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        } catch {
            lock.withLock { _wasCancelled = true }
            throw error
        }
    }

    /// Deadline-bounded (house rule).
    func waitUntilPausing() async {
        let deadline = Date().addingTimeInterval(5)
        while !lock.withLock({ _isPausing }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
