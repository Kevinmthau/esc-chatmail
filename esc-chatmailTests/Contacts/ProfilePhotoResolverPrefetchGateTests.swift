import CoreData
import XCTest
@testable import esc_chatmail

/// F19: `ProfilePhotoResolver.prefetchPhotos(for:)` must skip emails the
/// memory cache already resolves and must not start the Contacts batch
/// lookup once its task is cancelled. Recurring prefetch callers (chat-list
/// reloads, sync batches) previously re-enumerated the address book and
/// rewrote avatars for warm entries on every call.
final class ProfilePhotoResolverPrefetchGateTests: XCTestCase {
    private var testStack: TestCoreDataStack!

    override func tearDown() {
        testStack = nil
        super.tearDown()
    }

    // Revert-check: ProfilePhotoResolver.prefetchPhotos's memory-cache gate
    // (the unexpiredCachedPhoto filter ahead of resolveAvatarDataBatch) —
    // without it every warm email re-runs the Contacts batch enumeration.
    func testPrefetchPhotos_allEmailsMemoryCached_skipsContactsBatchLookup() async throws {
        let email = "warm@example.com"
        let contacts = RecordingContactsResolver(avatarsByNormalizedEmail: [:])
        let resolver = try makeResolver(contactsResolver: contacts, personEmails: [email])

        // Warm the memory cache: no contact match and no persisted avatar URL
        // caches a negative entry, which resolvePhoto answers without lookup.
        _ = await resolver.resolvePhoto(for: email)

        await resolver.prefetchPhotos(for: [email])

        let batchRequests = await contacts.batchRequests
        XCTAssertTrue(
            batchRequests.isEmpty,
            "A memory-cached email must not reach the Contacts batch lookup"
        )
    }

    // Revert-check: ProfilePhotoResolver.prefetchPhotos's memory-cache gate —
    // it must pass genuinely uncached emails through unchanged: the batch
    // receives exactly the uncached ones and their photos still land in the
    // memory cache.
    func testPrefetchPhotos_mixedCachedAndUncachedEmails_batchesOnlyUncached() async throws {
        let warmEmail = "warm@example.com"
        let coldEmail = "cold@example.com"
        let coldData = Data([0x0C])
        let contacts = RecordingContactsResolver(
            avatarsByNormalizedEmail: [EmailNormalizer.normalize(coldEmail): coldData]
        )
        let resolver = try makeResolver(
            contactsResolver: contacts,
            personEmails: [warmEmail, coldEmail]
        )

        _ = await resolver.resolvePhoto(for: warmEmail)
        await resolver.prefetchPhotos(for: [warmEmail, coldEmail])

        let batchRequests = await contacts.batchRequests
        XCTAssertEqual(batchRequests, [[coldEmail]])

        // The uncached email was fully processed: its photo now answers from
        // the memory cache without any further single Contacts lookup.
        let coldPhoto = await resolver.resolvePhoto(for: coldEmail)
        XCTAssertEqual(coldPhoto?.imageData, coldData)
        let singleRequests = await contacts.singleRequests
        XCTAssertEqual(singleRequests, [EmailNormalizer.normalize(warmEmail)])
    }

    // Revert-check: ProfilePhotoResolver.prefetchPhotos's Task.isCancelled
    // guard immediately before resolveAvatarDataBatch — without it a
    // superseded prefetch task still starts the Contacts enumeration.
    func testPrefetchPhotos_cancelledBeforeBatchLookup_neverStartsContactsEnumeration() async throws {
        let email = "cold@example.com"
        let contacts = RecordingContactsResolver(avatarsByNormalizedEmail: [:])
        let resolver = try makeResolver(contactsResolver: contacts, personEmails: [email])

        let task = Task {
            // Condition-bounded, not a fixed yield count: the unconditional
            // cancel() below guarantees this loop terminates, and it makes
            // prefetchPhotos run with cancellation already observed.
            while !Task.isCancelled {
                await Task.yield()
            }
            await resolver.prefetchPhotos(for: [email])
        }
        task.cancel()
        await task.value

        let batchRequests = await contacts.batchRequests
        XCTAssertTrue(
            batchRequests.isEmpty,
            "A cancelled prefetch must not start the Contacts batch lookup"
        )
    }

    // MARK: - A clear during a request (contacts-person#5)

