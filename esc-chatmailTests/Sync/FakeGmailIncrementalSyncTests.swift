import XCTest
import CoreData
@testable import esc_chatmail

/// Incremental sync end to end against a Gmail fake (`FakeGmailMailbox`): the real
/// `GmailAPIClient` (its URLs, token preflight, retries, status mapping and decoding),
/// `MessageFetcher` and its pacer, `IncrementalSyncOrchestrator` and the persister, on a SQLite
/// test store (architecture review 2026-11, testing-ci-release#2). Every other sync suite
/// answers above the client (`MockGmailAPIClient`), so a request the client built wrong, or an
/// answer it read wrong, passed them all.
///
/// Each run is wired as `IncrementalSyncCursorTests` wires it, with every defaults-backed
/// dependency on a suite of the test's own, and the mailbox is a fresh one for each test. Its
/// requests are checked in `tearDown`: one it could not answer fails the test.
///
/// HONEST SCOPE: the fake's answers are Gmail's API reference read by hand, never a capture of
/// Gmail (see `FakeGmailMailbox` for what it does not model), and are the app's own `Codable`
/// models encoded again, so a field name a model spells differently from Gmail cannot fail here. The initial sync is not driven:
/// `InitialSyncOrchestrator` reads `UserDefaults.standard`, which a test host shares. And no
/// body is written to disk (`saveHTML` writes nothing), as in the cursor suite.
final class FakeGmailIncrementalSyncTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var testStack: TestCoreDataStack!
    private var coreDataStack: CoreDataStack!
    private var mailbox: FakeGmailMailbox!
    private var client: GmailAPIClient!
    private var failureTracker: SyncFailureTracker!
    private var serverTime: FakeServerTimeSource!
    private var sendUploadDirectory: URL!

    private static let myEmail = "me@example.com"
    private static let alice = "alice@example.com"

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "FakeGmailIncrementalSyncTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        // SQLite: the post-sync cleanup issues batch deletes, which the in-memory store refuses.
        testStack = TestCoreDataStack(storeKind: .sqlite)
        coreDataStack = CoreDataStack(persistentContainerForTesting: testStack.persistentContainer)
        mailbox = FakeGmailMailbox(emailAddress: Self.myEmail)
        sendUploadDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FakeGmailIncrementalSyncTests-\(UUID().uuidString)", isDirectory: true)
        client = GmailAPIClient(
            tokenManager: MockTokenManager(),
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: FakeGmailURLProtocol.makeSession(serving: mailbox),
            retryClock: FakeSyncClock(),
            serverClock: ServerClockEstimate(),
            sendUploadDirectory: sendUploadDirectory
        )
        serverTime = FakeServerTimeSource(serverOffsetFromDevice: 0)
        failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: coreDataStack, serverTime: serverTime)
        await ModificationTracker.shared.reset()
        try await seedAccountAndLabels(historyId: mailbox.historyId)
    }

    override func tearDown() async throws {
        XCTAssertEqual(mailbox?.unhandledRequests ?? [], [], "Every request the run made is one Gmail's fake answers")
        if let mailbox {
            FakeGmailURLProtocol.stopServing(mailbox)
        }
        await ModificationTracker.shared.reset()
        defaults?.removePersistentDomain(forName: suiteName)
        if let sendUploadDirectory {
            try? FileManager.default.removeItem(at: sendUploadDirectory)
        }
        defaults = nil
        suiteName = nil
        failureTracker = nil
        serverTime = nil
        client = nil
        mailbox = nil
        sendUploadDirectory = nil
        coreDataStack = nil
        testStack = nil
        try await super.tearDown()
    }

    // MARK: - Scenarios

    /// Mail that arrives in Gmail is read through `history.list`, fetched in full and stored,
    /// and the cursor takes the history ID Gmail answered with.
    // Revert-check: `account.historyId = historyId` in `AccountPersister.setAccountHistoryId`
    // (the cursor stays at the starting history ID).
    @MainActor
    func testMailDeliveredInGmail_isStoredByARun_andTheCursorTakesGmailsHistoryId() async throws {
        mailbox.deliver(makeMessage(id: "m1", subject: "Lunch?", body: "Are you free at noon?", labels: ["INBOX", "UNREAD"]))

        let result = try await runSync()

        XCTAssertEqual(result.newMessagesCount, 1)
        let stored = try fetchMessages()
        XCTAssertEqual(stored.map(\.id), ["m1"])
        XCTAssertEqual(stored.first?.subject, "Lunch?")
        XCTAssertEqual(stored.first?.senderEmail, Self.alice)
        XCTAssertEqual(stored.first?.isUnread, true)
        XCTAssertEqual(stored.first?.isFromMe, false)
        XCTAssertEqual(stored.first?.hasInboxLabel, true)
        XCTAssertEqual(stored.first?.systemLabelIDs, ["INBOX", "UNREAD"])
        XCTAssertEqual(stored.first?.userLabelIDs, [])
        XCTAssertEqual(stored.first?.conversationHasInbox, true)
        XCTAssertEqual(stored.first?.bodyText?.contains("Are you free at noon?"), true, "The body was read from Gmail's base64url")
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
        XCTAssertEqual(fetchCount(of: "m1", format: "full"), 1, "Fetched in full once")
        XCTAssertEqual(fetchCount(of: "m1", format: "minimal"), 0, "Matching listings need no label GET")
    }

    /// The fake exercises the real query and minimal response encoding with synthetic mail.
    @MainActor
    func testLabelReconciliation_matchesThirtyRowsThenVerifiesOneDrift() async throws {
        for index in 0..<30 {
            mailbox.deliver(makeMessage(id: "recon-\(index)", labels: ["INBOX", "UNREAD"]))
        }
        try await runSync()
        let context = coreDataStack.newBackgroundContext()
        let reconciliation = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: client, clock: FakeSyncClock()), serverTime: serverTime)
        let before = mailbox.requests.count
        let matching = await reconciliation.reconcileLabelStatesWithDiagnostics(in: context, labelIds: [], modificationTransaction: nil)
        let matchingRequests = Array(mailbox.requests.dropFirst(before))
        XCTAssertEqual(matching.outcome, .completed)
        XCTAssertEqual(matchingRequests.filter { $0.route == .listMessages }.count, 3)
        XCTAssertEqual(matchingRequests.filter { if case .getMessage = $0.route { return true }; return false }.count, 0)

        try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "recon-0")
            let row = try XCTUnwrap(context.fetch(request).first)
            row.setSystemLabel(.inbox, present: false)
        }
        let beforeDrift = mailbox.requests.count
        let drift = await reconciliation.reconcileLabelStatesWithDiagnostics(in: context, labelIds: [], modificationTransaction: nil)
        let driftRequests = Array(mailbox.requests.dropFirst(beforeDrift))
        XCTAssertEqual(drift.outcome, .completed)
        XCTAssertEqual(driftRequests.filter { $0.route == .listMessages }.count, 3)
        let gets = driftRequests.filter { if case .getMessage = $0.route { return true }; return false }
        XCTAssertEqual(gets.count, 1)
        XCTAssertEqual(gets.first?.route, .getMessage(id: "recon-0"))
        XCTAssertEqual(gets.first?.queryItems["format"], "minimal")
        let repaired = try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "recon-0")
            return try XCTUnwrap(context.fetch(request).first).hasInboxLabel
        }
        XCTAssertTrue(repaired)
    }

    /// A message archived in Gmail leaves the inbox at the next run.
    @MainActor
    func testArchiveInGmail_takesTheMessageOutOfTheInbox() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        try await runSync()
        XCTAssertEqual(try fetchMessages().first?.conversationHasInbox, true, "Precondition: in the inbox")

        mailbox.changeLabels(ofMessage: "m1", removing: ["INBOX"])
        try await runSync()

        let stored = try fetchMessages()
        XCTAssertEqual(stored.first?.hasInboxLabel, false)
        XCTAssertEqual(stored.first?.systemLabelIDs, [])
        XCTAssertEqual(stored.first?.conversationHasInbox, false)
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
    }

    /// A message read in Gmail is read at the next run.
    @MainActor
    func testReadInGmail_marksTheStoredMessageRead() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX", "UNREAD"]))
        try await runSync()
        XCTAssertEqual(try fetchMessages().first?.isUnread, true, "Precondition: unread")

        mailbox.changeLabels(ofMessage: "m1", removing: ["UNREAD"])
        try await runSync()

        XCTAssertEqual(try fetchMessages().first?.isUnread, false)
    }

    /// Labels added in Gmail reach the stored message through the history's `labelsAdded`: a
    /// system label as its flag (model 10, `SystemLabel`), a user label as its row. STARRED is
    /// read from nowhere else in a run (label reconciliation asks after INBOX and UNREAD only, and
    /// the message is not fetched again), so its flag is the history's alone.
    // Revert-check: `present: operation == .add` in `LabelOperationProcessor.process` as
    // `present: false` (the star is not set); and the user-label arm's `addToLabels` dropped
    // (Label_7 is not joined).
    @MainActor
    func testLabelsAddedInGmail_setTheSystemFlag_andJoinTheUserLabel() async throws {
        try await seedUserLabel(id: "Label_7", name: "Receipts")
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        try await runSync()
        XCTAssertEqual(try fetchMessages().first?.systemLabelIDs, ["INBOX"], "Precondition: in the inbox, not starred")

        mailbox.changeLabels(ofMessage: "m1", adding: ["STARRED", "Label_7"])
        try await runSync()

        let stored = try fetchMessages()
        XCTAssertEqual(stored.first?.hasStarredLabel, true)
        XCTAssertEqual(stored.first?.systemLabelIDs, ["INBOX", "STARRED"])
        XCTAssertEqual(stored.first?.userLabelIDs, ["Label_7"])
        XCTAssertEqual(fetchCount(of: "m1", format: "full"), 1, "Not fetched again: the history carried the change")
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
    }

    /// A synthetic server echo advances history without fetching the message again.
    @MainActor
    func testReadEchoAdvancesCursorWithoutFetchingMessage() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX", "UNREAD"]))
        try await runSync()
        let context = coreDataStack.newBackgroundContext()
        try await context.perform {
            let message = try XCTUnwrap(try context.fetch(Message.fetchRequest()).first)
            message.isUnread = false
            try context.save()
        }
        let before = fetchAccountHistoryId()
        mailbox.changeLabels(ofMessage: "m1", removing: ["UNREAD"])
        try await runSync()
        XCTAssertNotEqual(before, mailbox.historyId)
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
        XCTAssertEqual(fetchCount(of: "m1", format: "full"), 1)
        XCTAssertEqual(try fetchMessages().first?.isUnread, false)
    }

    /// A message deleted for good in Gmail is removed from the store at the next run.
    @MainActor
    func testDeleteInGmail_removesTheStoredMessage() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        mailbox.deliver(makeMessage(id: "m2", labels: ["INBOX"]))
        try await runSync()
        XCTAssertEqual(Set(try fetchMessages().map(\.id)), ["m1", "m2"], "Precondition: both stored")

        mailbox.delete(messageID: "m1")
        try await runSync()

        XCTAssertEqual(try fetchMessages().map(\.id), ["m2"])
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
    }

    @MainActor
    func testNonFlushingSlice_missedMessageCheckFetchesEachNewMessageOnce() async throws {
        mailbox.deliver(makeMessage(id: "gone", labels: ["INBOX"]))
        mailbox.delete(messageID: "gone")
        mailbox.deliver(makeMessage(id: "new-1", labels: ["INBOX"]))
        mailbox.deliver(makeMessage(id: "new-2", labels: ["INBOX"]))
        try await runSync()
        XCTAssertEqual(fetchCount(of: "new-1", format: "full"), 1)
        XCTAssertEqual(fetchCount(of: "new-2", format: "full"), 1)
        XCTAssertEqual(Set(try fetchMessages().map(\.id)), ["new-1", "new-2"])
    }

    /// A message that arrived and was deleted between two runs is in the history as both, and
    /// It needs no full fetch: nothing is stored, and the cursor still advances.
    @MainActor
    func testMailAddedAndDeletedBetweenRuns_isNotStored_andTheCursorAdvances() async throws {
        mailbox.deliver(makeMessage(id: "gone", labels: ["INBOX"]))
        mailbox.delete(messageID: "gone")

        try await runSync()

        XCTAssertEqual(try fetchMessages().map(\.id), [])
        XCTAssertEqual(fetchCount(of: "gone", format: "full"), 0, "Deleted in the same slice")
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
    }

    @MainActor
    func testFetchedMessageReturning404_doesNotHoldCursor() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        mailbox.enqueue(.status(404), for: .getMessage(id: "m1"))

        try await runSync()

        XCTAssertGreaterThanOrEqual(fetchCount(of: "m1", format: "full"), 1)
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
    }

    /// A fetch Gmail refuses for its rate is asked again by the history slice's fetch, and the
    /// message stored. Both fetches come before the run's first listing: the run's
    /// missed-message check lists the message and fetches it too, so a fetcher that never asked
    /// again, or a history slice that never asked at all, stored it there (the Gmail fake's
    /// review, which probed both).
    // Revert-check: the wait budget's `retriesRateLimitedPasses` in `MessageFetcher`'s retry
    // loop, as an app refresh's (`|| true`): the refused fetch is not asked again, and the
    // second fetch is the missed-message check's, after its listing.
    @MainActor
    func testRateLimitedFetch_isAskedAgain_andTheMessageStored() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        mailbox.enqueue(.status(429), for: .getMessage(id: "m1"))

        try await runSync()

        XCTAssertEqual(try fetchMessages().map(\.id), ["m1"])
        let requests = mailbox.requests
        let firstListing = requests.firstIndex { $0.route == .listMessages } ?? requests.endIndex
        let fullFetches = requests.indices.filter {
            requests[$0].route == .getMessage(id: "m1") && requests[$0].queryItems["format"] == "full"
        }
        XCTAssertEqual(fullFetches.count, 2, "Refused once, then answered")
        XCTAssertTrue(
            fullFetches.allSatisfy { $0 < firstListing },
            "Both fetches are the history slice's, before the first listing: \(fullFetches) against \(firstListing)"
        )
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
    }

    /// A fetch that keeps failing holds the cursor where it was, so the next run reads the same
    /// history again and stores the message once Gmail answers.
    @MainActor
    func testFetchThatFailsHoldsTheCursor_andTheNextRunStoresTheMessage() async throws {
        let startingHistoryId = mailbox.historyId
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        mailbox.enqueue(.status(500), for: .getMessage(id: "m1"), times: 20)

        _ = try? await runSync()

        XCTAssertEqual(try fetchMessages().map(\.id), [], "Precondition: not stored while Gmail fails")
        XCTAssertEqual(fetchAccountHistoryId(), startingHistoryId)

        mailbox.clearFaults()
        try await runSync()

        XCTAssertEqual(try fetchMessages().map(\.id), ["m1"])
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
    }

    /// A cursor whose history Gmail no longer keeps is recovered: `history.list` answers 404, the
    /// run lists the mail since the last sync and fetches what it lacks, and the cursor takes the
    /// history ID Gmail's profile gave when the listing began.
    @MainActor
    func testExpiredHistory_isRecoveredByListingTheMailSinceTheLastSync() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        try await runSync()
        mailbox.deliver(makeMessage(id: "m2", labels: ["INBOX"]))
        mailbox.expireHistory()

        try await runSync()

        XCTAssertEqual(Set(try fetchMessages().map(\.id)), ["m1", "m2"])
        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
        XCTAssertGreaterThanOrEqual(mailbox.requestCount(.profile), 1, "The recovery's watermark is the profile's")
    }

    /// A reply sent through the client goes up as `messages.send`'s multipart upload, which the
    /// fake reads back into a message, and the next run stores it as the user's own, in the
    /// chat of the person it answers.
    // Revert-check: `Metadata(threadId: threadId)` in `GmailMultipartSendUpload.write` as
    // `Metadata(threadId: nil)` (Gmail starts a thread of its own for the reply).
    @MainActor
    func testReplySentThroughTheClient_isInGmail_andTheNextRunStoresItAsTheUsersOwn() async throws {
        mailbox.deliver(makeMessage(id: "m1", subject: "Lunch?", body: "Are you free at noon?", labels: ["INBOX"]))
        try await runSync()

        let mime = [
            "From: \(Self.myEmail)",
            "To: Alice Smith <\(Self.alice)>",
            "Subject: Re: Lunch?",
            "Message-ID: <reply-1@example.com>",
            "In-Reply-To: <m1@test.example.com>",
            "References: <m1@test.example.com>",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=UTF-8",
            "Content-Transfer-Encoding: 8bit",
            "",
            "Yes, noon works.",
            ""
        ].joined(separator: "\r\n")
        let response = try await client.sendMessage(mimeData: Data(mime.utf8), threadId: "t-m1", beforeTransmission: {})

        XCTAssertEqual(mailbox.sentMessageIDs, [response.id])
        XCTAssertEqual(response.threadId, "t-m1")
        XCTAssertEqual(mailbox.labels(ofMessage: response.id), ["SENT"])

        try await runSync()

        let stored = try fetchMessages()
        let reply = try XCTUnwrap(stored.first { $0.id == response.id })
        let original = try XCTUnwrap(stored.first { $0.id == "m1" })
        XCTAssertTrue(reply.isFromMe)
        XCTAssertEqual(reply.subject, "Re: Lunch?")
        XCTAssertEqual(reply.bodyText?.contains("Yes, noon works."), true)
        XCTAssertEqual(reply.conversationID, original.conversationID, "The reply is in Alice's chat")
        XCTAssertNotNil(reply.conversationID)
    }

    /// Synthetic label-only history; this is not a capture of Gmail's response.
    @MainActor
    func testNotSpamForOldMessage_isRestoredFromLabelOnlyHistory() async throws {
        defaults.set(Date().addingTimeInterval(-7200).timeIntervalSince1970, forKey: SyncConfig.mailboxStartTimestampKey)
        mailbox.deliver(makeMessage(id: "spam-rescue", labels: ["SPAM"], date: Date().addingTimeInterval(-3600)))
        try await runSync()
        XCTAssertTrue(try fetchMessages().isEmpty)
        let before = mailbox.historyId
        mailbox.changeLabels(ofMessage: "spam-rescue", adding: ["INBOX"], removing: ["SPAM"])

        let history = try await client.listHistory(startHistoryId: before)
        let records = try XCTUnwrap(history.history)
        XCTAssertEqual(records.flatMap { $0.messagesAdded ?? [] }.count, 0)
        XCTAssertEqual(records.flatMap { $0.labelsRemoved ?? [] }.flatMap(\.labelIds), ["SPAM"])
        XCTAssertEqual(records.flatMap { $0.labelsAdded ?? [] }.flatMap(\.labelIds), ["INBOX"])
        try await runSync()

        XCTAssertEqual(fetchAccountHistoryId(), mailbox.historyId)
        let stored = try fetchMessages()
        XCTExpectFailure("sync-persist-7: label-only Not spam is not fetched outside the recent scan") {
            XCTAssertEqual(stored.map(\.id), ["spam-rescue"])
        }
        XCTExpectFailure("sync-persist-7: the rescue does not request the full message yet") {
            XCTAssertEqual(fetchCount(of: "spam-rescue", format: "full"), 1)
        }
    }

    /// An old stored message is deleted by Trash and must come back on a later untrash.
    @MainActor
    func testUntrashOfOldStoredMessageInLaterSlice_isRestored() async throws {
        defaults.set(Date().addingTimeInterval(-7200).timeIntervalSince1970, forKey: SyncConfig.mailboxStartTimestampKey)
        mailbox.deliver(makeMessage(id: "trash-rescue", labels: ["INBOX"], date: Date().addingTimeInterval(-3600)))
        try await runSync()
        XCTAssertEqual(try fetchMessages().map(\.id), ["trash-rescue"])
        mailbox.changeLabels(ofMessage: "trash-rescue", adding: ["TRASH"], removing: ["INBOX"])
        try await runSync()
        XCTAssertTrue(try fetchMessages().isEmpty)
        mailbox.changeLabels(ofMessage: "trash-rescue", adding: ["INBOX"], removing: ["TRASH"])
        try await runSync()
        let stored = try fetchMessages()
        XCTExpectFailure("sync-persist-7: label-only untrash is not fetched outside the recent scan") {
            XCTAssertEqual(stored.map(\.id), ["trash-rescue"])
        }
    }

    /// Both changes in one slice exercise the pending deletion as well as history ordering.
    @MainActor
    func testTrashAndUndoInOneSlice_restoresOldMessage() async throws {
        defaults.set(Date().addingTimeInterval(-7200).timeIntervalSince1970, forKey: SyncConfig.mailboxStartTimestampKey)
        mailbox.deliver(makeMessage(id: "undo", labels: ["INBOX"], date: Date().addingTimeInterval(-3600)))
        try await runSync()
        XCTAssertEqual(try fetchMessages().map(\.id), ["undo"])
        mailbox.changeLabels(ofMessage: "undo", adding: ["TRASH"], removing: ["INBOX"])
        mailbox.changeLabels(ofMessage: "undo", adding: ["INBOX"], removing: ["TRASH"])
        try await runSync()
        let stored = try fetchMessages()
        XCTExpectFailure("sync-persist-7: a pending Trash deletion is not rescued by Undo") {
            XCTAssertEqual(stored.map(\.id), ["undo"])
        }
    }

    // MARK: - Running

    @MainActor
    @discardableResult
    private func runSync() async throws -> IncrementalSyncResult {
        try await makeOrchestrator().performSync(
            progressHandler: { _, _ in },
            initialSyncFallback: { XCTFail("The account has a cursor; the initial sync must not run") }
        )
    }

    @MainActor
    private func makeOrchestrator() -> IncrementalSyncOrchestrator {
        let conversationManager = ConversationManager(currentUserEmail: { Self.myEmail })
        let messagePersister = MessagePersister(
            coreDataStack: coreDataStack,
            messageProcessor: MessageProcessor(),
            saveHTML: { _, messageId in .savedWithoutWriting(messageId: messageId) },
            conversationManager: conversationManager
        )
        let messageFetcher = MessageFetcher(apiClient: client, clock: FakeSyncClock())
        return IncrementalSyncOrchestrator(
            messageFetcher: messageFetcher,
            messagePersister: messagePersister,
            historyProcessor: HistoryProcessor(coreDataStack: coreDataStack),
            conversationManager: conversationManager,
            dataCleanupService: DataCleanupService(
                coreDataStack: coreDataStack,
                conversationManager: conversationManager,
                migrationFlags: InMemoryMigrationFlagStore(),
                identityAliasProvider: { _ in [Self.myEmail] },
                maintenanceScheduleDefaults: defaults
            ),
            reconciliation: SyncReconciliation(
                messageFetcher: messageFetcher,
                failureTracker: failureTracker,
                defaults: defaults,
                serverTime: serverTime
            ),
            coreDataStack: coreDataStack,
            failureTracker: failureTracker,
            aliasRefreshPolicy: SendAsAliasRefreshPolicy(userDefaults: defaults),
            defaults: defaults,
            serverTime: serverTime,
            clock: FakeSyncClock()
        )
    }

    // MARK: - Fixtures

    private func makeMessage(
        id: String,
        subject: String = "Hello",
        body: String = "Hello there.",
        labels: [String],
        date: Date = Date()
    ) -> GmailMessage {
        GmailMessageBuilder()
            .withId(id)
            .withThreadId("t-\(id)")
            .withLabels(labels)
            .withFrom(Self.alice, name: "Alice Smith")
            .withTo([Self.myEmail])
            .withSubject(subject)
            .withSnippet(body)
            .withMessageId("<\(id)@test.example.com>")
            .withBodyText(body)
            .withInternalDate(date)
            .build()
    }

    private func seedAccountAndLabels(historyId: String) async throws {
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            _ = AccountBuilder()
                .withEmail(Self.myEmail)
                .withHistoryId(historyId)
                .build(in: context)
            // No `Label` row for Gmail's system labels (`FakeGmailMailbox.systemLabelIDs`):
            // model 10 stores each as a flag on its messages (`SystemLabel`), and
            // `LabelPersister.saveLabels` stores no row for one.
        }
        try await coreDataStack.saveAsync(context: context)
    }

    /// A user label's row, as `LabelPersister.saveLabels` stores one from Gmail's list.
    private func seedUserLabel(id: String, name: String) async throws {
        let context = coreDataStack.newBackgroundContext()
        await context.perform {
            _ = LabelBuilder().withId(id).withName(name).build(in: context)
        }
        try await coreDataStack.saveAsync(context: context)
    }

    private struct StoredMessage {
        let id: String
        let subject: String?
        let senderEmail: String?
        let bodyText: String?
        let isUnread: Bool
        let isFromMe: Bool
        let hasInboxLabel: Bool
        let hasStarredLabel: Bool
        /// The system labels the row holds: its flags, and UNREAD from `isUnread` (model 10).
        let systemLabelIDs: Set<String>
        /// The user labels the row is joined to.
        let userLabelIDs: Set<String>
        let conversationID: UUID?
        let conversationHasInbox: Bool?
    }

    /// The stored messages, oldest first, as the store holds them now.
    private func fetchMessages() throws -> [StoredMessage] {
        let context = coreDataStack.newBackgroundContext()
        return try context.performAndWait {
            let request = Message.fetchRequest()
            request.sortDescriptors = [NSSortDescriptor(key: "internalDate", ascending: true), NSSortDescriptor(key: "id", ascending: true)]
            return try context.fetch(request).map { message in
                StoredMessage(
                    id: message.id,
                    subject: message.subject,
                    senderEmail: message.senderEmail,
                    bodyText: message.bodyText,
                    isUnread: message.isUnread,
                    isFromMe: message.isFromMe,
                    hasInboxLabel: message.hasInboxLabel,
                    hasStarredLabel: message.hasStarredLabel,
                    systemLabelIDs: message.systemLabelIDs,
                    userLabelIDs: Set((message.labels ?? []).map(\.id)),
                    conversationID: message.conversation?.id,
                    conversationHasInbox: message.conversation?.hasInbox
                )
            }
        }
    }

    /// How many times the run asked Gmail for one message in one format.
    private func fetchCount(of id: String, format: String) -> Int {
        mailbox.requests.filter { $0.route == .getMessage(id: id) && $0.queryItems["format"] == format }.count
    }

    private func fetchAccountHistoryId() -> String? {
        let context = coreDataStack.newBackgroundContext()
        return context.performAndWait {
            let request = Account.fetchRequest()
            request.fetchLimit = 1
            return (try? context.fetch(request).first)?.historyId
        }
    }
}
