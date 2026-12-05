import XCTest
@testable import esc_chatmail

final class ClassifierNeedleSearchTests: XCTestCase {
    func testEligibleMissSkipsConfirmation() {
        var calls = 0
        let found = ClassifierNeedleSearch.contains("newsletter", in: "plain personal text") { _, _ in
            calls += 1
            return true
        }
        XCTAssertFalse(found)
        XCTAssertEqual(calls, 0)
    }

    func testByteHitStillUsesFoundationConfirmation() {
        var calls = 0
        let found = ClassifierNeedleSearch.contains("<img", in: "<img\u{301}") { _, _ in
            calls += 1
            return false
        }
        XCTAssertFalse(found)
        XCTAssertEqual(calls, 1)
    }

    func testRichLinkMarkerPrecheckKeepsFoldingExceptions() {
        XCTAssertTrue(ClassifierNeedleSearch.asciiFoldedBytesLackMarker("apple-rich-lin", in: "ordinary mail"))
        XCTAssertFalse(ClassifierNeedleSearch.asciiFoldedBytesLackMarker("apple-rich-lin", in: "APPLE-RICH-LINK"))
        XCTAssertFalse(ClassifierNeedleSearch.asciiFoldedBytesLackMarker("apple-rich-link", in: "apple-rich-linK"))
    }

    func testASCIIElementCountUsesFastPath() {
        XCTAssertEqual(ClassifierNeedleSearch.asciiBoundedCaseInsensitiveCount(of: "<img", in: "<IMG> <img>"), 2)
    }

    func testReducedScalarSweepMatchesFoundation() {
        let scalars: [UInt32] = [0x301, 0x600, 0x200D, 0x17F, 0x212A, 0x130, 0x131, 0xDF, 0xFB01, 0xFF41]
        for value in scalars {
            guard let scalar = Unicode.Scalar(value) else { continue }
            for needle in ClassifierNeedleSearch.verifiedContainsNeedles {
                let characters = Array(needle)
                for index in 0...characters.count {
                    var copy = characters
                    copy.insert(Character(String(scalar)), at: index)
                    let input = String(copy).lowercased()
                    XCTAssertEqual(ClassifierNeedleSearch.contains(needle, in: input), input.contains(needle))
                }
            }
        }
    }

    func testUnverifiedASCIINeedleUsesFoundation() {
        var calls = 0
        let actual = ClassifierNeedleSearch.contains("K", in: "K") { haystack, needle in
            calls += 1
            return haystack.contains(needle)
        }
        XCTAssertTrue("K".contains("K"))
        XCTAssertTrue(actual)
        XCTAssertEqual(calls, 1)
        XCTAssertNil(ClassifierNeedleSearch.asciiBoundedCaseInsensitiveCount(of: "<p", in: "<P"))
        XCTAssertNil(ClassifierNeedleSearch.asciiBoundedCaseInsensitiveCount(of: "<img", in: "<img\u{301}"))
    }

    func testAmbiguousNeedlesUseFoundation() {
        for needle in [";", "`", "é", ""] {
            var calls = 0
            _ = ClassifierNeedleSearch.contains(needle, in: "plain") { _, _ in calls += 1; return false }
            XCTAssertEqual(calls, 1, needle)
        }
        for needle in ["<style", "<link", "<iframe", ";", "`"] {
            XCTAssertNil(ClassifierNeedleSearch.asciiBoundedCaseInsensitiveCount(of: needle, in: "text"))
        }
    }

    func testCountsMatchFoundationWithUnicodeBoundaries() {
        let needles = ["<img", "<table", "cid:", "<a ", "<a>"]
        let surrounds = ["", "a", "é", "\u{301}", "\u{600}", "\u{200D}", "\r\n", "😀"]
        for needle in needles {
            for before in surrounds {
                for after in surrounds {
                    let input = before + needle.uppercased() + after + " " + needle
                    if let count = ClassifierNeedleSearch.asciiBoundedCaseInsensitiveCount(of: needle, in: input) {
                        var expected = 0
                        var range = input.startIndex..<input.endIndex
                        while let match = input.range(of: needle, options: .caseInsensitive, range: range) {
                            expected += 1
                            range = match.upperBound..<input.endIndex
                        }
                        XCTAssertEqual(count, expected, input)
                    }
                }
            }
        }
    }

