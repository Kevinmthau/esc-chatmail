import CoreData
import Foundation

// MARK: - Store hygiene

/// The independently scheduled store-hygiene steps of post-sync maintenance (architecture review 2026-11,
/// coredata-stack#5). Hygiene had one owner, the daily background cleanup task, which a device
/// that force-quits the app or never idles on power does not run, and nothing recorded whether
/// it had. Post-sync maintenance is asked for after every foreground and processing-task sync, never
/// after an app refresh or ahead of a queued continuation (`SyncEngine`), and it is already an
/// exclusive `.maintenance` run of its own, so a step needs no admission of its own.
///
/// To add a step, add it to `storeHygieneSteps()` with a job of its own in
/// `StoreHygieneRecord.Job`, a cadence and a bounded share of work per run. Step 12's eviction
/// pass is the second (`ContentEvictionPass`): a chunked pass over the eviction candidates that
/// answers `.moreToDo` while candidates remain and `.done` once none do, with its own
/// cancellation and generation checks between chunks. A step takes the cleanup-sensitive gate
/// itself if it changes anything a send or a draft anchors to; the history purge changes no
/// row, and eviction changes only its two markers and the files they describe.
extension DataCleanupService {
    /// The key a step's cadence is stamped under, in `maintenanceScheduleDefaults`.
    static func storeHygieneCadenceKey(for job: StoreHygieneRecord.Job) -> String {
        "dataCleanupService.storeHygiene.lastRunAt.\(job.rawValue)"
    }

    /// The steps, in run order.
    func storeHygieneSteps() -> [StoreHygieneStep] {
        var steps = [
            // Day-sized steps up to a day ago, at most `maximumStepsPerPass` of them a run:
            // a device that has never purged catches up over a few runs.
            StoreHygieneStep(job: .historyPurge, interval: 24 * 60 * 60) { [storeHygieneNow, purgeHistoryInSteps] context in
                let cutoff = storeHygieneNow().addingTimeInterval(-PersistentHistoryPurger.retention)
                switch await purgeHistoryInSteps(cutoff, context) {
                case .caughtUp:
                    return .done
                case .stepLimitReached:
                    return .moreToDo
                case .cancelled, .failed, .storeNotAttached:
                    return .stopped
                }
            }
        ]
        // After the purge, which is bounded and cheap, so a cancellation stops this one
        // rather than it. Its own history is trimmed by a later purge either way: the purge
        // keeps the last day.
        if let contentEviction {
            steps.append(StoreHygieneStep(job: .contentEviction, interval: 24 * 60 * 60) { context in
                await contentEviction.run(in: context)
            })
        }
        return steps
    }

    /// A cheap preflight: each step owns its cadence independently of the
    /// store-wide passes. Rechecked inside the exclusive maintenance run.
    func hasDueStoreHygieneStep() -> Bool {
        let now = storeHygieneNow().timeIntervalSince1970
        return storeHygieneSteps().contains { step in
            WallClockCadence.isDue(
                lastRun: maintenanceScheduleDefaults.double(forKey: Self.storeHygieneCadenceKey(for: step.job)),
                interval: step.interval,
                now: now
            )
        }
    }

    /// Runs each step whose cadence is due, in order, and stops once the task is cancelled.
    /// Call it inside the store maintenance's exclusive run, with the store loaded and
    /// attached: `runStoreMaintenanceIfDue(in:)` calls it after any due passes.
    ///
    /// - Returns: what each step that ran answered.
    @discardableResult
    func runStoreHygieneSteps(in context: NSManagedObjectContext) async -> [StoreHygieneRecord.Job: StoreHygieneStep.Result] {
        guard await remoteConfig.isEnabled(.databaseMaintenanceEnabled) else {
            Log.info("Store hygiene skipped; database maintenance is disabled by remote config", category: .coreData)
            return [:]
        }
        var results: [StoreHygieneRecord.Job: StoreHygieneStep.Result] = [:]
        for step in storeHygieneSteps() {
            guard !Task.isCancelled else { break }
            let key = Self.storeHygieneCadenceKey(for: step.job)
            guard WallClockCadence.isDue(
                lastRun: maintenanceScheduleDefaults.double(forKey: key),
                interval: step.interval,
                now: storeHygieneNow().timeIntervalSince1970
            ) else {
                continue
            }
            let result = await step.run(context)
            results[step.job] = result
            switch result {
            case .done:
                let finishedAt = storeHygieneNow()
                maintenanceScheduleDefaults.set(finishedAt.timeIntervalSince1970, forKey: key)
                storeHygieneRecord.recordSuccess(step.job, by: .storeMaintenance, at: finishedAt)
            case .moreToDo:
                Log.info("Store hygiene step \(step.job.rawValue) has more to do; continues at the next run", category: .coreData)
            case .stopped:
                Log.info("Store hygiene step \(step.job.rawValue) stopped; due again at the next run", category: .coreData)
            }
        }
        return results
    }
}
