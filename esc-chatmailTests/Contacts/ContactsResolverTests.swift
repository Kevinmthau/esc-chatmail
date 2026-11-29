import XCTest
import Contacts
@testable import esc_chatmail

final class ContactsResolverTests: XCTestCase {
    func testCreateMatchUsesOrganizationNameWhenFullNameIsUnavailable() async {
        let contact = CNMutableContact()
        contact.organizationName = "Gables Station"
        contact.emailAddresses = [
            CNLabeledValue(label: CNLabelWork, value: "announcements@gables.example" as NSString)
        ]

        let match = await ContactsResolver.shared.createMatch(
            from: contact.copy() as! CNContact,
            email: "announcements@gables.example"
        )

        XCTAssertEqual(match.displayName, "Gables Station")
    }

    func testLookupAtNotDeterminedReturnsNilWithoutPresentingThePrompt() async {
        let authState = AuthorizationStateBox(.notDetermined)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: {
                authState.recordRequest()
                return true
            }
        )

        let match = await resolver.lookup(email: "someone@example.com")

        XCTAssertNil(match)
        XCTAssertEqual(authState.requestCount, 0)
    }

    func testEnsureAuthorizationThrowsNotDeterminedInsteadOfRequesting() async {
        let authState = AuthorizationStateBox(.notDetermined)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: {
                authState.recordRequest()
                return true
            }
        )

        do {
            try await resolver.ensureAuthorization()
            XCTFail("Expected accessNotDetermined")
        } catch {
            guard case ContactsError.accessNotDetermined = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        XCTAssertEqual(authState.requestCount, 0)
    }

    func testRequestAccessIfNeededDeduplicatesConcurrentCallers() async {
        let authState = AuthorizationStateBox(.notDetermined)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: {
                authState.recordRequest()
                // Hold the request open long enough for the other callers to pile in.
                try? await Task.sleep(nanoseconds: 100_000_000)
                authState.set(.authorized)
                return true
            }
        )

        let statuses = await withTaskGroup(of: CNAuthorizationStatus.self) { group in
            for _ in 0..<5 {
                group.addTask { await resolver.requestAccessIfNeeded() }
            }
            return await group.reduce(into: [CNAuthorizationStatus]()) { $0.append($1) }
        }

        XCTAssertEqual(authState.requestCount, 1)
        XCTAssertEqual(statuses, Array(repeating: .authorized, count: 5))
    }

    func testRequestAccessIfNeededSkipsRequestWhenAlreadyDetermined() async {
        let authState = AuthorizationStateBox(.denied)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: {
                authState.recordRequest()
                return true
            }
        )

        let status = await resolver.requestAccessIfNeeded()

        XCTAssertEqual(status, .denied)
        XCTAssertEqual(authState.requestCount, 0)
    }

    // MARK: - Misses (architecture review 2026-11, contacts-person#2)

    /// A Gmail address on no card: the predicate cannot match it once its dots are
    /// stripped, so the search walks the address book. The miss is cached, so the second
    /// lookup walks nothing. Until 2026-11-28 every bubble load, rollup rebuild and
    /// prewarm of such a sender walked it again.
    // Revert-check: `isKnownMiss` in `lookup` (the second lookup walks the address book
    // again: two enumerations).
    func testLookup_gmailAddressOnNoCard_walksTheAddressBookOnce() async throws {
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let (resolver, _) = try makeResolver(store: store)

        let first = await resolver.lookup(email: "nobody.here@gmail.com")
        let second = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(store.enumerationCount, 1)
        XCTAssertEqual(store.predicateSearchCount, 1)
    }

    /// A change in Contacts makes a cached miss no answer: the card added since is found.
    // Revert-check: `generation.bump()` in the resolver's `CNContactStoreDidChange`
    // observer (the miss stays current and the new card is never asked for).
    func testLookup_storeChangeOnTheInjectedCenter_asksAgainAndFindsTheNewCard() async throws {
        let center = NotificationCenter()
        let store = CountingContactStore(contacts: [])
        let (resolver, _) = try makeResolver(store: store, notificationCenter: center)

        let before = await resolver.lookup(email: "new.friend@gmail.com")
        XCTAssertNil(before)
        store.add(Self.card("New Friend", "new.friend@gmail.com"))
        center.post(name: .CNContactStoreDidChange, object: nil)
        let after = await resolver.lookup(email: "new.friend@gmail.com")

        XCTAssertEqual(after?.displayName, "New Friend")
        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// Closing the account's work clears the misses with everything else, so a reopened
    /// account asks again.
    // Revert-check: `missCache.removeAllObjects()` and `contactsGeneration.bump()` in
    // `invalidateAllCache`, together (either alone makes the cached miss no answer).
    func testLookup_closeAndReopen_asksAgain() async throws {
        let store = CountingContactStore(contacts: [])
        let (resolver, _) = try makeResolver(store: store)

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        await resolver.closeAccountWorkAndClear()
        await resolver.reopenAccountWork()
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// A change in Contacts while a search is running: what the search found was read
    /// before the change, so it is not cached as current.
    // Revert-check: `let readGeneration = contactsGeneration.current` taken before the
    // search in `searchAndRecordMiss` (read after it, the stamp is the changed generation
    // and the second lookup walks nothing).
    func testLookup_storeChangeDuringTheSearch_isNotCachedAsCurrent() async throws {
        let center = NotificationCenter()
        let store = CountingContactStore(contacts: [])
        store.onEnumerate = {
            center.post(name: .CNContactStoreDidChange, object: nil)
        }
        let (resolver, _) = try makeResolver(store: store, notificationCenter: center)

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        store.onEnumerate = nil
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// A walk that failed is no miss: a failed read is never "on no card".
    // Revert-check: `return .failed` in `searchContactByEnumeration`'s catch (answered
    // as `.notFound`, the failure is cached as a miss and the second lookup walks
    // nothing).
    func testLookup_failedWalk_isNotCachedAsAMiss() async throws {
        let store = CountingContactStore(contacts: [])
        store.failsEnumeration = true
        let (resolver, _) = try makeResolver(store: store)

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        store.failsEnumeration = false
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// An authorization change makes a cached miss no answer.
    // Revert-check: `contactsGeneration.bump()` in `ensureAuthorization` (after the
    // grant comes back, the miss read before the withdrawal is still taken).
    func testLookup_authorizationChange_asksAgain() async throws {
        let authState = AuthorizationStateBox(.authorized)
        let store = CountingContactStore(contacts: [])
        let (resolver, _) = try makeResolver(store: store, status: { authState.status })

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        authState.set(.denied)
        let whileDenied = await resolver.lookup(email: "nobody.here@gmail.com")
        authState.set(.authorized)
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertNil(whileDenied)
        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// A miss is cached only with full access: under limited access a card the user did
    /// not share can list the address.
    // Revert-check: `authorizationStatus == .authorized` in `searchAndRecordMiss`
    // (under limited access the second lookup walks nothing).
    func testLookup_limitedAccess_cachesNoMiss() async throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("Limited Contacts access exists from iOS 18")
        }
        #if os(macOS)
        throw XCTSkip("The app treats no macOS status as limited access")
        #else
        let store = CountingContactStore(contacts: [])
        let (resolver, _) = try makeResolver(store: store, status: { .limited })

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertEqual(store.enumerationCount, 2)
        #endif
    }

    /// A prewarm records its misses, so the lookup after it walks nothing.
    // Revert-check: `searchAndRecordMiss(for:)` in `prewarm` (with a bare search there,
    // the lookup walks the address book again).
    func testPrewarm_recordsItsMisses() async throws {
        let store = CountingContactStore(contacts: [])
        let (resolver, _) = try makeResolver(store: store)

        await resolver.prewarm(emails: ["nobody.here@gmail.com"])
        let match = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertNil(match)
        XCTAssertEqual(store.enumerationCount, 1)
    }

    /// A photo batch leaves out an address a search found on no card.
    // Revert-check: the `isKnownMiss` filter in `resolveAvatarDataBatch` (the batch
    // asks the store for it again: two predicate searches).
    func testAvatarBatch_leavesOutAKnownMiss() async throws {
        let store = CountingContactStore(contacts: [])
        let (resolver, _) = try makeResolver(store: store)

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        let photos = await resolver.resolveAvatarDataBatch(for: ["nobody.here@gmail.com"])

        XCTAssertEqual(photos, [:])
        XCTAssertEqual(store.predicateSearchCount, 1)
    }

    /// A predicate search that failed is no miss either.
    // Revert-check: `return .failed` in `searchContactResult`'s catch (answered as
    // `.notFound`, the failure is cached as a miss and the second lookup asks nothing).
    func testLookup_failedPredicateSearch_isNotCachedAsAMiss() async throws {
        let store = CountingContactStore(contacts: [])
        store.failsPredicateSearch = true
        let (resolver, _) = try makeResolver(store: store)

        _ = await resolver.lookup(email: "someone@example.com")
        store.failsPredicateSearch = false
        _ = await resolver.lookup(email: "someone@example.com")

        XCTAssertEqual(store.predicateSearchCount, 2)
    }

    /// A settled change in Contacts clears the matches, so a renamed card is read again,
    /// and keeps the misses cached since the change was posted: the observer already moved
    /// the generation for it, and a second move walked the address book again for them.
    // Revert-check: `cache.removeAllObjects()` in `invalidateMatchesAfterStoreChange`
    // (the old name is answered), and no generation move there (with
    // `contactsGeneration.bump()` added, the miss is walked for again: two walks).
    func testSettledStoreChange_clearsMatches_andKeepsMissesReadSinceThePost() async throws {
        let center = NotificationCenter()
        let store = CountingContactStore(contacts: [Self.card("Bob", "bob@example.com")])
        let (resolver, _) = try makeResolver(store: store, notificationCenter: center)
        let before = await resolver.lookup(email: "bob@example.com")
        XCTAssertEqual(before?.displayName, "Bob")

        store.replaceAll(with: [Self.card("Robert", "bob@example.com")])
        center.post(name: .CNContactStoreDidChange, object: nil)
        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        await resolver.invalidateMatchesAfterStoreChange()
        let renamed = await resolver.lookup(email: "bob@example.com")
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertEqual(renamed?.displayName, "Robert")
        XCTAssertEqual(store.enumerationCount, 1, "The miss read after the post is still an answer")
    }

    /// An edit's invalidation removes that address's entries only, not every miss.
    // Revert-check: no generation move in `invalidateCache(for:)` (with
    // `contactsGeneration.bump()` there, the other address's miss is walked for again).
    func testInvalidateCacheForAnAddress_keepsTheOtherMisses() async throws {
        let store = CountingContactStore(contacts: [])
        let (resolver, _) = try makeResolver(store: store)
        _ = await resolver.lookup(email: "first.miss@gmail.com")
        _ = await resolver.lookup(email: "second.miss@gmail.com")
        XCTAssertEqual(store.enumerationCount, 2)

        await resolver.invalidateCache(for: "first.miss@gmail.com")
        _ = await resolver.lookup(email: "second.miss@gmail.com")
        XCTAssertEqual(store.enumerationCount, 2, "The other address's miss is still an answer")
        _ = await resolver.lookup(email: "first.miss@gmail.com")
        XCTAssertEqual(store.enumerationCount, 3, "The edited address is asked again")
    }

    /// A status the access request is the first to see moves the generation, as a status
    /// `ensureAuthorization` is the first to see does.
    // Revert-check: the `contactsGeneration.bump()` before the first assignment of
    // `authorizationStatus` in `requestAccessIfNeeded`.
    // HONEST SCOPE: no lookup's answer differs today (a status seen first here is seen
    // again by the next `ensureAuthorization` only if it changes once more), so this asks
    // the generation itself.
    func testRequestAccessIfNeeded_aStatusSeenFirstThere_movesTheGeneration() async {
        let authState = AuthorizationStateBox(.authorized)
        let resolver = ContactsResolver(
            authorizationStatusProvider: { authState.status },
            accessRequester: { true },
            contactReader: CountingContactStore(contacts: []),
            notificationCenter: NotificationCenter()
        )
        let before = await resolver.currentContactsGeneration

        authState.set(.denied)
        _ = await resolver.requestAccessIfNeeded()
        let after = await resolver.currentContactsGeneration

        XCTAssertNotEqual(after, before)
    }

    /// The walk's fallback keeps the card it took before the seam: the first one, in the
    /// store's order, that lists the address in any dotted form.
    func testLookup_dottedGmailCards_resolveToTheFirstWalkedCard() async throws {
        let first = Self.card("First Card", "f.ir.st@gmail.com")
        let second = Self.card("Second Card", "fi.rst@gmail.com")
        let store = CountingContactStore(contacts: [Self.card("Unrelated", "other@example.com"), first, second])
        let (resolver, _) = try makeResolver(store: store)

        let match = await resolver.lookup(email: "first@gmail.com")

        XCTAssertEqual(match?.contactIdentifier, first.identifier)
        XCTAssertEqual(match?.displayName, "First Card")
    }

    // MARK: - Fixture

    private func makeResolver(
        store: CountingContactStore,
        status: @escaping () -> CNAuthorizationStatus = { .authorized },
        notificationCenter: NotificationCenter = NotificationCenter()
    ) throws -> (ContactsResolver, TestCoreDataStack) {
        // A match writes its Person through `updatePerson`; keep that in a store of the
        // test's own.
        let testStack = TestCoreDataStack()
        let resolver = ContactsResolver(
            authorizationStatusProvider: status,
            coreDataStack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            saveAvatar: { _, _ in nil },
            contactReader: store,
            notificationCenter: notificationCenter
        )
        return (resolver, testStack)
    }

    private static func card(_ givenName: String, _ email: String) -> CNContact {
        let contact = CNMutableContact()
        contact.givenName = givenName
        contact.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: email as NSString)]
        return contact.copy() as! CNContact
    }
}

