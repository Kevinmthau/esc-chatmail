import Foundation
import CoreData
@testable import esc_chatmail

extension ConversationListDependencies {
    /// Builds a conversation-list dependency bundle whose storage, migration
    /// flags, damaged-body queue and contact loader are test-owned, so a view model constructed
    /// with it never reaches `CoreDataStack.shared` or
    /// `UserDefaults.standard`. In particular, the launch passes the view
    /// model schedules from `onAppear(in:)` (`refreshConversationNames`,
    /// `repairMissingConversationPreviews`) run against the given
    /// `TestCoreDataStack`'s store instead of the shared on-disk store.
    ///
    /// Not yet isolated: `foregroundSyncCoordinator`, `messaging` (all but
    /// its `MessageActions`, see `messageActions`), `personCache`, and
    /// `profilePhotoResolver` still come from `Dependencies.shared` because no
    /// test seam exists for them yet.
    ///
    /// - Parameters:
    ///   - stack: The suite's `TestCoreDataStack`; supplies background
    ///     contexts and saves.
    ///   - viewContext: The view context the view model and its services use
    ///     directly on the main actor: `ConversationListViewModel` fetches its
    ///     window and resolves rows on it, and the launch repair counts
    ///     conversations on it. Pass the suite's
    ///     `stack.makeMainQueueViewContext()`; `stack.viewContext` is
    ///     private-queue, so every such access would be off-queue. Required so
    ///     no caller can fall back to it by omission.
    ///   - migrationFlags: Test-owned migration flag storage. Defaults to a
    ///     fresh `InMemoryMigrationFlagStore`, so one-shot launch guards start
    ///     unset for every test.
    ///   - bodyDamageRepairQueue: Where the launch damage scan queues its finds.
    ///     Defaults to one in memory (`InMemoryBodyDamageRepairQueueStorage`):
    ///     never `.standard`, which in a Mac test host is the installed app's
    ///     preferences, nor a defaults suite, which would leave a plist there.
    ///   - contactEmailLoader: Loader for the default filter service's contact
    ///     cache. Defaults to an inert empty loader so tests never touch the
    ///     real Contacts store. Ignored when `filterService` is supplied.
    ///   - conversationManager: Override for the launch passes' manager.
    ///     Defaults to a fresh manager with a fixed test user email.
    ///   - syncWaiter: Sync-idle wait awaited by the launch preview repair.
    ///     Defaults to a `MockForegroundSyncEngine` that returns immediately,
    ///     so tests never await the shared `SyncEngine`.
    ///   - notificationCenter: Source of `.syncCompleted` for the launch
    ///     repair's re-arm. Defaults to `.default`, matching the existing
    ///     suites that post the notification on the default center.
    ///   - launchRepairTaskPriority: Priority of the launch repair's store
    ///     sweeps. Defaults to `nil` (inherit the test's priority) rather than
    ///     production's `.background`, which a loaded CI runner can leave
    ///     unscheduled for longer than any poll deadline.
    ///   - searchService: Optional service override returned by the bundle's
    ///     search factory (e.g. to shorten the debounce interval).
    ///   - selectionService: Optional service override returned by the
    ///     bundle's selection factory. The default service resolves its batch
    ///     actions on `stack`'s view context, with `messageActions` where a
    ///     suite gives one and `Dependencies.shared`'s otherwise.
    ///   - filterService: Optional service override returned by the bundle's
    ///     filter factory; takes precedence over `contactEmailLoader`.
    ///   - messageActions: Optional `MessageActions` for the view model's row actions
    ///     (`archiveConversation(withID:)`, `reportSpamConversation(withID:)`) and for
    ///     the default selection service's batch actions, so both paths reach the same
    ///     one: e.g. one over this suite's stack with a `MockPendingActionsManager`. The
    ///     default still comes from `Dependencies.shared`, as every other messaging
    ///     factory here does.
    @MainActor
    static func forTesting(
        stack: TestCoreDataStack,
        viewContext: NSManagedObjectContext,
        migrationFlags: MigrationFlagStore = InMemoryMigrationFlagStore(),
        bodyDamageRepairQueue: BodyDamageRepairQueue? = nil,
        contactEmailLoader: ConversationFilterService.ContactEmailLoader? = nil,
        conversationManager: ConversationManager? = nil,
        syncWaiter: (any ForegroundSyncPerforming)? = nil,
        notificationCenter: NotificationCenter = .default,
        launchRepairTaskPriority: TaskPriority? = nil,
        searchService: ConversationSearchService? = nil,
        selectionService: ConversationSelectionService? = nil,
        filterService: ConversationFilterService? = nil,
        messageActions: MessageActions? = nil
    ) -> ConversationListDependencies {
        let resolvedSearchService = searchService ?? ConversationSearchService()
        let resolvedSelectionService = selectionService ?? ConversationSelectionService(
            messageActions: messageActions ?? Dependencies.shared.makeMessageActions(),
            viewContext: viewContext
        )
        let resolvedFilterService = filterService ?? ConversationFilterService(
            contactEmailLoader: contactEmailLoader ?? { _ in [] }
        )
        let resolvedConversationManager = conversationManager
            ?? ConversationManager(currentUserEmail: { "me@example.com" })
        let resolvedSyncWaiter = syncWaiter ?? MockForegroundSyncEngine()

        return ConversationListDependencies(
            storage: StorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() },
                // Formed in a type with no actor isolation: the launch repair
                // passes call it off the main actor.
                saveIfNeeded: LockedSaveSeam(stack: stack).makeSave(),
                migrationFlags: migrationFlags,
                personCache: Dependencies.shared.personCache,
                profilePhotoResolver: Dependencies.shared.profilePhotoResolver
            ),
            messaging: Self.messagingDependencies(messageActions: messageActions),
            syncWaiter: resolvedSyncWaiter,
            foregroundSyncCoordinator: Dependencies.shared.foregroundSyncCoordinator,
            conversationManager: resolvedConversationManager,
            notificationCenter: notificationCenter,
            launchRepairTaskPriority: launchRepairTaskPriority,
            // Never the test machine's own power or thermal state.
            launchRepairDeviceIsConstrained: { _ in false },
            bodyDamageRepairQueue: bodyDamageRepairQueue
                ?? BodyDamageRepairQueue(storage: InMemoryBodyDamageRepairQueueStorage()),
            makeConversationSearchService: { resolvedSearchService },
            makeConversationSelectionService: { resolvedSelectionService },
            makeConversationFilterService: { resolvedFilterService }
        )
    }

    /// The shared messaging bundle, with its `MessageActions` factory replaced when a suite
    /// gives its own.
    @MainActor
    private static func messagingDependencies(messageActions: MessageActions?) -> MessagingDependencies {
        let shared = Dependencies.shared.makeMessagingDependencies()
        guard let messageActions else { return shared }
        return MessagingDependencies(
            makeMessageActions: { messageActions },
            makeOutboundMessageCoordinator: shared.makeOutboundMessageCoordinator,
            makeOutboundReplyContextBuilder: shared.makeOutboundReplyContextBuilder,
            makeComposeForwardModeContextBuilder: shared.makeComposeForwardModeContextBuilder,
            makeOutboundAttachmentContextBuilder: shared.makeOutboundAttachmentContextBuilder
        )
    }
}
