import XCTest
@testable import esc_chatmail

final class SourceSyntaxHighlighterTests: XCTestCase {
    func testLines_crlfAndLF_numberEveryLine_andDropCarriageReturns() {
        let lines = SourceSyntaxHighlighter.lines(for: "one\r\ntwo\nthree\n", language: .plain)

        XCTAssertEqual(lines.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(lines.map(\.text), ["one", "two", "three", ""])
    }

    /// The text is shown whole: joining the lines gives it back (CR aside).
    func testLines_joinedText_isTheSource() {
        let source = "<html>\n<body class=\"a\">&amp; text</body>\n<!-- c -->\n</html>"
        let lines = SourceSyntaxHighlighter.lines(for: source, language: .html)

        XCTAssertEqual(lines.map(\.text).joined(separator: "\n"), source)
    }

    func testLines_longLine_isSplitIntoContinuations() {
        let long = String(repeating: "a", count: SourceSyntaxHighlighter.maximumDisplayLineLength * 2 + 5)
        let lines = SourceSyntaxHighlighter.lines(for: long + "\nnext", language: .plain)

        XCTAssertEqual(lines.map(\.number), [1, nil, nil, 2])
        XCTAssertEqual(lines.dropLast().map(\.text).joined(), long)
        XCTAssertTrue(lines.allSatisfy { $0.text.count <= SourceSyntaxHighlighter.maximumDisplayLineLength })
    }

    func testHTML_tokens_areClassified() {
        let line = SourceSyntaxHighlighter.lines(for: "<a href=\"x\">T&amp;</a><!-- c -->", language: .html)[0]
        let kinds = line.segments.map(\.kind)

        XCTAssertEqual(line.segments.first, SourceSegment(text: "<a", kind: .tag))
        XCTAssertTrue(line.segments.contains(SourceSegment(text: "href", kind: .attributeName)))
        XCTAssertTrue(line.segments.contains(SourceSegment(text: "\"x\"", kind: .attributeValue)))
        XCTAssertTrue(line.segments.contains(SourceSegment(text: "&amp;", kind: .entity)))
        XCTAssertEqual(line.segments.last, SourceSegment(text: "<!-- c -->", kind: .comment))
        XCTAssertTrue(kinds.contains(.text))
    }

    func testMIME_headerNamesAndBoundaries_areClassified() {
        let lines = SourceSyntaxHighlighter.lines(for: "Subject: Hi\r\n\r\n--B\r\nbody: not a header? still read as one", language: .mime)

        XCTAssertEqual(lines[0].segments.first, SourceSegment(text: "Subject:", kind: .headerName))
        XCTAssertEqual(lines[2].segments, [SourceSegment(text: "--B", kind: .boundary)])
    }

    func testJSON_keysStringsNumbersAndKeywords_areClassified() {
        let line = SourceSyntaxHighlighter.lines(for: "{\"a\": \"b\", \"n\": -1.5, \"t\": true}", language: .json)[0]

        XCTAssertTrue(line.segments.contains(SourceSegment(text: "\"a\"", kind: .attributeName)))
        XCTAssertTrue(line.segments.contains(SourceSegment(text: "\"b\"", kind: .string)))
        XCTAssertTrue(line.segments.contains(SourceSegment(text: "-1.5", kind: .number)))
        XCTAssertTrue(line.segments.contains(SourceSegment(text: "true", kind: .keyword)))
    }
}
