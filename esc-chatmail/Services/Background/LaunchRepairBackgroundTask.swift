#if os(iOS)
import Foundation

/// The mailbox-wide launch passes carried on while the app is not in use (architecture review
/// 2026-11, startup-lifecycle#5): a processing task that asks for external power and no network
/// (Kevin, 2026-11-30), submitted only while a pass is unfinished
/// (`MailboxLaunchPassService`). The passes are the V6 name refresh, the two persisted
/// chat-preview passes, the verdict backfill and the damaged-body scan; after a version bump
/// each walks every received body, which on a large mailbox takes longer than the app is open.
///
/// Four things hold it together:
/// - Its handler is registered in `App.init` (`configureBackgroundTasks`), with the others,
///   before any submit: `BGTaskScheduler` raises on a request whose identifier has no handler,
///   and delivers a task only to a handler registered before launch ends. The identifier is in
///   `Info.plist`'s `BGTaskSchedulerPermittedIdentifiers`, permanently: a device can hold a
///   request for it across an update, so a build that drops the task keeps a retired handler
///   for it (`BackgroundTaskRegistering.retire`), as the vacuum's.
/// - It prepares persistence alone, through the background entry
///   (`AppStartupBootstrap.preparePersistenceForBackgroundTask()`), as the daily cleanup does, and
///   restores no session: the passes read and write only what is on the device, and the restore
///   asks Google for a new token whenever the stored one has expired, which overnight it has, so
///   with no network it would hold the account and run nothing. The passes are account work all
///   the same: each batch takes a lease and asks whether its request is current, so a launch
///   restore or a sign-out that begins meanwhile stops them between batches.
/// - The registry does not submit it again after a run
///   (`BackgroundTaskConfiguration.onDemandProcessing`); its run does, where a pass is still
///   unfinished (`MailboxLaunchPassService.runForBackgroundTask`), before the run returns,
///   which is before the task is completed.
/// - At its expiry the run cancels the passes and returns within
///   `MailboxLaunchPassService.expiryUnwindAllowance`, without waiting for a pass parked on the
///   account-work lease, which no cancellation reaches.
///
/// Not on the Mac, which has no `BGTaskScheduler`: there the passes run in process.
@MainActor
final class LaunchRepairBackgroundTask: MailboxLaunchPassBackgroundContinuation {
    static let identifier = "com.esc.inboxchat.launchRepair"
    /// How soon after a submit the system may start it. It still waits for power and for the
    /// device to be idle. Short, so that a run cut short by its expiry, or stopped for Low Power
    /// Mode or heat (`LaunchPassPowerPolicy`), can be given another window the same night.
    static let interval: TimeInterval = 15 * 60

    static let shared = LaunchRepairBackgroundTask()

    private let registry: BackgroundTaskRegistry
    private let persistenceReadiness: @Sendable () async -> BackgroundLaunchReadiness
    private let passes: @MainActor () -> MailboxLaunchPassService

    /// Internal (not private) only so tests can pass a registry with spy seams. Never build a
    /// second instance around the default `.shared` registry: registering an identifier
    /// `BGTaskScheduler` already holds is an Apple assertion that aborts the process.
    ///
    /// - Parameters:
    ///   - persistenceReadiness: The background entry. Refused in the unit-test host, which
    ///     must not run the launch bootstrap.
    ///   - passes: The app's one runner of the passes, read only when a task runs.
    init(
        registry: BackgroundTaskRegistry = .shared,
        persistenceReadiness: @escaping @Sendable () async -> BackgroundLaunchReadiness = {
            guard !RuntimeEnvironment.isRunningUnitTests else { return .notReady }
            return await AppStartupBootstrap.shared.preparePersistenceForBackgroundTask()
        },
        passes: @escaping @MainActor () -> MailboxLaunchPassService = {
            Dependencies.shared.mailboxLaunchPasses
        }
    ) {
        self.registry = registry
        self.persistenceReadiness = persistenceReadiness
        self.passes = passes
        registry.register(
            config: .onDemandProcessing(
                identifier: Self.identifier,
                interval: Self.interval,
                requiresNetwork: false,
                requiresPower: true
            ),
            handler: { [weak self] in
                guard let self else { return .failed }
                return await self.run()
            }
        )
    }

    /// The task's handler. A store left closed for the foreground runs nothing and submits
    /// nothing: the foreground launch that migrates it starts the passes and asks again. So
    /// does a launch whose persistence could not be made ready.
    func run() async -> BackgroundTaskHandlerOutcome {
        switch await persistenceReadiness() {
        case .ready:
            break
        case .storeMigrationDeferred(let reason):
            return .storeMigrationDeferred(reason)
        case .notReady:
            return .failed
        }
        let endedInTime = await passes().runForBackgroundTask()
        return endedInTime ? .succeeded : .failed
    }

    func keepSubmitted(_ isNeeded: Bool) async {
        if isNeeded {
            await registry.scheduleIfNotPending([Self.identifier])
        } else {
            registry.cancel(Self.identifier)
        }
    }
}
#endif
