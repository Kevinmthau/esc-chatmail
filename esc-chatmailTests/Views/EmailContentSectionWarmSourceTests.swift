import XCTest

/// Pins from source what `EmailContentSection` asks the full-email pool for, because no test can
/// mount a chat row and watch the warm it schedules 200 ms later: a visible row warms the prepared
/// HTML through `warmVisibleRow`, and no warm takes a width, so no off-screen WebView loads the
/// original's remote images and open pixels for mail the user has not opened
/// (architecture review 2026-11, `security-privacy#3`). Until `web-content-rendering#6`'s step 3 a
/// warm given a width rendered one, and this suite pinned that each of the row's warms passed nil.
final class EmailContentSectionWarmSourceTests: XCTestCase {
    private let path = "esc-chatmail/Views/Components/EmailContent/EmailContentSection.swift"
    private let openingPath = "esc-chatmail/Services/Chat/FullEmailOpening.swift"

    /// Revert-check: giving `FullEmailOpening.warm` a `width:` parameter again fails this.
    func testEmailContentSection_warmsVisibleRowsWithoutAWidth() throws {
        let source = try repositorySource(path)
        XCTAssertTrue(
            source.contains("await fullEmailOpener.warmVisibleRow("),
            "The visible-row warm goes through warmVisibleRow"
        )

        let opening = try repositorySource(openingPath)
        XCTAssertTrue(
            opening.contains("    func warm(request: OriginalEmailWarmRequest, message: Message?) async\n"),
            "The warm requirement takes no width"
        )
        let warmDeclarations = opening.components(separatedBy: "\n").filter { $0.contains("func warm(") }
        XCTAssertFalse(warmDeclarations.isEmpty, "Precondition: \(openingPath) declares warm")
        for declaration in warmDeclarations {
            XCTAssertFalse(declaration.contains("width"), "No warm takes a width: \(declaration)")
        }
    }
}
