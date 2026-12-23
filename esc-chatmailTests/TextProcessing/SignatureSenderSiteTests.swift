import XCTest
@testable import esc_chatmail

/// That each place that derives something from a stored body reads the sender's evidence, and
/// reads none for the user's own mail. The compiler makes a site pass a sender; it cannot tell a
/// site that passes `.unknown` for want of looking, and every test of the removers calls them
/// directly. `SignatureSenderThreadingSourceTests` counts those sites; these show the answer.
///
/// One signature, which goes only with its sender: the title is in no list and the block has no
/// sign-off. The launch repair's own re-derivation is `ChatPreviewRepairTests`'.
final class SignatureSenderSiteTests: XCTestCase {

    private static let name = "Jane Smith"
    private static let address = "jane@acme.example.com"
    private static let sender = SignatureSender(displayName: name, address: address)
    private static let html = "<div>The courier comes on Thursday.</div><div>Jane Smith</div>"
        + "<div>Research Fellow, Dept. of Physics</div><div>jane@acme.example.com</div><div>555-123-4567</div>"
    private static let text = "The courier comes on Thursday."

    /// Revert-check: `sender:` at `processGmailMessage`'s derivations, in place of
    /// `headers.signatureSender`, given `.unknown` fails the received half.
    func testIngest_readsTheHeadersSender_andNoneForOwnMail() async throws {
        let ingested = try await MessageProcessor().processGmailMessage(Self.gmailMessage(), myAliases: ["me@example.com"])
        let received = try XCTUnwrap(ingested)
        XCTAssertEqual(received.chatPreviewText, Self.text)
        XCTAssertEqual(received.cleanedSnippet, Self.text)

        let ingestedOwn = try await MessageProcessor().processGmailMessage(Self.gmailMessage(), myAliases: [Self.address])
        let own = try XCTUnwrap(ingestedOwn)
        XCTAssertTrue(own.headers.isFromMe)
        XCTAssertTrue(try XCTUnwrap(own.chatPreviewText).contains("Research Fellow"))
        XCTAssertTrue(try XCTUnwrap(own.cleanedSnippet).contains("Research Fellow"))
    }

    /// Revert-check: `sender: sender` in `ChatPreviewRepair.backfilledPreview`'s
    /// `processMessage` call given `.unknown` fails this.
    func testBlankPreviewBackfill_readsTheRowsSender() throws {
        let handler = HTMLContentHandler.shared
        let id = "signature-sender-site-\(UUID().uuidString)"
        defer { handler.deleteHTML(for: id) }
        let uri = try XCTUnwrap(handler.saveHTML(Self.html, for: id)).absoluteString
        func backfilled(_ sender: SignatureSender) -> String? {
            ChatPreviewRepair.backfilledPreview(
                messageId: id, isFromMe: false, subject: "Courier", senderEmail: Self.address, sender: sender,
                bodyStorageURI: uri, bodyText: nil, handler: handler
            )
        }

        XCTAssertEqual(backfilled(Self.sender), Self.text)
        XCTAssertTrue(try XCTUnwrap(backfilled(.unknown)).contains("Research Fellow"))
    }

    /// The card's HTML is cleaned by the same scan.
    ///
    /// Revert-check: `sender: sender` in `HTMLContentLoader.prepareHTMLForDisplay` given
    /// `.unknown` fails this.
    func testPreviewCardHTML_readsTheRowsSender() {
        func prepared(_ sender: SignatureSender) -> String {
            HTMLContentLoader.shared.prepareHTMLForDisplay(Self.html, cleanupMode: .quotedAndSignature, sender: sender)
        }

        XCTAssertFalse(prepared(Self.sender).contains("Research Fellow"))
        XCTAssertTrue(prepared(.unknown).contains("Research Fellow"))
    }

    /// The bubble hides an image the cleanup took with the signature, so a signature that goes
    /// only with its sender takes its logo only with it.
    ///
    /// Revert-check: `sender: sender` in `MessageBubbleHTMLAnalysisBuilder`'s cleanup given
    /// `.unknown` fails this.
    func testBubbleImages_hideTheSignaturesLogoOnlyWithItsSender() {
        let html = Self.html.replacingOccurrences(
            of: "555-123-4567", with: #"555-123-4567<br><img src="cid:logo@acme" width="180" height="60" alt="Acme">"#
        )
        func hidden(_ sender: SignatureSender) -> Set<String> {
            MessageBubbleHTMLAnalysisBuilder.build(
                canonicalHTML: html, hasHTMLSourceHint: true, isForwardedEmail: false, isLikelyCalendarInvite: false,
                bodyText: nil, cleanedSnippet: nil, sender: sender, subject: "Courier",
                attachmentSnapshots: [
                    MessageBubbleAttachmentSnapshot(
                        contentId: "logo@acme", filename: "logo.png", mimeType: "image/png",
                        stateRaw: Attachment.State.downloaded.rawValue, localURL: nil,
                        byteSize: 42_000, pageCount: 0, width: 360, height: 120
                    )
                ]
            ).nonDisplayableInlineContentIDs
        }

        XCTAssertEqual(hidden(Self.sender), ["logo@acme"])
        XCTAssertEqual(hidden(.unknown), [])
    }

    /// The verdict is the classifier's over the cleaned body: a card's markup that is only the
    /// signature's makes the message no card.
    ///
    /// Revert-check: `sender: inputs.sender` in `RichContentVerdictResolver.verdict` given
    /// `.unknown` fails this.
    func testRichContentVerdict_readsTheInputsSender() throws {
        let handler = HTMLContentHandler.shared
        let id = "signature-sender-verdict-\(UUID().uuidString)"
        defer { handler.deleteHTML(for: id) }
        // A `<header>` anywhere makes a card. Here the only one is in the signature.
        let html = Self.html.replacingOccurrences(of: "555-123-4567", with: "<header>555-123-4567</header>")
        let uri = try XCTUnwrap(handler.saveHTML(html, for: id)).absoluteString
        func verdict(_ sender: SignatureSender) -> RichContentVerdict {
            RichContentVerdictResolver.verdict(
                for: RichContentVerdictInputs(
                    messageID: id, isFromMe: false, bodyStorageURI: uri, bodyText: nil, snippet: nil, sender: sender
                ),
                handler: handler
            )
        }

        XCTAssertEqual(verdict(Self.sender), .notRich)
        XCTAssertEqual(verdict(.unknown), .rich)
    }

    private static func gmailMessage() -> GmailMessage {
        GmailMessage(
            id: "site", threadId: "t-site", labelIds: ["INBOX"], snippet: "snippet", historyId: "1",
            internalDate: "1704067200000",
            payload: MessagePart(
                partId: "", mimeType: "text/html", filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "\(name) <\(address)>"),
                    MessageHeader(name: "To", value: "me@example.com"),
                    MessageHeader(name: "Content-Type", value: "text/html; charset=utf-8")
                ],
                body: MessageBody(size: html.utf8.count, data: Data(html.utf8).base64EncodedString(), attachmentId: nil),
                parts: nil
            ),
            sizeEstimate: html.utf8.count
        )
    }
}
