import XCTest
import CoreData
@testable import esc_chatmail

final class MessageBubbleLoaderTests: XCTestCase {
    func testForwardedDisplayContent_receivedAndOwnForwards_matchSharedRule() {
        let body = """
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: Synthetic

        Synthetic details for the meeting.
        """
        for isFromMe in [false, true] {
            let request = MessageBubbleContentRequest(
                messageID: UUID().uuidString, bodyText: body, chatPreviewText: "Please read",
                bodyStorageURI: nil, cleanedSnippet: nil, snippet: nil, subject: "Fwd: Synthetic",
                senderName: nil, hasHTMLSource: false, hasAttachments: false, isFromMe: isFromMe,
                isForwardedEmail: true, isLikelyCalendarInvite: false, effectiveSenderEmail: nil,
                attachmentSnapshots: []
            )
            let actual = MessageBubbleLoader().forwardedDisplayContent(from: request)
            let expected = ForwardedRowSummary.parse(isFromMe: isFromMe, chatPreviewText: "Please read", bodyText: body, cleanedSnippet: nil, snippet: nil)
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(actual?.subject, "Synthetic")
            XCTAssertEqual(actual?.leadInText, "Please read")
        }
    }


    /// The loader is a Sendable class (not an actor) precisely so concurrent
    /// per-row loads don't serialize; this pins that concurrent use from many
    /// tasks stays correct (races would surface here under the sanitizer).
    func testLoadSenderInfo_isSafeUnderConcurrentUse() async {
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let names = await withTaskGroup(of: String.self) { group in
            for index in 0..<32 {
                group.addTask {
                    let result = await loader.loadSenderInfo(
                        from: MessageBubbleSenderRequest(
                            email: "sender\(index)@example.com",
                            personDisplayName: nil,
                            headerDisplayName: "Sender \(index)"
                        )
                    )
                    return result.name ?? "<nil>"
                }
            }
            var collected: [String] = []
            for await name in group {
                collected.append(name)
            }
            return collected
        }

        XCTAssertEqual(names.count, 32)
        XCTAssertEqual(Set(names).count, 32, "each request should resolve its own sender name")
    }

    func testLoadSenderInfo_noDisplayNameOrContactUsesUnknownSender() async {
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadSenderInfo(
            from: MessageBubbleSenderRequest(
                email: "john.smith@example.com",
                personDisplayName: nil
            )
        )

        XCTAssertEqual(result.name, "Unknown Sender")
    }

    func testLoadSenderInfo_usesExplicitHeaderDisplayName() async {
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadSenderInfo(
            from: MessageBubbleSenderRequest(
                email: "john.smith@example.com",
                personDisplayName: nil,
                headerDisplayName: "John Smith"
            )
        )

        XCTAssertEqual(result.name, "John Smith")
    }

    func testLoadSenderInfo_preservesExplicitBrandNameMatchingEmailLocalPart() async {
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadSenderInfo(
            from: MessageBubbleSenderRequest(
                email: "a16z@substack.com",
                personDisplayName: nil,
                headerDisplayName: "a16z"
            )
        )

        XCTAssertEqual(result.name, "a16z")
    }

    func testLoadSenderInfo_omitsPlainRawLocalPartHeaderName() async {
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let storedNameResult = await loader.loadSenderInfo(
            from: MessageBubbleSenderRequest(
                email: "john@example.com",
                personDisplayName: "John Appleseed",
                headerDisplayName: "john"
            )
        )
        let fallbackResult = await loader.loadSenderInfo(
            from: MessageBubbleSenderRequest(
                email: "noreply@example.com",
                personDisplayName: nil,
                headerDisplayName: "noreply"
            )
        )

        XCTAssertEqual(storedNameResult.name, "John Appleseed")
        XCTAssertEqual(fallbackResult.name, "Unknown Sender")
    }

