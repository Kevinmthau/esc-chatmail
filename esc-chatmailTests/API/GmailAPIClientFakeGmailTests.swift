import XCTest
@testable import esc_chatmail

/// The real `GmailAPIClient` against the Gmail fake (`FakeGmailMailbox`), one endpoint at a time:
/// the requests the client builds, and the answers it reads, for the endpoints sync and the
/// delivery-unknown probe rest on (architecture review 2026-11, testing-ci-release#2).
/// `FakeGmailIncrementalSyncTests` drives whole runs over the same fake.
///
/// HONEST SCOPE: the fake answers as Gmail's API reference reads; nothing here was compared with
/// Gmail itself. Its answers are the app's own `Codable` models encoded again, so a field name a
/// model spells differently from Gmail cannot fail here (`FakeGmailMailbox`).
final class GmailAPIClientFakeGmailTests: XCTestCase {
    private var mailbox: FakeGmailMailbox!
    private var tokenManager: MockTokenManager!
    private var client: GmailAPIClient!
    private var directory: URL!

    private static let myEmail = "me@example.com"

    override func setUp() {
        super.setUp()
        mailbox = FakeGmailMailbox(emailAddress: Self.myEmail)
        tokenManager = MockTokenManager()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GmailAPIClientFakeGmailTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: FakeGmailURLProtocol.makeSession(serving: mailbox),
            retryClock: FakeSyncClock(),
            serverClock: ServerClockEstimate(),
            sendUploadDirectory: directory
        )
    }

    override func tearDown() {
        XCTAssertEqual(mailbox?.unhandledRequests ?? [], [], "Every request is one Gmail's fake answers")
        if let mailbox {
            FakeGmailURLProtocol.stopServing(mailbox)
        }
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        client = nil
        tokenManager = nil
        mailbox = nil
        directory = nil
        super.tearDown()
    }

    /// The delivery-unknown probe's search, with the probe's own query, reaches a trashed message
    /// by its Message-ID, which a listing with the same query leaves out. In the fake only
    /// `includeSpamTrash` reaches Trash (`FakeGmailQuery`), so the parameter is what this pins.
    // Revert-check: the `includeSpamTrash` query item in `GmailAPIClient.searchAllMessages` (the
    // search finds nothing).
    func testSearchAllMessages_findsATrashedMessageByItsMessageID_whichAPlainListLeavesOut() async throws {
        let messageID = MimeBuilder.messageId(forOptimisticMessageID: "optimistic-1")
        mailbox.deliver(makeMessage(id: "m1", messageID: messageID, labels: ["TRASH"]))
        let query = DeliveryUnknownProbePolicy.query(forOptimisticMessageID: "optimistic-1")

        let search = try await client.searchAllMessages(query: query, maxResults: 10)
        let plain = try await client.listMessages(query: query)

        XCTAssertEqual(search.messages?.map(\.id), ["m1"])
        XCTAssertNil(plain.messages)
        XCTAssertEqual(mailbox.requests.first?.queryItems["includeSpamTrash"], "true")
        XCTAssertEqual(mailbox.requests.last?.queryItems["includeSpamTrash"], nil)
    }

    /// Sync's `after:` window, built as sync builds it, leaves out spam, drafts and trash, and
    /// lists the newest first.
    ///
    /// HONEST SCOPE: the order and the exclusions are the fake's reading of Gmail
    /// (`FakeGmailQuery`); what this adds is that the query sync builds
    /// (`SyncTimeCalculator.buildSyncQuery`) goes out whole and is one the fake knows.
    func testListMessages_withSyncsWindow_listsTheNewestFirst_andLeavesOutSpamDraftsAndTrash() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        mailbox.deliver(makeMessage(id: "old", labels: ["INBOX"], date: start.addingTimeInterval(-60)))
        mailbox.deliver(makeMessage(id: "a", labels: ["INBOX"], date: start.addingTimeInterval(60)))
        mailbox.deliver(makeMessage(id: "b", labels: ["INBOX"], date: start.addingTimeInterval(120)))
        mailbox.deliver(makeMessage(id: "spam", labels: ["SPAM"], date: start.addingTimeInterval(180)))
        mailbox.deliver(makeMessage(id: "draft", labels: ["DRAFT"], date: start.addingTimeInterval(240)))

        let page = try await client.listMessages(query: SyncTimeCalculator.buildSyncQuery(startTime: start.timeIntervalSince1970))

        XCTAssertEqual(page.messages?.map(\.id), ["b", "a"])
        XCTAssertNil(page.nextPageToken)
    }

    /// History is read a page at a time, each page's token asking for the next, and every page
    /// answers with the mailbox's history ID.
    func testListHistory_pagesThroughTheRecords_withGmailsNextPageToken() async throws {
        let start = mailbox.historyId
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        mailbox.deliver(makeMessage(id: "m2", labels: ["INBOX"]))
        mailbox.changeLabels(ofMessage: "m1", removing: ["INBOX"])

        var ids: [String] = []
        var pageToken: String?
        var pages = 0
        repeat {
            let page = try await client.listHistory(startHistoryId: start, pageToken: pageToken, maxResults: 1)
            XCTAssertEqual(page.historyId, mailbox.historyId)
            ids += (page.history ?? []).flatMap { record in
                (record.messagesAdded ?? []).map { "added \($0.message.id)" }
                    + (record.labelsRemoved ?? []).map { "removed \($0.labelIds) from \($0.message.id)" }
            }
            pageToken = page.nextPageToken
            pages += 1
        } while pageToken != nil && pages < 10

        XCTAssertEqual(pages, 3)
        XCTAssertEqual(ids, ["added m1", "added m2", "removed [\"INBOX\"] from m1"])
    }

    /// A start whose history Gmail no longer keeps is `historyIdExpired`, which sends sync to its
    /// recovery.
    func testListHistory_fromAStartGmailNoLongerKeeps_isHistoryIdExpired() async throws {
        let start = mailbox.historyId
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        mailbox.expireHistory()

        do {
            _ = try await client.listHistory(startHistoryId: start)
            XCTFail("An expired start must throw")
        } catch APIError.historyIdExpired {
        } catch {
            XCTFail("Expected historyIdExpired, got \(error)")
        }
    }

    /// Archive goes up as one `batchModify`, whose empty answer the client accepts, and Gmail
    /// records the change in its history.
    func testBatchModify_removingInbox_takesTheMessagesOutOfTheInbox_andLeavesARecordInTheHistory() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX", "UNREAD"]))
        mailbox.deliver(makeMessage(id: "m2", labels: ["INBOX"]))
        let before = mailbox.historyId

        try await client.batchModify(ids: ["m1", "m2"], removeLabelIds: ["INBOX"])

        XCTAssertEqual(mailbox.labels(ofMessage: "m1"), ["UNREAD"])
        XCTAssertEqual(mailbox.labels(ofMessage: "m2"), [])
        XCTAssertEqual(mailbox.requestCount(.batchModify), 1)
        let history = try await client.listHistory(startHistoryId: before)
        XCTAssertEqual(history.history?.flatMap { $0.labelsRemoved ?? [] }.map(\.message.id), ["m1", "m2"])
    }

    /// An attachment is read whole (`getAttachment`) and streamed to a file
    /// (`downloadAttachmentFile`), the base64url in Gmail's answer decoded both ways.
    func testAttachment_isReadWhole_andStreamedToAFile() async throws {
        let bytes = Data((0..<5_000).map { UInt8($0 % 251) })
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX"]))
        mailbox.storeAttachment(bytes, messageID: "m1", attachmentID: "att-1")

        let whole = try await client.getAttachment(messageId: "m1", attachmentId: "att-1")
        let file = try await client.downloadAttachmentFile(messageId: "m1", attachmentId: "att-1", into: directory)

        XCTAssertEqual(whole, bytes)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    /// A token Gmail refuses (401) is refreshed, and the request is sent again with the new
    /// token: the fake refuses every request that still carries the revoked one.
    // Revert-check: `currentRequest.setValue("Bearer \(newToken)", …)` in
    // `GmailAPIClient.performRetryingRequest`'s 401 branch, with `rejectedToken` (the resend is
    // refused too, and the call throws).
    func testUnauthorizedAnswer_refreshesTheRejectedToken_andAsksAgainWithTheNewOne() async throws {
        mailbox.revokeAccessToken(tokenManager.currentToken)

        let profile = try await client.getProfile()

        XCTAssertEqual(profile.emailAddress, Self.myEmail)
        XCTAssertEqual(profile.historyId, mailbox.historyId)
        XCTAssertEqual(
            mailbox.requests.filter { $0.route == .profile }.map(\.authorization),
            ["Bearer mock-access-token-12345", "Bearer mock-refreshed-token-67890"]
        )
        XCTAssertEqual(tokenManager.rejectedAccessTokens, ["mock-access-token-12345"])
    }

    // MARK: - Fixtures

    private func makeMessage(
        id: String,
        messageID: String? = nil,
        labels: [String],
        date: Date = Date()
    ) -> GmailMessage {
        GmailMessageBuilder()
            .withId(id)
            .withThreadId("t-\(id)")
            .withLabels(labels)
            .withFrom("alice@example.com", name: "Alice Smith")
            .withTo([Self.myEmail])
            .withMessageId(messageID ?? "<\(id)@test.example.com>")
            .withBodyText("Hello.")
            .withInternalDate(date)
            .build()
    }
}
