#if os(iOS)
import XCTest
import SwiftUI
import CoreData
import UIKit
@testable import esc_chatmail

/// Where the reply bar sits when it is taller than the room it is offered, in the transcript
/// mounted as the iPhone's chat mounts it.
///
/// The composer keeps the keyboard's safe area (`ChatMessagesView.body`), so the room it is
/// offered is what is left between the navigation bar and the keyboard. In landscape that was
/// about 100 points on an iPhone 17 Pro, and a bar with an attachment strip, or one at an
/// accessibility text size, cannot shrink to it. A view taller than what it is offered is
/// centred on it, so half of what the bar lacked went under the keyboard, the field and Send
/// with it. The frame the composer is in takes any height and holds the bar at its bottom edge.
///
/// With a real keyboard this was measured once, by a probe that mounted this view in the test
/// host on the iOS 27.0 simulator in landscape and is not kept: the distance from the field's
/// bottom to the keyboard's top, 16 points wherever the bar fits, was -13 with one attachment,
/// -40 with one at AX3, -2 at AX3 and -17 at AX5 without the frame, and 16 in each with it.
/// Wherever the bar fits the frame changed nothing: the field's frame and what UIKit hit-tests
/// down the middle of the chat were the same with and without it, in portrait and landscape,
/// keyboard up and down.
///
/// HONEST SCOPE: no keyboard is raised here, because the software keyboard does not show on
/// every runner. The short room is made with the hosting controller's additional bottom
/// safe-area inset, which is a container inset and not the keyboard's, so this pins the
/// placement alone: a bar taller than its room keeps its bottom on the room's. That the
/// composer follows the keyboard at all is not something this test would notice.
@MainActor
final class ChatComposerPlacementHostedTests: XCTestCase {
    /// Revert-check: deleting `.frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)`
    /// from the composer in `ChatMessagesView.body` centres the taller bar on its room, and the
    /// field's bottom lands below the room's bottom edge (by 5 points on the iOS 27.0 simulator)
    /// instead of as far above it as it rests (16).
    func testReplyBar_tallerThanItsRoom_keepsItsBottomOnTheRoomsBottomEdge() async throws {
        let fixture = try makeFixture(messageCount: 12)
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let host = try mountInNavigationStack(
            PlacementHarness(
                conversation: fixture.conversation,
                viewModel: fixture.viewModel,
                chatDependencies: fixture.chatDependencies,
                onInitialReveal: { outcomes.append($0) }
            )
            .environmentObject(fixture.dependencies)
        )
        defer { unmount(host) }
        await waitUntil(timeout: 10) { !outcomes.isEmpty }

        let window = try XCTUnwrap(host.view.window)
        let field = try XCTUnwrap(replyField(in: host.view), "The hosted chat has no reply field")
        let transcript = try XCTUnwrap(transcriptScrollView(in: host.view))

        // At rest: how far the field's bottom is above the bottom edge of the chat's room.
        let restingRoomBottom = window.bounds.maxY - host.view.safeAreaInsets.bottom
        let restingFieldFrame = field.convert(field.bounds, to: nil)
        let restingGap = restingRoomBottom - restingFieldFrame.maxY
        XCTAssertGreaterThan(restingGap, 0, "The field rests above the room's bottom edge: \(restingFieldFrame)")

        // Leave the chat less room than the field's own row needs, let alone its bar.
        let roomTop = transcript.convert(transcript.bounds, to: nil).minY + transcript.adjustedContentInset.top
        let room: CGFloat = 40
        XCTAssertGreaterThan(
            restingFieldFrame.height + 2 * restingGap,
            room,
            "The field's row must be taller than the room, or this pins nothing"
        )
        let roomBottom = roomTop + room
        XCTAssertLessThan(roomBottom, restingFieldFrame.minY, "The room ends above where the bar rests")
        host.additionalSafeAreaInsets.bottom = restingRoomBottom - roomBottom
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await waitUntil(timeout: 5) {
            field.convert(field.bounds, to: nil).maxY < restingFieldFrame.minY
        }
        await waitUntilFrameSettles(of: field)

        let shortRoomBottom = window.bounds.maxY - host.view.safeAreaInsets.bottom
        XCTAssertEqual(shortRoomBottom, roomBottom, accuracy: 0.5)
        let fieldFrame = field.convert(field.bounds, to: nil)
        XCTAssertEqual(
            shortRoomBottom - fieldFrame.maxY,
            restingGap,
            accuracy: 0.5,
            "The field's bottom stays as far above the room's bottom edge as it rests: field \(fieldFrame), room \(roomTop)...\(shortRoomBottom), resting gap \(restingGap)"
        )
    }

    // MARK: - Fixture

    private struct Fixture {
        let stack: TestCoreDataStack
        let dependencies: Dependencies
        let chatDependencies: ChatDependencies
        let conversation: Conversation
        let viewModel: ChatViewModel
    }

    /// As `ChatTranscriptRevealHostedTests` builds its own, whose header says what each part
    /// keeps away from: a main-queue view context, every row read, nobody in Contacts, the
    /// chat's body files in a temporary directory, an auth session of the test's own.
    private func makeFixture(messageCount: Int) throws -> Fixture {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder()
            .withDisplayName("Placement")
            .visible()
            .recentlyActive()
            .asPersonal()
            .build(in: viewContext)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let idSuffix = UUID().uuidString
        for index in 0..<messageCount {
            let body = "Message \(index) in the transcript the composer is placed over."
            var builder = MessageBuilder()
                .withId("placement-\(idSuffix)-\(String(format: "%03d", index))")
                .withSubject("")
                .withBody(body)
                .withSnippet(body)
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
            .appendingPathComponent("ChatComposerPlacementHostedTests-\(UUID().uuidString)", isDirectory: true)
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
            userDefaults: UserDefaults(suiteName: "ChatComposerPlacementHostedTests.\(UUID().uuidString)")!,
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
        // The chat's own view context is this suite's main-queue one, which holds the
        // fixtures, as the app's chat holds the app's main-queue view context.
        let chatDependencies = ChatDependencies(
            session: made.session,
            content: made.content,
            messaging: made.messaging,
            contacts: made.contacts,
            storage: ChatStorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: made.fullEmailOpener
        )
        let viewModel = ChatViewModel(conversation: conversation, chatDependencies: chatDependencies)
        return Fixture(
            stack: stack,
            dependencies: dependencies,
            chatDependencies: chatDependencies,
            conversation: conversation,
            viewModel: viewModel
        )
    }

    // MARK: - Helpers

    /// The reply bar's field: the hosted chat's one text view.
    private func replyField(in view: UIView) -> UIView? {
        var queue = [view]
        while let next = queue.popLast() {
            if next is UITextView || next is UITextField {
                return next
            }
            queue.append(contentsOf: next.subviews)
        }
        return nil
    }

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
                .navigationTitle("Placement")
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

    /// Waits until `view`'s frame in its window has stayed the same for a quarter of a second.
    private func waitUntilFrameSettles(of view: UIView, timeout: TimeInterval = 5.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        var lastFrame = view.convert(view.bounds, to: nil)
        var unchangedSince = Date()
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            let frame = view.convert(view.bounds, to: nil)
            if frame != lastFrame {
                lastFrame = frame
                unchangedSince = Date()
            } else if Date().timeIntervalSince(unchangedSince) >= 0.25 {
                return
            }
        }
        XCTFail("The view's frame did not settle: \(lastFrame)")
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

/// `ChatMessagesView` as `ChatView` mounts it on the iPhone, with a reply field focus of its
/// own and nothing else of the chat screen.
private struct PlacementHarness: View {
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