    func testLoadSenderInfo_contactNameOverridesMissingHeaderName() async {
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [
                "john.smith@example.com": ContactMatch(
                    displayName: "Address Book John",
                    email: "john.smith@example.com",
                    imageData: nil,
                    contactIdentifier: "contact-john"
                )
            ])
        )

        let result = await loader.loadSenderInfo(
            from: MessageBubbleSenderRequest(
                email: "john.smith@example.com",
                personDisplayName: nil
            )
        )

        XCTAssertEqual(result.name, "Address Book John")
    }

    func testLoadSenderInfo_prefersContactNameOverHeaderName() async {
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [
                "bubble-priority@example.com": ContactMatch(
                    displayName: "Address Book Name",
                    email: "bubble-priority@example.com",
                    imageData: nil,
                    contactIdentifier: "contact-bubble"
                )
            ])
        )

        let result = await loader.loadSenderInfo(
            from: MessageBubbleSenderRequest(
                email: "bubble-priority@example.com",
                personDisplayName: nil,
                headerDisplayName: "Header Alias"
            )
        )

        XCTAssertEqual(result.name, "Address Book Name")
    }

    func testLoadContent_incomingMessagePrefersChatPreviewTextOverRuntimeBodyText() async {
        let messageId = "bubble-chat-preview-primary-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: "Runtime body fallback",
                chatPreviewText: "Canonical chat preview\n\nSecond line",
                bodyStorageURI: nil,
                cleanedSnippet: "List-safe fallback",
                snippet: "Snippet fallback",
                subject: "Chat preview",
                senderName: "Alice Example",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Canonical chat preview\n\nSecond line")
        XCTAssertFalse(result.hasRichHTMLContent)
    }

    func testLoadContent_populatedChatPreviewTextUsesStoredTextWithoutHTMLRecovery() async {
        let messageId = "bubble-chat-preview-no-recovery-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        let recoverer = CountingHTMLContentRecoverer(
            recoveredHTMLByMessageID: [
                messageId: "<html><body><p>Recovered text that should not win</p></body></html>"
            ]
        )
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentRecoveryService: recoverer,
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: nil,
                chatPreviewText: "Canonical stored preview",
                bodyStorageURI: nil,
                cleanedSnippet: "Snippet fallback",
                snippet: "Snippet fallback",
                subject: "Stored preview",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Canonical stored preview")
        let recoveryCallCount = await recoverer.recoveryCallCount()
        XCTAssertEqual(recoveryCallCount, 0)
    }

    // MARK: - Shared-document links a row carries before its load

    /// A non-forwarded row with a stored preview mounts with links computed from its stored
    /// fields (`SharedDocumentLinkExtractor.storedRowLinks`): the bubble strips their URLs from
    /// its text and shows a card for each before the load has run. The load must then publish
    /// exactly those links, in that order. Any difference re-renders the mounted bubble when
    /// the load lands: a URL reappearing in the text, a card arriving, leaving or moving.
    ///
    /// Revert-check: dropping `bodyText` or `snippet` from the `bubbleLinks` call in
    /// `SharedDocumentLinkExtractor.storedRowLinks` fails the body-only and snippet-only rows.
    /// From the other side, in `MessageBubbleLoader.loadContent`, a nil
    /// `sharedDocumentLinkBodyText`, or a `sharedDocumentLinkSnippet` read from
    /// `request.cleanedSnippet`, fails the same rows on both assertions.
    ///
    /// HONEST SCOPE: the two sides are equal by construction (both call
    /// `SharedDocumentLinkExtractor.bubbleLinks`), so this cannot tell a shared definition from
    /// two copies that behave alike. What it pins is that both feed it the same three stored
    /// fields, and what those fields yield.
    func testLoadContent_storedPreviewRow_publishesTheLinksTheRowCarriesBeforeItsLoad() async {
        struct Row {
            let name: String
            let chatPreviewText: String
            var bodyText: String? = "Plain body"
            var snippet: String? = "Plain snippet"
            var isFromMe = false
            var hasHTMLSource = false
            let expectedIDs: [String]
        }
        let rows = [
            Row(
                name: "link in the preview",
                chatPreviewText: "Here is the doc: https://docs.google.com/document/d/doc1/edit",
                expectedIDs: ["googleDoc|doc1"]
            ),
            Row(
                name: "link only in the body",
                chatPreviewText: "See the plan",
                bodyText: "See the plan\n\nhttps://docs.google.com/spreadsheets/d/sheet1/edit",
                expectedIDs: ["googleSheet|sheet1"]
            ),
            Row(
                name: "link only in the snippet",
                chatPreviewText: "See the deck",
                bodyText: nil,
                snippet: "See the deck https://docs.google.com/presentation/d/deck1/edit",
                expectedIDs: ["googleSlides|deck1"]
            ),
            Row(
                name: "one link per field, in the bubble's order of preference",
                chatPreviewText: "Deck https://docs.google.com/presentation/d/deck2/edit",
                bodyText: "Doc https://docs.google.com/document/d/doc2/edit",
                snippet: "Sheet https://docs.google.com/spreadsheets/d/sheet2/edit",
                expectedIDs: ["googleSlides|deck2", "googleDoc|doc2", "googleSheet|sheet2"]
            ),
            Row(
                name: "one document linked from preview and body",
                chatPreviewText: "Doc https://docs.google.com/document/d/doc3/edit",
                bodyText: "Doc https://docs.google.com/document/d/doc3/edit?usp=sharing\n\n> quoted",
                expectedIDs: ["googleDoc|doc3"]
            ),
            Row(
                name: "more links than a bubble shows",
                chatPreviewText: (1...3)
                    .map { "https://docs.google.com/document/d/first\($0)/edit" }
                    .joined(separator: "\n"),
                bodyText: (1...3)
                    .map { "https://docs.google.com/document/d/second\($0)/edit" }
                    .joined(separator: "\n"),
                expectedIDs: ["googleDoc|first1", "googleDoc|first2", "googleDoc|first3", "googleDoc|second1"]
            ),
            Row(
                name: "preview padded with whitespace",
                chatPreviewText: " \n https://drive.google.com/drive/folders/folder1 \n",
                expectedIDs: ["googleDriveFolder|folder1"]
            ),
            Row(
                name: "own reply as Gmail echoes it, with an HTML source",
                chatPreviewText: "Sharing https://docs.google.com/document/d/doc4/edit",
                isFromMe: true,
                hasHTMLSource: true,
                expectedIDs: ["googleDoc|doc4"]
            ),
            Row(
                name: "host mentioned with no document link",
                chatPreviewText: "I found it on google.com, see https://www.google.com/search?q=plan",
                expectedIDs: []
            ),
            Row(name: "no links", chatPreviewText: "Lunch tomorrow?", expectedIDs: [])
        ]
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentRecoveryService: MockHTMLContentRecoverer(recoveredHTMLByMessageID: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        for row in rows {
            let messageId = "bubble-stored-links-\(UUID().uuidString)"
            await RenderedMessageCache.shared.invalidate(messageId: messageId)
            let request = MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: row.bodyText,
                chatPreviewText: row.chatPreviewText,
                bodyStorageURI: nil,
                cleanedSnippet: "Cleaned snippet",
                snippet: row.snippet,
                subject: "Re: Plan",
                senderName: "Alice Example",
                hasHTMLSource: row.hasHTMLSource,
                hasAttachments: false,
                isFromMe: row.isFromMe,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )

            let result = await loader.loadContent(from: request)

            XCTAssertTrue(result.isComplete, row.name)
            XCTAssertEqual(result.sharedDocumentLinks.map(\.id), row.expectedIDs, row.name)
            XCTAssertEqual(
                result.sharedDocumentLinks,
                SharedDocumentLinkExtractor.storedRowLinks(
                    chatPreviewText: request.chatPreviewText,
                    bodyText: request.bodyText,
                    snippet: request.snippet,
                    isForwardedEmail: request.isForwardedEmail
                ),
                row.name
            )
        }
    }

    /// The same equality from a stored `Message`, through the path the transcript takes: the
    /// row model the bubble mounts with, and the content request that row model hands its load.
    ///
    /// Revert-check: mapping `storedSharedDocumentLinks: []` in `ChatMessageRowModelMapper.map`
    /// fails both rows; so does `Message.storedSharedDocumentLinks` reading `cleanedSnippet`
    /// where the load reads `snippet`, on the incoming row.
    @MainActor
    func testLoadContent_mappedRow_publishesTheLinksItsRowModelCarries() async throws {
        let stack = TestCoreDataStack()
        let viewContext = stack.makeMainQueueViewContext()
        let incoming = MessageBuilder()
            .withId("bubble-mapped-links-incoming-\(UUID().uuidString)")
            .withSubject("Re: Plan")
            .withBody("See the plan\n\nhttps://docs.google.com/document/d/mapped1/edit")
            .withSnippet("See the plan https://docs.google.com/spreadsheets/d/mapped2/edit")
            .build(in: viewContext)
        incoming.chatPreviewText = "See the plan"
        incoming.cleanedSnippet = "See the plan"
        let own = MessageBuilder()
            .withId("bubble-mapped-links-own-\(UUID().uuidString)")
            .withSubject("Re: Plan")
            .withBody("Sharing https://drive.google.com/file/d/mapped3/view")
            .withSnippet("Sharing https://drive.google.com/file/d/mapped3/view")
            .fromMe()
            .build(in: viewContext)
        own.chatPreviewText = "Sharing https://drive.google.com/file/d/mapped3/view"
        try viewContext.obtainPermanentIDs(for: [incoming, own])
        try viewContext.save()
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentRecoveryService: MockHTMLContentRecoverer(recoveredHTMLByMessageID: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let expectedIDs = [
            incoming.id: ["googleDoc|mapped1", "googleSheet|mapped2"],
            own.id: ["googleDriveFile|mapped3"]
        ]
        for row in ChatMessageRowModelMapper.map([incoming, own]) {
            await RenderedMessageCache.shared.invalidate(messageId: row.id)

            let result = await loader.loadContent(from: row.makeContentRequest())

            XCTAssertTrue(result.isComplete, row.id)
            XCTAssertEqual(row.storedSharedDocumentLinks.map(\.id), expectedIDs[row.id], row.id)
            XCTAssertEqual(result.sharedDocumentLinks, row.storedSharedDocumentLinks, row.id)
        }
    }

    /// Where stored fields do not decide a row's links, the row carries none and the load's
    /// are the only ones: a blank stored preview, whose load searches the text its
    /// compatibility path derives, and a forward, whose load searches its parsed lead-in. This
    /// is why the bubble takes the load's links once it has published instead of the row's
    /// throughout (`MessageDisplayPolicy.sharedDocumentLinks`): these rows would never show a
    /// card.
    ///
    /// Revert-check: in `SharedDocumentLinkExtractor.storedRowMayCarryLinks`, dropping the
    /// `MessagePreviewText.nonEmpty(chatPreviewText)` term fails the blank-preview request's
    /// final assertion, and dropping `!isForwardedEmail` fails the forward's.
    ///
    /// HONEST SCOPE: the first three assertions pin the loader's behavior for the two
    /// populations as it is today, which is what justifies excluding them. If the load ever
    /// published for them what stored fields give, the exclusions (and the swap a
    /// blank-preview row still shows) could go.
    func testLoadContent_blankPreviewOrForwardedRow_publishesLinksTheRowDoesNotCarry() async {
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )
        func request(
            chatPreviewText: String?,
            bodyText: String,
            subject: String,
            isForwardedEmail: Bool
        ) async -> MessageBubbleContentRequest {
            let messageId = "bubble-load-decided-links-\(UUID().uuidString)"
            await RenderedMessageCache.shared.invalidate(messageId: messageId)
            return MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: bodyText,
                chatPreviewText: chatPreviewText,
                bodyStorageURI: nil,
                cleanedSnippet: nil,
                snippet: nil,
                subject: subject,
                senderName: "Alice Example",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: isForwardedEmail,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        }
        let blankPreview = await request(
            chatPreviewText: nil,
            bodyText: "Here is the doc: https://docs.google.com/document/d/blank1/edit",
            subject: "Re: Plan",
            isForwardedEmail: false
        )
        let forwarded = await request(
            chatPreviewText: "FYI https://docs.google.com/document/d/leadin1/edit",
            bodyText: """
            FYI https://docs.google.com/document/d/leadin1/edit

            ---------- Forwarded message ---------
            From: Jane Example <jane@example.com>
            Date: Mon, Feb 16, 2026 at 5:56 PM
            Subject: Spring plans
            To: me@example.com

            The sheet: https://docs.google.com/spreadsheets/d/forwarded1/edit
            """,
            subject: "Fwd: Spring plans",
            isForwardedEmail: true
        )

        let blankPreviewResult = await loader.loadContent(from: blankPreview)
        let forwardedResult = await loader.loadContent(from: forwarded)

        XCTAssertEqual(blankPreviewResult.sharedDocumentLinks.map(\.id), ["googleDoc|blank1"])
        XCTAssertNotNil(forwardedResult.forwardedDisplayContent)
        XCTAssertEqual(
            forwardedResult.sharedDocumentLinks.map(\.id),
            ["googleDoc|leadin1"],
            "A forward's load searches its lead-in only, not the forwarded body"
        )
        for request in [blankPreview, forwarded] {
            XCTAssertTrue(
                SharedDocumentLinkExtractor.storedRowLinks(
                    chatPreviewText: request.chatPreviewText,
                    bodyText: request.bodyText,
                    snippet: request.snippet,
                    isForwardedEmail: request.isForwardedEmail
                ).isEmpty,
                request.subject ?? ""
            )
        }
    }

    func testLoadContent_htmlMessageMissingChatPreviewTextUsesDOMFallback() async {
        let messageId = "bubble-html-dom-fallback-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        _ = HTMLContentHandler.shared.saveHTML(
            """
            <html>
            <body>
              <p>Fresh DOM body.</p>
              <div class="gmail_quote">
                <p>Quoted content that should be removed.</p>
              </div>
            </body>
            </html>
            """,
            for: messageId
        )

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: nil,
                chatPreviewText: nil,
                bodyStorageURI: nil,
                cleanedSnippet: "Snippet fallback",
                snippet: "Snippet fallback",
                subject: "HTML fallback",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Fresh DOM body.")
    }

    func testLoadContent_plainTextOnlyMessageUsesNarrowLegacyCleanup() async {
        let messageId = "bubble-plain-text-only-fallback-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                Fresh reply.

                Sent from my iPhone

                On Tue, Jan 2, 2026 at 9:41 AM Alice Example <alice@example.com> wrote:
                > Old quoted content.
                """,
                chatPreviewText: nil,
                bodyStorageURI: nil,
                cleanedSnippet: "Fresh reply.",
                snippet: "Fresh reply.",
                subject: "Plain fallback",
                senderName: "Alice Example",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Fresh reply.")
    }

    func testLoadContent_outgoingOptimisticChatPreviewPreservesParagraphBreaks() async {
        let messageId = "bubble-outgoing-optimistic-preview-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let composedPreview = """
        First paragraph.

        Second paragraph.

        Third paragraph.
        """

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: "First paragraph.",
                chatPreviewText: composedPreview,
                bodyStorageURI: nil,
                cleanedSnippet: "First paragraph.",
                snippet: "First paragraph.",
                subject: "Optimistic send",
                senderName: "Me",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, composedPreview)
    }

    func testLoadContent_legacyRecordWithNilChatPreviewTextUsesBodyFallback() async {
        let messageId = "bubble-legacy-nil-chat-preview-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                Legacy body fallback.

                On Tue, Jan 2, 2026 at 9:41 AM Alice Example <alice@example.com> wrote:
                > Older reply.
                """,
                chatPreviewText: nil,
                bodyStorageURI: nil,
                cleanedSnippet: "Truncated snippet",
                snippet: "Truncated snippet",
                subject: "Legacy fallback",
                senderName: "Alice Example",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Legacy body fallback.")
    }

    func testLoadContent_blankChatPreviewTextFallsBackToProcessedLegacyText() async {
        let messageId = "bubble-blank-chat-preview-fallback-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: "Legacy processed fallback",
                chatPreviewText: " \n\t ",
                bodyStorageURI: nil,
                cleanedSnippet: "Snippet fallback",
                snippet: "Snippet fallback",
                subject: "Blank chat preview",
                senderName: "Alice Example",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Legacy processed fallback")
        XCTAssertFalse(result.hasRichHTMLContent)
    }

    func testLoadContent_incomingMessageFallsBackToRecoveredHTMLTextWhenChatPreviewMissing() async {
        let messageId = "bubble-recovered-preview-fallback-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentRecoveryService: MockHTMLContentRecoverer(
                recoveredHTMLByMessageID: [
                    messageId: "<html><body><p>Recovered HTML body</p></body></html>"
                ]
            ),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let request = MessageBubbleContentRequest(
            messageID: messageId,
            bodyText: nil,
            chatPreviewText: nil,
            bodyStorageURI: nil,
            cleanedSnippet: "Stale stored preview",
            snippet: "Stale stored preview",
            subject: "Recovered preview",
            senderName: "Alice Example",
            hasHTMLSource: true,
            hasAttachments: false,
            isFromMe: false,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            effectiveSenderEmail: "alice@example.com",
            attachmentSnapshots: []
        )

        let first = await loader.loadContent(from: request)
        let second = await loader.loadContent(from: request)

        XCTAssertEqual(first.fullTextContent, "Recovered HTML body")
        XCTAssertEqual(second.fullTextContent, "Recovered HTML body")
    }

    func testLoadContent_incomingMessageKeepsStoredChatPreviewWhenRecoveryFindsHTML() async {
        let messageId = "bubble-recovered-preview-primary-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentRecoveryService: MockHTMLContentRecoverer(
                recoveredHTMLByMessageID: [
                    messageId: "<html><body><p>Recovered HTML body</p></body></html>"
                ]
            ),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let request = MessageBubbleContentRequest(
            messageID: messageId,
            bodyText: nil,
            chatPreviewText: "Stale stored preview",
            bodyStorageURI: nil,
            cleanedSnippet: "Stale stored preview",
            snippet: "Stale stored preview",
            subject: "Recovered preview",
            senderName: "Alice Example",
            hasHTMLSource: true,
            hasAttachments: false,
            isFromMe: false,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            effectiveSenderEmail: "alice@example.com",
            attachmentSnapshots: []
        )

        let first = await loader.loadContent(from: request)
        let second = await loader.loadContent(from: request)

        XCTAssertEqual(first.fullTextContent, "Stale stored preview")
        XCTAssertEqual(second.fullTextContent, "Stale stored preview")
    }

    func testLoadContent_storedChatPreviewClassifiesDirectHTMLBodyFallback() async {
        let messageId = "bubble-direct-html-rich-preview-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        let directHTML = """
        <!DOCTYPE html>
        <html>
        <body>
          <section>
            <table role="presentation" width="100%">
              <tr><td><h1>Statement ready</h1></td></tr>
              <tr><td><p>Your monthly account statement is now available.</p></td></tr>
              <tr><td><a href="https://example.com/review">Review statement</a></td></tr>
            </table>
          </section>
        </body>
        </html>
        """

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: directHTML,
                chatPreviewText: "Statement ready",
                bodyStorageURI: nil,
                cleanedSnippet: "Statement ready",
                snippet: "Statement ready",
                subject: "Statement ready",
                senderName: "Example Bank",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alerts@examplebank.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Statement ready")
        XCTAssertTrue(result.hasRichHTMLContent)
        XCTAssertFalse(result.htmlAnalysis.hasHTMLSource)
    }

    func testLoadContent_storedChatPreviewCleansQuotesBeforeRichClassification() async {
        let messageId = "bubble-rich-quote-cleanup-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        _ = HTMLContentHandler.shared.saveHTML(
            """
            <!DOCTYPE html>
            <html>
            <body>
              <p>Sounds good to me.</p>
              <div class="gmail_quote">
                <section>
                  <table role="presentation" width="100%">
                    <tr><td><h1>Weekly newsletter</h1></td></tr>
                    <tr><td><p>\(String(repeating: "Quoted newsletter copy. ", count: 30))</p></td></tr>
                    <tr><td><a href="https://example.com/unsubscribe">Unsubscribe</a></td></tr>
                  </table>
                </section>
              </div>
            </body>
            </html>
            """,
            for: messageId
        )

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: nil,
                chatPreviewText: "Sounds good to me.",
                bodyStorageURI: nil,
                cleanedSnippet: "Sounds good to me.",
                snippet: "Sounds good to me.",
                subject: "Re: Weekly newsletter",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Sounds good to me.")
        XCTAssertFalse(result.hasRichHTMLContent)
    }

    func testLoadContent_rawEmailSourceWithEmbeddedHTML_marksRichContent() async {
        let messageId = "bubble-raw-html-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let rawSource = """
        Delivered-To: person@example.com
        Received: by 2002:a05:6e04:71a:b0:3ac:63b9:5e27 with SMTP id o26csp2106356imz;
        X-Received: by 2002:ac8:7dd4:0:b0:503:4257:da03 with SMTP id d75a77;
        Return-Path: <newsletter@example.com>
        MIME-Version: 1.0
        Content-Type: multipart/alternative; boundary="newsletter-boundary-123"

        --newsletter-boundary-123
        Content-Type: text/plain; charset="utf-8"
        Content-Transfer-Encoding: quoted-printable

        Example Museum
        View in Browser
        Tickets are now on sale for the Spring Documentary Festival
        Learn More
        Unsubscribe

        --newsletter-boundary-123
        Content-Type: text/html; charset="utf-8"
        Content-Transfer-Encoding: quoted-printable

        <!DOCTYPE html>
        <html>
        <body>
          <table role=3D"presentation" width=3D"100%">
            <tr>
              <td>
                <p>View in Browser</p>
                <h1>Tickets are now on sale for the Spring Documentary Festival</h1>
                <p>Join us for a showcase of outstanding documentary films and immersive conversations around the world.</p>
                <table role=3D"presentation">
                  <tr><td><a href=3D"https://example.com/learn-more">Learn More</a></td></tr>
                </table>
                <p><a href=3D"https://example.com/unsubscribe">Unsubscribe</a> | <a href=3D"https://example.com/preferences">Manage Preferences</a></p>
              </td>
            </tr>
          </table>
        </body>
        </html>

        --newsletter-boundary-123--
        """

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: rawSource,
                bodyStorageURI: nil,
                cleanedSnippet: "Tickets are now on sale for the Spring Documentary Festival",
                snippet: "Tickets are now on sale for the Spring Documentary Festival",
                subject: "Spring Documentary Festival",
                senderName: "Example Museum",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "newsletter@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertTrue(result.hasRichHTMLContent)
        XCTAssertTrue(result.fullTextContent?.contains("Tickets are now on sale for the Spring Documentary Festival") == true)
        XCTAssertFalse(result.htmlAnalysis.hasHTMLSource)
    }

    func testLoadContent_staleNewsletterFallbackText_recoversRichHTML() async throws {
        let messageId = "bubble-stale-fallback-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let staleFallbackURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bubble-stale-fallback-\(UUID().uuidString).html")
        defer {
            try? FileManager.default.removeItem(at: staleFallbackURL)
        }

        try staleBubbleFallbackHTML.write(to: staleFallbackURL, atomically: true, encoding: .utf8)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentRecoveryService: MockHTMLContentRecoverer(
                recoveredHTMLByMessageID: [
                    messageId: """
                    <!DOCTYPE html>
                    <html>
                    <body>
                      <table role="presentation" width="100%">
                        <tr><td><h1>Tickets are now on sale for the 2026 Margaret Mead Film Festival</h1></td></tr>
                        <tr><td><p>View in Browser</p></td></tr>
                        <tr><td><p><a href="https://example.com/unsubscribe">Unsubscribe</a></p></td></tr>
                      </table>
                    </body>
                    </html>
                    """
                ]
            )
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                American Museum of Natural History
                https://e.wordfly.com/click?sid=abc123

                View in Browser
                https://e.wordfly.com/view?sid=abc123

                Manage Subscriptions
                https://e.wordfly.com/preferences?sid=abc123

                Privacy Policy
                https://e.wordfly.com/privacy?sid=abc123
                """,
                bodyStorageURI: staleFallbackURL.absoluteString,
                cleanedSnippet: "Tickets Now On Sale for the Margaret Mead Film Festival",
                snippet: "Tickets Now On Sale for the Margaret Mead Film Festival",
                subject: "Tickets Now On Sale",
                senderName: "American Museum of Natural History",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "publicprograms@email.amnh.org",
                attachmentSnapshots: []
            )
        )

        XCTAssertTrue(result.hasRichHTMLContent)
        XCTAssertTrue(result.fullTextContent?.contains("Tickets are now on sale for the 2026 Margaret Mead Film Festival") == true)
        XCTAssertTrue(result.htmlAnalysis.hasHTMLSource)
    }

    func testLoadContent_cachedEmptySourceFalseUsesCurrentNewsletterSnippetFallback() async throws {
        let messageId = "bubble-empty-source-newsletter-fallback-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)

        let sourceSignature = MessageBubbleContentSource.contentSourceSignature(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            handler: HTMLContentHandler.shared
        )
        XCTAssertEqual(sourceSignature, "empty")

        // Revert-check: the stale-newsletter bypass (`isStaleNewsletterFallback`)
        // on the RenderedMessageCache hit in loadCompatibilityContent.
        await RenderedMessageCache.shared.storeChatBubbleText(
            RenderedMessageChatBubbleText(plainText: "Ordinary cached preview", hasRichContent: false),
            messageId: messageId,
            sourceSignature: sourceSignature,
            variantKey: MessageBubbleContentSource.chatBubblePreviewVariantKey(for: .unknown)
        )

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentRecoveryService: MockHTMLContentRecoverer(
                recoveredHTMLByMessageID: [
                    messageId: """
                    <!DOCTYPE html>
                    <html>
                    <body>
                      <table role="presentation" width="100%">
                        <tr><td><h1>Recovered newsletter preview</h1></td></tr>
                        <tr><td><p>View in Browser</p></td></tr>
                        <tr><td><p><a href="https://example.com/unsubscribe">Unsubscribe</a></p></td></tr>
                      </table>
                    </body>
                    </html>
                    """
                ]
            ),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: nil,
                bodyStorageURI: nil,
                cleanedSnippet: "Tickets Now On Sale",
                snippet: """
                American Museum of Natural History
                https://e.wordfly.com/click?sid=abc123

                View in Browser
                https://e.wordfly.com/view?sid=abc123

                Manage Subscriptions
                https://e.wordfly.com/preferences?sid=abc123
                """,
                subject: "Tickets Now On Sale",
                senderName: "American Museum of Natural History",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "publicprograms@email.amnh.org",
                attachmentSnapshots: []
            )
        )

        XCTAssertTrue(result.hasRichHTMLContent)
        XCTAssertTrue(result.fullTextContent?.contains("Recovered newsletter preview") == true)
        XCTAssertTrue(result.htmlAnalysis.hasHTMLSource)

        await RenderedMessageCache.shared.invalidate(messageId: messageId)
    }

    func testLoadContent_outgoingForwardedMessage_returnsStructuredForwardPreview() async {
        let messageId = "bubble-forwarded-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                FYI

                ---------- Forwarded message ---------
                From: Jane Example &lt;jane@example.com&gt;
                Date: Mon, Feb 16, 2026 at 5:56 PM
                Subject: Spring plans
                To: me@example.com

                Looking forward to seeing you there.
                """,
                bodyStorageURI: nil,
                cleanedSnippet: "FYI",
                snippet: "FYI ---------- Forwarded message --------- From: Jane Example",
                subject: "Fwd: Spring plans",
                senderName: "Me",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "FYI")
        XCTAssertFalse(result.hasRichHTMLContent)
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Spring plans")
        XCTAssertEqual(
            result.forwardedDisplayContent?.previewSnippet,
            "Looking forward to seeing you there."
        )
        XCTAssertTrue(result.sharedDocumentLinks.isEmpty)
    }

    func testLoadContent_incomingForwardedMessage_returnsStructuredForwardPreview() async {
        let messageId = "bubble-incoming-forwarded-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                Sent from my iPhone.

                Begin forwarded message:

                From: Jane Example <jane@example.com>
                Date: Wed, Apr 22, 2026 at 8:12 AM
                To: Kevin Thau <kevin@example.com>
                Subject: Dinner reservation

                Your table is confirmed for 7:30 PM.
                """,
                bodyStorageURI: nil,
                cleanedSnippet: "Sent from my iPhone. Begin forwarded message:",
                snippet: "Sent from my iPhone. Begin forwarded message: From: Jane Example",
                subject: "Fwd: Dinner reservation",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Sent from my iPhone.")
        XCTAssertFalse(result.hasRichHTMLContent)
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(result.forwardedDisplayContent?.senderEmail, "jane@example.com")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Dinner reservation")
        XCTAssertEqual(result.forwardedDisplayContent?.recipientSummary, "Kevin Thau")
        XCTAssertEqual(
            result.forwardedDisplayContent?.previewSnippet,
            "Your table is confirmed for 7:30 PM."
        )
        XCTAssertTrue(result.htmlAnalysis.hasHTMLSource)
    }

    func testLoadContent_incomingLongForwardedMessage_returnsCompactStructuredSummary() async {
        let messageId = "bubble-incoming-long-forward-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                FYI

                ---------- Forwarded message ---------
                From: Brynn Example <brynn@example.com>
                Date: Sat, Aug 1, 2026 at 9:00 AM
                Subject: Weekend plans
                To: olga@example.com

                Hi Olga,

                Here is the first paragraph of the plan with all of the details we discussed.

                And here is a second paragraph that a 180-character preview snippet would have cut off entirely, including the closing question about whether Saturday afternoon still works.
                """,
                bodyStorageURI: nil,
                cleanedSnippet: "FYI",
                snippet: "FYI ---------- Forwarded message ---------",
                subject: "Fwd: Weekend plans",
                senderName: "Alice Example",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "FYI")
        XCTAssertFalse(result.hasRichHTMLContent)
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Brynn Example")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Weekend plans")
        let previewSnippet = result.forwardedDisplayContent?.previewSnippet ?? ""
        XCTAssertTrue(
            previewSnippet.hasPrefix("Hi Olga, Here is the first paragraph"),
            "Unexpected preview: \(previewSnippet)"
        )
        XCTAssertLessThanOrEqual(previewSnippet.count, 183)
        XCTAssertTrue(previewSnippet.hasSuffix("..."))
        XCTAssertFalse(previewSnippet.contains("whether Saturday afternoon still works"))
    }

    func testLoadContent_structuredChatPreviewForward_keepsPreviewSnippetOverRawBodyTail() async {
        let messageId = "bubble-forwarded-structured-preview-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        // The persisted preview is already the bounded transcript source. A
        // longer raw body must not be injected into the forwarded card.
        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                FYI

                ---------- Forwarded message ---------
                From: Brynn Example <brynn@example.com>
                Date: Sat, Aug 1, 2026 at 9:00 AM
                Subject: Weekend plans
                To: olga@example.com

                Hi Olga,

                Here is the complete second paragraph that the persisted preview truncated away entirely.
                """,
                chatPreviewText: """
                FYI

                ---------- Forwarded message ---------
                From: Brynn Example <brynn@example.com>
                Date: Sat, Aug 1, 2026 at 9:00 AM
                Subject: Weekend plans
                To: olga@example.com

                Hi Olga,
                """,
                bodyStorageURI: nil,
                cleanedSnippet: "FYI",
                snippet: "FYI ---------- Forwarded message ---------",
                subject: "Fwd: Weekend plans",
                senderName: "Alice Example",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "FYI")
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Brynn Example")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Weekend plans")
        XCTAssertEqual(result.forwardedDisplayContent?.previewSnippet, "Hi Olga,")
    }

    func testLoadContent_incomingForwardedMessageWithOutlookHeaders_returnsStructuredForwardPreview() async {
        let messageId = "bubble-incoming-forwarded-outlook-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                FYI - Cargo received our motion today.

                From: Alex Dietrich <adietrich@example.com>
                Sent: Monday, June 15, 2026 3:46 PM
                To: KCargo <kcargo@example.com>
                Cc: Monica Mazzei <mmazzei@example.com>
                Subject: Thau - Respondent's RFO to Terminate

                Dear Counsel,

                Please use the Sharefile link below to access Respondent's Request for Order.
                """,
                bodyStorageURI: nil,
                cleanedSnippet: "FYI - Cargo received our motion today.",
                snippet: "FYI - Cargo received our motion today. From: Alex Dietrich",
                subject: "FW: Thau - Respondent's RFO to Terminate",
                senderName: "Monica Mazzei",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "monica@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "FYI - Cargo received our motion today.")
        XCTAssertFalse(result.hasRichHTMLContent)
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Alex Dietrich")
        XCTAssertEqual(result.forwardedDisplayContent?.senderEmail, "adietrich@example.com")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Thau - Respondent's RFO to Terminate")
        XCTAssertEqual(result.forwardedDisplayContent?.recipientSummary, "KCargo")
        XCTAssertEqual(
            result.forwardedDisplayContent?.previewSnippet,
            "Dear Counsel, Please use the Sharefile link below to access Respondent's Request for Order."
        )
        XCTAssertTrue(result.htmlAnalysis.hasHTMLSource)
    }

    func testLoadContent_forwardedMessagePrefersStructuredChatPreviewOverStaleBodyText() async {
        let messageId = "bubble-forwarded-chat-preview-primary-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                Stale body lead-in.

                Begin forwarded message:

                From: Stale Sender <stale@example.com>
                Date: Wed, Apr 22, 2026 at 8:12 AM
                Subject: Stale reservation

                Stale forwarded preview.
                """,
                chatPreviewText: """
                Canonical chat lead-in.

                Begin forwarded message:

                From: Jane Example <jane@example.com>
                Date: Wed, Apr 22, 2026 at 8:12 AM
                To: Kevin Thau <kevin@example.com>
                Subject: Dinner reservation

                Your table is confirmed for 7:30 PM.
                """,
                bodyStorageURI: nil,
                cleanedSnippet: "Stale body lead-in. Begin forwarded message:",
                snippet: "Stale body lead-in. Begin forwarded message: From: Stale Sender",
                subject: "Fwd: Dinner reservation",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Canonical chat lead-in.")
        XCTAssertEqual(result.forwardedDisplayContent?.leadInText, "Canonical chat lead-in.")
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(result.forwardedDisplayContent?.senderEmail, "jane@example.com")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Dinner reservation")
        XCTAssertEqual(
            result.forwardedDisplayContent?.previewSnippet,
            "Your table is confirmed for 7:30 PM."
        )
    }

    func testLoadContent_forwardedMessageUsesChatPreviewLeadInWithBodyHeaderFallback() async {
        let messageId = "bubble-forwarded-chat-preview-lead-in-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                Stale raw lead-in.

                ---------- Forwarded message ---------
                From: Jane Example <jane@example.com>
                Date: Wed, Apr 22, 2026 at 8:12 AM
                Subject: Dinner reservation
                To: Kevin Thau <kevin@example.com>

                Your table is confirmed for 7:30 PM.
                """,
                chatPreviewText: "Canonical chat lead-in.",
                bodyStorageURI: nil,
                cleanedSnippet: "Stale raw lead-in. ---------- Forwarded message ---------",
                snippet: "Stale raw lead-in. ---------- Forwarded message --------- From: Jane Example",
                subject: "Fwd: Dinner reservation",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Canonical chat lead-in.")
        XCTAssertEqual(result.forwardedDisplayContent?.leadInText, "Canonical chat lead-in.")
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Dinner reservation")
        XCTAssertEqual(result.forwardedDisplayContent?.recipientSummary, "Kevin Thau")
    }

    func testLoadContent_forwardedMessageWithBlankChatPreviewUsesBodyTextFallback() async {
        let messageId = "bubble-forwarded-blank-chat-preview-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                Body fallback lead-in.

                ---------- Forwarded message ---------
                From: Jane Example <jane@example.com>
                Date: Wed, Apr 22, 2026 at 8:12 AM
                Subject: Dinner reservation

                Your table is confirmed for 7:30 PM.
                """,
                chatPreviewText: " \n\t ",
                bodyStorageURI: nil,
                cleanedSnippet: "Body fallback lead-in.",
                snippet: "Body fallback lead-in. ---------- Forwarded message --------- From: Jane Example",
                subject: "Fwd: Dinner reservation",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Body fallback lead-in.")
        XCTAssertEqual(result.forwardedDisplayContent?.leadInText, "Body fallback lead-in.")
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Dinner reservation")
    }

    func testLoadContent_forwardedMessageUsesCleanedSnippetBeforeSnippet() async {
        let messageId = "bubble-forwarded-cleaned-snippet-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: nil,
                bodyStorageURI: nil,
                cleanedSnippet: "FYI ---------- Forwarded message --------- From: Jane Example <jane@example.com> Date: Wed, Apr 22, 2026 at 8:12 AM Subject: Dinner reservation To: Kevin Thau <kevin@example.com> Your table is confirmed for 7:30 PM.",
                snippet: "FYI",
                subject: "Fwd: Dinner reservation",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "FYI")
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Dinner reservation")
        XCTAssertEqual(result.forwardedDisplayContent?.recipientSummary, "Kevin Thau")
        XCTAssertEqual(
            result.forwardedDisplayContent?.previewSnippet,
            "Your table is confirmed for 7:30 PM."
        )
    }

    func testLoadContent_forwardedMessageWithUnparseableBodyDoesNotProduceStructuredPreview() async {
        let messageId = "bubble-unparseable-forwarded-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: "Can you take a look at this?",
                bodyStorageURI: nil,
                cleanedSnippet: "Can you take a look at this?",
                snippet: "Can you take a look at this?",
                subject: "Fwd: Dinner reservation",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertNil(result.forwardedDisplayContent)
        XCTAssertEqual(result.fullTextContent, "Can you take a look at this?")
        XCTAssertTrue(result.htmlAnalysis.hasHTMLSource)
    }

    func testLoadContent_incomingUnparsedForwardedStoredPreviewClassifiesBodyFallbackHTML() async {
        let messageId = "bubble-unparsed-forwarded-rich-html-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        HTMLContentHandler.shared.deleteHTML(for: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                <!DOCTYPE html>
                <html>
                <body>
                  <section>
                    <table role="presentation" width="100%">
                      <tr><td><h1>Reserve your table</h1></td></tr>
                      <tr><td><p>Your reservation details are ready to review.</p></td></tr>
                      <tr><td><a href="https://example.com/review">Review details</a></td></tr>
                    </table>
                  </section>
                </body>
                </html>
                """,
                chatPreviewText: "Reservation details",
                bodyStorageURI: nil,
                cleanedSnippet: "Reservation details",
                snippet: "Reservation details",
                subject: "Fwd: Dinner reservation",
                senderName: "Alice Example",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertNil(result.forwardedDisplayContent)
        XCTAssertEqual(result.fullTextContent, "Reservation details")
        XCTAssertTrue(result.hasRichHTMLContent)
        XCTAssertFalse(result.htmlAnalysis.hasHTMLSource)
        XCTAssertTrue(
            MessageDisplayPolicy.shouldShowHTMLPreview(.init(
                hasHTMLSource: result.htmlAnalysis.hasHTMLSource,
                isForwardedEmail: true,
                isNewsletter: false,
                hasRichHTMLContent: result.hasRichHTMLContent,
                isFromMe: false,
                isOneToOneConversation: true,
                subject: "Fwd: Dinner reservation",
                senderEmail: "alice@example.com"
            ))
        )
    }

    func testLoadContent_outgoingSnippetBodyKeepsLoadedHTMLText() async throws {
        let messageId = "bubble-outgoing-snippet-body-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let htmlURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bubble-outgoing-snippet-body-\(UUID().uuidString).html")
        defer {
            try? FileManager.default.removeItem(at: htmlURL)
        }

        try """
        <html>
        <body>
          <p>Can we please see alts for:</p>
          <p>Primary bedroom drapery</p>
          <p>Kitchen backsplash</p>
          <p>Thank you!</p>
        </body>
        </html>
        """.write(to: htmlURL, atomically: true, encoding: .utf8)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: "Can we please see alts for:",
                bodyStorageURI: htmlURL.absoluteString,
                cleanedSnippet: "Can we please see alts for:",
                snippet: "Can we please see alts for:",
                subject: "Re: Finish options",
                senderName: "Me",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        let visibleText = try XCTUnwrap(result.fullTextContent)
        XCTAssertTrue(visibleText.contains("Can we please see alts for:"))
        XCTAssertTrue(visibleText.contains("Primary bedroom drapery"))
        XCTAssertTrue(visibleText.contains("Kitchen backsplash"))
        XCTAssertTrue(visibleText.contains("Thank you!"))
        XCTAssertNotEqual(visibleText, "Can we please see alts for:")
    }

    func testLoadContent_outgoingStoredChatPreviewWinsOverRicherBodyText() async throws {
        let messageId = "bubble-outgoing-chat-preview-comparison-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let replyBody = """
        Can we please see alts for:

        Primary bedroom drapery
        Kitchen backsplash
        """

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: replyBody,
                chatPreviewText: "Can we please see alts for:",
                bodyStorageURI: nil,
                cleanedSnippet: "Can we please see alts for:",
                snippet: "Can we please see alts for:",
                subject: "Re: Finish options",
                senderName: "Me",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Can we please see alts for:")
    }

    func testLoadContent_outgoingStoredChatPreviewWinsWhenBodyIsNotPrefixExpansion() async throws {
        let messageId = "bubble-outgoing-chat-preview-canonical-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                Different body text with more words than the canonical preview.

                On Tue, Jan 2, 2026 at 9:41 AM Alice Example <alice@example.com> wrote:
                > Quoted content that should not make the body win.
                """,
                chatPreviewText: "Canonical chat preview",
                bodyStorageURI: nil,
                cleanedSnippet: "Canonical chat preview",
                snippet: "Canonical chat preview",
                subject: "Re: Finish options",
                senderName: "Me",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Canonical chat preview")
    }

    func testLoadContent_outgoingStoredChatPreviewWinsOverTruncatedLoadedPrefix() async throws {
        let messageId = "bubble-outgoing-long-token-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let htmlURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bubble-outgoing-long-token-\(UUID().uuidString).html")
        defer {
            try? FileManager.default.removeItem(at: htmlURL)
        }

        let fullURL = "https://example.com/shared/document/abcdefghijklmnopqrstuvwxyz"
        let truncatedURL = "https://example.com/shared/document/abc"
        try "<html><body><p>\(truncatedURL)</p></body></html>"
            .write(to: htmlURL, atomically: true, encoding: .utf8)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: "Runtime body should not replace the canonical preview.",
                chatPreviewText: fullURL,
                bodyStorageURI: htmlURL.absoluteString,
                cleanedSnippet: truncatedURL,
                snippet: truncatedURL,
                subject: "Shared link",
                senderName: "Me",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, fullURL)
    }

    func testLoadContent_outgoingForwardedMessageWithoutLeadIn_avoidsRawSnippetFallback() async {
        let messageId = "bubble-forwarded-empty-note-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                ---------- Forwarded message ---------
                From: Jane Example &lt;jane@example.com&gt;
                Date: Mon, Feb 16, 2026 at 5:56 PM
                Subject: Spring plans

                Looking forward to seeing you there.
                """,
                bodyStorageURI: nil,
                cleanedSnippet: nil,
                snippet: "---------- Forwarded message --------- From: Jane Example",
                subject: "Fwd: Spring plans",
                senderName: "Me",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertNil(result.fullTextContent)
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(
            result.forwardedDisplayContent?.previewSnippet,
            "Looking forward to seeing you there."
        )
    }

    func testLoadContent_outgoingForwardedMessageSuppressesChatPreviewEchoFromForwardedBody() async {
        let messageId = "bubble-forwarded-echo-preview-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                ---------- Forwarded message ---------
                From: Park Avenue Armory &lt;news@armoryonpark.org&gt;
                Date: Jun 10, 2026 at 5:33 PM
                Subject: Now on View: Celeste Boursier-Mougenot's "clinamen"

                Experience the largest iteration of the aquatic and musical installation now through August 2.
                Additional support has been provided by the Armory's Artistic Council.
                """,
                chatPreviewText: "Additional support has been provided by the Armory's Artistic Council.",
                bodyStorageURI: nil,
                cleanedSnippet: "Additional support has been provided by the Armory's Artistic Council.",
                snippet: "Additional support has been provided by the Armory's Artistic Council.",
                subject: "Fwd: Now on View: Celeste Boursier-Mougenot's \"clinamen\"",
                senderName: "Me",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertNil(result.fullTextContent)
        XCTAssertNil(result.forwardedDisplayContent?.leadInText)
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Park Avenue Armory")
        XCTAssertEqual(
            result.forwardedDisplayContent?.previewSnippet,
            "Experience the largest iteration of the aquatic and musical installation now through August 2. Additional support has been provided by the Armory's Artistic Council."
        )
    }

    func testLoadContent_outgoingForwardedMessageKeepsTypedChatPreviewLeadIn() async {
        let messageId = "bubble-forwarded-typed-preview-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: """
                ---------- Forwarded message ---------
                From: Jane Example &lt;jane@example.com&gt;
                Date: Mon, Feb 16, 2026 at 5:56 PM
                Subject: Spring plans

                Looking forward to seeing you there.
                """,
                chatPreviewText: "Please see below.",
                bodyStorageURI: nil,
                cleanedSnippet: "Please see below.",
                snippet: "Please see below. ---------- Forwarded message ---------",
                subject: "Fwd: Spring plans",
                senderName: "Me",
                hasHTMLSource: false,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "Please see below.")
        XCTAssertEqual(result.forwardedDisplayContent?.leadInText, "Please see below.")
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Spring plans")
    }

    func testLoadContent_outgoingForwardedMessageSnippetFallback_parsesFlattenedHeaders() async {
        let messageId = "bubble-forwarded-snippet-only-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: nil,
                bodyStorageURI: nil,
                cleanedSnippet: "FYI",
                snippet: "FYI ---------- Forwarded message --------- From: Jane Example <jane@example.com> Date: Mon, Feb 16, 2026 at 5:56 PM Subject: Spring plans To: me@example.com, friend@example.com Looking forward to seeing you there.",
                subject: "Fwd: Spring plans",
                senderName: "Me",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: true,
                isForwardedEmail: true,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "me@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertEqual(result.fullTextContent, "FYI")
        XCTAssertEqual(result.forwardedDisplayContent?.senderDisplayName, "Jane Example")
        XCTAssertEqual(result.forwardedDisplayContent?.subject, "Spring plans")
        XCTAssertEqual(result.forwardedDisplayContent?.recipientSummary, "me@example.com +1")
        XCTAssertEqual(
            result.forwardedDisplayContent?.previewSnippet,
            "Looking forward to seeing you there."
        )
    }

    func testLoadContent_resolvesHTMLAnalysisFromStoredHTMLSource() async throws {
        let messageId = "bubble-html-analysis-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)

        let htmlURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bubble-html-analysis-\(UUID().uuidString).html")
        defer {
            try? FileManager.default.removeItem(at: htmlURL)
        }

        try """
        <!DOCTYPE html>
        <html>
        <body>
          <img src="cid:hero-image">
          <p>Hello world</p>
        </body>
        </html>
        """.write(to: htmlURL, atomically: true, encoding: .utf8)

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        func makeRequest(hasAttachments: Bool) -> MessageBubbleContentRequest {
            MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: nil,
                bodyStorageURI: htmlURL.absoluteString,
                cleanedSnippet: "Hello world",
                snippet: "Hello world",
                subject: "Hello world",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: hasAttachments,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        }

        let placeholderResult = await loader.loadContent(
            from: makeRequest(hasAttachments: false)
        )
        XCTAssertTrue(placeholderResult.htmlAnalysis.hasHTMLSource)
        XCTAssertEqual(placeholderResult.htmlAnalysis.referencedInlineContentIDs, [])

        let result = await loader.loadContent(
            from: makeRequest(hasAttachments: true)
        )

        XCTAssertTrue(result.htmlAnalysis.hasHTMLSource)
        XCTAssertEqual(result.htmlAnalysis.referencedInlineContentIDs, ["hero-image"])
    }

    func testHTMLAnalysisBuilder_detectsInlineContentIDsInSrcsetOnlyMarkup() {
        let analysis = MessageBubbleHTMLAnalysisBuilder.build(
            canonicalHTML: """
            <html>
            <body>
              <picture>
                <source srcset="cid:hero-image 1x, cid:hero-image-2x 2x">
                <img alt="Hero image">
              </picture>
            </body>
            </html>
            """,
            hasHTMLSourceHint: true,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            bodyText: nil,
            cleanedSnippet: nil,
            subject: nil,
            attachmentSnapshots: []
        )

        XCTAssertEqual(
            analysis.referencedInlineContentIDs,
            ["hero-image", "hero-image-2x"]
        )
    }

    func testLoadContent_sourceSignatureRefreshesBubbleTextWhenStoredHTMLChanges() async throws {
        let messageId = "bubble-source-refresh-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        _ = HTMLContentHandler.shared.saveHTML(
            "<html><body><p>FIRST_BODY_TOKEN</p></body></html>",
            for: messageId
        )

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:])
        )

        func makeRequest() -> MessageBubbleContentRequest {
            MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: nil,
                chatPreviewText: nil,
                bodyStorageURI: nil,
                cleanedSnippet: nil,
                snippet: nil,
                subject: "Source refresh",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        }

        let first = await loader.loadContent(from: makeRequest())

        _ = HTMLContentHandler.shared.saveHTML(
            "<html><body><p>SECOND_BODY_TOKEN</p></body></html>",
            for: messageId
        )

        let second = await loader.loadContent(from: makeRequest())

        XCTAssertTrue(first.fullTextContent?.contains("FIRST_BODY_TOKEN") == true)
        XCTAssertFalse(first.fullTextContent?.contains("SECOND_BODY_TOKEN") == true)
        XCTAssertTrue(second.fullTextContent?.contains("SECOND_BODY_TOKEN") == true)
        XCTAssertFalse(second.fullTextContent?.contains("FIRST_BODY_TOKEN") == true)
    }

    func testLoadContent_emptyStoredHTMLKeysBodyFallbackByBodyText() async throws {
        let messageId = "bubble-empty-html-body-fallback-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        _ = HTMLContentHandler.shared.saveHTML(
            "<html><body><img src=\"cid:hero-image\"></body></html>",
            for: messageId
        )

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        func makeRequest(bodyText: String) -> MessageBubbleContentRequest {
            MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: bodyText,
                bodyStorageURI: nil,
                cleanedSnippet: bodyText,
                snippet: bodyText,
                subject: "Fallback body",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        }

        let first = await loader.loadContent(from: makeRequest(bodyText: "FIRST_BODY_TOKEN"))
        let second = await loader.loadContent(from: makeRequest(bodyText: "SECOND_BODY_TOKEN"))

        XCTAssertEqual(first.fullTextContent, "FIRST_BODY_TOKEN")
        XCTAssertEqual(second.fullTextContent, "SECOND_BODY_TOKEN")

        await RenderedMessageCache.shared.invalidate(messageId: messageId)
    }

    func testLoadContent_cachedRichHTMLWithoutTextIsPreservedOverBodyFallback() async throws {
        let messageId = "bubble-rich-html-cache-\(UUID().uuidString)"
        await RenderedMessageCache.shared.invalidate(messageId: messageId)
        defer {
            HTMLContentHandler.shared.deleteHTML(for: messageId)
        }

        _ = HTMLContentHandler.shared.saveHTML(
            "<html><body><iframe src=\"https://example.com/embed\"></iframe></body></html>",
            for: messageId
        )

        let sourceSignature = MessageBubbleContentSource.contentSourceSignature(
            messageId: messageId,
            bodyStorageURI: nil,
            bodyText: nil,
            handler: HTMLContentHandler.shared
        )
        // Revert-check: `!cached.hasRichContent` in `requiresBodyFallbackRecompute`
        // on the RenderedMessageCache hit in loadCompatibilityContent.
        await RenderedMessageCache.shared.storeChatBubbleText(
            RenderedMessageChatBubbleText(plainText: nil, hasRichContent: true),
            messageId: messageId,
            sourceSignature: sourceSignature,
            variantKey: MessageBubbleContentSource.chatBubblePreviewVariantKey(for: .unknown)
        )

        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache()
        )

        let result = await loader.loadContent(
            from: MessageBubbleContentRequest(
                messageID: messageId,
                bodyText: "Fallback body text",
                bodyStorageURI: nil,
                cleanedSnippet: "Fallback body text",
                snippet: "Fallback body text",
                subject: "Embedded media",
                senderName: "Alice Example",
                hasHTMLSource: true,
                hasAttachments: false,
                isFromMe: false,
                isForwardedEmail: false,
                isLikelyCalendarInvite: false,
                effectiveSenderEmail: "alice@example.com",
                attachmentSnapshots: []
            )
        )

        XCTAssertNil(result.fullTextContent)
        XCTAssertTrue(result.hasRichHTMLContent)
        XCTAssertTrue(result.htmlAnalysis.hasHTMLSource)

        await RenderedMessageCache.shared.invalidate(messageId: messageId)
    }

    @MainActor
    func testBubble_recoversInvalidatedAnalysisWithinSameLoadAndSignature() async throws {
        let fixture = try BubbleRetryFixture()
        defer { fixture.removeFiles() }
        let viewModel = MessageBubbleViewModel(loader: fixture.loader)
        // Mirrors MessageBubble's single .task(id:) invocation: recovery must happen before
        // this call returns, without a second task, signature change, or view-model recreation.
        let load = Task { await viewModel.loadIfNeeded(using: fixture.context) }
        guard await fixture.parsedProvider.waitForEntry() else {
            await fixture.parsedProvider.resume()
            await load.value
            return XCTFail("Analysis producer did not reach the parser")
        }
        await fixture.renderedCache.invalidate(messageId: fixture.context.messageID)
        await fixture.parsedProvider.resume()
        await load.value

        XCTAssertTrue(viewModel.hasLoadedContent)
        XCTAssertEqual(viewModel.fullTextContent, "Hello")
        XCTAssertEqual(viewModel.htmlAnalysis.referencedInlineContentIDs, ["hero"])

        await viewModel.loadIfNeeded(using: fixture.context)
        XCTAssertEqual(viewModel.htmlAnalysis.referencedInlineContentIDs, ["hero"])
        let parserCallCount = await fixture.parsedProvider.callCount()
        XCTAssertEqual(parserCallCount, 2)
    }

    @MainActor
    func testBubble_exhaustedAnalysisRetriesRemainEligibleForSameSignature() async throws {
        let fixture = try BubbleRetryFixture(invalidatedProductionCount: 3)
        defer { fixture.removeFiles() }
        let viewModel = MessageBubbleViewModel(loader: fixture.loader)
        await fixture.parsedProvider.resume()

        await viewModel.loadIfNeeded(using: fixture.context)

        let exhaustedCallCount = await fixture.parsedProvider.callCount()
        XCTAssertEqual(exhaustedCallCount, 3, "One visible load must bound its analysis attempts")
        XCTAssertFalse(viewModel.hasLoadedContent)
        XCTAssertNil(viewModel.fullTextContent)
        XCTAssertTrue(viewModel.htmlAnalysis.referencedInlineContentIDs.isEmpty)

        await viewModel.loadIfNeeded(using: fixture.context)

        let recoveredCallCount = await fixture.parsedProvider.callCount()
        XCTAssertEqual(recoveredCallCount, 4)
        XCTAssertTrue(viewModel.hasLoadedContent)
        XCTAssertEqual(viewModel.fullTextContent, "Hello")
        XCTAssertEqual(viewModel.htmlAnalysis.referencedInlineContentIDs, ["hero"])
    }

    @MainActor
    func testBubble_cancelledInvalidatedAnalysisDoesNotRetryUntilNextLoad() async throws {
        let fixture = try BubbleRetryFixture()
        defer { fixture.removeFiles() }
        let viewModel = MessageBubbleViewModel(loader: fixture.loader)
        let load = Task { await viewModel.loadIfNeeded(using: fixture.context) }
        guard await fixture.parsedProvider.waitForEntry() else {
            await fixture.parsedProvider.resume()
            await load.value
            return XCTFail("Analysis producer did not reach the parser")
        }
        await fixture.renderedCache.invalidate(messageId: fixture.context.messageID)
        load.cancel()
        await fixture.parsedProvider.resume()
        await load.value

        let cancelledCallCount = await fixture.parsedProvider.callCount()
        XCTAssertEqual(cancelledCallCount, 1, "A cancelled bubble task must not start another analysis")
        XCTAssertFalse(viewModel.hasLoadedContent)
        XCTAssertNil(viewModel.fullTextContent)

        await viewModel.loadIfNeeded(using: fixture.context)

        let recoveredCallCount = await fixture.parsedProvider.callCount()
        XCTAssertEqual(recoveredCallCount, 2)
        XCTAssertTrue(viewModel.hasLoadedContent)
        XCTAssertEqual(viewModel.htmlAnalysis.referencedInlineContentIDs, ["hero"])
    }

    func testCachedHTMLAnalysis_invalidatedProducerDoesNotCachePlaceholder() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BubbleAnalysisInvalidation-\(UUID().uuidString)", isDirectory: true)
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let renderedCache = RenderedMessageCache()
        let parsedProvider = SuspendedParsedEmailProvider()
        let recovery = MockHTMLContentRecoverer(recoveredHTMLByMessageID: [:])
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentHandler: handler,
            htmlContentLoader: HTMLContentLoader(contentHandler: handler, recoveryService: recovery),
            htmlContentRecoveryService: recovery,
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache(),
            parsedEmailProvider: parsedProvider,
            renderedMessageCache: renderedCache
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let messageID = UUID().uuidString
        XCTAssertNotNil(handler.saveHTML("<html><body><img src=\"cid:hero\">Hello</body></html>", for: messageID))
        let request = MessageBubbleContentRequest(
            messageID: messageID, bodyText: nil, bodyStorageURI: nil,
            cleanedSnippet: "Hello", snippet: "Hello", subject: "Hello", senderName: nil,
            hasHTMLSource: true, hasAttachments: true, isFromMe: false,
            isForwardedEmail: false, isLikelyCalendarInvite: false,
            effectiveSenderEmail: "alice@example.com", attachmentSnapshots: []
        )
        let capturedContext = await loader.captureAccountWorkContext()
        let context = try XCTUnwrap(capturedContext)
        let firstLoad = Task { await loader.cachedHTMLAnalysis(for: request, accountContext: context) }
        let deadline = Date().addingTimeInterval(5)
        while !(await parsedProvider.hasEntered()), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let entered = await parsedProvider.hasEntered()
        guard entered else {
            await parsedProvider.resume()
            _ = await firstLoad.value
            return XCTFail("Analysis producer did not reach the parser")
        }
        await renderedCache.invalidate(messageId: messageID)
        await parsedProvider.resume()
        let dropped = await firstLoad.value
        XCTAssertNil(dropped)

        // Revert-check: caching the nil producer's fallback in cachedHTMLAnalysis
        // makes this same-key retry return the placeholder instead of real analysis.
        let retried = await loader.cachedHTMLAnalysis(for: request, accountContext: context)
        XCTAssertEqual(retried?.referencedInlineContentIDs, ["hero"])
    }

    func testCachedHTMLAnalysis_seedReusesExactSourceAndAttachmentVariant() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML("<p>Current body</p><div class=\"gmail_signature\"><img src=\"cid:hidden\"></div>")
        func request(width: Int16 = 300) -> MessageBubbleContentRequest {
            fixture.request(attachmentSnapshots: [MessageBubbleAttachmentSnapshot(
                contentId: "hidden", filename: "image.png", mimeType: "image/png",
                stateRaw: Attachment.State.downloaded.rawValue, localURL: nil,
                byteSize: 50_000, pageCount: 0, width: width, height: 300
            )])
        }
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: request()))
        let loaded = await fixture.loader.loadContent(from: request())
        XCTAssertTrue(loaded.isComplete)
        XCTAssertTrue(loaded.htmlAnalysis.nonDisplayableInlineContentIDs.contains("hidden"))
        XCTAssertEqual(fixture.loader.cachedHTMLAnalysis(for: request()), loaded.htmlAnalysis)
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: request(width: 1200)), "Changed attachment metadata needs its own analysis")

        try fixture.saveHTML("<p>A changed body with a real inline photo</p><img src=\"cid:hidden\">")
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: request()), "An older source's filtering must not seed the new source")
        let refreshed = await fixture.loader.loadContent(from: request())
        XCTAssertFalse(refreshed.htmlAnalysis.nonDisplayableInlineContentIDs.contains("hidden"))
        XCTAssertEqual(fixture.loader.cachedHTMLAnalysis(for: request()), refreshed.htmlAnalysis)
    }

    // MARK: - Values derived with a sender are kept for that sender

    /// A refetch can rewrite a row's From name and address while its HTML stays as it was.
    /// The analysis memo outlives every per-message invalidation, so without the sender in
    /// its key the analysis built for the sender the row had was the one a fresh row was
    /// seeded with.
    ///
    /// Revert-check: the `sender:` component of `MessageBubbleLoader.htmlAnalysisCacheKey`.
    func testCachedHTMLAnalysis_seedIsForTheSenderItWasBuiltWith() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML("<p>Current body</p>")
        let jane = SignatureSender(displayName: "Jane Smith", address: "jane@example.com")
        let renamed = SignatureSender(displayName: "Jane Smythe", address: "jane@example.com")

        let loaded = await fixture.loader.loadContent(from: fixture.request(signatureSender: jane))
        XCTAssertTrue(loaded.isComplete)
        XCTAssertEqual(fixture.loader.cachedHTMLAnalysis(for: fixture.request(signatureSender: jane)), loaded.htmlAnalysis)
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: fixture.request(signatureSender: renamed)))
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: fixture.request()), "A row with no sender evidence has its own")
    }

    /// The classifier cleans its candidate with the sender, so its memoized answer is one
    /// sender's. The memo here holds a deliberately wrong "not rich" for the first sender, so
    /// a load that is handed it shows.
    ///
    /// Revert-check: `richContentAnalysisVariantKey(for: inputs.sender)` in
    /// `MessageBubbleLoader.loadRichContentClassification` (one key for every sender hands
    /// the second sender the first one's answer).
    func testLoadContent_classifierMemo_isNotSharedBetweenSenders() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML(richVerdictRichHTML)
        let jane = SignatureSender(displayName: "Jane Smith", address: "jane@example.com")
        let renamed = SignatureSender(displayName: "Jane Smythe", address: "jane@example.com")
        let janesRequest = fixture.request(storedRichContentVerdict: .rich, signatureSender: jane)

        let memoized = await fixture.renderedCache.richContentClassification(
            messageId: fixture.messageID,
            sourceSignature: fixture.loader.renderedSourceSignature(for: janesRequest),
            variantKey: MessageBubbleContentSource.richContentAnalysisVariantKey(for: jane),
            producer: { false }
        )
        XCTAssertEqual(memoized, false)

        let forJane = await fixture.loader.loadContent(from: janesRequest)
        XCTAssertFalse(forJane.hasRichHTMLContent, "Fixture: the memo answers for its own sender")
        let forRenamed = await fixture.loader.loadContent(
            from: fixture.request(storedRichContentVerdict: .rich, signatureSender: renamed)
        )
        XCTAssertTrue(forRenamed.isComplete)
        XCTAssertTrue(forRenamed.hasRichHTMLContent)
    }

    /// The compatibility text of a blank-preview row is derived with the sender, and
    /// memoized for it.
    ///
    /// Revert-check: `chatBubblePreviewVariantKey(for: request.signatureSender)` where
    /// `MessageBubbleLoader.loadCompatibilityContent` reads the memo.
    func testLoadContent_compatibilityTextMemo_isNotSharedBetweenSenders() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML("<p>Derived from the stored body.</p>")
        let jane = SignatureSender(displayName: "Jane Smith", address: "jane@example.com")
        let renamed = SignatureSender(displayName: "Jane Smythe", address: "jane@example.com")
        let janesRequest = fixture.request(chatPreviewText: nil, signatureSender: jane)

        await fixture.renderedCache.storeChatBubbleText(
            RenderedMessageChatBubbleText(plainText: "Memoized for the first sender", hasRichContent: false),
            messageId: fixture.messageID,
            sourceSignature: fixture.loader.renderedSourceSignature(for: janesRequest),
            variantKey: MessageBubbleContentSource.chatBubblePreviewVariantKey(for: jane)
        )

        let forJane = await fixture.loader.loadContent(from: janesRequest)
        XCTAssertEqual(forJane.fullTextContent, "Memoized for the first sender", "Fixture: the memo answers for its own sender")
        let forRenamed = await fixture.loader.loadContent(from: fixture.request(chatPreviewText: nil, signatureSender: renamed))
        XCTAssertEqual(forRenamed.fullTextContent, "Derived from the stored body.")
    }

    /// Revert-check: the sender in `MessageBubbleContentSource.chatBubblePreviewVariantKey`
    /// and `richContentAnalysisVariantKey` (either a constant, two senders share one key).
    func testVariantKeys_forDerivedTextAndClassifierAnswer_differBySenderAndFromEachOther() {
        let jane = SignatureSender(displayName: "Jane Smith", address: "jane@example.com")
        let sameSender = SignatureSender(displayName: "JANE SMITH", address: " Jane@Example.com ")
        let renamed = SignatureSender(displayName: "Jane Smythe", address: "jane@example.com")
        let keys: [(SignatureSender) -> RenderedMessageVariantKey] = [
            MessageBubbleContentSource.chatBubblePreviewVariantKey(for:),
            MessageBubbleContentSource.richContentAnalysisVariantKey(for:),
        ]
        for key in keys {
            XCTAssertEqual(key(jane), key(sameSender))
            XCTAssertNotEqual(key(jane), key(renamed))
            XCTAssertNotEqual(key(jane), key(.unknown))
        }
        XCTAssertNotEqual(keys[0](jane), keys[1](jane))
    }

    func testCachedHTMLAnalysis_coldPeekDoesNotPopulateFileSignatures() throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.writeMessageFile(Data("<p>Uncached source</p>".utf8))
        let generation = try XCTUnwrap(fixture.handler.captureAccountGeneration())
        XCTAssertNil(fixture.handler.cachedHTMLSourceSignature(
            messageId: fixture.messageID, bodyStorageURI: nil, expectedGeneration: generation
        ))
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: fixture.request()))
        XCTAssertNil(fixture.handler.cachedHTMLSourceSignature(
            messageId: fixture.messageID, bodyStorageURI: nil, expectedGeneration: generation
        ), "The mount-time lookup must not stat the source or populate the signature cache")

        let signature = fixture.handler.htmlSourceSignature(messageId: fixture.messageID, bodyStorageURI: nil)
        XCTAssertNotEqual(signature, "missing")
        XCTAssertEqual(fixture.handler.cachedHTMLSourceSignature(
            messageId: fixture.messageID, bodyStorageURI: nil, expectedGeneration: generation
        ), signature)
    }

    func testCachedHTMLSourceSignature_usesCachedFallbackAndPrefersPrimary() throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        let fallback = fixture.directory.appendingPathComponent("fallback.html")
        try Data("<p>Fallback source</p>".utf8).write(to: fallback)
        let generation = try XCTUnwrap(fixture.handler.captureAccountGeneration())
        let signature = fixture.handler.htmlSourceSignature(
            messageId: fixture.messageID, bodyStorageURI: fallback.absoluteString
        )
        XCTAssertNotEqual(signature, "missing")
        XCTAssertEqual(fixture.handler.cachedHTMLSourceSignature(
            messageId: fixture.messageID, bodyStorageURI: fallback.absoluteString, expectedGeneration: generation
        ), signature)

        try fixture.saveHTML("<p>A different primary source takes precedence</p>")
        let primarySignature = fixture.handler.htmlSourceSignature(messageId: fixture.messageID, bodyStorageURI: nil)
        XCTAssertNotEqual(primarySignature, signature)
        XCTAssertEqual(fixture.handler.cachedHTMLSourceSignature(
            messageId: fixture.messageID, bodyStorageURI: fallback.absoluteString, expectedGeneration: generation
        ), primarySignature)
    }

    func testCachedHTMLAnalysis_accountClosureAndReopenRejectOldSeeds() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer {
            try? fixture.handler.reopenAccountWork()
            fixture.removeFiles()
        }
        try fixture.saveHTML("<p>Existing account</p>")
        let request = fixture.request()
        _ = await fixture.loader.loadContent(from: request)
        XCTAssertNotNil(fixture.loader.cachedHTMLAnalysis(for: request))

        fixture.loader.htmlAnalysisCache.closeAccountWorkAndClear()
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: request))
        fixture.loader.htmlAnalysisCache.reopenAccountWork()
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: request))

        _ = await fixture.loader.loadContent(from: request)
        XCTAssertNotNil(fixture.loader.cachedHTMLAnalysis(for: request))
        let oldGeneration = try XCTUnwrap(fixture.handler.captureAccountGeneration())
        fixture.handler.closeAccountWork()
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: request))
        try fixture.handler.reopenAccountWork()
        XCTAssertNil(fixture.handler.cachedHTMLSourceSignature(
            messageId: fixture.messageID, bodyStorageURI: nil, expectedGeneration: oldGeneration
        ))
        XCTAssertNil(fixture.loader.cachedHTMLAnalysis(for: request), "Reopening must not restore a seed before the new source is resolved")
    }

    func testLoadContent_accountTransitionWhileAnalysisIsSuspendedDoesNotRecoverOrRepopulateCaches() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MessageBubbleLoaderAccountBoundary-\(UUID().uuidString)", isDirectory: true)
        let handler = HTMLContentHandler(messagesDirectory: directory)
        let renderedMessageCache = RenderedMessageCache()
        let htmlAnalysisCache = MessageBubbleHTMLAnalysisCache()
        let recoveryService = CountingHTMLContentRecoverer(recoveredHTMLByMessageID: [
            "shared-message": "<html><body>STALE_RECOVERY_TOKEN</body></html>"
        ])
        let parsedEmailProvider = SuspendedParsedEmailProvider()
        let htmlContentLoader = HTMLContentLoader(
            contentHandler: handler,
            recoveryService: recoveryService
        )
        let loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentHandler: handler,
            htmlContentLoader: htmlContentLoader,
            htmlContentRecoveryService: recoveryService,
            htmlAnalysisCache: htmlAnalysisCache,
            parsedEmailProvider: parsedEmailProvider,
            renderedMessageCache: renderedMessageCache
        )
        defer {
            try? handler.reopenAccountWork()
            try? FileManager.default.removeItem(at: directory)
        }

        XCTAssertNotNil(
            handler.saveHTML(
                "<html><body><img src=\"cid:old-account\">OLD_ACCOUNT_TOKEN</body></html>",
                for: "shared-message"
            )
        )
        let request = MessageBubbleContentRequest(
            messageID: "shared-message",
            bodyText: nil,
            bodyStorageURI: nil,
            cleanedSnippet: "old snippet",
            snippet: "old snippet",
            subject: "Old account",
            senderName: "Old Sender",
            hasHTMLSource: true,
            hasAttachments: true,
            isFromMe: false,
            isForwardedEmail: false,
            isLikelyCalendarInvite: false,
            effectiveSenderEmail: "old@example.com",
            attachmentSnapshots: []
        )

        let loadTask = Task {
            await loader.loadContent(from: request)
        }
        await parsedEmailProvider.waitUntilEntered()

        handler.closeAccountWork()
        try await handler.deleteAllHTMLFromClosedAccount()
        htmlAnalysisCache.closeAccountWorkAndClear()
        let renderedCacheCloseTask = Task {
            await renderedMessageCache.closeAccountWorkAndClear()
        }
        await Task.yield()
        await parsedEmailProvider.resume()
        await renderedCacheCloseTask.value

        try handler.reopenAccountWork()
        htmlAnalysisCache.reopenAccountWork()
        await renderedMessageCache.reopenAccountWork()

        let result = await loadTask.value
        XCTAssertFalse(result.isComplete)
        XCTAssertNil(result.fullTextContent)
        XCTAssertFalse(result.hasRichHTMLContent)
        XCTAssertFalse(result.htmlAnalysis.hasHTMLSource)
        let parserCallCount = await parsedEmailProvider.callCount()
        XCTAssertEqual(parserCallCount, 1, "An account transition must not retry the old request")
        let recoveryCallCount = await recoveryService.recoveryCallCount()
        XCTAssertEqual(recoveryCallCount, 0)

        let renderedArtifacts = await renderedMessageCache.artifacts(
            messageId: "shared-message",
            sourceSignature: "empty"
        )
        XCTAssertNil(renderedArtifacts)
    }

    // MARK: - Stored rich-content verdict

    // The stored-preview branch (non-empty `chatPreviewText`, no parsed forward block)
    // publishes `RichContentVerdictResolver`'s verdict over the row's stored state, and asks
    // for a re-stamp when that verdict differs from the one the row carries.
    //
    // HONEST SCOPE (refresh tests): they inject a recording `RichContentVerdictRefreshing`,
    // so they pin that the loader asks, for which message and through which handler. That
    // the row is then re-stamped is `RichContentVerdictRefresher`'s own contract.

    func testLoadContent_storedPreviewFallbackLikeBodyWithStoredHTML_isRich() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML(richVerdictPlainHTML)
        // Premise: the stored HTML alone is not rich, so a rich verdict can only be the
        // fallback-text term.
        XCTAssertFalse(RichContentClassifier.hasGenuineRichContentAfterCleanup(richVerdictPlainHTML))

        // Revert-check: the fallback-text term of `RichContentVerdictResolver.cheapTerms`
        // (`.decided(true)`), evaluated by `MessageBubbleLoader.loadRichContentClassification`.
        let result = await fixture.loader.loadContent(
            from: fixture.request(bodyText: richVerdictFallbackLikeText)
        )

        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.fullTextContent, "Stored preview")
        XCTAssertTrue(result.hasRichHTMLContent)
    }

    func testLoadContent_storedPreviewFallbackLikeBodyWithDanglingStorageURI_isRich() async {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        let danglingURI = fixture.directory
            .appendingPathComponent("dangling-\(UUID().uuidString).html")
            .absoluteString

        // "Has an HTML source" is the stored URI, not "its HTML can be loaded": the preview
        // card's own pipeline recovers a missing file.
        // Revert-check: `inputs.bodyStorageURI != nil` in `RichContentVerdictResolver.cheapTerms`.
        let result = await fixture.loader.loadContent(
            from: fixture.request(bodyText: richVerdictFallbackLikeText, bodyStorageURI: danglingURI)
        )

        XCTAssertTrue(result.isComplete)
        XCTAssertTrue(result.hasRichHTMLContent)
    }

    func testLoadContent_storedPreviewFallbackLikeBodyFromMe_isNotRich() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML(richVerdictPlainHTML)

        // Revert-check: the own-row guards, `guard !request.isFromMe` in
        // `MessageBubbleLoader.loadRichContentClassification` and `guard !inputs.isFromMe` in
        // `RichContentVerdictResolver.cheapTerms`.
        // HONEST SCOPE: either guard alone keeps this passing; it fails only with both gone.
        let result = await fixture.loader.loadContent(
            from: fixture.request(bodyText: richVerdictFallbackLikeText, isFromMe: true)
        )

        XCTAssertTrue(result.isComplete)
        XCTAssertFalse(result.hasRichHTMLContent)
    }

    func testLoadContent_storedPreviewNilBodyWithFallbackLikeSnippet_isRich() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML(richVerdictPlainHTML)

        // The snippet has to be multi-line: fallback text is recognised by URL-bearing lines.
        // Revert-check: the `?? inputs.snippet` fallback in `RichContentVerdictResolver.cheapTerms`.
        let result = await fixture.loader.loadContent(
            from: fixture.request(bodyText: nil, snippet: richVerdictFallbackLikeText)
        )

        XCTAssertTrue(result.isComplete)
        XCTAssertTrue(result.hasRichHTMLContent)
    }

    func testLoadContent_storedPreviewBlankBodyWithFallbackLikeSnippet_isNotRich() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML(richVerdictPlainHTML)

        // A stored body, even a blank one, is the row's text: nil-coalescing never reaches
        // the snippet. The writers evaluate the raw `Message.bodyText` the same way, so
        // treating blank as absent here would make the load contradict the stored verdict.
        // Revert-check: `inputs.bodyText ?? inputs.snippet` in
        // `RichContentVerdictResolver.cheapTerms` (and the untrimmed `bodyText` in
        // `MessageBubbleContentRequest.richContentVerdictInputs`).
        let result = await fixture.loader.loadContent(
            from: fixture.request(bodyText: "", snippet: richVerdictFallbackLikeText)
        )

        XCTAssertTrue(result.isComplete)
        XCTAssertFalse(result.hasRichHTMLContent)
    }

    func testLoadContent_storedPreviewFallbackTermAfterMemoizedClassifierAnswer_isDecidedFresh() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML(richVerdictPlainHTML)

        let ordinaryRequest = fixture.request(bodyText: "Plain reply body.")
        let fallbackRequest = fixture.request(bodyText: richVerdictFallbackLikeText)
        // Premise: all three loads share one memo key. The candidate is the stored file,
        // whose signature does not cover `bodyText`.
        XCTAssertEqual(
            fixture.loader.renderedSourceSignature(for: ordinaryRequest),
            fixture.loader.renderedSourceSignature(for: fallbackRequest)
        )

        // Revert-check: `RichContentVerdictResolver.cheapTerms` evaluated outside the
        // `renderedMessageCache.richContentClassification` producer in
        // `MessageBubbleLoader.loadRichContentClassification`. Memoized with the classifier,
        // the first load's answer is returned for the second and the second's for the third.
        let first = await fixture.loader.loadContent(from: ordinaryRequest)
        let second = await fixture.loader.loadContent(from: fallbackRequest)
        let third = await fixture.loader.loadContent(from: ordinaryRequest)

        XCTAssertFalse(first.hasRichHTMLContent)
        XCTAssertTrue(second.hasRichHTMLContent)
        XCTAssertFalse(third.hasRichHTMLContent)
    }

    func testLoadContent_htmlSourceHintWithoutStoredSource_doesNotMakeFallbackTextRich() async {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }

        // Deliberate: the request's `hasHTMLSource` hint no longer feeds the verdict. The
        // resolver derives has-HTML-source from stored state (`bodyStorageURI`, or a file for
        // the message ID), which is all the writers of `Message.richContentVerdict` can see,
        // so the persisted verdict and this load agree. With neither stored, fallback-like
        // text is just text.
        // Revert-check: the stored-state `hasHTMLSource` in
        // `RichContentVerdictResolver.cheapTerms` (feeding it `request.hasHTMLSource` or the
        // HTML analysis's `hasHTMLSource` makes this row rich).
        let result = await fixture.loader.loadContent(
            from: fixture.request(bodyText: richVerdictFallbackLikeText, hasHTMLSource: true)
        )

        XCTAssertTrue(result.isComplete)
        XCTAssertTrue(result.htmlAnalysis.hasHTMLSource, "premise: the hint still reaches the HTML analysis")
        XCTAssertFalse(result.hasRichHTMLContent)
    }

    func testLoadContent_computedVerdictWithUnknownStoredVerdict_schedulesOneRefresh() async throws {
        for (html, expectedRich) in [(richVerdictRichHTML, true), (richVerdictPlainHTML, false)] {
            let fixture = RichVerdictLoaderFixture()
            defer { fixture.removeFiles() }
            try fixture.saveHTML(html)

            let result = await fixture.loader.loadContent(
                from: fixture.request(storedRichContentVerdict: .unknown)
            )

            XCTAssertTrue(result.isComplete)
            XCTAssertEqual(result.hasRichHTMLContent, expectedRich)
            // Revert-check: the `richContentVerdictRefresher.scheduleRefresh` call in
            // `MessageBubbleLoader.loadContent`, with the loader's own `htmlContentHandler`
            // (the refresher must read the directory this load classified).
            XCTAssertEqual(
                fixture.refresher.refreshes,
                [fixture.expectedRefresh],
                "computed rich=\(expectedRich), stored unknown"
            )
        }
    }

    func testLoadContent_computedVerdictOppositeOfStoredVerdict_schedulesOneRefresh() async throws {
        let cases: [(html: String, stored: RichContentVerdict, expectedRich: Bool)] = [
            (richVerdictRichHTML, .notRich, true),
            (richVerdictPlainHTML, .rich, false)
        ]
        for testCase in cases {
            let fixture = RichVerdictLoaderFixture()
            defer { fixture.removeFiles() }
            try fixture.saveHTML(testCase.html)

            let result = await fixture.loader.loadContent(
                from: fixture.request(storedRichContentVerdict: testCase.stored)
            )

            XCTAssertTrue(result.isComplete)
            // A computed verdict always wins over the stored one.
            XCTAssertEqual(result.hasRichHTMLContent, testCase.expectedRich, "stored \(testCase.stored)")
            // Revert-check: the `!= request.storedRichContentVerdict` comparison and the
            // `scheduleRefresh` call in `MessageBubbleLoader.loadContent` (refreshing only
            // unknown rows leaves a stale known verdict swapping on every open).
            XCTAssertEqual(
                fixture.refresher.refreshes,
                [fixture.expectedRefresh],
                "stored \(testCase.stored)"
            )
        }
    }

    func testLoadContent_computedVerdictEqualToStoredVerdict_schedulesNoRefresh() async throws {
        let cases: [(html: String, stored: RichContentVerdict)] = [
            (richVerdictRichHTML, .rich),
            (richVerdictPlainHTML, .notRich)
        ]
        for testCase in cases {
            let fixture = RichVerdictLoaderFixture()
            defer { fixture.removeFiles() }
            try fixture.saveHTML(testCase.html)

            let result = await fixture.loader.loadContent(
                from: fixture.request(storedRichContentVerdict: testCase.stored)
            )

            XCTAssertTrue(result.isComplete)
            XCTAssertEqual(result.hasRichHTMLContent, testCase.stored == .rich)
            // Revert-check: the `RichContentVerdict(isRich:) != request.storedRichContentVerdict`
            // condition in `MessageBubbleLoader.loadContent` (an unconditional refresh takes
            // a lease and a store read for every bubble mount).
            XCTAssertTrue(fixture.refresher.refreshes.isEmpty, "stored \(testCase.stored)")
        }
    }

    func testLoadContent_ownRowWithDifferingStoredVerdict_schedulesNoRefresh() async throws {
        for stored in [RichContentVerdict.unknown, .rich] {
            let fixture = RichVerdictLoaderFixture()
            defer { fixture.removeFiles() }
            try fixture.saveHTML(richVerdictRichHTML)

            let result = await fixture.loader.loadContent(
                from: fixture.request(isFromMe: true, storedRichContentVerdict: stored)
            )

            XCTAssertTrue(result.isComplete)
            XCTAssertFalse(result.hasRichHTMLContent)
            // The own-row verdict (not rich) differs from both stored values here.
            // Revert-check: `!request.isFromMe` in the refresh condition of
            // `MessageBubbleLoader.loadContent`.
            XCTAssertTrue(fixture.refresher.refreshes.isEmpty, "stored \(stored)")
        }
    }

    func testLoadContent_parsedForwardedRowWithDifferingStoredVerdict_schedulesNoRefresh() async throws {
        for stored in [RichContentVerdict.unknown, .rich] {
            let fixture = RichVerdictLoaderFixture()
            defer { fixture.removeFiles() }
            try fixture.saveHTML(richVerdictRichHTML)

            let result = await fixture.loader.loadContent(
                from: fixture.request(
                    bodyText: richVerdictForwardedBody,
                    chatPreviewText: "Canonical chat lead-in.",
                    isForwardedEmail: true,
                    storedRichContentVerdict: stored
                )
            )

            XCTAssertTrue(result.isComplete)
            XCTAssertNotNil(result.forwardedDisplayContent, "premise: the forward block parses")
            XCTAssertFalse(result.hasRichHTMLContent)
            // A forwarded card publishes "not rich" without classifying, which says nothing
            // about the row's stored state; both stored values here differ from it.
            // Revert-check: `resolvedStoredPreviewVerdict` assigned on the stored-preview
            // branch only in `MessageBubbleLoader.loadContent` (comparing the published
            // `loadedContent.hasRichContent` instead schedules here).
            XCTAssertTrue(fixture.refresher.refreshes.isEmpty, "stored \(stored)")
        }
    }

    func testLoadContent_blankPreviewCompatibilityRow_schedulesNoRefresh() async throws {
        let blankPreviews: [String?] = [nil, " \n\t "]
        let storedVerdicts: [RichContentVerdict] = [.unknown, .notRich, .rich]
        for chatPreviewText in blankPreviews {
            for stored in storedVerdicts {
                let fixture = RichVerdictLoaderFixture()
                defer { fixture.removeFiles() }
                try fixture.saveHTML(richVerdictRichHTML)

                let result = await fixture.loader.loadContent(
                    from: fixture.request(
                        chatPreviewText: chatPreviewText,
                        storedRichContentVerdict: stored
                    )
                )

                XCTAssertTrue(result.isComplete)
                // The compatibility path's verdict is a different expression (network
                // recovery, no fallback-text term), so it is never compared. Whatever it
                // published differs from `.unknown` and from one of the two known values.
                // Revert-check: `resolvedStoredPreviewVerdict` assigned on the stored-preview
                // branch only in `MessageBubbleLoader.loadContent`.
                XCTAssertTrue(
                    fixture.refresher.refreshes.isEmpty,
                    "stored \(stored), chatPreviewText \(String(describing: chatPreviewText))"
                )
            }
        }
    }

    func testLoadContent_unreadableOwnHTMLFile_keepsStoredVerdictAndSchedulesNoRefresh() async throws {
        let cases: [(stored: RichContentVerdict, expectedRich: Bool)] = [
            (.rich, true),
            (.unknown, false),
            (.notRich, false)
        ]
        for testCase in cases {
            let fixture = RichVerdictLoaderFixture()
            defer { fixture.removeFiles() }
            // Written directly: the handler itself only ever writes valid UTF-8.
            try fixture.writeMessageFile(richVerdictInvalidUTF8HTML)
            XCTAssertTrue(fixture.handler.htmlFileExists(for: fixture.messageID), "premise: the file exists")
            XCTAssertNil(fixture.handler.loadHTML(for: fixture.messageID), "premise: the file cannot be read")

            let result = await fixture.loader.loadContent(
                from: fixture.request(storedRichContentVerdict: testCase.stored)
            )

            XCTAssertTrue(result.isComplete)
            // Revert-check: `?? request.storedRichContentVerdict.isRich` in
            // `MessageBubbleLoader.loadContent`, and `.undetermined` for an existing but
            // unreadable file in `RichContentVerdictResolver.classifierCandidate` (falling
            // through to the next candidate computes "not rich": a stored-rich row then
            // flips to text and is re-stamped not rich).
            XCTAssertEqual(result.hasRichHTMLContent, testCase.expectedRich, "stored \(testCase.stored)")
            XCTAssertTrue(fixture.refresher.refreshes.isEmpty, "stored \(testCase.stored)")
        }
    }

    /// A row whose HTML body is gone from disk (evicted under a storage cap, or not brought
    /// back by a device restore) still names it in `bodyStorageURI`. Its plain `bodyText` is
    /// not its body, so the load must not compute "not rich" from it: a stored-rich row stays
    /// a card, and nothing asks for a re-stamp that would write "not rich" over it.
    ///
    /// Revert-check: `noCandidate(for:)` in `RichContentVerdictResolver.classifierCandidate`.
    /// Answering `.none` there publishes false for a stored-rich row and schedules a refresh.
    func testLoadContent_bodyFileGoneButNamedByStorageURI_keepsStoredVerdictAndSchedulesNoRefresh() async throws {
        let cases: [(stored: RichContentVerdict, expectedRich: Bool)] = [
            (.rich, true),
            (.unknown, false),
            (.notRich, false)
        ]
        for testCase in cases {
            let fixture = RichVerdictLoaderFixture()
            defer { fixture.removeFiles() }
            let goneBodyURI = fixture.directory
                .appendingPathComponent("\(fixture.messageID).html")
                .absoluteString
            XCTAssertFalse(fixture.handler.htmlFileExists(for: fixture.messageID), "premise: no body on disk")

            let result = await fixture.loader.loadContent(
                from: fixture.request(
                    bodyStorageURI: goneBodyURI,
                    storedRichContentVerdict: testCase.stored
                )
            )

            XCTAssertTrue(result.isComplete)
            XCTAssertEqual(result.hasRichHTMLContent, testCase.expectedRich, "stored \(testCase.stored)")
            XCTAssertTrue(fixture.refresher.refreshes.isEmpty, "stored \(testCase.stored)")
        }
    }

    /// The other side of the same rule: a row that never had an HTML body (no
    /// `bodyStorageURI`) is still classified from its plain text, and a stored "rich" that
    /// disagrees is re-stamped.
    func testLoadContent_plainRowWithoutStorageURI_isNotRichAndRestampsAStaleRichVerdict() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }

        let result = await fixture.loader.loadContent(
            from: fixture.request(bodyStorageURI: nil, storedRichContentVerdict: .rich)
        )

        XCTAssertTrue(result.isComplete)
        XCTAssertFalse(result.hasRichHTMLContent)
        XCTAssertEqual(fixture.refresher.refreshes, [fixture.expectedRefresh])
    }

    func testLoadContent_classifierMemoInvalidatedWhileLoadWaitsOnIt_evaluatesDirectly() async throws {
        let fixture = RichVerdictLoaderFixture()
        defer { fixture.removeFiles() }
        try fixture.saveHTML(richVerdictRichHTML)
        let request = fixture.request(storedRichContentVerdict: .unknown)
        let loader = fixture.loader
        let renderedCache = fixture.renderedCache
        let messageID = fixture.messageID
        let sourceSignature = loader.renderedSourceSignature(for: request)

        // Occupy the memo's in-flight slot, under exactly the key the load asks for, with a
        // producer this test parks. The load then joins it instead of starting its own,
        // which makes the mid-flight invalidation a sequence of observed steps rather than
        // a race against a synchronous classification.
        let gate = RichVerdictMemoProducerGate()
        let occupant = Task {
            await renderedCache.richContentClassification(
                messageId: messageID,
                sourceSignature: sourceSignature,
                variantKey: MessageBubbleContentSource.richContentAnalysisVariantKey(for: request.signatureSender),
                producer: {
                    await gate.enterAndWaitForRelease()
                    // A stale "not rich" for HTML that is rich: nothing may publish it.
                    return false
                }
            )
        }
        guard await waitUntilRichVerdictCondition(condition: { await gate.hasEntered() }) else {
            await gate.release()
            _ = await occupant.value
            return XCTFail("The parked producer never started")
        }

        let load = Task { await loader.loadContent(from: request) }
        let joined = await waitUntilRichVerdictCondition {
            await renderedCache.getStatistics().duplicateWorkAvoided >= 1
        }
        guard joined else {
            await gate.release()
            _ = await occupant.value
            _ = await load.value
            return XCTFail("The load never joined the parked classifier memo")
        }

        await renderedCache.invalidate(messageId: messageID)
        await gate.release()
        let occupantAnswer = await occupant.value
        let result = await load.value

        XCTAssertNil(occupantAnswer, "premise: the memo drops an invalidated producer's answer")
        XCTAssertTrue(result.isComplete)
        // Revert-check: the direct `classifyCandidate()` evaluation after the memo in
        // `MessageBubbleLoader.loadRichContentClassification`. Publishing the memo's nil as
        // false, or returning it as undetermined, shows this rich row as text; the refresh
        // proves a computed verdict was published, not a stored one.
        // HONEST SCOPE: the nil comes from the joined-work branch of
        // `RenderedMessageCache.cachedOrProduce`. A load whose own producer is invalidated
        // gets nil from the same `isCurrent` check, but that producer is a synchronous
        // classification with no seam to park, so that branch is not the one run here.
        XCTAssertTrue(result.hasRichHTMLContent)
        XCTAssertEqual(fixture.refresher.refreshes, [fixture.expectedRefresh])
    }
}

private final class MockBubbleContactsResolver: ContactsResolving, @unchecked Sendable {
    private let contactMap: [String: ContactMatch]

    init(contactMap: [String: ContactMatch]) {
        self.contactMap = contactMap
    }

    func ensureAuthorization() async throws {}

    func lookup(email: String) async -> ContactMatch? {
        let normalizedEmail = EmailNormalizer.normalize(email)
        return contactMap[normalizedEmail] ?? contactMap[email]
    }

    func prewarm(emails: [String]) async {}
}

private struct MockHTMLContentRecoverer: HTMLContentRecovering {
    let recoveredHTMLByMessageID: [String: String]

    func recoverHTMLContent(messageId: String) async -> String? {
        recoveredHTMLByMessageID[messageId]
    }
}

private actor CountingHTMLContentRecoverer: HTMLContentRecovering {
    let recoveredHTMLByMessageID: [String: String]
    private var callCount = 0

    init(recoveredHTMLByMessageID: [String: String]) {
        self.recoveredHTMLByMessageID = recoveredHTMLByMessageID
    }

    func recoverHTMLContent(messageId: String) async -> String? {
        callCount += 1
        return recoveredHTMLByMessageID[messageId]
    }

    func recoveryCallCount() -> Int {
        callCount
    }
}

private struct BubbleRetryFixture {
    let directory: URL
    let renderedCache: RenderedMessageCache
    let parsedProvider: SuspendedParsedEmailProvider
    let loader: MessageBubbleLoader
    let context: MessageBubbleLoadContext

    init(invalidatedProductionCount: Int = 0) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BubbleRetry-\(UUID().uuidString)", isDirectory: true)
        let handler = HTMLContentHandler(messagesDirectory: directory)
        renderedCache = RenderedMessageCache()
        parsedProvider = SuspendedParsedEmailProvider(
            renderedCache: renderedCache,
            invalidatedProductionCount: invalidatedProductionCount
        )
        let recovery = MockHTMLContentRecoverer(recoveredHTMLByMessageID: [:])
        loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentHandler: handler,
            htmlContentLoader: HTMLContentLoader(contentHandler: handler, recoveryService: recovery),
            htmlContentRecoveryService: recovery,
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache(),
            parsedEmailProvider: parsedProvider,
            renderedMessageCache: renderedCache
        )
        let messageID = UUID().uuidString
        _ = try XCTUnwrap(handler.saveHTML("<html><body><img src=\"cid:hero\">Hello</body></html>", for: messageID))
        let request = MessageBubbleContentRequest(
            messageID: messageID, bodyText: nil, chatPreviewText: "Hello", bodyStorageURI: nil,
            cleanedSnippet: "Hello", snippet: "Hello", subject: "Hello", senderName: nil,
            hasHTMLSource: true, hasAttachments: true, isFromMe: false,
            isForwardedEmail: false, isLikelyCalendarInvite: false,
            effectiveSenderEmail: "alice@example.com", attachmentSnapshots: []
        )
        context = MessageBubbleLoadContext(
            messageID: messageID, contentSignature: "unchanged", prefetchedSenderName: nil,
            senderRequest: nil, contentRequest: request
        )
    }

    func removeFiles() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private actor SuspendedParsedEmailProvider: ParsedEmailProviding {
    private let renderedCache: RenderedMessageCache?
    private let invalidatedProductionCount: Int
    private var calls = 0
    private var entered = false
    private var enteredContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var shouldRelease = false

    init(renderedCache: RenderedMessageCache? = nil, invalidatedProductionCount: Int = 0) {
        self.renderedCache = renderedCache
        self.invalidatedProductionCount = invalidatedProductionCount
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool,
        includePreviewImages: Bool
    ) async -> ParsedEmail? {
        calls += 1
        let callIndex = calls
        entered = true
        let continuations = enteredContinuations
        enteredContinuations.removeAll()
        continuations.forEach { $0.resume() }

        if !shouldRelease {
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
        }

        if callIndex <= invalidatedProductionCount {
            await renderedCache?.invalidate(messageId: messageId)
        }

        return try? ParsedEmail.parse(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: includeRenderQuality,
            includePreviewImages: includePreviewImages
        )
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool,
        includePreviewImages: Bool,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async -> ParsedEmail? {
        guard expectedAccountGeneration == nil else { return nil }
        return await parsedEmail(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: includeRenderQuality,
            includePreviewImages: includePreviewImages
        )
    }

    func invalidate(messageId: String) async {}

    func callCount() -> Int { calls }

    func hasEntered() -> Bool { entered }

    func waitForEntry(timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !entered, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return entered
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            enteredContinuations.append(continuation)
        }
    }

    func resume() {
        shouldRelease = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private let staleBubbleFallbackHTML = """
<!DOCTYPE html>
<html>
<head>
  <style id="esc-plain-text-styles">
    .esc-plain-main { white-space: pre-wrap; }
  </style>
</head>
<body>
  <div class="esc-plain-main">American Museum of Natural History</div>
  <details class="esc-plain-details">
    <summary>See More</summary>
    <div class="esc-plain-quotes">Tracked links and collapsed newsletter body</div>
  </details>
</body>
</html>
"""

// MARK: - Stored rich-content verdict support

/// Records what the loader asks to be re-stamped. The loader calls `scheduleRefresh`
/// synchronously before `loadContent` returns, so the record is final once the load is.
/// `@unchecked Sendable`: `lock` guards `recorded`.
private final class RecordingRichContentVerdictRefresher: RichContentVerdictRefreshing, @unchecked Sendable {
    struct Refresh: Equatable {
        let messageID: String
        let handlerID: ObjectIdentifier
    }

    private let lock = NSLock()
    private var recorded: [Refresh] = []

    var refreshes: [Refresh] {
        lock.withLock { recorded }
    }

    func scheduleRefresh(messageID: String, handler: HTMLContentHandler) {
        lock.withLock {
            recorded.append(Refresh(messageID: messageID, handlerID: ObjectIdentifier(handler)))
        }
    }
}

/// Never asked for a parse by these loads (none needs canonical HTML for its analysis);
/// injected so the fixture captures no generation from the process-wide provider.
private struct RichVerdictInertParsedEmailProvider: ParsedEmailProviding {
    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool,
        includePreviewImages: Bool
    ) async -> ParsedEmail? {
        nil
    }

    func invalidate(messageId: String) async {}
}

/// A loader over its own Messages directory, rendered cache and analysis cache, with a
/// recording refresher, so these tests touch neither the app's HTML storage nor the
/// process-wide caches.
private struct RichVerdictLoaderFixture {
    let directory: URL
    let handler: HTMLContentHandler
    let renderedCache: RenderedMessageCache
    let refresher: RecordingRichContentVerdictRefresher
    let loader: MessageBubbleLoader
    let messageID: String

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BubbleRichVerdict-\(UUID().uuidString)", isDirectory: true)
        handler = HTMLContentHandler(messagesDirectory: directory)
        renderedCache = RenderedMessageCache()
        refresher = RecordingRichContentVerdictRefresher()
        let recovery = MockHTMLContentRecoverer(recoveredHTMLByMessageID: [:])
        loader = MessageBubbleLoader(
            contactsResolver: MockBubbleContactsResolver(contactMap: [:]),
            htmlContentHandler: handler,
            htmlContentLoader: HTMLContentLoader(contentHandler: handler, recoveryService: recovery),
            htmlContentRecoveryService: recovery,
            htmlAnalysisCache: MessageBubbleHTMLAnalysisCache(),
            parsedEmailProvider: RichVerdictInertParsedEmailProvider(),
            renderedMessageCache: renderedCache,
            richContentVerdictRefresher: refresher
        )
        messageID = "bubble-rich-verdict-\(UUID().uuidString)"
    }

    /// The one refresh a drifted load asks for: this message, through the loader's handler.
    var expectedRefresh: RecordingRichContentVerdictRefresher.Refresh {
        RecordingRichContentVerdictRefresher.Refresh(
            messageID: messageID,
            handlerID: ObjectIdentifier(handler)
        )
    }

    /// An incoming, non-forwarded row with a stored preview unless overridden. The
    /// `hasHTMLSource` hint defaults to true so no load needs canonical HTML for its analysis.
    func request(
        bodyText: String? = "Plain reply body.",
        chatPreviewText: String? = "Stored preview",
        bodyStorageURI: String? = nil,
        snippet: String? = "Stored preview",
        hasHTMLSource: Bool = true,
        isFromMe: Bool = false,
        isForwardedEmail: Bool = false,
        attachmentSnapshots: [MessageBubbleAttachmentSnapshot] = [],
        storedRichContentVerdict: RichContentVerdict = .unknown,
        signatureSender: SignatureSender = .unknown
    ) -> MessageBubbleContentRequest {
        MessageBubbleContentRequest(
            messageID: messageID,
            bodyText: bodyText,
            chatPreviewText: chatPreviewText,
            bodyStorageURI: bodyStorageURI,
            cleanedSnippet: "Stored preview",
            snippet: snippet,
            subject: "Stored verdict",
            senderName: "Alice Example",
            hasHTMLSource: hasHTMLSource,
            hasAttachments: !attachmentSnapshots.isEmpty,
            isFromMe: isFromMe,
            isForwardedEmail: isForwardedEmail,
            isLikelyCalendarInvite: false,
            effectiveSenderEmail: "alice@example.com",
            signatureSender: signatureSender,
            attachmentSnapshots: attachmentSnapshots,
            storedRichContentVerdict: storedRichContentVerdict
        )
    }

    func saveHTML(_ html: String) throws {
        _ = try XCTUnwrap(handler.saveHTML(html, for: messageID))
    }

    /// Writes the message's own HTML file without going through the handler.
    func writeMessageFile(_ data: Data) throws {
        try data.write(to: directory.appendingPathComponent("\(messageID).html"))
    }

    func removeFiles() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Parks a `RenderedMessageCache` producer until the test releases it.
private actor RichVerdictMemoProducerGate {
    private var entered = false
    private var released = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func enterAndWaitForRelease() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func hasEntered() -> Bool { entered }

    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

/// Polls until `condition` holds or the wall-clock deadline passes. Returns false on
/// timeout instead of failing, so the caller can release what it parked first.
/// The condition is checked before the deadline on every pass, so a stall longer than
/// the timeout cannot return false for a condition that came true during the stall.
private func waitUntilRichVerdictCondition(
    timeout: TimeInterval = 5.0,
    pollIntervalNanoseconds: UInt64 = 10_000_000,
    condition: @escaping () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while await !condition() {
        guard Date() < deadline else {
            return false
        }
        try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
    }
    return true
}

/// Reads like a newsletter's plain-text fallback to `NewsletterFallbackText`: a marker
/// phrase plus at least two URL-bearing lines.
private let richVerdictFallbackLikeText = """
American Museum of Natural History
https://e.example.com/click?sid=abc123

View in Browser
https://e.example.com/view?sid=abc123

Manage Subscriptions
https://e.example.com/preferences?sid=abc123
"""

/// Not rich to `RichContentClassifier`.
private let richVerdictPlainHTML = "<html><body><p>Sounds good to me.</p></body></html>"

/// Rich to `RichContentClassifier` (a `<section>` is always rich).
private let richVerdictRichHTML = """
<!DOCTYPE html>
<html>
<body>
  <section>
    <table role="presentation" width="100%">
      <tr><td><h1>Statement ready</h1></td></tr>
      <tr><td><p>Your monthly account statement is now available.</p></td></tr>
      <tr><td><a href="https://example.com/review">Review statement</a></td></tr>
    </table>
  </section>
</body>
</html>
"""

/// An HTML file that exists but does not decode as UTF-8, so `HTMLContentHandler.loadHTML`
/// answers nil for it.
private let richVerdictInvalidUTF8HTML: Data = {
    var bytes = Array("<html><body>".utf8)
    bytes.append(contentsOf: [0xC3, 0x28, 0xFF, 0xFE])
    bytes.append(contentsOf: Array("</body></html>".utf8))
    return Data(bytes)
}()

private let richVerdictForwardedBody = """
Stale raw lead-in.

---------- Forwarded message ---------
From: Jane Example <jane@example.com>
Date: Wed, Apr 22, 2026 at 8:12 AM
Subject: Dinner reservation
To: Kevin Thau <kevin@example.com>

Your table is confirmed for 7:30 PM.
"""
