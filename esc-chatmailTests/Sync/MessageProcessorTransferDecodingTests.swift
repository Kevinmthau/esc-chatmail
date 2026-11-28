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

    /// A part labelled quoted-printable whose text has an `=` QP could not have written (here
    /// `="`) was decoded already, and is taken as it is. Its `=3D`s decode cleanly, gaining no
    /// control and staying UTF-8, so only that proof keeps it: the damage check would let it be
    /// decoded a second time.
    ///
    /// Revert-check: removing the `isProvablyDecoded` guard from
    /// `TransferEncodingDecoder.decodingQuotedPrintableIfNamed` (decoding every QP-labelled
    /// part) fails this test.
    func testQuotedPrintableLabelledPart_whoseTextProvesItIsDecoded_staysVerbatim() async throws {
        let html = #"<a href="https://example.com/reset?ref=3Dhome">Reset a=3Db</a>"#
        let message = makeMessage(payload: textPart(html, headers: [
            contentType("text/html"),
            MessageHeader(name: "Content-Transfer-Encoding", value: "quoted-printable")
        ]))

        let processed = try await MessageProcessor().processGmailMessage(message, myAliases: [])

        XCTAssertEqual(processed?.htmlBody, html)
    }

    /// A part labelled quoted-printable with no proof is still not decoded where the decode would
    /// damage it: a gained C0 control (`?id=12345` into `?id`, U+0012, `345`) or invalid UTF-8
    /// (`pwd=AbCd` into U+FFFD `Cd`), which is what a second decode of decoded text makes.
    /// `Total =20 items` decodes cleanly, so it is still decoded a second time if Gmail decoded
    /// it already: the case left open until a `format=full` capture settles Gmail's contract.
    ///
    /// Revert-check: removing the `decodeDamages` guard from
    /// `TransferEncodingDecoder.decodingQuotedPrintableIfNamed(_:contentTransferEncoding:)` fails
    /// this test.
    func testQuotedPrintableLabelledText_whoseDecodeWouldDamageIt_isKeptAsReceived() {
        let qp = "quoted-printable"
        XCTAssertEqual(TransferEncodingDecoder.decodingQuotedPrintableIfNamed("reset?id=12345", contentTransferEncoding: qp), "reset?id=12345")
        XCTAssertEqual(TransferEncodingDecoder.decodingQuotedPrintableIfNamed("pwd=AbCd", contentTransferEncoding: qp), "pwd=AbCd")
        XCTAssertEqual(
            TransferEncodingDecoder.decodingQuotedPrintableIfNamed("Total =20 items", contentTransferEncoding: qp),
            "Total   items",
            "Open: clean hex is decoded a second time"
        )
    }

    /// Two more proofs that a QP-labelled part was decoded already, both from RFC 2045 §6.7: a
    /// line over 76 characters, and a character above U+007F (QP is 7-bit). A link's `?id=23456`
    /// decodes to a clean `?id#456`, which the damage check lets through; either proof keeps it,
    /// on the inline path and the fetched one (review round 3, P1 residual).
    ///
    /// Revert-check: dropping the line-length proof from `TransferEncodingDecoder.isProvablyDecoded`
    /// fails this test's long line, and dropping the byte-above-0x7F proof fails its é.
    func testQuotedPrintableLabelledPart_withALongLineOrANonASCIICharacter_isKeptAsReceived() {
        let longLine = "Thanks for your order. You can follow it at https://shop.example.com/track?id=23456 at any time."
        XCTAssertGreaterThan(longLine.utf8.count, TransferEncodingDecoder.maximumEncodedLineLength, "Precondition")
        let accented = "Café: https://example.com/r?id=23456"
        XCTAssertLessThanOrEqual(accented.utf8.count, TransferEncodingDecoder.maximumEncodedLineLength, "Precondition")
        for text in [longLine, accented] {
            XCTAssertEqual(
                TransferEncodingDecoder.inlineBodyText(Data(text.utf8).base64UrlEncodedString(), headers: quotedPrintablePlainText),
                text,
                "Inline"
            )
            XCTAssertEqual(
                TransferEncodingDecoder.fetchedBodyText(Data(text.utf8), headers: quotedPrintablePlainText),
                text,
                "Fetched"
            )
        }
    }

    /// A line is measured without its line break, and 76 characters is still QP's to write.
    ///
    /// Revert-check: counting a carriage return toward the line in
    /// `TransferEncodingDecoder.isProvablyDecoded` fails this test.
    func testIsProvablyDecoded_measuresALineWithoutItsLineBreak() {
        let line = String(repeating: "a", count: TransferEncodingDecoder.maximumEncodedLineLength)
        XCTAssertFalse(TransferEncodingDecoder.isProvablyDecoded(Array(line.utf8)))
        XCTAssertFalse(TransferEncodingDecoder.isProvablyDecoded(Array((line + "\r\n" + line + "\n" + line).utf8)))
        XCTAssertTrue(TransferEncodingDecoder.isProvablyDecoded(Array((line + "a").utf8)))
    }

    /// HONEST SCOPE: the case left open on purpose. A short line, all ASCII, whose `=XX` decode
    /// to printable ASCII holds no proof and takes no damage, so `?id=23456` is still decoded a
    /// second time if Gmail has decoded it already, until a `format=full` capture settles Gmail's
    /// contract. Removing no production symbol fails this test; a rule that closes the case does,
    /// and then this pin changes with it.
    func testQuotedPrintableLabelledPart_shortASCIILineWithCleanHex_isStillDecodedTwice() {
        let text = "Track it: https://example.com/r?id=23456"
        let decodedTwice = "Track it: https://example.com/r?id#456"
        XCTAssertEqual(
            TransferEncodingDecoder.inlineBodyText(Data(text.utf8).base64UrlEncodedString(), headers: quotedPrintablePlainText),
            decodedTwice
        )
        XCTAssertEqual(
            String(decoding: TransferEncodingDecoder.decodingQuotedPrintableIfNamed(
                Data(text.utf8), contentTransferEncoding: "quoted-printable", requiresUTF8: true
            ), as: UTF8.self),
            decodedTwice
        )
    }

    /// Genuine QP as an encoder writes it, lines of at most 76 characters joined by soft breaks
    /// and `=` spelled `=3D`, is still decoded on both paths: each line is measured from its own
    /// line break, not from the start of the part.
    ///
    /// Revert-check: not resetting the line's length at a line feed in
    /// `TransferEncodingDecoder.isProvablyDecoded` fails this test.
    func testGenuineQuotedPrintable_withSoftBreaks_isStillDecoded() {
        let encoded = "Click <a href=3D\"https://example.com/track?id=3D23456\">here</a> to see =\n"
            + "your order status and the expected delivery date of every item in it."
        let decoded = "Click <a href=\"https://example.com/track?id=23456\">here</a> to see "
            + "your order status and the expected delivery date of every item in it."
        XCTAssertGreaterThan(decoded.utf8.count, TransferEncodingDecoder.maximumEncodedLineLength, "Precondition")
        XCTAssertEqual(
            TransferEncodingDecoder.inlineBodyText(Data(encoded.utf8).base64UrlEncodedString(), headers: quotedPrintablePlainText),
            decoded,
            "Inline"
        )
        XCTAssertEqual(
            TransferEncodingDecoder.fetchedBodyText(Data(encoded.utf8), headers: quotedPrintablePlainText),
            decoded,
            "Fetched"
        )
    }

    /// Genuine QP of ISO-2022-JP is written with ESC (`=1B$B…=1B(B`), a C0 control the damage
    /// check refuses elsewhere. Under an `iso-2022` label ESC, SO and SI are allowed, so the part
    /// is decoded and read as its Japanese.
    ///
    /// Revert-check: passing `allowsISO2022Controls: false` in
    /// `TransferEncodingDecoder.fetchedBodyText` fails this test.
    func testFetchedQuotedPrintablePart_inISO2022JP_isDecodedThenReadByItsLabel() {
        let headers = [
            MessageHeader(name: "Content-Type", value: "text/plain; charset=ISO-2022-JP"),
            MessageHeader(name: "Content-Transfer-Encoding", value: "quoted-printable")
        ]
        XCTAssertEqual(TransferEncodingDecoder.fetchedBodyText(Data("=1B$BF|K\\8l=1B(B".utf8), headers: headers), "日本語")
    }

    /// The first `charset=` is the part's label even when it is empty, as web's `charsetOf` reads it.
    ///
    /// Revert-check: dropping `omittingEmptySubsequences: false` from
    /// `TransferEncodingDecoder.charset(in:)` fails this test.
    func testCharset_anEmptyFirstCharsetParameter_isNoLabel() {
        XCTAssertNil(TransferEncodingDecoder.charset(in: [
            MessageHeader(name: "Content-Type", value: "text/plain; charset=; charset=koi8-r")
        ]))
    }

    /// The same check on a part fetched by attachmentId, whose bytes must be valid UTF-8 only
    /// where the part is UTF-8: windows-1252's `caf=E9` still decodes.
    ///
    /// Revert-check: removing the `decodeDamages` guard from
    /// `TransferEncodingDecoder.decodingQuotedPrintableIfNamed(_:contentTransferEncoding:requiresUTF8:)`
    /// fails this test.
    func testFetchedQuotedPrintablePart_whoseDecodeWouldDamageIt_isKeptAsReceived() async throws {
        for text in ["reset?id=12345", "pwd=AbCd"] {
            let processed = try await MessageProcessor(fetchAttachmentData: { _, _ in Data(text.utf8) })
                .processGmailMessage(makeMessage(payload: fetchedPart(headers: [
                    MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8"),
                    MessageHeader(name: "Content-Transfer-Encoding", value: "quoted-printable")
                ])), myAliases: [])
            XCTAssertEqual(processed?.plainTextBody, text)
        }
    }

    /// A fetched part labelled quoted-printable whose bytes prove they were decoded is taken as it
    /// is. Its `=3D`s decode cleanly, so only the proof keeps it.
    ///
    /// Revert-check: removing the `isProvablyDecoded` guard from
    /// `TransferEncodingDecoder.decodingQuotedPrintableIfNamed(_:contentTransferEncoding:requiresUTF8:)`
    /// fails this test.
    func testFetchedQuotedPrintablePart_whoseBytesProveTheyAreDecoded_staysVerbatim() async throws {
        let html = #"<a href="https://example.com/reset?ref=3Dhome">Reset a=3Db</a>"#
        let processed = try await MessageProcessor(fetchAttachmentData: { _, _ in Data(html.utf8) })
            .processGmailMessage(makeMessage(payload: fetchedPart(headers: [
                MessageHeader(name: "Content-Type", value: "text/html; charset=UTF-8"),
                MessageHeader(name: "Content-Transfer-Encoding", value: "quoted-printable")
            ], mimeType: "text/html")), myAliases: [])
        XCTAssertEqual(processed?.htmlBody, html)
    }

    /// big5 and euc-kr are read as WHATWG reads them (Big5-HKSCS, cp949), here only: Node's ICU
    /// and browsers differ on these bytes, so the shared corpus leaves them out. An HKSCS
    /// character is read rather than losing the body to strict Big5, though which code point it
    /// becomes is the platform's: 0x8840 is U+31C0 on macOS and in browsers, and the private-use
    /// U+F303 on the iOS 27.0 simulator and in Node (measured), so only the read is pinned.
    ///
    /// Revert-check: dropping the big5 and euc-kr folds from `WHATWGCharset.encoding(forLabel:)`
    /// fails this test.
    func testBodyCharset_big5AndEUCKR_readTheirWHATWGSupersets() {
        let big5 = BodyCharsetDecoder.decode(Data([0xA4, 0xA4, 0x88, 0x40]), charsetLabel: "big5")
        XCTAssertEqual(big5.unicodeScalars.first, "中", big5.debugDescription)
        XCTAssertEqual(big5.unicodeScalars.count, 2, big5.debugDescription)
        XCTAssertFalse(big5.unicodeScalars.contains("\u{FFFD}"), big5.debugDescription)
        XCTAssertEqual(BodyCharsetDecoder.decode(Data([0x8C, 0x63]), charsetLabel: "euc-kr"), "똠")
        XCTAssertEqual(BodyCharsetDecoder.decode(Data([0x8C, 0x63]), charsetLabel: "ks_c_5601-1987"), "똠")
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

    // MARK: - Parts fetched by attachmentId

    /// A part fetched by attachmentId is the sender's own bytes, read by its charset: windows-1252
    /// `café` (E9 alone, invalid UTF-8) and Shift_JIS `日本語` came out as U+FFFD before.
    ///
    /// Revert-check: reading the bytes as UTF-8 in `TransferEncodingDecoder.fetchedBodyText`
    /// (dropping `BodyCharsetDecoder`) fails this test.
    func testFetchedPart_inALegacyCharset_isReadByItsLabel() async throws {
        let cases: [(bytes: Data, charset: String, expected: String)] = [
            (Data([0x63, 0x61, 0x66, 0xE9]), "windows-1252", "café"),
            // ① (87 40) is Windows-31J, which WHATWG reads `shift_jis` as; CoreFoundation's
            // strict Shift_JIS refused it and the whole body was U+FFFD.
            (Data([0x93, 0xFA, 0x96, 0x7B, 0x8C, 0xEA, 0x87, 0x40]), "Shift_JIS", "日本語①"),
            ("日本語".data(using: .iso2022JP)!, "iso-2022-jp", "日本語")
        ]
        for (bytes, charset, expected) in cases {
            let processed = try await MessageProcessor(fetchAttachmentData: { _, _ in bytes })
                .processGmailMessage(makeMessage(payload: fetchedPart(headers: [
                    MessageHeader(name: "Content-Type", value: "text/plain; charset=\"\(charset)\"")
                ])), myAliases: [])
            XCTAssertEqual(processed?.plainTextBody, expected, charset)
        }
    }

    /// ISO-2022-JP is 7-bit, so its bytes are valid UTF-8 and only its label and its escape
    /// sequences say what they are.
    ///
    /// Revert-check: removing the ISO-2022 branch of `BodyCharsetDecoder.decode` fails this test.
    func testFetchedPart_inISO2022JP_isNotReadAsUTF8() {
        let bytes = "日本語".data(using: .iso2022JP)!
        XCTAssertNotNil(String(data: bytes, encoding: .utf8), "Precondition: the bytes are valid UTF-8")
        XCTAssertEqual(BodyCharsetDecoder.decode(bytes, charsetLabel: "ISO-2022-JP"), "日本語")
    }

    /// A comment after the label (RFC 2045's own example is `charset=us-ascii (Plain text)`) is
    /// not part of it, so the label is folded as WHATWG folds it: `iso-8859-1 (Western)` is
    /// windows-1252, where 0x92 is ’. Read with its comment the label was CoreFoundation's to
    /// read or refuse, by rules that differ between macOS and the iOS simulator (measured), which
    /// made 0x92 Latin-1's invisible C1 control or U+FFFD; web's `TextDecoder` refused it.
    ///
    /// Revert-check: dropping the cut at a space or `(` in `TransferEncodingDecoder.charset(in:)`
    /// fails this test.
    func testFetchedPart_whoseCharsetCarriesAComment_isReadByTheLabelBeforeIt() async throws {
        XCTAssertEqual(TransferEncodingDecoder.charset(in: [
            MessageHeader(name: "Content-Type", value: "text/plain; charset=\"windows-1252\" (Western)")
        ]), "windows-1252")

        let processed = try await MessageProcessor(fetchAttachmentData: { _, _ in Data([0x49, 0x92, 0x6D]) })
            .processGmailMessage(makeMessage(payload: fetchedPart(headers: [
                MessageHeader(name: "Content-Type", value: "text/plain; charset=iso-8859-1 (Western)")
            ])), myAliases: [])
        XCTAssertEqual(processed?.plainTextBody, "I\u{2019}m")
    }

    /// Bytes that are valid UTF-8 stay UTF-8 whatever the label: a mislabelled part, which a
    /// windows-1252 read would make mojibake. And an inline `body.data` is never read by its
    /// label, because Gmail serves inline text parts as UTF-8.
    ///
    /// Revert-check: moving the label's encoding ahead of strict UTF-8 in
    /// `BodyCharsetDecoder.decode` fails this test.
    func testUTF8Bytes_labelledWindows1252_stayUTF8_fetchedOrInline() async throws {
        let bytes = Data("café 日本".utf8)
        let label = [MessageHeader(name: "Content-Type", value: "text/plain; charset=windows-1252")]

        let fetched = try await MessageProcessor(fetchAttachmentData: { _, _ in bytes })
            .processGmailMessage(makeMessage(payload: fetchedPart(headers: label)), myAliases: [])
        XCTAssertEqual(fetched?.plainTextBody, "café 日本")

        let inline = try await MessageProcessor()
            .processGmailMessage(makeMessage(payload: textPart("café 日本", headers: label)), myAliases: [])
        XCTAssertEqual(inline?.plainTextBody, "café 日本")
    }

    /// Quoted-printable is decoded on the fetched bytes, then they are read by their charset:
    /// `caf=E9` in windows-1252 is `café`, where decoding it as text made E9 a lone UTF-8 byte.
    ///
    /// Revert-check: decoding the quoted-printable after the charset (on text) in
    /// `TransferEncodingDecoder.fetchedBodyText` fails this test.
    func testFetchedQuotedPrintablePart_inWindows1252_isDecodedThenReadByItsLabel() async throws {
        let processed = try await MessageProcessor(fetchAttachmentData: { _, _ in Data("caf=E9 au lait".utf8) })
            .processGmailMessage(makeMessage(payload: fetchedPart(headers: [
                MessageHeader(name: "Content-Type", value: "text/plain; charset=windows-1252"),
                MessageHeader(name: "Content-Transfer-Encoding", value: "quoted-printable")
            ])), myAliases: [])
        XCTAssertEqual(processed?.plainTextBody, "café au lait")
    }

    // MARK: - Helpers

    private let quotedPrintablePlainText = [
        MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8"),
        MessageHeader(name: "Content-Transfer-Encoding", value: "quoted-printable")
    ]

    private func fetchedPart(headers: [MessageHeader], mimeType: String = "text/plain") -> MessagePart {
        MessagePart(
            partId: "",
            mimeType: mimeType,
            filename: nil,
            headers: [
                MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                MessageHeader(name: "To", value: "me@example.com"),
                MessageHeader(name: "Subject", value: "Fetched part")
            ] + headers,
            body: MessageBody(size: 30_000, data: nil, attachmentId: "att-fetched"),
            parts: nil
        )
    }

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
