import XCTest
import CoreData
import Contacts
@testable import esc_chatmail

/// Fixtures, saves, and assertions go through a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never `stack.viewContext`,
/// which is private-queue. The test bodies use it directly, so `@MainActor` on
/// the class is what puts those accesses on-queue; see that helper for what the
/// private-queue shape races.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ParticipantLoaderTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        context = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        context = nil
        stack = nil
        super.tearDown()
    }

    private func saveViewContext() throws {
        guard context.hasChanges else { return }
        try context.save()
    }

    func testLoadParticipants_resolvesNamesWithContactsUnavailable() async throws {
        // Fresh-install state: contacts lookups return nothing (permission not
        // determined). Names must still resolve from stored person data instead
        // of leaving the row on the raw-address fallback.
        let conversation = ConversationBuilder()
            .withDisplayName("Friend Name")
            .withParticipantHash("hash-contactless-names")
            .build(in: context)
        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Friend Name")
            .build(in: context)
        addConversationParticipant(person: friend, to: conversation)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation,
            currentUserEmail: "me@example.com",
            includePhotos: true
        )

        XCTAssertEqual(info.formattedDisplayName, "Friend Name")
        XCTAssertTrue(info.photos.isEmpty)
    }

    func testLastKnown_entryOlderThanTheTTL_isDrawnWhileTheStrictLookupMisses() async throws {
        let (conversation, _) = try makeConversationWithAlice(named: "Alice Baker")
        let loader = makeLoader(factory: SnapshotContextFactory(), ttl: 0.05)
        var loads = 0
        _ = await appearAsARow(conversation, loader: loader, loads: &loads)
        try await Task.sleep(for: .milliseconds(75))

        XCTAssertNil(rowLookup(conversation, loader: loader))
        XCTAssertEqual(lastKnown(conversation, loader: loader)?.formattedDisplayName, "Alice Baker")
        XCTAssertEqual(ConversationRowView.displayedName(
            snapshot: ConversationSnapshot(from: conversation),
            conversationObjectID: conversation.objectID,
            currentUserEmail: "me@example.com",
            participantLoader: loader
        ), "Alice Baker")
        XCTAssertNil(rowLookup(conversation, loader: loader), "Drawing an expired name must not renew it")
    }

    func testLastKnown_afterInvalidateAll_isNil() async throws {
        let (conversation, person) = try makeConversationWithAlice(named: "Alice Baker")
        let tracker = ParticipantRollupDependencyTracker(notificationCenter: NotificationCenter())
        let loader = makeLoader(factory: SnapshotContextFactory(), tracker: tracker)
        var loads = 0
        _ = await appearAsARow(conversation, loader: loader, loads: &loads)
        XCTAssertEqual(lastKnown(conversation, loader: loader)?.formattedDisplayName, "Alice Baker")
        XCTAssertNil(lastKnown(conversation, loader: loader, email: "other@example.com"))
        person.displayName = "Alicia"
        XCTAssertNil(lastKnown(conversation, loader: loader), "A new snapshot fingerprint cannot draw the old name")
        person.displayName = "Alice Baker"
        tracker.invalidateAll()
        XCTAssertNil(lastKnown(conversation, loader: loader))
    }

    func testLoadParticipants_afterTheTTL_readsTheSnapshotAgain() async throws {
        let (conversation, _) = try makeConversationWithAlice(named: "Alice Baker")
        let factory = SnapshotContextFactory()
        let loader = makeLoader(factory: factory, ttl: 0.05)
        var loads = 0
        _ = await appearAsARow(conversation, loader: loader, loads: &loads)
        XCTAssertEqual(factory.contexts.count, 1)
        _ = MessageBuilder().withId("latest-header").withSender(email: "alice@example.com", name: "Alice New")
            .inConversation(conversation).build(in: context)
        try saveViewContext()
        try await Task.sleep(for: .milliseconds(75))

        let info = await appearAsARow(conversation, loader: loader, loads: &loads)
        XCTAssertEqual(factory.contexts.count, 2)
        XCTAssertEqual(info.formattedDisplayName, "Alice New")
    }

    private func lastKnown(
        _ conversation: Conversation, loader: ParticipantLoader, email: String = "me@example.com"
    ) -> ParticipantLoader.ParticipantInfo? {
        let snapshot = ConversationSnapshot(from: conversation)
        return loader.lastKnownParticipantInfo(
            conversationObjectID: conversation.objectID, participantHash: snapshot.participantHash,
            currentUserEmail: email, fallbackDisplayName: snapshot.displayNameHint,
            participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
        )
    }

    func testExtractNonMeParticipants_excludesHideMyEmailRelay() throws {
        let conversation = ConversationBuilder()
            .withDisplayName("San, Hide")
            .build(in: context)

        let sender = PersonBuilder()
            .withEmail("tickets@sfballet.org")
            .withDisplayName("San Francisco Ballet")
            .build(in: context)

        let hideRelay = PersonBuilder()
            .withEmail("thud-others-1n@icloud.com")
            .withDisplayName("Hide My Email")
            .build(in: context)

        let me = PersonBuilder()
            .withEmail("kmthau@gmail.com")
            .withDisplayName("Kevin Thau")
            .build(in: context)

        addConversationParticipant(person: sender, to: conversation)
        addConversationParticipant(person: hideRelay, to: conversation)
        addConversationParticipant(person: me, to: conversation)
        try context.save()

        let emails = ParticipantLoader.shared.extractNonMeParticipants(
            from: conversation,
            currentUserEmail: "kmthau@gmail.com"
        )

        XCTAssertEqual(emails, ["tickets@sfballet.org"])
    }

    func testLoadParticipants_excludesSelfAliasesFromUniqueParticipantCount() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Friend, Kevin")
            .build(in: context)

        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Friend")
            .build(in: context)

        let meGmail = PersonBuilder()
            .withEmail("kmthau@gmail.com")
            .withDisplayName("Kevin Thau")
            .build(in: context)

        let meICloud = PersonBuilder()
            .withEmail("kthau@me.com")
            .withDisplayName("Kevin Thau")
            .build(in: context)

        addConversationParticipant(person: friend, to: conversation)
        addConversationParticipant(person: meGmail, to: conversation)
        addConversationParticipant(person: meICloud, to: conversation)
        _ = MessageBuilder()
            .withSender(email: "friend@example.com", name: "Friend")
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in
                ["kmthau@gmail.com", "kthau@me.com"]
            },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation,
            currentUserEmail: "kmthau@gmail.com",
            includePhotos: false
        )

        XCTAssertEqual(info.emails, ["friend@example.com"])
        XCTAssertEqual(info.totalUniqueParticipants, 1)
        XCTAssertEqual(info.formattedDisplayName, "Friend")
    }

    func testLoadParticipants_deletedConversationObjectID_returnsFallback() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .build(in: context)
        try context.save()

        let conversationObjectID = conversation.objectID
        context.delete(conversation)
        try context.save()

        let info = await ParticipantLoader.shared.loadParticipants(
            from: conversationObjectID,
            in: context,
            currentUserEmail: "kmthau@gmail.com",
            maxParticipants: 4,
            fallbackDisplayName: "Fallback Name"
        )

        XCTAssertEqual(info.emails, [])
        XCTAssertEqual(info.displayNames, [])
        XCTAssertEqual(info.photos.count, 0)
        XCTAssertEqual(info.formattedDisplayName, "Fallback Name")
        XCTAssertEqual(info.totalUniqueParticipants, 0)
    }

    func testLoadParticipants_prefersContactDisplayNameForSingleParticipant() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback")
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("single-priority@example.com")
            .withDisplayName("Header Alias")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        try context.save()

        let loader = ParticipantLoader(contactsResolver: MockContactsResolving(contactMap: [
            "single-priority@example.com": ContactMatch(
                displayName: "Address Book Name",
                email: "single-priority@example.com",
                imageData: nil,
                contactIdentifier: "contact-single"
            )
        ]))

        let info = await loader.loadParticipants(
            from: conversation,
            currentUserEmail: "me@example.com",
            includePhotos: false
        )

        XCTAssertEqual(info.displayNames, ["Address Book Name"])
        XCTAssertEqual(info.formattedDisplayName, "Address Book Name")
    }

    func testLoadParticipants_noRealNameUsesEmailAddress() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("John Smith")
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("john.smith@example.com")
            .withDisplayName("John Smith")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.displayNames, [])
        XCTAssertEqual(info.formattedDisplayName, "john.smith@example.com")
    }

    func testLoadParticipants_preservesExplicitHeaderNameWhenStoredNameLooksAddressDerived() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("John Smith")
            .withParticipantHash(calculateParticipantHash(from: ["john.smith@example.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("john.smith@example.com")
            .withDisplayName("John Smith")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withSender(email: "john.smith@example.com", name: "John Smith")
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let contactsResolver = CountingContactsResolving(contactMap: [:])
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let first = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )
        let cached = loader.cachedParticipantInfo(
            conversationObjectID: conversation.objectID,
            participantHash: conversation.participantHash,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )
        let second = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(first.displayNames, ["John Smith"])
        XCTAssertEqual(first.formattedDisplayName, "John Smith")
        XCTAssertEqual(cached?.displayNames, ["John Smith"])
        XCTAssertEqual(cached?.formattedDisplayName, "John Smith")
        XCTAssertEqual(second.displayNames, ["John Smith"])
        XCTAssertEqual(second.formattedDisplayName, "John Smith")
        XCTAssertEqual(contactsResolver.lookupCount, 1)
    }

    func testLoadParticipants_latestFromHeaderNameWinsOverOlderMultiWordName() async throws {
        // A rebranded sender ("Technology Brothers" → "TBPN") must resolve to
        // the CURRENT From name even though the old name has more words and
        // still backs the stored Person row.
        let conversation = ConversationBuilder()
            .withDisplayName("Technology Brothers")
            .withParticipantHash(calculateParticipantHash(from: ["tbpn@mail.beehiiv.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("tbpn@mail.beehiiv.com")
            .withDisplayName("Technology Brothers")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withId("participant-loader-rebrand-older")
            .withSender(email: "tbpn@mail.beehiiv.com", name: "Technology Brothers")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withId("participant-loader-rebrand-newer")
            .withSender(email: "tbpn@mail.beehiiv.com", name: "TBPN")
            .withDate(Date(timeIntervalSince1970: 200))
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.formattedDisplayName, "TBPN")
    }

    func testLoadParticipants_olderFullerVariantStillUpgradesShortLatestName() async throws {
        // The newest-first rule must not regress the "Katie" → "Katie Thau"
        // upgrade through the fetch path: an older, fuller variant of the
        // same name still wins over the short current one.
        let conversation = ConversationBuilder()
            .withDisplayName("Katie")
            .withParticipantHash(calculateParticipantHash(from: ["katie@example.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("katie@example.com")
            .withDisplayName(nil)
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withId("participant-loader-fuller-older")
            .withSender(email: "katie@example.com", name: "Katie Thau")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withId("participant-loader-fuller-newer")
            .withSender(email: "katie@example.com", name: "Katie")
            .withDate(Date(timeIntervalSince1970: 200))
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.formattedDisplayName, "Katie Thau")
    }

    func testLoadParticipants_rebrandAcrossSenderEmailCaseVariantsResolvesNewestName() async throws {
        // The newest occurrence of a header name must be found across raw
        // sender-address case variants of the same normalized email — the
        // rebranded name wins even though its newest message used a variant
        // spelling of the address.
        let conversation = ConversationBuilder()
            .withDisplayName("Old Brand")
            .withParticipantHash(calculateParticipantHash(from: ["brand@example.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("brand@example.com")
            .withDisplayName("Old Brand")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withId("participant-loader-variant-oldest")
            .withSender(email: "brand@example.com", name: "Old Brand")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withId("participant-loader-variant-middle")
            .withSender(email: "brand@example.com", name: "NewBrand")
            .withDate(Date(timeIntervalSince1970: 150))
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withId("participant-loader-variant-newest")
            .withSender(email: "Brand@Example.com", name: "NewBrand")
            .withDate(Date(timeIntervalSince1970: 200))
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.formattedDisplayName, "NewBrand")
    }

    func testLoadParticipants_nameRevertedToEarlierVariantResolvesNewestOccurrence() async throws {
        // A name's rank is its NEWEST occurrence: a sender that reverts to an
        // earlier name ("Brand One" → "Brand Two" → back to "Brand One") must
        // resolve to the reverted-to name, not the middle one.
        let conversation = ConversationBuilder()
            .withDisplayName("Brand One")
            .withParticipantHash(calculateParticipantHash(from: ["revert@example.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("revert@example.com")
            .withDisplayName(nil)
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withId("participant-loader-revert-oldest")
            .withSender(email: "revert@example.com", name: "Brand One")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withId("participant-loader-revert-middle")
            .withSender(email: "revert@example.com", name: "Brand Two")
            .withDate(Date(timeIntervalSince1970: 200))
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withId("participant-loader-revert-newest")
            .withSender(email: "revert@example.com", name: "Brand One")
            .withDate(Date(timeIntervalSince1970: 300))
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.formattedDisplayName, "Brand One")
    }

    func testLoadParticipants_equalDateHeaderNamesTieBreakOnMessageId() async throws {
        // Two distinct From names with identical internalDates: the higher
        // message id counts as newest, keeping the winner deterministic.
        let conversation = ConversationBuilder()
            .withDisplayName("Tie")
            .withParticipantHash(calculateParticipantHash(from: ["tie@example.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("tie@example.com")
            .withDisplayName(nil)
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withId("participant-loader-tie-a")
            .withSender(email: "tie@example.com", name: "Alpha")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withId("participant-loader-tie-b")
            .withSender(email: "tie@example.com", name: "Beta")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.formattedDisplayName, "Beta")
    }

    func testLoadParticipants_preservesExplicitBrandNameMatchingEmailLocalPart() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Unknown Contact")
            .withParticipantHash(calculateParticipantHash(from: ["a16z@substack.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("a16z@substack.com")
            .withDisplayName("a16z")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withSender(email: "a16z@substack.com", name: "a16z")
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.displayNames, ["a16z"])
        XCTAssertEqual(info.formattedDisplayName, "a16z")
    }

    func testLoadParticipants_usesStoredNameWhenHeaderIsPlainRawLocalPart() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Unknown Contact")
            .withParticipantHash(calculateParticipantHash(from: ["john@example.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("john@example.com")
            .withDisplayName("John Appleseed")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withSender(email: "john@example.com", name: "john")
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.displayNames, ["John Appleseed"])
        XCTAssertEqual(info.formattedDisplayName, "John Appleseed")
    }

    func testLoadParticipants_omitsExplicitRawLocalPartWithSeparator() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("John Smith")
            .withParticipantHash(calculateParticipantHash(from: ["john.smith@example.com"]))
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("john.smith@example.com")
            .withDisplayName("John Smith")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withSender(email: "john.smith@example.com", name: "john.smith")
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.displayNames, [])
        XCTAssertEqual(info.formattedDisplayName, "john.smith@example.com")
    }

    func testLoadParticipants_doesNotCacheHeaderOnlyNameAfterHeaderRemoved() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("John Smith")
            .build(in: context)

        let participant = PersonBuilder()
            .withEmail("john.smith@example.com")
            .withDisplayName("John Smith")
            .build(in: context)

        addConversationParticipant(person: participant, to: conversation)
        let message = MessageBuilder()
            .withSender(email: "john.smith@example.com", name: "John Smith")
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let withHeader = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        context.delete(message)
        try context.save()

        let withoutHeader = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(withHeader.formattedDisplayName, "John Smith")
        XCTAssertEqual(withoutHeader.displayNames, [])
        XCTAssertEqual(withoutHeader.formattedDisplayName, "john.smith@example.com")
    }

    func testLoadParticipants_groupOmitsAddressDerivedNamesAndShowsCount() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("John & Sarah")
            .build(in: context)

        let john = PersonBuilder()
            .withEmail("john.smith@example.com")
            .withDisplayName("John Smith")
            .build(in: context)
        let sarah = PersonBuilder()
            .withEmail("sarah@example.com")
            .withDisplayName("Sarah Connor")
            .build(in: context)

        addConversationParticipant(person: john, to: conversation)
        addConversationParticipant(person: sarah, to: conversation)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.displayNames, ["Sarah Connor"])
        XCTAssertEqual(info.formattedDisplayName, "Sarah Connor +1")
    }

    func testLoadParticipants_keepsAvatarIdentitiesAlignedWhenGroupOmitsFakeNames() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("John & Sarah")
            .build(in: context)

        let john = PersonBuilder()
            .withEmail("john.smith@example.com")
            .withDisplayName("John Smith")
            .build(in: context)
        let sarah = PersonBuilder()
            .withEmail("sarah@example.com")
            .withDisplayName("Sarah Connor")
            .build(in: context)

        addConversationParticipant(person: john, to: conversation)
        addConversationParticipant(person: sarah, to: conversation)
        try context.save()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { emails in
                emails.map { email in
                    ProfilePhoto(source: .cached, imageData: nil, url: "photo://\(email)")
                }
            },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: true
        )

        XCTAssertEqual(info.displayNames, ["Sarah Connor"])
        let namesByEmail = Dictionary(uniqueKeysWithValues: zip(info.emails, info.avatarDisplayNames))
        XCTAssertEqual(namesByEmail["john.smith@example.com"], "Unknown Contact")
        XCTAssertEqual(namesByEmail["sarah@example.com"], "Sarah Connor")
        XCTAssertEqual(info.avatarPhotos.count, 2)
        for (index, email) in info.emails.enumerated() {
            XCTAssertEqual(info.avatarPhotos[index]?.url, "photo://\(email)")
        }
        XCTAssertEqual(info.formattedDisplayName, "Sarah Connor +1")
    }

    // MARK: - Contact Deduplication Tests

    func testLoadParticipants_deduplicatesByContactIdentifier() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Test")
            .build(in: context)

        let workEmail = PersonBuilder()
            .withEmail("john@work.com")
            .withDisplayName("John Work")
            .build(in: context)

        let personalEmail = PersonBuilder()
            .withEmail("john@personal.com")
            .withDisplayName("John Personal")
            .build(in: context)

        addConversationParticipant(person: workEmail, to: conversation)
        addConversationParticipant(person: personalEmail, to: conversation)
        try context.save()

        // Both emails map to the same contact identifier
        let mockResolver = MockContactsResolving(contactMap: [
            "john@work.com": ContactMatch(displayName: "John Smith", email: "john@work.com", imageData: nil, contactIdentifier: "contact-123"),
            "john@personal.com": ContactMatch(displayName: "John Smith", email: "john@personal.com", imageData: nil, contactIdentifier: "contact-123")
        ])

        let loader = ParticipantLoader(contactsResolver: mockResolver)

        let info = await loader.loadParticipants(
            from: conversation,
            currentUserEmail: "me@example.com",
            includePhotos: false
        )

        // Should only show one participant since both emails belong to the same contact
        XCTAssertEqual(info.emails.count, 1)
        XCTAssertTrue([
            "john@work.com",
            "john@personal.com"
        ].contains(info.emails.first))
        XCTAssertEqual(info.totalUniqueParticipants, 1)
    }

    func testLoadParticipants_keepsSeparateParticipantsForDifferentContacts() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Test")
            .build(in: context)

        let alice = PersonBuilder()
            .withEmail("alice@example.com")
            .withDisplayName("Alice")
            .build(in: context)

        let bob = PersonBuilder()
            .withEmail("bob@example.com")
            .withDisplayName("Bob")
            .build(in: context)

        addConversationParticipant(person: alice, to: conversation)
        addConversationParticipant(person: bob, to: conversation)
        try context.save()

        let mockResolver = MockContactsResolving(contactMap: [
            "alice@example.com": ContactMatch(displayName: "Alice", email: "alice@example.com", imageData: nil, contactIdentifier: "contact-alice"),
            "bob@example.com": ContactMatch(displayName: "Bob", email: "bob@example.com", imageData: nil, contactIdentifier: "contact-bob")
        ])

        let loader = ParticipantLoader(contactsResolver: mockResolver)

        let info = await loader.loadParticipants(
            from: conversation,
            currentUserEmail: "me@example.com",
            includePhotos: false
        )

        XCTAssertEqual(info.emails.count, 2)
        XCTAssertEqual(info.totalUniqueParticipants, 2)
    }

    func testLoadParticipants_keepsEmailsWithNoMatchingContact() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Test")
            .build(in: context)

        let known = PersonBuilder()
            .withEmail("known@example.com")
            .withDisplayName("Known")
            .build(in: context)

        let unknown = PersonBuilder()
            .withEmail("unknown@example.com")
            .withDisplayName("Unknown")
            .build(in: context)

        addConversationParticipant(person: known, to: conversation)
        addConversationParticipant(person: unknown, to: conversation)
        try context.save()

        // Only one email has a contact match; the other returns nil
        let mockResolver = MockContactsResolving(contactMap: [
            "known@example.com": ContactMatch(displayName: "Known Person", email: "known@example.com", imageData: nil, contactIdentifier: "contact-1")
        ])

        let loader = ParticipantLoader(contactsResolver: mockResolver)

        let info = await loader.loadParticipants(
            from: conversation,
            currentUserEmail: "me@example.com",
            includePhotos: false
        )

        // Both should be kept since unknown has no contact to deduplicate against
        XCTAssertEqual(info.emails.count, 2)
        XCTAssertEqual(info.totalUniqueParticipants, 2)
    }

    func testSenderGroupingKeys_collapseEmailsForSameContact() async {
        let mockResolver = MockContactsResolving(contactMap: [
            "john@work.com": ContactMatch(displayName: "John Smith", email: "john@work.com", imageData: nil, contactIdentifier: "contact-123"),
            "john@personal.com": ContactMatch(displayName: "John Smith", email: "john@personal.com", imageData: nil, contactIdentifier: "contact-123")
        ])

        let loader = ParticipantLoader(contactsResolver: mockResolver)

        let groupingKeys = await loader.senderGroupingKeys(for: [
            "john@work.com",
            "john@personal.com"
        ])

        XCTAssertEqual(groupingKeys[EmailNormalizer.normalize("john@work.com")], "contact:contact-123")
        XCTAssertEqual(groupingKeys[EmailNormalizer.normalize("john@personal.com")], "contact:contact-123")
    }

    func testSenderGroupingKeys_keepDistinctContactsSeparate() async {
        let mockResolver = MockContactsResolving(contactMap: [
            "alice@example.com": ContactMatch(displayName: "Alice", email: "alice@example.com", imageData: nil, contactIdentifier: "contact-alice"),
            "bob@example.com": ContactMatch(displayName: "Bob", email: "bob@example.com", imageData: nil, contactIdentifier: "contact-bob")
        ])

        let loader = ParticipantLoader(contactsResolver: mockResolver)

        let groupingKeys = await loader.senderGroupingKeys(for: [
            "alice@example.com",
            "bob@example.com"
        ])

        XCTAssertEqual(groupingKeys[EmailNormalizer.normalize("alice@example.com")], "contact:contact-alice")
        XCTAssertEqual(groupingKeys[EmailNormalizer.normalize("bob@example.com")], "contact:contact-bob")
    }

    func testResolveParticipants_deduplicatesParticipantsListByContactIdentifier() async {
        let mockResolver = MockContactsResolving(contactMap: [
            "john@work.com": ContactMatch(displayName: "John Smith", email: "john@work.com", imageData: nil, contactIdentifier: "contact-123"),
            "john@personal.com": ContactMatch(displayName: "John Smith", email: "john@personal.com", imageData: nil, contactIdentifier: "contact-123")
        ])

        let loader = ParticipantLoader(contactsResolver: mockResolver)

        let resolvedParticipants = await loader.resolveParticipants(for: [
            "john@work.com",
            "john@personal.com"
        ])

        XCTAssertEqual(resolvedParticipants.count, 1)
        XCTAssertEqual(resolvedParticipants.first?.email, "john@work.com")
        XCTAssertEqual(resolvedParticipants.first?.displayName, "John Smith")
        XCTAssertEqual(resolvedParticipants.first?.contactIdentifier, "contact-123")
    }

    /// The Participants sheet: a sender whose From header names him "Jacob Laycock" (the name
    /// the chat header shows) resolves to that name there too. His stored and cached Person name
    /// restates the address, which the resolver rejects as possibly synthesized, so the bare
    /// `resolveParticipants(for:)` the sheet used labeled him "Unknown Contact".
    ///
    /// Revert-check: passing `[:]` for `headerDisplayNamesByEmail` in
    /// `ParticipantLoader.resolveParticipants(inConversation:context:currentUserEmail:)` fails this test.
    func testResolveParticipantsInConversation_headerNamedSenderWithAddressDerivedStoredName_resolvesHeaderName() async throws {
        let email = "jacob.laycock@studs.com"
        let conversation = ConversationBuilder()
            .withDisplayName("Jacob Laycock")
            .withParticipantHash(calculateParticipantHash(from: [email]))
            .build(in: context)
        let jacob = PersonBuilder()
            .withEmail(email)
            .withDisplayName("Jacob Laycock")
            .build(in: context)
        addConversationParticipant(person: jacob, to: conversation)
        _ = MessageBuilder()
            .withSender(email: email, name: "Jacob Laycock")
            .inConversation(conversation)
            .build(in: context)
        try saveViewContext()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in "Jacob Laycock" },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let bare = await loader.resolveParticipants(for: [email])
        let resolved = await loader.resolveParticipants(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com"
        )

        // The pre-fix sheet's view of the same participant.
        XCTAssertEqual(bare.first?.displayName, PersonDisplayNameResolver.fallbackConversationName())
        XCTAssertEqual(bare.first?.isRealDisplayName, false)
        XCTAssertEqual(resolved, [
            ParticipantLoader.ResolvedParticipant(
                email: email,
                displayName: "Jacob Laycock",
                isRealDisplayName: true,
                contactIdentifier: nil
            )
        ])
    }

    /// The sheet lists the participants the chat header does: the user's send-as aliases are not
    /// participants, though the sheet's old email list excluded only the primary address.
    ///
    /// Revert-check: passing `[currentUserEmail]` instead of the loaded aliases as
    /// `currentUserAliases` in `ParticipantLoader.resolveParticipants(inConversation:context:currentUserEmail:)`
    /// fails this test.
    func testResolveParticipantsInConversation_sendAsAliasParticipant_isExcluded() async throws {
        let friendEmail = "friend@example.com"
        let conversation = ConversationBuilder()
            .withDisplayName("Friend Name")
            .build(in: context)
        let friend = PersonBuilder()
            .withEmail(friendEmail)
            .withDisplayName("Friend Name")
            .build(in: context)
        let myAlias = PersonBuilder()
            .withEmail("me.work@example.org")
            .withDisplayName("Me At Work")
            .build(in: context)
        addConversationParticipant(person: friend, to: conversation)
        addConversationParticipant(person: myAlias, to: conversation)
        try saveViewContext()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com", "me.work@example.org"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let resolved = await loader.resolveParticipants(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com"
        )

        XCTAssertEqual(resolved.map(\.email), [friendEmail])
    }

    /// End to end for the reported bug, from the sheet's resolve to the unsaved `CNMutableContact`
    /// the add screen opens with. The stored Person name here holds the address itself (a To/Cc
    /// header of the form `"jacob.laycock@studs.com" <jacob.laycock@studs.com>` won
    /// `EmailNormalizer.isBetterDisplayName` over "Jacob Laycock" before it refused
    /// email-shaped names, and rows merged then are not rewritten), which is what the removed
    /// `ChatContactManager.createNewContact(for: Person)` read: it put the address in the
    /// given-name field and no name anywhere.
    ///
    /// Revert-check: passing `[:]` for `headerDisplayNamesByEmail` in
    /// `ParticipantLoader.resolveParticipants(inConversation:context:currentUserEmail:)` fails this test.
    /// HONEST SCOPE: `ParticipantsListView` choosing this resolve and
    /// `NewContactPrefillPolicy.prefill(for:storedDisplayName:)` is view glue with no UI test
    /// target; this test composes the same three calls the view makes.
    func testParticipantsSheetNewContact_headerNamedSenderWithAddressStoredName_prefillsHeaderName() async throws {
        let email = "jacob.laycock@studs.com"
        let conversation = ConversationBuilder()
            .withDisplayName("Jacob Laycock")
            .withParticipantHash(calculateParticipantHash(from: [email]))
            .build(in: context)
        let jacob = PersonBuilder()
            .withEmail(email)
            .withDisplayName(email)
            .build(in: context)
        addConversationParticipant(person: jacob, to: conversation)
        _ = MessageBuilder()
            .withSender(email: email, name: "Jacob Laycock")
            .inConversation(conversation)
            .build(in: context)
        try saveViewContext()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in email },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let resolved = await loader.resolveParticipants(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com"
        )
        let participant = try XCTUnwrap(resolved.first)
        let contact = ChatContactManager.newContact(from: NewContactPrefillPolicy.prefill(
            for: participant,
            storedDisplayName: email
        ))

        XCTAssertEqual(participant.displayName, "Jacob Laycock")
        XCTAssertEqual(contact.givenName, "Jacob")
        XCTAssertEqual(contact.familyName, "Laycock")
        XCTAssertEqual(contact.emailAddresses.map { $0.value as String }, [email])
    }

    /// No From header names the participant and the stored name only restates the address (he
    /// was only ever To/Cc'd as "Jacob Laycock"): the row stays "Unknown Contact", as the
    /// resolver's title rules require, but the add screen still opens with the stored name.
    ///
    /// Revert-check: replacing `storedDisplayName` with nil in
    /// `NewContactPrefillPolicy.prefill(for:storedDisplayName:)` fails this test.
    /// HONEST SCOPE: the row half pins existing resolver behavior and survives any revert here.
    func testResolveParticipantsInConversation_noHeaderNameAndAddressDerivedStoredName_staysUnnamedButPrefillsStoredName() async throws {
        let email = "jacob.laycock@studs.com"
        let conversation = ConversationBuilder()
            .withDisplayName("Jacob Laycock")
            .build(in: context)
        let jacob = PersonBuilder()
            .withEmail(email)
            .withDisplayName("Jacob Laycock")
            .build(in: context)
        addConversationParticipant(person: jacob, to: conversation)
        try saveViewContext()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let resolved = await loader.resolveParticipants(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com"
        )
        let participant = try XCTUnwrap(resolved.first)

        XCTAssertFalse(participant.isRealDisplayName)
        XCTAssertEqual(
            NewContactPrefillPolicy.prefill(for: participant, storedDisplayName: "Jacob Laycock").name,
            NewContactPrefillPolicy.NameComponents(givenName: "Jacob", familyName: "Laycock")
        )
    }

    /// The sheet a mailing list's header opens lists everyone who has written to the list,
    /// read from its messages. The list's one participant row is the first poster's: it is
    /// the only person `resolveParticipants(inConversation:context:currentUserEmail:)` knows
    /// of, which is why a list's header used to open nothing.
    ///
    /// Revert-check: replacing the `ConversationParticipantExtractor.nonMeSenderEmails` call in
    /// `ParticipantLoader.resolveSenders(inConversation:context:currentUserEmail:)` with
    /// `ConversationParticipantExtractor.extractNonMeParticipants(from:currentUserEmail:currentUserAliases:)`
    /// fails this test: only the first poster is listed.
    func testResolveSendersInConversation_listSeededWithFirstPoster_listsEverySenderInAddressOrder() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Analytical Engines")
            .asList()
            .build(in: context)
        let firstPoster = PersonBuilder()
            .withEmail("zed@example.com")
            .withDisplayName("Zed Shaw")
            .build(in: context)
        addConversationParticipant(person: firstPoster, to: conversation)
        _ = MessageBuilder()
            .withSender(email: "zed@example.com", name: "Zed Shaw")
            .inConversation(conversation)
            .build(in: context)
        // One person, whose address two posts spell differently: one row.
        _ = MessageBuilder()
            .withSender(email: "ada@example.com", name: "Ada Lovelace")
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withSender(email: "Ada@example.com", name: "Ada Lovelace")
            .inConversation(conversation)
            .build(in: context)
        try saveViewContext()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let participants = await loader.resolveParticipants(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com"
        )
        let senders = await loader.resolveSenders(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com"
        )

        // What the sheet would have listed for the list: its first poster and nobody since.
        XCTAssertEqual(participants.map(\.email), ["zed@example.com"])
        XCTAssertEqual(senders, [
            ParticipantLoader.ResolvedParticipant(
                email: "Ada@example.com",
                displayName: "Ada Lovelace",
                isRealDisplayName: true,
                contactIdentifier: nil
            ),
            ParticipantLoader.ResolvedParticipant(
                email: "zed@example.com",
                displayName: "Zed Shaw",
                isRealDisplayName: true,
                contactIdentifier: nil
            )
        ])
    }

    /// The user's own posts to a list are not its senders: neither a sent message nor the copy
    /// of one the list delivered back from a send-as alias, which is a received message.
    ///
    /// Revert-check: passing `[]` for `currentUserAliases` to
    /// `ConversationParticipantExtractor.nonMeSenderEmails` in
    /// `ParticipantLoader.resolveSenders(inConversation:context:currentUserEmail:)` fails this
    /// test: the alias is listed.
    func testResolveSendersInConversation_ownPostsAndSendAsAlias_areExcluded() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Analytical Engines")
            .asList()
            .build(in: context)
        _ = MessageBuilder()
            .withSender(email: "ada@example.com", name: "Ada Lovelace")
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withSender(email: "me@example.com", name: "Me")
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withSender(email: "me.work@example.org", name: "Me At Work")
            .inConversation(conversation)
            .build(in: context)
        try saveViewContext()

        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com", "me.work@example.org"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let senders = await loader.resolveSenders(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com"
        )

        XCTAssertEqual(senders.map(\.email), ["ada@example.com"])
    }

    // MARK: - A list's senders, a batch at a time

    /// A list with more senders than one batch hands them over as they are resolved, so the
    /// sheet draws its first rows without waiting for its last: each sender is asked of
    /// Contacts in turn, and a list can have hundreds.
    ///
    /// Revert-check: resolving with the unbatched
    /// `resolver.resolveParticipants(for:storedDisplayNamesByEmail:headerDisplayNamesByEmail:)`
    /// in `ParticipantLoader.resolveSenders`, as it was, makes this fail: nothing is handed
    /// over before the whole list. So does calling `onProgress` after the last batch too in
    /// `ParticipantInfoResolver`'s batched resolve: a third call is then made.
    func testResolveSendersInConversation_moreSendersThanABatch_handsOverTheSendersResolvedSoFar() async throws {
        let conversation = try makeListConversation(senderCount: 7)
        let loader = makeSenderLoader(contactsResolver: MockContactsResolving(contactMap: [:]))
        var handedOver: [[String]] = []

        let senders = await loader.resolveSenders(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com",
            batchSize: 3,
            onProgress: { handedOver.append($0.map(\.email)) }
        )

        let everyone = (1...7).map { "sender\($0)@example.com" }
        XCTAssertEqual(senders.map(\.email), everyone)
        XCTAssertEqual(handedOver, [Array(everyone.prefix(3)), Array(everyone.prefix(6))])
    }

    /// Nearly every list has no more senders than one batch, and is resolved in one go as it
    /// was: nothing is handed over before the result.
    ///
    /// Revert-check: the `if batchStart < emails.endIndex` around the `onProgress` call in
    /// `ParticipantInfoResolver`'s batched resolve (call it after every batch) makes this
    /// fail.
    func testResolveSendersInConversation_noMoreSendersThanABatch_handsNothingOverBeforeTheResult() async throws {
        let conversation = try makeListConversation(senderCount: 3)
        let loader = makeSenderLoader(contactsResolver: MockContactsResolving(contactMap: [:]))
        var handedOverCount = 0

        let senders = await loader.resolveSenders(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com",
            batchSize: 3,
            onProgress: { _ in handedOverCount += 1 }
        )

        XCTAssertEqual(senders.count, 3)
        XCTAssertEqual(handedOverCount, 0)
    }

    /// Two addresses of one contact are one row, in different batches as in one.
    ///
    /// Revert-check: appending every participant of a batch in `ParticipantInfoResolver`'s
    /// batched resolve, whatever `seenParticipantKeys` holds, makes this fail: the contact
    /// is listed a second time, under its other address.
    func testResolveSendersInConversation_contactListedInAnEarlierBatch_isNotListedAgain() async throws {
        let conversation = try makeListConversation(senderCount: 4)
        let sameContact = [1, 4].map { number in
            ContactMatch(
                displayName: "Ada Lovelace",
                email: "sender\(number)@example.com",
                imageData: nil,
                contactIdentifier: "contact-ada"
            )
        }
        let loader = makeSenderLoader(contactsResolver: MockContactsResolving(contactMap: [
            "sender1@example.com": sameContact[0],
            "sender4@example.com": sameContact[1]
        ]))

        let senders = await loader.resolveSenders(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com",
            batchSize: 2,
            onProgress: { _ in }
        )

        XCTAssertEqual(
            senders.map(\.email),
            ["sender1@example.com", "sender2@example.com", "sender3@example.com"]
        )
        XCTAssertEqual(senders.first?.contactIdentifier, "contact-ada")
    }

    /// A sheet that is closed, or resolving again, cancels its load, and the senders not yet
    /// resolved are then not asked of Contacts at all.
    ///
    /// Revert-check: the `!Task.isCancelled` of the loop in `ParticipantInfoResolver`'s
    /// batched resolve makes this fail: all seven senders are looked up.
    func testResolveSendersInConversation_cancelledAfterTheFirstBatch_asksContactsNoFurther() async throws {
        let conversation = try makeListConversation(senderCount: 7)
        let contactsResolver = CountingContactsResolving()
        let loader = makeSenderLoader(contactsResolver: contactsResolver)
        let conversationID = conversation.objectID
        let context = try XCTUnwrap(self.context)

        // A task of its own, so that what is cancelled is the load and not the test.
        let senders = await Task { @MainActor in
            await loader.resolveSenders(
                inConversation: conversationID,
                context: context,
                currentUserEmail: "me@example.com",
                batchSize: 3,
                onProgress: { _ in withUnsafeCurrentTask { $0?.cancel() } }
            )
        }.value

        XCTAssertEqual(contactsResolver.lookupCount, 3)
        XCTAssertEqual(senders.count, 3)
    }

    /// A list conversation with one received message from each of `sender1@example.com` to
    /// `sender<senderCount>@example.com` (fewer than ten, so that order is address order).
    private func makeListConversation(senderCount: Int) throws -> Conversation {
        let conversation = ConversationBuilder()
            .withDisplayName("Analytical Engines")
            .asList()
            .build(in: context)
        for number in 1...senderCount {
            _ = MessageBuilder()
                .withSender(email: "sender\(number)@example.com", name: "Sender \(number)")
                .inConversation(conversation)
                .build(in: context)
        }
        try saveViewContext()
        return conversation
    }

    private func makeSenderLoader(contactsResolver: any ContactsResolving) -> ParticipantLoader {
        ParticipantLoader(
            contactsResolver: contactsResolver,
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )
    }

    func testLoadParticipants_usesCachedRollupForRepeatedLoadsOfUnchangedConversation() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .withParticipantHash(calculateParticipantHash(from: ["friend@example.com"]))
            .build(in: context)

        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Header Friend")
            .build(in: context)

        addConversationParticipant(person: friend, to: conversation)
        try context.save()

        let dependencyTracker = ParticipantRollupDependencyTracker()
        let contactsResolver = CountingContactsResolving(contactMap: [
            "friend@example.com": ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: nil,
                contactIdentifier: "contact-friend"
            )
        ])
        let photoCounter = Counter()
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { emails in
                photoCounter.increment()
                return emails.map { _ in
                    ProfilePhoto(source: .cached, imageData: nil, url: "file:///tmp/avatar.jpg")
                }
            },
            rollupDependencyTracker: dependencyTracker
        )

        let first = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName
        )
        let second = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName
        )

        XCTAssertEqual(first.formattedDisplayName, "Address Book Friend")
        XCTAssertEqual(second.formattedDisplayName, first.formattedDisplayName)
        XCTAssertEqual(second.displayNames, first.displayNames)
        XCTAssertEqual(second.emails, first.emails)
        XCTAssertEqual(contactsResolver.lookupCount, 1)
        XCTAssertEqual(photoCounter.count, 1)
    }

    func testLoadParticipants_invalidatesWhenParticipantMembershipChanges() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .withParticipantHash(calculateParticipantHash(from: ["alice@example.com"]))
            .build(in: context)

        let alice = PersonBuilder()
            .withEmail("alice@example.com")
            .withDisplayName("Alice Header")
            .build(in: context)

        addConversationParticipant(person: alice, to: conversation)
        try context.save()

        let dependencyTracker = ParticipantRollupDependencyTracker()
        let contactsResolver = CountingContactsResolving(contactMap: [
            "alice@example.com": ContactMatch(displayName: "Alice", email: "alice@example.com", imageData: nil, contactIdentifier: "contact-alice"),
            "bob@example.com": ContactMatch(displayName: "Bob", email: "bob@example.com", imageData: nil, contactIdentifier: "contact-bob")
        ])
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: dependencyTracker
        )

        _ = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        let bob = PersonBuilder()
            .withEmail("bob@example.com")
            .withDisplayName("Bob Header")
            .build(in: context)

        addConversationParticipant(person: bob, to: conversation)
        conversation.participantHash = calculateParticipantHash(from: ["alice@example.com", "bob@example.com"])
        try context.save()

        let updated = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(updated.totalUniqueParticipants, 2)
        XCTAssertEqual(Set(updated.displayNames), ["Alice", "Bob"])
        XCTAssertEqual(contactsResolver.lookupCount, 3)
    }

    func testLoadParticipants_invalidatesWhenFallbackDisplayNameChanges() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Old Fallback")
            .withParticipantHash(calculateParticipantHash(from: ["me@example.com"]))
            .build(in: context)
        try context.save()

        let loader = ParticipantLoader(
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let initial = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        conversation.displayName = "New Fallback"
        try context.save()

        let updated = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(initial.formattedDisplayName, "Old Fallback")
        XCTAssertEqual(updated.formattedDisplayName, "New Fallback")
    }

    func testLoadParticipants_doesNotInvalidateForUnrelatedConversationChanges() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .withParticipantHash(calculateParticipantHash(from: ["friend@example.com"]))
            .withSnippet("before")
            .withUnreadCount(1)
            .build(in: context)

        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Header Friend")
            .build(in: context)

        addConversationParticipant(person: friend, to: conversation)
        try context.save()

        let dependencyTracker = ParticipantRollupDependencyTracker()
        let contactsResolver = CountingContactsResolving(contactMap: [
            "friend@example.com": ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: nil,
                contactIdentifier: "contact-friend"
            )
        ])
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: dependencyTracker
        )

        _ = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        conversation.snippet = "after"
        conversation.inboxUnreadCount = 4
        conversation.pinned = true
        try context.save()

        let cached = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(cached.formattedDisplayName, "Address Book Friend")
        XCTAssertEqual(contactsResolver.lookupCount, 1)
    }

    func testLoadParticipants_includePhotosFalseStaysCheapAndPhotoUpgradeReusesBaseRollup() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .withParticipantHash(calculateParticipantHash(from: ["friend@example.com"]))
            .build(in: context)

        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Header Friend")
            .build(in: context)

        addConversationParticipant(person: friend, to: conversation)
        try context.save()

        let dependencyTracker = ParticipantRollupDependencyTracker()
        let contactsResolver = CountingContactsResolving(contactMap: [
            "friend@example.com": ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: nil,
                contactIdentifier: "contact-friend"
            )
        ])
        let photoCounter = Counter()
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { emails in
                photoCounter.increment()
                return emails.map { _ in
                    ProfilePhoto(source: .cached, imageData: nil, url: "file:///tmp/avatar.jpg")
                }
            },
            rollupDependencyTracker: dependencyTracker
        )

        let noPhotos = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )
        let cachedNoPhotos = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )
        let withPhotos = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: true
        )
        let cachedWithPhotos = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: true
        )

        XCTAssertEqual(noPhotos.photos.count, 0)
        XCTAssertEqual(cachedNoPhotos.photos.count, 0)
        XCTAssertEqual(withPhotos.photos.count, 1)
        XCTAssertEqual(cachedWithPhotos.photos.count, 1)
        XCTAssertEqual(contactsResolver.lookupCount, 1)
        XCTAssertEqual(photoCounter.count, 1)
    }

    func testLoadParticipants_invalidatesCachedRollupWhenParticipantDependencyChanges() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .withParticipantHash(calculateParticipantHash(from: ["friend@example.com"]))
            .build(in: context)

        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Header Friend")
            .build(in: context)

        addConversationParticipant(person: friend, to: conversation)
        try context.save()

        let dependencyTracker = ParticipantRollupDependencyTracker()
        let contactsResolver = CountingContactsResolving(contactMap: [
            "friend@example.com": ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: nil,
                contactIdentifier: "contact-friend"
            )
        ])
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: dependencyTracker
        )

        _ = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        dependencyTracker.invalidate(email: "friend@example.com")

        _ = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(contactsResolver.lookupCount, 2)
    }

    func testLoadParticipants_invalidatesCachedRollupWhenContactStoreChanges() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .withParticipantHash(calculateParticipantHash(from: ["friend@example.com"]))
            .build(in: context)

        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Header Friend")
            .build(in: context)

        addConversationParticipant(person: friend, to: conversation)
        try context.save()

        let dependencyTracker = ParticipantRollupDependencyTracker()
        let contactsResolver = CountingContactsResolving(contactMap: [:])
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: dependencyTracker
        )

        let initial = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        contactsResolver.setContact(
            ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: nil,
                contactIdentifier: "contact-friend"
            ),
            for: "friend@example.com"
        )
        NotificationCenter.default.post(name: .CNContactStoreDidChange, object: nil)

        let updated = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(initial.formattedDisplayName, "Header Friend")
        XCTAssertEqual(updated.formattedDisplayName, "Address Book Friend")
        XCTAssertEqual(contactsResolver.lookupCount, 2)
    }

    func testLoadParticipants_doesNotRetainRawPhotoPayloadsInRollupCache() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .withParticipantHash(calculateParticipantHash(from: ["friend@example.com"]))
            .build(in: context)

        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("Header Friend")
            .build(in: context)

        addConversationParticipant(person: friend, to: conversation)
        try context.save()

        let dependencyTracker = ParticipantRollupDependencyTracker()
        let contactsResolver = CountingContactsResolving(contactMap: [
            "friend@example.com": ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: nil,
                contactIdentifier: "contact-friend"
            )
        ])
        let photoCounter = Counter()
        let payload = Data(repeating: 0xAB, count: 1_024)
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { emails in
                photoCounter.increment()
                return emails.map { _ in
                    ProfilePhoto(source: .contacts, imageData: payload, url: nil)
                }
            },
            rollupDependencyTracker: dependencyTracker
        )

        let first = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: true
        )
        let second = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: true
        )

        XCTAssertEqual(first.photos.first?.imageData, payload)
        XCTAssertEqual(second.photos.first?.imageData, payload)
        XCTAssertEqual(photoCounter.count, 2)
        XCTAssertEqual(contactsResolver.lookupCount, 1)
    }

    func testLoadParticipants_cachedRollupPreservesDeduplicatedContactBehavior() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Fallback Name")
            .withParticipantHash(calculateParticipantHash(from: ["john@personal.com", "john@work.com"]))
            .build(in: context)

        let workEmail = PersonBuilder()
            .withEmail("john@work.com")
            .withDisplayName("John Work")
            .build(in: context)
        let personalEmail = PersonBuilder()
            .withEmail("john@personal.com")
            .withDisplayName("John Personal")
            .build(in: context)

        addConversationParticipant(person: workEmail, to: conversation)
        addConversationParticipant(person: personalEmail, to: conversation)
        try context.save()

        let contactsResolver = CountingContactsResolving(contactMap: [
            "john@work.com": ContactMatch(displayName: "John Smith", email: "john@work.com", imageData: nil, contactIdentifier: "contact-123"),
            "john@personal.com": ContactMatch(displayName: "John Smith", email: "john@personal.com", imageData: nil, contactIdentifier: "contact-123")
        ])
        let loader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let first = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )
        let second = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(first.emails.count, 1)
        XCTAssertEqual(first.totalUniqueParticipants, 1)
        XCTAssertEqual(second.emails, first.emails)
        XCTAssertEqual(second.totalUniqueParticipants, 1)
        XCTAssertEqual(contactsResolver.lookupCount, 2)
    }

    // MARK: - A row with a contact photo (conversation-list-ui#1, step 2)

    /// A row whose participant has a photo in Contacts, seen three times, as scrolling it out
    /// and back in does: its first appearance loads, and the next two are answered by the
    /// rollup cache, the photo included. The photos come from the photo resolver, as in the
    /// app, where every photo carries its bytes. Until 2026-12-02 the cache kept no photo
    /// rollup holding bytes, so such a row missed at every appearance and loaded again,
    /// reading the snapshot each time (a From name makes the pre-snapshot check miss). How
    /// often Contacts is asked for the photo is not asserted: the photo resolver's memory
    /// answers every reload with or without the fix.
    ///
    /// Revert-check: the photo slots `ParticipantRollupCache.cacheablePhotos(from:)` records
    /// (made nil). Every appearance then loads, reading the snapshot each time.
    func testRowAppearances_photoRow_loadsOnceAndReadsTheSnapshotOnce() async throws {
        let conversation = try makePhotoRowConversation()
        let payload = Data(repeating: 0xAB, count: 1_024)
        let photoContacts = CountingContactsResolving(contactMap: [
            "friend@example.com": ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: payload,
                contactIdentifier: "contact-friend"
            )
        ])
        let photoResolver = ProfilePhotoResolver(contactsResolver: photoContacts)
        let factory = SnapshotContextFactory()
        let loader = makePhotoRowLoader(photoResolver: photoResolver, factory: factory)

        var loads = 0
        for appearance in 1...3 {
            let shown = await appearAsARow(conversation, loader: loader, loads: &loads)
            XCTAssertEqual(shown.avatarPhotos.first??.imageData, payload, "appearance \(appearance)")
            XCTAssertEqual(shown.formattedDisplayName, "Header Friend", "appearance \(appearance)")
        }

        XCTAssertEqual(loads, 1, "Only the first appearance loads")
        XCTAssertEqual(factory.contexts.count, 1, "The snapshot is read once")
    }

    /// The rollup cache keeps which address fills each photo slot, never the photo: a photo the
    /// photo resolver no longer holds (a memory warning, a change in Contacts) is a miss, and the
    /// load that follows reads it again and is answered from the cache after it.
    ///
    /// Revert-check: the gone-photo miss in `ParticipantRollupCache.PhotoSlots.refilled` (a
    /// gone slot taken as no photo). The row's lookup then answers the rollup without its photo.
    func testRowLookup_photoGoneFromThePhotoResolver_missesAndTheNextLoadReadsItAgain() async throws {
        let conversation = try makePhotoRowConversation()
        let payload = Data(repeating: 0xCD, count: 512)
        let photoContacts = CountingContactsResolving(contactMap: [
            "friend@example.com": ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: payload,
                contactIdentifier: "contact-friend"
            )
        ])
        let photoResolver = ProfilePhotoResolver(contactsResolver: photoContacts)
        let loader = makePhotoRowLoader(photoResolver: photoResolver, factory: SnapshotContextFactory())

        var loads = 0
        _ = await appearAsARow(conversation, loader: loader, loads: &loads)
        XCTAssertNotNil(rowLookup(conversation, loader: loader), "The photo row is cached")

        await photoResolver.clearCache()
        XCTAssertNil(rowLookup(conversation, loader: loader), "The photo is gone, so the row misses")

        let reloaded = await appearAsARow(conversation, loader: loader, loads: &loads)
        XCTAssertEqual(reloaded.avatarPhotos.first??.imageData, payload)
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(photoContacts.lookupCount, 2, "The photo is read from Contacts again")
        XCTAssertEqual(rowLookup(conversation, loader: loader)?.avatarPhotos.first??.imageData, payload)
    }

    /// A photo row's entry from before the photo resolver closed is never answered from it
    /// again: the entry keeps the generation its photos were read in, and a peek with it answers
    /// nothing, even once the reopened generation holds the same address's photo. The row
    /// misses, and its load reads the photos in the new generation.
    ///
    /// Revert-check: the `withActiveGeneration` guard in
    /// `ProfilePhotoResolver.cachedPhoto(forEmail:capturedIn:)`. The old entry is then answered
    /// with the new generation's photo after the reopen.
    func testRowLookup_photoResolverClosedAndReopened_missesUntilALoadInTheNewGeneration() async throws {
        let conversation = try makePhotoRowConversation()
        let payload = Data(repeating: 0xEF, count: 256)
        let photoContacts = CountingContactsResolving(contactMap: [
            "friend@example.com": ContactMatch(
                displayName: "Address Book Friend",
                email: "friend@example.com",
                imageData: payload,
                contactIdentifier: "contact-friend"
            )
        ])
        let photoResolver = ProfilePhotoResolver(contactsResolver: photoContacts)
        let loader = makePhotoRowLoader(photoResolver: photoResolver, factory: SnapshotContextFactory())

        var loads = 0
        _ = await appearAsARow(conversation, loader: loader, loads: &loads)
        XCTAssertNotNil(rowLookup(conversation, loader: loader))

        await photoResolver.closeAccountWorkAndClear()
        XCTAssertNil(rowLookup(conversation, loader: loader), "Closed, the photo resolver answers nothing")

        await photoResolver.reopenAccountWork()
        // Another row reads the same address's photo in the new generation.
        let readAgain = await photoResolver.resolvePhoto(for: "friend@example.com")
        XCTAssertEqual(readAgain?.imageData, payload)
        XCTAssertNil(rowLookup(conversation, loader: loader), "The entry's generation is over")

        let reloaded = await appearAsARow(conversation, loader: loader, loads: &loads)
        XCTAssertEqual(reloaded.avatarPhotos.first??.imageData, payload)
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(rowLookup(conversation, loader: loader)?.avatarPhotos.first??.imageData, payload)
    }

    /// One participant, friend@example.com, with a photo-less stored name and a From name on
    /// one message, so the loader's pre-snapshot check (which names no From names) misses and
    /// a load reads the snapshot.
    private func makePhotoRowConversation() throws -> Conversation {
        let conversation = ConversationBuilder()
            .withDisplayName("Stored Title")
            .withParticipantHash(calculateParticipantHash(from: ["friend@example.com"]))
            .build(in: context)
        let friend = PersonBuilder()
            .withEmail("friend@example.com")
            .withDisplayName("friend")
            .build(in: context)
        addConversationParticipant(person: friend, to: conversation)
        _ = MessageBuilder()
            .withId("photo-row-message")
            .withSender(email: "friend@example.com", name: "Header Friend")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        try context.save()
        return conversation
    }

    /// The names come from the stored rows and the From header (Contacts answers no name), the
    /// photos from `photoResolver`, as in the app: no `photoLoader`.
    private func makePhotoRowLoader(
        photoResolver: ProfilePhotoResolver,
        factory: SnapshotContextFactory
    ) -> ParticipantLoader {
        ParticipantLoader(
            photoResolver: photoResolver,
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            rollupDependencyTracker: ParticipantRollupDependencyTracker(),
            makeSnapshotContext: { factory.make(on: $0) }
        )
    }

    /// The lookup a row's body makes (`ConversationRowView.cachedParticipantInfo`).
    private func rowLookup(
        _ conversation: Conversation,
        loader: ParticipantLoader
    ) -> ParticipantLoader.ParticipantInfo? {
        let snapshot = ConversationSnapshot(from: conversation)
        return loader.cachedParticipantInfo(
            conversationObjectID: snapshot.objectID,
            participantHash: snapshot.participantHash,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            fallbackDisplayName: snapshot.displayNameHint,
            includePhotos: true,
            participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
        )
    }

    /// What a row does at an appearance: its body asks the cache, and only a miss starts its
    /// load (`ConversationRowView.needsParticipantLoad`, `loadContactInfo`), counted in `loads`.
    private func appearAsARow(
        _ conversation: Conversation,
        loader: ParticipantLoader,
        loads: inout Int
    ) async -> ParticipantLoader.ParticipantInfo {
        if let cached = rowLookup(conversation, loader: loader) {
            return cached
        }
        loads += 1
        let snapshot = ConversationSnapshot(from: conversation)
        return await loader.loadParticipants(
            from: snapshot.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: snapshot.participantHash,
            fallbackDisplayName: snapshot.displayNameHint,
            participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
        )
    }

    // MARK: - A name that changes while the cache holds it (gap-change-propagation-pipeline#4)

    /// A participant renamed while a load is between its read of the names and its store: the
    /// load still answers with what it read, and the cache keeps none of it, so the next load
    /// reads the new name. The tracker is bumped after the load's read, as the persister's
    /// after-save post and `CacheCoordinator` bump it after a save.
    ///
    /// Revert-check: the `fingerprint(for:ifUnchangedSince:)` guard in
    /// `ParticipantRollupCache.cacheParticipantInfo`, replaced by an unconditional
    /// `fingerprint(for: sourceEmails)`. Without it the entry is stored under the
    /// fingerprint taken at the store, after the bump, and the lookup below, which names no
    /// display-name fingerprint, finds the old name as current.
    func testLoadParticipants_renameBetweenTheReadAndTheStore_cachesNothing() async throws {
        let (conversation, alice) = try makeConversationWithAlice(named: "Alice Old")
        let tracker = ParticipantRollupDependencyTracker()
        let contacts = SuspendingContactsResolving()
        let loader = makeRenameLoader(contactsResolver: contacts, tracker: tracker)
        let conversationObjectID = conversation.objectID
        let participantHash = conversation.participantHash
        let context = try XCTUnwrap(self.context)

        let parkedLoad = Task { @MainActor in
            await loader.loadParticipants(
                from: conversationObjectID,
                in: context,
                currentUserEmail: "me@example.com",
                maxParticipants: 4,
                participantHash: participantHash,
                fallbackDisplayName: "Stored Title",
                includePhotos: false
            )
        }
        await contacts.waitUntilFirstLookupStarts()

        alice.displayName = "Alice New"
        try saveViewContext()
        tracker.invalidate(email: "alice@example.com")
        await contacts.releaseFirstLookup()

        let parkedInfo = await parkedLoad.value
        XCTAssertEqual(parkedInfo.displayNames, ["Alice Old"], "The load answers with what it read")
        XCTAssertNil(
            loader.cachedParticipantInfo(
                conversationObjectID: conversationObjectID,
                participantHash: participantHash,
                currentUserEmail: "me@example.com",
                maxParticipants: 4,
                fallbackDisplayName: "Stored Title",
                includePhotos: false
            ),
            "A load whose participant was invalidated after it began stores nothing"
        )

        let nextInfo = await loader.loadParticipants(
            from: conversationObjectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: participantHash,
            fallbackDisplayName: "Stored Title",
            includePhotos: false
        )
        XCTAssertEqual(nextInfo.displayNames, ["Alice New"])
    }

    /// The tracker is bumped before the save and after it, and neither bump is ordered against
    /// the view context's merge, so a load can read the old name after the last bump and store
    /// it as current. Here no bump follows the rename at all. The row's lookup names its
    /// snapshot's display-name fingerprint, which the merge's rebuild of the snapshot changed,
    /// and misses; the fingerprint the load read still matches, so the entry is keyed on the
    /// snapshot's own fingerprint.
    ///
    /// Revert-check: the display-name fingerprint comparison in
    /// `ParticipantRollupCache.cacheTokensMatch` (the row's new snapshot then finds the old name).
    func testRowLookup_renameNoInvalidationFollowed_missesWithTheNewSnapshot() async throws {
        let (conversation, alice) = try makeConversationWithAlice(named: "Alice Old")
        let loader = makeRenameLoader(
            contactsResolver: MockContactsResolving(),
            tracker: ParticipantRollupDependencyTracker()
        )
        _ = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: "Stored Title",
            includePhotos: false
        )
        let snapshotBeforeRename = ConversationSnapshot(from: conversation)

        alice.displayName = "Alice New"
        try saveViewContext()
        let snapshotAfterRename = ConversationSnapshot(from: conversation)
        XCTAssertNotEqual(
            snapshotAfterRename.participantDisplayNameFingerprint,
            snapshotBeforeRename.participantDisplayNameFingerprint
        )

        func rowLookup(_ snapshot: ConversationSnapshot) -> ParticipantLoader.ParticipantInfo? {
            loader.cachedParticipantInfo(
                conversationObjectID: snapshot.objectID,
                participantHash: snapshot.participantHash,
                currentUserEmail: "me@example.com",
                maxParticipants: 4,
                fallbackDisplayName: snapshot.displayNameHint,
                includePhotos: false,
                participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
            )
        }
        XCTAssertEqual(rowLookup(snapshotBeforeRename)?.displayNames, ["Alice Old"])
        XCTAssertNil(rowLookup(snapshotAfterRename))
    }

    /// A load given no display-name fingerprint (the chat's) asks the cache only after it has
    /// read the participants, so the entry from before an untracked rename is not its answer.
    ///
    /// Revert-check: the `if let participantDisplayNameFingerprint` around the lookups that
    /// `loadParticipants(from:in:…)` makes before its read (asked unconditionally, they answer
    /// with the old name).
    func testLoadParticipants_noFingerprint_readsTheNamesBeforeTrustingTheCache() async throws {
        let (conversation, alice) = try makeConversationWithAlice(named: "Alice Old")
        let loader = makeRenameLoader(
            contactsResolver: MockContactsResolving(),
            tracker: ParticipantRollupDependencyTracker()
        )
        func load() async -> ParticipantLoader.ParticipantInfo {
            await loader.loadParticipants(
                from: conversation.objectID,
                in: context,
                currentUserEmail: "me@example.com",
                maxParticipants: 4,
                participantHash: conversation.participantHash,
                fallbackDisplayName: "Stored Title",
                includePhotos: false
            )
        }
        let first = await load()
        XCTAssertEqual(first.displayNames, ["Alice Old"])

        alice.displayName = "Alice New"
        try saveViewContext()

        let second = await load()
        XCTAssertEqual(second.displayNames, ["Alice New"])
    }

    /// The entry a load stores is found by the row's lookup, whose fingerprint comes from
    /// `ConversationSnapshot` and not from the loader's own read: if the two definitions drifted,
    /// every row would miss and reload without a word. A Hide My Email participant is in the
    /// fingerprint and not in the addresses, which is the asymmetry the two must share.
    ///
    /// Revert-check: the loader's snapshot fingerprint (`participantDisplayNameFingerprint` in
    /// `fetchConversationParticipantSnapshot`) set to anything but
    /// `ConversationSnapshot.participantDisplayNameFingerprint(of:)`, `""` for one.
    func testRowLookup_afterALoad_findsTheEntryWithTheSnapshotsFingerprint() async throws {
        let (conversation, _) = try makeConversationWithAlice(named: "Alice")
        let relay = PersonBuilder()
            .withEmail("relay-1a2b@privaterelay.appleid.com")
            .withDisplayName("Hide My Email")
            .build(in: context)
        addConversationParticipant(person: relay, to: conversation)
        try saveViewContext()

        let loader = makeRenameLoader(
            contactsResolver: MockContactsResolving(),
            tracker: ParticipantRollupDependencyTracker()
        )
        _ = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: "Stored Title"
        )

        let snapshot = ConversationSnapshot(from: conversation)
        XCTAssertTrue(snapshot.participantDisplayNameFingerprint.contains("Hide My Email"))
        XCTAssertNotNil(loader.cachedParticipantInfo(
            conversationObjectID: snapshot.objectID,
            participantHash: snapshot.participantHash,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            fallbackDisplayName: snapshot.displayNameHint,
            includePhotos: true,
            participantDisplayNameFingerprint: snapshot.participantDisplayNameFingerprint
        ))
    }

    /// An invalidation comes from another thread and can land at any point of a store. Asked
    /// as two calls, the check and the fingerprint the entry records left a moment between
    /// them, and an invalidation there was not refused: the entry recorded the fingerprint from
    /// after it over names read before it, and was served as current. The tracker here lands
    /// the invalidation at the store's own read of the fingerprint, if it makes one apart from
    /// its check, and otherwise just after the store; either way the entry is not served.
    ///
    /// Revert-check: the fingerprint `fingerprint(for:ifUnchangedSince:)` returns, as the one
    /// `ParticipantRollupCache.cacheParticipantInfo` records. With the check kept and the
    /// fingerprint read again (`rollupDependencyTracker.fingerprint(for: sourceEmails)`), the
    /// invalidation lands between the two and the old name is served.
    func testCacheStore_invalidationBetweenItsCheckAndItsFingerprint_isNotServedAsCurrent() throws {
        let (conversation, _) = try makeConversationWithAlice(named: "Alice Old")
        let tracker = InvalidatingAtStoreTracker()
        let cache = ParticipantRollupCache(
            rollupDependencyTracker: tracker,
            participantRollupCacheTTL: 300,
            maxParticipantRollupCacheEntries: 10
        )
        let oldInfo = ParticipantLoader.ParticipantInfo(
            emails: ["alice@example.com"],
            displayNames: ["Alice Old"],
            photos: [],
            formattedDisplayName: "Alice Old",
            totalUniqueParticipants: 1
        )
        let mark = cache.dependencyMark()

        tracker.invalidateAtNextPlainFingerprint(email: "alice@example.com")
        cache.cacheParticipantInfo(
            conversationObjectID: conversation.objectID,
            participantHash: conversation.participantHash,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            fallbackDisplayName: "Stored Title",
            sourceEmails: ["alice@example.com"],
            participantDisplayNameFingerprint: ConversationSnapshot.participantDisplayNameFingerprint(
                of: conversation
            ),
            baseInfo: oldInfo,
            fullInfo: nil,
            since: mark
        )
        tracker.invalidateNowIfStillPending()

        XCTAssertNil(
            cache.cachedParticipantInfo(
                conversationObjectID: conversation.objectID,
                participantHash: conversation.participantHash,
                currentUserEmail: "me@example.com",
                maxParticipants: 4,
                fallbackDisplayName: "Stored Title",
                read: .current(includePhotos: false)
            ),
            "An entry stored around an invalidation of its participant is not served after it"
        )
    }

    /// The store's one call answers nil for an invalidation since the mark of one of its
    /// addresses, or of everything, and for one of another address answers the fingerprint
    /// `fingerprint(for:)` gives.
    ///
    /// Revert-check: the per-address term of the guard in
    /// `ParticipantRollupDependencyTracker.fingerprint(for:ifUnchangedSince:)` (Alice's own
    /// invalidation then answers a fingerprint).
    func testDependencyTracker_fingerprintIfUnchangedSince_isNilOnlyForItsAddressesOrEverything() {
        let tracker = ParticipantRollupDependencyTracker(notificationCenter: NotificationCenter())
        let emails = ParticipantRollupDependencyEmails(["alice@example.com"])

        let markBeforeBob = tracker.mark()
        tracker.invalidate(email: "bob@example.com")
        XCTAssertEqual(
            tracker.fingerprint(for: emails, ifUnchangedSince: markBeforeBob),
            tracker.fingerprint(for: emails)
        )

        let markBeforeAlice = tracker.mark()
        tracker.invalidate(email: "Alice@Example.com")
        XCTAssertNil(tracker.fingerprint(for: emails, ifUnchangedSince: markBeforeAlice))

        let markBeforeEverything = tracker.mark()
        tracker.invalidateAll()
        XCTAssertNil(tracker.fingerprint(for: emails, ifUnchangedSince: markBeforeEverything))

        let markAfterEverything = tracker.mark()
        XCTAssertEqual(
            tracker.fingerprint(for: emails, ifUnchangedSince: markAfterEverything),
            tracker.fingerprint(for: emails)
        )
    }

    /// The mark comes before the load's first read, the alias read included. A load waits
    /// there for `AliasManager`, whose first load of the aliases invalidates everything, and
    /// what the load reads after an invalidation there stays out of the cache, as after one
    /// during any later read. A mark taken after the alias read (or after the participants'
    /// read, just before the build) let such a load store what it read as current.
    ///
    /// Revert-check: `let dependencyMark = rollupCache.dependencyMark()` in
    /// `ParticipantLoader.loadParticipants(from:in:…)` moved below its `loadCurrentUserAliases`
    /// (the invalidation is then before the mark, and the load's result is stored).
    func testLoadParticipants_invalidationDuringTheAliasRead_cachesNothing() async throws {
        let (conversation, _) = try makeConversationWithAlice(named: "Alice Old")
        let tracker = ParticipantRollupDependencyTracker()
        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(),
            currentUserAliasesProvider: { _, _ in
                // As `AliasManager.cacheAliases` does when the aliases go from none to some.
                tracker.invalidateAll()
                return ["me@example.com"]
            },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: tracker
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: "Stored Title",
            includePhotos: false
        )

        XCTAssertEqual(info.displayNames, ["Alice Old"], "The load answers with what it read")
        XCTAssertNil(
            loader.cachedParticipantInfo(
                conversationObjectID: conversation.objectID,
                participantHash: conversation.participantHash,
                currentUserEmail: "me@example.com",
                maxParticipants: 4,
                fallbackDisplayName: "Stored Title",
                includePhotos: false
            ),
            "A load invalidated during its alias read stores nothing"
        )
    }

    /// A one-to-one conversation titled "Stored Title" with alice@example.com, who has no
    /// contact card and no From header, so the name a row shows is her Person's.
    private func makeConversationWithAlice(named name: String) throws -> (Conversation, Person) {
        let conversation = ConversationBuilder()
            .withDisplayName("Stored Title")
            .withParticipantHash(calculateParticipantHash(from: ["alice@example.com"]))
            .build(in: context)
        let alice = PersonBuilder()
            .withEmail("alice@example.com")
            .withDisplayName(name)
            .build(in: context)
        addConversationParticipant(person: alice, to: conversation)
        try saveViewContext()
        return (conversation, alice)
    }

    private func makeRenameLoader(
        contactsResolver: any ContactsResolving,
        tracker: ParticipantRollupDependencyTracker
    ) -> ParticipantLoader {
        ParticipantLoader(
            contactsResolver: contactsResolver,
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: tracker
        )
    }

    // MARK: - A large group's rollup and sheet (gap-message-shape-extremes#2)

    /// Every group within the walk limit gets the rollup the whole resolve gives it: the same
    /// avatars, names, title and count. Each group has address-only members (every third) and,
    /// from eight members on, two addresses on one contact card, which the whole resolve counts
    /// once. Two of the rollups are also pinned as values.
    ///
    /// HONEST SCOPE: the expected rollup is worked out from this branch's
    /// `resolveParticipants(for:)`, which runs through the same `walkParticipants` as the capped
    /// walk, so the loop pins only that a group within the limit takes the whole resolve. That
    /// the whole resolve is main's loop plus counters nothing reads was read, not tested; the
    /// two values below are main's as worked out by hand.
    ///
    /// Revert-check: the `emails.count > Self.rollupWalkLimit` test in
    /// `ParticipantInfoResolver.buildParticipantInfo` made `emails.count > 0` (the early stop
    /// then counts the card's second address again from eight members on).
    func testRollup_groupsWithinTheWalkLimit_matchTheWholeResolve() async {
        for size in 1...ParticipantInfoResolver.rollupWalkLimit {
            let group = Self.characterizationGroup(size: size)

            let info = await makeGroupResolver(contactMap: group.contacts).buildParticipantInfo(
                emails: group.emails,
                storedDisplayNamesByEmail: group.storedNames,
                headerDisplayNamesByEmail: [:],
                fallbackDisplayName: "Stored Title",
                maxParticipants: 4,
                includePhotos: true
            )
            let expected = await wholeResolveRollup(of: group)

            XCTAssertEqual(info.emails, expected.emails, "size \(size)")
            XCTAssertEqual(info.displayNames, expected.displayNames, "size \(size)")
            XCTAssertEqual(info.avatarDisplayNames, expected.avatarDisplayNames, "size \(size)")
            XCTAssertEqual(info.avatarPhotos.map { $0?.url }, expected.avatarPhotoURLs, "size \(size)")
            XCTAssertEqual(info.formattedDisplayName, expected.formattedDisplayName, "size \(size)")
            XCTAssertEqual(info.totalUniqueParticipants, expected.totalUniqueParticipants, "size \(size)")
        }

        let unnamed = PersonDisplayNameResolver.fallbackConversationName()
        let three = Self.characterizationGroup(size: 3)
        let threeInfo = await makeGroupResolver(contactMap: three.contacts).buildParticipantInfo(
            emails: three.emails,
            storedDisplayNamesByEmail: three.storedNames,
            headerDisplayNamesByEmail: [:],
            fallbackDisplayName: "Stored Title",
            maxParticipants: 4,
            includePhotos: false
        )
        XCTAssertEqual(threeInfo.avatarDisplayNames, ["Person 01", "Person 02", unnamed])
        XCTAssertEqual(threeInfo.displayNames, ["Person 01", "Person 02"])
        XCTAssertEqual(threeInfo.formattedDisplayName, "Person, Person +1")
        XCTAssertEqual(threeInfo.totalUniqueParticipants, 3)

        let eight = Self.characterizationGroup(size: 8)
        let eightInfo = await makeGroupResolver(contactMap: eight.contacts).buildParticipantInfo(
            emails: eight.emails,
            storedDisplayNamesByEmail: eight.storedNames,
            headerDisplayNamesByEmail: [:],
            fallbackDisplayName: "Stored Title",
            maxParticipants: 4,
            includePhotos: false
        )
        XCTAssertEqual(eightInfo.emails, Array(eight.emails.prefix(4)))
        XCTAssertEqual(eightInfo.avatarDisplayNames, ["Person 01", "Person 02", unnamed, "Person 04"])
        XCTAssertEqual(eightInfo.displayNames, ["Person 01", "Person 02", "Person 04", "Person 05"])
        XCTAssertEqual(eightInfo.formattedDisplayName, "Person, Person, Person, Person +3")
        XCTAssertEqual(eightInfo.totalUniqueParticipants, 7, "The 7th and 8th are one card")
    }

    /// A group of 200 named members asks Contacts about the first four only: they are four
    /// people with four real names. Its avatars and names are theirs, and the rest are counted.
    ///
    /// Revert-check: the walk's stop condition (`until:` in
    /// `ParticipantInfoResolver.buildParticipantInfo` answering false: 25 lookups).
    func testRollup_largeNamedGroup_asksOnlyForFourPeopleWithNames_andCountsTheRest() async {
        let emails = (1...200).map { String(format: "member%03d@example.com", $0) }
        let storedNames = Dictionary(uniqueKeysWithValues: emails.enumerated().map { index, email in
            (email, String(format: "Member %03d", index + 1))
        })
        let contacts = CountingContactsResolving()

        let info = await makeGroupResolver(contactsResolver: contacts).buildParticipantInfo(
            emails: emails,
            storedDisplayNamesByEmail: storedNames,
            headerDisplayNamesByEmail: [:],
            fallbackDisplayName: "Stored Title",
            maxParticipants: 4,
            includePhotos: true
        )

        XCTAssertEqual(contacts.lookupCount, 4)
        XCTAssertEqual(info.emails, Array(emails.prefix(4)))
        XCTAssertEqual(info.displayNames, ["Member 001", "Member 002", "Member 003", "Member 004"])
        XCTAssertEqual(info.totalUniqueParticipants, 200)
        XCTAssertTrue(info.formattedDisplayName.hasSuffix(" +196"), info.formattedDisplayName)
    }

    /// A group of 200 whose first members have no name is walked on for names, past its first
    /// four avatars, until it has four.
    ///
    /// Revert-check: the walk's stop condition as `resolved.count >= maxParticipants` (the walk
    /// then stops at the first four people, and the title has no name).
    func testRollup_largeGroup_walksPastNamelessMembersForFourNames() async {
        let emails = (1...200).map { String(format: "member%03d@example.com", $0) }
        var storedNames: [String: String] = [:]
        for index in 4..<8 {
            storedNames[emails[index]] = String(format: "Member %03d", index + 1)
        }
        let contacts = CountingContactsResolving()

        let info = await makeGroupResolver(contactsResolver: contacts).buildParticipantInfo(
            emails: emails,
            storedDisplayNamesByEmail: storedNames,
            headerDisplayNamesByEmail: [:],
            fallbackDisplayName: "Stored Title",
            maxParticipants: 4,
            includePhotos: false
        )

        XCTAssertEqual(contacts.lookupCount, 8)
        XCTAssertEqual(info.emails, Array(emails.prefix(4)))
        XCTAssertEqual(info.displayNames, ["Member 005", "Member 006", "Member 007", "Member 008"])
        XCTAssertEqual(info.totalUniqueParticipants, 200)
    }

    /// A walked address of a contact already resolved counts once: it is taken, so it is not
    /// among the addresses not walked. 30 addresses, the first two on one card, resolve to four
    /// people from five addresses, and the other 25 are counted.
    ///
    /// Revert-check: `walkedCount += 1` in `ParticipantInfoResolver.walkParticipants` moved
    /// below the duplicate-contact guard (the card's second address is then counted again,
    /// among the addresses not walked: "+26").
    func testRollup_largeGroup_aWalkedAddressOfACardAlreadyResolved_countsOnce() async {
        let emails = (1...30).map { String(format: "member%03d@example.com", $0) }
        let storedNames = Dictionary(uniqueKeysWithValues: emails.enumerated().map { index, email in
            (email, String(format: "Name%03d", index + 1))
        })
        var card: [String: ContactMatch] = [:]
        for email in emails.prefix(2) {
            card[email] = ContactMatch(displayName: "Card", email: email, imageData: nil, contactIdentifier: "card-one-two")
        }
        let contacts = CountingContactsResolving(contactMap: card)

        let info = await makeGroupResolver(contactsResolver: contacts).buildParticipantInfo(
            emails: emails,
            storedDisplayNamesByEmail: storedNames,
            headerDisplayNamesByEmail: [:],
            fallbackDisplayName: "Stored Title",
            maxParticipants: 4,
            includePhotos: false
        )

        XCTAssertEqual(contacts.lookupCount, 5)
        XCTAssertEqual(info.emails, [emails[0], emails[2], emails[3], emails[4]])
        XCTAssertEqual(info.totalUniqueParticipants, 29)
        XCTAssertEqual(info.formattedDisplayName, "Card, Name003, Name004, Name005 +25")
    }

    /// A group of 200 with no names at all stops at the walk limit.
    ///
    /// Revert-check: the `prefix(Self.rollupWalkLimit)` in
    /// `ParticipantInfoResolver.buildParticipantInfo` (every member is asked: 200 lookups).
    func testRollup_largeGroupWithoutNames_stopsAtTheWalkLimit() async {
        let emails = (1...200).map { String(format: "member%03d@example.com", $0) }
        let contacts = CountingContactsResolving()

        let info = await makeGroupResolver(contactsResolver: contacts).buildParticipantInfo(
            emails: emails,
            storedDisplayNamesByEmail: [:],
            headerDisplayNamesByEmail: [:],
            fallbackDisplayName: "Stored Title",
            maxParticipants: 4,
            includePhotos: false
        )

        XCTAssertEqual(contacts.lookupCount, ParticipantInfoResolver.rollupWalkLimit)
        XCTAssertEqual(info.emails, Array(emails.prefix(4)))
        XCTAssertEqual(info.displayNames, [])
        XCTAssertEqual(info.totalUniqueParticipants, 200)
    }

    /// The rollup cache keeps an entry's addresses in the tracker's form, worked out once at
    /// the store, and each lookup's fingerprint reads them as they are: so an invalidation of
    /// the normalized address of a participant stored as `Alice.Smith+news@Gmail.com` still
    /// evicts the entry.
    ///
    /// Revert-check: the normalization in `ParticipantRollupDependencyEmails.init` (`values` the
    /// addresses as given: the entry is then keyed on the raw address, which the invalidation
    /// of the normalized one does not reach, and the old entry is served).
    func testRollupCache_entryAddresses_areNormalizedOnceAtTheStore() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Stored Title")
            .withParticipantHash(calculateParticipantHash(from: ["alicesmith@gmail.com"]))
            .build(in: context)
        let alice = PersonBuilder()
            .withEmail("Alice.Smith+news@Gmail.com")
            .withDisplayName("Alice Smith")
            .build(in: context)
        addConversationParticipant(person: alice, to: conversation)
        try saveViewContext()
        let tracker = ParticipantRollupDependencyTracker()
        let loader = makeRenameLoader(contactsResolver: MockContactsResolving(), tracker: tracker)
        func lookup() -> ParticipantLoader.ParticipantInfo? {
            loader.cachedParticipantInfo(
                conversationObjectID: conversation.objectID,
                participantHash: conversation.participantHash,
                currentUserEmail: "me@example.com",
                maxParticipants: 4,
                fallbackDisplayName: "Stored Title",
                includePhotos: false
            )
        }
        _ = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: "Stored Title",
            includePhotos: false
        )
        XCTAssertEqual(lookup()?.displayNames, ["Alice Smith"], "Precondition: the load was cached")

        tracker.invalidate(email: "alicesmith@gmail.com")

        XCTAssertNil(lookup())
    }

    /// The tracker's form of a list of addresses is each normalized once, blanks dropped,
    /// sorted, and its fingerprint is the tracker's fingerprint of the addresses as given.
    ///
    /// Revert-check: `fingerprint(for emails: [String])` keying the addresses as given (its
    /// `lockedFingerprint(of: emails)` in place of the `ParticipantRollupDependencyEmails`).
    func testDependencyTracker_fingerprintOfItsForm_isTheFingerprintOfTheAddressesAsGiven() {
        let tracker = ParticipantRollupDependencyTracker(notificationCenter: NotificationCenter())
        let raw = ["Bob@Example.com", "alice.smith+news@gmail.com", "bob@example.com", " "]
        tracker.invalidate(email: "bob@example.com")

        let dependencyEmails = ParticipantRollupDependencyEmails(raw)

        XCTAssertEqual(dependencyEmails.values, ["alicesmith@gmail.com", "bob@example.com"])
        XCTAssertEqual(tracker.fingerprint(for: dependencyEmails), tracker.fingerprint(for: raw))
    }

    /// The group sheet's resolve hands over its participants a batch at a time, as a list's
    /// senders' does, in display order, and answers everyone.
    ///
    /// Revert-check: the `inBatchesOf:` resolve in
    /// `ParticipantLoader.resolveParticipants(inConversation:…)` replaced by the whole one (no
    /// batch is handed over).
    func testResolveParticipantsInConversation_handsOverBatchesInDisplayOrder() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Five")
            .withParticipantHash("hash-five-participants")
            .build(in: context)
        let emails = (1...5).map { "person\($0)@example.com" }
        for (index, email) in emails.enumerated() {
            let person = PersonBuilder().withEmail(email).withDisplayName("Person \(index + 1)").build(in: context)
            addConversationParticipant(person: person, to: conversation)
        }
        try saveViewContext()
        let loader = makeRenameLoader(
            contactsResolver: MockContactsResolving(),
            tracker: ParticipantRollupDependencyTracker()
        )
        var handedOver: [[String]] = []

        let resolved = await loader.resolveParticipants(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com",
            batchSize: 2,
            onProgress: { soFar in handedOver.append(soFar.map(\.email)) }
        )

        XCTAssertEqual(handedOver, [Array(emails.prefix(2)), Array(emails.prefix(4))])
        XCTAssertEqual(resolved.map(\.email), emails)
    }

    /// One of `characterizationGroup`'s groups: `size` addresses in display order, a stored
    /// name for each but every third, and (from eight on) the 7th and 8th on one contact card.
    private static func characterizationGroup(
        size: Int
    ) -> (emails: [String], storedNames: [String: String], contacts: [String: ContactMatch]) {
        let emails = (1...size).map { String(format: "p%02d@example.com", $0) }
        var storedNames: [String: String] = [:]
        for (index, email) in emails.enumerated() where (index + 1) % 3 != 0 {
            storedNames[email] = String(format: "Person %02d", index + 1)
        }
        var contacts: [String: ContactMatch] = [:]
        if size >= 8 {
            for email in [emails[6], emails[7]] {
                contacts[email] = ContactMatch(
                    displayName: "Dual Card",
                    email: email,
                    imageData: nil,
                    contactIdentifier: "card-seven-eight"
                )
            }
        }
        return (emails, storedNames, contacts)
    }

    /// The rollup as `buildParticipantInfo` made it before the walk was capped: the whole
    /// resolve, its first four for the avatars, its first four real names, its count.
    private func wholeResolveRollup(
        of group: (emails: [String], storedNames: [String: String], contacts: [String: ContactMatch])
    ) async -> (
        emails: [String],
        displayNames: [String],
        avatarDisplayNames: [String],
        avatarPhotoURLs: [String?],
        formattedDisplayName: String,
        totalUniqueParticipants: Int
    ) {
        let resolved = await makeGroupResolver(contactMap: group.contacts).resolveParticipants(
            for: group.emails,
            storedDisplayNamesByEmail: group.storedNames,
            headerDisplayNamesByEmail: [:]
        )
        let top = Array(resolved.prefix(4))
        let realNames = Array(resolved.compactMap { $0.isRealDisplayName ? $0.displayName : nil }.prefix(4))
        return (
            emails: top.map(\.email),
            displayNames: realNames,
            avatarDisplayNames: top.map(\.displayName),
            avatarPhotoURLs: top.map { Self.groupPhotoURL(for: $0.email) },
            formattedDisplayName: PersonDisplayNameResolver.rowDisplayName(
                realNames: realNames,
                totalParticipantCount: resolved.count,
                fallback: "Stored Title",
                participantEmails: group.emails
            ),
            totalUniqueParticipants: resolved.count
        )
    }

    private func makeGroupResolver(contactMap: [String: ContactMatch]) -> ParticipantInfoResolver {
        makeGroupResolver(contactsResolver: CountingContactsResolving(contactMap: contactMap))
    }

    /// A resolver that asks no shared cache: names come from the stored map and Contacts only,
    /// and each address has a photo URL of its own.
    private func makeGroupResolver(contactsResolver: any ContactsResolving) -> ParticipantInfoResolver {
        ParticipantInfoResolver(
            personCache: .shared,
            photoResolver: .shared,
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { emails in
                emails.map { ProfilePhoto(source: .cached, imageData: nil, url: Self.groupPhotoURL(for: $0)) }
            }
        )
    }

    private nonisolated static func groupPhotoURL(for email: String) -> String {
        "https://example.com/\(email).png"
    }

    // MARK: - Helpers

    // MARK: - Where the snapshot is read

    /// A saved conversation's snapshot, the participant walk and the DISTINCT fetch of the
    /// From names over its messages, is read on the private-queue context the loader makes,
    /// off the main thread, and resolves the same contested name the view context did (the
    /// newest From name over an older, fuller one). Until 2026-11-28 the list and the chat
    /// header ran it on the view context (architecture review 2026-11, conversation-list-ui#1).
    // Revert-check: `snapshotReadContext` returning the passed context (the factory's
    // context then reads no message, and the read is on the main thread).
    func testSnapshot_savedConversation_isReadOffTheMainThread_withTheSameNames() async throws {
        let conversation = try makeRebrandedSenderConversation()
        let factory = SnapshotContextFactory()
        let loader = makeLoader(factory: factory)

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.formattedDisplayName, "TBPN")
        let messageReads = factory.contexts.flatMap { $0.reads(of: "Message") }
        XCTAssertFalse(messageReads.isEmpty, "The From names were read on the loader's own context")
        XCTAssertFalse(messageReads.contains(true), "and not on the main thread")
    }

    /// A conversation the passed context holds unsaved changes to is read there, where the
    /// store would give its saved participants without the new one. The routing is
    /// defensive: no caller is known to reach it, since an optimistic send obtains permanent
    /// IDs and saves the view context in one synchronous main-actor stretch.
    // Revert-check: the `hasUnsavedChanges` routing in `snapshotReadContext` (read on the
    // private context, Bob is missing).
    func testSnapshot_conversationWithUnsavedChanges_isReadOnThePassedContext() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Alice")
            .withParticipantHash("hash-unsaved-participant")
            .build(in: context)
        let alice = PersonBuilder().withEmail("alice@example.com").withDisplayName("Alice").build(in: context)
        addConversationParticipant(person: alice, to: conversation)
        try context.save()
        let bob = PersonBuilder().withEmail("bob@example.com").withDisplayName("Bob").build(in: context)
        addConversationParticipant(person: bob, to: conversation)
        XCTAssertFalse(conversation.objectID.isTemporaryID, "Precondition: a permanent ID")
        XCTAssertTrue(conversation.hasChanges, "Precondition: unsaved changes in the passed context")
        let factory = SnapshotContextFactory()

        let info = await makeLoader(factory: factory).loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            participantHash: "hash-unsaved-participant-2",
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(Set(info.emails), ["alice@example.com", "bob@example.com"])
    }

    /// An unsaved conversation has a temporary ID, which no other context can resolve.
    // HONEST SCOPE: two things in `snapshotReadContext` keep this on the passed context,
    // the `isTemporaryID` guard and the `hasUnsavedChanges` routing (an unsaved row always
    // has changes), and this test fails only with both reverted (the private context finds
    // no such row and the snapshot is empty). The guard spares the hop to the passed
    // context's queue; the routing is pinned alone by the test above.
    func testSnapshot_unsavedConversation_isReadOnThePassedContext() async throws {
        let conversation = ConversationBuilder()
            .withDisplayName("Alice")
            .withParticipantHash("hash-temporary")
            .build(in: context)
        let alice = PersonBuilder().withEmail("alice@example.com").withDisplayName("Alice").build(in: context)
        addConversationParticipant(person: alice, to: conversation)
        context.processPendingChanges()
        XCTAssertTrue(conversation.objectID.isTemporaryID, "Precondition: a temporary ID")
        let factory = SnapshotContextFactory()

        let info = await makeLoader(factory: factory).loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            participantHash: "hash-temporary",
            fallbackDisplayName: conversation.displayName,
            includePhotos: false
        )

        XCTAssertEqual(info.emails, ["alice@example.com"])
    }

    /// A row and a chat header asking for the same conversation at once share one read.
    /// The factory's reads are held open a moment, so the second ask lands while the first
    /// read is under way.
    // Revert-check: the `snapshotsInFlight` lookup in `fetchConversationParticipantSnapshot`
    // (each ask makes a context of its own: 2).
    func testSnapshot_concurrentLoadsOfOneConversation_shareOneRead() async throws {
        let conversation = try makeRebrandedSenderConversation()
        let factory = SnapshotContextFactory(readDelay: 0.2)
        let loader = makeLoader(factory: factory)
        let objectID = conversation.objectID
        let participantHash = conversation.participantHash
        let fallback = conversation.displayName

        async let first = loader.loadParticipants(
            from: objectID, in: context, currentUserEmail: "me@example.com",
            participantHash: participantHash, fallbackDisplayName: fallback, includePhotos: false
        )
        async let second = loader.loadParticipants(
            from: objectID, in: context, currentUserEmail: "me@example.com",
            participantHash: participantHash, fallbackDisplayName: fallback, includePhotos: false
        )
        let names = await [first.formattedDisplayName, second.formattedDisplayName]

        XCTAssertEqual(names, ["TBPN", "TBPN"])
        XCTAssertEqual(factory.contexts.count, 1)
    }

    /// A list's senders, every message's From address and name, are read off the main thread
    /// as the snapshot is.
    // Revert-check: `resolveSenders` reading on the passed context (the factory's context
    // reads no message).
    func testResolveSenders_isReadOffTheMainThread() async throws {
        let conversation = try makeListConversation(senderCount: 3)
        let factory = SnapshotContextFactory()

        let senders = await makeLoader(factory: factory).resolveSenders(
            inConversation: conversation.objectID,
            context: context,
            currentUserEmail: "me@example.com"
        )

        XCTAssertEqual(senders.count, 3)
        let messageReads = factory.contexts.flatMap { $0.reads(of: "Message") }
        XCTAssertFalse(messageReads.isEmpty)
        XCTAssertFalse(messageReads.contains(true))
    }

    /// A read that began before a change is not handed to a load that asked after it. The
    /// first load's read has fetched the old From name and is held; a newer message with
    /// another From name is saved and its sender invalidated, as the persister and
    /// `CacheCoordinator` do; a second, identical load then reads for itself, answering with
    /// the new name while the first read is still held, and the cache keeps no old name.
    // Revert-check: the `inFlight.mark == mark` term in `fetchConversationParticipantSnapshot`
    // (the second load joins the held read and, once it is let go, answers "Zed Corp", which
    // it then stores under its own mark, after the invalidation).
    func testSnapshot_loadAskingAfterAnInvalidation_doesNotJoinAReadFromBeforeIt() async throws {
        let sender = "news@quantum.example"
        let conversation = ConversationBuilder()
            .withDisplayName("Zed Corp")
            .withParticipantHash(calculateParticipantHash(from: [sender]))
            .build(in: context)
        let person = PersonBuilder().withEmail(sender).withDisplayName("Zed Corp").build(in: context)
        addConversationParticipant(person: person, to: conversation)
        _ = MessageBuilder()
            .withId("snapshot-join-older")
            .withSender(email: sender, name: "Zed Corp")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        let gate = SnapshotReadGate()
        let factory = SnapshotContextFactory(gateOnFirstContext: gate)
        let tracker = ParticipantRollupDependencyTracker()
        let loader = makeLoader(factory: factory, tracker: tracker)
        let objectID = conversation.objectID
        let participantHash = conversation.participantHash
        let context = try XCTUnwrap(self.context)

        let first = Task { @MainActor in
            await loader.loadParticipants(
                from: objectID, in: context, currentUserEmail: "me@example.com",
                participantHash: participantHash, fallbackDisplayName: "Zed Corp", includePhotos: false
            )
        }
        let firstReadFetched = await waitUntilOrDeadline { gate.hasHeldARead }
        XCTAssertTrue(firstReadFetched, "Precondition: the first read fetched and is held")

        _ = MessageBuilder()
            .withId("snapshot-join-newer")
            .withSender(email: sender, name: "Quantum Weekly")
            .withDate(Date(timeIntervalSince1970: 200))
            .inConversation(conversation)
            .build(in: context)
        try context.save()
        tracker.invalidate(email: sender)

        let secondFinished = Counter()
        let second = Task { @MainActor () -> ParticipantLoader.ParticipantInfo in
            let info = await loader.loadParticipants(
                from: objectID, in: context, currentUserEmail: "me@example.com",
                participantHash: participantHash, fallbackDisplayName: "Zed Corp", includePhotos: false
            )
            secondFinished.increment()
            return info
        }
        let finishedWhileHeld = await waitUntilOrDeadline { secondFinished.count == 1 }
        gate.open()
        let secondInfo = await second.value
        _ = await first.value

        XCTAssertTrue(finishedWhileHeld, "The second load waited for the read from before the change")
        XCTAssertEqual(secondInfo.formattedDisplayName, "Quantum Weekly")
        // The first load, ending last with the old From name, evicts the second's entry on
        // the token's mismatch and has its own store refused, so the cache holds nothing.
        XCTAssertNil(
            loader.cachedParticipantInfo(
                conversationObjectID: objectID,
                participantHash: participantHash,
                currentUserEmail: "me@example.com",
                fallbackDisplayName: "Zed Corp",
                includePhotos: false
            ),
            "The cache keeps no name from before the change, and here nothing"
        )
    }

    /// A load that knows another set of the user's aliases does not take a read made with the
    /// old set, which leaves out other addresses: the first load's read is held, and the second,
    /// whose alias read now answers one more address, reads for itself meanwhile.
    // Revert-check: `currentUserAliases` in `SnapshotKey` (the second load joins the held read
    // and waits for it).
    func testSnapshot_loadWithOtherAliases_doesNotJoinAReadMadeWithTheOldOnes() async throws {
        let conversation = try makeRebrandedSenderConversation()
        let gate = SnapshotReadGate()
        let factory = SnapshotContextFactory(gateOnFirstContext: gate)
        let aliasReads = Counter()
        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in
                aliasReads.increment()
                return aliasReads.count == 1
                    ? ["me@example.com"]
                    : ["me@example.com", "me.alias@example.com"]
            },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker(),
            makeSnapshotContext: { factory.make(on: $0) }
        )
        let objectID = conversation.objectID
        let participantHash = conversation.participantHash
        let fallback = conversation.displayName
        let context = try XCTUnwrap(self.context)

        let first = Task { @MainActor in
            await loader.loadParticipants(
                from: objectID, in: context, currentUserEmail: "me@example.com",
                participantHash: participantHash, fallbackDisplayName: fallback, includePhotos: false
            )
        }
        let firstReadFetched = await waitUntilOrDeadline { gate.hasHeldARead }
        XCTAssertTrue(firstReadFetched, "Precondition: the first read fetched and is held")

        let secondFinished = Counter()
        let second = Task { @MainActor () -> ParticipantLoader.ParticipantInfo in
            let info = await loader.loadParticipants(
                from: objectID, in: context, currentUserEmail: "me@example.com",
                participantHash: participantHash, fallbackDisplayName: fallback, includePhotos: false
            )
            secondFinished.increment()
            return info
        }
        let finishedWhileHeld = await waitUntilOrDeadline { secondFinished.count == 1 }
        gate.open()
        _ = await second.value
        _ = await first.value

        XCTAssertTrue(finishedWhileHeld, "The second load waited for a read made with the old aliases")
        XCTAssertEqual(factory.contexts.count, 2)
    }

    /// The default factory, which production uses (`Dependencies` builds the loader with it): a
    /// private-queue context of its own on the passed context's coordinator, with the app's
    /// merge policy. The routing tests here inject factories of their own, so none of them
    /// would see this one answer nil and put every read back on the main thread.
    // Revert-check: `makePrivateSnapshotContext(on:)` making a main-queue context.
    func testDefaultSnapshotContextFactory_makesAPrivateQueueContextOnTheSameCoordinator() throws {
        let coordinator = try XCTUnwrap(context.persistentStoreCoordinator)
        let made = ParticipantLoader.makePrivateSnapshotContext(on: coordinator)
        let setup = Self.snapshotContextSetup(of: made)

        XCTAssertFalse(made === context)
        XCTAssertEqual(setup.concurrencyType, .privateQueueConcurrencyType)
        XCTAssertEqual(setup.coordinator, ObjectIdentifier(coordinator))
        XCTAssertFalse(setup.hasParent)
        XCTAssertEqual(setup.mergeType, .mergeByPropertyObjectTrumpMergePolicyType)
    }

    private struct SnapshotContextSetup {
        let concurrencyType: NSManagedObjectContextConcurrencyType
        let coordinator: ObjectIdentifier?
        let hasParent: Bool
        let mergeType: NSMergePolicyType?
    }

    /// Read on the context's own queue: a private-queue context's properties read from the
    /// main thread trap under `-com.apple.CoreData.ConcurrencyDebug 1`.
    private nonisolated static func snapshotContextSetup(
        of context: NSManagedObjectContext
    ) -> SnapshotContextSetup {
        context.performAndWait {
            SnapshotContextSetup(
                concurrencyType: context.concurrencyType,
                coordinator: context.persistentStoreCoordinator.map(ObjectIdentifier.init),
                hasParent: context.parent != nil,
                mergeType: (context.mergePolicy as? NSMergePolicy)?.mergeType
            )
        }
    }

    /// A loader built as `Dependencies` builds it, with the default factory, reads a saved
    /// conversation's snapshot from the store and not on the passed context: an unsaved edit of
    /// a Person's name, which leaves the conversation unchanged, is not in the answer, as a
    /// sync's edit is not until its save.
    // HONEST SCOPE: where the read ran is seen by what it answered, not by its thread; the
    // default factory's queue is pinned by the test above.
    // Revert-check: the default `makeSnapshotContext:` argument of `ParticipantLoader.init` set
    // to `{ _ in nil }` (the read is then on the passed context and answers "Alice Unsaved").
    func testLoader_withTheDefaultFactory_readsASavedConversationFromTheStore() async throws {
        let (conversation, alice) = try makeConversationWithAlice(named: "Alice Saved")
        alice.displayName = "Alice Unsaved"
        XCTAssertFalse(conversation.hasChanges, "Precondition: a Person's edit leaves the conversation unchanged")
        let loader = ParticipantLoader(
            contactsResolver: MockContactsResolving(),
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )

        let info = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: "me@example.com",
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: "Stored Title",
            includePhotos: false
        )

        XCTAssertEqual(info.displayNames, ["Alice Saved"])
    }

    /// A child context passed in is read on itself. Its coordinator is the root's, so a context
    /// of its own would read the store, and miss what the child's parent holds unsaved, which
    /// the child sees.
    // Revert-check: the `!passed.isChild` term in `snapshotReadContext` (Bob, unsaved in the
    // parent, is missing).
    func testSnapshot_childContext_isReadOnTheChild() async throws {
        let (conversation, _) = try makeConversationWithAlice(named: "Alice")
        let bob = PersonBuilder().withEmail("bob@example.com").withDisplayName("Bob").build(in: context)
        addConversationParticipant(person: bob, to: conversation)
        let child = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        child.parent = context
        let factory = SnapshotContextFactory()

        let info = await makeLoader(factory: factory).loadParticipants(
            from: conversation.objectID,
            in: child,
            currentUserEmail: "me@example.com",
            participantHash: "hash-child-context",
            fallbackDisplayName: "Stored Title",
            includePhotos: false
        )

        XCTAssertEqual(Set(info.emails), ["alice@example.com", "bob@example.com"])
        XCTAssertTrue(factory.contexts.isEmpty, "No context of the loader's own was made")
    }

    /// Polls `condition` until it holds or `timeout` passes, and says which. For a wait whose
    /// timing out is itself what a test asserts on, so it records no failure of its own.
    private func waitUntilOrDeadline(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return true
    }

    /// The rebranded sender of `testLoadParticipants_latestFromHeaderNameWinsOverOlderMultiWordName`:
    /// an older, fuller From name and a newer short one, saved.
    private func makeRebrandedSenderConversation() throws -> Conversation {
        let conversation = ConversationBuilder()
            .withDisplayName("Technology Brothers")
            .withParticipantHash(calculateParticipantHash(from: ["tbpn@mail.beehiiv.com"]))
            .build(in: context)
        let participant = PersonBuilder()
            .withEmail("tbpn@mail.beehiiv.com")
            .withDisplayName("Technology Brothers")
            .build(in: context)
        addConversationParticipant(person: participant, to: conversation)
        _ = MessageBuilder()
            .withId("snapshot-rebrand-older")
            .withSender(email: "tbpn@mail.beehiiv.com", name: "Technology Brothers")
            .withDate(Date(timeIntervalSince1970: 100))
            .inConversation(conversation)
            .build(in: context)
        _ = MessageBuilder()
            .withId("snapshot-rebrand-newer")
            .withSender(email: "tbpn@mail.beehiiv.com", name: "TBPN")
            .withDate(Date(timeIntervalSince1970: 200))
            .inConversation(conversation)
            .build(in: context)
        try context.save()
        return conversation
    }

    private func makeLoader(
        factory: SnapshotContextFactory,
        tracker: ParticipantRollupDependencyTracker = ParticipantRollupDependencyTracker(),
        ttl: TimeInterval = 300
    ) -> ParticipantLoader {
        ParticipantLoader(
            contactsResolver: MockContactsResolving(contactMap: [:]),
            currentUserAliasesProvider: { _, _ in ["me@example.com"] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] },
            rollupDependencyTracker: tracker,
            participantRollupCacheTTL: ttl,
            makeSnapshotContext: { factory.make(on: $0) }
        )
    }

    private func addConversationParticipant(person: Person, to conversation: Conversation) {
        let participant = context.insertTestObject(ConversationParticipant.self)
        participant.id = UUID()
        participant.participantRole = .normal
        participant.person = person
        participant.conversation = conversation
    }
}

