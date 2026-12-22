import Foundation

/// An element an attribute hides, removed through its close tag, linearly. The
/// attribute is either named (`hidden`, or a `style` that hides), read as a browser reads a
/// tag's attributes (`startTags(in:carrying:where:)`), or a quoted value holding a
/// declaration, where the rule is what a regex of the shape `<(NAME)\b[^>]*ATTRIBUTE[^>]*>[\s\S]*?</\1>`
/// (case-insensitive) removed, ATTRIBUTE being
/// `style\s*=\s*['"][^'"]*(?:display\s*:\s*none|…)[^'"]*['"]`.
///
/// The regex tried every `<name` and, at each, read to the tag's `>` and
/// through every attribute before it, and from each tag end it could take to
/// the end of the text for a close tag: a sender's `<div style="a` repeated
/// 8,000 times (101 KB) held a message's snippet for 35 s, and an attribute
/// value holding `<a style='display:none'>` 5,000 times (SwiftSoup writes `<`
/// and `>` in attribute values back out as they came) held each cleanup
/// mode's meaningful-content check for 8 s at 120 KB.
///
/// Here each `<name`'s match is worked out from indexes built once, with the
/// regex's result. A quoted value can hold a `>`: a value that hides the
/// element ends the tag at the first `>` after its closing quote. The regex tries the last
/// such attribute before the tag's first `>` first, then each earlier one, and
/// takes the first whose end has a close tag of the name after it, through
/// the first such close tag. Those ends never decrease from one attribute to
/// the next (a value holds no quote, so a later attribute's value starts at or
/// after an earlier one's closing quote), so the attributes with a close tag
/// after their end come first, and the regex takes the last of them.
///
/// One difference, deliberate: a name is matched to its close tag ignoring
/// ASCII case only. The regex's backreference folded case fully, so `<ss`
/// closed at `</ß>`, `<st` at `</ﬆ>`, and a name spelled with `ſ` or the
/// Kelvin sign at its ASCII spelling. Such a close tag ends nothing here: the
/// element is left in place, or, where a close tag of its name in ASCII
/// follows, removed through that one (`<s hidden>a</ſ>b</s>c` leaves `c`
/// where the regex left `b</s>c`). Handing those names back to the regex kept it quadratic for a whole message
/// whenever one such character appeared (`HTMLMarkupScanTests` pins the
/// difference, compares the rest with each regex, and the named attributes with a
/// regex of a whole tag).
struct HiddenElementRule {
    enum Attribute {
        /// The attribute of this name, in lowercase, on the element's own tag, where `hides`
        /// says so of the element's name and the attribute's value ("" where it has none).
        case named(String, hides: @Sendable (_ element: String, _ value: String) -> Bool)
        /// `word\s*=\s*['"]`, then a value that holds `declaration` and no quote.
        case quoted(word: NSRegularExpression, declaration: NSRegularExpression)
    }

    /// Where an element whose quoted value may hide it starts; a named attribute's tags are
    /// walked instead.
    let elementStart: NSRegularExpression?
    let attribute: Attribute

