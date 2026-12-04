import Foundation
import CoreData

/// Lightweight dependency container for the application.
///
/// This container centralizes access to all app services, enabling:
/// - Dependency injection for testing (pass mock implementations)
/// - Cleaner code without scattered `.shared` singleton access
/// - Explicit dependency graphs
///
/// Usage in SwiftUI views:
/// ```swift
/// @EnvironmentObject private var deps: Dependencies
/// ```
///
/// Usage in feature wiring:
/// ```swift
/// let composeDependencies = deps.makeComposeDependencies()
/// let viewModel = ComposeViewModel(mode: .newMessage, dependencies: composeDependencies)
/// ```
@MainActor
final class Dependencies: ObservableObject {

    // MARK: - Shared Instance

    /// Production singleton that uses all default `.shared` services
    static let shared = Dependencies()

    // MARK: - Foundational Layer (no dependencies on other services)

    let coreDataStack: CoreDataStack
    let keychainService: KeychainServiceProtocol
    let telemetryClient: any TelemetryClient
    let remoteConfigProvider: any RemoteConfigProvider

    // MARK: - Security Layer

    let authSession: AuthSession
    let tokenManager: TokenManagerProtocol

    // MARK: - API Layer

    let gmailAPIClient: GmailAPIClient

    // MARK: - Cache Layer

    let personCache: PersonCache
    let contactsResolver: any ContactsResolving
    let htmlContentHandler: HTMLContentHandler
    let participantLoader: ParticipantLoader
    let conversationManager: ConversationManager

    // MARK: - Actor-based Services
    // Actors stored as let properties for injection, accessed via nonisolated getters

    private let _attachmentCache: AttachmentCacheActor
    private let _pendingActionsManager: PendingActionsManager
    private let _syncFailureTracker: SyncFailureTracker
    private let _profilePhotoResolver: ProfilePhotoResolver
    private let _htmlContentRecoveryService: HTMLContentRecoveryService

    /// Returns the AttachmentCacheActor instance.
    /// Use `await` when calling methods on this actor.
    nonisolated var attachmentCache: AttachmentCacheActor {
        _attachmentCache
    }

    /// Returns the PendingActionsManager actor instance.
    /// Use `await` when calling methods on this actor.
    nonisolated var pendingActionsManager: PendingActionsManager {
        _pendingActionsManager
    }

    /// The sync failure ledger, for the conversation list's banner of mail
    /// sync gave up on (`ExhaustedSyncMessagesModel`).
    nonisolated var syncFailureTracker: SyncFailureTracker {
        _syncFailureTracker
    }

    nonisolated var profilePhotoResolver: ProfilePhotoResolver {
        _profilePhotoResolver
    }

    nonisolated var htmlContentRecoveryService: HTMLContentRecoveryService {
        _htmlContentRecoveryService
    }

    // MARK: - Service Layer

    let syncEngine: SyncEngine
    let foregroundSyncCoordinator: ForegroundSyncCoordinator
    /// Runs a held account's launch restore again (`HeldAccount`).
    let launchRestoreRetryCoordinator: LaunchRestoreRetryCoordinator
    let attachmentDownloader: AttachmentDownloader
    /// The mailbox-wide launch passes' one runner (`MailboxLaunchPassService`). Made on first
    /// read, which `initializeApp` does once the store is ready, or the iOS launch-repair task's
    /// run (`LaunchRepairBackgroundTask`), and never in the unit-test host.
    private(set) lazy var mailboxLaunchPasses: MailboxLaunchPassService = {
        #if os(iOS)
        let backgroundContinuation: (any MailboxLaunchPassBackgroundContinuation)? = LaunchRepairBackgroundTask.shared
        #else
        let backgroundContinuation: (any MailboxLaunchPassBackgroundContinuation)? = nil
        #endif
        return MailboxLaunchPassService(
            dependencies: makeConversationListDependencies(),
            backgroundContinuation: backgroundContinuation
        )
    }()
    #if os(iOS)
    /// iOS only, like the rest of the BGTask layer it fronts.
    let backgroundSyncManager: BackgroundSyncManager
    #endif
    let outboundSendMutationTracker: any OutboundSendMutationTracking
    private let outboundMessageCoordinatorOverride: (any OutboundMessageCoordinating)?

    // MARK: - Convenience Accessors

    /// Main thread Core Data context for UI operations
    var viewContext: NSManagedObjectContext {
        coreDataStack.viewContext
    }

