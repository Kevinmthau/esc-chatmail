import CoreData
import Contacts
import XCTest
@testable import esc_chatmail

final class ParticipantCacheAccountBoundaryTests: XCTestCase {
    /// A lookup writes nothing, so what the account boundary fences is its cache: a match
    /// made for the account being closed is never answered after the close, and the
    /// reopened account asks Contacts again rather than taking the old one. Until 2026-11-28
    /// a cold match also wrote the card's name and photo into the Person row, which this
    /// test held in flight across the close (architecture review 2026-11, contacts-person#4).
    // Revert-check: `invalidateAllCache()` in `ContactsResolver.closeAccountWorkAndClear`
    // (the reopened lookup answers the old account's cached match and asks nothing).
    func testContactsResolverDirectLookup_writesNothing_andItsCacheIsFencedByGeneration() async throws {
        let email = "direct-contact@example.com"
        let matches = DirectContactMatchScript(
            email: email,
            oldData: Data([0x21]),
            newData: Data([0x22])
        )
        let resolver = ContactsResolver(
            authorizationStatusProvider: { .authorized },
            contactLookup: { email in
                matches.lookup(email: email)
            }
        )

        let oldMatch = await resolver.lookup(email: email)
        XCTAssertEqual(oldMatch?.displayName, "Old Account Contact")

        await resolver.closeAccountWorkAndClear()
        let whileClosed = await resolver.lookup(email: email)
        XCTAssertNil(whileClosed, "A closed resolver answers nothing")

        await resolver.reopenAccountWork()
        let newMatch = await resolver.lookup(email: email)
        XCTAssertEqual(newMatch?.displayName, "New Account Contact")
        XCTAssertEqual(newMatch?.imageData, Data([0x22]))

        let cachedMatch = await resolver.lookup(email: email)
        XCTAssertEqual(cachedMatch?.displayName, "New Account Contact")
        XCTAssertEqual(matches.callCount, 2, "Asked once per generation, then answered from the cache")
    }

    /// Through `prefetch`, the cache's one fetch: `getDisplayName`, which this test used to
    /// drive, had no caller in the app and was deleted (architecture review 2026-11,
    /// gap-change-propagation-pipeline#4).
    ///
    /// Revert-check: the `isCurrentAccountGeneration` guard after `fetchPersons` in
    /// `PersonCache.prefetch`.
    func testPersonCacheStalePrefetchCannotOverwriteReopenedGeneration() async {
        let fetches = GatedPersonDisplayNameFetches()
        let cache = PersonCache(
            startsPeriodicCleanup: false,
            fetchPersons: { emails in
                var persons: [(email: String, displayName: String?)] = []
                for email in emails {
                    persons.append((email, await fetches.fetch(email: email)))
                }
                return persons
            }
        )
        let email = "person@example.com"

        let oldRequest = Task {
            await cache.prefetch(emails: [email])
        }
        await fetches.waitUntilFirstFetchStarts()

        let closeTask = Task {
            await cache.closeAccountWorkAndClear()
        }
        let didClose = await waitUntilClosed(cache)
        XCTAssertTrue(didClose)

        await cache.reopenAccountWork()
        await cache.prefetch(emails: [email])
        let newName = await cache.getCachedDisplayName(for: email)
        XCTAssertEqual(newName, "New Account Name")

        await fetches.releaseFirstFetch()
        await closeTask.value
        await oldRequest.value

        let cachedName = await cache.getCachedDisplayName(for: email)
        let fetchCallCount = await fetches.callCount
        XCTAssertEqual(cachedName, "New Account Name")
        XCTAssertEqual(fetchCallCount, 2)
    }

