import CoreData
import SwiftUI
import XCTest
@testable import esc_chatmail

/// The participant info `ChatViewModel` keeps for the Mac chat header's avatar: what
/// `loadResolvedDisplayName()` publishes, and what `cachedParticipantInfo()` reads from the
/// rollup cache the conversation's row filled.
///
/// The chat and the row must ask `ParticipantLoader` for the same number of participants: the
/// number is part of the rollup cache's key, so with two numbers the chat loads and caches a
/// second copy of what the row already holds and never finds the row's
/// (`ConversationRowView.maxDisplayedParticipants`). Each test here stands in for the row with
/// the row's own number, 4, written out.
///
/// Fixtures live in a `TestCoreDataStack` main-queue context
/// (`makeMainQueueViewContext()`): the view model is `@MainActor` and reads the conversation
/// directly. Contacts are never asked: the loader gets a resolver that knows nobody and its
/// own photo loader.
@MainActor
final class ChatViewModelHeaderParticipantsTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var context: NSManagedObjectContext!

    override func setUp() async throws {
        try await super.setUp()
        stack = TestCoreDataStack()
        context = stack.makeMainQueueViewContext()
    }

    override func tearDown() async throws {
        context = nil
        stack = nil
        try await super.tearDown()
    }

    /// Revert-check: deleting `self.participantInfo = info` from
    /// `ChatViewModel.loadResolvedDisplayName()` makes this fail: the view model would keep
    /// only the name and the count, as before, and the header would never have a photo of its
    /// own.
    func testLoadResolvedDisplayName_publishesTheParticipantsItLoadedWithTheirPhotos() async {
        let loader = makeLoader(photoURLs: ["https://example.com/ada.png"])
        let conversation = makeConversation(name: "Ada Lovelace", email: "ada@example.com")
        let viewModel = makeViewModel(conversation: conversation, loader: loader)
        XCTAssertNil(viewModel.participantInfo)

        viewModel.loadResolvedDisplayName()
        await waitUntil { viewModel.participantInfo != nil }

        XCTAssertEqual(viewModel.participantInfo?.avatarDisplayNames, ["Ada Lovelace"])
        XCTAssertEqual(
            viewModel.participantInfo?.avatarPhotos.map { $0?.url },
            ["https://example.com/ada.png"]
        )
        XCTAssertEqual(viewModel.resolvedDisplayName, "Ada Lovelace")
        XCTAssertEqual(viewModel.effectiveParticipantCount, 1)
    }

    func testCachedParticipantInfo_rowsEntryOlderThanTheTTL_isStillTheRowsEntry() async throws {
        let loader = makeLoader(photoURLs: [], ttl: 0.05)
        let conversation = makeConversation(name: "Ada Lovelace", email: "ada@example.com")
        let viewModel = makeViewModel(conversation: conversation, loader: loader)
        await loadAsTheRowDoes(conversation, loader: loader)
        try await Task.sleep(for: .milliseconds(75))

        XCTAssertEqual(viewModel.cachedParticipantInfo()?.formattedDisplayName, "Ada Lovelace")
    }

    func testCachedParticipantInfo_photoGoneFromTheResolver_stillGivesTheNames() async {
        let photos = ProfilePhotoResolver(contactsResolver: PhotoContact())
        let loader = ParticipantLoader(
            photoResolver: photos,
            contactsResolver: NobodyContactsResolver(),
            currentUserAliasesProvider: { _, _ in [] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            rollupDependencyTracker: ParticipantRollupDependencyTracker(notificationCenter: NotificationCenter())
        )
        let conversation = makeConversation(name: "Ada Lovelace", email: "ada@example.com")
        let viewModel = makeViewModel(conversation: conversation, loader: loader)
        await loadAsTheRowDoes(conversation, loader: loader)
        XCTAssertEqual(viewModel.cachedParticipantInfo()?.photos.first?.imageData, Data([1]))

        await photos.clearCache()

        let displayed = viewModel.cachedParticipantInfo()
        XCTAssertEqual(displayed?.formattedDisplayName, "Ada Lovelace")
        XCTAssertEqual(displayed?.photos.count, 0)
    }

    private struct PhotoContact: ContactsResolving {
        func ensureAuthorization() async throws {}
        func lookup(email: String) async -> ContactMatch? {
            ContactMatch(displayName: "Ada Lovelace", email: email, imageData: Data([1]), contactIdentifier: "ada")
        }
        func prewarm(emails: [String]) async {}
    }

    /// The chat's load fills the cache entry the row reads, so opening a chat never costs the
    /// list a second load of the same participants.
    ///
    /// Revert-check: changing `ChatViewModel.rollupMaxParticipants` to 5 makes this fail: the
    /// chat's load would be cached under a key the row never asks for.
    func testLoadResolvedDisplayName_fillsTheRollupCacheEntryTheRowReads() async {
        let loader = makeLoader(photoURLs: ["https://example.com/ada.png"])
        let conversation = makeConversation(name: "Ada Lovelace", email: "ada@example.com")
        let viewModel = makeViewModel(conversation: conversation, loader: loader)

        viewModel.loadResolvedDisplayName()
        await waitUntil { viewModel.participantInfo != nil }

        let rowsEntry = loader.cachedParticipantInfo(
            conversationObjectID: conversation.objectID,
            participantHash: conversation.participantHash,
            currentUserEmail: Self.myEmail,
            maxParticipants: 4,
            fallbackDisplayName: conversation.displayName,
            includePhotos: true
        )
        XCTAssertEqual(rowsEntry?.avatarDisplayNames, ["Ada Lovelace"])
    }

    /// Opened from its row, a chat finds the row's participants in the cache before its own
    /// load has run, photos included.
    ///
    /// A drawing that took only the base rollup would lose the cached photo here.
    func testCachedParticipantInfo_rowHasLoaded_isTheRowsEntryWithItsPhotos() async {
        let loader = makeLoader(photoURLs: ["https://example.com/ada.png"])
        let conversation = makeConversation(name: "Ada Lovelace", email: "ada@example.com")
        let viewModel = makeViewModel(conversation: conversation, loader: loader)
        XCTAssertNil(viewModel.cachedParticipantInfo(), "Nothing has loaded yet")

        await loadAsTheRowDoes(conversation, loader: loader)

        let cached = viewModel.cachedParticipantInfo()
        XCTAssertEqual(cached?.avatarDisplayNames, ["Ada Lovelace"])
        XCTAssertEqual(cached?.avatarPhotos.map { $0?.url }, ["https://example.com/ada.png"])
        XCTAssertNil(viewModel.participantInfo, "Reading the cache publishes nothing")
    }

    /// Revert-check: changing `maxParticipants: Self.rollupMaxParticipants` to
    /// `maxParticipants: 5` in `ChatViewModel.cachedParticipantInfo()` makes this fail: the chat
    /// would look under a key the row never fills.
    func testCachedParticipantInfo_asksForTheRowsNumberOfParticipants() async {
        let loader = makeLoader(photoURLs: [])
        let conversation = makeConversation(name: "Ada Lovelace", email: "ada@example.com")
        let viewModel = makeViewModel(conversation: conversation, loader: loader)

        await loadAsTheRowDoes(conversation, loader: loader)

        XCTAssertNotNil(viewModel.cachedParticipantInfo())
    }

    /// A mailing list's row loads no participants and shows none, so the header reads none
    /// either, even if something else cached them.
    ///
    /// Revert-check: deleting the `shouldLoadResolvedDisplayName` guard from
    /// `ChatViewModel.cachedParticipantInfo()` makes this fail.
    func testCachedParticipantInfo_mailingList_isNil() async {
        let loader = makeLoader(photoURLs: [])
        let sender = PersonBuilder()
            .withEmail("first-sender@example.com")
            .withDisplayName("First Sender")
            .build(in: context)
        let conversation = ConversationBuilder()
            .asList()
            .withListId("swift-evolution.swift.org")
            .withDisplayName("Swift Evolution")
            .withParticipantHash("l|\(UUID().uuidString)")
            .withParticipant(sender)
            .visible()
            .build(in: context)
        let viewModel = makeViewModel(conversation: conversation, loader: loader)

        await loadAsTheRowDoes(conversation, loader: loader)
        XCTAssertNotNil(
            loader.cachedParticipantInfo(
                conversationObjectID: conversation.objectID,
                participantHash: conversation.participantHash,
                currentUserEmail: Self.myEmail,
                maxParticipants: 4,
                fallbackDisplayName: conversation.displayName,
                includePhotos: true
            ),
            "The fixture did not put the list's participants in the cache"
        )

        XCTAssertNil(viewModel.cachedParticipantInfo())
    }

    /// A rename the view context has merged since the row's load: the header's read of the
    /// cache names the conversation's display-name fingerprint, as the row's lookup names its
    /// snapshot's, and misses, so the avatar draws from the fallback until the chat's own load
    /// lands, never from the old name. Nothing is saved: the fixtures' IDs are temporary, and a
    /// save would make them permanent and miss for that reason alone.
    ///
    /// Revert-check: the `participantDisplayNameFingerprint:` argument in
    /// `ChatViewModel.cachedParticipantInfo()` (without it the lookup matches the entry built
    /// from the old name).
    func testCachedParticipantInfo_afterARename_isNotTheEntryWithTheOldName() async throws {
        let loader = makeLoader(photoURLs: [])
        let conversation = makeConversation(name: "Ada Old", email: "ada@example.com")
        let viewModel = makeViewModel(conversation: conversation, loader: loader)
        await loadAsTheRowDoes(conversation, loader: loader)
        XCTAssertEqual(viewModel.cachedParticipantInfo()?.avatarDisplayNames, ["Ada Old"])

        let ada = try XCTUnwrap(conversation.participants?.first?.person)
        ada.displayName = "Ada New"

        XCTAssertNil(viewModel.cachedParticipantInfo())
        XCTAssertEqual(ChatHeaderPolicy.title(
            displayNameForNavigation: viewModel.displayNameForNavigation,
            cached: viewModel.cachedParticipantInfo(),
            conversationType: conversation.conversationType,
            fallback: "Fallback"
        ), "Fallback")
    }

    /// A load the next one replaced is cancelled and still runs to its end
    /// (`ViewModelTaskManager.run` does not wait for it). It read the names before the rename
    /// that started the next load, so had it published after the next one, the header would
    /// show the old name over the new.
    ///
    /// The replaced load is known to have ended once its entry, keyed on the old names, is in
    /// the cache: it stores and then returns to the view model's publish with no suspension
    /// between, all on the main actor, so the poll that finds the entry runs after the publish
    /// would have.
    ///
    /// Revert-check: the `guard !Task.isCancelled` before the publish in
    /// `ChatViewModel.loadResolvedDisplayName()`.
    func testLoadResolvedDisplayName_aReplacedLoadFinishingLast_publishesNothing() async throws {
        let contacts = SuspendingContactsResolving()
        let loader = makeLoader(photoURLs: [], contactsResolver: contacts)
        let conversation = makeConversation(name: "Ada Old", email: "ada@example.com")
        let oldFingerprint = ConversationSnapshot.participantDisplayNameFingerprint(of: conversation)
        let viewModel = makeViewModel(conversation: conversation, loader: loader)

        viewModel.loadResolvedDisplayName()
        await contacts.waitUntilFirstLookupStarts()

        let ada = try XCTUnwrap(conversation.participants?.first?.person)
        ada.displayName = "Ada New"
        viewModel.loadResolvedDisplayName()
        await waitUntil { viewModel.participantInfo?.avatarDisplayNames == ["Ada New"] }

        await contacts.releaseFirstLookup()
        await waitUntil {
            loader.cachedParticipantInfo(
                conversationObjectID: conversation.objectID,
                participantHash: conversation.participantHash,
                currentUserEmail: Self.myEmail,
                maxParticipants: 4,
                fallbackDisplayName: conversation.displayName,
                includePhotos: true,
                participantDisplayNameFingerprint: oldFingerprint
            ) != nil
        }

        XCTAssertEqual(viewModel.participantInfo?.avatarDisplayNames, ["Ada New"])
        XCTAssertEqual(viewModel.resolvedDisplayName, "Ada New")
    }

    #if os(iOS)
    /// Draw the real navigation bar with the chat's own load parked after the row filled
    /// the cache. The drawing and the name exposed by the toolbar are in the test result.
    func testOpenedGroupChat_drawsItsCachedRowNameBeforeItsOwnLoad() async throws {
        try enableHostedAccessibility()
        var holdChatLoad = false
        let loader = ParticipantLoader(
            contactsResolver: NobodyContactsResolver(),
            currentUserAliasesProvider: { _, _ in
                while holdChatLoad && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                return []
            },
            prefetchDisplayNames: { _ in }, cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] }, rollupDependencyTracker: ParticipantRollupDependencyTracker()
        )
        let ada = PersonBuilder().withEmail("ada@example.com").withDisplayName("Ada Lovelace").build(in: context)
        let bob = PersonBuilder().withEmail("bob@example.com").withDisplayName("Bob Baker").build(in: context)
        let conversation = ConversationBuilder().withParticipant(ada).withParticipant(bob)
            .withParticipantHash("p|test-group").withDisplayName("Ada & Bob").visible().recentlyActive().build(in: context)
        conversation.conversationType = .group
        try context.save()
        await loadAsTheRowDoes(conversation, loader: loader)
        holdChatLoad = true
        defer { holdChatLoad = false }
        let dependencies = makeDependencies(loader: loader)
        let host = try mountInTestWindow(NavigationStack {
            ChatView(conversation: conversation, chatDependencies: dependencies,
                     headerStyle: .navigationTitle, bubbleStyle: .standard, composerStyle: .bar)
        }.environment(\.managedObjectContext, context))
        let titles = ["Ada, Bob", "Ada & Bob"]
        let elements = await hostedAccessibilityElements(in: host.view) { elements in
            elements.contains { titles.contains($0.label) }
        }
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Group chat while its participant load is held"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(elements.contains { $0.label == "Ada, Bob" }, "The toolbar displays the group's row name")
        XCTAssertFalse(elements.contains { $0.label == "Ada & Bob" }, "The stored title flashed in the toolbar")
    }
    #endif

    // MARK: - Fixtures

    private static let myEmail = "me@example.com"

    private func makeLoader(
        photoURLs: [String],
        ttl: TimeInterval = 300,
        contactsResolver: any ContactsResolving = NobodyContactsResolver()
    ) -> ParticipantLoader {
        let myEmail = Self.myEmail
        return ParticipantLoader(
            contactsResolver: contactsResolver,
            currentUserAliasesProvider: { _, _ in [myEmail] },
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in
                photoURLs.map { ProfilePhoto(source: .cached, imageData: nil, url: $0) }
            },
            rollupDependencyTracker: ParticipantRollupDependencyTracker(),
            participantRollupCacheTTL: ttl
        )
    }

    private func makeConversation(name: String, email: String) -> Conversation {
        let person = PersonBuilder()
            .withEmail(email)
            .withDisplayName(name)
            .build(in: context)
        return ConversationBuilder()
            .withDisplayName(name)
            // Unique per test: the hash is part of the rollup cache's key.
            .withParticipantHash("p|\(UUID().uuidString)")
            .withParticipant(person)
            .visible()
            .recentlyActive()
            .build(in: context)
    }

    private func makeViewModel(conversation: Conversation, loader: ParticipantLoader) -> ChatViewModel {
        ChatViewModel(conversation: conversation, chatDependencies: makeDependencies(loader: loader))
    }

    private func makeDependencies(loader: ParticipantLoader) -> ChatDependencies {
        let authSession = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(suiteName: "ChatViewModelHeaderParticipantsTests.\(UUID().uuidString)")!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        authSession.userEmail = Self.myEmail
        let tokenManager = MockTokenManager()
        let base = Dependencies(
            authSession: authSession,
            tokenManager: tokenManager,
            gmailAPIClient: GmailAPIClient(tokenManager: tokenManager),
            participantLoader: loader
        ).makeChatDependencies()
        let stack: TestCoreDataStack = self.stack
        return ChatDependencies(
            session: base.session,
            content: base.content,
            messaging: base.messaging,
            contacts: base.contacts,
            storage: ChatStorageDependencies(
                viewContext: context,
                makeBackgroundContext: { stack.newBackgroundContext() }
            ),
            fullEmailOpener: base.fullEmailOpener
        )
    }

    /// The row's load (`ConversationRowView.updateContactInfo`), with the row's number of
    /// participants written out.
    private func loadAsTheRowDoes(_ conversation: Conversation, loader: ParticipantLoader) async {
        _ = await loader.loadParticipants(
            from: conversation.objectID,
            in: context,
            currentUserEmail: Self.myEmail,
            maxParticipants: 4,
            participantHash: conversation.participantHash,
            fallbackDisplayName: conversation.displayName
        )
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is checked before
    /// the deadline on every pass, so a main-thread stall longer than the timeout cannot fail a
    /// condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while await !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}
