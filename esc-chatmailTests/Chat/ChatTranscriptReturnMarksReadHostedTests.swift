#if os(iOS)
import XCTest
import SwiftUI
import CoreData
import UIKit
@testable import esc_chatmail

/// The chat transcript mounted over a seeded store, as `ChatTranscriptRevealHostedTests` mounts
/// it, to see what happens to mail that arrives while nobody can be looking at the chat
/// (`ChatView.isChatActiveAndUncovered` false: the Mac's window behind another app, the
/// iPhone's scene not active, a sheet over the chat) once someone can look at it again.
///
/// `ChatMessagesCoordinatorTests` pins the rule step by step. What it cannot show is that a
/// mounted transcript takes an arrival through all three steps (the change in the view
/// context, the window's publish, and the layout that reports the bottom anchor), and that
/// the view tells the coordinator of the return. Both are SwiftUI's to do, and a chat that
/// kept its unread dot after its mail was read is how either would show (Kevin, 2026-12-01).
/// The first did not happen: until this suite was written no test mounted the chain, and on
/// `cb66a39c` both tests here fail, the active one too. The first layout report after an
/// arrival has a null anchor frame, which the coordinator read as the anchor being off
/// screen, dropping the arrival (`ChatMessagesCoordinator.handleLatestWindowLayout`).
///
/// Hygiene is the reveal suite's: a main-queue view context, `NobodyContactsResolver`, an
/// `HTMLContentHandler` in a temporary directory, the test's own auth session, message IDs
/// that carry a UUID, waits by wall-clock deadline. The chat's `MessageActions` is this
/// test's, over this test's store, with a `MockPendingActionsManager`, so the mark it makes
/// reaches no shared queue.
///
/// HONEST SCOPE: an iPhone-sized window on one OS runtime, plain text rows, and the chat's
/// activity handed to `ChatMessagesView` by the test, where `ChatView` works it out from the
/// scene's phase and the Mac's window. No Mac transcript is mounted, and no window is put
/// behind another app or hidden: whether a hidden window lays the arrival out before or after
/// it comes forward is not seen here (the coordinator marks it in either order,
/// `testArrivalLaidOutAfterTheChatIsActiveAgain_isMarkedAtThatLayout`).
@MainActor
final class ChatTranscriptReturnMarksReadHostedTests: XCTestCase {
    /// An unread INBOX message saved on a background context while the chat is inactive is laid
    /// out at the transcript's bottom and left unread; the chat turning active marks it read
    /// and queues one `markRead` for Gmail.
    ///
    /// Revert-check: deleting the `.onChange(of: isChatActiveAndUncovered)` that calls
    /// `handleChatActiveAndUncoveredChange` from `ChatMessagesView`, or returning at the
    /// `guard isChatActiveAndUncovered` in `ChatMessagesCoordinator.handleLatestWindowLayout`
    /// without holding the arrivals, queues nothing and the last wait times out.
    func testMountedTranscript_arrivalWithNobodyLooking_isMarkedReadWhenTheChatIsActiveAgain() async throws {
        let fixture = try makeFixture(messageCount: 12)
        let activity = ChatActivitySwitch()
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        var deliveredActivity: [Bool] = []

        let host = try mountInNavigationStack(
            ReturnHarness(
                conversation: fixture.conversation,
                viewModel: fixture.viewModel,
                chatDependencies: fixture.chatDependencies,
                activity: activity,
                onInitialReveal: { outcomes.append($0) },
                onActivityDelivered: { deliveredActivity.append($0) }
            )
            .environmentObject(fixture.dependencies)
        )
        defer { unmount(host) }

        await waitUntil(timeout: 10) { !outcomes.isEmpty }
        guard case .confirmed? = outcomes.first else {
            return XCTFail("The reveal was not confirmed: \(outcomes)")
        }
        let transcript = try XCTUnwrap(transcriptScrollView(in: host.view))
        let contentHeightBeforeArrival = transcript.contentSize.height
        let queuedBeforeArrival = await fixture.pendingActionsManager.pendingActionCount()
        XCTAssertEqual(queuedBeforeArrival, 0, "Every seeded row is read, so opening marks nothing")

        // Nobody can look at the chat.
        activity.isChatActiveAndUncovered = false
        await waitUntil { deliveredActivity == [false] }

        // Mail arrives: saved on a background context and merged, as a sync's save is.
        let arrival = try await saveArrival(in: fixture)
        await waitUntil(timeout: 10) { transcript.contentSize.height > contentHeightBeforeArrival }

        // Laid out, and not marked: nothing is queued for as long as the chat stays inactive.
        let quietUntil = Date().addingTimeInterval(0.75)
        while Date() < quietUntil {
            let queued = await fixture.pendingActionsManager.pendingActionCount()
            XCTAssertEqual(queued, 0, "Marked read with nobody looking")
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        // Someone can look at it again.
        activity.isChatActiveAndUncovered = true
        await waitUntil(timeout: 10) {
            await fixture.pendingActionsManager.pendingActionCount() == 1
        }

        let queued = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertEqual(queued.first?.type, .markRead)
        XCTAssertEqual(queued.first?.messageIds, [arrival.id])
        // Read from the store, not through the view context's objects.
        let verificationContext = fixture.stack.newBackgroundContext()
        let conversationObjectID = fixture.conversation.objectID
        let stored: (isUnread: Bool?, unreadCount: Int32?) = await verificationContext.perform {
            let message = try? verificationContext.existingObject(with: arrival.objectID) as? Message
            let conversation = try? verificationContext.existingObject(
                with: conversationObjectID
            ) as? Conversation
            return (message?.isUnread, conversation?.inboxUnreadCount)
        }
        XCTAssertEqual(stored.isUnread, false)
        XCTAssertEqual(stored.unreadCount, 0, "The row's dot is this count")
    }

    /// The same arrival with the chat active throughout: laid out at the transcript's bottom
    /// with someone looking, it is marked read and one `markRead` is queued for Gmail. The
    /// coordinator's unit tests have long pinned this step by step; mounted, it did not
    /// happen, because the first layout report after an arrival has no anchor geometry.
    ///
    /// Revert-check: taking `hasBottomAnchorGeometry` out of the first guard in
    /// `ChatMessagesCoordinator.handleLatestWindowLayout` queues nothing and the wait times
    /// out, here and in the test above.
    func testMountedTranscript_arrivalWithTheChatActive_isMarkedRead() async throws {
        let fixture = try makeFixture(messageCount: 12)
        let activity = ChatActivitySwitch()
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let host = try mountInNavigationStack(
            ReturnHarness(
                conversation: fixture.conversation,
                viewModel: fixture.viewModel,
                chatDependencies: fixture.chatDependencies,
                activity: activity,
                onInitialReveal: { outcomes.append($0) },
                onActivityDelivered: { _ in }
            )
            .environmentObject(fixture.dependencies)
        )
        defer { unmount(host) }
        await waitUntil(timeout: 10) { !outcomes.isEmpty }
        guard case .confirmed? = outcomes.first else {
            return XCTFail("The reveal was not confirmed: \(outcomes)")
        }

        let arrival = try await saveArrival(in: fixture)

        await waitUntil(timeout: 10) {
            await fixture.pendingActionsManager.pendingActionCount() == 1
        }
        let queued = await fixture.pendingActionsManager.queuedConversationActions
        XCTAssertEqual(queued.first?.type, .markRead)
        XCTAssertEqual(queued.first?.messageIds, [arrival.id])
    }

    // MARK: - Fixture

    private struct Fixture {
        let stack: TestCoreDataStack
        let dependencies: Dependencies
        let chatDependencies: ChatDependencies
        let conversation: Conversation
        let viewModel: ChatViewModel
        let pendingActionsManager: MockPendingActionsManager
        let inboxLabelObjectID: NSManagedObjectID
        let idSuffix: String
        let newestSeededDate: Date
    }

    private func makeFixture(messageCount: Int) throws -> Fixture {
        let stack = TestCoreDataStack()
        let messageActionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
        let viewContext: NSManagedObjectContext = messageActionsStack.viewContext
        // The arrival and the mark are background saves; the transcript learns of both from
        // their merge into its view context, as the app's does.
        viewContext.automaticallyMergesChangesFromParent = true
        let conversation = ConversationBuilder()
            .withDisplayName("Return")
            .visible()
            .recentlyActive()
            .asPersonal()
            .build(in: viewContext)
        let inboxLabel = LabelBuilder().inbox().build(in: viewContext)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let idSuffix = UUID().uuidString
        for index in 0..<messageCount {
            var builder = MessageBuilder()
                .withId("return-\(idSuffix)-\(String(format: "%03d", index))")
                .withSubject("")
                .withBody("Message \(index) in the chat that is left open.")
                .withSnippet("Message \(index) in the chat that is left open.")
                .withDate(start.addingTimeInterval(TimeInterval(index * 60)))
                .withSender(email: "friend@example.com", name: "Friend")
                .read()
                .inConversation(conversation)
            if index.isMultiple(of: 3) {
                builder = builder.fromMe()
            }
            _ = builder.build(in: viewContext)
        }
        try viewContext.save()

        let messagesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChatTranscriptReturnMarksReadHostedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: messagesDirectory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: messagesDirectory)
        }
        let htmlContentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        let contactsResolver = NobodyContactsResolver()
        let participantLoader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] }
        )
        let tokenManager = MockTokenManager()
        let authSession = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(suiteName: "ChatTranscriptReturnMarksReadHostedTests.\(UUID().uuidString)")!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        authSession.userEmail = "me@example.com"
        let dependencies = Dependencies(
            coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer),
            keychainService: MockKeychainService(),
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            contactsResolver: contactsResolver,
            htmlContentHandler: htmlContentHandler,
            participantLoader: participantLoader
        )
        let made = dependencies.makeChatDependencies()
        let pendingActionsManager = MockPendingActionsManager()
        let serializer = ConversationRollupMutationSerializer()
        let messageActions = MessageActions(
            coreDataStack: messageActionsStack,
            pendingActionsManager: pendingActionsManager,
            rollupMutationSerializer: serializer,
            syncRunCoordinator: SyncRunCoordinator()
        )
        let chatDependencies = ChatDependencies(
            session: made.session,
            content: made.content,
            messaging: ChatMessagingDependencies(
                messageActions: messageActions,
                outboundMessageCoordinator: made.messaging.outboundMessageCoordinator,
                outboundAttachmentContextBuilder: made.messaging.outboundAttachmentContextBuilder,
                outboundReplyContextBuilder: made.messaging.outboundReplyContextBuilder,
                composeForwardModeContextBuilder: made.messaging.composeForwardModeContextBuilder
            ),
            contacts: made.contacts,
            storage: ChatStorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: made.fullEmailOpener
        )
        let viewModel = ChatViewModel(
            conversation: conversation,
            chatDependencies: chatDependencies,
            conversationMutationSerializer: serializer,
            composerDirectory: ChatReplyComposerDirectory()
        )
        return Fixture(
            stack: stack,
            dependencies: dependencies,
            chatDependencies: chatDependencies,
            conversation: conversation,
            viewModel: viewModel,
            pendingActionsManager: pendingActionsManager,
            inboxLabelObjectID: inboxLabel.objectID,
            idSuffix: idSuffix,
            newestSeededDate: start.addingTimeInterval(TimeInterval((messageCount - 1) * 60))
        )
    }

    /// Saves one unread INBOX message, newer than every seeded row, on a background context,
    /// with the conversation's unread count as a sync's rollup leaves it.
    private func saveArrival(in fixture: Fixture) async throws -> (id: String, objectID: NSManagedObjectID) {
        let context = fixture.stack.newBackgroundContext()
        let conversationObjectID = fixture.conversation.objectID
        let inboxLabelObjectID = fixture.inboxLabelObjectID
        let id = "return-\(fixture.idSuffix)-arrival"
        let date = fixture.newestSeededDate.addingTimeInterval(60)
        let objectID: NSManagedObjectID = try await context.perform {
            let conversation = try XCTUnwrap(
                try context.existingObject(with: conversationObjectID) as? Conversation
            )
            let inboxLabel = try XCTUnwrap(
                try context.existingObject(with: inboxLabelObjectID) as? esc_chatmail.Label
            )
            let message = MessageBuilder()
                .withId(id)
                .withSubject("")
                .withBody("The mail that came in while nobody was looking.")
                .withSnippet("The mail that came in while nobody was looking.")
                .withDate(date)
                .withSender(email: "friend@example.com", name: "Friend")
                .unread()
                .inConversation(conversation)
                .build(in: context)
            message.addToLabels(inboxLabel)
            conversation.inboxUnreadCount = 1
            try context.obtainPermanentIDs(for: [message])
            try context.save()
            return message.objectID
        }
        return (id, objectID)
    }

    // MARK: - Helpers

    /// The transcript's scroll view: the one with the tallest content in the hosted hierarchy
    /// (the reply bar's field scrolls too, with far less).
    private func transcriptScrollView(in view: UIView) -> UIScrollView? {
        var scrollViews: [UIScrollView] = []
        var queue = [view]
        while let next = queue.popLast() {
            if let scrollView = next as? UIScrollView {
                scrollViews.append(scrollView)
            }
            queue.append(contentsOf: next.subviews)
        }
        return scrollViews.max { $0.contentSize.height < $1.contentSize.height }
    }

    /// Mounts `rootView` in a `NavigationStack`, as the iPhone pushes a chat, in a window from
    /// `makeTestHostWindow()` that keeps the window's safe area, laid out once, and hides the
    /// window at teardown.
    private func mountInNavigationStack<Content: View>(_ rootView: Content) throws -> UIViewController {
        let host = UIHostingController(rootView: NavigationStack {
            rootView
                .navigationTitle("Return")
                .navigationBarTitleDisplayMode(.inline)
        })
        let window = try makeTestHostWindow()
        window.rootViewController = host
        window.isHidden = false
        addTeardownBlock { @MainActor in
            window.isHidden = true
        }
        host.view.layoutIfNeeded()
        return host
    }

    /// Takes the chat out of its window, so its `onDisappear` stops the scroll state and the
    /// coordinator before the store goes.
    private func unmount(_ host: UIViewController) {
        host.view.window?.rootViewController = nil
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () async -> Bool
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
}