    /// `MessageProcessor.prepareHTMLForSnippet`'s rule:
    /// `<([a-zA-Z0-9]+)\b[^>]*style\s*=\s*['"][^'"]*(?:display\s*:\s*none|visibility\s*:\s*hidden|mso-hide\s*:\s*all|(?:max-height\s*:\s*0(?:\.0+)?[a-z%]*|opacity\s*:\s*0(?:\.0+)?%?)(?:\s*!\s*important)?\s*(?=[;'"]))[^'"]*['"][^>]*>[\s\S]*?</\1>`.
    ///
    /// A maximum height or an opacity hides the element only where the value is zero: the
    /// value must end the declaration, at a `;` or at the quote that ends the style (the
    /// look ahead reads the quote past the value, as the bounds let it). Until 2026-12-19
    /// the two values had no end, so `opacity:0.8` and `max-height:0.5em` read as zero and
    /// visible text left the conversation list's line through the first close tag of its
    /// element's name (code review of PR 760; `EmailDocument`'s own reading of `opacity`
    /// ends the value the same way).
    ///
    /// Not `font-size:0`, which it held until 2026-12-19: table templates put it on visible
    /// wrappers and set the size again on what is inside (`meaningfulContentRules` leaves it
    /// out for the same reason). A generated signature's rows wrapped that way were removed
    /// through the first `</tr>` after each wrapper, and the two rows left ran together in
    /// the conversation list as "…provide feedback. DirectorNorthwind Capital Markets"
    /// (debug package 2026-12-19, names changed), past the signature passes, which no longer
    /// saw a signature. HONEST SCOPE: a preheader hidden by `font-size:0` alone now reaches
    /// the list line. How many do is not measured; the preheader snippets in wide use also
    /// set `display:none`, `max-height:0` or `opacity:0`, which still hide them.
    static let snippet = HiddenElementRule(
        elementStart: "<([a-zA-Z0-9]+)\\b",
        quotedWord: "style",
        declaration: "display\\s*:\\s*none|visibility\\s*:\\s*hidden|mso-hide\\s*:\\s*all|" +
            "(?:max-height\\s*:\\s*0(?:\\.0+)?[a-z%]*|opacity\\s*:\\s*0(?:\\.0+)?%?)(?:\\s*!\\s*important)?\\s*(?=[;'\"])"
    )

    /// `HTMLMeaningfulContentChecker`'s three rules, in its order: an explicit
    /// `hidden` attribute; a style that does not render (`HiddenElementStyle`);
    /// the hidden-class conventions of email templates, which is
    /// `<([a-zA-Z][a-zA-Z0-9]*)\b[^>]*ATTRIBUTE[^>]*>[\s\S]*?</\1>`.
    ///
    /// The first asks for an attribute named `hidden`. Until 2026-12-22 it was the word
    /// anywhere in the tag (`\bhidden\b`), which `aria-hidden="true"` and
    /// `style="overflow:hidden"` hold too, and neither hides anything from the eye. A shop's
    /// shipping notice whose layout tables are all `aria-hidden="true"` lost everything
    /// between them, read as an email with no content, and the reader showed its plain text
    /// (debug package 2026-12-22).
    ///
    /// The word had also caught two styles that do hide, which the style's own pattern did
    /// not: `max-height:0;overflow:hidden`, and `visibility:hidden` after a font name in
    /// quotes or in a value with none. So the style is an attribute of the tag too, its whole
    /// value read by declaration (code review of PR 765).
    static let meaningfulContentRules: [HiddenElementRule] = ([
        HiddenElementRule(attributeNamed: "hidden") { _, _ in true },
        HiddenElementRule(attributeNamed: "style") { HiddenElementStyle.hides(element: $0, style: $1) },
        HiddenElementRule(
            elementStart: "<([a-zA-Z][a-zA-Z0-9]*)\\b",
            quotedWord: "class",
            declaration: "\\bm-hide\\b|\\bpreheader\\b|\\bpreview-text\\b"
        ),
    ] as [HiddenElementRule?]).compactMap { $0 }

    init(attributeNamed name: String, hides: @escaping @Sendable (_ element: String, _ value: String) -> Bool) {
        self.elementStart = nil
        self.attribute = .named(name.lowercased(), hides: hides)
    }

    init?(elementStart: String, quotedWord: String, declaration: String) {
        guard let start = try? NSRegularExpression(pattern: elementStart, options: [.caseInsensitive]),
              let word = try? NSRegularExpression(pattern: quotedWord, options: [.caseInsensitive]),
              let declaration = try? NSRegularExpression(pattern: declaration, options: [.caseInsensitive]) else {
            return nil
        }
        self.elementStart = start
        self.attribute = .quoted(word: word, declaration: declaration)
    }

    private static let assignmentRegex = try? NSRegularExpression(pattern: "\\s*=\\s*['\"]", options: [.caseInsensitive])
    private static let closeTagRegex = try? NSRegularExpression(pattern: "</([a-zA-Z0-9]+)>", options: [.caseInsensitive])

