import Foundation

/// Finds the one sign-in or verification code an automated email was sent to deliver, for its
/// card (`VerificationCodePreviewBuilder`).
///
/// The card puts the code behind a Copy button, so a wrong one is worse than none: the user
/// pastes it without reading the email. Every rule here therefore answers nil on doubt, and the
/// email keeps the preview it had.
///
/// Four things have to hold:
///
/// - The code is called one. Its name is on a list ("sign-in code", "one-time password", "your
///   code"), never any word before "code": a receipt's authorization code, a sort code and a
///   promo code are named too. The name is in the code's own sentence ("Your code is 482913",
///   "482913 is your code"), or announces it just above a line that is the code alone.
/// - It is read whole. A run the rules below cannot read to its end ("Tr4x!9Qz", "123 456 789")
///   is no code, and where the email announced it, no other number may stand in for it.
/// - There is exactly one. Two that differ are no code at all.
/// - The email reads as automated (`isDelivered`): it says how long the code works, or disowns a
///   request the reader did not make. What a friend also writes ("enter the code", "don't share
///   it") is not enough, because the card would hide the rest of their message.
///
/// English wording only.
///
/// Cost: the text is the sender's, so it is read only up to `maximumTextBytes`, and every
/// pattern's repeats are bounded. A code email is short; a longer one is something else.
///
/// The words and shapes it knows are in `VerificationCodeReader+Patterns.swift`.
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
        /// It holds something the card would hide: two codes, one it does not deliver or that
        /// cannot be read, quoted history, a meeting, or more text than is read. No other part
        /// makes up for it.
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
        guard !holdsQuotedHistory(lines), !matches(meeting, in: flattened) else { return .unclear }

        guard let found = candidates(subject: subject, lines: lines) else { return .unclear }
        guard let candidate = found.first else { return .none }
        guard found.count == 1, isDelivered(candidate, subject: subject, flattened: flattened) else { return .unclear }
        return .code(Reading(
            code: candidate.written,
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
        guard matches(anyCodeWord, in: approximateText) else { return false }
        // "verification&nbsp;code", "didn&#39;t", and the "didn&#x27;t" the decoder has no entry for.
        let text = plainSeparators(HTMLEntityDecoder.decode(
            approximateText.replacingOccurrences(of: "&#x(?:27|2019);", with: "'", options: [.regularExpression, .caseInsensitive])
        ))
        return matches(lifetimePattern, in: text) || matches(requestDisclaimer, in: text) || matches(shareWarning, in: text)
    }

    /// The code as it is pasted. Spaces only group a code for reading, and so does a hyphen
    /// between digits; a hyphen in a code with letters ("ABC-DEF") is kept as the sender wrote it.
    static func pasteForm(of code: String) -> String {
        let unspaced = code.filter { !$0.isWhitespace }
        return unspaced.contains(where: \.isLetter) ? unspaced : unspaced.filter(\.isNumber)
    }

    // MARK: - Is it the code's delivery

    private static func isDelivered(_ candidate: Candidate, subject: String, flattened: String) -> Bool {
        // "New security code for the pool gate: 4471" is a notice, and its body says the rest.
        guard candidate.isInBody || matches(anyCodeWord, in: flattened)
                || codeLifetime(in: flattened) != nil || matches(requestDisclaimer, in: flattened) else {
            return false
        }
        guard !matches(personalWords, in: flattened),
              !matches(bookingOrOffer, in: flattened),
              !matches(bookingOrOffer, in: subject) else {
            return false
        }
        let subjectNamesIt = matches(strongName, in: subject)
        let saysHowLong = codeLifetime(in: flattened) != nil
        let disownsARequest = matches(requestDisclaimer, in: flattened)
        if candidate.isStronglyNamed || subjectNamesIt {
            // A warning not to share it counts only beside "your … code", which the code's sender
            // writes; "here's the login code, don't share it" is a friend's.
            return subjectNamesIt || saysHowLong || disownsARequest
                || (matches(shareWarning, in: flattened) && matches(ownStrongName, in: flattened))
        }
        // Letters in one run are a promo code or a booking reference as often as a sign-in code.
        let isDigitsOrHyphenated = !candidate.written.contains(where: \.isLetter) || candidate.written.contains("-")
        // "Confirmation code: 482913. If you didn't request this change, log in" confirms a change:
        // a code to sign in with is one to enter.
        return (saysHowLong || (disownsARequest && matches(instruction, in: flattened)))
            && isDigitsOrHyphenated
            && matches(identityWords, in: flattened)
            && !matches(purchase, in: flattened)
    }

    private static func holdsQuotedHistory(_ lines: [String]) -> Bool {
        for (index, line) in lines.enumerated() {
            let lowercased = line.lowercased()
            if line.hasPrefix(">")
                || lowercased.hasSuffix(" wrote:")
                || lowercased.hasPrefix("-----original message")
                || lowercased.hasPrefix("---------- forwarded message")
                || lowercased.hasPrefix("begin forwarded message") {
                return true
            }
            // Outlook's header has no line of its own above it.
            if lowercased.hasPrefix("from:"),
               lines[(index + 1)...].prefix(3).contains(where: {
                   let next = $0.lowercased()
                   return next.hasPrefix("sent:") || next.hasPrefix("date:")
               }) {
                return true
            }
        }
        return false
    }

    // MARK: - The code

    private struct Candidate {
        let written: String
        let pasted: String
        /// The words that point at it are ones only a code email uses (`strongName`).
        var isStronglyNamed: Bool
        var isInBody: Bool
    }

    /// The codes the email's words point at, each as first written, or nil where they announce one
    /// that cannot be read. Two spellings that paste alike ("482 913", "482913") are one.
    private static func candidates(subject: String, lines: [String]) -> [Candidate]? {
        // Asked once: a lookup in the whole text at every match was quadratic in it.
        let emailNamesItStrongly = (lines + [subject]).contains { matches(strongName, in: $0) }
        var found: [Candidate] = []
        func add(_ code: String, strong: Bool, isInBody: Bool = true) {
            // A subject names the sender as it names a code: "Your login code - Base44", "Security
            // code 2026 changes".
            guard isInBody || !(code.contains(where: \.isLetter) || matches(year, in: code)) else { return }
            let written = ungroupedIfBoxed(code)
            let pasted = pasteForm(of: written)
            if let index = found.firstIndex(where: { $0.pasted == pasted }) {
                found[index].isStronglyNamed = found[index].isStronglyNamed || strong
                found[index].isInBody = found[index].isInBody || isInBody
            } else {
                found.append(Candidate(written: written, pasted: pasted, isStronglyNamed: strong, isInBody: isInBody))
            }
        }

        for (line, isInBody) in lines.map({ ($0, true) }) + [(subject, false)] {
            for pattern in announcements {
                for announcement in captures(of: pattern, in: line)
                where !namesSomethingElse(announcement.filler, isBeforeColon: announcement.separator.contains(":")) {
                    let isSeparated = !announcement.separator.trimmingCharacters(in: .whitespaces).isEmpty
                    switch codeThatOpens(announcement.rest, after: announcement.opening) {
                    case .code(let code):
                        guard isInBody || isSeparated else { continue }
                        add(code, strong: matches(strongName, in: announcement.name), isInBody: isInBody)
                    case .unreadable:
                        guard isInBody, isSeparated else { continue }
                        return nil
                    case .nothing:
                        continue
                    }
                }
            }
            let codesThenNames = firstGroups(of: codeThenName, in: line).filter {
                !continuesAnEarlierRun($0.range, in: line) && !isCutFromAPassword($0.range, in: line)
            }
            if !codesThenNames.isEmpty {
                let isStrong = matches(strongName, in: line)
                for match in codesThenNames { add(match.text, strong: isStrong, isInBody: isInBody) }
            }
            for match in firstGroups(of: useCodeToSignIn, in: line) {
                add(match.text, strong: emailNamesItStrongly, isInBody: isInBody)
            }
        }
        for standalone in standaloneCodes(in: lines) {
            switch announcement(above: standalone, in: lines) {
            case .none: continue
            case .unreadable: return nil
            case .named(let strong): add(standalone.code, strong: strong)
            }
        }
        return found
    }

    private enum Opening {
        case code(String)
        /// Something that looks like a code and cannot be read to its end.
        case unreadable
        case nothing
    }

    /// The code at the start of what follows "Your code is", read whole: it ends at a space or
    /// closing punctuation, and the next word is no further group of it.
    private static func codeThatOpens(_ rest: String, after opening: String) -> Opening {
        if let code = firstGroups(of: openingCode, in: rest).first {
            if isCutFromAPassword(code.text, before: opening.last, after: rest[code.range.upperBound...].first) { return .unreadable }
            let next = rest[code.range.upperBound...]
            return matches(furtherGroup, in: String(next.prefix(40))) ? .unreadable : .code(code.text)
        }
        let run = rest.prefix { !$0.isWhitespace }.trimmingCharacters(in: .punctuationCharacters)
        return run.count >= 4 && matches(looksLikeACode, in: String(run)) ? .unreadable : .nothing
    }

    /// Whether a run with a letter in it has a symbol at either edge, which a one-time password
    /// can end in ("Kx7mPq2!") as a sentence can. Digits have no such doubt: "(482913)".
    private static func isCutFromAPassword(_ code: String, before: Character?, after: Character?) -> Bool {
        guard code.contains(where: \.isLetter) else { return false }
        return before.map { "*([{".contains($0) } == true || after.map { "!?*-)]}".contains($0) } == true
    }

    private static func isCutFromAPassword(_ range: Range<String.Index>, in line: String) -> Bool {
        isCutFromAPassword(String(line[range]), before: line[..<range.lowerBound].last, after: line[range.upperBound...].first)
    }

    /// "123 456 789 is your code": the pattern found "456 789".
    private static func continuesAnEarlierRun(_ range: Range<String.Index>, in line: String) -> Bool {
        let before = line[..<range.lowerBound].suffix(20)
        guard before.hasSuffix(" "), let previous = before.split(separator: " ").last else { return false }
        return matches(groupWord, in: String(previous))
    }

    /// Whether the words between "code" and "is" or ":" turn it to something else: "code for
    /// order: 12345", "verification code expires at: 1430".
    private static func namesSomethingElse(_ filler: String, isBeforeColon: Bool) -> Bool {
        matches(otherThing, in: filler) || (isBeforeColon && matches(otherThingBeforeColon, in: filler))
    }

    /// "4 8 2 9 1 3" is one character to a box, not a way of grouping them.
    private static func ungroupedIfBoxed(_ code: String) -> String {
        let groups = code.split(separator: " ")
        return groups.allSatisfy { $0.count == 1 } ? groups.joined() : code
    }

    private struct StandaloneCode {
        let code: String
        let lines: Range<Int>
        let isLettersOnly: Bool
    }

    /// Lines that are a code and nothing else, and the lines each covers: a template that draws
    /// one box per character puts each on a line of its own.
    private static func standaloneCodes(in lines: [String]) -> [StandaloneCode] {
        var codes: [StandaloneCode] = []
        var index = 0
        while index < lines.count {
            var end = index
            while end < lines.count, lines[end].count == 1, isCodeCharacter(lines[end]) { end += 1 }
            if end > index {
                let joined = lines[index..<end].joined()
                // Boxes in two groups with a dash between: neither group is the code.
                let isHalf = (end < lines.count && lines[end] == "-") || (index > 0 && lines[index - 1] == "-")
                if !isHalf, (4...8).contains(joined.count), joined.contains(where: \.isNumber) {
                    codes.append(StandaloneCode(code: joined, lines: index..<end, isLettersOnly: false))
                }
                index = end
                continue
            }
            if let code = codeAlone(in: lines[index]) {
                codes.append(StandaloneCode(code: code, lines: index..<(index + 1), isLettersOnly: false))
            } else if matches(lettersOnlyCode, in: lines[index]) {
                codes.append(StandaloneCode(code: lines[index], lines: index..<(index + 1), isLettersOnly: true))
            }
            index += 1
        }
        return codes
    }

    private static func isCodeCharacter(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("A"..."Z").contains($0) }
    }

    private enum Announcement {
        case named(strongly: Bool)
        /// A code was announced, and what stands between it and this line looks like that code.
        case unreadable
        case none
    }

    /// Whether the lines around a line that is a code alone announce it: the heading, then a
    /// sentence or two, then the code (three lines back covers the templates), or the line after
    /// it ("482913 / is your code"). A label between them ("Case", "Austin TX") names the number
    /// itself.
    private static func announcement(above code: StandaloneCode, in lines: [String]) -> Announcement {
        let before = lines[max(0, code.lines.lowerBound - 3)..<code.lines.lowerBound]
        if code.isLettersOnly {
            // Letters alone are a code only right under a line that announces one: elsewhere they
            // are a button or a wordmark.
            guard let previous = before.last, previous.hasSuffix(":"), announces(previous),
                  !matches(buttonWord, in: code.code) else {
                return .none
            }
            return .named(strongly: matches(strongName, in: previous))
        }
        // "… to the phone number ending in:" points at the line, and at no code.
        if let previous = before.last,
           matches(labelOfSomethingElse, in: previous) || (previous.hasSuffix(":") && !announces(previous)) {
            return .none
        }

        if let nearest = before.lastIndex(where: announcesWhatFollows) {
            let between = lines[(nearest + 1)..<code.lines.lowerBound]
            if between.contains(where: isLoneUnreadableRun) { return .unreadable }
            guard between.allSatisfy(isSentence) else { return .none }
            // "4829" over "1377": one code in two halves, or two codes.
            if code.lines.upperBound < lines.count, isCodeAlone(lines[code.lines.upperBound]) { return .unreadable }
            return .named(strongly: before.contains { announcesWhatFollows($0) && matches(strongName, in: $0) })
        }
        guard code.lines.upperBound < lines.count else { return .none }
        let after = lines[code.lines.upperBound]
        guard matches(openingOwnCode, in: after), announces(after) else { return .none }
        return .named(strongly: matches(strongName, in: after))
    }

    /// Whether a sentence of the line names a code in order to give it: not a warning about one,
    /// and not a word on where one was sent.
    private static func announces(_ line: String) -> Bool {
        line.split(whereSeparator: { ".!?".contains($0) }).contains { sentence in
            let sentence = sentence.trimmingCharacters(in: .whitespaces)
            return matches(codeName, in: sentence) && !matches(noAnnouncement, in: sentence)
        }
    }

    /// The same, of a code below the line: "This code expires in 10 minutes." closes an email, and
    /// the number under it is the footer's.
    private static func announcesWhatFollows(_ line: String) -> Bool {
        announces(line) && (line.hasSuffix(":") || !matches(lifetimeWord, in: line))
    }

    /// A sentence and not a label: three words or more, with its punctuation.
    private static func isSentence(_ line: String) -> Bool {
        guard let last = line.last, ".!?:".contains(last) else { return false }
        return line.split(separator: " ").count >= 3
    }

    /// One word with a digit in it that no rule reads as a code ("ABC123XYZ").
    private static func isLoneUnreadableRun(_ line: String) -> Bool {
        line.count >= 4 && !line.contains(" ") && line.contains(where: \.isNumber) && !isCodeAlone(line)
    }

    private static func isCodeAlone(_ line: String) -> Bool {
        codeAlone(in: line) != nil
    }

    private static func codeAlone(in line: String) -> String? {
        firstGroups(of: standalonePattern, in: line).first { !isCutFromAPassword($0.range, in: line) }?.text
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

    private static func lifetime(in text: String) -> String? {
        codeLifetime(in: text).map { "Works for \($0.amount) \($0.unit)\($0.amount == 1 ? "" : "s")" }
    }

    /// How long the code works, and not how long a link does or when a support team answers: the
    /// words just ahead of the verb, or between it and the time, say whose it is.
    private static func codeLifetime(in text: String) -> (amount: Int, unit: String)? {
        guard let lifetimePattern else { return nil }
        for match in lifetimePattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text),
                  let amountRange = Range(match.range(at: 1), in: text),
                  let unitRange = Range(match.range(at: 2), in: text) else {
                continue
            }
            let sentenceSoFar = text[..<range.lowerBound].suffix(60).split(whereSeparator: { ".!?".contains($0) }).last
            let owner = text[..<range.lowerBound].suffix(2).contains(where: { ".!?".contains($0) })
                ? String(text[range])
                : (sentenceSoFar ?? "").split(separator: " ").suffix(3).joined(separator: " ") + " " + text[range]
            if matches(otherOwner, in: owner), !matches(anyCodeWord, in: owner) { continue }

            let amountText = text[amountRange].lowercased()
            guard let amount = Int(amountText) ?? numberWords[amountText], amount > 0 else { continue }
            return (amount, text[unitRange].lowercased().hasPrefix("h") ? "hour" : "minute")
        }
        return nil
    }

    // MARK: - Matching

    private static func firstMatch(of regex: NSRegularExpression?, in text: String) -> NSTextCheckingResult? {
        regex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> Bool {
        firstMatch(of: regex, in: text) != nil
    }

    /// Every match's first capture group.
    private static func firstGroups(of regex: NSRegularExpression?, in text: String) -> [(text: String, range: Range<String.Index>)] {
        guard let regex else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { (String(text[$0]), $0) }
        }
    }

    /// Every place an `announcements` pattern names a code: the name, the words after it, "is" or
    /// ":", an opening quote or bracket, and as much of what follows as a code and its neighbor can
    /// take.
    private static func captures(
        of regex: NSRegularExpression?,
        in line: String
    ) -> [(name: String, filler: String, separator: String, opening: String, rest: String)] {
        guard let regex else { return [] }
        return regex.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { match in
            func group(_ index: Int) -> String {
                Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
            }
            guard let whole = Range(match.range, in: line) else { return nil }
            return (group(1), group(2), group(3), group(4), String(line[whole.upperBound...].prefix(80)))
        }
    }

    /// Entities decoded, invisible characters dropped, runs of spaces made one
    /// (`PreviewTextUtilities`), curly apostrophes and the several hyphens made plain, and web
    /// addresses taken out: a sign-in link's own "code=48291377" is not for typing.
    private static func normalized(_ text: String) -> String {
        let plain = plainSeparators(PreviewTextUtilities.normalizedText(text))
        guard let webAddress else { return plain }
        return webAddress.stringByReplacingMatches(
            in: plain,
            range: NSRange(plain.startIndex..., in: plain),
            withTemplate: "|"
        )
    }

    private static func plainSeparators(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x2019: scalars.append("'")
            case 0x2010...0x2013, 0x2212: scalars.append("-")
            case 0x00A0: scalars.append(" ")
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }
}