/// Whether someone can be looking at the chat, as the test says: what `ChatView` works out from
/// the scene's phase, the Mac's window and whatever covers the chat.
@MainActor
private final class ChatActivitySwitch: ObservableObject {
    @Published var isChatActiveAndUncovered = true
}

/// `ChatMessagesView` as `ChatView` mounts it on the iPhone, with a reply field focus of its
/// own, the chat's activity from the test's switch, and nothing else of the chat screen.
private struct ReturnHarness: View {
    let conversation: Conversation
    let viewModel: ChatViewModel
    let chatDependencies: ChatDependencies
    @ObservedObject var activity: ChatActivitySwitch
    let onInitialReveal: (ChatMessagesCoordinator.InitialRevealOutcome) -> Void
    /// Told each value of the switch once SwiftUI has delivered it to this view's tree, so
    /// the test knows the transcript holds it before mail arrives.
    let onActivityDelivered: (Bool) -> Void

    @FocusState private var isFieldFocused: Bool
    @StateObject private var focusBridge = ReplyFieldFocusBridge()

    var body: some View {
        ChatMessagesView(
            conversation: conversation,
            viewModel: viewModel,
            chatDependencies: chatDependencies,
            isEffectivelyOneToOneConversation: true,
            isChatActiveAndUncovered: activity.isChatActiveAndUncovered,
            bubbleStyle: .standard,
            composerStyle: .bar,
            isTextFieldFocused: ChatComposerFocus(fieldBinding: $isFieldFocused, bridge: focusBridge),
            onOpenFullMessage: { _, _ in },
            onInitialReveal: onInitialReveal
        )
        .onChange(of: activity.isChatActiveAndUncovered) { _, isChatActiveAndUncovered in
            onActivityDelivered(isChatActiveAndUncovered)
        }
    }
}
#endif
