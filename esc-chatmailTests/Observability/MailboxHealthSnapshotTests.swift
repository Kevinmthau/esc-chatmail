import CoreData
import XCTest
@testable import esc_chatmail

/// `MailboxHealthSnapshotReader` and the snapshot's JSON (architecture review 2026-11,
/// observability-errors#3): counts by state, a failed read never 0, nothing read while signed
/// out or during a transition, and no string in what is shared but the fixed names.
///
/// The store is the test's own in-memory one, so its file sizes read `unreadable`; a defaults
/// suite of its own holds the last-sync time.
@MainActor
final class MailboxHealthSnapshotTests: XCTestCase {
    private var testStack: TestCoreDataStack!
    private var defaults: UserDefaults!
    private var defaultsSuiteName: String!
    private let now = Date(timeIntervalSince1970: 1_794_972_600)

    override func setUp() async throws {
        try await super.setUp()
        testStack = TestCoreDataStack()
        defaultsSuiteName = "MailboxHealthSnapshotTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        defaults = nil
        testStack = nil
        try await super.tearDown()
    }

    func testRead_countsRowsByState() async throws {
        let context = testStack.viewContext
        try await context.perform { [now] in
            let conversation = ConversationBuilder().build(in: context)
            let message = MessageBuilder().inConversation(conversation).build(in: context)
            MessageBuilder().inConversation(conversation).build(in: context).bodyEvicted = true
            AttachmentBuilder().queued().forMessage(message).build(in: context)
            AttachmentBuilder().downloaded().forMessage(message).build(in: context).originalEvicted = true
            AttachmentBuilder().downloaded().forMessage(message).build(in: context)
            AttachmentBuilder().failed().forMessage(message).build(in: context)
            AttachmentBuilder().forMessage(message).build(in: context).stateRaw = "a state no case names"
            Self.insertLedgerRow(state: "deferred", retryCount: 0, in: context, now: now)
            Self.insertLedgerRow(state: nil, retryCount: 0, in: context, now: now)
            Self.insertLedgerRow(state: "abandoned", retryCount: Int16(SyncConfig.maxAbandonedMessageRetries), in: context, now: now)
            Self.insertLedgerRow(
                state: "abandoned",
                retryCount: 1,
                nextRetryAt: now,
                abandonedAt: now.addingTimeInterval(-SyncConfig.abandonedMessageStalledAge - 60),
                in: context,
                now: now
            )
            Self.insertRecord(messageID: nil, in: context, now: now)
            Self.insertRecord(messageID: OutboundSendRemoteState.ambiguousMessageID, in: context, now: now)
            Self.insertRecord(messageID: OutboundSendRemoteState.notSentMessageID, in: context, now: now)
            Self.insertRecord(messageID: OutboundSendRemoteState.notSentMessageID, in: context, now: now)
            AccountBuilder().withHistoryId("12345").build(in: context)
            try context.save()
        }
        defaults.set(now.timeIntervalSince1970 - 90, forKey: SyncConfig.lastSuccessfulSyncTimeKey)

        let snapshot = await makeReader().read()

        XCTAssertEqual(snapshot.availability, .available)
        XCTAssertEqual(snapshot.messages, .value(2))
        XCTAssertEqual(snapshot.conversations, .value(1))
        // Revert-check: the `evictedBodies` or `evictedOriginals` read in
        // `MailboxHealthSnapshotReader.read`.
        XCTAssertEqual(snapshot.evictedBodies, .value(1))
        XCTAssertEqual(snapshot.evictedOriginals, .value(1))
        XCTAssertEqual(snapshot.attachmentsByState["queued"], .value(1))
        XCTAssertEqual(snapshot.attachmentsByState["downloaded"], .value(2))
        XCTAssertEqual(snapshot.attachmentsByState["failed"], .value(1))
        XCTAssertEqual(snapshot.attachmentsByState["uploading"], .value(0))
        // Revert-check: dropping the `other` count from `attachmentCounts` fails this, and the
        // counts no longer sum to the five rows.
        XCTAssertEqual(snapshot.attachmentsByState["other"], .value(1))
        XCTAssertEqual(Self.sum(snapshot.attachmentsByState), 5)
        // Revert-check: counting `abandoned` as `state == nil OR state == abandoned` again makes
        // it 3, the exhausted and the stalled row counted twice.
        XCTAssertEqual(snapshot.syncLedger, [
            "deferred": .value(1), "abandoned": .value(1), "exhausted": .value(1), "stalled": .value(1)
        ])
        XCTAssertEqual(Self.sum(snapshot.syncLedger), 4, "The four parts are the ledger")
        XCTAssertEqual(snapshot.outboundSends, [
            "sending": .value(1), "deliveryUnknown": .value(1), "notSent": .value(2)
        ])
        XCTAssertEqual(snapshot.accountCursorStored, .value(1))
        XCTAssertEqual(snapshot.syncFailureStrikes, .value(0), "No counter row stored")
        XCTAssertEqual(snapshot.secondsSinceLastSuccessfulSync, 90)
        XCTAssertEqual(snapshot.volumeFreeBytes, .value(11 * 100 * 1024 * 1024), "Rounded down to 100 MB")
        XCTAssertEqual(snapshot.buildModelOrdinal, .value(8))
        XCTAssertEqual(snapshot.storeFileBytes, .unreadable, "An in-memory store has no file")
    }

