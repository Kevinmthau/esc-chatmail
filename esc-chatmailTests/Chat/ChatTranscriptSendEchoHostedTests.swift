#if os(iOS)
import XCTest
import SwiftUI
import CoreData
import UIKit
@testable import esc_chatmail

/// The chat transcript mounted over a seeded store, as `ChatTranscriptRevealHostedTests` mounts
/// it, while sync replaces the user's just-sent reply with Gmail's copy of it: the echo's insert
/// and the optimistic row's delete in one background save, merged into the view context by
/// itself, as the app's is.
///
/// The swap must not move the transcript. It did, after every reply: the merge named the
/// echo's insert and no deletion, because nothing in a mounted chat keeps the optimistic
/// `Message` registered in the view context, so the echo was appended as a second bubble
/// under the first, the transcript scrolled up by that row, and 50 ms later the count check
/// reloaded the window and it dropped back (Kevin, 2026-12-12: "the chat bubble jumps
/// around"; `VirtualScrollState.unreportedOptimisticRowDeletions`). `VirtualScrollStateArrivalTests`'
/// echo test passed throughout, because that test held the message. Here nothing holds it,
/// and the test says so before the echo is saved.
///
/// Hygiene is the reveal suite's: a main-queue view context, `NobodyContactsResolver`, an
/// `HTMLContentHandler` in a temporary directory, the test's own auth session, message IDs
/// that carry a UUID, waits by wall-clock deadline, and a `MessageActions` over this test's
/// store with a `MockPendingActionsManager`.
///
/// HONEST SCOPE: an iPhone-sized window on one OS runtime and plain text rows. The rows are
/// saved as the send and the sync save theirs (the optimistic row by a context of its own, the
/// swap in one save), but no send runs, so nothing here is the post-send anchor's, and the echo
/// carries the text the reply was sent with. What is measured is the scroll view's content
/// height and offset, sampled every few milliseconds: a second bubble that came and went
/// between two samples would not be seen, and the one this guards against stayed for 50 ms or
/// more.
@MainActor
final class ChatTranscriptSendEchoHostedTests: XCTestCase {
    /// Revert-check: `unreportedOptimisticRowDeletions` in
    /// `VirtualScrollState.handleViewContextChange` answering an empty set grows the content
    /// by the echo's row and moves the offset with it, until the count check's reload.
    func testMountedTranscript_echoReplacingAnOptimisticReply_neverMovesTheTranscript() async throws {
        let fixture = try makeFixture(messageCount: 30)
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let host = try mountInNavigationStack(
            EchoHarness(
                conversation: fixture.conversation,
                viewModel: fixture.viewModel,
                chatDependencies: fixture.chatDependencies,
                onInitialReveal: { outcomes.append($0) }
            )
            .environmentObject(fixture.dependencies)
        )
        defer { unmount(host) }
        await waitUntil(timeout: 10) { !outcomes.isEmpty }
        guard case .confirmed? = outcomes.first else {
            return XCTFail("The reveal was not confirmed: \(outcomes)")
        }
        let transcript = try XCTUnwrap(transcriptScrollView(in: host.view))
        func distanceToBottom() -> CGFloat {
            transcript.contentSize.height + transcript.adjustedContentInset.bottom
                - transcript.bounds.maxY
        }

        // The reply, stored as a text reply's optimistic graph is: by a context of its own.
        let contentHeightBeforeReply = transcript.contentSize.height
        let optimisticID = UUID().uuidString
        let rfcMessageID = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        let replyDate = fixture.newestSeededDate.addingTimeInterval(60)
        let conversationObjectID = fixture.conversation.objectID
        let writer = fixture.stack.newBackgroundContext()
        let optimisticObjectID = try await writer.perform {
            let conversation = try XCTUnwrap(
                try writer.existingObject(with: conversationObjectID) as? Conversation
            )
            let message = Self.ownReply(id: optimisticID, date: replyDate, in: conversation, context: writer)
            message.messageId = rfcMessageID
            try writer.obtainPermanentIDs(for: [message])
            try writer.save()
            return message.objectID
        }
        await waitUntil(timeout: 10) {
            transcript.contentSize.height > contentHeightBeforeReply + 10 && abs(distanceToBottom()) < 2
        }
        // At rest at the bottom, with the bubble's late layout done.
        var restingSince = Date()
        var restingHeight = transcript.contentSize.height
        await waitUntil(timeout: 10, pollIntervalNanoseconds: 8_000_000) {
            if transcript.contentSize.height != restingHeight || abs(distanceToBottom()) >= 2 {
                restingHeight = transcript.contentSize.height
                restingSince = Date()
            }
            return Date().timeIntervalSince(restingSince) > 0.5
        }
        // The premise: the view context no longer holds the optimistic message, so a merge
        // that deletes it has nothing to report.
        let viewContext = fixture.viewContext
        await waitUntil(timeout: 5) {
            autoreleasepool { viewContext.registeredObject(for: optimisticObjectID) == nil }
        }
        let heightBeforeEcho = transcript.contentSize.height
        let offsetBeforeEcho = transcript.contentOffset.y

        // Sync's save: Gmail's copy in, the optimistic row out.
        let echoGmailID = "send-echo-\(fixture.idSuffix)"
        let sync = fixture.stack.newBackgroundContext()
        try await sync.perform {
            let conversation = try XCTUnwrap(
                try sync.existingObject(with: conversationObjectID) as? Conversation
            )
            sync.delete(try sync.existingObject(with: optimisticObjectID))
            let echo = Self.ownReply(id: echoGmailID, date: replyDate, in: conversation, context: sync)
            echo.messageId = rfcMessageID
            try sync.save()
        }

        var largestHeightChange: CGFloat = 0
        var largestOffsetChange: CGFloat = 0
        let sampleUntil = Date().addingTimeInterval(1.0)
        while Date() < sampleUntil {
            largestHeightChange = max(largestHeightChange, abs(transcript.contentSize.height - heightBeforeEcho))
            largestOffsetChange = max(largestOffsetChange, abs(transcript.contentOffset.y - offsetBeforeEcho))
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        let measurement = XCTAttachment(
            string: "content height moved by at most \(largestHeightChange) pt, offset by at most \(largestOffsetChange) pt"
        )
        measurement.name = "Echo swap"
        measurement.lifetime = .keepAlways
        add(measurement)

        XCTAssertLessThan(largestHeightChange, 1, "A second row was laid out while the echo replaced the reply")
        XCTAssertLessThan(largestOffsetChange, 1, "The transcript scrolled while the echo replaced the reply")
        XCTAssertEqual(distanceToBottom(), 0, accuracy: 2)
        // The swap did happen, and reached the transcript's store.
        let stored: (optimistic: Int, echo: Int) = try await sync.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", optimisticID)
            let optimisticCount = try sync.count(for: request)
            request.predicate = NSPredicate(format: "id == %@", echoGmailID)
            return (optimisticCount, try sync.count(for: request))
        }
        XCTAssertEqual(stored.optimistic, 0)
        XCTAssertEqual(stored.echo, 1)
    }