    func testProfilePhotoResolverReopenedRequestDoesNotJoinOrAcceptOldRequest() async throws {
        let email = "avatar@example.com"
        let oldData = Data([0x01])
        let newData = Data([0x02])
        let contacts = GatedSinglePhotoContactsResolver(
            oldData: oldData,
            newData: newData
        )
        let resolver = ProfilePhotoResolver(contactsResolver: contacts)

        let oldRequest = Task {
            await resolver.resolvePhoto(for: email)
        }
        await contacts.waitUntilFirstRequestStarts()

        let closeTask = Task {
            await resolver.closeAccountWorkAndClear()
        }
        let didClose = await waitUntilClosed(resolver)
        XCTAssertTrue(didClose)

        // Exercise the generation key directly: reopening while close is still
        // draining must start distinct work instead of joining the old email task.
        await resolver.reopenAccountWork()
        let newPhoto = await resolver.resolvePhoto(for: email)
        let requestCountAfterReopen = await contacts.singleRequestCount
        XCTAssertEqual(newPhoto?.imageData, newData)
        XCTAssertEqual(requestCountAfterReopen, 2)

        await contacts.releaseFirstRequest()
        await closeTask.value
        let oldPhoto = await oldRequest.value

        XCTAssertNil(oldPhoto, "An old-account result must not return after generation invalidation")

        let cachedPhoto = await resolver.resolvePhoto(for: email)
        let finalRequestCount = await contacts.singleRequestCount
        XCTAssertEqual(cachedPhoto?.imageData, newData)
        XCTAssertEqual(
            finalRequestCount,
            2,
            "The stale result must not replace the reopened generation's memory entry"
        )
    }

    func testProfilePhotoResolverStaleBatchPrefetchCannotReplaceNewMemory() async throws {
        let email = "prefetch@example.com"
        let oldData = Data([0x0A])
        let newData = Data([0x0B])
        let contacts = GatedBatchPhotoContactsResolver(
            email: email,
            oldData: oldData,
            newData: newData
        )
        let resolver = ProfilePhotoResolver(contactsResolver: contacts)

        let oldPrefetch = Task {
            await resolver.prefetchPhotos(for: [email])
        }
        await contacts.waitUntilBatchStarts()

        let closeTask = Task {
            await resolver.closeAccountWorkAndClear()
        }
        let didClose = await waitUntilClosed(resolver)
        XCTAssertTrue(didClose)
        await resolver.reopenAccountWork()

        let newPhoto = await resolver.resolvePhoto(for: email)
        XCTAssertEqual(newPhoto?.imageData, newData)

        await contacts.releaseBatch()
        await closeTask.value
        await oldPrefetch.value

        let finalPhoto = await resolver.resolvePhoto(for: email)
        XCTAssertEqual(
            finalPhoto?.imageData,
            newData,
            "A stale batch result must not replace reopened memory"
        )
    }

    /// The peek the rollup cache reads a photo row's photos through, off the actor
    /// (`ProfilePhotoResolver.cachedPhoto(forEmail:capturedIn:)`), answers nothing after the
    /// close, and nothing in a later generation with a token from before it, though the
    /// reopened generation has read the same address's photo by then (architecture review
    /// 2026-11, conversation-list-ui#1).
    ///
    /// Revert-check: the `withActiveGeneration` guard in `cachedPhoto(forEmail:capturedIn:)`
    /// (the cache read with no token check). The old token then answers the reopened
    /// generation's photo.
    ///
    /// HONEST SCOPE: the peek right after the close, before the reopen, is held twice, by the
    /// token and by the close's clear of the cache, so no one removal fails that assertion.
    func testProfilePhotoResolverPeek_afterCloseAndInALaterGeneration_answersNothing() async throws {
        let email = "peek@example.com"
        let photoData = Data([0x31, 0x32])
        let resolver = ProfilePhotoResolver(
            contactsResolver: FixedAvatarContactsResolver(avatars: [email: photoData])
        )

        let oldRead = await resolver.resolvePhotos(for: [email])
        let oldGeneration = try XCTUnwrap(oldRead.generation)
        XCTAssertEqual(
            resolver.cachedPhoto(forEmail: email, capturedIn: oldGeneration)?.imageData,
            photoData,
            "Read in its generation, the photo is answered"
        )

        await resolver.closeAccountWorkAndClear()
        XCTAssertNil(
            resolver.cachedPhoto(forEmail: email, capturedIn: oldGeneration),
            "After the close a peek answers nothing"
        )

        await resolver.reopenAccountWork()
        let newRead = await resolver.resolvePhotos(for: [email])
        let newGeneration = try XCTUnwrap(newRead.generation)
        XCTAssertNil(
            resolver.cachedPhoto(forEmail: email, capturedIn: oldGeneration),
            "A token from before the close answers nothing in a later generation"
        )
        XCTAssertEqual(
            resolver.cachedPhoto(forEmail: email, capturedIn: newGeneration)?.imageData,
            photoData
        )
    }

