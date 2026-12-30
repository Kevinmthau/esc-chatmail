import CryptoKit
import Foundation

/// Who sent a message, as a signature decision may read it: the words of the From header's
/// display name and the header's address, each kept only where it is evidence.
///
/// Every function between a derivation's entry point and a signature decision takes one, with
/// no default, so a new site cannot leave the sender out by accident. A site builds it from the
/// message's own header fields (`of(senderName:senderEmail:isFromMe:)`), never from the From
/// participant's Person, whose name is the best one seen across messages and whose address is
/// normalized. The user's own mail, and text that belongs to no message, pass `.unknown`.
///
/// It is positive evidence only. A row that is the sender's own name, or holds the sender's
/// own address, can help make a block a signature; a sender that matches nothing in a body
/// decides nothing, and `.unknown` answers false to every question, so text with no sender
/// derives as it did before this type existed.
///
/// What is stored is the evidence, not the header's spelling: two headers that give the same
/// name words, the same bracketed words and the same address are the same sender, which is what
/// the caches keyed on `cacheKeyComponent` and `RichContentVerdictInputs`' equality need.
/// `Message` and the bubble's request therefore build equal values for the same row although one
/// trims the address and the other does not.
struct SignatureSender: Sendable, Hashable {
    /// The display name as the words a name row is compared with: folded for case and
    /// diacritics, given name first, without honorifics, suffixes and initials. Empty where
    /// the header gives no name evidence (see `nameEvidence(from:)`).
    let nameTokens: [String]

    /// What the header writes in brackets beside the name, as its words, folded as the name's
    /// are: "林小明" and "example" for "Sandy Lin(林小明_Example)". They are the only words a row may
    /// hold before a bar and the sender's name (`isOwnNameRow(_:)`). Empty where the header gives
    /// no name evidence.
    let bracketedWords: Set<String>

    /// Another first name a row may open with: the one the message at hand is signed with, where that
    /// is a shortened form of the header's (`asSigned`). Nil in every sender read from a header, so no
    /// cache key needs it.
    private let signedFirstName: String?

    /// The header's address, trimmed and lowercased, or nil where there is none to compare:
    /// blank, not holding exactly one "@", or longer than an address can be.
    let address: String?

    /// No evidence: the user's own mail, text typed in a composer, a string with no message
    /// behind it. Every decision is then made by markers and line shape alone.
    static let unknown = SignatureSender(nameTokens: [], bracketedWords: [], signedFirstName: nil, address: nil)

    private init(nameTokens: [String], bracketedWords: Set<String>, signedFirstName: String?, address: String?) {
        self.nameTokens = nameTokens
        self.bracketedWords = bracketedWords
        self.signedFirstName = signedFirstName
        self.address = address
    }

    init(displayName: String?, address: String?) {
        let name = Self.nameEvidence(from: displayName)
        self.init(
            nameTokens: name.tokens, bracketedWords: name.bracketed, signedFirstName: nil,
            address: Self.addressEvidence(from: address)
        )
    }

    /// The sender of a stored or fetched message, from its own header fields. Own mail is
    /// always `.unknown`: the text is the user's, and it must derive exactly as it did when
    /// it was typed (`OwnTextSignOffPolicy`, and the echo's bubble reading as the optimistic
    /// one did).
    static func of(senderName: String?, senderEmail: String?, isFromMe: Bool) -> SignatureSender {
        isFromMe ? .unknown : SignatureSender(displayName: senderName, address: senderEmail)
    }

    var isUnknown: Bool {
        nameTokens.isEmpty && address == nil
    }

