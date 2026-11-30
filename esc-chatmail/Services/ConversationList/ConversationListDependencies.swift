import Foundation

struct ConversationListDependencies {
    let storage: StorageDependencies
    let messaging: MessagingDependencies
    /// Awaited by the launch preview repair before it sweeps, so the sweep
    /// never races a sync run mid-save. Production passes the `SyncEngine`;
    /// tests inject a controllable waiter.
    let syncWaiter: any ForegroundSyncPerforming
    let foregroundSyncCoordinator: ForegroundSyncCoordinator
    let conversationManager: ConversationManager
    /// Source of `.syncCompleted` for the launch repair's re-arm.
    var notificationCenter: NotificationCenter = .default
    /// Priority of the launch repair's leased passes; see
    /// `ConversationLaunchRepairCoordinator.init`'s `repairTaskPriority`.
    var launchRepairTaskPriority: TaskPriority? = .utility
    /// Whether a launch repair pass of a kind stops for now; see
    /// `ConversationLaunchRepairCoordinator.init`'s `deviceIsConstrained`.
    var launchRepairDeviceIsConstrained: @MainActor (LaunchPassPowerPolicy.PassKind) -> Bool = {
        LaunchPassPowerPolicy.currentDeviceShouldStop($0)
    }
    /// Where the launch repair's damage scan queues what it finds: the app's
    /// defaults, which the incremental sync drains. Tests pass one over a suite
    /// of their own (`forTesting`), because a Mac test host's `.standard` is the
    /// installed app's real preferences.
    var bodyDamageRepairQueue = BodyDamageRepairQueue()
    let makeConversationSearchService: @MainActor () -> ConversationSearchService
    let makeConversationSelectionService: @MainActor () -> ConversationSelectionService
    let makeConversationFilterService: @MainActor () -> ConversationFilterService
}
