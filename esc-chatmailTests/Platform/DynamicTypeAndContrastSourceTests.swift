import XCTest
@testable import esc_chatmail

/// What only source shows of the typed text's Dynamic Type and the forwarded card's contrast
/// (architecture review 2026-11, gap-accessibility-architecture#3): the three fields a person
/// types into at a fixed size scale with the text size, keeping their size at the default; the
/// To row grows instead of clipping; the forwarded card picks its palette by the contrast
/// setting.
///
/// HONEST SCOPE: this reads source text. Nothing was drawn at a larger text size, and the
/// cards' sizes stay fixed points on purpose (`EmailPreviewCardMetrics`), which this leaves
/// alone.
final class DynamicTypeAndContrastSourceTests: XCTestCase {
    /// Revert-check: `.font(.system(size: 18))` back on the To label or the recipient field in
    /// `RecipientInputSection` fails the count; `.frame(height: 52)` back on the iMessage row
    /// fails the last assertion.
    func testToRow_labelAndFieldScaleAndTheRowHasAMinimumHeight() throws {
        let source = try repositorySource("esc-chatmail/Views/Compose/RecipientInputSection.swift")

        XCTAssertEqual(source.components(separatedBy: ".scaledSystemFont(size: 18)").count - 1, 2)
        XCTAssertFalse(source.contains(".font(.system(size: 18))"))
        XCTAssertTrue(source.contains(".frame(minHeight: 52)"))
        XCTAssertFalse(source.contains(".frame(height: 52)"))
    }

    /// Revert-check: `.system(size: 18)` back as the iMessage body's `textFont` in
    /// `ComposeInputBar` fails this.
    func testNewMessageBody_scalesFromEighteenPoints() throws {
        let source = try repositorySource("esc-chatmail/Views/Compose/ComposeInputBar.swift")

        XCTAssertTrue(source.contains("@ScaledMetric(relativeTo: .body) private var iMessageBodyTextSize: CGFloat = 18"))
        XCTAssertTrue(source.contains("textFont: style == .iMessage ? .system(size: iMessageBodyTextSize) : .body,"))
    }

    /// The search field's own font is `.body`.
    ///
    /// Revert-check: `.font(.system(size: 17))` in place of the field's `.font(.body)` in
    /// `ConversationListView` fails this.
    func testSearchField_usesTheBodyStyle() throws {
        let source = try repositorySource("esc-chatmail/Views/Main/ConversationListView.swift")

        XCTAssertTrue(source.contains(
            "            TextField(\"Search\", text: $viewModel.searchText, prompt: Text(\"Search\").foregroundColor(.secondary))\n"
                + "                .textFieldStyle(.plain)\n"
                + "                // 17 points at the default text size, as it was, and with Dynamic Type beyond\n"
                + "                // it (architecture review 2026-11, gap-accessibility-architecture#3).\n"
                + "                .font(.body)\n"
                + "                .focused($isSearchFieldFocused)\n"
        ))
    }

    /// New Email's Subject row grows with its `.body` field, and its label keeps its own width.
    /// Drawn at the largest size: with a fixed 44 the label read "Subje…", and without the
    /// `fixedSize` its colon wrapped onto a line of its own.
    ///
    /// Revert-check: `.frame(height: 44)` back on the Subject row in `ComposeView` fails the
    /// first assertion; deleting the label's `.fixedSize()` fails the last.
    func testSubjectRow_hasAMinimumHeight() throws {
        let source = try repositorySource("esc-chatmail/Views/Compose/ComposeView.swift")

        XCTAssertTrue(source.contains(
            "        .frame(minHeight: 44)\n"
                + "        .contentShape(Rectangle())\n"
                + "        .onTapGesture {\n"
                + "            focusedField = .subject\n"
        ))
        XCTAssertFalse(source.contains(".frame(height: 44)"))
        XCTAssertTrue(source.contains(
            "            Text(\"Subject:\")\n"
                + "                .foregroundColor(.secondary)\n"
                + "                // Its own width at every text size: squeezed by the field beside it, it wrapped\n"
                + "                // its colon onto a line of its own at the largest sizes.\n"
                + "                .fixedSize()\n"
        ))
    }

    /// Revert-check: the card's colors as literals again (`isFromMe ? Color.white.opacity(0.82)`)
    /// in `ForwardedMessageCard` fails this.
    func testForwardedCard_picksItsPaletteByTheContrastSetting() throws {
        let source = try repositorySource("esc-chatmail/Views/Chat/ForwardedMessageCard.swift")

        XCTAssertTrue(source.contains("@Environment(\\.colorSchemeContrast) private var colorSchemeContrast"))
        XCTAssertTrue(source.contains("ForwardedMessageCardPalette.palette(isFromMe: isFromMe, contrast: colorSchemeContrast)"))
        XCTAssertFalse(source.contains("Color.white.opacity(0.82)"))
        XCTAssertTrue(source.contains(".foregroundStyle(palette.subjectText)"))
        XCTAssertTrue(source.contains(".foregroundStyle(palette.previewText)"))
        XCTAssertFalse(source.contains(".opacity(isFromMe ?"))
    }
}
