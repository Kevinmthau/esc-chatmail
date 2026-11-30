import XCTest
@testable import esc_chatmail

/// The real `GmailAPIClient` against the Gmail fake (`FakeGmailMailbox`), one endpoint at a time:
/// the requests the client builds, and the answers it reads, for the endpoints sync and the
/// delivery-unknown probe rest on (architecture review 2026-11, testing-ci-release#2).
/// `FakeGmailIncrementalSyncTests` drives whole runs over the same fake.
///
/// HONEST SCOPE: the fake answers as Gmail's API reference reads; nothing here was compared with
/// Gmail itself.
final class GmailAPIClientFakeGmailTests: XCTestCase {
    private var mailbox: FakeGmailMailbox!
    private var tokenManager: MockTokenManager!
    private var client: GmailAPIClient!
    private var directory: URL!

    private static let myEmail = "me@example.com"

    override func setUp() {
        super.setUp()
        mailbox = FakeGmailMailbox(emailAddress: Self.myEmail)
        FakeGmailURLProtocol.serve(mailbox)
        tokenManager = MockTokenManager()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GmailAPIClientFakeGmailTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        client = GmailAPIClient(
            tokenManager: tokenManager,
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: FakeGmailURLProtocol.makeSession(),
            retryClock: FakeSyncClock(),
            serverClock: ServerClockEstimate(),
            sendUploadDirectory: directory
        )
    }

    override func tearDown() {
        XCTAssertEqual(mailbox?.unhandledRequests ?? [], [], "Every request is one Gmail's fake answers")
        FakeGmailURLProtocol.stopServing()
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        client = nil
        tokenManager = nil
        mailbox = nil
        directory = nil
        super.tearDown()
    }

    /// The delivery-unknown probe's search reaches a trashed message by its Message-ID, which the
    /// API leaves out of a plain listing.
    func testSearchAllMessages_findsATrashedMessageByItsMessageID_whichAPlainListLeavesOut() async throws {
        mailbox.deliver(makeMessage(id: "m1", messageID: "<probe@example.com>", labels: ["TRASH"]))

        let search = try await client.searchAllMessages(query: "rfc822msgid:probe@example.com in:anywhere", maxResults: 10)
        let plain = try await client.listMessages(query: "rfc822msgid:probe@example.com")

        XCTAssertEqual(search.messages?.map(\.id), ["m1"])
        XCTAssertNil(plain.messages)
        XCTAssertEqual(mailbox.requests.last?.queryItems["includeSpamTrash"], nil)
        XCTAssertEqual(mailbox.requests.first?.queryItems["includeSpamTrash"], "true")
    }

    /// Sync's `after:` window leaves out spam, drafts and trash, and lists the newest first.
    func testListMessages_withSyncsWindow_listsTheNewestFirst_andLeavesOutSpamDraftsAndTrash() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        mailbox.deliver(makeMessage(id: "old", labels: ["INBOX"], date: start.addingTimeInterval(-60)))
        mailbox.deliver(makeMessage(id: "a", labels: ["INBOX"], date: start.addingTimeInterval(60)))
        mailbox.deliver(makeMessage(id: "b", labels: ["INBOX"], date: start.addingTimeInterval(120)))
        mailbox.deliver(makeMessage(id: "spam", labels: ["SPAM"], date: start.addingTimeInterval(180)))
        mailbox.deliver(makeMessage(id: "draft", labels: ["DRAFT"], date: start.addingTimeInterval(240)))

        let page = try await client.listMessages(query: "after:\(Int(start.timeIntervalSince1970)) -label:spam -label:drafts -label:trash")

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
    func testArchiveMessages_takesTheMessagesOutOfTheInbox_andLeavesARecordInTheHistory() async throws {
        mailbox.deliver(makeMessage(id: "m1", labels: ["INBOX", "UNREAD"]))
        mailbox.deliver(makeMessage(id: "m2", labels: ["INBOX"]))
        let before = mailbox.historyId

        try await client.archiveMessages(ids: ["m1", "m2"])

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

    /// A 401 is answered with a refresh of the token the request carried, and the request is
    /// sent again with the new one.
    func testUnauthorizedAnswer_refreshesTheRejectedToken_andAsksAgain() async throws {
        mailbox.enqueue(.status(401), for: .profile)

        let profile = try await client.getProfile()

        XCTAssertEqual(profile.emailAddress, Self.myEmail)
        XCTAssertEqual(profile.historyId, mailbox.historyId)
        XCTAssertEqual(mailbox.requestCount(.profile), 2)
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
