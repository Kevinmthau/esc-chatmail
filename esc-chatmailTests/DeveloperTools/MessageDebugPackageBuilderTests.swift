import XCTest
@testable import esc_chatmail

final class MessageDebugPackageBuilderTests: XCTestCase {
    private static let raw = RawMIMEParserTests.crlf("""
        From: Ann Example <ann@example.com>
        To: me@example.com
        Subject: Quarterly statement
        Content-Type: multipart/alternative; boundary=B

        --B
        Content-Type: text/plain; charset=utf-8

        Hello Ann
        --B
        Content-Type: text/html; charset=utf-8

        <html><body><p>Hello Ann</p><img src="cid:gone@x"></body></html>
        --B--
        """)

    // MARK: - Contents

    func testEntries_fullReport_hasEveryFileAndTheOriginalBytes() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let snapshot = Self.snapshot(
            raw: Self.raw,
            stored: "<html><body><p>Hello Ann</p><img src=\"cid:gone@x\"></body></html>",
            rendered: "<html><head><style>body{}</style></head><body><p>Hello Ann</p></body></html>",
            screenshot: png
        )

        let entries = MessageDebugPackageBuilder.entries(for: snapshot, redacted: false)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.data) })

        XCTAssertEqual(Set(byName.keys), [
            "README.txt", "original.eml", "original.html", "plaintext.txt", "stored.html", "rendered.html",
            "headers.json", "mime-structure.json", "diagnostics.json", "environment.json", "screenshot.png"
        ])
        XCTAssertEqual(byName["original.eml"], Self.raw)
        XCTAssertEqual(byName["screenshot.png"], png)
        XCTAssertEqual(byName["plaintext.txt"].map { String(decoding: $0, as: UTF8.self) }, "Hello Ann")
        XCTAssertEqual(
            byName["original.html"].map { String(decoding: $0, as: UTF8.self) },
            "<html><body><p>Hello Ann</p><img src=\"cid:gone@x\"></body></html>"
        )
    }

    /// Revert-check: the `!redacted` guards around `original.eml` and `screenshot.png` in
    /// `MessageDebugPackageBuilder.entries`.
    func testEntries_redactedReport_leavesOutTheOriginalAndScreenshot_andMasksContent() throws {
        let snapshot = Self.snapshot(
            raw: Self.raw,
            stored: "<p>Hello Ann</p>",
            rendered: "<p>Hello Ann</p>",
            screenshot: Data([1, 2, 3])
        )

        let entries = MessageDebugPackageBuilder.entries(for: snapshot, redacted: true)
        let names = Set(entries.map(\.name))
        let text = entries.map { String(decoding: $0.data, as: UTF8.self) }.joined(separator: "\n")

        XCTAssertFalse(names.contains("original.eml"))
        XCTAssertFalse(names.contains("screenshot.png"))
        for secret in ["Ann", "ann@example.com", "Quarterly statement"] {
            XCTAssertFalse(text.contains(secret), "\(secret) survived the redacted report")
        }
        XCTAssertTrue(text.contains("<p>Xxxxx Xxx</p>"))
    }

    /// The report names no token: the snapshot holds none, and nothing in the builder reads one.
    func testEntries_holdNoCredentialMarkers() {
        let text = MessageDebugPackageBuilder.entries(for: Self.snapshot(raw: Self.raw), redacted: false)
            .map { String(decoding: $0.data, as: UTF8.self) }
            .joined()
        for marker in ["Bearer ", "ya29.", "access_token", "refresh_token"] {
            XCTAssertFalse(text.contains(marker), marker)
        }
    }

    // MARK: - Diagnostics

    func testDiagnostics_storedDiffersFromOriginal_namesTheLine() throws {
        let snapshot = Self.snapshot(
            raw: Self.raw,
            stored: "<html><body><p>Hello Ann</p><img src=\"cid:gone@x\"></body></html><!-- x -->",
            rendered: nil
        )
        let diagnostics = try Self.diagnostics(of: snapshot)
        let comparisons = try XCTUnwrap(diagnostics["comparisons"] as? [String: Any])
        let originalVsStored = try XCTUnwrap(comparisons["originalVsStored"] as? [String: Any])

        XCTAssertEqual(originalVsStored["equalAfterLineEndingNormalization"] as? Bool, false)
        XCTAssertEqual(originalVsStored["firstDifferenceLine"] as? Int, 1)
        let findings = try XCTUnwrap(diagnostics["findings"] as? [String])
        XCTAssertTrue(findings.contains { $0.contains("stored body differs") })
        XCTAssertTrue(findings.contains { $0.contains("cid: reference") })
    }

    /// Masking maps every letter to x, so a comparison of the masked text would call `Ann` and
    /// `Bob` equal. Revert-check: comparing the raw stage HTML (`comparison(_:_:)` in
    /// `MessageDebugPackageBuilder.diagnosticsObject`) rather than the redacted copies.
    func testDiagnostics_redactedReport_comparesTheRealText_andRedactsOnlyTheExcerpts() throws {
        let snapshot = Self.snapshot(
            raw: Self.raw,
            stored: "<html><body><p>Hello Bob</p><img src=\"cid:gone@x\"></body></html>",
            rendered: nil
        )
        let diagnostics = try Self.diagnostics(of: snapshot, redacted: true)
        let comparisons = try XCTUnwrap(diagnostics["comparisons"] as? [String: Any])
        let originalVsStored = try XCTUnwrap(comparisons["originalVsStored"] as? [String: Any])

        XCTAssertEqual(originalVsStored["equalAfterLineEndingNormalization"] as? Bool, false)
        let findings = try XCTUnwrap(diagnostics["findings"] as? [String])
        XCTAssertTrue(findings.contains { $0.contains("stored body differs") })
        let excerpts = [originalVsStored["leftExcerpt"], originalVsStored["rightExcerpt"]].compactMap { $0 as? String }
        XCTAssertEqual(excerpts.count, 2)
        for excerpt in excerpts {
            XCTAssertFalse(excerpt.contains("Ann") || excerpt.contains("Bob"), excerpt)
        }
    }

    /// An address-shaped Content-ID is redacted everywhere the redacted report shows it, and
    /// `cid:` references still match it. Revert-check: `redactContentID` in
    /// `MessageDebugPackageBuilder.partObject`, `diagnosticsObject` and `MessageDebugRedactor.redactURL`.
    func testEntries_redactedReport_contentIDsAreRedactedEverywhere() throws {
        let data = try EMLFixtures.data(named: "debugfixture-nested-related-cid")
        let entries = MessageDebugPackageBuilder.entries(for: Self.snapshot(raw: data), redacted: true)
        let text = entries.map { String(decoding: $0.data, as: UTF8.self) }.joined(separator: "\n")

        XCTAssertFalse(text.lowercased().contains("logo@example.org"), text)
        XCTAssertFalse(text.lowercased().contains("missing@example.org"), text)
        let html = try XCTUnwrap(entries.first { $0.name == "original.html" }.map { String(decoding: $0.data, as: UTF8.self) })
        let structure = try XCTUnwrap(entries.first { $0.name == "mime-structure.json" }.map { String(decoding: $0.data, as: UTF8.self) })
        let placeholders = ["redacted-1@example.invalid", "redacted-2@example.invalid", "redacted-3@example.invalid"]
        XCTAssertTrue(placeholders.contains { html.contains("cid:\($0)") && structure.contains($0) }, html)
    }

    /// The stored body is read trimmed, so trailing whitespace on the original part is no
    /// difference. Revert-check: the trimming before `comparison` in
    /// `MessageDebugPackageBuilder.diagnosticsObject`.
    func testDiagnostics_originalEndsInANewline_storedTrimmed_isEqual() throws {
        let raw = RawMIMEParserTests.crlf("""
            Content-Type: text/html; charset=utf-8

            <p>Hi</p>

            """)
        let diagnostics = try Self.diagnostics(of: Self.snapshot(raw: raw, stored: "<p>Hi</p>", rendered: nil))
        let comparisons = try XCTUnwrap(diagnostics["comparisons"] as? [String: Any])
        let originalVsStored = try XCTUnwrap(comparisons["originalVsStored"] as? [String: Any])

        XCTAssertEqual(originalVsStored["equalAfterLineEndingNormalization"] as? Bool, true)
        let findings = try XCTUnwrap(diagnostics["findings"] as? [String])
        XCTAssertFalse(findings.contains { $0.contains("stored body differs") })
    }

    func testDiagnostics_rawUnavailable_saysSoAndStillBuilds() throws {
        let snapshot = Self.snapshot(raw: nil, stored: "<p>x</p>", rendered: "<p>x</p>", rawError: "Network down")
        let entries = MessageDebugPackageBuilder.entries(for: snapshot, redacted: false)
        let diagnostics = try Self.diagnostics(of: snapshot)

        XCTAssertFalse(entries.contains { $0.name == "original.eml" || $0.name == "original.html" })
        XCTAssertEqual((diagnostics["rawMessage"] as? [String: Any])?["error"] as? String, "Network down")
    }

    func testCharsetReading_validUTF8UnderAnotherLabel_saysTheLabelIsNotUsed() {
        XCTAssertEqual(
            MessageDebugPackageBuilder.charsetReading(Data("é".utf8), label: "iso-8859-1"),
            "UTF-8: bytes are valid UTF-8, so the declared iso-8859-1 is not used"
        )
        XCTAssertEqual(MessageDebugPackageBuilder.charsetReading(Data([0xE9]), label: "iso-8859-1"), "declared charset")
    }

    func testTextDivergence_lineEndingsOnly_areEqual() {
        XCTAssertTrue(TextDivergence("a\r\nb", "a\nb").equalAfterLineEndingNormalization)
        let divergence = TextDivergence("a\nb\nc", "a\nb\nX")
        XCTAssertEqual(divergence.firstDifferenceLine, 3)
        XCTAssertEqual(divergence.firstDifferenceOffset, 4)
    }

    func testArchiveFilename_namesNoMessageID() {
        let snapshot = Self.snapshot(raw: Self.raw)
        let name = MessageDebugPackageBuilder.archiveFilename(for: snapshot, redacted: true)

        XCTAssertFalse(name.contains(snapshot.gmailMessageID))
        XCTAssertTrue(name.hasSuffix(" redacted.zip"))
    }

    // MARK: - Helpers

    static func snapshot(
        raw: Data?,
        stored: String? = nil,
        rendered: String? = nil,
        screenshot: Data? = nil,
        rawError: String? = nil
    ) -> MessageDebugSnapshot {
        MessageDebugSnapshot(
            gmailMessageID: "18c0ffee",
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            raw: raw.map { RawEmailMessage(gmailMessageID: "18c0ffee", labelIDs: ["INBOX", "Label_7"], data: $0) },
            rawFetchError: rawError,
            storedHTML: stored,
            storedPlainText: nil,
            storedSourceKind: stored == nil ? nil : "html",
            storedSourceLocation: stored == nil ? nil : "messageFile",
            renderedHTML: rendered,
            renderedBaseURL: rendered == nil ? nil : "about:blank",
            renderedPresentation: rendered == nil ? nil : "html",
            renderedSourceKind: rendered == nil ? nil : "html",
            renderedSourceLocation: rendered == nil ? nil : "messageFile",
            store: nil,
            environment: ["appVersion": "1.0"],
            screenshotPNG: screenshot,
            gatheringErrors: []
        )
    }

    static func diagnostics(of snapshot: MessageDebugSnapshot, redacted: Bool = false) throws -> [String: Any] {
        let entry = try XCTUnwrap(
            MessageDebugPackageBuilder.entries(for: snapshot, redacted: redacted).first { $0.name == "diagnostics.json" }
        )
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: entry.data) as? [String: Any])
    }
}
