import Foundation

enum BackgroundMailboxSyncBudget: Equatable, Sendable {
    case appRefresh
    /// An app refresh after one that expired or ran long
    /// (`AppRefreshSlicePolicy`): one history page instead of three, and
    /// otherwise an app refresh.
    case shortenedAppRefresh
    case processing

    /// An app refresh, shortened or not.
    var isAppRefresh: Bool {
        self != .processing
    }

    var historyPageLimit: Int {
        switch self {
        case .appRefresh:
            return SyncConfig.maxHistoryPagesPerAppRefreshSlice
        case .shortenedAppRefresh:
            return SyncConfig.maxHistoryPagesPerShortenedAppRefreshSlice
        case .processing:
            return SyncConfig.maxHistoryPagesPerProcessingSlice
        }
    }

    var historyPageSize: Int {
        switch self {
        case .appRefresh, .shortenedAppRefresh:
            return SyncConfig.maxHistoryResultsPerAppRefreshRequest
        case .processing:
            return SyncConfig.maxHistoryResultsPerProcessingRequest
        }
    }

    var allowsExpensiveRecovery: Bool {
        self == .processing
    }

    /// Whether the sync may do what does not move the cursor: the
    /// abandoned-message drain, label reconciliation and the fetches of
    /// missed messages (`IncrementalSyncOrchestrator.performSync`'s
    /// `allowsDeferrableWork`). An app refresh leaves them for a processing
    /// task or the next foreground sync.
    var allowsDeferrableWork: Bool {
        self == .processing
    }

    /// Whether the 6-hour store-wide maintenance may follow this task's
    /// sync. An app refresh has about half a minute, and the passes read
    /// every active conversation: they wait for a processing task or for
    /// the next foreground sync.
    var allowsStoreMaintenance: Bool {
        self == .processing
    }

    /// How many queued actions the task sends before its sync
    /// (`PendingActionsManager.drainForBackgroundTask(limit:)`; Kevin, 2026-11-30): ten in an
    /// app refresh, shortened or not, whose half minute the sync shares, and fifty in a
    /// processing task.
    var pendingActionDrainLimit: Int {
        switch self {
        case .appRefresh, .shortenedAppRefresh:
            return 10
        case .processing:
            return 50
        }
    }

    /// How long that drain may take, a request in flight included (background-energy#3
    /// review, P2). An app refresh has about 30 s and its sync needs most of it (its slice is
    /// judged long past 20 s, `AppRefreshSlicePolicy.overlongRunDuration`). A label change
    /// answers in well under a second on a working link, so 8 s sends the ten on any link
    /// worth sending on and leaves the sync about 22 s; a link that stalls one request has
    /// it cut there and put back. A processing task has minutes, shared with its sync and the
    /// store maintenance: 60 s sends fifty at about a second each.
    var pendingActionDrainTimeLimit: Duration {
        switch self {
        case .appRefresh, .shortenedAppRefresh:
            return .seconds(8)
        case .processing:
            return .seconds(60)
        }
    }
}