    /// What an in-memory cache key carries for a value derived with this sender. A refetch can
    /// rewrite a row's From name, address and own flag, so a key that holds only the message
    /// ID would hand back a value derived for the sender the row had before. A digest and not
    /// the text, so no key holds a name or an address.
    var cacheKeyComponent: String {
        guard !isUnknown else { return "unknown" }
        // Each word is written with its length, so no two senders share a canonical form.
        func written(_ words: [String]) -> String { words.map { "\($0.utf8.count):\($0)" }.joined() + "|" }
        let canonical = written(nameTokens) + written(bracketedWords.sorted()) + (address ?? "")
        return SHA256.hash(data: Data(canonical.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: - Name

    /// The longest row `isOwnNameRow` reads, in UTF-16 units, and the longest display name
    /// `nameEvidence(from:)` does: nothing longer is a name row, and the bound keeps each
    /// question's cost fixed however long a sender makes a line.
    static let maximumRowUTF16Count = 400

    /// The longest name part of a row, in UTF-16 units, and the longest display name once it
    /// is cleaned, in characters (`SignatureSignOffPolicy.nameNormalizationMaxLength` is the
    /// same number: its pronoun pass leaves a longer line alone).
    static let maximumNameLength = 80

    /// The most words a row's name part holds, initials and honorifics included.
    static let maximumNamePartWordCount = 6

    /// The most words a row may hold between the sender's first and last name words that the
    /// header's name lacks: a middle name or two.
    static let maximumMiddleTokenCount = 2

    private static let honorifics: Set<String> = ["dr", "mr", "mrs", "ms", "prof"]
    private static let nameSuffixes: Set<String> = ["jr", "sr", "ii", "iii", "phd", "md", "cpa", "esq"]

    /// The marks that end a row's name part: what follows one is a title, a firm, pronouns or
    /// a contact detail ("Jane Smith, Director", "Jane Smith | 555-0100", "Jane Smith (she/her)").
    /// A hyphen ends it only between two spaces, so a hyphenated name stays whole.
    private static let namePartSeparators: Set<Unicode.Scalar> = [
        ",", "|", "\u{2022}", "\u{00B7}", "\u{2013}", "\u{2014}", "(", "[", "/"
    ]

    private static let wordEdgePunctuation = CharacterSet.punctuationCharacters.union(.symbols)

    /// The words of a display name that can name a row, or none where the name is no evidence.
    ///
    /// Read without bidi controls, a parenthesised or bracketed part ("Jane Smith (Example
    /// Corp)"), anything after " via " ("Jane Smith via Example Docs") and a trailing pronoun
    /// set; quotes around the name go with the punctuation at its words' ends, and an
    /// apostrophe inside a word stays. "Smith, Jane" is read as "Jane Smith" where one
    /// comma has one to three words on each side. There is evidence only where at least
    /// two name words are left, the cleaned name is at most `maximumNameLength` characters,
    /// and the name is not address-shaped: one word ("Jane", "Billing") names too many rows,
    /// and a name that is, or holds, an address is no name.
    ///
    /// A limit, on the side of no evidence: a credential the header writes after a comma that
    /// `nameSuffixes` does not list ("Jane Smith, RN"), and a firm there ("Jane Smith, Example
    /// Corp"), are read as more name words, and no row holds them in that order. An
    /// organisation's two-word name ("Example Billing") is evidence like a person's; what
    /// keeps it from taking a body line is that a row must be those words and nothing else
    /// (`isOwnNameRow`).
    private static func nameEvidence(from displayName: String?) -> (tokens: [String], bracketed: Set<String>) {
        guard let displayName else { return ([], []) }
        var name = EmailNormalizer.strippingBidiControls(displayName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= maximumRowUTF16Count,
              !EmailNormalizer.isEmailAddressShapedDisplayName(name) else { return ([], []) }

        let parts = splittingBracketedParts(name)
        name = parts.name
        if let via = name.range(of: " via ") {
            name = String(name[..<via.lowerBound])
        }
        name = givenNameFirst(SignatureSignOffPolicy.nameLineForNameTest(name))
        guard name.count <= maximumNameLength else { return ([], []) }

        var tokens = nameTokens(in: name)
        guard tokens.count >= 2 else { return ([], []) }
        // A directory numbers people who share a name ("Sandy1 Lin"); they sign without it.
        let unnumbered = tokens[0].trimmingCharacters(in: .decimalDigits)
        if tokens[0].hasPrefix(unnumbered), unnumbered.count >= 2 { tokens[0] = unnumbered }
        return (tokens, Set(bareWords(in: parts.bracketed)))
    }

    /// `name` without each part that runs from an opening parenthesis or bracket to the next
    /// closing one, and without the white space before it, and what those parts hold. A part that
    /// is never closed stays in the name. One pass: each scalar is appended once and moved at most
    /// once, so a name of nothing but opening brackets is read once.
    private static func splittingBracketedParts(_ name: String) -> (name: String, bracketed: String) {
        var kept: [Unicode.Scalar] = []
        var bracketed = String.UnicodeScalarView()
        /// Where the open part, and the white space before it, starts in `kept`.
        var openPartStart: Int?
        for scalar in name.unicodeScalars {
            if let start = openPartStart {
                if scalar == ")" || scalar == "]" {
                    // The bracket that opened the part goes with it, so two parts stay apart.
                    bracketed.append(contentsOf: kept[start...])
                    kept.removeSubrange(start...)
                    openPartStart = nil
                } else {
                    kept.append(scalar)
                }
            } else if scalar == "(" || scalar == "[" {
                var start = kept.count
                while start > 0, kept[start - 1].properties.isWhitespace {
                    start -= 1
                }
                openPartStart = start
                kept.append(scalar)
            } else {
                kept.append(scalar)
            }
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: kept)
        return (String(view), String(bracketed))
    }

    /// "Smith, Jane" as "Jane Smith": one comma, one to three words on each side.
    private static func givenNameFirst(_ name: String) -> String {
        let parts = name.unicodeScalars.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return name }
        let family = String(String.UnicodeScalarView(parts[0]))
        let given = String(String.UnicodeScalarView(parts[1]))
        guard (1...3).contains(words(in: family).count), (1...3).contains(words(in: given).count) else {
            return name
        }
        return given + " " + family
    }

    private static func words(in text: String) -> [String] {
        text.unicodeScalars
            .split(whereSeparator: { $0.properties.isWhitespace })
            .map { String(String.UnicodeScalarView($0)) }
    }

    private static func folded(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// The words of `text` with nothing but letters, marks and digits in them, folded: two in
    /// "林小明_Example", where `words(in:)` reads one.
    private static func bareWords(in text: String) -> [String] {
        text.unicodeScalars
            .split(whereSeparator: { !isLetterOrDigit($0) })
            .map { folded(String(String.UnicodeScalarView($0))) }
    }

    /// The name words of `text`, in order. A word is what stands between white space, read
    /// without the punctuation at its ends and folded for case and diacritics, with a
    /// typographic apostrophe read as the plain one ("O’Neil" is "O'Neil"). A word of fewer
    /// than two letters is no name word (an initial, a number, a mark), and neither is an
    /// honorific or a suffix, with or without its full stops ("Dr.", "Ph.D.").
    private static func nameTokens(in text: String) -> [String] {
        words(in: text).compactMap { word in
            let folded = Self.folded(word)
                .replacingOccurrences(of: "\u{2019}", with: "'")
                .replacingOccurrences(of: "\u{02BC}", with: "'")
            let bare = folded.trimmingCharacters(in: wordEdgePunctuation)
            guard bare.unicodeScalars.lazy.filter(CharacterSet.letters.contains).count >= 2 else { return nil }
            let undotted = bare.replacingOccurrences(of: ".", with: "")
            guard !honorifics.contains(undotted), !nameSuffixes.contains(undotted) else { return nil }
            return bare
        }
    }

    /// The row up to its first separator, or nil where that part is longer than
    /// `maximumNameLength` UTF-16 units. Read by scalar, and stopped at the bound, so a
    /// combining mark after a comma hides no separator and a long row is not read to its end.
    private static func namePart(of row: String) -> String? {
        let scalars = row.unicodeScalars
        var part = String.UnicodeScalarView()
        var utf16Count = 0
        var previous: Unicode.Scalar?
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            let next = scalars.index(after: index)
            if namePartSeparators.contains(scalar) { break }
            if scalar == "-", let previous, previous.properties.isWhitespace,
               next < scalars.endIndex, scalars[next].properties.isWhitespace {
                break
            }
            utf16Count += UTF16.width(scalar)
            guard utf16Count <= maximumNameLength else { return nil }
            part.append(scalar)
            previous = scalar
            index = next
        }
        return String(part)
    }

    /// Whether `text` is a row of a signature that names the sender: "Jane Smith", "JANE
    /// SMITH", "Jane Q. Smith (she/her)", "Dr. Jane Smith, PhD", "Jane Smith | Director".
    ///
    /// The row is read without a trailing pronoun set, then up to its first separator
    /// (`namePartSeparators`). That name part holds at most `maximumNamePartWordCount` words,
    /// and its name words must open with the sender's first and close with the sender's last,
    /// hold all of the sender's in the sender's order, and hold at most
    /// `maximumMiddleTokenCount` others, which then lie between them (a middle name). A word
    /// before the name, or after it with no separator, makes the row no name row: "Call Jane
    /// Smith", "Name: Jane Smith", "Jane Smith will call", and, for a sender named Will Grant,
    /// "Will grant access tomorrow". A set of the name's words anywhere in the row took each of
    /// those.
    ///
    /// The name may also stand after the row's one bar, where the header itself writes in brackets
    /// what stands before it (`rowAfterItsBar(_:)`: "林小明 | Sandy Lin"). A first name shorter than
    /// the header's is another name here: a message signed so is read for its sender by
    /// `asSigned(in:text:holdsOwnAddress:)`.
    ///
    /// What follows the separator is the title and is not compared, but the whole row must
    /// still be a field and not a sentence that opens with the name ("Jane Smith, our CFO,
    /// will join us on Thursday"): not typed text (`EmailDOMQuoteRemover.readsAsTypedText`,
    /// which also bounds its words at `maximumSignatureFieldWords`) and not in the author's
    /// voice (`isInTheAuthorsVoice`), and with no figure but a contact detail's
    /// (`holdsFigureOfItsOwn`).
    ///
    /// A row longer than `maximumRowUTF16Count` units, or whose name part is longer than
    /// `maximumNameLength`, is refused before anything is folded: the scan asks this of
    /// every row it reaches.
    func isOwnNameRow(_ text: String) -> Bool {
        guard !nameTokens.isEmpty else { return false }
        let row = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !row.isEmpty, row.utf16.count <= Self.maximumRowUTF16Count,
              opensWithOwnName(row) || rowAfterItsBar(row).map(opensWithOwnName) == true,
              !Self.holdsFigureOfItsOwn(row) else { return false }
        return !EmailDOMQuoteRemover.readsAsTypedText(row) && !EmailDOMQuoteRemover.isInTheAuthorsVoice(row)
    }

    private func opensWithOwnName(_ row: String) -> Bool {
        guard let part = Self.namePart(of: SignatureSignOffPolicy.nameLineForNameTest(row)),
              Self.words(in: part).count <= Self.maximumNamePartWordCount else { return false }
        return holdsOwnName(Self.nameTokens(in: part))
    }

    /// What follows the row's one bar, where every word before the bar is one the header writes in
    /// brackets beside the name: the name in another script, or the firm.
    ///
    /// The header has to say so (code review of PR 773). Anything else before a bar is a form's
    /// label ("Guest | Jane Smith") or the author's own words: unwrapping plain text joins the last
    /// line of a message to a name row that opens with a letter that has no case ("Approved 林小明 |
    /// Sandy Lin"), and the answer went with the signature.
    private func rowAfterItsBar(_ row: String) -> String? {
        let sides = row.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard sides.count == 2 else { return nil }
        let before = Self.bareWords(in: String(sides[0]))
        guard !before.isEmpty, before.allSatisfy(bracketedWords.contains) else { return nil }
        return String(sides[1])
    }

    /// Whether `text` is the sender's own name row with nothing after the name but a pronoun
    /// set: the row a sign-off keeps ("Thanks," over "Diane Lane").
    func isOwnNameAlone(_ text: String) -> Bool {
        guard isOwnNameRow(text) else { return false }
        let name = SignatureSignOffPolicy.nameLineForNameTest(text.trimmingCharacters(in: .whitespacesAndNewlines))
        return Self.namePart(of: name) == name
    }

    /// Whether `row` holds a figure that is no part of a phone number, an address or a link:
    /// "Harbor Dental $450.00", "Harbor Dental #20418", "Harbor Dental - 12/29/2026". A figure is
    /// what such a row was typed for, and a number is no name word, so the name was read past it
    /// and the amount went with the signature (review comment on PR 771).
    ///
    /// The doubt goes to the text: a phone number written in no form `phoneNumberPattern` knows, a
    /// suite, a class year, and a firm with a figure in its name leave the row to the rules that
    /// read no sender.
    private static func holdsFigureOfItsOwn(_ row: String) -> Bool {
        guard row.rangeOfCharacter(from: .decimalDigits) != nil else { return false }
        let withoutAddresses = words(in: row)
            .filter { !$0.contains("@") && !$0.contains("://") && !$0.lowercased().hasPrefix("www.") }
            .joined(separator: " ")
        return withoutAddresses
            .replacingOccurrences(of: phoneNumberPattern, with: " ", options: [.regularExpression, .caseInsensitive])
            .rangeOfCharacter(from: .decimalDigits) != nil
    }

    /// A phone number written as one: ten digits in groups, with or without the country's 1, or
    /// "+", a country code and groups; an extension may follow. Bare digits are no phone number
    /// here, because an order's number is written so. Every repeat is bounded, and the row it is
    /// asked of is at most `maximumRowUTF16Count` units.
    private static let phoneNumberPattern =
        #"(?<![\p{L}\p{N}\p{Sc}#.,-])(?:(?:\+?1[ .-]?)?(?:\([0-9]{3}\) ?|[0-9]{3}[ .-])[0-9]{3}[ .-][0-9]{4}"# +
        #"|\+[0-9]{1,3}(?:[ .()-]{1,2}[0-9]{1,4}){2,6})"# +
        #"(?: ?(?:x|ext\.?|extension) ?[0-9]{1,6})?(?![\p{L}\p{N}])"#

    private func holdsOwnName(_ rowTokens: [String]) -> Bool {
        guard let first = rowTokens.first, first == nameTokens.first || first == signedFirstName,
              rowTokens.last == nameTokens.last else { return false }
        var matched = 1
        var others = 0
        for token in rowTokens.dropFirst() {
            if matched < nameTokens.count, token == nameTokens[matched] {
                matched += 1
            } else {
                others += 1
            }
        }
        return matched == nameTokens.count && others <= Self.maximumMiddleTokenCount
    }

    // MARK: - A shortened first name

    /// This sender, known also by the first name the message is signed with, where that is a short
    /// form of the header's ("Jeff Palmer, CFA" from "Palmer, Jeffrey") or the header's is one of it.
    /// It names every row it did, so what goes with it includes what goes without.
    ///
    /// The name alone does not say so. A relative shares the surname and often the start of the
    /// first name (Don and Donna, Daniel and Danielle, Wei and Weimin), and such a person's card,
    /// passed on by the author, went as the author's own signature (code review of PR 773). So the
    /// first address at or under the row must be the sender's own.
    ///
    /// The rows are read from the last up. A row that is the sender's name as the header has it ends
    /// the look, because the message is signed with that; so does a sign-off, because what stands
    /// above it is not what the rows under it sign.
    ///
    /// - Parameters:
    ///   - rows: the message's last rows, as far up as the caller's scan reads.
    ///   - holdsOwnAddress: whether the row at an index holds the sender's own address, or nil where
    ///     it holds no address.
    func asSigned(in rows: ClosedRange<Int>, text: (Int) -> String, holdsOwnAddress: (Int) -> Bool?) -> SignatureSender {
        guard address != nil, !nameTokens.isEmpty else { return self }
        var standsOverOwnAddress = false
        for index in rows.reversed() {
            let row = text(index)
            guard !row.isEmpty else { continue }
            if let isOwn = holdsOwnAddress(index) { standsOverOwnAddress = isOwn }
            if isOwnNameRow(row) || EmailDOMQuoteRemover.isLikelySignOffLine(row) { return self }
            if standsOverOwnAddress, let first = formOfFirstName(opening: row) {
                let signed = SignatureSender(
                    nameTokens: nameTokens, bracketedWords: bracketedWords, signedFirstName: first, address: address
                )
                if signed.isOwnNameRow(row) { return signed }
            }
        }
        return self
    }

    /// The first name `row` opens with, where that is a shorter or a longer form of the sender's.
    private func formOfFirstName(opening row: String) -> String? {
        guard row.utf16.count <= Self.maximumRowUTF16Count,
              let part = Self.namePart(of: SignatureSignOffPolicy.nameLineForNameTest(row)),
              let first = Self.nameTokens(in: part).first, let own = nameTokens.first else { return nil }
        return Self.isShortForm(first, of: own) || Self.isShortForm(own, of: first) ? first : nil
    }

    /// Whether `short` is how `name` starts: three letters or more, with two or more left off. Only
    /// letters are left off, so "Mary" is not short for "Mary-Jane". A short form that is no start of
    /// the name ("Bill") matches nothing.
    private static func isShortForm(_ short: String, of name: String) -> Bool {
        short.count >= 3 && name.count >= short.count + 2 && name.hasPrefix(short) &&
            name.dropFirst(short.count).allSatisfy(\.isLetter)
    }

    // MARK: - Address

    /// RFC 5321's limit on an address. Nothing longer is compared, which also bounds
    /// `holdsOwnAddress(_:)`'s search at this many comparisons a position.
    private static let maximumAddressUTF16Count = 254

    private static func addressEvidence(from address: String?) -> String? {
        guard let trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.utf16.count <= maximumAddressUTF16Count,
              trimmed.unicodeScalars.lazy.filter({ $0 == "@" }).count == 1 else { return nil }
        return trimmed.lowercased()
    }

    /// Whether `text` holds the sender's own address as a whole address, in any case: not
    /// the tail of a longer local part ("x.jane@example.com") and not the head of a longer
    /// domain ("jane@example.com.au", "jane@example.community"). So the scalar before it is
    /// no letter, digit or local-part mark, and the one after it is no letter, digit or
    /// hyphen, nor a full stop with a letter after it. A sentence's full stop after the
    /// address ends it.
    func holdsOwnAddress(_ text: String) -> Bool {
        guard let address else { return false }
        let haystack = Array(text.lowercased().unicodeScalars)
        let needle = Array(address.unicodeScalars)
        guard let needleStart = needle.first, haystack.count >= needle.count else { return false }

        for start in 0...(haystack.count - needle.count) where haystack[start] == needleStart {
            let end = start + needle.count
            guard haystack[start..<end].elementsEqual(needle) else { continue }
            if start > 0, Self.isLocalPartScalar(haystack[start - 1]) { continue }
            if end < haystack.count {
                let following = haystack[end]
                if Self.isLetterOrDigit(following) || following == "-" { continue }
                if following == ".", end + 1 < haystack.count, CharacterSet.letters.contains(haystack[end + 1]) {
                    continue
                }
            }
            return true
        }
        return false
    }

    /// Whether a link's target is a `mailto:` to the sender's own address: the scheme in any
    /// case, any of the recipients before the query, percent-decoded, equal to the whole
    /// address.
    func holdsOwnAddress(inLinkTarget rawTarget: String) -> Bool {
        guard let address else { return false }
        let target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = "mailto:"
        guard target.utf8.count > scheme.utf8.count,
              target.utf8.prefix(scheme.utf8.count).elementsEqual(scheme.utf8, by: { Self.asciiLowercased($0) == $1 })
        else { return false }
        let recipients = target.utf8.dropFirst(scheme.utf8.count).prefix(while: { $0 != UInt8(ascii: "?") })
        return recipients.split(separator: UInt8(ascii: ",")).contains { recipient in
            guard let written = String(recipient) else { return false }
            return Self.addressEvidence(from: written.removingPercentEncoding ?? written) == address
        }
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 0x20 : byte
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar)
    }

    private static func isLocalPartScalar(_ scalar: Unicode.Scalar) -> Bool {
        isLetterOrDigit(scalar) || "._%+-".unicodeScalars.contains(scalar)
    }
}
