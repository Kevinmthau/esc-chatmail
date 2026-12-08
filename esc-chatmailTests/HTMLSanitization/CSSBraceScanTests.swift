import XCTest
@testable import esc_chatmail

/// The `@media` walks read the sender's HTML a bounded number of times
/// (`CSSBraceScan`), measured by the characters their brace reads count, never by a clock.
final class CSSBraceScanTests: XCTestCase {
    /// Braces that never close, one block per `@media`: each block's scan read on to the end
    /// of the text, about 14 million characters here where the walk now reads each once.
    /// Revert-check: the `unclosedScan` answer at the top of `CSSBraceScan.closingBrace(matching:)`.
    func testRemovingConditionalCSSMediaBlocks_bracesThatNeverClose_readEachCharacterABoundedNumberOfTimes() {
        let html = String(repeating: "@media{", count: 2_000)
        var braces = CSSBraceScan(html)

        let result = CSSParser.removingConditionalCSSMediaBlocks(
            from: html,
            preservingUnconditionalScreenMedia: true,
            braces: &braces
        )

        XCTAssertEqual(result, html, "A block that never closes stays in place")
        XCTAssertLessThanOrEqual(braces.charactersRead, 3 * html.count)
    }

    /// Revert-check: the `unclosedScan` answer at the top of `CSSBraceScan.closingBrace(matching:)`.
    func testContainsResponsiveScreenWidthMediaQuery_bracesThatNeverClose_readEachCharacterABoundedNumberOfTimes() {
        let html = String(repeating: "@media screen and (max-width:600px){", count: 1_000)
        var braces = CSSBraceScan(html)

        XCTAssertFalse(CSSParser.containsResponsiveScreenWidthMediaQuery(in: html, braces: &braces))
        XCTAssertLessThanOrEqual(braces.charactersRead, 3 * html.count)
    }

    /// Removing many closed blocks appends what is kept: the answer is each block gone.
    /// HONEST SCOPE: the count sees brace reads only, not the tail each retired `removeSubrange`
    /// moved, so this pins the appended output and the brace reads, not that move.
    func testRemovingConditionalCSSMediaBlocks_manyClosedBlocks_areEachRemovedOnce() {
        let html = String(repeating: "a@media print{b{c}}", count: 2_000) + "z"
        var braces = CSSBraceScan(html)

        let result = CSSParser.removingConditionalCSSMediaBlocks(
            from: html,
            preservingUnconditionalScreenMedia: true,
            braces: &braces
        )

        XCTAssertEqual(result, String(repeating: "a", count: 2_000) + "z")
        XCTAssertLessThanOrEqual(braces.charactersRead, 2 * html.count)
    }

    /// A conditional block inside one that never closes still goes, as it went when each
    /// `@media` was scanned afresh: its brace is answered from the unclosed scan's pairs.
    /// Revert-check: answering every brace after an unclosed scan as never closing
    /// (`unclosedScan.partners` in `CSSBraceScan.closingBrace(matching:)`).
    func testRemovingConditionalCSSMediaBlocks_closedBlockInsideAnUnclosedOne_isRemoved() {
        let html = "<style>@media print { a{} @media (min-width:1400px){ .w{width:1400px} } x"

        XCTAssertEqual(
            CSSParser.removingConditionalCSSMediaBlocks(from: html),
            "<style>@media print { a{}  x"
        )
    }

    /// The one answer that differs from a fresh scan: a `{` the unclosed block's scan read
    /// inside quotes is answered as never closing, so its block is not counted.
    /// This pins the documented conservative answer in `CSSBraceScan`; a fresh scan from that
    /// `{` finds its `}`.
    /// Revert-check: the `unclosedScan` answer at the top of `CSSBraceScan.closingBrace(matching:)`
    /// (without it the block is scanned afresh and counted).
    func testContainsResponsiveScreenWidthMediaQuery_blockOpenedInsideAnUnclosedQuote_isNotCounted() {
        let html = "@media print{ ' @media screen and (max-width:600px){ }"

        XCTAssertFalse(CSSParser.containsResponsiveScreenWidthMediaQuery(in: html))
        XCTAssertTrue(CSSParser.containsResponsiveScreenWidthMediaQuery(in: "@media screen and (max-width:600px){ }"))
    }
}