    /// Creates a new background context for heavy operations
    func newBackgroundContext() -> NSManagedObjectContext {
        coreDataStack.newBackgroundContext()
    }

    // MARK: - Service Factories

    /// Creates a new MessageActions instance with injected dependencies
    func makeMessageActions() -> MessageActions {
        MessageActions(
            coreDataStack: coreDataStack,
            pendingActionsManager: pendingActionsManager
        )
    }

    /// Creates a new GmailSendService instance with injected dependencies
    func makeSendService() -> GmailSendService {
        GmailSendService(
            viewContext: viewContext,
            apiClient: gmailAPIClient,
            authSession: authSession
        )
    }

    func makeOutboundMessageCoordinator() -> any OutboundMessageCoordinating {
        if let outboundMessageCoordinatorOverride {
            return outboundMessageCoordinatorOverride
        }

        return OutboundMessageCoordinator(
            sendService: makeSendService(),
            syncPerformer: foregroundSyncCoordinator,
            messageFormatBuilder: makeMessageFormatBuilder(),
            outboundReplyContextBuilder: makeOutboundReplyContextBuilder(),
            mutationTracker: outboundSendMutationTracker
        )
    }

    func makeOutboundReplyContextBuilder() -> OutboundReplyContextBuilder {
        OutboundReplyContextBuilder(
            viewContext: viewContext,
            replyMetadataBuilder: makeReplyMetadataBuilder(),
            replyHTMLContentLoader: HTMLContentLoader(
                contentHandler: htmlContentHandler,
                sanitizer: .shared
            )
        )
    }

    func makeComposeForwardModeContextBuilder() -> ComposeForwardModeContextBuilder {
        ComposeForwardModeContextBuilder(
            messageFormatBuilder: makeMessageFormatBuilder()
        )
    }

    func makeOutboundAttachmentContextBuilder() -> OutboundAttachmentContextBuilder {
        OutboundAttachmentContextBuilder(viewContext: viewContext)
    }

    /// Creates a new ContactsService instance
    func makeContactsService() -> ContactsService {
        ContactsService()
    }

    func makeConversationSearchService() -> ConversationSearchService {
        ConversationSearchService(cardAddressLookup: { query in
            // The user's own addresses are in every conversation, and no list title shows
            // them: the user's own card matching the text would match every chat.
            let ownAddresses = await AliasManager.shared.getAliases(
                from: CoreDataStack.shared.newBackgroundContext()
            )
            return await ContactsResolver.shared.addressesOfCards(matching: query, excluding: ownAddresses)
        })
    }

    func makeConversationSelectionService() -> ConversationSelectionService {
        ConversationSelectionService(
            messageActions: makeMessageActions(),
            viewContext: viewContext
        )
    }

    func makeConversationFilterService() -> ConversationFilterService {
        ConversationFilterService(contactsService: makeContactsService())
    }

    func makeChatContactManager() -> ChatContactManager {
        ChatContactManager()
    }

    func makeStorageDependencies() -> StorageDependencies {
        StorageDependencies(
            viewContext: viewContext,
            makeBackgroundContext: { [coreDataStack] in
                coreDataStack.newBackgroundContext()
            },
            saveIfNeeded: { [coreDataStack] context in
                coreDataStack.saveIfNeeded(context: context)
            },
            migrationFlags: UserDefaults.standard,
            personCache: personCache,
            profilePhotoResolver: profilePhotoResolver
        )
    }

    func makeMessagingDependencies() -> MessagingDependencies {
        MessagingDependencies(
            makeMessageActions: { [self] in
                makeMessageActions()
            },
            makeOutboundMessageCoordinator: { [self] in
                makeOutboundMessageCoordinator()
            },
            makeOutboundReplyContextBuilder: { [self] in
                makeOutboundReplyContextBuilder()
            },
            makeComposeForwardModeContextBuilder: { [self] in
                makeComposeForwardModeContextBuilder()
            },
            makeOutboundAttachmentContextBuilder: { [self] in
                makeOutboundAttachmentContextBuilder()
            }
        )
    }

    func makeComposeDependencies() -> ComposeDependencies {
        ComposeDependencies(
            storage: makeStorageDependencies(),
            messaging: makeMessagingDependencies(),
            makeRecipientManager: { [self] in
                makeRecipientManager()
            },
            makeContactAutocompleteService: { [self] in
                makeContactAutocompleteService()
            },
            makeComposeAttachmentManager: { [self] in
                makeComposeAttachmentManager()
            },
            currentAccountEmail: { [authSession] in
                authSession.userEmail
            }
        )
    }

