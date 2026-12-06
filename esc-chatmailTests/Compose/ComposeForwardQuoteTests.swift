import XCTest
@testable import esc_chatmail

/// The Forward sheet's card, and the banner that stays in the mail that is sent.
@MainActor
final class ComposeForwardQuoteTests: XCTestCase {
    func testMake_readsTheNoteAndThePeople_andLeavesTheBannerOutOfTheBody() {
        let quote = ComposeForwardQuote.make(fromForwardedPlainText: sampleForward().body)

        XCTAssertEqual(quote.senderName, "Pateras, Elly C.")
        XCTAssertEqual(quote.subject, "RE: document")
        XCTAssertEqual(quote.recipientLine, "Kevin Thau, Tapalla, Marylou")
        XCTAssertEqual(quote.ccLine, "Brynn Example")
        XCTAssertEqual(quote.bodyText, "Please attached.\nBest regards")
        XCTAssertFalse(quote.bodyText.contains("Forwarded message"))
        XCTAssertFalse(quote.bodyText.contains("From:"))
        XCTAssertNotNil(quote.timestampText)
        XCTAssertFalse(ComposeForwardQuote.showsOriginalHTML(bodyText: quote.bodyText))
    }

    // Revert-check: `previewHTML(fromStored:)` matching the header `buildHTMLForward` writes.
    // A preview that is handed `htmlBody` whole draws the dashed banner again.
    func testPreviewHTML_removesTheBannerTheSentMailKeeps() throws {
        let html = sampleForward().htmlBody
        let stored = try XCTUnwrap(html)
        let preview = ComposeForwardQuote.previewHTML(fromStored: stored)

        XCTAssertTrue(stored.contains("---------- Forwarded message ---------"))
        XCTAssertTrue(stored.contains("<p>Please attached.</p>"))
        XCTAssertFalse(preview.contains("---------- Forwarded message ---------"))
        XCTAssertFalse(preview.contains("<hr style=\"border: none; border-top: 1px solid #ccc; margin: 10px 0;\">"))
        XCTAssertTrue(preview.contains("<p>Please attached.</p>"))
    }

    func testPreviewHTML_leavesMailThatHasNoInsertedBanner() {
        let html = "<html><body><p>Please attached.</p></body></html>"
        XCTAssertEqual(ComposeForwardQuote.previewHTML(fromStored: html), html)
    }

    func testShowsOriginalHTML_shortNoteIsText_andALongOneScrolls() {
        XCTAssertFalse(ComposeForwardQuote.showsOriginalHTML(bodyText: "Please attached.\nBest regards"))
        XCTAssertTrue(ComposeForwardQuote.showsOriginalHTML(bodyText: ""))
        XCTAssertTrue(ComposeForwardQuote.showsOriginalHTML(bodyText: String(repeating: "a", count: 501)))
        // A short snippet is not the original. Revert-check: `plainBodyIsComplete == true`
        // as the only gate in `showsOriginalHTML` (a short snippet is then drawn as text).
        let snippet = "Available message snippet"
        XCTAssertTrue(ComposeForwardQuote.showsOriginalHTML(bodyText: snippet, plainBodyIsComplete: false))
        XCTAssertTrue(ComposeForwardQuote.showsOriginalHTML(bodyText: snippet, plainBodyIsComplete: nil))
        XCTAssertFalse(ComposeForwardQuote.showsOriginalHTML(bodyText: snippet, plainBodyIsComplete: true))
        let longNote = (0..<9).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertTrue(ComposeForwardQuote.scrollsPlainBody(longNote))
        XCTAssertFalse(ComposeForwardQuote.scrollsPlainBody(""))
        XCTAssertFalse(ComposeForwardQuote.scrollsPlainBody("Please attached."))
    }