// MARK: - Snapshot contexts

/// Makes the loader's snapshot contexts as production does (a private-queue context on the
/// passed context's coordinator), keeping each so a test can ask what was read on it.
@MainActor
private final class SnapshotContextFactory {
    private(set) var contexts: [ReadRecordingContext] = []
    private let readDelay: TimeInterval
    /// Holds the first context the factory makes after its first fetch of messages.
    private let gateOnFirstContext: SnapshotReadGate?

    init(readDelay: TimeInterval = 0, gateOnFirstContext: SnapshotReadGate? = nil) {
        self.readDelay = readDelay
        self.gateOnFirstContext = gateOnFirstContext
    }

    func make(on coordinator: NSPersistentStoreCoordinator) -> NSManagedObjectContext? {
        let made = ReadRecordingContext(
            readDelay: readDelay,
            gate: contexts.isEmpty ? gateOnFirstContext : nil
        )
        made.persistentStoreCoordinator = coordinator
        made.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        contexts.append(made)
        return made
    }
}

/// A private-queue context that records, for each fetch it executes, the entity and
/// whether it ran on the main thread, and can hold each fetch open for `readDelay`, or its
/// queue after its first fetch of messages until `gate` is opened.
///
/// `@unchecked Sendable`: `recorded` and `gate` are guarded by `lock`; Core Data's own state
/// stays on the context's private queue.
private final class ReadRecordingContext: NSManagedObjectContext, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(entity: String, onMainThread: Bool)] = []
    private let readDelay: TimeInterval
    private var gate: SnapshotReadGate?

    init(readDelay: TimeInterval, gate: SnapshotReadGate? = nil) {
        self.readDelay = readDelay
        self.gate = gate
        super.init(concurrencyType: .privateQueueConcurrencyType)
    }

    required init?(coder: NSCoder) {
        fatalError("not supported in tests")
    }

    /// Whether each fetch of `entity` ran on the main thread, in order.
    func reads(of entity: String) -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.filter { $0.entity == entity }.map(\.onMainThread)
    }

    override func __execute(_ request: NSFetchRequest<NSFetchRequestResult>) throws -> [Any] {
        lock.lock()
        recorded.append((request.entityName ?? "", Thread.isMainThread))
        lock.unlock()
        if readDelay > 0 {
            Thread.sleep(forTimeInterval: readDelay)
        }
        let result = try super.__execute(request)
        if request.entityName == "Message" {
            let heldBy = lock.withLock { () -> SnapshotReadGate? in
                defer { gate = nil }
                return gate
            }
            heldBy?.hold()
        }
        return result
    }
}