    /// SQLite answers a comparison with NULL with no answer, so a row from before model 3, whose
    /// state is nil, is counted only through the `state == nil` disjuncts.
    ///
    /// Revert-check: dropping `state == nil OR` from the `abandoned` count's `notDeferred` term
    /// counts the nil-state row nowhere on SQLite (the in-memory store reads nil as unequal).
    func testRead_onSQLite_countsANilStateLedgerRowAsAbandoned() async throws {
        testStack = TestCoreDataStack(storeKind: .sqlite)
        let context = testStack.newBackgroundContext()
        try await context.perform { [now] in
            Self.insertLedgerRow(state: nil, retryCount: 0, in: context, now: now)
            Self.insertLedgerRow(state: "deferred", retryCount: 0, in: context, now: now)
            try context.save()
        }

        let snapshot = await makeReader().read()

        XCTAssertEqual(snapshot.syncLedger, [
            "deferred": .value(1), "abandoned": .value(1), "exhausted": .value(0), "stalled": .value(0)
        ])
    }

    /// One lease left held keeps every later sign-out waiting in `beginQuiescence()` for good.
    ///
    /// Revert-check: dropping `endRun(lease)` from `MailboxHealthSnapshotReader.read` fails this:
    /// the quiescence never returns.
    func testRead_releasesItsLease_soATransitionCanDrain() async {
        let coordinator = SyncRunCoordinator()
        _ = await makeReader(syncRunCoordinator: coordinator).read()
        _ = await makeReader(accountEmail: nil, syncRunCoordinator: coordinator).read()

        let drained = Drained()
        let quiescence = Task {
            await coordinator.beginQuiescence()
            await drained.mark()
        }
        let deadline = Date().addingTimeInterval(5)
        while !(await drained.isDrained) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let isDrained = await drained.isDrained
        XCTAssertTrue(isDrained, "The snapshot's lease is still held")
        if isDrained {
            await coordinator.endQuiescence()
        } else {
            quiescence.cancel()
        }
    }

