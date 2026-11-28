import XCTest
@testable import esc_chatmail

/// Quoted-printable is decoded only where a part's own header names it, and not even then where
/// the text proves it is already decoded (architecture review 2026-11, gap-mime-decoding-i18n#3).
/// A part with no Content-Transfer-Encoding is 7bit (RFC 2045), and ingest used to decode it by
/// a guess (`=\n`, `=3d`, `=3c`, `=3e` anywhere in it), which turned `?id=12345` into `?id`,
/// U+0012, `345`, and decoded embedded raw source a second time.
///
/// Whether Gmail's `format=full` hands a QP-labelled part over still encoded has not been
/// measured; the already-decoded check is the interim rule until a capture settles it.
final class MessageProcessorTransferDecodingTests: XCTestCase {

    // MARK: - Header-less parts

    /// A header-less part holding a raw message whose inner HTML part is QP: the inner part is
    /// decoded once, by its own header, so `?v=1712345678` (encoded `?v=3D1712345678`)
    /// survives. Decoded first as a whole by the guess, `=3D17` became `=17` and the inner
    /// decode then made it the byte 0x17.
    ///
    /// Revert-check: decoding a header-less part when it looks like quoted-printable (the old
    /// `looksQuotedPrintable` guess), in `TransferEncodingDecoder.decodingQuotedPrintableIfNamed`,
    /// fails this test.
    func testHeaderlessPart_embeddingQuotedPrintableRawSource_keepsItsQueryValue() async throws {
        let rawSource = """
        Content-Type: multipart/alternative; boundary="inner-boundary"
        MIME-Version: 1.0

        --inner-boundary
        Content-Type: text/html; charset="utf-8"
        Content-Transfer-Encoding: quoted-printable

        <html><body><a href=3D"https://example.com/watch?v=3D1712345678">Watch</a></body></html>

        --inner-boundary--
        """
        let message = makeMessage(payload: textPart(rawSource, headers: [contentType("text/plain")]))

        let processed = try await MessageProcessor().processGmailMessage(message, myAliases: [])

        let html = try XCTUnwrap(processed?.htmlBody, "The probe recovers the embedded HTML")
        XCTAssertTrue(html.contains("https://example.com/watch?v=1712345678"), html)
    }

    /// Revert-check: decoding a header-less part when it looks like quoted-printable (the old
    /// `looksQuotedPrintable` guess), in `TransferEncodingDecoder.decodingQuotedPrintableIfNamed`,
    /// fails this test.
    func testHeaderlessPart_thatLooksQuotedPrintable_isKeptAsItIs() async throws {
        let text = "Reset: https://example.com/reset?id=12345&token=Ab\nTitle\n=====\nThe a=3Db case\n"
        let message = makeMessage(payload: textPart(text, headers: [contentType("text/plain")]))

        let processed = try await MessageProcessor().processGmailMessage(message, myAliases: [])

        let plain = try XCTUnwrap(processed?.plainTextBody)
        XCTAssertTrue(plain.contains("?id=12345&token=Ab"), plain)
        XCTAssertTrue(plain.contains("Title\n====="), plain)
        XCTAssertTrue(plain.contains("a=3Db"), plain)
    }

    // MARK: - QP-labelled parts

    /// A part labelled quoted-printable whose text has an `=` that QP could not have written
    /// (`="`, `=1` then a non-hex digit is still hex; `= ` is not) was decoded already: taken
    /// as it is, its `?id=12345` survives.
    ///
    /// Revert-check: removing the `isProvablyDecoded` guard from
    /// `TransferEncodingDecoder.decodingQuotedPrintableIfNamed` (decoding every QP-labelled
    /// part) fails this test.
    func testQuotedPrintableLabelledPart_whoseTextProvesItIsDecoded_staysVerbatim() async throws {
        let html = #"<a href="https://example.com/reset?id=12345">Reset</a>"#
        let message = makeMessage(payload: textPart(html, headers: [
            contentType("text/html"),
            MessageHeader(name: "Content-Transfer-Encoding", value: "quoted-printable")
        ]))

        let processed = try await MessageProcessor().processGmailMessage(message, myAliases: [])

        XCTAssertEqual(processed?.htmlBody, html)
    }

    /// A part labelled quoted-printable that is still encoded is decoded, as before.
    func testQuotedPrintableLabelledPart_stillEncoded_isDecoded() async throws {
        let encoded = "<p>caf=C3=A9 au lait, see https://example.com/?id=3D12345</p>=\n<p>next</p>"
        let message = makeMessage(payload: textPart(encoded, headers: [
            contentType("text/html"),
            MessageHeader(name: "Content-Transfer-Encoding", value: "quoted-printable")
        ]))

        let processed = try await MessageProcessor().processGmailMessage(message, myAliases: [])

        XCTAssertEqual(processed?.htmlBody, "<p>café au lait, see https://example.com/?id=12345</p><p>next</p>")
    }

    // MARK: - Helpers

    private func contentType(_ value: String) -> MessageHeader {
        MessageHeader(name: "Content-Type", value: "\(value); charset=UTF-8")
    }

    private func textPart(_ text: String, headers: [MessageHeader]) -> MessagePart {
        MessagePart(
            partId: "",
            mimeType: headers.first { $0.name == "Content-Type" }?.value.components(separatedBy: ";").first,
            filename: nil,
            headers: [
                MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                MessageHeader(name: "To", value: "me@example.com"),
                MessageHeader(name: "Subject", value: "Transfer decoding")
            ] + headers,
            body: MessageBody(size: text.utf8.count, data: Data(text.utf8).base64UrlEncodedString(), attachmentId: nil),
            parts: nil
        )
    }

    private func makeMessage(id: String = "m-transfer", payload: MessagePart) -> GmailMessage {
        GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["INBOX"],
            snippet: "Snippet \(id)",
            historyId: nil,
            internalDate: "1700000000000",
            payload: payload,
            sizeEstimate: 1_000
        )
    }
}
