import XCTest
@testable import esc_chatmail

/// The Developer Tools MIME reader (`RawMIMEMessage`) over raw RFC 822 bytes: structure,
/// transfer and charset decoding, Content-IDs, and what it tolerates. Messages are built here
/// with CRLF unless a test is about LF.
final class RawMIMEParserTests: XCTestCase {

    // MARK: - Multipart HTML and plain text

    /// A multipart that is itself a file is no body, nor is anything inside it, as sync reads
    /// it (`MIMEBodyExtractor.isAttachmentContentPart`); a blank leaf is skipped too.
    /// Revert-check: putting `guard !contentType.hasPrefix("multipart/")` back in
    /// `RawMIMEPart.isAttachment`, or removing the non-blank test in
    /// `RawMIMEMessage.firstBodyLeaf`.
    func testBodyParts_attachedMultipartAndBlankLeaf_areSkipped() {
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/mixed; boundary="M"

            --M
            Content-Type: multipart/alternative; boundary="A"
            Content-Disposition: attachment; filename="old.eml"

            --A
            Content-Type: text/html; charset=utf-8

            <p>attached</p>
            --A--
            --M
            Content-Type: text/html; charset=utf-8

            \("   ")
            --M
            Content-Type: text/html; charset=utf-8

            <p>body</p>
            --M--
            """))

        XCTAssertEqual(message.root.children.first?.isAttachment, true)
        XCTAssertEqual(message.htmlBodyPart?.path, "3")
        XCTAssertEqual(message.htmlBodyPart.map(message.decodedText(of:)), "<p>body</p>")
    }

    /// Apple Mail's split around an inline photo: sync joins the HTML after the photo to the
    /// body, so the report must not blame sync for the difference.
    /// Revert-check: `RawMIMEMessage.hasBodyContinuation(ofType:)`.
    func testHasBodyContinuation_htmlAfterAnInlineImage_isFound() {
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/mixed; boundary=M

            --M
            Content-Type: text/html

            <p>one</p>
            --M
            Content-Type: image/jpeg; name="a.jpg"
            Content-Disposition: inline; filename="a.jpg"

            AAAA
            --M
            Content-Type: text/html

            <p>two</p>
            --M--
            """))

        XCTAssertTrue(message.hasBodyContinuation(ofType: "text/html"))
        XCTAssertFalse(message.hasBodyContinuation(ofType: "text/plain"))
        XCTAssertEqual(message.htmlBodyPart?.path, "1")
    }

    /// Revert-check: the label cut in `RawMIMEPart.charset`, as `TransferEncodingDecoder.charset(in:)`.
    func testCharset_commentAfterTheLabel_isCutAsTheAppCutsIt() {
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: text/html; charset=iso-8859-1 (Latin)

            caf\u{E9}
            """))

        XCTAssertEqual(message.root.charset, "iso-8859-1")
    }

    func testParse_multipartAlternative_findsBothBodiesAndDecodesQuotedPrintable() {
        let message = RawMIMEMessage(data: Self.crlf("""
            From: a@example.com
            Subject: Hi
            MIME-Version: 1.0
            Content-Type: multipart/alternative; boundary="B"

            preamble
            --B
            Content-Type: text/plain; charset=utf-8
            Content-Transfer-Encoding: quoted-printable

            Caf=C3=A9
            --B
            Content-Type: text/html; charset=utf-8
            Content-Transfer-Encoding: quoted-printable

            <p style=3D"x">Caf=C3=A9 long=
             line</p>
            --B--
            epilogue
            """))

        XCTAssertEqual(message.root.contentType, "multipart/alternative")
        XCTAssertEqual(message.root.children.map(\.path), ["1", "2"])
        XCTAssertEqual(message.plainTextBodyPart?.path, "1")
        XCTAssertEqual(message.htmlBodyPart?.path, "2")
        XCTAssertEqual(message.plainTextBodyPart.map(message.decodedText(of:)), "Café")
        XCTAssertEqual(message.htmlBodyPart.map(message.decodedText(of:)), "<p style=\"x\">Café long line</p>")
        XCTAssertEqual(message.allWarnings, [])
    }

    /// The CRLF before a delimiter belongs to the delimiter (RFC 2046 §5.1.1): a part's bytes
    /// end before it, and the byte ranges cut exactly the part's own bytes.
    func testParse_partBodyRange_excludesTheLineBreakBeforeTheDelimiter() {
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/mixed; boundary=X

            --X

            body one
            --X--
            """))

        let part = try? XCTUnwrap(message.root.children.first)
        XCTAssertEqual(part.map { String(decoding: message.rawBodyBytes(of: $0), as: UTF8.self) }, "body one")
        XCTAssertEqual(part?.contentType, "text/plain", "A part with no Content-Type is text/plain")
        XCTAssertEqual(part?.hasExplicitContentType, false)
    }

    // MARK: - Nested structures and inline images

    func testParse_nestedMixedRelatedAlternative_buildsTheTreeAndFindsContentIDs() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/mixed; boundary="M"

            --M
            Content-Type: multipart/related; boundary="R"

            --R
            Content-Type: multipart/alternative; boundary="A"

            --A
            Content-Type: text/plain

            Plain
            --A
            Content-Type: text/html; charset=utf-8
            Content-Transfer-Encoding: base64

            \(Data("<img src=\"cid:logo@x\">".utf8).base64EncodedString())
            --A--
            --R
            Content-Type: image/png
            Content-Transfer-Encoding: base64
            Content-ID: <logo@x>
            Content-Disposition: inline; filename="logo.png"

            \(png.base64EncodedString())
            --R--
            --M
            Content-Type: application/pdf; name="a.pdf"
            Content-Disposition: attachment

            %PDF
            --M--
            """))

        XCTAssertEqual(message.allParts.map(\.path), ["", "1", "1.1", "1.1.1", "1.1.2", "1.2", "2"])
        XCTAssertEqual(message.htmlBodyPart?.path, "1.1.2")
        XCTAssertEqual(message.htmlBodyPart.map(message.decodedText(of:)), "<img src=\"cid:logo@x\">")
        XCTAssertEqual(message.contentIDs, ["logo@x"])
        let image = message.allParts.first { $0.path == "1.2" }
        XCTAssertEqual(image.map(message.decodedBodyBytes(of:)), png)
        XCTAssertEqual(image?.isAttachment, true, "A filename makes a part a file, as sync reads it")
        XCTAssertEqual(message.allParts.first { $0.path == "2" }?.filename, "a.pdf")
    }

    /// A body part inside a file is never the message's body (`MIMEBodyExtractor`'s rule).
    /// Sync's walk goes into a `message/rfc822` part that is not a file, so its HTML is the
    /// body sync stores; an attached one (disposition or filename) is a file and is not.
    /// Revert-check: returning nil at every `message/rfc822` part in `RawMIMEMessage.firstBodyLeaf`.
    func testParse_htmlInsideAForwardedPart_isTheBodyAsSyncReadsIt_unlessAttached() {
        let inline = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/mixed; boundary=F

            --F
            Content-Type: text/plain

            See below.
            --F
            Content-Type: message/rfc822

            Subject: Inner
            Content-Type: text/html

            <p>Inner</p>
            --F--
            """))
        XCTAssertEqual(inline.htmlBodyPart?.path, "2.rfc822")
        XCTAssertEqual(inline.plainTextBodyPart?.path, "1")
        let inner = inline.allParts.first { $0.path == "2.rfc822" }
        XCTAssertEqual(inner?.contentType, "text/html")
        XCTAssertEqual(inner?.header(named: "subject")?.value, "Inner")

        let attached = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/mixed; boundary=F

            --F
            Content-Type: text/plain

            See below.
            --F
            Content-Type: message/rfc822
            Content-Disposition: attachment

            Subject: Inner
            Content-Type: text/html

            <p>Inner</p>
            --F--
            """))
        XCTAssertNil(attached.htmlBodyPart)
        XCTAssertEqual(attached.plainTextBodyPart?.path, "1")
    }

    func testParse_multipartDigest_childrenDefaultToMessageRFC822() {
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/digest; boundary=D

            --D

            Subject: One

            Body one
            --D--
            """))

        XCTAssertEqual(message.root.children.first?.contentType, "message/rfc822")
        XCTAssertEqual(message.root.children.first?.children.first?.header(named: "Subject")?.value, "One")
    }

    // MARK: - Encodings and character sets

    func testDecode_base64WithLineBreaks_decodes() {
        let text = String(repeating: "Lorem ipsum dolor sit amet. ", count: 20)
        let encoded = Data(text.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: text/plain; charset=utf-8
            Content-Transfer-Encoding: BASE64


            """) + Data(encoded.utf8))

        XCTAssertEqual(message.root.transferEncoding, "base64")
        XCTAssertEqual(message.decodedText(of: message.root), text)
    }

    func testDecode_isoLatin1QuotedPrintable_readsByItsCharset() {
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: text/html; charset="ISO-8859-1"
            Content-Transfer-Encoding: quoted-printable

            <p>Ma=F1ana =E9t=E9</p>
            """))

        XCTAssertEqual(message.root.charset, "iso-8859-1")
        XCTAssertEqual(message.decodedText(of: message.root), "<p>Mañana été</p>")
    }

    func testDecode_windows1252EightBit_readsTheEuroSign() {
        var data = Self.crlf("""
            Content-Type: text/plain; charset=windows-1252
            Content-Transfer-Encoding: 8bit


            """)
        data.append(contentsOf: [0x80, 0x20, 0x35])

        let message = RawMIMEMessage(data: data)

        XCTAssertEqual(message.decodedText(of: message.root), "€ 5")
    }

    func testDecode_shiftJIS_readsByItsCharset() throws {
        let japanese = "日本語"
        let bytes = try XCTUnwrap(japanese.data(using: .shiftJIS))
        var data = Self.crlf("""
            Content-Type: text/plain; charset=Shift_JIS


            """)
        data.append(bytes)

        let message = RawMIMEMessage(data: data)

        XCTAssertEqual(message.decodedText(of: message.root), japanese)
    }

    func testHeaders_encodedWordsAndNonUTF8Bytes_areReadable() {
        var data = Data("Subject: =?UTF-8?B?Q2Fmw6k=?=\r\nFrom: Jos".utf8)
        data.append(0xE9)
        data.append(contentsOf: Data(" <j@example.es>\r\nTo: a@example.com,\r\n b@example.com\r\n\r\nbody".utf8))

        let message = RawMIMEMessage(data: data)

        XCTAssertEqual(message.root.header(named: "subject")?.decodedValue, "Café")
        XCTAssertEqual(message.root.header(named: "from")?.value, "José <j@example.es>", "Read as ISO-8859-1, never dropped")
        XCTAssertEqual(message.root.header(named: "to")?.value, "a@example.com, b@example.com", "Folded lines are unfolded")
    }

    func testParameters_rfc2231ExtendedFilename_isDecoded() {
        let parsed = RawMIMEHeaderParameters.parse("attachment; filename*=UTF-8''re%C3%A7u%20final.pdf")

        XCTAssertEqual(parsed.primary, "attachment")
        XCTAssertEqual(parsed.parameters["filename"], "reçu final.pdf")
    }

    func testParameters_rfc2231Continuations_areJoinedInOrder() {
        let parsed = RawMIMEHeaderParameters.parse("application/pdf; name*1=\"two.pdf\"; name*0=\"part-\"")

        XCTAssertEqual(parsed.parameters["name"], "part-two.pdf")
    }

    func testParameters_quotedSemicolon_staysInTheValue() {
        let parsed = RawMIMEHeaderParameters.parse("multipart/mixed; boundary=\"a;b\"; charset=utf-8")

        XCTAssertEqual(parsed.parameters["boundary"], "a;b")
        XCTAssertEqual(parsed.parameters["charset"], "utf-8")
    }

    // MARK: - Malformed input

    func testParse_missingClosingBoundaryAndLFOnly_keepsThePartsAndWarns() {
        let message = RawMIMEMessage(data: Data("""
            Content-Type: multipart/alternative; boundary=XYZ
            Not a header line
            Subject: still read

            --XYZ
            Content-Type: text/html

            <table><tr><td>Unclosed <b>bold
            --XYZ
            Content-Type: text/plain

            last part
            """.utf8))

        XCTAssertEqual(message.root.children.count, 2)
        XCTAssertEqual(message.htmlBodyPart.map(message.decodedText(of:)), "<table><tr><td>Unclosed <b>bold")
        XCTAssertEqual(message.root.header(named: "subject")?.value, "still read")
        XCTAssertTrue(message.allWarnings.contains { $0.contains("closing boundary missing") })
        XCTAssertTrue(message.allWarnings.contains { $0.contains("without a colon") })
    }

    func testParse_multipartWithoutBoundary_keepsTheBodyWhole() {
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/mixed

            anything
            """))

        XCTAssertTrue(message.root.children.isEmpty)
        XCTAssertTrue(message.allWarnings.contains { $0.contains("without a boundary") })
    }

    func testParse_noHeaderBlock_readsTheWholeInputAsBody() {
        let message = RawMIMEMessage(data: Data("<html><body>hi</body></html>".utf8))

        XCTAssertTrue(message.root.headers.isEmpty)
        XCTAssertEqual(message.decodedText(of: message.root), "<html><body>hi</body></html>")
    }

    func testParse_boundaryThatPrefixesAnotherLine_isNotADelimiter() {
        let message = RawMIMEMessage(data: Self.crlf("""
            Content-Type: multipart/mixed; boundary=abc

            --abc

            --abcdef is text
            --abc--
            """))

        XCTAssertEqual(message.root.children.count, 1)
        XCTAssertEqual(message.root.children.first.map { message.decodedText(of: $0) }, "--abcdef is text")
    }

    func testParse_nestingBeyondTheLimit_stopsWithAWarning() {
        var text = ""
        for level in 0...(RawMIMEMessage.maximumDepth + 2) {
            text += "Content-Type: multipart/mixed; boundary=b\(level)\r\n\r\n--b\(level)\r\n"
        }
        text += "Content-Type: text/plain\r\n\r\ndeep\r\n"

        let message = RawMIMEMessage(data: Data(text.utf8))

        XCTAssertLessThanOrEqual(message.allParts.map(\.depth).max() ?? 0, RawMIMEMessage.maximumDepth)
        XCTAssertTrue(message.allWarnings.contains { $0.contains("nesting deeper") })
    }

    // MARK: - Large attachments

    func testParse_largeAttachment_isMeasuredAndNotTheBody() {
        let attachment = Data((0..<(3 * 1024 * 1024)).map { UInt8($0 % 251) })
        var data = Self.crlf("""
            Content-Type: multipart/mixed; boundary=L

            --L
            Content-Type: text/html

            <p>See attached</p>
            --L
            Content-Type: application/octet-stream; name="big.bin"
            Content-Transfer-Encoding: base64


            """)
        data.append(Data(attachment.base64EncodedString(options: .lineLength76Characters).utf8))
        data.append(Self.crlf("\n--L--\n"))

        let message = RawMIMEMessage(data: data)

        XCTAssertEqual(message.htmlBodyPart?.path, "1")
        let file = try? XCTUnwrap(message.allParts.first { $0.path == "2" })
        XCTAssertEqual(file.map { message.decodedBodyBytes(of: $0) }, attachment)
        XCTAssertEqual(file?.isAttachment, true)
    }

    // MARK: - Helpers

    /// `text` with every line break written as CRLF, as a message travels.
    static func crlf(_ text: String) -> Data {
        Data(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n").utf8)
    }
}
