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

    @MainActor
    func testComposeAutocomplete_sharesTheResolverPermissionRequest() async {
        let auth = AuthorizationStateBox(.notDetermined)
        let resolver = ContactsResolver(authorizationStatusProvider: { auth.status }, accessRequester: {
            auth.recordRequest()
            try? await Task.sleep(nanoseconds: 100_000_000)
            auth.set(.authorized)
            return true
        }, contactReader: CountingContactStore(contacts: []), notificationCenter: NotificationCenter())
        let service = ContactAutocompleteService(resolver: resolver)
        await service.requestAccess()
        XCTAssertEqual(auth.requestCount, 1)
        _ = await resolver.requestAccessIfNeeded()
        XCTAssertEqual(auth.requestCount, 1)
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

    // MARK: - A lookup only reads (architecture review 2026-11, contacts-person#4)

    /// After an edit of a contact, the edit's own invalidation tells the rows that show
    /// the address. That post was the cold lookup's, after it wrote the card's name into
    /// the Person row; a lookup writes nothing now.
    // Revert-check: `invalidatePersonCacheAndPost(emails:)` in `invalidateCache(for:)`
    // (no `.personDisplayInfoDidChange` names the address).
    func testInvalidateCache_postsTheAddressToTheRowsThatShowIt() async {
        let resolver = ContactsResolver(authorizationStatusProvider: { .authorized })
        let posted = expectation(forNotification: .personDisplayInfoDidChange, object: nil) { notification in
            PersonDisplayInfoChangeNotification.emails(from: notification).contains("edited.friend@example.com")
        }

        await resolver.invalidateCache(for: "Edited.Friend@example.com")

        await fulfillment(of: [posted], timeout: 2.0)
    }

    /// A lookup writes no Person row and no avatar file: no file of the resolver reaches
    /// Core Data. Until 2026-11-28 a cold match overwrote `Person.displayName` with the
    /// card's name, against the header ranking the sync writers apply, and wrote the
    /// card's photo to a file named in `Person.avatarURL`.
    // Revert-check: putting back `ContactPersistenceService.swift` (its `import CoreData`
    // and `updatePerson`) and its call in `lookup`.
    func testResolverFiles_reachNoCoreData() throws {
        let resolverFiles = try repositorySwiftFilePaths(under: "esc-chatmail/Services/Contacts")
            .filter { path in
                let text = (try? repositorySource(path)) ?? ""
                return text.contains("actor ContactsResolver") || text.contains("extension ContactsResolver")
            }
        XCTAssertTrue(resolverFiles.contains("esc-chatmail/Services/Contacts/ContactsResolver.swift"))
        for path in resolverFiles {
            let text = try repositorySource(path)
            XCTAssertFalse(text.contains("import CoreData"), path)
            XCTAssertFalse(text.contains("updatePerson("), path)
            XCTAssertFalse(text.contains("newBackgroundContext"), path)
        }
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
        let resolver = makeResolver(store: store)

        let first = await resolver.lookup(email: "nobody.here@gmail.com")
        let second = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(store.enumerationCount, 1)
        XCTAssertEqual(store.predicateSearchCount, 1)
    }

    /// A change in Contacts makes a cached miss no answer, and the email index walked
    /// before it too: the card added since is found.
    // Revert-check: `generation.bump()` in the resolver's `CNContactStoreDidChange`
    // observer (the miss stays current and the new card is never asked for), and the
    // `emailIndex.generation == generation` check in `currentEmailIndex` (the stale index
    // answers that no card lists the address).
    func testLookup_storeChangeOnTheInjectedCenter_asksAgainAndFindsTheNewCard() async throws {
        let center = NotificationCenter()
        // A card listing another address, so the index is kept: an empty one is not.
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let resolver = makeResolver(store: store, notificationCenter: center)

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
        let resolver = makeResolver(store: store)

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
        let resolver = makeResolver(store: store, notificationCenter: center)

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        store.onEnumerate = nil
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// A walk that failed is no miss: a failed read is never "on no card".
    // Revert-check: `return .failed` in `searchContactByIndex`'s catch (answered as
    // `.notFound`, the failure is cached as a miss and the second lookup walks nothing).
    func testLookup_failedWalk_isNotCachedAsAMiss() async throws {
        let store = CountingContactStore(contacts: [])
        store.failsEnumeration = true
        let resolver = makeResolver(store: store)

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
        let resolver = makeResolver(store: store, status: { authState.status })

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        authState.set(.denied)
        let whileDenied = await resolver.lookup(email: "nobody.here@gmail.com")
        authState.set(.authorized)
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertNil(whileDenied)
        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// A miss is cached only with full access, and so is the email index: under limited
    /// access a card the user did not share can list the address, and the user can share
    /// it with nothing to say so.
    // Revert-check: `authorizationStatus == .authorized` in `searchAndRecordMiss`
    // (under limited access the second lookup walks nothing), and the same term in
    // `currentEmailIndex` (the second lookup is answered from the kept index).
    func testLookup_limitedAccess_cachesNoMiss() async throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("Limited Contacts access exists from iOS 18")
        }
        #if os(macOS)
        throw XCTSkip("The app treats no macOS status as limited access")
        #else
        // A card listing another address, so it is the access that keeps no index: an
        // empty one is never kept.
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let resolver = makeResolver(store: store, status: { .limited })

        _ = await resolver.lookup(email: "nobody.here@gmail.com")
        _ = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertEqual(store.enumerationCount, 2)
        #endif
    }

    /// A prewarm records its misses, so the lookup after it asks the store nothing.
    /// Counted in predicate searches: a kept email index would answer the lookup's walk
    /// either way.
    // Revert-check: `searchAndRecordMiss(for:)` in `prewarm` (with a bare search there,
    // the lookup searches again: two predicate searches).
    func testPrewarm_recordsItsMisses() async throws {
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let resolver = makeResolver(store: store)

        await resolver.prewarm(emails: ["nobody.here@gmail.com"])
        let match = await resolver.lookup(email: "nobody.here@gmail.com")

        XCTAssertNil(match)
        XCTAssertEqual(store.predicateSearchCount, 1)
        XCTAssertEqual(store.enumerationCount, 1)
    }

    /// A photo batch leaves out an address a search found on no card.
    // Revert-check: the `isKnownMiss` filter in `resolveAvatarDataBatch` (the batch
    // asks the store for it again: two predicate searches).
    func testAvatarBatch_leavesOutAKnownMiss() async throws {
        let store = CountingContactStore(contacts: [Self.card("Someone", "other@example.com")])
        let resolver = makeResolver(store: store)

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
        let resolver = makeResolver(store: store)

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
        let resolver = makeResolver(store: store, notificationCenter: center)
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

    /// An edit's invalidation removes that address's entries only, not every miss. Counted
    /// in predicate searches: a miss that is still an answer asks nothing, and the email
    /// index answers the walk for both.
    // Revert-check: no generation move in `invalidateCache(for:)` (with
    // `contactsGeneration.bump()` there, the other address's miss is searched for again).
    func testInvalidateCacheForAnAddress_keepsTheOtherMisses() async throws {
        let store = CountingContactStore(contacts: [Self.card("Someone", "other@example.com")])
        let resolver = makeResolver(store: store)
        _ = await resolver.lookup(email: "first.miss@gmail.com")
        _ = await resolver.lookup(email: "second.miss@gmail.com")
        XCTAssertEqual(store.predicateSearchCount, 2)

        await resolver.invalidateCache(for: "first.miss@gmail.com")
        _ = await resolver.lookup(email: "second.miss@gmail.com")
        XCTAssertEqual(store.predicateSearchCount, 2, "The other address's miss is still an answer")
        _ = await resolver.lookup(email: "first.miss@gmail.com")
        XCTAssertEqual(store.predicateSearchCount, 3, "The edited address is asked again")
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

    /// The email index keeps the card the walk it replaced took: the first one, in the
    /// store's order, that lists the address in any dotted form.
    // Revert-check: `.first` in `searchContactByIndex` (with `.last`, the second card).
    func testLookup_dottedGmailCards_resolveToTheFirstWalkedCard() async throws {
        let first = Self.card("First Card", "f.ir.st@gmail.com")
        let second = Self.card("Second Card", "fi.rst@gmail.com")
        let store = CountingContactStore(contacts: [Self.card("Unrelated", "other@example.com"), first, second])
        let resolver = makeResolver(store: store)

        let match = await resolver.lookup(email: "first@gmail.com")

        XCTAssertEqual(match?.contactIdentifier, first.identifier)
        XCTAssertEqual(match?.displayName, "First Card")
    }

    // MARK: - The email index (contacts-person#2, scalability step 13)

    func testComposeSuggestions_eightQueriesUseOnePhotoFreeWalkAndBatchOnlyMissingCards() async throws {
        let alice = Self.photoCard("Alice", "first@example.com", photo: Data([1]))
        let store = CountingContactStore(contacts: [alice, Self.card("Bob", "bob@example.com")])
        let resolver = makeResolver(store: store)
        var previous: ContactsResolver.SuggestionResult?
        var fetched = Set<String>()
        var durations: [Double] = []
        for _ in 0..<8 {
            let start = Date()
            let result = await resolver.composeSuggestions(matching: "ali", cachedGeneration: previous?.contactsGeneration,
                cachedAccount: previous?.accountGeneration, cachedIdentifiers: fetched)
            durations.append(Date().timeIntervalSince(start) * 1_000)
            let value = try XCTUnwrap(result)
            fetched.formUnion(value.fetchedIdentifiers)
            previous = value
            XCTAssertEqual(value.suggestions.map(\.email), ["first@example.com"])
        }
        XCTAssertEqual(store.enumerationCount, 1)
        XCTAssertEqual(store.identifierReadCount, 1)
        XCTAssertEqual(store.enumeratedKeys, [[CNContactIdentifierKey, CNContactEmailAddressesKey, CNContactOrganizationNameKey, CNContactNamePrefixKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey, CNContactPreviousFamilyNameKey, CNContactNameSuffixKey]])
        print("Synthetic two-card suggestion timings (ms): \(durations); thumbnail batch: 1 card; walks: \(store.enumerationCount)")
    }

    func testComposeSuggestions_syntheticTwoThousandCardTiming() async throws {
        // Synthetic cards adapted from the review's in-memory autocomplete fixture.
        let cards = (0..<2_000).map { index in
            Self.card("Person \(index)", "person\(index)@example.com", familyName: "Example")
        }
        let store = CountingContactStore(contacts: cards)
        let resolver = makeResolver(store: store)
        var result: ContactsResolver.SuggestionResult?
        var fetched = Set<String>()
        var durations: [Double] = []
        for query in ["person 1999", "person 1998", "person 1997", "person 1996", "person 1995", "person 1994", "person 1993", "person 1992"] {
            let start = Date()
            let value = await resolver.composeSuggestions(matching: query, cachedGeneration: result?.contactsGeneration,
                cachedAccount: result?.accountGeneration, cachedIdentifiers: fetched)
            durations.append(Date().timeIntervalSince(start) * 1_000)
            result = try XCTUnwrap(value)
            fetched.formUnion(result!.fetchedIdentifiers)
            XCTAssertEqual(result?.suggestions.count, 1)
        }
        XCTAssertEqual(store.enumerationCount, 1)
        XCTAssertEqual(store.identifierReadCount, 8)
        print("Synthetic 2000-card cold and warm suggestion timings (ms): \(durations); thumbnail batch sizes: eight of 1; walks: \(store.enumerationCount)")
    }

    func testComposeSuggestions_nameWordsAndSecondAddressUseListedSpelling() async throws {
        let contact = CNMutableContact()
        contact.givenName = "José"
        contact.familyName = "Smith"
        contact.emailAddresses = [
            CNLabeledValue(label: nil, value: "First@example.com" as NSString),
            CNLabeledValue(label: nil, value: "Second@Example.com" as NSString)
        ]
        let organization = CNMutableContact()
        organization.organizationName = "Acme Supply"
        organization.emailAddresses = [CNLabeledValue(label: nil, value: "sales@example.com" as NSString)]
        let nameless = Self.card("", "nobody@example.com")
        let phoneOnly = CNMutableContact()
        phoneOnly.givenName = "Jose Phone"
        let store = CountingContactStore(contacts: [contact, organization, nameless, phoneOnly])
        let resolver = makeResolver(store: store)
        func search(_ query: String) async throws -> [ContactSuggestion] {
            let result = await resolver.composeSuggestions(matching: query, cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
            return try XCTUnwrap(result).suggestions
        }
        let name = try await search("smi jos")
        XCTAssertEqual(name.map(\.email), ["First@example.com", "Second@Example.com"])
        XCTAssertEqual(name.map(\.displayName), ["José Smith", "José Smith"])
        let partialName = try await search("smi nobody")
        XCTAssertTrue(partialName.isEmpty)
        let insideWord = try await search("mit")
        XCTAssertTrue(insideWord.isEmpty)
        let second = try await search("second@")
        XCTAssertEqual(second.map(\.email), ["Second@Example.com"])
        XCTAssertEqual(second.first?.cardIdentifier, contact.identifier)
        let org = try await search("ac su")
        XCTAssertEqual(org.map(\.email), ["sales@example.com"])
        let noName = try await search("nobody@")
        XCTAssertEqual(noName.first?.displayName, "nobody@example.com")
        let phoneName = try await search("jose")
        XCTAssertEqual(phoneName.map(\.email), ["First@example.com", "Second@Example.com"])
        XCTAssertEqual(store.enumerationCount, 1)
    }

    func testComposeSuggestions_nativeJoinedNamesMatchBothComponentsInEitherOrder() async throws {
        for (family, given) in [("山田", "太郎"), ("张", "伟"), ("김", "민수")] {
            let card = CNMutableContact()
            card.familyName = family
            card.givenName = given
            card.phoneticGivenName = "SyntheticPhonetic"
            card.organizationName = "Synthetic Organization"
            card.emailAddresses = [CNLabeledValue(label: nil, value: "Chosen@Example.com" as NSString)]
            let store = CountingContactStore(contacts: [card])
            let index = try ContactEmailIndex(generation: 0, reading: store)
            let displayName = try XCTUnwrap(CNContactFormatter.string(from: card, style: .fullName))
            XCTAssertEqual(index.suggestions(matching: displayName).map(\.email), ["Chosen@Example.com"])
            for query in [family, given, String(given.prefix(1)), "\(family) \(given)", "\(given) \(family)"] {
                let result = index.suggestions(matching: query)
                XCTAssertEqual(result.map(\.email), ["Chosen@Example.com"], query)
                XCTAssertEqual(result.first?.displayName, displayName, query)
            }
            XCTAssertTrue(index.suggestions(matching: "SyntheticPhonetic").isEmpty)
            XCTAssertEqual(index.suggestions(matching: "synt org").map(\.email), ["Chosen@Example.com"])
            XCTAssertEqual(index.suggestions(matching: "chosen@").map(\.email), ["Chosen@Example.com"])
            XCTAssertEqual(index.addresses(ofCardsNamedLike: given).contains("chosen@example.com"), displayName.contains(given))
            let reversed = "\(given) \(family)"
            XCTAssertEqual(index.addresses(ofCardsNamedLike: reversed).contains("chosen@example.com"), displayName.contains(reversed))
        }
    }

    func testComposeSuggestions_joinedFormatterStillMatchesSeparateComponents() throws {
        let card = CNMutableContact()
        card.familyName = "山田"
        card.givenName = "太郎"
        card.emailAddresses = [CNLabeledValue(label: nil, value: "Chosen@Example.com" as NSString)]
        let index = try ContactEmailIndex(generation: 0, reading: CountingContactStore(contacts: [card]), formatFullName: { _ in "山田太郎" })
        for query in ["太郎", "山田 太郎", "太郎 山田"] {
            XCTAssertEqual(index.suggestions(matching: query).map(\.email), ["Chosen@Example.com"])
            XCTAssertEqual(index.suggestions(matching: query).first?.displayName, "山田太郎")
        }
        XCTAssertTrue(index.suggestions(matching: "郎").isEmpty)
    }

    func testComposeSuggestions_validateOnlyMatchingCandidatesAndKeepValidDuplicate() throws {
        let malformed = CNMutableContact()
        malformed.givenName = "Alice"
        malformed.emailAddresses = [CNLabeledValue(label: nil, value: "a..b@gmail.com" as NSString),
                                    CNLabeledValue(label: nil, value: "a.b@gmail.com" as NSString)]
        let other = Self.card("Other", "other@example.com")
        let store = CountingContactStore(contacts: [malformed, other])
        var validated: [String] = []
        let index = try ContactEmailIndex(generation: 0, reading: store, validateAddress: { address in
            validated.append(address)
            return EmailValidator.isValid(address)
        })
        _ = index.addresses(ofCardsNamedLike: "alice")
        XCTAssertTrue(validated.isEmpty, "Inbox name lookup does not validate compose addresses")
        XCTAssertFalse(index.hasComposeNameWords)
        let result = index.suggestions(matching: "alice")
        XCTAssertTrue(index.hasComposeNameWords)
        XCTAssertEqual(validated, ["a..b@gmail.com", "a.b@gmail.com"])
        XCTAssertEqual(result.map(\.email), ["a.b@gmail.com"])
        XCTAssertEqual(store.enumerationCount, 1)
    }

    func testComposeSuggestions_syntheticTwentyThousandCardTiming() throws {
        // In-memory cards and query shapes adapted from the independent synthetic replay.
        let cards = (0..<20_000).map { index in
            Self.card("Fixture", "row\(index)@storea.invalid", familyName: "\(index)")
        } + [Self.card("Alex", "Work-Needle@storea.invalid", familyName: "Quasar")]
        let store = CountingContactStore(contacts: cards)
        let start = DispatchTime.now().uptimeNanoseconds
        var validations = 0
        let index = try ContactEmailIndex(generation: 0, reading: store, validateAddress: { address in
            validations += 1
            return EmailValidator.isValid(address)
        })
        var durations: [Double] = []
        var validationCounts: [Int] = []
        let queries = ["alex", "work-needle", "fixture 100", "atelier", "orbital", "phoneonly", "rank", "quasar"]
        for (offset, query) in queries.enumerated() {
            let queryStart = offset == 0 ? start : DispatchTime.now().uptimeNanoseconds
            let validationsBefore = validations
            _ = index.suggestions(matching: query)
            durations.append(Double(DispatchTime.now().uptimeNanoseconds - queryStart) / 1_000_000)
            validationCounts.append(validations - validationsBefore)
        }
        XCTAssertEqual(store.enumerationCount, 1)
        XCTAssertEqual(validationCounts.first, 1)
        print("Synthetic 20001-card index-only cold and warm timings (ms): \(durations); validations: \(validationCounts)")
    }

    func testComposeSuggestions_nameMatchesPrecedeAddressMatches() async throws {
        let addressMatch = Self.card("Other", "alice@example.com")
        let nameMatch = Self.card("Alice", "other@example.com")
        let resolver = makeResolver(store: CountingContactStore(contacts: [addressMatch, nameMatch]))
        let result = await resolver.composeSuggestions(matching: "alice", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        XCTAssertEqual(result?.suggestions.map(\.email), ["other@example.com", "alice@example.com"])
    }

    func testComposeSuggestions_nameMatchWinsNormalizedCollisionAfterInvalidCandidate() throws {
        let addressCard = Self.card("Other", "firstlast+alice@gmail.com")
        let nameCard = CNMutableContact()
        nameCard.givenName = "Alice"
        nameCard.emailAddresses = [CNLabeledValue(label: nil, value: "first..last@gmail.com" as NSString),
                                   CNLabeledValue(label: nil, value: "First.Last@gmail.com" as NSString)]
        let index = try ContactEmailIndex(generation: 0, reading: CountingContactStore(contacts: [addressCard, nameCard]))
        let result = index.suggestions(matching: "alice")
        XCTAssertEqual(result.map(\.email), ["First.Last@gmail.com"])
        XCTAssertEqual(result.first?.displayName, "Alice")
        XCTAssertEqual(result.first?.cardIdentifier, nameCard.identifier)
    }

    func testComposeSuggestions_invalidationAuthorizationAndAccountClosureRejectOldResults() async throws {
        let center = NotificationCenter()
        let auth = AuthorizationStateBox(.authorized)
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com")])
        let resolver = makeResolver(store: store, status: { auth.status }, notificationCenter: center)
        let oldValue = await resolver.composeSuggestions(matching: "ali", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        let old = try XCTUnwrap(oldValue)
        center.post(name: .CNContactStoreDidChange, object: nil)
        let currentAfterChange = await resolver.suggestionResultIsCurrent(old)
        XCTAssertFalse(currentAfterChange)
        let freshValue = await resolver.composeSuggestions(matching: "ali", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        let fresh = try XCTUnwrap(freshValue)
        XCTAssertEqual(store.enumerationCount, 2)
        auth.set(.denied)
        let currentAfterDenial = await resolver.suggestionResultIsCurrent(fresh)
        let denied = await resolver.composeSuggestions(matching: "ali", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        XCTAssertFalse(currentAfterDenial)
        XCTAssertNil(denied)
        auth.set(.authorized)
        let lastValue = await resolver.composeSuggestions(matching: "ali", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        let last = try XCTUnwrap(lastValue)
        await resolver.closeAccountWorkAndClear()
        let currentAfterClose = await resolver.suggestionResultIsCurrent(last)
        XCTAssertFalse(currentAfterClose)
    }

    func testComposeSuggestions_cancelledWalkDoesNotPublishOrCachePartialIndex() async throws {
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com"), Self.card("Bob", "bob@example.com")])
        let entered = expectation(description: "walk entered")
        let release = DispatchSemaphore(value: 0)
        store.onVisit = { index in
            if index == 0 { entered.fulfill(); release.wait() }
        }
        let resolver = makeResolver(store: store)
        let task = Task { await resolver.composeSuggestions(matching: "ali", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: []) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        release.signal()
        let result = await task.value
        XCTAssertNil(result)
        let held = await resolver.holdsEmailIndex
        XCTAssertFalse(held)
    }

    func testComposeSuggestions_changeDuringWalkDropsTheAnswer() async {
        let center = NotificationCenter()
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com")])
        store.onEnumerate = { center.post(name: .CNContactStoreDidChange, object: nil) }
        let resolver = makeResolver(store: store, notificationCenter: center)
        let result = await resolver.composeSuggestions(matching: "ali", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        XCTAssertNil(result)
    }

    func testComposeSuggestions_deduplicatesAfterMatchingListedAddresses() async throws {
        let card = CNMutableContact()
        card.givenName = "Alias"
        card.emailAddresses = [CNLabeledValue(label: nil, value: "first.last@gmail.com" as NSString),
                               CNLabeledValue(label: nil, value: "firstlast+work@gmail.com" as NSString)]
        let resolver = makeResolver(store: CountingContactStore(contacts: [card]))
        let byName = await resolver.composeSuggestions(matching: "alias", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        let byAddress = await resolver.composeSuggestions(matching: "+work", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        XCTAssertEqual(byName?.suggestions.map(\.email), ["first.last@gmail.com"])
        XCTAssertEqual(byAddress?.suggestions.map(\.email), ["firstlast+work@gmail.com"])
    }

    func testComposeSuggestions_photoFailureKeepsSuggestionsAndRetries() async throws {
        let store = CountingContactStore(contacts: [Self.photoCard("Alice", "alice@example.com", photo: Data([1]))])
        store.failsIdentifierRead = true
        let resolver = makeResolver(store: store)
        let firstValue = await resolver.composeSuggestions(matching: "alice", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        let first = try XCTUnwrap(firstValue)
        XCTAssertEqual(first.suggestions.map(\.email), ["alice@example.com"])
        XCTAssertTrue(first.fetchedIdentifiers.isEmpty)
        store.failsIdentifierRead = false
        let second = await resolver.composeSuggestions(matching: "alice", cachedGeneration: first.contactsGeneration,
            cachedAccount: first.accountGeneration, cachedIdentifiers: first.fetchedIdentifiers)
        XCTAssertEqual(second?.photos.count, 1)
        XCTAssertEqual(store.identifierReadCount, 2)
    }

    func testComposeSuggestions_limitedAccessRewalksAndRefetchesPhotos() async throws {
        #if os(iOS)
        guard #available(iOS 18.0, *) else { throw XCTSkip("Limited access needs iOS 18") }
        let store = CountingContactStore(contacts: [Self.photoCard("Alice", "alice@example.com", photo: Data([1]))])
        let resolver = makeResolver(store: store, status: { .limited })
        let firstValue = await resolver.composeSuggestions(matching: "ali", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        let first = try XCTUnwrap(firstValue)
        let second = await resolver.composeSuggestions(matching: "ali", cachedGeneration: first.contactsGeneration,
            cachedAccount: first.accountGeneration, cachedIdentifiers: first.fetchedIdentifiers)
        XCTAssertEqual(second?.suggestions.count, 1)
        XCTAssertEqual(store.enumerationCount, 2)
        XCTAssertEqual(store.identifierReadCount, 2)
        #endif
    }

    func testComposeSuggestions_punctuationNamesAndRawAddress() throws {
        let mary = CNMutableContact()
        mary.givenName = "Mary-Jane"
        mary.emailAddresses = [CNLabeledValue(label: nil, value: "primary@example.com" as NSString), CNLabeledValue(label: nil, value: "mary-jane+work@example.com" as NSString)]
        let oneil = CNMutableContact()
        oneil.familyName = "O'Neil"
        oneil.emailAddresses = [CNLabeledValue(label: nil, value: "oneil@example.com" as NSString)]
        let curly = CNMutableContact()
        curly.familyName = "O’Neil"
        curly.emailAddresses = [CNLabeledValue(label: nil, value: "curly@example.com" as NSString)]
        let index = try ContactEmailIndex(generation: 0, reading: CountingContactStore(contacts: [mary, oneil, curly]))
        for query in ["Mary-Jane", "Mary-Ja", "Mary Jane"] {
            let results = index.suggestions(matching: query)
            XCTAssertEqual(results.map(\.email), ["primary@example.com", "mary-jane+work@example.com"], query)
            XCTAssertEqual(results.first?.displayName, CNContactFormatter.string(from: mary, style: .fullName))
        }
        for query in ["O'Neil", "O’Neil", "O'Ne", "O’Ne"] {
            XCTAssertEqual(index.suggestions(matching: query).map(\.email), ["oneil@example.com", "curly@example.com"], query)
        }
        XCTAssertEqual(index.suggestions(matching: "jane+work@").map(\.email), ["mary-jane+work@example.com"])
    }

    @MainActor
    func testComposeAutocomplete_scopedDisplayUpdatesKeepVisibleAndInFlightSuggestions() async throws {
        let store = CountingContactStore(contacts: [Self.photoCard("Alice", "alice@example.com", photo: Data([1]))])
        let service = ContactAutocompleteService(resolver: makeResolver(store: store))
        service.searchContacts(query: "alice")
        await service.pendingSearch?.value
        let suggestion = try XCTUnwrap(service.autocompleteContacts.first)
        PersonDisplayInfoChangeNotification.post(emails: ["other@example.com", "alice@example.com"])
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(service.showAutocomplete)
        XCTAssertEqual(service.autocompleteContacts.first?.imageData, Data([1]))
        XCTAssertEqual(service.autocompleteContacts.first?.email, suggestion.email)
        service.searchContacts(query: "ali")
        PersonDisplayInfoChangeNotification.post(emails: ["other@example.com"])
        await service.pendingSearch?.value
        XCTAssertEqual(service.autocompleteContacts.map(\.email), ["alice@example.com"])
        PersonDisplayInfoChangeNotification.postAllChanged()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(service.showAutocomplete)
        XCTAssertNil(service.selectContact(suggestion))
        service.searchContacts(query: "alice")
        await service.pendingSearch?.value
        XCTAssertEqual(service.autocompleteContacts.map(\.email), ["alice@example.com"])
    }

    @MainActor
    func testComposeAutocomplete_scopedDisplayUpdateDoesNotCancelActiveWalk() async throws {
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com")])
        let entered = expectation(description: "walk entered")
        let release = DispatchSemaphore(value: 0)
        store.onEnumerate = { entered.fulfill(); release.wait() }
        let service = ContactAutocompleteService(resolver: makeResolver(store: store))
        service.searchContacts(query: "alice")
        await fulfillment(of: [entered], timeout: 5)
        PersonDisplayInfoChangeNotification.post(emails: ["alice@example.com"])
        try await Task.sleep(nanoseconds: 100_000_000)
        release.signal()
        await service.pendingSearch?.value
        XCTAssertEqual(service.autocompleteContacts.map(\.email), ["alice@example.com"])
        XCTAssertTrue(service.showAutocomplete)
    }

    @MainActor
    func testComposeAutocomplete_supersededWalkPublishesOnlyLatestQuery() async throws {
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com"), Self.card("Bob", "bob@example.com")])
        let entered = expectation(description: "first walk entered")
        let release = DispatchSemaphore(value: 0)
        store.onEnumerate = { entered.fulfill(); release.wait() }
        let service = ContactAutocompleteService(resolver: makeResolver(store: store))
        service.searchContacts(query: "alice")
        await fulfillment(of: [entered], timeout: 5)
        service.searchContacts(query: "bob")
        store.onEnumerate = nil
        release.signal()
        for _ in 0..<30 where service.autocompleteContacts.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(service.autocompleteContacts.map(\.email), ["bob@example.com"])
        XCTAssertTrue(service.showAutocomplete)
    }

    @MainActor
    func testComposeAutocomplete_rejectsRetainedRowsAcrossQueriesAndClear() async throws {
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com"), Self.card("Bob", "bob@example.com")])
        let service = ContactAutocompleteService(resolver: makeResolver(store: store))
        service.searchContacts(query: "alice")
        await service.pendingSearch?.value
        let alice = try XCTUnwrap(service.autocompleteContacts.first)
        service.searchContacts(query: "bob")
        XCTAssertNil(service.selectContact(alice))
        await service.pendingSearch?.value
        let bob = try XCTUnwrap(service.autocompleteContacts.first)
        XCTAssertNil(service.selectContact(alice))
        XCTAssertEqual(service.autocompleteContacts.map(\.email), ["bob@example.com"])
        XCTAssertEqual(service.selectContact(bob)?.email, "bob@example.com")
        service.searchContacts(query: "alice")
        await service.pendingSearch?.value
        let visible = try XCTUnwrap(service.autocompleteContacts.first)
        service.clearAutocomplete()
        XCTAssertNil(service.selectContact(visible))
    }

    @MainActor
    func testComposeAutocomplete_accountCloseRejectsPublishedSuggestion() async throws {
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com")])
        let resolver = makeResolver(store: store)
        let service = ContactAutocompleteService(resolver: resolver)
        service.searchContacts(query: "alice")
        for _ in 0..<30 where service.autocompleteContacts.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let suggestion = try XCTUnwrap(service.autocompleteContacts.first)
        await resolver.closeAccountWorkAndClear()
        XCTAssertFalse(service.showAutocomplete)
        XCTAssertTrue(service.autocompleteContacts.isEmpty)
        XCTAssertNil(service.selectContact(suggestion))
        XCTAssertTrue(service.autocompleteContacts.isEmpty)
        await resolver.reopenAccountWork()
        service.searchContacts(query: "alice")
        for _ in 0..<30 where service.autocompleteContacts.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(service.autocompleteContacts.map(\.email), ["alice@example.com"])
    }

    @MainActor
    func testComposeAutocomplete_authorizationChangeHidesAndRejectsPublishedRow() async throws {
        #if os(iOS)
        var statuses: [CNAuthorizationStatus] = [.denied]
        if #available(iOS 18.0, *) { statuses.append(.limited) }
        #else
        let statuses: [CNAuthorizationStatus] = [.denied]
        #endif
        for withdrawn in statuses {
            let auth = AuthorizationStateBox(.authorized)
            let store = CountingContactStore(contacts: [Self.photoCard("Alice", "alice@example.com", photo: Data([1]))])
            let resolver = makeResolver(store: store, status: { auth.status })
            let service = ContactAutocompleteService(resolver: resolver)
            service.searchContacts(query: "alice")
            for _ in 0..<30 where service.autocompleteContacts.isEmpty {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            let suggestion = try XCTUnwrap(service.autocompleteContacts.first)
            XCTAssertTrue(service.showAutocomplete)
            XCTAssertEqual(suggestion.imageData, Data([1]))
            auth.set(withdrawn)
            XCTAssertFalse(service.showAutocomplete)
            XCTAssertTrue(service.autocompleteContacts.isEmpty)
            XCTAssertNil(service.selectContact(suggestion))
            service.searchContacts(query: "alice")
            XCTAssertNil(service.selectContact(suggestion))
        }
    }

    @MainActor
    func testComposeAutocomplete_storeChangeHidesPublishedRowBeforeBroadcast() async throws {
        let center = NotificationCenter()
        let store = CountingContactStore(contacts: [Self.photoCard("Alice", "alice@example.com", photo: Data([1]))])
        let resolver = makeResolver(store: store, notificationCenter: center)
        let service = ContactAutocompleteService(resolver: resolver)
        service.searchContacts(query: "alice")
        for _ in 0..<30 where service.autocompleteContacts.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let suggestion = try XCTUnwrap(service.autocompleteContacts.first)
        XCTAssertTrue(service.showAutocomplete)
        center.post(name: .CNContactStoreDidChange, object: nil)
        XCTAssertFalse(service.showAutocomplete)
        XCTAssertTrue(service.autocompleteContacts.isEmpty)
        XCTAssertNil(service.selectContact(suggestion))
    }

    @MainActor
    func testComposeAutocomplete_authorizationChangeDuringWalkPublishesNothing() async throws {
        let auth = AuthorizationStateBox(.authorized)
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com")])
        let entered = expectation(description: "walk entered")
        let release = DispatchSemaphore(value: 0)
        store.onEnumerate = { entered.fulfill(); release.wait() }
        let service = ContactAutocompleteService(resolver: makeResolver(store: store, status: { auth.status }))
        let previous = ContactSuggestion(cardIdentifier: "previous", displayName: "Previous", email: "previous@example.com", imageData: Data([1]))
        service.autocompleteContacts = [previous]
        service.showAutocomplete = true
        XCTAssertTrue(service.showAutocomplete)
        XCTAssertEqual(service.autocompleteContacts.first?.imageData, Data([1]))
        service.searchContacts(query: "alice")
        await fulfillment(of: [entered], timeout: 5)
        auth.set(.denied)
        release.signal()
        let pending = try XCTUnwrap(service.pendingSearch)
        await pending.value
        XCTAssertTrue(service.autocompleteContacts.isEmpty)
        XCTAssertFalse(service.showAutocomplete)
        XCTAssertNil(service.selectContact(previous))
    }

    func testComposeSuggestions_authorizationChangeDuringWalkReturnsNothing() async {
        let auth = AuthorizationStateBox(.authorized)
        let store = CountingContactStore(contacts: [Self.card("Alice", "alice@example.com")])
        store.onEnumerate = { auth.set(.denied) }
        let resolver = makeResolver(store: store, status: { auth.status })
        let result = await resolver.composeSuggestions(matching: "alice", cachedGeneration: nil, cachedAccount: nil, cachedIdentifiers: [])
        XCTAssertNil(result)
    }

    @MainActor
    func testComposeAutocomplete_reusesPhotoForTheSameCardInTheSheet() async throws {
        let store = CountingContactStore(contacts: [Self.photoCard("Alice", "alice@example.com", photo: Data([1]))])
        let service = ContactAutocompleteService(resolver: makeResolver(store: store))
        for query in ["alice", "ali"] {
            service.searchContacts(query: query)
            for _ in 0..<30 where service.autocompleteContacts.isEmpty {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertEqual(service.autocompleteContacts.first?.imageData, Data([1]))
        }
        XCTAssertEqual(store.identifierReadCount, 1)
        XCTAssertEqual(store.enumerationCount, 1)
    }

    /// Two Gmail addresses on no card: the predicate matches neither, and one walk of the
    /// address book answers both. Until 2026-11-28 each miss walked it again.
    // Revert-check: the `emailIndex.generation == generation` return in
    // `currentEmailIndex` (each miss walks the address book: two walks).
    func testLookup_twoGmailMisses_walkTheAddressBookOnce() async throws {
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let resolver = makeResolver(store: store)

        _ = await resolver.lookup(email: "first.miss@gmail.com")
        _ = await resolver.lookup(email: "second.miss@gmail.com")

        XCTAssertEqual(store.enumerationCount, 1)
    }

    /// The walk fetches no photo: identifiers, addresses and what a card's name needs
    /// (the name search reads it; the formatter's keys are a descriptor, not a key, so
    /// they are not in the list the fake records), where the walks it replaced fetched
    /// every card's thumbnail.
    // Revert-check: `ContactEmailIndex.keysToFetch` (with `CNContactThumbnailImageDataKey`
    // added, the walk fetches every card's thumbnail).
    func testEmailIndex_walkFetchesNoPhoto() async throws {
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let resolver = makeResolver(store: store)

        _ = await resolver.lookup(email: "first.miss@gmail.com")

        XCTAssertEqual(store.enumeratedKeys, [[CNContactIdentifierKey, CNContactEmailAddressesKey, CNContactOrganizationNameKey, CNContactNamePrefixKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey, CNContactPreviousFamilyNameKey, CNContactNameSuffixKey]])
    }

    func testAvatarBatch_ambiguousCardsDeferToNameLookup() async throws {
        let shared = "shared@example.com"
        let first = CNMutableContact()
        first.givenName = "Chosen"
        first.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: shared as NSString)]
        let second = Self.photoCard("Other", shared, photo: Data([0x02]))
        let store = CountingContactStore(contacts: [second, first])
        let resolver = makeResolver(store: store)
        for addresses in [[shared], [shared] + (0..<10).map({ "missing\($0)@example.com" })] {
            let photos = await resolver.resolveAvatarDataBatch(for: addresses)
            XCTAssertNil(photos[shared])
        }
        let match = await resolver.lookup(email: shared)
        XCTAssertEqual(match?.displayName, "Chosen")
        XCTAssertNil(match?.imageData)
        XCTAssertEqual(store.enumeratedKeys, [[CNContactIdentifierKey, CNContactEmailAddressesKey, CNContactOrganizationNameKey, CNContactNamePrefixKey, CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey, CNContactPreviousFamilyNameKey, CNContactNameSuffixKey]])
    }

    func testAvatarBatch_gmailPredicateCannotHideAnotherCard() async throws {
        let chosen = Self.photoCard("Chosen", "friend@gmail.com", photo: Data([0x02]))
        let other = Self.card("Other", "fri.end@gmail.com")
        let resolver = makeResolver(store: CountingContactStore(contacts: [chosen, other]))
        let photos = await resolver.resolveAvatarDataBatch(for: ["friend@gmail.com"])
        let match = await resolver.lookup(email: "friend@gmail.com")
        XCTAssertNil(photos["friend@gmail.com"])
        XCTAssertEqual(match?.displayName, "Chosen")
        XCTAssertEqual(match?.imageData, Data([0x02]))
    }

    func testAvatarBatch_recordsProvenMissesForLaterLookups() async throws {
        let store = CountingContactStore(contacts: [Self.card("Present", "present@example.com")])
        let resolver = makeResolver(store: store)
        let missing = (0..<30).map { "missing\($0)@example.com" }
        _ = await resolver.resolveAvatarDataBatch(for: missing)
        for email in missing { _ = await resolver.lookup(email: email) }
        XCTAssertEqual(store.enumerationCount, 1)
        XCTAssertEqual(store.predicateSearchCount, 0)
    }

    func testLookup_emptyIndexDoesNotRecordGmailMiss() async throws {
        let store = CountingContactStore(contacts: [])
        let resolver = makeResolver(store: store)
        _ = await resolver.lookup(email: "new.friend@gmail.com")
        store.add(Self.card("New", "new.friend@gmail.com"))
        let match = await resolver.lookup(email: "new.friend@gmail.com")
        XCTAssertEqual(match?.displayName, "New")
    }

    func testAvatarBatch_emptyIndexDoesNotRecordMiss() async throws {
        let store = CountingContactStore(contacts: [])
        let resolver = makeResolver(store: store)
        let missing = (0..<30).map { "missing\($0)@example.com" }
        _ = await resolver.resolveAvatarDataBatch(for: missing)
        store.add(Self.card("New", missing[0]))
        let match = await resolver.lookup(email: missing[0])
        XCTAssertEqual(match?.displayName, "New")
    }

    func testAvatarBatch_generationChangeDuringWalkDoesNotRecordMiss() async throws {
        let center = NotificationCenter()
        let store = CountingContactStore(contacts: [Self.card("Present", "present@example.com")])
        store.onEnumerate = { center.post(name: .CNContactStoreDidChange, object: nil) }
        let resolver = makeResolver(store: store, notificationCenter: center)
        let missing = (0..<30).map { "missing\($0)@example.com" }
        _ = await resolver.resolveAvatarDataBatch(for: missing)
        store.onEnumerate = nil
        store.add(Self.card("New", missing[0]))
        let match = await resolver.lookup(email: missing[0])
        XCTAssertEqual(match?.displayName, "New")
    }

    func testAvatarBatch_permissionChangeDuringWalkDoesNotRecordMiss() async throws {
        let state = AuthorizationStateBox(.authorized)
        let store = CountingContactStore(contacts: [Self.card("Present", "present@example.com")])
        store.onEnumerate = { state.set(.denied) }
        let resolver = makeResolver(store: store, status: { state.status })
        let missing = (0..<30).map { "missing\($0)@example.com" }
        _ = await resolver.resolveAvatarDataBatch(for: missing)
        store.onEnumerate = nil
        store.add(Self.card("New", missing[0]))
        state.set(.authorized)
        let match = await resolver.lookup(email: missing[0])
        XCTAssertEqual(match?.displayName, "New")
    }

    func testAvatarBatch_failedWalkDoesNotRecordMiss() async throws {
        let store = CountingContactStore(contacts: [Self.card("Present", "present@example.com")])
        store.failsEnumeration = true
        let resolver = makeResolver(store: store)
        let missing = (0..<30).map { "missing\($0)@example.com" }
        _ = await resolver.resolveAvatarDataBatch(for: missing)
        store.failsEnumeration = false
        store.add(Self.card("New", missing[0]))
        let match = await resolver.lookup(email: missing[0])
        XCTAssertEqual(match?.displayName, "New")
    }

    func testAvatarBatch_smallMissIsReused() async throws {
        let store = CountingContactStore(contacts: [])
        let resolver = makeResolver(store: store)
        _ = await resolver.resolveAvatarDataBatch(for: ["missing@example.com"])
        _ = await resolver.lookup(email: "missing@example.com")
        XCTAssertEqual(store.predicateSearchCount, 1)
    }

    /// The conversation list's search asks for the cards whose name contains the text,
    /// and gets their addresses from the email index: by full name or organization,
    /// ignoring case and diacritics, one walk for every query until Contacts change.
    // Revert-check: the name match in `ContactEmailIndex.addresses(ofCardsNamedLike:)`
    // (an empty answer: no card is found by name).
    func testAddressesOfCards_matchingTheirNameOrOrganization() async throws {
        let bob = Self.card("Bob", "bob@x.example", familyName: "Smith")
        let acme = CNMutableContact()
        acme.organizationName = "Acmé Supplies"
        acme.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: "Sales@Acme.example" as NSString)]
        let store = CountingContactStore(contacts: [bob, acme.copy() as! CNContact, Self.card("Carol", "carol@x.example")])
        let resolver = makeResolver(store: store)

        let bySurname = await resolver.addressesOfCards(matching: "smith")
        let byOrganization = await resolver.addressesOfCards(matching: "acme")
        let byNoOne = await resolver.addressesOfCards(matching: "zed")

        XCTAssertEqual(bySurname, ["bob@x.example"])
        XCTAssertEqual(byOrganization, ["sales@acme.example"])
        XCTAssertEqual(byNoOne, [])
        XCTAssertEqual(store.enumerationCount, 1)
    }

    /// The user's own addresses are never answered: every conversation has the user,
    /// and no list title shows them, so the user's own card matching the text would match
    /// every chat.
    // Revert-check: `.subtracting(excluding…)` in `addressesOfCards(matching:excluding:)`
    // (the user's own address is answered).
    func testAddressesOfCards_leaveOutTheUsersOwnAddresses() async throws {
        let ownCard = Self.card("Kim", "kim@home.example", familyName: "Vale")
        let partner = Self.card("Sam", "sam@home.example", familyName: "Vale")
        let store = CountingContactStore(contacts: [ownCard, partner])
        let resolver = makeResolver(store: store)

        let addresses = await resolver.addressesOfCards(matching: "vale", excluding: ["Kim@Home.example"])

        XCTAssertEqual(addresses, ["sam@home.example"])
    }

    /// A card gone since the walk: the lookup takes the next card that lists the address,
    /// with no walk of its own, where it answered nothing until the next change.
    // Revert-check: `identifiers.lazy.compactMap(…).first` in `searchContactByIndex`
    // (with only the first identifier read, the lookup answers nothing).
    func testLookup_firstCardGoneSinceTheWalk_takesTheNextCard() async throws {
        let unrelated = Self.card("Unrelated", "other@example.com")
        let first = Self.card("First Card", "f.irst@gmail.com")
        let second = Self.card("Second Card", "fi.rst@gmail.com")
        let store = CountingContactStore(contacts: [unrelated, first, second])
        let resolver = makeResolver(store: store)
        _ = await resolver.lookup(email: "another.miss@gmail.com")

        // Deleted with no change posted yet, so the index walked before still answers.
        store.replaceAll(with: [unrelated, second])
        let match = await resolver.lookup(email: "first@gmail.com")

        XCTAssertEqual(match?.contactIdentifier, second.identifier)
        XCTAssertEqual(store.enumerationCount, 1)
    }

    /// A walk in which no card lists an address is not kept: it is what a read before
    /// the device's first unlock may answer, and kept, it answered "no card" for every
    /// address until the next change in Contacts. The next lookup walks again and finds a
    /// card added with no change posted.
    // Revert-check: `!index.isEmpty` in `currentEmailIndex` (the empty index answers the
    // second lookup: no card).
    // HONEST SCOPE: what Contacts answer before the first unlock, and whether a change is
    // posted after it, were not measured; this pins only that an empty walk is not kept.
    func testEmailIndex_emptyWalk_isNotKept() async throws {
        let store = CountingContactStore(contacts: [])
        let resolver = makeResolver(store: store)
        _ = await resolver.lookup(email: "first.miss@gmail.com")
        let heldAfterAnEmptyWalk = await resolver.holdsEmailIndex

        store.add(Self.card("A Friend", "a.friend@gmail.com"))
        let match = await resolver.lookup(email: "afriend@gmail.com")

        XCTAssertFalse(heldAfterAnEmptyWalk)
        XCTAssertEqual(match?.displayName, "A Friend")
        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// A memory warning drops the email index, which `NSCache` would not let go of; the
    /// next use walks again.
    // Revert-check: `emailIndex = nil` in `handleMemoryWarning` (the index is kept and the
    // next miss walks nothing).
    // HONEST SCOPE: calls the handler; that the resolver starts its `MemoryWarningObserver`
    // is pinned for no cache here, since a memory warning posted in the test host reaches
    // every shared cache.
    func testEmailIndex_memoryWarning_dropsIt() async throws {
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let resolver = makeResolver(store: store)
        _ = await resolver.lookup(email: "first.miss@gmail.com")
        let heldBefore = await resolver.holdsEmailIndex

        await resolver.handleMemoryWarning()
        let heldAfter = await resolver.holdsEmailIndex
        _ = await resolver.lookup(email: "second.miss@gmail.com")

        XCTAssertTrue(heldBefore)
        XCTAssertFalse(heldAfter)
        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// A settled change in Contacts drops an index walked before the change, which is no
    /// answer now, and keeps one walked since, which is.
    // Revert-check: the `emailIndex = nil` in `invalidateMatchesAfterStoreChange` (the
    // stale index is held), and its `generation != contactsGeneration.current` term (with
    // the index dropped whatever its generation, the one walked since is dropped and the
    // third miss walks again).
    func testSettledStoreChange_dropsAStaleIndex_andKeepsOneWalkedSince() async throws {
        let center = NotificationCenter()
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let resolver = makeResolver(store: store, notificationCenter: center)
        _ = await resolver.lookup(email: "first.miss@gmail.com")

        center.post(name: .CNContactStoreDidChange, object: nil)
        await resolver.invalidateMatchesAfterStoreChange()
        let heldAfterTheChange = await resolver.holdsEmailIndex

        _ = await resolver.lookup(email: "second.miss@gmail.com")
        await resolver.invalidateMatchesAfterStoreChange()
        let heldWhenCurrent = await resolver.holdsEmailIndex
        _ = await resolver.lookup(email: "third.miss@gmail.com")

        XCTAssertFalse(heldAfterTheChange)
        XCTAssertTrue(heldWhenCurrent)
        XCTAssertEqual(store.enumerationCount, 2)
    }

    /// The walk formats no name: a lookup and a photo batch read none. The first name
    /// search formats every card's once, and later searches format nothing.
    // Revert-check: the `if let namedCards { return namedCards }` memo in
    // `namedCardsFormattingIfNeeded` (the second search finds no card: the walked cards
    // were let go at the first), and the laziness itself (with
    // `_ = namedCardsFormattingIfNeeded()` at the end of the index's `init`, the walk
    // formats every card).
    func testEmailIndex_formatsNamesOnlyWhenASearchAsks() throws {
        let store = CountingContactStore(contacts: [
            Self.card("Bob", "bob@x.example", familyName: "Smith"),
            Self.card("Carol", "carol@x.example"),
            Self.card("Dan", "dan@x.example")
        ])
        var formatted = 0
        let index = try ContactEmailIndex(generation: 0, reading: store) { contact in
            formatted += 1
            return CNContactFormatter.string(from: contact, style: .fullName)
        }
        _ = index.identifiers(listing: "bob@x.example")
        let formattedByTheWalk = formatted

        let first = index.addresses(ofCardsNamedLike: "smith")
        let second = index.addresses(ofCardsNamedLike: "carol")

        XCTAssertEqual(formattedByTheWalk, 0)
        XCTAssertEqual(first, ["bob@x.example"])
        XCTAssertEqual(second, ["carol@x.example"])
        XCTAssertEqual(formatted, 3)
    }

    /// A small batch takes a dotted Gmail card's photo too: the predicate cannot match
    /// the address once its dots are stripped, so the batch asks the email index for the
    /// Gmail addresses no predicate matched, as a lookup does. Until 2026-11-28 a batch
    /// of ten or fewer had no photo for such a sender.
    // Revert-check: the `photosFromEmailIndex(for: unmatchedGmailAddresses)` merge in
    // `performBatchLookup` (the dotted card's photo is missing).
    func testAvatarBatch_smallBatch_findsADottedGmailCardsPhoto() async throws {
        let dotted = Self.photoCard("Dotted", "fi.rst@gmail.com", photo: Data([0x07]))
        let store = CountingContactStore(contacts: [dotted])
        let resolver = makeResolver(store: store)

        let photos = await resolver.resolveAvatarDataBatch(for: ["first@gmail.com", "plain@example.com"])

        XCTAssertEqual(photos, ["first@gmail.com": Data([0x07])])
        XCTAssertEqual(store.identifierReadCount, 1)
        XCTAssertEqual(store.predicateSearchCount, 1)
        XCTAssertEqual(store.enumerationCount, 1)
    }

    /// A small batch whose misses are not Gmail addresses walks nothing: the predicate
    /// answered them.
    // Revert-check: the `EmailNormalizer.isGmailAddress(email)` term in
    // `performBatchLookup` (every unmatched address goes to the index, which walks).
    func testAvatarBatch_smallBatchOfOtherMisses_walksNothing() async throws {
        let store = CountingContactStore(contacts: [Self.card("Someone Else", "other@example.com")])
        let resolver = makeResolver(store: store)

        let photos = await resolver.resolveAvatarDataBatch(for: ["plain@example.com", "another@example.com"])

        XCTAssertEqual(photos, [:])
        XCTAssertEqual(store.enumerationCount, 0)
    }

    // MARK: - Fixture

    private func makeResolver(
        store: CountingContactStore,
        status: @escaping () -> CNAuthorizationStatus = { .authorized },
        notificationCenter: NotificationCenter = NotificationCenter()
    ) -> ContactsResolver {
        ContactsResolver(
            authorizationStatusProvider: status,
            contactReader: store,
            notificationCenter: notificationCenter
        )
    }

    /// A card that has a photo: Contacts gives a card its thumbnail when it saves it, so a
    /// card made in memory has none, and the fake's stands in for it.
    private static func photoCard(_ givenName: String, _ email: String, photo: Data) -> CNContact {
        let contact = PhotoCard(photo: photo)
        contact.givenName = givenName
        contact.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: email as NSString)]
        return contact
    }

    private static func card(_ givenName: String, _ email: String, familyName: String = "") -> CNContact {
        let contact = CNMutableContact()
        contact.givenName = givenName
        contact.familyName = familyName
        contact.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: email as NSString)]
        return contact.copy() as! CNContact
    }
}

/// An address book of the test's own, which counts what the resolver reads of it. Its
/// predicate search matches an address as typed, ignoring case, as Contacts does; the
/// walk visits the cards in the order they were given.
///
/// `@unchecked Sendable`: `lock` guards the cards, the counts and the switches.
final class CountingContactStore: ContactStoreReading, @unchecked Sendable {
    private let lock = NSLock()
    private var contacts: [CNContact]
    private var _predicateSearchCount = 0
    private var _enumerationCount = 0
    private var _enumeratedKeys: [[String]] = []
    private var _identifierReadCount = 0
    private var _failsEnumeration = false
    private var _failsPredicateSearch = false
    private var _failsIdentifierRead = false
    private var _onEnumerate: (() -> Void)?
    private var _onVisit: ((Int) -> Void)?

    init(contacts: [CNContact]) {
        self.contacts = contacts
    }

    var predicateSearchCount: Int { lock.withLock { _predicateSearchCount } }
    var enumerationCount: Int { lock.withLock { _enumerationCount } }
    /// The plain keys each walk asked for, in order.
    var enumeratedKeys: [[String]] { lock.withLock { _enumeratedKeys } }
    var identifierReadCount: Int { lock.withLock { _identifierReadCount } }
    var failsEnumeration: Bool {
        get { lock.withLock { _failsEnumeration } }
        set { lock.withLock { _failsEnumeration = newValue } }
    }
    var failsPredicateSearch: Bool {
        get { lock.withLock { _failsPredicateSearch } }
        set { lock.withLock { _failsPredicateSearch = newValue } }
    }
    var failsIdentifierRead: Bool {
        get { lock.withLock { _failsIdentifierRead } }
        set { lock.withLock { _failsIdentifierRead = newValue } }
    }
    /// Run inside each walk, before it visits any card.
    var onEnumerate: (() -> Void)? {
        get { lock.withLock { _onEnumerate } }
        set { lock.withLock { _onEnumerate = newValue } }
    }
    var onVisit: ((Int) -> Void)? {
        get { lock.withLock { _onVisit } }
        set { lock.withLock { _onVisit = newValue } }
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
        let (all, fails, hook, visit) = lock.withLock { () -> ([CNContact], Bool, (() -> Void)?, ((Int) -> Void)?) in
            _enumerationCount += 1
            _enumeratedKeys.append(keysToFetch.compactMap { $0 as? String })
            return (contacts, _failsEnumeration, _onEnumerate, _onVisit)
        }
        hook?()
        if fails {
            throw NSError(domain: "CountingContactStore", code: 1)
        }
        for (index, contact) in all.enumerated() {
            if body(contact) { return }
            visit?(index)
        }
    }

    func contacts(withIdentifiers identifiers: [String], keysToFetch: [CNKeyDescriptor]) throws -> [CNContact] {
        let (all, fails) = lock.withLock { () -> ([CNContact], Bool) in
            _identifierReadCount += 1
            return (contacts, _failsIdentifierRead)
        }
        if fails { throw NSError(domain: "CountingContactStore", code: 3) }
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.identifier) }
    }
}

/// A card with a photo, as Contacts gives one when it saves the card.
private final class PhotoCard: CNMutableContact {
    private let photo: Data

    init(photo: Data) {
        self.photo = photo
        super.init()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var imageDataAvailable: Bool { true }
    override var thumbnailImageData: Data? { photo }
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
