import XCTest
@testable import esc_chatmail

final class HistoryCollectionPhaseIntegrationTests: XCTestCase {
    private var defaultsSuiteName: String!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "HistoryCollectionPhaseIntegrationTests.\(UUID().uuidString)"
    }

    override func tearDown() {
        if let defaultsSuiteName {
            let defaults = UserDefaults(suiteName: defaultsSuiteName)
            defaults?.removePersistentDomain(forName: defaultsSuiteName)
        }
        defaultsSuiteName = nil
        super.tearDown()
    }

    func testExecute_returnsTruncatedResultWhenHistoryPaginationExceedsLimit() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setHistoryResponsesByPageToken(makeTruncatedHistoryPages(pageCount: 50))

        let messageFetcher = MessageFetcher(apiClient: mockAPI)
        let historyProcessor = HistoryProcessor()
        let phase = HistoryCollectionPhase(
            messageFetcher: messageFetcher,
            historyProcessor: historyProcessor
        )

        let context = makePhaseContext()
        let startingHistoryId = "1000"
        let result = try await phase.execute(
            input: HistoryCollectionRequest(startHistoryId: startingHistoryId, pageToken: nil),
            context: context
        )

        XCTAssertTrue(result.wasTruncated)
        XCTAssertEqual(result.latestHistoryId, "4009")
        XCTAssertEqual(result.nextPageToken, "p10")
        XCTAssertEqual(result.records.count, SyncConfig.maxHistoryPagesPerForegroundSlice)
        XCTAssertEqual(result.newMessageIds.count, SyncConfig.maxHistoryPagesPerForegroundSlice)
        XCTAssertEqual(mockAPI.listHistoryCallCount, SyncConfig.maxHistoryPagesPerForegroundSlice)
        XCTAssertEqual(mockAPI.listHistoryLastMaxResults, SyncConfig.maxHistoryResultsPerRequest)
    }

    /// New IDs keep history order, each once, across pages: a `Set` handed them out in hash
    /// order, and the fetch phase's 50-ID chunks then picked a conversation epoch by hash order
    /// (architecture review 2026-11, sync-persist-path#5). Sixty IDs in an order no `Set` keeps,
    /// with one repeated on the second page. The slice ends at its last page.
    ///
    /// Revert-check: collecting into a `Set` again (`formUnion`, `Array(set)`) fails this, at the
    /// return after the loop.
    func testExecute_newMessageIds_keepHistoryOrderAcrossPages_eachOnce() async throws {
        let pages = OrderedHistoryPages()
        let result = try await executeOverOrderedPages(
            pages,
            secondPageNextToken: nil,
            maxHistoryPages: SyncConfig.maxHistoryPagesPerForegroundSlice
        )

        XCTAssertNil(result.nextPageToken, "Precondition: the slice ended at its last page")
        XCTAssertEqual(result.newMessageIds, pages.expectedIDs)
        XCTAssertEqual(result.newMessageIds.count, Set(pages.firstPage + pages.secondPage).count)
    }

    /// The same pages, the slice cut at the page limit with a next token still to take: the
    /// phase's other return, the one a truncated slice takes.
    ///
    /// Revert-check: handing the page limit's `HistoryCollectionResult` its IDs through a `Set`
    /// (`Array(Set(allNewMessageIds))`) fails this and not the test above, whose slice ends at
    /// its last page.
    func testExecute_newMessageIds_atThePageLimit_keepHistoryOrderAcrossPages_eachOnce() async throws {
        let pages = OrderedHistoryPages()
        let result = try await executeOverOrderedPages(pages, secondPageNextToken: "p2", maxHistoryPages: 2)

        XCTAssertEqual(result.nextPageToken, "p2", "Precondition: the slice stopped at the page limit")
        XCTAssertEqual(result.newMessageIds, pages.expectedIDs)
    }

    func testExecute_excludesDeletionAcrossPages() async throws {
        let result = try await executeWithDeletion(nextToken: nil)
        XCTAssertEqual(result.newMessageIds, ["a", "b", "c"])
        XCTAssertEqual(result.records.map(\.id), ["h1", "h2"])
        XCTAssertEqual(result.latestHistoryId, "5001")
        XCTAssertNil(result.nextPageToken)
    }

    func testExecute_excludesDeletionAtPageLimit() async throws {
        let result = try await executeWithDeletion(nextToken: "p2")
        XCTAssertEqual(result.newMessageIds, ["a", "b", "c"])
        XCTAssertEqual(result.records.map(\.id), ["h1", "h2"])
        XCTAssertEqual(result.latestHistoryId, "5001")
        XCTAssertEqual(result.nextPageToken, "p2")
    }

    private func executeWithDeletion(nextToken: String?) async throws -> HistoryCollectionResult {
        let pages = OrderedHistoryPages()
        let first = pages.record(["a", "x", "b"], id: "h1")
        let added = pages.record(["c"], id: "unused")
        let second = HistoryRecord(
            id: "h2", messages: nil, messagesAdded: added.messagesAdded,
            messagesDeleted: [HistoryMessageDeleted(message: MessageListItem(id: "x", threadId: nil))],
            labelsAdded: nil, labelsRemoved: nil
        )
        let api = MockGmailAPIClient()
        api.setHistoryResponsesByPageToken([
            (pageToken: nil, response: HistoryResponse(history: [first], nextPageToken: "p1", historyId: "5000")),
            (pageToken: "p1", response: HistoryResponse(history: [second], nextPageToken: nextToken, historyId: "5001"))
        ])
        let phase = HistoryCollectionPhase(messageFetcher: MessageFetcher(apiClient: api), historyProcessor: HistoryProcessor(), maxHistoryPages: 2)
        return try await phase.execute(input: HistoryCollectionRequest(startHistoryId: "1000", pageToken: nil), context: makePhaseContext())
    }

    /// The phase runs off the main actor, and its progress writes `SyncUIState`, main-actor state:
    /// the handler and `reportProgress` are main-actor, so every report lands on the main thread
    /// (architecture review 2026-11, concurrency-model#6).
    ///
    /// HONEST SCOPE: the guarantee is the compiler's (a phase must `await` the main-actor
    /// `reportProgress`); no single-line mutation reverts it and still compiles, because the
    /// `await`s would then warn. This pins where the reports land when the phase is run from a
    /// detached task.
    func testExecute_fromADetachedTask_reportsProgressOnTheMainThread() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setHistoryResponsesByPageToken(makeTruncatedHistoryPages(pageCount: 2))
        let phase = HistoryCollectionPhase(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            historyProcessor: HistoryProcessor(),
            maxHistoryPages: 2
        )
        let reports = ProgressThreadLog()
        let context = makePhaseContext(progressHandler: { _, _ in
            reports.record(onMainThread: Thread.isMainThread)
        })

        _ = try await Task.detached {
            try await phase.execute(
                input: HistoryCollectionRequest(startHistoryId: "1000", pageToken: nil),
                context: context
            )
        }.value

        XCTAssertFalse(reports.entries.isEmpty, "Precondition: the phase reported progress")
        XCTAssertEqual(Set(reports.entries), [true])
    }

    func testExecute_propagatesHistoryIdExpiredForRecoveryHandling() async {
        let mockAPI = MockGmailAPIClient()
        mockAPI.listHistoryError = APIError.historyIdExpired

        let messageFetcher = MessageFetcher(apiClient: mockAPI)
        let historyProcessor = HistoryProcessor()
        let phase = HistoryCollectionPhase(
            messageFetcher: messageFetcher,
            historyProcessor: historyProcessor
        )

        do {
            _ = try await phase.execute(
                input: HistoryCollectionRequest(startHistoryId: "start", pageToken: nil),
                context: makePhaseContext()
            )
            XCTFail("Expected historyIdExpired error")
        } catch let error as APIError {
            if case .historyIdExpired = error {
                XCTAssertEqual(mockAPI.listHistoryCallCount, 1)
            } else {
                XCTFail("Expected historyIdExpired but got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testExecute_keepsDeletionOnlyHistoryRecordsForLaterProcessing() async throws {
        let mockAPI = MockGmailAPIClient()
        let deletedRecord = HistoryRecord(
            id: "history-delete",
            messages: nil,
            messagesAdded: nil,
            messagesDeleted: [HistoryMessageDeleted(message: MessageListItem(id: "deleted-message", threadId: nil))],
            labelsAdded: nil,
            labelsRemoved: nil
        )
        mockAPI.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [deletedRecord],
                    nextPageToken: nil,
                    historyId: "1001"
                )
            )
        ])

        let phase = HistoryCollectionPhase(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            historyProcessor: HistoryProcessor()
        )

        let result = try await phase.execute(
            input: HistoryCollectionRequest(startHistoryId: "1000", pageToken: nil),
            context: makePhaseContext()
        )

        XCTAssertEqual(result.records.map(\.id), ["history-delete"])
        XCTAssertTrue(result.newMessageIds.isEmpty)
        XCTAssertEqual(result.latestHistoryId, "1001")
        XCTAssertFalse(result.wasTruncated)
        XCTAssertNil(result.nextPageToken)
    }

    func testExecute_fetchesOnlyMatchingExcludedRemoteSendEcho() async throws {
        let matchingRemoteID = "remote-trashed-send"
        let unrelatedTrashID = "unrelated-trash"
        let matchingMessage = GmailMessage(
            id: matchingRemoteID,
            threadId: "remote-thread",
            labelIds: ["SENT", "TRASH"],
            snippet: nil,
            historyId: nil,
            internalDate: nil,
            payload: nil,
            sizeEstimate: nil
        )
        let unrelatedMessage = GmailMessage(
            id: unrelatedTrashID,
            threadId: "unrelated-thread",
            labelIds: ["TRASH"],
            snippet: nil,
            historyId: nil,
            internalDate: nil,
            payload: nil,
            sizeEstimate: nil
        )
        let historyRecord = HistoryRecord(
            id: "history-excluded-send-echo",
            messages: nil,
            messagesAdded: [
                HistoryMessageAdded(message: matchingMessage),
                HistoryMessageAdded(message: unrelatedMessage)
            ],
            messagesDeleted: nil,
            labelsAdded: nil,
            labelsRemoved: nil
        )
        let mockAPI = MockGmailAPIClient()
        mockAPI.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [historyRecord],
                    nextPageToken: nil,
                    historyId: "1001"
                )
            )
        ])
        let phaseContext = makePhaseContext()
        try await phaseContext.coreDataContext.perform {
            let record = phaseContext.coreDataContext.insertTestObject(
                OutboundSendMutationRecord.self
            )
            record.id = "optimistic-send"
            record.createdAt = Date()
            record.hidden = false
            record.newlyInsertedConversation = true
            record.remoteCommittedMessageId = matchingRemoteID
            record.remoteCommittedThreadId = "remote-thread"

            let definitelyUnsentRecord = phaseContext.coreDataContext.insertTestObject(
                OutboundSendMutationRecord.self
            )
            definitelyUnsentRecord.id = "definitely-unsent-optimistic-message"
            definitelyUnsentRecord.createdAt = Date()
            definitelyUnsentRecord.hidden = false
            definitelyUnsentRecord.newlyInsertedConversation = true
            definitelyUnsentRecord.remoteCommittedMessageId =
                OutboundSendRemoteState.notSentMessageID
            try phaseContext.coreDataContext.save()
        }
        let phase = HistoryCollectionPhase(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            historyProcessor: HistoryProcessor()
        )

        let result = try await phase.execute(
            input: HistoryCollectionRequest(startHistoryId: "1000", pageToken: nil),
            context: phaseContext
        )

        XCTAssertEqual(result.newMessageIds, [matchingRemoteID])
        XCTAssertFalse(result.newMessageIds.contains(unrelatedTrashID))
    }

    func testExecute_fetchesExcludedCandidatesWhileLocalMarkerNeedsIdentityInspection() async throws {
        let candidateID = "possibly-ambiguous-send-echo"
        let historyRecord = HistoryRecord(
            id: "history-ambiguous-excluded-send-echo",
            messages: nil,
            messagesAdded: [
                HistoryMessageAdded(
                    message: GmailMessage(
                        id: candidateID,
                        threadId: "candidate-thread",
                        labelIds: ["SPAM"],
                        snippet: nil,
                        historyId: nil,
                        internalDate: nil,
                        payload: nil,
                        sizeEstimate: nil
                    )
                )
            ],
            messagesDeleted: nil,
            labelsAdded: nil,
            labelsRemoved: nil
        )
        let mockAPI = MockGmailAPIClient()
        mockAPI.setHistoryResponsesByPageToken([
            (
                pageToken: nil,
                response: HistoryResponse(
                    history: [historyRecord],
                    nextPageToken: nil,
                    historyId: "1001"
                )
            )
        ])
        let phaseContext = makePhaseContext()
        try await phaseContext.coreDataContext.perform {
            let record = phaseContext.coreDataContext.insertTestObject(
                OutboundSendMutationRecord.self
            )
            record.id = "ambiguous-optimistic-send"
            record.createdAt = Date()
            record.hidden = false
            record.newlyInsertedConversation = true
            record.remoteCommittedMessageId = OutboundSendRemoteState.ambiguousMessageID
            try phaseContext.coreDataContext.save()
        }
        let phase = HistoryCollectionPhase(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            historyProcessor: HistoryProcessor()
        )

        let result = try await phase.execute(
            input: HistoryCollectionRequest(startHistoryId: "1000", pageToken: nil),
            context: phaseContext
        )

        XCTAssertEqual(result.newMessageIds, [candidateID])
    }

    func testExecute_resumesFromProvidedPageToken() async throws {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setHistoryResponsesByPageToken([
            (
                pageToken: "resume-token",
                response: HistoryResponse(
                    history: [],
                    nextPageToken: nil,
                    historyId: "2000"
                )
            )
        ])
        let phase = HistoryCollectionPhase(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            historyProcessor: HistoryProcessor()
        )

        let result = try await phase.execute(
            input: HistoryCollectionRequest(
                startHistoryId: "1000",
                pageToken: "resume-token"
            ),
            context: makePhaseContext()
        )

        XCTAssertEqual(mockAPI.listHistoryLastStartId, "1000")
        XCTAssertEqual(mockAPI.listHistoryLastPageToken, "resume-token")
        XCTAssertEqual(result.latestHistoryId, "2000")
        XCTAssertFalse(result.wasTruncated)
    }

    /// Two pages of new IDs in an order no `Set` keeps, the second repeating one of the first.
    private struct OrderedHistoryPages {
        let firstPage = (0..<30).map { "id-\((30 - $0) * 7 % 61)" }
        var secondPage: [String] { (0..<30).map { "id-\((60 - $0) * 11 % 97)" } + [firstPage[3]] }

        /// History order, each ID once (the first time it is added).
        var expectedIDs: [String] {
            var expected: [String] = []
            for id in firstPage + secondPage where !expected.contains(id) {
                expected.append(id)
            }
            return expected
        }

        func record(_ ids: [String], id: String) -> HistoryRecord {
            HistoryRecord(
                id: id,
                messages: nil,
                messagesAdded: ids.map { messageID in
                    HistoryMessageAdded(message: GmailMessage(
                        id: messageID,
                        threadId: "thread-\(messageID)",
                        labelIds: ["INBOX"],
                        snippet: nil,
                        historyId: nil,
                        internalDate: nil,
                        payload: nil,
                        sizeEstimate: nil
                    ))
                },
                messagesDeleted: nil,
                labelsAdded: nil,
                labelsRemoved: nil
            )
        }
    }

    private func executeOverOrderedPages(
        _ pages: OrderedHistoryPages,
        secondPageNextToken: String?,
        maxHistoryPages: Int
    ) async throws -> HistoryCollectionResult {
        let mockAPI = MockGmailAPIClient()
        mockAPI.setHistoryResponsesByPageToken([
            (pageToken: nil, response: HistoryResponse(history: [pages.record(pages.firstPage, id: "h1")], nextPageToken: "p1", historyId: "5000")),
            (pageToken: "p1", response: HistoryResponse(history: [pages.record(pages.secondPage, id: "h2")], nextPageToken: secondPageNextToken, historyId: "5001")),
        ])
        let phase = HistoryCollectionPhase(
            messageFetcher: MessageFetcher(apiClient: mockAPI),
            historyProcessor: HistoryProcessor(),
            maxHistoryPages: maxHistoryPages
        )
        return try await phase.execute(
            input: HistoryCollectionRequest(startHistoryId: "1000", pageToken: nil),
            context: makePhaseContext()
        )
    }

    private func makePhaseContext(
        progressHandler: @escaping @MainActor @Sendable (Double, String) -> Void = { _, _ in }
    ) -> SyncPhaseContext {
        let testStack = TestCoreDataStack()
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        let failureTracker = SyncFailureTracker(defaults: defaults, coreDataStack: .shared)

        return SyncPhaseContext(
            coreDataContext: testStack.newBackgroundContext(),
            labelIds: [],
            myAliases: [],
            syncStartTime: Date(),
            progressHandler: progressHandler,
            failureTracker: failureTracker
        )
    }

    private func makeTruncatedHistoryPages(pageCount: Int) -> [(pageToken: String?, response: HistoryResponse)] {
        var pages: [(pageToken: String?, response: HistoryResponse)] = []

        for index in 0..<pageCount {
            let requestPageToken: String? = index == 0 ? nil : "p\(index)"
            let nextPageToken: String? = "p\(index + 1)"

            let message = GmailMessage(
                id: "m\(index)",
                threadId: "t\(index)",
                labelIds: ["INBOX"],
                snippet: "Snippet \(index)",
                historyId: "\(2000 + index)",
                internalDate: nil,
                payload: nil,
                sizeEstimate: nil
            )

            let record = HistoryRecord(
                id: "\(3000 + index)",
                messages: nil,
                messagesAdded: [HistoryMessageAdded(message: message)],
                messagesDeleted: nil,
                labelsAdded: nil,
                labelsRemoved: nil
            )

            let response = HistoryResponse(
                history: [record],
                nextPageToken: nextPageToken,
                historyId: "\(4000 + index)"
            )

            pages.append((pageToken: requestPageToken, response: response))
        }

        return pages
    }
}

/// Whether each progress report arrived on the main thread.
///
/// `@unchecked Sendable`: `values` is read and written only under `lock`.
private final class ProgressThreadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []

    func record(onMainThread: Bool) {
        lock.withLock { values.append(onMainThread) }
    }

    var entries: [Bool] {
        lock.withLock { values }
    }
}
