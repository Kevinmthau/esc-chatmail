import XCTest
import CoreData
import SwiftUI
@testable import esc_chatmail

/// What makes two transcript rows' bubbles equal, which is what lets the transcript skip a
/// row's body (`MessageBubble`'s `==`, shown through `.equatable()`; architecture review
/// 2026-11, chat-transcript-ui#4).
///
/// The fixtures live on this suite's main-queue context, never `stack.viewContext`, which is
/// private-queue: the mapper reads the message on the calling thread. In the default plan and in
/// `Mac.xctestplan`, so its bubbles take inert services (`InertBubbleFullEmailOpener`,
/// `InertBubbleSourceWarmer`) rather than the shared reader pool and source loader, whose loaders
/// are the real container's on the Mac. The Mac layout test mounts a bubble with isolated
/// dependencies and a gated loader.
@MainActor
final class MessageBubbleInputsTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// Two passes of the transcript build two bubbles for one row with new closures each time.
    /// With nothing else different they are equal, so the second pass skips the row's body.
    ///
    /// HONEST SCOPE: Swift cannot compare closures, so no plausible edit makes `MessageBubble.==`
    /// read them, and a synthesized `==` does not compile. This fails for an `==` stricter than
    /// the inputs (checked with `lhs.inputs == rhs.inputs && false`).
    func testBubbles_differingOnlyInTheirClosures_areEqual() {
        let row = makeRow()
        var firstPassCalls = 0
        var secondPassCalls = 0

        let first = makeBubble(row: row, onSendRecoveryAction: { _ in firstPassCalls += 1 })
        let second = makeBubble(row: row, onSendRecoveryAction: { _ in secondPassCalls += 1 })

        XCTAssertTrue(first == second)
        XCTAssertEqual(firstPassCalls + secondPassCalls, 0)
    }

    /// The receipt moving to a newer row redraws both rows.
    ///
    /// Revert-check: `MessageBubble.==` comparing `inputs.message` alone (an input kept beside
    /// the struct, not in it) makes the two equal.
    func testBubbles_differingInWhetherNewest_areNotEqual() {
        let row = makeRow()

        XCTAssertFalse(makeBubble(row: row, isNewestInTranscript: true) == makeBubble(row: row, isNewestInTranscript: false))
    }

    /// A contacts change redraws every row, which reloads its sender.
    ///
    /// Revert-check: `MessageBubble.==` comparing `inputs.message` alone makes the two equal.
    func testBubbles_differingInContactRefreshToken_areNotEqual() {
        let row = makeRow()

        XCTAssertFalse(makeBubble(row: row, contactRefreshToken: 1) == makeBubble(row: row, contactRefreshToken: 2))
    }

    /// A verdict stamped while the row is mounted redraws it (the row model differs) without
    /// restarting its load (its load signature does not).
    ///
    /// Revert-check: `MessageBubble.==` comparing the row's `loadSignatureComponents` and ID in
    /// place of the whole row makes the two equal.
    func testBubbles_differingOnlyInTheStoredVerdict_areNotEqualAndKeepTheirLoadSignature() {
        let message = MessageBuilder()
            .withId("inputs-verdict-\(UUID().uuidString)")
            .build(in: viewContext)
        message.chatPreviewText = "Stored preview"
        message.storedRichContentVerdict = .notRich
        let notRich = ChatMessageRowModelMapper.map(message)
        message.storedRichContentVerdict = .rich
        let rich = ChatMessageRowModelMapper.map(message)

        XCTAssertFalse(makeBubble(row: notRich) == makeBubble(row: rich))
        XCTAssertEqual(notRich.loadSignatureComponents, rich.loadSignatureComponents)
    }

    /// Each of the other inputs redraws the row it changes.
    ///
    /// Revert-check: `MessageBubble.==` comparing `inputs.message` alone makes every assertion
    /// but the last fail.
    func testBubbles_differingInAnyOtherInput_areNotEqual() {
        let row = makeRow()
        let base = makeBubble(row: row)

        XCTAssertFalse(base == makeBubble(row: row, prefetchedSenderName: "Someone"))
        XCTAssertFalse(base == makeBubble(row: row, isEffectivelyOneToOneConversation: false))
        XCTAssertFalse(base == makeBubble(row: row, runPlacement: ChatTranscriptRunPlacement(
            startsRun: false,
            endsRun: false,
            separatorDate: nil,
            topPadding: 0
        )))
        XCTAssertFalse(base == makeBubble(row: row, transcriptWidth: 500))
        XCTAssertFalse(base == makeBubble(row: row, style: .mac))
        XCTAssertFalse(base == makeBubble(row: makeRow()))
    }

    /// Everything `MessageBubble` stores is its inputs, its three services, its view model,
    /// two environment values, three `@State`s and three closures, so a value added beside them
    /// fails this. `==` compares `inputs` alone, and a value stored outside it would let a row
    /// whose value changed keep its old body.
    ///
    /// The labels are compared without their leading underscores, as
    /// `FullEmailEntryPointPresentationTests.storedPropertyNames` compares them: Xcode 26's
    /// `@State` stores `_name` and Xcode 27's `__name`, and the other property wrappers `_name`.
    ///
    /// Revert-check: adding `private let probe = 0` to `MessageBubble` fails this.
    func testBubble_storesOnlyItsInputsServicesStateAndClosures() {
        let labels = Mirror(reflecting: makeBubble(row: makeRow())).children
            .compactMap(\.label)
            .map { String($0.drop { $0 == "_" }) }

        XCTAssertEqual(labels.sorted(), [
            "dynamicTypeSize",
            "fullEmailOpener",
            "inputs",
            "isSendingRevealDue",
            "isShowingSendRecovery",
            "layoutDirection",
            "onOpenFullMessage",
            "onSendRecoveryAction",
            "onSentReplyEchoContentPublished",
            "originalEmailSourceWarmer",
            "pendingSendRecoveryAction",
            "viewModel"
        ])
    }

    #if os(macOS)
    /// The Mac's first row of a group run includes its sender from the first layout.
    func testMacGroupRow_senderLookupGated_keepsOneHeight() async throws {
        let message = MessageBuilder().withId("mac-seed-\(UUID().uuidString)")
            .withSender(email: "alice@example.test", name: "Alice Header")
            .withSubject("Re: Update").withBody("Hello team").build(in: viewContext)
        let row = ChatMessageRowModelMapper.map(message)
        let loader = GatedMessageBubbleLoader(
            senderResults: [MessageBubbleSenderResult(name: "Alice Contact", avatarURL: nil, imageData: nil)],
            contentResults: [], gatedCallIndex: 1
        )
        let tokenManager = MockTokenManager()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bubble-mac-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coreDataStack = CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
        let dependencies = Dependencies(
            coreDataStack: coreDataStack,
            authSession: AuthSession(tokenManagerProvider: { MockTokenManager() }, keychainService: MockKeychainService(),
                userDefaults: UserDefaults(suiteName: "bubble-mac-\(UUID().uuidString)")!,
                clearConversationCaches: {}, cleanupDownloads: {}, resetCoreDataStore: {}, clearAttachmentCache: {}),
            tokenManager: tokenManager, gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            contactsResolver: NobodyContactsResolver(), htmlContentHandler: HTMLContentHandler(messagesDirectory: directory),
            attachmentDownloader: AttachmentDownloader(apiClient: MockGmailAPIClient(), coreDataStack: coreDataStack)
        )
        let host = MacOffscreenHost(window: try makeTestHostWindow(), size: CGSize(width: 370, height: 300),
            rootView: MessageBubble(message: row, messageBubbleLoader: loader,
                fullEmailOpener: InertBubbleFullEmailOpener(), originalEmailSourceWarmer: InertBubbleSourceWarmer(),
                prefetchedSenderName: row.prefetchedSenderName, isEffectivelyOneToOneConversation: false,
                transcriptWidth: 370, style: .mac, onOpenFullMessage: { _, _ in }, onSendRecoveryAction: { _ in },
                onSentReplyEchoContentPublished: {})
                .frame(width: 370).fixedSize(horizontal: false, vertical: true)
                .environment(\.managedObjectContext, viewContext).environmentObject(dependencies))
        defer { host.close() }
        let first = host.hostingView.fittingSize.height
        let entered = await loader.waitForGateEntry()
        XCTAssertTrue(entered)
        await loader.release()
        try await Task.sleep(nanoseconds: 200_000_000)
        host.settle()
        let settled = host.hostingView.fittingSize.height
        XCTAssertEqual(first, settled, accuracy: 0.5)
    }
    #endif

    // MARK: - Helpers

    private func makeRow() -> ChatMessageRowModel {
        let message = MessageBuilder()
            .withId("inputs-\(UUID().uuidString)")
            .withBody("Hello")
            .build(in: viewContext)
        return ChatMessageRowModelMapper.map(message)
    }

    private func makeBubble(
        row: ChatMessageRowModel,
        prefetchedSenderName: String? = nil,
        isEffectivelyOneToOneConversation: Bool = true,
        contactRefreshToken: Int = 0,
        runPlacement: ChatTranscriptRunPlacement = .alone,
        transcriptWidth: CGFloat = 390,
        isNewestInTranscript: Bool = false,
        style: MessageBubbleStyle = .standard,
        onSendRecoveryAction: @escaping (FailedSendRecoveryPolicy.Action) -> Void = { _ in }
    ) -> MessageBubble {
        MessageBubble(
            message: row,
            messageBubbleLoader: MockMessageBubbleLoader(senderResults: [], contentResults: []),
            fullEmailOpener: InertBubbleFullEmailOpener(),
            originalEmailSourceWarmer: InertBubbleSourceWarmer(),
            prefetchedSenderName: prefetchedSenderName,
            isEffectivelyOneToOneConversation: isEffectivelyOneToOneConversation,
            contactRefreshToken: contactRefreshToken,
            runPlacement: runPlacement,
            transcriptWidth: transcriptWidth,
            isNewestInTranscript: isNewestInTranscript,
            style: style,
            onOpenFullMessage: { _, _ in },
            onSendRecoveryAction: onSendRecoveryAction,
            onSentReplyEchoContentPublished: {}
        )
    }
}

/// A reader opener that opens nothing, for bubbles that are compared and never mounted.
@MainActor
private final class InertBubbleFullEmailOpener: FullEmailOpening {
    func preparedOpenArtifact(
        request: OriginalEmailWarmRequest,
        message: Message?,
        width: CGFloat?
    ) -> EmailReaderPreparedArtifact? {
        nil
    }

    func warm(request: OriginalEmailWarmRequest, message: Message?) async {}

    func prewarmOnOpen(message: Message) {}
}

/// A source warmer that warms nothing, for bubbles that are compared and never mounted.
private struct InertBubbleSourceWarmer: OriginalEmailSourceWarming {
    func warmOriginalEmailSource(request: OriginalEmailWarmRequest) async {}
}
