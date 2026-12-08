import XCTest
@testable import esc_chatmail

/// The raw message's base64url decoding, and the real `GmailAPIClient` asking the Gmail fake
/// for `format=raw` (`GmailAPIClient.getRawMessage`).
///
/// HONEST SCOPE: the fake answers as Gmail's API reference describes `format=raw`; nothing here
/// was compared with Gmail itself (`FakeGmailMailbox`).
final class RawEmailMessageTests: XCTestCase {
    private var mailbox: FakeGmailMailbox!
    private var client: GmailAPIClient!
    private var directory: URL!

    override func setUp() {
        super.setUp()
        mailbox = FakeGmailMailbox(emailAddress: "me@example.com")
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RawEmailMessageTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        client = GmailAPIClient(
            tokenManager: MockTokenManager(),
            retryStrategy: NetworkRetryStrategy(maxRetries: 3, initialDelay: 0.01, maxDelay: 0.02),
            session: FakeGmailURLProtocol.makeSession(serving: mailbox),
            retryClock: FakeSyncClock(),
            serverClock: ServerClockEstimate(),
            sendUploadDirectory: directory
        )
    }

    override func tearDown() {
        XCTAssertEqual(mailbox?.unhandledRequests ?? [], [], "Every request is one Gmail's fake answers")
        if let mailbox { FakeGmailURLProtocol.stopServing(mailbox) }
        if let directory { try? FileManager.default.removeItem(at: directory) }
        client = nil
        mailbox = nil
        directory = nil
        super.tearDown()
    }

    // MARK: - base64url

    func testBase64URL_everyByteValue_roundTrips() {
        for length in 0...4 {
            let data = Data((0...255).map { UInt8($0) }.prefix(256 - length))
            XCTAssertEqual(RawEmailMessage.decodeBase64URL(RawEmailMessage.encodeBase64URL(data)), data)
        }
    }

    func testBase64URL_paddedAndWrapped_decodes() {
        XCTAssertEqual(RawEmailMessage.decodeBase64URL("aGk=\n"), Data("hi".utf8))
        XCTAssertEqual(RawEmailMessage.decodeBase64URL("_-8"), Data([0xFF, 0xEF]))
    }

    /// Revert-check: the strict decode in `RawEmailMessage.decodeBase64URL` (an
    /// `.ignoreUnknownCharacters` decode returns bytes for this).
    func testBase64URL_foreignCharacter_refusesTheWholeValue() {
        XCTAssertNil(RawEmailMessage.decodeBase64URL("aGk*aGk"))
    }

    func testInit_responseWithoutRaw_throws() {
        let response = GmailRawMessageResponse(
            id: "m", threadId: nil, labelIds: nil, snippet: nil, historyId: nil,
            internalDate: nil, sizeEstimate: nil, raw: nil
        )
        XCTAssertThrowsError(try RawEmailMessage(response: response)) { error in
            XCTAssertEqual(error as? RawMessageFetchError, .missingRawField)
        }
    }

    // MARK: - format=raw over the fake

    /// The bytes Gmail holds come back unchanged: CRLF, a lone LF, 8-bit bytes and NUL.
    ///
    /// Revert-check: the `format` query item `"raw"` in `GmailAPIClient.getRawMessage` (the fake
    /// answers `format=full`, which has no raw field).
    func testGetRawMessage_returnsTheSourceByteForByte() async throws {
        var source = Data("From: a@example.com\r\nSubject: x\r\n\r\nline one\nCaf".utf8)
        source.append(contentsOf: [0xE9, 0x00, 0x0D, 0x0A, 0xFF])
        mailbox.deliver(
            GmailMessageBuilder().withId("m1").withThreadId("t1").withLabels(["INBOX"]).withBodyText("x").build()
        )
        mailbox.storeRawSource(source, messageID: "m1")

        let raw = try await client.getRawMessage(id: "m1")

        XCTAssertEqual(raw.data, source)
        XCTAssertEqual(raw.gmailMessageID, "m1")
        XCTAssertEqual(raw.threadID, "t1")
        XCTAssertEqual(mailbox.requests.last?.queryItems["format"], "raw")
    }

    func testGetRawMessage_unknownMessage_throws() async {
        do {
            _ = try await client.getRawMessage(id: "missing")
            XCTFail("A message Gmail does not have has no original")
        } catch {}
    }
}
