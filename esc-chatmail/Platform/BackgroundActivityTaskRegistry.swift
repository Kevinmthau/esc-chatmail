#if os(macOS)
import Foundation
import IOKit.ps

/// The Mac maintenance scheduler. `BackgroundTaskRegistry`, the iOS one, is
/// built on `BGTaskScheduler`, which macOS does not have.
typealias PlatformBackgroundTaskRegistry = BackgroundActivityTaskRegistry

/// Runs the registered maintenance jobs (analyze, cleanup) as
/// `NSBackgroundActivityScheduler` activities, which the system starts when
/// energy, thermal state and CPU load suit it.
///
/// Each job is a one-shot activity aimed at a persisted due date, re-armed a
/// full interval out after every run. A repeating activity would restart its
/// clock at every launch, because nothing about it survives a quit;
/// `BackgroundActivitySchedulePolicy` explains why that would keep a weekly
/// job from ever running and owns the timing rules.
///
/// MainActor-isolated: registration and scheduling run on the main thread,
/// and the activity block, which the system calls on a background queue, hops
/// here before it touches any state.
@MainActor
final class BackgroundActivityTaskRegistry: BackgroundTaskRegistering {
    static let shared = BackgroundActivityTaskRegistry()

    private struct Registration {
        let config: BackgroundTaskConfiguration
        let handler: () async -> BackgroundTaskHandlerOutcome
    }

    /// `token` tells the activity's own block which schedule it belongs to,
    /// since the block cannot capture the (non-`Sendable`) scheduler itself.
    private struct ScheduledActivity {
        let token: UUID
        let scheduler: NSBackgroundActivityScheduler
    }

    private static let dueDateKeyPrefix = "backgroundActivity.dueDate."

    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let runner: DeferrableActivityRunner
    private var registrations: [String: Registration] = [:]
    /// The activity waiting for each identifier. Activities exist only in this
    /// process, so this map is what "pending" means here; the persisted due
    /// date is what carries a schedule across launches.
    private var scheduledActivities: [String: ScheduledActivity] = [:]
    private var runningIdentifiers: Set<String> = []

    init(
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        runner: DeferrableActivityRunner = DeferrableActivityRunner()
    ) {
        self.defaults = defaults
        self.now = now
        self.runner = runner
    }

    func register(
        config: BackgroundTaskConfiguration,
        handler: @escaping () async -> BackgroundTaskHandlerOutcome
    ) {
        registrations[config.identifier] = Registration(config: config, handler: handler)
        Log.debug("Registered background activity: \(config.identifier)", category: .background)
    }

    /// An activity lives only in this process and nothing here registered
    /// one for a retired identifier, so all that is left of the job is the
    /// due date an earlier build stored.
    func retire(_ identifier: String) {
        defaults.removeObject(forKey: Self.dueDateKeyPrefix + identifier)
    }

    func scheduleIfNotPending(_ identifiers: [String]) async {
        for identifier in identifiers {
            if scheduledActivities[identifier] != nil || runningIdentifiers.contains(identifier) {
                Log.debug("Skipping still-pending background activity: \(identifier)", category: .background)
            } else {
                schedule(identifier)
            }
        }
    }

    private func schedule(_ identifier: String) {
        guard let registration = registrations[identifier] else {
            Log.warning("Cannot schedule unknown background activity: \(unredacted: identifier)", category: .background)
            return
        }

        let jobInterval = registration.config.interval
        let scheduledAt = now()
        let dueDate = BackgroundActivitySchedulePolicy.dueDate(
            stored: storedDueDate(for: identifier),
            jobInterval: jobInterval,
            now: scheduledAt
        )
        storeDueDate(dueDate, for: identifier)
        let timing = BackgroundActivitySchedulePolicy.activityTiming(
            dueDate: dueDate,
            jobInterval: jobInterval,
            now: scheduledAt
        )

        let scheduler = NSBackgroundActivityScheduler(identifier: identifier)
        scheduler.repeats = false
        scheduler.interval = timing.interval
        scheduler.tolerance = timing.tolerance
        scheduler.qualityOfService = .background
        let token = UUID()
        scheduledActivities[identifier] = ScheduledActivity(token: token, scheduler: scheduler)

        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                guard let self else {
                    completion(.finished)
                    return
                }
                await self.runActivity(identifier, token: token, completion: completion)
            }
        }
        Log.debug("Scheduled background activity: \(identifier)", category: .background)
    }

    private func runActivity(
        _ identifier: String,
        token: UUID,
        completion: @escaping NSBackgroundActivityScheduler.CompletionHandler
    ) async {
        guard let activity = scheduledActivities[identifier],
              activity.token == token,
              let registration = registrations[identifier] else {
            completion(.finished)
            return
        }

        let scheduler = activity.scheduler
        let requiresExternalPower = registration.config.requiresExternalPower
        let shouldDefer = {
            BackgroundActivitySchedulePolicy.shouldDefer(
                systemRequestsDeferral: scheduler.shouldDefer,
                requiresExternalPower: requiresExternalPower,
                isOnExternalPower: Self.isOnExternalPower()
            )
        }
        if shouldDefer() {
            // The system calls the block again later; the activity stays
            // pending, so a launch-time schedule still skips it.
            completion(.deferred)
            return
        }

        scheduledActivities[identifier] = nil
        runningIdentifiers.insert(identifier)
        // Asked again while the handler runs, which is cancelled the first time
        // the answer is yes (`DeferrableActivityRunner`); until 2026-11-29 it was
        // asked once, before the start, and a run the system wanted back went on
        // to its end (architecture review 2026-11, mac-platform#4). The runner
        // takes what the system would be told. A handler here never answers
        // `.storeMigrationDeferred`: activities start only after the
        // foreground's `preparePersistenceUntilReady()`, so their readiness is
        // always the warm shortcut (`BackgroundStoreAdmission`). If one ever
        // did, finishing it would store a full interval's due date for a job
        // that ran nothing; completing it as `.deferred`, with the due date
        // kept, would be the right answer then.
        let handler = registration.handler
        let outcome = await runner.run(handler: { await handler().reportsSuccess }, shouldDefer: shouldDefer)
        runningIdentifiers.remove(identifier)
        guard case .finished(let success) = outcome else {
            // Completed once, as `.deferred`, after the cancelled handler has
            // returned: earlier, the block the system calls again would find no
            // pending activity and finish it a second time, or run into the
            // maintenance run still in flight, fail, and move the job a full
            // interval out. The activity is pending again and the due date is
            // kept, so the next call runs the job.
            scheduledActivities[identifier] = activity
            completion(.deferred)
            Log.debug("Background activity \(identifier) deferred while it ran", category: .background)
            return
        }
        storeDueDate(
            BackgroundActivitySchedulePolicy.dueDate(
                afterRunFinishedAt: now(),
                jobInterval: registration.config.interval
            ),
            for: identifier
        )
        completion(.finished)
        Log.debug("Background activity \(identifier) finished (success: \(success))", category: .background)

        schedule(identifier)
    }

    private func storedDueDate(for identifier: String) -> Date? {
        defaults.object(forKey: Self.dueDateKeyPrefix + identifier) as? Date
    }

    private func storeDueDate(_ dueDate: Date, for identifier: String) {
        defaults.set(dueDate, forKey: Self.dueDateKeyPrefix + identifier)
    }

    /// True on AC power or a UPS, and on a Mac with no battery.
    private static func isOnExternalPower() -> Bool {
        IOPSGetTimeRemainingEstimate() == kIOPSTimeRemainingUnlimited
    }
}
#endif
