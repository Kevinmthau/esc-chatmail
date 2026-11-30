#if os(iOS)
import Foundation

/// The last background-task runs, kept in the preferences so a shipped build can say
/// whether its tasks fire, expire, get blocked or fail (architecture review 2026-11,
/// `observability-errors#3`). Before it, a Release build logged nothing when a task fired,
/// completed, expired, was blocked or skipped while offline.
///
/// - Each entry is the task, its start and end, its outcome, whether it expired and what
///   iOS was told. A `started` entry is written when the task fires and replaced when it
///   completes, so a run the process did not live to complete still shows. No mailbox data, so it is not account data and a sign-out leaves it.
/// - It is written before the task's `setTaskCompleted` (`BackgroundTaskCompletionLatch`'s
///   `beforeReporting`): iOS may suspend the process as soon as that call returns.
/// - At most `capacity` entries; the oldest go first.
/// - Before the device's first unlock the preferences cannot be read: the list then reads
///   as empty and the entry written may be lost, or may replace the earlier history.
///   Nothing waits on it either way (not measured on a device).
/// - Shared via Share Diagnostics (`DiagnosticsReport`).
///
/// `@unchecked Sendable`: `lock` serializes every read and write of the stored list; the
/// stored properties are immutable.
final class BackgroundRunJournal: @unchecked Sendable {
    struct Entry: Codable, Equatable, Sendable {
        /// `appRefresh`, `processing`, or a maintenance task's identifier without the
        /// bundle prefix.
        let task: String
        let startedAt: Date
        /// For a `started` entry, the start again: nothing has ended yet.
        let endedAt: Date
        let outcome: BackgroundRunOutcome
        /// Expiration won: iOS was told the run failed, whatever its outcome.
        let expired: Bool
        /// What `setTaskCompleted(success:)` was given. For a `started` entry, false and
        /// meaningless: nothing was reported yet.
        let reportedSuccess: Bool
        /// For a `storeMigrationDeferred` run, why the store was left closed
        /// (`BackgroundStoreAdmission.DeclineReason`), else nil. Absent from entries an earlier
        /// build wrote, which decode with nil.
        var storeDeferralReason: BackgroundStoreAdmission.DeclineReason? = nil
        /// What the task's drain of the pending-action queue did, for a sync task that reached
        /// it (`BackgroundPendingActionDrainRecord`), else nil. Absent from entries an earlier
        /// build wrote, which decode with nil.
        var pendingActionDrain: BackgroundPendingActionDrainRecord? = nil
    }

    static let defaultsKey = "diagnostics.backgroundRunJournal.v1"
    static let defaultCapacity = 20

    /// Hosted unit tests get a journal of their own, in a throwaway defaults suite: the
    /// background-sync suites run the real completion path, and must not write the app's
    /// preferences.
    static let shared: BackgroundRunJournal = RuntimeEnvironment.isRunningUnitTests
        ? BackgroundRunJournal(defaults: UserDefaults(suiteName: "BackgroundRunJournal.unitTests.\(UUID().uuidString)")!)
        : BackgroundRunJournal(defaults: .standard)

    private let defaults: UserDefaults
    private let capacity: Int
    private let lock = NSLock()

    init(defaults: UserDefaults, capacity: Int = BackgroundRunJournal.defaultCapacity) {
        self.defaults = defaults
        self.capacity = capacity
    }

    func append(_ entry: Entry) {
        lock.withLock {
            var stored = entriesLocked()
            if let index = stored.lastIndex(where: {
                $0.outcome == .started && $0.task == entry.task && $0.startedAt == entry.startedAt
            }) {
                // The run's own `started` entry: it ended, so it takes that entry's place.
                stored.remove(at: index)
            }
            stored.append(entry)
            if stored.count > capacity {
                stored.removeFirst(stored.count - capacity)
            }
            if let data = try? JSONEncoder().encode(stored) {
                defaults.set(data, forKey: Self.defaultsKey)
            }
        }
    }

    /// Oldest first. An unreadable list reads as empty and is replaced by the next append.
    func entries() -> [Entry] {
        lock.withLock { entriesLocked() }
    }

    private func entriesLocked() -> [Entry] {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    /// Records that a task fired. Its completion replaces this entry (`append`).
    func recordStart(task: String, startedAt: Date) {
        append(Entry(
            task: task,
            startedAt: startedAt,
            endedAt: startedAt,
            outcome: .started,
            expired: false,
            reportedSuccess: false
        ))
    }

    /// Records a run and, for an expired or abnormal one, logs one warning line (which a
    /// Release build keeps; the outcome and task name are the app's own words).
    func record(
        task: String,
        startedAt: Date,
        endedAt: Date,
        outcome: BackgroundRunOutcome,
        storeDeferralReason: BackgroundStoreAdmission.DeclineReason? = nil,
        pendingActionDrain: BackgroundPendingActionDrainRecord? = nil,
        reported: Bool,
        expired: Bool
    ) {
        append(Entry(
            task: task,
            startedAt: startedAt,
            endedAt: endedAt,
            outcome: outcome,
            expired: expired,
            reportedSuccess: reported,
            storeDeferralReason: storeDeferralReason,
            pendingActionDrain: pendingActionDrain
        ))
        if expired || outcome.isAbnormal {
            let seconds = Int(endedAt.timeIntervalSince(startedAt).rounded())
            Log.warning(
                "Background task \(unredacted: task) ended \(unredacted: outcome.rawValue)\(unredacted: expired ? " (expired)" : "") after \(seconds)s",
                category: .background
            )
        }
    }
}
#endif
