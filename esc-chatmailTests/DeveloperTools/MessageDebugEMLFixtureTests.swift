import XCTest
@testable import esc_chatmail

/// Replays the raw-message fixtures (`EMLFixtures`): every `.eml` exported from a device and
/// dropped into `TestSupport/Fixtures/EML/` is checked by the first two tests with no further
/// code, and the named tests pin what each shipped fixture shows.
final class MessageDebugEMLFixtureTests: XCTestCase {

    // MARK: - Every fixture

    /// A fixture parses, its parts' byte ranges lie inside it, and a debug package carries it
    /// back out byte for byte.
    ///
    /// Revert-check: writing `original.eml` from anything but `raw.data` in
    /// `MessageDebugPackageBuilder.entries` (say, a String round trip) fails the CRLF and 8-bit
    /// fixtures here.
    func testEveryFixture_parsesAndRoundTripsThroughTheDebugPackageByteForByte() throws {
        let urls = EMLFixtures.allURLs()
        XCTAssertGreaterThanOrEqual(urls.count, 6, "The shipped fixtures are in the test bundle")

        for url in urls {
            let data = try Data(contentsOf: url)
            let message = RawMIMEMessage(data: data)
            for part in message.allParts {
                XCTAssertLessThanOrEqual(part.bodyRange.upperBound, data.count, url.lastPathComponent)
                XCTAssertLessThanOrEqual(part.headerRange.upperBound, part.bodyRange.lowerBound, url.lastPathComponent)
            }

            let snapshot = MessageDebugPackageBuilderTests.snapshot(raw: data)
            let archive = try MessageDebugPackageBuilder.archive(for: snapshot, redacted: false)
            let entries = try XCTUnwrap(DebugZipArchive.read(archive), url.lastPathComponent)
            XCTAssertEqual(entries.first { $0.name == "original.eml" }?.data, data, url.lastPathComponent)
            for name in ["headers.json", "mime-structure.json", "diagnostics.json"] {
                let json = try XCTUnwrap(entries.first { $0.name == name }?.data, "\(url.lastPathComponent) \(name)")
                XCTAssertNoThrow(try JSONSerialization.jsonObject(with: json), "\(url.lastPathComponent) \(name)")
            }
        }
    }

    /// The redacted package of every fixture keeps no address from its headers.
    func testEveryFixture_redactedPackage_holdsNoHeaderAddress() throws {
        for url in EMLFixtures.allURLs() {
            let data = try Data(contentsOf: url)
            let addresses = RawMIMEMessage(data: data).root.headers
                .filter { ["from", "to"].contains($0.name.lowercased()) }
                .flatMap { $0.value.split(whereSeparator: { " <>,\"".contains($0) }) }
                .filter { $0.contains("@") }
            let archive = try MessageDebugPackageBuilder.archive(
                for: MessageDebugPackageBuilderTests.snapshot(raw: data),
                redacted: true
            )
            let text = (DebugZipArchive.read(archive) ?? []).map { String(decoding: $0.data, as: UTF8.self) }.joined()
            for address in addresses {
                XCTAssertFalse(text.contains(address), "\(url.lastPathComponent): \(address)")
            }
        }
    }

    // MARK: - Named fixtures

    func testAlternativeQP_decodesHTMLAndSubject() throws {
        let message = RawMIMEMessage(data: try EMLFixtures.data(named: "debugfixture-alternative-qp"))

        XCTAssertEqual(message.root.header(named: "Subject")?.decodedValue, "Café menu")
        let html = try XCTUnwrap(message.htmlBodyPart.map(message.decodedText(of:)))
        XCTAssertTrue(html.contains("This line is soft-wrapped."), html)
        XCTAssertTrue(html.contains("href=\"https://example.org/menu?id=12345\""), html)
        XCTAssertEqual(message.plainTextBodyPart?.path, "1")
    }

    func testNestedRelated_reportsTheMissingContentID() throws {
        let data = try EMLFixtures.data(named: "debugfixture-nested-related-cid")
        let diagnostics = try MessageDebugPackageBuilderTests.diagnostics(
            of: MessageDebugPackageBuilderTests.snapshot(raw: data)
        )

        let inline = try XCTUnwrap(diagnostics["inlineImages"] as? [String: Any])
        XCTAssertEqual(inline["referencedButMissing"] as? [String], ["missing@example.org"])
        XCTAssertEqual(inline["contentIDsInMessage"] as? [String], ["logo@example.org"])
        let message = RawMIMEMessage(data: data)
        XCTAssertEqual(message.allParts.first { $0.path == "2" }?.filename, "reçu.pdf")
    }

    func testLatin1_readsEachPartByItsOwnCharset() throws {
        let message = RawMIMEMessage(data: try EMLFixtures.data(named: "debugfixture-latin1"))

        XCTAssertEqual(message.htmlBodyPart.map(message.decodedText(of:)), "<p>Mañana a las 9 été</p>")
        XCTAssertEqual(message.plainTextBodyPart.map(message.decodedText(of:)), "Mañana € 5")
        XCTAssertEqual(message.root.header(named: "From")?.value, "José <jose@example.es>")
    }

    func testForwarded_outerHTMLIsTheBody_innerTextIsThePlainBody() throws {
        let message = RawMIMEMessage(data: try EMLFixtures.data(named: "debugfixture-forwarded"))

        XCTAssertEqual(message.htmlBodyPart?.path, "1")
        XCTAssertTrue(message.htmlBodyPart.map(message.decodedText(of:))?.contains("<blockquote type=\"cite\">") == true)
        // The outer message has no text/plain part; sync's walk goes into the forwarded
        // message (no disposition) and stores its text, so the report reads the same part.
        XCTAssertEqual(message.plainTextBodyPart?.path, "2.rfc822.1")
        XCTAssertEqual(
            message.allParts.map(\.path),
            ["", "1", "2", "2.rfc822", "2.rfc822.1", "2.rfc822.2"]
        )
    }

    func testMalformed_isReadWithWarnings() throws {
        let message = RawMIMEMessage(data: try EMLFixtures.data(named: "debugfixture-malformed-lf"))

        XCTAssertEqual(message.root.children.count, 2)
        XCTAssertTrue(message.htmlBodyPart.map(message.decodedText(of:))?.hasPrefix("<html><body><table>") == true)
        XCTAssertTrue(message.allWarnings.contains { $0.contains("closing boundary missing") })
        XCTAssertTrue(message.allWarnings.contains { $0.contains("without a colon") })
    }

    /// A sender's QP with lines past 76 characters: decoded here, and flagged as what the app's
    /// own QP rule would keep undecoded.
    func testNewsletter_longQPLines_areFlaggedAgainstTheAppsRule() throws {
        let data = try EMLFixtures.data(named: "debugfixture-newsletter")
        let message = RawMIMEMessage(data: data)
        let html = message.decodedText(of: message.root)

        XCTAssertTrue(html.contains("<table role=\"presentation\" width=\"600\""), html)
        let structure = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(MessageDebugPackageBuilder.json(
                MessageDebugPackageBuilder.mimeStructureObject(message, originalHTML: html, redactor: nil)
            ).utf8)) as? [String: Any]
        )
        let root = try XCTUnwrap(structure["root"] as? [String: Any])
        XCTAssertEqual(root["appQuotedPrintableRuleKeepsUndecoded"] as? Bool, true)
        let metrics = HTMLDebugMetrics(html)
        XCTAssertEqual(metrics.elementCounts["script"], 1)
        XCTAssertEqual(metrics.httpReferences, 1)
    }
}
