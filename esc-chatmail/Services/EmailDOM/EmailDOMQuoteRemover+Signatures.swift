import Foundation
import SwiftSoup

// Signature removal — two coupled passes that share sign-off / name-line
// detection, so they live in one file:
//   1. Signature wrappers — remove gmail_signature / ms-outlook-signature /
//      .signature containers, WiseStamp's marker-closed tables and the tables
//      around Exclaimer's marker, preserving a bare sign-off (+ name) line.
//   2. Signature text markers — truncate at "Sent from my iPhone" / "Sent from
//      Outlook", confidentiality / wire-fraud boilerplate, and trailing
//      contact-card signatures detected heuristically.
// Builds on the tree-surgery layer (collectTextNodes, visibleLineElements,
// truncateAtTextNode). isContactSignatureLine / containsEmailAddress are also
// used by the structural-boundaries pass, hence internal.
extension EmailDOMQuoteRemover {

    // MARK: - Signature wrappers

    private static let signatureWrapperSelectors: [String] = [
        // The "-- " prefix is removed first so the wrapper's previous visible line is
        // the author's sign-off, not the delimiter (see preservedNameAfterOutsideSignOffHTML).
        "div.gmail_signature_prefix",
        "div.gmail_signature",
        "div[data-smartmail=gmail_signature]",
        "div[id*=ms-outlook-mobile-signature]",
        "div[class*=ms-outlook-mobile-signature]",
        "div.ms-outlook-signature",
        "div[id=Signature]",
        "div.signature",
        "div[class*=moz-signature]",
        // Front (frontapp.com composer); class observed in a raw message fixture.
        // Explicit because the footer pass's class-token rule sits behind the
        // majority-text guard, which keeps a long vendor signature on a short reply.
        "div.front-signature"
    ]

    /// What one pass over the signature wrappers keeps from one wrapper to the next, so that
    /// a sender's many wrappers cost the body once and not once each.
    private struct WrapperRemovalPass {
        /// One set for the pass, so each ancestor is marked once however many wrappers it holds
        /// (`invalidateSerializedAncestors`). Marked again for every wrapper, the cost was
        /// wrappers times depth times depth, since SwiftSoup walks to the root for each element
        /// marked: a sender's 1,000 wrappers inside 400 nested `<div>`s held a cleanup for 12.7 s
        /// where they take 1.9 s (iOS 27 simulator, 2026-12-19; code review of PR 760).
        var invalidatedAncestors = Set<ObjectIdentifier>()
        /// The line above each wrapper, read back from it (`VisibleLineLookback`).
        var lineLookback = VisibleLineLookback()
    }

    static func removeSignatureWrappers(in document: Document) throws {
        var pass = WrapperRemovalPass()
        for selector in signatureWrapperSelectors {
            let elements = try document.select(selector)
            for element in elements.array() {
                try removeSignatureContainer(element, in: document, pass: &pass)
            }
        }
        try removeWiseStampSignatures(in: document, pass: &pass)
        try removeExclaimerSignatures(in: document, pass: &pass)
    }

    private static func removeSignatureContainer(
        _ element: Element, in document: Document, pass: inout WrapperRemovalPass
    ) throws {
        var replacement = preservedSignOffHTML(fromSignatureElement: element)
        if replacement.isEmpty {
            replacement = preservedNameAfterOutsideSignOffHTML(
                forSignatureElement: element, in: document, lineLookback: &pass.lineLookback
            )
        }
        // A wrapper inside a table's cell is otherwise still in the table's output.
        try invalidateSerializedAncestors(of: element, visited: &pass.invalidatedAncestors)
        if replacement.isEmpty {
            try element.remove()
        } else {
            try element.before(replacement)
            try element.remove()
        }
    }

    // MARK: - WiseStamp signatures

    /// WiseStamp (a signature generator) has no wrapper class. It ends its outermost signature
    /// table with a row of its own holding one empty cell styled `font-family:'ws-id …'` (the
    /// signature's ID, drawn at 0.01px), and sends a tracking pixel from its own host after the
    /// table. Observed in a debug package (2026-12-09): an Outlook reply whose signature (name,
    /// title, a wordmark, m:/a:/w:/e: rows, social links and a three-line promotion ending in a
    /// "Watch HERE" link) stayed in the bubble, because the heuristic route starts from the
    /// last line and a promotion is neither a contact nor a tail line.
    private static let wiseStampMarkerStylePattern = try? NSRegularExpression(
        pattern: #"(?:^|;)\s*font-family\s*:\s*['"]?ws-id\s"#, options: [.caseInsensitive]
    )

    private static let wiseStampHostPattern = try? NSRegularExpression(
        pattern: #"^https?://(?:[a-z0-9-]+\.)*wisestamp\.com(?:[/:?#]|$)"#, options: [.caseInsensitive]
    )

    /// Removes the table a WiseStamp marker cell closes, as the wrapper route removes a wrapper
    /// (a sign-off and name the author typed just above it are kept), and every image served from
    /// WiseStamp's host. The marker must be the only cell of its row and hold no text or element,
    /// so a cell that merely names the font in an authored table does not claim it.
    private static func removeWiseStampSignatures(in document: Document, pass: inout WrapperRemovalPass) throws {
        for cell in try document.select("td[style*=ws-id]").array() {
            // A marker inside a table an earlier marker already removed is gone with it.
            guard isWiseStampMarkerCell(cell),
                  let row = cell.parent(), row.tagNameNormal() == "tr",
                  let table = signatureAncestor(of: row, tags: ["table"]),
                  signatureAncestor(of: table, tags: ["body"]) != nil else { continue }
            try removeSignatureContainer(table, in: document, pass: &pass)
        }
        // An image inside a table's cell is otherwise still in the table's output
        // (`invalidateSerializedAncestors`).
        for image in try document.select("img[src]").array() {
            let source = ((try? image.attr("src")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard matchesPattern(wiseStampHostPattern, in: source) else { continue }
            try invalidateSerializedAncestors(of: image, visited: &pass.invalidatedAncestors)
            try image.remove()
        }
    }

    private static func isWiseStampMarkerCell(_ cell: Element) -> Bool {
        guard matchesPattern(wiseStampMarkerStylePattern, in: (try? cell.attr("style")) ?? ""),
              cell.children().isEmpty(),
              let row = cell.parent(),
              row.children().array().filter({ ["td", "th"].contains($0.tagNameNormal()) }).count == 1 else { return false }
        let text = ((try? cell.text()) ?? "").replacingOccurrences(of: "\u{00a0}", with: " ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Exclaimer signatures

    /// Exclaimer (a signature manager for Microsoft 365 and Google Workspace) has no wrapper
    /// class either. Inside the signature it renders it writes one span set in
    /// `font-family:remialcxesans` ("exclaimer" backwards), 1px and white, in a table cell of
    /// its own, holding zero-width spaces and spans that name the template and its zones and
    /// nothing a reader sees. Observed in a debug package (2026-12-19): an Outlook reply whose
    /// signature (name, title, firm, street, city, two phones and an address) stayed in the
    /// bubble under two lines of reply. It opens with no sign-off, and the generator lays each
    /// field out in a cell of its own ("Fort Wayne," | "IN" | "46802", "T" | "+1 212 …", names
    /// and numbers changed), which the heuristic route reads as a line each: "Fort Wayne," and
    /// "46802" are neither a contact nor a name row, so the walk up from the last line ended
    /// there. That thread held 26 copies of the marker from two senders, each alone in its
    /// cell (clients that quote the message put a `<p>` or a `<div>` around it) inside five to
    /// seven directly nested tables that held the signature and nothing else.
    private static let exclaimerMarkerStylePattern = try? NSRegularExpression(
        pattern: #"(?:^|;)\s*font-family\s*:\s*['"]?remialcxesans(?![\p{L}\p{N}_-])"#, options: [.caseInsensitive]
    )

    private static let tableStructureTags: Set<String> = ["table", "tbody", "thead", "tfoot", "tr", "td", "th"]

    /// Removes the nest of tables an Exclaimer marker sits in, as the wrapper route removes a
    /// wrapper (a sign-off and name the author typed just above it are kept).
    ///
    /// The marker's cell is the first table element above it and holds no visible text, so
    /// text set in a font of that name, or a marker a sender pasted into a cell beside their
    /// own words, claims nothing; a signature of plain lines has no cell, and the heuristic
    /// route still reads it. The nest is the outermost table of the unbroken nest of tables
    /// around that cell: from the cell up, tables, sections, rows and cells alone, ending at
    /// the first element that is none of those. Exclaimer nests its tables directly, cell to
    /// table, so the nest is the signature, and a layout table further out, around a `<div>`
    /// that holds the signature beside the message's text, is not part of it.
    ///
    /// A layout table that holds the signature's tables directly in a cell is the nest too,
    /// with whatever its other cells hold, so a nest is left alone, signature and all, where
    /// it holds more than a signature (code review of PR 760: such a table went whole, the
    /// message's second line with it, once a greeting stood above it):
    /// - the text the message opens with, which is the author's;
    /// - visible text above the marker's own table: where this was measured the marker is in
    ///   the signature's first row, so text above it is not known to be the signature's;
    /// - a cell that reads as typed (`readsAsTypedText`), which catches a line below the
    ///   signature, or text in one of its tables and in no cell (a caption's);
    /// - a picture above the marker's own table that a signature's sizes do not explain
    ///   (`isPictureNoSignatureExplains`): a screenshot in a row of its own went with the
    ///   table, and the bubble hides an inline image the cleanup removes (review comments on
    ///   PR 761).
    ///
    /// Everything a marker asks is answered from one walk of the body, made before any table
    /// is removed (`ExclaimerSurvey`), so the opening is the message's own and the cost is the
    /// body's size, whatever the number of markers.
    ///
    /// HONEST SCOPE: the 26 copies this was measured on were two senders' at one firm, so one
    /// template. A template that writes the marker beside text, in no table, or below the
    /// signature's first rows, or whose signature holds a sentence (a disclaimer, a slogan),
    /// or a logo or a photo before its name row that is neither an icon nor a wordmark,
    /// gets nothing from this rule, and its signature is left to the heuristic route as before.
    /// A picture below the marker's table is read as the signature's (a banner), an
    /// author's there too: nothing measured tells the two apart.
    private static func removeExclaimerSignatures(in document: Document, pass: inout WrapperRemovalPass) throws {
        let markers = try document.select("[style*=remialcxesans]").array().filter {
            matchesPattern(exclaimerMarkerStylePattern, in: (try? $0.attr("style")) ?? "")
        }
        guard !markers.isEmpty, let body = document.body() else { return }
        let survey = ExclaimerSurvey(of: body, markers: Set(markers.map { ObjectIdentifier($0) }))
        // Nests removed, or found gone with one an earlier marker removed: each is asked once.
        var settled = Set<Int>()
        for markerTable in survey.markerTables {
            let own = survey.tables[markerTable]
            let nest = survey.tables[own.outermost]
            guard !settled.contains(own.outermost),
                  !nest.holdsTheOpening, nest.typedCells == 0,
                  own.textBefore == nest.textBefore,
                  own.picturesBefore == nest.picturesBefore else { continue }
            settled.insert(own.outermost)
            guard signatureAncestor(of: nest.element, tags: ["body"]) != nil else { continue }
            try removeSignatureContainer(nest.element, in: document, pass: &pass)
        }
    }

    /// What the Exclaimer rule reads, in one walk of the body: each table's place in its nest
    /// with the visible text before and in it and the pictures before it, and the own table
    /// of each marker that is alone in its cell. Until this walk each marker read its whole
    /// cell for visible text, so the markers a sender wrote into one cell cost markers times
    /// cell (code review of PR 760).
    private struct ExclaimerSurvey {
        struct Table {
            let element: Element
            /// The outermost table of the unbroken nest of tables this one is in, by its place
            /// in `tables`: its own where no table's cell holds it directly.
            let outermost: Int
            /// The visible text nodes before the table, in document order.
            let textBefore: Int
            /// The pictures before the table, in document order, that are not hidden and that
            /// a signature's sizes do not explain (`isPictureNoSignatureExplains`).
            let picturesBefore: Int
            /// The visible text nodes in the table.
            var text = 0
            /// The cells in the table whose own text reads as typed (`readsAsTypedText`), and
            /// the visible text nodes in it that are in no cell.
            var typedCells = 0

            /// Whether the message's first visible text is in the table.
            var holdsTheOpening: Bool { textBefore == 0 && text > 0 }
        }

        /// Every table, in document order.
        private(set) var tables: [Table] = []
        /// The own table of each marker alone in its cell, by its place in `tables`, in the
        /// markers' document order.
        private(set) var markerTables: [Int] = []

        /// Where the walk is.
        private struct Place {
            /// The nearest table above.
            var table: Int?
            /// Whether table elements alone lie between that table and here.
            var unbroken = false
            /// The first table element above, where it is a cell.
            var cell: Int?
            /// Whether an element here or above hides its text (`isHiddenOrUnrendered`).
            var hidden = false
        }

        private struct Cell {
            /// The table the cell is a cell of.
            let table: Int?
            /// The visible text nodes in the cell, a table in it included.
            var text = 0
            /// The cell's own visible text, a table in it left out, up to `maximumOwnTextLength`.
            var ownText = ""
            var ownTextLength = 0
        }

        /// A cell's own text past this many UTF-16 units is read as typed without being kept:
        /// no field of a signature is that long, and a sender's cell can be the whole body.
        private static let maximumOwnTextLength = 600

        /// One element the walk is inside, with what its end needs.
        private struct OpenElement {
            let children: [Node]
            var nextChild = 0
            let place: Place
            let textAtStart: Int
            let typedAtStart: Int
            let table: Int?
            let cell: Int?
        }

        /// The walk keeps the elements it is inside in an array of its own and calls nothing
        /// for a level: as a function that called itself for each child element, it kept
        /// enough at each level to pass a 512 KB thread's stack in a debug build well inside
        /// `EmailDOMParseAdmission.maximumDepth` (code review of PR 760).
        init(of body: Element, markers: Set<ObjectIdentifier>) {
            var tables: [Table] = []
            var cells: [Cell] = []
            var markerCells: [Int] = []
            var textCount = 0
            var typedCount = 0
            var pictureCount = 0

            func entered(_ element: Element, below above: Place) -> OpenElement {
                var place = above
                place.hidden = above.hidden || isHiddenOrUnrendered(element)
                // The marker's own place is its parent's: a marker that is a cell is in none.
                if let cell = above.cell, markers.contains(ObjectIdentifier(element)) {
                    markerCells.append(cell)
                }
                let tag = element.tagNameNormal()
                if !place.hidden, isPictureNoSignatureExplains(element, tag: tag) { pictureCount += 1 }
                var ownTable: Int?
                var ownCell: Int?
                if tag == "table" {
                    let index = tables.count
                    var outermost = index
                    if above.unbroken, let outer = above.table { outermost = tables[outer].outermost }
                    tables.append(Table(
                        element: element, outermost: outermost, textBefore: textCount, picturesBefore: pictureCount
                    ))
                    ownTable = index
                    place.table = index
                    place.unbroken = true
                    place.cell = nil
                } else if tag == "td" || tag == "th" {
                    ownCell = cells.count
                    cells.append(Cell(table: above.unbroken ? above.table : nil))
                    place.cell = ownCell
                } else if tableStructureTags.contains(tag) {
                    place.cell = nil
                } else {
                    place.unbroken = false
                }
                return OpenElement(
                    children: element.getChildNodes(), place: place, textAtStart: textCount,
                    typedAtStart: typedCount, table: ownTable, cell: ownCell
                )
            }

            var inside = [entered(body, below: Place())]
            while let innermost = inside.indices.last {
                guard inside[innermost].nextChild < inside[innermost].children.count else {
                    let ended = inside.removeLast()
                    if let cell = ended.cell {
                        cells[cell].text = textCount - ended.textAtStart
                        if cells[cell].ownTextLength > Self.maximumOwnTextLength || readsAsTypedText(cells[cell].ownText) {
                            typedCount += 1
                        }
                        cells[cell].ownText = ""
                    }
                    if let table = ended.table {
                        tables[table].text = textCount - ended.textAtStart
                        tables[table].typedCells = typedCount - ended.typedAtStart
                    }
                    continue
                }
                let child = inside[innermost].children[inside[innermost].nextChild]
                inside[innermost].nextChild += 1
                let place = inside[innermost].place
                if let element = child as? Element {
                    inside.append(entered(element, below: place))
                    continue
                }
                guard !place.hidden, let text = child as? TextNode else { continue }
                let visible = text.text().trimmingCharacters(in: visibleTextTrimSet)
                guard !visible.isEmpty else { continue }
                textCount += 1
                guard let cell = place.cell else {
                    // In a table and in no cell: no field of a generated signature.
                    if place.table != nil { typedCount += 1 }
                    continue
                }
                cells[cell].ownTextLength += visible.utf16.count + 1
                if cells[cell].ownTextLength <= Self.maximumOwnTextLength {
                    cells[cell].ownText += cells[cell].ownText.isEmpty ? visible : " " + visible
                }
            }

            self.tables = tables
            self.markerTables = markerCells.compactMap { cells[$0].text == 0 ? cells[$0].table : nil }
        }
    }

    /// The elements a picture arrives as.
    private static let pictureTags: Set<String> = ["img", "picture", "svg", "video", "audio", "object", "embed"]

    /// Whether an element is a picture that the sizes of a signature's own images do not
    /// explain: any but an `<img>` that is hidden from assistive technology, a tracking
    /// pixel or icon-sized (`isSignatureOwnedMediaByItself`), or shaped as a wordmark
    /// (`isSignatureWordmark`). A photo or a screenshot is neither, and one written with no
    /// size is neither. Each test reads the image's own attributes and nothing around it,
    /// so `ExclaimerSurvey` can ask it of every element of the body: the linked-image test
    /// of `isSignatureOwnedMedia` reads the whole link around an image, once for each image
    /// in it, and is left out.
    ///
    /// HONEST SCOPE: a linked logo of 49 to 100 px that is no wordmark, which
    /// `isSignatureOwnedMedia` takes for the signature's, is not explained here.
    private static func isPictureNoSignatureExplains(_ element: Element, tag: String) -> Bool {
        guard pictureTags.contains(tag) else { return false }
        guard tag == "img" else { return true }
        return !isSignatureOwnedMediaByItself(element) && !isSignatureWordmark(element)
    }

    /// The most words a field of a generated signature runs to: an address with its city and
    /// its country is about twelve.
    private static let maximumSignatureFieldWords = 12

    /// The words a field of a signature writes in lowercase, which are not counted as typed:
    /// those that join the words of a title or a firm's name ("Head of Sales and Marketing",
    /// "Banque de France") and the labels of its contact rows ("tel … fax …"), which a
    /// template may write with a full stop in a cell of their own ("mob." | number).
    private static let signatureFieldLowercaseWords: Set<String> = [
        "and", "at", "da", "de", "der", "des", "di", "du", "et", "for", "in", "la", "le", "of",
        "on", "the", "to", "und", "van", "von",
        "cell", "e-mail", "email", "ext", "fax", "mob", "mobile", "office", "ph", "phone", "tel",
        "telephone", "url", "web", "website"
    ]

    /// What may stand at a word's edges ("attached.", "(see"); a digit there is part of the
    /// word, so "4th" is not the word "th".
    private static let wordEdgePunctuation = CharacterSet.punctuationCharacters.union(.symbols)

    /// Whether a cell's own text reads as words someone typed, where the fields of a generated
    /// signature are a name, a title, a firm, an address, a number: more words than a field
    /// runs to (`maximumSignatureFieldWords`), a sentence's end after a typed word ("See
    /// attached.", or "confirmed." as the cell's one word: review comments on PR 761, where
    /// one word was a field whatever ended it), or two typed words ("Please confirm
    /// receipt"). A typed word is two or more lowercase letters, with an apostrophe or a
    /// hyphen inside, that a field does not write in lowercase itself
    /// (`signatureFieldLowercaseWords`): an address, a site, a number, "4th" and a
    /// one-letter label ("t", "m") are none, and an abbreviation's full stop ("12 Example
    /// Blvd.") ends no sentence.
    ///
    /// HONEST SCOPE: a few typed words that are capitalized, or one lowercase word with no
    /// full stop after it ("Call Sam", "See attached"), read as a field, and so do one
    /// capitalized word with a full stop ("Confirmed.", as "Esq." must) and text in a
    /// script with no letter case or no spaces between words. A field in a language that
    /// writes titles in lowercase ("Responsable des ressources humaines") reads as typed, and
    /// its signature stays.
    static func readsAsTypedText(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
        if words.count > maximumSignatureFieldWords { return true }
        func isTypedWord(_ word: Substring) -> Bool {
            let bare = word.trimmingCharacters(in: wordEdgePunctuation)
            guard bare.count > 1, let first = bare.first, first.isLowercase,
                  bare.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "\u{2019}" || $0 == "-" }) else { return false }
            return !signatureFieldLowercaseWords.contains(bare)
        }
        if let last = words.last, let end = last.last, ".!?\u{2026}".contains(end), isTypedWord(last) {
            return true
        }
        return words.filter(isTypedWord).count >= 2
    }

    /// Vendor wrappers often start at the name while the author typed the sign-off
    /// just above them ("Thanks so much," then a wrapper opening with "Avery Fenwick").
    /// Keep that name so the wrapper route matches the heuristic route, which
    /// preserves the sign-off/name pair. Contact rows and linked contacts are not names.
    /// The name test is the shared `SignatureSignOffPolicy.shouldPreserveNameLine`, so a
    /// company line without a legal-form keyword passes here exactly as it does on the
    /// heuristic route; tightening that belongs in the policy, for both routes at once.
    ///
    /// The line above the wrapper is read back from it (`VisibleLineLookback`), never by a
    /// walk of the body down to it: every wrapper then read every line above it, and a
    /// sender's wrappers cost wrappers times body.
    private static func preservedNameAfterOutsideSignOffHTML(
        forSignatureElement element: Element,
        in document: Document,
        lineLookback: inout VisibleLineLookback
    ) -> String {
        guard let body = document.body(),
              let firstLine = inlineHeaderLines(in: element, splitBlockLines: true).first(where: { !$0.text.isEmpty }),
              SignatureSignOffPolicy.shouldPreserveNameLine(firstLine.text),
              !isContactSignatureLine(firstLine.text),
              linkedContactEvidence(links: firstLine.links, nonLinkText: firstLine.nonLinkText) == nil,
              let previousLine = lineLookback.lastLine(before: element, in: body),
              isLikelySignOffLine(previousLine.text) else { return "" }
        return "<div>\(escapedHTML(firstLine.text))</div>"
    }

    private static func preservedSignOffHTML(fromSignatureElement element: Element) -> String {
        var lines = EmailDOMTextExtractor.paragraphAwareText(from: element)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if lines.first == "--" {
            lines.removeFirst()
        }

        guard !lines.isEmpty else { return "" }

        if isLikelyCombinedSignOffAndNameLine(lines[0]) {
            return "<div>\(escapedHTML(lines[0]))</div>"
        }

        guard isLikelySignOffLine(lines[0]) else { return "" }

        guard lines.count > 1, SignatureSignOffPolicy.shouldPreserveNameLine(lines[1]) else { return "" }
        let preserved = [lines[0], lines[1]]

        return "<div>\(preserved.map(escapedHTML).joined(separator: "<br>"))</div>"
    }

    private static func isLikelySignOffLine(_ line: String) -> Bool {
        let normalized = line
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .punctuationCharacters)

        return signOffPhrases.contains(normalized)
    }

    private static func isLikelyCombinedSignOffAndNameLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 60 else { return false }

        let lowercased = trimmed.lowercased()
        for signOff in signOffPhrasesForPrefixMatching {
            for separator in [",", " "] {
                let prefix = signOff + separator
                guard lowercased.hasPrefix(prefix) else { continue }
                let remainder = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                // "Best of luck," is not "Best" + a name called "of luck": a lowercase-initial
                // multi-word tail is the rest of a closing sentence. Caseless scripts (CJK,
                // Hangul, Arabic) have no case and stay eligible, as does a lone lowercase
                // name ("cheers, kevin"); lowercase particles ("van der Berg") are the
                // accepted residual.
                let words = remainder.split(whereSeparator: \.isWhitespace)
                guard !(remainder.first?.isLowercase == true && words.count > 1) else { return false }
                return SignatureSignOffPolicy.shouldPreserveNameLine(remainder)
            }
        }

        return false
    }

