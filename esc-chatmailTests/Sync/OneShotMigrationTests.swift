import CoreData
import XCTest
@testable import esc_chatmail

/// The table of one-shot passes (`OneShotMigration`, architecture review 2026-11,
/// invariant-enforcement#6): today's keys named unchanged, one latch helper
/// (`MigrationFlagStore.record(_:for:)`), the completed epoch seeded from today's latches,
/// the upgrade floor, and that a device with today's latches set runs no pass.
///
/// Every store here is an `InMemoryMigrationFlagStore` of the test's own; the shared
/// defaults are never written (the app records the completed epoch at process start, which
/// the unit-test host skips).
final class OneShotMigrationTests: XCTestCase {
    private static let me = "me@example.com"

    /// Today's latch keys, spelled as the builds before the table wrote them, in epoch order.
    /// A version a key embeds is read from the constant those builds read it from.
    private static let todaysLatchKeys = [
        "hasDecodedRFC2047HeaderTextV1",
        "hasRefreshedConversationNamesV6",
        "hasDoneParticipantSetSplitV2",
        "chatPreviewRepair." + CacheVersioning.chatPreviewDerivationVersion,
        "chatPreviewBlankBackfill.v1",
        "richContentVerdictBackfill.e\(CacheVersioning.richContentVerdictEpoch)",
        "hasPeeledQuoteWrappedDisplayNamesV1",
        "hasRepairedAddressShapedPersonNamesV3",
        "bodyDamageScan.d\(BodyDamage.decoderVersion)"
    ]

    /// A store as an upgraded device has it: every one of today's latches set.
    private static func storeWithTodaysLatches() -> InMemoryMigrationFlagStore {
        let store = InMemoryMigrationFlagStore()
        for key in todaysLatchKeys {
            store.set(true, forKey: key)
        }
        return store
    }

    // MARK: - The table

    /// Revert-check: renaming a key the table names, such as
    /// `DataCleanupService.rfc2047HeaderTextRepairKey` to `"hasDecodedRFC2047HeaderTextV2"`:
    /// every upgraded device would run that pass again.
    func testTable_keys_areTodaysLatchKeysUnchanged() {
        XCTAssertEqual(OneShotMigration.all.map(\.key), Self.todaysLatchKeys)

        let chatPreview = "chatPreviewRepair." + CacheVersioning.chatPreviewDerivationVersion
        let verdict = "richContentVerdictBackfill.e\(CacheVersioning.richContentVerdictEpoch)"
        let damage = "bodyDamageScan.d\(BodyDamage.decoderVersion)"
        XCTAssertEqual(OneShotMigration.all.map(\.progressKey), [
            nil, nil, nil,
            chatPreview + ".checkpoint",
            "chatPreviewBlankBackfill.v1.checkpoint",
            verdict + ".dateCursor",
            nil, nil,
            damage + ".cursor"
        ])
        XCTAssertEqual(OneShotMigration.richContentVerdictBackfill.retiredProgressKeys, [verdict + ".cursor"])
        XCTAssertEqual(OneShotMigration.perLaunchRepairMarkerKeys, ["hasRepairedMissingConversationPreviewsV2"])
        XCTAssertEqual(
            ConversationLaunchRepairCoordinator.chatPreviewRepairCheckpointKeys,
            [chatPreview + ".checkpoint", "chatPreviewBlankBackfill.v1.checkpoint"],
            "Conversation maintenance reads the deferred lists under these keys"
        )
    }

