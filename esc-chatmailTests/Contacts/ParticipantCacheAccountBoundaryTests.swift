import CoreData
import Contacts
import XCTest
@testable import esc_chatmail

final class ParticipantCacheAccountBoundaryTests: XCTestCase {
    func testContactsResolverDirectLookupCannotPersistOrReturnAcrossAccountGeneration() async throws {
        let email = "direct-contact@example.com"
        let oldData = Data([0x21])
        let newData = Data([0x22])
        let matches = DirectContactMatchScript(
            email: email,
            oldData: oldData,
            newData: newData
        )
        let avatarSaves = GatedDirectContactAvatarSaver()
        let (testStack, coreDataStack) = try makePersonStore(email: email)
        _ = testStack
        let resolver = ContactsResolver(
            authorizationStatusProvider: { .authorized },
            coreDataStack: coreDataStack,
            contactLookup: { email in
                matches.lookup(email: email)
            },
            saveAvatar: { email, data in
                await avatarSaves.save(email: email, data: data)
            }
        )
        let closeCompletion = AccountCloseCompletionRecorder()

        let oldLookup = Task {
            await resolver.lookup(email: email)
        }
        await avatarSaves.waitUntilFirstSaveStarts()

        let closeTask = Task {
            await resolver.closeAccountWorkAndClear()
            closeCompletion.markFinished()
        }
        let didClose = await waitUntilClosed(resolver)
        XCTAssertTrue(didClose)

        // Reopen while the first generation is still draining to prove the
        // new lookup neither joins nor receives the old lookup's cache/write.
        await resolver.reopenAccountWork()
        let newMatch = await resolver.lookup(email: email)
        XCTAssertEqual(newMatch?.displayName, "New Account Contact")
        XCTAssertEqual(newMatch?.imageData, newData)
        XCTAssertFalse(
            closeCompletion.isFinished,
            "Close must drain the old direct writer before AuthSession can reset Core Data"
        )

        await avatarSaves.releaseFirstSave()
        await closeTask.value
        let oldMatch = await oldLookup.value
        XCTAssertNil(oldMatch)

        let persisted = try await persistedPerson(in: coreDataStack, email: email)
        XCTAssertEqual(persisted.displayName, "New Account Contact")
        XCTAssertEqual(persisted.avatarURL, "file:///direct-contact/22")

        let cachedMatch = await resolver.lookup(email: email)
        let lookupCallCount = matches.callCount
        XCTAssertEqual(cachedMatch?.displayName, "New Account Contact")
        XCTAssertEqual(
            lookupCallCount,
            2,
            "The old lookup must not replace the reopened contact cache"
        )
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
        let saves = AvatarSaveRecorder()
        let (testStack, coreDataStack) = try makePersonStore(email: email)
        _ = testStack
        let resolver = ProfilePhotoResolver(
            contactsResolver: contacts,
            coreDataStack: coreDataStack,
            saveAvatar: { email, data in
                await saves.save(email: email, data: data)
            },
            loadAvatar: { _ in nil },
            migrateAvatar: { _, _ in nil }
        )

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
        let persistedURL = try await persistedAvatarURL(in: coreDataStack, email: email)
        let savedPayloads = await saves.savedPayloads
        XCTAssertEqual(persistedURL, "file:///test-avatar/02")
        XCTAssertEqual(savedPayloads, [newData])

        let cachedPhoto = await resolver.resolvePhoto(for: email)
        let finalRequestCount = await contacts.singleRequestCount
        XCTAssertEqual(cachedPhoto?.imageData, newData)
        XCTAssertEqual(
            finalRequestCount,
            2,
            "The stale result must not replace the reopened generation's memory entry"
        )
    }