    private static func looksLikeNameLine(_ line: String) -> Bool {
        SignatureSignOffPolicy.looksLikeNameLine(line)
    }

    private static func escapedHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - Signature text markers

    /// A text node that is only "--".
    private static let signatureDelimiterMarker = try? NSRegularExpression(pattern: "^\\s*--\\s*$")

    private static let signatureTextMarkers: [NSRegularExpression] = {
        let raw = [
            "Sent from my (?:iPhone|iPad|Android|Galaxy|Pixel|Samsung)",
            "Sent from (?:Outlook|Mail for Windows|Spark|ProtonMail|BlueMail|Gmail|Yahoo Mail)",
            "Get Outlook for",
            "This email is confidential",
            "This e-mail is meant for only the intended recipient",
            "Notice To Recipient:",
            "If you are not the intended recipient",
            "\\*Wire Fraud",
            "Wire Fraud is Real",
            "Before wiring any money"
        ]
        return raw.compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }
    }()

    private static let signOffPhrases = SignaturePatterns.signOffPhrases

    private static let signOffPhrasesForPrefixMatching: [String] = signOffPhrases.sorted {
        if $0.count == $1.count {
            return $0 < $1
        }
        return $0.count > $1.count
    }

    static func truncateAtSignatureMarkers(in document: Document) throws {
        guard let body = document.body() else { return }
        let textNodes = collectTextNodes(rootElement: body)
        let texts = textNodes.map { $0.text() }
        // Quoted history and a trailing disclaimer the other passes know are gone by now. History
        // under a header in a language they do not read is not, and lies below the signature.
        let delimiters = SignatureDelimiterPolicy(rows: texts)
        for (index, textNode) in textNodes.enumerated() {
            let text = texts[index]
            if matchesPattern(signatureDelimiterMarker, in: text), delimiters.cuts(at: index) {
                try truncateAtTextNode(textNode, matchStartUTF16: 0, in: text)
                return
            }
            for pattern in signatureTextMarkers {
                let range = NSRange(location: 0, length: text.utf16.count)
                if let match = pattern.firstMatch(in: text, options: [], range: range) {
                    try truncateAtTextNode(textNode, matchStartUTF16: match.range.location, in: text)
                    return
                }
            }
        }
    }

    private static let signatureEmailPattern = EmailPatterns.address

    private static let signatureURLPattern = URLPatterns.webURL

    private static let signaturePhonePattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}_])\+?\(?\d(?:[\d\s().-]*\d)?"#,
            options: []
        )
    }()

    private static let signaturePhoneKnownLabelPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"^(?:m|c|o|f|d|t|p|w|h|tel|tél|telephone(?:\s+number)?|"# +
                #"téléphone(?:\s+number)?|"# +
                #"telefono|teléfono|telefon|"# +
                #"phone(?:\s+number)?|cell(?:ular)?(?:\s+(?:phone|number))?|"# +
                #"mobile(?:\s+(?:phone|number))?|office(?:\s+phone)?|"# +
                #"m[oó]vil|portable|"# +
                #"work(?:\s+phone)?|home(?:\s+phone)?|direct(?:\s+(?:phone|line))?|"# +
                #"desk(?:\s+(?:phone|line))?|main(?:\s+(?:phone|line))?|fax)\s*(?:[:.]|\|)?$"#,
            options: [.caseInsensitive]
        )
    }()

    private static let signaturePhoneExtensionPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"^(?:x|ext\.?|extension|#)\s*:?\s*\d+\s*[.,;]?$"#,
            options: [.caseInsensitive]
        )
    }()

    private static let signaturePhoneSuffixLabelPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"^(?:\([\p{L}\p{M}][\p{L}\p{M}-]{0,20}\)|"# +
                #"mobile|cell|office|work|home|direct|desk|main|fax)\s*[.,;]?$"#,
            options: [.caseInsensitive]
        )
    }()

    /// A carrier or region code qualifies the word label after it ("TWM Mobile: 0912555018",
    /// "CQ Mobile:", "US Cell:"), so it is dropped before the label splits the line. Case-
    /// sensitive: only an all-caps code of two to four letters directly before the label and
    /// its colon, so a name ahead of a label ("Jane Mobile:") still has to pass the
    /// leading-segment rules. An all-caps surname has the same shape ("Lin CHEN Mobile:"),
    /// so `isSignaturePhoneLine` drops codes only for a line that fails as written. Shouted
    /// English words are not codes ("ASAP Phone:", "CALL Mobile:"): without the exclusion an
    /// authored call-me line became a contact row. Two-letter words stay codes, because a
    /// state or country code ("OR Office:", "MY Mobile:") is spelled the same.
    private static let signaturePhoneLabelQualifierPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}])(?!(?:ASAP|CALL|TEXT|FYI|PLS|PLZ|NOTE|THE|AND|FOR|OUR|YOUR|VIA)\s)"# +
                #"[A-Z]{2,4}\s+(?=(?i:tel|telephone|phone|cell|mobile|office|work|home|direct|desk|main|fax)\s*:)"#,
            options: []
        )
    }()

    /// A corporate mobile-network short number ("MVPN 655018") is shorter than the
    /// seven-digit phone floor, but the label is never anything else.
    private static let signatureShortDialPattern: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"^mvpn\s*[:#.]?\s*\d{3,8}$"#, options: [.caseInsensitive])
    }()

    private static let signatureNonPhoneDatePattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"^(?:(?:19|20)\d{2}(?:-|\.)(?:\d{1,2}(?:-|\.)\d{1,2}|\d{4})|"# +
                #"\d{1,2}(?:-|\.)\d{1,2}(?:-|\.)(?:19|20)\d{2})$"#,
            options: []
        )
    }()

    private static let signatureAddressPattern = SignaturePatterns.addressKeyword

    private static let signatureTimeRangePattern = try? NSRegularExpression(
        pattern: #"^(?:[01]?\d|2[0-3])[.:]?[0-5]\d-(?:(?:[01]?\d|2[0-3])[.:]?[0-5]\d|24[.:]?00)$"#
    )

    private static let signatureBareHoursLabelPattern = try? NSRegularExpression(
        pattern: #"^after[ -]hours\s*:$"#, options: [.caseInsensitive]
    )

    private static let signatureCityStateZipPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"^[A-Z][A-Z .'-]+,\s*[A-Z]{2}\s+\d{5}(?:-\d{4})?$"#,
            options: [.caseInsensitive]
        )
    }()

    /// An address on one row that opens with a building's name and not a street number ("One
    /// Example Plaza, New York, NY 10001", a bank's signature, reported 2026-12-23): no street word
    /// for `signatureAddressPattern`, and a comma too many for `signatureCityStateZipPattern`, so
    /// the scan stopped there and the whole signature stayed. The building is one to six words, a
    /// floor or suite may follow it, and then the city, a listed state in capitals and the ZIP.
    /// Every word opens with a capital or a digit but for a few small ones, so "Please mail it to
    /// One Example Plaza, New York, NY 10001" is no row.
    ///
    /// HONEST SCOPE: a person before a city ("Bob Jones, Springfield, IL 62704") has the same
    /// shape and is read as an address, as a street row the author typed is.
    private static let signatureNamedAddressPattern = try? NSRegularExpression(
        pattern: "^" + signatureBuildingWords + ",\\s*(?:" + signatureUnit + ",\\s*)?" + signatureCityStateZip + "$"
    )

    private static let signatureBuildingWords: String = {
        let word = #"[\p{Lu}\d][\p{L}\p{M}\d.'’-]*"#
        return word + #"(?:\s+(?:(?:of|the|at|and|&)\s+)?"# + word + "){0,5}"
    }()

    private static let signatureUnit =
        #"(?:(?:Suite|Ste\.?|Floor|Fl\.?|Unit|Room|Rm\.?)\s+[\p{L}\d-]+|\d+(?:st|nd|rd|th)\s+(?:Floor|Fl\.?))"#

    private static let signatureCityStateZip =
        signatureCityWords + ",?\\s+(?:" + signatureStateCodes + #")\s+\d{5}(?:-\d{4})?"#

    /// A street address on one row behind the firm's own code for the office ("NY5-529-04-10, 300
    /// Example Road, Melville, NY 11747", a bank's signature, reported 2026-12-30). The code is
    /// what keeps the row from opening with its street number, so it is read only before a whole
    /// address.
    private static let signatureMailCodeAddressPattern = try? NSRegularExpression(
        pattern: #"^[A-Z]{1,3}\d{1,3}(?:-\d{1,4}){1,4},\s*\d{1,6}\s+[^,]{1,60},\s*"# + signatureCityStateZip + "$"
    )

    private static let signatureBuildingRowPattern = try? NSRegularExpression(
        pattern: "^" + signatureBuildingWords + ",\\s*" + signatureUnit + "$"
    )

    /// A building and a floor or suite ("One Example Park, Floor 47") directly over the row of its
    /// city, state and ZIP: the two rows of one address. Counted as neither a contact nor a support
    /// row, like a city with no ZIP (`isCityStateRowUnderSignatureRow`); the city's row counts.
    static func isBuildingRow(_ row: String, overCityRow below: String?) -> Bool {
        guard let below else { return false }
        return matchesEntireLine(signatureCityStateZipPattern, text: below) &&
            matchesEntireLine(signatureBuildingRowPattern, text: row)
    }

    private static let signatureStandaloneContactLabelPattern = SignaturePatterns.standaloneContactLabel

    /// The postal codes of the US states and territories.
    private static let signatureStateCodes =
        "AL|AK|AS|AZ|AR|CA|CO|CT|DE|DC|FL|GA|GU|HI|ID|IL|IN|IA|KS|KY|LA|ME|MD|MA|MI|MN|MS|MO|MT|" +
        "NE|NV|NH|NJ|NM|NY|NC|ND|MP|OH|OK|OR|PA|PR|RI|SC|SD|TN|TX|UT|VT|VI|VA|WA|WV|WI|WY"

    /// A city: one to three words, each opening with a capital.
    private static let signatureCityWords: String = {
        let word = #"\p{Lu}[\p{L}\p{M}.'’-]*"#
        return word + #"(?:\s+"# + word + "){0,2}"
    }()

    /// A row naming a city and a US state or territory by its postal code, with no ZIP
    /// ("Sonoma, CA": an Apple Mail signature of a name in capitals, the city, an email address
    /// and a "Cell:" row, debug package 2026-12-21, names and numbers changed). The scan knew only
    /// the row with a ZIP (`signatureCityStateZipPattern`), stopped at this one, and two
    /// contact rows below it were too few, so the whole signature stayed. The city is one to
    /// three words, each opening with a capital ("St. Louis", "Winston-Salem", "SONOMA"); the
    /// code is a listed one, in capitals, so "Sure, ok" is no row.
    ///
    /// A code is also a word ("Sure, OK", "Thanks, ME") and a city alone may be the answer to
    /// a question ("Where are you based?"), so the row is read only between a signature's rows
    /// (`isCityStateRowUnderSignatureRow`), never as a contact row of its own: the quote and
    /// header passes and the plain-text pass never see it.
    private static let signatureCityStatePattern =
        try? NSRegularExpression(pattern: "^" + signatureCityWords + ",\\s*(?:" + signatureStateCodes + ")$")

    /// A city-and-state row (`signatureCityStatePattern`) between a name or title directly
    /// above it (`isSignatureSupportLine`) and a contact row directly below it, with no blank
    /// line on either side: inside one block of the signature's rows, where the upward scan has
    /// already taken the contact row below it. It counts as neither a contact nor a support
    /// row: the block must still make a signature without it. "Sonoma, CA" typed as an answer
    /// above a signature has no name or title above it and stays.
    ///
    /// Both neighbours are asked (code review of PR 764). With only a name, title or contact row
    /// asked above it, a venue or a person the author typed over a city, above the signature
    /// ("Blue Bottle Coffee" over "Oakland, CA", a phone number over "Napa, CA"), let the scan
    /// cross from the signature into the author's lines and take them with it, across a blank
    /// line or with none (the city then sits over the signature's name, not a contact row). And
    /// a person whose credential is also a state's code ("Robert Lee, MD", "Ann Park, PA") under
    /// another person's phone in a list of two, read as a city row, joined the two records into
    /// one signature, and the first person's phone and the second's whole record went.
    ///
    /// A title or company row that ends in a state's code ("Regional Director, CA", "Rowe Law
    /// Group, PA") has the pattern's shape too, and it is a title (`isSignatureSupportLine`): read
    /// as a city row it no longer counted as the signature's strong row, and a signature with no
    /// sign-off whose only strong row it was stayed whole, in a table of two cells or above email
    /// rows alone (code review of PR 764). Such a row is no city row here, and the scan takes it
    /// as the title it is. So is a person's name before a credential that is also a state's code
    /// (`readsAsNameWithCredential`: "Robert Lee, MD"), which the neighbour tests let through
    /// where it sits under the title of the person listed before it and over its own contact row.
    ///
    /// HONEST SCOPE: such a row that is the signature's last line, that a blank line parts from
    /// its neighbours, that sits under a street row ("12 Elm Street" over "Sonoma, CA") or over
    /// a title, still stops the scan; a full state name ("Sonoma, California") or a country is
    /// not read; and a person with a credential that is a state's code but none of
    /// `credentialStateCodes` ("Priya Shah, CA", a chartered accountant), directly under a name or
    /// title and over a contact row, is still read as a city.
    private static func isCityStateRowUnderSignatureRow(_ index: Int, in lines: [SignatureLine]) -> Bool {
        guard index > 0, index + 1 < lines.count,
              matchesEntireLine(signatureCityStatePattern, text: lines[index].text.trimmingCharacters(in: visibleTextTrimSet)),
              !isSignatureSupportLine(lines[index].text), !readsAsNameWithCredential(lines[index].text)
        else { return false }
        let above = lines[index - 1]
        let below = lines[index + 1]
        return !above.text.isEmpty && isSignatureSupportLine(above.text) &&
            !below.text.isEmpty && isTrailingSignatureContactLine(below)
    }

    /// The state codes that are also a credential written after a person's name: a doctor of
    /// medicine (MD), a master of arts (MA) or science (MS), a physician assistant (PA), a doctor
    /// of chiropractic (DC) or of naturopathy (ND).
    private static let credentialStateCodes: Set<String> = ["MD", "MA", "MS", "PA", "DC", "ND"]

    /// A person's name of two or more words before one of `credentialStateCodes` ("Robert Lee,
    /// MD"), which has a city row's shape. Under the title of the person listed before it ("Jane
    /// Smith, MD", "Pediatric Cardiology") and over its own email row, in a list the author
    /// typed, it passed both neighbour tests as a city row: the scan ran on into the first
    /// record, and the bubble lost the first person's title and the second person's whole
    /// record (code review of PR 764).
    ///
    /// HONEST SCOPE: a city of two or more words that reads as a name, before one of these codes
    /// ("Silver Spring, MD", "New Bedford, MA", "State College, PA"), is read as a name too, and
    /// stops the scan as it did before city rows were read. A one-word city ("Bethesda, MD") is
    /// read as a city.
    private static func readsAsNameWithCredential(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: visibleTextTrimSet)
        guard let comma = trimmed.lastIndex(of: ","),
              credentialStateCodes.contains(trimmed[trimmed.index(after: comma)...].trimmingCharacters(in: .whitespaces))
        else { return false }
        let name = String(trimmed[..<comma])
        return name.split(whereSeparator: \.isWhitespace).count >= 2 && isSignaturePersonNameLine(name)
    }

    /// How many banner lines (`isSignatureBannerLine`) one signature may hold: an organization's
    /// name and a notice above it.
    private static let maximumSignatureBannerLines = 2

    /// The signature's own copy between a sign-off's name and its contact rows (debug package
    /// 2026-12-20, names and numbers changed): "Best regards," and "Dana" typed by the author,
    /// then the signature's `<div>`, a bold "Promotion: Tuesday through Thursday, starting 8pm
    /// court rental is 25% Off.", and "The Harbor Club of Springfield" over the club's address,
    /// phone, email address and site. Neither line is a name, title or contact row, so the scan
    /// stopped at the club's name, short of the sign-off, found no name or title above the
    /// contact rows, and the bubble kept every row.
    ///
    /// A banner line is the organization's name (`readsAsOrganizationName`) or a notice: in
    /// emphasis of its own throughout (`isEmphasizedThroughout`, below the element it shares
    /// with the contact rows, which it must not be) and a notice's size (`isNoticeSized`).
    /// Either way it is no sign-off, is not in the first person and asks nothing
    /// (`isInTheAuthorsVoice`), is no postscript, introduces nothing below it
    /// (`SignatureSignOffPolicy.isAuthoredLeadInLine`), and carries no contact detail and no link
    /// to a page. The notice need not read as English (`readsAsEnglish`, which the club's
    /// promotion does not): the scan takes banner lines only where it then reaches a sign-off
    /// that the container they share with the contact rows does not hold, the signature's own
    /// block below a sign-off the author typed (`truncateTrailingContactSignature`).
    ///
    /// HONEST SCOPE: a note the author types inside that block, between the name and the contact
    /// rows, goes with the signature when it is in bold or italics throughout, one sentence or
    /// less, and not in the first person as English writes it: "Office closed Friday." in bold
    /// goes, and so does a note in another language in its first person.
    private static func isSignatureBannerLine(_ line: SignatureLine, contactElement: Element) -> Bool {
        let text = line.text
        guard !text.isEmpty, !isLikelySignOffLine(text), !SignatureSignOffPolicy.isAuthoredLeadInLine(text),
              !isInTheAuthorsVoice(text), !LegalDisclaimerPolicy.evidence(for: text).isPostscript,
              text.range(of: #"^\s*(?:p\.?\s?){2,}s(?:\.|:|\s|$)"#, options: [.regularExpression, .caseInsensitive]) == nil,
              !isContactSignatureLine(text), linkedContactEvidence(in: line) == nil, !containsPhoneNumberRun(text)
        else { return false }
        let bound = commonAncestor(line.element, contactElement) ?? line.element
        guard line.links.allSatisfy({ $0.rawTarget.trimmingCharacters(in: .whitespaces).isEmpty || isSiteAddress($0.rawTarget) }),
              linkTarget(enclosing: line.element, within: bound).map(isSiteAddress) ?? true
        else { return false }
        if readsAsOrganizationName(text) { return true }
        return line.element !== contactElement && line.element !== bound &&
            isEmphasizedThroughout(line.element, below: bound) && isNoticeSized(text)
    }

    /// An organization's name on a line of its own: two to seven words, each capitalized but for
    /// the words a name joins them with (`SignatureSignOffPolicy.titleJoiners`: "The Harbor Club
    /// of Springfield", "Smith & Rowe"), opening and closing with a capital, with no digit, no
    /// sentence punctuation and none of the words an instruction is made of
    /// (`SignaturePatterns.supportProse`). Asked only of a banner line (`isSignatureBannerLine`).
    private static func readsAsOrganizationName(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: visibleTextTrimSet)
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard (2...7).contains(words.count),
              trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: ".,:;!?").union(.decimalDigits)) == nil,
              words.first?.first?.isUppercase == true, words.last?.first?.isUppercase == true,
              !matchesPattern(SignaturePatterns.supportProse, in: trimmed)
        else { return false }
        return words.allSatisfy { word in
            SignatureSignOffPolicy.titleJoiners.contains(word.lowercased()) || word.first(where: \.isLetter)?.isUppercase == true
        }
    }

    /// Whether `elements` share a container that does not hold `excluded`: the nearest element
    /// holding all of them, which `excluded` is neither inside nor the same as.
    private static func sharesContainerWithout(_ excluded: Element, _ elements: [Element]) -> Bool {
        guard var container = elements.first else { return false }
        for element in elements.dropFirst() {
            guard let common = commonAncestor(container, element) else { return false }
            container = common
        }
        var current: Element? = excluded
        while let candidate = current {
            if candidate === container { return false }
            current = candidate.parent()
        }
        return true
    }

    // The inclusive DOM window includes lastNonEmpty - 80; blank separators consume slots.
    private static let trailingSignatureLookback = 80

    private struct SignatureLine {
        let element: Element
        let text: String
        let startTextNode: TextNode?
        let startUTF16Offset: Int
        let links: [VisibleLineLink]
        let nonLinkText: String
    }

    /// Expand only signature scanning: quote/header passes retain their existing line units.
    private static func signatureLines(in body: Element) -> [SignatureLine] {
        visibleLineElements(in: body, includingEmpty: true).flatMap { line in
            let element = line.element
            let cells = element.tagNameNormal() == "tr" ? element.children().array().filter {
                ["td", "th"].contains($0.tagNameNormal())
            } : []
            if !cells.isEmpty || (try? element.select("br").isEmpty()) == false {
                return (cells.isEmpty ? [element] : cells).flatMap { cell in
                    inlineHeaderLines(in: cell).map {
                        SignatureLine(element: element, text: $0.text, startTextNode: $0.startTextNode,
                                      startUTF16Offset: $0.startUTF16Offset, links: $0.links, nonLinkText: $0.nonLinkText)
                    }
                }
            }
            let projected = inlineHeaderLines(in: element).first
            return [SignatureLine(element: element, text: line.text, startTextNode: nil, startUTF16Offset: 0,
                                  links: projected?.links ?? [], nonLinkText: projected?.nonLinkText ?? line.text)]
        }
    }

    /// Removes the contact signature that ends the message, decided by the shape of its rows and,
    /// where the sender is known, by who sent it.
    ///
    /// Shape alone stops at the first row it cannot place, so a title no list holds ("Research
    /// Fellow"), a label in a cell of its own ("Office" | number) or a name that reads as a
    /// street ("Diane Lane") left the whole signature showing, and each such row had cost a rule
    /// of its own. The From header says whose signature it is. Three things are read off it, all
    /// inside the one scan below, and every guard of that scan still applies:
    ///
    /// - a row that is the sender's own name is a strong row (`SignatureSender.isOwnNameRow`);
    /// - rows the scan cannot place are the signature's where the sender's own name row stands
    ///   above them (`takesBracketRow`);
    /// - the sender's own address is a strong signal beside a name or title row, and only there:
    ///   contact rows with neither are an answer as often as a signature ("here's how to reach
    ///   me").
    ///
    /// The evidence only ever adds a removal. It carries the scan past the row where shape alone
    /// stops, so the wider range can reach rows a guard refuses (a second person's card, a
    /// lead-in), and refused whole it left rows showing that shape alone removes. So a scan with
    /// a sender that removed nothing is followed by one without: what goes with a sender always
    /// includes what goes with `.unknown`. A refused scan has changed nothing
    /// (`removeSignatureLines` refuses before it removes), so the lines still stand.
    ///
    /// Going up from the sender's own name, the scan would take any row shaped like a name, and an
    /// answer of a word or two is one: "Approved" over "Jane Smith" went with her signature. With
    /// no sign-off the signature starts at the sender's name, unless shape alone starts it higher
    /// (a firm's name over the person's), which is what the first scan is asked, changing nothing.
    static func truncateTrailingContactSignature(in document: Document, sender: SignatureSender) throws {
        guard let body = document.body() else { return }
        let lines = signatureLines(in: body)
        guard let lastNonEmpty = lines.indices.last(where: { !lines[$0].text.isEmpty }) else { return }
        func scan(sender: SignatureSender, topOfShape: Int? = nil, changing: Bool) throws -> Int? {
            try removeTrailingContactSignature(
                lines, lastNonEmpty: lastNonEmpty, body: body, sender: sender, topOfShape: topOfShape, changing: changing
            )
        }
        if !sender.isUnknown {
            let topOfShape = try scan(sender: .unknown, changing: false)
            // Not where a scan starts the signature higher: a firm's row over the name goes too.
            if let topOverRule = signatureTopOverRule(
                lastNonEmpty: lastNonEmpty, sender: sender, text: { lines[$0].text },
                isContact: { isTrailingSignatureContactLine(lines[$0]) }
            ), topOverRule <= topOfShape ?? Int.max,
               topOverRule <= (try scan(sender: sender, topOfShape: topOfShape, changing: false)) ?? Int.max,
               try removeSignatureUnderOwnName(lines, from: topOverRule, through: lastNonEmpty) { return }
            if try scan(sender: sender, topOfShape: topOfShape, changing: true) != nil { return }
            if topOfShape == nil { return }
        }
        _ = try scan(sender: .unknown, changing: true)
    }

    /// The most rows a scan takes on the sender's own name above them (`takesBracketRow`): a
    /// title, a department, a firm and one label more.
    static let maximumSenderBracketRows = 4

    /// One scan of `truncateTrailingContactSignature`: the first line of the signature it removed,
    /// or nil where it removed none.
    ///
    /// - Parameters:
    ///   - topOfShape: where the signature starts by shape alone, for a scan with a sender.
    ///   - changing: false to be told the answer and leave the document as it is.
    private static func removeTrailingContactSignature(
        _ lines: [SignatureLine], lastNonEmpty: Int, body: Element, sender: SignatureSender,
        topOfShape: Int?, changing: Bool
    ) throws -> Int? {
        var lastContact = lastNonEmpty
        var tailCount = 0
        var containerTail: SignOffContainerTail?
        while !isTrailingSignatureContactLine(lines[lastContact]) {
            guard !isContactSignatureLine(lines[lastContact].text),
                  tailCount < 3, isSignatureTailLine(lines[lastContact].text),
                  let previous = previousNonEmptyLineIndex(before: lastContact, lowerBound: 0, in: lines) else {
                guard let found = try signOffContainerTail(in: lines, lastNonEmpty: lastNonEmpty, body: body) else { return nil }
                containerTail = found
                lastContact = found.lastContact
                tailCount = 1
                break
            }
            tailCount += 1
            lastContact = previous
        }

        let scanStart = max(0, lastNonEmpty - trailingSignatureLookback)
        var contactLineCount = 0
        var fillerCount = 0
        var signatureStart = lastContact
        var strongSupportLineCount = 0
        var signatureSupportLineCount = 0
        var nonEmailContactLineCount = 0
        var bareHostContactLineCount = 0
        var sawSignOffBeforeSignature = false
        var precedingBodyLine: String?
        var scanIndex = lastContact
        // License rows ("CA Agency License: 0K07565") are the signature's only inside a
        // container a sign-off opens (`signOffOpening`), found once the scan meets one: nil
        // until asked, then that sign-off's index or none. The scan must still reach that
        // sign-off; if it does not, it rewinds to the first license row it took
        // (`beforeLicenseRows`) and ends there as body, as it did before license rows were
        // taken, so a license row the author typed above a signature ("I renewed it last
        // week. / Registration #7ABC123") stays.
        var licenseSignOff: Int??
        if let containerTail { licenseSignOff = .some(containerTail.signOff) }
        func takesLicenseRows() -> Bool {
            if licenseSignOff == nil {
                licenseSignOff = .some(signOffOpening(in: lines, lastNonEmpty: lastNonEmpty, body: body)?.signOff)
            }
            if case .some(.some) = licenseSignOff { return true }
            return false
        }
        // What the scan has read off the sender. Part of `ScanState`: a flag kept beside it
        // outlived a rewind, and the sender's address in a row the rewind gave back then made
        // the rows below it a strong signature.
        var senderEvidence = SenderScanEvidence()
        // Whether a banner line taken so far holds a number. In `ScanState` for the same reason: a
        // bold "RSVP by January 5" above the sender's name, given back, kept the signature below.
        var bannerLinesHoldFigure = false
        typealias ScanState = (scanIndex: Int, signatureStart: Int, contacts: Int, nonEmailContacts: Int,
                               bareHostContacts: Int, support: Int, strongSupport: Int, filler: Int,
                               sender: SenderScanEvidence, bannerFigure: Bool)
        func scanState() -> ScanState {
            (scanIndex, signatureStart, contactLineCount, nonEmailContactLineCount, bareHostContactLineCount,
             signatureSupportLineCount, strongSupportLineCount, fillerCount, senderEvidence, bannerLinesHoldFigure)
        }
        func rewind(to before: ScanState) {
            scanIndex = before.scanIndex
            signatureStart = before.signatureStart
            contactLineCount = before.contacts
            nonEmailContactLineCount = before.nonEmailContacts
            bareHostContactLineCount = before.bareHostContacts
            signatureSupportLineCount = before.support
            strongSupportLineCount = before.strongSupport
            fillerCount = before.filler
            senderEvidence = before.sender
            bannerLinesHoldFigure = before.bannerFigure
            sawSignOffBeforeSignature = false
            precedingBodyLine = lines[before.scanIndex].text
        }
        var beforeLicenseRows: ScanState?
        // Banner lines (`isSignatureBannerLine`: the organization's name, a notice in emphasis of
        // its own) between a sign-off's name and the contact rows are taken the same way, at most
        // `maximumSignatureBannerLines` of them: the scan must still reach a sign-off, and the
        // container the banner lines share with the contact rows must not hold it
        // (`sharesContainerWithout`), or the scan rewinds to the first one (`beforeBannerLines`).
        var bannerElements: [Element] = []
        var beforeBannerLines: ScanState?
        var lastBannerLine: Int?
        var bannerLinesAreNames = true
        func takesBannerLine(_ index: Int) -> Bool {
            bannerElements.count < maximumSignatureBannerLines && contactLineCount >= 2 &&
                isSignatureBannerLine(lines[index], contactElement: lines[lastContact].element)
        }
        // The sender's own name row, asked before the contact test, which reads "Diane Lane" as a
        // street's and then stops at a row with no number. A row the narrow contact test takes
        // ("Jane Smith | jane@example.com") stays the contact row it is, counted as one: taken
        // here instead, it left one contact row and the signature stayed.
        func isOwnNameRow(_ index: Int) -> Bool {
            sender.isOwnNameRow(lines[index].text) &&
                !isUnderNameHeading(index, lowerBound: 0) { lines[$0].text }
        }
        func isBuildingRow(_ index: Int) -> Bool {
            Self.isBuildingRow(lines[index].text, overCityRow: index + 1 < lines.count ? lines[index + 1].text : nil)
        }
        // A row no rule places, between the contact rows and the sender's own name row above it.
        func takesBracketRow(_ index: Int) -> Bool {
            contactLineCount > 0 && senderEvidence.bracketRows < maximumSenderBracketRows &&
                isSenderBracketField(lines[index].text, links: lines[index].links, sender: sender) &&
                reachesOwnNameRow(
                    above: index, lowerBound: scanStart,
                    unplacedRowsLeft: maximumSenderBracketRows - senderEvidence.bracketRows - 1, sender: sender,
                    text: { lines[$0].text },
                    isPlaced: { above in
                        isTrailingSignatureContactLine(lines[above]) || isSignatureSupportLine(lines[above].text) ||
                            isCityStateRowUnderSignatureRow(above, in: lines) ||
                            isBuildingRow(above) ||
                            (isSignatureLicenseLine(lines[above].text, namingJurisdiction: true) && takesLicenseRows())
                    },
                    isField: { isSenderBracketField(lines[$0].text, links: lines[$0].links, sender: sender) }
                )
        }
        // Moves the top of the signature and touches no count: the rows around it, the contact
        // rows between two labels among them, are each still judged and counted as they come.
        func takeBracketRow() {
            senderEvidence.bracketRows += 1
            senderEvidence.awaitsOwnName = true
            signatureStart = scanIndex
            scanIndex -= 1
        }

        // The scan as it stood once the sender's own name row was taken, the first one going up.
        // A second one counts only directly above it: what stands between two of them is what the
        // author typed ("Jane Smith" over "Vegetarian", an order or a badge), signed below.
        var atOwnName: (row: Int, state: ScanState)?
        var typedBetweenOwnNames = false
        func tookOwnName() {
            // Once and for all, or a page of names over one typed row is read again at each.
            if !typedBetweenOwnNames, let lower = atOwnName?.row {
                typedBetweenOwnNames = lines[(signatureStart + 1)..<lower].contains { !$0.text.isEmpty }
            }
            if !typedBetweenOwnNames { atOwnName = (signatureStart, scanState()) }
        }

        while scanIndex >= scanStart {
            let text = lines[scanIndex].text
            if text.isEmpty {
                guard let previousNonEmptyIndex = previousNonEmptyLineIndex(
                    before: scanIndex,
                    lowerBound: scanStart,
                    in: lines
                ) else {
                    break
                }

                let previousText = lines[previousNonEmptyIndex].text
                guard isContactSignatureLine(previousText) || linkedContactEvidence(in: lines[previousNonEmptyIndex]) != nil ||
                    isSignatureSupportLine(previousText) ||
                    isLikelySignOffLine(previousText) || isSignatureProductList(previousText) ||
                    (isSignatureLicenseLine(previousText, namingJurisdiction: true) && takesLicenseRows()) ||
                    takesBannerLine(previousNonEmptyIndex) || isOwnNameRow(previousNonEmptyIndex) ||
                    takesBracketRow(previousNonEmptyIndex) else {
                    precedingBodyLine = previousText
                    break
                }

                scanIndex = previousNonEmptyIndex
                continue
            }

            if isLikelySignOffLine(text) {
                sawSignOffBeforeSignature = true
                break
            }

            // A city and state with no ZIP between the signature's rows counts as neither a contact
            // nor a support row (`isCityStateRowUnderSignatureRow`). Asked before the contact test,
            // which reads "St." as a street's and then stops at a row with no number.
            if isCityStateRowUnderSignatureRow(scanIndex, in: lines) {
                signatureStart = scanIndex
                scanIndex -= 1
                continue
            }

            // So does a building over its city and ZIP, whose floor the contact test reads the same way.
            if isBuildingRow(scanIndex) {
                signatureStart = scanIndex
                scanIndex -= 1
                continue
            }

            let isOwnName = isOwnNameRow(scanIndex)
            if isOwnName {
                senderEvidence.takeOwnName(at: scanIndex)
                strongSupportLineCount += 1
                if !isTrailingSignatureContactLine(lines[scanIndex]) {
                    signatureSupportLineCount += 1
                    signatureStart = scanIndex
                    scanIndex -= 1
                    tookOwnName()
                    continue
                }
            }

            let linkedContact = linkedContactEvidence(in: lines[scanIndex])
            if isContactSignatureLine(text) || linkedContact != nil {
                guard isTrailingSignatureContactLine(lines[scanIndex]) else {
                    if takesBracketRow(scanIndex) {
                        takeBracketRow()
                        continue
                    }
                    precedingBodyLine = text
                    break
                }
                if holdsOwnAddress(lines[scanIndex], sender: sender) { senderEvidence.holdsOwnAddress = true }
                contactLineCount += 1
                if hasNonEmailContactSignal(text) || linkedContact == true {
                    nonEmailContactLineCount += 1
                }
                if linkedContact == nil, isBareHostContactLine(text) {
                    bareHostContactLineCount += 1
                }
                signatureStart = scanIndex
                scanIndex -= 1
                if isOwnName { tookOwnName() }
                continue
            }

            if isSignatureProductList(text) {
                // Once the name/title has been reached, a product list above it belongs to the body.
                guard contactLineCount > 0, fillerCount < 3, signatureSupportLineCount == 0 else {
                    precedingBodyLine = text
                    break
                }
                fillerCount += 1
                signatureStart = scanIndex
                scanIndex -= 1
                continue
            }

            guard isSignatureSupportLine(text) else {
                // A license row counts as neither a contact nor a support row (`licenseSignOff`).
                // Asked only after the support test, so a license row that is support ("Broker
                // License #0G12345") still counts as one.
                if isSignatureLicenseLine(text, namingJurisdiction: true), takesLicenseRows() {
                    if beforeLicenseRows == nil { beforeLicenseRows = scanState() }
                    signatureStart = scanIndex
                    scanIndex -= 1
                    continue
                }
                if takesBannerLine(scanIndex) {
                    if beforeBannerLines == nil { beforeBannerLines = scanState() }
                    bannerElements.append(lines[scanIndex].element)
                    bannerLinesAreNames = bannerLinesAreNames && readsAsOrganizationName(text)
                    bannerLinesHoldFigure = bannerLinesHoldFigure || text.rangeOfCharacter(from: .decimalDigits) != nil
                    lastBannerLine = scanIndex
                    signatureStart = scanIndex
                    scanIndex -= 1
                    continue
                }
                if takesBracketRow(scanIndex) {
                    takeBracketRow()
                    continue
                }
                precedingBodyLine = text
                break
            }

            if isStrongSignatureSupportLine(text) {
                strongSupportLineCount += 1
            }
            signatureSupportLineCount += 1
            signatureStart = scanIndex
            scanIndex -= 1
        }
        if let before = beforeLicenseRows, case .some(.some(let signOff)) = licenseSignOff,
           !(sawSignOffBeforeSignature && scanIndex == signOff) {
            rewind(to: before)
        }
        // With no sign-off the signature starts at the sender's own name, unless shape alone
        // starts it higher. Rows above the name were taken for their shape, and a banner line
        // among them is none of this signature's.
        if !sawSignOffBeforeSignature, let atOwnName, let topOwnName = senderEvidence.topOwnNameRow, topOwnName <= atOwnName.row,
           signatureStart < atOwnName.row, atOwnName.row < topOfShape ?? Int.max {
            rewind(to: atOwnName.state)
            precedingBodyLine = previousNonEmptyLineIndex(before: atOwnName.row, lowerBound: 0, in: lines).map { lines[$0].text }
            if let first = beforeBannerLines?.scanIndex, first > atOwnName.row {
                lastBannerLine = first
            } else {
                beforeBannerLines = nil
            }
        }
        // Dropping the banner lines ends the scan at the first of them, short of any sign-off, as
        // it ended before banner lines were taken; false where none are left to drop.
        func dropBannerLines() -> Bool {
            guard let before = beforeBannerLines, before.scanIndex > scanIndex else { return false }
            rewind(to: before)
            beforeBannerLines = nil
            return true
        }
        // Banner lines below where the scan now ends (a license rewind may already have gone
        // back past them) stand only under a sign-off outside their container, or under the
        // sender's own name row, which says whose block it is wherever its container starts. A
        // firm's name between the two is the commonest banner line of a signature with no
        // sign-off, and dropping it gave back the name row above it with it. A row with a figure is
        // no firm's name: "Amount Due $450.00" in bold under a business's name is its message.
        func standsUnderOwnName() -> Bool {
            guard !bannerLinesHoldFigure, let lastBannerLine, let ownName = senderEvidence.topOwnNameRow else { return false }
            return ownName < lastBannerLine
        }
        // Or between the author's sign-off and their own address, where every one of them is
        // written as an organization's name: "Regards." over "Jane", the bank's row, its address
        // and jane@example.com in one block (reported 2026-12-23). No row there is the sender's
        // full name, so nothing else says whose bank it is. A banner line taken for its emphasis
        // alone may be a note typed in bold after the closing, and still asks for its container.
        func standsOverOwnAddress() -> Bool {
            sawSignOffBeforeSignature && senderEvidence.holdsOwnAddress && bannerLinesAreNames
        }
        if beforeBannerLines != nil, !standsUnderOwnName(), !standsOverOwnAddress(),
           !(sawSignOffBeforeSignature &&
             sharesContainerWithout(lines[scanIndex].element, bannerElements + [lines[lastContact].element])) {
            _ = dropBannerLines()
        }

        // Judges the range the scan ended with and removes it: false where a test below keeps it.
        func removeSignature() throws -> Bool {
            // A whole-line host corroborates a contact block but never anchors one: a list
            // of filenames whose extensions double as country codes ("main.tf", "Logo.ai")
            // must not read as two contact rows.
            guard contactLineCount >= 2, contactLineCount > bareHostContactLineCount,
                  !isSignatureProductList(lines[signatureStart].text) else { return false }
            // A bracket row is the signature's on the sender's own name above it, so the scan must
            // have got there.
            guard !senderEvidence.awaitsOwnName else { return false }
            // The sender's address is evidence beside a name or title row, not alone.
            let hasStrongSignatureSignal = sawSignOffBeforeSignature || strongSupportLineCount > 0 ||
                (senderEvidence.holdsOwnAddress && signatureSupportLineCount > 0)
            // The container's tail is the signature's only when its rows run unbroken from the
            // sign-off that opens the container down to its last contact row.
            if let containerTail, !(sawSignOffBeforeSignature && scanIndex == containerTail.signOff) { return false }

            if hasRepeatedContactRecords(lines[signatureStart...lastNonEmpty].map {
                (text: $0.text, isContact: isTrailingSignatureContactLine($0))
            }, sender: sender) {
                return false
            }

            if try shouldPreserveContactTable(
                Array(lines[signatureStart...lastNonEmpty]),
                hasStrongSignal: hasStrongSignatureSignal, sender: sender
            ) {
                return false
            }

            let nonEmptyRemovalCount = (signatureStart...lastNonEmpty).filter { !lines[$0].text.isEmpty }.count
            guard nonEmptyRemovalCount >= 3 else { return false }
            if let precedingBodyLine, SignatureSignOffPolicy.isAuthoredLeadInLine(precedingBodyLine) {
                return false
            }
            let hasWeakSinglePersonSignature = signatureSupportLineCount == 1 && nonEmailContactLineCount > 0
            guard hasStrongSignatureSignal || hasWeakSinglePersonSignature else {
                return false
            }

            // Widening the range for metadata must not claim unmarked body media,
            // including images between the contacts and footer or inside a footer line.
            // A container's tail may also hold a wordmark (`isSignatureWordmark`) on a line of its
            // own (`mediaOnLinesOfTheirOwn`); any other media there still keeps the whole signature.
            if tailCount > 0 {
                // An element shared by several lines is asked once for each pair of allowances.
                var checked: [Int: Set<ObjectIdentifier>] = [:]
                for index in signatureStart...lastNonEmpty {
                    let element = lines[index].element
                    let allowsWordmarks = containerTail != nil && index > lastContact
                    // In a container's signature, a logo on a row of its own between the rows is
                    // the signature's too, as `removeSignatureLines` judges it.
                    let isBetweenSignatureRows = containerTail != nil && index > signatureStart && index < lastContact &&
                        lines[index].text.isEmpty &&
                        !lines[signatureStart...lastNonEmpty].contains { $0.element === element && !$0.text.isEmpty }
                    let allowances = (allowsWordmarks ? 1 : 0) + (isBetweenSignatureRows ? 2 : 0)
                    guard checked[allowances, default: []].insert(ObjectIdentifier(element)).inserted else { continue }
                    guard try !containsSignatureTailMedia(
                        element, allowingWordmarks: isBetweenSignatureRows, allowingWordmarksOnTheirOwnLine: allowsWordmarks,
                        linkBound: containerTail?.container
                    ) else { return false }
                }
            }
            var preservedHTML = ""
            if sawSignOffBeforeSignature {
                // The sender's own name alone on its row is the name whatever the contact test
                // reads in it ("Diane Lane").
                if SignatureSignOffPolicy.shouldPreserveNameLine(lines[signatureStart].text),
                   !isContactSignatureLine(lines[signatureStart].text) || sender.isOwnNameAlone(lines[signatureStart].text),
                   linkedContactEvidence(in: lines[signatureStart]) == nil {
                    preservedHTML = "<div>\(escapedHTML(lines[scanIndex].text))<br>\(escapedHTML(lines[signatureStart].text))</div>"
                    // Only hoist onto the closing when the name is actually re-emitted.
                    // An unpaired closing ("Thank you so much!" above "Name | Title") must
                    // stay in the body; claiming it empties a gratitude-only reply and
                    // HTMLCleanupFallback then leaks the uncleaned signature.
                    signatureStart = scanIndex
                }
            }
            // Preserve unmarked media after the signature; only explicit wrappers and
            // signature-owned icons, pixels and small linked logos (`isSignatureOwnedMedia`)
            // own their images.
            return try removeSignatureLines(
                lines, from: signatureStart, through: lastNonEmpty, changing: changing, preserving: preservedHTML,
                allowingWordmarksAfter: containerTail == nil ? nil : lastContact, linkBound: containerTail?.container,
                allowingLogoInLastRow: hasStrongSignatureSignal
            )
        }
        if try removeSignature() { return signatureStart }
        // Banner lines widen the range up to the sign-off, so it holds rows the scan never took
        // before they were read: a picture between the signature's rows (a club's crest over its
        // name, which only a wordmark may be), or the sender's own record over the club's
        // (`hasRepeatedContactRecords`). Where that range is refused, the rows below the banner
        // lines are judged alone, as they were before banner lines were taken: the club's rows
        // below its name went, and with the wider range refused the whole signature stayed
        // (code review of PR 764). A refused range has changed nothing (`removeSignatureLines`
        // refuses before it removes), and the rewind puts back the hoist's `signatureStart`.
        if dropBannerLines(), try removeSignature() { return signatureStart }
        return nil
    }

    private static let signatureRulePattern = try? NSRegularExpression(pattern: "^[-_]{10,}$")

    /// Where a line of ten or more dashes directly under the sender's own name row ends the
    /// message, or nil where none does (reported 2026-12-30: "林小明 | Sandy Lin" over 46 hyphens,
    /// then phones, a site and an address in two languages that the scan would need a rule for
    /// each of). The answer is the name's row, or the line of dashes where the name stands alone
    /// under a sign-off, which keeps its name.
    ///
    /// The name and the line say whose block it is, not that nothing in it was typed, and a
    /// business sets off an order the same way ("Harbor Dental" over a line, then "Order #4821"
    /// and its address). So two rows below the line must be contact rows, and each of the others must
    /// pass `isRowUnderRule`. The name must head neither a form nor a card under a lead-in nor the
    /// first of two people's records, and is looked for no further up than the scan reads. Shared by
    /// the DOM scan and the plain-text scorer.
    ///
    /// HONEST SCOPE: a note of a few words typed below such a signature goes with it where it does
    /// not read as typed ("See attached", a sentence in Chinese).
    static func signatureTopOverRule(
        lastNonEmpty: Int, sender: SignatureSender, text: (Int) -> String, isContact: (Int) -> Bool
    ) -> Int? {
        func rowAbove(_ index: Int, lowerBound: Int = 0) -> Int? {
            stride(from: index - 1, through: lowerBound, by: -1).first { !text($0).isEmpty }
        }
        let scanStart = max(0, lastNonEmpty - trailingSignatureLookback)
        for rule in stride(from: lastNonEmpty - 1, through: scanStart, by: -1)
        where matchesEntireLine(signatureRulePattern, text: text(rule)) {
            guard let name = rowAbove(rule, lowerBound: scanStart), sender.isOwnNameRow(text(name)) else { continue }
            let below = ((rule + 1)...lastNonEmpty).filter { !text($0).isEmpty }
            let contacts = below.filter(isContact)
            guard contacts.count >= 2, contacts.contains(where: { !isBareHostContactLine(text($0)) }),
                  below.allSatisfy({ isContact($0) || isRowUnderRule(text($0)) }),
                  !isUnderNameHeading(name, lowerBound: 0, text: text),
                  !hasRepeatedContactRecords(([name] + below).map { (text: text($0), isContact: isContact($0)) }, sender: sender)
            else { return nil }
            guard let above = rowAbove(name) else { return name }
            if SignatureSignOffPolicy.isAuthoredLeadInLine(text(above)) { return nil }
            return isLikelySignOffLine(text(above)) && sender.isOwnNameAlone(text(name)) ? rule : name
        }
        return nil
    }

    /// An order's or an amount's number, or a time of day.
    private static let signatureForeignFigurePattern = try? NSRegularExpression(pattern: #"#\s?\d|\p{Sc}|\d:\d\d"#)

    /// A house or floor number as Chinese and Japanese write one ("範例街76號").
    private static let signatureHouseNumberPattern = try? NSRegularExpression(pattern: #"\d\s?[號号樓楼]"#)

    /// Whether a row below the line of dashes that is no contact row may be the signature's: not
    /// typed, not in the author's voice, no sign-off, lead-in or postscript. A figure in it must be a
    /// phone's or a link's, or stand in a row with a street word, an address or a house number, and
    /// be no order's number, amount or time ("Order #4821 - 12 Elm Street").
    private static func isRowUnderRule(_ text: String) -> Bool {
        // The plain-text path joins a phone's row and an address's into one, longer than a field.
        let words = text.split(whereSeparator: \.isWhitespace)
        let readsAsTyped = stride(from: 0, to: words.count, by: maximumSignatureFieldWords).contains {
            readsAsTypedText(words[$0..<min($0 + maximumSignatureFieldWords, words.count)].joined(separator: " "))
        }
        guard !readsAsTyped, !isInTheAuthorsVoice(text), !isLikelySignOffLine(text),
              !SignatureSignOffPolicy.isAuthoredLeadInLine(text) || isContactRowLabel(text),
              !LegalDisclaimerPolicy.evidence(for: text).isPostscript else { return false }
        return !SignatureSender.holdsFigureOfItsOwn(text) ||
            ((isContactSignatureLine(text) || matchesPattern(signatureHouseNumberPattern, in: text)) &&
             !matchesPattern(signatureForeignFigurePattern, in: text))
    }

    /// Removes what `signatureTopOverRule` found, with the logo on a line of its own above it.
    private static func removeSignatureUnderOwnName(
        _ lines: [SignatureLine], from top: Int, through lastNonEmpty: Int
    ) throws -> Bool {
        guard try removeSignatureLines(
            lines, from: top, through: lastNonEmpty, changing: true, preserving: "", allowingLogoInLastRow: true
        ) else { return false }
        for line in lines[max(0, top - trailingSignatureLookback)..<top].reversed() {
            guard line.text.isEmpty, !line.element.hasText() else { break }
            let images = try line.element.select("img").array()
            if images.isEmpty { continue }
            let isLogo = images.allSatisfy { image in
                isSignatureOwnedMedia(image) ||
                    (isSignatureLogo(image) && linkTarget(enclosing: image, within: line.element).map(isSiteAddress) == true)
            }
            if isLogo {
                try invalidateSerializedAncestors(of: line.element)
                try line.element.remove()
            }
            break
        }
        return true
    }

    /// What one scan has read off the sender, for the rows it has taken so far.
    private struct SenderScanEvidence {
        /// A contact row holds the sender's own address, as text or as a `mailto:` link.
        var holdsOwnAddress = false
        /// The highest row taken that is the sender's own name.
        var topOwnNameRow: Int?
        /// How many rows were taken on the sender's own name above them (`takesBracketRow`).
        var bracketRows = 0
        /// Such a row was taken and the name row above it has not been reached yet.
        var awaitsOwnName = false

        mutating func takeOwnName(at index: Int) {
            topOwnNameRow = index
            awaitsOwnName = false
        }
    }

    /// Whether the sender's own name row stands above `index`, with nothing between that a
    /// signature would not hold there: rows the caller's scan places by itself (`isPlaced`), and at
    /// most `unplacedRowsLeft` rows it does not, each of them a field. A sign-off between is the
    /// end of the look: a name above it signs something else. Shared by the DOM scan and the
    /// plain-text contact pass, which place rows differently and mean the same thing by this.
    static func reachesOwnNameRow(
        above index: Int, lowerBound: Int, unplacedRowsLeft: Int, sender: SignatureSender,
        text: (Int) -> String, isPlaced: (Int) -> Bool, isField: (Int) -> Bool
    ) -> Bool {
        var unplacedRowsLeft = unplacedRowsLeft
        for above in stride(from: index - 1, through: lowerBound, by: -1) {
            let row = text(above)
            if row.isEmpty { continue }
            if sender.isOwnNameRow(row) { return !isUnderNameHeading(above, lowerBound: 0, text: text) }
            if isLikelySignOffLine(row) { return false }
            if isPlaced(above) { continue }
            guard unplacedRowsLeft > 0, isField(above) else { return false }
            unplacedRowsLeft -= 1
        }
        return false
    }

    /// Whether the nearest row above `index` that has text is the heading of a form's name field.
    /// "Name" over the sender's own name, then "Email" and "Phone" over theirs, is a form the
    /// author filled in, not a signature.
    static func isUnderNameHeading(_ index: Int, lowerBound: Int, text: (Int) -> String) -> Bool {
        for above in stride(from: index - 1, through: lowerBound, by: -1) {
            let row = text(above).trimmingCharacters(in: visibleTextTrimSet)
            if row.isEmpty { continue }
            return ["name", "full name"].contains(
                row.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ":").union(.whitespaces))
            )
        }
        return false
    }

    /// Whether a row no rule places may be a field of the signature the sender's own name heads: a
    /// title, a department, a firm, a contact row's label. Not a sign-off, a postscript, a line
    /// that introduces what follows it (but for a contact label with its colon, "Office:"), typed
    /// text (`readsAsTypedText`) or the author's voice (`isInTheAuthorsVoice`). A row that holds an
    /// address, or a link to a page, is a field only where the address is the sender's own: "Reach
    /// Bob at bob@example.com" is an instruction.
    ///
    /// Never a row with a figure in it. A business's From name heads the details it writes for:
    /// "Harbor Dental" over "Friday, January 5" and "10:30 AM", then its street and phone, and the
    /// appointment went with the signature (code review of the change that added this). So did an
    /// amount due, an order's number, a birth date and an IBAN. A phone or a street row is placed
    /// by its own rule and never asks.
    ///
    /// HONEST SCOPE: details with no figure in them still go, typed or not: "Closed Monday",
    /// "Vegetarian", "Size Large", between the sender's name and the contact rows, and a note of a
    /// few words there ("Office closed Friday."). So does a list of names the author typed that
    /// includes the author's own, directly above two contact rows and under no lead-in ("The team
    /// for the visit" over "Jane Smith", "Bob Jones" and two addresses): no test of one row tells
    /// "Bob Jones" there from a firm's name.
    static func isSenderBracketField(_ text: String, links: [VisibleLineLink], sender: SignatureSender) -> Bool {
        guard text.rangeOfCharacter(from: .decimalDigits) == nil,
              !isLikelySignOffLine(text),
              !SignatureSignOffPolicy.isAuthoredLeadInLine(text) || isContactRowLabel(text),
              !readsAsTypedText(text), !isInTheAuthorsVoice(text),
              !LegalDisclaimerPolicy.evidence(for: text).isPostscript,
              text.range(of: #"^\s*(?:p\.?\s?){2,}s(?:\.|:|\s|$)"#, options: [.regularExpression, .caseInsensitive]) == nil
        else { return false }
        guard links.allSatisfy({ link in
            let target = link.rawTarget.trimmingCharacters(in: .whitespaces)
            return target.isEmpty || isSiteAddress(target) || sender.holdsOwnAddress(inLinkTarget: target)
        }) else { return false }
        return !holdsAddressOrSite(text) || sender.holdsOwnAddress(text)
    }

    /// A contact row's label in a cell or line of its own, colon and all: "Office:", "Email:".
    private static func isContactRowLabel(_ text: String) -> Bool {
        let label = text.trimmingCharacters(in: visibleTextTrimSet)
        return matchesEntireLine(signaturePhoneKnownLabelPattern, text: label) ||
            ["email", "e-mail", "web", "website", "address"].contains(
                label.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ":").union(.whitespaces))
            )
    }

    private static func holdsAddressOrSite(_ text: String) -> Bool {
        containsEmailAddress(text) || matchesPattern(signatureURLPattern, in: text) ||
            text.split(whereSeparator: \.isWhitespace).contains { word in
                let host = word.prefix { $0 != "/" }
                return host.contains(".") && matchesEntireLine(URLPatterns.bareHostLine, text: String(host))
            }
    }

    private static func holdsOwnAddress(_ line: SignatureLine, sender: SignatureSender) -> Bool {
        sender.holdsOwnAddress(line.text) || line.links.contains { sender.holdsOwnAddress(inLinkTarget: $0.rawTarget) }
    }

    /// Where a sign-off's own container ends the message: the sign-off that opens it, and the
    /// last contact row inside it.
    private struct SignOffContainerTail {
        let signOff: Int
        let lastContact: Int
        let container: Element
    }

    /// The tail of a signature that its own container closes (debug package 2026-12-11).
    ///
    /// An Outlook signature is a `<div>` of its own. An insurance broker's opened with
    /// "Sincerely," and the name, then title, license, address and contact rows, then a
    /// bolded notice about premium payments, a 229 × 27 `cid:` wordmark and an italic
    /// "Coverage may not be bound … without written confirmation" disclaimer, and the
    /// quoted reply. The walk up from the last line skips at most three known footer
    /// lines (`isSignatureTailLine`), and the notice is prose, so the whole signature
    /// stayed in the bubble.
    ///
    /// The rest of such a container below its contact rows is the signature's too, when:
    /// the container is an element below the body whose children hold the lines (the
    /// sign-off's line is not the container itself, so one `<div>` of `<br>` lines, where
    /// an author may type on after the signature, never qualifies); the sign-off's line
    /// holds its first visible text node, counting text that sits in the container itself
    /// (Gmail writes a message's first line straight into its `<div dir="ltr">`); it holds
    /// the message's last line; and the caller's scan up from the last contact row reaches
    /// that same sign-off through contact, support, license and product-list rows and blank
    /// lines alone. The tail itself must read
    /// as boilerplate: at most `maximumContainerTailLines` lines, none a postscript or linking
    /// to a page, each either a known footer or license row wherever it sits, a labeled
    /// payment link in the contact rows' block (`isLabeledLinkRow`, the broker's "Bill Pay
    /// Online:" row), or a line in no first-person voice carrying no contact details, not even in a
    /// sentence ("Call me at 818-555-0123 before 5" is refused), in an element
    /// other than the contact rows' block (where text typed after a blank `<br>` is the
    /// author's), that is a known footer line or emphasized throughout by emphasis of its
    /// own, not by a wrapper that also covers the contact rows (the broker's bold notice and
    /// italic disclaimer), each emphasized paragraph reading as English and either a notice's
    /// size (`isNoticeSized`) or fine print (`isFinePrintThroughout`: the real notice runs to
    /// three sentences in 9pt, the disclaimer to two in 8pt), the fine print together at most
    /// `maximumFinePrintTailLength` characters; plain
    /// lines left over must together be a legal disclaimer by
    /// `LegalDisclaimerPolicy`'s run rule, judged as paragraphs. Media in the tail keeps the
    /// signature unless it is a wordmark on a line of its own.
    ///
    /// The cheap structural tests run first: most messages end in no signature at all, and
    /// leave at the search for a sign-off.
    ///
    /// HONEST SCOPE: an author who types a few emphasized English lines below the signature
    /// inside the signature's own `<div>` loses them too, when each is one short sentence with
    /// no first person, question, contact detail or page link ("Please sign and return the
    /// attached forms before the 15th." in bold goes with the notice), or longer ones of up to
    /// `maximumFinePrintTailLength` characters together
    /// set in fine print (Outlook carries a run's size into the paragraph typed after it, so a
    /// note typed on from the end of a 9pt signature is 9pt too), and a wordmark in a
    /// paragraph of its own below the tail's last text stays (removal ends at the message's
    /// last line of text).
    /// A reply quotes the original through the same cleanup
    /// (`MimeBuilder.prepareOriginalHTMLForQuote`), so the quoted history loses the tail as it
    /// already lost the signature.
    private static func signOffContainerTail(
        in lines: [SignatureLine], lastNonEmpty: Int, body: Element
    ) throws -> SignOffContainerTail? {
        guard let opening = signOffOpening(in: lines, lastNonEmpty: lastNonEmpty, body: body) else { return nil }
        let signOff = opening.signOff
        let container = opening.container

        guard let lastContact = stride(from: lastNonEmpty - 1, through: signOff + 1, by: -1).first(where: {
            !lines[$0].text.isEmpty && isTrailingSignatureContactLine(lines[$0])
        }) else { return nil }
        let contactElement = lines[lastContact].element

        let tail = ((lastContact + 1)...lastNonEmpty).filter { !lines[$0].text.isEmpty }
        guard tail.count <= maximumContainerTailLines else { return nil }
        // Plain lines that may be a legal disclaimer, judged together after the loop; a new
        // element or a blank line (`<br><br>`) starts a new paragraph (the empty string), and
        // within one `LegalDisclaimerPolicy.paragraphTexts` splits them by its own rule.
        var disclaimerLines: [String] = []
        var lastDisclaimerLine: (index: Int, element: Element)?
        // Emphasized lines by element (a paragraph), with the element their emphasis was read
        // below, asked to read as English and to be a notice's size or fine print after the loop.
        var emphasizedParagraphs: [(element: Element, bound: Element, text: String)] = []
        for index in tail {
            let line = lines[index]
            let evidence = LegalDisclaimerPolicy.evidence(for: line.text)
            // "P.P.S." too, which the policy's pattern does not read as a postscript.
            guard !evidence.isPostscript,
                  line.text.range(of: #"^\s*(?:p\.?\s?){2,}s(?:\.|:|\s|$)"#, options: [.regularExpression, .caseInsensitive]) == nil
            else { return nil }
            // A link to a page is the author's ("Review and sign the renewal" linking to an e-sign
            // page), inside the line or wrapping its whole block (`<a href=…><p>…</p></a>`).
            // A bookmark (`<a name="_Hlk…">`, as Word pastes) links nowhere.
            guard line.links.allSatisfy({ $0.rawTarget.trimmingCharacters(in: .whitespaces).isEmpty || isSiteAddress($0.rawTarget) }),
                  linkTarget(enclosing: line.element, within: container).map(isSiteAddress) ?? true
            else { return nil }
            // A known footer or license row is the signature's wherever it sits, the contact
            // rows' block included, as the walk up from the last line takes it
            // (`isSignatureTailLine`; "Licensed in ME & NH – NPN 1234567" is no "me").
            if isSignatureTailLine(line.text, inSignatureContainer: true) { continue }
            // A line in the first person singular or asking a question ("I'm out Dec 24 to Jan
            // 2.", "Pay me back: venmo.com") is the author's: a business's notice speaks as "we".
            guard !isInTheAuthorsVoice(line.text) else { return nil }
            // A labeled payment row in the contact block ("Bill Pay Online: pay.example.com").
            if line.element === contactElement, isLabeledLinkRow(line.text) { continue }
            // `isContactSignatureLine` takes a phone number only as a whole row; one inside a
            // sentence ("Call me at 818-555-0123 before 5") is the author's instruction too.
            guard !isContactSignatureLine(line.text), linkedContactEvidence(in: line) == nil,
                  !containsPhoneNumberRun(line.text), line.element !== contactElement else { return nil }
            // Emphasis counts only below the element the line shares with the contact rows: a
            // `<b>` around the whole signature says nothing about a line typed under it. The voice
            // test above knows English alone, so an emphasized line must read as English
            // (`readsAsEnglish`); a note in another language ("Je serai absent jusqu'au 5
            // janvier.") is the author's.
            let emphasisBound = commonAncestor(line.element, contactElement) ?? container
            if isEmphasizedThroughout(line.element, below: emphasisBound) {
                // A sign-off phrase ("Thanks,") says nothing for the author to lose.
                guard !isLikelySignOffLine(line.text) else { continue }
                if let last = emphasizedParagraphs.last, last.element === line.element {
                    emphasizedParagraphs[emphasizedParagraphs.count - 1].text += " " + line.text
                } else {
                    emphasizedParagraphs.append((line.element, emphasisBound, line.text))
                }
                continue
            }
            if let last = lastDisclaimerLine,
               last.element !== line.element || ((last.index + 1)..<index).contains(where: { lines[$0].text.isEmpty }) {
                disclaimerLines.append("")
            }
            disclaimerLines.append(line.text)
            lastDisclaimerLine = (index, line.element)
        }
        // An emphasized paragraph longer than a notice must be fine print, set smaller than the
        // message's own text (the broker's three-sentence notice in 9pt and its two-sentence
        // disclaimer in 8pt; debug package 2026-12-12), and a tail's such paragraphs together
        // run to no more than `maximumFinePrintTailLength`: fine print says nothing of who
        // typed it, so what an author typing on in the signature's size can lose has a limit,
        // counted over the whole tail (a note may be typed as several paragraphs). The
        // message's opening is read once, at the first paragraph that needs it: most tails are
        // a notice's size.
        var openingSize: DeclaredFontSize??
        func messageOpeningSize() -> DeclaredFontSize? {
            if openingSize == nil {
                openingSize = .some(firstVisibleTextNode(in: body).flatMap { declaredFontSize(enclosing: $0) })
            }
            return openingSize ?? nil
        }
        var finePrintLength = 0
        for paragraph in emphasizedParagraphs {
            guard readsAsEnglish(paragraph.text) else { return nil }
            if isNoticeSized(paragraph.text) { continue }
            finePrintLength += paragraph.text.count
            guard finePrintLength <= maximumFinePrintTailLength,
                  isFinePrintThroughout(paragraph.element, below: paragraph.bound, smallerThan: messageOpeningSize())
            else { return nil }
        }
        // The rest must be a disclaimer by `LegalDisclaimerPolicy`'s own run rule: each
        // paragraph part of one, the first able to open one, and together naming enough clauses.
        // One line naming two clauses ("This is confidential, please delete this message after
        // you review the numbers."), or one ending a sentence above a disclaimer in the same
        // `<p>` ("Please keep this confidential.<br>If you are not the intended recipient…"),
        // is the author's.
        let disclaimerParagraphs = LegalDisclaimerPolicy.paragraphTexts(in: disclaimerLines)
        if !disclaimerParagraphs.isEmpty {
            let evidence = disclaimerParagraphs.map { LegalDisclaimerPolicy.evidence(for: $0) }
            guard evidence[0].opensDisclaimer, evidence.allSatisfy(\.belongsToDisclaimer),
                  LegalDisclaimerPolicy.isDisclaimer(disclaimerParagraphs.joined(separator: " "))
            else { return nil }
        }
        return SignOffContainerTail(signOff: signOff, lastContact: lastContact, container: container)
    }

    /// First person singular, or a question (ASCII or full-width question mark). "I" is a
    /// capital and "me" lowercase or capitalized, never all capitals: "ME" is Maine's code;
    /// "my", "mine" and "myself" in any case.
    static func isInTheAuthorsVoice(_ text: String) -> Bool {
        text.contains("?") || text.contains("\u{FF1F}") ||
            text.range(of: #"(?<![\p{L}\p{N}_'’ʼ])(?:I|I['’ʼ](?:m|ll|ve|d)|[Mm]e|(?i:my|mine|myself))(?![\p{L}\p{N}_'’ʼ])"#,
                       options: .regularExpression) != nil
    }

    /// A notice is short: at most one sentence (under a heading, as in "***Changes in premium
    /// payments…*** Effective immediately, … when premiums are due.") and 200 characters. A bold
    /// paragraph of several sentences is the author's, as the line cap alone would not say: one
    /// `<p>` is one line however long, unless it is fine print (`isFinePrintThroughout`) within
    /// the tail's `maximumFinePrintTailLength`.
    private static func isNoticeSized(_ text: String) -> Bool {
        guard text.count <= 200 else { return false }
        let characters = Array(text)
        let sentenceEnds = characters.indices.filter { index in
            (characters[index] == "." || characters[index] == "!") &&
                (index + 1 == characters.count || characters[index + 1].isWhitespace)
        }.count
        return sentenceEnds <= 1
    }

    /// Fine print: every visible text node in `element` is set small
    /// (`DeclaredFontSize.isFinePrint`) by a size declared at or below `element` or in an
    /// ancestor short of `bound`, and in less than `ceiling`, the size the message's opening is
    /// set in, where an inline size declares it. The nearest element that sets a size decides
    /// it, and a size this does not read (`DeclaredFontSize.unread`) is not fine print, nor is
    /// anything under an unread ceiling. A business's notice and disclaimer under a signature
    /// are set smaller than the text a person types; the ceiling keeps a long bold paragraph
    /// below the signature of a sender whose opening carries a size that small inline. Hidden
    /// and unrendered text is passed over. One top-down walk of `element`, after one climb from
    /// it to `bound`.
    ///
    /// HONEST SCOPE: sizes are read from inline styles and tags alone, never a stylesheet. A
    /// class that sets a larger size inside a fine-print span is not seen, and the ceiling does
    /// not see a size the message sets in its stylesheet (Outlook's `p.MsoNormal`): an Outlook
    /// sender who writes in 9pt that way and types a long bold note on from the end of a 9pt
    /// signature (Outlook carries a run's size into the paragraph typed after it) loses the
    /// note. `<small>`, `<sub>` and `<sup>` are read as the size around them, which they only
    /// make smaller. A first line set small (a gateway's "[EXTERNAL]" tag) or in a size this
    /// does not read sets the ceiling, and the signature then stays whole.
    private static func isFinePrintThroughout(
        _ element: Element, below bound: Element, smallerThan ceiling: DeclaredFontSize?
    ) -> Bool {
        var ceilingPoints: Double?
        if let ceiling {
            guard let points = ceiling.inPoints else { return false }
            ceilingPoints = points
        }
        var inherited: DeclaredFontSize?
        var ancestor = element.parent()
        while inherited == nil, let candidate = ancestor, candidate !== bound {
            inherited = DeclaredFontSize(of: candidate)
            ancestor = candidate.parent()
        }

        var sawVisibleText = false
        func walk(_ node: Element, _ outer: DeclaredFontSize?) -> Bool {
            guard !isHiddenOrUnrendered(node) else { return true }
            let size = DeclaredFontSize(of: node) ?? outer
            for child in node.getChildNodes() {
                if let text = child as? TextNode {
                    guard !text.text().trimmingCharacters(in: visibleTextTrimSet).isEmpty else { continue }
                    sawVisibleText = true
                    guard let size, size.isFinePrint, let points = size.inPoints,
                          ceilingPoints.map({ points < $0 }) ?? true else { return false }
                } else if let childElement = child as? Element, !walk(childElement, size) {
                    return false
                }
            }
            return true
        }
        return walk(element, inherited) && sawVisibleText
    }

    /// The size the nearest element around `node` sets, up to the document; nil where none
    /// sets one.
    private static func declaredFontSize(enclosing node: Node) -> DeclaredFontSize? {
        var current = node.parent() as? Element
        while let element = current {
            if let size = DeclaredFontSize(of: element) { return size }
            current = element.parent()
        }
        return nil
    }

    /// A font size one element sets: an inline `font-size` in `pt` or `px`, or `unread`: a
    /// `font-size` in any other unit or keyword (`em`, `%`, `small`, `inherit`), a `font`
    /// shorthand, a size given a priority (`!important`, which CSS also lets a sender write
    /// `! important`, and which a later declaration does not override), an `all` (which resets
    /// the size without naming it), a style this cannot split into declarations as a browser
    /// does (a CSS comment or an escape, which can hide a property's name, or a `;` inside
    /// quotes or parentheses, which ends no declaration), or a tag that sets a size
    /// (`<font size>`, `<big>`, a heading). A later declaration wins, as in CSS, and the inline
    /// style decides before the tag. Where this and a browser could differ the answer is
    /// `unread`, which is never fine print (PR 747's reviews, 2026-12-12).
    private enum DeclaredFontSize {
        case points(Double)
        case pixels(Double)
        case unread

        /// Fine print by the habit of the composers that write the unit. Outlook and Word write
        /// points, and the text a person types there is usually 10pt or more (Outlook's 11pt and 12pt),
        /// so 9pt is fine print: the broker's notice is 9pt and its disclaimer 8pt. Apple Mail
        /// and web composers write pixels, and Apple Mail's own text is 12px (Gmail's 13px), so
        /// fine print there is under 12px, though 12px is 9pt.
        var isFinePrint: Bool {
            switch self {
            case .points(let points): return points <= 9
            case .pixels(let pixels): return pixels < 12
            case .unread: return false
            }
        }

        /// The size in points, a pixel being three quarters of one; nil where unread.
        var inPoints: Double? {
            switch self {
            case .points(let points): return points
            case .pixels(let pixels): return pixels * 0.75
            case .unread: return nil
            }
        }

        /// What `element` sets itself; nil where it sets no size.
        init?(of element: Element) {
            let style = ((try? element.attr("style")) ?? "").lowercased()
            let declarations = style.split(separator: ";")
            guard !style.contains("/*"), !style.contains("\\"),
                  declarations.allSatisfy(Self.closesItsQuotesAndParentheses) else {
                self = .unread
                return
            }
            var declared: DeclaredFontSize?
            for declaration in declarations {
                // A declaration with nothing before its colon (":font-size:9pt") is none, and a
                // browser drops it: the empty property is kept so it is not read as the value's.
                let parts = declaration.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let property = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                if property == "all" {
                    self = .unread
                    return
                }
                guard property == "font-size" || property == "font" else { continue }
                let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if value.contains("!") {
                    self = .unread
                    return
                }
                declared = property == "font" ? .unread : Self.size(in: value) ?? .unread
            }
            if let declared {
                self = declared
                return
            }
            let tag = element.tagNameNormal()
            guard tag == "big" || ["h1", "h2", "h3", "h4", "h5", "h6"].contains(tag) ||
                    (tag == "font" && element.hasAttr("size")) else { return nil }
            self = .unread
        }

        /// "9pt", "9.0pt" or "11px"; nil for anything else, "9.pt" among it: CSS wants a digit
        /// after the dot, and a browser drops the declaration.
        private static func size(in value: String) -> DeclaredFontSize? {
            guard value.range(of: #"^(?:\d+(?:\.\d+)?|\.\d+)(?:pt|px)$"#, options: .regularExpression) != nil,
                  let number = Double(value.dropLast(2)) else { return nil }
            return value.hasSuffix("px") ? .pixels(number) : .points(number)
        }

        /// Whether one `;`-separated piece of a style closes each quote and parenthesis it
        /// opens. One that does not was cut inside a string or a function
        /// (`font-family:'a;font-size:9pt;b'`), where the `;` ends no declaration and what
        /// follows it is no declaration of its own. Outlook's quoted families
        /// (`font-family:"Century Gothic",sans-serif`) close theirs.
        private static func closesItsQuotesAndParentheses(_ declaration: Substring) -> Bool {
            var doubleQuotes = 0
            var singleQuotes = 0
            var depth = 0
            for character in declaration {
                switch character {
                case "\"": doubleQuotes += 1
                case "'": singleQuotes += 1
                case "(": depth += 1
                case ")": depth -= 1
                default: break
                }
            }
            return doubleQuotes.isMultiple(of: 2) && singleQuotes.isMultiple(of: 2) && depth == 0
        }
    }

    /// English function words make up a quarter of a paragraph's words, two distinct ones at
    /// least: the broker's notice ("… payments to our customers, … we will no longer contact
    /// our customers when premiums are due") and its disclaimer ("Coverage may not be bound or
    /// changed …") are a third or more. Words other languages share ("a", "in", "no", "as",
    /// "do", "is", "we", "on", "for", "under", "all", "was") are left out, so "No estaré en la
    /// oficina hasta el 5 de enero." has none and a Danish note ("… kontakt kontoret for
    /// hjælp.") too few.
    private static func readsAsEnglish(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" }).map(String.init)
        let english = words.filter(englishFunctionWords.contains)
        return Set(english).count >= 2 && english.count * 4 >= words.count
    }

    private static let englishFunctionWords: Set<String> = [
        "about", "after", "and", "any", "are", "at", "be", "been", "before", "by", "can",
        "could", "does", "from", "have", "if", "into", "it", "its", "may", "more", "must",
        "not", "now", "of", "only", "or", "our", "please", "should", "than", "thank", "thanks",
        "that", "the", "their", "there", "they", "this", "to", "us", "were", "when", "which",
        "who", "will", "with", "would", "you", "your",
    ]

    /// Seven or more digits joined by spaces, dots, hyphens and dashes (Unicode's too, as
    /// text substitution writes them), slashes or parentheses that are not a date ("Effective 2026-12-11" is a notice's, "818-555-0123" is a phone number).
    private static func containsPhoneNumberRun(_ text: String) -> Bool {
        guard let pattern = phoneNumberRunPattern else { return true }
        let range = NSRange(location: 0, length: text.utf16.count)
        return pattern.matches(in: text, range: range).contains { match in
            guard let run = Range(match.range, in: text) else { return true }
            return String(text[run]).range(
                of: #"^(?:\d{4}[-./]\d{1,2}[-./]\d{1,2}|\d{1,2}[-./]\d{1,2}[-./]\d{2,4})$"#, options: .regularExpression
            ) == nil
        }
    }

    private static let phoneNumberRunPattern = try? NSRegularExpression(pattern: #"\d(?:[\s()./\x{2010}-\x{2015}\x{2212}-]*\d){6,}"#)

    /// The nearest sign-off that opens a container holding the message's last line, with a
    /// contact row below it: an element below the body, not the sign-off's own line and not
    /// holding the message's first visible text, whose first visible text is the sign-off's
    /// (`opensWith`). A sign-off phrase in a tail ("Thank
    /// you!" above a disclaimer) opens nothing, or nothing with contact rows, and is passed over.
    private static func signOffOpening(
        in lines: [SignatureLine], lastNonEmpty: Int, body: Element
    ) -> (signOff: Int, container: Element)? {
        let lowerBound = max(0, lastNonEmpty - trailingSignatureLookback)
        // Found at the first sign-off candidate, so a message with none walks nothing.
        var messageOpening: TextNode??
        func holdsMessageOpening(_ container: Element) -> Bool {
            if messageOpening == nil { messageOpening = .some(firstVisibleTextNode(in: body)) }
            var current = messageOpening??.parent() as? Element
            while let element = current {
                if element === container { return true }
                current = element.parent()
            }
            return false
        }
        // The last trailing contact row, found once, at the first candidate that needs it.
        var lastContactIndex: Int??
        func lastTrailingContact() -> Int {
            if lastContactIndex == nil {
                lastContactIndex = .some(stride(from: lastNonEmpty, through: lowerBound, by: -1).first(where: {
                    !lines[$0].text.isEmpty && isTrailingSignatureContactLine(lines[$0])
                }))
            }
            return (lastContactIndex ?? nil) ?? -1
        }
        for index in stride(from: lastNonEmpty - 1, through: lowerBound, by: -1) where isLikelySignOffLine(lines[index].text) {
            guard let candidate = commonAncestor(lines[index].element, lines[lastNonEmpty].element),
                  candidate !== body, candidate.tagNameNormal() != "body",
                  // A wrapper around the whole message (Outlook's `div.WordSection1` round a reply
                  // that opens "Thanks!") is no signature's own container.
                  !holdsMessageOpening(candidate),
                  lines[index].element !== candidate,
                  opensWith(lines[index], candidate),
                  // A sign-off below every contact row ("Thank you!" opening a nested
                  // `<div>` of notices) is no signature's; keep looking above it.
                  index < lastTrailingContact() else { continue }
            return (index, candidate)
        }
        return nil
    }

    private static let labeledLinkRowWords: Set<String> = ["pay", "payment", "payments", "bill", "billing", "portal"]

    /// The most non-empty lines a signature container's tail may hold below its contact rows
    /// (the broker's bill-pay row, the notice's two lines and the disclaimer are four).
    private static let maximumContainerTailLines = 5

    /// The most characters a tail's emphasized paragraphs past a notice's size may run to
    /// together and still go as fine print (`isFinePrintThroughout`). The broker's notice is
    /// about 320 with its heading and its disclaimer 270 (debug package 2026-12-12), 590 in
    /// all; a third as much again leaves room for another wording. Without it fine print of any
    /// length went with the signature, an author's whole note typed on in the signature's size
    /// among it, and a limit on each paragraph alone let a note of several paragraphs go
    /// (PR 747's reviews, 2026-12-12); a longer tail keeps the signature whole, as before.
    private static let maximumFinePrintTailLength = 800

    /// A few words of a payment label and a site's address and nothing else ("Bill Pay Online:
    /// pay.example.com"): a row of the signature's own in the contact rows' block, where a
    /// sentence typed after a blank `<br>` is the author's. The label must name where a
    /// business takes payment (`labeledLinkRowWords`), so "Agenda: https://…" and "Online:
    /// https://zoom.us/j/…" stay the author's.
    private static func isLabeledLinkRow(_ text: String) -> Bool {
        guard let colon = text.firstIndex(of: ":") else { return false }
        let words = text[..<colon].split(whereSeparator: \.isWhitespace)
        guard (1...4).contains(words.count), words.allSatisfy({ $0.allSatisfy(\.isLetter) }),
              words.contains(where: { labeledLinkRowWords.contains($0.lowercased()) }) else { return false }
        return isSiteAddress(text[text.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A site's address, with or without its scheme, never a page on it: "Payment link:
    /// https://pay.example.com/inv/4512" is an invoice the author is sending.
    private static func isSiteAddress(_ value: String) -> Bool {
        var host = value.replacingOccurrences(of: #"^https?://"#, with: "", options: [.regularExpression, .caseInsensitive])
        if host.hasSuffix("/") { host.removeLast() }
        return !host.contains("/") && !host.contains("?") && matchesEntireLine(URLPatterns.bareHostLine, text: host)
    }

    /// Whether the sign-off's line holds `container`'s first visible text, compared by text
    /// node: an earlier line that reads the same ("Thanks," above the reply) is not it.
    private static func opensWith(_ signOff: SignatureLine, _ container: Element) -> Bool {
        guard let first = firstVisibleTextNode(in: container) else { return false }
        guard let start = signOff.startTextNode else {
            return firstVisibleTextNode(in: signOff.element) === first
        }
        return start === first
    }

    /// Whitespace, the no-break space, and the zero-width and format characters an editor
    /// can leave, a byte-order mark among them.
    private static let visibleTextTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{00A0}"))
        .union(.controlCharacters)
        .union(CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}"))

    /// The first text node in document order with visible text, passing over hidden and
    /// unrendered elements as the line model does (`isHiddenOrUnrendered`); one walk of `element`.
    private static func firstVisibleTextNode(in element: Element) -> TextNode? {
        for node in element.getChildNodes() {
            if let text = node as? TextNode {
                if !text.text().trimmingCharacters(in: visibleTextTrimSet).isEmpty { return text }
            } else if let child = node as? Element, !isHiddenOrUnrendered(child),
                      let found = firstVisibleTextNode(in: child) {
                return found
            }
        }
        return nil
    }

    /// Whether every visible text node in `element` is bold or italic, by tag or by inline
    /// style, set at or below `element` or in an ancestor short of `bound`. The nearest element
    /// that decides weight decides it, and likewise slant, each on its own: a
    /// `<span style="font-weight:normal">` inside a `<b>` reads as plain, and inside an `<i>`
    /// still as italic. An element's inline style decides before its tag
    /// (`<b style="font-weight:normal">`, Google Docs' paste wrapper, is plain). Hidden and
    /// unrendered text is passed over. One top-down walk of `element`, after one climb from
    /// it to `bound`.
    private static func isEmphasizedThroughout(_ element: Element, below bound: Element) -> Bool {
        var inherited = Emphasis()
        var hiddenAbove = false
        var ancestor = element.parent()
        while let candidate = ancestor, candidate !== bound {
            inherited = inherited.inheriting(from: candidate)
            hiddenAbove = hiddenAbove || isHiddenOrUnrendered(candidate)
            ancestor = candidate.parent()
        }
        guard !hiddenAbove else { return false }

        var sawVisibleText = false
        func walk(_ node: Element, _ outer: Emphasis) -> Bool {
            guard !isHiddenOrUnrendered(node) else { return true }
            let own = Emphasis(of: node)
            let state = Emphasis(weight: own.weight ?? outer.weight, slant: own.slant ?? outer.slant)
            for child in node.getChildNodes() {
                if let text = child as? TextNode {
                    guard !text.text().trimmingCharacters(in: visibleTextTrimSet).isEmpty else { continue }
                    sawVisibleText = true
                    guard state.weight == true || state.slant == true else { return false }
                } else if let childElement = child as? Element, !walk(childElement, state) {
                    return false
                }
            }
            return true
        }
        return walk(element, inherited) && sawVisibleText
    }

    /// What one element says of bold (`weight`) and italic (`slant`); nil where it says nothing.
    private struct Emphasis {
        var weight: Bool?
        var slant: Bool?

        init(weight: Bool? = nil, slant: Bool? = nil) {
            self.weight = weight
            self.slant = slant
        }

        /// The inline style's declarations in order, a later one winning as in CSS (the `font`
        /// shorthand sets both, to normal where it names neither); the tag only where the style
        /// says nothing. `!important` is not weighed.
        init(of element: Element) {
            let style = ((try? element.attr("style")) ?? "").lowercased()
            // `inherit` and `unset` hand the property to the parent, over the tag's own
            // ("<b style=\"font-weight:inherit\">" is plain under a plain parent); `revert`
            // goes back to the tag's.
            var weightFromParent = false
            var slantFromParent = false
            for declaration in style.split(separator: ";") {
                let parts = declaration.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let property = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                var words = parts[1].replacingOccurrences(of: "!important", with: "")
                    .split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
                if words.count == 1, ["inherit", "unset", "revert", "revert-layer"].contains(words[0]) {
                    let fromParent = words[0] == "inherit" || words[0] == "unset"
                    if property == "font-weight" || property == "font" {
                        weight = nil
                        weightFromParent = fromParent
                    }
                    if property == "font-style" || property == "font" {
                        slant = nil
                        slantFromParent = fromParent
                    }
                    continue
                }
                // The shorthand names its weight and style before the size; the family after it
                // ("font: 12px Boldini") is no weight. A system font ("font: caption") sets both to
                // normal; with neither a size nor a system font the shorthand is invalid, and a
                // browser drops it.
                if property == "font" {
                    if words.count == 1, ["caption", "icon", "menu", "message-box", "small-caption", "status-bar"].contains(words[0]) {
                        words = []
                    } else {
                        guard let size = words.firstIndex(where: Self.isFontSizeToken) else { continue }
                        words = Array(words[..<size])
                    }
                }
                let isBold = words.contains { ["bold", "bolder", "600", "700", "800", "900"].contains($0) }
                let isSlanted = words.contains { $0 == "italic" || $0 == "oblique" }
                switch property {
                case "font-weight":
                    weight = isBold
                    weightFromParent = false
                case "font-style":
                    slant = isSlanted
                    slantFromParent = false
                case "font":
                    weight = isBold
                    slant = isSlanted
                    weightFromParent = false
                    slantFromParent = false
                default: continue
                }
            }
            let tag = element.tagNameNormal()
            if weight == nil, !weightFromParent, ["b", "strong"].contains(tag) { weight = true }
            if slant == nil, !slantFromParent, ["i", "em"].contains(tag) { slant = true }
        }

        private static func isFontSizeToken(_ token: String) -> Bool {
            if ["var(", "calc(", "clamp(", "min(", "max(", "env("].contains(where: token.hasPrefix) { return true }
            // A size may carry a line height after a slash ("small/1.4", "12px/1.5").
            let size = token.split(separator: "/", maxSplits: 1).first.map(String.init) ?? token
            return size == "0" ||
                size.range(of: #"^[\d.]+(?:px|pt|em|rem|ex|ch|%|vw|vh|vmin|vmax|vi|vb|lh|rlh|cap|ic|cm|mm|q|in|pc)$"#,
                           options: .regularExpression) != nil ||
                ["xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large", "smaller", "larger"].contains(size)
        }

        /// This, with what an ancestor above says filling what nothing nearer decided.
        func inheriting(from ancestor: Element) -> Emphasis {
            guard weight == nil || slant == nil else { return self }
            let outer = Emphasis(of: ancestor)
            return Emphasis(weight: weight ?? outer.weight, slant: slant ?? outer.slant)
        }
    }

    /// Text no reader sees: `<style>`, `<script>`, `<title>`, `<template>`, `<head>` or an
    /// element `isHiddenFromVisibleText` hides.
    private static func isHiddenOrUnrendered(_ element: Element) -> Bool {
        ["style", "script", "title", "template", "head"].contains(element.tagNameNormal()) ||
            isHiddenFromVisibleText(element)
    }

    private static func commonAncestor(_ first: Element, _ second: Element) -> Element? {
        var ancestors = Set<ObjectIdentifier>()
        var current: Element? = first
        while let element = current {
            ancestors.insert(ObjectIdentifier(element))
            current = element.parent()
        }
        current = second
        while let element = current {
            if ancestors.contains(ObjectIdentifier(element)) { return element }
            current = element.parent()
        }
        return nil
    }

    /// Consecutive name/title/company lines share one record until contact details complete it.
    /// The sender's own name is a name here whatever its shape: "Jane Smith, PMP" is a row the
    /// scan takes on the sender's word, and a stranger to this guard it let a list of two people
    /// that it heads count as one record and go.
    static func hasRepeatedContactRecords(
        _ lines: [(text: String, isContact: Bool)], sender: SignatureSender
    ) -> Bool {
        var hasPendingName = false
        var completedRecords = 0
        for line in lines {
            if line.isContact {
                if hasPendingName {
                    completedRecords += 1
                    if completedRecords > 1 { return true }
                    hasPendingName = false
                }
            } else if isStrongSignatureSupportLine(line.text) ||
                        isSignaturePersonNameLine(line.text) || sender.isOwnNameRow(line.text) {
                hasPendingName = true
            }
        }
        return false
    }

    /// Column headings and repeated person records distinguish directories from signatures.
    private static func shouldPreserveContactTable(
        _ lines: [SignatureLine], hasStrongSignal: Bool, sender: SignatureSender
    ) throws -> Bool {
        var tables: [Element] = []
        var seenTables = Set<ObjectIdentifier>()
        var cells = Set<ObjectIdentifier>()
        for line in lines where !line.text.isEmpty {
            let element = (line.startTextNode?.parent() as? Element) ?? line.element
            if let table = signatureAncestor(of: element, tags: ["table"]),
               seenTables.insert(ObjectIdentifier(table)).inserted {
                tables.append(table)
            }
            if let cell = signatureAncestor(of: element, tags: ["td", "th"]) {
                cells.insert(ObjectIdentifier(cell))
            }
        }
        // A name, email, and phone in separate columns are insufficient evidence on their own.
        if !hasStrongSignal, cells.count > 1 { return true }

        let fieldHeadings: Set<String> = ["name", "full name", "role", "title", "email", "e-mail", "phone", "telephone"]
        for table in tables {
            var personRows = 0
            for row in try table.select("tr").array() {
                guard signatureAncestor(of: row, tags: ["table"]) === table else { continue }
                let rowCells = row.children().array().filter { ["td", "th"].contains($0.tagNameNormal()) }
                if rowCells.contains(where: { $0.tagNameNormal() == "th" }) { return true }
                // Contact records may use block children instead of BRs, including
                // an unwrapped name before those blocks inside the same cell.
                let cellLines = rowCells.map { inlineHeaderLines(in: $0, splitBlockLines: true) }
                let texts = cellLines.map { lines in
                    lines.map(\.text).joined(separator: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if texts.filter({ fieldHeadings.contains($0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ":"))) }).count >= 2 {
                    return true
                }
                // Also include direct cell names that the signature scan may not project.
                if hasRepeatedContactRecords(cellLines.joined().map {
                    (text: $0.text, isContact: isTrailingSignatureContactLine($0.text) ||
                        linkedContactEvidence(links: $0.links, nonLinkText: $0.nonLinkText) != nil)
                }, sender: sender) { return true }
                // Explicit contact labels such as "Email" and "Telephone" are not person names.
                let nameCandidates = zip(texts, cellLines).compactMap { text, lines in
                    lines.contains(where: { linkedContactEvidence(links: $0.links, nonLinkText: $0.nonLinkText) != nil }) ? nil : text
                } + cellLines.joined().filter {
                    linkedContactEvidence(links: $0.links, nonLinkText: $0.nonLinkText) == nil
                }.map(\.text)
                if nameCandidates.contains(where: isSignaturePersonNameLine),
                   texts.contains(where: isContactSignatureLine) || cellLines.joined().contains(where: {
                       linkedContactEvidence(links: $0.links, nonLinkText: $0.nonLinkText) != nil
                   }) {
                    personRows += 1
                    if personRows > 1 { return true }
                }
            }
        }
        return false
    }

    private static func signatureAncestor(of element: Element, tags: Set<String>) -> Element? {
        var current: Element? = element
        while let ancestor = current {
            if tags.contains(ancestor.tagNameNormal()) { return ancestor }
            current = ancestor.parent()
        }
        return nil
    }

    /// Trim within a shared block; only remove whole rows when no authored prefix shares that row.
    /// False where it refuses the range, before it changes anything; true once it is removed.
    /// `allowingLogoInLastRow` lets the element of the last row end in the signature's logo
    /// (`isSignatureLogo`) on a line of its own: the caller passes it for a strong signature alone,
    /// one under a sign-off or with a title.
    private static func removeSignatureLines(
        _ lines: [SignatureLine], from start: Int, through end: Int, changing: Bool, preserving html: String,
        allowingWordmarksAfter tailStart: Int? = nil, linkBound: Element? = nil, allowingLogoInLastRow: Bool = false
    ) throws -> Bool {
        let first = lines[start]
        // Text embedded in a diagram is part of the media, not a safe signature boundary.
        if let parent = first.startTextNode?.parent() as? Element,
           signatureAncestor(of: parent, tags: ["svg", "video", "audio", "object", "iframe", "canvas"]) != nil {
            return false
        }
        // A CID link or background on the boundary's ancestor owns content too.
        var parent = first.startTextNode?.parent() as? Element
        while let element = parent {
            if hasSignatureMediaAttributes(element) { return false }
            if element === first.element { break }
            parent = element.parent()
        }
        // Sub-line truncation must preserve the same unmarked trailing media as whole-block cleanup.
        if let boundary = first.startTextNode {
            if try containsMediaAfterSignature(boundary, in: first.element) { return false }
        } else if try containsSignatureTailMedia(first.element) {
            return false
        }
        var checked = Set<ObjectIdentifier>([ObjectIdentifier(first.element)])
        for index in start...end where checked.insert(ObjectIdentifier(lines[index].element)).inserted {
            // A wordmark on a row of its own between the signature's rows is the signature's
            // logo (`isSignatureWordmark`); the same image above the rows is not judged here,
            // and below them only in a signature container's tail (`signOffContainerTail`),
            // where it must sit on a line of its own (`mediaOnLinesOfTheirOwn`). A logo of any
            // shape (`isSignatureLogo`) on a line of its own is the signature's in the last row's
            // own element, where the caller allows it (`allowingLogoInLastRow`).
            // The row's element must hold no text row of the signature, or the allowance would
            // reach images beside text that share it (one cell split by <br>s).
            let element = lines[index].element
            let isBetweenSignatureRows = index > start && index < end && lines[index].text.isEmpty &&
                !lines[start...end].contains { $0.element === element && !$0.text.isEmpty }
            let isInContainerTail = tailStart.map { index > $0 } ?? false
            if try containsSignatureTailMedia(
                lines[index].element, allowingWordmarks: isBetweenSignatureRows,
                allowingWordmarksOnTheirOwnLine: isInContainerTail, linkBound: linkBound,
                allowingLogosOnTheirOwnLine: allowingLogoInLastRow && element === lines[end].element
            ) { return false }
        }
        guard changing else { return true }
        // SwiftSoup can reuse an ancestor's raw table HTML after a previously dirty child changes
        // (`invalidateSerializedAncestors`).
        var invalidatedAncestors = Set<ObjectIdentifier>()
        for line in lines[start...end] {
            try invalidateSerializedAncestors(of: line.element, visited: &invalidatedAncestors)
        }
        let hasPrefix = lines[..<start].contains { $0.element === first.element && !$0.text.isEmpty } ||
            hasMediaBeforeSignature(first.startTextNode, in: first.element)
        if hasPrefix, let node = first.startTextNode {
            try truncateAtTextNode(node, matchStartUTF16: first.startUTF16Offset,
                                   in: node.getWholeText(), stoppingAt: first.element)
            if !html.isEmpty {
                let target = first.element.tagNameNormal() == "tr" ? first.element.children().last() ?? first.element : first.element
                try target.append(html)
            }
        } else {
            if !html.isEmpty {
                if first.element.tagNameNormal() == "tr" {
                    let row = try Element(Tag.valueOf("tr"), first.element.getBaseUri())
                    try row.appendElement("td").html(html)
                    try first.element.before(row)
                } else {
                    try first.element.before(html)
                }
            }
            try first.element.remove()
        }
        var removed = Set<ObjectIdentifier>([ObjectIdentifier(first.element)])
        for index in start...end {
            let element = lines[index].element
            if removed.insert(ObjectIdentifier(element)).inserted { try element.remove() }
        }
        return true
    }

    /// Internal (not private) because the trailing legal disclaimer pass guards its
    /// truncation with it too. See `+LegalDisclaimers`.
    static func containsMediaAfterSignature(_ boundary: TextNode, in root: Element) throws -> Bool {
        var reachedBoundary = false
        var stack: [Node] = [root]
        while let node = stack.popLast() {
            if node === boundary {
                reachedBoundary = true
                continue
            }
            if reachedBoundary, let element = node as? Element {
                if try containsSignatureTailMedia(element) { return true }
                // The subtree was checked as a whole.
                continue
            }
            stack.append(contentsOf: node.getChildNodes().reversed())
        }
        return false
    }

    private static func hasSignatureMediaAttributes(_ element: Element) -> Bool {
        if ["src", "srcset", "background", "poster"].contains(where: element.hasAttr) { return true }
        if ["href", "xlink:href"].contains(where: {
            ((try? element.attr($0)) ?? "").range(of: "cid:", options: .caseInsensitive) != nil
        }) { return true }
        return ((try? element.attr("style")) ?? "").range(
            of: #"url\s*\("#, options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func hasMediaBeforeSignature(_ boundary: TextNode?, in root: Element) -> Bool {
        guard let boundary else { return false }
        var stack: [Node] = [root]
        while let node = stack.popLast() {
            if node === boundary { return false }
            if let element = node as? Element {
                if ["img", "picture", "svg", "video", "audio", "object", "embed", "iframe", "canvas"].contains(element.tagNameNormal()) ||
                    hasSignatureMediaAttributes(element) {
                    return true
                }
            }
            stack.append(contentsOf: node.getChildNodes().reversed())
        }
        return false
    }

    /// A whole line of the company's sites with no scheme: one host (`URLPatterns.bareHostLine`),
    /// or several separated by a bullet or a bar ("NWHI.FUND • NWRG.COM", debug package
    /// 2026-12-18, names changed). Each segment must be a whole host by itself, so a sentence or a file list
    /// with one host in it is not one. Like a lone host, it corroborates a contact block but
    /// never anchors one: the scans count it as a bare host (`bareHostContactLineCount`).
    static func isBareHostContactLine(_ text: String) -> Bool {
        if matchesEntireLine(URLPatterns.bareHostLine, text: text) { return true }
        let segments = text.split(omittingEmptySubsequences: false) { "|•│┃¦".contains($0) }
        guard segments.count >= 2 else { return false }
        return segments.allSatisfy { segment in
            matchesEntireLine(
                URLPatterns.bareHostLine,
                text: segment.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    /// The label written before an address or a site it introduces ("E  AFENWICK@NWRG.COM",
    /// "W: www.example.com"). Removed with the link it labels, it no longer reads as the
    /// suffix of a phone number before it on the same row ("D  212.555.0147   E", debug
    /// package 2026-12-18, numbers changed), which kept the row, and so the signature. The
    /// label must stand apart from the link (a space, a colon, or a period and a space), so a
    /// link's own letters never go: with a period alone, the "e." that opens
    /// "e.smith@example.com" was read as a label (code review of PR 758). The look ahead for an
    /// address reads at most an address's 64-character local part, so a line of labels and
    /// colons with no space is read in linear time.
    private static let signatureLinkLabelPattern = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(?:e-?mail|e|w|web(?:site)?|url)(?:\s*:\s*|\s*\.\s+|\s+)(?=[^\s@]{1,64}@|https?://|www\.)"#,
        options: [.caseInsensitive]
    )

    /// The line with each `signatureLinkLabelPattern` label taken off where the words before it
    /// are contact text: its stretch of the row, back to a separator, the end of the link before
    /// it or the line's start, is empty or is itself a phone, postal or city row ("D 212.555.0147
    /// E addr"). A label after anything else stays, so the words before it are read with it:
    /// taken off everywhere, "Please email jane@example.test", "To RSVP, email …" and
    /// "Questions: email …" left a capitalized word that read as a name, and the author's
    /// instruction went with the signature (code review of PR 758). A stretch also ends at the
    /// label before it, kept or taken off, so no two stretches overlap: separators, link ends,
    /// labels and stretches are each read once, and a row in linear time. A stretch back to the
    /// last link alone re-read the whole row for every label on a row of labels before
    /// something no link pattern takes ("e x@ e x@ …"), quadratically (code review of PR 758).
    /// Internal for its tests.
    static func removingSignatureLinkLabels(from text: String) -> String {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        guard let labels = signatureLinkLabelPattern?.matches(in: text, range: fullRange),
              !labels.isEmpty else { return text }
        let linkEnds = [signatureEmailPattern, signatureURLPattern].compactMap { $0 }
            .flatMap { $0.matches(in: text, range: fullRange) }
            .map { NSMaxRange($0.range) }
            .sorted()
        let separatorUnits = Set("|•│┃¦".utf16)
        let stretchPunctuation = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>()[]:;,."))
        var result = ""
        var copiedUpTo = 0
        var stretchStart = 0
        var scannedUpTo = 0
        var linkIndex = 0
        for label in labels {
            let labelStart = label.range.location
            while scannedUpTo < labelStart {
                if separatorUnits.contains(nsText.character(at: scannedUpTo)) {
                    stretchStart = max(stretchStart, scannedUpTo + 1)
                }
                scannedUpTo += 1
            }
            while linkIndex < linkEnds.count, linkEnds[linkIndex] <= labelStart {
                stretchStart = max(stretchStart, linkEnds[linkIndex])
                linkIndex += 1
            }
            let stretch = nsText.substring(with: NSRange(location: stretchStart, length: labelStart - stretchStart))
                .trimmingCharacters(in: stretchPunctuation)
            stretchStart = NSMaxRange(label.range)
            guard stretch.isEmpty || isSignaturePhoneLine(stretch) || isSignaturePostalLine(stretch) ||
                matchesEntireLine(signatureCityStateZipPattern, text: stretch) else { continue }
            result += nsText.substring(with: NSRange(location: copiedUpTo, length: labelStart - copiedUpTo))
            copiedUpTo = NSMaxRange(label.range)
        }
        return result + nsText.substring(from: copiedUpTo)
    }

    /// Contact tokens may have labels or a name, but must not swallow an authored instruction.
    /// This is the narrow reading, for the trailing scans; quote/header detection reads the
    /// broader `isContactSignatureLine`, which since 2026-12-18 takes a row of the company's
    /// sites ("acme.com | acme.io", `isBareHostContactLine`) as it took a single site, so a
    /// header block right below such a row is read as quoted history too.
    static func isTrailingSignatureContactLine(_ text: String) -> Bool {
        if isBareHostContactLine(text) { return true }
        guard isContactSignatureLine(text) else { return false }
        var remainder = removingSignatureLinkLabels(from: text)
        var hasLink = false
        for pattern in [signatureEmailPattern, signatureURLPattern].compactMap({ $0 }) {
            let range = NSRange(location: 0, length: remainder.utf16.count)
            if pattern.firstMatch(in: remainder, range: range) != nil {
                hasLink = true
                remainder = pattern.stringByReplacingMatches(in: remainder, range: range, withTemplate: "")
            }
        }
        guard hasLink else {
            return isSignaturePhoneLine(text) || matchesEntireLine(signatureCityStateZipPattern, text: text) ||
                matchesEntireLine(signatureStandaloneContactLabelPattern, text: text) || isSignaturePostalLine(text)
        }
        remainder = remainder.replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: #"[<>]"#, with: "", options: .regularExpression)
        let punctuation = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>()[]:;,."))
        return remainder.components(separatedBy: CharacterSet(charactersIn: "|•│┃¦")).allSatisfy { segment in
            let label = segment.trimmingCharacters(in: punctuation)
                .replacingOccurrences(of: #"^(?:email|e-mail|website|web|url|tel|phone|e|w|t)\s*:?\s+"#,
                                      with: "", options: [.regularExpression, .caseInsensitive])
            return label.isEmpty || ["e", "email", "e-mail", "w", "web", "website", "url"].contains(label.lowercased()) ||
                looksLikeSignatureNameSupportLine(label) || isSignaturePhoneLine(label) ||
                matchesEntireLine(signatureCityStateZipPattern, text: label) ||
                isSignaturePostalLine(label) || matchesEntireLine(URLPatterns.bareHostLine, text: label)
        }
    }

    private static let signatureEmailLinkLabelPattern = try? NSRegularExpression(
        pattern: #"^(?:email|e-mail)(?: me| us)?$"#, options: [.caseInsensitive]
    )

    private static let signaturePhoneLinkLabelPattern = try? NSRegularExpression(
        pattern: #"^(?:tel|telephone|phone|call(?: me| us| the office)?)$"#, options: [.caseInsensitive]
    )

    private static let signatureEmailSurroundingLabelPattern = try? NSRegularExpression(
        pattern: #"^(?:email|e-mail|e)$"#, options: [.caseInsensitive]
    )

    private static let signaturePhoneSurroundingLabelPattern = try? NSRegularExpression(
        pattern: #"^(?:tel|telephone|phone|t|office|work|direct|mobile|cell|fax)$"#,
        options: [.caseInsensitive]
    )

    private static let signatureMailtoTargetPattern = try? NSRegularExpression(
        pattern: #"^mailto:([^?]+)(?:\?[^\s]*)?$"#,
        options: [.caseInsensitive]
    )

    private static let signatureLinkedEmailAddressPattern = try? NSRegularExpression(
        pattern: #"^[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9](?:[A-Z0-9-]*[A-Z0-9])?(?:\.[A-Z0-9](?:[A-Z0-9-]*[A-Z0-9])?)+$"#,
        options: [.caseInsensitive]
    )

    private static let signatureTelTargetPattern = try? NSRegularExpression(
        pattern: #"^tel:\+?[0-9(). -]+$"#, options: [.caseInsensitive]
    )

    private static func isTrailingSignatureContactLine(_ line: SignatureLine) -> Bool {
        isTrailingSignatureContactLine(line.text) || linkedContactEvidence(in: line) != nil
    }

    private static func linkedContactEvidence(in line: SignatureLine) -> Bool? {
        linkedContactEvidence(links: line.links, nonLinkText: line.nonLinkText)
    }

    /// Nil rejects the line; false is email-only evidence; true includes a telephone link.
    /// Targets never enter visible text or the shared quote/header contact predicate.
    private static func linkedContactEvidence(links: [VisibleLineLink], nonLinkText: String) -> Bool? {
        guard !links.isEmpty else { return nil }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "|•│┃¦:;,.()[]–—-"))
        let surrounding = nonLinkText.trimmingCharacters(in: separators)
        let hasEmailLabel = matchesEntireLine(signatureEmailSurroundingLabelPattern, text: surrounding)
        let hasPhoneLabel = matchesEntireLine(signaturePhoneSurroundingLabelPattern, text: surrounding)
        guard surrounding.isEmpty || hasEmailLabel || hasPhoneLabel else { return nil }
        var hasTelephone = false
        for link in links {
            guard link.rawTarget.rangeOfCharacter(from: .newlines) == nil else { return nil }
            if !hasPhoneLabel, isPlausibleSignatureMailtoTarget(link.rawTarget),
               matchesEntireLine(signatureEmailLinkLabelPattern, text: link.text) {
                continue
            }
            if !hasEmailLabel, matchesEntireLine(signatureTelTargetPattern, text: link.rawTarget),
               matchesEntireLine(signaturePhoneLinkLabelPattern, text: link.text),
               (7...15).contains(link.rawTarget.filter { $0.isASCII && $0.isNumber }.count) {
                hasTelephone = true
                continue
            }
            // Every visible anchor must be a contact; a document or instruction link is authored text.
            return nil
        }
        return hasTelephone
    }

    private static func isPlausibleSignatureMailtoTarget(_ target: String) -> Bool {
        let range = NSRange(location: 0, length: target.utf16.count)
        guard let match = signatureMailtoTargetPattern?.firstMatch(in: target, range: range), match.range == range,
              let addressRange = Range(match.range(at: 1), in: target) else { return false }
        let address = String(target[addressRange])
        let localPart = address.prefix(while: { $0 != "@" })
        return !localPart.hasPrefix(".") && !localPart.hasSuffix(".") && !localPart.contains("..") &&
            matchesEntireLine(signatureLinkedEmailAddressPattern, text: address)
    }

    private static func isNamedAddressLine(_ text: String) -> Bool {
        matchesEntireLine(signatureNamedAddressPattern, text: text)
    }

    private static func isSignaturePostalLine(_ text: String) -> Bool {
        if isNamedAddressLine(text) || matchesEntireLine(signatureMailCodeAddressPattern, text: text) { return true }
        return text.rangeOfCharacter(from: .decimalDigits) != nil &&
            text.range(of: #"^(?:\d|suite\b|ste\b|floor\b|fl\b)"#, options: [.regularExpression, .caseInsensitive]) != nil &&
            signatureAddressPattern?.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    private static let signatureSocialHostPattern = try? NSRegularExpression(
        pattern: #"^https?://(?:[a-z0-9-]+\.)*(?:twitter\.com|x\.com|linkedin\.com|facebook\.com|fb\.com|instagram\.com|tiktok\.com|threads\.net|bsky\.app|pinterest\.com)(?:[/?#]|$)"#,
        options: [.caseInsensitive]
    )

    private static let signatureSocialContentPathPattern = try? NSRegularExpression(
        pattern: #"^https?://[^/?#]+(?:/[^/?#]*)*?/(?:status|posts|pulse|feed|p|reel|reels|video|videos|watch|shorts|photo|photos|events|groups)(?:[/?#]|$)"#,
        options: [.caseInsensitive]
    )

    private static let signatureHTTPTargetPattern = try? NSRegularExpression(
        pattern: #"^https?://"#, options: [.caseInsensitive]
    )

    /// Social icons, tracking pixels, small badges and a small linked logo belong to the
    /// signature and must not anchor authored content the way an inline photo does.
    /// `<img>` only, never by `alt` text (authored images carry arbitrary alt), never
    /// `<picture>`/`<svg>`/video/object or CSS backgrounds. Width-only sizing counts
    /// (vendor icons often declare width alone); height-only never does.
    static func isSignatureOwnedMedia(_ element: Element) -> Bool {
        guard element.tagNameNormal() == "img" else { return false }
        if isSignatureOwnedMediaByItself(element) { return true }
        let width = declaredPixelDimension(of: element, named: "width")
        let height = declaredPixelDimension(of: element, named: "height")
        // Linked media needs a declared size: an unsized screenshot linked to someone's
        // profile is authored content, and vendor icons declare their size for Outlook.
        let declared = [width, height].compactMap { $0 }
        guard !declared.isEmpty, let link = imageOnlyLinkAncestor(of: element), let href = try? link.attr("href") else { return false }
        if matchesPattern(signatureSocialHostPattern, in: href) {
            // A link into a post, video or photo is shared content, not a profile badge.
            guard !matchesPattern(signatureSocialContentPathPattern, in: href) else { return false }
            return declared.allSatisfy { $0 <= 64 }
        }
        return matchesPattern(signatureHTTPTargetPattern, in: href) && declared.allSatisfy { $0 <= 100 }
    }

    /// The part of `isSignatureOwnedMedia` an `<img>` answers from its own attributes: hidden
    /// from assistive technology, a tracking pixel, or icon-sized. `ExclaimerSurvey` asks it
    /// alone (`isPictureNoSignatureExplains`).
    private static func isSignatureOwnedMediaByItself(_ image: Element) -> Bool {
        if ((try? image.attr("aria-hidden")) ?? "").lowercased() == "true" { return true }
        let width = declaredPixelDimension(of: image, named: "width")
        let height = declaredPixelDimension(of: image, named: "height")
        if let width, let height, width <= 1, height <= 1 { return true }
        if let width, width <= 48, height.map({ $0 <= 48 }) ?? true { return true }
        return false
    }

    private static func matchesPattern(_ pattern: NSRegularExpression?, in text: String) -> Bool {
        pattern?.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    /// The nearest `<a href>` ancestor whose only visible content is the image.
    private static func imageOnlyLinkAncestor(of element: Element) -> Element? {
        var ancestor = element.parent()
        while let current = ancestor, current.tagNameNormal() != "body" {
            if current.tagNameNormal() == "a", current.hasAttr("href") {
                let text = ((try? current.text()) ?? "").replacingOccurrences(of: "\u{00a0}", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? current : nil
            }
            ancestor = current.parent()
        }
        return nil
    }

    /// Declared pixel size from the attribute ("20", "20px") or an inline style.
    private static func declaredPixelDimension(of element: Element, named name: String) -> Int? {
        let attribute = ((try? element.attr(name)) ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = attribute.range(of: #"^(\d+)(?:px)?$"#, options: .regularExpression) {
            return Int(attribute[match].filter(\.isNumber))
        }
        let style = ((try? element.attr("style")) ?? "").lowercased()
        guard let match = style.range(of: "(?:^|;)\\s*\(name)\\s*:\\s*(\\d+)px", options: .regularExpression) else { return nil }
        return Int(style[match].filter(\.isNumber))
    }

    /// A company wordmark as signature generators size it: an `<img>` with both dimensions
    /// declared, at most 64 px tall and 320 px wide, and at least three times as wide as it is
    /// tall (a 240 × 50 logo). It is asked only about an image-only row strictly between rows
    /// of a signature already found from its text (`removeSignatureLines`), or about an image
    /// on a line of its own in the tail of a signature container (`signOffContainerTail`,
    /// `mediaOnLinesOfTheirOwn`), so there it never claims an image above a signature, nor one
    /// below it outside such a container (but for a logo in the last row's own element,
    /// `isSignatureLogo`). The Exclaimer rule asks it as well, only about an
    /// image above the marker's table inside the nest of tables the marker names
    /// (`isPictureNoSignatureExplains`), where a logo over the name is the signature's.
    /// A photo or screenshot is neither that small nor that wide; a `<picture>`, CSS
    /// background or `cid:` href still vetoes (a `cid:` `src` does not, as for the small
    /// icons `isSignatureOwnedMedia` already removes).
    static func isSignatureWordmark(_ element: Element) -> Bool {
        guard element.tagNameNormal() == "img",
              let width = declaredPixelDimension(of: element, named: "width"),
              let height = declaredPixelDimension(of: element, named: "height"),
              height > 0 else { return false }
        return height <= 64 && width <= 320 && width >= height * 3
    }

    /// A signature's logo of any shape: an `<img>` with both dimensions declared, at most 100 px
    /// tall and 320 px wide (a club's 111 × 72 crest, debug package 2026-12-20). It is asked only
    /// about an image on a line of its own in the element of a strong signature's last row
    /// (`removeSignatureLines`, `allowingLogosOnTheirOwnLine`): Outlook set the crest after a
    /// line break in the paragraph of the club's site, so it vetoed the removal of the whole
    /// signature, and the bubble showed the crest above the text. A photo or screenshot pasted
    /// there is declared larger, and one in a paragraph of its own below the signature is never
    /// asked about.
    ///
    /// HONEST SCOPE: an image the author shrinks to that size and sets on its own line in the
    /// last row's paragraph, by a line break after the signature's last row, goes with it.
    static func isSignatureLogo(_ element: Element) -> Bool {
        guard element.tagNameNormal() == "img",
              let width = declaredPixelDimension(of: element, named: "width"),
              let height = declaredPixelDimension(of: element, named: "height"),
              width > 0, height > 0 else { return false }
        return height <= 100 && width <= 320
    }

    /// `linkBound` is how far up a tail wordmark's enclosing link is looked for: the signature's
    /// container, so a link wrapping the image's whole paragraph is seen.
    /// `allowingLogosOnTheirOwnLine` admits the signature's logo (`isSignatureLogo`) on a line of its
    /// own in the element of a strong signature's last row (`removeSignatureLines`).
    private static func containsSignatureTailMedia(
        _ element: Element, allowingWordmarks: Bool = false, allowingWordmarksOnTheirOwnLine: Bool = false,
        linkBound: Element? = nil, allowingLogosOnTheirOwnLine: Bool = false
    ) throws -> Bool {
        let mediaSelector = "img, picture, svg, video, audio, object, embed, iframe, [src], [srcset], [background], [poster]"
        var ownLineMedia: Set<ObjectIdentifier>?
        // One walk answers for all the element's images (`mediaOnLinesOfTheirOwn(in:)`). Inside a
        // table row the whole row is one line: a label in another cell, even in a `<p>` of its
        // own, reads beside the image, so the row must hold no visible text. HONEST SCOPE: a
        // wordmark under a notice in the same cell of a table-laid signature therefore keeps
        // the whole signature.
        func isOnALineOfItsOwn(_ media: Element) throws -> Bool {
            if ownLineMedia == nil {
                if let row = enclosingRow(of: element, within: linkBound) {
                    ownLineMedia = firstVisibleTextNode(in: row) == nil ? Set(try row.select("img").array().map(ObjectIdentifier.init)) : []
                } else {
                    ownLineMedia = mediaOnLinesOfTheirOwn(in: element)
                }
            }
            return ownLineMedia?.contains(ObjectIdentifier(media)) == true
        }
        if try element.select(mediaSelector).array().contains(where: { media in
            // In a container's tail any image that links to a page is the author's ("Pay now" to an
            // invoice), an icon-sized one too, which `isSignatureOwnedMedia` would claim.
            if allowingWordmarksOnTheirOwnLine,
               let href = linkTarget(enclosing: media, within: linkBound ?? element), !isSiteAddress(href) { return true }
            if isSignatureOwnedMedia(media) { return false }
            // The last row's logo goes with the signature unless it links to a page ("Book a court"
            // to a booking page) or shares its line with text.
            if allowingLogosOnTheirOwnLine, isSignatureLogo(media) {
                if let href = linkTarget(enclosing: media, within: linkBound ?? element), !isSiteAddress(href) { return true }
                return try !isOnALineOfItsOwn(media)
            }
            let isWordmark = isSignatureWordmark(media)
            // A wordmark-shaped image that links to a page ("Pay now" to an invoice) is the
            // author's: in a container's signature between its rows too (`linkBound` set).
            if isWordmark, allowingWordmarksOnTheirOwnLine || (allowingWordmarks && linkBound != nil),
               let href = linkTarget(enclosing: media, within: linkBound ?? element), !isSiteAddress(href) { return true }
            if allowingWordmarks && isWordmark { return false }
            guard allowingWordmarksOnTheirOwnLine, isWordmark else { return true }
            return try !isOnALineOfItsOwn(media)
        }) { return true }
        // CID references also include linked attachments (href/xlink:href). Walk the
        // attributes rather than the serialized HTML so Outlook's VML conditional
        // comments (<v:imagedata src="cid:…"> inside <!--[if gte vml 1]-->) do not veto.
        for candidate in try element.getAllElements().array() {
            for attributeName in ["href", "xlink:href"] where candidate.hasAttr(attributeName) {
                if ((try? candidate.attr(attributeName)) ?? "").range(of: "cid:", options: .caseInsensitive) != nil { return true }
            }
        }
        let styledElements = [element] + (try element.select("[style]")).array()
        return styledElements.contains { candidate in
            let style = (try? candidate.attr("style")) ?? ""
            return style.range(of: #"url\s*\("#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    /// The nearest `<tr>` at or above `element`, short of `bound` (nil: none looked for).
    private static func enclosingRow(of element: Element, within bound: Element?) -> Element? {
        guard let bound else { return nil }
        var current: Element? = element
        while let candidate = current, candidate !== bound {
            if candidate.tagNameNormal() == "tr" { return candidate }
            current = candidate.parent()
        }
        return nil
    }

    /// The target of the nearest `<a href>` around `media`, up to and including `element`: a
    /// link may wrap a whole block (`<a href=…><p>…</p></a>`), not only text inside one.
    private static func linkTarget(enclosing media: Element, within element: Element) -> String? {
        var current: Element? = media.parent()
        while let candidate = current {
            if candidate.tagNameNormal() == "a", candidate.hasAttr("href") { return try? candidate.attr("href") }
            if candidate === element { break }
            current = candidate.parent()
        }
        return nil
    }

    /// The images in `element` that share no visible text with anything on their line: a
    /// `<br>` or a block boundary ends a line. "Your payment link: <img>" is one line, so its
    /// image is the author's, wordmark-shaped or not. One walk of `element`, whatever the
    /// number of images (text derivation is never super-linear in the sender's markup).
    private static func mediaOnLinesOfTheirOwn(in element: Element) -> Set<ObjectIdentifier> {
        var found = Set<ObjectIdentifier>()
        var lineHasText = false
        var lineMedia: [ObjectIdentifier] = []
        func endLine() {
            if !lineHasText { found.formUnion(lineMedia) }
            lineHasText = false
            lineMedia.removeAll(keepingCapacity: true)
        }
        func visit(_ node: Node) {
            if let text = node as? TextNode {
                if !text.text().trimmingCharacters(in: visibleTextTrimSet).isEmpty { lineHasText = true }
                return
            }
            guard let child = node as? Element, !isHiddenOrUnrendered(child) else { return }
            let tag = child.tagNameNormal()
            if tag == "br" {
                endLine()
                return
            }
            if tag == "img" { lineMedia.append(ObjectIdentifier(child)) }
            // The cells of one row are one line: a label in one cell and an image in the next
            // read side by side.
            let isBlock = child.isBlock() && !["td", "th"].contains(tag)
            if isBlock { endLine() }
            child.getChildNodes().forEach(visit)
            if isBlock { endLine() }
        }
        element.getChildNodes().forEach(visit)
        endLine()
        return found
    }

    /// `inSignatureContainer` admits the jurisdiction and kind forms of a license row
    /// (`isSignatureLicenseLine`), which only the container paths ask for.
    private static func isSignatureTailLine(_ text: String, inSignatureContainer: Bool = false) -> Bool {
        // Match the entire known boilerplate sentence. A heading or keyword match
        // would also swallow authored discussion or a postscript in the same block.
        if text.range(
            of: #"^(?:(?:confidentiality notice|disclaimer)\s*:\s*)?this e-?mail and any attachments are for the exclusive(?: and confidential)? use of the intended recipients?\.?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }

        return isSignatureLicenseLine(text, namingJurisdiction: inSignatureContainer)
    }

    /// A whole license/registration identifier is metadata. Sentences containing
    /// a number, short slogans, and pipe-separated choices are ambiguous body text.
    /// The identifier may name its jurisdiction and kind first ("CA Agency License:
    /// 0K07565", debug package 2026-12-11); the jurisdiction is a US state's or Canadian
    /// province's code in capitals as written, so "my license 12345" and "IT registration
    /// 2026" stay prose (codes that are everyday words, HI, ID, IN, ME, OK, OR and ON, are left
    /// out: "OK registration 4512" is prose), and a kind names only a license ("Broker
    /// registration 2026" is prose). Those forms count only where `namingJurisdiction`: in a
    /// container a sign-off opens (`signOffContainerTail`, the scan's `takesLicenseRows`); the
    /// walk up from any message's last line keeps the bare form ("CA License 7ABC123" under
    /// another driver's details is the author's).
    private static func isSignatureLicenseLine(_ text: String, namingJurisdiction: Bool) -> Bool {
        guard text.utf16.count <= 160 else { return false }
        if !namingJurisdiction {
            return text.range(
                of: #"^(?:(?:licen[cs]e|registration|npn)\b(?:\s+(?:number|no\.?))?\s*[:#]?\s*[A-Z0-9-]*\d[A-Z0-9-]*|licensed in [A-Z]{2}(?:\s*(?:,|&|\band\b)\s*[A-Z]{2})*\s*[-–—]\s*NPN\s*[:#]?\s*\d[\d-]*)\.?$"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
        }
        return text.range(
            of: #"^(?:(?:(?-i:(?:AL|AK|AZ|AR|CA|CO|CT|DE|DC|FL|GA|IL|IA|KS|KY|LA|MD|MA|MI|MN|MS|MO|MT|NE|NV|NH|NJ|NM|NY|NC|ND|OH|PA|PR|RI|SC|SD|TN|TX|UT|VT|VA|WA|WV|WI|WY|AB|BC|MB|NB|NL|NS|NT|NU|PE|QC|SK|YT))\s+)?(?:(?:(?:agency|producer|insurance|broker(?:age)?)\s+)?licen[cs]e|registration|npn)\b(?:\s+(?:number|no\.?))?\s*[:#]?\s*[A-Z0-9-]*\d[A-Z0-9-]*|licensed in [A-Z]{2}(?:\s*(?:,|&|\band\b)\s*[A-Z]{2})*\s*[-–—]\s*NPN\s*[:#]?\s*\d[\d-]*)\.?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func isSignatureProductList(_ text: String) -> Bool {
        let segments = text.components(separatedBy: CharacterSet(charactersIn: "|•"))
        return segments.count >= 3 && segments.allSatisfy { segment in
            let words = segment.split(whereSeparator: \.isWhitespace)
            return (1...3).contains(words.count) && segment.rangeOfCharacter(from: .decimalDigits) == nil &&
                !segment.contains("@") && !segment.contains("http") && !segment.contains("www.") &&
                segment.rangeOfCharacter(from: CharacterSet(charactersIn: ".!?:;")) == nil
        }
    }

    private static func previousNonEmptyLineIndex(
        before index: Int,
        lowerBound: Int,
        in lines: [SignatureLine]
    ) -> Int? {
        guard index > lowerBound else { return nil }

        for candidate in stride(from: index - 1, through: lowerBound, by: -1) {
            if !lines[candidate].text.isEmpty {
                return candidate
            }
        }

        return nil
    }

    /// Internal (not private) because the structural-boundaries pass also uses
    /// it to disambiguate weak header sequences. See `+StructuralBoundaries`.
    static func isContactSignatureLine(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let range = NSRange(location: 0, length: text.utf16.count)
        if signatureEmailPattern?.firstMatch(in: text, options: [], range: range) != nil {
            return true
        }
        if signatureURLPattern?.firstMatch(in: text, options: [], range: range) != nil {
            return true
        }
        if isBareHostContactLine(text) {
            return true
        }
        if isSignaturePhoneLine(text) {
            return true
        }
        if signatureAddressPattern?.firstMatch(in: text, options: [], range: range) != nil {
            return true
        }
        if signatureCityStateZipPattern?.firstMatch(in: text, options: [], range: range) != nil ||
            isNamedAddressLine(text) {
            return true
        }
        if signatureStandaloneContactLabelPattern?.firstMatch(in: text, options: [], range: range) != nil {
            return true
        }
        return false
    }

    /// Internal (not private) because the structural-boundaries pass calls it
    /// from `+StructuralBoundaries`. Wraps the signature email regex.
    static func containsEmailAddress(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: text.utf16.count)
        return signatureEmailPattern?.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func hasNonEmailContactSignal(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: text.utf16.count)
        if signatureURLPattern?.firstMatch(in: text, options: [], range: range) != nil ||
            isBareHostContactLine(text) {
            return true
        }
        if isSignaturePhoneLine(text) {
            return true
        }
        if signatureAddressPattern?.firstMatch(in: text, options: [], range: range) != nil {
            return true
        }
        if signatureCityStateZipPattern?.firstMatch(in: text, options: [], range: range) != nil ||
            isNamedAddressLine(text) {
            return true
        }
        if signatureStandaloneContactLabelPattern?.firstMatch(in: text, options: [], range: range) != nil {
            return true
        }
        return false
    }

    private static func isSignaturePhoneLine(_ text: String) -> Bool {
        if isSignaturePhoneLineAsWritten(text) { return true }
        // A generator can end the phone row with the company's site, unlinked or linked by
        // its text alone ("o: 718 555-0100 x692  c: 551 555-0199   EXAMPLE.COM"). Only a
        // last token that is a whole allowlisted host comes off, and only once; the rest
        // must still be a phone row by itself.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastSpace = trimmed.lastIndex(where: \.isWhitespace) else { return false }
        let host = String(trimmed[trimmed.index(after: lastSpace)...])
        let rest = String(trimmed[..<lastSpace])
        guard !rest.isEmpty, matchesEntireLine(URLPatterns.bareHostLine, text: host) else { return false }
        return isSignaturePhoneLineAsWritten(rest)
    }

    private static func isSignaturePhoneLineAsWritten(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let slashNormalized = trimmed.replacingOccurrences(
            of: #"\s+/\s+"#,
            with: "|",
            options: .regularExpression
        )
        if isSignaturePhoneSegmentSequence(slashNormalized) {
            return true
        }
        // Dropping codes first rejected "Lin CHEN Mobile:": the surname went as a code and the
        // one-word name left failed the leading-segment rules, so codes only rescue a failed line.
        guard let unqualified = signaturePhoneLabelQualifierPattern?.stringByReplacingMatches(
            in: slashNormalized,
            range: NSRange(location: 0, length: slashNormalized.utf16.count),
            withTemplate: ""
        ), unqualified != slashNormalized else { return false }
        return isSignaturePhoneSegmentSequence(unqualified)
    }

    private static func isSignaturePhoneSegmentSequence(_ line: String) -> Bool {
        // A bare whitespace rewrite doubled existing separators and failed the empty-segment guard.
        // An MVPN short number has no colon, so it splits on its own label and digits
        // ("Tel: +886-3-555-0123 Ext. 15000 MVPN 6688"); without the split the short number
        // sat in the phone's suffix and rejected the row.
        let normalized = line.replacingOccurrences(
            of: #"(?:\s*[|•│┃¦]\s*|\s+)(?=(?:(?:[mcofdtpwh]|tel|telephone|phone|cell|mobile|office|work|home|direct|desk|main|fax)\s*:|"# +
                #"mvpn\s*[:#.]?\s*\d))"#,
            with: "|",
            options: [.regularExpression, .caseInsensitive]
        )
        let segments = normalized.split(omittingEmptySubsequences: false) { character in
            "|•│┃¦".contains(character)
        }.map { segment in
            String(segment).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !segments.isEmpty, segments.allSatisfy({ !$0.isEmpty }) else { return false }

        var foundPhone = false
        var phoneWasLabeled = false
        var requiresClearlyFormattedPhone = false
        for segment in segments {
            if isSignaturePhoneSegment(segment) {
                if requiresClearlyFormattedPhone && !isClearlyFormattedSignaturePhoneSegment(segment) {
                    return false
                }
                if let firstDigit = segment.firstIndex(where: \.isNumber) {
                    let prefix = normalizedSignaturePhonePrefix(String(segment[..<firstDigit]))
                    phoneWasLabeled = phoneWasLabeled || isStandaloneSignaturePhoneLabel(prefix)
                }
                foundPhone = true
                requiresClearlyFormattedPhone = false
                continue
            }

            if foundPhone {
                guard isSignaturePhoneModifier(segment, allowsBusinessHours: phoneWasLabeled) else { return false }
            } else {
                guard isSignaturePhoneLeadingSegment(segment) else { return false }
                if isStandaloneSignaturePhoneLabel(segment) {
                    requiresClearlyFormattedPhone = false
                } else if !isStrongSignatureSupportLine(segment) {
                    requiresClearlyFormattedPhone = true
                }
            }
        }

        return foundPhone
    }

    private static func isSignaturePhoneSegment(_ text: String) -> Bool {
        if matchesEntireLine(signatureShortDialPattern, text: text) {
            return true
        }
        let range = NSRange(location: 0, length: text.utf16.count)

        let matches = signaturePhonePattern?.matches(in: text, options: [], range: range) ?? []
        guard let match = matches.first(where: { match in
            guard let candidateRange = Range(match.range, in: text) else { return false }
            let candidate = String(text[candidateRange])
            let digitCount = candidate.unicodeScalars.reduce(into: 0) { count, scalar in
                if CharacterSet.decimalDigits.contains(scalar) {
                    count += 1
                }
            }
            return digitCount >= 7 && !matchesEntireLine(signatureNonPhoneDatePattern, text: candidate)
        }), let matchRange = Range(match.range, in: text) else {
            return false
        }

        let prefix = normalizedSignaturePhonePrefix(String(text[..<matchRange.lowerBound]))
        let suffix = String(text[matchRange.upperBound...])
        guard isAllowedSignaturePhoneSuffix(suffix) else { return false }

        if prefix.isEmpty {
            return true
        }
        if matchesEntireLine(signaturePhoneKnownLabelPattern, text: prefix) {
            return true
        }
        let compactCandidate = String(text[matchRange]).filter { !$0.isWhitespace }
        return matchesEntireLine(SignaturePatterns.descriptivePhoneLine, text: text) &&
            !matchesEntireLine(signatureNonPhoneDatePattern, text: compactCandidate) &&
            !(matchesEntireLine(signatureBareHoursLabelPattern, text: prefix) &&
                matchesEntireLine(signatureTimeRangePattern, text: compactCandidate))
    }

    private static func isSignaturePhoneLeadingSegment(_ text: String) -> Bool {
        if isStandaloneSignaturePhoneLabel(text) || isStrongSignatureSupportLine(text) {
            return true
        }

        let words = text.split(whereSeparator: \.isWhitespace)
        return words.count >= 2 && looksLikeSignatureNameSupportLine(text)
    }

    private static let signatureBusinessHoursPattern: NSRegularExpression? = {
        let day = #"(?:mon(?:day)?|tue(?:s(?:day)?)?|wed(?:nesday)?|thu(?:rs(?:day)?)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?)"#
        let time = #"(?:\d{1,2}(?::\d{2})?\s*(?:am|pm))"#
        let dayRange = day + #"\s*[-–—]\s*"# + day
        let timeRange = time + #"\s*[-–—]\s*"# + time
        return try? NSRegularExpression(
            pattern: "^(?:" + dayRange + "(?:\\s+" + timeRange + ")?|" + timeRange + "|24/7)$",
            options: [.caseInsensitive]
        )
    }()

    private static func isSignaturePhoneModifier(_ text: String, allowsBusinessHours: Bool) -> Bool {
        matchesEntireLine(signaturePhoneExtensionPattern, text: text) ||
            matchesEntireLine(signaturePhoneSuffixLabelPattern, text: text) ||
            isStandaloneSignaturePhoneLabel(text) ||
            (allowsBusinessHours && matchesEntireLine(signatureBusinessHoursPattern, text: text))
    }

    private static func isStandaloneSignaturePhoneLabel(_ text: String) -> Bool {
        matchesEntireLine(signaturePhoneKnownLabelPattern, text: text)
    }

    private static func isClearlyFormattedSignaturePhoneSegment(_ text: String) -> Bool {
        if let firstDigit = text.firstIndex(where: \.isNumber) {
            let prefix = normalizedSignaturePhonePrefix(String(text[..<firstDigit]))
            if isStandaloneSignaturePhoneLabel(prefix) {
                return true
            }
        }

        if text.rangeOfCharacter(from: CharacterSet(charactersIn: "+():")) != nil {
            return true
        }

        let separatorCount = text.unicodeScalars.reduce(into: 0) { count, scalar in
            if CharacterSet.whitespaces.contains(scalar) || scalar == "-" || scalar == "." {
                count += 1
            }
        }
        let lowercased = text.lowercased()
        return separatorCount >= 2 || lowercased.contains("ext") || lowercased.contains("x")
    }

    private static func normalizedSignaturePhonePrefix(_ rawPrefix: String) -> String {
        var prefix = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)

        while let last = prefix.last, last == "+" || last == "(" {
            prefix.removeLast()
            prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return prefix
    }

    private static func isAllowedSignaturePhoneSuffix(_ rawSuffix: String) -> Bool {
        var suffix = rawSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = suffix.first, ".,;".contains(first) {
            suffix.removeFirst()
            suffix = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !suffix.isEmpty else { return true }

        return matchesEntireLine(signaturePhoneExtensionPattern, text: suffix) ||
            matchesEntireLine(signaturePhoneSuffixLabelPattern, text: suffix)
    }

    private static func matchesEntireLine(_ pattern: NSRegularExpression?, text: String) -> Bool {
        let range = NSRange(location: 0, length: text.utf16.count)
        return pattern?.firstMatch(in: text, options: [], range: range)?.range == range
    }

    // Shared with the contact-only fallback after DOM text extraction.
    static func isSignatureSupportLine(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if isStrongSignatureSupportLine(text) {
            return true
        }
        if looksLikeSignatureNameSupportLine(text) {
            return true
        }
        return false
    }

    private static func isStrongSignatureSupportLine(_ text: String) -> Bool {
        SignatureSignOffPolicy.isStrongSupportLine(text)
    }

    /// A person's name row for the directory checks: the name test and the preserve test read
    /// the same normalized line, so a long name made short enough only by its pronouns is a
    /// person record there too, never a name to the scan and a stranger to the directory guard.
    private static func isSignaturePersonNameLine(_ text: String) -> Bool {
        looksLikeSignatureNameSupportLine(text) &&
            SignatureSignOffPolicy.shouldPreserveNameLine(SignatureSignOffPolicy.nameLineForNameTest(text))
    }

    private static func looksLikeSignatureNameSupportLine(_ text: String) -> Bool {
        // A name line may carry the author's pronouns ("Avery R. Fenwick she/her/hers") and a
        // middle initial. Both stopped the upward scan at the name, short of the sign-off, so a
        // signature table with one person and several cells was kept whole as a contact table.
        // The initial's period comes off only on a line that also carried pronouns
        // (`SignatureSignOffPolicy.nameLineForNameTest`), so "Option B. Approved" stays prose.
        let trimmed = SignatureSignOffPolicy.nameLineForNameTest(text)
        guard looksLikeNameLine(trimmed) else { return false }

        let sentencePunctuation = CharacterSet(charactersIn: ".,:;!?")
        guard trimmed.rangeOfCharacter(from: sentencePunctuation) == nil else { return false }

        let words = trimmed.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { word in
            guard let firstLetter = word.first(where: { $0.isLetter }) else { return false }
            return firstLetter.isUppercase
        }
    }
}