    /// A stored last-sync time `Int` cannot hold the distance to is no age, never a trap.
    ///
    /// Revert-check: answering 0 for a value `Int` cannot hold, in place of nil
    /// (`MailboxHealthSnapshotReader.secondsSince`), fails this. (The plain `Int(_:)` it replaces
    /// traps there instead, which is not run here: it would crash the test host.)
    func testSecondsSince_aValueThatIsNoTime_isNil() {
        XCTAssertNil(MailboxHealthSnapshotReader.secondsSince(0, now: now))
        XCTAssertNil(MailboxHealthSnapshotReader.secondsSince(.nan, now: now))
        XCTAssertNil(MailboxHealthSnapshotReader.secondsSince(.infinity, now: now))
        XCTAssertNil(MailboxHealthSnapshotReader.secondsSince(1e300, now: now), "Too far for Int")
        XCTAssertEqual(MailboxHealthSnapshotReader.secondsSince(now.timeIntervalSince1970 - 90.5, now: now), 90)
        XCTAssertEqual(MailboxHealthSnapshotReader.secondsSince(now.timeIntervalSince1970 + 60, now: now), -60)
    }

    /// The strike count is this account's, read with nothing staged; another account's row is
    /// not counted.
    ///
    /// Revert-check: returning 0 from `SyncFailureCounterCheckpointStore
    /// .storedConsecutiveFailureCount` in place of the payload's count fails this.
    func testRead_strikeCount_isTheSignedInAccountsStoredCount() async throws {
        let context = testStack.newBackgroundContext()
        try await SyncFailureCounterCheckpointStore().stage(
            consecutiveFailureCount: 2,
            accountEmail: "me@example.com",
            in: context
        )
        try await context.perform { try context.save() }

        let mine = await makeReader().read()
        let someoneElse = await makeReader(accountEmail: "other@example.com").read()

        XCTAssertEqual(mine.syncFailureStrikes, .value(2))
        XCTAssertEqual(someoneElse.syncFailureStrikes, .value(0))
    }

    /// Revert-check: dropping the `accountEmail()` guard from `MailboxHealthSnapshotReader.read`
    /// reads the store while signed out.
    func testRead_signedOut_readsNothing() async {
        let snapshot = await makeReader(accountEmail: nil).read()

        XCTAssertEqual(snapshot.availability, .signedOut)
        XCTAssertEqual(snapshot.messages, .unreadable)
        XCTAssertEqual(snapshot.jsonObject as? [String: String], ["availability": "signedOut"])
    }

    /// Revert-check: reading the store without the lease (`acquireAccountWorkLease`'s guard in
    /// `read`) answers `available` during the transition.
    func testRead_duringAnAccountTransition_isRefusedAndReadsNothing() async {
        let coordinator = SyncRunCoordinator()
        await coordinator.beginQuiescence()

        let snapshot = await makeReader(syncRunCoordinator: coordinator).read()
        await coordinator.endQuiescence()

        XCTAssertEqual(snapshot.availability, .leaseRefused)
        XCTAssertEqual(snapshot.messages, .unreadable)
    }

    /// A coordinator with no store answers a count with 0 and no error.
    ///
    /// Revert-check: dropping the `requireAttachedStore` guard from `readStore` makes every count
    /// 0 here.
    func testRead_storeNotAttached_isUnreadableNeverZero() async throws {
        let coordinator = testStack.persistentContainer.persistentStoreCoordinator
        for store in coordinator.persistentStores {
            try coordinator.remove(store)
        }

        let snapshot = await makeReader().read()

        XCTAssertEqual(snapshot.availability, .available)
        XCTAssertEqual(snapshot.messages, .unreadable)
        XCTAssertEqual(snapshot.syncLedger["deferred"], nil, "Not read at all")
        XCTAssertEqual(snapshot.storeModelOrdinal, .unreadable)
    }

