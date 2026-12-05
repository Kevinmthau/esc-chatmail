import XCTest
@testable import esc_chatmail

/// Tests for the shared regex-free `cid:` scanner that replaced five hand-rolled
/// copies across the message, bubble, and web-view layers. These lock in the
/// behaviors each former call site depended on — in particular the differing
/// terminator sets and the value-start index used by the signature heuristic.
final class EmailDocumentCIDScannerTests: XCTestCase {

    func testScanReferencedContentIDs_largeNewsletterWithoutCID_runsNoFoundationSearch() {
        var searches = 0
        EmailDocument.scanReferencedContentIDs(in: PerformanceFixtureFactory.largeNewsletterHTML(), onFoundationSearch: { searches += 1 }) { _, _ in }
        XCTAssertEqual(searches, 0)
    }

    func testReferencedContentIDs_generatedTextWithExtendingMarks_matchesTheFoundationLoop() {
        let pieces = ["cid:", "CID:", "value", " ", "\u{0301}", "\u{200D}", "\u{200C}", "\u{FE0F}", "\u{0600}", "\u{0903}", "\u{0E33}", "\u{FB01}", "\u{FF43}", "İ", "ı", "K", "\r\n"]
        var seed: UInt64 = 42
        for _ in 0..<2000 {
            var html = ""
            for _ in 0..<12 {
                seed = seed &* 6364136223846793005 &+ 1
                html += pieces[Int((seed >> 32) % UInt64(pieces.count))]
            }
            var expected = Set<String>()
            var range = html.startIndex..<html.endIndex
            while let match = html.range(of: "cid:", options: .caseInsensitive, range: range) {
                var end = match.upperBound
                while end < html.endIndex, !EmailDocument.CIDScanTerminators.attribute.contains(html[end]) {
                    end = html.index(after: end)
                }
                if match.upperBound < end, let id = EmailDocument.normalizedContentID(String(html[match.upperBound..<end])) {
                    expected.insert(id)
                }
                range = end..<html.endIndex
            }
            XCTAssertEqual(EmailDocument.referencedContentIDs(in: html), expected)
        }
    }

    func testCaseInsensitiveCIDSearch_inputWithoutByteCandidate_findsNothing() {
        for value in ["İd:test", "cİd:test", "c\u{301}id:test", "hello"] {
            XCTAssertNil(value.range(of: "cid:", options: .caseInsensitive))
            XCTAssertTrue(EmailDocument.referencedContentIDs(in: value).isEmpty)
        }
    }

    // MARK: - referencedContentIDs (Set convenience)

    func testReferencedContentIDs_singleSrc_normalizedAndLowercased() {
        let html = #"<img src="cid:ABC123">"#
        XCTAssertEqual(EmailDocument.referencedContentIDs(in: html), ["abc123"])
    }

    func testReferencedContentIDs_multiple_dedupesAndIsCaseInsensitive() {
        let html = #"<img src="cid:one"><img src="CID:two"><img src="cid:one">"#
        XCTAssertEqual(EmailDocument.referencedContentIDs(in: html), ["one", "two"])
    }

    func testReferencedContentIDs_noReferences_returnsEmpty() {
        XCTAssertEqual(EmailDocument.referencedContentIDs(in: "<p>hello</p>"), [])
    }

    func testReferencedContentIDs_emptyValue_isSkipped() {
        // `cid:` immediately followed by a terminator yields no identifier.
        XCTAssertEqual(EmailDocument.referencedContentIDs(in: #"<img src="cid:">"#), [])
    }

    func testReferencedContentIDs_trailingReferenceAtEndOfString_isCaptured() {
        XCTAssertEqual(EmailDocument.referencedContentIDs(in: "cid:tail"), ["tail"])
    }

    // MARK: - Terminator sets

    func testTerminators_attributeVsCss_differOnClosingParen() {
        // Historical behavior: the attribute scanner (src="cid:…") does NOT treat
        // ")" as a terminator, so a CSS `url(cid:logo)` reference keeps the paren;
        // the CSS scanner stops at it. Both variants are preserved deliberately.
        let css = "background:url(cid:logo)"
        XCTAssertEqual(
            EmailDocument.referencedContentIDs(in: css, terminators: EmailDocument.CIDScanTerminators.attribute),
            ["logo)"]
        )
        XCTAssertEqual(
            EmailDocument.referencedContentIDs(in: css, terminators: EmailDocument.CIDScanTerminators.css),
            ["logo"]
        )
    }

    func testTerminators_cssAndWhitespace_stopsAtRawWhitespace() {
        // The web-view fingerprint scanner additionally stops at \n, \r, \t.
        let html = "src=cid:abc\tnext"
        XCTAssertEqual(
            EmailDocument.referencedContentIDs(in: html, terminators: EmailDocument.CIDScanTerminators.cssAndWhitespace),
            ["abc"]
        )
    }

    // MARK: - scanReferencedContentIDs (closure form)

    func testScan_reportsValueStartIndexForEachReference() {
        // The signature heuristic keys off where in the document a CID begins, so
        // the closure must report the index immediately after "cid:".
        let html = "xx cid:abc"
        var offsets: [Int] = []
        EmailDocument.scanReferencedContentIDs(in: html) { _, valueStart in
            offsets.append(html.distance(from: html.startIndex, to: valueStart))
        }
        XCTAssertEqual(offsets, [7])
    }

    func testScan_invokesHandlerOncePerNormalizedReference_inOrder() {
        let html = #"<img src="cid:first"><img src="cid:second">"#
        var seen: [String] = []
        EmailDocument.scanReferencedContentIDs(in: html) { contentID, _ in
            seen.append(contentID)
        }
        XCTAssertEqual(seen, ["first", "second"])
    }

    func testScan_skipsReferencesThatFailNormalization() {
        // Empty identifiers never reach the handler.
        var count = 0
        EmailDocument.scanReferencedContentIDs(in: #"a cid:" b cid:"#) { _, _ in count += 1 }
        XCTAssertEqual(count, 0)
    }
}

final class PlainTextWrapperMarkersTests: XCTestCase {
    func testContainsMarker_bodyWithoutMarkerBytes_makesNoLowercasedCopy() {
        var copies = 0
        XCTAssertFalse(PlainTextWrapperMarkers.containsMarker(String(repeating: "<p>ordinary</p>", count: 1000), onLowercase: { copies += 1 }))
        XCTAssertEqual(copies, 0)
    }

    func testContainsMarker_generatedText_matchesTheLowercasedCheck() {
        let fragments = ["ESC-PLAIN-MAIN", "esc-plaİn-main", "esc-plain-main\u{301}", "K", "esc-<b>plain-main", "ordinary", "esc-plain-details"]
        for first in fragments {
            for second in fragments {
                let html = first + second
                let lower = html.lowercased()
                let expected = ["esc-plain-main", "esc-plain-details", "esc-plain-text-styles"].contains { lower.contains($0) }
                XCTAssertEqual(PlainTextWrapperMarkers.containsMarker(html), expected, html)
            }
        }
    }
}