    // Revert-check: fails if `ProfilePhotoResolver.savePhotoURLToCache` loses its
    // `replacingURL:` parameter and the `|| person.avatarURL == expectedURL` clause,
    // or if `fetchPhoto`'s legacy-data-URL branch stops passing `replacingURL:
    // cachedURL`. The nil/empty-only write condition never overwrites the legacy
    // base64 URL, so the migrated file URL is never persisted and every later
    // resolution re-runs `migrateAvatar` (callCount 2, persisted URL still legacy).
    func testProfilePhotoResolverLegacyDataURLMigrationReplacesPersistedURLOnlyOnce() async throws {
        let email = "legacy-avatar@example.com"
        let imageData = Data([0x31, 0x32, 0x33])
        let legacyURL = "data:image/png;base64,\(imageData.base64EncodedString())"
        let migratedURL = "file:///test-avatar/migrated"
        let migrations = AvatarMigrationRecorder(fileURL: migratedURL)
        let (testStack, coreDataStack) = try makePersonStore(
            email: email,
            avatarURL: legacyURL
        )
        _ = testStack
        let resolver = ProfilePhotoResolver(
            contactsResolver: NoPhotoContactsResolver(),
            coreDataStack: coreDataStack,
            saveAvatar: { _, _ in nil },
            loadAvatar: { url in url == migratedURL ? imageData : nil },
            migrateAvatar: { email, dataURL in
                await migrations.migrate(email: email, dataURL: dataURL)
            }
        )

        let migratedPhoto = await resolver.resolvePhoto(for: email)
        let persistedMigratedURL = try await persistedAvatarURL(
            in: coreDataStack,
            email: email
        )

        XCTAssertEqual(migratedPhoto?.imageData, imageData)
        XCTAssertEqual(persistedMigratedURL, migratedURL)

        // Force the second resolution through Core Data instead of the memory
        // cache. It should load the persisted file URL without migrating again.
        await resolver.clearCache()
        let reloadedPhoto = await resolver.resolvePhoto(for: email)
        let migrationCallCount = await migrations.callCount

        XCTAssertEqual(reloadedPhoto?.imageData, imageData)
        XCTAssertEqual(migrationCallCount, 1)
    }

    // Revert-check: the `XCTAssertNil(stalePhoto)` half fails if `resolvePhoto`'s
    // trailing `guard isCurrentAccountGeneration(generation)` (or `fetchPhoto`'s
    // post-`migrateAvatar` re-check) is removed — the parked migration would publish
    // the closed account's base64 avatar into the reopened generation.
    // HONEST SCOPE: the `persistedURL == currentURL` half cannot fail under a revert
    // of the new `replacingURL:` narrowing; reverting makes the write condition
    // stricter, so it only pins that widening the condition stays fenced by the
    // generation guard rather than clobbering the new account's avatar.
    func testProfilePhotoResolverStaleLegacyMigrationCannotOverwriteReopenedGeneration() async throws {
        let email = "stale-legacy-avatar@example.com"
        let legacyData = Data([0x41])
        let currentData = Data([0x42])
        let legacyURL = "data:image/png;base64,\(legacyData.base64EncodedString())"
        let staleMigratedURL = "file:///test-avatar/stale"
        let currentURL = "file:///test-avatar/current"
        let migrations = GatedAvatarMigration(fileURL: staleMigratedURL)
        let (testStack, coreDataStack) = try makePersonStore(
            email: email,
            avatarURL: legacyURL
        )
        _ = testStack
        let resolver = ProfilePhotoResolver(
            contactsResolver: NoPhotoContactsResolver(),
            coreDataStack: coreDataStack,
            saveAvatar: { _, _ in nil },
            loadAvatar: { url in url == currentURL ? currentData : nil },
            migrateAvatar: { email, dataURL in
                await migrations.migrate(email: email, dataURL: dataURL)
            }
        )

        let oldRequest = Task {
            await resolver.resolvePhoto(for: email)
        }
        await migrations.waitUntilStarted()

        let closeTask = Task {
            await resolver.closeAccountWorkAndClear()
        }
        let didClose = await waitUntilClosed(resolver)
        XCTAssertTrue(didClose)

        await resolver.reopenAccountWork()
        try await setPersistedAvatarURL(
            currentURL,
            in: coreDataStack,
            email: email
        )
        let currentPhoto = await resolver.resolvePhoto(for: email)
        XCTAssertEqual(currentPhoto?.imageData, currentData)

        await migrations.release()
        await closeTask.value
        let stalePhoto = await oldRequest.value
        let persistedURL = try await persistedAvatarURL(in: coreDataStack, email: email)

        XCTAssertNil(stalePhoto)
        XCTAssertEqual(persistedURL, currentURL)
    }

