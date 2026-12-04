import CoreData
import XCTest
@testable import esc_chatmail

/// Fixtures, saves, and assertions go through a main-queue context from
/// `TestCoreDataStack.makeMainQueueViewContext()`, never `stack.viewContext`,
/// which is private-queue. The test bodies use it directly, so `@MainActor` on
/// the class is what puts those accesses on-queue; see that helper for what the
/// private-queue shape races.
///
/// `SyncReconciliation` works on the background context each test hands it, so
/// this moves only the seed fixtures.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class SyncReconciliationTests: XCTestCase {
    private var stack: TestCoreDataStack!

    override func setUpWithError() throws {
        try super.setUpWithError()
        stack = TestCoreDataStack()
        UserDefaults.standard.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        UserDefaults.standard.removeObject(forKey: SyncConfig.missedMessageReconciliationCursorKey)
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removeObject(forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        UserDefaults.standard.removeObject(forKey: SyncConfig.missedMessageReconciliationCursorKey)
        stack = nil
        try super.tearDownWithError()
    }

    func testCheckForMissedMessages_unsavedRowInTheRunsContext_isNotMissing() async throws {
        let api = MockGmailAPIClient()
        api.listMessagesResponse = MessagesListResponse(messages: [MessageListItem(id: "pending", threadId: "thread")], nextPageToken: nil, resultSizeEstimate: 1)
        let context = stack.makeMainQueueViewContext()
        MessageBuilder().withId("pending").withThreadId("thread").build(in: context)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
        let result = await sut.checkForMissedMessagesWithDiagnostics(in: context, installTimestamp: Date().addingTimeInterval(-86400).timeIntervalSince1970)
        XCTAssertEqual(result.missingIds, [])
    }

    func testDeferredMissedMessageIds_idTheRunInsertedUnsaved_isNotStillMissing() async throws {
        let suite = "SyncReconciliationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: MockGmailAPIClient()), defaults: defaults)
        sut.deferMissedMessageFetches(["pending"])
        let context = stack.makeMainQueueViewContext()
        MessageBuilder().withId("pending").withThreadId("thread").build(in: context)
        let result = await sut.deferredMissedMessageIds(in: context)
        XCTAssertEqual(result.deferred, ["pending"])
        XCTAssertEqual(result.stillMissing, [])
    }

    func testCheckForMissedMessages_pagesThroughRecentResults() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: "page-2",
                resultSizeEstimate: 120
            ),
            "page-2": MessagesListResponse(
                messages: (101...120).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: nil,
                resultSizeEstimate: 120
            )
        ]

        let seedContext = stack.makeMainQueueViewContext()
        for index in 1...119 {
            MessageBuilder()
                .withId("message-\(index)")
                .withThreadId("thread-\(index)")
                .build(in: seedContext)
        }
        try seedContext.save()

        UserDefaults.standard.set(
            Date().addingTimeInterval(-(3 * 60 * 60)).timeIntervalSince1970,
            forKey: SyncConfig.lastSuccessfulSyncTimeKey
        )

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )

        let missingIds = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
        ).missingIds

        XCTAssertEqual(missingIds, ["message-120"])
        XCTAssertEqual(mockAPI.listMessagesCallCount, 2)
    }

    /// A last-sync time stamped while the device clock was two hours ahead of Gmail's:
    /// the missed-message check must list from Gmail's time, not from a point Gmail has
    /// not reached, where it found nothing (architecture review, gap-wall-clock-time#1).
    ///
    /// Revert-check: pass the device's `Date()` again as reconciliation's `now` in
    /// `SyncReconciliation.checkForMissedMessagesWithDiagnostics`.
    func testCheckForMissedMessages_stampAheadOfGmail_listsFromGmailsTime() async throws {
        let suiteName = "SyncReconciliationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let mockAPI = MockGmailAPIClient()
        mockAPI.listMessagesResponse = MessagesListResponse(messages: [], nextPageToken: nil, resultSizeEstimate: 0)
        defaults.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            failureTracker: SyncFailureTracker(defaults: defaults),
            defaults: defaults,
            // No lead: only `conservativeNow()` can move the floor, so the revert fails.
            serverTime: FakeServerTimeSource(serverOffsetFromDevice: -2 * 3600, reportsLead: false)
        )

        _ = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(48 * 60 * 60)).timeIntervalSince1970
        )

        let query = try XCTUnwrap(mockAPI.listMessagesQueries.first ?? nil)
        let floor = try XCTUnwrap(
            query.range(of: "after:").flatMap { Int(query[$0.upperBound...].prefix { $0.isNumber }) },
            query
        )
        let gmailNow = Date().timeIntervalSince1970 - 2 * 3600
        XCTAssertLessThanOrEqual(TimeInterval(floor), gmailNow - SyncConfig.timestampBufferSeconds, query)
    }

    /// A last-sync time the device clock stamped while it was ahead, and that now has
    /// passed: the missed-message check lists from the lead earlier.
    ///
    /// Revert-check: pass no `deviceClockLead` from
    /// `SyncReconciliation.calculateReconciliationStartTime`.
    func testCheckForMissedMessages_passedStampWithTheClockAhead_listsTheLeadEarlier() async throws {
        let suiteName = "SyncReconciliationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let mockAPI = MockGmailAPIClient()
        mockAPI.listMessagesResponse = MessagesListResponse(messages: [], nextPageToken: nil, resultSizeEstimate: 0)
        let stamp = TimeInterval(Int(Date().timeIntervalSince1970 - 6 * 3600))
        defaults.set(stamp, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            failureTracker: SyncFailureTracker(defaults: defaults),
            defaults: defaults,
            serverTime: FakeServerTimeSource(serverOffsetFromDevice: -2 * 3600)
        )

        _ = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(48 * 60 * 60)).timeIntervalSince1970
        )

        let query = try XCTUnwrap(mockAPI.listMessagesQueries.first ?? nil)
        let floor = try XCTUnwrap(
            query.range(of: "after:").flatMap { Int(query[$0.upperBound...].prefix { $0.isNumber }) },
            query
        )
        XCTAssertLessThanOrEqual(TimeInterval(floor), stamp - 2 * 3600 - SyncConfig.timestampBufferSeconds, query)
    }

    /// Label reconciliation's day is Gmail's day where the device clock is ahead.
    ///
    /// Revert-check: `Date()` in place of `serverTime.conservativeNow()` for `oneDayAgo` in
    /// `SyncReconciliation.reconcileLabelStatesWithDiagnostics`.
    func testReconcileLabelStates_deviceClockAhead_listsGmailsLastDay() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.listMessagesResponse = MessagesListResponse(messages: [], nextPageToken: nil, resultSizeEstimate: 0)
        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            serverTime: FakeServerTimeSource(serverOffsetFromDevice: -2 * 3600)
        )

        _ = await sut.reconcileLabelStatesWithDiagnostics(
            in: stack.newBackgroundContext(),
            labelIds: [],
            modificationTransaction: nil
        )

        let query = try XCTUnwrap(mockAPI.listMessagesQueries.first ?? nil)
        let floor = try XCTUnwrap(
            query.range(of: "after:").flatMap { Int(query[$0.upperBound...].prefix { $0.isNumber }) },
            query
        )
        XCTAssertLessThanOrEqual(TimeInterval(floor), Date().timeIntervalSince1970 - 2 * 3600 - 86_400, query)
    }

    func testCheckForMissedMessagesWithDiagnosticsReportsCappedReconciliation() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: "page-2",
                resultSizeEstimate: 200
            )
        ]

        UserDefaults.standard.set(
            Date().timeIntervalSince1970,
            forKey: SyncConfig.lastSuccessfulSyncTimeKey
        )

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
        )

        XCTAssertEqual(result.missingIds.count, 100)
        XCTAssertEqual(result.diagnostics.missedMessageCandidatesChecked, 100)
        XCTAssertEqual(result.diagnostics.missedMessagesFound, 100)
        XCTAssertTrue(result.diagnostics.cappedReconciliation)
        XCTAssertEqual(result.diagnostics.cappedAtMessageCount, 100)
        XCTAssertEqual(mockAPI.listMessagesCallCount, 1)
    }

    func testCheckForMissedMessagesWithDiagnosticsResumesCappedWindowsAcrossRuns() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: "page-2",
                resultSizeEstimate: 250
            ),
            "page-2": MessagesListResponse(
                messages: (101...200).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: "page-3",
                resultSizeEstimate: 250
            ),
            "page-3": MessagesListResponse(
                messages: (201...250).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: nil,
                resultSizeEstimate: 250
            )
        ]

        UserDefaults.standard.set(
            Date().timeIntervalSince1970,
            forKey: SyncConfig.lastSuccessfulSyncTimeKey
        )

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )
        let installTimestamp = Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970

        let firstResult = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: installTimestamp
        )

        XCTAssertEqual(firstResult.missingIds, (1...100).map { "message-\($0)" })
        XCTAssertTrue(firstResult.diagnostics.cappedReconciliation)
        XCTAssertFalse(firstResult.diagnostics.resumedMissedMessageWindow)
        XCTAssertEqual(mockAPI.listMessagesCallCount, 1)
        XCTAssertNil(mockAPI.listMessagesLastPageToken)
        // As the run's commit does once its save has succeeded.
        sut.applyMissedMessageCursorUpdate(firstResult.cursorUpdate)

        try seedMessages(1...100)

        let secondResult = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: installTimestamp
        )

        XCTAssertEqual(secondResult.missingIds, (101...200).map { "message-\($0)" })
        XCTAssertTrue(secondResult.diagnostics.cappedReconciliation)
        XCTAssertTrue(secondResult.diagnostics.resumedMissedMessageWindow)
        XCTAssertEqual(secondResult.diagnostics.missedMessageCandidatesChecked, 200)
        XCTAssertEqual(mockAPI.listMessagesCallCount, 3)
        XCTAssertEqual(mockAPI.listMessagesLastPageToken, "page-2")
        sut.applyMissedMessageCursorUpdate(secondResult.cursorUpdate)

        try seedMessages(101...200)

        let thirdResult = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: installTimestamp
        )

        XCTAssertEqual(thirdResult.missingIds, (201...250).map { "message-\($0)" })
        XCTAssertFalse(thirdResult.diagnostics.cappedReconciliation)
        XCTAssertTrue(thirdResult.diagnostics.resumedMissedMessageWindow)
        XCTAssertEqual(thirdResult.diagnostics.missedMessageCandidatesChecked, 150)
        XCTAssertEqual(mockAPI.listMessagesCallCount, 5)
        XCTAssertEqual(mockAPI.listMessagesLastPageToken, "page-3")
    }

    func testCheckForMissedMessagesWithDiagnosticsIgnoresExpiredResumeCursor() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: "page-2",
                resultSizeEstimate: 150
            ),
            "page-2": MessagesListResponse(
                messages: (101...150).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: nil,
                resultSizeEstimate: 150
            )
        ]
        let staleStartedAt = Date()
            .addingTimeInterval(-SyncConfig.maxReconciliationWindow - 60)
            .timeIntervalSince1970
        let staleCursor = [
            "query": "after:0 -label:spam -label:drafts -label:trash",
            "pageToken": "page-2",
            "startedAt": staleStartedAt
        ] as [String: Any]
        let cursorData = try JSONSerialization.data(withJSONObject: staleCursor)
        UserDefaults.standard.set(cursorData, forKey: SyncConfig.missedMessageReconciliationCursorKey)

        UserDefaults.standard.set(
            Date().timeIntervalSince1970,
            forKey: SyncConfig.lastSuccessfulSyncTimeKey
        )

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
        )

        XCTAssertEqual(result.missingIds, (1...100).map { "message-\($0)" })
        XCTAssertTrue(result.diagnostics.cappedReconciliation)
        XCTAssertFalse(result.diagnostics.resumedMissedMessageWindow)
        XCTAssertEqual(mockAPI.listMessagesCallCount, 1)
        XCTAssertNil(mockAPI.listMessagesLastPageToken)
    }

    func testCheckForMissedMessagesWithDiagnosticsPreservesCurrentOverflowWhileResumingOldCursor() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "current-\($0)", threadId: "current-thread-\($0)") },
                nextPageToken: "current-page-2",
                resultSizeEstimate: 150
            ),
            "old-page-2": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "old-\($0)", threadId: "old-thread-\($0)") },
                nextPageToken: "old-page-3",
                resultSizeEstimate: 250
            )
        ]
        try setPersistedMissedMessageCursors([
            persistedCursor(query: "after:0 -label:spam -label:drafts -label:trash", pageToken: "old-page-2")
        ])

        UserDefaults.standard.set(
            Date().timeIntervalSince1970,
            forKey: SyncConfig.lastSuccessfulSyncTimeKey
        )

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
        )

        XCTAssertEqual(result.missingIds.count, 200)
        XCTAssertTrue(result.diagnostics.cappedReconciliation)
        XCTAssertTrue(result.diagnostics.resumedMissedMessageWindow)
        XCTAssertEqual(mockAPI.listMessagesCallCount, 2)
        sut.applyMissedMessageCursorUpdate(result.cursorUpdate)
        XCTAssertEqual(try persistedMissedMessageCursorTokens(), ["old-page-3", "current-page-2"])
    }

    /// A resumed listing whose stored page fails still answers what it listed before the
    /// failure, the window's newest page first: the run records the sync, so no later
    /// check lists that page again. The failed cursor is kept for a later check.
    ///
    /// Revert-check: answer `missingIds: []` in `checkForMissedMessagesWithDiagnostics`'
    /// `ResumeFailure` branch (as before the review): "current-1" is never fetched.
    func testCheckForMissedMessagesWithDiagnosticsKeepsResumeCursorOnTransientPageError() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: [MessageListItem(id: "current-1", threadId: "current-thread-1")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            )
        ]
        mockAPI.listMessagesErrorsByPageToken["old-page-2"] = APIError.rateLimited(retryAfter: nil)
        try setPersistedMissedMessageCursors([
            persistedCursor(query: "after:0 -label:spam -label:drafts -label:trash", pageToken: "old-page-2")
        ])

        UserDefaults.standard.set(
            Date().timeIntervalSince1970,
            forKey: SyncConfig.lastSuccessfulSyncTimeKey
        )

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
        )

        XCTAssertEqual(result.missingIds, ["current-1"])
        XCTAssertEqual(mockAPI.listMessagesCallCount, 2)
        sut.applyMissedMessageCursorUpdate(result.cursorUpdate)
        XCTAssertEqual(try persistedMissedMessageCursorTokens(), ["old-page-2"])
    }

    /// The pages listed before a later cursor's failure are answered too, the resumed
    /// earlier cursor's page with the newest.
    func testCheckForMissedMessagesWithDiagnosticsPreservesPriorResumeCursorOnLaterTransientPageError() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: [MessageListItem(id: "current-1", threadId: "current-thread-1")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            ),
            "old-a-page-2": MessagesListResponse(
                messages: [MessageListItem(id: "old-a-1", threadId: "old-a-thread-1")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            )
        ]
        mockAPI.listMessagesErrorsByPageToken["old-b-page-2"] = APIError.rateLimited(retryAfter: nil)
        try setPersistedMissedMessageCursors([
            persistedCursor(query: "after:0 -label:spam -label:drafts -label:trash", pageToken: "old-a-page-2"),
            persistedCursor(query: "after:1 -label:spam -label:drafts -label:trash", pageToken: "old-b-page-2")
        ])

        UserDefaults.standard.set(
            Date().timeIntervalSince1970,
            forKey: SyncConfig.lastSuccessfulSyncTimeKey
        )

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
        )

        XCTAssertEqual(result.missingIds, ["current-1", "old-a-1"])
        XCTAssertEqual(mockAPI.listMessagesCallCount, 3)
        sut.applyMissedMessageCursorUpdate(result.cursorUpdate)
        XCTAssertEqual(try persistedMissedMessageCursorTokens(), ["old-a-page-2", "old-b-page-2"])
    }

    /// A check writes no cursor itself: its update is for the run to apply once it has
    /// saved (`MissedMessageCursorUpdate`; architecture review 2026-11, sync-engine#6).
    ///
    /// Revert-check: writing the cursor in `SyncReconciliation.fetchRecentMessageIds`
    /// as it lists (the stored cursor is at page 2 before the update is applied).
    func testCheckForMissedMessages_cappedPage_writesNoCursorUntilTheUpdateIsApplied() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "message-\($0)", threadId: "thread-\($0)") },
                nextPageToken: "page-2",
                resultSizeEstimate: 200
            )
        ]
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
        )

        XCTAssertTrue(result.diagnostics.cappedReconciliation)
        XCTAssertNil(UserDefaults.standard.data(forKey: SyncConfig.missedMessageReconciliationCursorKey))
        sut.applyMissedMessageCursorUpdate(result.cursorUpdate)
        XCTAssertEqual(try persistedMissedMessageCursorTokens(), ["page-2"])
    }

    /// The newest page alone (an app refresh): one list call that resumes no stored
    /// cursor. Its next page is kept beside the stored cursor, for a later sync to list:
    /// the refresh records the sync, so that sync's check lists only from then on.
    ///
    /// Revert-check: `fetchNewestPageOnly` in
    /// `SyncReconciliation.checkForMissedMessagesWithDiagnostics` replaced by
    /// `fetchRecentMessageIds`: the stored cursor is resumed (a second call). Return
    /// `cursorUpdate: .unchanged` from `fetchNewestPageOnly`'s capped page (as before the
    /// review): "current-page-2" is not kept.
    func testCheckForMissedMessages_newestPageOnly_resumesNoCursorAndKeepsItsNextPage() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "current-\($0)", threadId: "current-thread-\($0)") },
                nextPageToken: "current-page-2",
                resultSizeEstimate: 300
            ),
            "old-page-2": MessagesListResponse(
                messages: [MessageListItem(id: "old-1", threadId: "old-thread-1")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            )
        ]
        try setPersistedMissedMessageCursors([
            persistedCursor(query: "after:0 -label:spam -label:drafts -label:trash", pageToken: "old-page-2")
        ])
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970,
            listsNewestPageOnly: true
        )

        XCTAssertEqual(result.missingIds, (1...100).map { "current-\($0)" })
        XCTAssertEqual(mockAPI.listMessagesCallCount, 1)
        XCTAssertEqual(
            try persistedMissedMessageCursorTokens(), ["old-page-2"],
            "Nothing is written until the run applies the update"
        )
        sut.applyMissedMessageCursorUpdate(result.cursorUpdate)
        XCTAssertEqual(try persistedMissedMessageCursorTokens(), ["old-page-2", "current-page-2"])
    }

    /// The refresh's next page is kept even beside a stored cursor of the same query: that
    /// one continues an earlier listing of the same window, which, while no sync recorded
    /// a new time, can stop short of this page's next, and the refresh records the sync.
    ///
    /// Revert-check: add the cursor in `fetchNewestPageOnly` only where no stored cursor has
    /// the query (as before the second review): "current-page-2" is not kept.
    func testCheckForMissedMessages_newestPageOnly_keepsItsNextPageBesideASameQueryCursor() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...100).map { MessageListItem(id: "current-\($0)", threadId: "current-thread-\($0)") },
                nextPageToken: "current-page-2",
                resultSizeEstimate: 300
            )
        ]
        UserDefaults.standard.set(Date().addingTimeInterval(-3600).timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))
        // The first check names the window's query; a stored cursor then continues it.
        _ = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970,
            listsNewestPageOnly: true
        )
        let query = try XCTUnwrap(mockAPI.listMessagesQueries.first ?? nil)
        try setPersistedMissedMessageCursors([persistedCursor(query: query, pageToken: "earlier-listing-page-4")])

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970,
            listsNewestPageOnly: true
        )

        XCTAssertEqual(mockAPI.listMessagesQueries.last ?? nil, query, "Positive control: the same window's query")
        sut.applyMissedMessageCursorUpdate(result.cursorUpdate)
        XCTAssertEqual(try persistedMissedMessageCursorTokens(), ["earlier-listing-page-4", "current-page-2"])
    }

    /// The newest page alone is one list call whatever it holds: a page of 50 IDs with a
    /// next one does not list again to fill the budget.
    ///
    /// Revert-check: list through `fetchMessageIdWindow` in `fetchNewestPageOnly` (a
    /// second call, at "second-page").
    func testCheckForMissedMessages_newestPageOnly_isOneListCall() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: (1...50).map { MessageListItem(id: "first-\($0)", threadId: "first-thread-\($0)") },
                nextPageToken: "second-page",
                resultSizeEstimate: 150
            ),
            "second-page": MessagesListResponse(
                messages: (1...50).map { MessageListItem(id: "second-\($0)", threadId: "second-thread-\($0)") },
                nextPageToken: nil,
                resultSizeEstimate: 50
            )
        ]
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970,
            listsNewestPageOnly: true
        )

        XCTAssertEqual(mockAPI.listMessagesCallCount, 1)
        XCTAssertEqual(result.missingIds.count, 50)
        sut.applyMissedMessageCursorUpdate(result.cursorUpdate)
        XCTAssertEqual(try persistedMissedMessageCursorTokens(), ["second-page"])
    }

    /// A newest page with nothing after it leaves the stored cursors as they are.
    func testCheckForMissedMessages_newestPageOnlyWithNoNextPage_changesNoCursor() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.paginatedListMessagesResponses = [
            "__first_page__": MessagesListResponse(
                messages: [MessageListItem(id: "only-1", threadId: "only-thread-1")],
                nextPageToken: nil,
                resultSizeEstimate: 1
            )
        ]
        try setPersistedMissedMessageCursors([
            persistedCursor(query: "after:0 -label:spam -label:drafts -label:trash", pageToken: "old-page-2")
        ])
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: SyncConfig.lastSuccessfulSyncTimeKey)
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))

        let result = await sut.checkForMissedMessagesWithDiagnostics(
            in: stack.newBackgroundContext(),
            installTimestamp: Date().addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970,
            listsNewestPageOnly: true
        )

        XCTAssertEqual(result.missingIds, ["only-1"])
        XCTAssertEqual(result.cursorUpdate, .unchanged)
    }

    func testReconcileLabelStates_matchingRowsNeedNoGetsAndDisagreementNeedsOne() async throws {
        let mockAPI = MockGmailAPIClient()
        let ids = (0..<30).map { "row-\($0)" }
        mockAPI.setMessageList(ids + ["unstored"])
        let seedContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder.simple(in: seedContext)
        for id in ids {
            _ = MessageBuilder().withId(id).read().inConversation(conversation).build(in: seedContext)
        }
        try seedContext.save()
        mockAPI.listMessagesResponder = { query in
            guard query.hasPrefix("in:inbox ") || query.hasPrefix("is:unread ") else { return nil }
            return MessagesListResponse(messages: [], nextPageToken: nil, resultSizeEstimate: 0)
        }
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))
        let context = stack.newBackgroundContext()
        let first = await sut.reconcileLabelStatesWithDiagnostics(in: context, labelIds: [], modificationTransaction: nil)
        XCTAssertEqual(first.outcome, .completed)
        XCTAssertEqual(mockAPI.listMessagesCallCount, 3)
        XCTAssertEqual(mockAPI.getMessageCallCount, 0)

        mockAPI.addMessage(GmailMessageBuilder().withId(ids[0]).withLabels([]).build())
        mockAPI.listMessagesResponder = { query in
            guard query.hasPrefix("in:inbox ") || query.hasPrefix("is:unread ") else { return nil }
            let listed = query.hasPrefix("in:inbox ") ? [ids[0]] : []
            return MessagesListResponse(messages: listed.map { MessageListItem(id: $0, threadId: "t-\($0)") }, nextPageToken: nil, resultSizeEstimate: listed.count)
        }
        let second = await sut.reconcileLabelStatesWithDiagnostics(in: context, labelIds: [], modificationTransaction: nil)
        XCTAssertEqual(second.outcome, .completed)
        XCTAssertEqual(mockAPI.getMessageCalledIds, [ids[0]])
        XCTAssertEqual(mockAPI.getMessageCalledFormats, ["minimal"])
        let inbox = try await context.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", ids[0])
            return try context.fetch(request).first!.hasInboxLabel
        }
        XCTAssertFalse(inbox, "A listing alone cannot change the stored row")
    }

    func testLabelListingFailureLeavesThePassIncomplete() async throws {
        for prefix in ["after:", "in:inbox ", "is:unread "] {
            let api = MockGmailAPIClient()
            api.setMessageList(["row"])
            api.listMessagesResponder = { query in
                if query.hasPrefix(prefix) { throw APIError.serverError(503) }
                return nil
            }
            let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
            let result = try await sut.reconcileLabelStatesThrowing(
                in: stack.newBackgroundContext(), labelIds: [], modificationTransaction: nil
            )
            XCTAssertEqual(result.outcome, .incomplete, prefix)
            XCTAssertEqual(api.getMessageCallCount, 0, prefix)
        }
    }

    func testAccountFailureInComparisonListingWinsOverTransientBaseFailure() async throws {
        let api = MockGmailAPIClient()
        api.listMessagesResponder = { query in
            if query.hasPrefix("after:") { throw APIError.serverError(503) }
            if query.hasPrefix("in:inbox ") { throw APIError.authenticationError }
            return nil
        }
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
        do {
            _ = try await sut.reconcileLabelStatesThrowing(
                in: stack.newBackgroundContext(), labelIds: [], modificationTransaction: nil
            )
            XCTFail("The account failed in another concurrent listing")
        } catch APIError.authenticationError {
            XCTAssertEqual(api.getMessageCallCount, 0)
        }
    }

    func testUndecodableAndDeletedAnswersLeaveTheRowsUntouched() async throws {
        let api = MockGmailAPIClient()
        let ids = ["deleted", "malformed"]
        api.setMessageList(ids)
        api.getMessageErrors[ids[0]] = APIError.notFound(ids[0])
        api.getMessageErrors[ids[1]] = APIError.decodingError(CocoaError(.coderReadCorrupt))
        let seed = stack.makeMainQueueViewContext()
        for id in ids { _ = MessageBuilder().withId(id).read().build(in: seed) }
        try seed.save()
        let context = stack.newBackgroundContext()
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
        let result = try await sut.reconcileLabelStatesThrowing(in: context, labelIds: [], modificationTransaction: nil)
        XCTAssertEqual(result.outcome, .completed)
        XCTAssertEqual(result.diagnostics.skippedChecks, 2)
        XCTAssertEqual(Set(api.getMessageCalledIds), Set(ids))
        let changed = await context.perform { context.hasChanges }
        XCTAssertFalse(changed)
    }

    func testPendingArchiveQueuedDuringMinimalGETProtectsLocalInboxAtApply() async throws {
        let api = MockGmailAPIClient()
        let id = "pending-archive"
        api.setMessageList([id])
        let seed = stack.makeMainQueueViewContext()
        _ = MessageBuilder().withId(id).read().build(in: seed)
        try seed.save()
        let context = stack.newBackgroundContext()
        let actionContext = stack.newBackgroundContext()
        api.getMessageOperation = { id, _ in
            try await actionContext.perform {
                _ = PendingActionBuilder().archive().forMessage(id).withStatus("pending").build(in: actionContext)
                try actionContext.save()
            }
            return GmailMessageBuilder().withId(id).withLabels(["INBOX", "UNREAD"]).build()
        }
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
        let result = try await sut.reconcileLabelStatesThrowing(in: context, labelIds: [], modificationTransaction: nil)
        XCTAssertEqual(api.getMessageCalledIds, [id])
        XCTAssertEqual(result.diagnostics.skippedChecks, 1)
        let flags = try await context.perform {
            let row = try XCTUnwrap(context.fetch(Message.fetchRequest()).first)
            return [row.hasInboxLabel, row.isUnread]
        }
        XCTAssertEqual(flags, [false, false])
    }

    func testNewerUnsavedDuplicateWinsOverAnOlderStoredRow() async throws {
        let api = MockGmailAPIClient()
        let id = "duplicate"
        api.setMessageList([id])
        let seed = stack.makeMainQueueViewContext()
        _ = MessageBuilder().withId(id).withDate(Date(timeIntervalSince1970: 1)).read().build(in: seed)
        try seed.save()
        // The uniqueness constraint resolves at save. A held run can still contain both candidates.
        let context = stack.newBackgroundContext()
        await context.perform {
            let latest = MessageBuilder().withId(id).withDate(Date(timeIntervalSince1970: 2)).unread().build(in: context)
            latest.setSystemLabel(.inbox, present: true)
        }
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
        let result = try await sut.reconcileLabelStatesThrowing(in: context, labelIds: [], modificationTransaction: nil)
        XCTAssertEqual(result.outcome, .completed)
        XCTAssertEqual(api.getMessageCallCount, 0)
    }

    func testFailedLocalLabelProjectionLeavesThePassIncompleteWithoutGETs() async throws {
        let api = MockGmailAPIClient()
        api.setMessageList(["recent"])
        let failing = EntityFetchFailingContext(
            failingEntityName: "Message", coordinator: stack.persistentContainer.persistentStoreCoordinator
        )
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
        let result = try await sut.reconcileLabelStatesThrowing(in: failing, labelIds: [], modificationTransaction: nil)
        XCTAssertEqual(result.outcome, .incomplete)
        XCTAssertEqual(api.getMessageCallCount, 0)
    }

    func testDetachedStoreLeavesLabelPassIncompleteWithoutGETs() async throws {
        let api = MockGmailAPIClient()
        api.setMessageList(["recent"])
        let detached = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        detached.persistentStoreCoordinator = NSPersistentStoreCoordinator(
            managedObjectModel: stack.persistentContainer.managedObjectModel
        )
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
        let result = try await sut.reconcileLabelStatesThrowing(in: detached, labelIds: [], modificationTransaction: nil)
        XCTAssertEqual(result.outcome, .incomplete)
        XCTAssertEqual(api.getMessageCallCount, 0)
    }

    func testMatchingSQLiteRowsStayUnregistered() async throws {
        let sqlite = TestCoreDataStack(storeKind: .sqlite)
        let api = MockGmailAPIClient()
        let ids = (0..<30).map { "matching-\($0)" }
        let seed = sqlite.makeMainQueueViewContext()
        for id in ids { _ = MessageBuilder().withId(id).read().build(in: seed) }
        try seed.save()
        api.setMessageList(ids)
        api.listMessagesResponder = { query in
            guard !query.hasPrefix("after:") else { return nil }
            return MessagesListResponse(messages: [], nextPageToken: nil, resultSizeEstimate: 0)
        }
        let context = sqlite.newBackgroundContext()
        await context.perform { context.retainsRegisteredObjects = true }
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: api))
        let result = try await sut.reconcileLabelStatesThrowing(in: context, labelIds: [], modificationTransaction: nil)
        let registered = await context.perform { context.registeredObjects.filter { $0 is Message }.count }
        XCTAssertEqual(result.outcome, .completed)
        XCTAssertEqual(api.getMessageCallCount, 0)
        XCTAssertEqual(registered, 0)
    }

    func testReconcileLabelStates_accountFailureStopsBeforeNextChunk() async throws {
        let mockAPI = MockGmailAPIClient()
        let ids = (0..<25).map { "abort-\($0)" }
        mockAPI.setMessageList(ids)
        for id in ids { mockAPI.getMessageErrors[id] = APIError.authenticationError }
        let seedContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder.simple(in: seedContext)
        for id in ids {
            _ = MessageBuilder().withId(id).read().inConversation(conversation).build(in: seedContext)
        }
        try seedContext.save()
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))
        do {
            _ = try await sut.reconcileLabelStatesThrowing(in: stack.newBackgroundContext(), labelIds: [], modificationTransaction: nil)
            XCTFail("Account failure must abort the run")
        } catch APIError.authenticationError {
            XCTAssertLessThanOrEqual(mockAPI.getMessageCallCount, 10)
            XCTAssertGreaterThan(mockAPI.getMessageCallCount, 0)
        }
    }

    func testMissedMessageCheck_propagatesAccountFailure() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.listMessagesError = APIError.authenticationError
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))
        do {
            _ = try await sut.checkForMissedMessagesThrowing(in: stack.newBackgroundContext(), installTimestamp: Date().timeIntervalSince1970)
            XCTFail("Account failure must abort the run")
        } catch APIError.authenticationError {
            XCTAssertEqual(mockAPI.listMessagesCallCount, 1)
        }
    }

    func testReconcileLabelStates_fetchesMetadataThroughInjectedClient() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setMessageList(["message-needs-inbox"])
        mockAPI.addMessage(
            GmailMessageBuilder()
                .withId("message-needs-inbox")
                .withLabels(["INBOX", "UNREAD"])
                .build()
        )

        let seedContext = stack.makeMainQueueViewContext()
        _ = LabelBuilder.inboxLabel(in: seedContext)
        let conversation = ConversationBuilder.simple(in: seedContext)
        MessageBuilder()
            .withId("message-needs-inbox")
            .withThreadId("thread-needs-inbox")
            .read()
            .inConversation(conversation)
            .build(in: seedContext)
        try seedContext.save()

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )
        let reconcileContext = stack.newBackgroundContext()

        let result = await sut.reconcileLabelStatesWithDiagnostics(
            in: reconcileContext,
            labelIds: ["INBOX"],
            modificationTransaction: nil
        )

        let reconciledState = try await reconcileContext.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "message-needs-inbox")
            request.fetchLimit = 1

            let message = try XCTUnwrap(reconcileContext.fetch(request).first)
            let labelIds = message.storedLabelIDs
            return (isUnread: message.isUnread, labelIds: labelIds)
        }

        XCTAssertEqual(mockAPI.listMessagesCallCount, 3)
        XCTAssertEqual(mockAPI.getMessageCallCount, 1)
        XCTAssertEqual(mockAPI.getMessageCalledIds, ["message-needs-inbox"])
        XCTAssertEqual(mockAPI.getMessageCalledFormats, ["minimal"])
        XCTAssertEqual(result.outcome, .completed)
        XCTAssertTrue(reconciledState.isUnread)
        XCTAssertTrue(reconciledState.labelIds.contains("INBOX"))
    }

    func testReconcileLabelStatesWithDiagnosticsReportsMetadataFailuresAndDrift() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setMessageList(["message-needs-inbox", "message-metadata-fails"])
        mockAPI.addMessage(
            GmailMessageBuilder()
                .withId("message-needs-inbox")
                .withLabels(["INBOX", "UNREAD"])
                .build()
        )
        mockAPI.getMessageErrors["message-metadata-fails"] = APIError.serverError(500)

        let seedContext = stack.makeMainQueueViewContext()
        _ = LabelBuilder.inboxLabel(in: seedContext)
        let conversation = ConversationBuilder.simple(in: seedContext)
        MessageBuilder()
            .withId("message-needs-inbox")
            .withThreadId("thread-needs-inbox")
            .read()
            .inConversation(conversation)
            .build(in: seedContext)
        _ = MessageBuilder().withId("message-metadata-fails").read().inConversation(conversation).build(in: seedContext)
        try seedContext.save()

        let sut = SyncReconciliation(
            messageFetcher: MessageFetcher(apiClient: mockAPI)
        )
        let reconcileContext = stack.newBackgroundContext()

        let result = await sut.reconcileLabelStatesWithDiagnostics(
            in: reconcileContext,
            labelIds: ["INBOX"],
            modificationTransaction: nil
        )

        let reconciledState = try await reconcileContext.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "message-needs-inbox")
            request.fetchLimit = 1

            let message = try XCTUnwrap(reconcileContext.fetch(request).first)
            let labelIds = message.storedLabelIDs
            return (isUnread: message.isUnread, labelIds: labelIds)
        }

        XCTAssertEqual(mockAPI.getMessageCallCount, 2)
        XCTAssertEqual(result.outcome, .incomplete)
        XCTAssertEqual(result.diagnostics.labelMessagesChecked, 2)
        XCTAssertEqual(result.diagnostics.metadataFetchFailures, 1)
        XCTAssertEqual(result.diagnostics.driftFound, 1)
        XCTAssertEqual(result.diagnostics.driftRepaired, 1)
        XCTAssertTrue(reconciledState.isUnread)
        XCTAssertTrue(reconciledState.labelIds.contains("INBOX"))
    }

    // The review's pinning test (outbound-and-actions#4, background-energy#3):
    // a message archived and read locally two hours ago, its action still
    // queued, and Gmail still saying INBOX and UNREAD. The 30-minute marker
    // has lapsed; the live action keeps it as the user left it.
    // Revert-check: fails if `SyncReconciliation.processReconciliationMismatches`
    // stops skipping a message a live pending action names.
    func testReconcileLabelStates_liveQueuedActionKeepsALapsedLocalChange() async throws {
        let (state, outcome) = try await reconcileQueuedArchive(actionStatus: "failed")

        XCTAssertEqual(outcome, .completed)
        XCTAssertFalse(state.labelIds.contains("INBOX"), "The queued archive stays")
        XCTAssertFalse(state.isUnread, "The queued read stays")
    }

    func testReconcileLabelStates_abandonedActionNoLongerShieldsTheMessage() async throws {
        let (state, _) = try await reconcileQueuedArchive(actionStatus: "abandoned")

        XCTAssertTrue(state.labelIds.contains("INBOX"), "Gmail's state returns once the action gave up")
        XCTAssertTrue(state.isUnread)
    }

    // Revert-check: fails if `PendingActionTargets.liveTargetMessageIDs`
    // stops leaving out star and unstar: a queued star would stop INBOX and
    // UNREAD drift being repaired.
    func testReconcileLabelStates_queuedStarDoesNotBlockInboxRepair() async throws {
        let (state, _) = try await reconcileQueuedArchive(actionStatus: "pending", actionsAreStars: true)

        XCTAssertTrue(state.labelIds.contains("INBOX"))
        XCTAssertTrue(state.isUnread)
    }

    private func reconcileQueuedArchive(
        actionStatus: String,
        actionsAreStars: Bool = false
    ) async throws -> (state: (isUnread: Bool, labelIds: Set<String>), outcome: LabelReconciliationOutcome) {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setMessageList(["queued-archive"])
        mockAPI.addMessage(
            GmailMessageBuilder().withId("queued-archive").withLabels(["INBOX", "UNREAD"]).build()
        )

        let seedContext = stack.makeMainQueueViewContext()
        _ = LabelBuilder.inboxLabel(in: seedContext)
        let conversation = ConversationBuilder.simple(in: seedContext)
        let message = MessageBuilder()
            .withId("queued-archive")
            .withThreadId("thread-queued-archive")
            .read()
            .inConversation(conversation)
            .build(in: seedContext)
        message.localModifiedAt = Date().addingTimeInterval(-2 * 60 * 60)
        _ = (actionsAreStars ? PendingActionBuilder().withActionType("star") : PendingActionBuilder().archive())
            .forMessage("queued-archive")
            .withStatus(actionStatus)
            .createdAt(Date().addingTimeInterval(-2 * 60 * 60))
            .build(in: seedContext)
        _ = (actionsAreStars ? PendingActionBuilder().withActionType("unstar") : PendingActionBuilder().markAsRead())
            .forMessage("queued-archive")
            .withStatus(actionStatus)
            .createdAt(Date().addingTimeInterval(-2 * 60 * 60))
            .build(in: seedContext)
        try seedContext.save()

        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))
        let reconcileContext = stack.newBackgroundContext()
        let result = await sut.reconcileLabelStatesWithDiagnostics(
            in: reconcileContext,
            labelIds: ["INBOX"],
            modificationTransaction: nil
        )
        let state = try await reconcileContext.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "queued-archive")
            request.fetchLimit = 1
            let message = try XCTUnwrap(reconcileContext.fetch(request).first)
            return (isUnread: message.isUnread, labelIds: message.storedLabelIDs)
        }
        return (state, result.outcome)
    }

    /// INBOX is a flag (model 10, `SystemLabel`), and a converted store has
    /// no INBOX label row: the repair needs none. Until model 10 a store
    /// without the row could not put INBOX back, and the pass was incomplete.
    ///
    /// Revert-check: giving up on a missing INBOX row in
    /// `SyncReconciliation.processReconciliationMismatches` (as before model
    /// 10) leaves the message out of the inbox and the pass incomplete.
    func testReconcileLabelStatesWithDiagnostics_withNoInboxLabelRow_repairsTheFlag() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setMessageList(["message-needs-inbox"])
        mockAPI.addMessage(
            GmailMessageBuilder()
                .withId("message-needs-inbox")
                .withLabels(["INBOX"])
                .build()
        )

        let seedContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder.simple(in: seedContext)
        MessageBuilder()
            .withId("message-needs-inbox")
            .withThreadId("thread-needs-inbox")
            .inConversation(conversation)
            .build(in: seedContext)
        try seedContext.save()

        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))
        let reconcileContext = stack.newBackgroundContext()
        let result = await sut.reconcileLabelStatesWithDiagnostics(
            in: reconcileContext,
            labelIds: [],
            modificationTransaction: nil
        )

        let hasInbox = try await reconcileContext.perform {
            let request = Message.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", "message-needs-inbox")
            request.fetchLimit = 1
            let message = try XCTUnwrap(reconcileContext.fetch(request).first)
            return message.hasInboxLabel
        }

        XCTAssertEqual(result.outcome, .completed)
        XCTAssertEqual(result.diagnostics.driftFound, 1)
        XCTAssertEqual(result.diagnostics.driftRepaired, 1)
        XCTAssertEqual(result.diagnostics.skippedChecks, 0)
        XCTAssertTrue(hasInbox)
    }

    func testReconcileLabelStatesWithDiagnosticsCompletesAfterSuccessfulEmptyList() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setMessageList([])
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))

        let result = await sut.reconcileLabelStatesWithDiagnostics(
            in: stack.newBackgroundContext(),
            labelIds: ["INBOX"],
            modificationTransaction: nil
        )

        XCTAssertEqual(result.outcome, .completed)
        XCTAssertEqual(result.diagnostics, SyncReconciliationDiagnostics())
    }

    func testReconcileLabelStatesWithDiagnosticsIsIncompleteWhenListRequestFails() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.listMessagesError = APIError.serverError(500)
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))

        let result = await sut.reconcileLabelStatesWithDiagnostics(
            in: stack.newBackgroundContext(),
            labelIds: ["INBOX"],
            modificationTransaction: nil
        )

        XCTAssertEqual(result.outcome, .incomplete)
        XCTAssertGreaterThanOrEqual(mockAPI.listMessagesCallCount, 1)
        XCTAssertLessThanOrEqual(mockAPI.listMessagesCallCount, 3)
    }

    func testReconcileLabelStatesWithDiagnosticsIsIncompleteWhenAllMetadataRequestsFail() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setMessageList(["message-1", "message-2"])
        mockAPI.getMessageErrors = [
            "message-1": APIError.serverError(500),
            "message-2": APIError.serverError(500)
        ]
        let seedContext = stack.makeMainQueueViewContext()
        let conversation = ConversationBuilder.simple(in: seedContext)
        for id in ["message-1", "message-2"] {
            _ = MessageBuilder().withId(id).read().inConversation(conversation).build(in: seedContext)
        }
        try seedContext.save()
        let sut = SyncReconciliation(messageFetcher: MessageFetcher(apiClient: mockAPI))

        let result = await sut.reconcileLabelStatesWithDiagnostics(
            in: stack.newBackgroundContext(),
            labelIds: ["INBOX"],
            modificationTransaction: nil
        )

        XCTAssertEqual(result.outcome, .incomplete)
        XCTAssertEqual(result.diagnostics.metadataFetchFailures, 2)
    }

    func testReconciliationPhaseReportsLabelsNotRequestedWhenSkipped() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setMessageList([])
        let messageFetcher = MessageFetcher(apiClient: mockAPI)
        let phase = ReconciliationPhase(
            reconciliation: SyncReconciliation(messageFetcher: messageFetcher),
            messageFetcher: messageFetcher,
            messagePersister: MessagePersister()
        )
        let context = SyncPhaseContext(
            coreDataContext: stack.newBackgroundContext(),
            labelIds: [],
            myAliases: [],
            syncStartTime: Date(),
            progressHandler: { _, _ in },
            failureTracker: .shared
        )

        let result = try await phase.execute(
            input: ReconciliationInput(skipLabelReconciliation: true),
            context: context
        )

        XCTAssertEqual(result.labelOutcome, .notRequested)
        XCTAssertEqual(mockAPI.listMessagesCallCount, 1)
    }

    private func seedMessages(_ range: ClosedRange<Int>) throws {
        let seedContext = stack.makeMainQueueViewContext()
        for index in range {
            MessageBuilder()
                .withId("message-\(index)")
                .withThreadId("thread-\(index)")
                .build(in: seedContext)
        }
        try seedContext.save()
    }

    private func persistedCursor(query: String, pageToken: String) -> [String: Any] {
        [
            "query": query,
            "pageToken": pageToken,
            "startedAt": Date().timeIntervalSince1970
        ]
    }

    private func setPersistedMissedMessageCursors(_ cursors: [[String: Any]]) throws {
        let json: Any = cursors.count == 1 ? cursors[0] : cursors
        let data = try JSONSerialization.data(withJSONObject: json)
        UserDefaults.standard.set(data, forKey: SyncConfig.missedMessageReconciliationCursorKey)
    }

    private func persistedMissedMessageCursorTokens() throws -> [String] {
        guard let data = UserDefaults.standard.data(forKey: SyncConfig.missedMessageReconciliationCursorKey) else {
            return []
        }

        let json = try JSONSerialization.jsonObject(with: data)
        if let cursors = json as? [[String: Any]] {
            return cursors.compactMap { $0["pageToken"] as? String }
        }
        if let cursor = json as? [String: Any],
           let pageToken = cursor["pageToken"] as? String {
            return [pageToken]
        }
        return []
    }
}