    /// Every element this rule hides removed, with its close tag.
    func removing(from text: String) -> String {
        switch attribute {
        case .named(let name, let hides):
            return Self.removingElements(startingAt: Self.startTags(in: text, carrying: name, where: hides), from: text)
        case .quoted(let word, let declaration):
            guard let elementStart else { return text }
            return Self.removingElements(
                startingAt: elementStart,
                hiddenBy: QuotedValueIndex(text, word: word, declaration: declaration),
                from: text
            )
        }
    }

    /// Each element that starts at one of the tags, through the first close tag of its name
    /// after that tag. An element with no close tag after it (an `img`) is left in place.
    private static func removingElements(startingAt tags: [StartTag], from text: String) -> String {
        guard !tags.isEmpty else { return text }

        let nsText = text as NSString
        let closeTags = CloseTagPositions(text)
        var result = ""
        var copiedThrough = 0
        for tag in tags where tag.location >= copiedThrough {
            guard let close = closeTags.closes(forName: tag.name)?.first(where: { $0.location > tag.end }) else {
                continue
            }
            result += nsText.substring(with: NSRange(location: copiedThrough, length: tag.location - copiedThrough))
            copiedThrough = NSMaxRange(close)
        }
        guard copiedThrough > 0 else { return text }
        return result + nsText.substring(from: copiedThrough)
    }

    private struct StartTag {
        let name: String
        let location: Int
        /// Where the tag's `>` is.
        let end: Int
    }

    /// The start tags that carry an attribute of this name whose value `hides` the element, read
    /// in one pass as a browser reads them: a value, quoted or not, is no attribute's name, a
    /// quoted `>` ends no tag, markup inside a value is no tag, and of two attributes of one
    /// name the first is the element's. A tag still open at the end of the text (an
    /// unclosed quote) is none, and nothing after its `<` is one either, which is also what
    /// keeps the pass linear.
    private static func startTags(
        in text: String,
        carrying name: String,
        where hides: (_ element: String, _ value: String) -> Bool
    ) -> [StartTag] {
        let units = Array(text.utf16)
        let wanted = Array(name.utf16)
        let count = units.count
        let lessThan: UInt16 = 0x3C, greaterThan: UInt16 = 0x3E, slash: UInt16 = 0x2F
        let equals: UInt16 = 0x3D, doubleQuote: UInt16 = 0x22, singleQuote: UInt16 = 0x27

        func isSpace(_ unit: UInt16) -> Bool {
            unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0C || unit == 0x0D
        }
        func lowercased(_ unit: UInt16) -> UInt16 {
            (0x41...0x5A).contains(unit) ? unit + 0x20 : unit
        }

        var tags: [StartTag] = []
        var index = 0
        while index < count {
            guard units[index] == lessThan,
                  index + 1 < count,
                  (0x61...0x7A).contains(lowercased(units[index + 1])) else {
                index += 1
                continue
            }
            let location = index
            index += 1
            while index < count, !isSpace(units[index]), units[index] != slash, units[index] != greaterThan {
                index += 1
            }
            let nameEnd = index

            var value: Range<Int>?
            while true {
                while index < count, isSpace(units[index]) || units[index] == slash { index += 1 }
                guard index < count, units[index] != greaterThan else { break }

                // An `=` where a name starts is part of the name, as a browser has it.
                let attributeStart = index
                index += 1
                while index < count, !isSpace(units[index]), units[index] != slash,
                      units[index] != greaterThan, units[index] != equals {
                    index += 1
                }
                let isWanted = value == nil && units[attributeStart..<index].lazy.map(lowercased).elementsEqual(wanted)
                if isWanted { value = index..<index }

                while index < count, isSpace(units[index]) { index += 1 }
                guard index < count, units[index] == equals else { continue }
                index += 1
                while index < count, isSpace(units[index]) { index += 1 }
                guard index < count else { break }
                let quote = units[index]
                if quote == doubleQuote || quote == singleQuote {
                    index += 1
                    let valueStart = index
                    while index < count, units[index] != quote { index += 1 }
                    if isWanted { value = valueStart..<index }
                    // Past the closing quote, or past the end where nothing closes it.
                    index += 1
                } else {
                    let valueStart = index
                    while index < count, !isSpace(units[index]), units[index] != greaterThan { index += 1 }
                    if isWanted { value = valueStart..<index }
                }
            }
            guard index < count else { break }
            if let value {
                let element = String(decoding: units[(location + 1)..<nameEnd], as: UTF16.self)
                if hides(element, String(decoding: units[value], as: UTF16.self)) {
                    tags.append(StartTag(name: element, location: location, end: index))
                }
            }
            index += 1
        }
        return tags
    }

