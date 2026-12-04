import XCTest
@testable import esc_chatmail

final class HTMLContentRecoveryServiceTests: XCTestCase {
    func testForwardRecoverySharesTheHTMLFetchAndReturnsOrderedSourceIdentities() async throws {
        let id = UUID().uuidString
        let api = MockGmailAPIClient()
        api.artificialDelay = 0.03
        api.getMessageResponses[id] = GmailMessageBuilder().withId(id).withBodyHtml("<p>Forward this original.</p>")
            .withAttachment(filename: "same.pdf", mimeType: "application/pdf", attachmentId: "z", size: 4)
            .withAttachment(filename: "same.pdf", mimeType: "application/pdf", attachmentId: "a", size: 4).build()
        let handler = HTMLContentHandler()
        defer { handler.deleteHTML(for: id) }
        let service = HTMLContentRecoveryService(gmailAPIClientProvider: { api }, contentHandler: handler)
        async let html = service.recoverHTMLContent(messageId: id)
        async let source = service.recoverBodyForForwarding(messageId: id)
        let recovered = await (html, source)
        XCTAssertEqual(recovered.0, "<p>Forward this original.</p>")
        XCTAssertEqual(recovered.1?.parts.map(\.partID), ["1", "2"])
        XCTAssertEqual(recovered.1?.parts.map(\.attachmentID), ["z", "a"])
        XCTAssertEqual(api.getMessageCalledFormats, ["full"])
        XCTAssertEqual(api.getAttachmentCallCount, 0)
    }

    func testForwardRecoveryKeepsTheReadMIMETreeWhenTheBodyDownloadTimesOut() async throws {
        let id = UUID().uuidString
        let api = MockGmailAPIClient()
        let file = MessagePart(partId: "1", mimeType: "application/pdf", filename: "file.pdf", headers: nil,
                               body: MessageBody(size: 5, data: nil, attachmentId: "file"), parts: nil)
        api.getMessageResponses[id] = makeHTMLAttachmentMessage(id: id, attachmentId: "html", extraParts: [file])
        api.getAttachmentOperation = { _, _ in
            try await Task.sleep(for: .seconds(5))
            return Data()
        }
        let service = HTMLContentRecoveryService(gmailAPIClientProvider: { api }, recoveryNetworkTimeout: 0.2)
        let source = await service.recoverBodyForForwarding(messageId: id)
        XCTAssertEqual(source?.parts.map(\.attachmentID), ["file"])
        XCTAssertEqual(api.getMessageCalledFormats, ["full"])
    }

