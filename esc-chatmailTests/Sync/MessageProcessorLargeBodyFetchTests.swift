import XCTest
@testable import esc_chatmail

/// Pins the error contract of large-body fetches (Gmail returns body parts
/// larger than ~25KB by attachmentId): a 404 keeps the message processable
/// without the part, while every other failure throws so callers block the
/// cursor instead of persisting a silently empty body and counting it as a
/// truthful persistence success.
final class MessageProcessorLargeBodyFetchTests: XCTestCase {

    private func makeLargeBodyMessage(id: String = "m-large") -> GmailMessage {
        GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["INBOX"],
            snippet: "Snippet \(id)",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "text/plain",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: "me@example.com"),
                    MessageHeader(name: "Subject", value: "Large body"),
                    MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")
                ],
                body: MessageBody(size: 30_000, data: nil, attachmentId: "att-\(id)"),
                parts: nil
            ),
            sizeEstimate: 30_000
        )
    }

    func testFetchedLargeBodyBecomesPlainTextBody() async throws {
        let body = "The complete large plain-text body"
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in Data(body.utf8) })

        let processed = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])

        XCTAssertEqual(processed?.plainTextBody, body)
    }

    func testRateLimitedLargeBodyFetchThrows() async {
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in
            throw APIError.rateLimited(retryAfter: 12)
        })

        do {
            _ = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])
            XCTFail("A rate-limited body fetch must throw, not yield an empty body")
        } catch let error as APIError {
            guard case .rateLimited = error else {
                return XCTFail("Expected rateLimited, got \(error)")
            }
        } catch {
            XCTFail("Expected APIError.rateLimited, got \(error)")
        }
    }

    func testQuotaExhaustedLargeBodyFetchThrows() async {
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in
            throw APIError.quotaExhausted("Daily Limit Exceeded")
        })

        do {
            _ = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])
            XCTFail("A quota-exhausted body fetch must throw so the run can abort")
        } catch let error as APIError {
            guard case .quotaExhausted = error else {
                return XCTFail("Expected quotaExhausted, got \(error)")
            }
        } catch {
            XCTFail("Expected APIError.quotaExhausted, got \(error)")
        }
    }

    func testMissingAttachmentKeepsMessageProcessableWithoutBody() async throws {
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in
            throw APIError.notFound("attachment")
        })

        let processed = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])

        XCTAssertNotNil(processed, "A 404'd attachment is gone for good; the message itself must still process")
        XCTAssertNil(processed?.plainTextBody)
        XCTAssertNil(processed?.htmlBody)
    }

    func testUndecodableAttachmentResponsePersistsWithoutBody() async throws {
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in
            throw APIError.invalidData("Failed to decode attachment data from base64")
        })

        let processed = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])

        XCTAssertNotNil(
            processed,
            "An undecodable response repeats on every fetch; blocking could only end in abandonment"
        )
        XCTAssertNil(processed?.plainTextBody)
        XCTAssertNil(processed?.htmlBody)
    }

    // MARK: - A large body is not a file

    /// Gmail serves a text body over about 25 KB by attachmentId, as it does a
    /// file, and every part with an attachmentId became an attachment row: an
    /// `attachment.txt` card beside the body it was, downloaded a second time
    /// by the post-sync sweep (architecture review
    /// gap-message-shape-extremes#3). `hasAttachments` still counts it: it is
    /// the bubble's cue to recover HTML for a row with no body.
    ///
    /// Revert-check: the `bodyLeafKind` clause in
    /// `MessageProcessor.extractAttachments`.
    func testLargePlainTextBody_isNotAnAttachment() async throws {
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in Data("Body".utf8) })

        let processed = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])

        XCTAssertEqual(processed?.attachmentInfo.count, 0)
        XCTAssertEqual(processed?.hasAttachments, true)
    }

    /// Large bodies of both kinds, both taken by the walk, are not files.
    func testLargeBodyPartsOfBothKinds_areNotAttachments() async throws {
        let message = GmailMessage(
            id: "m-large-alternative",
            threadId: "t-m-large-alternative",
            labelIds: ["INBOX"],
            snippet: "Snippet",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/alternative",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: "me@example.com")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0",
                        mimeType: "text/plain",
                        filename: "",
                        headers: [MessageHeader(name: "Content-Disposition", value: "inline")],
                        body: MessageBody(size: 30_000, data: nil, attachmentId: "att-plain"),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "1",
                        mimeType: "text/html",
                        filename: nil,
                        headers: nil,
                        body: MessageBody(size: 40_000, data: nil, attachmentId: "att-html"),
                        parts: nil
                    )
                ]
            ),
            sizeEstimate: 70_000
        )
        let processor = MessageProcessor(fetchAttachmentData: { _, attachmentId in
            Data((attachmentId == "att-html" ? "<p>Body</p>" : "Body").utf8)
        })

        let processed = try await processor.processGmailMessage(message, myAliases: [])

        XCTAssertEqual(processed?.attachmentInfo.map(\.id), [])
        XCTAssertEqual(processed?.hasAttachments, true)
    }

    /// A large nameless text part the walk did not take for the body (a
    /// second one beside the body, not after an inline file) is not a file
    /// either: it is left out, as web leaves it out.
    func testLargeTextPartTheWalkDidNotTake_isNotAnAttachment() async throws {
        let message = GmailMessage(
            id: "m-large-untaken",
            threadId: "t-m-large-untaken",
            labelIds: ["INBOX"],
            snippet: "Snippet",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/mixed",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: "me@example.com")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0",
                        mimeType: "text/html",
                        filename: nil,
                        headers: nil,
                        body: MessageBody(size: 11, data: Data("<p>Body</p>".utf8).base64EncodedString(), attachmentId: nil),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "1",
                        mimeType: "text/html",
                        filename: nil,
                        headers: nil,
                        body: MessageBody(size: 40_000, data: nil, attachmentId: "att-untaken"),
                        parts: nil
                    )
                ]
            ),
            sizeEstimate: 40_011
        )
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in
            XCTFail("A text part the walk does not take is not fetched")
            return Data()
        })

        let processed = try await processor.processGmailMessage(message, myAliases: [])

        XCTAssertEqual(processed?.storedHTML, "<p>Body</p>")
        XCTAssertEqual(processed?.attachmentInfo.map(\.id), [])
        XCTAssertEqual(processed?.hasAttachments, true)
    }

    /// A nameless calendar part is a file: it drives the invite card. So is
    /// a text part that has a filename or an `attachment` disposition.
    func testNamelessCalendarPartAndNamedTextFile_stayAttachments() async throws {
        let message = GmailMessage(
            id: "m-calendar",
            threadId: "t-m-calendar",
            labelIds: ["INBOX"],
            snippet: "Invite",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/mixed",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: "me@example.com")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0",
                        mimeType: "text/plain",
                        filename: nil,
                        headers: nil,
                        body: MessageBody(size: 4, data: Data("Body".utf8).base64EncodedString(), attachmentId: nil),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "1",
                        mimeType: "text/calendar",
                        filename: nil,
                        headers: nil,
                        body: MessageBody(size: 30_000, data: nil, attachmentId: "att-ics"),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "2",
                        mimeType: "text/plain",
                        filename: "notes.txt",
                        headers: nil,
                        body: MessageBody(size: 30_000, data: nil, attachmentId: "att-notes"),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "3",
                        mimeType: "text/html",
                        filename: nil,
                        headers: [MessageHeader(name: "Content-Disposition", value: "attachment")],
                        body: MessageBody(size: 30_000, data: nil, attachmentId: "att-page"),
                        parts: nil
                    )
                ]
            ),
            sizeEstimate: 90_000
        )
        // The embedded-HTML probe reads the nameless calendar part.
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in Data("BEGIN:VCALENDAR".utf8) })

        let processed = try await processor.processGmailMessage(message, myAliases: [])

        XCTAssertEqual(processed?.attachmentInfo.map(\.id), ["att-ics", "att-notes", "att-page"])
    }

    // MARK: - Salvage probe (embedded-HTML sweep)

    /// A message whose salvage probe must perform its own fetch: the large
    /// plain-text body is fetched by the main extraction, while the
    /// `text/x-amp-html` part (neither text/html nor text/plain, so the main
    /// extraction skips it) is only ever fetched by the embedded-HTML sweep.
    private func makeLargeBodyMessageWithProbeOnlyPart(id: String = "m-probe") -> GmailMessage {
        GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["INBOX"],
            snippet: "Snippet \(id)",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/mixed",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: "me@example.com"),
                    MessageHeader(name: "Subject", value: "Large body with AMP part")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0",
                        mimeType: "text/plain",
                        filename: nil,
                        headers: [MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")],
                        body: MessageBody(size: 30_000, data: nil, attachmentId: "att-body-\(id)"),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "1",
                        mimeType: "text/x-amp-html",
                        filename: nil,
                        headers: [MessageHeader(name: "Content-Type", value: "text/x-amp-html; charset=UTF-8")],
                        body: MessageBody(size: 30_000, data: nil, attachmentId: "att-probe-\(id)"),
                        parts: nil
                    )
                ]
            ),
            sizeEstimate: 60_000
        )
    }

    func testSalvageProbeFailureAfterSuccessfulBodyFetchKeepsMessage() async throws {
        let body = "The complete large plain-text body"
        // First fetch (main extraction) succeeds; the salvage sweep's fetch of
        // the probe-only part is rate limited.
        let script = FetchScript([
            .success(Data(body.utf8)),
            .failure(APIError.rateLimited(retryAfter: 7)),
        ])
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in try script.next() })

        let processed = try await processor.processGmailMessage(
            makeLargeBodyMessageWithProbeOnlyPart(),
            myAliases: []
        )

        XCTAssertEqual(
            processed?.plainTextBody, body,
            "A failed best-effort HTML probe must not discard the successfully fetched body"
        )
    }

    func testQuotaDuringSalvageProbeStillAborts() async {
        let script = FetchScript([
            .success(Data("large body".utf8)),
            .failure(APIError.quotaExhausted("Daily Limit Exceeded")),
        ])
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in try script.next() })

        do {
            _ = try await processor.processGmailMessage(
                makeLargeBodyMessageWithProbeOnlyPart(),
                myAliases: []
            )
            XCTFail("Quota exhaustion is account-scoped and must abort even from the salvage probe")
        } catch let error as APIError {
            guard case .quotaExhausted = error else {
                return XCTFail("Expected quotaExhausted, got \(error)")
            }
        } catch {
            XCTFail("Expected APIError.quotaExhausted, got \(error)")
        }
    }

    func testAuthenticationFailureDuringSalvageProbeStillAborts() async {
        let script = FetchScript([
            .success(Data("large body".utf8)),
            .failure(APIError.authenticationError),
        ])
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in try script.next() })

        do {
            _ = try await processor.processGmailMessage(
                makeLargeBodyMessageWithProbeOnlyPart(),
                myAliases: []
            )
            XCTFail("An account authentication failure must abort even from the salvage probe")
        } catch let error as APIError {
            guard case .authenticationError = error else {
                return XCTFail("Expected authenticationError, got \(error)")
            }
        } catch {
            XCTFail("Expected APIError.authenticationError, got \(error)")
        }
    }

    func testSalvageProbeReusesAlreadyFetchedBody() async throws {
        let body = "The complete large plain-text body"
        // Exactly one scripted result: the salvage sweep re-walks the part
        // tree after the main extraction found no HTML, and a second fetch of
        // the same attachmentId would throw FetchScript.UnexpectedCall.
        let script = FetchScript([.success(Data(body.utf8))])
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in try script.next() })

        let processed = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])

        XCTAssertEqual(processed?.plainTextBody, body)
        XCTAssertEqual(
            script.recordedCallCount, 1,
            "The salvage probe must reuse the bytes the main extraction already fetched, not re-download them"
        )
    }

    func testDeterministicFetchFailureIsNotRetriedBySalvageProbe() async throws {
        let script = FetchScript([.failure(APIError.notFound("attachment"))])
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in try script.next() })

        let processed = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])

        XCTAssertNotNil(processed)
        XCTAssertNil(processed?.plainTextBody)
        XCTAssertNil(processed?.htmlBody)
        XCTAssertEqual(
            script.recordedCallCount, 1,
            "A 404 repeats on every fetch; the salvage probe must replay the recorded outcome, not re-request"
        )
    }

    /// Raw email source with an embedded text/html part, as fetched large-body
    /// bytes. The salvage probe must recover HTML_TOKEN from it.
    private func makeRawSourceWithEmbeddedHTML(token: String) -> String {
        """
        Content-Type: multipart/alternative; boundary="memo-boundary-123"
        MIME-Version: 1.0

        --memo-boundary-123
        Content-Type: text/plain; charset="utf-8"

        Plain text alternative.

        --memo-boundary-123
        Content-Type: text/html; charset="utf-8"

        <html><body><h1>\(token)</h1></body></html>

        --memo-boundary-123--
        """
    }

    func testSalvageProbeExtractsEmbeddedHTMLFromMemoizedBytes() async throws {
        // The probe's HTML comes from the memo's REPLAYED bytes (the main
        // extraction consumed the fetch directly), so this pins replay byte
        // fidelity, not just the call count: a memo that records wrong bytes
        // yields no htmlBody here.
        let rawSource = makeRawSourceWithEmbeddedHTML(token: "HTML_TOKEN_MEMO_REPLAY")
        let script = FetchScript([.success(Data(rawSource.utf8))])
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in try script.next() })

        let processed = try await processor.processGmailMessage(makeLargeBodyMessage(), myAliases: [])

        XCTAssertEqual(script.recordedCallCount, 1)
        XCTAssertTrue(
            processed?.htmlBody?.contains("HTML_TOKEN_MEMO_REPLAY") == true,
            "Embedded HTML must be recoverable from the memoized bytes; got \(processed?.htmlBody ?? "nil")"
        )
    }

    func testTransientProbeFailureIsNotMemoizedForLaterDuplicateAttachmentId() async throws {
        // Gmail payloads can repeat an attachmentId across parts. A transient
        // probe failure is swallowed and the walk continues, so a later part
        // with the same id must get a real retry — memoizing the transient
        // failure would replay it and silently forfeit the salvage.
        let inlineText = "See the AMP parts."
        let rawSource = makeRawSourceWithEmbeddedHTML(token: "HTML_TOKEN_DUP_ATTACHMENT")
        let script = FetchScript([
            .failure(APIError.rateLimited(retryAfter: 3)),
            .success(Data(rawSource.utf8)),
        ])
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in try script.next() })

        func ampPart(partId: String) -> MessagePart {
            MessagePart(
                partId: partId,
                mimeType: "text/x-amp-html",
                filename: nil,
                headers: [MessageHeader(name: "Content-Type", value: "text/x-amp-html; charset=UTF-8")],
                body: MessageBody(size: 30_000, data: nil, attachmentId: "att-dup"),
                parts: nil
            )
        }

        let message = GmailMessage(
            id: "m-dup",
            threadId: "t-dup",
            labelIds: ["INBOX"],
            snippet: "Snippet",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/mixed",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: "me@example.com"),
                    MessageHeader(name: "Subject", value: "Duplicate attachment ids")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0",
                        mimeType: "text/plain",
                        filename: nil,
                        headers: [MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")],
                        body: MessageBody(
                            size: inlineText.count,
                            data: Data(inlineText.utf8).base64EncodedString(),
                            attachmentId: nil
                        ),
                        parts: nil
                    ),
                    ampPart(partId: "1"),
                    ampPart(partId: "2")
                ]
            ),
            sizeEstimate: 60_000
        )

        let processed = try await processor.processGmailMessage(message, myAliases: [])

        XCTAssertEqual(script.recordedCallCount, 2, "The second duplicate-id part must get a real retry")
        XCTAssertTrue(
            processed?.htmlBody?.contains("HTML_TOKEN_DUP_ATTACHMENT") == true,
            "The retry's salvaged HTML must survive; got \(processed?.htmlBody ?? "nil")"
        )
    }

    func testSalvageSweepDoesNotDownloadFileAttachments() async throws {
        let inlineText = "Please see the attached report."
        let script = FetchScript([])
        let processor = MessageProcessor(fetchAttachmentData: { _, _ in try script.next() })

        let message = GmailMessage(
            id: "m-with-pdf",
            threadId: "t-with-pdf",
            labelIds: ["INBOX"],
            snippet: "Snippet",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/mixed",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: "me@example.com"),
                    MessageHeader(name: "Subject", value: "Report attached")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0",
                        mimeType: "text/plain",
                        filename: nil,
                        headers: [MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")],
                        body: MessageBody(
                            size: inlineText.count,
                            data: Data(inlineText.utf8).base64EncodedString(),
                            attachmentId: nil
                        ),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "1",
                        mimeType: "application/pdf",
                        filename: "report.pdf",
                        headers: [
                            MessageHeader(name: "Content-Type", value: "application/pdf"),
                            MessageHeader(name: "Content-Disposition", value: "attachment; filename=\"report.pdf\"")
                        ],
                        body: MessageBody(size: 20_000_000, data: nil, attachmentId: "att-pdf"),
                        parts: nil
                    )
                ]
            ),
            sizeEstimate: 20_000_000
        )

        let processed = try await processor.processGmailMessage(message, myAliases: [])

        XCTAssertEqual(processed?.plainTextBody, inlineText)
        XCTAssertEqual(
            script.recordedCallCount, 0,
            "The embedded-HTML sweep must never download file attachments as body candidates"
        )
    }

    // MARK: - Attachment fetch memo

    /// A message with no HTML and 200 unnamed text/plain parts: the main walk takes part one
    /// and fetches nothing more (MIMEBodyExtractor wants no second plain part), and the
    /// embedded-HTML probe, which walked every part and fetched each one, stops at its budget.
    /// It does not throw: a spent budget finds nothing, like a probe that found no HTML.
    ///
    /// Revert-check: the `probeBudget.admitsFetch` guard in `MessageProcessor.decodedTextualBody`
    /// fails this test (200 fetches).
    func testSalvageProbe_ofManyUnnamedTextParts_stopsAtItsFetchBudget() async throws {
        let message = ManyUnnamedTextPartsMessage.make(id: "m-many", partCount: 200)
        let fetched = FetchCounter()
        let processor = MessageProcessor(fetchAttachmentData: { _, attachmentId in
            fetched.record(attachmentId)
            return Data("Body of \(attachmentId)".utf8)
        })

        let processed = try await processor.processGmailMessage(message, myAliases: [])

        XCTAssertEqual(
            processed?.plainTextBody,
            "Body of \(ManyUnnamedTextPartsMessage.attachmentId(ofPart: 0, messageId: "m-many"))"
        )
        XCTAssertNil(processed?.htmlBody)
        XCTAssertLessThanOrEqual(fetched.count, 1 + MessageProcessor.embeddedHTMLProbeFetchBudget)
        XCTAssertGreaterThan(fetched.count, 1, "The probe still looks within its budget")
    }

    /// A spent budget fetches nothing more, but a candidate that costs no fetch is still read:
    /// here inline raw source after 20 fetched parts, whose HTML the probe still finds.
    ///
    /// Revert-check: putting back `guard !probeBudget.isSpent else { return nil }` at the top of
    /// `MessageProcessor.extractEmbeddedHTMLFromTextualBodies` fails this test.
    func testSalvageProbe_afterItsBudget_stillReadsInlineCandidates() async throws {
        let rawSource = makeRawSourceWithEmbeddedHTML(token: "HTML_TOKEN_AFTER_THE_BUDGET")
        let inline = MessagePart(
            partId: "inline",
            mimeType: "text/plain",
            filename: nil,
            headers: [MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")],
            body: MessageBody(size: rawSource.utf8.count, data: Data(rawSource.utf8).base64UrlEncodedString(), attachmentId: nil),
            parts: nil
        )
        let message = ManyUnnamedTextPartsMessage.make(id: "m-after-budget", partCount: 20, trailingParts: [inline])
        let processor = MessageProcessor(fetchAttachmentData: { _, attachmentId in
            Data("Body of \(attachmentId)".utf8)
        })

        let processed = try await processor.processGmailMessage(message, myAliases: [])

        XCTAssertTrue(processed?.htmlBody?.contains("HTML_TOKEN_AFTER_THE_BUDGET") == true, processed?.htmlBody ?? "nil")
    }

    /// The probe reads only a part that can hold raw source, a text or message part or one with
    /// no type, and reads the type as the HTML recovery and web's probe do (the Content-Type
    /// header where `mimeType` is blank): an unnamed binary part, or one whose type only its
    /// header gives, is never fetched for it.
    ///
    /// Revert-check: dropping the `canHoldEmbeddedRawSource` guard in
    /// `MessageProcessor.decodedTextualBody` fails this test (three fetches), and so does passing
    /// it `part.mimeType` in place of `resolvedMimeType(for:)` (two).
    func testSalvageProbe_fetchesNoPartThatCannotHoldRawSource() async throws {
        let unnamedBinary = MessagePart(
            partId: "binary",
            mimeType: "application/octet-stream",
            filename: nil,
            headers: [MessageHeader(name: "Content-Type", value: "application/octet-stream")],
            body: MessageBody(size: 30_000, data: nil, attachmentId: "att-binary"),
            parts: nil
        )
        let typedByItsHeader = MessagePart(
            partId: "header-typed",
            mimeType: "",
            filename: nil,
            headers: [MessageHeader(name: "Content-Type", value: "application/pdf")],
            body: MessageBody(size: 30_000, data: nil, attachmentId: "att-header-typed"),
            parts: nil
        )
        let message = ManyUnnamedTextPartsMessage.make(
            id: "m-binary-parts",
            partCount: 1,
            trailingParts: [unnamedBinary, typedByItsHeader]
        )
        let fetched = FetchCounter()
        let processor = MessageProcessor(fetchAttachmentData: { _, attachmentId in
            fetched.record(attachmentId)
            return Data("Body of \(attachmentId)".utf8)
        })

        let processed = try await processor.processGmailMessage(message, myAliases: [])

        XCTAssertEqual(
            processed?.plainTextBody,
            "Body of \(ManyUnnamedTextPartsMessage.attachmentId(ofPart: 0, messageId: "m-binary-parts"))"
        )
        XCTAssertEqual(fetched.count, 1, "Only the body part is fetched")
    }

    /// A container with a filename is a file, so the probe neither reads it nor walks into it, as
    /// web's probe does not: the raw source inside it is not the message's body. The fixture is a
    /// named `multipart/mixed`, which no mainstream client is known to write; a forwarded message
    /// comes as `message/rfc822`, which both platforms already skip as a file.
    ///
    /// Revert-check: dropping the `isAttachmentContentPart` guard at the top of
    /// `MessageProcessor.extractEmbeddedHTMLFromTextualBodies` fails this test.
    func testSalvageProbe_doesNotWalkIntoANamedContainer() async throws {
        let rawSource = makeRawSourceWithEmbeddedHTML(token: "HTML_TOKEN_INSIDE_A_FILE")
        let body = MessagePart(
            partId: "0",
            mimeType: "text/plain",
            filename: nil,
            headers: [MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")],
            body: MessageBody(size: 4, data: Data("Hi.".utf8).base64UrlEncodedString(), attachmentId: nil),
            parts: nil
        )
        let insideTheFile = MessagePart(
            partId: "1.0",
            mimeType: "text/plain",
            filename: nil,
            headers: [MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")],
            body: MessageBody(size: rawSource.utf8.count, data: Data(rawSource.utf8).base64UrlEncodedString(), attachmentId: nil),
            parts: nil
        )
        let namedContainer = MessagePart(
            partId: "1",
            mimeType: "multipart/mixed",
            filename: "forwarded.eml",
            headers: [MessageHeader(name: "Content-Type", value: "multipart/mixed; boundary=b")],
            body: nil,
            parts: [insideTheFile]
        )
        let message = ManyUnnamedTextPartsMessage.make(
            id: "m-named-container",
            partCount: 0,
            trailingParts: [body, namedContainer]
        )

        let processed = try await MessageProcessor(fetchAttachmentData: { _, _ in Data() })
            .processGmailMessage(message, myAliases: [])

        XCTAssertEqual(processed?.plainTextBody, "Hi.")
        XCTAssertNil(processed?.htmlBody)
    }

    func testAttachmentFetchMemoCancelledHitThrowsWithoutFetching() async throws {
        let memo = MessageProcessor.AttachmentFetchMemo(maxSuccessBytes: 4)
        let script = FetchScript([.success(Data([1, 2, 3, 4]))])

        _ = try await memo.data(for: "att-a") { try script.next() }

        let cancelledRequest = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await memo.data(for: "att-a") { try script.next() }
        }

        do {
            _ = try await cancelledRequest.value
            XCTFail("A cancelled task must not replay memoized bytes")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(script.recordedCallCount, 1)
    }

    func testAttachmentFetchMemoDoesNotRecordSuccessReturnedAfterCancellation() async throws {
        let memo = MessageProcessor.AttachmentFetchMemo(maxSuccessBytes: 4)
        let script = FetchScript([
            .success(Data([1, 2, 3, 4])),
            .success(Data([5, 6, 7, 8])),
        ])

        let cancelledRequest = Task {
            try await memo.data(for: "att-a") {
                let data = try script.next()
                withUnsafeCurrentTask { $0?.cancel() }
                return data
            }
        }

        do {
            _ = try await cancelledRequest.value
            XCTFail("Cancellation after fetch must be observed before memoization")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let retriedData = try await memo.data(for: "att-a") { try script.next() }
        XCTAssertEqual(retriedData, Data([5, 6, 7, 8]))
        XCTAssertEqual(script.recordedCallCount, 2, "The cancelled result must not be retained")
    }

    func testAttachmentFetchMemoPreservesAdmittedEntriesAndBypassesOverflow() async throws {
        let memo = MessageProcessor.AttachmentFetchMemo(maxSuccessBytes: 4)
        let admitted = FetchScript([.success(Data([1, 2, 3, 4]))])
        let overflow = FetchScript([
            .success(Data([5])),
            .success(Data([6])),
        ])

        _ = try await memo.data(for: "att-admitted") { try admitted.next() }
        _ = try await memo.data(for: "att-overflow") { try overflow.next() }
        _ = try await memo.data(for: "att-admitted") { try admitted.next() }
        let overflowRetry = try await memo.data(for: "att-overflow") { try overflow.next() }

        XCTAssertEqual(overflowRetry, Data([6]))
        XCTAssertEqual(admitted.recordedCallCount, 1)
        XCTAssertEqual(overflow.recordedCallCount, 2)
    }

    func testAttachmentFetchMemoDoesNotAdmitSingleOversizedSuccess() async throws {
        let memo = MessageProcessor.AttachmentFetchMemo(maxSuccessBytes: 4)
        let script = FetchScript([
            .success(Data([1, 2, 3, 4, 5])),
            .success(Data([6, 7, 8, 9, 10])),
        ])

        _ = try await memo.data(for: "att-large") { try script.next() }
        let secondData = try await memo.data(for: "att-large") { try script.next() }

        XCTAssertEqual(secondData, Data([6, 7, 8, 9, 10]))
        XCTAssertEqual(script.recordedCallCount, 2)
    }

    func testAttachmentFetchMemoCachesDeterministicFailureAtZeroByteLimit() async throws {
        let memo = MessageProcessor.AttachmentFetchMemo(maxSuccessBytes: 0)
        let script = FetchScript([.failure(APIError.notFound("attachment"))])

        for _ in 0..<2 {
            do {
                _ = try await memo.data(for: "att-missing") { try script.next() }
                XCTFail("Expected deterministic not-found failure")
            } catch let error as APIError {
                guard case .notFound = error else {
                    return XCTFail("Expected notFound, got \(error)")
                }
            } catch {
                XCTFail("Expected APIError.notFound, got \(error)")
            }
        }

        XCTAssertEqual(script.recordedCallCount, 1)
    }
}

/// Counts attachment fetches, from any thread.
private final class FetchCounter: @unchecked Sendable {
    /// Guards `ids`.
    private let lock = NSLock()
    private var ids: [String] = []

    func record(_ attachmentId: String) {
        lock.lock()
        defer { lock.unlock() }
        ids.append(attachmentId)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return ids.count
    }
}

/// Scripted attachment-fetch results, consumed in call order. Throws
/// `unexpectedCall` when invoked more times than scripted.
private final class FetchScript: @unchecked Sendable {
    struct UnexpectedCall: Error {}

    private let lock = NSLock()
    private var results: [Result<Data, Error>]
    private var callCount = 0

    init(_ results: [Result<Data, Error>]) {
        self.results = results
    }

    func next() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        guard !results.isEmpty else { throw UnexpectedCall() }
        return try results.removeFirst().get()
    }

    var recordedCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCount
    }
}