    private static func removingElements(
        startingAt elementStart: NSRegularExpression,
        hiddenBy attributes: QuotedValueIndex,
        from text: String
    ) -> String {
        let nsText = text as NSString
        let length = nsText.length
        let closeTags = CloseTagPositions(text)

        var result = ""
        var copiedThrough = 0
        var searchFrom = 0
        var knownTagEnd: (from: Int, at: Int?)?
        func firstTagEnd(from location: Int) -> Int? {
            if let knownTagEnd, location >= knownTagEnd.from,
               knownTagEnd.at.map({ location <= $0 }) ?? true {
                return knownTagEnd.at
            }
            let found = nsText.range(
                of: ">",
                options: .literal,
                range: NSRange(location: location, length: length - location)
            )
            let at = found.location == NSNotFound ? nil : found.location
            knownTagEnd = (from: location, at: at)
            return at
        }

        while searchFrom < length,
              let start = elementStart.firstMatch(
                in: text,
                options: [],
                range: NSRange(location: searchFrom, length: length - searchFrom)
              ) {
            let nameEnd = NSMaxRange(start.range)
            guard let tagEnd = firstTagEnd(from: nameEnd) else { break }
            let candidates = attributes.indices(atOrAfter: nameEnd, before: tagEnd)
            var matchEnd: Int?
            if !candidates.isEmpty,
               let closes = closeTags.closes(forName: nsText.substring(with: start.range(at: 1))),
               let lastClose = closes.last?.location,
               let lastWithClose = attributes.lastIndex(in: candidates, where: { $0.elementEnd < lastClose }) {
                let elementEnd = attributes[lastWithClose].elementEnd
                matchEnd = closes.first { $0.location > elementEnd }.map(NSMaxRange)
            }
            guard let matchEnd else {
                searchFrom = start.range.location + 1
                continue
            }
            result += nsText.substring(with: NSRange(
                location: copiedThrough,
                length: start.range.location - copiedThrough
            ))
            copiedThrough = matchEnd
            searchFrom = copiedThrough
        }
        guard copiedThrough > 0 else { return text }
        result += nsText.substring(from: copiedThrough)
        return result
    }

    /// Every place the attribute can be, in order, with the `>` an element's
    /// tag would end at if the regex took it there.
    private struct QuotedValueIndex {
        struct Entry {
            let location: Int
            let elementEnd: Int
        }

        private let entries: [Entry]

