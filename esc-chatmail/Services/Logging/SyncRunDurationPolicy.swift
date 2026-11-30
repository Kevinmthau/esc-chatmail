import Foundation

/// How long a run may take before its summary is a warning (architecture review 2026-11,
/// observability-errors#5). A Release build logs nothing below `.warning`, so a sync, a store
/// maintenance run or a launch that got slower left no line in the field; with this, one that
/// ran over its budget leaves one, and every other run stays at info as before.
///
/// The budgets are tuning values that choose a log level and nothing else: no run is stopped,
/// cut short or scheduled by them. Kevin's defaults (2026-11-29): a foreground sync 20 s, an
/// app refresh's sync 25 s (inside BGAppRefresh's roughly 30 s), a processing task's sync
/// 5 minutes, store maintenance 60 s, the launch's `initializeApp` 2 s. An initial sync has
/// none: listing up to 30 days of mail is long by design, and its summary stays at info.
enum SyncRunDurationPolicy {
    enum Budget: String, Sendable, Equatable {
        case foregroundSync
        case appRefreshSync
        case processingSync
        case maintenance
        case launch

        var seconds: TimeInterval {
            switch self {
            case .foregroundSync: return 20
            case .appRefreshSync: return 25
            case .processingSync: return 5 * 60
            case .maintenance: return 60
            case .launch: return 2
            }
        }
    }

    /// The budget the incremental sync run on this task is judged against: the foreground's
    /// unless `SyncEngine.performIncrementalSyncForBackground` bound a background task's
    /// around the run, whose task inherits it.
    @TaskLocal static var currentSyncBudget: Budget = .foregroundSync

    /// Whether `duration` is over `budget`. Nil budget, never.
    static func isOverBudget(_ duration: TimeInterval, budget: Budget?) -> Bool {
        guard let budget else { return false }
        return duration > budget.seconds
    }

    /// The suffix a summary over its budget carries, which names the budget and nothing else.
    static func overBudgetSuffix(_ budget: Budget) -> String {
        " overBudget=\(budget.rawValue)/\(Int(budget.seconds))s"
    }
}
