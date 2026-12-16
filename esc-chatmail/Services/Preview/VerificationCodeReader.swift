import Foundation

/// Finds the one sign-in or verification code an automated email was sent to deliver, for its
/// card (`VerificationCodePreviewBuilder`).
///
/// The card puts the code behind a Copy button, so a wrong one is worse than none: the user
/// pastes it without reading the email. Every rule here therefore answers nil on doubt, and the
/// email keeps the preview it had.
///
/// Three things have to hold:
///
/// - The email is about a code. It names one in words only such mail uses ("sign-in code",
///   "one-time password") and reads as automated (it says how long the code works, disowns a
///   request the reader did not make, or tells them to enter it), or names a plain "code" and
///   has a lifetime or that disclaimer, and signing in or verifying, and nothing of a booking or
///   an offer. A friend's "the code is 4471, see you at 7" stays a bubble.
/// - The code is tied to those words: in the same sentence ("Your code is 482913", "482913 is
///   your code"), or alone on a line beside one that names a code. An order number, a ZIP code
///   or a year elsewhere in the email is never asked about.
/// - Exactly one such code. Two that differ are no code at all.
///
/// English wording only.
///
/// Cost: the text is the sender's, so it is read only up to `maximumTextBytes`, and every
/// pattern's repeats are bounded. A code email is short; a longer one is something else.
enum VerificationCodeReader {
    struct Reading: Equatable, Sendable {
        /// The code as the email writes it: "482913", "123 456", "ABC-DEF".
        let code: String
        /// What the email calls it: "Sign-in code".
        let title: String
        /// "Works for 10 minutes", where the email says.
        let lifetime: String?
    }

    static let maximumTextBytes = 12_000

    /// What one part of an email says of a code.
    enum Finding: Equatable, Sendable {
        case code(Reading)
        /// Nothing in it points at a code, so the email's other part may be asked.
        case none
        /// It holds something the card would hide: two codes, one it does not deliver, quoted
        /// history, a meeting, or more text than is read. No other part makes up for it.
        case unclear
    }

    /// - Parameter subject: nil where only the body is known (`RichContentClassifier`). Adding a
    ///   subject can turn no code into one, or find a second code and leave none.
    static func finding(subject: String?, text: String?) -> Finding {
        guard let text else { return .none }
        guard text.utf8.count <= maximumTextBytes else { return .unclear }
        let subject = normalized(subject ?? "")
        let lines = normalized(text)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let flattened = lines.joined(separator: " ")
        guard !lines.contains(where: isQuotedHistory), !matches(meeting, in: flattened) else { return .unclear }

        let found = codes(subject: subject, lines: lines)
        guard let code = found.first else { return .none }
        guard found.count == 1, isCodeMail(subject: subject, flattened: flattened) else { return .unclear }
        return .code(Reading(
            code: code,
            title: title(subject: subject, flattened: flattened),
            lifetime: lifetime(in: flattened)
        ))
    }

    /// The code a text delivers, nil for none or an unclear one.
    static func reading(subject: String?, text: String?) -> Reading? {
        guard case .code(let reading) = finding(subject: subject, text: text) else { return nil }
        return reading
    }

    /// A first look before any HTML is parsed, over text that may still hold a style sheet's
    /// rules and has no line breaks: whether it names a code in a way `reading` could accept.
    static func mayHoldCode(_ approximateText: String) -> Bool {
        matches(strongPhrase, in: approximateText)
            || (matches(codeNoun, in: approximateText) && matches(lifetimePattern, in: approximateText))
            || (matches(codeNoun, in: approximateText) && matches(disclaimer, in: approximateText))
    }

    /// The code as it is pasted. Spaces only group a code for reading, and so does a hyphen
    /// between digits; a hyphen in a code with letters ("ABC-DEF") is kept as the sender wrote it.
    static func pasteForm(of code: String) -> String {
        let unspaced = code.filter { !$0.isWhitespace }
        return unspaced.contains(where: \.isLetter) ? unspaced : unspaced.filter(\.isNumber)
    }

    // MARK: - Is it a code email