    /// Revert-check: raising `OneShotMigration.upgradeFloor` to 2 without retiring the pass
    /// at epoch 1.
    func testTable_epochsIncreaseFromTheFloor_andNoKeyIsUsedTwice() {
        let epochs = OneShotMigration.all.map(\.epoch)
        XCTAssertEqual(epochs, Array(1...9), "The code's own integers, in the order the keys came in")
        XCTAssertEqual(OneShotMigration.upgradeFloor, epochs.min(), "At the table's first state no pass is below the floor")
        XCTAssertTrue(OneShotMigration.retired.isEmpty)
        XCTAssertTrue(OneShotMigration.retired.allSatisfy { $0.epoch < OneShotMigration.upgradeFloor })
        let allEpochs = (OneShotMigration.all + OneShotMigration.retired).map(\.epoch)
        XCTAssertEqual(Set(allEpochs).count, allEpochs.count, "An epoch the table gives twice: \(allEpochs)")

        let keys = (OneShotMigration.all + OneShotMigration.retired).flatMap {
            [$0.key] + [$0.progressKey].compactMap { $0 } + $0.retiredProgressKeys
        } + OneShotMigration.perLaunchRepairMarkerKeys + [OneShotMigration.completedEpochKey]
        XCTAssertEqual(Set(keys).count, keys.count, "A key the table names twice: \(keys)")

        XCTAssertEqual(
            OneShotMigration.all.filter { $0.owner == .syncCleanupHold }.map(\.key),
            [
                DataCleanupService.rfc2047HeaderTextRepairKey,
                DataCleanupService.participantSetSplitMigrationKey,
                DataCleanupService.quoteWrappedDisplayNameRepairKey,
                DataCleanupService.addressShapedPersonNameRepairKey
            ]
        )
    }