/// An address book of the test's own, which counts what the resolver reads of it. Its
/// predicate search matches an address as typed, ignoring case, as Contacts does; the
/// walk visits the cards in the order they were given.
///
/// `@unchecked Sendable`: `lock` guards the cards, the counts and the switches.
private final class CountingContactStore: ContactStoreReading, @unchecked Sendable {
    private let lock = NSLock()
    private var contacts: [CNContact]
    private var _predicateSearchCount = 0
    private var _enumerationCount = 0
    private var _failsEnumeration = false
    private var _failsPredicateSearch = false
    private var _onEnumerate: (() -> Void)?

    init(contacts: [CNContact]) {
        self.contacts = contacts
    }

    var predicateSearchCount: Int { lock.withLock { _predicateSearchCount } }
    var enumerationCount: Int { lock.withLock { _enumerationCount } }
    var failsEnumeration: Bool {
        get { lock.withLock { _failsEnumeration } }
        set { lock.withLock { _failsEnumeration = newValue } }
    }
    var failsPredicateSearch: Bool {
        get { lock.withLock { _failsPredicateSearch } }
        set { lock.withLock { _failsPredicateSearch = newValue } }
    }
    /// Run inside each walk, before it visits any card.
    var onEnumerate: (() -> Void)? {
        get { lock.withLock { _onEnumerate } }
        set { lock.withLock { _onEnumerate = newValue } }
    }

