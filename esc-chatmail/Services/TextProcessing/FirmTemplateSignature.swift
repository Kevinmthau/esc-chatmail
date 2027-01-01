import Foundation

/// Two firms' signature templates, each recognized whole or not at all.
///
/// Both stood in the bubble with no sign-off above them (reported 2026-12-30, build 863, from
/// Outlook; names and numbers changed). The signature passes read a block from its last row up and
/// stop at the first row they cannot place, and each of these holds some: a bank's mail code before
/// a street address, a street address in Chinese, a phone under "DID:".
///
/// Nothing here teaches those passes a new row or a new form of the sender's name. That was tried,
/// and two reviews of PR 773 found what it carried them into: appointments, a list of people, a
/// form, an address given as the answer and a relative's contact card, each removed as a signature.
/// So a block is taken here only where every row from the sender's name to the end of the message
/// is a row of one template, and that template's own mark is among them. Any other block is left to
/// the passes, which answer as they did before this type existed. Nor are they asked about what
/// stands above a block that was taken: with the block below it they left it alone, and as the end of
/// the text they took it for a signature ("Sent via FedEx this morning.", a colleague's card). The
/// bubble's text is always their own answer for the whole message or a shorter start of it.
///
/// - **The bank's**: the sender's name, a title right under it, then titles, firms, addresses and
///   phones, the sender's own address among them. Its mark is the bank's code for an office before
///   that office's address: "NY5-529-04-10, 300 Example Road, Melville, NY 11747".
/// - **In two scripts**: "林小明 | Sandy Lin", both names the From header's, over a line of dashes,
///   then contact rows alone. The two names and the dashes are its mark. Its people fill the rows
///   in differently, and each way is named below: the address on one row or as a road over its
///   district, the country's code with a "+" or none (second report, 2027-01-01, build 866).
///
/// To take another template, add it here with a mark of its own. Never drop a mark, and never let a
/// row through that no pattern below names.
enum FirmTemplateSignature {
    /// A line of the message, and where its links go.
    struct Row {
        let text: String
        let linkTargets: [String]
    }

    struct Match: Equatable {
        /// The row with the sender's name.
        let nameRow: Int
        /// The first row to remove: the name, or the row below it where a sign-off stands above
        /// the name, because the message is signed with it.
        let firstRow: Int
        /// Whether the template draws the firm's logo above the name.
        let hasLogoAbove: Bool
    }

    private enum Kind {
        case title, firm, building, city, mailCodeAddress, address, street, district, phone, site, ownAddress, dashes
    }

    /// The most rows a template holds below the name; the longer of the two reported has 11.
    private static let maximumRowCount = 24
    /// Nothing longer is a row of a template, so no pattern reads a longer one.
    private static let maximumRowUTF16Count = 160
    /// How far up from its last row a template is looked for, blank lines included, as the DOM scan
    /// looks for a signature: what removes the rows reads the whole range once for each blank one.
    private static let maximumLineCount = 80
    /// The longest message above the name that is asked whether it points at the rows. News of a move
    /// opens a message as often as it ends one, so a longer one is not asked in part: it keeps the rows.
    private static let maximumMessageUTF16Count = 16_000