    func makeConversationListDependencies() -> ConversationListDependencies {
        ConversationListDependencies(
            storage: makeStorageDependencies(),
            messaging: makeMessagingDependencies(),
            syncWaiter: syncEngine,
            foregroundSyncCoordinator: foregroundSyncCoordinator,
            conversationManager: conversationManager,
            makeConversationSearchService: { [self] in
                makeConversationSearchService()
            },
            makeConversationSelectionService: { [self] in
                makeConversationSelectionService()
            },
            makeConversationFilterService: { [self] in
                makeConversationFilterService()
            }
        )
    }

    func makeChatDependencies(
        fullEmailOpener: (any FullEmailOpening)? = nil,
        downloadAttachmentForForwarding: (@MainActor (Attachment) async -> Void)? = nil
    ) -> ChatDependencies {
        let attachmentDownloader = self.attachmentDownloader
        let contactsResolver = self.contactsResolver
        let htmlContentHandler = self.htmlContentHandler
        let htmlContentRecoveryService = self.htmlContentRecoveryService
        let makeMessageBubbleLoader = {
            MessageBubbleLoader(
                contactsResolver: contactsResolver,
                htmlContentHandler: htmlContentHandler,
                htmlContentRecoveryService: htmlContentRecoveryService
            )
        }

        return ChatDependencies(
            session: ChatSessionDependencies(
                authSession: authSession,
                tokenManager: tokenManager
            ),
            content: ChatContentDependencies(
                htmlContentHandler: htmlContentHandler,
                originalEmailSourceWarmer: OriginalEmailSourceLoader.shared,
                makeMessageBubbleLoader: makeMessageBubbleLoader
            ),
            messaging: ChatMessagingDependencies(
                messageActions: makeMessageActions(),
                outboundMessageCoordinator: makeOutboundMessageCoordinator(),
                outboundAttachmentContextBuilder: makeOutboundAttachmentContextBuilder(),
                outboundReplyContextBuilder: makeOutboundReplyContextBuilder(),
                composeForwardModeContextBuilder: makeComposeForwardModeContextBuilder(),
                downloadAttachmentForForwarding: { attachment in
                    if let downloadAttachmentForForwarding {
                        await downloadAttachmentForForwarding(attachment)
                        return .init()
                    }
                    return await attachmentDownloader.downloadAttachmentForForwarding(attachment)
                },
                restoreMissingForwardParts: { await attachmentDownloader.restoreMissingForwardParts(of: $0, source: $1, attemptedTokens: $2) },
                recoverBodyForForwarding: { messageId in
                    await htmlContentRecoveryService.recoverBodyForForwarding(messageId: messageId)
                }
            ),
            contacts: ChatContactDependencies(
                participantLoader: participantLoader,
                contactsResolver: contactsResolver,
                makeChatContactManager: { ChatContactManager() }
            ),
            storage: ChatStorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { [coreDataStack] in
                    coreDataStack.newBackgroundContext()
                }
            ),
            fullEmailOpener: fullEmailOpener ?? FullEmailWebViewManager.shared
        )
    }

    func makeRecipientManager() -> RecipientManager {
        RecipientManager()
    }

    func makeContactAutocompleteService() -> ContactAutocompleteService {
        ContactAutocompleteService()
    }

    func makeComposeAttachmentManager() -> ComposeAttachmentManager {
        ComposeAttachmentManager(viewContext: viewContext)
    }

    func makeReplyMetadataBuilder() -> ReplyMetadataBuilder {
        ReplyMetadataBuilder(authSession: authSession)
    }

    func makeMessageFormatBuilder() -> MessageFormatBuilder {
        MessageFormatBuilder(authSession: authSession)
    }

    func makeMessageBubbleLoader() -> MessageBubbleLoader {
        MessageBubbleLoader(
            contactsResolver: contactsResolver,
            htmlContentHandler: htmlContentHandler,
            htmlContentRecoveryService: htmlContentRecoveryService
        )
    }

    // MARK: - Initialization

    /// Production initializer - uses all shared singleton instances.
    /// This is the default used by `.shared` and production code.
    convenience init() {
        self.init(
            coreDataStack: CoreDataStack.shared,
            keychainService: KeychainService.shared
        )
    }

    /// Testing initializer - accepts custom implementations for all dependencies.
    ///
    /// Use this in unit tests to inject mock implementations:
    /// ```swift
    /// let mockCoreData = MockCoreDataStack()
    /// let deps = Dependencies(
    ///     coreDataStack: mockCoreData,
    ///     keychainService: MockKeychainService(),
    ///     // ... other mocks
    /// )
    /// let composeDependencies = deps.makeComposeDependencies()
    /// let viewModel = ComposeViewModel(dependencies: composeDependencies)
    /// ```
    init(
        coreDataStack: CoreDataStack = CoreDataStack.shared,
        keychainService: KeychainServiceProtocol = KeychainService.shared,
        telemetryClient: (any TelemetryClient)? = nil,
        remoteConfigProvider: (any RemoteConfigProvider)? = nil,
        authSession: AuthSession? = nil,
        tokenManager: TokenManagerProtocol? = nil,
        gmailAPIClient: GmailAPIClient? = nil,
        personCache: PersonCache = PersonCache.shared,
        contactsResolver: (any ContactsResolving)? = nil,
        attachmentCache: AttachmentCacheActor = AttachmentCacheActor.shared,
        pendingActionsManager: PendingActionsManager = PendingActionsManager.shared,
        syncFailureTracker: SyncFailureTracker = .shared,
        profilePhotoResolver: ProfilePhotoResolver = .shared,
        htmlContentHandler: HTMLContentHandler = .shared,
        htmlContentRecoveryService: HTMLContentRecoveryService = .shared,
        syncEngine: SyncEngine? = nil,
        foregroundSyncCoordinator: ForegroundSyncCoordinator? = nil,
        launchRestoreRetryCoordinator: LaunchRestoreRetryCoordinator? = nil,
        attachmentDownloader: AttachmentDownloader? = nil,
        participantLoader: ParticipantLoader? = nil,
        conversationManager: ConversationManager? = nil,
        outboundSendMutationTracker: (any OutboundSendMutationTracking)? = nil,
        outboundMessageCoordinator: (any OutboundMessageCoordinating)? = nil
    ) {
        let resolvedAuthSession = authSession ?? AuthSession.shared
        let resolvedTokenManager = tokenManager ?? TokenManager.shared
        let resolvedGmailAPIClient = gmailAPIClient ?? GmailAPIClient.shared
        let resolvedContactsResolver = contactsResolver ?? ContactsResolver.shared
        let resolvedSyncEngine = syncEngine ?? SyncEngine.shared
        let resolvedForegroundSyncCoordinator = foregroundSyncCoordinator ?? ForegroundSyncCoordinator.shared
        let resolvedAttachmentDownloader = attachmentDownloader ?? AttachmentDownloader.shared

        self.coreDataStack = coreDataStack
        self.keychainService = keychainService
        self.telemetryClient = telemetryClient ?? NoopTelemetryClient.shared
        self.remoteConfigProvider = remoteConfigProvider ?? StaticRemoteConfigProvider.shared
        self.authSession = resolvedAuthSession
        self.tokenManager = resolvedTokenManager
        self.gmailAPIClient = resolvedGmailAPIClient
        self.personCache = personCache
        self.contactsResolver = resolvedContactsResolver
        self.htmlContentHandler = htmlContentHandler
        self._attachmentCache = attachmentCache
        self._pendingActionsManager = pendingActionsManager
        self._syncFailureTracker = syncFailureTracker
        self._profilePhotoResolver = profilePhotoResolver
        self._htmlContentRecoveryService = htmlContentRecoveryService
        self.syncEngine = resolvedSyncEngine
        self.foregroundSyncCoordinator = resolvedForegroundSyncCoordinator
        self.launchRestoreRetryCoordinator = launchRestoreRetryCoordinator ?? .shared
        self.attachmentDownloader = resolvedAttachmentDownloader
        #if os(iOS)
        self.backgroundSyncManager = BackgroundSyncManager.shared
        #endif
        self.outboundSendMutationTracker = outboundSendMutationTracker ?? OutboundSendMutationTracker()
        self.outboundMessageCoordinatorOverride = outboundMessageCoordinator
        self.participantLoader = participantLoader ?? ParticipantLoader(
            personCache: personCache,
            photoResolver: profilePhotoResolver
        )
        self.conversationManager = conversationManager ?? ConversationManager(
            rollupUpdater: ConversationRollupUpdater(coreDataStack: coreDataStack),
            merger: ConversationMerger(coreDataStack: coreDataStack),
            currentUserEmail: { [resolvedAuthSession] in
                resolvedAuthSession.userEmail ?? ""
            }
        )
    }
}