    /// A photo read before a change in Contacts cleared the cache is not stored after the
    /// clear: the next request asks again and gets the new photo. Until 2026-11-28 the old
    /// answer, a miss included, was stored for 24 hours.
    // Revert-check: `guard cacheGeneration == cacheGenerationAtStart` before the store in
    // `resolvePhoto` (the old photo is stored after the clear and answered again).
    func testResolvePhoto_anAnswerReadBeforeAClear_isNotStoredAfterIt() async throws {
        let email = "friend@example.com"
        let contacts = GatedPhotoContactsResolver(firstPhoto: Data([0x01]), laterPhoto: Data([0x02]))
        let resolver = try makeResolver(contactsResolver: contacts, personEmails: [email])

        let inFlight = Task { await resolver.resolvePhoto(for: email) }
        await waitUntil { await contacts.requestCount == 1 }
        await resolver.clearCache()
        await contacts.releaseFirst()
        let before = await inFlight.value
        let after = await resolver.resolvePhoto(for: email)

        XCTAssertEqual(before?.imageData, Data([0x01]), "The caller that asked before the clear gets its answer")
        XCTAssertEqual(after?.imageData, Data([0x02]))
        let requestCount = await contacts.requestCount
        XCTAssertEqual(requestCount, 2)
    }

    /// A request made after the clear does not join one made before it.
    // Revert-check: `cacheGeneration` in `RequestKey` (the second request joins the first
    // and Contacts is asked once).
    func testResolvePhoto_aRequestAfterAClear_doesNotJoinOneMadeBeforeIt() async throws {
        let email = "friend@example.com"
        let contacts = GatedPhotoContactsResolver(firstPhoto: Data([0x01]), laterPhoto: Data([0x02]))
        let resolver = try makeResolver(contactsResolver: contacts, personEmails: [email])

        let first = Task { await resolver.resolvePhoto(for: email) }
        await waitUntil { await contacts.requestCount == 1 }
        await resolver.clearCache()
        let second = Task { await resolver.resolvePhoto(for: email) }
        await waitUntil { await contacts.requestCount == 2 }
        await contacts.releaseFirst()

        let secondPhoto = await second.value
        _ = await first.value
        XCTAssertEqual(secondPhoto?.imageData, Data([0x02]))
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is checked
    /// before the deadline on every pass.
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    // MARK: - Helpers

    private func makeResolver(
        contactsResolver: any ContactsResolving,
        personEmails: [String]
    ) throws -> ProfilePhotoResolver {
        let stack = TestCoreDataStack()
        testStack = stack
        for email in personEmails {
            _ = PersonBuilder.emailOnly(email, in: stack.viewContext)
        }
        try stack.saveViewContext()
        return ProfilePhotoResolver(
            contactsResolver: contactsResolver,
            coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer),
            saveAvatar: { _, _ in nil },
            loadAvatar: { _ in nil },
            migrateAvatar: { _, _ in nil }
        )
    }
}

/// Hermetic ContactsResolving recorder: never touches CNContactStore (so the
/// suite passes regardless of the simulator's Contacts TCC state) and records
/// every single and batch avatar request so tests can assert the prefetch
/// gate short-circuits before the batch lookup.
private actor RecordingContactsResolver: ContactsResolving {
    private let avatarsByNormalizedEmail: [String: Data]
    private(set) var batchRequests: [[String]] = []
    private(set) var singleRequests: [String] = []

    init(avatarsByNormalizedEmail: [String: Data]) {
        self.avatarsByNormalizedEmail = avatarsByNormalizedEmail
    }

    func ensureAuthorization() async throws {}
    func lookup(email: String) async -> ContactMatch? { nil }
    func prewarm(emails: [String]) async {}

    func resolveAvatarData(for email: String) async -> Data? {
        singleRequests.append(email)
        return avatarsByNormalizedEmail[EmailNormalizer.normalize(email)]
    }

    func resolveAvatarDataBatch(for emails: [String]) async -> [String: Data] {
        batchRequests.append(emails)
        var results: [String: Data] = [:]
        for email in emails {
            let normalized = EmailNormalizer.normalize(email)
            if let data = avatarsByNormalizedEmail[normalized] {
                results[normalized] = data
            }
        }
        return results
    }
}

/// Holds its first photo request until the test releases it, and answers it with
/// `firstPhoto`; every later request answers `laterPhoto` at once.
private actor GatedPhotoContactsResolver: ContactsResolving {
    private let firstPhoto: Data
    private let laterPhoto: Data
    private var firstReleased = false
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private(set) var requestCount = 0

    init(firstPhoto: Data, laterPhoto: Data) {
        self.firstPhoto = firstPhoto
        self.laterPhoto = laterPhoto
    }

    func releaseFirst() {
        firstReleased = true
        firstWaiter?.resume()
        firstWaiter = nil
    }

    func ensureAuthorization() async throws {}
    func lookup(email: String) async -> ContactMatch? { nil }
    func prewarm(emails: [String]) async {}

    func resolveAvatarData(for email: String) async -> Data? {
        requestCount += 1
        guard requestCount == 1 else { return laterPhoto }
        if !firstReleased {
            await withCheckedContinuation { firstWaiter = $0 }
        }
        return firstPhoto
    }

    func resolveAvatarDataBatch(for emails: [String]) async -> [String: Data] { [:] }
}