    /// The template that ends with the row at `last`, or nil.
    ///
    /// - Parameters:
    ///   - row: the message's row at an index from 0 to `last`, asked from `last` up.
    ///   - above: every visible line of the message above the row at an index, the last one first, or
    ///     nil where the rows from there down are not how the message ends.
    static func match(
        endingAt last: Int, sender: SignatureSender, row: (Int) -> Row, above: (Int) -> [String]?
    ) -> Match? {
        guard !sender.isUnknown, sender.hasFirmTemplates else { return nil }
        // From the last row up, so its last element is the nearest below the row at hand.
        var below: [(index: Int, kind: Kind)] = []
        for index in stride(from: last, through: max(0, last - maximumLineCount), by: -1) {
            let line = row(index)
            guard let text = rowText(line.text) else { return nil }
            if text.isEmpty { continue }
            if let first = below.last?.index, let hasLogoAbove = template(headedBy: text, sender: sender, kinds: below.reversed().map(\.kind)) {
                guard line.linkTargets.allSatisfy(\.isEmpty),
                      let message = above(index), let isUnderSignOff = signsUnderSignOff(message, sender: sender) else { return nil }
                return Match(nameRow: index, firstRow: isUnderSignOff ? first : index, hasLogoAbove: hasLogoAbove)
            }
            // A template's city stands under its building, and its district under its street, so either
            // under anything else was typed, and so was a building or a street over anything else.
            guard below.count < maximumRowCount, let kind = kind(of: text, linkTargets: line.linkTargets, sender: sender),
                  (kind == .building) == (below.last?.kind == .city), (kind == .street) == (below.last?.kind == .district) else { return nil }
            below.append((index, kind))
        }
        return nil
    }

    /// The template at the end of a plain-text message, to be taken off what the passes made of it.
    struct PlainTextEnding {
        /// The template from the name down, or from its logo's marker, without white space.
        fileprivate let rows: [Unicode.Scalar]
        /// How much of it stays: down to the name, where the message is signed with it.
        fileprivate let keptCount: Int
        /// The end of what stands above the template, without white space.
        fileprivate let above: [Unicode.Scalar]

