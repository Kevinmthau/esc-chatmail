import XCTest
import CoreData
@testable import esc_chatmail

/// The plans SQLite gives the app's hot fetches on a mailbox of S2 size
/// (`ScaleStoreShape.s2`: 120k messages in 12k conversations). Part of the
/// scale harness (`docs/scalability-review.md`, step 4 of "Suggested order");
/// it runs only under `./Scripts/codex-test.sh --performance`.
///
/// Each test calls the production code that builds the fetch, records what
/// SQLite planned for it (`SQLiteQueryPlanRecorder`), and asserts on the
/// plan's shape: which table is walked from one end, which index is used. No
/// test asserts a time. A plan is decided by the schema and, where the store
/// has them, by SQLite's statistics, so each fetch is asked about in both
/// states (`ScaleStoreTemplate.Statistics`): a store has no statistics until
/// its daily background ANALYZE has run, which on a new install, after a
/// store reset, or on a device that starves background tasks is "not yet".
///
/// KNOWN GAPS. Where today's plan is the one the review calls a defect, the
/// assertion that says so is wrapped in `XCTExpectFailure`, naming the review
/// item and the plan measured. `XCTExpectFailure` is strict: once the fix
/// lands the assertion passes, the test fails with "no failure was recorded",
/// and the wrapper comes off in that fix's own change, which gives the
/// assertion its `Revert-check:`. No assertion in this suite is wrapped
/// today: the transcript's and the unread snapshot's came off with the
/// objectID predicates (review step 5). `ScaleHubFaultTests` still has some.
///
/// What keeps a broken recorder from passing for a good plan: every test
/// unwraps the plan it is about, and checks what the fetch returned, before
/// it asserts on the plan.
final class ScaleQueryPlanTests: XCTestCase {
    private typealias Plan = SQLiteQueryPlanRecorder.Plan

    private static let bothStatistics: [ScaleStoreTemplate.Statistics] = [.none, .analyzed]

