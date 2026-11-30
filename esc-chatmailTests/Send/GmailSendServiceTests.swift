import XCTest
import CoreData
@testable import esc_chatmail

/// Every fixture and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `coreDataStack.viewContext`, which is private-queue.
/// `GmailSendService` is `@MainActor` and fetches and saves its context
/// directly, which is on-queue only for a main-queue context. See that helper
/// for what the private-queue shape races.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class GmailSendServiceTests: XCTestCase {
    private var coreDataStack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var apiClient: MockGmailAPIClient!
    private var authSession: AuthSession!
    private var sendService: GmailSendService!
    /// The deterministic Message-ID every direct send here passes: the
    /// service takes no default (invariant-enforcement#4).
    private static let testMessageID = MimeBuilder.messageId(forOptimisticMessageID: "send-service-test")

    override func setUp() {
        super.setUp()
        coreDataStack = TestCoreDataStack()
        viewContext = coreDataStack.makeMainQueueViewContext()
        apiClient = MockGmailAPIClient()
        authSession = AuthSession()
        authSession.userEmail = "sender@example.com"
        authSession.userName = "Sender"
        sendService = GmailSendService(
            viewContext: viewContext,
            apiClient: apiClient,
            authSession: authSession
        )
    }

    override func tearDown() {
        sendService = nil
        authSession = nil
        apiClient = nil
        viewContext = nil
        coreDataStack = nil
        super.tearDown()
    }

    func testSendNew_usesInjectedGmailAPIClient() async throws {
        apiClient.sendMessageResponse = SendMessageResponse(id: "sent-id", threadId: "thread-id")

        let result = try await sendService.sendNew(
            to: ["to@example.com"],
            body: "Hello world",
            subject: "Subject",
            messageId: Self.testMessageID,
            beforeTransmission: {}
        )

        XCTAssertEqual(result.messageId, "sent-id")
        XCTAssertEqual(result.threadId, "thread-id")
        XCTAssertEqual(apiClient.sendMessageCallCount, 1)
        XCTAssertEqual(apiClient.sendMessageCalls.first?.threadId, nil)
        XCTAssertFalse(apiClient.sendMessageCalls.first?.rawMessage.isEmpty ?? true)
    }

    func testSendNew_carriesProvidedReconciliationMessageIDInMIME() async throws {
        let messageID = MimeBuilder.messageId(
            forOptimisticMessageID: "optimistic-message-id"
        )

        _ = try await sendService.sendNew(
            to: ["to@example.com"],
            body: "Hello world",
            subject: "Subject",
            messageId: messageID,
            beforeTransmission: {}
        )

        let rawMessage = try XCTUnwrap(
            apiClient.sendMessageCalls.first?.rawMessage
        )
        let mimeData = try XCTUnwrap(Data(base64UrlEncoded: rawMessage))
        let mime = try XCTUnwrap(String(data: mimeData, encoding: .utf8))
        XCTAssertTrue(mime.contains("Message-ID: \(messageID)\r\n"))
    }

    func testSendNew_messageIDHeaderInjection_isCollapsedIntoSingleHeader() async throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied to the Message-ID value in
        // MimeBuilder.buildSimpleMessage. Without that call the raw CRLF reaches the MIME and
        // the injected "Bcc:" becomes a real header line.
        _ = try await sendService.sendNew(
            to: ["to@example.com"],
            body: "Hello world",
            subject: "Subject",
            messageId: injectedMessageID,
            beforeTransmission: {}
        )

        let mime = try decodedMIMEFromFirstSendCall()
        XCTAssertEqual(headerLines(in: mime, named: "Bcc"), [])
        XCTAssertEqual(headerLines(in: mime, named: "Message-ID"), [collapsedInjectedMessageIDHeader])
    }

    func testSendNew_deterministicReconciliationMessageID_survivesSanitizationByteIdentically() async throws {
        // HONEST SCOPE: this test PASSES with the sanitizeHeaderValue call deleted — it
        // pins the no-op direction only, failing if the sanitizer is ever STRENGTHENED
        // to rewrite a deterministic ID. Sync matches an outbound echo by re-deriving
        // this exact string, so even a one-byte rewrite silently breaks send
        // convergence. Deletion of the call is caught by the injection tests instead.
        let messageID = MimeBuilder.messageId(forOptimisticMessageID: "optimistic-id")

        _ = try await sendService.sendNew(
            to: ["to@example.com"],
            body: "Hello world",
            subject: "Subject",
            messageId: messageID,
            beforeTransmission: {}
        )

        let mime = try decodedMIMEFromFirstSendCall()
        let emitted = try emittedMessageIDValue(in: mime)
        XCTAssertEqual(emitted, messageID)
        XCTAssertEqual(MimeBuilder.optimisticMessageID(from: emitted), "optimistic-id")
    }

    func testBuildSimpleMessage_messageID_blocksInjectionAndPreservesDeterministicID() throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied to the Message-ID value in
        // MimeBuilder.buildSimpleMessage.
        let injected = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                messageId: injectedMessageID
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(headerLines(in: injected, named: "Message-ID"), [collapsedInjectedMessageIDHeader])

        let deterministicID = MimeBuilder.messageId(forOptimisticMessageID: "optimistic-id")
        let preserved = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                messageId: deterministicID
            )
        )
        XCTAssertEqual(try emittedMessageIDValue(in: preserved), deterministicID)
    }

    func testBuildAlternativeMessage_messageID_blocksInjectionAndPreservesDeterministicID() throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied to the Message-ID value in
        // MimeBuilder.buildAlternativeMessage.
        let injected = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [],
                inlineAttachments: [],
                messageId: injectedMessageID
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(headerLines(in: injected, named: "Message-ID"), [collapsedInjectedMessageIDHeader])

        let deterministicID = MimeBuilder.messageId(forOptimisticMessageID: "optimistic-id")
        let preserved = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [],
                inlineAttachments: [],
                messageId: deterministicID
            )
        )
        XCTAssertEqual(try emittedMessageIDValue(in: preserved), deterministicID)
    }

    func testBuildMultipartMessage_messageID_blocksInjectionAndPreservesDeterministicID() throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied to the Message-ID value in
        // MimeBuilder.buildMultipartMessage.
        let attachment = AttachmentData(
            data: Data("attachment".utf8),
            filename: "note.txt",
            mimeType: "text/plain"
        )
        let injected = try decodedMIME(
            MimeBuilder.buildMultipartMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [attachment],
                messageId: injectedMessageID
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(headerLines(in: injected, named: "Message-ID"), [collapsedInjectedMessageIDHeader])

        let deterministicID = MimeBuilder.messageId(forOptimisticMessageID: "optimistic-id")
        let preserved = try decodedMIME(
            MimeBuilder.buildMultipartMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [attachment],
                messageId: deterministicID
            )
        )
        XCTAssertEqual(try emittedMessageIDValue(in: preserved), deterministicID)
    }

    func testSendNew_toRecipientHeaderInjection_isCollapsedIntoSingleHeader() async throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied per-recipient to the To:
        // header in MimeBuilder.buildSimpleMessage. Without that call the raw CRLF in a
        // recipient reaches the MIME and the injected "Bcc:" becomes a real header line.
        _ = try await sendService.sendNew(
            to: [injectedRecipient],
            body: "Hello world",
            subject: "Subject",
            messageId: Self.testMessageID,
            beforeTransmission: {}
        )

        let mime = try decodedMIMEFromFirstSendCall()
        XCTAssertEqual(headerLines(in: mime, named: "Bcc"), [])
        XCTAssertEqual(headerLines(in: mime, named: "To"), [collapsedInjectedToHeader])
    }

    func testBuildSimpleMessage_toRecipients_blockInjectionAndPreserveCleanRecipients() throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied per-recipient to the To:
        // header in MimeBuilder.buildSimpleMessage.
        let injected = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: [injectedRecipient, "second@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: []
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(
            headerLines(in: injected, named: "To"),
            ["\(collapsedInjectedToHeader), second@example.com"]
        )

        let clean = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: ["a@example.com", "b@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: []
            )
        )
        XCTAssertEqual(headerLines(in: clean, named: "To"), ["To: a@example.com, b@example.com"])
    }

    func testBuildAlternativeMessage_toRecipients_blockInjectionAndPreserveCleanRecipients() throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied per-recipient to the To:
        // header in MimeBuilder.buildAlternativeMessage.
        let injected = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: [injectedRecipient, "second@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [],
                inlineAttachments: []
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(
            headerLines(in: injected, named: "To"),
            ["\(collapsedInjectedToHeader), second@example.com"]
        )

        let clean = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["a@example.com", "b@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [],
                inlineAttachments: []
            )
        )
        XCTAssertEqual(headerLines(in: clean, named: "To"), ["To: a@example.com, b@example.com"])
    }

    func testBuildMultipartMessage_toRecipients_blockInjectionAndPreserveCleanRecipients() throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied per-recipient to the To:
        // header in MimeBuilder.buildMultipartMessage.
        let attachment = AttachmentData(
            data: Data("attachment".utf8),
            filename: "note.txt",
            mimeType: "text/plain"
        )
        let injected = try decodedMIME(
            MimeBuilder.buildMultipartMessage(
                to: [injectedRecipient, "second@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [attachment]
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(
            headerLines(in: injected, named: "To"),
            ["\(collapsedInjectedToHeader), second@example.com"]
        )

        let clean = try decodedMIME(
            MimeBuilder.buildMultipartMessage(
                to: ["a@example.com", "b@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [attachment]
            )
        )
        XCTAssertEqual(headerLines(in: clean, named: "To"), ["To: a@example.com, b@example.com"])
    }

    func testBuildSimpleMessage_fromEmailHeaderInjection_isCollapsedIntoSingleHeader() throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied to the email in
        // MimeBuilder.formatFromHeader (every builder interpolates its return value
        // raw into the From: header).
        let injected = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: ["to@example.com"],
                from: injectedFromEmail,
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: []
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(
            headerLines(in: injected, named: "From"),
            ["From: \(collapsedInjectedFromEmail)"]
        )
    }

    func testFormatFromHeader_emailInjection_isCollapsedOnEveryReturnPath() {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied to the email in
        // MimeBuilder.formatFromHeader. The email is interpolated on all three return
        // paths (bare email, encoded name, quoted name), so each must collapse CRLF.
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: injectedFromEmail, name: nil),
            collapsedInjectedFromEmail
        )
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: injectedFromEmail, name: "Plain Name"),
            "Plain Name <\(collapsedInjectedFromEmail)>"
        )
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: injectedFromEmail, name: "Quoted, Name"),
            "\"Quoted, Name\" <\(collapsedInjectedFromEmail)>"
        )
    }

    func testFormatFromHeader_quotedNameWithQuoteAndCRLF_isCollapsedInsideQuotes() throws {
        // Revert-check: MimeBuilder.sanitizeHeaderValue applied to the quoted-name path in
        // MimeBuilder.formatFromHeader. Quote-escaping alone leaves the CRLF intact, so a
        // display name carrying a quote AND a CRLF used to inject a header.
        let result = MimeBuilder.formatFromHeader(
            email: "sender@example.com",
            name: "Evil \"Name\r\nBcc: attacker@example.com"
        )
        XCTAssertEqual(
            result,
            "\"Evil \\\"Name Bcc: attacker@example.com\" <sender@example.com>"
        )

        let injected = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: "Evil \"Name\r\nBcc: attacker@example.com",
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: []
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(
            headerLines(in: injected, named: "From"),
            ["From: \"Evil \\\"Name Bcc: attacker@example.com\" <sender@example.com>"]
        )
    }

    func testFormatFromHeader_quotedNameWithBackslash_escapesQuotedPair() {
        // Revert-check: the shared quoted-value helper must escape backslashes before
        // quotes. A trailing bare backslash would otherwise consume the closing quote,
        // leaving the address inside an unterminated quoted-string.
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: "sender@example.com", name: "Thau, Kevin\\"),
            "\"Thau, Kevin\\\\\" <sender@example.com>"
        )

        // Backslash-before-quote must escape the backslash first, then the quote, so
        // both survive as separate quoted-pairs.
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: "sender@example.com", name: "A\\\"B"),
            "\"A\\\\\\\"B\" <sender@example.com>"
        )
    }

    func testFormatFromHeader_backslashOnlyName_takesQuotedPath() throws {
        // Revert-check: backslash must trigger the quoted path even when it is the
        // name's only special; RFC 5322 atext does not permit it bare.
        let name = "DOMAIN\\user"
        let header = "\"DOMAIN\\\\user\" <sender@example.com>"
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: "sender@example.com", name: name),
            header
        )

        let mime = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: name,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: []
            )
        )
        XCTAssertEqual(headerLines(in: mime, named: "From"), ["From: \(header)"])

        // The parser strips quotes but intentionally does not unescape quoted-pairs.
        XCTAssertEqual(
            EmailNormalizer.extractDisplayName(from: header),
            "DOMAIN\\\\user"
        )
    }

    func testFormatFromHeader_nonASCIISpecialName_usesEncodedWord() throws {
        let name = "Ekström, Åsa"
        let encodedWord = "=?UTF-8?B?RWtzdHLDtm0sIMOFc2E=?="
        let result = MimeBuilder.formatFromHeader(email: "sender@example.com", name: name)

        XCTAssertEqual(result, "\(encodedWord) <sender@example.com>")
        XCTAssertTrue(
            result.unicodeScalars.allSatisfy(\.isASCII),
            "The From header value must be pure ASCII on the wire"
        )
        XCTAssertEqual(EmailNormalizer.extractDisplayName(from: result), name)

        // Gmail may echo encoded-words already decoded, either bare or re-quoted.
        XCTAssertEqual(
            EmailNormalizer.extractDisplayName(from: "\(name) <sender@example.com>"),
            name
        )
        XCTAssertEqual(
            EmailNormalizer.extractDisplayName(from: "\"\(name)\" <sender@example.com>"),
            name
        )

        // Neighboring wire shapes remain unchanged.
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: "sender@example.com", name: "Åsa Ekström"),
            "=?UTF-8?B?w4VzYSBFa3N0csO2bQ==?= <sender@example.com>"
        )
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: "sender@example.com", name: "Ekstrom, Asa"),
            "\"Ekstrom, Asa\" <sender@example.com>"
        )

        let mime = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: name,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: []
            )
        )
        XCTAssertEqual(
            headerLines(in: mime, named: "From"),
            ["From: \(encodedWord) <sender@example.com>"]
        )
    }

    func testEncodeHeaderIfNeeded_longNonASCIISubject_foldsWithinRFC2047Limits() throws {
        let asciiPrefix = String(repeating: "A", count: 38)
        let subject = asciiPrefix + "🙂"
        let firstWord = "=?UTF-8?B?\(Data(asciiPrefix.utf8).base64EncodedString())?="
        let secondWord = "=?UTF-8?B?\(Data("🙂".utf8).base64EncodedString())?="
        let encodedSubject = MimeBuilder.encodeHeaderIfNeeded(subject)

        XCTAssertEqual(encodedSubject, "\(firstWord)\r\n \(secondWord)")
        XCTAssertTrue(
            encodedSubject
                .components(separatedBy: "\r\n ")
                .allSatisfy { $0.utf8.count <= 75 }
        )
        XCTAssertEqual(RFC2047Decoder.decode(encodedSubject), subject)

        let mime = try decodedMIME(
            MimeBuilder.buildSimpleMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: subject,
                inReplyTo: nil,
                references: []
            )
        )
        let subjectLines = mime.components(separatedBy: "\r\n").filter {
            $0.hasPrefix("Subject: ") || $0.hasPrefix(" =?UTF-8?B?")
        }
        XCTAssertEqual(subjectLines, ["Subject: \(firstWord)", " \(secondWord)"])
        XCTAssertTrue(subjectLines.allSatisfy { $0.utf8.count <= 76 })
    }

    func testFormatFromHeader_singleEncodedWord_foldsAddressWithinLineLimit() {
        let name = String(repeating: "A", count: 38) + "🙂"
        let encodedWord = "=?UTF-8?B?\(Data(name.utf8).base64EncodedString())?="
        let result = MimeBuilder.formatFromHeader(
            email: "sender@example.com",
            name: name
        )

        XCTAssertEqual(result, "\(encodedWord)\r\n <sender@example.com>")
        XCTAssertLessThanOrEqual(encodedWord.utf8.count, 75)
        XCTAssertTrue(
            ("From: " + result)
                .components(separatedBy: "\r\n")
                .allSatisfy { $0.utf8.count <= 76 }
        )
        XCTAssertEqual(EmailNormalizer.extractDisplayName(from: result), name)
    }

    func testFormatFromHeader_longNonASCIISpecialName_foldsWithinRFC2047Limits() {
        let name = String(repeating: "A", count: 43) + ",🙂"
        let result = MimeBuilder.formatFromHeader(
            email: "sender@example.com",
            name: name
        )
        let segments = result.components(separatedBy: "\r\n ")
        let encodedWords = segments.dropLast()

        XCTAssertEqual(encodedWords.count, 2)
        XCTAssertTrue(encodedWords.allSatisfy { $0.utf8.count <= 75 })
        XCTAssertEqual(segments.last, "<sender@example.com>")
        XCTAssertTrue(
            ("From: " + result)
                .components(separatedBy: "\r\n")
                .allSatisfy { $0.utf8.count <= 76 }
        )
        XCTAssertEqual(EmailNormalizer.extractDisplayName(from: result), name)
    }

    func testFormatFromHeader_sanitizesNameBeforeChoosingWireShape() {
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(
                email: "sender@example.com",
                name: "Smith, John\u{00A0}"
            ),
            "\"Smith, John\" <sender@example.com>"
        )
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(
                email: "sender@example.com",
                name: "\u{00A0}\u{3000}"
            ),
            "sender@example.com"
        )
    }

    func testFormatFromHeader_cleanIdentity_isPreservedByteIdentically() {
        // HONEST SCOPE: this test PASSES with the sanitizeHeaderValue calls deleted — it
        // pins the no-op direction only, failing if the sanitizer is ever STRENGTHENED to
        // rewrite a clean identity. The optimistic sender-name round trip
        // (GmailSendService+OptimisticUpdates) stores
        // extractDisplayName(formatFromHeader(...)) and must stay byte-equal to what the
        // echo's persister parses back; a rewrite here would silently fork the two.
        // Deletion of the calls is caught by the injection tests instead.
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: "sender@example.com", name: nil),
            "sender@example.com"
        )
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: "sender@example.com", name: "Sender"),
            "Sender <sender@example.com>"
        )
        XCTAssertEqual(
            MimeBuilder.formatFromHeader(email: "sender@example.com", name: "Kevin \"KT\" Thau"),
            "\"Kevin \\\"KT\\\" Thau\" <sender@example.com>"
        )
    }

    func testBuildAlternativeMessage_inlineAttachmentFilenameQuoteBreakout_isEscapedInsideQuotedParameters() throws {
        // Revert-check: MimeBuilder.quoteParameterValue applied to the inline-attachment
        // filename in MimeBuilder.buildAlternativeMessage (the multipart/related loop).
        // With only sanitizeHeaderValue there, a double-quote in the filename terminates
        // the name="…"/filename="…" quoted-string and smuggles extra MIME parameters
        // into the part header.
        let injected = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [],
                inlineAttachments: [
                    InlineAttachmentData(
                        data: Data("image".utf8),
                        contentId: "cid-1",
                        filename: injectedAttachmentFilename,
                        mimeType: "image/png"
                    )
                ]
            )
        )
        XCTAssertEqual(
            attachmentNameHeaderLines(in: injected),
            ["Content-Type: image/png; name=\"\(escapedInjectedAttachmentFilename)\""]
        )
        XCTAssertEqual(
            headerLines(in: injected, named: "Content-Disposition"),
            ["Content-Disposition: inline; filename=\"\(escapedInjectedAttachmentFilename)\""]
        )

        let clean = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [],
                inlineAttachments: [
                    InlineAttachmentData(
                        data: Data("image".utf8),
                        contentId: "cid-1",
                        filename: "photo.png",
                        mimeType: "image/png"
                    )
                ]
            )
        )
        XCTAssertEqual(
            attachmentNameHeaderLines(in: clean),
            ["Content-Type: image/png; name=\"photo.png\""]
        )
        XCTAssertEqual(
            headerLines(in: clean, named: "Content-Disposition"),
            ["Content-Disposition: inline; filename=\"photo.png\""]
        )
    }

    func testBuildAlternativeMessage_regularAttachmentFilenameQuoteBreakout_isEscapedInsideQuotedParameters() throws {
        // Revert-check: MimeBuilder.quoteParameterValue applied to the regular-attachment
        // filename in MimeBuilder.buildAlternativeMessage (the multipart/mixed loop).
        let injected = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: injectedAttachmentFilename,
                        mimeType: "application/pdf"
                    )
                ],
                inlineAttachments: []
            )
        )
        XCTAssertEqual(
            attachmentNameHeaderLines(in: injected),
            ["Content-Type: application/pdf; name=\"\(escapedInjectedAttachmentFilename)\""]
        )
        XCTAssertEqual(
            headerLines(in: injected, named: "Content-Disposition"),
            ["Content-Disposition: attachment; filename=\"\(escapedInjectedAttachmentFilename)\""]
        )

        let clean = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: "report.pdf",
                        mimeType: "application/pdf"
                    )
                ],
                inlineAttachments: []
            )
        )
        XCTAssertEqual(
            attachmentNameHeaderLines(in: clean),
            ["Content-Type: application/pdf; name=\"report.pdf\""]
        )
        XCTAssertEqual(
            headerLines(in: clean, named: "Content-Disposition"),
            ["Content-Disposition: attachment; filename=\"report.pdf\""]
        )
    }

    func testBuildMultipartMessage_attachmentFilenameQuoteBreakout_isEscapedInsideQuotedParameters() throws {
        // Revert-check: MimeBuilder.quoteParameterValue applied to the attachment
        // filename in MimeBuilder.buildMultipartMessage.
        let injected = try decodedMIME(
            MimeBuilder.buildMultipartMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: injectedAttachmentFilename,
                        mimeType: "application/pdf"
                    )
                ]
            )
        )
        XCTAssertEqual(
            attachmentNameHeaderLines(in: injected),
            ["Content-Type: application/pdf; name=\"\(escapedInjectedAttachmentFilename)\""]
        )
        XCTAssertEqual(
            headerLines(in: injected, named: "Content-Disposition"),
            ["Content-Disposition: attachment; filename=\"\(escapedInjectedAttachmentFilename)\""]
        )

        let clean = try decodedMIME(
            MimeBuilder.buildMultipartMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: "report.pdf",
                        mimeType: "application/pdf"
                    )
                ]
            )
        )
        XCTAssertEqual(
            attachmentNameHeaderLines(in: clean),
            ["Content-Type: application/pdf; name=\"report.pdf\""]
        )
        XCTAssertEqual(
            headerLines(in: clean, named: "Content-Disposition"),
            ["Content-Disposition: attachment; filename=\"report.pdf\""]
        )
    }

    func testQuoteParameterValue_escapesBackslashesBeforeQuotesAndCollapsesCRLF() {
        // Revert-check: the backslash-then-quote escape order AND the inner
        // sanitizeHeaderValue(value) call in MimeBuilder.quoteParameterValue. Escaping
        // quotes first would double-escape the backslashes it adds; skipping the
        // backslash escape lets a trailing bare backslash turn the closing quote into
        // an RFC 5322 quoted-pair, leaving the quoted parameter unterminated; removing
        // the sanitizeHeaderValue call lets the final assertion's CRLF survive.
        XCTAssertEqual(MimeBuilder.quoteParameterValue("report.pdf"), "report.pdf")
        XCTAssertEqual(
            MimeBuilder.quoteParameterValue(injectedAttachmentFilename),
            escapedInjectedAttachmentFilename
        )
        XCTAssertEqual(MimeBuilder.quoteParameterValue("dir\\"), "dir\\\\")
        XCTAssertEqual(MimeBuilder.quoteParameterValue("a\\\"b"), "a\\\\\\\"b")
        XCTAssertEqual(
            MimeBuilder.quoteParameterValue("evil.png\"\r\nBcc: attacker@example.com"),
            "evil.png\\\" Bcc: attacker@example.com"
        )
    }

    func testQuoteParameterValue_escapesQuoteAndCollapsesNewlineAdjacentToCombiningMark() {
        // Revert-check: `options: .literal` on the replacingOccurrences calls in
        // MimeBuilder.quoteParameterValue and MimeBuilder.sanitizeHeaderValue. Without
        // .literal, default grapheme/canonical matching treats a quote (or LF) that is
        // the base of a combining sequence (here U+0301) as one grapheme cluster and
        // leaves it UNMATCHED — the quote would escape unescaped, reopening the exact
        // quoted-string breakout the fix closes, and the newline would survive.
        XCTAssertEqual(
            MimeBuilder.quoteParameterValue("a\"\u{0301}b"),
            "a\\\"\u{0301}b"
        )
        XCTAssertFalse(
            MimeBuilder.quoteParameterValue("x\r\n\u{0301}Bcc: attacker@example.com")
                .unicodeScalars.contains("\n")
        )
    }

    func testQuoteParameterValue_nonASCIIFilename_passesThroughRaw() {
        // HONEST SCOPE: passes with quoteParameterValue's escapes deleted — it pins the
        // documented non-ASCII behavior (raw 8-bit UTF-8 inside the quoted string, no
        // RFC 2047/2231 encoding) so a future encoding change is a deliberate,
        // test-visible decision rather than a silent fingerprint-forking one.
        XCTAssertEqual(MimeBuilder.quoteParameterValue("réçu.pdf"), "réçu.pdf")
    }

    func testBuildAlternativeMessage_attachmentMimeTypeInjection_isNarrowedToToken() throws {
        // Revert-check: MimeBuilder.sanitizeMimeType, applied to the media type in
        // MimeBuilder.attachmentPartHeaders. The media type is interpolated UNQUOTED
        // ahead of name="…", so with only sanitizeHeaderValue a ';'/'"'-bearing type
        // smuggles parameters into — or unbalances the quoting of — the part header the
        // filename escaping protects. A non-token type falls back to octet-stream.
        let injected = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: "report.pdf",
                        mimeType: "application/pdf\"; malicious=\"1"
                    )
                ],
                inlineAttachments: []
            )
        )
        XCTAssertEqual(
            attachmentNameHeaderLines(in: injected),
            ["Content-Type: application/octet-stream; name=\"report.pdf\""]
        )
        XCTAssertEqual(headerLines(in: injected, named: "malicious"), [])
    }

    func testBuildAlternativeMessage_unsafeInlineContentID_fallsBackAsOneUnit() throws {
        // Revert-check: MimeBuilder.canEmitContentIdVerbatim at the alternative-builder
        // boundary. Rewriting only the part header disconnects it from the HTML cid:
        // reference, so unsafe rich HTML + inline parts fall back together while regular
        // attachments remain attached.
        let injected = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p><img src=\"cid:real%3E%3Cevil@attacker\">",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: "report.pdf",
                        mimeType: "application/pdf"
                    )
                ],
                inlineAttachments: [
                    InlineAttachmentData(
                        data: Data("image".utf8),
                        contentId: "real><evil@attacker",
                        filename: "photo.png",
                        mimeType: "image/png"
                    )
                ]
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Content-ID"), [])
        XCTAssertFalse(headerLines(in: injected, named: "Content-Type").contains {
            $0.contains("text/html") || $0.contains("multipart/alternative")
        })
        XCTAssertEqual(
            attachmentNameHeaderLines(in: injected),
            ["Content-Type: application/pdf; name=\"report.pdf\""]
        )
        XCTAssertEqual(
            headerLines(in: injected, named: "Content-Disposition"),
            ["Content-Disposition: attachment; filename=\"report.pdf\""]
        )
    }

    func testBuildMultipartMessage_attachmentFilenameCRLFInjection_doesNotCreateHeaderLine() throws {
        // Revert-check: the inner sanitizeHeaderValue CRLF collapse in
        // MimeBuilder.quoteParameterValue (via attachmentPartHeaders). A filename-borne
        // CRLF must not open a new header line at the builder level.
        let injected = try decodedMIME(
            MimeBuilder.buildMultipartMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: "evil.pdf\r\nBcc: attacker@example.com",
                        mimeType: "application/pdf"
                    )
                ]
            )
        )
        XCTAssertEqual(headerLines(in: injected, named: "Bcc"), [])
        XCTAssertEqual(
            attachmentNameHeaderLines(in: injected),
            ["Content-Type: application/pdf; name=\"evil.pdf Bcc: attacker@example.com\""]
        )
    }

    func testBuildAlternativeMessage_combinedInlineAndRegularAttachments_escapeEachFilename() throws {
        // Revert-check: MimeBuilder.attachmentPartHeaders routes BOTH the inline
        // (multipart/related) and regular (multipart/mixed) loops through the same
        // escaping. This is the only case that emits two distinct name= lines in one
        // message, so it pins that neither loop regresses independently.
        let injected = try decodedMIME(
            MimeBuilder.buildAlternativeMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                htmlBody: "<p>Hello world</p>",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: injectedAttachmentFilename,
                        mimeType: "application/pdf"
                    )
                ],
                inlineAttachments: [
                    InlineAttachmentData(
                        data: Data("image".utf8),
                        contentId: "cid-1",
                        filename: injectedAttachmentFilename,
                        mimeType: "image/png"
                    )
                ]
            )
        )
        // Inline part (related) is emitted before the regular part (mixed).
        XCTAssertEqual(
            attachmentNameHeaderLines(in: injected),
            [
                "Content-Type: image/png; name=\"\(escapedInjectedAttachmentFilename)\"",
                "Content-Type: application/pdf; name=\"\(escapedInjectedAttachmentFilename)\""
            ]
        )
        XCTAssertEqual(
            headerLines(in: injected, named: "Content-Disposition"),
            [
                "Content-Disposition: inline; filename=\"\(escapedInjectedAttachmentFilename)\"",
                "Content-Disposition: attachment; filename=\"\(escapedInjectedAttachmentFilename)\""
            ]
        )
        XCTAssertEqual(headerLines(in: injected, named: "Content-ID"), ["Content-ID: <cid-1>"])
    }

    func testBuildMultipartMessage_emptyFilename_fallsBackToAttachment() throws {
        // Revert-check: MimeBuilder.sanitizeAttachmentFilename, applied in
        // attachmentPartHeaders. An empty/whitespace name would otherwise emit
        // name=""/filename="" — an unnamed, effectively undownloadable part.
        let injected = try decodedMIME(
            MimeBuilder.buildMultipartMessage(
                to: ["to@example.com"],
                from: "sender@example.com",
                fromName: nil,
                body: "Hello world",
                subject: "Subject",
                inReplyTo: nil,
                references: [],
                attachments: [
                    AttachmentData(
                        data: Data("attachment".utf8),
                        filename: "   ",
                        mimeType: "application/pdf"
                    )
                ]
            )
        )
        XCTAssertEqual(
            attachmentNameHeaderLines(in: injected),
            ["Content-Type: application/pdf; name=\"attachment\""]
        )
        XCTAssertEqual(
            headerLines(in: injected, named: "Content-Disposition"),
            ["Content-Disposition: attachment; filename=\"attachment\""]
        )
    }

    func testSendReply_passesThreadIdToInjectedGmailAPIClient() async throws {
        _ = try await sendService.sendReply(
            to: ["to@example.com"],
            body: "Reply body",
            subject: "Re: Subject",
            threadId: "reply-thread-id",
            inReplyTo: "<id-1>",
            references: ["<id-1>"],
            messageId: Self.testMessageID,
            beforeTransmission: {}
        )

        XCTAssertEqual(apiClient.sendMessageCallCount, 1)
        XCTAssertEqual(apiClient.sendMessageCalls.first?.threadId, "reply-thread-id")
    }

    func testSendReply_invokesTransmissionBarrierBeforeAPIRequest() async throws {
        let probe = TransmissionBarrierProbe()

        _ = try await sendService.sendReply(
            to: ["to@example.com"],
            body: "Reply body",
            subject: "Re: Subject",
            threadId: "reply-thread-id",
            inReplyTo: "<id-1>",
            references: ["<id-1>"],
            messageId: Self.testMessageID,
            beforeTransmission: {
                await probe.record()
            }
        )

        let barrierCallCount = await probe.callCount()
        XCTAssertEqual(barrierCallCount, 1)
        XCTAssertEqual(apiClient.sendMessageCallCount, 1)
    }

    func testSendNew_attachmentPreflightFailureDoesNotCrossTransmissionBarrier() async {
        let probe = TransmissionBarrierProbe()

        do {
            _ = try await sendService.sendNew(
                to: ["to@example.com"],
                body: "Hello world",
                attachmentInfos: [
                    .init(
                        localURL: nil,
                        filename: "missing.pdf",
                        mimeType: "application/pdf"
                    )
                ],
                messageId: Self.testMessageID,
                beforeTransmission: {
                    await probe.record()
                }
            )
            XCTFail("Expected attachment preflight failure")
        } catch {
            // Expected definite local failure.
        }

        let barrierCallCount = await probe.callCount()
        XCTAssertEqual(barrierCallCount, 0)
        XCTAssertEqual(apiClient.sendMessageCallCount, 0)
    }

    func testSendNew_preflightCancellationDoesNotCrossTransmissionBarrier() async {
        let probe = TransmissionBarrierProbe()
        let task = Task {
            try await sendService.sendNew(
                to: ["to@example.com"],
                body: "Hello world",
                messageId: Self.testMessageID,
                beforeTransmission: {
                    await probe.record()
                }
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected before request admission.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let barrierCallCount = await probe.callCount()
        XCTAssertEqual(barrierCallCount, 0)
        XCTAssertEqual(apiClient.sendMessageCallCount, 0)
    }

    func testSendNew_missingRequiredInlineAttachmentDoesNotCrossTransmissionBarrier() async {
        let probe = TransmissionBarrierProbe()
        do {
            _ = try await sendService.sendNew(
                to: ["to@example.com"],
                body: "Forwarded photo",
                htmlBody: "<html><body><img src=\"cid:photo@example.com\"></body></html>",
                inlineAttachmentInfos: [
                    .init(
                        localURL: "Attachments/missing-inline-\(UUID().uuidString).png",
                        filename: "photo.png",
                        mimeType: "image/png",
                        contentId: "photo@example.com"
                    )
                ],
                messageId: Self.testMessageID,
                beforeTransmission: { await probe.record() }
            )
            XCTFail("A missing CID part must not be silently omitted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("photo.png"))
        }
        let barrierCallCount = await probe.callCount()
        XCTAssertEqual(barrierCallCount, 0)
        XCTAssertEqual(apiClient.sendMessageCallCount, 0)
    }

    func testSendNew_transmissionBarrierFailurePreventsAPIRequest() async {
        let probe = TransmissionBarrierProbe()

        do {
            _ = try await sendService.sendNew(
                to: ["to@example.com"],
                body: "Hello world",
                messageId: Self.testMessageID,
                beforeTransmission: {
                    await probe.record()
                    throw TransmissionBarrierTestError.persistenceFailed
                }
            )
            XCTFail("Expected barrier persistence failure")
        } catch TransmissionBarrierTestError.persistenceFailed {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let barrierCallCount = await probe.callCount()
        XCTAssertEqual(barrierCallCount, 1)
        XCTAssertEqual(apiClient.sendMessageCallCount, 0)
    }

    func testSendNew_mapsAuthenticationErrorsFromAPIClient() async {
        apiClient.sendMessageError = APIError.authenticationError

        do {
            _ = try await sendService.sendNew(
                to: ["to@example.com"],
                body: "Hello world",
                subject: "Subject",
                messageId: Self.testMessageID,
                beforeTransmission: {}
            )
            XCTFail("Expected authentication failure")
        } catch let error as GmailSendService.SendError {
            if case .authenticationFailed = error {
                return
            }
            XCTFail("Expected authenticationFailed but got \(error)")
        } catch {
            XCTFail("Expected GmailSendService.SendError.authenticationFailed but got \(error)")
        }
    }

    /// An error of a kind nobody classified, thrown by the client after the
    /// barrier, is "Delivery unknown", never a definite failure whose Edit
    /// and resend could deliver the message twice (invariant-enforcement#4).
    ///
    /// Revert-check: the last catch in `GmailSendService.sendMessage` going
    /// through `sendError(forUnclassifiedFailure:)` (put back as
    /// `throw SendError.apiError(...)`, this fails).
    func testSendNew_unclassifiedErrorAfterTheBarrier_isAmbiguousDelivery() async throws {
        apiClient.sendMessageError = UnclassifiedSendTestError()
        let probe = TransmissionBarrierProbe()

        let error = await sendErrorOfSendNew(beforeTransmission: { await probe.record() })

        let barrierCallCount = await probe.callCount()
        XCTAssertEqual(barrierCallCount, 1, "The error must come after the barrier")
        guard case .ambiguousDelivery = try XCTUnwrap(error) else {
            return XCTFail("Expected ambiguousDelivery, got \(String(describing: error))")
        }
    }

    /// The two raw errors the real client lets through after the barrier
    /// prove the message never left the device, and stay definite: the
    /// inverted catch must not turn an offline send's "Not sent" (and its
    /// Edit and resend) into "Delivery unknown".
    ///
    /// HONEST SCOPE: this passes with the old catch too, which made every such
    /// error definite; it pins the side the inversion must keep.
    func testSendNew_preTransmissionErrorsAfterTheBarrier_stayDefinite() async throws {
        let definite: [Error] = [
            URLError(.notConnectedToInternet),
            URLError(.cannotFindHost),
            GmailAPIClient.RetryCancelledBeforeRetransmission(
                lastFailure: APIError.rateLimited(retryAfter: nil)
            )
        ]
        for raw in definite {
            apiClient.sendMessageError = raw
            let error = await sendErrorOfSendNew(beforeTransmission: {})
            guard case .apiError = try XCTUnwrap(error) else {
                return XCTFail("Expected apiError for \(raw), got \(String(describing: error))")
            }
        }
    }

    /// A History case on the send path is unknown, never definite: no send
    /// throws one, so a send that ever does is not resent.
    ///
    /// Revert-check: `GmailSendService.mapSendError` reading
    /// `nonIdempotentSendProof` (back on its own list with `default:` as
    /// definite, these fail).
    func testMapSendError_historyCases_areAmbiguousDelivery() {
        for apiError in [APIError.historyIdExpired, .invalidHistoryPageToken] {
            guard case .ambiguousDelivery = GmailSendService.mapSendError(apiError) else {
                return XCTFail("Expected ambiguousDelivery for \(apiError)")
            }
        }
        guard case .authenticationFailed = GmailSendService.mapSendError(.authenticationError) else {
            return XCTFail("A 401 keeps its words")
        }
    }

    private func sendErrorOfSendNew(
        beforeTransmission: @escaping @Sendable () async throws -> Void
    ) async -> GmailSendService.SendError? {
        do {
            _ = try await sendService.sendNew(
                to: ["to@example.com"],
                body: "Hello world",
                subject: "Subject",
                messageId: Self.testMessageID,
                beforeTransmission: beforeTransmission
            )
            XCTFail("Expected the send to fail")
            return nil
        } catch let error as GmailSendService.SendError {
            return error
        } catch {
            XCTFail("Expected a GmailSendService.SendError, got \(error)")
            return nil
        }
    }

    func testAttachmentSnapshot_doesNotMutateAttachmentState() {
        let attachment = viewContext.insertTestObject(Attachment.self)
        attachment.id = "inline-1"
        attachment.filename = "inline.png"
        attachment.mimeType = "image/png"
        attachment.stateRaw = Attachment.State.downloaded.rawValue
        attachment.contentId = "cid-inline"

        let info = sendService.attachmentSnapshot(attachment)

        XCTAssertEqual(attachment.state, .downloaded)
        XCTAssertEqual(info.filename, "inline.png")
        XCTAssertEqual(info.mimeType, "image/png")
        XCTAssertEqual(info.contentId, "cid-inline")
    }

    // MARK: - MIME Helpers

    private func decodedMIMEFromFirstSendCall() throws -> String {
        let rawMessage = try XCTUnwrap(apiClient.sendMessageCalls.first?.rawMessage)
        let mimeData = try XCTUnwrap(Data(base64UrlEncoded: rawMessage))
        return try decodedMIME(mimeData)
    }

    private func decodedMIME(_ mimeData: Data) throws -> String {
        try XCTUnwrap(String(data: mimeData, encoding: .utf8))
    }

    /// Header lines are matched on the raw CRLF-delimited line boundaries, so an injected
    /// value that survives only *inside* another header's value is not counted as a header.
    /// NOTE: splits on CRLF only, so against a sanitizer weakened to bare-LF the Bcc
    /// emptiness assertion would still pass — the Message-ID EQUALITY assertion is the
    /// load-bearing one in every injection test (an uncollapsed value cannot equal the
    /// collapsed expectation).
    private func headerLines(in mime: String, named name: String) -> [String] {
        mime
            .components(separatedBy: "\r\n")
            .filter { $0.hasPrefix("\(name):") }
    }

    /// The Content-Type lines carrying a `name=` parameter — i.e. the attachment part
    /// headers. The multipart containers (`boundary=`) and text parts (`charset=`)
    /// never carry `name=`, so this isolates the lines the filename is quoted into.
    private func attachmentNameHeaderLines(in mime: String) -> [String] {
        headerLines(in: mime, named: "Content-Type").filter { $0.contains("name=") }
    }

    private func emittedMessageIDValue(in mime: String) throws -> String {
        let lines = headerLines(in: mime, named: "Message-ID")
        XCTAssertEqual(lines.count, 1)
        let line = try XCTUnwrap(lines.first)
        return String(line.dropFirst("Message-ID: ".count))
    }
}

private let injectedMessageID = "<a@b>\r\nBcc: attacker@example.com"
private let collapsedInjectedMessageIDHeader = "Message-ID: <a@b> Bcc: attacker@example.com"

private let injectedRecipient = "victim@example.com\r\nBcc: attacker@example.com"
private let collapsedInjectedToHeader = "To: victim@example.com Bcc: attacker@example.com"

private let injectedFromEmail = "sender@example.com\r\nBcc: attacker@example.com"
private let collapsedInjectedFromEmail = "sender@example.com Bcc: attacker@example.com"

/// Terminates the `name="…"` / `filename="…"` quoted-string and smuggles a second
/// MIME parameter if the double-quote is not escaped.
private let injectedAttachmentFilename = "evil.pdf\"; malicious=\"1"
private let escapedInjectedAttachmentFilename = "evil.pdf\\\"; malicious=\\\"1"

private enum TransmissionBarrierTestError: Error {
    case persistenceFailed
}

private actor TransmissionBarrierProbe {
    private var calls = 0

    func record() {
        calls += 1
    }

    func callCount() -> Int {
        calls
    }
}

/// An error of a type no part of the send path classifies.
private struct UnclassifiedSendTestError: Error {}