    private static func isCodeMail(subject: String, flattened: String) -> Bool {
        let hasAutomatedNotice = matches(lifetimePattern, in: flattened) || matches(disclaimer, in: flattened)

        if matches(strongPhrase, in: subject) { return true }
        if matches(strongPhrase, in: flattened) {
            return hasAutomatedNotice || matches(instruction, in: flattened)
        }
        return hasAutomatedNotice
            && matches(codeNoun, in: flattened)
            && matches(identityWords, in: flattened)
            && !matches(bookingOrOffer, in: flattened)
            && !matches(bookingOrOffer, in: subject)
    }

    private static func isQuotedHistory(_ line: String) -> Bool {
        let lowercased = line.lowercased()
        return line.hasPrefix(">")
            || lowercased.hasSuffix(" wrote:")
            || lowercased.hasPrefix("-----original message")
            || lowercased.hasPrefix("---------- forwarded message")
            || lowercased.hasPrefix("begin forwarded message")
    }

    // MARK: - The code

    /// The codes the email's words point at, each as first written. Two spellings that paste
    /// alike ("482 913", "482913") are one.
    private static func codes(subject: String, lines: [String]) -> [String] {
        var found: [(pasted: String, written: String)] = []
        func add(_ candidate: String) {
            let pasted = pasteForm(of: candidate)
            if !found.contains(where: { $0.pasted == pasted }) { found.append((pasted, candidate)) }
        }

        for line in lines + [subject] {
            for pattern in sentencePatterns {
                captures(of: pattern, in: line).forEach(add)
            }
        }
        let subjectNamesCode = matches(codeNoun, in: subject)
        for (candidate, range) in standaloneCodes(in: lines) {
            // The heading, then a sentence or two, then the code: three lines back covers the
            // templates, and the line after covers "482913 / is your code".
            let nearby = lines[max(0, range.lowerBound - 3)..<min(lines.count, range.upperBound + 1)]
            if subjectNamesCode || nearby.contains(where: { matches(codeNoun, in: $0) }) {
                add(candidate)
            }
        }
        return found.map { ungroupedIfBoxed($0.written) }
    }

    /// "4 8 2 9 1 3" is one character to a box, not a way of grouping them.
    private static func ungroupedIfBoxed(_ code: String) -> String {
        let groups = code.split(separator: " ")
        return groups.allSatisfy { $0.count == 1 } ? groups.joined() : code
    }

    /// Lines that are a code and nothing else, and the lines each covers: a template that draws
    /// one box per character puts each on a line of its own.
    private static func standaloneCodes(in lines: [String]) -> [(code: String, lines: Range<Int>)] {
        var codes: [(String, Range<Int>)] = []
        var index = 0
        while index < lines.count {
            var end = index
            while end < lines.count, lines[end].count == 1, isCodeCharacter(lines[end]) { end += 1 }
            if end > index {
                let joined = lines[index..<end].joined()
                if (4...8).contains(joined.count), joined.contains(where: \.isNumber) {
                    codes.append((joined, index..<end))
                }
                index = end
                continue
            }
            if let code = captures(of: standalonePattern, in: lines[index]).first {
                codes.append((code, index..<(index + 1)))
            } else if index > 0, lines[index - 1].hasSuffix(":"), matches(codeNoun, in: lines[index - 1]),
                      matches(lettersOnlyCode, in: lines[index]) {
                // "Your code is:" over "BKRTQ". Letters alone are a code only right under a line
                // that announces one: elsewhere they are a button or a wordmark.
                codes.append((lines[index], index..<(index + 1)))
            }
            index += 1
        }
        return codes
    }