        /// `derived` without the template's rows. The passes join rows and may have cut any number of
        /// the template's last ones, so what they show of it is how the text ends, after what stands
        /// above it. Letters alone do not say so: over a template the passes took whole, the text ends
        /// in the name its author typed, and "Jeff" is how "Jeff Palmer, CFA" begins. Where they show
        /// none of the template, `derived` is the answer as it is.
        func removed(from derived: String) -> String {
            let scalars = derived.unicodeScalars
            let visible = scalars.indices.filter { !scalars[$0].properties.isWhitespace }
            let start = (max(above.count, visible.count - rows.count)..<max(above.count, visible.count)).first { start in
                visible.count - start > keptCount && zip(visible[start...], rows).allSatisfy { scalars[$0] == $1 } &&
                    zip(visible[(start - above.count)..<start], above).allSatisfy { scalars[$0] == $1 }
            }
            guard let start else { return derived }
            return derived[..<visible[start + keptCount]].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// How much of the text above a template its end is known by.
    private static let aboveCount = 64

    /// The template that ends `text`, a plain-text message with its lines as they came: unwrapping
    /// joins a template's rows (`TextProcessing.unwrapEmailLineBreaks`).
    static func ending(of text: String, sender: SignatureSender) -> PlainTextEnding? {
        guard !sender.isUnknown else { return nil }
        let lines = PlainTextSignatureRemover.withoutTrailingLegalDisclaimer(TextProcessing.normalizeLineEndings(text))
            .components(separatedBy: "\n")
        guard let found = match(endingAt: lines.count - 1, sender: sender, row: { plainTextRow(lines[$0]) }, above: {
            lines[..<$0].reversed().map { plainTextRow($0).text }
        }) else { return nil }
        func visible(_ lines: ArraySlice<String>) -> [Unicode.Scalar] {
            lines.flatMap { $0.unicodeScalars.filter { !$0.properties.isWhitespace } }
        }
        var top = found.nameRow
        // The logo's marker, "[cid:image001.png@01DC7A5D.2F3B4C10]", goes or stays with the name below it.
        if found.hasLogoAbove, let above = lines[..<top].lastIndex(where: { !$0.trimmingCharacters(in: edgeSet).isEmpty }),
           isLogoMarker(lines[above].trimmingCharacters(in: edgeSet)) {
            top = above
        }
        let keepsName = found.firstRow != found.nameRow
        var above: [Unicode.Scalar] = []
        for line in lines[..<top].reversed() where above.count < aboveCount { above = visible([line]) + above }
        return PlainTextEnding(
            rows: visible(lines[top...]), keptCount: keepsName ? visible(lines[top..<found.firstRow]).count : 0,
            above: above.suffix(aboveCount)
        )
    }

    /// Whether `line` is how plain text writes a picture, with its link, and nothing else: words beside
    /// one are the author's.
    private static func isLogoMarker(_ line: String) -> Bool {
        line.utf16.count <= 4 * maximumRowUTF16Count && matches(logoMarkerPattern, line)
    }

    private static let logoMarkerPattern = try? NSRegularExpression(
        pattern: #"^\[cid:[^\[\]\s]+\](?: ?<https?://[^<>\s]+>)?$"#, options: [.caseInsensitive]
    )

    /// A line of plain text as a row. Outlook writes a link's target after its text:
    /// "jane@example.com<mailto:jane@example.com>".
    private static func plainTextRow(_ line: String) -> Row {
        guard line.utf16.count <= 4 * maximumRowUTF16Count, line.contains("<"), let writtenLinkPattern else { return Row(text: line, linkTargets: []) }
        let whole = NSRange(location: 0, length: line.utf16.count)
        return Row(
            text: writtenLinkPattern.stringByReplacingMatches(in: line, range: whole, withTemplate: ""),
            linkTargets: writtenLinkPattern.matches(in: line, range: whole).map { (line as NSString).substring(with: $0.range(at: 1)) }
        )
    }

    private static let writtenLinkPattern = try? NSRegularExpression(
        pattern: #" ?<((?:mailto:|tel:|https?://)[^<>\s]+)>"#, options: [.caseInsensitive]
    )

    /// Whether `name` heads one of the templates over rows of these kinds, and then whether that one
    /// has a logo above it.
    private static func template(headedBy name: String, sender: SignatureSender, kinds: [Kind]) -> Bool? {
        switch kinds.first {
        case .title where kinds.contains(.mailCodeAddress) && kinds.contains(.ownAddress) && kinds.contains(.phone) &&
            kinds.allSatisfy({ [.title, .firm, .building, .city, .mailCodeAddress, .phone, .ownAddress].contains($0) }):
            return sender.isTemplateName(name) ? false : nil
        case .dashes where kinds.dropFirst().allSatisfy({ [.phone, .address, .street, .district, .site, .ownAddress].contains($0) }) &&
            kinds.count(where: { $0 == .phone }) >= 2 && kinds.count(where: { $0 == .site }) <= 1:
            return sender.isNameInTwoScripts(name) ? true : nil
        default:
            return nil
        }
    }

    /// Whether the name stands under a sign-off, or nil where the message above keeps the rows: there is
    /// none; its last line introduces them, as it does for every pass
    /// (`SignatureSignOffPolicy.isAuthoredLeadInLine`), or is another person's contact row, and then the
    /// sender's is the last entry of a list; or it points at them (`pointingPattern`).
    ///
    /// - Parameter above: the lines above the name, the last one first.
    private static func signsUnderSignOff(_ above: [String], sender: SignatureSender) -> Bool? {
        var isUnderSignOff = false
        var message: [String] = []
        for line in above {
            let line = line.trimmingCharacters(in: edgeSet)
            // Plain text has the logo's marker where HTML has the logo.
            if line.isEmpty || isLogoMarker(line) { continue }
            if message.isEmpty, isSignOff(line) {
                isUnderSignOff = true
            } else {
                message.append(line)
            }
        }
        guard let last = message.first else { return isUnderSignOff ? true : nil }
        let text = message.reversed().joined(separator: " ")
        guard text.utf16.count <= maximumMessageUTF16Count,
              !SignatureSignOffPolicy.isAuthoredLeadInLine(last), !isContactRow(last, sender: sender),
              !matches(pointingPattern, text), !matches(chinesePointingPattern, text.filter { $0 != " " }) else { return nil }
        return isUnderSignOff
    }

    private static func isSignOff(_ line: String) -> Bool {
        guard line.utf16.count <= maximumRowUTF16Count else { return false }
        let phrase = line.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        // Business mail from Taiwan closes with "BR," as often as with the words it stands for.
        return phrase == "br" || SignaturePatterns.signOffPhrases.contains(phrase)
    }

    /// Whether the message's last line is a contact row, by these patterns or by the passes' own test.
    /// A line that is a link to a page is none: it is what the author is sending. That test reads a run
    /// of spaces once for each place in it, so it is asked only of what may be a row, with single spaces.
    ///
    /// A road and a district are rows of the one template, each only with the other (`match`), and above
    /// a block neither is asked as one: "Xinyi District, Taipei City" as a message's last line is where
    /// the author will be. Read as another person's row it kept the whole block under it, which went
    /// before either was a kind (code review of PR 776), so the passes' own test answers for both, as it
    /// did then.
    private static func isContactRow(_ line: String, sender: SignatureSender) -> Bool {
        guard let text = rowText(line) else { return false }
        if let kind = kind(of: text, linkTargets: [], sender: sender), ![.street, .district].contains(kind) {
            return ![.title, .firm, .dashes].contains(kind)
        }
        return !matches(pagePattern, text) && EmailDOMQuoteRemover.isTrailingSignatureContactLine(text)
    }

    private static let pagePattern = try? NSRegularExpression(pattern: #"://|^www\.\S+/\S"#, options: [.caseInsensitive])

    // MARK: - Rows

    /// White space, and the marks that show nothing: a line of those alone is no message.
    private static let edgeSet = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    /// A row as the patterns read it, with single spaces, or nil where it is too long to be one.
    private static func rowText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: edgeSet)
        guard trimmed.utf16.count <= maximumRowUTF16Count else { return nil }
        return RegexSanitizer.replace(in: trimmed, regex: RegexSanitizer.whitespaceRunRegex, with: " ")
    }

