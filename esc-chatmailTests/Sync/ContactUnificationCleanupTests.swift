import XCTest
import Contacts
import CoreData
@testable import esc_chatmail

/// Covers `DataCleanupService.unifyConversationsByContactIfNeeded`: the pass
/// that makes one chat of the chats a person's two addresses opened, once
/// their contact card lists both, and the participant-hash repair it runs
/// (`fixAndMergeIncorrectParticipantHashes`, scoped to the changed addresses).
///
/// The address book is a stub (`makeContacts`); nothing here reads the real
/// Contacts, and the shared `ContactLinkedAddressStore` holds nothing under
/// unit tests.
///
/// Fixtures, saves, and assertions go through a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never `stack.viewContext`,
/// which is private-queue. The test bodies use it directly, so `@MainActor` on
/// the class is what puts those accesses on-queue; see that helper for what the
/// private-queue shape races. The pass under test works on its own background
/// contexts.
@MainActor
final class ContactUnificationCleanupTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var coreDataStack: CoreDataStack!
    private var context: NSManagedObjectContext!
    private var migrationFlags: InMemoryMigrationFlagStore!
    private var inbox: Label!

    private nonisolated static let me = "me@example.com"
    private nonisolated static let sendAs = "me.work@corp.example"
    /// One person's two addresses. `home` sorts first, so it is the address
    /// that stands for the person in a hash once a card links the two.
    private nonisolated static let work = "morgan@corp.example"
    private nonisolated static let home = "m.vale@mail.example"
    private nonisolated static let carol = "carol@example.com"

    private nonisolated static let oneCard = ContactLinkedAddresses(
        contactAddressLists: [[work, home]]
    )
    private nonisolated static let hashWork = calculateParticipantHash(from: [work])
    private nonisolated static let hashHome = calculateParticipantHash(from: [home])
    private nonisolated static let hashCarol = calculateParticipantHash(from: [carol])

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        coreDataStack = CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
        context = stack.makeMainQueueViewContext()
        migrationFlags = InMemoryMigrationFlagStore()
        inbox = LabelBuilder().inbox().build(in: context)
    }

    override func tearDown() {
        inbox = nil
        migrationFlags = nil
        context = nil
        coreDataStack = nil
        stack = nil
        super.tearDown()
    }

    // MARK: - Linking

    /// The hash of a one-to-one chat with the person, by either address, once
    /// the card links them. It is `hashHome`: that is not a rule the tests
    /// lean on, only what the fixture's addresses give.
    func testFixture_linkedHash_isTheSameFromEitherAddress() {
        for address in [Self.work, Self.home] {
            XCTAssertEqual(
                makeParticipantSetIdentity(
                    normalizedEmails: [address],
                    myAliases: [Self.me],
                    contactLinks: Self.oneCard
                ).participantHash,
                Self.hashHome
            )
        }
    }

    // Revert-check: the `unifyConversationsByContactIfNeeded` call, or the
    // `contactLinks:` argument `participantRowIdentity` passes to
    // `makeParticipantSetIdentity`. Without either, both chats keep the hash
    // of their own address and stay two rows in the list.
    func testUnify_twoAddressesOnOneContactCard_mergesTheirChatsIntoOne() async throws {
        let workChat = try seedChat(
            with: Self.work, hash: Self.hashWork, messageIDs: ["work-1", "work-2"], startingAt: 100
        )
        workChat.pinned = true
        let workChatID = workChat.id
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        let carolChat = try seedChat(
            with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-1"], startingAt: 50
        )
        let carolChatID = carolChat.id
        try context.save()

        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        await makeService(contacts: contacts)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2, "The person's two chats are one; nobody else's chat is touched")
        let unified = try XCTUnwrap(
            states.first { $0.id == workChatID },
            "The chat with more messages takes the other's in"
        )
        XCTAssertEqual(unified.messageIDs, ["work-1", "work-2", "home-1"])
        XCTAssertEqual(unified.participantHash, Self.hashHome)
        XCTAssertEqual(unified.participantEmails, [Self.work], "The row stays the address its chat was opened with")
        XCTAssertEqual(unified.typeRaw, ConversationType.oneToOne.rawValue)
        XCTAssertTrue(unified.pinned)
        XCTAssertNil(unified.archivedAt)
        XCTAssertEqual(unified.lastMessageDate, Date(timeIntervalSince1970: 300))

        let carolState = try XCTUnwrap(states.first { $0.id == carolChatID })
        XCTAssertEqual(carolState.participantHash, Self.hashCarol)
        XCTAssertEqual(carolState.messageIDs, ["carol-1"])

        XCTAssertEqual(contacts.appliedToConversations(), Self.oneCard)
        XCTAssertEqual(contacts.snapshot(), Self.oneCard, "The router hashes with the links the pass applied")
    }

    /// What the merge is for: after it, mail from either address is routed to
    /// the one chat. The router's lookup is by hash, so this asks it with the
    /// identity each address gives under the adopted links.
    func testUnify_afterMerging_mailFromEitherAddressFindsTheOneChat() async throws {
        let workChat = try seedChat(
            with: Self.work, hash: Self.hashWork, messageIDs: ["work-1", "work-2"], startingAt: 100
        )
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let workChatObjectID = workChat.objectID

        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        await makeService(contacts: contacts)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let manager = ConversationManager(currentUserEmail: { Self.me })
        for sender in [Self.work, Self.home] {
            let identity = makeConversationIdentity(
                from: [
                    MessageHeader(name: "From", value: sender),
                    MessageHeader(name: "To", value: Self.me)
                ],
                myAliases: [Self.me],
                contactLinks: contacts.snapshot()
            )
            let routed = try await manager.findOrCreateConversationObjectID(
                for: identity,
                in: coreDataStack.newBackgroundContext()
            )
            XCTAssertEqual(routed, workChatObjectID, sender)
        }
        XCTAssertEqual(try fetchConversationStates().count, 1, "No second chat was opened")
    }

    /// One chat that already holds both addresses (a message that copied the
    /// person's other address) was a group of two. It is one person.
    ///
    /// Revert-check: `linkedExtraRows` in `participantRowIdentity`. With the
    /// second row kept, the title and the Participants sheet show the person
    /// twice ("Morgan Vale +1").
    func testUnify_chatHoldingBothAddresses_becomesOneToOneWithOneRow() async throws {
        let chat = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.work, Self.home]))
            .withDisplayName("Morgan Vale +1")
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        chat.conversationType = .group
        addConversationParticipant(email: Self.work, displayName: "Morgan Vale", to: chat)
        addConversationParticipant(email: Self.home, displayName: "Morgan Vale", to: chat)
        try addMessage(
            id: "both-1", date: Date(timeIntervalSince1970: 100),
            from: Self.work, to: [Self.me], cc: [Self.home], in: chat
        )
        try context.save()

        await makeService(contacts: makeContacts(cards: [[Self.work, Self.home]]))
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let state = try XCTUnwrap(try fetchConversationStates().first)
        XCTAssertEqual(state.participantHash, Self.hashHome)
        XCTAssertEqual(state.typeRaw, ConversationType.oneToOne.rawValue)
        XCTAssertEqual(state.participantEmails, [Self.home], "The row the title already showed first is the one kept")
        XCTAssertEqual(state.displayName, "Morgan Vale")
    }

    func testUnify_linkedPersonInAGroup_mergesTheTwoGroups() async throws {
        let viaWork = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.work, Self.carol]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        viaWork.conversationType = .group
        addConversationParticipant(email: Self.work, to: viaWork)
        addConversationParticipant(email: Self.carol, to: viaWork)
        try addMessage(
            id: "group-work", date: Date(timeIntervalSince1970: 100),
            from: Self.work, to: [Self.me, Self.carol], in: viaWork
        )
        let viaHome = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.home, Self.carol]))
            .withLastMessageDate(Date(timeIntervalSince1970: 200))
            .visible()
            .build(in: context)
        viaHome.conversationType = .group
        addConversationParticipant(email: Self.home, to: viaHome)
        addConversationParticipant(email: Self.carol, to: viaHome)
        try addMessage(
            id: "group-home", date: Date(timeIntervalSince1970: 200),
            from: Self.home, to: [Self.me, Self.carol], in: viaHome
        )
        // Carol's own chat names no changed address and is not read at all.
        try seedChat(with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-1"], startingAt: 50)
        try context.save()

        await makeService(contacts: makeContacts(cards: [[Self.work, Self.home]]))
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2)
        let group = try XCTUnwrap(states.first { $0.messageIDs.contains("group-work") })
        XCTAssertEqual(group.messageIDs, ["group-work", "group-home"])
        XCTAssertEqual(group.participantHash, calculateParticipantHash(from: [Self.home, Self.carol]))
        XCTAssertEqual(group.typeRaw, ConversationType.group.rawValue)
    }

    /// An archived chat takes the shared hash, so mail that reopens the
    /// conversation finds it, and is merged into nothing: two archived
    /// conversations of one participant set are never merged either.
    ///
    /// Revert-check: the `.conversationsNaming` scope reading archived
    /// conversations (`fetchConversationsForParticipantHashRepair`). Under the
    /// active-only predicate the archived chat keeps a hash no mail is routed
    /// by, and its history is left behind when the person writes again.
    func testUnify_archivedChatOfTheOtherAddress_takesTheSharedHashAndStaysArchived() async throws {
        let archivedDate = Date(timeIntervalSince1970: 500)
        let archivedWorkChat = ConversationBuilder()
            .withParticipantHash(Self.hashWork)
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .archivedOn(archivedDate)
            .setHidden()
            .hasInboxMessages(false)
            .build(in: context)
        let archivedWorkChatID = archivedWorkChat.id
        addConversationParticipant(email: Self.work, to: archivedWorkChat)
        try addMessage(
            id: "old-work", date: Date(timeIntervalSince1970: 100),
            from: Self.work, to: [Self.me], labels: [], in: archivedWorkChat
        )
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])

        await makeService(contacts: contacts)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2, "An archived chat is not merged into the active one")
        let archived = try XCTUnwrap(states.first { $0.id == archivedWorkChatID })
        XCTAssertEqual(archived.participantHash, Self.hashHome)
        XCTAssertEqual(archived.archivedAt, archivedDate)
        XCTAssertTrue(archived.hidden)
        XCTAssertEqual(archived.messageIDs, ["old-work"])
        XCTAssertEqual(contacts.appliedToConversations(), Self.oneCard)
    }

    // MARK: - When the pass does nothing

    // Revert-check: the `guard links != applied` return in
    // `unifyConversationsByContactIfNeeded`. This runs at the end of every
    // sync; without the guard each one loads the aliases and reads the store.
    func testUnify_linksAlreadyApplied_readsNothingTheSecondTime() async throws {
        try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let aliasReads = CallCounter()
        let addressBook = AddressBookStub(cards: [[Self.work, Self.home]])
        let service = makeService(contacts: makeContacts(addressBook: addressBook), aliasReads: aliasReads)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertEqual(aliasReads.count, 1)
        XCTAssertEqual(try fetchConversationStates().count, 1)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(aliasReads.count, 1, "With the links applied, the pass reads nothing")
        XCTAssertEqual(addressBook.readCount, 1, "Contacts that did not change are not read again either")
    }

    /// Without Contacts access there is nothing to apply, now or later.
    func testUnify_contactsUnreadable_changesNothingAndReadsNothing() async throws {
        try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let aliasReads = CallCounter()

        await makeService(contacts: makeContacts(cards: nil), aliasReads: aliasReads)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(try fetchConversationStates().count, 2)
        XCTAssertEqual(aliasReads.count, 0)
    }

    /// Before sign-in there are no aliases to hash with. The links are
    /// adopted, nothing is recorded as applied, and the next run applies them.
    func testUnify_aliasesNotYetKnown_leavesTheLinksUnappliedForTheNextRun() async throws {
        try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])

        await makeService(contacts: contacts, aliases: [])
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(try fetchConversationStates().count, 2)
        XCTAssertTrue(contacts.appliedToConversations().isEmpty)

        await makeService(contacts: contacts)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(try fetchConversationStates().count, 1)
    }

    // MARK: - Protected conversations

    /// The shape a send in flight really gives: the anchored chat is one of
    /// the two that are to become one. It takes the shared hash where it is,
    /// so the send's echo and the person's next mail still find a chat that
    /// carries the router's hash, and it keeps its messages and is merged
    /// with nothing until the send is done.
    ///
    /// Revert-check: the `correctHashesOfProtectedActiveConversations` test
    /// after the loop in `fixAndMergeIncorrectParticipantHashes`. Without it
    /// the pass is recorded as applied with the two chats still apart.
    func testUnify_chatAnchoringAPendingSend_takesTheHashAndIsMergedOnceReleased() async throws {
        let workChat = try seedChat(
            with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100
        )
        let workChatID = workChat.id
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1", "home-2"], startingAt: 300)
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = UUID().uuidString
        record.createdAt = Date()
        record.conversationId = workChatID
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        let service = makeService(contacts: contacts)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        var states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2)
        let anchored = try XCTUnwrap(states.first { $0.id == workChatID })
        XCTAssertEqual(anchored.participantHash, Self.hashHome, "A send's anchor takes the shared hash in place")
        XCTAssertEqual(anchored.messageIDs, ["work-1"], "and keeps its messages: it is merged with nothing")
        XCTAssertEqual(anchored.participantEmails, [Self.work])
        XCTAssertTrue(
            contacts.appliedToConversations().isEmpty,
            "Not applied yet: the next cleanup has to come back to this chat"
        )

        context.delete(record)
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.messageIDs, ["work-1", "home-1", "home-2"])
        XCTAssertEqual(states.first?.participantHash, Self.hashHome)
        XCTAssertEqual(contacts.appliedToConversations(), Self.oneCard)
    }

    /// Two people's cards link their addresses, and one of Morgan's chats anchors a
    /// pending send. The pass merges Pat's two chats and records Pat's link as applied;
    /// only Morgan's component is left, so the next pass, with the send still pending,
    /// reads Morgan's chats alone. It used to leave the whole adopted map unapplied and
    /// read every changed address's chats again at every sync (architecture review
    /// 2026-11, contacts-person#3).
    // Revert-check: `markAppliedToConversations(partiallyApplied)` in
    // `finishContactUnification` (nothing is recorded, and the second pass reads Pat's
    // chat again).
    func testUnify_aComponentASendAnchors_isLeft_andTheRestIsRecordedAsApplied() async throws {
        let pat = "pat@x.example"
        let patWork = "pat.work@x.example"
        let workChat = try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        let homeChat = try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try seedChat(with: pat, hash: calculateParticipantHash(from: [pat]), messageIDs: ["pat-1"], startingAt: 500)
        try seedChat(with: patWork, hash: calculateParticipantHash(from: [patWork]), messageIDs: ["pat-work-1"], startingAt: 700)
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = UUID().uuidString
        record.createdAt = Date()
        record.conversationId = workChat.id
        try context.save()
        let morgansChats: Set<NSManagedObjectID> = [workChat.objectID, homeChat.objectID]
        let contacts = makeContacts(cards: [[Self.work, Self.home], [pat, patWork]])
        let service = makeService(contacts: contacts)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 3, "Pat's chats are one; Morgan's anchored chat is merged with nothing")
        XCTAssertTrue(states.contains { $0.messageIDs == ["pat-1", "pat-work-1"] })
        XCTAssertEqual(
            contacts.appliedToConversations(),
            ContactLinkedAddresses(contactAddressLists: [[pat, patWork]]),
            "Pat's link is applied, Morgan's is not"
        )

        let recording = FetchRecordingContext(
            recordedEntityName: "Conversation",
            coordinator: stack.persistentContainer.persistentStoreCoordinator,
            concurrencyType: .privateQueueConcurrencyType
        )
        await service.unifyConversationsByContactIfNeeded(in: recording)

        XCTAssertEqual(
            Self.conversationsNamedByScopedReads(in: recording),
            morgansChats,
            "The next pass reads Morgan's chats alone"
        )
    }

    /// The merges are made after the adoption's hold, each in a hold of its own, so a send
    /// can anchor to one of the chats between the two. The merge's hold reads the
    /// protections again, leaves the anchored chat, and its component stays unapplied.
    // Revert-check (one at a time): the protection test (`isProtected`) in
    // `mergeConversationsSharingHash`'s hold (the anchored chat is merged away while the send
    // record still names it); and `defersMerges: true` in `unifyConversationsByContactIfNeeded`
    // (the chats are merged in the adoption's hold, and the precondition fails).
    func testUnify_aSendThatAnchorsBetweenTheAdoptionAndItsMerge_keepsItsChat() async throws {
        let workChat = try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        let workChatID = workChat.id
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        let service = makeService(contacts: contacts)
        let passContext = coreDataStack.newBackgroundContext()
        let prepared = await service.readContactsForUnification(in: passContext)

        let followUp = await service.unifyConversationsByContactIfNeeded(in: passContext, prepared: prepared)

        XCTAssertEqual(followUp?.repair.deferredMerges.map(\.participantHash), [Self.hashHome])
        XCTAssertEqual(try fetchConversationStates().count, 2, "Precondition: the adoption's hold merged nothing")
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = UUID().uuidString
        record.createdAt = Date()
        record.conversationId = workChatID
        try context.save()

        await service.finishContactUnification(followUp, in: passContext)

        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2)
        XCTAssertEqual(states.first { $0.id == workChatID }?.messageIDs, ["work-1"])
        XCTAssertTrue(contacts.appliedToConversations().isEmpty, "Morgan's component is not applied")
    }

    /// A cancelled caller makes no merge: it stops between two holds, and the merges not
    /// made leave their components unapplied for the next pass.
    // Revert-check: `guard !Task.isCancelled` in `finishContactUnification` (the chats are
    // merged in the cancelled task, and the link recorded).
    func testFinishContactUnification_cancelled_makesNoMerge_andRecordsNothing() async throws {
        try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        let service = makeService(contacts: contacts)
        let passContext = coreDataStack.newBackgroundContext()
        let prepared = await service.readContactsForUnification(in: passContext)
        let followUp = await service.unifyConversationsByContactIfNeeded(in: passContext, prepared: prepared)
        XCTAssertEqual(followUp?.repair.deferredMerges.count, 1, "Precondition: a merge is owed")
        let testStack: TestCoreDataStack = stack

        let finish = Task {
            await service.finishContactUnification(followUp, in: testStack.newBackgroundContext())
        }
        finish.cancel()
        await finish.value

        XCTAssertEqual(try fetchConversationStates().count, 2)
        XCTAssertTrue(contacts.appliedToConversations().isEmpty)
    }

    /// A chat on a deferred merge's hash for a stored value only when the merge's hold comes
    /// is not merged: the merge takes only the chats whose rows give them its hash. A card
    /// linked Alex's address with Bob's and is fixed to list Alex's three addresses; Bob's
    /// chat, anchored by a chat-preview retry, kept the hash Alex's address stood for, and
    /// released between the repair's hold and the merge's it was merged into Alex's chat
    /// (contacts-person#3's review, probe 1).
    // HONEST SCOPE: a pass now gives an anchored chat its own hash in place
    // (contacts-person#3's near-miss), so no pass leaves Bob's chat there; it is put on Alex's
    // hash by hand after the repair's hold. This pins the merge's own guard.
    // Revert-check: the correct-hash filter (`participantRowIdentity(...) == hash`) in
    // `stageMerge` (Bob's mail is merged into Alex's chat).
    func testFinish_aChatOnTheHashForAStoredValueOnly_isNotMerged() async throws {
        let alexA = "alex@a.example"
        let bob = "bob@b.example"
        let alexC = "alex@c.example"
        let alexD = "alex@d.example"
        try seedChat(with: alexC, hash: calculateParticipantHash(from: [alexC]), messageIDs: ["c-1"], startingAt: 300)
        try seedChat(with: alexD, hash: calculateParticipantHash(from: [alexD]), messageIDs: ["d-1"], startingAt: 500)
        try context.save()
        let contacts = makeContacts(cards: [[alexA, alexC, alexD]])
        let service = makeService(contacts: contacts)
        let passContext = coreDataStack.newBackgroundContext()
        let prepared = await service.readContactsForUnification(in: passContext)
        let followUp = await service.unifyConversationsByContactIfNeeded(in: passContext, prepared: prepared)
        XCTAssertFalse(followUp?.repair.deferredMerges.isEmpty ?? true, "Precondition: a merge is owed")

        // Bob's chat, on the merge's hash for a stored value only.
        try seedChat(with: bob, hash: calculateParticipantHash(from: [alexA]), messageIDs: ["bob-1"], startingAt: 100)
        try context.save()
        await service.finishContactUnification(followUp, in: passContext)

        let states = try fetchConversationStates()
        XCTAssertEqual(states.first { $0.messageIDs.contains("bob-1") }?.messageIDs, ["bob-1"])
        XCTAssertTrue(states.contains { $0.messageIDs == ["c-1", "d-1"] }, "Alex's own chats are merged")
    }

    /// A chat a chat-preview retry anchors is not merged by the pass that merges active
    /// duplicates (`mergeActiveConversationDuplicates`, the 6-hour maintenance's and the full
    /// cleanup's), which skipped send records and drafts only: here two of Carol's chats on her
    /// own hash, so only the anchor keeps them apart (contacts-person#3's review, probe 3).
    // Revert-check: `if anchors.anchors(conversation) { return true }` in
    // `DataCleanupService.mergeActiveConversationDuplicates` (the anchored chat is merged).
    func testMergeActiveDuplicates_aChatAChatPreviewRetryAnchors_isNotMerged() async throws {
        let anchored = try seedChat(with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-1"], startingAt: 100)
        try seedChat(with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-2"], startingAt: 300)
        try context.save()
        anchorByAChatPreviewRetry(anchored)
        let service = makeService(contacts: makeContacts(cards: nil))

        await service.mergeActiveConversationDuplicates(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(try fetchConversationStates().count, 2)
    }

    /// Bob's chat on the hash Alex's address stood for, released, and the duplicate merge
    /// run before any contact pass gives it its own hash (`leaveBobsChatOnAlexsHash`).
    /// Grouped by stored hash, it merged Bob's chat into Alex's: the merge leaves out a
    /// conversation whose rows give it another hash (contacts-person#3's second review,
    /// probe 5).
    // Revert-check: the row-hash test in `DataCleanupService.mergeActiveConversationDuplicates`
    // (as `false`, Bob's mail is merged into Alex's chat).
    func testMergeActiveDuplicates_aReleasedChatOnAnotherPersonsHash_isNotMerged() async throws {
        let contacts = try await leaveBobsChatOnAlexsHash(owedAddresses: makeOwedAddresses())

        await makeService(contacts: contacts)
            .mergeActiveConversationDuplicates(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(try fetchConversationStates().first { $0.messageIDs.contains("bob-1") }?.messageIDs, ["bob-1"])
    }

    /// The same state with the account's aliases not known: no row hash can be asked about,
    /// and grouped by stored hash alone the merge put Bob's chat into Alex's. It merges
    /// nothing then (contacts-person#3's third review, probe 7).
    // Revert-check: the `return nil` for unknown aliases in
    // `DataCleanupService.mergeActiveConversationDuplicates`, as a merge that asks no row
    // (`owed = myAliases.isEmpty ? [] : nil`; Bob's mail is merged into Alex's chat).
    func testMergeActiveDuplicates_withTheAccountsAliasesUnknown_mergesNothing() async throws {
        let contacts = try await leaveBobsChatOnAlexsHash(owedAddresses: makeOwedAddresses())

        let merged = await makeService(contacts: contacts, aliases: [])
            .mergeActiveConversationDuplicates(in: coreDataStack.newBackgroundContext())

        XCTAssertNil(merged)
        let states = try fetchConversationStates()
        XCTAssertEqual(states.first { $0.messageIDs.contains("bob-1") }?.messageIDs, ["bob-1"])
        XCTAssertTrue(states.contains { $0.messageIDs == ["c-1", "d-1"] }, "Alex's own chats are as the pass left them")
    }

    /// The same state, then the participant-set split, whose duplicate merge asks no row hash of
    /// the conversations it re-homed, their rows being stale until it repairs them: it merged
    /// Bob's chat into Alex's. It leaves out a conversation whose rows name an address a contact
    /// pass owes and give it another hash (contacts-person#3's third review, probe 8).
    // Revert-check: `owed: owed.union(unfinishedThisHold)` in
    // `splitConversationsByParticipantSetIfNeeded` as `owed: []` (Bob's mail is merged into
    // Alex's chat).
    func testParticipantSetSplit_aChatAContactPassOwes_isNotMergedOnAnotherPersonsHash() async throws {
        let owed = makeOwedAddresses()
        let contacts = try await leaveBobsChatOnAlexsHash(owedAddresses: owed)
        migrationFlags.set(false, forKey: DataCleanupService.participantSetSplitMigrationKey)

        await makeService(contacts: contacts, owedAddresses: owed)
            .splitConversationsByParticipantSetIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertTrue(migrationFlags.bool(forKey: DataCleanupService.participantSetSplitMigrationKey), "The split completed")
        XCTAssertEqual(try fetchConversationStates().first { $0.messageIDs.contains("bob-1") }?.messageIDs, ["bob-1"])
    }

    /// What a contact pass earlier in the same hold left unfinished is owed to the split's
    /// merge too: the record is written only after the hold, and a chat-preview retry's anchor
    /// can be released while the hold runs. Here the pass's follow-up is never finished, so the
    /// record owes nothing, and the anchor goes between the pass and the split.
    // Revert-check (one at a time): `.union(unfinishedThisHold)` in
    // `splitConversationsByParticipantSetIfNeeded`; and `addresses.formUnion(anchored)` in
    // `ContactUnificationFollowUp.unfinishedRowAddresses` (both: Bob's mail is merged into
    // Alex's chat).
    // HONEST SCOPE: the two cleanup runs' passing of `unfinishedRowAddresses` to the split is not
    // driven here; nothing can release the anchor inside their hold. And a pass now gives an
    // anchored chat its own hash in place (contacts-person#3's near-miss), so none leaves Bob's
    // chat on Alex's hash: the anchor keeps Bob's chat unfinished through its stored type,
    // and its hash and type are put back by hand after the pass, as an earlier build's pass
    // left them. This pins the split's own guard.
    func testParticipantSetSplit_whatThisHoldsContactPassLeftUnfinished_isOwedToItsMerge() async throws {
        let alexA = "alex@a.example"
        let bob = "bob@b.example"
        let bobChat = try seedChat(with: bob, hash: calculateParticipantHash(from: [alexA]), messageIDs: ["bob-1"], startingAt: 100)
        bobChat.conversationType = .group
        try seedChat(with: "alex@c.example", hash: calculateParticipantHash(from: ["alex@c.example"]), messageIDs: ["c-1"], startingAt: 300)
        try context.save()
        let bobChatObjectID = bobChat.objectID
        anchorByAChatPreviewRetry(bobChat)
        let contacts = makeContacts(cards: [[alexA, "alex@c.example"]])
        contacts.markAppliedToConversations(ContactLinkedAddresses(contactAddressLists: [[alexA, bob]]))
        let service = makeService(contacts: contacts)
        let holdContext = coreDataStack.newBackgroundContext()
        let prepared = await service.readContactsForUnification(in: holdContext)
        let unification = await service.unifyConversationsByContactIfNeeded(in: holdContext, prepared: prepared)
        let followUp = try XCTUnwrap(unification)
        XCTAssertTrue(followUp.unfinishedRowAddresses.contains(bob), "Precondition: Bob's chat is left unfinished")

        // Through the hold's context, which the split reads.
        let alexsHash = calculateParticipantHash(from: [alexA])
        try await holdContext.perform {
            guard let chat = try holdContext.existingObject(with: bobChatObjectID) as? Conversation else {
                throw CocoaError(.coreData)
            }
            chat.participantHash = alexsHash
            chat.conversationType = .oneToOne
            try holdContext.save()
        }
        migrationFlags.setString(nil, forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
        migrationFlags.set(false, forKey: DataCleanupService.participantSetSplitMigrationKey)
        await service.splitConversationsByParticipantSetIfNeeded(
            in: holdContext,
            contactPass: DataCleanupService.ContactUnificationHoldOutcome(read: prepared, followUp: unification)
        )

        XCTAssertEqual(try fetchConversationStates().first { $0.messageIDs.contains("bob-1") }?.messageIDs, ["bob-1"])
    }

    /// An owed record that cannot be read is not "nothing owed": the split's merge is skipped,
    /// and the split still completes, leaving what it did not merge to the 6-hour merge.
    // Revert-check: `guard let addresses = stored as? [String] else { return nil }` in
    // `ContactUnificationOwedAddresses.storedAddresses()` as `return []` (the merge runs with
    // nothing owed, and Bob's mail is merged into Alex's chat).
    func testParticipantSetSplit_withTheOwedRecordUnreadable_skipsItsMerge() async throws {
        let suiteName = "ContactUnificationCleanupTests.owed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let owed = ContactUnificationOwedAddresses(defaults: defaults)
        let contacts = try await leaveBobsChatOnAlexsHash(owedAddresses: owed)
        defaults.set("not a list of addresses", forKey: ContactUnificationOwedAddresses.defaultsKey)
        XCTAssertNil(owed.storedAddresses(), "Precondition: the record is unreadable")
        migrationFlags.set(false, forKey: DataCleanupService.participantSetSplitMigrationKey)

        await makeService(contacts: contacts, owedAddresses: owed)
            .splitConversationsByParticipantSetIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertTrue(migrationFlags.bool(forKey: DataCleanupService.participantSetSplitMigrationKey), "The split completed")
        XCTAssertEqual(try fetchConversationStates().first { $0.messageIDs.contains("bob-1") }?.messageIDs, ["bob-1"])
    }

    /// Two failures in a row: a process ended between a contact pass's hold, which saved its
    /// hashes, and its finish, which would have recorded what it owed; then a contact pass in the
    /// next hold made no repair. Bob's chat is on Alex's hash, and the record owes nothing. With
    /// the pass's repair taken as finished the split merged it into Alex's chat; it merges
    /// nothing after a pass that made no repair (contacts-person#3's fourth review, probe 9).
    // Revert-check: the `case (.notRepaired, _)` arm of `splitConversationsByParticipantSetIfNeeded`'s
    // merge (deleted, with the merging arm's pattern as `(_, let owed?)` and its owed set as
    // `owed`: Bob's mail is merged into Alex's chat).
    func testParticipantSetSplit_afterAHoldsContactPassMadeNoRepair_mergesNothing() async throws {
        let contacts = try await leaveBobsChatOnAlexsHash(owedAddresses: makeOwedAddresses())
        // The record the ended process never wrote: it owes nothing.
        let unrecorded = makeOwedAddresses()
        XCTAssertEqual(unrecorded.storedAddresses(), [], "Precondition: the record owes nothing")
        migrationFlags.set(false, forKey: DataCleanupService.participantSetSplitMigrationKey)

        await makeService(contacts: contacts, owedAddresses: unrecorded).splitConversationsByParticipantSetIfNeeded(
            in: coreDataStack.newBackgroundContext(),
            contactPass: DataCleanupService.ContactUnificationHoldOutcome(read: nil, followUp: nil)
        )

        XCTAssertTrue(migrationFlags.bool(forKey: DataCleanupService.participantSetSplitMigrationKey), "The split completed")
        XCTAssertEqual(try fetchConversationStates().first { $0.messageIDs.contains("bob-1") }?.messageIDs, ["bob-1"])
    }

    /// What the cleanup runs hand the split: a pass with no read, or whose repair committed
    /// nothing, made no repair; a pass with nothing to do, or whose repair committed, hands on
    /// what it left unfinished.
    // Revert-check: the `.incomplete` test in `ContactUnificationHoldOutcome.init` (as `false`,
    // an incomplete repair reads as repaired).
    func testContactUnificationHoldOutcome_withNoReadOrAnUncommittedRepair_isNotRepaired() {
        typealias Outcome = DataCleanupService.ContactUnificationHoldOutcome
        let read = DataCleanupService.ContactUnificationRead(knownAddresses: [Self.me], contacts: nil)
        func followUp(_ repair: DataCleanupService.ParticipantHashRepair) -> DataCleanupService.ContactUnificationFollowUp {
            DataCleanupService.ContactUnificationFollowUp(
                links: ContactLinkedAddresses(contactAddressLists: []),
                appliedBefore: ContactLinkedAddresses(contactAddressLists: []),
                knownAddresses: [Self.me],
                selfAddresses: [Self.me],
                recordsSelfAddresses: false,
                accountChangeNeedsPass: false,
                recordedAccountAddresses: nil,
                accountContactSelfSets: [],
                changedAddressCount: 1,
                repair: repair
            )
        }

        XCTAssertEqual(Outcome(read: nil, followUp: nil), .notRepaired)
        XCTAssertEqual(Outcome(read: read, followUp: followUp(.init(outcome: .incomplete))), .notRepaired)
        XCTAssertEqual(Outcome(read: read, followUp: nil), .repaired(unfinishedRowAddresses: []))
        XCTAssertEqual(
            Outcome(
                read: read,
                followUp: followUp(.init(outcome: .blockedByProtectedConversation(unfinishedAddresses: ["bob@b.example"])))
            ),
            .repaired(unfinishedRowAddresses: ["bob@b.example"])
        )
    }

    /// A card changed from a,b to a,c with a draft on c's chat: the pass gives c's chat a's
    /// hash in place and cannot merge it, so its component keeps the old groups. The card is
    /// then put back to a,b and the draft deleted: the links read as unchanged, and only what
    /// the pass owed brings c's chat back to its own hash (contacts-person#3's review, probe 4).
    // Revert-check: `.union(owed)` in `unifyConversationsByContactIfNeeded`'s scope (c's chat
    // stays on a's hash).
    func testUnify_aCardPutBackBeforeTheAnchorIsReleased_returnsTheChatToItsOwnHash() async throws {
        let a = "a@x.example"
        let b = "b@x.example"
        let c = "c@x.example"
        try seedChat(with: a, hash: calculateParticipantHash(from: [a]), messageIDs: ["a-1"], startingAt: 100)
        let cChat = try seedChat(with: c, hash: calculateParticipantHash(from: [c]), messageIDs: ["c-1"], startingAt: 300)
        let cChatID = cChat.id
        let draft = context.insertTestObject(ChatReplyDraft.self)
        draft.conversationId = cChatID
        try context.save()
        let book = AddressBookStub(cards: [[a, c]])
        let contacts = makeContacts(addressBook: book)
        contacts.markAppliedToConversations(ContactLinkedAddresses(contactAddressLists: [[a, b]]))
        let service = makeService(contacts: contacts, owedAddresses: makeOwedAddresses())

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertEqual(
            try fetchConversationStates().first { $0.id == cChatID }?.participantHash,
            calculateParticipantHash(from: [a]),
            "Precondition: the draft's chat took a's hash in place"
        )

        book.cards = [[a, b]]
        contacts.markContactsChanged()
        context.delete(draft)
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(
            try fetchConversationStates().first { $0.id == cChatID }?.participantHash,
            calculateParticipantHash(from: [c]),
            "c is nobody's linked address again"
        )
    }

    /// Old card a,b; new card a,c. A draft on the a+c group chat keeps the pass from finishing,
    /// and b's chat, which carried a's hash, moves to its own. The card is put back and the
    /// draft deleted: the links read as unchanged, and b's chat must hash as a's again. What is
    /// owed is every address of the component kept as it was, not only the unfinished chat's
    /// rows, which left b's chat on b's hash for good (contacts-person#3's second review,
    /// probe 6).
    // Revert-check: the `addressesOfComponents` union in `finishContactUnification`'s record of
    // what is owed (only a and c are owed, and b's chat stays on b's hash).
    func testUnify_aCardPutBack_bringsBackEveryChatOfTheKeptComponent() async throws {
        let a = "a@x.example"
        let b = "b@x.example"
        let c = "c@x.example"
        let bChat = try seedChat(with: b, hash: calculateParticipantHash(from: [a]), messageIDs: ["ab-1"], startingAt: 100)
        let bChatID = bChat.id
        let group = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [a, c]))
            .withLastMessageDate(Date(timeIntervalSince1970: 300))
            .visible()
            .build(in: context)
        addConversationParticipant(email: a, to: group)
        addConversationParticipant(email: c, to: group)
        try addMessage(id: "ac-1", date: Date(timeIntervalSince1970: 300), from: a, to: [Self.me, c], in: group)
        let draft = context.insertTestObject(ChatReplyDraft.self)
        draft.conversationId = group.id
        try context.save()
        let book = AddressBookStub(cards: [[a, c]])
        let contacts = makeContacts(addressBook: book)
        contacts.markAppliedToConversations(ContactLinkedAddresses(contactAddressLists: [[a, b]]))
        let service = makeService(contacts: contacts, owedAddresses: makeOwedAddresses())

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertEqual(
            try fetchConversationStates().first { $0.id == bChatID }?.participantHash,
            calculateParticipantHash(from: [b]),
            "Precondition: b's chat moved to its own hash"
        )

        book.cards = [[a, b]]
        contacts.markContactsChanged()
        context.delete(draft)
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(
            try fetchConversationStates().first { $0.id == bChatID }?.participantHash,
            calculateParticipantHash(from: [a]),
            "Under the card put back, b's chat hashes as a's again"
        )
    }

    /// A merge's hold starts from the context as the store has it: a change the hold before it
    /// staged and did not commit (a failed final save leaves one) is not committed by the
    /// merge's save.
    // Revert-check: `context.rollback()` at the start of `mergeConversationsSharingHash`'s hold
    // (the staged title is saved with the merge).
    func testFinish_aChangeTheContextStagedBeforeTheMerge_isNotSavedByIt() async throws {
        try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1", "home-2"], startingAt: 300)
        try seedChat(with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-1"], startingAt: 500)
        try context.save()
        let service = makeService(contacts: makeContacts(cards: [[Self.work, Self.home]]))
        let passContext = coreDataStack.newBackgroundContext()
        let prepared = await service.readContactsForUnification(in: passContext)
        let followUp = await service.unifyConversationsByContactIfNeeded(in: passContext, prepared: prepared)
        XCTAssertEqual(followUp?.repair.deferredMerges.count, 1, "Precondition: a merge is owed")
        let carolChatID = try XCTUnwrap(try context.fetch(Conversation.fetchRequest())
            .first { $0.participantHash == Self.hashCarol }?.objectID)
        try await passContext.perform {
            let carolChat = try passContext.existingObject(with: carolChatID) as? Conversation
            carolChat?.displayName = "Staged and never saved"
        }

        await service.finishContactUnification(followUp, in: passContext)

        XCTAssertEqual(try fetchConversationStates().count, 2, "Precondition: the merge was made")
        XCTAssertFalse(try fetchConversationStates().contains { $0.displayName == "Staged and never saved" })
    }

    /// A send-as address added: the chat naming it beside Carol takes Carol's hash, and the
    /// chat naming only Carol, read beside the scope, is to be merged with it. The finish is
    /// cancelled before that merge. The next pass must still make it, though the second chat
    /// names no changed address and the first already carries the corrected hash
    /// (contacts-person#3's review, probe 2).
    // Revert-check: `owedUnificationAddresses.record(...)` in `finishContactUnification` (the
    // next pass reads only the chat naming the alias, and the pair stays apart).
    func testUnify_aMergeACancelledFinishLeft_isMadeByTheNextPass() async throws {
        let alias = "zz.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, alias]).build(in: context)
        let split = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.carol, alias]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        addConversationParticipant(email: Self.carol, to: split)
        addConversationParticipant(email: alias, to: split)
        try addMessage(id: "to-alias-1", date: Date(timeIntervalSince1970: 100), from: Self.carol, to: [alias], in: split)
        try seedChat(with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-1"], startingAt: 300)
        try context.save()
        let service = makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, alias],
            appliedAccountAddresses: applied,
            owedAddresses: makeOwedAddresses()
        )
        let passContext = coreDataStack.newBackgroundContext()
        let prepared = await service.readContactsForUnification(in: passContext)
        let followUp = await service.unifyConversationsByContactIfNeeded(in: passContext, prepared: prepared)
        let testStack: TestCoreDataStack = stack
        let finish = Task {
            await service.finishContactUnification(followUp, in: testStack.newBackgroundContext())
        }
        finish.cancel()
        await finish.value
        XCTAssertEqual(try fetchConversationStates().count, 2, "Precondition: the cancelled finish merged nothing")

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.messageIDs, ["to-alias-1", "carol-1"])
    }

    /// A merge whose save fails commits nothing and records nothing as applied: its component
    /// is left for the next pass.
    // Revert-check: `unfinishedAddresses.formUnion(merge.rowAddresses)` and `isFinished =
    // false` in `finishContactUnification`'s `.failed` case (as `break`, the link is recorded
    // with the two chats apart).
    func testFinish_aMergeWhoseSaveFails_recordsNothingAsApplied() async throws {
        try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        let owed = makeOwedAddresses()
        let service = makeService(
            contacts: contacts,
            owedAddresses: owed,
            saveCleanupHold: { _ in throw CocoaError(.coreData) }
        )

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(try fetchConversationStates().count, 2)
        XCTAssertTrue(contacts.appliedToConversations().isEmpty)
        XCTAssertEqual(owed.addresses(), [Self.work, Self.home])
    }

    /// A chat a chat-preview retry comes to anchor between the repair's hold and the merge's
    /// is left alone by the merge's hold, which reads the anchors again.
    // Revert-check: the anchors read in `stageMerge` (as none, the anchored chat is merged).
    func testFinish_aChatAChatPreviewRetryAnchorsBetweenTheHolds_isNotMerged() async throws {
        let workChat = try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let service = makeService(contacts: makeContacts(cards: [[Self.work, Self.home]]))
        let passContext = coreDataStack.newBackgroundContext()
        let prepared = await service.readContactsForUnification(in: passContext)
        let followUp = await service.unifyConversationsByContactIfNeeded(in: passContext, prepared: prepared)
        XCTAssertEqual(followUp?.repair.deferredMerges.count, 1, "Precondition: a merge is owed")

        anchorByAChatPreviewRetry(workChat)
        await service.finishContactUnification(followUp, in: passContext)

        XCTAssertEqual(try fetchConversationStates().count, 2)
    }

    /// The merge's hold moves the pending actions that name the chat it deletes onto the one
    /// it keeps, so a queued action finds its conversation after the merge.
    // Revert-check: the retarget (`action.conversationId = winner.id`) in `stageMerge` (the
    // action still names the deleted chat).
    func testFinish_aPendingActionOnTheMergedAwayChat_followsItIntoTheKeptOne() async throws {
        let workChat = try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        let homeChat = try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1", "home-2"], startingAt: 300)
        let action = PendingActionBuilder().build(in: context)
        action.conversationId = workChat.id
        let homeChatID = homeChat.id
        try context.save()
        let actionID = action.objectID
        let service = makeService(contacts: makeContacts(cards: [[Self.work, Self.home]]))

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(try fetchConversationStates().count, 1, "Precondition: the work chat was merged into the home chat")
        context.refreshAllObjects()
        let stored = try XCTUnwrap(context.existingObject(with: actionID) as? PendingAction)
        XCTAssertEqual(stored.conversationId, homeChatID)
    }

    /// The conversations the pass's scoped read asked for (`SELF IN` the conversations that
    /// name a changed address, with their rows prefetched).
    private static func conversationsNamedByScopedReads(in context: FetchRecordingContext) -> Set<NSManagedObjectID> {
        Set(context.executedRequests
            .filter { ($0.relationshipKeyPathsForPrefetching ?? []).contains("participants") }
            .flatMap { request -> [NSManagedObjectID] in
                guard let comparison = request.predicate as? NSComparisonPredicate,
                      comparison.predicateOperatorType == .in else {
                    return []
                }
                let value = comparison.rightExpression.constantValue
                if let ids = value as? Set<NSManagedObjectID> { return Array(ids) }
                return value as? [NSManagedObjectID] ?? []
            })
    }

    /// An anchored chat that holds both of the person's addresses takes the
    /// shared hash, and nothing else about it is written: a send in flight
    /// keeps the rows it was addressed from.
    ///
    /// Revert-check: `needsRepair(of:)` setting
    /// `isBlockedByProtectedConversation` in
    /// `fixAndMergeIncorrectParticipantHashes`. Reported as completed, the
    /// links are recorded as applied, the pass does not come back once the
    /// send is done, and the chat goes on showing the person once for each
    /// address.
    func testUnify_anchoredChatHoldingBothAddresses_keepsItsRowsUntilReleased() async throws {
        let chat = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.work, Self.home]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        chat.conversationType = .group
        addConversationParticipant(email: Self.work, to: chat)
        addConversationParticipant(email: Self.home, to: chat)
        try addMessage(
            id: "both-1", date: Date(timeIntervalSince1970: 100),
            from: Self.work, to: [Self.me], cc: [Self.home], in: chat
        )
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = UUID().uuidString
        record.createdAt = Date()
        record.conversationId = chat.id
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        let service = makeService(contacts: contacts)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        var state = try XCTUnwrap(try fetchConversationStates().first)
        XCTAssertEqual(state.participantHash, Self.hashHome)
        XCTAssertEqual(state.participantEmails, [Self.work, Self.home])
        XCTAssertEqual(state.typeRaw, ConversationType.group.rawValue)
        XCTAssertTrue(contacts.appliedToConversations().isEmpty)

        context.delete(record)
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        state = try XCTUnwrap(try fetchConversationStates().first)
        XCTAssertEqual(state.participantHash, Self.hashHome)
        XCTAssertEqual(state.participantEmails, [Self.home])
        XCTAssertEqual(state.typeRaw, ConversationType.oneToOne.rawValue)
        XCTAssertEqual(contacts.appliedToConversations(), Self.oneCard)
    }

    /// A card that linked one of Alex's addresses to Bob is corrected while Bob's chat holds
    /// a reply kept as "Not sent" and a chat-preview pass has deferred the chat for it: the
    /// address goes onto Alex's own card. While the two were linked, Alex's address stood for
    /// Bob in a hash (it sorts first), so Bob's chat is on the hash Alex's card now gives
    /// Alex. Left there by the anchor, it is the chat the router finds for Alex's mail, even
    /// from an address that was never on Bob's card, and Bob's own next mail opens a second
    /// chat beside it. The record, and so the anchor, lasts as long as the reply is kept
    /// (architecture review 2026-11, contacts-person#3's near-miss).
    ///
    /// Revert-check: the in-place hash write's reach to a chat a chat-preview retry anchors in
    /// `repairParticipantHashes` (with `!isAnchoredByChatPreviewRetry` put back in its
    /// condition, as on main before this test, Alex's mail is routed into Bob's chat and
    /// Bob's opens a second chat).
    func testUnify_cardCorrectedWhileAChatPreviewRetryAnchorsTheChat_routesEachPersonsMailToTheirOwnChat() async throws {
        let alexA = "alex@a.example"
        let alexC = "alex@c.example"
        let bob = "bob@b.example"
        let wronglyLinked = ContactLinkedAddresses(contactAddressLists: [[alexA, bob]])
        let bobChat = try seedChat(
            with: bob,
            hash: makeParticipantSetIdentity(
                normalizedEmails: [bob], myAliases: [Self.me], contactLinks: wronglyLinked
            ).participantHash,
            messageIDs: ["bob-1"],
            startingAt: 100
        )
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = UUID().uuidString
        record.createdAt = Date()
        record.conversationId = bobChat.id
        try context.save()
        let bobChatObjectID = bobChat.objectID
        anchorByAChatPreviewRetry(bobChat)
        let contacts = makeContacts(cards: [[alexA, alexC]])
        contacts.markAppliedToConversations(wronglyLinked)

        await makeService(contacts: contacts)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(contacts.snapshot(), ContactLinkedAddresses(contactAddressLists: [[alexA, alexC]]))
        let router = MessageConversationRouter(
            conversationManager: ConversationManager(
                currentUserEmail: { Self.me },
                contactLinks: { contacts.snapshot() }
            )
        )
        let alexsMail = try await router.resolveConversationObjectID(
            for: Self.incomingMessage(id: "alex-new", from: alexC),
            myAliases: [Self.me],
            in: coreDataStack.newBackgroundContext()
        )
        XCTAssertNotEqual(alexsMail, bobChatObjectID, "Alex's mail is not routed into Bob's chat")
        let bobsMail = try await router.resolveConversationObjectID(
            for: Self.incomingMessage(id: "bob-new", from: bob),
            myAliases: [Self.me],
            in: coreDataStack.newBackgroundContext()
        )
        XCTAssertEqual(bobsMail, bobChatObjectID, "Bob's mail still finds his chat")
        let bobState = try XCTUnwrap(try fetchConversationStates().first { $0.messageIDs.contains("bob-1") })
        XCTAssertEqual(bobState.messageIDs, ["bob-1"], "The anchored chat keeps its messages")
        XCTAssertEqual(bobState.participantEmails, [bob])
    }

    /// A chat a chat-preview retry anchors takes the new hash in place, as a send's or a
    /// draft's anchor does, and keeps its rows and messages: the retry finds a conversation
    /// that still exists by its ID, so it still reaches the chat's rows after the hash moved,
    /// and the router's hash for the person's mail finds it (architecture review 2026-11,
    /// contacts-person#3's near-miss). The retry is asked with the entry the checkpoint holds,
    /// whose recorded hash is the old one, through its own derive step
    /// (`deriveDeferredRetryBatch`, which reads the scope through `retryScope`).
    ///
    /// Revert-check (one at a time): the in-place hash write's reach to a chat a chat-preview
    /// retry anchors in `repairParticipantHashes` (with `!isAnchoredByChatPreviewRetry` put
    /// back in its condition, the chat keeps its own address's hash); and the lookup by ID in
    /// `ChatPreviewRepair.retryScope` (found by its recorded hash instead, the chat is gone to
    /// the retry, which finds no rows).
    func testUnify_chatAnchoredByAChatPreviewRetry_takesItsHashInPlaceAndItsRetryStillFindsIt() async throws {
        let workChat = try seedChat(
            with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100
        )
        try context.save()
        let workChatID = workChat.id
        anchorByAChatPreviewRetry(workChat)
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        let service = makeService(contacts: contacts)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let state = try XCTUnwrap(try fetchConversationStates().first)
        XCTAssertEqual(state.participantHash, Self.hashHome)
        XCTAssertEqual(state.messageIDs, ["work-1"])
        XCTAssertEqual(state.participantEmails, [Self.work])
        XCTAssertEqual(contacts.appliedToConversations(), Self.oneCard)

        let deferred = ChatPreviewRepair.Checkpoint.decode(
            migrationFlags.string(forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey)
        ).deferredConversations
        XCTAssertEqual(deferred.map(\.id), [workChatID])
        XCTAssertEqual(deferred.first?.participantHash, Self.hashWork, "Precondition: the entry recorded the old hash")
        let messagesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: messagesDirectory) }
        let retry = try await ChatPreviewRepair(
            htmlContentHandler: HTMLContentHandler(messagesDirectory: messagesDirectory)
        ).deriveDeferredRetryBatch(
            in: coreDataStack.newBackgroundContext(),
            deferredConversations: deferred,
            after: nil,
            limit: 100
        )
        let entry = try XCTUnwrap(retry.retryEntries.first)
        guard case .rows(let rows, let finished) = entry.outcome else {
            return XCTFail("The retry did not reach the chat's rows: \(entry.outcome)")
        }
        XCTAssertEqual(rows.map(\.messageID), ["work-1"], "The retry finds the chat's rows by its ID")
        XCTAssertTrue(finished)
    }

    /// Two anchored chats that come to share a hash both take it, and neither
    /// can be merged into the other while both are anchored.
    ///
    /// Revert-check: the `insert(correctHash).inserted` test for an anchored
    /// conversation in `fixAndMergeIncorrectParticipantHashes`. Each chat
    /// alone has nothing left to write, so without it the links are recorded
    /// as applied and the pass never comes back to merge the two.
    func testUnify_twoAnchoredChatsOfOnePerson_areMergedOnceReleased() async throws {
        let workChat = try seedChat(
            with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100
        )
        let homeChat = try seedChat(
            with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300
        )
        let drafts = [workChat, homeChat].map { chat -> ChatReplyDraft in
            let draft = context.insertTestObject(ChatReplyDraft.self)
            draft.conversationId = chat.id
            return draft
        }
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        let service = makeService(contacts: contacts)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        var states = try fetchConversationStates()
        XCTAssertEqual(states.map(\.participantHash), [Self.hashHome, Self.hashHome])
        XCTAssertTrue(contacts.appliedToConversations().isEmpty)

        for draft in drafts {
            context.delete(draft)
        }
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.messageIDs, ["work-1", "home-1"])
        XCTAssertEqual(contacts.appliedToConversations(), Self.oneCard)
    }

    /// The anchored chat here already carries the shared hash (its address is
    /// the one that stands for the person), so the pass has nothing to write
    /// to it. It is still not done: the other chat came to share that hash and
    /// could not be merged with an anchor.
    ///
    /// Revert-check: the `correctHashesOfProtectedActiveConversations` test
    /// after the loop in `fixAndMergeIncorrectParticipantHashes`.
    func testUnify_anchoredChatAlreadyOnTheSharedHash_isNotRecordedAsApplied() async throws {
        let homeChat = try seedChat(
            with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300
        )
        let record = context.insertTestObject(OutboundSendMutationRecord.self)
        record.id = UUID().uuidString
        record.createdAt = Date()
        record.conversationId = homeChat.id
        try seedChat(with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100)
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        let service = makeService(contacts: contacts)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        var states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2)
        XCTAssertEqual(states.map(\.participantHash), [Self.hashHome, Self.hashHome])
        XCTAssertTrue(contacts.appliedToConversations().isEmpty)

        context.delete(record)
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.messageIDs, ["work-1", "home-1"])
        XCTAssertEqual(contacts.appliedToConversations(), Self.oneCard)
    }

    /// A saved reply draft anchors its chat for as long as the draft is kept,
    /// which can be weeks. The router hashes with the adopted links from the
    /// moment they are adopted, so an anchored chat left on the hash of its
    /// own address stops receiving the person's mail: the next message from
    /// that very address opens a second chat beside it.
    ///
    /// Revert-check: the `conv.participantHash = correctHash` write for an
    /// anchored conversation in `fixAndMergeIncorrectParticipantHashes`.
    /// Without it the chat keeps `hashWork`, the router asks for `hashHome`,
    /// and a second chat is made.
    func testUnify_chatHoldingASavedReplyDraft_takesTheSharedHashInPlaceSoItsMailStillFindsIt() async throws {
        let workChat = try seedChat(
            with: Self.work, hash: Self.hashWork, messageIDs: ["work-1"], startingAt: 100
        )
        let draft = context.insertTestObject(ChatReplyDraft.self)
        draft.conversationId = workChat.id
        try context.save()
        let workChatObjectID = workChat.objectID
        let contacts = makeContacts(cards: [[Self.work, Self.home]])

        await makeService(contacts: contacts)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let anchored = try XCTUnwrap(try fetchConversationStates().first)
        XCTAssertEqual(anchored.participantHash, Self.hashHome)
        XCTAssertEqual(anchored.participantEmails, [Self.work], "Its rows are not touched while it is anchored")
        XCTAssertEqual(anchored.messageIDs, ["work-1"])
        XCTAssertEqual(
            contacts.appliedToConversations(), Self.oneCard,
            "Nothing is left to do for it: no row to fold and no chat to merge"
        )

        let manager = ConversationManager(currentUserEmail: { Self.me })
        for sender in [Self.work, Self.home] {
            let identity = makeConversationIdentity(
                from: [
                    MessageHeader(name: "From", value: sender),
                    MessageHeader(name: "To", value: Self.me)
                ],
                myAliases: [Self.me],
                contactLinks: contacts.snapshot()
            )
            let routed = try await manager.findOrCreateConversationObjectID(
                for: identity,
                in: coreDataStack.newBackgroundContext()
            )
            XCTAssertEqual(routed, workChatObjectID, sender)
        }
        XCTAssertEqual(try fetchConversationStates().count, 1, "No second chat was opened beside the draft's")
    }

    // MARK: - Unlinking

    /// When the card stops listing an address, the chat keeps the messages it
    /// has: this pass moves conversations, not messages. The chat goes back to
    /// the hash of its own row, so mail from the other address opens a chat of
    /// its own again.
    func testUnify_cardStopsLinkingTheAddresses_keepsTheChatAndReturnsItToItsOwnHash() async throws {
        let workChat = try seedChat(
            with: Self.work, hash: Self.hashWork, messageIDs: ["work-1", "work-2"], startingAt: 100
        )
        let workChatID = workChat.id
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let addressBook = AddressBookStub(cards: [[Self.work, Self.home]])
        let contacts = makeContacts(addressBook: addressBook)
        let service = makeService(contacts: contacts)
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertEqual(try fetchConversationStates().first?.participantHash, Self.hashHome)

        addressBook.cards = [[Self.work]]
        contacts.markContactsChanged()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.id, workChatID)
        XCTAssertEqual(states.first?.participantHash, Self.hashWork)
        XCTAssertEqual(states.first?.messageIDs, ["work-1", "work-2", "home-1"])
        XCTAssertTrue(contacts.appliedToConversations().isEmpty)
        XCTAssertTrue(contacts.snapshot().isEmpty)
    }

    /// Contacts access the user turns off unlinks as an edited card does, and
    /// with no change in Contacts to report it: the next cleanup gives the
    /// chat its own hash back and nothing of the links is kept, applied map
    /// included.
    ///
    /// Revert-check: the `access == .withdrawn` branch at the top of
    /// `ContactLinkedAddressStore.adopt`. Without it the pass sees
    /// the adopted links unchanged and returns at its first comparison.
    func testUnify_contactsAccessWithdrawn_returnsTheChatToItsOwnHashAndKeepsNoLinks() async throws {
        let workChat = try seedChat(
            with: Self.work, hash: Self.hashWork, messageIDs: ["work-1", "work-2"], startingAt: 100
        )
        let workChatID = workChat.id
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let addressBook = AddressBookStub(cards: [[Self.work, Self.home]])
        let contacts = makeContacts(addressBook: addressBook)
        let service = makeService(contacts: contacts)
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertEqual(contacts.appliedToConversations(), Self.oneCard)

        addressBook.authorization = .denied
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.id, workChatID)
        XCTAssertEqual(states.first?.participantHash, Self.hashWork)
        XCTAssertEqual(states.first?.messageIDs, ["work-1", "work-2", "home-1"], "What was merged stays merged")
        XCTAssertTrue(contacts.snapshot().isEmpty)
        XCTAssertTrue(contacts.appliedToConversations().isEmpty)
        XCTAssertEqual(addressBook.readCount, 1, "Nothing is read without access")
    }

    // MARK: - The user's own addresses

    /// The user's own addresses Contacts add are adopted by the same pass and brought
    /// onto the stored conversations the same way. A chat naming an address that left
    /// the set gets the hash the router now makes: here a card of its own appears for
    /// the user's second address, which no longer counts as the user's
    /// (`SelfContactCards`), and the chat that named it beside Carol counts it again.
    /// The links stay the same throughout, so only the self change moves the chat.
    ///
    /// Revert-check: `.union(selfChange.changedAddresses)` in
    /// `DataCleanupService.unifyConversationsByContactIfNeeded` (the second pass then
    /// has nothing in scope and the chat keeps the hash without the address).
    func testUnify_selfAddressLeavesTheSet_rehashesTheChatsThatNameIt() async throws {
        let icloud = "me@icloud.example"
        _ = AccountBuilder().withEmail(Self.me).build(in: context)
        let chat = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.carol, icloud]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        addConversationParticipant(email: Self.carol, to: chat)
        addConversationParticipant(email: icloud, to: chat)
        try addMessage(id: "group-1", date: Date(timeIntervalSince1970: 100), from: Self.carol, to: [Self.me, icloud], in: chat)
        try context.save()
        let addressBook = AddressBookStub(cards: [[Self.me, icloud]])
        let contacts = makeContacts(addressBook: addressBook)
        let service = makeService(contacts: contacts, aliasesFromContacts: true)

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertEqual(contacts.selfAddressesSnapshot(forKnown: [Self.me]), [Self.me, icloud])
        XCTAssertEqual(contacts.appliedSelfAddresses(forKnown: [Self.me]), [Self.me, icloud])
        XCTAssertEqual(
            try fetchConversationStates().first?.participantHash,
            calculateParticipantHash(from: [Self.carol]),
            "The first pass brings the chat onto the adopted set"
        )

        addressBook.cards = [[Self.me, icloud], [icloud]]
        contacts.markContactsChanged()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(contacts.selfAddressesSnapshot(forKnown: [Self.me]), [])
        XCTAssertEqual(contacts.appliedSelfAddresses(forKnown: [Self.me]), [])
        XCTAssertEqual(
            try fetchConversationStates().first?.participantHash,
            calculateParticipantHash(from: [Self.carol, icloud])
        )
    }

    /// Until a self set was first recorded, the stored conversations were hashed with
    /// the rule before it: every address of a card listing the account's address. The
    /// first pass brings a chat naming an address that rule took as the user's, and
    /// the new one does not, onto the new hash.
    ///
    /// Revert-check: the `legacyOfLastRead` branch of
    /// `DataCleanupService.SelfAddressChange` (with nothing recorded and no legacy set,
    /// the pass waits).
    func testUnify_firstPassAfterTheSwitch_rehashesChatsTheOldRuleHashedWithoutAnAddress() {
        let change = DataCleanupService.SelfAddressChange(
            applied: nil,
            routedBefore: [],
            current: [Self.me],
            knownAddresses: [Self.me],
            legacyOfLastRead: [Self.me, "partner@example.com"]
        )
        XCTAssertTrue(change.needsPass)
        XCTAssertTrue(change.isRecordable)
        XCTAssertEqual(change.changedAddresses, [Self.me, "partner@example.com"])

        let waiting = DataCleanupService.SelfAddressChange(
            applied: nil,
            routedBefore: [],
            current: [],
            knownAddresses: [Self.me],
            legacyOfLastRead: nil
        )
        XCTAssertFalse(waiting.needsPass)
        XCTAssertFalse(waiting.isRecordable)
    }

    /// Before a run routes mail the adoption runs with the addresses the caller passes:
    /// the initial sync has them before its Account row is saved, and the mail it
    /// stores must be routed with what Contacts say for them.
    ///
    /// Revert-check: the `knownAddresses` branch of
    /// `DataCleanupService.unifyConversationsByContactIfNeeded` (read the row, which
    /// is not there).
    func testAdoptContactsBeforeRouting_withPassedAddresses_adoptsWithoutAnAccountRow() async {
        let icloud = "me@icloud.example"
        let contacts = makeContacts(cards: [[Self.me, icloud]])
        let service = makeService(contacts: contacts, aliasesFromContacts: true)

        await service.adoptContactsBeforeRouting(knownAddresses: [Self.me])

        XCTAssertEqual(contacts.selfAddressesSnapshot(forKnown: [Self.me]), [Self.me, icloud])
    }

    /// Both orchestrators adopt before the run's aliases are read, which is before any
    /// mail is routed. Pinned from source: a run in a test uses the shared store, which
    /// holds nothing.
    ///
    /// Revert-check: either `adoptContactsBeforeRouting` call.
    func testOrchestrators_adoptBeforeTheirAliasesAreRead() throws {
        let incremental = try repositorySource("esc-chatmail/Services/Sync/IncrementalSyncOrchestrator.swift")
        let incrementalAdopt = try XCTUnwrap(incremental.range(of: "await dataCleanupService.adoptContactsBeforeRouting("))
        let incrementalAliases = try XCTUnwrap(incremental.range(of: "myAliases = await AliasManager.shared.getAliases(from: context)"))
        XCTAssertLessThan(incrementalAdopt.lowerBound, incrementalAliases.lowerBound)

        let initial = try repositorySource("esc-chatmail/Services/Sync/InitialSyncOrchestrator.swift")
        let initialAdopt = try XCTUnwrap(initial.range(of: "await dataCleanupService.adoptContactsBeforeRouting(knownAddresses: accountAddresses)"))
        let initialAliases = try XCTUnwrap(initial.range(of: "myAliases = await AliasManager.shared.setAliases(accountAddresses)"))
        XCTAssertLessThan(initialAdopt.lowerBound, initialAliases.lowerBound)
    }

    /// A failed read of the account's addresses is never "none": the pass decides and
    /// records nothing, so the account's applied record is not replaced by one for no
    /// addresses.
    ///
    /// Revert-check: the `else { return false }` after `accountAddresses(in:)` in
    /// `DataCleanupService.unifyConversationsByContactIfNeeded` (and read a failure as
    /// empty, as `try?` did).
    func testUnify_accountReadFails_decidesAndRecordsNothing() async throws {
        _ = AccountBuilder().withEmail(Self.me).build(in: context)
        try context.save()
        let contacts = makeContacts(cards: [[Self.me, "me@icloud.example"]])
        contacts.markSelfAddressesApplied([Self.me, "me@old.example"], knownAddresses: [Self.me])
        let failing = EntityFetchFailingContext(
            failingEntityName: "Account",
            coordinator: try XCTUnwrap(stack.persistentContainer.persistentStoreCoordinator as NSPersistentStoreCoordinator?)
        )

        let repaired = await makeService(contacts: contacts, aliasesFromContacts: true)
            .unifyConversationsByContactIfNeeded(in: failing)

        XCTAssertFalse(repaired)
        XCTAssertEqual(contacts.appliedSelfAddresses(forKnown: [Self.me]), [Self.me, "me@old.example"])
        XCTAssertEqual(contacts.selfAddressesSnapshot(forKnown: [Self.me]), [], "Nothing adopted")
    }

    /// Once a set is recorded, the old rule's set says nothing about the stored
    /// conversations: with nothing changed, the pass has nothing to do, even where the
    /// old rule's note-to-self key differs from the current one (round 4 of PR 481).
    ///
    /// Revert-check: `applied ?? legacyOfLastRead` in the note-to-self key block of
    /// `DataCleanupService.SelfAddressChange` (list `legacyOfLastRead` always).
    func testSelfAddressChange_steadyState_needsNoPassWhateverTheOldRuleSaid() {
        let current: Set<String> = [Self.me, "zz.me@old.example"]
        let change = DataCleanupService.SelfAddressChange(
            applied: current,
            routedBefore: current,
            current: current,
            knownAddresses: [Self.me],
            legacyOfLastRead: [Self.me, "zz.me@old.example", "a.me@icloud.example"]
        )

        XCTAssertFalse(change.needsPass)
        XCTAssertEqual(change.changedAddresses, [])
    }

    /// After a switch of accounts the router hashed with nothing from Contacts until
    /// this pass adopted the new account's set; the applied set, if any, is another
    /// account's. What the router used until now is in scope too.
    ///
    /// Revert-check: `routedBefore.symmetricDifference(current)` in
    /// `DataCleanupService.SelfAddressChange` (start from an empty set).
    func testSelfAddressChange_whatTheRouterUsedUntilNow_isInScope() {
        let change = DataCleanupService.SelfAddressChange(
            applied: ["b@y.example", "a@x.example", "c@icloud.example"],
            routedBefore: [],
            current: ["b@y.example", "a@x.example", "c@icloud.example"],
            knownAddresses: ["b@y.example"],
            legacyOfLastRead: nil
        )

        XCTAssertTrue(change.needsPass)
        XCTAssertTrue(change.changedAddresses.isSuperset(of: ["a@x.example", "c@icloud.example"]))
    }

    /// A note-to-self chat is keyed on the first of the user's addresses in sorted
    /// order, and its one row is that address. An address the cards add that sorts
    /// before it moves the key, so the chat naming the old key is given the new one,
    /// though its row is not an address that changed.
    ///
    /// Revert-check: the note-to-self key block of `DataCleanupService.SelfAddressChange`.
    func testUnify_selfAddressThatSortsFirst_movesTheNoteToSelfChat() async throws {
        let first = "a.me@icloud.example"
        _ = AccountBuilder().withEmail(Self.me).build(in: context)
        let notes = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.me]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        addConversationParticipant(email: Self.me, to: notes)
        try addMessage(id: "note-1", date: Date(timeIntervalSince1970: 100), from: Self.me, to: [Self.me], in: notes)
        try context.save()
        // A set is adopted and applied first, so that the second pass's change is the
        // added address alone and the chat's row (the account's address) is not in it.
        // The card listing `first` counts only once the one-address card that claims
        // `first` for someone else is gone, so the links never change.
        let later = "zz.me@old.example"
        let addressBook = AddressBookStub(cards: [[Self.me, later], [Self.me, first], [first]])
        let contacts = makeContacts(addressBook: addressBook)
        let service = makeService(contacts: contacts, aliasesFromContacts: true)
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertEqual(try fetchConversationStates().first?.participantHash, calculateParticipantHash(from: [Self.me]))

        addressBook.cards = [[Self.me, later], [Self.me, first]]
        contacts.markContactsChanged()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(
            makeParticipantSetIdentity(normalizedEmails: [Self.me], myAliases: [Self.me, later, first]).participantHash,
            calculateParticipantHash(from: [first]),
            "The router's key for note-to-self"
        )
        XCTAssertEqual(try fetchConversationStates().first?.participantHash, calculateParticipantHash(from: [first]))
    }

    // MARK: - The account's own addresses

    /// A send-as address added in Gmail is the user's from the run that fetched it, so
    /// every conversation whose rows name it takes the hash without it: an archived one
    /// too, which keeps its archive and is merged with nothing, and the active pair it
    /// splits is merged. The addresses are recorded, so the next pass reads nothing.
    ///
    /// The chat naming only Carol names no changed address, so it is not in the pass's
    /// scope; it is read because the chat beside it takes its hash.
    ///
    /// Revert-check: `.union(accountChange.changedAddresses)` in
    /// `DataCleanupService.unifyConversationsByContactIfNeeded` (the pass has nothing in
    /// scope and every chat keeps its hash); `fetchActiveConversationsOnCorrectedHashes`
    /// answering nothing (the active pair stays two chats on one hash); and, for the
    /// last two assertions, `appliedAccountAddresses.markApplied(known)` (the second
    /// pass runs again).
    func testUnify_sendAsAddressAdded_rehashesTheChatsThatNameIt_andRecordsTheAddresses() async throws {
        let alias = "zz.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, alias]).build(in: context)
        let hashCarolAndAlias = calculateParticipantHash(from: [Self.carol, alias])
        let archivedDate = Date(timeIntervalSince1970: 50)
        let archived = ConversationBuilder()
            .withParticipantHash(hashCarolAndAlias)
            .withLastMessageDate(Date(timeIntervalSince1970: 10))
            .archivedOn(archivedDate)
            .setHidden()
            .hasInboxMessages(false)
            .build(in: context)
        let archivedID = archived.id
        addConversationParticipant(email: Self.carol, to: archived)
        addConversationParticipant(email: alias, to: archived)
        try addMessage(
            id: "old-1", date: Date(timeIntervalSince1970: 10),
            from: Self.carol, to: [alias], labels: [], in: archived
        )
        let split = ConversationBuilder()
            .withParticipantHash(hashCarolAndAlias)
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        addConversationParticipant(email: Self.carol, to: split)
        addConversationParticipant(email: alias, to: split)
        try addMessage(id: "to-alias-1", date: Date(timeIntervalSince1970: 100), from: Self.carol, to: [alias], in: split)
        try seedChat(with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-1"], startingAt: 300)
        try context.save()
        let aliasReads = CallCounter()
        let service = makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, alias],
            aliasReads: aliasReads,
            appliedAccountAddresses: applied
        )

        let repaired = await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertTrue(repaired)
        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2, "The active pair is merged, and the archived chat is merged with nothing")
        let archivedState = try XCTUnwrap(states.first { $0.id == archivedID })
        XCTAssertEqual(archivedState.participantHash, Self.hashCarol)
        XCTAssertEqual(archivedState.archivedAt, archivedDate)
        let active = try XCTUnwrap(states.first { $0.id != archivedID })
        XCTAssertEqual(active.participantHash, Self.hashCarol)
        XCTAssertEqual(active.messageIDs, ["to-alias-1", "carol-1"])
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me, alias])

        let readsAfterFirstPass = aliasReads.count
        let repairedAgain = await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertFalse(repairedAgain)
        XCTAssertEqual(aliasReads.count, readsAfterFirstPass, "Nothing changed, so the second pass reads nothing")
    }

    /// A send-as address Gmail no longer lists is no longer the user's, so a conversation
    /// whose rows name it is given the hash with it. Its messages stay where they are.
    ///
    /// Revert-check: `applied.symmetricDifference(current)` in
    /// `DataCleanupService.AccountAddressChange` (written as `current.subtracting(applied)`,
    /// the removed address is in no scope).
    func testUnify_sendAsAddressRemoved_rehashesTheChatsThatNameIt() async throws {
        let alias = "zz.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: [Self.me, alias])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me]).build(in: context)
        let chat = ConversationBuilder()
            .withParticipantHash(Self.hashCarol)
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        addConversationParticipant(email: Self.carol, to: chat)
        addConversationParticipant(email: alias, to: chat)
        try addMessage(id: "to-alias-1", date: Date(timeIntervalSince1970: 100), from: Self.carol, to: [alias], in: chat)
        try context.save()

        await makeService(contacts: makeContacts(cards: nil), appliedAccountAddresses: applied)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        let state = try XCTUnwrap(try fetchConversationStates().first)
        XCTAssertEqual(state.participantHash, calculateParticipantHash(from: [Self.carol, alias]))
        XCTAssertEqual(state.messageIDs, ["to-alias-1"])
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me])
    }

    /// A note-to-self chat is keyed on the first of the user's addresses in sorted
    /// order, and its one row is that address. A send-as address added that sorts
    /// before it moves the key, so the chat naming the old key is given the new one,
    /// though its row is not the address that changed.
    ///
    /// Revert-check: `changed.insert(keyBefore)` in the moved-key loop of
    /// `DataCleanupService.AccountAddressChange` (the chat's row is then in no scope).
    func testUnify_sendAsAddressThatSortsFirst_movesTheNoteToSelfChat() async throws {
        let first = "a.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, first]).build(in: context)
        let notes = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.me]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        addConversationParticipant(email: Self.me, to: notes)
        try addMessage(id: "note-1", date: Date(timeIntervalSince1970: 100), from: Self.me, to: [Self.me], in: notes)
        try context.save()

        await makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, first],
            appliedAccountAddresses: applied
        )
        .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(
            makeParticipantSetIdentity(normalizedEmails: [Self.me], myAliases: [Self.me, first]).participantHash,
            calculateParticipantHash(from: [first]),
            "The router's key for note-to-self"
        )
        XCTAssertEqual(try fetchConversationStates().first?.participantHash, calculateParticipantHash(from: [first]))
    }

    /// With nothing recorded for the account (a store this build has not yet passed
    /// over, or the first sign-in after a sign-out removed the record), any of its
    /// addresses may be one it did not have when a conversation naming it was stored,
    /// so the first pass gives every conversation naming one its hash again, once, and
    /// records the addresses.
    ///
    /// Revert-check: the `guard let applied else` branch of
    /// `DataCleanupService.AccountAddressChange` (scoping nothing there, the chat keeps
    /// its old hash and nothing is recorded).
    func testUnify_noAddressesRecorded_rehashesTheChatsNamingAnyOfThemOnce() async throws {
        let alias = "zz.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: nil)
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, alias]).build(in: context)
        let archived = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.carol, alias]))
            .withLastMessageDate(Date(timeIntervalSince1970: 10))
            .archivedOn(Date(timeIntervalSince1970: 50))
            .setHidden()
            .hasInboxMessages(false)
            .build(in: context)
        addConversationParticipant(email: Self.carol, to: archived)
        addConversationParticipant(email: alias, to: archived)
        try addMessage(
            id: "old-1", date: Date(timeIntervalSince1970: 10),
            from: Self.carol, to: [alias], labels: [], in: archived
        )
        try context.save()

        await makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, alias],
            appliedAccountAddresses: applied
        )
        .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(try fetchConversationStates().first?.participantHash, Self.hashCarol)
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me, alias])
    }

    /// The addresses are recorded only once the pass completed: a pass that could not
    /// run (the aliases not known yet) leaves the old record, so the next one tries
    /// again.
    ///
    /// Revert-check: `appliedAccountAddresses.markApplied(known)` inside `.completed` in
    /// `DataCleanupService.unifyConversationsByContactIfNeeded` (moved ahead of the
    /// outcome's switch, the record moves though no conversation did).
    func testUnify_passIncomplete_recordsNoAccountAddresses() async throws {
        let alias = "zz.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, alias]).build(in: context)
        try context.save()

        let repaired = await makeService(
            contacts: makeContacts(cards: nil),
            aliases: [],
            appliedAccountAddresses: applied
        )
        .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertTrue(repaired, "Positive control: the change was found and a pass was tried")
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me])
    }

    /// Both note-to-self keys are in scope only where the change moves the key: an
    /// address added that sorts after the first leaves the note-to-self chat on its
    /// hash, and putting its key in scope would read it at every such change.
    ///
    /// Revert-check: the `guard keyBefore != keyNow` in
    /// `DataCleanupService.AccountAddressChange` (every change puts the key in scope).
    func testAccountAddressChange_keyThatStays_isNotInScope_andOneThatMoves_isBothWays() {
        let after = "zz.me@alias.example"
        let first = "a.me@alias.example"

        XCTAssertEqual(
            DataCleanupService.AccountAddressChange(
                applied: [Self.me], current: [Self.me, after], contactSelfSets: [[]]
            ).changedAddresses,
            [after]
        )
        XCTAssertEqual(
            DataCleanupService.AccountAddressChange(
                applied: [Self.me], current: [Self.me, first], contactSelfSets: [[]]
            ).changedAddresses,
            [first, Self.me]
        )
    }

    /// After a pass an anchored conversation kept from finishing, each address that
    /// conversation names keeps what was recorded for it, and every other address is
    /// recorded as it is now. So the next pass takes up exactly the changed addresses
    /// the unfinished conversation names: one added, and one removed.
    ///
    /// Revert-check: `.union((recorded ?? []).intersection(unfinished))` in
    /// `DataCleanupService.AccountAddressChange.addressesApplied` (the removed address
    /// would be recorded as gone, which no later pass takes up, so nothing is recorded).
    func testAccountAddressChange_addressesApplied_keepsTheUnfinishedAddressesAsRecorded() {
        let removed = "old.me@alias.example"
        let added = "new.me@alias.example"
        let current: Set<String> = [Self.me, added]

        let applied = DataCleanupService.AccountAddressChange.addressesApplied(
            recorded: [Self.me, removed],
            current: current,
            unfinished: [Self.carol, removed, added],
            contactSelfSets: [[]]
        )

        XCTAssertEqual(applied, [Self.me, removed])
        XCTAssertEqual(
            DataCleanupService.AccountAddressChange(
                applied: applied, current: current, contactSelfSets: [[]]
            ).changedAddresses,
            [removed, added]
        )
    }

    /// A note-to-self chat is in scope because its key moved, and its one row is the
    /// old key, which both sets hold: withholding its rows would record the current
    /// set, and no later pass would move the chat. So nothing is recorded where the next
    /// pass would not reach an unfinished conversation this one reached: here with a
    /// send-as address that sorts first, and on a first pass, where the key is an
    /// address Contacts add.
    ///
    /// Revert-check: the `guard owed.isSubset(of: nextScope)` in
    /// `DataCleanupService.AccountAddressChange.addressesApplied` (the current set is
    /// recorded in both cases).
    func testAccountAddressChange_addressesApplied_recordsNothingTheNextPassWouldNotReach() {
        let first = "a.me@alias.example"
        XCTAssertNil(DataCleanupService.AccountAddressChange.addressesApplied(
            recorded: [Self.me],
            current: [Self.me, first],
            unfinished: [Self.me],
            contactSelfSets: [[]]
        ))

        let fromContacts = "a.me@icloud.example"
        XCTAssertNil(DataCleanupService.AccountAddressChange.addressesApplied(
            recorded: nil,
            current: [Self.me],
            unfinished: [fromContacts],
            contactSelfSets: [[fromContacts]]
        ))
    }

    /// A first pass (nothing recorded, so every account address is in scope) that a
    /// saved draft keeps from finishing a conversation records every address but the
    /// ones that conversation names, and the pass that finishes once the draft goes
    /// records them all. Left unrecorded, the first pass ran again at every sync, over
    /// every conversation naming an account address, for as long as the draft was kept.
    ///
    /// Revert-check: the `markApplied` in the `.blockedByProtectedConversation` arm of
    /// `DataCleanupService.unifyConversationsByContactIfNeeded` (nothing is recorded
    /// while the draft is kept); and the `unfinishedAddresses.formUnion` for an anchored
    /// conversation that needs repair in `fixAndMergeIncorrectParticipantHashes` (every
    /// address is recorded, and once the draft goes no pass comes back to finish the
    /// chat).
    func testUnify_firstPassADraftKeepsFromFinishing_recordsAllButTheAddressesItsChatNames() async throws {
        let alias = "zz.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: nil)
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, alias]).build(in: context)
        // Carol's chat, stored while the alias was not the user's: a group of two.
        let chat = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.carol, alias]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        chat.conversationType = .group
        addConversationParticipant(email: Self.carol, to: chat)
        addConversationParticipant(email: alias, to: chat)
        try addMessage(id: "to-alias-1", date: Date(timeIntervalSince1970: 100), from: Self.carol, to: [alias], in: chat)
        let draft = context.insertTestObject(ChatReplyDraft.self)
        draft.conversationId = chat.id
        try context.save()
        let service = makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, alias],
            appliedAccountAddresses: applied
        )

        let repaired = await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertTrue(repaired)
        var state = try XCTUnwrap(try fetchConversationStates().first)
        XCTAssertEqual(state.participantHash, Self.hashCarol, "The draft's chat takes its hash in place")
        XCTAssertEqual(
            state.typeRaw, ConversationType.group.rawValue,
            "Positive control: and nothing else, so the pass did not finish it"
        )
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me])

        context.delete(draft)
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        state = try XCTUnwrap(try fetchConversationStates().first)
        XCTAssertEqual(state.typeRaw, ConversationType.oneToOne.rawValue)
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me, alias])
    }

    // MARK: - Note-to-self chats a pass could not finish

    /// A note-to-self chat a chat-preview retry anchors moves to the new key in place when
    /// a send-as address that sorts first moves the key, as a draft's anchor does, and the
    /// addresses are recorded. It kept the old key until the retry had run, and nothing
    /// could be recorded meanwhile (contacts-person#3's near-miss); the record's guard for a
    /// chat the next pass would not reach is pinned by
    /// `testAccountAddressChange_addressesApplied_recordsNothingTheNextPassWouldNotReach` and
    /// `testUnify_noteToSelfChatADraftAnchors_isMergedWithTheChatOnTheNewKeyOnceReleased`.
    ///
    /// Revert-check: the in-place hash write's reach to a chat a chat-preview retry anchors in
    /// `repairParticipantHashes` (with `!isAnchoredByChatPreviewRetry` put back in its
    /// condition, the chat keeps the old key until the retry has run).
    func testUnify_noteToSelfChatAChatPreviewRetryAnchors_takesTheNewKeyInPlace() async throws {
        try await assertNoteToSelfChatAnchoredByARetryTakesTheNewKeyInPlace(archived: false)
    }

    /// The archived note-to-self chat, which no 6-hour pass reads, so only the contact
    /// pass can move it.
    ///
    /// Revert-check: as for the active chat, the in-place hash write's reach to a chat a
    /// chat-preview retry anchors in `repairParticipantHashes`.
    func testUnify_archivedNoteToSelfChatAChatPreviewRetryAnchors_takesTheNewKeyInPlace() async throws {
        try await assertNoteToSelfChatAnchoredByARetryTakesTheNewKeyInPlace(archived: true)
    }

    /// A note-to-self chat a saved draft anchors takes the new key's hash in place, and is
    /// merged with nothing while the draft is kept: here with the chat whose one row is
    /// the address that became the user's and moved the key, which is on that hash
    /// already. The draft's chat names only the old key, so nothing is recorded, and the
    /// pass after the draft goes merges the two.
    ///
    /// Revert-check: the `unfinishedAddresses.formUnion` after the loop in
    /// `fixAndMergeIncorrectParticipantHashes`, for an active conversation on a hash an
    /// anchor holds (nothing is unfinished, the current set is recorded, and the two
    /// chats wait for the 6-hour pass); and the `guard owed.isSubset(of: nextScope)` in
    /// `DataCleanupService.AccountAddressChange.addressesApplied` (the same).
    func testUnify_noteToSelfChatADraftAnchors_isMergedWithTheChatOnTheNewKeyOnceReleased() async throws {
        let first = "a.me@alias.example"
        let newKey = calculateParticipantHash(from: [first])
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, first]).build(in: context)
        let notes = try seedNoteToSelfChat(archived: false, messageID: "note-1")
        let notesID = notes.id
        // Mail from the address before it was the user's: its chat is keyed on it,
        // which is the new note-to-self key.
        try seedChat(with: first, hash: newKey, messageIDs: ["first-1"], startingAt: 300)
        let draft = context.insertTestObject(ChatReplyDraft.self)
        draft.conversationId = notesID
        try context.save()
        let service = makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, first],
            appliedAccountAddresses: applied
        )

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        var states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2, "The draft's chat is merged with nothing")
        XCTAssertEqual(states.first { $0.id == notesID }?.participantHash, newKey, "It takes the new key in place")
        XCTAssertEqual(states.first { $0.id == notesID }?.messageIDs, ["note-1"])
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me], "Nothing recorded")

        context.delete(draft)
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.participantHash, newKey)
        XCTAssertEqual(states.first?.messageIDs, ["note-1", "first-1"])
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me, first])
    }

    /// Two chats that become note-to-self, each with a saved draft, both take the new
    /// key's hash in place, and neither can be merged into the other while both are
    /// anchored. Both are unfinished, so the record keeps both addresses as they were,
    /// and the pass after the drafts go merges the two.
    ///
    /// Revert-check: the `unfinishedAddresses.formUnion` for two anchors on one hash in
    /// `fixAndMergeIncorrectParticipantHashes` (nothing is unfinished, the current set is
    /// recorded, and the two chats wait for the 6-hour pass).
    func testUnify_twoChatsThatBecomeNoteToSelfWithDrafts_areMergedOnceReleased() async throws {
        let first = "a.me@alias.example"
        let newKey = calculateParticipantHash(from: [first])
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, first]).build(in: context)
        let notes = try seedNoteToSelfChat(archived: false, messageID: "note-1")
        let firstChat = try seedChat(with: first, hash: newKey, messageIDs: ["first-1"], startingAt: 300)
        firstChat.conversationType = .oneToOne
        var drafts: [ChatReplyDraft] = []
        for chat in [notes, firstChat] {
            let draft = context.insertTestObject(ChatReplyDraft.self)
            draft.conversationId = chat.id
            drafts.append(draft)
        }
        try context.save()
        let service = makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, first],
            appliedAccountAddresses: applied
        )

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        var states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2, "Neither anchored chat is merged into the other")
        XCTAssertEqual(Set(states.map(\.participantHash)), [newKey], "Positive control: both take the new key")
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me])

        for draft in drafts {
            context.delete(draft)
        }
        try context.save()
        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.messageIDs, ["note-1", "first-1"])
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me, first])
    }

    private func assertNoteToSelfChatAnchoredByARetryTakesTheNewKeyInPlace(
        archived: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let first = "a.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, first]).build(in: context)
        let notes = try seedNoteToSelfChat(archived: archived, messageID: "note-1")
        try context.save()
        anchorByAChatPreviewRetry(notes)
        let service = makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, first],
            appliedAccountAddresses: applied
        )

        let repaired = await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertTrue(repaired, file: file, line: line)
        let state = try XCTUnwrap(try fetchConversationStates().first, file: file, line: line)
        XCTAssertEqual(state.participantHash, calculateParticipantHash(from: [first]), file: file, line: line)
        XCTAssertEqual(state.messageIDs, ["note-1"], file: file, line: line)
        XCTAssertEqual(state.archivedAt != nil, archived, "It keeps its archive state", file: file, line: line)
        XCTAssertEqual(applied.addresses(forKnown: [Self.me]), [Self.me, first], file: file, line: line)
    }

    /// The note-to-self chat as stored before a send-as address that sorts first was
    /// added: keyed on `me`, its one row `me`.
    private func seedNoteToSelfChat(archived: Bool, messageID: String) throws -> Conversation {
        let builder = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.me]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
        let chat = archived
            ? builder.archivedOn(Date(timeIntervalSince1970: 150)).setHidden().hasInboxMessages(false).build(in: context)
            : builder.visible().build(in: context)
        chat.conversationType = .oneToOne
        addConversationParticipant(email: Self.me, to: chat)
        try addMessage(
            id: messageID, date: Date(timeIntervalSince1970: 100),
            from: Self.me, to: [Self.me], labels: archived ? [] : nil, in: chat
        )
        return chat
    }

    // MARK: - Conversations read beside the scope

    /// The widened read is the Contacts path's too: an address a card makes the user's
    /// moves the chat that named it beside Carol onto Carol's own chat's hash, and that
    /// chat, which names no changed address, is read beside it and the two are merged.
    ///
    /// Revert-check: `fetchActiveConversationsOnCorrectedHashes` answering nothing (the
    /// two stay active on one hash until the 6-hour pass).
    func testUnify_selfAddressAdded_mergesTheChatItSplitFromThePersonsOwnChat() async throws {
        let icloud = "me@icloud.example"
        _ = AccountBuilder().withEmail(Self.me).build(in: context)
        let split = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.carol, icloud]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        addConversationParticipant(email: Self.carol, to: split)
        addConversationParticipant(email: icloud, to: split)
        try addMessage(id: "to-icloud-1", date: Date(timeIntervalSince1970: 100), from: Self.carol, to: [icloud], in: split)
        try seedChat(with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-1"], startingAt: 300)
        try context.save()
        let contacts = makeContacts(addressBook: AddressBookStub(cards: [[Self.me, icloud]]))

        await makeService(contacts: contacts, aliasesFromContacts: true)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(contacts.selfAddressesSnapshot(forKnown: [Self.me]), [Self.me, icloud], "Positive control")
        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.participantHash, Self.hashCarol)
        XCTAssertEqual(states.first?.messageIDs, ["to-icloud-1", "carol-1"])
    }

    /// A chat read beside the scope keeps every protection: one a saved draft anchors
    /// is merged with nothing while the draft is kept. It names no changed address, so
    /// the addresses are still recorded, and once the draft goes the pair waits for the
    /// 6-hour pass, which merges them: the same end state as before the widened read.
    ///
    /// Revert-check: the anchor test (`pendingSendConversationIds.contains(conv.id)`) in
    /// `fixAndMergeIncorrectParticipantHashes` (the draft's chat is merged away while the
    /// draft still names it).
    func testUnify_chatReadBesideTheScopeWithADraft_isMergedByMaintenanceOnceReleased() async throws {
        let alias = "zz.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, alias]).build(in: context)
        let split = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.carol, alias]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        addConversationParticipant(email: Self.carol, to: split)
        addConversationParticipant(email: alias, to: split)
        try addMessage(id: "to-alias-1", date: Date(timeIntervalSince1970: 100), from: Self.carol, to: [alias], in: split)
        let carolChat = try seedChat(with: Self.carol, hash: Self.hashCarol, messageIDs: ["carol-1"], startingAt: 300)
        let carolChatID = carolChat.id
        let draft = context.insertTestObject(ChatReplyDraft.self)
        draft.conversationId = carolChatID
        try context.save()
        let service = makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, alias],
            appliedAccountAddresses: applied
        )

        await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())

        var states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2, "The draft's chat is merged with nothing")
        XCTAssertEqual(Set(states.map(\.participantHash)), [Self.hashCarol], "Positive control: the split chat moved")
        XCTAssertEqual(states.first { $0.id == carolChatID }?.messageIDs, ["carol-1"])
        XCTAssertEqual(
            applied.addresses(forKnown: [Self.me]), [Self.me, alias],
            "The unfinished chat names no account address, so the addresses are recorded"
        )

        context.delete(draft)
        try context.save()
        let repairedAgain = await service.unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        XCTAssertFalse(repairedAgain, "Nothing changed for the contact pass")
        XCTAssertEqual(try fetchConversationStates().count, 2, "The pair waits for the 6-hour pass")

        await service.fixAndMergeIncorrectParticipantHashes(in: coreDataStack.newBackgroundContext())

        states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.messageIDs, ["to-alias-1", "carol-1"])
    }

    /// Only active chats are read beside the scope: an archived chat on the hash an
    /// active one takes is never merged, so the widened read leaves it unread, and
    /// it keeps its archive, its hash and its messages.
    ///
    /// Revert-check: `ConversationPredicates.active` in
    /// `fetchActiveConversationsOnCorrectedHashes` (the archived chat is read). HONEST
    /// SCOPE: only the read assertion fails without it; read, the archived chat is still
    /// merged with nothing and changed in nothing, so the state assertions hold either
    /// way.
    func testUnify_archivedChatOnTheCorrectedHash_isNotRead() async throws {
        let alias = "zz.me@alias.example"
        let applied = makeAppliedAccountAddresses(recorded: [Self.me])
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.me, alias]).build(in: context)
        let split = ConversationBuilder()
            .withParticipantHash(calculateParticipantHash(from: [Self.carol, alias]))
            .withLastMessageDate(Date(timeIntervalSince1970: 100))
            .visible()
            .build(in: context)
        let splitID = split.id
        addConversationParticipant(email: Self.carol, to: split)
        addConversationParticipant(email: alias, to: split)
        try addMessage(id: "to-alias-1", date: Date(timeIntervalSince1970: 100), from: Self.carol, to: [alias], in: split)
        let archivedDate = Date(timeIntervalSince1970: 50)
        let archived = ConversationBuilder()
            .withParticipantHash(Self.hashCarol)
            .withLastMessageDate(Date(timeIntervalSince1970: 10))
            .archivedOn(archivedDate)
            .setHidden()
            .hasInboxMessages(false)
            .build(in: context)
        let archivedID = archived.id
        addConversationParticipant(email: Self.carol, to: archived)
        try addMessage(id: "old-1", date: Date(timeIntervalSince1970: 10), from: Self.carol, to: [Self.me], labels: [], in: archived)
        try context.save()
        let archivedObjectID = archived.objectID
        let passContext = ConversationResultRecordingContext(
            coordinator: stack.persistentContainer.persistentStoreCoordinator
        )

        await makeService(
            contacts: makeContacts(cards: nil),
            aliases: [Self.me, alias],
            appliedAccountAddresses: applied
        )
        .unifyConversationsByContactIfNeeded(in: passContext)

        XCTAssertFalse(passContext.returnedConversationIDs.contains(archivedObjectID))
        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 2)
        XCTAssertEqual(states.first { $0.id == splitID }?.participantHash, Self.hashCarol, "Positive control")
        let archivedState = try XCTUnwrap(states.first { $0.id == archivedID })
        XCTAssertEqual(archivedState.archivedAt, archivedDate)
        XCTAssertEqual(archivedState.messageIDs, ["old-1"])
    }

    // MARK: - Maintenance

    /// The 6-hour hash repair hashes with the adopted links as well, so it
    /// never undoes what the pass above did, and it merges active chats the
    /// scoped pass had to leave.
    ///
    /// Revert-check: `contactLinkStore.snapshot()` in
    /// `fixAndMergeIncorrectParticipantHashes`. Hashing rows with nothing
    /// linked, maintenance gives the unified chat back the hash of its row's
    /// own address, and the next mail from the other address forks it.
    func testMaintenanceHashRepair_withAdoptedLinks_keepsAndCompletesTheUnification() async throws {
        let unified = try seedChat(
            with: Self.work, hash: Self.hashHome, messageIDs: ["work-1", "work-2"], startingAt: 100
        )
        let unifiedID = unified.id
        try seedChat(with: Self.home, hash: Self.hashHome, messageIDs: ["home-1"], startingAt: 300)
        try context.save()
        let contacts = makeContacts(cards: [[Self.work, Self.home]])
        contacts.refreshIfNeeded()

        let outcome = await makeService(contacts: contacts)
            .fixAndMergeIncorrectParticipantHashes(in: coreDataStack.newBackgroundContext())

        XCTAssertEqual(outcome, .completed)
        let states = try fetchConversationStates()
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states.first?.id, unifiedID)
        XCTAssertEqual(states.first?.participantHash, Self.hashHome)
        XCTAssertEqual(states.first?.messageIDs, ["work-1", "work-2", "home-1"])
    }

    // MARK: - The read before the gate (architecture review 2026-11, contacts-person#3)

    /// The walk of the address book is made before the cleanup-sensitive gate is taken,
    /// so a send or a draft save waiting on the gate does not wait for it, and the map is
    /// adopted only inside the gate. Until 2026-11-28 the walk (a process's first run, and
    /// each run after a change in Contacts) was made with the gate held. For each of the
    /// three ways a run reaches the pass: before it routes mail, its incremental cleanup,
    /// and the maintenance run's full cleanup.
    // Revert-check: the `readContactsForUnification` call before the gate in
    // `adoptContactsBeforeRouting`, in `runIncrementalCleanup(in:)` and in
    // `runFullCleanup(in:)`, each on its own (read and adopted inside the hold, through
    // `unifyConversationsByContactIfNeeded(in:knownAddresses:)`, nothing is read while the
    // gate is held elsewhere).
    func testEveryRun_readsContactsBeforeTheGate_andAdoptsOnlyInsideIt() async throws {
        let entries: [(name: String, run: @Sendable (DataCleanupService) async -> Void)] = [
            ("adoptContactsBeforeRouting", { await $0.adoptContactsBeforeRouting(knownAddresses: [Self.me]) }),
            ("runIncrementalCleanup", { await $0.runIncrementalCleanup() }),
            ("runFullCleanup", { service in
                await service.runFullCleanup(in: service.coreDataStack.newBackgroundContext())
            })
        ]
        for entry in entries {
            let book = AddressBookStub(cards: [[Self.work, Self.home]])
            let contacts = makeContacts(addressBook: book)
            let serializer = ConversationRollupMutationSerializer()
            let service = makeService(contacts: contacts, conversationMutationSerializer: serializer)
            let holderEntered = TestGate()
            let release = TestGate()
            let holder = Task {
                await serializer.performCleanupSensitiveMutation {
                    await holderEntered.open()
                    await release.wait()
                }
            }
            await holderEntered.wait()

            let run = Task { await entry.run(service) }
            await waitUntil { book.readCount == 1 }
            XCTAssertEqual(book.readCount, 1, "\(entry.name): the address book is read while the gate is held elsewhere")
            XCTAssertEqual(contacts.snapshot(), .none, "\(entry.name): nothing is adopted outside the gate")

            await release.open()
            await holder.value
            await run.value
            XCTAssertEqual(contacts.snapshot(), Self.oneCard, entry.name)
        }
    }

    /// Every run adopts, an app refresh's included (skipping it there would store mail
    /// from an address just added to the user's own card as someone else's for good), so
    /// what a run costs with no change in Contacts matters: the authorization check and
    /// no card read.
    // Revert-check: `generationOfAdoptedRead == contactsGeneration` in
    // `ContactLinkedAddressStore.readIfNeeded` (taken as never current, every run walks
    // the address book: three reads).
    //
    // The Account row is the account's address and a send-as address, as production
    // stores it, and the run before routing passes the same set (the profile's): the
    // incremental cleanup reads the row, and a set that differed from the one the
    // adoption was decided for would make the next read walk again (Revert-check:
    // `+ account.aliasesArray` in `accountAddresses(in:)`: three reads).
    func testRunsWithNoChangeInContacts_readNoCard() async throws {
        _ = AccountBuilder().withEmail(Self.me).withAliases([Self.sendAs]).build(in: context)
        try context.save()
        let book = AddressBookStub(cards: [[Self.work, Self.home]])
        let statusChecks = CallCounter()
        let contacts = ContactLinkedAddressStore(
            defaults: nil,
            notificationCenter: NotificationCenter(),
            contactsAuthorizationStatus: {
                statusChecks.increment()
                return book.authorization
            },
            loadContactAddressLists: { book.read() },
            loadMeCardAddresses: { [] }
        )
        let service = makeService(contacts: contacts)

        await service.adoptContactsBeforeRouting(knownAddresses: [Self.me, Self.sendAs])
        await service.runIncrementalCleanup()
        await service.adoptContactsBeforeRouting(knownAddresses: [Self.me, Self.sendAs])

        XCTAssertEqual(book.readCount, 1, "Only the process's first run reads the cards")
        XCTAssertGreaterThanOrEqual(statusChecks.count, 3, "Each run asks the authorization")
    }

    // MARK: - Fixture Helpers

    /// Polls `condition` until it holds or `timeout` elapses. The condition is checked
    /// before the deadline on every pass, so a stall longer than the timeout cannot fail a
    /// condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }

    private func makeContacts(cards: [[String]]?) -> ContactLinkedAddressStore {
        makeContacts(addressBook: AddressBookStub(cards: cards))
    }

    /// A store of the test's own: no defaults, a notification center nothing
    /// else posts to, and the stub for an address book and its authorization.
    private func makeContacts(addressBook: AddressBookStub) -> ContactLinkedAddressStore {
        ContactLinkedAddressStore(
            defaults: nil,
            notificationCenter: NotificationCenter(),
            contactsAuthorizationStatus: { addressBook.authorization },
            loadContactAddressLists: { addressBook.read() },
            loadMeCardAddresses: { [] }
        )
    }

    /// - Parameter aliasesFromContacts: Adds the store's adopted self set to `aliases`,
    ///   as `AliasManager` does in the app.
    private func makeService(
        contacts: ContactLinkedAddressStore,
        aliases: Set<String> = [ContactUnificationCleanupTests.me],
        aliasesFromContacts: Bool = false,
        aliasReads: CallCounter? = nil,
        appliedAccountAddresses: AppliedAccountAddresses = .inert,
        owedAddresses: ContactUnificationOwedAddresses = .inert,
        conversationMutationSerializer: ConversationRollupMutationSerializer = .shared,
        saveCleanupHold: (@Sendable (NSManagedObjectContext) async throws -> Void)? = nil
    ) -> DataCleanupService {
        DataCleanupService(
            coreDataStack: coreDataStack,
            conversationManager: ConversationManager(
                currentUserEmail: { Self.me },
                contactLinks: { contacts.snapshot() }
            ),
            conversationMutationSerializer: conversationMutationSerializer,
            migrationFlags: migrationFlags,
            identityAliasProvider: { _ in
                aliasReads?.increment()
                return aliasesFromContacts
                    ? aliases.union(contacts.selfAddressesSnapshot(forKnown: aliases))
                    : aliases
            },
            contactLinkStore: contacts,
            appliedAccountAddresses: appliedAccountAddresses,
            owedUnificationAddresses: owedAddresses,
            saveCleanupHold: saveCleanupHold ?? { context in
                try await context.perform {
                    guard context.hasChanges else { return }
                    try context.save()
                }
            }
        )
    }

    /// The state a pass of an earlier build left when a chat-preview retry anchored a chat on
    /// another person's hash: Bob's chat on the hash Alex's address stood for while a card
    /// linked them, kept there by the anchor through the pass that unlinked them and owed,
    /// Alex's two chats merged on that hash, and the anchor then released (contacts-person#3's
    /// second review, probe 5). A pass now gives an anchored chat its own hash in place
    /// (contacts-person#3's near-miss), so this pass merges Alex's chats alone, and Bob's chat
    /// and what that pass owed (the component it kept as it was) are put in place by hand.
    /// - Returns: The contacts the pass adopted, for the services the test makes next.
    private func leaveBobsChatOnAlexsHash(
        owedAddresses: ContactUnificationOwedAddresses
    ) async throws -> ContactLinkedAddressStore {
        let alexA = "alex@a.example"
        let alexC = "alex@c.example"
        let alexD = "alex@d.example"
        let bob = "bob@b.example"
        try seedChat(with: alexC, hash: calculateParticipantHash(from: [alexC]), messageIDs: ["c-1"], startingAt: 300)
        try seedChat(with: alexD, hash: calculateParticipantHash(from: [alexD]), messageIDs: ["d-1"], startingAt: 500)
        try context.save()
        let contacts = makeContacts(cards: [[alexA, alexC, alexD]])
        await makeService(contacts: contacts, owedAddresses: owedAddresses)
            .unifyConversationsByContactIfNeeded(in: coreDataStack.newBackgroundContext())
        try seedChat(with: bob, hash: calculateParticipantHash(from: [alexA]), messageIDs: ["bob-1"], startingAt: 100)
        try context.save()
        owedAddresses.record([alexA, alexC, alexD, bob])
        let states = try fetchConversationStates()
        XCTAssertEqual(
            states.first { $0.messageIDs.contains("bob-1") }?.participantHash,
            calculateParticipantHash(from: [alexA]),
            "Precondition: Bob's chat is on Alex's hash"
        )
        XCTAssertTrue(states.contains { $0.messageIDs == ["c-1", "d-1"] }, "Precondition: Alex's chats are merged")
        XCTAssertTrue(owedAddresses.addresses().contains(bob), "Precondition: Bob's chat is owed")
        return contacts
    }

    /// A message from `sender` to the user, in the inbox, as the router is handed it.
    private nonisolated static func incomingMessage(id: String, from sender: String) -> ProcessedMessage {
        var message = ProcessedMessage()
        message.id = id
        message.gmThreadId = "thread-\(id)"
        message.headers.from = sender
        message.headers.to = [EmailAddress(email: me, displayName: nil)]
        message.labelIds = ["INBOX"]
        return message
    }

    /// A record of owed addresses of the test's own, in a defaults suite removed after it.
    private func makeOwedAddresses() -> ContactUnificationOwedAddresses {
        let suiteName = "ContactUnificationCleanupTests.owed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return ContactUnificationOwedAddresses(defaults: defaults)
    }

    /// Marks `conversation` as one a chat-preview retry has still to visit.
    private func anchorByAChatPreviewRetry(_ conversation: Conversation) {
        migrationFlags.setString(
            ChatPreviewRepair.Checkpoint(
                deferredConversations: [ChatPreviewRepair.DeferredConversation(conversation)]
            ).encoded,
            forKey: ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKey
        )
    }

    /// A record of the test's own, in a defaults suite removed after the test.
    /// - Parameter recorded: The account addresses already recorded; nil for none.
    private func makeAppliedAccountAddresses(recorded: Set<String>?) -> AppliedAccountAddresses {
        let suiteName = "ContactUnificationCleanupTests.applied.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let applied = AppliedAccountAddresses(defaults: defaults)
        if let recorded {
            applied.markApplied(recorded)
        }
        return applied
    }

    /// An active one-to-one chat with `address`: one participant row, and
    /// inbox messages from that address a second apart.
    @discardableResult
    private func seedChat(
        with address: String,
        hash: String,
        messageIDs: [String],
        startingAt start: TimeInterval
    ) throws -> Conversation {
        let chat = ConversationBuilder()
            .withParticipantHash(hash)
            .withLastMessageDate(Date(timeIntervalSince1970: start + TimeInterval(messageIDs.count - 1)))
            .visible()
            .build(in: context)
        addConversationParticipant(email: address, to: chat)
        for (index, id) in messageIDs.enumerated() {
            try addMessage(
                id: id, date: Date(timeIntervalSince1970: start + TimeInterval(index)),
                from: address, to: [Self.me], in: chat
            )
        }
        return chat
    }

    @discardableResult
    private func addMessage(
        id: String,
        date: Date,
        from: String,
        to: [String],
        cc: [String] = [],
        labels: [Label]? = nil,
        in conversation: Conversation
    ) throws -> Message {
        let message = MessageBuilder()
            .withId(id)
            .withThreadId("thread-\(id)")
            .withDate(date)
            .withSender(email: from)
            .inConversation(conversation)
            .build(in: context)

        _ = try MessageParticipantFactory.create(from: from, kind: .from, for: message, in: context)
        for recipient in to {
            _ = try MessageParticipantFactory.create(from: recipient, kind: .to, for: message, in: context)
        }
        for recipient in cc {
            _ = try MessageParticipantFactory.create(from: recipient, kind: .cc, for: message, in: context)
        }
        // In the inbox unless the test says otherwise: a merge recomputes the
        // winner's rollup, and a chat with no inbox mail is archived by it.
        for label in labels ?? [inbox] {
            message.addToLabels(label)
        }
        return message
    }

    private func addConversationParticipant(
        email: String,
        displayName: String? = nil,
        to conversation: Conversation
    ) {
        let person = PersonBuilder()
            .withEmail(email)
            .withDisplayName(displayName)
            .build(in: context)
        let participant = context.insertTestObject(ConversationParticipant.self)
        participant.id = UUID()
        participant.role = ParticipantRole.normal.rawValue
        participant.person = person
        participant.conversation = conversation
    }

    // MARK: - State Assertions

    private struct ConversationState {
        let id: UUID
        let participantHash: String?
        let displayName: String?
        let archivedAt: Date?
        let lastMessageDate: Date?
        let messageIDs: Set<String>
        let participantEmails: Set<String>
        let typeRaw: String
        let pinned: Bool
        let hidden: Bool
    }

    /// Snapshots every conversation from a fresh context so assertions observe
    /// persisted store state, never stale objects registered with the fixture
    /// context (which does not auto-merge the pass's saves).
    private func fetchConversationStates() throws -> [ConversationState] {
        let fetchContext = stack.newBackgroundContext()
        return try fetchContext.performAndWait {
            let request = Conversation.fetchRequest()
            request.relationshipKeyPathsForPrefetching = [
                "messages", "participants", "participants.person"
            ]
            return try fetchContext.fetch(request).map { conversation in
                ConversationState(
                    id: conversation.id,
                    participantHash: conversation.participantHash,
                    displayName: conversation.displayName,
                    archivedAt: conversation.archivedAt,
                    lastMessageDate: conversation.lastMessageDate,
                    messageIDs: Set((conversation.messages ?? []).map(\.id)),
                    participantEmails: Set(
                        (conversation.participants ?? []).compactMap { $0.person?.email }
                    ),
                    typeRaw: conversation.type,
                    pinned: conversation.pinned,
                    hidden: conversation.hidden
                )
            }
        }
    }
}

