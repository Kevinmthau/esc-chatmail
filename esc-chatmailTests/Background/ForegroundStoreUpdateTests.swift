import XCTest
@testable import esc_chatmail

/// What the foreground does before it opens a store that would migrate (architecture review
/// 2026-11, coredata-stack#3 step 5): the free-space floor (`StoreMigrationSpaceFloor`), the
/// plan (`ForegroundStoreLoadPolicy`), the launch screen's words, and the background time
/// held while it runs (`StoreUpdateBackgroundTime`).
@MainActor
final class ForegroundStoreUpdateTests: XCTestCase {
    private static let mb: Int64 = 1024 * 1024

    // MARK: - Free-space floor

    // Revert-check: dropping the store's or the log's bytes from
    // `StoreMigrationSpaceFloor.requiredBytes(storeFileBytes:writeAheadLogBytes:)`.
    func testFloor_isTheStoreAndItsLogPlusTheLowStorageThreshold() {
        XCTAssertEqual(
            StoreMigrationSpaceFloor.requiredBytes(storeFileBytes: 900 * Self.mb, writeAheadLogBytes: 40 * Self.mb),
            940 * Self.mb + StoreVolumeFreeSpace.lowStorageThresholdBytes
        )
    }

    func testFloor_readsTheFilesSizes_andAMissingOneCountsAsNothing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ForegroundStoreUpdateTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("ESCChatmail.sqlite")
        try Data(count: 4_096).write(to: storeURL)