    func testRecoverHTMLContent_concurrentCallsShareSingleRecoveryAndReturnHTML() async {
        let messageId = "html-recovery-concurrent-\(UUID().uuidString)"
        let attachmentId = "html-body-\(UUID().uuidString)"
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>AMNH_HTML_TOKEN</h1>
          <p>Recovered newsletter body.</p>
        </body>
        </html>
        """

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.artificialDelay = 0.05
        mockAPIClient.getMessageResponses[messageId] = makeHTMLAttachmentMessage(
            id: messageId,
            attachmentId: attachmentId
        )
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = Data(html.utf8)

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        async let first = service.recoverHTMLContent(messageId: messageId)
        async let second = service.recoverHTMLContent(messageId: messageId)

        let firstHTML = await first
        let secondHTML = await second

        XCTAssertEqual(firstHTML, html)
        XCTAssertEqual(secondHTML, html)
        XCTAssertEqual(mockAPIClient.getMessageCallCount, 1)
        XCTAssertEqual(mockAPIClient.getAttachmentCallCount, 1)
        XCTAssertTrue(contentHandler.loadHTML(for: messageId)?.contains("AMNH_HTML_TOKEN") == true)
    }

    /// The recovered part is fetched by attachmentId, so its bytes are the sender's own and are
    /// read by its charset: a windows-1252 `café` was U+FFFD in the recovered HTML before
    /// (architecture review 2026-11, gap-mime-decoding-i18n#1).
    ///
    /// Revert-check: reading the bytes as UTF-8 in recovery's `fetchLargeBodyContent` (in place
    /// of `TransferEncodingDecoder.fetchedBodyText`) fails this test.
    func testRecoverHTMLContent_fetchedPartInWindows1252_isReadByItsLabel() async throws {
        let messageId = "html-recovery-charset-\(UUID().uuidString)"
        let attachmentId = "html-body-\(UUID().uuidString)"
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>Le caf\u{E9} du coin</h1>
          <p>Recovered newsletter body, with a caf\u{E9} in it.</p>
        </body>
        </html>
        """
        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLAttachmentMessage(
            id: messageId,
            attachmentId: attachmentId,
            htmlPartHeaders: [MessageHeader(name: "Content-Type", value: "text/html; charset=windows-1252")]
        )
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = try XCTUnwrap(html.data(using: .windowsCP1252))
        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }
        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recovered = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recovered, html)
    }

    func testRecoverHTMLContent_postsContentSourceDidChangeNotification() async {
        let messageId = "html-recovery-source-change-\(UUID().uuidString)"
        let attachmentId = "html-body-\(UUID().uuidString)"
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>AMNH_SOURCE_CHANGE_TOKEN</h1>
          <p>Recovered newsletter body.</p>
        </body>
        </html>
        """
        let expectedSourceSignature = CanonicalEmailContent(
            html: html,
            plainText: nil,
            sourceKind: .recoveredHTML,
            sourceLocation: .recoveredHTML
        ).sourceSignature

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLAttachmentMessage(
            id: messageId,
            attachmentId: attachmentId
        )
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = Data(html.utf8)

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let sourceChangeExpectation = expectation(description: "Recovered HTML source change notification posted")
        let observer = NotificationCenter.default.addObserver(
            forName: HTMLContentLoader.contentSourceDidChangeNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard notification.userInfo?[HTMLContentLoader.contentSourceDidChangeMessageIdUserInfoKey] as? String == messageId else {
                return
            }
            XCTAssertEqual(
                notification.userInfo?[HTMLContentLoader.contentSourceDidChangeSourceSignatureUserInfoKey] as? String,
                expectedSourceSignature
            )
            XCTAssertTrue(Thread.isMainThread)
            sourceChangeExpectation.fulfill()
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
        }

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, html)
        await fulfillment(of: [sourceChangeExpectation], timeout: 1.0)
    }

    func testRecoverHTMLContent_textBodyContainingMimeOnlyRawSource_extractsEmbeddedHTML() async {
        let messageId = "html-recovery-mime-only-\(UUID().uuidString)"
        let rawSource = """
        Content-Type: multipart/alternative; boundary="newsletter-boundary-123"
        MIME-Version: 1.0

        --newsletter-boundary-123
        Content-Type: text/plain; charset="utf-8"
        Content-Transfer-Encoding: quoted-printable

        Example Museum
        Tickets are now on sale for the 2026 Film Festival
        View in Browser

        --newsletter-boundary-123
        Content-Type: text/html; charset="utf-8"
        Content-Transfer-Encoding: quoted-printable

        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_MIME_ONLY_RECOVERY</h1>
          <p>Tickets are now on sale for the 2026 Film Festival</p>
        </body>
        </html>

        --newsletter-boundary-123--
        """

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = GmailMessage(
            id: messageId,
            threadId: "\(messageId)-thread",
            labelIds: ["INBOX"],
            snippet: "Tickets are now on sale",
            historyId: "12345",
            internalDate: "1704067200000",
            payload: MessagePart(
                partId: "0",
                mimeType: "text/plain",
                filename: nil,
                headers: [
                    MessageHeader(name: "Content-Type", value: "text/plain; charset=utf-8")
                ],
                body: MessageBody(
                    size: rawSource.count,
                    data: rawSource.data(using: .utf8)?.base64EncodedString(),
                    attachmentId: nil
                ),
                parts: nil
            ),
            sizeEstimate: rawSource.count
        )

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertTrue(recoveredHTML?.contains("HTML_TOKEN_MIME_ONLY_RECOVERY") == true)
        XCTAssertTrue(contentHandler.loadHTML(for: messageId)?.contains("HTML_TOKEN_MIME_ONLY_RECOVERY") == true)
    }

    func testRecoverHTMLContent_prefersHTMLMimeBodyOverLargerEmbeddedRawSource() async {
        let messageId = "html-recovery-html-body-over-embedded-\(UUID().uuidString)"
        let bodyHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_ACTUAL_MESSAGE_BODY</h1>
          <p>The opened email body should be recovered.</p>
        </body>
        </html>
        """
        let embeddedHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_EMBEDDED_FORWARDED_BODY</h1>
          <img src="https://example.com/forwarded.png" alt="forwarded">
          <table><tr><td>Forwarded content with richer markup.</td></tr></table>
          \(String(repeating: "<p>Forwarded source text that should not replace the opened message.</p>\n", count: 20))
        </body>
        </html>
        """
        let rawSource = """
        Content-Type: multipart/alternative; boundary="forwarded-boundary-123"
        MIME-Version: 1.0

        --forwarded-boundary-123
        Content-Type: text/plain; charset="utf-8"

        Forwarded source text.

        --forwarded-boundary-123
        Content-Type: text/html; charset="utf-8"

        \(embeddedHTML)

        --forwarded-boundary-123--
        """

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLCandidatesMessage(
            id: messageId,
            htmlParts: [
                inlineHTMLPart(partId: "0.0", html: bodyHTML),
                inlineRawSourcePart(partId: "0.1", rawSource: rawSource)
            ]
        )

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, bodyHTML)
        XCTAssertTrue(contentHandler.loadHTML(for: messageId)?.contains("HTML_TOKEN_ACTUAL_MESSAGE_BODY") == true)
        XCTAssertFalse(contentHandler.loadHTML(for: messageId)?.contains("HTML_TOKEN_EMBEDDED_FORWARDED_BODY") == true)
    }

    func testRecoverHTMLContent_doesNotFetchAttachmentBackedRawSourceWhenHTMLMimeBodyIsMeaningful() async {
        let messageId = "html-recovery-skip-raw-attachment-\(UUID().uuidString)"
        let rawSourceAttachmentId = "raw-source-\(UUID().uuidString)"
        let bodyHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_ATTACHMENT_FETCH_NOT_NEEDED</h1>
          <p>The opened email body should be recovered without fetching raw alternatives.</p>
        </body>
        </html>
        """
        let rawSource = """
        Content-Type: multipart/alternative; boundary="raw-source-boundary-123"
        MIME-Version: 1.0

        --raw-source-boundary-123
        Content-Type: text/plain; charset="utf-8"

        Raw source fallback text.

        --raw-source-boundary-123
        Content-Type: text/html; charset="utf-8"

        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_RAW_ATTACHMENT_SHOULD_NOT_FETCH</h1>
          <p>This attachment-backed raw source is only a fallback.</p>
        </body>
        </html>

        --raw-source-boundary-123--
        """

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLCandidatesMessage(
            id: messageId,
            htmlParts: [
                inlineHTMLPart(partId: "0.0", html: bodyHTML),
                attachmentPart(partId: "0.1", mimeType: "text/plain", attachmentId: rawSourceAttachmentId)
            ]
        )
        mockAPIClient.attachmentResponses["\(messageId):\(rawSourceAttachmentId)"] = Data(rawSource.utf8)

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, bodyHTML)
        XCTAssertEqual(mockAPIClient.getAttachmentCallCount, 0)
        XCTAssertFalse(contentHandler.loadHTML(for: messageId)?.contains("HTML_TOKEN_RAW_ATTACHMENT_SHOULD_NOT_FETCH") == true)
    }

    func testRecoverHTMLContent_choosesMeaningfulHTMLCandidateAfterEmptyOrHiddenParts() async {
        let messageId = "html-recovery-multiple-candidates-\(UUID().uuidString)"
        let emptyHTML = "   "
        let hiddenOnlyHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <div style="display:none">Hidden preheader only</div>
        </body>
        </html>
        """
        let meaningfulHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_MEANINGFUL_CANDIDATE</h1>
          <p>The visible newsletter body should win.</p>
        </body>
        </html>
        """

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLCandidatesMessage(
            id: messageId,
            htmlParts: [
                inlineHTMLPart(partId: "0.0", html: emptyHTML),
                inlineHTMLPart(partId: "0.1", html: hiddenOnlyHTML),
                inlineHTMLPart(partId: "0.2", html: meaningfulHTML)
            ]
        )

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, meaningfulHTML)
        XCTAssertTrue(contentHandler.loadHTML(for: messageId)?.contains("HTML_TOKEN_MEANINGFUL_CANDIDATE") == true)
    }

    func testRecoverHTMLContent_skipsHTMLFileAttachmentsWhenScoringCandidates() async {
        let messageId = "html-recovery-html-attachment-\(UUID().uuidString)"
        let attachmentId = "html-file-attachment-\(UUID().uuidString)"
        let bodyHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_MESSAGE_BODY</h1>
          <p>The message body should be recovered.</p>
        </body>
        </html>
        """
        let attachmentHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_ATTACHED_DOCUMENT</h1>
          <img src="https://example.com/report.png" alt="report">
          <table><tr><td>Attached document with much more visible text and richer markup.</td></tr></table>
          <p>This attachment must not replace the original email body during recovery.</p>
        </body>
        </html>
        """

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLCandidatesMessage(
            id: messageId,
            htmlParts: [
                inlineHTMLPart(partId: "0.0", html: bodyHTML),
                htmlFileAttachmentPart(partId: "0.1", attachmentId: attachmentId)
            ]
        )
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = Data(attachmentHTML.utf8)

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, bodyHTML)
        XCTAssertEqual(mockAPIClient.getAttachmentCallCount, 0)
        XCTAssertTrue(contentHandler.loadHTML(for: messageId)?.contains("HTML_TOKEN_MESSAGE_BODY") == true)
    }

    func testRecoverHTMLContent_choosesLargeAttachmentBackedHTMLCandidate() async {
        let messageId = "html-recovery-large-candidate-\(UUID().uuidString)"
        let attachmentId = "large-html-body-\(UUID().uuidString)"
        let hiddenOnlyHTML = """
        <html><body><div hidden>Hidden first candidate</div></body></html>
        """
        let meaningfulHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_LARGE_ATTACHMENT_CANDIDATE</h1>
          <p>The large attachment-backed HTML body should be recovered.</p>
        </body>
        </html>
        """

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLCandidatesMessage(
            id: messageId,
            htmlParts: [
                inlineHTMLPart(partId: "0.0", html: hiddenOnlyHTML),
                attachmentHTMLPart(partId: "0.1", attachmentId: attachmentId)
            ]
        )
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = Data(meaningfulHTML.utf8)

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, meaningfulHTML)
        XCTAssertEqual(mockAPIClient.getAttachmentCallCount, 1)
        XCTAssertTrue(contentHandler.loadHTML(for: messageId)?.contains("HTML_TOKEN_LARGE_ATTACHMENT_CANDIDATE") == true)
    }

    /// A body split around an inline PDF is recovered whole, and as the HTML
    /// sync stores for the same payload: before, recovery kept the one
    /// fragment with the most visible text, so the reader showed another body
    /// than the bubble (architecture review gap-mime-decoding-i18n#4).
    ///
    /// Revert-check: the `MIMEBodyExtractor.extract` step in
    /// `HTMLContentRecoveryService.performRecoveryToCompletion` (going
    /// straight to the scored candidates).
    func testRecoverHTMLContent_splitBody_recoversTheHTMLSyncStores() async throws {
        let messageId = "html-recovery-split-body-\(UUID().uuidString)"
        let continuationAttachmentId = "continuation-\(UUID().uuidString)"
        let fragmentA = "<html><body><div>SEG_A short</div></body></html>"
        let fragmentB = """
        <html><body><div>SEG_B is the longer fragment, which the scoring alone would pick \
        over the first one because visible text dominates its score.</div></body></html>
        """
        let message = GmailMessage(
            id: messageId,
            threadId: "\(messageId)-thread",
            labelIds: ["INBOX"],
            snippet: "Split",
            historyId: "1",
            internalDate: "1704067200000",
            payload: MessagePart(
                partId: "0",
                mimeType: "multipart/alternative",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice <alice@example.com>"),
                    MessageHeader(name: "To", value: "me@example.com")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0.0",
                        mimeType: "text/plain",
                        filename: nil,
                        headers: nil,
                        body: MessageBody(size: 5, data: Data("SEG_A".utf8).base64EncodedString(), attachmentId: nil),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "0.1",
                        mimeType: "multipart/mixed",
                        filename: nil,
                        headers: nil,
                        body: nil,
                        parts: [
                            inlineHTMLPart(partId: "0.1.0", html: fragmentA),
                            MessagePart(
                                partId: "0.1.1",
                                mimeType: "application/pdf",
                                filename: "plan.pdf",
                                headers: [MessageHeader(name: "Content-Disposition", value: "inline; filename=plan.pdf")],
                                body: MessageBody(size: 4, data: nil, attachmentId: "pdf-\(UUID().uuidString)"),
                                parts: nil
                            ),
                            attachmentHTMLPart(partId: "0.1.2", attachmentId: continuationAttachmentId)
                        ]
                    )
                ]
            ),
            sizeEstimate: nil
        )

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = message
        mockAPIClient.attachmentResponses["\(messageId):\(continuationAttachmentId)"] = Data(fragmentB.utf8)

        let processor = MessageProcessor(fetchAttachmentData: { _, attachmentId in
            XCTAssertEqual(attachmentId, continuationAttachmentId)
            return Data(fragmentB.utf8)
        })
        let processed = try await processor.processGmailMessage(message, myAliases: [])
        let storedHTML = try XCTUnwrap(processed?.storedHTML)

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }
        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, storedHTML)
        XCTAssertTrue(storedHTML.contains("SEG_A") && storedHTML.contains("SEG_B"))
        XCTAssertEqual(
            mockAPIClient.getAttachmentCallCount,
            1,
            "Recovery fetches the continuation once and never the PDF"
        )
    }

    /// The walk sync uses reads the first HTML part; when it shows nothing,
    /// the scoring reads every part again. A part served by attachmentId is
    /// fetched once for both.
    ///
    /// Revert-check: the lookup in `HTMLContentRecoveryService.RecoveryBodyFetches`
    /// (`decodedTextualBody` fetching every time).
    func testRecoverHTMLContent_fetchesAPartOnceWhenTheScoringReadsItAgain() async {
        let messageId = "html-recovery-fetch-once-\(UUID().uuidString)"
        let hiddenAttachmentId = "hidden-html-\(UUID().uuidString)"
        let meaningfulHTML = "<html><body><h1>HTML_TOKEN_SECOND_ALTERNATIVE</h1></body></html>"

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLCandidatesMessage(
            id: messageId,
            htmlParts: [
                attachmentHTMLPart(partId: "0.0", attachmentId: hiddenAttachmentId),
                inlineHTMLPart(partId: "0.1", html: meaningfulHTML)
            ]
        )
        mockAPIClient.attachmentResponses["\(messageId):\(hiddenAttachmentId)"] = Data(
            "<html><body><div hidden>Hidden only</div></body></html>".utf8
        )

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }
        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, meaningfulHTML)
        XCTAssertEqual(mockAPIClient.getAttachmentCallCount, 1)
    }

    func testRecoverHTMLContent_doesNotFetchNonTextAttachmentsWhileCollectingCandidates() async {
        let messageId = "html-recovery-skip-image-attachment-\(UUID().uuidString)"
        let imageAttachmentId = "image-attachment-\(UUID().uuidString)"
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>HTML_TOKEN_SKIP_IMAGE_ATTACHMENT</h1>
          <p>The image attachment should not be fetched during HTML recovery.</p>
        </body>
        </html>
        """

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLCandidatesMessage(
            id: messageId,
            htmlParts: [
                inlineHTMLPart(partId: "0.0", html: html),
                attachmentPart(partId: "0.1", mimeType: "image/png", attachmentId: imageAttachmentId)
            ]
        )
        mockAPIClient.attachmentResponses["\(messageId):\(imageAttachmentId)"] = Data([0x89, 0x50, 0x4E, 0x47])

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, html)
        XCTAssertEqual(mockAPIClient.getAttachmentCallCount, 0)
    }

    // Guards the EVICTION half of the scoped invalidation in
    // `HTMLContentRecoveryService.performRecoveryToCompletion`: the scoped
    // `HTMLContentLoader.shared.invalidateContent(messageId:accountContext:)`
    // hop is what evicts RenderedMessageCache after recovery rewrites the HTML.
    // This test fails if that hop is dropped, so a future change cannot
    // silently stop evicting the stale rendered chat-bubble artifact.
    //
    // HONEST SCOPE — this is NOT a revert-check for the account-SCOPING half.
    // Reverting to the unscoped `invalidateContent(messageId:)` call with no
    // pre-write capture leaves this test GREEN (verified when the scoping
    // landed), because the unscoped call evicts the same entry in a
    // single-account test. The scoping only diverges when an account
    // transition lands between the capture and the invalidation — a window
    // with no injection point, since the method reaches
    // `HTMLContentLoader.shared` directly rather than through the injectable
    // `contentHandler`. Covering it needs a production seam; until then that
    // half rests on parity with `CanonicalEmailContentLoader.loadCanonicalEmailContent`
    // and on the stale-context test in HTMLContentAccountBoundaryTests.
    func testRecoverHTMLContent_stillEvictsRenderedMessageArtifactsAfterScopedInvalidation() async {
        let messageId = "html-recovery-rendered-eviction-\(UUID().uuidString)"
        let attachmentId = "html-body-\(UUID().uuidString)"
        let staleSourceSignature = "stale-rendered-source-\(UUID().uuidString)"
        let variantKey: RenderedMessageVariantKey = "recovery-rendered-eviction"
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>AMNH_RENDERED_EVICTION_TOKEN</h1>
          <p>Recovered newsletter body.</p>
        </body>
        </html>
        """

        await RenderedMessageCache.shared.storeChatBubbleText(
            RenderedMessageChatBubbleText(plainText: "Stale bubble", hasRichContent: false),
            messageId: messageId,
            sourceSignature: staleSourceSignature,
            variantKey: variantKey
        )

        let seededBubble = await RenderedMessageCache.shared.cachedChatBubbleText(
            messageId: messageId,
            sourceSignature: staleSourceSignature,
            variantKey: variantKey
        )
        XCTAssertNotNil(seededBubble, "Precondition: the stale rendered artifact must be cached before recovery")

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLAttachmentMessage(
            id: messageId,
            attachmentId: attachmentId
        )
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = Data(html.utf8)

        // The default Messages directory shares an account boundary with
        // `HTMLContentLoader.shared.contentHandler`, so the invalidation context
        // captured inside recovery stays valid for this handler's write.
        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveredHTML = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recoveredHTML, html)

        let evictedBubble = await RenderedMessageCache.shared.cachedChatBubbleText(
            messageId: messageId,
            sourceSignature: staleSourceSignature,
            variantKey: variantKey
        )
        XCTAssertNil(
            evictedBubble,
            "The scoped invalidateContent hop must still evict rendered artifacts after recovery rewrites the HTML"
        )

        await RenderedMessageCache.shared.invalidate(messageId: messageId)
    }

    func testRecoverHTMLContent_cachesNoHTMLMissesWithinTTL() async {
        let messageId = "html-recovery-no-html-\(UUID().uuidString)"
        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makePlainTextOnlyMessage(id: messageId)

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler,
            noHTMLMissCacheTTL: 300
        )

        let firstRecovery = await service.recoverHTMLContent(messageId: messageId)
        let secondRecovery = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertNil(firstRecovery)
        XCTAssertNil(secondRecovery)
        XCTAssertEqual(mockAPIClient.getMessageCallCount, 1)
    }

    func testRecoverHTMLContent_timesOutSlowFetchThenAllowsFreshRetry() async {
        let messageId = "html-recovery-timeout-\(UUID().uuidString)"
        let attachmentId = "html-body-\(UUID().uuidString)"
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>RECOVERY_TIMEOUT_TOKEN</h1>
          <p>Recovered after the network recovers.</p>
        </body>
        </html>
        """

        let mockAPIClient = MockGmailAPIClient()
        // Far longer than the recovery deadline below, so the first fetch is abandoned.
        mockAPIClient.artificialDelay = 5.0
        mockAPIClient.getMessageResponses[messageId] = makeHTMLAttachmentMessage(
            id: messageId,
            attachmentId: attachmentId
        )
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = Data(html.utf8)

        let contentHandler = HTMLContentHandler()
        defer { contentHandler.deleteHTML(for: messageId) }

        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler,
            recoveryNetworkTimeout: 0.2
        )

        let start = Date()
        let timedOut = await service.recoverHTMLContent(messageId: messageId)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertNil(timedOut, "a fetch slower than the deadline must surface as a failure, not hang")
        XCTAssertLessThan(elapsed, 2.0, "the caller must unblock at the deadline, not wait for the slow fetch")

        // A timeout is not cached as a no-HTML miss, so a retry is a genuinely fresh
        // attempt. With the delay removed, recovery now succeeds and re-fetches
        // rather than re-attaching to the abandoned request.
        mockAPIClient.artificialDelay = 0
        let recovered = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recovered, html)
        XCTAssertEqual(mockAPIClient.getMessageCallCount, 2)
    }

    func testAccountTransitionDrainsRecoveryThatAlreadyOutlivedItsDeadline() async throws {
        let messageId = "html-recovery-expired-transition-\(UUID().uuidString)"
        let attachmentId = "html-body-\(UUID().uuidString)"
        let html = "<html><body><p>EXPIRED_OLD_ACCOUNT_HTML</p></body></html>"
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HTMLRecoveryExpiredTransition-\(UUID().uuidString)", isDirectory: true)
        let contentHandler = HTMLContentHandler(messagesDirectory: directory)
        defer {
            try? contentHandler.reopenAccountWork()
            try? FileManager.default.removeItem(at: directory)
        }

        let gate = HTMLRecoveryUncooperativeAttachmentGate(data: Data(html.utf8))
        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLAttachmentMessage(
            id: messageId,
            attachmentId: attachmentId
        )
        mockAPIClient.getAttachmentOperation = { _, _ in
            await gate.waitForReleaseIgnoringCancellation()
        }
        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler,
            recoveryNetworkTimeout: 0.02
        )

        let recoveryTask = Task {
            await service.recoverHTMLContent(messageId: messageId)
        }
        await gate.waitUntilStarted()
        let timedOutRecovery = await recoveryTask.value
        XCTAssertNil(
            timedOutRecovery,
            "The caller-facing recovery should return at its deadline"
        )

        contentHandler.closeAccountWork()
        try await contentHandler.deleteAllHTMLFromClosedAccount()
        let drainFinished = HTMLRecoveryThreadSafeFlag()
        let drainTask = Task {
            await service.closeAccountWorkAndAwait()
            drainFinished.set()
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertFalse(
            drainFinished.isSet,
            "Teardown must retain and drain work after its caller-facing deadline"
        )

        await gate.release()
        await drainTask.value

        XCTAssertNil(contentHandler.loadHTML(for: messageId))
    }

    func testAccountTransitionDrainsUncooperativeRecoveryAndRejectsItsStaleWrite() async throws {
        let messageId = "html-recovery-account-transition-\(UUID().uuidString)"
        let attachmentId = "html-body-\(UUID().uuidString)"
        let html = "<html><body><p>OLD_ACCOUNT_HTML</p></body></html>"
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HTMLRecoveryAccountTransition-\(UUID().uuidString)", isDirectory: true)
        let contentHandler = HTMLContentHandler(messagesDirectory: directory)
        defer {
            try? contentHandler.reopenAccountWork()
            try? FileManager.default.removeItem(at: directory)
        }

        let gate = HTMLRecoveryUncooperativeAttachmentGate(data: Data(html.utf8))
        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLAttachmentMessage(
            id: messageId,
            attachmentId: attachmentId
        )
        mockAPIClient.getAttachmentOperation = { _, _ in
            await gate.waitForReleaseIgnoringCancellation()
        }
        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler
        )

        let recoveryTask = Task {
            await service.recoverHTMLContent(messageId: messageId)
        }
        await gate.waitUntilStarted()

        contentHandler.closeAccountWork()
        try await contentHandler.deleteAllHTMLFromClosedAccount()
        let drainFinished = HTMLRecoveryThreadSafeFlag()
        let drainTask = Task {
            await service.closeAccountWorkAndAwait()
            drainFinished.set()
        }
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertFalse(
            drainFinished.isSet,
            "Account cleanup must wait for a provider call that ignores task cancellation"
        )

        await gate.release()
        await drainTask.value
        let staleRecovery = await recoveryTask.value
        XCTAssertNil(staleRecovery)
        XCTAssertNil(contentHandler.loadHTML(for: messageId))

        try contentHandler.reopenAccountWork()
        await service.reopenAccountWork()
        mockAPIClient.getAttachmentOperation = nil
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = Data(html.utf8)

        let freshRecovery = await service.recoverHTMLContent(messageId: messageId)
        XCTAssertEqual(freshRecovery, html)
        XCTAssertEqual(contentHandler.loadHTML(for: messageId), html)
    }

    // Recovery puts HTML on disk for a row sync stamped without it (or replaces the
    // file the row was stamped from), so the row's stored rich-content verdict
    // describes a state it no longer has. Left alone, the bubble renders that
    // verdict at mount and swaps to what the load concludes, on every open.
    //
    // Revert-check: the `richContentVerdictRefresher.scheduleRefresh(messageID:handler:)`
    // call after the successful `saveHTML` in
    // `HTMLContentRecoveryService.performRecoveryToCompletion`.
    //
    // HONEST SCOPE: pins that one refresh is scheduled, for the saved message, through
    // the handler that holds the saved file, and that a recovery which saves nothing
    // schedules none. That a scheduled refresh re-stamps the row is
    // RichContentVerdictRefresherTests' job; a double stands in here because the
    // default refresher is inert under unit tests.
    func testRecoverHTMLContent_savedHTML_schedulesOneRichContentVerdictRefresh() async {
        /// Records instead of refreshing. `lock` guards both arrays.
        final class RefreshRecorder: RichContentVerdictRefreshing, @unchecked Sendable {
            let lock = NSLock()
            var recordedMessageIDs: [String] = []
            var recordedHandlers: [HTMLContentHandler] = []

            var messageIDs: [String] {
                lock.lock()
                defer { lock.unlock() }
                return recordedMessageIDs
            }

            var handlers: [HTMLContentHandler] {
                lock.lock()
                defer { lock.unlock() }
                return recordedHandlers
            }

            func scheduleRefresh(messageID: String, handler: HTMLContentHandler) {
                lock.lock()
                recordedMessageIDs.append(messageID)
                recordedHandlers.append(handler)
                lock.unlock()
            }
        }

        let messageId = "html-recovery-verdict-refresh-\(UUID().uuidString)"
        let plainMessageId = "html-recovery-verdict-refresh-no-html-\(UUID().uuidString)"
        let attachmentId = "html-body-\(UUID().uuidString)"
        let html = """
        <!DOCTYPE html>
        <html>
        <body>
          <h1>VERDICT_REFRESH_TOKEN</h1>
          <p>Recovered newsletter body.</p>
        </body>
        </html>
        """
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HTMLRecoveryVerdictRefresh-\(UUID().uuidString)", isDirectory: true)
        let contentHandler = HTMLContentHandler(messagesDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let mockAPIClient = MockGmailAPIClient()
        mockAPIClient.getMessageResponses[messageId] = makeHTMLAttachmentMessage(
            id: messageId,
            attachmentId: attachmentId
        )
        mockAPIClient.attachmentResponses["\(messageId):\(attachmentId)"] = Data(html.utf8)
        mockAPIClient.getMessageResponses[plainMessageId] = makePlainTextOnlyMessage(id: plainMessageId)

        let recorder = RefreshRecorder()
        let service = HTMLContentRecoveryService(
            gmailAPIClientProvider: { mockAPIClient },
            contentHandler: contentHandler,
            richContentVerdictRefresher: recorder
        )

        let withoutHTML = await service.recoverHTMLContent(messageId: plainMessageId)

        XCTAssertNil(withoutHTML)
        XCTAssertTrue(
            recorder.messageIDs.isEmpty,
            "A recovery that found no HTML saved nothing, so there is no verdict to refresh"
        )

        let recovered = await service.recoverHTMLContent(messageId: messageId)

        XCTAssertEqual(recovered, html)
        XCTAssertEqual(
            contentHandler.loadHTML(for: messageId),
            html,
            "Positive control: recovery reached the save"
        )
        XCTAssertEqual(recorder.messageIDs, [messageId])
        XCTAssertTrue(
            recorder.handlers.first === contentHandler,
            "The refresh must read through the handler that holds the recovered file"
        )
    }

    private func makeHTMLAttachmentMessage(
        id: String,
        attachmentId: String,
        htmlPartHeaders: [MessageHeader]? = nil,
        extraParts: [MessagePart] = []
    ) -> GmailMessage {
        let plainText = "Fallback plain text body"

        return GmailMessage(
            id: id,
            threadId: "\(id)-thread",
            labelIds: ["INBOX"],
            snippet: plainText,
            historyId: "12345",
            internalDate: "1704067200000",
            payload: MessagePart(
                partId: "0",
                mimeType: "multipart/alternative",
                filename: nil,
                headers: [
                    MessageHeader(name: "Subject", value: "Recovered HTML test"),
                    MessageHeader(name: "From", value: "newsletter@example.com"),
                    MessageHeader(name: "To", value: "person@example.com")
                ],
                body: nil,
                parts: [
                    MessagePart(
                        partId: "0.0",
                        mimeType: "text/plain",
                        filename: nil,
                        headers: nil,
                        body: MessageBody(
                            size: plainText.count,
                            data: plainText.data(using: .utf8)?.base64EncodedString(),
                            attachmentId: nil
                        ),
                        parts: nil
                    ),
                    MessagePart(
                        partId: "0.1",
                        mimeType: "text/html",
                        filename: nil,
                        headers: htmlPartHeaders,
                        body: MessageBody(
                            size: 0,
                            data: nil,
                            attachmentId: attachmentId
                        ),
                        parts: nil
                    )
                ] + extraParts
            ),
            sizeEstimate: plainText.count
        )
    }

    private func makePlainTextOnlyMessage(id: String) -> GmailMessage {
        let plainText = "Plain text body"

        return GmailMessage(
            id: id,
            threadId: "\(id)-thread",
            labelIds: ["INBOX"],
            snippet: plainText,
            historyId: "12345",
            internalDate: "1704067200000",
            payload: MessagePart(
                partId: "0",
                mimeType: "text/plain",
                filename: nil,
                headers: [
                    MessageHeader(name: "Content-Type", value: "text/plain; charset=utf-8")
                ],
                body: MessageBody(
                    size: plainText.count,
                    data: plainText.data(using: .utf8)?.base64EncodedString(),
                    attachmentId: nil
                ),
                parts: nil
            ),
            sizeEstimate: plainText.count
        )
    }

    private func makeHTMLCandidatesMessage(id: String, htmlParts: [MessagePart]) -> GmailMessage {
        GmailMessage(
            id: id,
            threadId: "\(id)-thread",
            labelIds: ["INBOX"],
            snippet: "Multiple HTML candidates",
            historyId: "12345",
            internalDate: "1704067200000",
            payload: MessagePart(
                partId: "0",
                mimeType: "multipart/alternative",
                filename: nil,
                headers: nil,
                body: nil,
                parts: htmlParts
            ),
            sizeEstimate: htmlParts.reduce(0) { total, part in
                total + (part.body?.size ?? 0)
            }
        )
    }

    private func inlineHTMLPart(partId: String, html: String) -> MessagePart {
        MessagePart(
            partId: partId,
            mimeType: "text/html",
            filename: nil,
            headers: nil,
            body: MessageBody(
                size: html.count,
                data: Data(html.utf8).base64EncodedString(),
                attachmentId: nil
            ),
            parts: nil
        )
    }

    private func inlineRawSourcePart(
        partId: String,
        mimeType: String = "message/rfc822",
        rawSource: String
    ) -> MessagePart {
        MessagePart(
            partId: partId,
            mimeType: mimeType,
            filename: nil,
            headers: [
                MessageHeader(name: "Content-Type", value: mimeType)
            ],
            body: MessageBody(
                size: rawSource.count,
                data: Data(rawSource.utf8).base64EncodedString(),
                attachmentId: nil
            ),
            parts: nil
        )
    }

    private func attachmentHTMLPart(partId: String, attachmentId: String) -> MessagePart {
        attachmentPart(partId: partId, mimeType: "text/html", attachmentId: attachmentId)
    }

    private func htmlFileAttachmentPart(partId: String, attachmentId: String) -> MessagePart {
        MessagePart(
            partId: partId,
            mimeType: "text/html",
            filename: "attached-document.html",
            headers: [
                MessageHeader(name: "Content-Disposition", value: "attachment; filename=\"attached-document.html\"")
            ],
            body: MessageBody(
                size: 0,
                data: nil,
                attachmentId: attachmentId
            ),
            parts: nil
        )
    }

    private func attachmentPart(partId: String, mimeType: String, attachmentId: String) -> MessagePart {
        MessagePart(
            partId: partId,
            mimeType: mimeType,
            filename: nil,
            headers: nil,
            body: MessageBody(
                size: 0,
                data: nil,
                attachmentId: attachmentId
            ),
            parts: nil
        )
    }
}

private actor HTMLRecoveryUncooperativeAttachmentGate {
    private let data: Data
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Data, Never>] = []

    init(data: Data) {
        self.data = data
    }

    func waitForReleaseIgnoringCancellation() async -> Data {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume(returning: data) }
    }
}

private final class HTMLRecoveryThreadSafeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
