import Foundation

/// Decides whether the incremental-sync send-as alias refresh should hit the
/// network. Aliases change rarely; a 24h TTL keeps the steady-state sync path
/// off the sendAs endpoint. The timestamp is recorded only once the save that
/// carries a refreshed list has succeeded (`IncrementalSyncOrchestrator`'s
/// commit), never at the refresh itself: the list is only staged in the run's
/// context there, and a run that failed after it lost the list and kept the
/// time for 24 hours (architecture review 2026-11, data-model#6). It is keyed
/// per account email so a stale entry can never suppress a different
/// account's first refresh after account switch.
struct SendAsAliasRefreshPolicy {

    static let ttl: TimeInterval = 24 * 60 * 60

    private static let keyPrefix = "sendAsAliasesLastRefresh."

    var userDefaults: UserDefaults = .standard
    var now: () -> Date = Date.init

    func shouldRefresh(accountEmail: String) -> Bool {
        WallClockCadence.isDue(
            lastRun: userDefaults.double(forKey: Self.key(for: accountEmail)),
            interval: Self.ttl,
            now: now().timeIntervalSince1970
        )
    }

    func recordSuccessfulRefresh(accountEmail: String) {
        userDefaults.set(now().timeIntervalSince1970, forKey: Self.key(for: accountEmail))
    }

    /// Removes every account's timestamp. The key is named after the account's
    /// address, so one left behind keeps that address in the preferences
    /// after its sign-out; the cost of removing it is one alias refresh.
    static func forgetAllAccounts(in userDefaults: UserDefaults) {
        for key in userDefaults.dictionaryRepresentation().keys where key.hasPrefix(keyPrefix) {
            userDefaults.removeObject(forKey: key)
        }
    }

    private static func key(for accountEmail: String) -> String {
        keyPrefix + EmailNormalizer.normalize(accountEmail)
    }
}
