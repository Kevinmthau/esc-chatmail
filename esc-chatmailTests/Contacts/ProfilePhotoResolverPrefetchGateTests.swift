import XCTest
@testable import esc_chatmail

/// F19: `ProfilePhotoResolver.prefetchPhotos(for:)` must skip emails the
/// memory cache already resolves and must not start the Contacts batch
/// lookup once its task is cancelled. Recurring prefetch callers (chat-list
/// reloads, sync batches) previously re-enumerated the address book and
/// rewrote avatars for warm entries on every call. Also what a photo is: the live
/// match's, answered from memory after the first read (architecture review 2026-11,
/// contacts-person#4).
final class ProfilePhotoResolverPrefetchGateTests: XCTestCase {

    // Revert-check: ProfilePhotoResolver.prefetchPhotos's memory-cache gate
    // (the unexpiredCachedPhoto filter ahead of resolveAvatarDataBatch) —
    // without it every warm email re-runs the Contacts batch enumeration.
    func testPrefetchPhotos_allEmailsMemoryCached_skipsContactsBatchLookup() async throws {
        let email = "warm@example.com"
        let contacts = RecordingContactsResolver(avatarsByNormalizedEmail: [:])
        let resolver = makeResolver(contactsResolver: contacts)

        // Warm the memory cache: no contact match caches a negative entry,
        // which resolvePhoto answers without lookup.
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
        let resolver = makeResolver(contactsResolver: contacts)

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
        let resolver = makeResolver(contactsResolver: contacts)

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

    // MARK: - What a photo is (contacts-person#4)

    /// A row draws its avatar on every mount, so after the first read the photo comes
    /// from memory and Contacts is not asked again.
    // Revert-check: the `unexpiredCachedPhoto` check in `resolvePhoto` (each read asks
    // the resolver: two single requests).
    func testResolvePhoto_secondRead_isAnsweredFromMemory() async {
        let email = "friend@example.com"
        let contacts = RecordingContactsResolver(
            avatarsByNormalizedEmail: [EmailNormalizer.normalize(email): Data([0x01])]
        )
        let resolver = makeResolver(contactsResolver: contacts)

        let first = await resolver.resolvePhoto(for: email)
        let second = await resolver.resolvePhoto(for: email)

        XCTAssertEqual(first?.imageData, Data([0x01]))
        XCTAssertEqual(second?.imageData, Data([0x01]))
        let singleRequests = await contacts.singleRequests
        XCTAssertEqual(singleRequests.count, 1)
    }

    /// The photo is the live match's: once the cache is cleared (a change in Contacts
    /// clears it), a changed photo is the new one and a removed photo, or one no longer
    /// readable, is none. Until 2026-11-28 the stored file was answered first, so either
    /// stayed until sign-out.
    // HONEST SCOPE: no one line of the resolver reverts this; the stored-file branch it
    // pins the absence of is gone, along with the Core Data stack it read through.
    func testResolvePhoto_afterAClear_followsContacts() async {
        let email = "friend@example.com"
        let contacts = RecordingContactsResolver(
            avatarsByNormalizedEmail: [EmailNormalizer.normalize(email): Data([0x01])]
        )
        let resolver = makeResolver(contactsResolver: contacts)

        let original = await resolver.resolvePhoto(for: email)
        await contacts.setAvatar(Data([0x02]), for: email)
        await resolver.clearCache()
        let changed = await resolver.resolvePhoto(for: email)
        await contacts.setAvatar(nil, for: email)
        await resolver.clearCache()
        let removed = await resolver.resolvePhoto(for: email)

        XCTAssertEqual(original?.imageData, Data([0x01]))
        XCTAssertEqual(changed?.imageData, Data([0x02]))
        XCTAssertNil(removed)
    }

    /// A photo read reaches Contacts on the resolvers' actors, never on the main thread,
    /// though the row that asks is on it.
    // HONEST SCOPE: this pins actor isolation (both resolvers are actors); no one line
    // reverts it.
    @MainActor
    func testResolvePhoto_readsContactsOffTheMainThread() async {
        let readThreads = ReadThreadRecorder()
        let contacts = ContactsResolver(
            authorizationStatusProvider: { .authorized },
            contactLookup: { email in
                readThreads.record(isMainThread: Thread.isMainThread)
                return ContactMatch(displayName: "Friend", email: email, imageData: Data([0x03]))
            }
        )
        let resolver = makeResolver(contactsResolver: contacts)

        let photo = await resolver.resolvePhoto(for: "friend@example.com")

        XCTAssertEqual(photo?.imageData, Data([0x03]))
        XCTAssertEqual(readThreads.reads, [false])
    }

    // MARK: - Helpers

    private func makeResolver(contactsResolver: any ContactsResolving) -> ProfilePhotoResolver {
        ProfilePhotoResolver(contactsResolver: contactsResolver)
    }
}

/// Whether each Contacts read ran on the main thread.
///
/// `@unchecked Sendable`: `lock` guards `reads`.
private final class ReadThreadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _reads: [Bool] = []

    var reads: [Bool] { lock.withLock { _reads } }

    func record(isMainThread: Bool) {
        lock.withLock { _reads.append(isMainThread) }
    }
}

/// Hermetic ContactsResolving recorder: never touches CNContactStore (so the
/// suite passes regardless of the simulator's Contacts TCC state) and records
/// every single and batch avatar request so tests can assert the prefetch
/// gate short-circuits before the batch lookup.
private actor RecordingContactsResolver: ContactsResolving {
    private var avatarsByNormalizedEmail: [String: Data]
    private(set) var batchRequests: [[String]] = []
    private(set) var singleRequests: [String] = []

    init(avatarsByNormalizedEmail: [String: Data]) {
        self.avatarsByNormalizedEmail = avatarsByNormalizedEmail
    }

    func setAvatar(_ data: Data?, for email: String) {
        avatarsByNormalizedEmail[EmailNormalizer.normalize(email)] = data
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
