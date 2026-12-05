import CoreData
import XCTest
@testable import esc_chatmail

/// The daily analyze and cleanup tasks run only against a store that loaded, and never
/// load it themselves: a cold background launch reaches their handlers without
/// `initializeApp`, so a handler that went straight to the stack made the store's first
/// load (and any migration or recovery-ladder step) ahead of the fresh-install cleanup,
/// and carried on against a coordinator with no store when that load was kept as failed.
///
/// Every test injects what `DatabaseMaintenanceService` reaches (`makeService`): the stack,
/// the readiness, a run coordinator of its own, an HTML boundary over a temporary directory,
/// a recording attachment sweep, and store-wide passes with their own aliases, flags,
/// serializer and announcement. The defaults are the host's shared run boundary, its real
/// `Messages`, `Attachments` and `Previews`, and the shared `AliasManager`. What is still
/// shared is the compose lease registry. Keep this suite out of `Mac.xctestplan`.
@MainActor
final class DatabaseMaintenanceStoreGateTests: XCTestCase {
    private var directoriesToRemove: [URL] = []

    override func tearDown() {
        for directory in directoriesToRemove {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToRemove = []
        super.tearDown()
    }

    // Revert-check: the `persistenceReadiness()` guard in either handler of
    // `DatabaseMaintenanceService.registerBackgroundTasks()`. Without it the readiness is
    // never asked (the stack's own flag still refuses the run, which is the next test).
    func testHandlers_persistenceNotReady_returnFalseWithoutTouchingTheStore() async throws {
        let (container, storeURL) = TestCoreDataStack.makeStorelessContainer()
        directoriesToRemove.append(storeURL.deletingLastPathComponent())
        let stack = CoreDataStack(unloadedPersistentContainerForTesting: container)
        let readiness = ReadinessProbe(answer: .notReady)
        let registry = CapturingTaskRegistry()
        let sweep = SweepRecorder()
        let service = makeService(
            registry: registry,
            stack: stack,
            readiness: { await readiness.ask() },
            sweep: sweep
        )

        let analyzed = try await registry.run(DatabaseMaintenanceService.analyzeTaskIdentifier)
        let cleaned = try await registry.run(DatabaseMaintenanceService.cleanupTaskIdentifier)

        XCTAssertEqual(analyzed, .failed)
        XCTAssertEqual(cleaned, .failed)
        let askCount = await readiness.askCount
        XCTAssertEqual(askCount, 2, "Each handler asks for persistence before anything else")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: storeURL.path),
            "A handler whose persistence is not ready must not start the store's load"
        )
        XCTAssertEqual(sweep.count, 0)
        withExtendedLifetime(service) {}
    }

    // Revert-check: the `.storeMigrationDeferred` arm of
    // `DatabaseMaintenanceService.runOnceReady` (answer `.failed` there and both handlers
    // report failure). A store left closed for the foreground runs neither job, and the
    // task says so apart from a success while reporting success.
    func testHandlers_storeLeftClosedForTheForeground_runNothingAndSaySo() async throws {
        let (container, storeURL) = TestCoreDataStack.makeStorelessContainer()
        directoriesToRemove.append(storeURL.deletingLastPathComponent())
        let stack = CoreDataStack(unloadedPersistentContainerForTesting: container)
        let readiness = ReadinessProbe(answer: .storeMigrationDeferred(.newerStore))
        let registry = CapturingTaskRegistry()
        let sweep = SweepRecorder()
        let suiteName = "DatabaseMaintenanceStoreGateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let record = StoreHygieneRecord(defaults: defaults)
        let service = makeService(
            registry: registry,
            stack: stack,
            readiness: { await readiness.ask() },
            sweep: sweep,
            storeHygieneRecord: record
        )

        let analyzed = try await registry.run(DatabaseMaintenanceService.analyzeTaskIdentifier)
        let cleaned = try await registry.run(DatabaseMaintenanceService.cleanupTaskIdentifier)

        XCTAssertEqual(analyzed, .storeMigrationDeferred(.newerStore))
        XCTAssertEqual(cleaned, .storeMigrationDeferred(.newerStore))
        XCTAssertTrue(analyzed.reportsSuccess)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: storeURL.path),
            "A store left closed is not opened by the job either"
        )
        XCTAssertFalse(stack.isStoreLoadInFlight)
        XCTAssertEqual(sweep.count, 0)
        for job in StoreHygieneRecord.Job.allCases {
            XCTAssertNil(record.lastSuccess(of: job, by: .dailyTask), "A declined run records no hygiene job (\(job))")
        }
        withExtendedLifetime(service) {}
    }

    /// A declined run records no hygiene job, even over a store that would let the jobs run:
    /// the record says what ran, and a decline runs nothing.
    ///
    /// Revert-check: the `.storeMigrationDeferred` arm of
    /// `DatabaseMaintenanceService.runOnceReady` running the job (the loaded store then lets
    /// analyze and the cleanup run, and each records its success).
    func testHandlers_declinedOverALoadedStore_recordNoHygieneJob() async throws {
        let testStack = TestCoreDataStack(storeKind: .sqlite)
        let registry = CapturingTaskRegistry()
        let suiteName = "DatabaseMaintenanceStoreGateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let record = StoreHygieneRecord(defaults: defaults)
        let sweep = SweepRecorder()
        let service = makeService(
            registry: registry,
            stack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            readiness: { .storeMigrationDeferred(.needsMigration) },
            sweep: sweep,
            storeHygieneRecord: record
        )

        let analyzed = try await registry.run(DatabaseMaintenanceService.analyzeTaskIdentifier)
        let cleaned = try await registry.run(DatabaseMaintenanceService.cleanupTaskIdentifier)

        XCTAssertEqual(analyzed, .storeMigrationDeferred(.needsMigration))
        XCTAssertEqual(cleaned, .storeMigrationDeferred(.needsMigration))
        XCTAssertEqual(sweep.count, 0)
        for job in StoreHygieneRecord.Job.allCases {
            XCTAssertNil(record.lastSuccess(of: job, by: .dailyTask), "\(job)")
        }
        withExtendedLifetime(service) {}
    }

    // Revert-check: the `coreDataStack.isStoreLoaded` guard in
    // `DatabaseMaintenanceService.performAnalyze` (then the one in
    // `performCleanupWhileStoreIsIdle`). Without it the task's first touch of the lazy
    // container starts the store's load, which this unopenable store latches as a
    // failure. The cleanup then stops at the attached-store check.
    func testHandlers_readyButStoreNotLoaded_returnFalseWithoutStartingTheLoad() async throws {
        let storeURL = try TestCoreDataStack.makeUnopenableSQLiteStore()
        directoriesToRemove.append(storeURL.deletingLastPathComponent())
        let stack = CoreDataStack(
            unloadedPersistentContainerForTesting: TestCoreDataStack.makeUnloadedSQLiteContainer(storeURL: storeURL)
        )
        let registry = CapturingTaskRegistry()
        let sweep = SweepRecorder()
        let service = makeService(registry: registry, stack: stack, readiness: { .ready }, sweep: sweep)

        let analyzed = try await registry.run(DatabaseMaintenanceService.analyzeTaskIdentifier)
        XCTAssertEqual(analyzed, .failed)
        try await assertNoLoadWasAttempted(stack)

        let cleaned = try await registry.run(DatabaseMaintenanceService.cleanupTaskIdentifier)
        XCTAssertEqual(cleaned, .failed)
        try await assertNoLoadWasAttempted(stack)
        XCTAssertEqual(sweep.count, 0)
        withExtendedLifetime(service) {}
    }

    // HONEST SCOPE: the stack says it is loaded and has no store, as a stack built for
    // tests does, and as no production stack is known to. Reverting the attached-store
    // guard at the start of `performCleanupWhileStoreIsIdle` leaves the answer false
    // (`deleteOrphanedAttachments` asks again and throws), but sends the history purge to a
    // coordinator with no store, whose behavior there is unmeasured; that revert is not run.
    func testCleanup_flagSaysLoadedButNoStoreIsAttached_returnsFalse() async {
        let (container, storeURL) = TestCoreDataStack.makeStorelessContainer()
        directoriesToRemove.append(storeURL.deletingLastPathComponent())
        let sweep = SweepRecorder()
        let service = makeService(
            stack: CoreDataStack(persistentContainerForTesting: container),
            readiness: { .ready },
            sweep: sweep
        )

        let cleaned = await service.performCleanup()

        XCTAssertFalse(cleaned)
        XCTAssertTrue(container.persistentStoreCoordinator.persistentStores.isEmpty)
        XCTAssertEqual(sweep.count, 0)
    }

    /// The control for the refusals above: with a loaded store, the same injected run,
    /// boundary and sweep run both tasks to the end, so a refusal is the guard's and not
    /// the harness's.
    func testHandlers_loadedStore_runToTheEnd() async throws {
        let testStack = TestCoreDataStack(storeKind: .sqlite)
        let registry = CapturingTaskRegistry()
        let sweep = SweepRecorder()
        let service = makeService(
            registry: registry,
            stack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            readiness: { .ready },
            sweep: sweep
        )
        let orphanBody = try XCTUnwrap(service.htmlContentHandler().saveHTML("<p>orphan</p>", for: "orphan"))

        let analyzed = try await registry.run(DatabaseMaintenanceService.analyzeTaskIdentifier)
        let cleaned = try await registry.run(DatabaseMaintenanceService.cleanupTaskIdentifier)

        XCTAssertEqual(analyzed, .succeeded)
        XCTAssertEqual(cleaned, .succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanBody.path))
        XCTAssertEqual(sweep.count, 1)
        withExtendedLifetime(service) {}
    }

    /// Each job the daily tasks run to the end is recorded by the daily path, and none by
    /// the 6-hour one (architecture review 2026-11, coredata-stack#5). The record read is the
    /// one the cleanup's `DataCleanupService` writes too: the service hands it its own.
    ///
    /// Revert-check: each `storeHygieneRecord.recordSuccess(_:by: .dailyTask)` call in
    /// `DatabaseMaintenanceService.performAnalyze` and `performCleanupWhileStoreIsIdle`, one
    /// at a time; and the record passed to `makeDataCleanupService` in
    /// `performCleanupWhileStoreIsIdle` (the `DataCleanupService` then writes elsewhere).
    func testHandlers_loadedStore_recordEachJobsSuccessByTheDailyPath() async throws {
        let testStack = TestCoreDataStack(storeKind: .sqlite)
        let registry = CapturingTaskRegistry()
        let suiteName = "DatabaseMaintenanceStoreGateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let record = StoreHygieneRecord(defaults: defaults)
        let handedRecords = HandedRecordProbe()
        let service = makeService(
            registry: registry,
            stack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            readiness: { .ready },
            sweep: SweepRecorder(),
            storeHygieneRecord: record,
            handedRecords: handedRecords
        )

        let analyzed = try await registry.run(DatabaseMaintenanceService.analyzeTaskIdentifier)
        let cleaned = try await registry.run(DatabaseMaintenanceService.cleanupTaskIdentifier)

        XCTAssertEqual(analyzed, .succeeded)
        XCTAssertEqual(cleaned, .succeeded)
        XCTAssertFalse(DataCleanupService.IncrementalCleanupSchedule.isDue(defaults: defaults))
        XCTAssertEqual(handedRecords.defaults.count, 1)
        XCTAssertTrue(
            handedRecords.defaults.allSatisfy { $0 === defaults },
            "The cleanup's DataCleanupService records into the service's own record"
        )
        // Content eviction is a step of the 6-hour run alone: the daily tasks run no step.
        for job in StoreHygieneRecord.Job.allCases where job != .contentEviction {
            XCTAssertNotNil(record.lastSuccess(of: job, by: .dailyTask), "\(job)")
            XCTAssertNil(record.lastSuccess(of: job, by: .storeMaintenance), "\(job)")
        }
        withExtendedLifetime(service) {}
    }

    /// An attachment sweep that stopped (an expiration mid-walk, a path read that failed)
    /// is not a sweep that ran: the cleanup reports failure and `orphanFileSweeps` is not
    /// recorded, while what did finish is.
    ///
    /// Revert-check: the `attachmentSweep == .completed` guard in
    /// `DatabaseMaintenanceService.performCleanupWhileStoreIsIdle` (the stopped sweep is then
    /// recorded as a success).
    func testCleanup_attachmentSweepStopped_recordsNoOrphanFileSweep() async throws {
        let testStack = TestCoreDataStack(storeKind: .sqlite)
        let registry = CapturingTaskRegistry()
        let suiteName = "DatabaseMaintenanceStoreGateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let record = StoreHygieneRecord(defaults: defaults)
        let sweep = SweepRecorder(outcome: .cancelled)
        let service = makeService(
            registry: registry,
            stack: CoreDataStack(persistentContainerForTesting: testStack.persistentContainer),
            readiness: { .ready },
            sweep: sweep,
            storeHygieneRecord: record
        )

        let cleaned = try await registry.run(DatabaseMaintenanceService.cleanupTaskIdentifier)

        XCTAssertEqual(cleaned, .failed)
        XCTAssertTrue(DataCleanupService.IncrementalCleanupSchedule.isDue(defaults: defaults))
        XCTAssertEqual(sweep.count, 1)
        XCTAssertNil(record.lastSuccess(of: .orphanFileSweeps, by: .dailyTask))
        XCTAssertNotNil(record.lastSuccess(of: .historyPurge, by: .dailyTask))
        XCTAssertNotNil(record.lastSuccess(of: .maintenancePasses, by: .dailyTask))
        withExtendedLifetime(service) {}
    }

    /// Daily cleanup advances only the passes' cadence. A shortly following sync
    /// must still run independently due eviction, on each of two daily cycles.
    func testDailyCleanupThenSync_keepsEvictionOnItsOwnCadenceWithoutRepeatingPasses() async throws {
        let testStack = TestCoreDataStack(storeKind: .sqlite)
        let stack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        let suite = "DailyCleanupEviction.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        directoriesToRemove.append(directory)
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let probe = DailyHygieneProbe(now: Date())
        defaults.set(probe.now.addingTimeInterval(-400 * 86_400).timeIntervalSince1970,
                     forKey: ContentEvictionGraceAnchor.key)
        let eviction = ContentEvictionPass(
            htmlContentHandler: handler,
            attachmentFiles: AttachmentCacheActor(),
            knownNow: { let now = probe.now; return .init(conservative: now, latest: now) },
            defaults: defaults,
            onScreen: { .init() }
        )
        let flags = InMemoryMigrationFlagStore()
        flags.set(true, forKey: DataCleanupService.participantSetSplitMigrationKey)
        flags.set(true, forKey: DataCleanupService.rfc2047HeaderTextRepairKey)
        let record = StoreHygieneRecord(defaults: defaults)
        let cleanup = DataCleanupService(
            coreDataStack: stack,
            conversationManager: ConversationManager(currentUserEmail: { "me@example.com" }),
            conversationMutationSerializer: ConversationRollupMutationSerializer(),
            migrationFlags: flags,
            identityAliasProvider: { _ in ["me@example.com"] },
            maintenanceScheduleDefaults: defaults,
            saveCleanupHold: { context in
                probe.notePass()
                try await context.perform { if context.hasChanges { try context.save() } }
            },
            announceCleanupFinished: {},
            remoteConfig: StaticRemoteConfigProvider(flags: [.databaseMaintenanceEnabled: true]),
            storeHygieneNow: { probe.now },
            storeHygieneRecord: record,
            purgeHistoryInSteps: { _, _ in probe.notePurge(); return .caughtUp(steps: 0) },
            contentEviction: eviction
        )
        let coordinator = StoreMaintenanceCoordinator(syncRunCoordinator: SyncRunCoordinator())
        let daily = DatabaseMaintenanceService(
            taskRegistry: CapturingTaskRegistry(), coreDataStack: stack,
            persistenceReadiness: { .ready }, storeMaintenanceCoordinator: coordinator,
            htmlContentHandler: { handler }, sweepOrphanedAttachmentFiles: { .completed },
            makeDataCleanupService: { _, _ in cleanup }, storeHygieneRecord: record
        )
        func seed(_ id: String) throws -> URL {
            let url = try XCTUnwrap(handler.saveHTML("<p>synthetic</p>", for: id))
            let old = probe.now.addingTimeInterval(-200 * 86_400)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            let context = testStack.newBackgroundContext()
            try context.performAndWait {
                let conversation = ConversationBuilder().build(in: context)
                let message = MessageBuilder().withId(id).withDate(old).inConversation(conversation).build(in: context)
                message.bodyStorageURI = url.absoluteString
                message.chatPreviewText = "synthetic"
                message.storedRichContentVerdict = .notRich
                try context.save()
            }
            return url
        }
        let firstBody = try seed("daily-cycle-one")
        let firstDaily = await daily.performCleanup()
        XCTAssertTrue(firstDaily)
        let firstPasses = probe.passCount
        XCTAssertEqual(firstPasses, 7, "Daily cleanup settles each of the seven remaining passes")
        let firstSync = await cleanup.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
        XCTAssertEqual(firstSync, .hygieneOnly)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstBody.path))
        XCTAssertEqual(probe.passCount, firstPasses, "The sync must not repeat daily passes")
        XCTAssertEqual(probe.purgeCount, 1)
        XCTAssertNotNil(record.lastSuccess(of: .contentEviction, by: .storeMaintenance))

        let secondBody = try seed("daily-cycle-two")
        let ineligible = await cleanup.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
        XCTAssertEqual(ineligible, .notDue)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondBody.path))
        XCTAssertEqual(probe.passCount, firstPasses)

        probe.advance(by: 25 * 3_600)
        // The purge is not due, even though eviction is now due again.
        defaults.set(probe.now.timeIntervalSince1970,
                     forKey: DataCleanupService.storeHygieneCadenceKey(for: .historyPurge))
        let secondDaily = await daily.performCleanup()
        XCTAssertTrue(secondDaily)
        let secondPasses = probe.passCount
        XCTAssertEqual(secondPasses, firstPasses * 2)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cleanup.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
        }.value
        XCTAssertEqual(cancelled, .notAdmitted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondBody.path))
        let secondSync = await cleanup.runStoreMaintenanceIfDue(exclusiveRunner: coordinator)
        XCTAssertEqual(secondSync, .hygieneOnly)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondBody.path))
        XCTAssertEqual(probe.passCount, secondPasses, "The second sync must not repeat daily passes")
        XCTAssertEqual(probe.purgeCount, 1, "A step whose own cadence is not due stays idle")
    }

    // MARK: - Helpers

    private func makeService(
        registry: CapturingTaskRegistry? = nil,
        stack: CoreDataStack,
        readiness: @escaping @Sendable () async -> BackgroundLaunchReadiness,
        sweep: SweepRecorder,
        storeHygieneRecord: StoreHygieneRecord = .shared,
        handedRecords: HandedRecordProbe = HandedRecordProbe()
    ) -> DatabaseMaintenanceService {
        let messagesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseMaintenanceStoreGateTests-\(UUID().uuidString)", isDirectory: true)
        directoriesToRemove.append(messagesDirectory)
        let htmlContentHandler = HTMLContentHandler(messagesDirectory: messagesDirectory)
        return DatabaseMaintenanceService(
            taskRegistry: registry ?? CapturingTaskRegistry(),
            coreDataStack: stack,
            persistenceReadiness: readiness,
            storeMaintenanceCoordinator: StoreMaintenanceCoordinator(
                syncRunCoordinator: SyncRunCoordinator(),
                // Not the shared provider: a flag turned off there would make every
                // refusal here pass without reaching its guard.
                remoteConfig: StaticRemoteConfigProvider(flags: [.databaseMaintenanceEnabled: true])
            ),
            htmlContentHandler: { htmlContentHandler },
            sweepOrphanedAttachmentFiles: { sweep.record() },
            makeDataCleanupService: { coreDataStack, record in
                handedRecords.note(record)
                let flags = InMemoryMigrationFlagStore()
                flags.set(true, forKey: DataCleanupService.participantSetSplitMigrationKey)
                flags.set(true, forKey: DataCleanupService.rfc2047HeaderTextRepairKey)
                return DataCleanupService(
                    coreDataStack: coreDataStack,
                    conversationManager: ConversationManager(currentUserEmail: { "me@example.com" }),
                    conversationMutationSerializer: ConversationRollupMutationSerializer(),
                    migrationFlags: flags,
                    identityAliasProvider: { _ in ["me@example.com"] },
                    maintenanceScheduleDefaults: record.defaults,
                    announceCleanupFinished: {},
                    storeHygieneRecord: record
                )
            },
            storeHygieneRecord: storeHygieneRecord
        )
    }

    /// A load that was started on the unopenable store latches its failure; one that was
    /// never started leaves nothing latched, and the wait times out.
    private func assertNoLoadWasAttempted(
        _ stack: CoreDataStack,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        do {
            try await stack.waitForStoreToLoad(timeout: 0)
            XCTFail("The store must not have loaded", file: file, line: line)
        } catch CoreDataError.storeLoadFailed(let underlying) {
            XCTAssertFalse(
                underlying is PersistentStoreLoadError,
                "The handler started the store's load: \(underlying)",
                file: file,
                line: line
            )
        }
    }
}