    func testMaintenancePassesDoNotScanMessageTable() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let service = DataCleanupService(
                coreDataStack: CoreDataStack(persistentContainerForTesting: stack.persistentContainer),
                conversationMutationSerializer: ConversationRollupMutationSerializer(),
                identityAliasProvider: { _ in ["me@example.com"] },
                announceCleanupFinished: {},
                contentEviction: nil
            )
            var outcome: DataCleanupService.MaintenanceRunOutcome?
            let plans = try await SQLiteQueryPlanRecorder.record {
                outcome = await service.runMaintenanceCleanup(in: stack.newBackgroundContext())
            }
            XCTAssertEqual(outcome, .completed, "\(statistics)")
            XCTAssertNotNil(plans.first { $0.reads("ZCONVERSATION") }, "\(statistics): no cleanup plan recorded")
            for plan in plans where plan.reads("ZMESSAGE") {
                XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            }
        }
    }

    // MARK: - Chat transcript

    /// Revert-check: removing SELF IN from the production warm reads messages outside
    /// the requested page (and replaces the primary-key search with a table scan).
    func testTranscriptRowWarmSearchesOnlyThePagePrimaryKeys() async throws {
        for statistics in Self.bothStatistics {
            let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: manifest.largestConversationID.uuidString,
                range: 20..<70, in: stack.newBackgroundContext()
            )
            XCTAssertEqual(page.messageIDs.count, 50)
            let context = stack.newBackgroundContext()
            await context.perform { context.retainsRegisteredObjects = true }
            let plans = try await SQLiteQueryPlanRecorder.record {
                await VirtualScrollState.warmRowMemos(page.messageIDs, in: context)
            }
            let loaded = await context.perform {
                Set(context.registeredObjects.compactMap { ($0 as? Message)?.objectID })
            }
            XCTAssertEqual(loaded, Set(page.messageIDs))
            let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
            XCTAssertEqual(messagePlans.count, 1, "\(statistics): \(messagePlans)")
            let plan = try XCTUnwrap(messagePlans.first)
            XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            XCTAssertTrue(plan.sql.contains(".Z_PK IN "), "\(statistics): \(plan)")
            XCTAssertTrue(plan.steps.contains { $0.hasPrefix("SEARCH t0 USING INTEGER PRIMARY KEY") }, "\(statistics): \(plan)")
        }
    }

    /// The newest page of the largest chat and the count that goes with it,
    /// as `VirtualScrollState.loadMessagePage` fetches them.
    private func transcriptPlans(
        statistics: ScaleStoreTemplate.Statistics
    ) async throws -> (page: Plan, count: Plan) {
        let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
        let context = stack.newBackgroundContext()
        let total = manifest.largestConversationMessageCount

        var loaded: VirtualScrollMessagePage?
        let plans = try await SQLiteQueryPlanRecorder.record {
            loaded = await VirtualScrollState.loadMessagePage(
                conversationId: manifest.largestConversationID.uuidString,
                range: (total - 60)..<total,
                in: context
            )
        }

        let page = try XCTUnwrap(loaded)
        XCTAssertNil(page.fetchErrorDescription)
        XCTAssertEqual(page.messageIDs.count, 60)
        XCTAssertEqual(page.totalCount, total)

        let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
        XCTAssertEqual(messagePlans.count, 2, "Expected the page and its count:\n\(messagePlans)")
        let countPlan = try XCTUnwrap(messagePlans.first { $0.sql.hasPrefix("SELECT COUNT(") })
        let pagePlan = try XCTUnwrap(messagePlans.first { !$0.sql.hasPrefix("SELECT COUNT(") })
        return (pagePlan, countPlan)
    }

    /// Review item `chat-transcript-uuid-join-offset-paging`. The transcript
    /// used to filter on `conversation.id`, a join to an unindexed UUID, and
    /// with no statistics SQLite answered the page by walking every message
    /// in date order (`SCAN t0 USING INDEX Z_Message_byInternalDateIndex`)
    /// and the count by reading the whole table (`SCAN t0`). The page loader
    /// now looks the conversation up once and asks for its messages by
    /// objectID, which SQLite answers from the conversation's own index.
    ///
    /// Revert-check: returning `MessagePredicates.visibleInChat(conversationId:)`
    /// for a saved conversation from `VirtualScrollState.transcriptPredicate`,
    /// in place of `visibleInChat(conversationObjectID:)`, brings both scans
    /// back.
    func testTranscriptPageAndCount_withoutStatistics_walkNoMessagesOutsideTheChat() async throws {
        let plans = try await transcriptPlans(statistics: .none)

        XCTAssertEqual(plans.page.scans(of: "ZMESSAGE"), [], "\(plans.page)")
        XCTAssertEqual(plans.count.scans(of: "ZMESSAGE"), [], "\(plans.count)")
        XCTAssertTrue(Self.isDrivenByTheConversation(plans.page), "\(plans.page)")
        XCTAssertTrue(Self.isDrivenByTheConversation(plans.count), "\(plans.count)")
    }

    /// With statistics the plan is the same: the conversation's messages,
    /// found through an index on the conversation, and no other message.
    ///
    /// Revert-check: none of its own. With statistics the UUID join this
    /// replaced also read only the chat's messages
    /// (`SEARCH t0 USING INDEX ZMESSAGE_ZCONVERSATION_INDEX`, after a walk of
    /// ZCONVERSATION), so this is the test that must stay green when the
    /// model's indexes change.
    func testTranscriptPageAndCount_withStatistics_walkNoMessagesOutsideTheChat() async throws {
        let plans = try await transcriptPlans(statistics: .analyzed)

        XCTAssertEqual(plans.page.scans(of: "ZMESSAGE"), [], "\(plans.page)")
        XCTAssertEqual(plans.count.scans(of: "ZMESSAGE"), [], "\(plans.count)")
        XCTAssertTrue(Self.isDrivenByTheConversation(plans.page), "\(plans.page)")
        XCTAssertTrue(Self.isDrivenByTheConversation(plans.count), "\(plans.count)")
    }

    /// The row just past a historical window, which the transcript's grouping
    /// reads on every publish of that window (`VirtualScrollState.rowForGrouping`,
    /// from `ChatMessagesView`'s body), is fetched by the ID the window's load
    /// read beside its rows: one search of the primary key on the main
    /// thread, where it was an OFFSET fetch that walked the chat's messages
    /// to the window's depth, 10,000 of them here (architecture review
    /// 2026-11, chat-transcript-ui#2).
    ///
    /// Revert-check: dropping the `neighborID` lookup in
    /// `VirtualScrollState.rowForGrouping` sends the read to the OFFSET
    /// fetch: `SELECT 0, t0.Z_PK … LIMIT 1 OFFSET 10040`, a
    /// `SEARCH t0 USING INDEX Z_Message_byConversationAndDateIndex` that
    /// steps through the chat's rows to that offset, then a load of the row it
    /// found by its key (measured on the iOS 27.0 simulator, both statistics
    /// states).
    @MainActor
    func testTranscriptGroupingRowPastAHistoricalWindow_isOneSearchOfThePrimaryKey() async throws {
        for statistics in Self.bothStatistics {
            let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let conversationID = manifest.largestConversationID.uuidString
            let start = manifest.largestConversationMessageCount / 2
            let end = start + 40
            let expected = await VirtualScrollState.loadMessagePage(
                conversationId: conversationID,
                range: end..<(end + 1),
                in: stack.newBackgroundContext()
            )
            let expectedID = try XCTUnwrap(expected.messageIDs.first, "\(statistics)")

            let state = VirtualScrollState(
                conversationId: conversationID,
                viewContext: stack.makeMainQueueViewContext(),
                makeBackgroundContext: { stack.newBackgroundContext() },
                autoLoad: false
            )
            defer { state.cleanup() }
            let loaded = await state.loadWindow(startIndex: start, endIndex: end)
            XCTAssertEqual(loaded?.startIndex, start, "\(statistics)")
            XCTAssertEqual(state.messageWindow?.range, start..<end, "\(statistics)")

            var row: ChatMessageRowModel?
            let plans = try SQLiteQueryPlanRecorder.record {
                row = state.rowForGrouping(atAbsoluteIndex: end)
            }

            XCTAssertEqual(row?.objectID, expectedID, "\(statistics)")
            let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
            XCTAssertFalse(
                messagePlans.contains { $0.sql.contains(" OFFSET ") },
                "\(statistics):\n\(messagePlans)"
            )
            XCTAssertEqual(messagePlans.count, 1, "\(statistics):\n\(messagePlans)")
            let plan = try XCTUnwrap(messagePlans.first, "\(statistics)")
            XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            XCTAssertEqual(plan.indexes(on: "ZMESSAGE"), [], "No walk of an index of the chat's rows. \(statistics): \(plan)")
            XCTAssertTrue(
                plan.steps.contains { $0.hasPrefix("SEARCH t0 USING INTEGER PRIMARY KEY") },
                "\(statistics): \(plan)"
            )
        }
    }

    /// The indexes that find a conversation's messages: the relationship's
    /// own and the model's (conversation, date) and, from model 8,
    /// (conversation, isUnread) fetch indexes.
    private static let conversationIndexes: Set<String> = [
        "ZMESSAGE_ZCONVERSATION_INDEX",
        "Z_Message_byConversationAndDateIndex",
        "Z_Message_byConversationAndUnreadIndex"
    ]

    /// Whether the plan reaches ZMESSAGE through an index on the
    /// conversation and through no other index.
    private static func isDrivenByTheConversation(_ plan: Plan) -> Bool {
        let indexes = Set(plan.indexes(on: "ZMESSAGE"))
        return !indexes.isEmpty && indexes.isSubset(of: conversationIndexes)
    }

    // MARK: - Bounded rollup of a large chat

    /// The run's rollup of a large chat reads it with bounded queries
    /// (`ConversationRollupBoundedReader`): the stored count that routes it,
    /// the visible walk's first page and a keyset page after it, the newest
    /// INBOX row, the unread count, two existence probes, the grouped sender
    /// query and the tied-date sender read. Each must find the chat's messages
    /// through an index on the conversation and never walk ZMESSAGE, with and
    /// without statistics, and with the overlay's exclusion empty and not:
    /// in a sync run it almost never is, and `NOT (Z_PK IN …)` is a term
    /// SQLite plans too (architecture review 2026-11, data-model#4).
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if
    /// a reader query stops being driven by the conversation.
    func testBoundedRollupReads_areDrivenByTheConversation() throws {
        typealias Reader = ConversationRollupBoundedReader
        for statistics in Self.bothStatistics {
            let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()
            let largestID = manifest.largestConversationID
            let (conversationID, chatMessageIDs) = try context.performAndWait {
                () throws -> (NSManagedObjectID, [NSManagedObjectID]) in
                let request = NSFetchRequest<Conversation>(entityName: "Conversation")
                request.predicate = NSPredicate(format: "id == %@", largestID as CVarArg)
                let conversationID = try XCTUnwrap(try context.fetch(request).first).objectID
                let messages = NSFetchRequest<NSManagedObjectID>(entityName: "Message")
                messages.resultType = .managedObjectIDResultType
                messages.predicate = NSPredicate(format: "conversation == %@", conversationID)
                messages.fetchLimit = 50
                return (conversationID, try context.fetch(messages))
            }
            XCTAssertEqual(chatMessageIDs.count, 50)

            var count = 0
            let countPlan = try messagePlan("stored count", "\(statistics)") {
                count = try context.performAndWait {
                    try Reader.storedMessageCounts(of: [conversationID], in: context)[conversationID] ?? 0
                }
            }
            XCTAssertEqual(count, manifest.largestConversationMessageCount, "\(statistics)")
            assertDrivenByTheConversation(countPlan, statistics)
            XCTAssertTrue(countPlan.steps.contains { $0.uppercased().contains("COVERING INDEX") }, "\(countPlan)")
            try context.performAndWait {
                context.delete(try context.existingObject(with: chatMessageIDs[0]))
                context.processPendingChanges()
            }

            for excluded in [[], chatMessageIDs] {
                let label = "\(statistics), \(excluded.count) excluded"

                var firstPage: [ConversationRollupSnapshot.MessageInput] = []
                let firstPagePlan = try messagePlan("first visible page", label) {
                    firstPage = try context.performAndWait {
                        try Reader.visiblePage(of: conversationID, after: nil, excluding: excluded, in: context)
                            .map(ConversationRollupSnapshot.MessageInput.init)
                    }
                }
                XCTAssertEqual(firstPage.count, Reader.previewPageSize, label)
                let after = try XCTUnwrap(firstPage.last, label)

                var secondPage: [ConversationRollupSnapshot.MessageInput] = []
                let secondPagePlan = try messagePlan("keyset visible page", label) {
                    secondPage = try context.performAndWait {
                        try Reader.visiblePage(of: conversationID, after: after, excluding: excluded, in: context)
                            .map(ConversationRollupSnapshot.MessageInput.init)
                    }
                }
                XCTAssertEqual(secondPage.count, Reader.previewPageSize, label)
                XCTAssertTrue(secondPage.allSatisfy { after.isNewer(than: $0) }, "The keyset page starts after the first: \(label)")

                var newestInbox: String?
                let inboxPlan = try messagePlan("newest INBOX row", label) {
                    newestInbox = try context.performAndWait {
                        try Reader.newestInboxMessage(of: conversationID, excluding: excluded, in: context)?.id
                    }
                }
                XCTAssertNotNil(newestInbox, label)

                var unread = 0
                let unreadPlan = try messagePlan("unread count", label) {
                    unread = try context.performAndWait {
                        try Reader.unreadInboxCount(of: conversationID, excluding: excluded, in: context)
                    }
                }
                XCTAssertGreaterThan(unread, 0, label)

                var probes = (sent: false, received: false)
                let sentPlan = try messagePlan("sent probe", label) {
                    probes.sent = try context.performAndWait {
                        try Reader.hasSentOrFromMeMessage(of: conversationID, excluding: excluded, in: context)
                    }
                }
                let receivedPlan = try messagePlan("received probe", label) {
                    probes.received = try context.performAndWait {
                        try Reader.hasReceivedMessage(of: conversationID, excluding: excluded, in: context)
                    }
                }
                XCTAssertTrue(probes.received, label)
                XCTAssertTrue(sentPlan.sql.uppercased().contains("LIMIT 1"), "\(label): \(sentPlan)")
                XCTAssertTrue(receivedPlan.sql.uppercased().contains("LIMIT 1"), "\(label): \(receivedPlan)")

                var sender: (email: String, date: Date)?
                let groupedPlan = try messagePlan("grouped senders", label) {
                    sender = try context.performAndWait { () throws -> (email: String, date: Date)? in
                        try Reader.groupedSenderRows(of: conversationID, excluding: excluded, in: context)
                            .compactMap { row -> (email: String, date: Date)? in
                                guard let email = row["senderEmail"] as? String,
                                      let date = row["newestDate"] as? Date else { return nil }
                                return (email, date)
                            }
                            .first
                    }
                }
                let tiedSender = try XCTUnwrap(sender, label)
                var tiedRows = 0
                let tiedPlan = try messagePlan("tied-date senders", label) {
                    tiedRows = try context.performAndWait {
                        try Reader.tiedSenderRows(
                            of: conversationID,
                            senderEmails: [tiedSender.email],
                            at: tiedSender.date,
                            excluding: excluded,
                            in: context
                        ).count
                    }
                }
                XCTAssertGreaterThan(tiedRows, 0, label)

                for (name, plan) in [
                    ("first visible page", firstPagePlan),
                    ("keyset visible page", secondPagePlan),
                    ("newest INBOX row", inboxPlan),
                    ("unread count", unreadPlan),
                    ("sent probe", sentPlan),
                    ("received probe", receivedPlan),
                    ("grouped senders", groupedPlan),
                    ("tied-date senders", tiedPlan)
                ] {
                    XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(name), \(label): \(plan)")
                    XCTAssertTrue(Self.isDrivenByTheConversation(plan), "\(name), \(label): \(plan)")
                }
            }
        }
    }

    /// The one statement `body` ran on ZMESSAGE, unwrapped.
    private func messagePlan(_ name: String, _ label: String, _ body: () throws -> Void) throws -> Plan {
        let plans = try SQLiteQueryPlanRecorder.record(body)
        let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
        XCTAssertEqual(messagePlans.count, 1, "\(name), \(label): one statement on ZMESSAGE expected:\n\(plans)")
        return try XCTUnwrap(messagePlans.first, "\(name), \(label):\n\(plans)")
    }

    // MARK: - Unread snapshot at chat open

    /// Review item `chat-open-unread-snapshot`. Opening a chat snapshots its
    /// unread INBOX messages (`MessageActions.snapshotUnreadInboxMessageObjectIDs`).
    /// SQLite used to drive that from the store-wide unread index, with or
    /// without statistics: it probed every unread message in the mailbox
    /// (26,408 in this store) to find the one in this chat. It is now driven
    /// by the conversation.
    ///
    /// Revert-check: model 8 dropped `byIsUnreadIndex`, so the predicate's
    /// spelling no longer reverts this. Putting that index back into the
    /// current model version and spelling the predicate `isUnread == YES`
    /// brings `SEARCH t0 USING INDEX Z_Message_byIsUnreadIndex` back.
    @MainActor
    func testUnreadSnapshot_isNotDrivenByTheMailboxWideUnreadIndex() async throws {
        for statistics in Self.bothStatistics {
            let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let actions = MessageActions(
                coreDataStack: MainQueueMessageActionsCoreDataStack(wrapping: stack),
                pendingActionsManager: MockPendingActionsManager(),
                rollupMutationSerializer: ConversationRollupMutationSerializer(),
                syncRunCoordinator: SyncRunCoordinator()
            )
            let lookupContext = stack.newBackgroundContext()
            let conversationID = try await lookupContext.perform {
                let request = NSFetchRequest<NSManagedObjectID>(entityName: "Conversation")
                request.predicate = ConversationPredicates.id(manifest.ordinaryConversationID)
                request.resultType = .managedObjectIDResultType
                return try XCTUnwrap(try lookupContext.fetch(request).first)
            }

            var snapshot: [NSManagedObjectID] = []
            let plans = try await SQLiteQueryPlanRecorder.record {
                snapshot = await actions.snapshotUnreadInboxMessageObjectIDs(
                    conversationID: conversationID
                )
            }

            XCTAssertEqual(snapshot.count, manifest.ordinaryConversationUnreadCount, "\(statistics)")
            let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
            XCTAssertEqual(messagePlans.count, 1, "\(statistics):\n\(messagePlans)")
            let plan = try XCTUnwrap(messagePlans.first)
            XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            XCTAssertTrue(Self.isDrivenByTheConversation(plan), "\(statistics): \(plan)")
        }
    }

    // MARK: - Inbox rollup after a one-message change

    /// The three statements `MessageActions.applyInboxRollup` runs.
    private struct RollupPlans {
        let inboxCount: Plan
        let unreadCount: Plan
        let newestInbox: Plan
    }

    /// Picks the rollup's statements out of a recording by their SQL. The
    /// recording also holds the action's own faults and its save, and none of
    /// those is a count or sorts by date.
    ///
    /// A recording is of the whole process, so the INBOX count is asked for
    /// by its shape, not as "the count that is not the unread one": a count
    /// of messages by their INBOX flag (model 10), in one SELECT. A
    /// transcript page's count, which a task an earlier test left can add,
    /// reads the Drafts, Spam and Trash flags and not INBOX's, and is driven
    /// by the conversation whatever the rollup's count does.
    private func rollupPlans(in plans: [Plan], _ statistics: ScaleStoreTemplate.Statistics) throws -> RollupPlans {
        let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
        let counts = messagePlans.filter { $0.sql.hasPrefix("SELECT COUNT(") }
        return RollupPlans(
            inboxCount: try XCTUnwrap(
                counts.first { !$0.sql.contains("ZISUNREAD") && Self.readsInboxFlagInOneSelect($0) },
                "\(statistics):\n\(messagePlans)"
            ),
            unreadCount: try XCTUnwrap(
                counts.first { $0.sql.contains("ZISUNREAD") },
                "\(statistics):\n\(messagePlans)"
            ),
            newestInbox: try XCTUnwrap(
                messagePlans.first { $0.sql.contains("ORDER BY") && $0.sql.contains("ZINTERNALDATE") },
                "\(statistics):\n\(messagePlans)"
            )
        )
    }

    /// Whether the statement reads messages by their INBOX flag and has no
    /// subquery: the shape of `conversation == %@ AND hasInboxLabel == YES`.
    /// Until model 10 the INBOX count joined messages to their labels.
    private static func readsInboxFlagInOneSelect(_ plan: Plan) -> Bool {
        plan.sql.contains("ZHASINBOXLABEL") && plan.sql.components(separatedBy: "SELECT").count == 2
    }

    private func assertDrivenByTheConversation(
        _ plan: Plan,
        _ statistics: ScaleStoreTemplate.Statistics,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)", file: file, line: line)
        XCTAssertTrue(Self.isDrivenByTheConversation(plan), "\(statistics): \(plan)", file: file, line: line)
    }

    /// The newest INBOX message of the largest chat, on the view context
    /// `MessageActions` is handed, with how many INBOX messages the chat has.
    @MainActor
    private func newestInboxMessageOfLargestChat(
        _ manifest: ScaleStoreManifest,
        in context: NSManagedObjectContext
    ) throws -> (message: Message, conversation: Conversation, inboxCount: Int) {
        let conversationRequest = Conversation.fetchRequest()
        conversationRequest.predicate = ConversationPredicates.id(manifest.largestConversationID)
        let conversation = try XCTUnwrap(try context.fetch(conversationRequest).first)

        let request = Message.fetchRequest()
        request.predicate = NSPredicate(format: "conversation == %@ AND hasInboxLabel == YES", conversation)
        request.sortDescriptors = [NSSortDescriptor(key: "internalDate", ascending: false)]
        request.fetchLimit = 2
        let newest = try context.fetch(request)
        let countRequest = NSFetchRequest<NSFetchRequestResult>(entityName: "Message")
        countRequest.predicate = request.predicate
        return (try XCTUnwrap(newest.first), conversation, try context.count(for: countRequest))
    }

    /// Review item `single-archive-rollup-materializes-inbox`. Archiving one
    /// message recomputes its conversation's rollup with two counts and a
    /// one-row fetch (`MessageActions.applyInboxRollup`), here in the
    /// largest chat of the store. Each of the three reaches ZMESSAGE only
    /// through an index on the conversation: none walks the table, the
    /// store-wide unread index or the store-wide date index, with or without
    /// statistics.
    ///
    /// Revert-check: with `conversation.id == %@` (the conversation's UUID)
    /// in place of `conversation == %@` in
    /// `MessageActions.storedInboxPredicate`, a store without statistics
    /// answered the INBOX count from the label (`SCAN t3`, then every INBOX
    /// membership in the mailbox) and the newest-INBOX fetch from a walk of
    /// the whole label join table (`SCAN t2`), reaching each message by its
    /// primary key (measured on model 9, where INBOX was that join; with model
    /// 10's flag the revert's plan was not measured again). Under model 7, `isUnread == YES` in
    /// `MessagePredicates.unreadInInbox` drove the unread count from
    /// `Z_Message_byIsUnreadIndex`, which model 8 drops.
    @MainActor
    func testSingleMessageArchive_rollupCountsAndNewestInboxFetch_areDrivenByTheConversation() async throws {
        for statistics in Self.bothStatistics {
            let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let actionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
            let pendingActions = MockPendingActionsManager()
            let actions = MessageActions(
                coreDataStack: actionsStack,
                pendingActionsManager: pendingActions,
                rollupMutationSerializer: ConversationRollupMutationSerializer(),
                syncRunCoordinator: SyncRunCoordinator()
            )
            let viewContext = actionsStack.viewContext
            let target = try newestInboxMessageOfLargestChat(manifest, in: viewContext)
            let archivedID = target.message.id
            XCTAssertGreaterThan(target.inboxCount, 1, "\(statistics)")

            let plans = try await SQLiteQueryPlanRecorder.record {
                await actions.archive(message: target.message)
            }

            // The archive happened, and the rollup it left is the store's.
            let queued = await pendingActions.queuedSingleActions
            XCTAssertEqual(queued.map(\.messageId), [archivedID], "\(statistics)")
            viewContext.refreshAllObjects()
            let after = try newestInboxMessageOfLargestChat(manifest, in: viewContext)
            XCTAssertEqual(after.inboxCount, target.inboxCount - 1, "\(statistics)")
            XCTAssertTrue(after.conversation.hasInbox, "\(statistics)")
            XCTAssertEqual(after.conversation.latestInboxDate, after.message.internalDate, "\(statistics)")

            let rollup = try rollupPlans(in: plans, statistics)
            assertDrivenByTheConversation(rollup.inboxCount, statistics)
            assertDrivenByTheConversation(rollup.unreadCount, statistics)
            assertDrivenByTheConversation(rollup.newestInbox, statistics)
        }
    }

    /// Marking a conversation unread finds its newest INBOX message with the
    /// same one-row fetch, with no message left out by ID
    /// (`MessageActions.fetchLatestStoredInboxMessage`), and then runs the
    /// rollup. The fetch is the conversation's, however large the chat.
    ///
    /// Revert-check: the UUID form in `MessageActions.storedInboxPredicate`,
    /// as in the test above, had a store without statistics walk the whole
    /// label join table for this fetch too (model 9; not measured again with
    /// the flag).
    @MainActor
    func testMarkConversationAsUnread_newestInboxFetch_isDrivenByTheConversation() async throws {
        for statistics in Self.bothStatistics {
            let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let actionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
            let pendingActions = MockPendingActionsManager()
            let actions = MessageActions(
                coreDataStack: actionsStack,
                pendingActionsManager: pendingActions,
                rollupMutationSerializer: ConversationRollupMutationSerializer(),
                syncRunCoordinator: SyncRunCoordinator()
            )
            let viewContext = actionsStack.viewContext
            let target = try newestInboxMessageOfLargestChat(manifest, in: viewContext)
            // The action marks the newest INBOX message unread only when it is read.
            if target.message.isUnread {
                target.message.isUnread = false
                try viewContext.save()
            }

            let plans = try await SQLiteQueryPlanRecorder.record {
                await actions.markConversationAsUnread(conversation: target.conversation)
            }

            let queued = await pendingActions.queuedSingleActions
            XCTAssertEqual(queued.map(\.messageId), [target.message.id], "\(statistics)")
            let newestInboxPlans = plans.filter {
                $0.reads("ZMESSAGE") && $0.sql.contains("ORDER BY") && $0.sql.contains("ZINTERNALDATE")
            }
            XCTAssertFalse(newestInboxPlans.isEmpty, "\(statistics):\n\(plans)")
            for plan in newestInboxPlans {
                assertDrivenByTheConversation(plan, statistics)
            }
        }
    }

    // MARK: - A conversation-wide action the store already has

    /// Review item `archive-spam-star-main-thread-viewcontext`, its repeat
    /// swipe. A conversation the store already has Report Spam applied to is
    /// left alone (`MessageActions.isAlreadyApplied`), and two counts decide
    /// that: its messages still in INBOX, and its messages without SPAM. A
    /// row is swiped a second time because it has not left the list yet,
    /// which is the large chat, so both counts are asked about here in the
    /// largest chat of the store. Each reaches ZMESSAGE only through an
    /// index on the conversation, with or without statistics.
    ///
    /// Revert-check: with `conversation.id == %@` (the conversation's UUID)
    /// in place of `conversation == %@` in the count of messages without
    /// SPAM in `MessageActions.isAlreadyApplied`, a store without
    /// statistics walks the whole message table for that count (`SCAN t0`),
    /// joining each message to its conversation. With statistics the plan
    /// stays the conversation's. The INBOX count is
    /// `MessageActions.storedInboxPredicate`, whose revert the rollup's test
    /// above names.
    @MainActor
    func testReportSpamConversation_reportedAgain_alreadyAppliedCounts_areDrivenByTheConversation() async throws {
        for statistics in Self.bothStatistics {
            let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let actionsStack = MainQueueMessageActionsCoreDataStack(wrapping: stack)
            let pendingActions = MockPendingActionsManager()
            let actions = MessageActions(
                coreDataStack: actionsStack,
                pendingActionsManager: pendingActions,
                rollupMutationSerializer: ConversationRollupMutationSerializer(),
                syncRunCoordinator: SyncRunCoordinator()
            )
            let viewContext = actionsStack.viewContext
            let conversationRequest = Conversation.fetchRequest()
            conversationRequest.predicate = ConversationPredicates.id(manifest.largestConversationID)
            let conversation = try XCTUnwrap(try viewContext.fetch(conversationRequest).first)

            await actions.reportSpamConversation(conversation: conversation)
            let queuedByTheFirst = await pendingActions.queuedConversationActions
            XCTAssertEqual(queuedByTheFirst.map { $0.type }, [.reportSpam], "\(statistics)")
            XCTAssertEqual(queuedByTheFirst.first?.messageIds.count, manifest.largestConversationMessageCount, "\(statistics)")

            let plans = try await SQLiteQueryPlanRecorder.record {
                await actions.reportSpamConversation(conversation: conversation)
            }

            // The second report found the store already had it, which is
            // both counts coming back zero: nothing more was queued.
            let queued = await pendingActions.queuedConversationActions
            XCTAssertEqual(queued.map { $0.type }, [.reportSpam], "\(statistics)")

            // By their SQL: the INBOX count reads the INBOX flag, and the
            // count of messages without SPAM the SPAM flag (model 10).
            let counts = plans.filter { $0.reads("ZMESSAGE") && $0.sql.hasPrefix("SELECT COUNT(") }
            let inboxCount = try XCTUnwrap(
                counts.first { Self.readsInboxFlagInOneSelect($0) },
                "\(statistics):\n\(counts)"
            )
            let withoutSpamCount = try XCTUnwrap(
                counts.first { $0.sql.contains("ZHASSPAMLABEL") },
                "\(statistics):\n\(counts)"
            )
            assertDrivenByTheConversation(inboxCount, statistics)
            assertDrivenByTheConversation(withoutSpamCount, statistics)
        }
    }

    // MARK: - Conversation list

    /// The first window of the conversation list
    /// (`ConversationWindowProvider.fetchWindow`) finds the unarchived
    /// conversations through an index and never reads ZCONVERSATION from one
    /// end. It does sort all of them in a temporary B-tree for each window
    /// (`USE TEMP B-TREE FOR ORDER BY`), which is the list's keyset-paging
    /// item in the review and is not asserted here.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. A predicate
    /// the archive index cannot serve, or a model version that drops that
    /// index, is what it would catch.
    @MainActor
    func testConversationListWindow_findsUnarchivedConversationsThroughAnIndex() throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.makeMainQueueViewContext()
            let provider = ConversationWindowProvider()

            var window: [Conversation] = []
            let plans = try SQLiteQueryPlanRecorder.record {
                window = try provider.fetchWindow(
                    in: context,
                    limit: provider.initialLimit,
                    searchText: "",
                    filter: .all,
                    matchesVisibility: { _ in true }
                )
            }

            XCTAssertEqual(window.count, provider.initialLimit, "\(statistics)")
            let windowPlan = try XCTUnwrap(
                plans.first { $0.reads("ZCONVERSATION") && $0.sql.contains("ORDER BY") },
                "\(statistics):\n\(plans)"
            )
            XCTAssertEqual(windowPlan.scans(of: "ZCONVERSATION"), [], "\(statistics): \(windowPlan)")
            XCTAssertFalse(windowPlan.indexes(on: "ZCONVERSATION").isEmpty, "\(statistics): \(windowPlan)")
        }
    }

    /// A page of the list (`ConversationWindowProvider.fetchPage`, the rows after the
    /// window's last one) reads the store as the window does: the unarchived conversations
    /// through an index, never ZCONVERSATION from one end, and the page's rows are the ones
    /// a fetch of the longer window would put after the first. Like the window, it sorts
    /// the unarchived rows in a temporary B-tree (an index for the order belongs in a model
    /// version, review step 10), which is not asserted; what keyset paging removed is the
    /// re-read and re-snapshot of every row above the page on the main thread.
    ///
    /// HONEST SCOPE: no one line of production code reverts the plan. A keyset term the
    /// archive index cannot serve beside, or a model version that drops that index, is
    /// what it would catch.
    @MainActor
    func testConversationListPage_findsUnarchivedConversationsThroughAnIndex() throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.makeMainQueueViewContext()
            let provider = ConversationWindowProvider()
            let longer = try provider.fetchWindow(
                in: context,
                limit: provider.initialLimit + provider.pageSize,
                searchText: "",
                filter: .all,
                matchesVisibility: { _ in true }
            )
            XCTAssertEqual(longer.count, provider.initialLimit + provider.pageSize, "\(statistics)")
            let edge = ConversationListItem.SortKey(conversation: longer[provider.initialLimit - 1])

            var page: ConversationWindowProvider.Window?
            let plans = try SQLiteQueryPlanRecorder.record {
                page = try provider.fetchPage(
                    in: context,
                    after: edge,
                    limit: provider.pageSize,
                    filter: .all,
                    matchesVisibility: { _ in true }
                )
            }

            let fetched = try XCTUnwrap(page, "\(statistics)")
            XCTAssertEqual(
                fetched.rows.map(\.objectID),
                longer.dropFirst(provider.initialLimit).map(\.objectID),
                "\(statistics)"
            )
            XCTAssertFalse(fetched.isComplete, "\(statistics)")
            let pagePlan = try XCTUnwrap(
                plans.first { $0.reads("ZCONVERSATION") && $0.sql.contains("ORDER BY") },
                "\(statistics):\n\(plans)"
            )
            XCTAssertEqual(pagePlan.scans(of: "ZCONVERSATION"), [], "\(statistics): \(pagePlan)")
            XCTAssertFalse(pagePlan.indexes(on: "ZCONVERSATION").isEmpty, "\(statistics): \(pagePlan)")
        }
    }

    /// A page of a search (`ConversationWindowProvider.scanStoredRows` after the window's last
    /// row, off the main thread; architecture review 2026-11, conversation-list-ui#2): its
    /// listing of the candidates holds the edge's keyset term (and its reads of their rows are
    /// by key), so it reads only the rows after the edge, and it finds them as the window does,
    /// the unarchived conversations through an index and never ZCONVERSATION from one end. Its
    /// rows are the ones a scan of the longer window puts after the first. The text terms still
    /// read every unarchived conversation past the edge, as the search always has; that is not
    /// asserted here.
    ///
    /// HONEST SCOPE: the plan has no one line that reverts it; a keyset term the archive
    /// index cannot serve beside, or a model version that drops that index, is what it would
    /// catch. That the page reads past the edge at all is pinned by
    /// `ConversationListViewModelPagingTests.testLoadMoreUnderASearch_asksOnlyForRowsPastTheEdge`.
    @MainActor
    func testConversationListSearchPage_readsOnlyRowsPastTheEdge() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.makeMainQueueViewContext()
            let provider = ConversationWindowProvider()
            let searchText = "e"
            let matches: @Sendable (Conversation) -> Bool = { conversation in
                [conversation.displayName, conversation.snippet].contains { text in
                    text?.range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }
            }
            let longer = try await provider.scannedWindow(
                in: context,
                limit: provider.initialLimit + provider.pageSize,
                searchText: searchText,
                filter: .all,
                scanMatches: matches
            ).rows
            XCTAssertEqual(
                longer.count,
                provider.initialLimit + provider.pageSize,
                "\(statistics): precondition, the search fills two windows"
            )
            let edge = ConversationListItem.SortKey(conversation: longer[provider.initialLimit - 1])

            var page: ConversationWindowProvider.Window?
            let plans = try await SQLiteQueryPlanRecorder.record {
                page = try await provider.scannedWindow(
                    in: context,
                    limit: provider.pageSize,
                    searchText: searchText,
                    filter: .all,
                    after: edge,
                    scanMatches: matches
                )
            }

            let fetched = try XCTUnwrap(page, "\(statistics)")
            XCTAssertEqual(
                fetched.rows.map(\.objectID),
                longer.dropFirst(provider.initialLimit).map(\.objectID),
                "\(statistics)"
            )
            let pagePlans = plans.filter { $0.reads("ZCONVERSATION") && $0.sql.contains("ORDER BY") }
            XCTAssertFalse(pagePlans.isEmpty, "\(statistics):\n\(plans)")
            for pagePlan in pagePlans {
                XCTAssertTrue(pagePlan.sql.contains("ZID >"), "\(statistics): the keyset term: \(pagePlan.sql)")
                XCTAssertEqual(pagePlan.scans(of: "ZCONVERSATION"), [], "\(statistics): \(pagePlan)")
                XCTAssertFalse(pagePlan.indexes(on: "ZCONVERSATION").isEmpty, "\(statistics): \(pagePlan)")
            }
        }
    }

    /// The row count a statement's `LIMIT` asks for, nil when it has none.
    private static func limit(of sql: String) -> Int? {
        guard let range = sql.range(of: " LIMIT ") else { return nil }
        return Int(sql[range.upperBound...].prefix { $0.isNumber })
    }

    /// A page under Contacts (`ConversationWindowProvider.scanStoredRows` after the window's
    /// last row, off the main thread), whose rows the store cannot pick, lists its candidates
    /// past the edge in bounded segments: the first statement a LIMIT no larger than five
    /// pages and each later one twice the one before (the keyset pages' third review), the
    /// keyset term in each, no OFFSET, and the unarchived conversations found through an
    /// index, never ZCONVERSATION from one end; the rows are then read by key. The OFFSET
    /// batches the keyset pages first had passed over a row when a save landed between two of
    /// them, and one statement listing every candidate past the edge listed the whole of a
    /// dense set at every keystroke and page (the keyset pages' second review). The contact set
    /// is three correspondents of this store, whose conversations are few, so the page's one
    /// match lies past the first segment.
    // Revert-check: `request.fetchLimit = limit` in `storedCandidates` (one listing with no
    // LIMIT).
    @MainActor
    func testConversationListContactsPage_listsItsCandidatesInBoundedSegments() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.makeMainQueueViewContext()
            let request = Person.fetchRequest()
            request.predicate = NSPredicate(format: "email BEGINSWITH %@", "person")
            request.sortDescriptors = [NSSortDescriptor(key: "email", ascending: true)]
            request.fetchLimit = 3
            let addresses = Set(try context.fetch(request).compactMap { $0.email })
            XCTAssertEqual(addresses.count, 3, "\(statistics): precondition, three correspondents")
            context.reset()
            let rule = ConversationVisibilityRule(
                searchText: "",
                searchCardAddresses: [],
                filter: .contacts,
                contactEmails: addresses
            )
            let provider = ConversationWindowProvider()
            let window = try await provider.scannedWindow(
                in: context,
                limit: 1,
                filter: .contacts,
                scanMatches: { rule.matches($0) }
            )
            let windowEnd = try XCTUnwrap(window.rows.last, "\(statistics): precondition, a contact's conversation")
            XCTAssertFalse(window.isComplete, "\(statistics)")

            var page: ConversationWindowProvider.Window?
            let plans = try await SQLiteQueryPlanRecorder.record {
                page = try await provider.scannedWindow(
                    in: context,
                    limit: 1,
                    filter: .contacts,
                    after: ConversationListItem.SortKey(conversation: windowEnd),
                    scanMatches: { rule.matches($0) }
                )
            }

            XCTAssertEqual(try XCTUnwrap(page, "\(statistics)").rows.count, 1, "\(statistics): precondition, a second one")
            let listings = plans.filter {
                $0.reads("ZCONVERSATION") && $0.sql.contains("ORDER BY") && !$0.reads("ZCONVERSATIONPARTICIPANT")
            }
            XCTAssertFalse(listings.isEmpty, "\(statistics):\n\(plans)")
            let limits = try listings.map { try XCTUnwrap(Self.limit(of: $0.sql), "\(statistics): a LIMIT: \($0.sql)") }
            XCTAssertLessThanOrEqual(limits[0], 5 * provider.pageSize, "\(statistics): \(limits)")
            XCTAssertEqual(limits, limits.indices.map { limits[0] << $0 }, "\(statistics): each segment twice the one before")
            for listing in listings {
                XCTAssertTrue(listing.sql.contains("ZID >"), "\(statistics): the keyset term: \(listing.sql)")
                XCTAssertFalse(listing.sql.contains(" OFFSET "), "\(statistics): \(listing.sql)")
                XCTAssertEqual(listing.scans(of: "ZCONVERSATION"), [], "\(statistics): \(listing)")
                XCTAssertFalse(listing.indexes(on: "ZCONVERSATION").isEmpty, "\(statistics): \(listing)")
            }
        }
    }

    /// A search that also matches the conversations of the Contacts cards whose name
    /// contains the text (architecture review 2026-11, contacts-person#4) finds them by key:
    /// one read of the participant rows through the person's email index and the
    /// participant's person index, then the window's own query matching their IDs by
    /// primary key, with no join. As an `ANY participants.person.email IN %@` term in the window's
    /// query, Core Data joined every unarchived conversation to all its participant rows
    /// on every search (measured 2026-11-28). The text terms still read every unarchived
    /// conversation, as the search always has; that is not asserted here.
    ///
    /// HONEST SCOPE: no one line of production code reverts this; putting the `ANY`
    /// term back in the window's predicate, or a model version that drops `Person`'s email
    /// index, is what it would catch.
    @MainActor
    func testConversationListSearch_matchesCardConversationsByKey() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.makeMainQueueViewContext()
            let request = Person.fetchRequest()
            request.predicate = NSPredicate(format: "email BEGINSWITH %@", "person")
            request.sortDescriptors = [NSSortDescriptor(key: "email", ascending: true)]
            request.fetchLimit = 3
            let addresses = Set(try context.fetch(request).compactMap { $0.email })
            XCTAssertEqual(addresses.count, 3, "\(statistics): precondition, three correspondents")
            context.reset()
            let provider = ConversationWindowProvider()

            var window: [Conversation] = []
            let plans = try await SQLiteQueryPlanRecorder.record {
                window = try await provider.scannedWindow(
                    in: context,
                    limit: provider.initialLimit,
                    searchText: "zzq-no-title-or-snippet-has-this",
                    searchCardAddresses: addresses,
                    filter: .all,
                    scanMatches: { _ in true }
                ).rows
            }

            XCTAssertFalse(window.isEmpty, "\(statistics): the correspondents' conversations are found")
            let participantPlan = try XCTUnwrap(
                plans.first { $0.reads("ZCONVERSATIONPARTICIPANT") && $0.reads("ZPERSON") },
                "\(statistics):\n\(plans)"
            )
            XCTAssertEqual(participantPlan.scans(of: "ZPERSON"), [], "\(statistics): \(participantPlan)")
            XCTAssertEqual(participantPlan.scans(of: "ZCONVERSATIONPARTICIPANT"), [], "\(statistics): \(participantPlan)")
            XCTAssertFalse(participantPlan.indexes(on: "ZPERSON").isEmpty, "\(statistics): \(participantPlan)")
            let windowPlan = try XCTUnwrap(
                plans.first { $0.reads("ZCONVERSATION") && $0.sql.contains("ORDER BY") && !$0.reads("ZCONVERSATIONPARTICIPANT") },
                "\(statistics):\n\(plans)"
            )
            // By primary key, whichever way Core Data spells the list: inline `IN (?,…)`
            // for a few IDs, a bound list for many (`bindsAnIDList`).
            XCTAssertTrue(windowPlan.sql.contains("t0.Z_PK IN"), "\(statistics): \(windowPlan)")
            XCTAssertEqual(windowPlan.scans(of: "ZCONVERSATION"), [], "\(statistics): \(windowPlan)")
            XCTAssertFalse(
                plans.contains { $0.reads("ZCONVERSATION") && $0.sql.contains("ORDER BY") && $0.reads("ZCONVERSATIONPARTICIPANT") },
                "\(statistics): the window's query joins no participant row"
            )
        }
    }

    /// A Person change the list's rows can show is answered with one fetch of the window
    /// rows whose snapshots show the Person's address
    /// (`ConversationListChangeFetch.storedWindowConversations`), with their participants
    /// and persons prefetched for the snapshot build. Every read is by key: the rows by
    /// their primary key, the participants through their conversation index. The review
    /// asked for `ANY participants.person IN %@` in the predicate instead, and SQLite
    /// answered that from the participant table's person index, which for the user's own
    /// Person, in all 12,000 conversations of this store, read every one of its participant
    /// rows with or without statistics (measured 2026-11-28).
    ///
    /// HONEST SCOPE: no one line of production code reverts this, since the fetch has no
    /// participant term to put back. A predicate the primary key cannot serve, or a model
    /// version that drops the participant's conversation index, is what it would catch.
    @MainActor
    func testConversationListPersonChange_readsTheWindowRowsByKey() throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.makeMainQueueViewContext()
            let provider = ConversationWindowProvider()
            let window = try provider.fetchWindow(
                in: context,
                limit: provider.initialLimit,
                searchText: "",
                filter: .all,
                matchesVisibility: { _ in true }
            )
            XCTAssertEqual(window.count, provider.initialLimit, "\(statistics)")
            let windowIDs = window.map(\.objectID)
            context.reset()

            var matched: [Conversation] = []
            let plans = try SQLiteQueryPlanRecorder.record {
                matched = try context.fetch(
                    ConversationListChangeFetch.storedWindowConversations(withIDs: windowIDs)
                )
            }

            XCTAssertEqual(Set(matched.map(\.objectID)), Set(windowIDs), "\(statistics)")
            let rowsPlan = try XCTUnwrap(
                plans.first { $0.reads("ZCONVERSATION") && $0.bindsAnIDList },
                "\(statistics):\n\(plans)"
            )
            XCTAssertEqual(rowsPlan.scans(of: "ZCONVERSATION"), [], "\(statistics): \(rowsPlan)")
            XCTAssertTrue(
                rowsPlan.steps.contains { $0.contains("INTEGER PRIMARY KEY") },
                "\(statistics): \(rowsPlan)"
            )
            let participantPlan = try XCTUnwrap(
                plans.first { $0.reads("ZCONVERSATIONPARTICIPANT") },
                "\(statistics):\n\(plans)"
            )
            XCTAssertEqual(participantPlan.scans(of: "ZCONVERSATIONPARTICIPANT"), [], "\(statistics): \(participantPlan)")
            XCTAssertEqual(
                participantPlan.indexes(on: "ZCONVERSATIONPARTICIPANT"),
                ["ZCONVERSATIONPARTICIPANT_ZCONVERSATION_INDEX"],
                "\(statistics): \(participantPlan)"
            )
            if let personPlan = plans.first(where: { $0.reads("ZPERSON") }) {
                XCTAssertEqual(personPlan.scans(of: "ZPERSON"), [], "\(statistics): \(personPlan)")
            }
        }
    }

    // MARK: - Message by Gmail ID

    /// Every message a sync persists is first looked up by its Gmail ID, and
    /// that lookup is a search of an index on `id`. Model 7 had two such
    /// indexes, the uniqueness constraint's and the duplicate `byIdIndex`;
    /// model 8 dropped the duplicate, and this is the test that must stay
    /// green for it.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if
    /// a model version leaves `Message.id` with no index at all.
    func testMessageLookupByGmailID_searchesAnIndex() throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()
            let messageID = ScaleStoreSeeder.messageID(at: 77)

            var found: [String] = []
            let plans = try SQLiteQueryPlanRecorder.record {
                found = try context.performAndWait {
                    let request = NSFetchRequest<Message>(entityName: "Message")
                    request.predicate = MessagePredicates.id(messageID)
                    request.fetchLimit = 1
                    return try context.fetch(request).map(\.id)
                }
            }

            XCTAssertEqual(found, [messageID], "\(statistics)")
            let plan = try XCTUnwrap(plans.first { $0.reads("ZMESSAGE") }, "\(statistics):\n\(plans)")
            XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            XCTAssertFalse(plan.indexes(on: "ZMESSAGE").isEmpty, "\(statistics): \(plan)")
        }
    }

    // MARK: - A person's message participations

    /// The cleanup passes read a person's message participations by a fetch,
    /// `person IN %@` (`DataCleanupService.messageParticipations(of:prefetchingMessages:in:)`),
    /// and no longer through `Person.messageParticipations`, the inverse model 9
    /// drops (architecture review 2026-11, data-model#3). A relationship read
    /// went to the participant rows by their person; the fetch must too, and
    /// never walk ZMESSAGEPARTICIPANT, which holds about two rows per message
    /// of the mailbox.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if
    /// the fetch stops being a match on `person`, or if a model version leaves
    /// the participant rows' person column with no index.
    func testPersonMessageParticipationsFetch_searchesAnIndex() throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()
            let email = ScaleStoreSeeder.personEmail(at: 4_000)

            var participationCount = 0
            let plans = try SQLiteQueryPlanRecorder.record {
                participationCount = try context.performAndWait {
                    let request = NSFetchRequest<Person>(entityName: "Person")
                    request.predicate = NSPredicate(format: "email == %@", email)
                    let person = try XCTUnwrap(try context.fetch(request).first)
                    return try DataCleanupService.messageParticipations(of: [person], prefetchingMessages: true, in: context)[person.objectID]?.count ?? 0
                }
            }

            XCTAssertGreaterThan(participationCount, 0, "\(statistics)")
            let plan = try XCTUnwrap(plans.first { $0.reads("ZMESSAGEPARTICIPANT") }, "\(statistics):\n\(plans)")
            XCTAssertEqual(plan.scans(of: "ZMESSAGEPARTICIPANT"), [], "\(statistics): \(plan)")
            XCTAssertFalse(plan.indexes(on: "ZMESSAGEPARTICIPANT").isEmpty, "\(statistics): \(plan)")
        }
    }

    /// The merge asks which of a loser's messages the survivor is already on
    /// (`DataCleanupService.messageParticipationKeys(of:among:in:)`). With the
    /// survivor in the predicate (`person == %@ AND message IN %@`), SQLite
    /// drove that fetch from the person index for the user's own Person, about
    /// 120,000 rows at S2, in three of the four cases the review measured: no
    /// statistics at 3 and at 300 messages, and analyzed at 300. That is a
    /// SEARCH, so a "no scan" assertion cannot see it: this asserts the index.
    /// Model 9 dropped the inverse, so moving the rows reads no hub, and this
    /// fetch is the cost left in the merge.
    ///
    /// Revert-check: the `message IN %@` predicate in
    /// `messageParticipationKeys(of:among:in:)`. Put the person back in it and
    /// the plan uses ZMESSAGEPARTICIPANT_ZPERSON_INDEX in three of the four
    /// cases (no statistics at 3 and at 300 messages, analyzed at 300; iOS 27.0
    /// simulator, 2026-11-28). Analyzed at 3 SQLite still picks the message
    /// index, so that case alone does not catch it.
    func testSurvivorParticipationKeysFetch_searchesTheMessageIndex() throws {
        for statistics in Self.bothStatistics {
            for messageCount in [3, 300] {
                let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
                let context = stack.newBackgroundContext()
                let ids = (0..<messageCount).map { ScaleStoreSeeder.messageID(at: $0 * 400) }

                // The person and message fetches read neither ZMESSAGEPARTICIPANT
                // nor anything the plan below is picked by, so one closure does.
                var counts = (messages: 0, keys: 0)
                let plans = try SQLiteQueryPlanRecorder.record {
                    counts = try context.performAndWait {
                        let personRequest = NSFetchRequest<Person>(entityName: "Person")
                        personRequest.predicate = NSPredicate(format: "email == %@", ScaleStorePlan.selfEmail)
                        let me = try XCTUnwrap(try context.fetch(personRequest).first)
                        let messageRequest = NSFetchRequest<Message>(entityName: "Message")
                        messageRequest.predicate = NSPredicate(format: "id IN %@", ids)
                        let messages = try context.fetch(messageRequest)
                        let keys = try DataCleanupService.messageParticipationKeys(of: me, among: messages, in: context)
                        return (messages.count, keys.count)
                    }
                }

                let label = "\(statistics), \(messageCount) messages"
                XCTAssertEqual(counts.messages, messageCount, label)
                XCTAssertGreaterThanOrEqual(counts.keys, messageCount, "The user is on every seeded message: \(label)")
                let plan = try XCTUnwrap(plans.first { $0.reads("ZMESSAGEPARTICIPANT") }, "\(label):\n\(plans)")
                XCTAssertEqual(plan.scans(of: "ZMESSAGEPARTICIPANT"), [], "\(label): \(plan)")
                XCTAssertEqual(
                    plan.indexes(on: "ZMESSAGEPARTICIPANT"),
                    ["ZMESSAGEPARTICIPANT_ZMESSAGE_INDEX"],
                    "\(label): \(plan)"
                )
            }
        }
    }

    // MARK: - Stored rows of deleted messages

    /// Before a deleted message's body file is removed, the store is asked which of a
    /// chunk's 100 message IDs have a row again (`DeletedRowFileReclamation.liveMessageIDs`,
    /// scalability review step 7). It is asked under the HTML boundary's lock, once for
    /// each chunk of a purge, so it must be 100 searches of the index on `id` and never a
    /// walk of ZMESSAGE.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if the fetch
    /// stops being an `IN` over `id`, or if a model version leaves `Message.id` with no
    /// index. The matching check for attachment files has no test here, because this
    /// store has no attachments: since model 8 it searches the two path indexes, which
    /// `ModelV8IndexPlanTests` pins on a small store.
    func testStoredRowCheckForDeletedBodies_searchesTheIndexOnTheMessageID() throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()
            let stored = Set((0..<100).map { ScaleStoreSeeder.messageID(at: $0 * 1_000) })

            var live: Set<String> = []
            let plans = try SQLiteQueryPlanRecorder.record {
                live = try DeletedRowFileReclamation.liveMessageIDs(
                    among: stored.union(["never-stored"]),
                    in: context
                )
            }

            XCTAssertEqual(live, stored, "\(statistics)")
            let plan = try XCTUnwrap(plans.first { $0.reads("ZMESSAGE") }, "\(statistics):\n\(plans)")
            XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            XCTAssertFalse(plan.indexes(on: "ZMESSAGE").isEmpty, "\(statistics): \(plan)")
        }
    }

    // MARK: - Sync save-hold classification

    /// The classifier reads the destructive IDs on every held slice. Its own
    /// lookup must search the message ID index, with and without statistics.
    func testSaveHoldClassification_searchesTheIndexOnTheMessageID() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let ids = (0..<100).map { ScaleStoreSeeder.messageID(at: $0 * 1_000) }
            let record = HistoryRecord(
                id: "history", messages: nil, messagesAdded: nil,
                messagesDeleted: ids.map {
                    HistoryMessageDeleted(message: MessageListItem(id: $0, threadId: nil))
                }, labelsAdded: nil, labelsRemoved: nil
            )

            var classification: IncrementalSyncOrchestrator.SaveHoldClass?
            let plans = try await SQLiteQueryPlanRecorder.record {
                classification = await IncrementalSyncOrchestrator.saveHoldClass(
                    for: [record], fetchedIds: [], in: stack.newBackgroundContext()
                )
            }

            XCTAssertEqual(classification, .refuse, "\(statistics)")
            let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
            XCTAssertEqual(messagePlans.count, 1, "\(statistics):\n\(plans)")
            let plan = try XCTUnwrap(messagePlans.first, "\(statistics):\n\(plans)")
            XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            XCTAssertTrue(plan.indexes(on: "ZMESSAGE").contains("Z_Message_UNIQUE_id"), "\(statistics): \(plan)")
        }
    }

    // MARK: - History-recovery repair

    /// The repair a history recovery owes reads one batch of stored rows per run, newest
    /// first, before a date (`HistoryRecoveryRepair.storedBatch`): 250 rows, then every row
    /// of the second the batch is cut at. Both must be a walk of the index on
    /// `internalDate`, never of ZMESSAGE.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if either fetch
    /// stops being a range over `internalDate`, or a model version drops that index.
    func testHistoryRecoveryRepairBatch_walksTheInternalDateIndex() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()

            var rowCount = 0
            let plans = try await SQLiteQueryPlanRecorder.record {
                rowCount = try await HistoryRecoveryRepair.storedBatch(before: Date(), in: context).rows.count
            }

            XCTAssertGreaterThanOrEqual(rowCount, HistoryRecoveryRepair.batchRowLimit, "\(statistics)")
            let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
            XCTAssertFalse(messagePlans.isEmpty, "\(statistics):\n\(plans)")
            for plan in messagePlans {
                XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            }
        }
    }

    // MARK: - Viewed-message stamp

    /// A day of reading, 300 messages shown in chats and the reader, stamped as
    /// `MessageLastViewedStampWrite` stamps them: one UPDATE of the message table, which
    /// finds each row by its primary key and walks no table or index from one end, and which
    /// registers nothing in its context. Core Data spells the statement
    /// `UPDATE OR FAIL ZMESSAGE AS t0 SET ZLASTVIEWEDAT = ?, Z_OPT = (Z_OPT + 1) WHERE
    /// (Z_PK IN carray(?) AND …)` (iOS 27.0 simulator, 2026-11-29), which is also where the
    /// row's version is bumped, and the alias is read from it.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if the update's
    /// predicate stops leading with the ID list (an `OR` around it, say), or if the write
    /// becomes a fetch and a save, which registers every row it stamps.
    func testStampingADayOfViewedMessages_isOneUpdateByPrimaryKey_andRegistersNothing() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let reader = stack.newBackgroundContext()
            let objectIDs: [NSManagedObjectID] = try await reader.perform {
                let request = NSFetchRequest<NSManagedObjectID>(entityName: "Message")
                request.resultType = .managedObjectIDResultType
                request.sortDescriptors = [NSSortDescriptor(key: "internalDate", ascending: false)]
                request.fetchLimit = 300
                return try reader.fetch(request)
            }
            XCTAssertEqual(objectIDs.count, 300, "\(statistics)")
            let coordinator = SyncRunCoordinator()
            let accountWorkRequest = await coordinator.makeAccountWorkRequest()
            let context = stack.newBackgroundContext()

            var outcome: MessageLastViewedStampWrite.Outcome?
            let plans = try await SQLiteQueryPlanRecorder.record {
                outcome = await MessageLastViewedStampWrite.stamp(
                    objectIDs,
                    viewedAt: Date(),
                    request: accountWorkRequest,
                    accountWorkCoordinator: coordinator,
                    context: context
                )
            }
            let registered = await context.perform { context.registeredObjects.count }

            XCTAssertEqual(outcome, .stamped(count: 300), "\(statistics)")
            XCTAssertEqual(registered, 0, "\(statistics)")
            // Measured on the iOS 27.0 simulator only; CI runs this on iOS 26. The two ways it
            // can fail there are told apart, because each needs a different fix.
            let updateStatements = plans.filter { $0.sql.hasPrefix("UPDATE") }
            guard !updateStatements.isEmpty else {
                XCTFail("\(statistics): no plan of an UPDATE was recorded on this runtime (SQLiteQueryPlanRecorder keeps only statements Core Data printed a plan for). Recorded:\n\(plans)")
                continue
            }
            let updates = updateStatements.filter { Self.updatedTableAlias(in: $0.sql, table: "ZMESSAGE") != nil }
            XCTAssertEqual(
                updates.count,
                1,
                "\(statistics): an UPDATE's plan was recorded, but not one spelled `UPDATE [OR …] ZMESSAGE AS tN` (`updatedTableAlias`). The UPDATEs recorded:\n\(updateStatements)"
            )
            let update = try XCTUnwrap(updates.first, "\(statistics):\n\(updateStatements)")
            XCTAssertTrue(update.bindsAnIDList, "\(statistics): \(update)")
            let alias = try XCTUnwrap(Self.updatedTableAlias(in: update.sql, table: "ZMESSAGE"))
            XCTAssertEqual(
                update.steps.filter { $0 == "SCAN \(alias)" || $0.hasPrefix("SCAN \(alias) ") },
                [],
                "\(statistics): \(update)"
            )
            XCTAssertTrue(
                update.steps.contains { $0.hasPrefix("SEARCH \(alias) USING INTEGER PRIMARY KEY") },
                "\(statistics): \(update)"
            )
        }
    }

    // MARK: - Content eviction

    /// The content eviction pass's two candidate fetches (`ContentEvictionPass`), with every
    /// message older than the cutoff, from the oldest and from a cursor
    /// (`ContentEvictionCursor`). The S2 store keeps a stored preview on every message but no
    /// body location and no attachment, so neither fetch finds anything: a mailbox the pass has
    /// finished, the most a fetch reads. Each must be a range over the index on `internalDate`,
    /// in its order (no sort), and the attachment fetch reaches attachments by their message;
    /// neither may walk a table. The time each takes is printed for the record
    /// (`CONTENT-EVICTION`), never asserted.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if a fetch stops
    /// being a range over `internalDate` in its sort order (a sort on another attribute, an `OR`
    /// around the age term), or a model version drops that index. The store has no rows the
    /// pass would take, so what a fetch costs while candidates remain is not measured here.
    func testContentEvictionCandidateFetches_areRangesOverTheInternalDateIndex() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()
            let now = ScaleStorePlan.referenceDate.addingTimeInterval(86_400)
            let cutoff = now
            let resumeAt = ScaleStorePlan.referenceDate.addingTimeInterval(-365 * 86_400)
            let limit = ContentEvictionPolicy.chunkSize

            func fetchBoth(startingAt: Date?) async throws -> Int {
                let bodies = try await context.perform {
                    try ContentEvictionPass.fetchBodyCandidates(
                        in: context, cutoff: cutoff, now: now, startingAt: startingAt,
                        onScreen: .init(), skipped: [], limit: limit
                    )
                }
                let originals = try await context.perform {
                    try ContentEvictionPass.fetchAttachmentCandidates(
                        in: context, cutoff: cutoff, now: now, startingAt: startingAt,
                        onScreen: .init(), skipped: [], limit: limit
                    )
                }
                return bodies.count + originals.count
            }

            let clock = ContinuousClock()
            var found = 0
            let fromTheOldest = try await clock.measure { found += try await fetchBoth(startingAt: nil) }
            let fromACursor = try await clock.measure { found += try await fetchBoth(startingAt: resumeAt) }
            print("CONTENT-EVICTION \(statistics): nothing left, both fetches from the oldest \(fromTheOldest), from a cursor a year back \(fromACursor)")
            XCTAssertEqual(found, 0, "\(statistics)")

            for startingAt in [nil, resumeAt] as [Date?] {
                let plans = try await SQLiteQueryPlanRecorder.record {
                    _ = try await fetchBoth(startingAt: startingAt)
                }
                let label = "\(statistics), cursor \(startingAt == nil ? "none" : "set")"
                let bodyPlan = try XCTUnwrap(
                    plans.first { $0.reads("ZMESSAGE") && !$0.reads("ZATTACHMENT") },
                    "\(label): no body fetch recorded:\n\(plans)"
                )
                let attachmentPlan = try XCTUnwrap(
                    plans.first { $0.reads("ZATTACHMENT") },
                    "\(label): no attachment fetch recorded:\n\(plans)"
                )
                for plan in [bodyPlan, attachmentPlan] {
                    XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(label): \(plan)")
                    XCTAssertEqual(plan.scans(of: "ZATTACHMENT"), [], "\(label): \(plan)")
                    XCTAssertTrue(plan.indexes(on: "ZMESSAGE").contains("Z_Message_byInternalDateIndex"), "\(label): \(plan)")
                    XCTAssertFalse(plan.steps.contains { $0.contains("FOR ORDER BY") }, "\(label): \(plan)")
                }
                XCTAssertFalse(attachmentPlan.indexes(on: "ZATTACHMENT").isEmpty, "\(label): \(attachmentPlan)")
            }
        }
    }

    /// The body pass's re-check before a chunk's unlinks
    /// (`ContentEvictionPass.fetchStillEligibleBodies`), for a full chunk of 100 rows: a search
    /// of the message table by primary key for each, which walks no table.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if the re-check stops
    /// leading with its ID list (an `OR` around it, say). The attachment pass's re-check
    /// (`fetchStillEligibleOriginals`) is not asked about: the S2 store holds no attachment rows.
    func testContentEvictionBodyRecheck_isASearchByPrimaryKey() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()
            let objectIDs: [NSManagedObjectID] = try await context.perform {
                let request = NSFetchRequest<NSManagedObjectID>(entityName: "Message")
                request.resultType = .managedObjectIDResultType
                request.sortDescriptors = [NSSortDescriptor(key: "internalDate", ascending: true)]
                request.fetchLimit = ContentEvictionPolicy.chunkSize
                return try context.fetch(request)
            }
            let cutoff = ScaleStorePlan.referenceDate.addingTimeInterval(86_400)

            var stillEligible = Set<NSManagedObjectID>()
            let plans = try await SQLiteQueryPlanRecorder.record {
                stillEligible = try await context.perform {
                    try ContentEvictionPass.fetchStillEligibleBodies(objectIDs, cutoff: cutoff, in: context)
                }
            }

            XCTAssertEqual(stillEligible.count, ContentEvictionPolicy.chunkSize, "\(statistics)")
            let plan = try XCTUnwrap(
                plans.first { $0.reads("ZMESSAGE") && $0.sql.contains("ZBODYEVICTED") },
                "\(statistics): no re-check recorded:\n\(plans)"
            )
            XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            XCTAssertTrue(plan.steps.contains { $0.contains("USING INTEGER PRIMARY KEY") }, "\(statistics): \(plan)")
        }
    }

    /// The transcript's check of which optimistic rows the store still has
    /// (`VirtualScrollState.storedMessageIDs(among:in:)`, from
    /// `unreportedOptimisticRowDeletions`) runs on the main thread inside the view context's
    /// change handler, for every arrival of a message of the user's own while the window holds
    /// an optimistic row. It is a search of the message table by primary key for each ID,
    /// never a walk of ZMESSAGE, with and without statistics. The plan is matched by the
    /// primary key, never by how Core Data binds a list (which differs on CI's iOS 26).
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if the check
    /// stops being a lookup of its ID list (a term beside it, say, or a fetch of the chat's
    /// rows to compare in memory). Added in the second review of PR 748.
    func testUnreportedOptimisticRowCheck_isASearchByPrimaryKey() async throws {
        for statistics in Self.bothStatistics {
            let (stack, manifest) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let page = await VirtualScrollState.loadMessagePage(
                conversationId: manifest.largestConversationID.uuidString,
                range: 0..<3,
                in: stack.newBackgroundContext()
            )
            let objectIDs = page.messageIDs
            XCTAssertEqual(objectIDs.count, 3, "\(statistics)")
            let context = stack.newBackgroundContext()

            var stored = Set<NSManagedObjectID>()
            let plans = try await SQLiteQueryPlanRecorder.record {
                stored = try await context.perform {
                    try VirtualScrollState.storedMessageIDs(among: objectIDs, in: context)
                }
            }

            XCTAssertEqual(stored, Set(objectIDs), "\(statistics)")
            let messagePlans = plans.filter { $0.reads("ZMESSAGE") }
            XCTAssertEqual(messagePlans.count, 1, "\(statistics):\n\(messagePlans)")
            let plan = try XCTUnwrap(messagePlans.first, "\(statistics): no check recorded:\n\(plans)")
            XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
            XCTAssertTrue(plan.steps.contains { $0.contains("USING INTEGER PRIMARY KEY") }, "\(statistics): \(plan)")
        }
    }

    /// The alias an `UPDATE` of `table` gives it (`t0` in `UPDATE OR FAIL ZMESSAGE AS t0 SET …`),
    /// or nil for any other statement. Read loosely, `OR FAIL` or not, so that another
    /// runtime's spelling of the same statement is still found.
    private static func updatedTableAlias(in sql: String, table: String) -> String? {
        let pattern = "^UPDATE (?:OR [A-Z]+ )?\(NSRegularExpression.escapedPattern(for: table)) AS (t[0-9]+)\\b"
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: sql, range: NSRange(sql.startIndex..., in: sql)),
              let range = Range(match.range(at: 1), in: sql) else {
            return nil
        }
        return String(sql[range])
    }

    // MARK: - Rich-content verdict backfill

    /// The verdict backfill stamps only mail of its 90-day window
    /// (`RichContentVerdictBackfill.recencyWindow`, architecture review 2026-11,
    /// content-pipeline-cpu#3), newest first by date and then ID. Both its first batch and
    /// the batch that drains the window, whose cursor has every older row below it, must
    /// search the index on `internalDate` for the window's range and never walk ZMESSAGE.
    /// The scan by ID it replaced drained with `SEARCH ... Z_Message_UNIQUE_id (ZID<?)`,
    /// which reads every row older than the cursor (about 110k here) to find none inside the
    /// window. The plans are matched by the index's name, never by how Core Data binds a
    /// list (which differs on CI's iOS 26).
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if the batch
    /// stops being a range over `internalDate` in date order, or a model version drops that
    /// index.
    func testVerdictBackfillBatches_searchTheInternalDateIndexForTheWindowAlone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var backfill = RichContentVerdictBackfill(htmlContentHandler: HTMLContentHandler(messagesDirectory: directory))
        let now = ScaleStorePlan.referenceDate
        backfill.now = { now }
        // The oldest message inside the window: messages are evenly spaced over the
        // mailbox, oldest first by index (`ScaleStorePlan`).
        let shape = ScaleStoreShape.s2
        let spacing = ScaleStorePlan.mailboxAge / Double(shape.messageCount - 1)
        let oldestIndexInWindow = shape.messageCount - 1 - Int(RichContentVerdictBackfill.recencyWindow / spacing)
        let drainingCursor = RichContentVerdictBackfill.Cursor(
            internalDate: now.addingTimeInterval(-spacing * Double(shape.messageCount - 1 - oldestIndexInWindow)),
            messageID: ScaleStoreSeeder.messageID(at: oldestIndexInWindow)
        )

        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()

            var first: RichContentVerdictBackfill.Batch?
            var draining: RichContentVerdictBackfill.Batch?
            let plans = try await SQLiteQueryPlanRecorder.record {
                first = try await backfill.prepareBatch(in: context, after: nil, limit: 10)
                draining = try await backfill.prepareBatch(in: context, after: drainingCursor, limit: 10)
            }

            XCTAssertEqual(first?.didDrain, false, "\(statistics)")
            XCTAssertEqual(first?.examinedCount, 10, "\(statistics)")
            XCTAssertEqual(draining?.didDrain, true, "\(statistics)")
            let batchPlans = plans.filter { $0.reads("ZMESSAGE") && $0.sql.contains("ZINTERNALDATE >=") }
            XCTAssertEqual(batchPlans.count, 2, "\(statistics):\n\(plans)")
            for plan in batchPlans {
                XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan)")
                XCTAssertTrue(
                    plan.steps.contains { $0.hasPrefix("SEARCH") && $0.contains("Z_Message_byInternalDate") },
                    "\(statistics): \(plan)"
                )
            }
            // The window's reference, the newest received row's date, read in date order
            // off the same index, one row, before each batch.
            let newestPlans = plans.filter {
                $0.reads("ZMESSAGE") && $0.sql.contains("ORDER BY t0.ZINTERNALDATE DESC") && !$0.sql.contains("ZINTERNALDATE >=")
            }
            XCTAssertEqual(newestPlans.count, 2, "\(statistics):\n\(plans)")
            for plan in newestPlans {
                XCTAssertTrue(
                    plan.indexes(on: "ZMESSAGE").contains { $0.hasPrefix("Z_Message_byInternalDate") },
                    "\(statistics): \(plan)"
                )
            }
        }
    }

    // MARK: - Damaged-body scan

    /// The damage scan walks every received row once (`BodyDamageScan`, architecture review
    /// 2026-11, gap-mime-decoding-i18n#5), a slice at a time, so each slice must be read off
    /// the index on `internalDate` in its order, never by sorting ZMESSAGE: a slice that sorted
    /// the table would sort 120k rows 240 times. Its second read, which of the slice's rows hold
    /// a mark, looks them up by ID, and only it reads their bodies.
    ///
    /// HONEST SCOPE: no one line of production code reverts this. It fails if a slice stops
    /// being a range over `internalDate` in date order, or a model version drops that index.
    func testBodyDamageScanSlices_readTheInternalDateIndexInOrder() async throws {
        for statistics in Self.bothStatistics {
            let (stack, _) = try ScaleStoreTemplate.s2.makeStack(statistics: statistics)
            let context = stack.newBackgroundContext()

            var first: BodyDamageScan.Batch?
            var second: BodyDamageScan.Batch?
            let plans = try await SQLiteQueryPlanRecorder.record {
                first = try await BodyDamageScan.prepareBatch(in: context, after: nil, limit: 500)
                second = try await BodyDamageScan.prepareBatch(in: context, after: first?.cursor, limit: 500)
            }

            XCTAssertEqual(first?.examinedCount, 500, "\(statistics)")
            XCTAssertEqual(second?.examinedCount, 500, "\(statistics)")
            let slicePlans = plans.filter {
                $0.reads("ZMESSAGE") && $0.sql.contains("ORDER BY t0.ZINTERNALDATE DESC")
            }
            XCTAssertEqual(slicePlans.count, 2, "\(statistics):\n\(plans)")
            for plan in slicePlans {
                // Only the ID tie-break among equal dates may be sorted ("FOR LAST TERM OF
                // ORDER BY", as the verdict backfill's slices are); never the rows themselves.
                XCTAssertFalse(
                    plan.steps.contains { $0.hasPrefix("USE TEMP B-TREE FOR ORDER BY") },
                    "\(statistics): \(plan.steps)"
                )
                XCTAssertTrue(
                    plan.indexes(on: "ZMESSAGE").contains { $0.hasPrefix("Z_Message_byInternalDate") },
                    "\(statistics): \(plan.steps)"
                )
            }
            // A slice after a cursor searches the index below it.
            let cursorPlans = slicePlans.filter { $0.sql.contains("ZINTERNALDATE <=") }
            XCTAssertEqual(cursorPlans.count, 1, "\(statistics):\n\(plans)")
            for plan in cursorPlans {
                XCTAssertTrue(
                    plan.steps.contains { $0.hasPrefix("SEARCH") && $0.contains("Z_Message_byInternalDate") },
                    "\(statistics): \(plan.steps)"
                )
            }
            let damagePlans = plans.filter { $0.reads("ZMESSAGE") && $0.sql.contains("ZBODYTEXT") }
            XCTAssertEqual(damagePlans.count, 2, "\(statistics):\n\(plans)")
            for plan in damagePlans {
                XCTAssertEqual(plan.scans(of: "ZMESSAGE"), [], "\(statistics): \(plan.steps)")
            }
        }
    }
}