    private static func isCodeCharacter(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("A"..."Z").contains($0) }
    }

    // MARK: - What the card says of it

    private static func title(subject: String, flattened: String) -> String {
        for text in [subject, flattened] {
            let earliest = titledPhrases
                .compactMap { phrase -> (Int, String)? in
                    firstMatch(of: phrase.pattern, in: text).map { ($0.range.location, phrase.title) }
                }
                .min { $0.0 < $1.0 }
            if let earliest { return earliest.1 }
        }
        return matches(signInWords, in: flattened) ? "Sign-in code" : "Verification code"
    }

    private static let numberWords = [
        "one": 1, "five": 5, "ten": 10, "fifteen": 15, "twenty": 20, "thirty": 30, "sixty": 60
    ]

    private static func lifetime(in text: String) -> String? {
        guard let match = firstMatch(of: lifetimePattern, in: text),
              let amountRange = Range(match.range(at: 1), in: text),
              let unitRange = Range(match.range(at: 2), in: text) else {
            return nil
        }
        let amountText = text[amountRange].lowercased()
        guard let amount = Int(amountText) ?? numberWords[amountText], amount > 0 else { return nil }
        let unit = text[unitRange].lowercased().hasPrefix("h") ? "hour" : "minute"
        return "Works for \(amount) \(unit)\(amount == 1 ? "" : "s")"
    }

    // MARK: - Patterns

    /// Digits, grouped or not; one character at a time; two equal groups with a letter in them and
    /// a hyphen between ("ABC-DEF", so "555-1234" is none); or letters and digits. Every
    /// alternative but the hyphenated pair needs a digit, so no plain word is ever a code, and
    /// "24hours" is a length of time.
    private static let token = #"(?:\d{3}[ -]\d{3}|\d{4}[ -]\d{4}|\d{2}[ -]\d{2}[ -]\d{2}"#
        + #"|(?=(?:[A-Z] ){0,7}\d)(?:[A-Z0-9] ){3,7}[A-Z0-9]"#
        + #"|(?=[0-9-]{0,9}[A-Z])(?:[A-Z0-9]{3}-[A-Z0-9]{3}|[A-Z0-9]{4}-[A-Z0-9]{4}|[A-Z0-9]{5}-[A-Z0-9]{5})"#
        + #"|(?!\d+[a-z]+(?![A-Za-z0-9]))(?=[A-Za-z]{0,9}\d)[A-Za-z0-9]{4,8})"#

    /// The token is the whole of its run: not part of a longer number, an amount, a date, an
    /// address or a file name.
    private static let boundedToken = #"(?<![A-Za-z0-9$€£#./@_-])("# + token + #")(?![A-Za-z0-9@_%]|[-/.:,]\w| ?\d)"#

    private static let openingQuote = #"["'“‘(\[*]?"#

    /// A code, and not a ZIP code, a promo code or the like. The words ahead of it are asked
    /// about only where a code was found: a lookbehind that led the pattern would run at every
    /// character of the text.
    private static let noun = #"(?i:\b(?:(?:pass)?code|one[- ]time (?:password|pin)|otp|pin)\b(?<!\b(?:zip|postal|post|area|promo|promotion|promotional|coupon|discount|offer|referral|invite|invitation|tracking|country|dial|source|qr|bar|error|status|reference|booking|reservation|gate|door|order|product|item|dress)[ -]code))"#

    private static let codeNoun = regex(noun)

    /// The ways a sentence names its code: "code 482913", "code: 482913", "code for Acme is
    /// 482913", "482913 is your code", "use 482913 to sign in".
    private static let sentencePatterns = [
        regex(noun + #"(?: is)? ?[:=–—-]? ?"# + openingQuote + boundedToken),
        regex(noun + #"[^.\n:]{1,60}?(?: is ?:?|:) ?"# + openingQuote + boundedToken),
        regex(boundedToken + #"["'”’)\]*]? (?i:is (?:your|the) )[^.\n]{0,60}?"# + noun),
        regex(#"\b(?i:use|enter|type) "# + openingQuote + boundedToken + #"["'”’)\]*]? (?i:to|as|on|in)\b"#)
    ]

    private static let standalonePattern = regex(#"^["'“‘(\[*]?("# + token + #")["'”’)\]*.]?$"#)
    private static let lettersOnlyCode = regex(#"^[A-Z]{5,8}$"#)

    private static let titledPhrases: [(pattern: NSRegularExpression?, title: String)] = [
        (regex(#"(?i)\bsign[- ]?in (?:verification )?(?:pass)?code\b"#), "Sign-in code"),
        (regex(#"(?i)\blog[- ]?in (?:verification )?(?:pass)?code\b"#), "Login code"),
        (regex(#"(?i)\bverification (?:pass)?code\b"#), "Verification code"),
        (regex(#"(?i)\bsecurity (?:pass)?code\b"#), "Security code"),
        (regex(#"(?i)\b(?:authentication|two-factor|two-step|2fa|mfa) (?:pass)?code\b"#), "Authentication code"),
        (regex(#"(?i)\b(?:one|single)[- ](?:time|use) (?:[a-z-]{1,20} )?(?:passcode|code|pin)\b"#), "One-time code"),
        (regex(#"(?i)\bone[- ]time (?:[a-z-]{1,20} )?password\b|\botp\b"#), "One-time password")
    ]

    /// Any of `titledPhrases`: words that only a code email uses.
    private static let strongPhrase = regex(
        #"(?i)\b(?:(?:sign[- ]?in|log[- ]?in|verification|security|authentication|two-factor|two-step|2fa|mfa)(?: verification)? (?:pass)?code|(?:one|single)[- ](?:time|use) (?:[a-z-]{1,20} )?(?:passcode|code|pin|password)|otp)\b"#
    )

    /// "It works for 10 minutes", "expires in 5 minutes", "valid for one hour".
    private static let lifetimePattern = regex(
        #"(?i)\b(?:expires?|expiring|valid|works?|good|active)\b[^.\n]{0,40}?\b(\d{1,3}|one|five|ten|fifteen|twenty|thirty|sixty)[- ]?(minutes?|mins?|hours?|hrs?)\b"#
    )

    /// What automated mail says to someone who did not ask for the code, or of keeping it secret.
    private static let disclaimer = regex(
        #"(?i)\b(?:did not|didn't|haven't|have not|never) (?:[a-z]{1,12} ){0,2}?(?:request|requested|ask|asked|try|tried|attempt|attempted|initiate|make|made|sign|log)\b|\b(?:do not|don't|never|not) share\b|\bnever ask\b|\b(?:wasn't|was not) you\b"#
    )

    private static let instruction = regex(
        #"(?i)\b(?:enter|use|type|copy|paste|input) (?:[a-z-]{1,20} ){0,4}?(?:(?:pass)?code|pin|password|otp)\b|\benter it\b"#
    )

    private static let signInWords = regex(#"(?i)\b(?:sign(?:ing)?[- ]?in|log(?:ging)?[- ]?in)\b"#)

    private static let identityWords = regex(
        #"(?i)\b(?:sign(?:ing)?[- ]?in|log(?:ging)?[- ]?in|verify|verifying|verification|authenticate|confirm your (?:email|identity|account|address))\b"#
    )

    /// Mail whose own content matters more than a code in it, for a "code" nothing else names.
    private static let bookingOrOffer = regex(
        #"(?i)\b(?:reservation|booking|itinerary|check-?in|flight|promo|promotion|coupon|discount|checkout|voucher|gift card|redeem|order (?:number|no|id)|tracking)\b|% off\b"#
    )

    /// A meeting's passcode belongs to its invitation.
    private static let meeting = regex(#"(?i)\bmeeting id\b|\bwebinar\b|\bjoin (?:zoom|the meeting|meeting)\b|\bdial[- ]in\b"#)

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        let expression = try? NSRegularExpression(pattern: pattern)
        assert(expression != nil, "Invalid pattern: \(pattern)")
        return expression
    }

    private static func firstMatch(of regex: NSRegularExpression?, in text: String) -> NSTextCheckingResult? {
        regex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        firstMatch(of: regex, in: text) != nil
    }

    /// Every match's first capture group.
    private static func captures(of regex: NSRegularExpression?, in text: String) -> [String] {
        guard let regex else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// Entities decoded, invisible characters dropped, runs of spaces made one
    /// (`PreviewTextUtilities`), and curly apostrophes made plain ("didn’t").
    private static func normalized(_ text: String) -> String {
        PreviewTextUtilities.normalizedText(text).replacingOccurrences(of: "\u{2019}", with: "'")
    }
}
