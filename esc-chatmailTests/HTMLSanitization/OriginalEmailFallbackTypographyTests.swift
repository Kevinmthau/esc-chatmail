import XCTest
@testable import esc_chatmail

/// Pins the reader's fallback text for an email that sets none on its root: the iPhone's as it
/// was, the Mac's at 13 px, and each platform's own by default. In `Mac.xctestplan` too, where
/// `testCurrent_isThisPlatformsTypography` checks the Mac's.
final class OriginalEmailFallbackTypographyTests: XCTestCase {
    private let systemFontStack = "font-family: -apple-system, BlinkMacSystemFont, \"Helvetica Neue\", Helvetica, Arial, sans-serif;"

    private let gmailReply = """
    <div dir="ltr">Just reset it.</div><br><div class="gmail_quote">\
    <div dir="ltr" class="gmail_attr">On Wed, Dec 2, 2026 at 12:59 PM Kevin wrote:<br></div>\
    <blockquote class="gmail_quote" style="margin:0px 0px 0px 0.8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex">\
    <div dir="ltr">not sure what happened</div></blockquote></div>
    """

    func testIOS_isTheSystemFontAtWebKitsDefaultSize() {
        XCTAssertEqual(OriginalEmailFallbackTypography.iOS.fontSizePixels, nil)
        XCTAssertEqual(OriginalEmailFallbackTypography.iOS.bodyDeclarations, systemFontStack)
    }

    func testMac_isTheSystemFontAtTheMacsBodySize() {
        XCTAssertEqual(OriginalEmailFallbackTypography.mac.fontFamily, OriginalEmailFallbackTypography.iOS.fontFamily)
        XCTAssertEqual(OriginalEmailFallbackTypography.mac.fontSizePixels, 13)
    }

    // Revert-check: fails on the Mac if `current` answers `.iOS` there (the Mac reader then
    // draws an email with no root typography at WebKit's 16 px), and on iOS if it answers `.mac`.
    func testCurrent_isThisPlatformsTypography() {
        #if os(macOS)
        XCTAssertEqual(OriginalEmailFallbackTypography.current, .mac)
        XCTAssertEqual(HTMLDisplayWrapper().originalFallbackTypography, .mac)
        #else
        XCTAssertEqual(OriginalEmailFallbackTypography.current, .iOS)
        XCTAssertEqual(HTMLDisplayWrapper().originalFallbackTypography, .iOS)
        #endif
    }

    // Revert-check: fails if `originalFallbackTypographyCSSIfNeeded` goes back to the font family
    // alone (no `bodyDeclarations`): the Mac reader then has no font size of its own.
    func testMacWrapper_originalWithNoRootTypography_setsTheBodySize() {
        let wrapper = HTMLDisplayWrapper(originalFallbackTypography: .mac)

        let fragment = wrapper.wrapHTMLForDisplay(gmailReply, isDarkMode: false, displayPurpose: .original)
        XCTAssertTrue(fragment.contains(systemFontStack), fragment)
        XCTAssertEqual(fragment.components(separatedBy: "font-size: 13px;").count - 1, 1, fragment)

        let document = wrapper.wrapHTMLForDisplay(
            "<html><head></head><body>\(gmailReply)</body></html>",
            isDarkMode: false,
            displayPurpose: .original,
            headSerialization: .stringOnly
        )
        XCTAssertEqual(document.components(separatedBy: "font-size: 13px;").count - 1, 1, document)
    }

    func testMacWrapper_originalWithItsOwnRootTypography_addsNoSize() {
        let wrapper = HTMLDisplayWrapper(originalFallbackTypography: .mac)
        let html = """
        <html><head><style>body { font-family: Georgia, serif; font-size: 19px; }</style></head>\
        <body><p>Styled</p></body></html>
        """

        let result = wrapper.wrapHTMLForDisplay(html, isDarkMode: false, displayPurpose: .original)

        XCTAssertFalse(result.contains("font-size: 13px;"), result)
        XCTAssertFalse(result.contains(systemFontStack), result)
    }

    func testMacWrapper_preview_addsNoFallbackTypography() {
        let wrapper = HTMLDisplayWrapper(originalFallbackTypography: .mac)

        let result = wrapper.wrapHTMLForDisplay(gmailReply, isDarkMode: false, displayPurpose: .preview)

        XCTAssertFalse(result.contains("font-size: 13px;"), result)
        XCTAssertFalse(result.contains(systemFontStack), result)
    }

    // Revert-check: `fallbackTypographyWhenUnset` in `shouldApplyOriginalFallbackTypography`.
    // The Forward card asks for it; a chat preview does not.
    func testMacWrapper_previewAskedForUnsetFallback_setsTheBodySize() {
        let wrapper = HTMLDisplayWrapper(originalFallbackTypography: .mac)

        let result = wrapper.wrapHTMLForDisplay(
            gmailReply,
            isDarkMode: false,
            displayPurpose: .preview,
            fallbackTypographyWhenUnset: true
        )

        XCTAssertTrue(result.contains(systemFontStack), result)
        XCTAssertEqual(result.components(separatedBy: "font-size: 13px;").count - 1, 1, result)
    }

    func testMacWrapper_previewAskedForUnsetFallback_leavesAuthoredTypography() {
        let wrapper = HTMLDisplayWrapper(originalFallbackTypography: .mac)
        let html = """
        <html><head><style>body { font-family: Georgia, serif; font-size: 19px; }</style></head>\
        <body><p>Styled</p></body></html>
        """

        let result = wrapper.wrapHTMLForDisplay(
            html,
            isDarkMode: false,
            displayPurpose: .preview,
            fallbackTypographyWhenUnset: true
        )

        XCTAssertFalse(result.contains("font-size: 13px;"), result)
        XCTAssertFalse(result.contains(systemFontStack), result)
    }

    // Revert-check: fails if `.iOS` gains a size: the iPhone reader's text would change with
    // the Mac's.
    func testIOSWrapper_originalWithNoRootTypography_setsNoSize() {
        let wrapper = HTMLDisplayWrapper(originalFallbackTypography: .iOS)

        let result = wrapper.wrapHTMLForDisplay(gmailReply, isDarkMode: false, displayPurpose: .original)

        XCTAssertTrue(result.contains(systemFontStack), result)
        XCTAssertFalse(result.contains("font-size: 13px"), result)
    }
}