    func testProfilePhotoResolverStaleBatchPrefetchCannotPersistOrReplaceNewMemory() async throws {
        let email = "prefetch@example.com"
        let oldData = Data([0x0A])
        let newData = Data([0x0B])
        let contacts = GatedBatchPhotoContactsResolver(
            email: email,
            oldData: oldData,
            newData: newData
        )
        let saves = AvatarSaveRecorder()
        let (testStack, coreDataStack) = try makePersonStore(email: email)
        _ = testStack
        let resolver = ProfilePhotoResolver(
            contactsResolver: contacts,
            coreDataStack: coreDataStack,
            saveAvatar: { email, data in
                await saves.save(email: email, data: data)
            },
            loadAvatar: { _ in nil },
            migrateAvatar: { _, _ in nil }
        )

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

        let persistedURL = try await persistedAvatarURL(in: coreDataStack, email: email)
        let savedPayloads = await saves.savedPayloads
        let finalPhoto = await resolver.resolvePhoto(for: email)
        XCTAssertEqual(persistedURL, "file:///test-avatar/0b")
        XCTAssertEqual(savedPayloads, [newData])
        XCTAssertEqual(
            finalPhoto?.imageData,
            newData,
            "A stale batch result must not replace reopened memory"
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

    /// `ContactsResolver` copy of `waitUntilClosed(_:)` for `PersonCache`: the
    /// condition is checked before the deadline on every pass, so a stall
    /// longer than the timeout cannot fail a condition that came true during
    /// the stall.
    private func waitUntilClosed(
        _ resolver: ContactsResolver,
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

    private func makePersonStore(
        email: String,
        avatarURL: String? = nil
    ) throws -> (TestCoreDataStack, CoreDataStack) {
        let testStack = TestCoreDataStack()
        let person = PersonBuilder.emailOnly(email, in: testStack.viewContext)
        person.avatarURL = avatarURL
        try testStack.saveViewContext()
        return (
            testStack,
            CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        )
    }

    private func persistedAvatarURL(
        in coreDataStack: CoreDataStack,
        email: String
    ) async throws -> String? {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = Person.fetchRequest()
            request.predicate = NSPredicate(format: "email == %@", email)
            request.fetchLimit = 1
            return try context.fetch(request).first?.avatarURL
        }
    }

    private func setPersistedAvatarURL(
        _ avatarURL: String,
        in coreDataStack: CoreDataStack,
        email: String
    ) async throws {
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let request = Person.fetchRequest()
            request.predicate = NSPredicate(format: "email == %@", email)
            request.fetchLimit = 1
            let person = try XCTUnwrap(context.fetch(request).first)
            person.avatarURL = avatarURL
            try context.save()
        }
    }

    private func persistedPerson(
        in coreDataStack: CoreDataStack,
        email: String
    ) async throws -> (displayName: String?, avatarURL: String?) {
        let context = coreDataStack.newBackgroundContext()
        return try await context.perform {
            let request = Person.fetchRequest()
            request.predicate = NSPredicate(format: "email == %@", email)
            request.fetchLimit = 1
            let person = try context.fetch(request).first
            return (person?.displayName, person?.avatarURL)
        }
    }
}

private struct NoPhotoContactsResolver: ContactsResolving {
    func ensureAuthorization() async throws {}
    func lookup(email: String) async -> ContactMatch? { nil }
    func prewarm(emails: [String]) async {}
}

private actor AvatarMigrationRecorder {
    private let fileURL: String
    private(set) var callCount = 0

    init(fileURL: String) {
        self.fileURL = fileURL
    }

    func migrate(email: String, dataURL: String) -> String {
        callCount += 1
        return fileURL
    }
}

private actor GatedAvatarMigration {
    private let fileURL: String
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(fileURL: String) {
        self.fileURL = fileURL
    }

    func migrate(email: String, dataURL: String) async -> String {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !released {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return fileURL
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private final class AccountCloseCompletionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    var isFinished: Bool {
        lock.withLock { finished }
    }

    func markFinished() {
        lock.withLock { finished = true }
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

private actor GatedDirectContactAvatarSaver {
    private var firstSaveStarted = false
    private var firstSaveReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var callCount = 0

    func save(email: String, data: Data) async -> String? {
        callCount += 1
        guard callCount == 1 else {
            return avatarURL(for: data)
        }

        firstSaveStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !firstSaveReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return avatarURL(for: data)
    }

    func waitUntilFirstSaveStarts() async {
        guard !firstSaveStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseFirstSave() {
        firstSaveReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func avatarURL(for data: Data) -> String {
        let suffix = data.map { String(format: "%02x", $0) }.joined()
        return "file:///direct-contact/\(suffix)"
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

private actor AvatarSaveRecorder {
    private(set) var savedPayloads: [Data] = []

    func save(email: String, data: Data) -> String {
        savedPayloads.append(data)
        let suffix = data.map { String(format: "%02x", $0) }.joined()
        return "file:///test-avatar/\(suffix)"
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
