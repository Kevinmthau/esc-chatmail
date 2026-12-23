import XCTest
@testable import esc_chatmail

/// Two properties of sender evidence, over every HTML and plain-text body of the golden corpus.
///
/// They hold for any sender, so no corpus case has to say who sent it: the senders tried are one
/// that appears nowhere, and every name and address a body itself holds.
final class SignatureSenderCorpusTests: XCTestCase {

    private struct Corpus: Decodable {
        struct HTMLCase: Decodable { let id: String; let inputHTML: String }
        struct PlainCase: Decodable { let id: String; let input: String }
        let htmlToBubbleTextCases: [HTMLCase]
        let richHTMLDetectionCases: [HTMLCase]
        let plainTextQuoteCleanupCases: [PlainCase]
    }

    private func corpus() throws -> Corpus {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "golden_message_corpus", withExtension: "json"))
        return try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
    }

    private static let onlyASignature = ["Jane Smith, CPA", "Partner", "555-123-4567", "jane@example.com"]
        .map { "<div>\($0)</div>" }.joined()

    private func htmlInputs() throws -> [(id: String, html: String)] {
        let corpus = try corpus()
        return (corpus.htmlToBubbleTextCases + corpus.richHTMLDetectionCases).map { ($0.id, $0.inputHTML) }
            + [("fixture_exclaimer", ExclaimerSignatureFixture.html), ("fixture_front", FrontSignatureFixture.html)]
            // Mail that is only a signature, as one sent with an attachment is. A logo is content
            // to the cleanup and no text to the bubble.
            + [("only_a_signature", Self.onlyASignature),
               ("only_a_signature_with_logo", Self.onlyASignature + #"<img src="cid:logo" width="120" height="40">"#)]
    }

    /// Revert-check: any branch of the DOM scan or the plain contact pass that acts on a sender
    /// without asking whether a row matches it (`isOwnNameRow` answering true, say) fails this.
    func testSenderThatAppearsNowhere_changesNoCorpusBody() throws {
        let stranger = SignatureSender(displayName: "Zebulon Quackenbush", address: "zebulon@nowhere.invalid")
        for (id, html) in try htmlInputs() {
            XCTAssertEqual(
                EmailDOMQuoteRemover.removeQuotes(from: html, sender: stranger),
                EmailDOMQuoteRemover.removeQuotes(from: html, sender: .unknown), id
            )
            XCTAssertEqual(
                MessageProcessor.deriveHTMLChatPreview(from: html, sender: stranger),
                MessageProcessor.deriveHTMLChatPreview(from: html, sender: .unknown), id
            )
            XCTAssertEqual(
                MessageProcessor.deriveHTMLCleanedSnippet(from: html, sender: stranger),
                MessageProcessor.deriveHTMLCleanedSnippet(from: html, sender: .unknown), id
            )
        }
        for scenario in try corpus().plainTextQuoteCleanupCases {
            XCTAssertEqual(
                PlainTextQuoteRemover.removeQuotes(from: scenario.input, sender: stranger),
                PlainTextQuoteRemover.removeQuotes(from: scenario.input, sender: .unknown), scenario.id
            )
        }
    }

    /// Whoever the sender is, the lines left with a sender are among the lines left without one:
    /// the evidence adds removals and keeps nothing. Tried with every name and address the body
    /// holds, which is where a scan goes further and can be refused.
    ///
    /// The bubble's text is held to it too, by its length: a cleanup the sender emptied was given
    /// up for one that keeps the whole signature.
    ///
    /// Revert-check: `HTMLCleanupFallback` asking a mode only with the sender fails this, and so
    /// does `processHTML` not deriving an emptied body again without one. HONEST SCOPE: no corpus body needs `truncateTrailingContactSignature`'s last scan, so
    /// `SignatureSenderEvidenceTests` alone catches its revert.
    func testAnySenderABodyNames_removesAtLeastWhatNoSenderDoes() throws {
        var sendersTried = 0
        var bodiesChanged = Set<String>()
        for (id, html) in try htmlInputs() {
            let without = lines(TextProcessing.extractPlainText(from: try XCTUnwrap(
                EmailDOMQuoteRemover.removeQuotes(from: html, sender: .unknown)
            )))
            let bubbleWithout = MessageProcessor.deriveHTMLChatPreview(from: html, sender: .unknown)?.count ?? 0
            for sender in sendersNamed(in: TextProcessing.extractPlainText(from: html)) {
                sendersTried += 1
                let with = lines(TextProcessing.extractPlainText(from: try XCTUnwrap(
                    EmailDOMQuoteRemover.removeQuotes(from: html, sender: sender)
                )))
                assertIsAmong(with, without, "\(id) with \(sender.nameTokens) \(sender.address ?? "-")")
                XCTAssertLessThanOrEqual(
                    MessageProcessor.deriveHTMLChatPreview(from: html, sender: sender)?.count ?? 0,
                    bubbleWithout, "\(id) with \(sender.nameTokens)"
                )
                if with != without { bodiesChanged.insert(id) }
            }
        }
        for scenario in try corpus().plainTextQuoteCleanupCases {
            let without = lines(PlainTextSignatureRemover.removeTrailingContactSignature(from: scenario.input, sender: .unknown))
            for sender in sendersNamed(in: scenario.input) {
                sendersTried += 1
                let with = lines(PlainTextSignatureRemover.removeTrailingContactSignature(from: scenario.input, sender: sender))
                assertIsAmong(with, without, "plain \(scenario.id) with \(sender.nameTokens)")
            }
        }
        XCTAssertGreaterThan(sendersTried, 200, "Fixture: the corpus bodies hold names and addresses")
        XCTAssertFalse(bodiesChanged.isEmpty, "Fixture: some body goes further with the sender it names")
    }

    // MARK: - Helpers

    private func lines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// `kept` is `all` with lines left out, in order.
    private func assertIsAmong(_ kept: [String], _ all: [String], _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        var rest = all[...]
        for keptLine in kept {
            guard let index = rest.firstIndex(of: keptLine) else {
                XCTFail("\(message): \(keptLine.prefix(80)) is left with the sender and not without", file: file, line: line)
                return
            }
            rest = rest[(index + 1)...]
        }
    }

    /// A sender for each row of `text` that opens with two to four capitalized words, with each
    /// address the text holds beside the first of them.
    private func sendersNamed(in text: String) -> [SignatureSender] {
        let found = EmailPatterns.address?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        let addresses = Set(found.compactMap { Range($0.range, in: text).map { String(text[$0]) } }).sorted().prefix(4)
        var names: [String] = []
        for line in lines(text) {
            let part = line.split(whereSeparator: { ",|•·–—(/".contains($0) }).first.map(String.init) ?? ""
            let words = part.split(separator: " ")
            guard (2...4).contains(words.count), words.allSatisfy({ $0.first?.isUppercase == true }),
                  !names.contains(part) else { continue }
            names.append(part)
        }
        return names.prefix(12).map { SignatureSender(displayName: $0, address: addresses.first) }
            + addresses.map { SignatureSender(displayName: names.first, address: $0) }
    }
}