/// Holds a snapshot context's queue, once it has fetched, until the test opens it: the read
/// has what the store held then and has not returned it.
///
/// `@unchecked Sendable`: `held` is guarded by `lock`, and the semaphore is thread-safe.
private final class SnapshotReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private let opened = DispatchSemaphore(value: 0)
    private var held = false

    /// Whether a read is held, or was.
    var hasHeldARead: Bool {
        lock.withLock { held }
    }

    /// Called on the context's queue: blocks it until `open()`.
    func hold() {
        lock.withLock { held = true }
        opened.wait()
    }

    func open() {
        opened.signal()
    }
}

// MARK: - Mock ContactsResolving

private final class MockContactsResolving: ContactsResolving, @unchecked Sendable {
    private let contactMap: [String: ContactMatch]

    init(contactMap: [String: ContactMatch] = [:]) {
        self.contactMap = contactMap
    }

    func ensureAuthorization() async throws {}

    func lookup(email: String) async -> ContactMatch? {
        let normalized = EmailNormalizer.normalize(email)
        return contactMap[normalized] ?? contactMap[email]
    }

    func prewarm(emails: [String]) async {}
}

private final class CountingContactsResolving: ContactsResolving, @unchecked Sendable {
    private var contactMap: [String: ContactMatch]
    private let lock = NSLock()
    private var _lookupCount = 0