    /// Every pass is declared in the table's own file, and every declaration there is in
    /// `all` or `retired`, so none latches outside the table's keys, epochs and the completed
    /// epoch's walk.
    ///
    /// HONEST SCOPE: that no pass is built anywhere else is the compiler's to enforce (the
    /// initializer is `fileprivate`); a test cannot build one to show it, so this pins the
    /// keyword from source.
    ///
    /// Revert-check: dropping `.bodyDamageScan` from `OneShotMigration.all` (a declaration
    /// left out of the table), or the initializer's `fileprivate`.
    func testTableFile_everyDeclaredPass_isInTheTable() throws {
        let source = try repositorySource("esc-chatmail/Services/Dependencies/OneShotMigration.swift")
        let declaration = try NSRegularExpression(pattern: #"static let \w+ = OneShotMigration\("#)
        let declared = declaration.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source))
        XCTAssertEqual(declared, OneShotMigration.all.count + OneShotMigration.retired.count)
        XCTAssertTrue(source.contains("    fileprivate init(\n        key: String,"))
        for path in try repositorySwiftFilePaths(under: "esc-chatmail")
        where path != "esc-chatmail/Services/Dependencies/OneShotMigration.swift" {
            XCTAssertFalse(try repositorySource(path).contains("OneShotMigration("), path)
        }
    }

    // MARK: - The latch

    /// Revert-check: `guard outcome == .completed` in `MigrationFlagStore.record(_:for:)`:
    /// without it a pass that reported `.notCompleted` is latched and never runs again.
    func testRunIfNeeded_passReportsNotCompleted_latchesNothingAndRunsAgain() async {
        let store = InMemoryMigrationFlagStore()
        var runs = 0

        for _ in 0..<2 {
            await store.runIfNeeded(.quoteWrappedDisplayNameRepair) {
                runs += 1
                return .notCompleted
            }
        }
        XCTAssertEqual(runs, 2)
        XCTAssertFalse(store.bool(forKey: "hasPeeledQuoteWrappedDisplayNamesV1"))

        await store.runIfNeeded(.quoteWrappedDisplayNameRepair) {
            runs += 1
            return .completed
        }
        await store.runIfNeeded(.quoteWrappedDisplayNameRepair) {
            runs += 1
            return .completed
        }
        XCTAssertEqual(runs, 3, "A latched pass is not run")
        XCTAssertTrue(store.bool(forKey: "hasPeeledQuoteWrappedDisplayNamesV1"))
    }

    /// Revert-check: the `setString(nil, forKey: progressKey)` in
    /// `MigrationFlagStore.record(_:for:)`: a drained walk would keep a cursor past its end.
    func testRecord_completed_latchesAndClearsTheProgressBesideIt() {
        let store = InMemoryMigrationFlagStore()
        store.setProgress("cursor", of: .bodyDamageScan)
        XCTAssertEqual(store.string(forKey: BodyDamageScan.cursorKey), "cursor")

        store.record(.completed, for: .bodyDamageScan)

        XCTAssertTrue(store.bool(forKey: "bodyDamageScan.d\(BodyDamage.decoderVersion)"))
        XCTAssertNil(store.progress(of: .bodyDamageScan))
    }

    // MARK: - The completed epoch

    /// Revert-check: the loop over the passes in
    /// `OneShotMigration.completedEpoch(advancingFrom:live:retired:in:)`: without it an
    /// upgraded device is counted at 0.
    func testCompletedEpoch_deviceWithTodaysLatches_isSeededToTheLastEpoch() {
        let store = Self.storeWithTodaysLatches()

        XCTAssertEqual(OneShotMigration.recordCompletedEpoch(in: store), 9)
        XCTAssertEqual(store.string(forKey: OneShotMigration.completedEpochKey), "9")
        XCTAssertEqual(OneShotMigration.recordCompletedEpoch(in: store), 9)
        XCTAssertEqual(store.stringWriteCount(forKey: OneShotMigration.completedEpochKey), 1, "Written only when it moved")

        let fresh = InMemoryMigrationFlagStore()
        XCTAssertEqual(OneShotMigration.recordCompletedEpoch(in: fresh), 0)
    }

    /// Revert-check: the `recordCompletedEpoch(in: self)` call in
    /// `MigrationFlagStore.record(_:for:)`: the epoch would stay where the launch left it.
    func testCompletedEpoch_aPassLatchedLate_advancesOverTheUnbrokenRunAfterIt() {
        let store = Self.storeWithTodaysLatches()
        store.set(false, forKey: "hasRefreshedConversationNamesV6")
        XCTAssertEqual(OneShotMigration.recordCompletedEpoch(in: store), 1, "Stops before the first pass not latched")

        store.record(.completed, for: .conversationNameRefresh)

        XCTAssertEqual(store.string(forKey: OneShotMigration.completedEpochKey), "9")
    }

    /// Revert-check: starting from the stored value (`stored ?? 0`) in
    /// `OneShotMigration.recordCompletedEpoch(in:)`: a latch an account transition clears
    /// (the damaged-body scan's) would take the epoch back.
    func testCompletedEpoch_aLatchClearedLater_isNotTakenBack() {
        let store = Self.storeWithTodaysLatches()
        XCTAssertEqual(OneShotMigration.recordCompletedEpoch(in: store), 9)

        store.set(false, forKey: "bodyDamageScan.d\(BodyDamage.decoderVersion)")

        XCTAssertEqual(OneShotMigration.recordCompletedEpoch(in: store), 9)
        XCTAssertFalse(store.isComplete(.bodyDamageScan), "The scan itself runs again")
    }

    /// A fresh install never writes a retired pass's key, and its completed epoch still walks
    /// past it. The table retires nothing yet, so the walk is handed a split of its own: the
    /// first three passes retired.
    ///
    /// Revert-check: `retiredKeys.contains(migration.key) ||` in
    /// `OneShotMigration.completedEpoch(advancingFrom:live:retired:in:)`: the walk would stop at
    /// the first retired key for good.
    func testCompletedEpoch_freshInstallAfterARetirement_walksPastTheRetiredPasses() {
        let retired = OneShotMigration.all.filter { $0.epoch < 4 }
        let live = OneShotMigration.all.filter { $0.epoch >= 4 }
        let store = InMemoryMigrationFlagStore()
        for migration in live {
            store.set(true, forKey: migration.key)
        }

        XCTAssertEqual(OneShotMigration.completedEpoch(advancingFrom: nil, live: live, retired: retired, in: store), 9)
        XCTAssertEqual(
            OneShotMigration.completedEpoch(advancingFrom: nil, live: live, retired: retired, in: InMemoryMigrationFlagStore()),
            3,
            "Stops at the first live pass not latched, past the retired ones"
        )
    }

    /// The launch's warning names a retired pass only for a device that recorded progress
    /// short of it and never latched it, so it is said once: the record that follows walks
    /// past the pass. A fresh install, with nothing recorded, is never warned.
    ///
    /// Revert-check: `guard let stored else { return [] }` in
    /// `OneShotMigration.retiredPassesNeverRun(sinceRecorded:retired:in:)`, read as 0 instead:
    /// every fresh install would be warned.
    func testRetiredPassesNeverRun_onlyForADeviceThatRecordedProgressShortOfThem() {
        let retired = OneShotMigration.all.filter { $0.epoch < 4 }
        let store = InMemoryMigrationFlagStore()
        store.set(true, forKey: OneShotMigration.rfc2047HeaderTextRepair.key)
        store.set(true, forKey: OneShotMigration.participantSetSplit.key)

        XCTAssertEqual(
            OneShotMigration.retiredPassesNeverRun(sinceRecorded: 1, retired: retired, in: store).map(\.key),
            [OneShotMigration.conversationNameRefresh.key]
        )
        XCTAssertEqual(OneShotMigration.retiredPassesNeverRun(sinceRecorded: 3, retired: retired, in: store), [])
        XCTAssertEqual(OneShotMigration.retiredPassesNeverRun(sinceRecorded: nil, retired: retired, in: store), [])
    }

    // MARK: - An upgraded device

    /// A device with today's latches set runs none of the sync cleanup's passes, though each
    /// has a row it would change: an RFC 2047 name, a quote-wrapped name, an address-shaped
    /// name a stored header names, and the split's first read, the aliases.
    ///
    /// Revert-check: the `isComplete` guard in `MigrationFlagStore.runIfNeeded(_:pass:)`, or
    /// renaming any key the table names (the store holds today's spellings).
    func testUpgradedDevice_todaysLatchesSet_runsNoPassOfTheSyncCleanup() async throws {
        let fixture = try await SyncCleanupFixture(stack: TestCoreDataStack())
        let flags = Self.storeWithTodaysLatches()

        let aliasReads = try await fixture.runIncrementalCleanup(flags: flags)

        let names = try await fixture.storedNames()
        XCTAssertEqual(names, fixture.seededNames, "A latched pass changed a row")
        XCTAssertEqual(aliasReads, 0, "The split read the aliases")
    }

    /// The same rows on a device with no latch: every pass runs, which is what makes the test
    /// above say something.
    ///
    /// Revert-check: the `record(await pass(), for:)` in `MigrationFlagStore.runIfNeeded(_:pass:)`:
    /// without it no pass of the sync cleanup latches.
    func testFreshDevice_noLatch_runsEveryPassOfTheSyncCleanup() async throws {
        let fixture = try await SyncCleanupFixture(stack: TestCoreDataStack())
        let flags = InMemoryMigrationFlagStore()

        let aliasReads = try await fixture.runIncrementalCleanup(flags: flags)

        let names = try await fixture.storedNames()
        XCTAssertNotEqual(names[fixture.garbled], fixture.seededNames[fixture.garbled])
        XCTAssertEqual(names[fixture.quoted], "Jacob Laycock")
        XCTAssertEqual(names[fixture.shaped], "Carol Shaped")
        XCTAssertGreaterThan(aliasReads, 0, "The split never read the aliases")
        for migration in OneShotMigration.all where migration.owner == .syncCleanupHold {
            XCTAssertTrue(flags.isComplete(migration), migration.key)
        }
        XCTAssertEqual(flags.string(forKey: OneShotMigration.completedEpochKey), "1", "Epoch 2 is a launch pass")
    }

    /// A device with today's latches set starts none of the mailbox-wide launch passes,
    /// though it has a conversation and knows the user's address (what the name refresh asks
    /// for besides its latch). Then one latch is cleared, to show the probe sees a start.
    ///
    /// Revert-check: the `isComplete(.richContentVerdictBackfill)` guard in
    /// `ConversationLaunchRepairCoordinator.backfillRichContentVerdicts`.
    @MainActor
    func testUpgradedDevice_todaysLatchesSet_startsNoMailboxWideLaunchPass() async throws {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        _ = ConversationBuilder().build(in: viewContext)
        try viewContext.save()
        let flags = Self.storeWithTodaysLatches()
        let coordinator = ConversationLaunchRepairCoordinator(
            storage: StorageDependencies(
                viewContext: viewContext,
                makeBackgroundContext: { stack.newBackgroundContext() },
                saveIfNeeded: LockedSaveSeam(stack: stack).makeSave(),
                migrationFlags: flags,
                personCache: Dependencies.shared.personCache,
                profilePhotoResolver: Dependencies.shared.profilePhotoResolver
            ),
            conversationManager: ConversationManager(currentUserEmail: { Self.me }),
            syncWaiter: MockForegroundSyncEngine(),
            notificationCenter: NotificationCenter(),
            accountWorkCoordinator: SyncRunCoordinator(),
            // Inherit the test's priority: see repairTaskPriority's doc.
            repairTaskPriority: nil,
            deviceIsConstrained: { _ in false },
            bodyDamageRepairQueue: BodyDamageRepairQueue(storage: InMemoryBodyDamageRepairQueueStorage()),
            passes: .mailboxWide
        )

        XCTAssertFalse(coordinator.hasUnfinishedMailboxWidePasses())
        coordinator.runLaunchRepairsIfNeeded()
        XCTAssertTrue(coordinator.runningMailboxWidePassTasks().isEmpty, "A latched launch pass started")

        flags.set(false, forKey: "richContentVerdictBackfill.e\(CacheVersioning.richContentVerdictEpoch)")
        coordinator.runLaunchRepairsIfNeeded()
        XCTAssertEqual(coordinator.runningMailboxWidePassTasks().count, 1, "The probe sees a pass start")
        coordinator.cancel()
        await coordinator.waitForMailboxWidePassesToEnd()
    }

    // MARK: - Source pins

    /// Every read and write of the migration flag store in the app goes through the table's
    /// helpers, which take a pass's declaration and never a key; the one raw call left is the
    /// missing-preview repair's per-launch marker, whose key the table names, and the one
    /// place the store is handed on is `LaunchPassRowQuarantine`, whose keys are table keys
    /// with a suffix.
    ///
    /// HONEST SCOPE: a source scan. It sees calls on `migrationFlags` and on a local alias
    /// bound to it (`let x = storage.migrationFlags`), and the store handed on as an argument.
    /// It cannot see the store under another name in a type it was handed to (the
    /// quarantine's `store`), a one-shot latch written straight to `UserDefaults` outside the
    /// migration flag store (those the table leaves out are listed in `OneShotMigration`'s
    /// notes), a key built at run time, or a call the regular expressions do not parse.
    ///
    /// Revert-check: going back to `migrationFlags.set(true, forKey: Self.rfc2047HeaderTextRepairKey)`
    /// in `DataCleanupService.decodeRFC2047HeaderText(in:)`, directly or through a local alias
    /// (`let flags = migrationFlags`).
    func testAppSource_everyMigrationFlagsKey_isDeclaredInTheTable() throws {
        let methods = "bool|set|string|setString|removeObject|object|integer|double|float|stringArray|array|dictionary|data|url"
        let alias = try NSRegularExpression(pattern: #"\b(?:let|var)\s+(\w+)\s*(?::\s*[\w.?]+\s*)?=\s*(?:[\w.]+\.)?migrationFlags\b(?!\s*[.(])"#)
        var calls: [String] = []
        var handoffs: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            let source = try repositorySource(path) as NSString
            let whole = NSRange(location: 0, length: source.length)
            var receivers: Set<String> = ["migrationFlags"]
            for match in alias.matches(in: source as String, range: whole) {
                receivers.insert(source.substring(with: match.range(at: 1)))
            }
            let names = receivers.sorted().joined(separator: "|")
            let rawCall = try NSRegularExpression(pattern: #"\b(?:"# + names + #")\s*\.\s*(?:"# + methods + #")\s*\("#)
            for match in rawCall.matches(in: source as String, range: whole) {
                let rest = source.substring(from: match.range.location)
                let key = rest.range(of: "forKey:").map { found in
                    String(rest[found.upperBound...].prefix { $0 != ")" && $0 != "," })
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } ?? "?"
                calls.append("\(path): \(key)")
            }
            let handoff = try NSRegularExpression(pattern: #"\w+:\s*(?:[\w.]+\.)?(?:"# + names + #")\s*[,)\n]"#)
            for match in handoff.matches(in: source as String, range: whole) {
                let text = source.substring(with: match.range).trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ",)")))
                handoffs.append("\(path): \(text)")
            }
        }

        XCTAssertEqual(
            calls,
            ["esc-chatmail/Services/ConversationList/ConversationLaunchRepairCoordinator.swift: hasRepairedKey"],
            "Declare the key in OneShotMigration and use the MigrationFlagStore helpers that take it"
        )
        XCTAssertEqual(
            handoffs,
            ["esc-chatmail/Services/ConversationList/ConversationLaunchRepairCoordinator.swift: store: storage.migrationFlags"],
            "The store handed to a type that keys it on its own"
        )
        let coordinator = try repositorySource("esc-chatmail/Services/ConversationList/ConversationLaunchRepairCoordinator.swift")
        XCTAssertTrue(coordinator.contains("let hasRepairedKey = Self.conversationPreviewRepairMigrationKey"))
        XCTAssertTrue(
            OneShotMigration.perLaunchRepairMarkerKeys.contains(ConversationLaunchRepairCoordinator.conversationPreviewRepairMigrationKey)
        )
    }

    /// HONEST SCOPE: a source pin. The unit-test host skips `startProductionProcessServices`,
    /// so no test runs the launch's record.
    ///
    /// Revert-check: the `recordCompletedEpochAtLaunch` call in `startProductionProcessServices`.
    func testProcessStart_recordsTheCompletedEpoch() throws {
        let source = try repositorySource("esc-chatmail/App/AppStartupBootstrap.swift")
        let start = try XCTUnwrap(source.range(of: "private func startProductionProcessServices() {"))
        let end = try XCTUnwrap(source.range(of: "\n}\n", range: start.upperBound..<source.endIndex))
        XCTAssertTrue(
            source[start.upperBound..<end.lowerBound].contains("OneShotMigration.recordCompletedEpochAtLaunch(in: UserDefaults.standard)")
        )
    }
}