    /// What is shared holds no string but the fixed names: no identifier, address, subject or
    /// path can be a value.
    ///
    /// Revert-check: writing the store's URL as `storeFileBytes` in `jsonObject` fails this.
    func testJSON_holdsNoStringButTheFixedNames() async throws {
        let context = testStack.viewContext
        try await context.perform {
            let conversation = ConversationBuilder().build(in: context)
            MessageBuilder().inConversation(conversation).build(in: context)
            try context.save()
        }
        let snapshot = await makeReader().read()
        let allowed: Set<String> = [MailboxHealthSnapshot.unreadableName, "available", "signedOut", "leaseRefused"]

        var strings: [String] = []
        func collect(_ value: Any) {
            if let string = value as? String {
                strings.append(string)
            } else if let object = value as? [String: Any] {
                object.values.forEach(collect)
            } else if let array = value as? [Any] {
                array.forEach(collect)
            }
        }
        collect(snapshot.jsonObject)

        XCTAssertFalse(strings.isEmpty, "Precondition: the in-memory store's file sizes are unreadable")
        XCTAssertTrue(Set(strings).isSubset(of: allowed), "\(Set(strings).subtracting(allowed))")
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: snapshot.jsonObject))
    }

    /// The report carries the snapshot under `health`.
    ///
    /// Revert-check: writing nil in place of `health` in `DiagnosticsReport.makeData` fails this.
    func testReport_writesTheSnapshotUnderHealth() throws {
        let data = DiagnosticsReport.makeData(
            records: [],
            appVersion: "1.0",
            appBuild: "1",
            osVersion: "test",
            generatedAt: now,
            backgroundRuns: [],
            health: MailboxHealthSnapshot(availability: .signedOut).jsonObject
        )

        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(report["health"] as? [String: String], ["availability": "signedOut"])
    }

    /// The Mac's Settings window shares the same report with iOS's words.
    ///
    /// HONEST SCOPE: from source; no share sheet is shown in the test host.
    func testMacSettings_sharesTheDiagnosticsReport() throws {
        let settings = try repositorySource("esc-chatmail/Platform/MacSettingsView.swift")
        XCTAssertTrue(settings.contains("item: DiagnosticsReportFile()"))
        XCTAssertTrue(settings.contains(#"SwiftUI.Label("Share Diagnostics…", systemImage: "stethoscope")"#))
        let file = try repositorySource("esc-chatmail/Services/Observability/DiagnosticsReportFile.swift")
        XCTAssertTrue(file.contains("health: health.jsonObject"))
    }

    // MARK: - Helpers

    private static func sum(_ readings: [String: MailboxHealthSnapshot.Reading]) -> Int? {
        var total = 0
        for reading in readings.values {
            guard case .value(let value) = reading else { return nil }
            total += value
        }
        return total
    }

    private func makeReader(
        accountEmail: String? = "me@example.com",
        syncRunCoordinator: SyncRunCoordinator = SyncRunCoordinator()
    ) -> MailboxHealthSnapshotReader {
        var reader = MailboxHealthSnapshotReader()
        reader.syncRunCoordinator = syncRunCoordinator
        reader.coreDataStack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        reader.accountEmail = { accountEmail }
        reader.defaults = defaults
        let now = self.now
        reader.now = { now }
        reader.availableBytes = { 1_234_567_890 }
        reader.buildModelOrdinal = 8
        return reader
    }

    private nonisolated static func insertLedgerRow(
        state: String?,
        retryCount: Int16,
        nextRetryAt: Date? = nil,
        abandonedAt: Date? = nil,
        in context: NSManagedObjectContext,
        now: Date
    ) {
        let row = AbandonedSyncMessage(context: context)
        row.id = UUID()
        row.gmailMessageId = UUID().uuidString
        row.abandonedAt = abandonedAt ?? now
        row.retryCount = retryCount
        row.state = state
        row.nextRetryAt = nextRetryAt
    }

    private nonisolated static func insertRecord(messageID: String?, in context: NSManagedObjectContext, now: Date) {
        let record = OutboundSendMutationRecord(context: context)
        record.id = UUID().uuidString
        record.createdAt = now
        record.hidden = false
        record.newlyInsertedConversation = false
        record.remoteCommittedMessageId = messageID
    }
}

/// Whether a quiescence the test started has returned.
private actor Drained {
    private(set) var isDrained = false

    func mark() {
        isDrained = true
    }
}
