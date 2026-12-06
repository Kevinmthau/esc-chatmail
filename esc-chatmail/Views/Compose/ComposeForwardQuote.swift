import CoreGraphics
import Foundation

/// What the Forward sheet shows of the message being forwarded.
///
/// The mail that is sent still carries the dashed banner and the From/Date/Subject/To lines
/// (`MessageFormatBuilder`). The sheet draws those as a card, and the original note under them.
struct ComposeForwardQuote: Equatable {
    var senderName: String?
    var timestampText: String?
    var subject: String?
    /// Names on the To line, joined for the card. Nil when there are none.
    var recipientLine: String?
    var ccLine: String?
    /// The original note, the banner and the header lines left out.
    var bodyText: String

    /// Room for a note above the card. On the Mac the sheet is a fixed height, and a taller
    /// editor pushed the card under the button row. iOS keeps the taller field; the quote
    /// sits under it and the rest of the sheet is empty.
    #if os(macOS)
    static let editorMinimumHeight: CGFloat = 80
    #else
    static let editorMinimumHeight: CGFloat = 120
    #endif

    /// The formatted original's body inside the card. The placeholder is the same height, so
    /// the card does not jump when the preview arrives.
    static let htmlBodyHeight: CGFloat = 100

    /// A short complete note is drawn as text, which is the card. A longer one, an empty note,
    /// or a plain body that is only a snippet standing in for the original, is the web view of
    /// that original when the forward has stored HTML, scrolling inside the card. `nil` is a
    /// draft or recovery that does not say: the HTML stays, which is what the sheet showed
    /// before the card. The banner stays in the mail that is sent either way.
    static func showsOriginalHTML(bodyText: String, plainBodyIsComplete: Bool? = true) -> Bool {
        guard plainBodyIsComplete == true else { return true }
        let body = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { return true }
        return scrollsPlainBody(body)
    }

    /// A long plain original, held to the web view's height. An empty note is not one.
    static func scrollsPlainBody(_ bodyText: String) -> Bool {
        let body = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        if body.count > 500 { return true }
        return body.split(separator: "\n", omittingEmptySubsequences: false).count > 8
    }

    static func make(fromForwardedPlainText text: String) -> ComposeForwardQuote {
        let display = ForwardedMessageDisplayParser.parseForward(from: text)
        let body = ForwardedMessageDisplayParser.forwardedBody(from: text)
            ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipients = joined(ForwardedMessageDisplayParser.forwardedNames(from: text, header: "to"))
        let copied = joined(ForwardedMessageDisplayParser.forwardedNames(from: text, header: "cc"))
        return ComposeForwardQuote(
            senderName: display?.senderDisplayName ?? display?.senderEmail,
            timestampText: display?.timestampText,
            subject: display?.subject,
            recipientLine: recipients,
            ccLine: copied,
            bodyText: body
        )
    }

    /// The stored forward HTML without the banner `MessageFormatBuilder` inserts, for the
    /// sheet's preview. The stored HTML itself is what gets sent, and is left as it is.
    static func previewHTML(fromStored html: String) -> String {
        let prefix = "<div style=\"font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;"
        let rule = "<hr style=\"border: none; border-top: 1px solid #ccc; margin: 10px 0;\">"
        guard let headerStart = html.range(of: prefix),
              let ruleRange = html.range(of: rule, range: headerStart.lowerBound..<html.endIndex) else {
            return html
        }
        let block = html[headerStart.lowerBound..<ruleRange.upperBound]
        guard block.contains("---------- Forwarded message ---------") else { return html }
        var preview = html
        preview.removeSubrange(headerStart.lowerBound..<ruleRange.upperBound)
        return preview
    }

    private static func joined(_ names: [String]) -> String? {
        let line = names.joined(separator: ", ")
        return line.isEmpty ? nil : line
    }
}
