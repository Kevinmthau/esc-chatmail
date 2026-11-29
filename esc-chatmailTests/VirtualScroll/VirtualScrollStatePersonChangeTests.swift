import XCTest
import CoreData
@testable import esc_chatmail

/// What a change naming a sender's Person costs an open chat (architecture review 2026-11,
/// gap-change-propagation-pipeline#1): its rows are fetched and mapped again only where
/// the Person now holds another display name than a row shows, or, for a row whose
/// header names no address, another spelling of its address. A Person that a change names
/// with nothing a row shows changed (a merged refresh, a new conversation participation
/// through its inverse) re-maps no row.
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
    /// every row of the Person's address (the match with no compare) records a fetch of
    /// the three rows (`[3]`).
    func testMergedRefreshOfAnUnchangedPerson_remapsNoRow() async throws {
        let (state, sender, _) = try await makeLoadedState(senderDisplayName: "Info")
        defer { state.cleanup() }
        viewContext.resetRecordedFetches()

        let senderID = sender.objectID
        try await mergeBackgroundSave { context in
            let person = try XCTUnwrap(try context.existingObject(with: senderID) as? Person)
            person.displayName = "Info"
        }

        XCTAssertEqual(viewContext.messageFetches, [])
        XCTAssertEqual(state.visibleMessages.map(\.senderInfoDisplayName), ["Info", "Info", "Info"])
    }

    /// The sender's Person updated through an inverse alone (a new conversation names it as
    /// a participant, as a send or a sync's new chat does) re-maps no row.
    ///
    /// Revert-check: as above, the match with no compare records `[3]`.
    func testPersonUpdatedThroughAnInverse_remapsNoRow() async throws {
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

        XCTAssertTrue(sender.isUpdated, "The fixture reports the Person through the inverse")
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
    /// Revert-check: dropping the `row.senderEmail == nil && values.email !=
    /// row.effectiveSenderEmail` term from `TranscriptPersonChanges.changeWhatIsShown(by:)`
    /// keeps the old spelling.
    func testHeaderlessRow_personAddressRespelled_remapsTheRow() async throws {
        let (state, sender, messages) = try await makeLoadedState(
            senderDisplayName: "Info",
            senderEmail: "Info@BonbonWhims.com"
        )
        defer { state.cleanup() }
        for message in messages {
            message.senderEmail = nil
        }
        try viewContext.save()
        await waitUntil {
            state.visibleMessages.map(\.effectiveSenderEmail) == Array(repeating: "Info@BonbonWhims.com", count: 3)
        }
        XCTAssertEqual(state.visibleMessages.map(\.senderEmail), [nil, nil, nil])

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

    // MARK: - Helpers

    /// A latest window of three messages from one sender, whose From participant names
    /// `sender`.
    private func makeLoadedState(
        senderDisplayName: String,
        senderEmail: String = "info@bonbonwhims.com"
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
                .withSender(email: senderEmail, name: nil)
                .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                .inConversation(conversation)
                .build(in: viewContext)
            let participant = viewContext.insertTestObject(MessageParticipant.self)
            participant.id = UUID()
            participant.participantKind = .from
            participant.person = sender
            participant.message = message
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
        await waitUntil {
            state.visibleMessages.map(\.objectID) == messages.map(\.objectID) &&
                state.visibleMessages.allSatisfy { $0.senderInfoDisplayName == senderDisplayName } &&
                !state.isLoadingMore
        }
        return (state, sender, messages)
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