    private static func kind(of text: String, linkTargets: [String], sender: SignatureSender) -> Kind? {
        let targets = linkTargets.filter { !$0.isEmpty }
        if matches(phonePattern, text) {
            return targets.allSatisfy { $0.lowercased().hasPrefix("tel:") } ? .phone : nil
        }
        if let address = sender.address, text.lowercased() == address {
            return targets.allSatisfy(sender.holdsOwnAddress(inLinkTarget:)) ? .ownAddress : nil
        }
        if matches(sitePattern, text) {
            return targets.allSatisfy { isPage($0, onSite: text) } ? .site : nil
        }
        guard targets.isEmpty else { return nil }
        if matches(dashesPattern, text) { return .dashes }
        if matches(mailCodeAddressPattern, text) { return .mailCodeAddress }
        if matches(cityPattern, text) { return .city }
        if matches(buildingPattern, text) { return .building }
        // Word puts a house number between Chinese words in a span of its own, which reads as a space.
        if matches(taiwanAddressPattern, text) || matches(chineseAddressPattern, text.filter { $0 != " " }) { return .address }
        if matches(taiwanStreetPattern, text) { return .street }
        if matches(taiwanDistrictPattern, text) { return .district }
        if matches(firmPattern, text) { return .firm }
        return matches(titlePattern, text) ? .title : nil
    }

    /// Whether a link goes to the site that `row` names ("www.example.com"), to its front page or any
    /// other: the site's row and the logo do.
    static func isPage(_ target: String, onSite row: String) -> Bool {
        func site(_ host: String?) -> String? {
            host.map { $0.lowercased() }.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        }
        guard target.utf16.count <= 4 * maximumRowUTF16Count, matches(sitePattern, row), let host = site(URLComponents(string: target)?.host) else { return false }
        return host == site(URLComponents(string: row.contains("://") ? row : "http://" + row)?.host)
    }

