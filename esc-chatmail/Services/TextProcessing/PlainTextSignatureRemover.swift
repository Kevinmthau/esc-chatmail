import Foundation

/// Legacy/plain-text-only fallback for detecting and removing signature blocks.
/// Designed to be conservative for short messages while reliably stripping
/// trailing contact blocks, mobile footers, and legal boilerplate.
enum PlainTextSignatureRemover {
    /// Number of trailing lines to inspect when looking for signature/disclaimer starts.
    /// Corporate signatures can include long compliance footers that exceed 18 lines.
    private static let trailingScanLineLimit = 80

    /// How far above the last line with text the contact pass reads (`trailingContactSignature`).
    private static let contactPassLineLimit = 32

    private struct LineEvaluation {
        let isHardIndicator: Bool
        let isLikelySignatureLine: Bool
        let hasContactInfo: Bool
        /// The only contact evidence on the line is a whole-line host name.
        let isBareHostOnly: Bool
    }

    // MARK: - Patterns

    private static let hardIndicatorFragments: [String] = [
        // Mobile signatures
        "sent from my iphone",
        "sent from my ipad",
        "sent from my android",
        "sent from outlook",
        "get outlook for",
        "download outlook",
        "sent from mail for windows",
        "sent from samsung",
        "sent from my galaxy",
        "sent from my pixel",
        "sent from spark",
        "sent from protonmail",
        "sent from bluemail",
        "sent from gmail",
        "sent from yahoo mail",
        "sent from my mobile",
        "sent from my phone",
        "sent via ",
        "sent using ",
        "get bluemail for",
        "sent from typeapp",

        // Unsubscribe and preference links
        "unsubscribe",
        "update your email preferences",
        "manage your subscription",
        "click here to unsubscribe",
        "opt out of future",
        "view this email in your browser",
        "having trouble viewing this email",
        "you are receiving this",
        "you received this email because",

        // Legal disclaimers
        "notice to recipient:",
        "this email and any attachments",
        "this message is intended",
        "this e-mail is meant for only the intended recipient",
        "this communication is confidential",
        "this communication is provided for informational purposes and is not an account statement",
        "our form crs and guide to investment services contain important information",
        "this message contains confidential",
        "this e-mail is confidential",
        "this electronic mail transmission may contain confidential",
        "the information in this email",
        "if you are not the intended recipient",
        "if you received this e-mail in error",
        "if you have received this email in error",
        "if you believe you have received this message in error",
        "for additional policies governing this e-mail",
        "confidentiality notice:",
        "disclaimer:",
        "legal disclaimer:",
        "please consider the environment",
        "think before you print",

        // Social / footer links
        "follow us on",
        "connect with us",
        "join us on",
        "find us on",
        "visit our website",
        "privacy policy",
        "terms of service",
        "copyright ©",
        "© 20",

        // Marketing boilerplate
        "forward to a friend",
        "share this email",
        "reply stop to unsubscribe",

        // Wire fraud warnings (real estate)
        "*wire fraud",
        "wire fraud is real",
        "before wiring any money",
    ]

    // A legal opener does not make later paragraphs boilerplate. Recognise known
    // disclaimer sentence forms instead of words such as "account" or "services".
    private static let legalContinuationPrefixes: [String] = [
        "please refer to your monthly statements for the official record",
        "questions should be directed to your",
        "you should consult your own tax, legal, and accounting advisors",
        "please submit personal information through secure channels",
        "investment products involve risk",
        "no bank guarantee is provided for investment products",
        "this material is intended solely for the recipient",
        "distribution to unintended recipients is restricted",
        "any forwarding should comply with firm communication standards",
        "payment details should always be confirmed by phone using a known number",
        "if funds were sent to an unintended account",
        "additional disclosures may apply based on account type",
        "product availability depends on review and approval requirements",
        "services described may vary by location and client eligibility",
        "historical references do not guarantee future performance",
        "terms may be updated periodically without prior notice",
        "use of electronic communication is subject to monitoring and retention",
        "this message may include privileged information under applicable law",
    ]

    private static let signOffWords = SignaturePatterns.signOffPhrases

    private static let delimiterLinePattern = SignaturePatterns.delimiterLine

