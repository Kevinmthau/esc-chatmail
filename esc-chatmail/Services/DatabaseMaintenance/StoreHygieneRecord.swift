import Foundation

/// When each store-hygiene job last succeeded, by each path that runs it (architecture review
/// 2026-11, coredata-stack#5). Kept so a device whose daily background tasks never run (the app
/// force-quit as a habit, Low Power Mode, a device that is never idle on power) shows as such:
/// in the diagnostics report (`storeHygiene`, ages in seconds) and in a line logged at each
/// launch (`launchSummary`). Before it nothing recorded that any of these jobs had ever run.
///
/// The record is the device's, not the account's: a date per job and path and nothing else, no
/// mail and no identifier, so a sign-out leaves it, as it leaves the background-run journal.
/// After a sign-out's store reset its ages describe the store before it.
///
/// A job is recorded only when it did all it had to: a purge that caught up, passes that all
/// saved, sweeps that completed. A job cut short is not a success, and its age keeps growing.
struct StoreHygieneRecord: Sendable {
    enum Job: String, CaseIterable, Sendable {
        /// `PersistentHistoryPurger.purgeInSteps` caught up with its cutoff.
        case historyPurge
        /// `DataCleanupService.runMaintenanceCleanup` ran every pass and every pass saved.
        case maintenancePasses
        /// The daily cleanup's orphan-file sweeps of `Messages`, `Attachments` and `Previews`.
        case orphanFileSweeps
        /// The daily `ANALYZE`.
        case analyze
        /// `ContentEvictionPass` found nothing more it may remove (or is still in its grace).
        case contentEviction

        /// Whether the launch summary warns of this job once `overdueAge` has passed with no
        /// success. Content eviction is never judged: only the 6-hour path runs it, which runs
        /// only after a foreground or processing-task sync, and once its grace has ended a large
        /// mailbox's first backlog takes many runs that each end with more to do, none of them a
        /// success until it has caught up. A warning there would say for weeks that something
        /// was wrong when nothing was. Its age is still in the summary and the report.
        var isJudgedOverdue: Bool { self != .contentEviction }
    }

    enum Path: String, CaseIterable, Sendable {
        /// The 6-hour store maintenance, asked for once a foreground or processing-task sync
        /// has ended (`DataCleanupService.runStoreMaintenanceIfDue`).
        case storeMaintenance
        /// The daily background tasks (`DatabaseMaintenanceService`): BGProcessing on iOS,
        /// `NSBackgroundActivityScheduler` on the Mac.
        case dailyTask
    }

    /// The app's record, in the standard defaults. Hosted unit tests get a throwaway suite, as
    /// `BackgroundRunJournal.shared` does: every suite that runs the daily cleanup records into
    /// it, and a Mac test host's standard defaults are the installed app's.
    static let shared: StoreHygieneRecord = RuntimeEnvironment.isRunningUnitTests
        ? StoreHygieneRecord(defaults: UserDefaults(suiteName: "StoreHygieneRecord.unitTests.\(UUID().uuidString)")!)
        : StoreHygieneRecord(defaults: .standard)

    /// UserDefaults is thread-safe; `nonisolated(unsafe)` because it is not `Sendable`.
    nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    static func key(for job: Job, by path: Path) -> String {
        "storeHygiene.lastSuccess.\(job.rawValue).\(path.rawValue)"
    }

    func recordSuccess(_ job: Job, by path: Path, at date: Date = Date()) {
        defaults.set(date.timeIntervalSince1970, forKey: Self.key(for: job, by: path))
    }

    /// Nil where that path has never recorded the job.
    func lastSuccess(of job: Job, by path: Path) -> Date? {
        let stamp = defaults.double(forKey: Self.key(for: job, by: path))
        return stamp > 0 ? Date(timeIntervalSince1970: stamp) : nil
    }

    /// `storeHygiene` in the diagnostics report: for each job, the seconds since each path
    /// last recorded it (negative where the stamp is ahead of the device's clock), or null
    /// where it never has. Ages, never dates.
    func jsonObject(now: Date = Date()) -> [String: Any] {
        var object: [String: Any] = [:]
        for job in Job.allCases {
            var byPath: [String: Any] = [:]
            for path in Path.allCases {
                byPath[path.rawValue] = lastSuccess(of: job, by: path).map {
                    Int(now.timeIntervalSince($0).rounded(.down))
                } ?? NSNull()
            }
            object[job.rawValue] = byPath
        }
        return object
    }

    /// How long a job may go with no success by any path before the launch log warns of it:
    /// three times the daily path's interval, which runs every job every day. The 6-hour path
    /// runs the passes more often, but only after a foreground or processing-task sync, so a
    /// device the user leaves for a day has not missed anything by it.
    static let overdueAge: TimeInterval = 3 * 24 * 60 * 60

    /// Set by the first launch summary: where a job that has never succeeded is measured from,
    /// so a new install's first launches do not warn of jobs it has had no chance to run.
    static let firstLaunchSummaryKey = "storeHygiene.firstLaunchSummaryAt"

    struct LaunchSummary: Equatable, Sendable {
        /// Each job's age by each path, in hours, or "never", and the overdue jobs.
        let text: String
        /// The jobs with no success by any path in more than `overdueAge`.
        let overdueJobs: [Job]
    }

    /// The launch log's line, and the jobs it warns of. Its first call stamps
    /// `firstLaunchSummaryKey`.
    func launchSummary(now: Date = Date()) -> LaunchSummary {
        let firstSummary: Date
        if let stamp = defaults.object(forKey: Self.firstLaunchSummaryKey) as? Double, stamp > 0 {
            firstSummary = Date(timeIntervalSince1970: stamp)
        } else {
            defaults.set(now.timeIntervalSince1970, forKey: Self.firstLaunchSummaryKey)
            firstSummary = now
        }
        let parts = Job.allCases.map { job in
            let byPath = Path.allCases.map { path in
                let age = lastSuccess(of: job, by: path).map {
                    "\(Int((now.timeIntervalSince($0) / 3_600).rounded(.down)))h"
                } ?? "never"
                return "\(path.rawValue) \(age)"
            }
            return "\(job.rawValue): \(byPath.joined(separator: ", "))"
        }
        let overdue = Job.allCases.filter { job in
            guard job.isJudgedOverdue else { return false }
            let latest = Path.allCases.compactMap { lastSuccess(of: job, by: $0) }.max() ?? firstSummary
            return now.timeIntervalSince(latest) > Self.overdueAge
        }
        var text = "Store hygiene last succeeded: " + parts.joined(separator: "; ")
        if !overdue.isEmpty {
            text += ". Overdue: " + overdue.map(\.rawValue).joined(separator: ", ")
        }
        return LaunchSummary(text: text, overdueJobs: overdue)
    }
}