    init(contactMap: [String: ContactMatch] = [:]) {
        self.contactMap = contactMap
    }

    var lookupCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _lookupCount
    }

    func ensureAuthorization() async throws {}

    func lookup(email: String) async -> ContactMatch? {
        let normalized = EmailNormalizer.normalize(email)
        return recordLookup(normalized: normalized, email: email)
    }

    private func recordLookup(normalized: String, email: String) -> ContactMatch? {
        lock.lock()
        defer { lock.unlock() }
        _lookupCount += 1
        return contactMap[normalized] ?? contactMap[email]
    }

    func prewarm(emails: [String]) async {}

    func setContact(_ match: ContactMatch?, for email: String) {
        let normalized = EmailNormalizer.normalize(email)

        lock.lock()
        if let match {
            contactMap[normalized] = match
        } else {
            contactMap.removeValue(forKey: normalized)
            contactMap.removeValue(forKey: email)
        }
        lock.unlock()
    }
}

/// A real tracker, with one invalidation the test arranges to land at the next plain
/// `fingerprint(for:)` (a store's own read of the fingerprint, if it makes one apart from its
/// check), or at `invalidateNowIfStillPending()` if nothing read one first. The checked
/// `fingerprint(for:ifUnchangedSince:)` is the real tracker's one critical section, inside
/// which no invalidation can land.
private final class InvalidatingAtStoreTracker: ParticipantRollupDependencyTracking, @unchecked Sendable {
    private let base = ParticipantRollupDependencyTracker(notificationCenter: NotificationCenter())
    private let lock = NSLock()
    private var pendingEmail: String?

