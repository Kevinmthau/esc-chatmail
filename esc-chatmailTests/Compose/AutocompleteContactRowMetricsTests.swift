import SwiftUI
import XCTest
@testable import esc_chatmail

/// The To: field's suggestion rows take the system's text styles on both platforms, as
/// iMessage's do: the name the body size and the address the subheadline size, 17 and 15
/// points on the iPhone at the default text size and 13 and 11 on the Mac (Kevin, 2026-12-01:
/// the Mac's fixed 16 and 13 read too large beside its 13-point text). Runs in the default
/// and Mac plans, so each platform's values are asked of its own build.
///
/// HONEST SCOPE: compares the row's fonts as values; nothing is drawn.
final class AutocompleteContactRowMetricsTests: XCTestCase {
    /// Revert-check: the Mac's `#if os(macOS)` branch with `.system(size: 16)` and
    /// `.system(size: 13)` back in `AutocompleteContactRowMetrics` fails both assertions on the
    /// Mac plan.
    func testSuggestionRow_nameAndAddressTakeTheSystemTextStyles() {
        XCTAssertEqual(AutocompleteContactRowMetrics.nameFont, Font.body)
        XCTAssertEqual(AutocompleteContactRowMetrics.emailFont, Font.subheadline)
    }

    /// Source coverage: the row draws the chosen address and its button passes that row.
    func testSuggestionRow_drawsAndSelectsItsOwnAddress() throws {
        let row = try repositorySource("esc-chatmail/Views/Compose/AutocompleteContactRow.swift")
        let section = try repositorySource("esc-chatmail/Views/Compose/RecipientInputSection.swift")
        XCTAssertTrue(row.contains("Text(contact.email)"))
        XCTAssertTrue(section.contains("viewModel.selectContact(contact)"))
        XCTAssertTrue(section.contains("ForEach(viewModel.autocompleteContacts)"))
    }
}