/// Rows each pass of the sync cleanup's hold would change, in a store of the test's own.
private struct SyncCleanupFixture {
    let stack: TestCoreDataStack
    let coreDataStack: CoreDataStack
    /// UUID-suffixed: `PersonCache` and the display-info notification are process-global.
    let garbled: String
    let quoted: String
    let shaped: String
    let seededNames: [String: String?]

    init(stack: TestCoreDataStack) async throws {
        self.stack = stack
        coreDataStack = CoreDataStack(persistentContainerForTesting: stack.persistentContainer)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let garbled = "garbled.\(suffix)@example.com"
        let quoted = "quoted.\(suffix)@example.com"
        let shaped = "shaped.\(suffix)@example.com"
        self.garbled = garbled
        self.quoted = quoted
        self.shaped = shaped
        seededNames = [
            garbled: "=?utf-8?B?SsO8cmdlbg==?=",
            quoted: "'Jacob Laycock'",
            shaped: shaped
        ]
        let context = stack.viewContext
        await context.perform { [seededNames] in
            for (email, name) in seededNames {
                _ = PersonBuilder().withEmail(email).withDisplayName(name).build(in: context)
            }
        }
        // The address-shaped row's own From header names it.
        await context.perform {
            let request = Person.fetchRequest()
            request.predicate = NSPredicate(format: "email == %@", shaped)
            guard let person = try? context.fetch(request).first else { return }
            let message = MessageBuilder()
                .withId("from-\(shaped)")
                .withDate(Date(timeIntervalSince1970: 1_000))
                .withSender(email: shaped, name: "Carol Shaped")
                .build(in: context)
            let participant = context.insertTestObject(MessageParticipant.self)
            participant.id = UUID()
            participant.participantKind = .from
            participant.person = person
            participant.message = message
        }
        try stack.saveViewContext()
    }

