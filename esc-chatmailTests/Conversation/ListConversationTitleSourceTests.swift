import XCTest
import CoreData
@testable import esc_chatmail

/// A list conversation's title records where it came from
/// (`ConversationDisplayNameSource`, model 12), so the single-sender upgrade
/// can be undone when a second person posts: the rollup rule
/// (`ConversationRollupUpdater.updateDisplayNameOnly`), the factory's stamp
/// at creation, and the per-launch classification of rows stored before
/// model 12 (`classifyListConversationTitleSources`).
///
/// The bug: a Google Group (`List-Id: <offers.anodize.com>`, no phrase) was
/// upgraded to its first poster's name, "Paul Baumgart", and kept it after
/// two more people posted, because the upgraded name no longer read as
/// identifier-derived.
///
/// Fixtures and assertions go through a main-queue context
/// (`makeMainQueueViewContext()`), as in `ConversationRollupUpdaterTests`.
@MainActor
final class ListConversationTitleSourceTests: XCTestCase {
    private static let myEmail = "me@example.com"
    private static let groupListId = "offers.anodize.com"

    private var testStack: TestCoreDataStack!
    private var context: NSManagedObjectContext!
    private var updater: ConversationRollupUpdater!

    override func setUp() {
        super.setUp()
        testStack = TestCoreDataStack()
        context = testStack.makeMainQueueViewContext()
        updater = ConversationRollupUpdater()
    }

    override func tearDown() {
        updater = nil
        context = nil
        testStack = nil
        super.tearDown()
    }

    // MARK: - Rollup rule

    // Revert-check: `conversation.listTitleSource = .singleSender` in the
    // identifier-derived upgrade branch of `updateDisplayNameOnly`: without it
    // the title still becomes the sender's name but the source stays
    // `.listId`, and nothing could ever undo the upgrade.
    func testUpdateDisplayNameOnly_listIdTitleWithOneSender_takesSenderNameAndRecordsSingleSender() throws {
        let conversation = makeGroupConversation(source: .listId)
        addPost(id: "group-post-paul", from: "paul@baumgart.example", name: "Paul Baumgart", at: 100, to: conversation)
        try context.save()

        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)

