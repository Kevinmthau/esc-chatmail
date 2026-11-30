import Foundation

/// The history slice a run last started fetching, by its position: the account, the frozen
/// cursor and the continuation token it lists from (architecture review 2026-11,
/// sync-persist-path#3).
///
/// A run records it as it starts its fetch phase, before anything is stored, and a later run
/// that starts from the same position is replaying a slice an earlier run attempted, so its
/// stored rows need no fetch (`SliceReplayFilter`). That covers what the failure counter
/// does not: a run killed, expired, cancelled or aborted before its final save stages no
/// strike, and its batch saves had already stored part of the slice.
///
/// It is recorded only for a slice with messages to fetch, and a run whose save advanced
/// its cursor or staged its continuation removes it. So it names a slice no run has
/// advanced past: one whose run never committed, or a held one (which commits and keeps
/// it, though its strikes make the replay anyway). A value left behind (a removal a kill
/// overtook) names a position no later run lists from. It is account data and
/// `AuthSession.clearAccountScopedSyncDefaults` removes it.
struct HistorySliceAttemptMarker {
    /// `UserDefaults` is thread-safe but not `Sendable`, as on `SyncReconciliation`.
    nonisolated(unsafe) private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    static func position(accountEmail: String, historyId: String, pageToken: String?) -> String {
        [accountEmail.lowercased(), historyId, pageToken ?? ""].joined(separator: "\u{1F}")
    }

    func wasAttempted(_ position: String) -> Bool {
        defaults.string(forKey: SyncConfig.lastAttemptedHistorySliceKey) == position
    }

    func recordAttempt(_ position: String) {
        defaults.set(position, forKey: SyncConfig.lastAttemptedHistorySliceKey)
    }

    /// Writes only where there is something to remove, so a quiet run writes nothing.
    func forgetAttempt() {
        guard defaults.object(forKey: SyncConfig.lastAttemptedHistorySliceKey) != nil else { return }
        defaults.removeObject(forKey: SyncConfig.lastAttemptedHistorySliceKey)
    }
}