    /// Polls until `cache` refuses to capture a generation (its close has begun)
    /// or `timeout` elapses, returning whether it closed. The condition is
    /// checked before the deadline on every pass, so a stall longer than the
    /// timeout cannot fail a condition that came true during the stall.
    private func waitUntilClosed(
        _ cache: PersonCache,
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while await cache.captureAccountGeneration() != nil {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return true
    }

    /// `ProfilePhotoResolver` copy of `waitUntilClosed(_:)` for `PersonCache`:
    /// the condition is checked before the deadline on every pass, so a stall
    /// longer than the timeout cannot fail a condition that came true during
    /// the stall.
    private func waitUntilClosed(
        _ resolver: ProfilePhotoResolver,
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while await resolver.captureAccountGeneration() != nil {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return true
    }
}

/// Answers each address's avatar from a fixed map and no name.
private struct FixedAvatarContactsResolver: ContactsResolving {
    let avatars: [String: Data]

    func ensureAuthorization() async throws {}
    func lookup(email: String) async -> ContactMatch? { nil }
    func prewarm(emails: [String]) async {}

    func resolveAvatarData(for email: String) async -> Data? {
        avatars[EmailNormalizer.normalize(email)]
    }

    func resolveAvatarDataBatch(for emails: [String]) async -> [String: Data] {
        var found: [String: Data] = [:]
        for email in emails {
            let normalizedEmail = EmailNormalizer.normalize(email)
            found[normalizedEmail] = avatars[normalizedEmail]
        }
        return found
    }
}

private final class DirectContactMatchScript: @unchecked Sendable {
    private let lock = NSLock()
    private let email: String
    private let oldData: Data
    private let newData: Data
    private var _callCount = 0

    init(email: String, oldData: Data, newData: Data) {
        self.email = EmailNormalizer.normalize(email)
        self.oldData = oldData
        self.newData = newData
    }

    var callCount: Int {
        lock.withLock { _callCount }
    }

    func lookup(email: String) -> ContactMatch {
        lock.withLock {
            _callCount += 1
            if _callCount == 1 {
                return ContactMatch(
                    displayName: "Old Account Contact",
                    email: self.email,
                    imageData: oldData
                )
            }
            return ContactMatch(
                displayName: "New Account Contact",
                email: self.email,
                imageData: newData
            )
        }
    }
}

private actor GatedPersonDisplayNameFetches {
    private var firstStarted = false
    private var firstReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var callCount = 0

    func fetch(email: String) async -> String? {
        callCount += 1
        guard callCount == 1 else { return "New Account Name" }

        firstStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !firstReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return "Old Account Name"
    }

    func waitUntilFirstFetchStarts() async {
        guard !firstStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseFirstFetch() {
        firstReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor GatedSinglePhotoContactsResolver: ContactsResolving {
    private let oldData: Data
    private let newData: Data
    private var firstStarted = false
    private var firstReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var singleRequestCount = 0

    init(oldData: Data, newData: Data) {
        self.oldData = oldData
        self.newData = newData
    }

    func ensureAuthorization() async throws {}
    func lookup(email: String) async -> ContactMatch? { nil }
    func prewarm(emails: [String]) async {}

    func resolveAvatarData(for email: String) async -> Data? {
        singleRequestCount += 1
        guard singleRequestCount == 1 else { return newData }

        firstStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !firstReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return oldData
    }

    func resolveAvatarDataBatch(for emails: [String]) async -> [String: Data] { [:] }

    func waitUntilFirstRequestStarts() async {
        guard !firstStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseFirstRequest() {
        firstReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor GatedBatchPhotoContactsResolver: ContactsResolving {
    private let email: String
    private let oldData: Data
    private let newData: Data
    private var batchStarted = false
    private var batchReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(email: String, oldData: Data, newData: Data) {
        self.email = EmailNormalizer.normalize(email)
        self.oldData = oldData
        self.newData = newData
    }

    func ensureAuthorization() async throws {}
    func lookup(email: String) async -> ContactMatch? { nil }
    func prewarm(emails: [String]) async {}
    func resolveAvatarData(for email: String) async -> Data? { newData }

    func resolveAvatarDataBatch(for emails: [String]) async -> [String: Data] {
        batchStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !batchReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return [email: oldData]
    }

    func waitUntilBatchStarts() async {
        guard !batchStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseBatch() {
        batchReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}
