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
/// A client may add links of its own to the text, which no `style` written here can reach: the iOS
/// reader makes one of each address and phone number once the page has loaded, as Apple Mail does.
/// The original's rule for links then left the sender's address near white on the white box, so
/// each box has a class, and a rule gives the links in it the text's color (`linkRule`). Not a
/// `-webkit-text-fill-color`, which such a link would inherit: Thunderbird's dark mode takes a
/// light box and a dark `color` away and leaves the fill, dark on its dark page (read in its
/// `DarkReader.mjs`, review of PR 755).
///
/// An email that paints no page is forwarded and answered exactly as it was before this type.
enum TextOverOriginalPage {
    static func needsItsOwnColors(over originalHTML: String) -> Bool {
        HTMLPreviewPage.setsPageBackground(originalHTML)
    }

    /// The class of every box, for `linkRule`.
    static let boxClass = "esc-own-colors"

    /// Written once into each message, inside the part that quotes the original, so that whatever
    /// takes the quote out takes it out as well. Beside what it quotes, never among it: as the first
    /// child there it took that place from the original's own (`p:first-child`). The app's own links
    /// keep their blue: the important color in their `style` beats it.
    ///
    /// The class three times outweighs any important rule of the original's with no ID and at most
    /// two classes, a `:link` counting as one: `body.mail a:link`.
    static let linkRule = "<style>.\(boxClass).\(boxClass).\(boxClass) a { color: inherit !important; background: none !important; }</style>"

    /// The box's declarations. The plain ones are for a client that drops important ones.
    static func box(color: String) -> String {
        "color: \(color); background-color: #fff; color: \(color) !important; background-color: #fff !important;"
    }

    /// `html`, which the app built, with each of its elements colored. Text in it is escaped, so
    /// every tag is the app's own.
    static func colored(_ html: String, color: String) -> String {
        let own = "color: \(color) !important; background: none !important;"
        return html
            .replacingOccurrences(of: #"<(div|p|strong) style=""#, with: "<$1 style=\"\(own) ", options: .regularExpression)
            .replacingOccurrences(of: #"<(div|p|strong)>"#, with: "<$1 style=\"\(own)\">", options: .regularExpression)
            // A link has a color of its own.
            .replacingOccurrences(
                of: ##"(<a href="[^"<>]*" style="color: )(#[0-9A-Fa-f]{6});"##,
                with: "$1$2 !important; background: none !important;",
                options: .regularExpression
            )
    }
}