    /// Runs the cleanup every incremental sync runs, and answers how many times it read the
    /// aliases.
    func runIncrementalCleanup(flags: InMemoryMigrationFlagStore) async throws -> Int {
        let aliasReads = AliasReadCounter()
        let service = DataCleanupService(
            coreDataStack: coreDataStack,
            conversationManager: ConversationManager(currentUserEmail: { "me@example.com" }),
            conversationMutationSerializer: ConversationRollupMutationSerializer(),
            migrationFlags: flags,
            identityAliasProvider: { _ in
                aliasReads.increment()
                return ["me@example.com"]
            }
        )
        await service.runIncrementalCleanup(in: stack.newBackgroundContext())
        return aliasReads.count
    }

    /// The stored names of the fixture's people, by address.
    func storedNames() async throws -> [String: String?] {
        let context = stack.newBackgroundContext()
        let emails = [garbled, quoted, shaped]
        return try await context.perform {
            let request = Person.fetchRequest()
            request.predicate = NSPredicate(format: "email IN %@", emails)
            var names: [String: String?] = [:]
            for person in try context.fetch(request) {
                names[person.email] = person.displayName
            }
            return names
        }
    }
}

/// `@unchecked Sendable`: its one counter is guarded by `lock`.
private final class AliasReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.withLock { value += 1 }
    }

    var count: Int {
        lock.withLock { value }
    }
}