        init(_ text: String, word: NSRegularExpression, declaration: NSRegularExpression) {
            let nsText = text as NSString
            let length = nsText.length
            var entries: [Entry] = []
            var knownTagEnd: (from: Int, at: Int?)?
            func firstTagEnd(from location: Int) -> Int? {
                if let knownTagEnd, location >= knownTagEnd.from,
                   knownTagEnd.at.map({ location <= $0 }) ?? true {
                    return knownTagEnd.at
                }
                let found = nsText.range(
                    of: ">",
                    options: .literal,
                    range: NSRange(location: location, length: length - location)
                )
                let at = found.location == NSNotFound ? nil : found.location
                knownTagEnd = (from: location, at: at)
                return at
            }

            guard let assignmentRegex = HiddenElementRule.assignmentRegex else {
                self.entries = []
                return
            }
            let quotes = CharacterSet(charactersIn: "'\"")
            var searchFrom = 0
            while searchFrom < length,
                  let found = word.firstMatch(
                    in: text,
                    options: [],
                    range: NSRange(location: searchFrom, length: length - searchFrom)
                  ) {
                searchFrom = found.range.location + 1
                let afterWord = NSMaxRange(found.range)
                guard let assignment = assignmentRegex.firstMatch(
                    in: text,
                    options: .anchored,
                    range: NSRange(location: afterWord, length: length - afterWord)
                ) else { continue }
                let valueStart = NSMaxRange(assignment.range)
                let closingQuote = nsText.rangeOfCharacter(
                    from: quotes,
                    options: .literal,
                    range: NSRange(location: valueStart, length: length - valueStart)
                )
                // Transparent bounds: a `\b` at the value's edge reads the
                // quote beside it, as the whole regex did.
                guard closingQuote.location != NSNotFound,
                      declaration.firstMatch(
                        in: text,
                        options: .withTransparentBounds,
                        range: NSRange(location: valueStart, length: closingQuote.location - valueStart)
                      ) != nil,
                      let elementEnd = firstTagEnd(from: closingQuote.location + 1) else { continue }
                entries.append(Entry(location: found.range.location, elementEnd: elementEnd))
            }
            self.entries = entries
        }

        subscript(index: Int) -> Entry { entries[index] }

        /// The entries in `[location, end)`.
        func indices(atOrAfter location: Int, before end: Int) -> Range<Int> {
            let lower = firstIndex { $0.location >= location }
            let upper = firstIndex { $0.location >= end }
            return lower..<max(lower, upper)
        }

        /// The last index in `range` whose entry satisfies `predicate`, which
        /// holds for a prefix of the entries in order.
        func lastIndex(in range: Range<Int>, where predicate: (Entry) -> Bool) -> Int? {
            var low = range.lowerBound
            var high = range.upperBound
            while low < high {
                let middle = (low + high) / 2
                if predicate(entries[middle]) {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            return low > range.lowerBound ? low - 1 : nil
        }

        /// The first index whose entry satisfies `predicate`, which holds for
        /// a suffix of the entries in order.
        private func firstIndex(where predicate: (Entry) -> Bool) -> Int {
            var low = 0
            var high = entries.count
            while low < high {
                let middle = (low + high) / 2
                if predicate(entries[middle]) {
                    high = middle
                } else {
                    low = middle + 1
                }
            }
            return low
        }
    }

    /// Every `</name>` whose name is ASCII, by name ignoring ASCII case.
    private struct CloseTagPositions {
        /// Close tags in order, with a binary search for the first after a
        /// location.
        struct SortedCloses {
            fileprivate let ranges: [NSRange]

            var last: NSRange? { ranges.last }

            func first(where isAfter: (NSRange) -> Bool) -> NSRange? {
                var low = 0
                var high = ranges.count
                while low < high {
                    let middle = (low + high) / 2
                    if isAfter(ranges[middle]) {
                        high = middle
                    } else {
                        low = middle + 1
                    }
                }
                return low < ranges.count ? ranges[low] : nil
            }
        }

        private var rangesByName: [String: [NSRange]] = [:]

        init(_ text: String) {
            guard let closeTagRegex = HiddenElementRule.closeTagRegex else { return }
            let nsText = text as NSString
            for match in closeTagRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
                if let key = Self.key(nsText.substring(with: match.range(at: 1))) {
                    rangesByName[key, default: []].append(match.range)
                }
            }
        }

        /// ASCII names compare ignoring ASCII case; nil for any other.
        private static func key(_ name: String) -> String? {
            name.utf16.allSatisfy { $0 < 0x80 } ? name.lowercased() : nil
        }

        /// Nil for a name outside ASCII, which closes nothing.
        func closes(forName name: String) -> SortedCloses? {
            Self.key(name).map { SortedCloses(ranges: rangesByName[$0] ?? []) }
        }
    }
}
