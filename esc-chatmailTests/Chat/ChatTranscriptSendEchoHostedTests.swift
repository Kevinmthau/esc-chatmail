#if os(iOS)
import XCTest
import SwiftUI
import CoreData
import UIKit
import OSLog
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
/// And where the echo is laid out taller than the reply, the transcript must still end at its
/// end, whenever the echo comes (the second test).
///
/// Hygiene is the reveal suite's: a main-queue view context, `NobodyContactsResolver`, an
/// `HTMLContentHandler` in a temporary directory, the test's own auth session, message IDs
/// that carry a UUID, waits by wall-clock deadline, and a `MessageActions` over this test's
/// store with a `MockPendingActionsManager`.
///
/// HONEST SCOPE: an iPhone-sized window on one OS runtime and plain text rows. The rows are
/// saved as the send and the sync save theirs (the optimistic row by a context of its own, the
/// swap in one save), but no send runs, so nothing here is the post-send anchor's or the send's
/// own follow's, and the echo carries the text the reply was sent with, or in the second test a
/// longer text standing for whatever makes Gmail's copy taller. What is measured is the scroll
/// view's content height and offset, sampled every few milliseconds: a second bubble that came
/// and went between two samples would not be seen, and the one this guards against stayed for
/// 50 ms or more.
@MainActor
final class ChatTranscriptSendEchoHostedTests: XCTestCase {
    /// Revert-check: `unreportedOptimisticRowDeletions` in
    /// `VirtualScrollState.handleViewContextChange` answering an empty set grows the content
    /// by the echo's row and moves the offset with it, until the count check's reload.
    func testMountedTranscript_echoReplacingAnOptimisticReply_neverMovesTheTranscript() async throws {
        reportTheTranscriptsDiagnosticsOnFailure()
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

        let reply = try await storeOptimisticReply(in: fixture, shownBy: transcript, restingFor: 0.5)
        let heightBeforeEcho = transcript.contentSize.height
        let offsetBeforeEcho = transcript.contentOffset.y

        let echoGmailID = "send-echo-\(fixture.idSuffix)"
        markTimeline("saving the echo")
        let sync = try await saveEcho(of: reply, gmailID: echoGmailID, in: fixture)
        markTimeline("echo saved")

        var largestHeightChange: CGFloat = 0
        var largestOffsetChange: CGFloat = 0
        let sampleUntil = Date().addingTimeInterval(1.0)
        while Date() < sampleUntil {
            sampleGeometry(of: transcript)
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
        XCTAssertEqual(Self.distanceToBottom(of: transcript), 0, accuracy: 2)
        // The swap did happen, and reached the transcript's store.
        let optimisticID = reply.optimisticID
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

    /// Gmail's copy laid out taller than the reply it replaces, saved once every bottom follow
    /// has expired, as an echo that syncs back late is (a slow connection, a long upload). The
    /// copy still ends above the composer, with the transcript at its end: the swap arms a
    /// follow of its own for a reader at rest at the bottom
    /// (`ChatTranscriptEchoSwapFollowPolicy`). Without it the copy grew under the composer and
    /// the transcript was left 484 points above its end (this mount, 2026-12-13, the review of
    /// PR 748), where until that PR the echo's short life as a second bubble had raised the
    /// count, and the count's scroll had brought the transcript to its end (five of six runs
    /// of this test with the swap's detection off; the sixth stopped 298 points short).
    ///
    /// That the content grows at all is also what says the transcript took the swap: a
    /// transcript still showing the reply has the reply's height.
    ///
    /// Revert-check: without `sentReplyEchoSwaps.send()` in
    /// `VirtualScrollState.handleViewContextChange`, or with
    /// `ChatMessagesCoordinator.handleSentReplyEchoSwap` arming nothing, the wait for the
    /// transcript's end times out.
    ///
    /// HONEST SCOPE: the swap answers in two ways, and on this Mac's iOS 27.0 its follow scrolls
    /// on the growth's report before the scroll it parks for the echo's layout runs, so this
    /// test alone does not tell the two apart here. On CI's iOS 26.5 the follow never saw that
    /// report and the transcript stayed 484 points above its end (runs of `fc07bb4b5` and
    /// `91f3b5f5d`); the parked scroll is pinned by `ChatMessagesCoordinatorTests`'
    /// `testSentReplyEchoSwap_withNoGrowthReport_scrollsOnceTheEchosLayoutIsPublished`.
    func testMountedTranscript_echoTallerThanItsReply_afterEveryFollowExpired_endsAtTheBottom() async throws {
        reportTheTranscriptsDiagnosticsOnFailure()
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

        // At rest for longer than a follow's grace (3 s, slid by growth): the reveal's follow,
        // which the reply's own row slid, has expired when the echo is saved.
        let reply = try await storeOptimisticReply(in: fixture, shownBy: transcript, restingFor: 4.0)
        let heightBeforeEcho = transcript.contentSize.height

        let tallerText = (1...8)
            .map { "Line \($0) of what Gmail's copy of the reply says." }
            .joined(separator: "\n\n")
        markTimeline("saving the echo")
        _ = try await saveEcho(of: reply, gmailID: "send-echo-\(fixture.idSuffix)", body: tallerText, in: fixture)
        markTimeline("echo saved")

        await waitUntil(timeout: 10, pollIntervalNanoseconds: 4_000_000) {
            self.sampleGeometry(of: transcript)
            return transcript.contentSize.height > heightBeforeEcho + 100
        }
        let growth = transcript.contentSize.height - heightBeforeEcho
        await waitUntil(timeout: 5, pollIntervalNanoseconds: 4_000_000) {
            self.sampleGeometry(of: transcript)
            return abs(Self.distanceToBottom(of: transcript)) < 2
        }
        // And it stays there.
        var largestDistance: CGFloat = 0
        let sampleUntil = Date().addingTimeInterval(0.5)
        while Date() < sampleUntil {
            sampleGeometry(of: transcript)
            largestDistance = max(largestDistance, abs(Self.distanceToBottom(of: transcript)))
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        let measurement = XCTAttachment(
            string: "the echo grew the content by \(growth) pt; at rest at most \(largestDistance) pt from its end"
        )
        measurement.name = "Taller echo"
        measurement.lifetime = .keepAlways
        add(measurement)
        XCTAssertLessThan(largestDistance, 2, "The transcript left its end after the echo was laid out")
    }

    // MARK: - The reply and its echo

    private struct StoredReply {
        let optimisticID: String
        let rfcMessageID: String
        let objectID: NSManagedObjectID
        let date: Date
    }

    /// How far the transcript's visible bottom is above its content's end.
    private static func distanceToBottom(of transcript: UIScrollView) -> CGFloat {
        transcript.contentSize.height + transcript.adjustedContentInset.bottom - transcript.bounds.maxY
    }

    /// Stores the reply as a text reply's optimistic graph is stored, by a context of its own,
    /// and waits until the transcript shows it, has rested at its end for `rest` with the
    /// bubble's late layout done, and the view context no longer holds the optimistic message:
    /// the premise, since a merge that deletes it then has nothing to report.
    private func storeOptimisticReply(
        in fixture: Fixture,
        shownBy transcript: UIScrollView,
        restingFor rest: TimeInterval
    ) async throws -> StoredReply {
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
        markTimeline("reply saved")
        await waitUntil(timeout: 10) {
            self.sampleGeometry(of: transcript)
            return transcript.contentSize.height > contentHeightBeforeReply + 10 &&
                abs(Self.distanceToBottom(of: transcript)) < 2
        }
        var restingSince = Date()
        var restingHeight = transcript.contentSize.height
        await waitUntil(timeout: rest + 10, pollIntervalNanoseconds: 8_000_000) {
            self.sampleGeometry(of: transcript)
            if transcript.contentSize.height != restingHeight || abs(Self.distanceToBottom(of: transcript)) >= 2 {
                restingHeight = transcript.contentSize.height
                restingSince = Date()
            }
            return Date().timeIntervalSince(restingSince) > rest
        }
        let viewContext = fixture.viewContext
        await waitUntil(timeout: 5) {
            autoreleasepool { viewContext.registeredObject(for: optimisticObjectID) == nil }
        }
        return StoredReply(
            optimisticID: optimisticID,
            rfcMessageID: rfcMessageID,
            objectID: optimisticObjectID,
            date: replyDate
        )
    }

    /// Sync's save: Gmail's copy in, the optimistic row out. Returns the context that made it.
    private func saveEcho(
        of reply: StoredReply,
        gmailID: String,
        body: String = sendEchoReplyText,
        in fixture: Fixture
    ) async throws -> NSManagedObjectContext {
        let conversationObjectID = fixture.conversation.objectID
        let (optimisticObjectID, rfcMessageID, replyDate) = (reply.objectID, reply.rfcMessageID, reply.date)
        let sync = fixture.stack.newBackgroundContext()
        try await sync.perform {
            let conversation = try XCTUnwrap(
                try sync.existingObject(with: conversationObjectID) as? Conversation
            )
            sync.delete(try sync.existingObject(with: optimisticObjectID))
            let echo = Self.ownReply(id: gmailID, date: replyDate, in: conversation, context: sync, body: body)
            echo.messageId = rfcMessageID
            try sync.save()
        }
        return sync
    }

    // MARK: - What the transcript did, when a test fails

    /// When the test's diagnostics started (`reportTheTranscriptsDiagnosticsOnFailure`); the
    /// timeline's and the log lines' times count from it.
    private var diagnosticsStart = Date()
    /// What the test saw, in order: its own steps (`markTimeline`) and every change of the
    /// transcript's content height or offset it sampled (`sampleGeometry`).
    private var sampledTimeline: [String] = []
    private var lastSampledGeometry = ""

    /// Turns the transcript's chat-view diagnostics on for this test, in the unified log
    /// alone, and has a failure print and attach them with `sampledTimeline`; a test that
    /// passes reports nothing. CI runs these tests on another iOS runtime than this Mac's,
    /// and the first CI failure here (iOS 26, 2026-12-13, the review of PR 748) said only
    /// where the transcript ended, not what it did.
    private func reportTheTranscriptsDiagnosticsOnFailure() {
        let savedConfiguration = LoggerConfiguration.current
        LoggerConfiguration.current.enabledDiagnostics.insert(.chatView)
        diagnosticsStart = Date()
        addTeardownBlock { @MainActor [weak self] in
            LoggerConfiguration.current = savedConfiguration
            // The failure count, not `hasSucceeded`, which reads false until the run has
            // stopped, so during teardown for every test (it printed a passing test's report
            // on CI).
            guard let self, (self.testRun?.totalFailureCount ?? 0) > 0 else { return }
            let report = (["timeline:"] + self.sampledTimeline + ["chat-view diagnostics:"]
                + Self.chatViewDiagnostics(since: self.diagnosticsStart))
                .joined(separator: "\n")
            print("ChatTranscriptSendEchoHostedTests failure report\n\(report)\nend of report")
            let attachment = XCTAttachment(string: report)
            attachment.name = "Transcript diagnostics"
            attachment.lifetime = .keepAlways
            self.add(attachment)
        }
    }

    private func markTimeline(_ step: String) {
        sampledTimeline.append(String(format: "%.3f ", Date().timeIntervalSince(diagnosticsStart)) + step)
    }

    private func sampleGeometry(of transcript: UIScrollView) {
        let geometry = String(
            format: "height=%.1f offset=%.1f fromEnd=%.1f",
            transcript.contentSize.height,
            transcript.contentOffset.y,
            Self.distanceToBottom(of: transcript)
        )
        guard geometry != lastSampledGeometry else { return }
        lastSampledGeometry = geometry
        markTimeline(geometry)
    }

    /// This process's log lines from the transcript's subsystem since `start`.
    private static func chatViewDiagnostics(since start: Date) -> [String] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let entries = try store.getEntries(
                at: store.position(date: start),
                matching: NSPredicate(format: "subsystem == %@", LogCategory.ui.subsystem)
            )
            // The position is approximate: lines from earlier tests come with it.
            return entries.compactMap { entry -> String? in
                guard let log = entry as? OSLogEntryLog, log.date >= start else { return nil }
                return String(format: "%.3f ", log.date.timeIntervalSince(start)) + log.composedMessage
            }
        } catch {
            return ["The log could not be read: \(error.localizedDescription)"]
        }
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
        context: NSManagedObjectContext,
        body: String = sendEchoReplyText
    ) -> Message {
        MessageBuilder()
            .withId(id)
            .withSubject("")
            .withBody(body)
            .withSnippet(body)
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

/// What the reply says, and its echo where a test gives the echo no text of its own.
private let sendEchoReplyText = "Sounds good, see you then!"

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
