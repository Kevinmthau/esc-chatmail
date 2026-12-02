import Foundation

/// The text an original email is read in when it sets none of its own on `html` or `body`
/// (`RootTypographyDetector`): the reader's fallback, which `HTMLDisplayWrapper` puts on `body` for
/// the `.original` purpose only. Most mail people write is like that: Gmail, Apple Mail and
/// Outlook send their text with no font on the root, and the receiving client chooses.
///
/// - `iOS` is the system font at WebKit's default size (16 px), unchanged since the fallback was
///   added, so the iPhone's reader keeps its size; pinned by `OriginalEmailFallbackTypographyTests`.
/// - `mac` is the system font at 13 px, the Mac's body text: the chat's Mac bubbles, the compose
///   sheet's `.body` and iMessage's text are 13 points. At WebKit's 16 px default the Mac reader
///   drew a Gmail reply larger than everything around it (seen in the app, 2026-12-02). A CSS
///   pixel is a point on the Mac. Only the root's size changes: an email's own sizes on its
///   elements, absolute keywords (`<font size>`, `small`) included, are kept, and its relative
///   sizes (`em`, `%`) scale from 13, as they do in Gmail on the web, whose body text is 13 px.
struct OriginalEmailFallbackTypography: Equatable, Sendable {
    /// The `font-family` stack, the system font first.
    let fontFamily: String
    /// The `font-size` in CSS pixels, or nil for WebKit's default.
    let fontSizePixels: Int?

    static let systemFontStack = "-apple-system, BlinkMacSystemFont, \"Helvetica Neue\", Helvetica, Arial, sans-serif"

    static let iOS = OriginalEmailFallbackTypography(fontFamily: systemFontStack, fontSizePixels: nil)
    static let mac = OriginalEmailFallbackTypography(fontFamily: systemFontStack, fontSizePixels: 13)

    /// This platform's: `mac` in the Mac app, `iOS` on the iPhone.
    static var current: OriginalEmailFallbackTypography {
        #if os(macOS)
        return .mac
        #else
        return .iOS
        #endif
    }

    /// The declarations `HTMLDisplayWrapper` adds to `body`.
    var bodyDeclarations: String {
        var declarations = "font-family: \(fontFamily);"
        if let fontSizePixels {
            declarations += "\nfont-size: \(fontSizePixels)px;"
        }
        return declarations
    }
}