    func invalidateAtNextPlainFingerprint(email: String) {
        lock.withLock { pendingEmail = email }
    }

    func invalidateNowIfStillPending() {
        landPendingInvalidation()
    }

    func fingerprint(for emails: [String]) -> ParticipantRollupDependencyFingerprint {
        landPendingInvalidation()
        return base.fingerprint(for: emails)
    }

    /// A lookup's read, after the store: it lands nothing.
    func fingerprint(for emails: ParticipantRollupDependencyEmails) -> ParticipantRollupDependencyFingerprint {
        base.fingerprint(for: emails)
    }

    func mark() -> ParticipantRollupDependencyMark {
        base.mark()
    }

    func fingerprint(
        for emails: ParticipantRollupDependencyEmails,
        ifUnchangedSince mark: ParticipantRollupDependencyMark
    ) -> ParticipantRollupDependencyFingerprint? {
        base.fingerprint(for: emails, ifUnchangedSince: mark)
    }

    func invalidate(email: String) {
        base.invalidate(email: email)
    }

    func invalidateAll() {
        base.invalidateAll()
    }

    private func landPendingInvalidation() {
        let email = lock.withLock { () -> String? in
            defer { pendingEmail = nil }
            return pendingEmail
        }
        if let email {
            base.invalidate(email: email)
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _count
    }

    func increment() {
        lock.lock()
        _count += 1
        lock.unlock()
    }
}