/// Opens once; every wait before or after returns once it is open.
private actor TestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

/// Counts calls made from a `@Sendable` closure.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCount = 0

    var count: Int {
        lock.withLock { storedCount }
    }

    func increment() {
        lock.withLock { storedCount += 1 }
    }
}

/// A private-queue context on the test store that keeps the IDs of every
/// conversation a fetch of `Conversation` returned through it, so a test can ask
/// whether the pass read one.
///
/// `@unchecked Sendable`: the recorded IDs are guarded by `lock`; Core Data's own
/// state stays on the context's queue.
private final class ConversationResultRecordingContext: NSManagedObjectContext, @unchecked Sendable {
    private let lock = NSLock()
    private var storedIDs = Set<NSManagedObjectID>()

    init(coordinator: NSPersistentStoreCoordinator) {
        super.init(concurrencyType: .privateQueueConcurrencyType)
        persistentStoreCoordinator = coordinator
        mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    required init?(coder: NSCoder) {
        fatalError("not supported in tests")
    }

    var returnedConversationIDs: Set<NSManagedObjectID> {
        lock.withLock { storedIDs }
    }

    /// `executeFetchRequest:error:` is `NS_REFINED_FOR_SWIFT`; the generic
    /// `fetch(_:)` overlay calls through to this underscored `__execute(_:)`.
    override func __execute(_ request: NSFetchRequest<NSFetchRequestResult>) throws -> [Any] {
        let results = try super.__execute(request)
        if request.entityName == "Conversation" {
            let ids = results.compactMap { ($0 as? NSManagedObject)?.objectID ?? ($0 as? NSManagedObjectID) }
            lock.withLock { storedIDs.formUnion(ids) }
        }
        return results
    }
}
