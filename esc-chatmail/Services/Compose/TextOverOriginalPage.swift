import Foundation

/// The colors of what the app writes into the body of an email being forwarded or answered: a
/// forward's note and header, a reply's text and its "wrote:" line.
///
/// That body keeps its own style sheet, and may paint its page. Over such a page
/// (`HTMLPreviewPage.setsPageBackground`) the text gets a box with both colors, because the
/// original's text color need not suit the box and its page need not suit our text. The colors
/// are written on every element and marked important: a rule such as `p { color: #fff }`, or a
/// dark block's `p { color: #fff !important }`, beats a color the element only inherits, and left
/// a note of two paragraphs white on its white box (review of PR 754).
///
/// A client may add elements of its own, which nothing written here can color: the iOS reader makes a
/// link of each address and phone number once the page has loaded, as Apple Mail does. A rule of the
/// original's for links then left the sender's address near white on the white box. So the text has
/// a fill color as well: it paints in place of `color`, and such a link inherits it. The app's own
/// links bring their fill too, or they would take the text's.
///
/// An email that paints no page is forwarded and answered exactly as it was before this type.
enum TextOverOriginalPage {
    static func needsItsOwnColors(over originalHTML: String) -> Bool {
        HTMLPreviewPage.setsPageBackground(originalHTML)
    }

    /// The box's declarations. The plain ones are for a client that drops important ones.
    static func box(color: String) -> String {
        "color: \(color); background-color: #fff; \(text(color)) background-color: #fff !important;"
    }

    private static func text(_ color: String) -> String {
        "color: \(color) !important; -webkit-text-fill-color: \(color) !important;"
    }

    /// `html`, which the app built, with each of its elements colored. Text in it is escaped, so
    /// every tag is the app's own.
    static func colored(_ html: String, color: String) -> String {
        let own = "\(text(color)) background: none !important;"
        return html
            .replacingOccurrences(of: #"<(div|p|strong) style=""#, with: "<$1 style=\"\(own) ", options: .regularExpression)
            .replacingOccurrences(of: #"<(div|p|strong)>"#, with: "<$1 style=\"\(own)\">", options: .regularExpression)
            // A link has a color of its own.
            .replacingOccurrences(
                of: ##"(<a href="[^"<>]*" style=")color: (#[0-9A-Fa-f]{6});"##,
                with: "$1\(text("$2")) background: none !important;",
                options: .regularExpression
            )
    }
}