        XCTAssertEqual(conversation.displayName, "Paul Baumgart")
        XCTAssertEqual(conversation.listTitleSource, .singleSender)
    }

    // Revert-check: the `listTitleSource == .singleSender` branch at the top
    // of `updateDisplayNameOnly`'s list block: without it the early return for
    // a non-identifier-derived title keeps "Paul Baumgart" after Francisco and
    // the group's own address post (the reported bug).
    func testUpdateDisplayNameOnly_singleSenderTitle_secondSenderArrives_revertsToListId() throws {
        let conversation = makeGroupConversation(source: .listId)
        addPost(id: "group-post-paul", from: "paul@baumgart.example", name: "Paul Baumgart", at: 100, to: conversation)
        try context.save()
        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)
        XCTAssertEqual(conversation.displayName, "Paul Baumgart", "precondition: the upgrade ran")

        addPost(id: "group-post-francisco", from: "francisco@tolmasky.example", name: "Francisco Tolmasky", at: 200, to: conversation)
        addPost(id: "group-post-hr", from: "offers@anodize.com", name: "'Pax Andromeda - HR' via Job Offers", at: 300, to: conversation)
        try context.save()
        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)

        XCTAssertEqual(conversation.displayName, Self.groupListId)
        XCTAssertEqual(conversation.listTitleSource, .listId)

        // And it stays put: the List-Id is identifier-derived again, and two
        // senders do not upgrade it.
        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)
        XCTAssertEqual(conversation.displayName, Self.groupListId)
        XCTAssertEqual(conversation.listTitleSource, .listId)
    }

    // Revert-check: `.subtracting(allSelfAddresses)` in the single-sender
    // branch: counting the user's own reply as a second sender sends the
    // newsletter back to its List-Id.
    func testUpdateDisplayNameOnly_singleSenderTitle_ownReplyIsNotASecondSender() throws {
        let conversation = ConversationBuilder()
            .asList()
            .withListId("tbpn.mail.beehiiv.com")
            .withDisplayName("TBPN")
            .withDisplayNameSource(.singleSender)
            .build(in: context)
        addPost(id: "newsletter-issue", from: "tbpn@mail.beehiiv.com", name: "TBPN", at: 100, to: conversation)
        MessageBuilder()
            .withId("newsletter-own-reply")
            .withSender(email: Self.myEmail)
            .withDate(Date(timeIntervalSince1970: 200))
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
        try context.save()

        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)

        XCTAssertEqual(conversation.displayName, "TBPN")
        XCTAssertEqual(conversation.listTitleSource, .singleSender)
    }

    // Revert-check: the `singleSenderDisplayName` refresh in the single-sender
    // branch: returning there without it keeps the old brand name.
    func testUpdateDisplayNameOnly_singleSenderTitle_senderRename_flowsThrough() throws {
        let conversation = ConversationBuilder()
            .asList()
            .withListId("tbpn.mail.beehiiv.com")
            .withDisplayName("Technology Brothers")
            .withDisplayNameSource(.singleSender)
            .build(in: context)
        addPost(id: "rebrand-older", from: "tbpn@mail.beehiiv.com", name: "Technology Brothers", at: 100, to: conversation)
        addPost(id: "rebrand-newer", from: "tbpn@mail.beehiiv.com", name: "TBPN", at: 200, to: conversation)
        try context.save()

        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)

        XCTAssertEqual(conversation.displayName, "TBPN")
        XCTAssertEqual(conversation.listTitleSource, .singleSender)
    }

    // Revert-check: the `sharedSenderDisplayName` check at the top of the
    // single-sender branch of `updateDisplayNameOnly`: counting addresses
    // alone sends a newsletter that posts from a second address under its
    // brand back to its raw List-Id.
    func testUpdateDisplayNameOnly_singleSenderTitle_secondAddressSameName_keepsBrand() throws {
        let conversation = ConversationBuilder()
            .asList()
            .withListId("morningbrew.example")
            .withDisplayName("Morning Brew")
            .withDisplayNameSource(.singleSender)
            .build(in: context)
        addPost(id: "brew-crew", from: "crew@morningbrew.example", name: "Morning Brew", at: 100, to: conversation)
        addPost(id: "brew-news", from: "news@morningbrew.example", name: "Morning Brew", at: 200, to: conversation)
        try context.save()

        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)

        XCTAssertEqual(conversation.displayName, "Morning Brew")
        XCTAssertEqual(conversation.listTitleSource, .singleSender)

        // A sender under another name is a discussion: back to the List-Id.
        addPost(id: "brew-reader", from: "reader@example.com", name: "Dana Reader", at: 300, to: conversation)
        try context.save()
        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)

        XCTAssertEqual(conversation.displayName, "morningbrew.example")
        XCTAssertEqual(conversation.listTitleSource, .listId)
    }

    // A club's Mailchimp list posts as the club and as one of its desks, and
    // the chat's title was the list's account token (reported 2026-12-23;
    // names changed). The token names nobody, so the sender who posts most
    // does, and a second sender does not bring the token back.
    //
    // Revert-check: `mostFrequentSenderDisplayName` answering nil fails all
    // three titles.
    func testUpdateDisplayNameOnly_machineTokenListId_twoSenders_takesTheMostFrequentName() throws {
        let stored = makeMachineTokenConversation()
        addPost(id: "club-1", from: "news@club.example", name: "Harbor Club", at: 100, to: stored)
        addPost(id: "desk-1", from: "desk@club.example", name: "Events Desk", at: 200, to: stored)
        addPost(id: "club-2", from: "news@club.example", name: "Harbor Club", at: 300, to: stored)
        addPost(id: "desk-2", from: "desk@club.example", name: "Events Desk", at: 400, to: stored)
        addPost(id: "club-3", from: "news@club.example", name: "Harbor Club", at: 500, to: stored)
        try context.save()

        updater.updateDisplayNameOnly(for: stored, myEmail: Self.myEmail)
        XCTAssertEqual(stored.displayName, "Harbor Club", "a stored token title is repaired")
        XCTAssertEqual(stored.listTitleSource, .singleSender)

        // One post each: the name the chat has stays.
        let new = makeMachineTokenConversation()
        addPost(id: "new-desk", from: "desk@club.example", name: "Events Desk", at: 100, to: new)
        try context.save()
        updater.updateDisplayNameOnly(for: new, myEmail: Self.myEmail)
        addPost(id: "new-club-1", from: "news@club.example", name: "Harbor Club", at: 200, to: new)
        try context.save()
        updater.updateDisplayNameOnly(for: new, myEmail: Self.myEmail)
        XCTAssertEqual(new.displayName, "Events Desk")

        addPost(id: "new-club-2", from: "news@club.example", name: "Harbor Club", at: 300, to: new)
        try context.save()
        updater.updateDisplayNameOnly(for: new, myEmail: Self.myEmail)
        XCTAssertEqual(new.displayName, "Harbor Club")
        XCTAssertEqual(new.listTitleSource, .singleSender)
    }

    // The user's own posts do not name the chat.
    //
    // Revert-check: `.subtracting(normalizedSelfAddresses)` in
    // `mostFrequentSenderDisplayName`.
    func testUpdateDisplayNameOnly_machineTokenListId_ownPostsAreNotCounted() throws {
        let conversation = makeMachineTokenConversation()
        addPost(id: "club", from: "news@club.example", name: "Harbor Club", at: 100, to: conversation)
        addPost(id: "desk", from: "desk@club.example", name: "Events Desk", at: 200, to: conversation)
        addPost(id: "club-again", from: "news@club.example", name: "Harbor Club", at: 300, to: conversation)
        for index in 0..<4 {
            addPost(id: "mine-\(index)", from: Self.myEmail, name: "Me Myself", at: 400 + Double(index), to: conversation)
        }
        try context.save()

        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)

        XCTAssertEqual(conversation.displayName, "Harbor Club")
    }

    // HONEST SCOPE: this pins behavior the change keeps (the early return for
    // a human title), so no hunk of this change makes it fail; routing a
    // `.listPhrase` title into the single-sender branch would.
    func testUpdateDisplayNameOnly_listPhraseTitle_isNeverReplacedBySenderNames() throws {
        let conversation = ConversationBuilder()
            .asList()
            .withListId("friends-of-bob.example.com")
            .withDisplayName("Friends of Bob")
            .withDisplayNameSource(.listPhrase)
            .build(in: context)
        addPost(id: "phrase-post-bob", from: "bob@example.com", name: "Bob", at: 100, to: conversation)
        try context.save()

        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)
        XCTAssertEqual(conversation.displayName, "Friends of Bob", "one sender does not replace a phrase")
        XCTAssertEqual(conversation.listTitleSource, .listPhrase)

        addPost(id: "phrase-post-carol", from: "carol@example.com", name: "Carol", at: 200, to: conversation)
        try context.save()
        updater.updateDisplayNameOnly(for: conversation, myEmail: Self.myEmail)
        XCTAssertEqual(conversation.displayName, "Friends of Bob", "nor do two")
        XCTAssertEqual(conversation.listTitleSource, .listPhrase)
    }

    // MARK: - Creation

    // Revert-check: the `listTitleSource` stamps in `ConversationFactory.create`.
    func testConversationFactory_phraseOrBareListId_recordsMatchingSource() throws {
        let phrased = makeConversationIdentity(
            from: [
                MessageHeader(name: "From", value: "Bob <bob@example.com>"),
                MessageHeader(name: "To", value: Self.myEmail),
                MessageHeader(name: "List-Id", value: "Friends of Bob <friends-of-bob.example.com>")
            ],
            myAliases: [Self.myEmail]
        )
        let bare = makeConversationIdentity(
            from: [
                MessageHeader(name: "From", value: "Paul Baumgart <paul@baumgart.example>"),
                MessageHeader(name: "To", value: "offers@anodize.com"),
                MessageHeader(name: "List-Id", value: "<offers.anodize.com>")
            ],
            myAliases: [Self.myEmail]
        )

        let phrasedConversation = try ConversationFactory.create(for: phrased, in: context)
        let bareConversation = try ConversationFactory.create(for: bare, in: context)

        XCTAssertEqual(phrasedConversation.displayName, "Friends of Bob")
        XCTAssertEqual(phrasedConversation.listTitleSource, .listPhrase)
        XCTAssertEqual(bareConversation.displayName, Self.groupListId)
        XCTAssertEqual(bareConversation.listTitleSource, .listId)
    }

    // MARK: - Legacy classification (rows stored before model 12)

    // Revert-check: `.resetToListId` in `legacyListTitleClassification`
    // (answering `.keep(.singleSender)` for two or more senders) leaves the
    // group on "Paul Baumgart"; dropping the `.keep(.singleSender)` stamp
    // (leaving the newsletter unclassified) fails the count and the
    // newsletter's source assertion.
    func testClassifyListConversationTitleSources_fixesStuckGroupAndKeepsNewsletter() async throws {
        let fixtures = makeLegacyFixtures()
        try context.save()

        let changed = await updater.classifyListConversationTitleSources(in: context, myEmail: Self.myEmail)

        XCTAssertEqual(changed, 4)
        assertLegacyFixturesClassified(fixtures)

        let again = await updater.classifyListConversationTitleSources(in: context, myEmail: Self.myEmail)
        XCTAssertEqual(again, 0, "a classified row is not a candidate again")
    }

    // Revert-check: the `sharedSenderDisplayName` condition on
    // `.resetToListId` in `legacyListTitleClassification`: resetting on the
    // address count alone puts a newsletter that posts from two addresses
    // under one brand back to its raw List-Id at the first launch.
    func testClassifyListConversationTitleSources_twoAddressesOneName_keepsSingleSender() async throws {
        let newsletter = ConversationBuilder()
            .asList()
            .withListId("morningbrew.example")
            .withDisplayName("Morning Brew")
            .build(in: context)
        addPost(id: "legacy-brew-crew", from: "crew@morningbrew.example", name: "Morning Brew", at: 100, to: newsletter)
        addPost(id: "legacy-brew-news", from: "news@morningbrew.example", name: "Morning Brew", at: 200, to: newsletter)
        try context.save()

        let changed = await updater.classifyListConversationTitleSources(in: context, myEmail: Self.myEmail)

        XCTAssertEqual(changed, 1)
        XCTAssertEqual(newsletter.displayName, "Morning Brew")
        XCTAssertEqual(newsletter.listTitleSource, .singleSender)
    }

    /// The same on a SQLite store, where production reads the senders with
    /// the bounded reader's grouped query instead of walking the messages.
    // Revert-check: `boundedSenders` in `classifyListConversationTitleSources`
    // returning an empty `ConversationSenderSummary()` finds no sender names,
    // keeps "Paul Baumgart" as a phrase and fails the group's assertions.
    func testClassifyListConversationTitleSources_onSQLite_readsSendersBounded() async throws {
        testStack = TestCoreDataStack(storeKind: .sqlite)
        context = testStack.makeMainQueueViewContext()
        XCTAssertTrue(ConversationRollupBoundedReader.supportsBoundedReads(in: context), "precondition: the bounded route")
        let fixtures = makeLegacyFixtures()
        try context.save()

        let changed = await updater.classifyListConversationTitleSources(in: context, myEmail: Self.myEmail)

        XCTAssertEqual(changed, 4)
        assertLegacyFixturesClassified(fixtures)
    }

    // Revert-check: the `return nil` in
    // `classifyListConversationTitleSources`' fetch catch: answering 0
    // instead makes a failed scan read as a clean one, and the launch pass
    // would latch its completion guard on it.
    func testClassifyListConversationTitleSources_fetchFails_returnsNil() async throws {
        let failingContext = try FailingReadStore.makeFailingContext()

        let changed = await updater.classifyListConversationTitleSources(in: failingContext, myEmail: Self.myEmail)

        XCTAssertNil(changed)
        let store = try XCTUnwrap(
            failingContext.persistentStoreCoordinator?.persistentStores.first as? FailingReadStore
        )
        XCTAssertTrue(store.requestTypes.contains(.fetchRequestType))
    }

    // MARK: - Fixtures

    private struct LegacyFixtures {
        let stuckGroup: Conversation
        let newsletter: Conversation
        let phrase: Conversation
        let placeholder: Conversation
    }

    /// Four list conversations stored before model 12 (no source): the
    /// reported group stuck on its first poster's name, a newsletter titled
    /// with its one sender's name, a human phrase, and a multi-sender List-Id
    /// placeholder.
    private func makeLegacyFixtures() -> LegacyFixtures {
        let stuckGroup = ConversationBuilder()
            .asList()
            .withListId(Self.groupListId)
            .withDisplayName("Paul Baumgart")
            .build(in: context)
        addParticipant(email: "paul@baumgart.example", displayName: "Paul Baumgart", to: stuckGroup)
        addPost(id: "legacy-group-paul", from: "paul@baumgart.example", name: "Paul Baumgart", at: 100, to: stuckGroup)
        addPost(id: "legacy-group-francisco", from: "francisco@tolmasky.example", name: "Francisco Tolmasky", at: 200, to: stuckGroup)
        addPost(id: "legacy-group-hr", from: "offers@anodize.com", name: "'Pax Andromeda - HR' via Job Offers", at: 300, to: stuckGroup)

        let newsletter = ConversationBuilder()
            .asList()
            .withListId("tbpn.mail.beehiiv.com")
            .withDisplayName("TBPN")
            .build(in: context)
        addParticipant(email: "tbpn@mail.beehiiv.com", displayName: nil, to: newsletter)
        addPost(id: "legacy-newsletter-1", from: "tbpn@mail.beehiiv.com", name: "TBPN", at: 100, to: newsletter)
        addPost(id: "legacy-newsletter-2", from: "tbpn@mail.beehiiv.com", name: "TBPN", at: 200, to: newsletter)

        let phrase = ConversationBuilder()
            .asList()
            .withListId("friends-of-bob.example.com")
            .withDisplayName("Friends of Bob")
            .build(in: context)
        addPost(id: "legacy-phrase-bob", from: "bob@example.com", name: "Bob", at: 100, to: phrase)
        addPost(id: "legacy-phrase-carol", from: "carol@example.com", name: "Carol", at: 200, to: phrase)

        let placeholder = ConversationBuilder()
            .asList()
            .withListId("misc.example.groups.io")
            .withDisplayName("misc.example.groups.io")
            .build(in: context)
        addPost(id: "legacy-placeholder-alice", from: "alice@example.com", name: "Alice Adams", at: 100, to: placeholder)
        addPost(id: "legacy-placeholder-bob", from: "bob@example.com", name: "Bob Brown", at: 200, to: placeholder)

        return LegacyFixtures(stuckGroup: stuckGroup, newsletter: newsletter, phrase: phrase, placeholder: placeholder)
    }

    private func assertLegacyFixturesClassified(
        _ fixtures: LegacyFixtures,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(fixtures.stuckGroup.displayName, Self.groupListId, file: file, line: line)
        XCTAssertEqual(fixtures.stuckGroup.listTitleSource, .listId, file: file, line: line)
        XCTAssertEqual(fixtures.newsletter.displayName, "TBPN", "a real newsletter keeps its brand", file: file, line: line)
        XCTAssertEqual(fixtures.newsletter.listTitleSource, .singleSender, file: file, line: line)
        XCTAssertEqual(fixtures.phrase.displayName, "Friends of Bob", file: file, line: line)
        XCTAssertEqual(fixtures.phrase.listTitleSource, .listPhrase, file: file, line: line)
        XCTAssertEqual(fixtures.placeholder.displayName, "misc.example.groups.io", file: file, line: line)
        XCTAssertEqual(fixtures.placeholder.listTitleSource, .listId, file: file, line: line)
    }

    private func makeGroupConversation(source: ConversationDisplayNameSource) -> Conversation {
        ConversationBuilder()
            .asList()
            .withListId(Self.groupListId)
            .withDisplayName(Self.groupListId)
            .withDisplayNameSource(source)
            .build(in: context)
    }

    /// Mailchimp's List-Id: an account token for a first label.
    private func makeMachineTokenConversation() -> Conversation {
        let listId = "d90192af1525703adec3d3919.657565.list-id.mcsv.net"
        return ConversationBuilder()
            .asList()
            .withListId(listId)
            .withDisplayName(listId)
            .withDisplayNameSource(.listId)
            .build(in: context)
    }

    private func addPost(
        id: String,
        from email: String,
        name: String,
        at seconds: TimeInterval,
        to conversation: Conversation
    ) {
        MessageBuilder()
            .withId(id)
            .withSender(email: email, name: name)
            .withDate(Date(timeIntervalSince1970: seconds))
            .inConversation(conversation)
            .build(in: context)
    }

    private func addParticipant(email: String, displayName: String?, to conversation: Conversation) {
        let person = PersonBuilder()
            .withEmail(email)
            .withDisplayName(displayName)
            .build(in: context)
        let participant = context.insertTestObject(ConversationParticipant.self)
        participant.id = UUID()
        participant.participantRole = .normal
        participant.person = person
        participant.conversation = conversation
    }
}