    // MARK: - Fixture

    private struct Fixture {
        let stack: TestCoreDataStack
        let viewContext: NSManagedObjectContext
        let dependencies: Dependencies
        let chatDependencies: ChatDependencies
        let conversation: Conversation
        let viewModel: ChatViewModel
        let idSuffix: String
        let newestSeededDate: Date
    }

    private nonisolated static func ownReply(
        id: String,
        date: Date,
        in conversation: Conversation,
        context: NSManagedObjectContext
    ) -> Message {
        MessageBuilder()
            .withId(id)
            .withSubject("")
            .withBody("Sounds good, see you then!")
            .withSnippet("Sounds good, see you then!")
            .withDate(date)
            .withSender(email: "me@example.com", name: "Me")
            .read()
            .fromMe()
            .inConversation(conversation)
            .build(in: context)
    }

    private func makeFixture(messageCount: Int) throws -> Fixture {
        let stack = TestCoreDataStack()
        let messageActionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
        let viewContext: NSManagedObjectContext = messageActionsStack.viewContext
        // Both saves are background saves; the transcript learns of them from their merge
        // into its view context, as the app's does.
        viewContext.automaticallyMergesChangesFromParent = true
        let conversation = ConversationBuilder()
            .withDisplayName("Echo")
            .visible()
            .recentlyActive()
            .asPersonal()
            .build(in: viewContext)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let idSuffix = UUID().uuidString
        for index in 0..<messageCount {
            var builder = MessageBuilder()
                .withId("send-echo-\(idSuffix)-\(String(format: "%03d", index))")
                .withSubject("")
                .withBody("Message \(index) in the chat the reply is sent in.")
                .withSnippet("Message \(index) in the chat the reply is sent in.")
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
            .appendingPathComponent("ChatTranscriptSendEchoHostedTests-\(UUID().uuidString)", isDirectory: true)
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
            userDefaults: UserDefaults(suiteName: "ChatTranscriptSendEchoHostedTests.\(UUID().uuidString)")!,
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
        let serializer = ConversationRollupMutationSerializer()
        let messageActions = MessageActions(
            coreDataStack: messageActionsStack,
            pendingActionsManager: MockPendingActionsManager(),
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
            viewContext: viewContext,
            dependencies: dependencies,
            chatDependencies: chatDependencies,
            conversation: conversation,
            viewModel: viewModel,
            idSuffix: idSuffix,
            newestSeededDate: start.addingTimeInterval(TimeInterval((messageCount - 1) * 60))
        )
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
                .navigationTitle("Echo")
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

/// `ChatMessagesView` as `ChatView` mounts it on the iPhone, with a reply field focus of its
/// own and nothing else of the chat screen.
private struct EchoHarness: View {
    let conversation: Conversation
    let viewModel: ChatViewModel
    let chatDependencies: ChatDependencies
    let onInitialReveal: (ChatMessagesCoordinator.InitialRevealOutcome) -> Void

    @FocusState private var isFieldFocused: Bool
    @StateObject private var focusBridge = ReplyFieldFocusBridge()

    var body: some View {
        ChatMessagesView(
            conversation: conversation,
            viewModel: viewModel,
            chatDependencies: chatDependencies,
            isEffectivelyOneToOneConversation: true,
            isChatActiveAndUncovered: true,
            bubbleStyle: .standard,
            composerStyle: .bar,
            isTextFieldFocused: ChatComposerFocus(fieldBinding: $isFieldFocused, bridge: focusBridge),
            onOpenFullMessage: { _, _ in },
            onInitialReveal: onInitialReveal
        )
    }
}
#endif