/// The records the cleanup handed to the `DataCleanupService` it built.
private final class HandedRecordProbe: @unchecked Sendable {
    /// `@unchecked Sendable`: `lock` guards `handed`.
    private let lock = NSLock()
    private var handed: [UserDefaults] = []

    var defaults: [UserDefaults] {
        lock.withLock { handed }
    }

    func note(_ record: StoreHygieneRecord) {
        lock.withLock { handed.append(record.defaults) }
    }
}

/// Counts the attachment sweeps the cleanup asked for, in place of the real one, and answers
/// each with `outcome`.
private final class SweepRecorder: @unchecked Sendable {
    /// `@unchecked Sendable`: `lock` guards `recorded`; `outcome` is immutable.
    private let lock = NSLock()
    private var recorded = 0
    private let outcome: OrphanedAttachmentSweepOutcome

    init(outcome: OrphanedAttachmentSweepOutcome = .completed) {
        self.outcome = outcome
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record() -> OrphanedAttachmentSweepOutcome {
        lock.lock()
        recorded += 1
        lock.unlock()
        return outcome
    }
}

/// Counts the readiness asks and gives one answer.
private actor ReadinessProbe {
    private let answer: BackgroundLaunchReadiness
    private(set) var askCount = 0

    init(answer: BackgroundLaunchReadiness) {
        self.answer = answer
    }

    func ask() -> BackgroundLaunchReadiness {
        askCount += 1
        return answer
    }
}

/// Keeps the handlers it is given, so a test can run one as the system would.
private final class CapturingTaskRegistry: BackgroundTaskRegistering {
    private var handlers: [String: () async -> BackgroundTaskHandlerOutcome] = [:]

    func register(config: BackgroundTaskConfiguration, handler: @escaping () async -> BackgroundTaskHandlerOutcome) {
        handlers[config.identifier] = handler
    }

    func scheduleIfNotPending(_ identifiers: [String]) async {}

    func retire(_ identifier: String) {}

    func run(_ identifier: String) async throws -> BackgroundTaskHandlerOutcome {
        let handler = try XCTUnwrap(handlers[identifier], "No handler registered for \(identifier)")
        return await handler()
    }
}

private final class DailyHygieneProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    private var passes = 0
    private var purges = 0
    init(now: Date) { date = now }
    var now: Date { lock.withLock { date } }
    var passCount: Int { lock.withLock { passes } }
    var purgeCount: Int { lock.withLock { purges } }
    func advance(by seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
    func notePass() { lock.withLock { passes += 1 } }
    func notePurge() { lock.withLock { purges += 1 } }
}
