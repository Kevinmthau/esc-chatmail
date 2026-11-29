import Foundation

/// Carries a store-load failure from the startup bootstrap to
/// `AppLoadingView`, and its Try Again and Reset Mailbox actions back. Before
/// this, a failed load left the launch spinner up forever with no message.
@MainActor
final class AppLoadingModel: ObservableObject {
    static let shared = AppLoadingModel()

    @Published private(set) var storeLoadFailure: AppLoadingPolicy.StoreLoadFailureNotice?
    /// The load under way migrates the store (`ForegroundStoreLoadPolicy`), so the spinner
    /// says the mailbox is being updated instead of standing alone for as long as it takes.
    @Published private(set) var isUpdatingStore = false

    private let requestRetry: @Sendable () async -> Void
    /// Lets the retry the user asked for reload a store whose migration
    /// failed (`CoreDataStack.permitReloadAfterDeterministicFailure()`), which
    /// the launch loop's timed retries leave alone.
    private let permitReloadAfterDeterministicFailure: @MainActor () -> Void
    private let resetStore: @MainActor () -> CoreDataStack.StoreResetOutcome
    private let availableCapacityBytes: @Sendable () -> Int64?
    private let isProtectedDataAvailable: @MainActor () -> Bool
    /// How many times the store's migration has failed with this build, the failure on screen
    /// included (`StoreLoadFailureRecord`); read when a failure is shown.
    private let recordedFailureCount: @Sendable () -> Int?
    /// Consecutive failures toward offering Reset Mailbox
    /// (`AppLoadingPolicy.resetEligibleFailureCount`).
    private var resetEligibleFailureCount = 0

    /// `requestRetry` defaults inside the body rather than as a default
    /// argument: a cross-actor call in a default-argument closure compiles
    /// without `await`, and the `await` it seems to need fails the build.
    init(
        requestRetry: (@Sendable () async -> Void)? = nil,
        resetStore: @escaping @MainActor () -> CoreDataStack.StoreResetOutcome = {
            CoreDataStack.shared.resetStoreAfterLoadFailure()
        },
        permitReloadAfterDeterministicFailure: @escaping @MainActor () -> Void = {
            CoreDataStack.shared.permitReloadAfterDeterministicFailure()
        },
        availableCapacityBytes: @escaping @Sendable () -> Int64? = {
            StoreVolumeFreeSpace.availableBytes()
        },
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = {
            ProtectedDataAvailability.isAvailable
        },
        recordedFailureCount: @escaping @Sendable () -> Int? = {
            StoreLoadFailureRecord.shared.failureCountForThisBuild()
        }
    ) {
        self.requestRetry = requestRetry ?? {
            await AppStartupBootstrap.shared.requestPersistenceRetry()
        }
        self.resetStore = resetStore
        self.permitReloadAfterDeterministicFailure = permitReloadAfterDeterministicFailure
        self.availableCapacityBytes = availableCapacityBytes
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.recordedFailureCount = recordedFailureCount
    }

    func showStoreLoadFailure(_ error: Error) {
        let availableBytes = availableCapacityBytes()
        let isFreeSpaceKnown = availableBytes != nil
        let kind = AppLoadingPolicy.storeLoadFailureKind(
            for: error,
            availableCapacityBytes: availableBytes
        )
        resetEligibleFailureCount = AppLoadingPolicy.resetEligibleFailureCount(
            afterFailureOf: kind,
            previousCount: resetEligibleFailureCount,
            isProtectedDataAvailable: isProtectedDataAvailable(),
            isFreeSpaceKnown: isFreeSpaceKnown
        )
        storeLoadFailure = AppLoadingPolicy.notice(
            AppLoadingPolicy.storeLoadFailureNotice(
                for: kind,
                resetEligibleFailureCount: resetEligibleFailureCount,
                isFreeSpaceKnown: isFreeSpaceKnown
            ),
            for: kind,
            recordedFailureCount: recordedFailureCount()
        )
    }

    func clearStoreLoadFailure() {
        storeLoadFailure = nil
        resetEligibleFailureCount = 0
    }

    /// Set while a load that migrates the store runs, and cleared when it ends, however it
    /// ends; a failure's notice replaces it.
    func setUpdatingStore(_ updating: Bool) {
        guard isUpdatingStore != updating else { return }
        isUpdatingStore = updating
    }

    /// Returns to the spinner while the bootstrap retries; a retry that fails
    /// again shows the notice again.
    func retry() {
        storeLoadFailure = nil
        // The user asked: this reload may run a failed migration again, and
        // after a reset it must load the empty store.
        permitReloadAfterDeterministicFailure()
        let requestRetry = self.requestRetry
        Task {
            await requestRetry()
        }
    }

    /// Backs up and removes the store, then retries, which loads an empty
    /// store that sync refills. Reached from the confirmation behind Reset
    /// Mailbox, so it does nothing unless the notice on screen still offers
    /// the reset: a failure of another kind may have replaced it while the
    /// confirmation was up.
    ///
    /// The stack refuses while a load is in flight and holds the load's
    /// in-flight claim through the removal, so no load can start between its
    /// checks and the removal (`CoreDataStack.resetStoreAfterLoadFailure()`);
    /// loads run off the main thread, so the main actor no longer does that.
    /// The backup is a file copy, which APFS performs as a clone, so it does
    /// not stall the main thread on a large store.
    func resetMailbox() {
        guard storeLoadFailure?.offersMailboxReset == true else { return }
        switch resetStore() {
        case .removed:
            // The empty store has to earn the offer again: resetting it a
            // second time cannot help.
            resetEligibleFailureCount = 0
            retry()
        case .notResettable:
            // No resettable failure is latched any more (the store opened, or
            // a retry is under way), or the disk filled or could no longer be
            // measured since the offer; the next attempt reports what is true.
            retry()
        case .failed:
            storeLoadFailure = AppLoadingPolicy.mailboxResetFailedNotice
        }
    }
}