    // Compare complete results with the previous implementation using the Foundation
    // behavior of the OS under test, including both parsed and standalone callers.
    func testGeneratedClassifiersMatchLegacyOnExecutingOS() throws {
        let fragments = [
            "bonjour café", "مرحبا بالعالم", "你好世界", "e\u{301}", "e\u{301} unsubscribe",
            "\u{301}unsubscribe", "unsubscribe\u{301}", "\u{600}<img", "<table\u{301}",
            "ſecurity alert", "apple-rich-linK", "teﬆflight", "straße", "İ ı", "ＡＢＣ", "😀\u{200D}😀"
        ]
        let wrappers = [
            "<div>%@</div>",
            "<html><body><table><tr><td>%@</td></tr></table><a href='https://example.com'>read</a></body></html>",
            "<div class=\"apple-rich-link\"><table><tr><td><img src=\"cid:hero\"></td></tr></table>%@</div><p>tail</p>",
            "<div class=\"APPLE-RICH-LINK\"><a href='https://example.com'>%@</a></div><video></video>"
        ]
        let old = LegacyEmailPreviewClassifier()
        let current = EmailPreviewClassifier()
        for (index, fragment) in fragments.enumerated() {
            for wrapper in wrappers {
                let text = String(repeating: fragment + " ", count: 25)
                let html = wrapper.replacingOccurrences(of: "%@", with: text)
                let parsed = try XCTUnwrap(try ParsedEmail.parse(messageId: "synthetic-\(index)", sourceSignature: "synthetic", canonicalHTML: html))
                let staleParsed = try XCTUnwrap(try ParsedEmail.parse(messageId: "stale-\(index)", sourceSignature: "stale", canonicalHTML: "<div>different document</div>"))
                for sender in ["person@example.com", "testflight@apple.com"] {
                    for body: String? in [text, nil] {
                        for includeAvailability in [false, true] {
                            let subject = fragment + " TestFlight is now available to test"
                            for extracted: String? in [text, nil] {
                                let actual = current.classify(canonicalHTML: html, bodyText: body, extractedText: extracted, senderEmail: sender, subject: subject, includeTestFlightAvailabilitySignal: includeAvailability)
                                let expected = old.classify(canonicalHTML: html, bodyText: body, extractedText: extracted, senderEmail: sender, subject: subject, includeTestFlightAvailabilitySignal: includeAvailability)
                                XCTAssertEqual(actual, expected, "standalone: \(fragment.debugDescription)")
                                for parsedInput in [parsed, staleParsed] {
                                    let parsedActual = current.classify(parsedEmail: parsedInput, canonicalHTML: html, bodyText: body, extractedText: extracted, senderEmail: sender, subject: subject, includeTestFlightAvailabilitySignal: includeAvailability)
                                    let parsedExpected = old.classify(parsedEmail: parsedInput, canonicalHTML: html, bodyText: body, extractedText: extracted, senderEmail: sender, subject: subject, includeTestFlightAvailabilitySignal: includeAvailability)
                                    XCTAssertEqual(parsedActual, parsedExpected, "parsed: \(fragment.debugDescription)")
                                }
                            }
                        }
                    }
                }
                XCTAssertEqual(RichContentClassifier.stripAppleRichLinkPreviews(from: html), LegacyRichContentClassifier.stripAppleRichLinkPreviews(from: html), "strip: \(fragment.debugDescription)")
                XCTAssertEqual(RichContentClassifier.hasGenuineRichContent(html), LegacyRichContentClassifier.hasGenuineRichContent(html), "rich: \(fragment.debugDescription)")
                XCTAssertEqual(RichContentClassifier.hasGenuineRichContentAfterCleanup(html), LegacyRichContentClassifier.hasGenuineRichContentAfterCleanup(html), "cleanup: \(fragment.debugDescription)")
            }
        }
    }

    // Recorded from the previous classifiers with synthetic fixtures. The controls above
    // compare Unicode matching with Foundation on the OS executing this test.
    func testClassifiersMatchRecordedLegacyOutputs() {
        let samples: [(String, String)] = [
            ("bonjour café", "personToPerson|0|0||false"),
            ("مرحبا", "personToPerson|0|0||false"),
            ("e\u{301} unsubscribe", "personToPerson|45|0|unsubscribeFooter|true"),
            ("\u{600}<img", "personToPerson|0|0||false"),
            ("ſecurity alert", "personToPerson|0|0||false"),
            ("apple-rich-linK", "personToPerson|0|0||false"),
            ("😀", "personToPerson|0|0||false")
        ]
        for (text, expected) in samples {
            let html = "<div>" + String(repeating: text + " ", count: 25) + "</div>"
            assertClassification(html: html, body: text, sender: "person@example.com", subject: text, expected: expected)
        }
        let cases: [(String, String, String, String, String)] = [
            ("<table><tr><td>Invoice payment receipt. Security alert.</td></tr></table><a href='a'>review</a>", "Invoice payment receipt. Security alert.", "no-reply@example.com", "Receipt", "transactional|0|50|transactionalKeywords,senderNoReply|false"),
            ("<div>Manage preferences and view in browser. Unsubscribe.</div>", "Manage preferences and view in browser. Unsubscribe.", "news@example.com", "Weekly digest", "newsletter|111|0|unsubscribeFooter,managePreferences,viewInBrowser,senderNewsletter,subjectDigest|false"),
            ("<div class=\"apple-rich-link\"><img src='cid:x'><table></table></div><p>Hello there</p>", "Hello there", "friend@example.com", "Hello", "personToPerson|0|0||false"),
            ("<div>TestFlight is now available to test</div>", "TestFlight is now available to test", "testflight@apple.com", "TestFlight", "personToPerson|0|20|transactionalKeywords|false"),
            ("<div>TestFlight is now available to test</div>", "TestFlight is now available to test", "friend@example.com", "TestFlight", "personToPerson|0|0||false"),
            ("<video src='https://example.com/x'></video>", "影片", "friend@example.com", "影片", "personToPerson|0|0||true")
        ]
        for (html, body, sender, subject, expected) in cases {
            assertClassification(html: html, body: body, sender: sender, subject: subject, expected: expected)
        }
    }

    private func assertClassification(html: String, body: String, sender: String, subject: String, expected: String, file: StaticString = #filePath, line: UInt = #line) {
        let result = EmailPreviewClassifier().classify(canonicalHTML: html, bodyText: body, senderEmail: sender, subject: subject)
        let signals = result.signals.map(\.rawValue).joined(separator: ",")
        let rich = RichContentClassifier.hasGenuineRichContent(html)
        XCTAssertEqual("\(result.kind.rawValue)|\(result.newsletterScore)|\(result.transactionalScore)|\(signals)|\(rich)", expected, file: file, line: line)
    }
}