    private static func matches(_ pattern: NSRegularExpression?, _ text: String) -> Bool {
        pattern?.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    // Each is asked of a row of at most `maximumRowUTF16Count` units, whole.

    /// Up to four numbers, each under a label: "T: 212-555-0127 | M: 917.555.0177", "Tel:
    /// +886.2.5555.9001 EXT:35002", "DID: +886.2.5555.5002", "Taiwan M: +886.955.555.002". A number
    /// with no label, or one under a label neither template prints ("Cell:", "C:"), is the message.
    ///
    /// A country's code of three digits may stand with no "+" where a mark parts it from the area's,
    /// which is then as short as the one digit it is in Taipei, and "(MVPN)", the firm's own mobile
    /// network, may follow the number: "T: 886.2.5555.9001 EXT:35002 (MVPN)" (reported 2027-01-01,
    /// build 866). The code is the reported one's length and no shorter: one or two digits before a
    /// single one are a date or an hour typed under a label ("M: 4.1.2027 14.00", "M: 9-5 10-12"), and
    /// taken as a number such a row went with the block (code review of PR 776).
    private static let phonePattern: NSRegularExpression? = {
        let label = "(?:Tel|Fax|DID|(?:(?:Taiwan|China|Hong Kong|Japan|Korea|Singapore|US|UK) )?[TMF])"
        let number = #"(?:\+\d{1,3}[ .-]?|\d{3}[ .-])?\(?\d{1,4}\)?(?:[ .-]\d{2,4}){2,4}(?: ?(?:x|ext\.?) ?:? ?\d{1,6})?(?: ?\(MVPN\))?"#
        let labelled = label + #" ?[:.] ?"# + number
        return try? NSRegularExpression(
            pattern: "^" + labelled + "(?: ?[|•·] ?" + labelled + "){0,3}$", options: [.caseInsensitive]
        )
    }()

    /// A title of the words such templates print and no others: "Senior Vice President", "Private
    /// Client Manager". The passes' own title test also takes "President | Bob Jones" and "Sales".
    private static let titlePattern = try? NSRegularExpression(
        pattern: "^(?:(?:First|Senior|Executive|Assistant|Associate|Managing|Vice|Private|Client|Wealth|Portfolio|Relationship|" +
            "Financial|Investment|Registered|Branch|Regional) )*(?:President|Director|Manager|Advisor|Associate|Analyst|Banker|Officer)$"
    )

    private static let sitePattern = try? NSRegularExpression(
        pattern: #"^(?:https?://)?www\.[a-z0-9-]+(?:\.[a-z0-9-]+)+/?$"#, options: [.caseInsensitive]
    )

    private static let dashesPattern = try? NSRegularExpression(pattern: "^[-_]{10,}$")

    /// The bank's code for an office opens with the letters of the state its address ends in, then
    /// has groups of three, two and two digits. An order's or a job's number before an address
    /// ("WO26-0412, 12 Elm Street, …") is written neither way.
    private static let mailCodeAddressPattern = try? NSRegularExpression(
        pattern: #"^([A-Z]{2})\d{1,2}-\d{3}-\d{2}-\d{2}, ?\d{1,6} [^,]{2,60}, ?\p{Lu}[\p{L}.' -]{1,30}, ?\1 \d{5}(?:-\d{4})?$"#
    )

    private static let cityPattern = try? NSRegularExpression(
        pattern: #"^\p{Lu}[\p{L}.' -]{1,30}, ?[A-Z]{2} \d{5}(?:-\d{4})?$"#
    )

    /// A building and its floor or suite, over the row of its city: "One Example Park, Floor 47".
    private static let buildingPattern = try? NSRegularExpression(
        pattern: #"^(?:One|Two|Three|Four|Five|\d{1,6}) \p{Lu}[^,\d]{1,60}, ?(?:(?:Suite|Floor) \d{1,5}[A-Z]?|\d{1,3}(?:st|nd|rd|th) Floor)$"#
    )

    /// "5F, No. 76, Example St.,Beitou District, Taipei City, Taiwan 112".
    private static let taiwanAddressPattern = try? NSRegularExpression(
        pattern: #"^(?:\d{1,3}F(?:-\d{1,2})?\.?, ?)?No\. ?\d{1,4}(?:-\d{1,3})?, ?[^,]{2,60}(?:, ?[^,]{2,40}){1,4}, ?Taiwan(?: \d{3,6})?$"#
    )

    /// The same address on two rows, as another of the firm's people writes it (reported 2027-01-01,
    /// build 866): "No. 76, Example St.," over "Beitou District, Taipei City 112". Each is a row only
    /// with the other (`match`): a house number and a road with no city under them are as often an
    /// order's line, and a district by itself is where someone will be.
    private static let taiwanStreetPattern = try? NSRegularExpression(
        pattern: #"^(?:\d{1,3}F(?:-\d{1,2})?\.?, ?)?No\. ?\d{1,4}(?:-\d{1,3})?, ?\p{Lu}[^,]{1,40} (?:St|Rd|Blvd|Ave|Ln)\.?,?$"#
    )

    /// A district and its city, each of up to three words that open with a capital, then the postal
    /// code, the country, both or neither.
    private static let taiwanDistrictPattern: NSRegularExpression? = {
        let name = #"\p{Lu}[\p{L}'’-]{1,20}(?: \p{Lu}[\p{L}'’-]{1,20}){0,2}"#
        return try? NSRegularExpression(
            pattern: "^" + name + #" (?:District|Dist\.), ?"# + name + #" City(?: \d{3,6})?(?:, ?Taiwan(?: \d{3,6})?)?$"#
        )
    }()

    /// City, district, street and house number, with a floor or none, asked of the row without its
    /// spaces: "台北市北投區範例街76號". 號 after a figure alone is as often a day of the month or an
    /// order's number.
    private static let chineseAddressPattern = try? NSRegularExpression(
        pattern: #"^(?:\d{3,6})?\p{Han}{2,3}[市巿縣县]\p{Han}{1,3}[區区鄉乡鎮镇市]\p{Han}{1,6}?(?:大道|[路街])"# +
            #"(?:[一二三四五六七八九十\d]{1,3}段)?(?:\d{1,4}巷)?(?:\d{1,4}弄)?\d{1,4}(?:[-之]\d{1,3})?[號号](?:\d{1,3}[樓楼](?:之\d{1,3})?)?$"#
    )

    /// A bank's or a company's name, "Bank of Example Private Bank" too, and the line a broker's template
    /// prints for the office that supervises it. No other small word is a name's here: with "for" among
    /// them "Encl. Operating Agreement for Harbor View LLC", typed below the block, went as one.
    private static let firmPattern = try? NSRegularExpression(
        pattern: #"^(?:Bank of )?(?:(?:\p{Lu}[\p{L}'’-]*,?|&) ){1,7}(?:Bank|Incorporated|Inc\.?|LLC|N\.A\.)$|^Office of Supervisory Jurisdiction$"#
    )

    /// A message that points at the rows below it: at an address, a number or contact details "below",
    /// "in my signature", "at this number", with "here are my", as new ("our new address"), at a place
    /// the rows give ("to our New York office"), or by stopping short of them ("My number is"). Those
    /// rows are what the author is sending, and without them the message points at nothing.
    ///
    /// HONEST SCOPE: it knows these words. Under any other line the rows go, one that only speaks of an
    /// office or a number among them ("Call my office with any questions."), as the rows of every
    /// signature the passes know do. What such a line shares with ordinary mail stays out of it: "See
    /// my answers below.", "See below.", "We have moved the call to Friday.", "Happy New Year from all of
    /// us at the office!"
    private static let pointingPattern: NSRegularExpression? = {
        let noun = "address(?:es)?|numbers?|phone|cell|mobile|fax|extension", card = "details|info|information|card"
        let own = #"(?:my|our) (?:[\w-]+ ){0,3}(?:\#(noun)|\#(card))"#
        let detail = #"(?:\#(noun)|direct (?:line|dial)|(?:my|our|contact) (?:[\w-]+ ){0,3}(?:\#(card)))"#
        // A full stop ends a sentence where a capital follows it ("my number in the U.S. is below"), but
        // for "St. Louis" and "Ms. Lee". No two of these take the same character: the search would double
        // at every "st." otherwise.
        let sameSentence = #"\b(?:[^.!?]|\.(?! (?-i:\p{Lu})|$)|(?<=\b(?:St|Mr|Ms|Mrs|Dr|Inc))\.(?= (?-i:\p{Lu}))){0,120}?\b"#
        let phrases = [
            #"\#(detail)\#(sameSentence)(?:below|at the (?:bottom|end) of)"#, #"below\#(sameSentence)\#(detail)"#,
            #"(?:my|our) e-?mail (?:is|and (?:[\w-]+ ){1,4}are) below"#, #"(?:using|use|at) the (?:[\w-]+ ){0,2}(?:details|info|information) below"#,
            #"\#(own) (?:is|are) as follows"#, #"(?:to|at) the following (?:[\w-]+ ){0,2}(?:address|numbers?)"#,
            #"(?:in|from|see) (?:my|our|the) (?:e-?mail )?signature|(?:in|see) (?:e-?mail )?signature(?! (?:page|card|form))"#,
            #"(?:to|at) (?:my|our) (?:[\w-]+ ){0,2}(?:offices?|branch|address|attention)"#,
            "(?:to|at|use) (?:this|these) (?:contact )?(?:address|numbers?|details|info|information)",
            #"(?:here(?:['’]s| is| are)|this is|use) \#(own)"#, #"(?:send|mail|ship|deliver|bring) (?:\w+ ){1,4}here"#,
            #"(?:my|our) (?:new|updated) (?:[\w-]+ ){0,2}(?:e-?mail|contact|card|\#(noun))"#,
            "(?:a|the) new (?:(?:phone|cell|mobile|direct|office|mailing|street|e-?mail) )?(?:address|number)",
            #"\#(own) (?:has|have) changed"#, "change of address(?! (?:form|request))", "(?:we(?: have|['’]ve)|(?:my|our) offices? (?:has|have)) moved(?: to|(?! ))",
            "update your (?:records|contacts|address book)", "(?:to|at|is|are)$"
        ]
        return try? NSRegularExpression(pattern: #"\b(?:\#(phrases.joined(separator: "|")))\b"#, options: [.caseInsensitive])
    }()

    /// The same in Chinese, asked of the message without its spaces: a word in bold reads as one with a
    /// space on each side. It keeps the rows under a "新年快樂，有事請打電話給我。" too: told apart from it by the
    /// words around "新", news of a new contact ("新的聯絡窗口") lost them.
    private static let chinesePointingPattern: NSRegularExpression? = {
        let detail = "地址|新址|電話|电话|手機|手机|分機|分机|名片", contact = "[聯联連连][絡络繫系]"
        let phrases = [
            "(?:\(detail)|\(contact))[^。！？]{0,20}(?:如下|以下|下列|下方|下面|見下|见下|簽名|签名)",
            "(?:以下|下列|下方|下面)[^。！？]{0,8}(?:\(detail)|\(contact))",
            "(?:新的?|更新|(?:這是|这是|附上)我?們?们?的?)[^。！？]{0,8}(?:\(detail)|\(contact))",
            "簽名檔|签名档", "[寄送][到至回]我?[們们]?本?的?公司"
        ]
        return try? NSRegularExpression(pattern: phrases.joined(separator: "|"))
    }()
}
