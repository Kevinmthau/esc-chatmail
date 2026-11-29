import XCTest
@testable import esc_chatmail

/// `ChatBubbleTextProcessor.containsHTMLTags` reads a plain-text body on the persist path
/// (`RichContentVerdictResolver`), and its regex was quadratic on one a sender can write
/// (architecture review 2026-11, content-pipeline-cpu#1). The scan that replaced it must give
/// the regex's answer, which is kept here and compared with it, so it changes no stored verdict
/// (the epoch bump beside it is `RichContentClassifier.stripAppleRichLinkPreviews`'s).
final class ChatBubbleTextProcessorHTMLTagScanTests: XCTestCase {
    /// The regex `containsHTMLTags` used until 2026-11-28.
    private static let legacyRegex = try! NSRegularExpression(
        pattern: "<[a-zA-Z][a-zA-Z0-9]*(?:\\s[^>]*)?>|</[a-zA-Z][a-zA-Z0-9]*>|<[a-zA-Z][a-zA-Z0-9]*(?:\\s[^>\\n]*)?$",
        options: []
    )

    private static func legacyContainsHTMLTags(_ text: String) -> Bool {
        legacyRegex.firstMatch(
            in: text,
            options: [],
            range: NSRange(location: 0, length: text.utf16.count)
        ) != nil
    }

    // MARK: - Same answers

    /// Revert-check: each of `isRegexWhiteSpace`'s U+0085, U+00A0, U+2028 and U+2029, and
    /// U+3000, and the end anchor before a final line terminator, in
    /// `ChatBubbleTextProcessor.containsHTMLTags`, alone. A final `\r\n` has no anchor of its own,
    /// which no input can tell apart (`\r` is white space and stops nothing).
    func testContainsHTMLTags_answersAsTheRegexDid_overGeneratedText() {
        var generator = TagSoupGenerator(seed: 0x7A65)
        var matched = 0
        for round in 0..<120_000 {
            let text = generator.next(maxPieces: round % 3 == 0 ? 40 : 10, allowsGreaterThan: round % 2 == 0)
            let expected = Self.legacyContainsHTMLTags(text)
            if expected { matched += 1 }
            XCTAssertEqual(ChatBubbleTextProcessor.containsHTMLTags(text), expected, text.debugDescription)
        }
        // Both answers are exercised, not one.
        XCTAssertGreaterThan(matched, 2_000)
        XCTAssertLessThan(matched, 118_000)
    }

    /// The shapes the end anchor and the white space set decide, one by one.
    func testContainsHTMLTags_answersAsTheRegexDid_atEachRuleItWritesOut() {
        let cases = [
            "<a", "<a\n", "<a\r\n", "<a\r", "<a\u{0B}", "<a\u{0C}", "<a\u{85}", "<a\u{2028}", "<a\u{2029}",
            "<a\n\n", "<a\n\r", "<a x", "<a x\n", "<a x\r\n", "<a x\ny", "<a\u{A0}x", "<a\u{3000}x",
            "<a\u{200B}x", "<a\u{1680}x>", "<a\u{202F}>", "<a\u{205F}x>", "<a\u{200A}x>", "<a\u{200B}x>",
            "<1a>", "</a>", "</a >", "</1>", "<a1b2>", "<a-b>", "<é>", "5 < 10 > 3", "a<b", "a<b>c",
            "<a\n>", "<a x>y", "< a>", "<", ">", "", "<\u{1F600}>", "<a\u{1F600}>", "<a \u{1F600}",
        ]
        for text in cases {
            XCTAssertEqual(
                ChatBubbleTextProcessor.containsHTMLTags(text),
                Self.legacyContainsHTMLTags(text),
                text.debugDescription
            )
        }
    }

    // MARK: - Cost

    /// A plain-text body of `<a` lines: the regex read to the end of the text from every one
    /// (6.4 s at 60 KB). The same input is timed at n and 4n and the larger may take at most
    /// 8 times as long: about 4 for a linear scan, about 16 for the regex. A ratio and not a
    /// time, so it holds on a slower or busier machine. Each timing repeats the call until
    /// 20 ms have passed and divides, so the scan, well under a millisecond at n, is timed
    /// above the clock's noise and the regex is still called once.
    ///
    /// Revert-check: answering through `legacyRegex` in
    /// `ChatBubbleTextProcessor.containsHTMLTags`.
    func testContainsHTMLTags_aBodyOfUnclosedTagStarts_isLinear() {
        let small = String(repeating: "<a\n", count: 5_000) + "x"
        let large = String(repeating: "<a\n", count: 20_000) + "x"
        // The last line's `<a`, its line feed and the `x` end the text, so both answer true,
        // the regex only after reading to the end from every line before it.
        XCTAssertTrue(ChatBubbleTextProcessor.containsHTMLTags(small))
        XCTAssertEqual(ChatBubbleTextProcessor.containsHTMLTags(small), Self.legacyContainsHTMLTags(small))
        let smallSeconds = Self.fastestSecondsPerCall { _ = ChatBubbleTextProcessor.containsHTMLTags(small) }
        let largeSeconds = Self.fastestSecondsPerCall { _ = ChatBubbleTextProcessor.containsHTMLTags(large) }
        print("containsHTMLTags n: \(smallSeconds) s, 4n: \(largeSeconds) s")
        XCTAssertLessThan(largeSeconds / smallSeconds, 8)
    }

    // MARK: - Helpers

    /// The fastest of three timings of `body`, each the time per call of as many calls as
    /// fill 20 ms, on the monotonic clock.
    private static func fastestSecondsPerCall(_ body: () -> Void) -> TimeInterval {
        var fastest = TimeInterval.infinity
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            var calls = 0
            var elapsed: TimeInterval = 0
            repeat {
                body()
                calls += 1
                elapsed = ProcessInfo.processInfo.systemUptime - start
            } while elapsed < 0.02
            fastest = min(fastest, elapsed / Double(calls))
        }
        return fastest
    }
}

/// Text from the pieces the regex's three alternatives look at.
private struct TagSoupGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    private static let pieces: [String] = [
        "<", "<", "<", ">", "/", "a", "B", "z", "1", "9", " ", "\t", "\n", "\r", "\r\n", "\u{0B}", "\u{0C}",
        "\u{85}", "\u{A0}", "\u{2028}", "\u{2029}", "\u{3000}", "\u{200B}", "\u{1680}", "\u{202F}", "-", "!",
        "é", "\u{1F600}", "x", "_", "<a", "</a", "<br", "<p>", "</p>", "<a href=", "5 < 10",
    ]

    mutating func next(maxPieces: Int, allowsGreaterThan: Bool) -> String {
        let length = Int(random() % UInt64(maxPieces + 1))
        var text = ""
        while text.unicodeScalars.count < length {
            let piece = Self.pieces[Int(random() % UInt64(Self.pieces.count))]
            if !allowsGreaterThan, piece.contains(">") { continue }
            text += piece
        }
        return text
    }

    /// SplitMix64.
    private mutating func random() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