    private static let contactPrefixPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"^(?:[mcofdtp](?:\s*:\s*|\s+)|(?:tel|phone|mobile|office|direct|fax)(?:[.:]\s+|\s+))\(?\+?\d[\d\s().-]{5,}\b"#,
            options: [.caseInsensitive]
        )
    }()

    private static let standaloneContactLabelPattern = SignaturePatterns.standaloneContactLabel

    private static let emailPattern = EmailPatterns.address

    private static let urlPattern = URLPatterns.webURL

    private static let phonePattern = SignaturePatterns.phone

    /// Titles, matched as whole words (`containsTitleKeyword`). "Vice president" is
    /// "president". The last five were read before only as a substring of another ("svp" holds
    /// "vp", "coordinator" holds "coo", "cofounder" holds "founder").
    private static let titleKeywords: Set<String> = [
        "director", "manager", "vp", "president", "founder",
        "ceo", "cfo", "cto", "coo", "realtor", "broker", "associate",
        "sales", "agent", "partner", "principal", "owner",
        "svp", "evp", "avp", "coordinator", "cofounder"
    ]

    private static let addressKeywords: [String] = [
        "street", "st.", "st ", "avenue", "ave", "ave.", "road", "rd", "rd.",
        "boulevard", "blvd", "blvd.", "lane", "ln", "ln.", "drive", "dr", "dr.",
        "suite", "ste", "ste.", "floor", "fl", "fl."
    ]

    /// Address keywords must be matched on word boundaries.
    /// Avoid substring false positives like matching "ave" inside "have".
    private static let addressKeywordPattern = SignaturePatterns.addressKeyword

    private static let organizationKeywords: [String] = [
        " inc", " inc.", " llc", " ltd", " corp", " corp.", " corporation",
        " company", " co.", " partners", " group"
    ]

    private static let singleNamePattern: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "^[A-Z][A-Za-z'\\-]{1,31}$", options: [])
    }()
    private static let multiWordNamePattern: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "^[A-Z][A-Za-z'.\\-]{1,31}(?:\\s+[A-Z][A-Za-z'.\\-]{1,31}){1,3}$", options: [])
    }()

    // MARK: - Public API

    /// - Parameter sender: who sent the message (`SignatureSender`). The scorer's passes
    ///   (`removeSignatureByShape`) read no sender. Beside them, a signature that the sender's own
    ///   name heads goes from that row down (`signatureTopAtOwnName`). The shorter answer is taken,
    ///   so the sender only adds a removal: a "-- " over the name still goes.
    static func removeSignature(from text: String, sender: SignatureSender) -> String {
        let body = Body(text)
        let byShape = removeSignatureByShape(from: body)
        guard let top = signatureTopAtOwnName(in: body, sender: sender) else { return byShape }
        let fromOwnName = joinLines(body.lines, upTo: top)
        return fromOwnName.utf16.count < byShape.utf16.count ? fromOwnName : byShape
    }

    /// A text as the passes over it read it: by line, without the disclaimer that ends it.
    private struct Body {
        let lines: [String]
        /// The last line with text, or nil where no signature is looked for: no text, one line, or a
        /// postscript under the sign-off that ends the message.
        let last: Int?
        /// The text with nothing removed.
        let trimmed: String

        init(_ text: String) {
            let normalized = withoutTrailingLegalDisclaimer(TextProcessing.normalizeLineEndings(text))
            let lines = normalized.components(separatedBy: "\n")
            self.lines = lines
            trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            last = lines.lastIndex { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .flatMap { lines.count > 1 && !preservesPostscriptAfterSignOff(lines: lines, lastNonEmpty: $0) ? $0 : nil }
        }
    }

    /// The scorer's passes: markers and the shape of the lines, whoever sent them.
    private static func removeSignatureByShape(from body: Body) -> String {
        let lines = body.lines
        let trimmed = body.trimmed
        guard let lastNonEmpty = body.last else { return trimmed }

        let scanStart = max(0, lastNonEmpty - trailingScanLineLimit)
        let delimiters = SignatureDelimiterPolicy(rows: Array(lines[...lastNonEmpty]))
        // Pass 1: Look for definitive signature indicators near the end.
        var earliestHardIndicator: Int?
        for index in stride(from: lastNonEmpty, through: scanStart, by: -1) {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if isDelimiterLine(line), !delimiters.cuts(at: index) { continue }
            let evaluation = evaluateLine(line)
            if evaluation.isHardIndicator && hasSignatureOnlyTail(after: index, lines: lines, lastNonEmpty: lastNonEmpty) {
                earliestHardIndicator = index
            }
        }
        if let hardIndicatorIndex = earliestHardIndicator {
            let hardIndicatorLine = lines[hardIndicatorIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if isDelimiterLine(hardIndicatorLine) {
                return joinLines(lines, upTo: hardIndicatorIndex)
            }
            let startLine = findSignatureStartLine(before: hardIndicatorIndex, lines: lines)
            return joinLines(lines, upTo: preservingSignOff(startingAt: startLine, through: hardIndicatorIndex, lines: lines))
        }

        // Pass 2 is end-anchored: a body sentence or bare sign-off after contact
        // information must never be consumed as part of a signature.
        guard evaluateLine(lines[lastNonEmpty]).hasContactInfo else {
            // A clipped corporate row can still identify itself by expanding the
            // standalone name immediately above it, without treating arbitrary titles as tails.
            if containsSignatureSeparator(lines[lastNonEmpty]),
               let nameIndex = previousNonEmptyLineIndex(before: lastNonEmpty, in: lines),
               shouldPreserveSingleNameSignOff(lines[nameIndex], at: nameIndex, in: lines) {
                return joinLines(lines, upTo: nameIndex + 1)
            }
            return trimmed
        }

        // Pass 2: Heuristic trailing block detection (contact info or titles).
        var signatureStartLine: Int?
        var signatureLineCount = 0
        var contactSignals = 0
        var bareHostSignals = 0
        var signatureSupportSignals = 0
        var affiliationSupportSignals = 0
        var sawSignOffLine = false
        var hasDirectContactInfo = false
        var bridgedTagline = false
        var sawSeparator = false

        for index in stride(from: lastNonEmpty, through: scanStart, by: -1) {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)

            if line.isEmpty {
                if !bridgedTagline, contactSignals >= 2,
                   let previous = previousNonEmptyLineIndex(before: index, in: lines),
                   isTaglineBetweenAffiliationAndContacts(lines[previous], at: previous, lines: lines) {
                    continue
                }
                if shouldContinueAcrossBlankLine(
                    at: index,
                    scanStart: scanStart,
                    lines: lines,
                    signatureLineCount: signatureLineCount,
                    signatureSupportSignals: signatureSupportSignals
                ) {
                    signatureStartLine = index
                    sawSeparator = true
                    continue
                }
                if signatureLineCount >= 2 && (contactSignals > 0 || sawSeparator) {
                    signatureStartLine = index
                    break
                }
                sawSeparator = true
                continue
            }

            let isTaglineBridge = !bridgedTagline && contactSignals >= 2 &&
                isTaglineBetweenAffiliationAndContacts(line, at: index, lines: lines)
            if isBodyProseLine(line) && !isTaglineBridge { break }
            let evaluation = evaluateLine(line)
            if evaluation.hasContactInfo {
                contactSignals += 1
                if evaluation.isBareHostOnly { bareHostSignals += 1 }
                hasDirectContactInfo = hasDirectContactInfo || matchesRegex(emailPattern, in: line) ||
                    matchesRegex(contactPrefixPattern, in: line) ||
                    (matchesRegex(phonePattern, in: line) && looksLikeStandalonePhoneLine(line, lowercased: line.lowercased()))
            }

            // Preserve a standalone first-name sign-off above a separated signature block:
            // "Jasmine" + blank line + "Jasmine Lastname | Title".
            if signatureLineCount > 0 &&
                sawSeparator &&
                signatureSupportSignals > 0 &&
                shouldPreserveSingleNameSignOff(line, at: index, in: lines) {
                break
            }

            if isTaglineBridge { bridgedTagline = true }
            let isContinuationLine = signatureLineCount > 0 && (isLikelySignatureContinuation(line) || isTaglineBridge)
            if evaluation.isLikelySignatureLine || isContinuationLine {
                signatureLineCount += 1
                // We scan backwards, so each matched line becomes the new earliest start.
                signatureStartLine = index
                if isSignOffLineForSignatureContext(line) {
                    sawSignOffLine = true
                }
                if hasAffiliationSignatureSignal(line, evaluation: evaluation) {
                    affiliationSupportSignals += 1
                }
                if hasStrongSignatureSignal(line, evaluation: evaluation) {
                    signatureSupportSignals += 1
                }
            } else if signatureLineCount > 0 {
                if isSignOffLineForSignatureContext(line) {
                    sawSignOffLine = true
                }
                break
            }
        }

        if var startLine = signatureStartLine {
            if contactSignals == 0 &&
                signatureSupportSignals == 0 &&
                hasBodyLikeContentAfterPotentialSignOff(startingAt: startLine, lines: lines, lastNonEmpty: lastNonEmpty) {
                return trimmed
            }
            // A colon lead-in owns the block it introduces. If that block is the
            // author's own signature (it starts at the closing), strip as usual.
            // If a referral card sits between the lead-in and a later closing,
            // clamp to the closing so the card stays and only the sender's
            // signature is removed. Skipping the veto whenever any sign-off
            // exists used to swallow the card.
            if let introIndex = previousNonEmptyLineIndex(before: startLine, in: lines),
               SignatureSignOffPolicy.isAuthoredLeadInLine(lines[introIndex]) {
                let firstContentIndex = (startLine...lastNonEmpty).first {
                    !lines[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                if let firstContentIndex,
                   !isSignOffLineForSignatureContext(lines[firstContentIndex]) {
                    if let signOffIndex = (startLine...lastNonEmpty).first(where: {
                        isSignOffLineForSignatureContext(lines[$0])
                    }) {
                        startLine = signOffIndex
                    } else {
                        return trimmed
                    }
                }
            }
            guard signatureLineCount >= 3,
                  // Links or descriptive phone labels can be an authored resource list.
                  // Require a closing, email address or conventional phone row too.
                  sawSignOffLine || hasDirectContactInfo,
                  // A whole-line host corroborates but never anchors: a file list whose
                  // extensions double as country codes ("Logo.ai") is not a contact block.
                  contactSignals > bareHostSignals,
                  contactSignals >= 2 || (contactSignals == 1 && (affiliationSupportSignals > 0 || sawSignOffLine)),
                  sawSignOffLine || affiliationSupportSignals > 0 ||
                    lines[startLine...lastNonEmpty].contains(where: { matchesRegex(multiWordNamePattern, in: $0) }) else {
                return trimmed
            }
            let adjustedStart = adjustToSeparator(startLine, lines: lines)
            return joinLines(lines, upTo: preservingSignOff(startingAt: adjustedStart, through: lastNonEmpty, lines: lines))
        }

        return trimmed
    }

    /// Where the signature that the sender's own name heads starts in plain text, or nil.
    ///
    /// The name says less here than it does in HTML. Unwrapping puts two rows in one, no row says
    /// where it links, and what the scorer leaves under the author's name is often what they wrote
    /// for: hotline numbers, page links, a list of people, the address someone asked for (code review
    /// of PR 773, where the name alone took each of those). So one of two things stands under it:
    /// - a long line of dashes. The scorer cuts there already, and left the name it heads;
    /// - contact rows with the sender's own address among them, nobody else's, and no link to a page.
    ///   No contact detail stands in the name's own row there: "Jane Smith | jane@example.com" opens a
    ///   list of people, and so does a name whose phone was joined to it.
    ///
    /// A name under a sign-off stays, as it does in HTML, and so does what a line above the block
    /// introduces ("Please send the check to:"). Nil too where nothing would be left.
    private static func signatureTopAtOwnName(in body: Body, sender: SignatureSender) -> Int? {
        guard !sender.isUnknown, let last = body.last else { return nil }
        let lines = body.lines
        let sender = asSigned(sender, in: lines, through: last)
        func introduces(_ index: Int?) -> Bool {
            index.map { SignatureSignOffPolicy.isAuthoredLeadInLine(lines[$0]) } ?? false
        }
        func opensSignature(_ name: Int) -> Bool {
            guard let above = previousNonEmptyLineIndex(before: name, in: lines) else { return false }
            return !isSignOffLineForSignatureContext(lines[above]) && !introduces(above)
        }

        if let name = ownNameOverDashes(in: lines, through: last, sender: sender) { return opensSignature(name) ? name : nil }
        guard let found = trailingContactSignature(in: lines, through: last, sender: sender, rowsAreJoined: true),
              !found.isUnderSignOff, sender.isOwnNameRow(lines[found.top]), opensSignature(found.top),
              lines[found.top].rangeOfCharacter(from: CharacterSet.decimalDigits.union(CharacterSet(charactersIn: "@"))) == nil,
              !introduces(previousNonEmptyLineIndex(before: found.walkTop, in: lines)),
              holdsOnlyTheSendersDetails(lines[found.top...last].joined(separator: "\n"), sender: sender) else { return nil }
        return found.top
    }

    /// The sender's own name row right above a long line of dashes at which the scorer cuts, with two
    /// contact rows below.
    private static func ownNameOverDashes(in lines: [String], through last: Int, sender: SignatureSender) -> Int? {
        let delimiters = SignatureDelimiterPolicy(rows: Array(lines[...last]))
        for index in stride(from: last - 1, through: max(0, last - trailingScanLineLimit), by: -1)
        where matchesRegex(SignaturePatterns.longDelimiterLine, in: lines[index].trimmingCharacters(in: .whitespaces)) &&
            delimiters.cuts(at: index) {
            guard let name = previousNonEmptyLineIndex(before: index, in: lines), sender.isOwnNameRow(lines[name]),
                  !EmailDOMQuoteRemover.isUnderNameHeading(name, lowerBound: 0, text: { lines[$0] }) else { continue }
            return lines[(index + 1)...last].filter { evaluateLine($0).hasContactInfo }.count >= 2 ? name : nil
        }
        return nil
    }

    /// Whether the sender's own address is the only one in `rows`, and each link there is a site's
    /// address: a page is what the author was sending.
    private static func holdsOnlyTheSendersDetails(_ rows: String, sender: SignatureSender) -> Bool {
        func found(_ pattern: NSRegularExpression?) -> [String] {
            (pattern?.matches(in: rows, range: NSRange(location: 0, length: rows.utf16.count)) ?? [])
                .map { (rows as NSString).substring(with: $0.range).lowercased() }
        }
        let addresses = Set(found(emailPattern))
        return addresses.count == 1 && addresses.first == sender.address &&
            found(urlPattern).allSatisfy(EmailDOMQuoteRemover.isSiteAddress)
    }

    /// The sender as the text is signed (`SignatureSender.asSigned`), as far up as the contact pass reads.
    private static func asSigned(_ sender: SignatureSender, in lines: [String], through last: Int) -> SignatureSender {
        sender.asSigned(
            in: max(0, last - contactPassLineLimit)...last, text: { lines[$0].trimmingCharacters(in: .whitespacesAndNewlines) },
            holdsOwnAddress: { matchesRegex(emailPattern, in: lines[$0]) ? sender.holdsOwnAddress(lines[$0]) : nil }
        )
    }

    /// Contact-only second pass for text extracted from successfully cleaned HTML.
    /// Requires a sign-off because extracted text no longer distinguishes a
    /// signature from authored referrals or contact lists that DOM cleanup kept.
    ///
    /// The sender's own name row stands for the sign-off: a block it heads is the sender's
    /// signature. The evidence is read as the DOM scan reads it
    /// (`EmailDOMQuoteRemover.truncateTrailingContactSignature`): a name row the shape tests
    /// refuse, rows between it and the contact rows that no test places (`reachesOwnNameRow`), and
    /// the sender's own address beside a name or title row. What the DOM scan kept on purpose this
    /// route must keep too, so with no sign-off it removes from the sender's name row down and
    /// leaves the rows above it, and removes nothing under a lead-in ("My details:") or where two
    /// people's records stand. The sign-off route's answers do not depend on any of that.
    static func removeTrailingContactSignature(from text: String, sender: SignatureSender) -> String {
        let normalized = TextProcessing.normalizeLineEndings(text)
        let lines = normalized.components(separatedBy: "\n")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = lines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              let found = trailingContactSignature(
                  in: lines, through: last, sender: asSigned(sender, in: lines, through: last), rowsAreJoined: false
              ) else { return trimmed }
        // Never erase the entire extracted message.
        let result = joinLines(lines, upTo: found.top)
        return result.isEmpty ? trimmed : result
    }

    /// What the contact pass finds at the end of a text.
    private struct ContactSignature {
        /// The first line it removes.
        let top: Int
        /// The highest line its walk took, short of the sign-off that ended it.
        let walkTop: Int
        let isUnderSignOff: Bool
    }

    /// The contact signature that ends `lines`, or nil where there is none.
    ///
    /// - Parameters:
    ///   - last: the last line with text.
    ///   - rowsAreJoined: whether the text was unwrapped (`TextProcessing.unwrapEmailLineBreaks`),
    ///     which can put a phone row and the address below it in one. Only then is a row with the
    ///     sender's own address read as the DOM scan reads it: in text whose rows are as the DOM had
    ///     them, that carried the walk past a second person's record to the sign-off above both.
    private static func trailingContactSignature(
        in lines: [String], through last: Int, sender: SignatureSender, rowsAreJoined: Bool
    ) -> ContactSignature? {
        let scanStart = max(0, last - contactPassLineLimit)
        // With single spaces, as the DOM's rows are: its tests are asked here, and several read a run
        // of spaces once for each place in it ("ext" and 60,000 spaces).
        let rows = lines[scanStart...last].map {
            RegexSanitizer.replace(in: $0, regex: RegexSanitizer.whitespaceRunRegex, with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func row(_ index: Int) -> String {
            index < scanStart ? lines[index].trimmingCharacters(in: .whitespacesAndNewlines) : rows[index - scanStart]
        }
        func isContactRow(_ index: Int) -> Bool {
            EmailDOMQuoteRemover.isContactSignatureLine(row(index)) &&
                EmailDOMQuoteRemover.isTrailingSignatureContactLine(row(index))
        }
        guard EmailDOMQuoteRemover.isTrailingSignatureContactLine(row(last)) else { return nil }

        var start = last
        var signOffIndex: Int?
        var ownNameIndex: Int?
        var bracketRows = 0
        var awaitsOwnName = false
        func isFieldUnderOwnName(_ index: Int) -> Bool {
            // Unwrapped text has a blank line between any two rows.
            let below = lines.indices.suffix(from: index + 1).first { !row($0).isEmpty }
            return EmailDOMQuoteRemover.isFieldUnderOwnName(row(index), links: [], over: below.map(row))
        }
        func takesBracketRow(_ index: Int) -> Bool {
            guard index < last, !sender.isUnknown else { return false }
            let isUnplaced = !isFieldUnderOwnName(index)
            if isUnplaced {
                guard bracketRows < EmailDOMQuoteRemover.maximumSenderBracketRows,
                      EmailDOMQuoteRemover.isSenderBracketField(row(index), links: [], sender: sender) else { return false }
            }
            return EmailDOMQuoteRemover.reachesOwnNameRow(
                above: index, lowerBound: scanStart,
                unplacedRowsLeft: EmailDOMQuoteRemover.maximumSenderBracketRows - bracketRows - (isUnplaced ? 1 : 0), sender: sender,
                text: row,
                isPlaced: {
                    EmailDOMQuoteRemover.isTrailingSignatureContactLine(row($0)) ||
                        EmailDOMQuoteRemover.isSignatureSupportLine(row($0)) || isFieldUnderOwnName($0)
                },
                isField: { EmailDOMQuoteRemover.isSenderBracketField(row($0), links: [], sender: sender) }
            )
        }
        func takeBracketRow(_ index: Int) {
            if !isFieldUnderOwnName(index) { bracketRows += 1 }
            awaitsOwnName = true
        }
        for index in stride(from: last, through: scanStart, by: -1) {
            let line = row(index)
            if line.isEmpty { continue }
            if isSignOffLineForSignatureContext(line) {
                signOffIndex = index
                break
            }
            // An email address or title inside an instruction is still body prose. The strict test
            // refuses a row of one-letter phone labels and the address, which two rows joined are; a
            // typed line joined to a street row or an address reads as that row to every other test.
            if isBodyProseLine(line) || (rowsAreJoined && EmailDOMQuoteRemover.readsAsTypedText(line)) ||
                ((matchesRegex(emailPattern, in: line) || matchesRegex(urlPattern, in: line)) && !isStrictContactLine(line) &&
                 !(rowsAreJoined && sender.holdsOwnAddress(line) && EmailDOMQuoteRemover.isTrailingSignatureContactLine(line))) {
                break
            }
            // Before the contact test, which reads "Diane Lane" as a street's.
            let isOwnName = sender.isOwnNameRow(line) &&
                !EmailDOMQuoteRemover.isUnderNameHeading(index, lowerBound: 0, text: row)
            if isOwnName {
                // A second name row counts only with nothing but blank lines between the two, as in the
                // DOM scan: what stands there the author typed, and signed below.
                if ownNameIndex.map({ lower in ((index + 1)..<lower).allSatisfy { row($0).isEmpty } }) ?? true {
                    ownNameIndex = index
                }
                awaitsOwnName = false
            }
            if EmailDOMQuoteRemover.isContactSignatureLine(line) {
                if !EmailDOMQuoteRemover.isTrailingSignatureContactLine(line), !isOwnName {
                    guard takesBracketRow(index) else { break }
                    takeBracketRow(index)
                }
            } else if !isOwnName, !EmailDOMQuoteRemover.isSignatureSupportLine(line) {
                guard takesBracketRow(index) else { break }
                takeBracketRow(index)
            }
            start = index
        }
        // Rows taken on the sender's name, which the walk then stopped short of, are nobody's.
        guard !awaitsOwnName else { return nil }

        // What the signature holds from `top` down: enough of it to be one, or nil.
        func contactRows(from top: Int) -> [Int]? {
            let rows = (top...last).filter { !row($0).isEmpty }
            let contacts = rows.filter(isContactRow)
            let bareHosts = contacts.filter { EmailDOMQuoteRemover.isBareHostContactLine(row($0)) }
            return contacts.count >= 2 && contacts.count > bareHosts.count && rows.count >= 3 ? contacts : nil
        }

        if let signOffIndex {
            guard contactRows(from: start) != nil else { return nil }
            let top = preservingSignOff(startingAt: signOffIndex, through: last, lines: lines)
            return ContactSignature(top: top, walkTop: start, isUnderSignOff: true)
        }
        let top = ownNameIndex ?? start
        guard let contacts = contactRows(from: top) else { return nil }
        let isTheSenders = ownNameIndex != nil ||
            (contacts.contains { sender.holdsOwnAddress(row($0)) } &&
                (top...last).contains { EmailDOMQuoteRemover.isSignatureSupportLine(row($0)) })
        let above = lines.indices.prefix(top).last { !row($0).isEmpty }
        guard isTheSenders, !(above.map { SignatureSignOffPolicy.isAuthoredLeadInLine(row($0)) } ?? false),
              !EmailDOMQuoteRemover.hasRepeatedContactRecords((top...last).map {
                  (text: row($0), isContact: isContactRow($0) || isFieldUnderOwnName($0))
              }, sender: sender) else { return nil }
        return ContactSignature(top: top, walkTop: start, isUnderSignOff: false)
    }

    /// `text` without a signature the bubble keeps, for the conversation list's line, or nil where
    /// there is none to leave out.
    ///
    /// The bubble keeps rows it is not sure of: one phone under "Best," and a name, or a title and
    /// an address in plain text. That is the side to err on where the rows are the message. In the
    /// list they are the last words of a line that sums it up, and the scorer took them out until
    /// 2026-12-23. It also took people the author was recommending. So it is asked only where
    /// something says whose rows they are: what it takes starts under a sign-off, which it leaves
    /// with the name, or at the sender's own name row.
    ///
    /// - Parameter text: the message's lines as they came, not joined into paragraphs
    ///   (`TextProcessing.unwrapEmailLineBreaks`), which puts a phone and an address in one row.
    static func removeSignatureForListLine(from text: String, sender: SignatureSender) -> String? {
        let normalized = TextProcessing.normalizeLineEndings(text).trimmingCharacters(in: .whitespacesAndNewlines)
        // By shape alone. What the sender's own name adds, the bubble's text has lost already, and what
        // it kept on purpose under that name the list keeps too.
        let kept = removeSignatureByShape(from: Body(normalized))
        guard !kept.isEmpty, kept.utf16.count < normalized.utf16.count, normalized.hasPrefix(kept) else { return nil }
        func rows(_ text: Substring) -> [String] {
            text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let opensUnderASignOff = rows(kept[...]).suffix(2).contains(where: isSignOffLineForSignatureContext)
        let opensAtTheSender = rows(normalized.dropFirst(kept.count)).first.map(sender.isOwnNameRow) ?? false
        return opensUnderASignOff || opensAtTheSender ? kept : nil
    }

    /// A marker inside a reply is not a footer when ordinary body text follows it.
    /// Soft-wrapped legal paragraphs may continue onto a lowercase line without a
    /// paragraph break; a later body paragraph must still stop the truncation.
    private static func hasSignatureOnlyTail(after index: Int, lines: [String], lastNonEmpty: Int) -> Bool {
        // What lies below a delimiter was asked where it was found (`SignatureDelimiterPolicy`).
        if isDelimiterLine(lines[index].trimmingCharacters(in: .whitespacesAndNewlines)) { return true }
        guard index < lastNonEmpty else { return true }
        var previous = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
        let isLegalFooter = previous.range(of: #"confidential|disclaimer|notice to recipient|communication.*informational|our form crs|wire fraud"#, options: [.regularExpression, .caseInsensitive]) != nil
        let isCIDFooter = previous.lowercased().hasPrefix("[cid:") &&
            lines.prefix(index).suffix(5).contains(where: SignatureSignOffPolicy.isStrongSupportLine)
        var cidTailLines = 0
        for candidate in lines[(index + 1)...lastNonEmpty] {
            let line = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { previous = ""; continue }
            let evaluation = evaluateLine(line)
            let continuesWrappedFooter = isLegalFooter && !hasAuthoredProsePrefix(line) && !previous.isEmpty &&
                !(previous.last.map { ".!?".contains($0) } ?? false) && line.first?.isLowercase == true
            let isLegalContinuation = isLegalFooter && legalContinuationPrefixes.contains {
                line.lowercased().hasPrefix($0)
            }
            let isCIDTagline = isCIDFooter && !hasAuthoredProsePrefix(line) &&
                !isPostscriptLine(line.lowercased()) && cidTailLines < 2 && line.count <= 72 &&
                line.rangeOfCharacter(from: .decimalDigits) == nil &&
                !(line.last.map { ".!?".contains($0) } ?? false)
            if isCIDTagline { cidTailLines += 1 }
            guard evaluation.isHardIndicator || isStrictContactLine(line) ||
                    isStrictSupportLine(line) || continuesWrappedFooter ||
                    isLegalContinuation || isCIDTagline else { return false }
            previous = line
        }
        return true
    }

    /// Preserve the same sign-off/name pair as the HTML wrapper cleanup.
    private static func preservingSignOff(startingAt start: Int, through end: Int, lines: [String]) -> Int {
        var start = start
        if let previous = previousNonEmptyLineIndex(before: start, in: lines),
           isSignOffLineForSignatureContext(lines[previous]),
           let first = lines[start...end].first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
           SignatureSignOffPolicy.shouldPreserveNameLine(first), !evaluateLine(first).hasContactInfo { start = previous }
        guard start <= end else { return start }
        for index in start...end where isSignOffLineForSignatureContext(lines[index]) {
            var nameIndex = index + 1
            while nameIndex <= end && lines[nameIndex].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                nameIndex += 1
            }
            // Keep an unpaired closing. Returning `start` would delete "Thanks!" when
            // the next row is a title, company, host or legal line, wiping a
            // gratitude-only reply.
            guard nameIndex <= end else { return index + 1 }
            let name = lines[nameIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            // A host name passes the name-shape check; it is a contact row, not a name.
            if SignatureSignOffPolicy.shouldPreserveNameLine(name), !evaluateLine(name).hasContactInfo {
                return nameIndex + 1
            }
            return index + 1
        }
        return start
    }

    private static func isTaglineBetweenAffiliationAndContacts(_ line: String, at index: Int, lines: [String]) -> Bool {
        // Only bridge known branding copy. Unknown short sentences can be authored
        // updates even inside a contact block.
        guard line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "protecting what matters most.",
              let previousIndex = previousNonEmptyLineIndex(before: index, in: lines) else { return false }
        let previous = lines[previousIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        return SignatureSignOffPolicy.isStrongSupportLine(previous) ||
            matchesRegex(multiWordNamePattern, in: previous)
    }

    private static func hasAuthoredProsePrefix(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines).range(
            of: #"^(?:please|kindly|can|could|would|i|we|you|our|the|this|that|here|there|let|remember|also|attached|send|call|reply|note|use|check|review|confirm)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func isBodyProseLine(_ line: String) -> Bool {
        if isSignOffLineForSignatureContext(line) { return false }
        if hasAuthoredProsePrefix(line) || isPostscriptLine(line.lowercased()) { return true }
        return line.split(whereSeparator: \.isWhitespace).count > 1 &&
            (line.last.map { ".!?".contains($0) } ?? false) &&
            !SignatureSignOffPolicy.isStrongSupportLine(line) &&
            line.range(of: #"\b(?:n\.a|ltd|llp)\.$"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    private static func isStrictSupportLine(_ line: String) -> Bool {
        guard !isBodyProseLine(line) else { return false }
        return SignatureSignOffPolicy.isStrongSupportLine(line) ||
            matchesRegex(singleNamePattern, in: line) || matchesRegex(multiWordNamePattern, in: line) ||
            isSignOffLineForSignatureContext(line)
    }

    /// Email/URL matches alone are not contact rows: validate the text left around them.
    private static func isStrictContactLine(_ line: String) -> Bool {
        guard !isBodyProseLine(line) else { return false }
        if matchesRegex(standaloneContactLabelPattern, in: line) ||
            matchesRegex(SignaturePatterns.descriptivePhoneLine, in: line) ||
            matchesRegex(URLPatterns.bareHostLine, in: line) { return true }
        let patterns = [emailPattern, urlPattern, phonePattern]
        guard patterns.contains(where: { matchesRegex($0, in: line) }) else { return false }
        var remainder = line
        for pattern in patterns {
            remainder = pattern?.stringByReplacingMatches(
                in: remainder, range: NSRange(location: 0, length: remainder.utf16.count), withTemplate: " "
            ) ?? remainder
        }
        remainder = remainder.replacingOccurrences(of: #"[|•│┃¦<>():+.,/\-]+"#, with: " ", options: .regularExpression)
        remainder = RegexSanitizer.replace(in: remainder, regex: RegexSanitizer.whitespaceRunRegex, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty || matchesRegex(standaloneContactLabelPattern, in: remainder) ||
            remainder.range(of: #"^(?:tel|phone|mobile|office|direct|fax|cell)$"#, options: [.regularExpression, .caseInsensitive]) != nil ||
            isStrictSupportLine(remainder)
    }

    /// A disclaimer worded unlike every hard indicator still ends the message
    /// (`LegalDisclaimerPolicy`). It goes first, so a contact signature it followed is
    /// the tail the passes after it look at.
    private static func withoutTrailingLegalDisclaimer(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard let start = LegalDisclaimerPolicy.trailingDisclaimerStartLine(in: lines) else { return text }
        return lines[..<start].joined(separator: "\n")
    }

    // MARK: - Line Evaluation

    private static func evaluateLine(_ line: String) -> LineEvaluation {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = trimmed.lowercased()

        let isDelimiter = matchesRegex(delimiterLinePattern, in: trimmed)
        let isCidLine = lowercased.hasPrefix("[cid:")
        // DOM opener vocabulary relies on surrounding structure. Plain text needs
        // a complete boilerplate statement; an opener cannot swallow instructions
        // in the same paragraph.
        let hasLegalOpener = trimmed.range(
            of: #"^this e-?mail (?:is confidential|may contain (?:confidential(?: or privileged)?|privileged(?: or confidential)?) information)(?: intended (?:only|solely) for the (?:intended )?recipient)?\.?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let isPreferenceFooter = trimmed.range(
            of: #"^update your preferences(?:\s*:?\s+(?:https?://|www\.)\S+)?[.!]?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let lowercasedNSString = lowercased as NSString
        let hasHardFragment = hasLegalOpener || isPreferenceFooter || hardIndicatorFragments.contains { fragment in
            lowercased.hasPrefix(fragment) ||
                (lowercasedNSString.range(of: fragment, options: .literal).location != NSNotFound &&
                 lowercased.range(of: #"[.!?]\s+"# + NSRegularExpression.escapedPattern(for: fragment), options: .regularExpression) != nil)
        }
        let hasContactPrefix = matchesRegex(contactPrefixPattern, in: trimmed) ||
            matchesRegex(SignaturePatterns.descriptivePhoneLine, in: trimmed)
        let hasStandaloneContactLabel = matchesRegex(standaloneContactLabelPattern, in: trimmed)

        let hasEmail = matchesRegex(emailPattern, in: trimmed)
        let hasUrl = matchesRegex(urlPattern, in: trimmed)
        let hasPhoneCandidate = matchesRegex(phonePattern, in: trimmed)
        // Phone numbers are common in the BODY of short emails ("call me at ...").
        // Only treat a phone number as signature contact info if the line itself is
        // primarily a phone line (or uses an explicit prefix like "T:", handled above).
        let hasStandalonePhone = hasPhoneCandidate && looksLikeStandalonePhoneLine(trimmed, lowercased: lowercased)

        let hasBareHost = matchesRegex(URLPatterns.bareHostLine, in: trimmed)

        let hasContactInfo = hasContactPrefix || hasEmail || hasUrl || hasStandalonePhone || hasStandaloneContactLabel ||
            hasBareHost

        // Keep hard indicators conservative. URL/phone lines need surrounding context.
        let isHardIndicator = isDelimiter || isCidLine || hasHardFragment

        var score = 0
        if isSignOffLine(lowercased) { score += 1 }
        if hasContactInfo { score += 3 }
        if containsTitleKeyword(lowercased) { score += 1 }
        if containsAddressKeyword(lowercased) { score += 1 }
        if trimmed.count <= 72 { score += 1 }
        if containsSignatureSeparator(trimmed) { score += 1 }

        if looksLikeSentence(trimmed) { score -= 1 }
        if TextProcessing.isListItem(trimmed) { score -= 2 }

        let isLikelySignatureLine = score >= 2

        return LineEvaluation(
            isHardIndicator: isHardIndicator,
            isLikelySignatureLine: isLikelySignatureLine,
            hasContactInfo: hasContactInfo,
            isBareHostOnly: hasBareHost && !(hasContactPrefix || hasEmail || hasUrl || hasStandalonePhone || hasStandaloneContactLabel)
        )
    }

    private static func looksLikeStandalonePhoneLine(_ trimmed: String, lowercased: String) -> Bool {
        // Be conservative: only match lines that are basically a phone number.
        // Examples:
        // - "415-314-9804"
        // - "+1 (415) 314-9804"
        // Avoid treating sentences like "Feel free to call me at 415-314-9804." as signature lines.
        let letters = trimmed.unicodeScalars.reduce(into: 0) { count, scalar in
            if CharacterSet.letters.contains(scalar) {
                count += 1
            }
        }
        let digits = trimmed.unicodeScalars.reduce(into: 0) { count, scalar in
            if CharacterSet.decimalDigits.contains(scalar) {
                count += 1
            }
        }

        guard digits >= 7 else { return false }
        guard trimmed.count <= 40 else { return false }

        if letters == 0 {
            return true
        }

        // Allow a tiny amount of letters for extension markers (e.g., "ext", "x").
        if letters <= 3 {
            if lowercased.contains("ext") || lowercased.contains(" x") || lowercased.hasSuffix("x") {
                return true
            }
        }

        return false
    }

    private static func isSignOffLine(_ lowercased: String) -> Bool {
        // "Thanks!" and "Thanks." close a message exactly like "Thanks,".
        let normalized = lowercased
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .punctuationCharacters)
        return signOffWords.contains(normalized)
    }

    private static func isSignOffLineForSignatureContext(_ line: String) -> Bool {
        let normalized = line
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .punctuationCharacters)
        return signOffWords.contains(normalized)
    }

    private static func looksLikeSentence(_ line: String) -> Bool {
        guard line.count > 40 else { return false }
        return line.hasSuffix(".") || line.hasSuffix("!") || line.hasSuffix("?")
    }

    /// Whether a lowercased line holds a title as a word of its own, or its plural ("directors",
    /// "Smith & Associates"). As a substring "cto" is in "October", "coo" in "Cool" and "vp" in
    /// "RSVP", and each made a title of the author's line above a contact block: "See you in
    /// October" went with the signature, and "Cool with me" over two contact rows left nothing.
    private static func containsTitleKeyword(_ lowercased: String) -> Bool {
        lowercased.split(whereSeparator: { !$0.isLetter }).contains { word in
            titleKeywords.contains(String(word)) || (word.last == "s" && titleKeywords.contains(String(word.dropLast())))
        }
    }

    private static func containsKeyword(_ text: String, in keywords: [String]) -> Bool {
        return keywords.contains { text.contains($0) }
    }

    private static func containsAddressKeyword(_ lowercased: String) -> Bool {
        guard let regex = addressKeywordPattern else {
            // Fallback to previous substring behavior if regex compilation fails.
            return containsKeyword(lowercased, in: addressKeywords)
        }
        let range = NSRange(location: 0, length: lowercased.utf16.count)
        return regex.firstMatch(in: lowercased, options: [], range: range) != nil
    }

    private static func containsSignatureSeparator(_ text: String) -> Bool {
        text.contains("|") || text.contains("│") || text.contains("┃") || text.contains("¦")
    }

    // MARK: - Signature Range Helpers

    private static func findSignatureStartLine(before indicatorIndex: Int, lines: [String]) -> Int {
        var foundShortLines = false
        var signatureStartLine: Int?

        let upperBound = min(indicatorIndex - 1, lines.count - 1)
        guard upperBound >= 0 else { return indicatorIndex }

        for index in stride(from: upperBound, through: 0, by: -1) {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)

            if line.isEmpty {
                if foundShortLines {
                    if shouldContinueAcrossBlankLineInHardIndicatorScan(at: index, lines: lines) {
                        signatureStartLine = index
                        continue
                    }
                    signatureStartLine = index
                    break
                }
                continue
            }

            if isBodyProseLine(line) { break }
            let evaluation = evaluateLine(line)
            if !foundShortLines,
               shouldPreserveSingleNameSignOff(line, at: index, in: lines) {
                break
            }
            if foundShortLines,
               shouldPreserveSingleNameSignOff(line, at: index, in: lines) {
                break
            }

            // When we find a hard indicator (like "M:"), we want to walk upward and include
            // adjacent signature lines. Some corporate signature lines can be very long, so
            // prefer the scoring-based heuristic (`isLikelySignatureLine`) over the older
            // short-line heuristic.
            if evaluation.isHardIndicator || evaluation.isLikelySignatureLine || looksLikeSignatureLine(line) {
                foundShortLines = true
            } else {
                break
            }
        }

        return signatureStartLine ?? indicatorIndex
    }

    private static func shouldContinueAcrossBlankLineInHardIndicatorScan(
        at index: Int,
        lines: [String]
    ) -> Bool {
        var probe = index - 1
        var blankLinesSeen = 0

        while probe >= 0 {
            let candidate = lines[probe].trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.isEmpty {
                blankLinesSeen += 1
                if blankLinesSeen > 1 {
                    return false
                }
                probe -= 1
                continue
            }

            if shouldPreserveSingleNameSignOff(candidate, at: probe, in: lines) {
                return true
            }

            if isBodyProseLine(candidate) { return false }
            let evaluation = evaluateLine(candidate)
            if evaluation.isHardIndicator ||
                evaluation.hasContactInfo ||
                evaluation.isLikelySignatureLine ||
                isLikelySignatureContinuation(candidate) {
                return true
            }

            return false
        }

        return false
    }

    private static func adjustToSeparator(_ startLine: Int, lines: [String]) -> Int {
        let previousIndex = startLine - 1
        if previousIndex >= 0 {
            let previousLine = lines[previousIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if previousLine.isEmpty {
                return previousIndex
            }
        }
        return startLine
    }

    private static func looksLikeSignatureLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if TextProcessing.isListItem(trimmed) { return false }

        let shortEnough = trimmed.count <= 80
        let noSentenceEnding = !(trimmed.hasSuffix(".") || trimmed.hasSuffix("!") || trimmed.hasSuffix("?"))
        let lowercased = trimmed.lowercased()
        let hasContactPrefix = matchesRegex(contactPrefixPattern, in: trimmed) ||
            matchesRegex(SignaturePatterns.descriptivePhoneLine, in: trimmed)
        let hasStandaloneContactLabel = matchesRegex(standaloneContactLabelPattern, in: trimmed)
        let hasEmail = matchesRegex(emailPattern, in: trimmed)
        let hasUrl = matchesRegex(urlPattern, in: trimmed)
        let hasPhoneCandidate = matchesRegex(phonePattern, in: trimmed)
        let hasStandalonePhone = hasPhoneCandidate && looksLikeStandalonePhoneLine(trimmed, lowercased: lowercased)

        if hasContactPrefix || hasStandaloneContactLabel || hasEmail || hasUrl || hasStandalonePhone ||
            matchesRegex(URLPatterns.bareHostLine, in: trimmed) {
            return true
        }

        if containsKeyword(lowercased, in: organizationKeywords) {
            return true
        }

        return shortEnough && (noSentenceEnding || trimmed.hasSuffix(","))
    }

    /// Preserve single first-name sign-offs ("Jasmine") when they are part of body content
    /// and not attached to explicit sign-off markers like "Thanks,".
    private static func shouldPreserveSingleNameSignOff(_ line: String, at index: Int, in lines: [String]) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard matchesRegex(singleNamePattern, in: trimmed) else { return false }

        // If the line below already looks like signature content, only preserve this single
        // name when the next signature line expands the same name (e.g., "Jasmine" followed
        // by "Jasmine Lastname | Title").
        let lowercasedTrimmed = trimmed.lowercased()
        if let nextNonEmptyLine = nextNonEmptyLine(after: index, in: lines) {
            let nextEvaluation = evaluateLine(nextNonEmptyLine)
            let hasSignatureContextBelow =
                nextEvaluation.hasContactInfo ||
                nextEvaluation.isHardIndicator ||
                nextEvaluation.isLikelySignatureLine ||
                isLikelySignatureContinuation(nextNonEmptyLine)

            if hasSignatureContextBelow {
                let normalizedNext = nextNonEmptyLine
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let expandsSameName = normalizedNext.hasPrefix("\(lowercasedTrimmed) ")
                if !expandsSameName {
                    return false
                }
            }
        }

        var previousIndex = index - 1
        while previousIndex >= 0 {
            let previous = lines[previousIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if previous.isEmpty {
                previousIndex -= 1
                continue
            }

            let previousLowercased = previous.lowercased()
            if isSignOffLine(previousLowercased) {
                return false
            }

            // If the line above the candidate already looks like signature content
            // (name/contact/title/org/address), treat this as part of the signature
            // rather than preserving it as a standalone first-name sign-off.
            let previousEvaluation = evaluateLine(previous)
            if previousEvaluation.hasContactInfo ||
                previousEvaluation.isHardIndicator ||
                previousEvaluation.isLikelySignatureLine ||
                isLikelySignatureContinuation(previous) {
                return false
            }

            return true
        }

        return true
    }

    private static func nextNonEmptyLine(after index: Int, in lines: [String]) -> String? {
        var probe = index + 1
        while probe < lines.count {
            let candidate = lines[probe].trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                return candidate
            }
            probe += 1
        }
        return nil
    }

    private static func preservesPostscriptAfterSignOff(lines: [String], lastNonEmpty: Int) -> Bool {
        guard isPostscriptLine(lines[lastNonEmpty].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return false
        }

        guard let nameIndex = previousNonEmptyLineIndex(before: lastNonEmpty, in: lines),
              let signOffIndex = previousNonEmptyLineIndex(before: nameIndex, in: lines) else {
            return false
        }

        let nameLine = lines[nameIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        let signOffLine = lines[signOffIndex].trimmingCharacters(in: .whitespacesAndNewlines)

        let isNameLine =
            matchesRegex(singleNamePattern, in: nameLine) ||
            matchesRegex(multiWordNamePattern, in: nameLine)

        return isNameLine && isSignOffLine(signOffLine.lowercased())
    }

    private static func hasBodyLikeContentAfterPotentialSignOff(
        startingAt startLine: Int,
        lines: [String],
        lastNonEmpty: Int
    ) -> Bool {
        var sawSignOffLikeLine = false

        for index in startLine...lastNonEmpty {
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let lowercased = line.lowercased()
            let isNameLine =
                matchesRegex(singleNamePattern, in: line) ||
                matchesRegex(multiWordNamePattern, in: line)
            let isPotentialSignOffLine =
                isSignOffLine(lowercased) ||
                isNameLine ||
                isDelimiterLine(line)

            if isPotentialSignOffLine {
                sawSignOffLikeLine = true
                continue
            }

            guard sawSignOffLikeLine else { return false }

            if isPostscriptLine(lowercased) {
                return true
            }

            let evaluation = evaluateLine(line)
            return !evaluation.isHardIndicator &&
                !evaluation.hasContactInfo &&
                !evaluation.isLikelySignatureLine &&
                !isLikelySignatureContinuation(line)
        }

        return false
    }

    private static func previousNonEmptyLineIndex(before index: Int, in lines: [String]) -> Int? {
        var probe = index - 1
        while probe >= 0 {
            if !lines[probe].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return probe
            }
            probe -= 1
        }
        return nil
    }

    static func isPostscriptLine(_ lowercased: String) -> Bool {
        let trimmed = lowercased.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("p.s.") ||
            trimmed.hasPrefix("p.s:") ||
            trimmed.hasPrefix("ps.") ||
            trimmed.hasPrefix("ps:")
    }

    private static func shouldContinueAcrossBlankLine(
        at index: Int,
        scanStart: Int,
        lines: [String],
        signatureLineCount: Int,
        signatureSupportSignals: Int
    ) -> Bool {
        guard signatureLineCount > 0 else { return false }

        var probe = index - 1
        var blankLinesSeen = 0
        while probe >= scanStart {
            let candidate = lines[probe].trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.isEmpty {
                blankLinesSeen += 1
                if blankLinesSeen > 1 {
                    return false
                }
                probe -= 1
                continue
            }

            if signatureSupportSignals > 0 &&
                shouldPreserveSingleNameSignOff(candidate, at: probe, in: lines) {
                return true
            }

            let evaluation = evaluateLine(candidate)
            if evaluation.isLikelySignatureLine ||
                evaluation.hasContactInfo ||
                hasStrongSignatureSignal(candidate, evaluation: evaluation) ||
                isLikelySignatureContinuation(candidate) {
                return true
            }

            return false
        }

        return false
    }

    private static func isLikelySignatureContinuation(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if TextProcessing.isListItem(trimmed) { return false }

        let lowercased = trimmed.lowercased()
        if isSignOffLine(lowercased) { return true }
        if matchesRegex(singleNamePattern, in: trimmed) || matchesRegex(multiWordNamePattern, in: trimmed) {
            return true
        }
        if containsTitleKeyword(lowercased) ||
            containsKeyword(lowercased, in: organizationKeywords) ||
            containsAddressKeyword(lowercased) {
            return true
        }
        if containsSignatureSeparator(trimmed) {
            return true
        }

        let hasContactPrefix = matchesRegex(contactPrefixPattern, in: trimmed) ||
            matchesRegex(SignaturePatterns.descriptivePhoneLine, in: trimmed)
        let hasEmail = matchesRegex(emailPattern, in: trimmed)
        let hasUrl = matchesRegex(urlPattern, in: trimmed)
        let hasPhoneCandidate = matchesRegex(phonePattern, in: trimmed)
        let hasStandalonePhone = hasPhoneCandidate && looksLikeStandalonePhoneLine(trimmed, lowercased: lowercased)
        if hasContactPrefix || hasEmail || hasUrl || hasStandalonePhone || matchesRegex(URLPatterns.bareHostLine, in: trimmed) {
            return true
        }

        // A real city/state/postal row can continue an already corroborated block.
        // A comma and arbitrary digits (calendar dates, meeting IDs) cannot.
        if trimmed.range(of: #"^[A-Za-z][A-Za-z .'-]+,\s*[A-Z]{2}\s+\d{5}(?:-\d{4})?$"#, options: .regularExpression) != nil {
            return true
        }

        return false
    }

    private static func hasStrongSignatureSignal(_ line: String, evaluation: LineEvaluation) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let lowercased = trimmed.lowercased()
        if evaluation.hasContactInfo || evaluation.isHardIndicator {
            return true
        }
        if containsSignatureSeparator(trimmed) {
            return true
        }
        if containsTitleKeyword(lowercased) ||
            containsKeyword(lowercased, in: organizationKeywords) ||
            containsAddressKeyword(lowercased) {
            return true
        }

        return false
    }

    private static func hasAffiliationSignatureSignal(_ line: String, evaluation: LineEvaluation) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let lowercased = trimmed.lowercased()
        if containsSignatureSeparator(trimmed) {
            return true
        }
        if containsTitleKeyword(lowercased) ||
            containsKeyword(lowercased, in: organizationKeywords) ||
            containsAddressKeyword(lowercased) {
            return true
        }
        if evaluation.isHardIndicator && !evaluation.hasContactInfo {
            return true
        }

        return false
    }

    // MARK: - Utilities

    private static func joinLines(_ lines: [String], upTo endLine: Int) -> String {
        let endIndex = max(0, min(endLine, lines.count))
        let joined = lines[0..<endIndex].joined(separator: "\n")
        return joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matchesRegex(_ regex: NSRegularExpression?, in text: String) -> Bool {
        guard let regex else { return false }
        let range = NSRange(location: 0, length: text.utf16.count)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func isDelimiterLine(_ line: String) -> Bool {
        matchesRegex(delimiterLinePattern, in: line)
    }
}