        XCTAssertEqual(
            StoreMigrationSpaceFloor.requiredBytes(forStoreAt: storeURL),
            4_096 + StoreVolumeFreeSpace.lowStorageThresholdBytes
        )
        try Data(count: 1_024).write(to: URL(fileURLWithPath: storeURL.path + "-wal"))
        XCTAssertEqual(
            StoreMigrationSpaceFloor.requiredBytes(forStoreAt: storeURL),
            5_120 + StoreVolumeFreeSpace.lowStorageThresholdBytes
        )
    }

    // Revert-check: `StoreMigrationSpaceFloor.admits` refusing an unknown reading (a failed
    // read would then keep every migration from starting).
    func testFloor_unknownReadingAdmits_andBelowTheFloorRefuses() {
        XCTAssertTrue(StoreMigrationSpaceFloor.admits(availableBytes: nil, requiredBytes: 1_000))
        XCTAssertTrue(StoreMigrationSpaceFloor.admits(availableBytes: 1_000, requiredBytes: 1_000))
        XCTAssertFalse(StoreMigrationSpaceFloor.admits(availableBytes: 999, requiredBytes: 1_000))
    }

    // MARK: - Plan

    // Revert-check: the `guard case .needsMigration` in `ForegroundStoreLoadPolicy.plan`
    // (every load is then announced as an update and held), and the floor check after it
    // (a migration then starts below its floor).
    func testPlan_migratesOnlyWhatNeedsIt_andRefusesBelowTheFloor() {
        let needsMigration = StoreMigrationPreflight.Verdict.needsMigration(storeOrdinal: 8, storeIdentifier: "store")

        XCTAssertEqual(
            ForegroundStoreLoadPolicy.plan(verdict: needsMigration, requiredBytes: { 1_000 }, availableBytes: { 5_000 }),
            .load(migrates: true)
        )
        XCTAssertEqual(
            ForegroundStoreLoadPolicy.plan(verdict: needsMigration, requiredBytes: { 1_000 }, availableBytes: { nil }),
            .load(migrates: true)
        )
        XCTAssertEqual(
            ForegroundStoreLoadPolicy.plan(verdict: needsMigration, requiredBytes: { 1_000 }, availableBytes: { 400 }),
            .refuseForSpace(StoreMigrationSpaceRefusal(requiredBytes: 1_000, availableBytes: 400))
        )
        for verdict: StoreMigrationPreflight.Verdict in [
            .noStore, .compatible(storeIdentifier: "store"), .newer(storeOrdinal: 10, storeIdentifier: nil), .unreadable
        ] {
            XCTAssertEqual(
                ForegroundStoreLoadPolicy.plan(verdict: verdict, requiredBytes: { 1_000 }, availableBytes: { 400 }),
                .load(migrates: false),
                "\(verdict)"
            )
        }
    }

    /// A store whose update a kill interrupted after the migration committed is announced and
    /// held as an update, and never held to the migration's floor: what is left is the load's
    /// conversion, in place, and a record left a moment too long names a store with nothing to
    /// do, which a refusal would leave behind a space screen with no Reset Mailbox.
    ///
    /// Revert-check: handle `.unfinishedUpdate` with `.needsMigration` in
    /// `ForegroundStoreLoadPolicy.plan` (the floor refuses it).
    func testPlan_unfinishedUpdate_isAnnouncedButNeverHeldToTheFloor() {
        let unfinished = StoreMigrationPreflight.Verdict.unfinishedUpdate(storeOrdinal: 9, storeIdentifier: "store")

        XCTAssertEqual(
            ForegroundStoreLoadPolicy.plan(verdict: unfinished, requiredBytes: { 1_000 }, availableBytes: { 0 }),
            .load(migrates: true)
        )
    }

    // MARK: - Launch screen

    // Revert-check: the `StoreMigrationSpaceRefusal` check in
    // `AppLoadingPolicy.storeLoadFailureKind` (the refusal then reads as the generic full
    // disk, or as an unrecognized failure, and never says how much the update needs).
    func testNotice_spaceRefusal_namesTheShortfall_andOffersNoReset() {
        let refusal = StoreMigrationSpaceRefusal(requiredBytes: 1_200 * Self.mb, availableBytes: 700 * Self.mb)

        let kind = AppLoadingPolicy.storeLoadFailureKind(for: refusal, availableCapacityBytes: 700 * Self.mb)
        let notice = AppLoadingPolicy.storeLoadFailureNotice(
            for: kind,
            resetEligibleFailureCount: AppLoadingPolicy.mailboxResetFailureThreshold,
            isFreeSpaceKnown: true
        )

        XCTAssertEqual(kind, .insufficientStorageForUpdate(shortfallBytes: 500 * Self.mb))
        XCTAssertTrue(
            notice.message.contains(ByteCountFormatter.string(fromByteCount: 500 * Self.mb, countStyle: .file)),
            notice.message
        )
        XCTAssertFalse(notice.offersMailboxReset, "Freeing space keeps the mailbox; a reset never helps here")
        XCTAssertFalse(AppLoadingPolicy.offersResetPastThreshold(kind))
    }

    // Revert-check: the `>= 2` in `AppLoadingPolicy.notice(_:for:recordedFailureCount:)`
    // (the first failure then says it has failed once before), and the `.migrationFailed`
    // guard (a newer version's store, which fails every time by design, would count too).
    func testNotice_migrationThatFailedBefore_saysHowManyTimes_andNothingElseDoes() {
        let migrationFailed = AppLoadingPolicy.storeLoadFailureNotice(
            for: .migrationFailed,
            resetEligibleFailureCount: 1,
            isFreeSpaceKnown: true
        )
        let newer = AppLoadingPolicy.storeLoadFailureNotice(
            for: .storeFromNewerVersion,
            resetEligibleFailureCount: 1,
            isFreeSpaceKnown: true
        )

        XCTAssertTrue(
            AppLoadingPolicy.notice(migrationFailed, for: .migrationFailed, recordedFailureCount: 3).message
                .hasSuffix(" The update has failed 3 times on this device.")
        )
        XCTAssertEqual(AppLoadingPolicy.notice(migrationFailed, for: .migrationFailed, recordedFailureCount: 1), migrationFailed)
        XCTAssertEqual(AppLoadingPolicy.notice(migrationFailed, for: .migrationFailed, recordedFailureCount: nil), migrationFailed)
        XCTAssertEqual(AppLoadingPolicy.notice(newer, for: .storeFromNewerVersion, recordedFailureCount: 5), newer)
    }

    // Revert-check: the `AppLoadingPolicy.notice(_:for:recordedFailureCount:)` call in
    // `AppLoadingModel.showStoreLoadFailure` (the count it is given is then never shown).
    func testLoadingModel_failedMigration_showsTheCountItIsGiven() {
        let model = AppLoadingModel(
            requestRetry: {},
            availableCapacityBytes: { 50 * 1024 * 1024 * 1024 },
            isProtectedDataAvailable: { true }
        )

        model.showStoreLoadFailure(PersistentStoreLoadError.migrationFailed(CocoaError(.migration)), recordedMigrationFailures: 2)

        XCTAssertTrue(model.storeLoadFailure?.message.contains("failed 2 times") == true, model.storeLoadFailure?.message ?? "nil")
    }

    /// Try Again permits a reload only over a latch: a permit given over a space refusal is
    /// not spent by the container's first load, and the timed retry after a failed migration
    /// would run it again.
    ///
    /// Revert-check: the `if isShowingDeterministicLatch` around the permit in
    /// `AppLoadingModel.retry`.
    func testRetry_permitsAReloadOnlyOverALatch() {
        let permits = PermitCounter()
        let model = AppLoadingModel(
            requestRetry: {},
            permitReloadAfterDeterministicFailure: { permits.count += 1 },
            availableCapacityBytes: { 50 * 1024 * 1024 * 1024 },
            isProtectedDataAvailable: { true }
        )

        model.showStoreLoadFailure(StoreMigrationSpaceRefusal(requiredBytes: 2_000, availableBytes: 1_000))
        model.retry()
        XCTAssertEqual(permits.count, 0, "A refusal is no latch")
        model.showStoreLoadFailure(PersistentStoreLoadError.unavailable(CocoaError(.fileReadUnknown)))
        model.retry()
        XCTAssertEqual(permits.count, 0, "Nor is a store kept unopened, which a timed retry reloads anyway")
        model.showStoreLoadFailure(CoreDataError.storeLoadFailed(PersistentStoreLoadError.migrationFailed(CocoaError(.migration))))
        model.retry()
        XCTAssertEqual(permits.count, 1)
        model.showStoreLoadFailure(PersistentStoreLoadError.storeFromNewerVersion(CocoaError(.migration)))
        model.retry()
        XCTAssertEqual(permits.count, 2)
    }

    // Revert-check: the `guard isShowingSpaceRefusal` in `AppLoadingModel.clearSpaceRefusalNotice`
    // (an attempt that starts then takes down any notice, a failed migration's included).
    func testClearSpaceRefusalNotice_takesDownARefusalAndNothingElse() {
        let model = AppLoadingModel(requestRetry: {}, availableCapacityBytes: { 50 * 1024 * 1024 * 1024 })

        model.showStoreLoadFailure(PersistentStoreLoadError.migrationFailed(CocoaError(.migration)))
        model.clearSpaceRefusalNotice()
        XCTAssertNotNil(model.storeLoadFailure)

        model.showStoreLoadFailure(StoreMigrationSpaceRefusal(requiredBytes: 2_000, availableBytes: 1_000))
        model.clearSpaceRefusalNotice()
        XCTAssertNil(model.storeLoadFailure)
    }

    // Revert-check: `entry.kind == .migrationFailed` in
    // `StoreLoadFailureRecord.migrationFailureCount`, and the store comparison of
    // `matchingEntry` it rests on (another store's count would be shown).
    func testRecord_migrationFailureCount_isThisStoresAndBuildsMigrationFailuresOnly() throws {
        let suiteName = "ForegroundStoreUpdateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "200")
        XCTAssertNil(record.migrationFailureCount(storeIdentifier: "store"))

        record.recordFailure(storeIdentifier: "store", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: CocoaError(.migration))
        record.recordFailure(storeIdentifier: "store", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: CocoaError(.migration))

        XCTAssertEqual(record.migrationFailureCount(storeIdentifier: "store"), 2)
        XCTAssertNil(record.migrationFailureCount(storeIdentifier: "another store"))
        XCTAssertNil(record.migrationFailureCount(storeIdentifier: nil))
        XCTAssertNil(StoreLoadFailureRecord(defaults: defaults, buildVersion: "201").migrationFailureCount(storeIdentifier: "store"))

        // A store a newer version wrote fails every time by design: not a migration failure.
        record.recordFailure(storeIdentifier: "newer store", kind: .storeFromNewerVersion, storeModelOrdinal: 10, buildModelOrdinal: 9, error: CocoaError(.migration))
        record.recordFailure(storeIdentifier: "newer store", kind: .storeFromNewerVersion, storeModelOrdinal: 10, buildModelOrdinal: 9, error: CocoaError(.migration))
        XCTAssertNil(record.migrationFailureCount(storeIdentifier: "newer store"))
    }

    /// Space refusals are counted apart: they never add to the migration's failures, before
    /// or after one, and the diagnostics show them as their own number.
    ///
    /// Revert-check: `StoreLoadFailureRecord.recordSpaceRefusal` adding to `count` (seven
    /// refusals and one failure then read "failed 8 times", the review's probe), and the
    /// refusal redirect at the top of `recordFailure`.
    func testRecord_spaceRefusals_areCountedApartFromMigrationFailures() throws {
        let suiteName = "ForegroundStoreUpdateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let record = StoreLoadFailureRecord(defaults: defaults, buildVersion: "200")

        record.recordSpaceRefusal(storeIdentifier: "store", storeModelOrdinal: 8, buildModelOrdinal: 9)
        XCTAssertNil(record.migrationFailureCount(storeIdentifier: "store"), "Refusals alone are no failure")
        record.recordFailure(storeIdentifier: "store", kind: .insufficientSpaceForMigration, storeModelOrdinal: 8, buildModelOrdinal: 9, error: CocoaError(.fileWriteOutOfSpace))
        record.recordFailure(storeIdentifier: "store", kind: .migrationFailed, storeModelOrdinal: 8, buildModelOrdinal: 9, error: CocoaError(.migration))
        record.recordSpaceRefusal(storeIdentifier: "store", storeModelOrdinal: 8, buildModelOrdinal: 9)

        XCTAssertEqual(record.migrationFailureCount(storeIdentifier: "store"), 1)
        let entry = try XCTUnwrap(record.entry())
        XCTAssertEqual(entry.kind, .migrationFailed)
        XCTAssertEqual(entry.count, 1)
        XCTAssertEqual(entry.spaceRefusals, 3)
        let json = try XCTUnwrap(record.jsonObject())
        XCTAssertEqual(json["count"] as? Int, 1)
        XCTAssertEqual(json["spaceRefusals"] as? Int, 3)
    }

    /// A grant the platform expires while `begin` is still asking for it is ended as soon
    /// as it is stored, not kept as a live grant for a quit hold to wait on.
    ///
    /// Revert-check: the `expiredBeforeStored` handling in `StoreUpdateBackgroundTime.begin`
    /// (the grant is then stored after its expiration ran, and never ended).
    func testBackgroundTime_expiryDuringBegin_endsTheGrantOnceStored() {
        let grants = ExpiringAtOnceGrants()
        let time = StoreUpdateBackgroundTime(provider: grants)

        let end = time.begin()

        XCTAssertFalse(time.isUpdating)
        XCTAssertEqual(grants.ended, 1)
        end()
        XCTAssertEqual(grants.ended, 1)
    }

    func testLoadingModel_updatingState_isSetAndCleared() {
        let model = AppLoadingModel(requestRetry: {})

        model.setUpdatingStore(true)
        XCTAssertTrue(model.isUpdatingStore)
        model.setUpdatingStore(false)
        XCTAssertFalse(model.isUpdatingStore)
    }

    // MARK: - Background time

    // Revert-check: the `activeGrants.removeValue` guard in `StoreUpdateBackgroundTime.end`
    // (a second end then ends the platform grant twice).
    func testBackgroundTime_heldUntilEnded_andEndedOnce() {
        let grants = StoreUpdateGrantRecorder()
        let time = StoreUpdateBackgroundTime(provider: grants)

        let end = time.begin()
        XCTAssertTrue(time.isUpdating)
        XCTAssertEqual(grants.begun, 1)
        end()
        end()

        XCTAssertFalse(time.isUpdating)
        XCTAssertEqual(grants.ended, 1)
    }

    /// An expired grant is ended at once, and the update counts as no longer holding time,
    /// though the migration itself goes on: a quit hold then does not wait for it.
    ///
    /// Revert-check: the `onExpiration` handler passed to the provider in
    /// `StoreUpdateBackgroundTime.begin` (an expired grant then stays held, which UIKit
    /// answers by killing the process).
    func testBackgroundTime_expiration_endsTheGrantAtOnce_andALaterEndDoesNothing() {
        let grants = StoreUpdateGrantRecorder()
        let time = StoreUpdateBackgroundTime(provider: grants)
        let end = time.begin()

        grants.expireAll()

        XCTAssertEqual(grants.ended, 1)
        XCTAssertFalse(time.isUpdating)
        end()
        XCTAssertEqual(grants.ended, 1)
    }

    func testBackgroundTime_twoUpdates_holdUntilBothEnd() {
        let grants = StoreUpdateGrantRecorder()
        let time = StoreUpdateBackgroundTime(provider: grants)

        let first = time.begin()
        let second = time.begin()
        first()
        XCTAssertTrue(time.isUpdating)
        second()

        XCTAssertFalse(time.isUpdating)
        XCTAssertEqual(grants.ended, 2)
    }
}

/// A grant the platform expires inside `begin`, before it returns.
@MainActor
private final class ExpiringAtOnceGrants: StoreUpdateBackgroundTimeProviding {
    private(set) var ended = 0

    func begin(onExpiration: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void {
        onExpiration()
        return { [weak self] in self?.ended += 1 }
    }
}

/// Counts the reload permits a model asked for.
@MainActor
private final class PermitCounter {
    var count = 0
}
