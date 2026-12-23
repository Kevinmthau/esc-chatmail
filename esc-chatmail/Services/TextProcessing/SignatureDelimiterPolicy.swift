import Foundation

/// Whether a line of dashes is a signature's delimiter, from what lies below it.
///
/// A lone "--", "---" or "___" cut everything below it, whatever that was. Authors use the same
/// line to part one section from the next, and a message of thirty sections kept the two words
/// above the first of them.
///
/// Size alone does not tell the two apart: thirty short sections are as long as a signature with a
/// disclaimer in two languages. What is under the line does. Over a row that reads as a field, a
/// name or a firm, the line cuts as it always has, however much follows: below the signature there
/// can be a whole thread, under a header in a language the quote rules do not read. Over a row
/// that reads as typed text (`readsAsTypedText`) it cuts at most `maximumTypedCharacters`, which
/// "Sent from my phone" and a printer's notice are within. Characters and not lines: the same tail
/// is 13 lines unwrapped, 46 as received and 8 text nodes, and the passes that ask read it in each
/// of those forms.
///
/// HONEST SCOPE, both ways: a short passage the author typed below a delimiter still goes, and so
/// does a longer one that opens with a heading of a few words. A disclaimer of more than the bound
/// right under a delimiter, which `LegalDisclaimerPolicy` does not know, now shows, and so does a
/// long unread thread under a typed line.
struct SignatureDelimiterPolicy {
    static let maximumTypedCharacters = 1_000

    private let rows: [String]
    /// The first row with at most `maximumTypedCharacters` of text below it.
    private let firstWithinTypedBound: Int

    /// - Parameter rows: the text's lines or text nodes in order, the last the last that counts. Read
    ///   once from the end, so text that is nothing but delimiters is not measured at each.
    init(rows: [String]) {
        self.rows = rows.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var below = 0
        var withinTyped = 0
        for row in stride(from: self.rows.count - 1, through: 0, by: -1) {
            if below > Self.maximumTypedCharacters {
                withinTyped = row + 1
                break
            }
            below += self.rows[row].utf16.count
        }
        firstWithinTypedBound = withinTyped
    }

    /// Whether the delimiter at `row` cuts the rows below it.
    func cuts(at row: Int) -> Bool {
        guard row < firstWithinTypedBound, let first = rows[(row + 1)...].first(where: { !$0.isEmpty }) else { return true }
        return !EmailDOMQuoteRemover.readsAsTypedText(first)
    }
}
