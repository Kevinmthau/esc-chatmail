import XCTest
@testable import esc_chatmail

/// The user's own mail keeps the text they typed: ingest puts no line break
/// before a closing phrase at its end (`OwnTextSignOffPolicy`), so the echo of
/// a reply derives the same preview the optimistic row showed and the bubble
/// does not grow a line when sync replaces it. Received mail still gets the
/// break.
final class OwnMessageSignOffPreviewTests: XCTestCase {
    private static let typed = "Can you please email them directly to coordinate? Thank you!"

    /// The reply in the 2026-12 recording, as `MimeBuilder` sends a reply with
    /// no quote (`convertPlainTextToReplyHTML`'s one-paragraph shape).
    private static let sentHTML =
        "<html><body><div style=\"margin: 0;\">\(typed)</div></body></html>"

    /// Revert-check: `OwnTextSignOffPolicy.formatsSignOffLineBreaks` (answering
    /// true for own mail, the echo's preview is "…coordinate?\n\nThank you!").
    func testProcessGmailMessage_ownReplyEndingInAClosing_previewIsTheTypedText() async throws {
        let message = Self.message(id: "own-html", mimeType: "text/html", body: Self.sentHTML, from: "me@example.com")
        let result = try await MessageProcessor().processGmailMessage(message, myAliases: ["me@example.com"])
        let processed = try XCTUnwrap(result)
        XCTAssertTrue(processed.headers.isFromMe)
        XCTAssertEqual(processed.chatPreviewText, Self.typed)
    }

    /// The plain-text branch of the preview, for an own message with no HTML.
    /// Revert-check: `formatsSignOffLineBreaks` passed to the plain-text
    /// `processedChatPreviewText` calls in `createChatPreviewText`.
    func testProcessGmailMessage_ownPlainTextEndingInAClosing_previewIsTheTypedText() async throws {
        let message = Self.message(id: "own-plain", mimeType: "text/plain", body: Self.typed, from: "me@example.com")
        let result = try await MessageProcessor().processGmailMessage(message, myAliases: ["me@example.com"])
        let processed = try XCTUnwrap(result)
        XCTAssertTrue(processed.headers.isFromMe)
        XCTAssertEqual(processed.chatPreviewText, Self.typed)
    }

    /// Received mail is unchanged: the same body from someone else still gets
    /// the break, and ingest still matches the repair's derivation.
    /// HONEST SCOPE: passes with the fix reverted; it pins that the fix stays
    /// on own mail.
    func testProcessGmailMessage_receivedMessageEndingInAClosing_keepsTheSignOffBreak() async throws {
        let message = Self.message(id: "received", mimeType: "text/html", body: Self.sentHTML, from: "sender@example.com")
        let result = try await MessageProcessor().processGmailMessage(message, myAliases: ["me@example.com"])
        let processed = try XCTUnwrap(result)
        XCTAssertFalse(processed.headers.isFromMe)
        XCTAssertEqual(
            processed.chatPreviewText,
            "Can you please email them directly to coordinate?\n\nThank you!"
        )
        // The repair's derivation, with the sender the repair reads off the row: the
        // header's, which ingest derived with.
        XCTAssertEqual(
            processed.chatPreviewText,
            MessageProcessor.deriveHTMLChatPreview(
                from: try XCTUnwrap(processed.storedHTML),
                sender: SignatureSender(displayName: "Someone", address: "sender@example.com")
            )
        )
    }

    private static func message(id: String, mimeType: String, body: String, from: String) -> GmailMessage {
        GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["SENT"],
            snippet: typed,
            historyId: "1",
            internalDate: "1704067200000",
            payload: MessagePart(
                partId: "",
                mimeType: mimeType,
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Someone <\(from)>"),
                    MessageHeader(name: "To", value: "Other <other@example.com>"),
                    MessageHeader(name: "Content-Type", value: "\(mimeType); charset=utf-8"),
                ],
                body: MessageBody(size: body.utf8.count, data: Data(body.utf8).base64EncodedString(), attachmentId: nil),
                parts: nil
            ),
            sizeEstimate: nil
        )
    }
}