    func add(_ contact: CNContact) {
        lock.withLock { contacts.append(contact) }
    }

    func replaceAll(with contacts: [CNContact]) {
        lock.withLock { self.contacts = contacts }
    }

    func contacts(matchingEmailAddress email: String, keysToFetch: [CNKeyDescriptor]) throws -> [CNContact] {
        let (all, fails) = lock.withLock { () -> ([CNContact], Bool) in
            _predicateSearchCount += 1
            return (contacts, _failsPredicateSearch)
        }
        if fails {
            throw NSError(domain: "CountingContactStore", code: 2)
        }
        return all.filter { contact in
            contact.emailAddresses.contains { ($0.value as String).caseInsensitiveCompare(email) == .orderedSame }
        }
    }

    func enumerateContacts(keysToFetch: [CNKeyDescriptor], _ body: (CNContact) -> Bool) throws {
        let (all, fails, hook) = lock.withLock { () -> ([CNContact], Bool, (() -> Void)?) in
            _enumerationCount += 1
            return (contacts, _failsEnumeration, _onEnumerate)
        }
        hook?()
        if fails {
            throw NSError(domain: "CountingContactStore", code: 1)
        }
        for contact in all where body(contact) {
            return
        }
    }
}

/// Synchronous authorization-state holder for the resolver's testing seams
/// (the status provider is a sync closure, so actor state can't back it).
private final class AuthorizationStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _status: CNAuthorizationStatus
    private var _requestCount = 0

    init(_ status: CNAuthorizationStatus) {
        _status = status
    }

    var status: CNAuthorizationStatus {
        lock.withLock { _status }
    }

    var requestCount: Int {
        lock.withLock { _requestCount }
    }

    func set(_ status: CNAuthorizationStatus) {
        lock.withLock { _status = status }
    }

    func recordRequest() {
        lock.withLock { _requestCount += 1 }
    }
}
