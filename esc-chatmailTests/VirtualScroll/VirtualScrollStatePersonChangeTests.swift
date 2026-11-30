import XCTest
import CoreData
@testable import esc_chatmail

/// What a change naming a Person costs an open chat (architecture review 2026-11,
/// gap-change-propagation-pipeline#1): a row is fetched and mapped again only where its own
/// sender Person (`ChatMessageRowModel.senderPersonObjectID`) now gives another address or
/// name than the row shows, worked out as the mapper works it out
/// (`ChatMessageRowModelMapper.shownSender`), or was deleted. A Person a change names with
/// nothing a row shows changed (a merged refresh, a participation written through it, a
/// Person the row does not read) re-maps no row.
///
/// The view context is a `MainQueueFetchRecordingContext`, which records each `Message`
/// fetch `VirtualScrollState` runs on it: a re-map of the window is one `SELF IN` fetch of
/// the rows it evicted. Every fixture, save and assertion goes through it. The merges are
/// made by hand (`mergeChanges(fromContextDidSave:)`), as the app's view context makes
/// them automatically.
@MainActor
final class VirtualScrollStatePersonChangeTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: MainQueueFetchRecordingContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = MainQueueFetchRecordingContext.make(retiredWith: stack)
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// A merged save that wrote the sender's Person with the values it had (a sync writer's
    /// equal assignment, which still marks the row updated) reaches the view context as a
    /// refreshed Person with no changed keys: the rows are left as they are.
    ///
    /// Revert-check: `TranscriptPersonChanges.changeWhatIsShown(by:)` answering true for
    /// every row whose sender Person is the changed one (the match with no compare) records
    /// a fetch of the three rows (`[3]`).
    func testMergedRefreshOfAnUnchangedPerson_remapsNoRow() async throws {
        let (state, sender, _) = try await makeLoadedState(senderDisplayName: "Info")
        defer { state.cleanup() }
        viewContext.resetRecordedFetches()

        try await mergeUnchangedRefresh(of: sender.objectID)

        XCTAssertEqual(viewContext.messageFetches, [])
        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), ["Info", "Info", "Info"])
    }

    /// As sync stores them: the header keeps the sender's spelling and the Person the
    /// normalized address (`PersonFactory`). The row shows the header's spelling, which a
    /// refresh that changes nothing leaves as it is: no re-map.
    ///
    /// Revert-check: comparing the Person's own address with the row's
    /// `effectiveSenderEmail` in `TranscriptPersonChanges.changeWhatIsShown(by:)` (`values.email`
    /// for `shown.email`, which the header decides where it names an address) records `[3]`.
    func testMixedCaseHeader_mergedRefreshOfAnUnchangedPerson_remapsNoRow() async throws {
        let (state, sender, _) = try await makeLoadedState(
            senderDisplayName: "Info",
            senderEmail: "info@bonbonwhims.com",
            headerEmail: "Info@BonbonWhims.com"
        )
        defer { state.cleanup() }
        XCTAssertEqual(state.visibleMessages.map(\.effectiveSenderEmail), Array(repeating: "Info@BonbonWhims.com", count: 3))
        viewContext.resetRecordedFetches()

        try await mergeUnchangedRefresh(of: sender.objectID)

        XCTAssertEqual(viewContext.messageFetches, [])
    }

    /// A participation written through the sender's Person puts it in the change with no
    /// changed values (here a new conversation's; a message participant's does the same,
    /// with no inverse since model 9): no re-map.
    ///
    /// Revert-check: as above, the match with no compare records `[3]`.
    func testPersonUpdatedThroughAParticipation_remapsNoRow() async throws {
        let (state, sender, _) = try await makeLoadedState(senderDisplayName: "Info")
        defer { state.cleanup() }
        viewContext.resetRecordedFetches()

        let otherConversation = ConversationBuilder().visible().build(in: viewContext)
        let participation = viewContext.insertTestObject(ConversationParticipant.self)
        participation.id = UUID()
        participation.role = ParticipantRole.normal.rawValue
        participation.person = sender
        participation.conversation = otherConversation
        viewContext.processPendingChanges()

        XCTAssertTrue(sender.isUpdated, "The fixture reports the Person through the participation")
        XCTAssertEqual(viewContext.messageFetches, [])
        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), ["Info", "Info", "Info"])
    }

    /// Rows of messages stored with no From participant read no Person, so a Person of
    /// their header's address that changes, even its name, re-maps none of them.
    ///
    /// Revert-check: letting a row with no `senderPersonObjectID` through to the address key
    /// in `TranscriptPersonChanges.changeWhatIsShown(by:)` (the `guard` made an `if let`)
    /// records `[3]`.
    func testRowsWithNoSenderPerson_aPersonOfTheirAddressRenamed_remapsNoRow() async throws {
        let (state, _, _) = try await makeLoadedState(
            senderDisplayName: "Info",
            withFromParticipant: false
        )
        defer { state.cleanup() }
        XCTAssertEqual(state.visibleMessages.map(\.senderPersonObjectID), [nil, nil, nil])
        let namedPerson = PersonBuilder()
            .withEmail("info@bonbonwhims.com")
            .withDisplayName("Info")
            .build(in: viewContext)
        try viewContext.save()
        viewContext.resetRecordedFetches()

        let namedPersonID = namedPerson.objectID
        try await mergeBackgroundSave { context in
            let person = try XCTUnwrap(try context.existingObject(with: namedPersonID) as? Person)
            person.displayName = "Info Desk"
        }

        XCTAssertEqual(viewContext.messageFetches, [])
        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), [nil, nil, nil])
    }

    /// Another Person of the sender's address (a duplicate the merge has not reached yet)
    /// refreshed with the values the rows show re-maps none of them.
    ///
    /// Revert-check: the address key in `TranscriptPersonChanges.changeWhatIsShown(by:)`
    /// without its compare (any changed Person of the row's sender address) records `[3]`.
    func testDuplicatePersonOfTheSendersAddress_refreshedShowingTheSame_remapsNoRow() async throws {
        let (state, sender, _) = try await makeLoadedState(senderDisplayName: "Info")
        defer { state.cleanup() }
        let duplicate = PersonBuilder()
            .withEmail(sender.email)
            .withDisplayName("Info")
            .build(in: viewContext)
        try viewContext.save()
        viewContext.resetRecordedFetches()

        try await mergeUnchangedRefresh(of: duplicate.objectID)

        XCTAssertEqual(viewContext.messageFetches, [])
        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), ["Info", "Info", "Info"])
    }

    /// The control: a merged change of the sender's display name re-maps the sender's rows
    /// and shows the new name.
    ///
    /// Revert-check: `TranscriptPersonChanges.changeWhatIsShown(by:)` answering false keeps
    /// the old name and records no fetch.
    func testMergedDisplayNameChange_remapsTheSendersRows() async throws {
        let (state, sender, _) = try await makeLoadedState(senderDisplayName: "Info")
        defer { state.cleanup() }
        viewContext.resetRecordedFetches()

        let senderID = sender.objectID
        try await mergeBackgroundSave { context in
            let person = try XCTUnwrap(try context.existingObject(with: senderID) as? Person)
            person.displayName = "BONBONWHIMS"
        }

        XCTAssertEqual(viewContext.messageFetches.compactMap(\.selfInIDCount), [3])
        XCTAssertEqual(
            state.visibleMessages.map(\.senderInfoDisplayName),
            ["BONBONWHIMS", "BONBONWHIMS", "BONBONWHIMS"]
        )
    }

    /// A row whose header names no address shows its Person's address, so a Person whose
    /// address is now spelled otherwise (same mailbox, other case) re-maps it, though its
    /// name is the same.
    ///
    /// Revert-check: comparing only the display name in
    /// `TranscriptPersonChanges.changeWhatIsShown(by:)` (dropping `shown.email !=
    /// row.effectiveSenderEmail`) keeps the old spelling.
    func testHeaderlessRow_personAddressRespelled_remapsTheRow() async throws {
        let (state, sender, _) = try await makeLoadedState(
            senderDisplayName: "Info",
            senderEmail: "Info@BonbonWhims.com",
            headerNamesAnAddress: false
        )
        defer { state.cleanup() }
        XCTAssertEqual(state.visibleMessages.map(\.senderEmail), [nil, nil, nil])
        XCTAssertEqual(state.visibleMessages.map(\.effectiveSenderEmail), Array(repeating: "Info@BonbonWhims.com", count: 3))

        let senderID = sender.objectID
        try await mergeBackgroundSave { context in
            let person = try XCTUnwrap(try context.existingObject(with: senderID) as? Person)
            person.email = "info@bonbonwhims.com"
        }

        XCTAssertEqual(
            state.visibleMessages.map(\.effectiveSenderEmail),
            Array(repeating: "info@bonbonwhims.com", count: 3)
        )
        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), ["Info", "Info", "Info"])
    }

    /// A duplicate merge (`DataCleanupService.mergeDuplicatePersons`) points the loser's
    /// participants at the survivor and deletes the loser, in one save. With the survivor
    /// loaded in the view context and the loser not, which is usual (the window's rows hold
    /// objectIDs, not objects), the change names only the survivor, refreshed, and no
    /// deletion: the rows are found by their sender address, and show the survivor's name.
    ///
    /// Revert-check: dropping the address key (`valuesByAddress`) from
    /// `TranscriptPersonChanges.changeWhatIsShown(by:)` keeps the loser's name.
    func testDuplicatePersonMerge_loserNotLoaded_rowsShowTheSurvivorsName() async throws {
        let (state, ids) = try await makeMergeFixture()
        defer { state.cleanup() }
        let survivor = try XCTUnwrap(try viewContext.existingObject(with: ids.survivor) as? Person)
        XCTAssertNil(viewContext.registeredObject(for: ids.loser), "Precondition: the loser is not loaded")

        try await mergeDuplicateMerge(ids)

        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), ["New Name", "New Name", "New Name"])
        withExtendedLifetime(survivor) {}
    }

    /// The same merge with the loser loaded and the survivor not: the change names the loser,
    /// deleted, and the rows that read it are mapped again and show the survivor's name.
    ///
    /// Revert-check: dropping the `deletedObjectIDs` branch from
    /// `TranscriptPersonChanges.changeWhatIsShown(by:)` keeps the loser's name.
    func testDuplicatePersonMerge_survivorNotLoaded_rowsShowTheSurvivorsName() async throws {
        let (state, ids) = try await makeMergeFixture()
        defer { state.cleanup() }
        let loser = try XCTUnwrap(try viewContext.existingObject(with: ids.loser) as? Person)
        XCTAssertNil(viewContext.registeredObject(for: ids.survivor), "Precondition: the survivor is not loaded")

        try await mergeDuplicateMerge(ids)

        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), ["New Name", "New Name", "New Name"])
        withExtendedLifetime(loser) {}
    }

    // MARK: - Helpers

    /// A latest window of three messages from one sender. Their From participant names
    /// `sender` unless `withFromParticipant` is false; their header names `headerEmail`
    /// (the Person's address where nil), or no address where `headerNamesAnAddress` is false.
    private func makeLoadedState(
        senderDisplayName: String,
        senderEmail: String = "info@bonbonwhims.com",
        headerEmail: String? = nil,
        headerNamesAnAddress: Bool = true,
        withFromParticipant: Bool = true
    ) async throws -> (VirtualScrollState, Person, [Message]) {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)
        let sender = PersonBuilder()
            .withEmail(senderEmail)
            .withDisplayName(senderDisplayName)
            .build(in: viewContext)
        var messages: [Message] = []
        for index in 0..<3 {
            let message = MessageBuilder()
                .withId("virtual-scroll-person-\(index)")
                .withSender(email: headerEmail ?? senderEmail, name: nil)
                .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                .inConversation(conversation)
                .build(in: viewContext)
            if !headerNamesAnAddress {
                message.senderEmail = nil
            }
            if withFromParticipant {
                let participant = viewContext.insertTestObject(MessageParticipant.self)
                participant.id = UUID()
                participant.participantKind = .from
                participant.person = sender
                participant.message = message
            }
            messages.append(message)
        }
        try viewContext.save()

        let stack = self.stack!
        let state = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: VirtualScrollConfiguration(
                visibleItemCount: 4,
                bufferSize: 1,
                pageSize: 3,
                preloadThreshold: 0
            ),
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        let expectedName: String? = withFromParticipant ? senderDisplayName : nil
        await waitUntil {
            state.visibleMessages.map(\.objectID) == messages.map(\.objectID) &&
                state.visibleMessages.allSatisfy { $0.senderInfoDisplayName == expectedName } &&
                !state.isLoadingMore
        }
        return (state, sender, messages)
    }

    private struct MergeFixtureIDs {
        let loser: NSManagedObjectID
        let survivor: NSManagedObjectID
        let messages: [NSManagedObjectID]
    }

    /// A window of three messages from a loser Person "Old Name" beside a survivor Person of the
    /// same address, "New Name", with nothing registered in the view context once the window has
    /// loaded (`reset()`: its rows are value snapshots, and the state ignores an invalidate-all),
    /// so only the Person the caller then loads is loaded.
    private func makeMergeFixture() async throws -> (VirtualScrollState, MergeFixtureIDs) {
        let (state, ids) = try await makeMergeFixtureObjects()
        viewContext.reset()
        XCTAssertNil(viewContext.registeredObject(for: ids.loser))
        XCTAssertNil(viewContext.registeredObject(for: ids.survivor))
        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), ["Old Name", "Old Name", "Old Name"])
        return (state, ids)
    }

    private func makeMergeFixtureObjects() async throws -> (VirtualScrollState, MergeFixtureIDs) {
        let (state, loser, messages) = try await makeLoadedState(senderDisplayName: "Old Name")
        let survivor = PersonBuilder()
            .withEmail(loser.email)
            .withDisplayName("New Name")
            .build(in: viewContext)
        try viewContext.save()
        return (state, MergeFixtureIDs(
            loser: loser.objectID,
            survivor: survivor.objectID,
            messages: messages.map(\.objectID)
        ))
    }

    /// The duplicate merge's save, as `DataCleanupService.mergeDuplicatePersons` makes it: the
    /// loser's participants re-pointed at the survivor and the loser deleted, in one save.
    private func mergeDuplicateMerge(_ ids: MergeFixtureIDs) async throws {
        try await mergeBackgroundSave { context in
            let survivor = try XCTUnwrap(try context.existingObject(with: ids.survivor) as? Person)
            for messageID in ids.messages {
                let message = try XCTUnwrap(try context.existingObject(with: messageID) as? Message)
                for participant in message.participants ?? [] where participant.person?.objectID == ids.loser {
                    participant.person = survivor
                }
            }
            context.delete(try context.existingObject(with: ids.loser))
        }
    }

    /// A merged save that writes `personID`'s display name with the value it has.
    private func mergeUnchangedRefresh(of personID: NSManagedObjectID) async throws {
        try await mergeBackgroundSave { context in
            let person = try XCTUnwrap(try context.existingObject(with: personID) as? Person)
            person.displayName = person.displayName
        }
    }

    /// Runs `change` on a background context, saves it, and merges the save into the view
    /// context, which posts the change the state observes before this returns.
    private func mergeBackgroundSave(
        _ change: @escaping @Sendable (NSManagedObjectContext) throws -> Void
    ) async throws {
        let background = stack.newBackgroundContext()
        let saveNotification = NotificationRecorder(
            name: .NSManagedObjectContextDidSave,
            object: background
        )
        try await background.perform {
            try change(background)
            try background.save()
        }
        let notification = try XCTUnwrap(saveNotification.first, "The background save posted no did-save")
        viewContext.mergeChanges(fromContextDidSave: notification)
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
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
}

/// The first notification of `name` from `object`, recorded on whatever thread posts it.
/// The lock guards `notifications`.
private final class NotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var notifications: [Notification] = []
    private var token: NSObjectProtocol?

    init(name: Notification.Name, object: AnyObject) {
        token = NotificationCenter.default.addObserver(
            forName: name,
            object: object,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            self.lock.lock()
            self.notifications.append(notification)
            self.lock.unlock()
        }
    }

    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var first: Notification? {
        lock.lock()
        defer { lock.unlock() }
        return notifications.first
    }
}