    // Revert-check: `plainTextBodyIsComplete` on `StoredComposeDraft.Forward` and
    // `forwardedPlainBodyIsComplete` on `StoredForwardEnvelope` (a required Bool there
    // refuses a draft or envelope written before the flag, and the sheet never opens it).
    func testStoredForward_missingCompletenessFlag_decodesAsUnknown_andANewOneRoundTrips() throws {
        let legacyDraft = #"{"plainTextBody":"snippet","htmlBody":"<p>rich</p>"}"#
        let draft = try JSONDecoder().decode(StoredComposeDraft.Forward.self, from: Data(legacyDraft.utf8))
        XCTAssertNil(draft.plainTextBodyIsComplete)

        let marked = StoredComposeDraft.Forward(
            plainTextBody: "snippet",
            htmlBody: "<p>rich</p>",
            recoveredMessageID: nil,
            plainTextBodyIsComplete: false
        )
        let decodedDraft = try JSONDecoder().decode(
            StoredComposeDraft.Forward.self,
            from: JSONEncoder().encode(marked)
        )
        XCTAssertEqual(decodedDraft.plainTextBodyIsComplete, false)

        let envelope = StoredForwardEnvelope(
            recipientEmails: ["a@example.com"],
            subject: "Fwd",
            authoredBody: "",
            forwardedPlainTextBody: "snippet",
            forwardedHTMLBody: "<p>rich</p>",
            replacingUnsentMessageID: nil,
            forwardedPlainBodyIsComplete: false
        )
        let decodedEnvelope = try XCTUnwrap(StoredForwardEnvelope.decode(from: try envelope.encoded()))
        XCTAssertEqual(decodedEnvelope.forwardedPlainBodyIsComplete, false)
        XCTAssertEqual(decodedEnvelope.withoutRecoverySource().forwardedPlainBodyIsComplete, false)

        let legacyEnvelope = """
        {"version":1,"kind":"forward","forward":{"recipientEmails":["a@example.com"],"subject":"Fwd","authoredBody":"","forwardedPlainTextBody":"snippet","forwardedHTMLBody":"<p>rich</p>"}}
        """
        let old = try XCTUnwrap(StoredForwardEnvelope.decode(from: Data(legacyEnvelope.utf8)))
        XCTAssertNil(old.forwardedPlainBodyIsComplete)
    }

    // Revert-check: `builder(previewHTML, isDarkMode)` in `updateForwardedPreviewHTML`
    // (passing `forwardedHTMLBody` there). And the Mac sheet's Send, Cancel and the
    // hairline above them in `ComposeView`.
    func testForwardSheet_stripsTheBannerForThePreview_andKeepsTheButtonRow() throws {
        let model = try repositorySource("esc-chatmail/ViewModels/ComposeViewModel.swift")
        XCTAssertTrue(model.contains("let previewHTML = ComposeForwardQuote.previewHTML(fromStored: forwardedHTMLBody)"))
        XCTAssertTrue(model.contains("builder(previewHTML, isDarkMode)"))

        let view = try repositorySource("esc-chatmail/Views/Compose/ComposeView.swift")
        XCTAssertTrue(view.contains("ToolbarItem(placement: .sheetLeadingBarEdge)"))
        XCTAssertTrue(view.contains("ToolbarItem(placement: .sheetTrailingBarEdge)"))
        XCTAssertTrue(view.contains(".buttonStyle(.borderedProminent)"))
        XCTAssertTrue(view.contains(".macSendKeyboardShortcut()"))
        XCTAssertTrue(view.contains("ComposeForwardQuoteCard("))
        XCTAssertTrue(view.contains("The hairline is the row they sit on."))
    }

    private func sampleForward() -> MessageFormatBuilder.ForwardResult {
        let session = AuthSession(
            tokenManagerProvider: { MockTokenManager() },
            keychainService: MockKeychainService(),
            userDefaults: UserDefaults(suiteName: "ComposeForwardQuoteTests.\(UUID().uuidString)")!,
            clearConversationCaches: {},
            cleanupDownloads: {},
            resetCoreDataStore: {},
            clearAttachmentCache: {}
        )
        session.userEmail = "me@example.com"
        return MessageFormatBuilder(authSession: session).formatForwardedMessage(
            .init(
                id: "forward-source",
                subject: "RE: document",
                internalDate: Date(timeIntervalSince1970: 1_796_569_980),
                sender: .init(email: "Elly.Pateras@ellimanpm.com", displayName: "Pateras, Elly C."),
                bodyText: "Please attached.\nBest regards",
                snippet: nil,
                originalHTML: "<html><body><p>Please attached.</p></body></html>",
                to: [
                    .init(email: "kmthau@gmail.com", displayName: "Kevin Thau"),
                    .init(email: "Marylou.Tapalla@ellimanpm.com", displayName: "Tapalla, Marylou")
                ],
                cc: [.init(email: "brynn@example.com", displayName: "Brynn Example")]
            )
        )
    }
}
