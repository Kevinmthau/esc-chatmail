import Foundation

/// Legacy/plain-text-only fallback for removing quoted text and signatures.
/// Normal chat bubbles should use persisted Message.chatPreviewText; this remains
/// for true plain-text-only emails and old records missing chatPreviewText.
enum PlainTextQuoteRemover {

    // MARK: - Quote Indicator Patterns

    /// Regex patterns that indicate quoted content (string form for reference)
    ///
    /// Each pattern with `.+` starts at a line start (`(?:^|\n)`, with the
    /// line's leading spaces), and a pattern with two or three of them bounds
    /// each one. Unanchored, a pattern was tried at every occurrence of its
    /// first word ("le ", "am ", "from: "…) with `.+` running to the end of
    /// the line, and nested `.+` made each try quadratic or cubic in the line:
    /// one crafted 30,000-character line held a sync for 43 s. Anchored and
    /// bounded, a line costs at most the product of its bounds
    /// (`PlainTextQuoteRemoverPatternCostTests`). An attribution in the middle
    /// of a line, or longer than the bounds, is no longer recognized here;
    /// `web/src/mime/text.ts` keeps the same patterns. The exceptions are
    /// Apple Mail's quoted attributions ("> On …, at …, … wrote:", "> Am …
    /// schrieb …:" and the other languages'), which stay unanchored and are
    /// only bounded: the line unwrapping ahead of this pass joins them to the
    /// sign-off above ("Jordan > On Feb 15, …"), and each starts at its
    /// literal "> On ", "> Am "…, so each try is bounded and the cost stays
    /// linear.
    private static let quoteIndicatorPatternStrings = [
        // Time-based quotes - English
        // Require "On" at start of string or after newline to avoid mid-sentence matches
        // (e.g., "I need to reload on the Chablis" should not match)
        "(?:^|\\n)On .+ wrote:",
        "(?:^|\\n)On .{1,200}, .{1,200} wrote:",
        "> On .{1,100}, at [^,\\n]{1,40}, .{1,200} wrote:",
        // iOS/Apple Mail format: "On Jan 30, 2026 at 7:32 PM, Name" (wrote: may be on next line)
        "On [A-Z][a-z]+ \\d{1,2}, \\d{4} at \\d{1,2}:\\d{2}\\s*[AP]M,",

        // International quote patterns
        // German: "Am [date] schrieb [name]:"
        "(?:^|\\n)[ \\t]*Am .{1,200} schrieb .{1,200}:",
        "> Am .{1,200} schrieb .{1,200}:",
        // French: "Le [date] [name] a écrit :" or "Le [date], [name] a écrit :"
        "(?:^|\\n)[ \\t]*Le .+ a écrit\\s*:",
        "> Le .{1,200} a écrit\\s*:",
        // Spanish: "El [date] [name] escribió:"
        "(?:^|\\n)[ \\t]*El .+ escribió:",
        "> El .{1,200} escribió:",
        // Italian: "Il [date] [name] ha scritto:"
        "(?:^|\\n)[ \\t]*Il .+ ha scritto:",
        "> Il .{1,200} ha scritto:",
        // Portuguese: "Em [date] [name] escreveu:"
        "(?:^|\\n)[ \\t]*Em .+ escreveu:",
        "> Em .{1,200} escreveu:",
        // Dutch: "Op [date] schreef [name]:"
        "(?:^|\\n)[ \\t]*Op .{1,200} schreef .{1,200}:",
        "> Op .{1,200} schreef .{1,200}:",

        // Header-based quotes - Outlook style (uses "Sent:")
        "(?:^|\\n)[ \\t]*From: .+\nSent: .+\nTo: .+\nSubject: .+",
        "(?:^|\\n)[ \\t]*From: .+\nSent: .+\nTo: .+\nCc: .+\nSubject: .+",
        // Header-based quotes - Apple Mail style (uses "Date:")
        "(?:^|\\n)[ \\t]*From: .+\nDate: .+\nTo: .+\nSubject: .+",
        "(?:^|\\n)[ \\t]*From: .+\nDate: .+\nTo: .+\nCc: .+\nSubject: .+",
        "-----Original Message-----",
        "________________________________",

        // International header patterns
        // German
        "(?:^|\\n)[ \\t]*Von: .+\nGesendet: .+\nAn: .+\nBetreff: .+",
        // French
        "(?:^|\\n)[ \\t]*De\\s*: .+\nEnvoyé\\s*: .+\nÀ\\s*: .+\nObjet\\s*: .+",
        // Spanish
        "(?:^|\\n)[ \\t]*De: .+\nEnviado: .+\nPara: .+\nAsunto: .+",

        // Forward indicators - English
        "Begin forwarded message:",
        // Handles common dashed variants like:
        // "---------- Forwarded message ---------"
        // "---------- Forwarded message"
        // "----- Forwarded message -----"
        // Leading spaces only: a `\s*` here crossed newlines, and a run of
        // blank lines before the marker cost the run's length at each of them.
        "(?:^|\\n)[ \\t]*-{2,}\\s*Forwarded message\\b.*",
        // Handles soft-wrapped variants where the marker appears inline after intro text.
        "\\s-{2,}\\s*Forwarded message\\b.*",
        "---------- Forwarded message ---------",
        "------ Original Message ------",
        "(?:^|\\n)[ \\t]*-{2,}\\s*Original Message\\b.*",

        // Forward indicators - International
        "Weitergeleitete Nachricht",   // German
        "Message transféré",            // French
        "Mensaje reenviado",            // Spanish
        "Messaggio inoltrato",          // Italian
        "Mensagem encaminhada",         // Portuguese
        "Doorgestuurd bericht",         // Dutch
    ]

    /// A run of literal characters that every match of the pattern contains,
    /// for the patterns whose `.+` makes a miss expensive. `Le .+ a écrit`
    /// is tried at every "le " in the text (no anchor, no word boundary, any
    /// case), each try reading to the end of the line, so a long joined
    /// paragraph cost one line's length per "table ", "people " or "simple ".
    /// The literal is searched once, with the same options; where it is
    /// absent the pattern cannot match and is skipped, so the result is the
    /// same. Each literal is the pattern's own run of literal characters,
    /// between two non-literal atoms, so case folding treats it alike in both.
    private static let requiredLiteralByPattern: [String: String] = [
        "(?:^|\\n)On .+ wrote:": " wrote:",
        "(?:^|\\n)On .{1,200}, .{1,200} wrote:": " wrote:",
        "> On .{1,100}, at [^,\\n]{1,40}, .{1,200} wrote:": " wrote:",
        "(?:^|\\n)[ \\t]*Am .{1,200} schrieb .{1,200}:": " schrieb ",
        "> Am .{1,200} schrieb .{1,200}:": " schrieb ",
        "(?:^|\\n)[ \\t]*Le .+ a écrit\\s*:": " a écrit",
        "> Le .{1,200} a écrit\\s*:": " a écrit",
        "(?:^|\\n)[ \\t]*El .+ escribió:": " escribió:",
        "> El .{1,200} escribió:": " escribió:",
        "(?:^|\\n)[ \\t]*Il .+ ha scritto:": " ha scritto:",
        "> Il .{1,200} ha scritto:": " ha scritto:",
        "(?:^|\\n)[ \\t]*Em .+ escreveu:": " escreveu:",
        "> Em .{1,200} escreveu:": " escreveu:",
        "(?:^|\\n)[ \\t]*Op .{1,200} schreef .{1,200}:": " schreef ",
        "> Op .{1,200} schreef .{1,200}:": " schreef ",
        "(?:^|\\n)[ \\t]*From: .+\nSent: .+\nTo: .+\nSubject: .+": "\nSent: ",
        "(?:^|\\n)[ \\t]*From: .+\nSent: .+\nTo: .+\nCc: .+\nSubject: .+": "\nSent: ",
        "(?:^|\\n)[ \\t]*From: .+\nDate: .+\nTo: .+\nSubject: .+": "\nDate: ",
        "(?:^|\\n)[ \\t]*From: .+\nDate: .+\nTo: .+\nCc: .+\nSubject: .+": "\nDate: ",
        "(?:^|\\n)[ \\t]*Von: .+\nGesendet: .+\nAn: .+\nBetreff: .+": "\nGesendet: ",
        "(?:^|\\n)[ \\t]*De: .+\nEnviado: .+\nPara: .+\nAsunto: .+": "\nEnviado: ",
    ]

    private struct QuotePattern {
        let regex: NSRegularExpression
        /// The `requiredLiteralByPattern` entry and its compiled search.
        let requiredLiteral: (text: String, regex: NSRegularExpression)?
        /// Apple Mail's quoted attributions only: the "> On ", "> Am "… every
        /// match starts with (`quotedAttributionSearchRange`).
        let quotedStartLiteral: NSRegularExpression?
    }

    /// How many starts of an Apple Mail quoted attribution ("> On ", "> Am "…)
    /// are tried. Those patterns stay unanchored (see
    /// `quoteIndicatorPatternStrings`), so each is tried at every occurrence of
    /// its start literal at the cost of its bounds: about 36 µs each, 4 to 5 s
    /// a megabyte of crafted text for each pattern on a path that is not capped
    /// (the ingest snippet, `TextSnippetCreator`, reads the whole body). Past
    /// this many occurrences the search stops a little after the last one it
    /// tries (`quotedAttributionSearchTail`), which bounds each pattern at
    /// about 40 ms. The text itself is never cut: the other patterns and
    /// detectors still read all of it, and `bodyText` and `cleanedSnippet` are
    /// not capped. Only a text with more than this many "> On " (or "> Am "…)
    /// before its first such attribution reads differently.
    static let quotedAttributionStartLimit = 1_024

    /// UTF-16 units searched past the last tried start: more than the longest
    /// match of a quoted pattern's bounds (two of 200 characters, each up to
    /// two units), with room for about 3,000 units of the unbounded `\s*`
    /// before "a écrit"'s colon. A longer run there is not found past the limit.
    static let quotedAttributionSearchTail = 4_096

    /// Pre-compiled regex patterns for performance (compiled once at class load)
    private static let compiledQuotePatterns: [QuotePattern] = {
        quoteIndicatorPatternStrings.compactMap { pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            let requiredLiteral = requiredLiteralByPattern[pattern].flatMap { literal in
                (try? NSRegularExpression(
                    pattern: NSRegularExpression.escapedPattern(for: literal),
                    options: [.caseInsensitive]
                )).map { (text: literal, regex: $0) }
            }
            let quotedStartLiteral: NSRegularExpression? = pattern.hasPrefix("> ")
                ? try? NSRegularExpression(
                    pattern: NSRegularExpression.escapedPattern(for: String(pattern.prefix(5))),
                    options: [.caseInsensitive]
                )
                : nil
            return QuotePattern(
                regex: regex,
                requiredLiteral: requiredLiteral,
                quotedStartLiteral: quotedStartLiteral
            )
        }
    }()

    // MARK: - Public API

    /// Removes quoted text from plain text email content
    /// - Parameter text: The plain text content to clean
    /// - Parameter sender: Who sent the message the text is the body of; `.unknown` for own
    ///   mail and for text with no message. Required, with no default.
    /// - Returns: Text with quotes and signatures removed, or nil if input was nil
    static func removeQuotes(from text: String?, sender: SignatureSender) -> String? {
        guard let text = text else { return nil }
        return extractQuotes(from: text, sender: sender).mainContent
    }

    /// Extracts quotes from plain text email content, returning both main content and quoted parts
    /// - Parameter text: The plain text content to process
    /// - Parameter removingSignature: Whether to remove trailing signature blocks from the main content
    /// - Parameter sender: Who sent the message, for the signature pass. A caller that removes
    ///   no signature makes no signature decision and passes `.unknown`.
    /// - Returns: QuoteExtractionResult with main content and extracted quotes
    static func extractQuotes(
        from text: String,
        removingSignature: Bool = true,
        sender: SignatureSender
    ) -> QuoteExtractionResult {
        var cleanText = text
        var quotedParts: [QuotedPart] = []
        var earliestQuoteIndex = cleanText.count
        var quoteAttribution: String?

        // Find earliest regex quote indicator and capture attribution
        let (patternIndex, attribution) = findEarliestPatternMatchWithAttribution(in: cleanText)
        if patternIndex < earliestQuoteIndex {
            earliestQuoteIndex = patternIndex
            quoteAttribution = attribution
        }

        // Check for consecutive ">" quote lines (also detects attribution lines before them)
        let (consecutiveIndex, consecutiveAttribution) = findConsecutiveQuoteLinesWithAttribution(in: cleanText)
        if consecutiveIndex < earliestQuoteIndex {
            earliestQuoteIndex = consecutiveIndex
            quoteAttribution = consecutiveAttribution
        }

        // Outlook/Apple-style header blocks can include blank lines and wrapped address lines.
        // Detect these structurally to avoid relying only on strict contiguous regex patterns.
        let (headerBlockIndex, headerBlockAttribution) = findHeaderBlockQuoteBoundaryWithAttribution(in: cleanText)
        if headerBlockIndex < earliestQuoteIndex {
            earliestQuoteIndex = headerBlockIndex
            quoteAttribution = headerBlockAttribution
        }

        // Extract quoted content before truncating
        if earliestQuoteIndex < cleanText.count {
            let endIndex = cleanText.index(cleanText.startIndex, offsetBy: earliestQuoteIndex)
            var quotedText = String(cleanText[endIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)

            cleanText = String(cleanText[..<endIndex])

            // Bottom-posted reply rescue: when the message STARTS with the
            // quote (nothing before it), the author's text sits after the
            // ">"-prefixed block. Truncation alone would return an empty
            // bubble for a message that has real content. The rescue must
            // run before the quoted part is captured so recovered lines
            // move out of the quoted region instead of appearing in both.
            if cleanText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                (cleanText, quotedText) = bottomPostedRescue(inQuotedRegion: quotedText)
            }

            // Clean up the quoted text (remove quote markers like ">") and get nesting level
            let (cleanedQuote, nestingLevel) = cleanQuotedText(quotedText)
            if !cleanedQuote.isEmpty {
                quotedParts.append(QuotedPart(
                    text: cleanedQuote,
                    attribution: quoteAttribution,
                    nestingLevel: nestingLevel
                ))
            }
        }

        // Remove signatures (optional).
        if removingSignature {
            cleanText = RepeatedSignatureRemover.removeSignature(from: cleanText) {
                quotedParts.map(\.text).joined(separator: "\n")
            }
            cleanText = removeSignature(from: cleanText, sender: sender)
        }

        let mainContent = cleanText.trimmingCharacters(in: .whitespacesAndNewlines)
        return QuoteExtractionResult(mainContent: mainContent, quotedParts: quotedParts)
    }

    /// Removes email signatures and boilerplate from text
    /// - Parameter text: The text to clean
    /// - Parameter sender: Who sent the message the text is the body of
    /// - Returns: Text with signature removed
    static func removeSignature(from text: String, sender: SignatureSender) -> String {
        PlainTextSignatureRemover.removeSignature(from: text, sender: sender)
    }

    // MARK: - Private Helpers

    /// Recovers a bottom-posted reply's own text from a quote-first region:
    /// the non-">"-prefixed lines that FOLLOW the last ">"-prefixed line.
    /// Returns the recovered content plus the quoted region with those lines
    /// removed, so recovered text renders once (as the bubble), never twice.
    /// Requires an actual ">" block — without markers there is no reliable
    /// boundary between quoted history and new text, so nothing is recovered.
    /// Attribution/header/forward-marker lines never count as content.
    /// Known limitation: for interleaved inline replies ("> question" /
    /// "answer" pairs) only the segment after the LAST ">" line is recovered;
    /// earlier answers stay inside the quoted region, next to the lines they
    /// answer. A bare mid-quote line is more often a soft-wrapped
    /// continuation of the quoted text than new writing, so hoisting every
    /// interleaved segment would risk putting the quoted author's words in
    /// the reply bubble.
    private static func bottomPostedRescue(
        inQuotedRegion quotedRegion: String
    ) -> (content: String, remainingQuotedRegion: String) {
        let lines = quotedRegion.components(separatedBy: .newlines)
        guard let lastQuoteMarkerLineIndex = lines.lastIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix(">")
        }) else {
            return ("", quotedRegion)
        }

        let trailingLines = lines[(lastQuoteMarkerLineIndex + 1)...].filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return true }

            let lowercased = trimmed.lowercased()
            if isQuoteAttributionLine(lowercased) {
                return false
            }
            if headerPrefixesLowercased.contains(where: { lowercased.hasPrefix($0) }) {
                return false
            }
            if forwardMarkersLowercased.contains(where: { lowercased.contains($0) }) {
                return false
            }
            return true
        }

        let content = trailingLines
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else {
            return ("", quotedRegion)
        }

        let remainingQuotedRegion = lines[...lastQuoteMarkerLineIndex]
            .joined(separator: "\n")
        return (content, remainingQuotedRegion)
    }

    /// Finds the earliest match of any quote indicator pattern
    private static func findEarliestPatternMatch(in text: String) -> Int {
        return findEarliestPatternMatchWithAttribution(in: text).0
    }

    /// Finds the earliest match of any quote indicator pattern, returning both index and attribution.
    /// `skipsPatternsMissingTheirLiteral` is false only in the test that shows the
    /// `requiredLiteralByPattern` shortcut changes no answer.
    static func findEarliestPatternMatchWithAttribution(
        in text: String,
        skipsPatternsMissingTheirLiteral: Bool = true
    ) -> (Int, String?) {
        var earliestIndex = text.count
        var attribution: String?
        let range = NSRange(location: 0, length: text.utf16.count)
        var literalIsPresent: [String: Bool] = [:]

        for pattern in compiledQuotePatterns {
            if skipsPatternsMissingTheirLiteral, let literal = pattern.requiredLiteral {
                let isPresent = literalIsPresent[literal.text] ?? {
                    let found = literal.regex.firstMatch(in: text, options: [], range: range) != nil
                    literalIsPresent[literal.text] = found
                    return found
                }()
                guard isPresent else { continue }
            }
            let regex = pattern.regex
            let searchRange = pattern.quotedStartLiteral.map {
                quotedAttributionSearchRange(in: text, fullRange: range, startLiteral: $0)
            } ?? range
            if let match = regex.firstMatch(in: text, options: [], range: searchRange),
               let matchRange = Range(match.range, in: text) {
                let index = text.distance(from: text.startIndex, to: matchRange.lowerBound)
                if index < earliestIndex {
                    earliestIndex = index
                    // Extract the matched text as attribution (e.g., "On Jan 1, John wrote:")
                    let matchedText = String(text[matchRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let lowercased = matchedText.lowercased()
                    // Only use as attribution if it looks like a quote header
                    // Include international patterns
                    let quoteKeywords = [
                        // English
                        "wrote:", "from:", "forwarded message",
                        // German
                        "schrieb:", "von:", "weitergeleitete nachricht",
                        // French
                        "a écrit", "de:", "message transféré",
                        // Spanish
                        "escribió:", "mensaje reenviado",
                        // Italian
                        "ha scritto:", "messaggio inoltrato",
                        // Portuguese
                        "escreveu:", "mensagem encaminhada",
                        // Dutch
                        "schreef:", "doorgestuurd bericht"
                    ]
                    if quoteKeywords.contains(where: { lowercased.contains($0) }) {
                        attribution = matchedText
                    }
                }
            }
        }

        return (earliestIndex, attribution)
    }

    /// The whole text, unless its start literal occurs more than
    /// `quotedAttributionStartLimit` times: then up to the last occurrence tried
    /// plus `quotedAttributionSearchTail`. A match found in the shorter range is
    /// a match in the text (the quoted patterns read nothing past their end),
    /// and a match that starts at a tried occurrence fits in it unless the
    /// `\s*` before "a écrit"'s colon, which is unbounded, runs past the tail.
    static func quotedAttributionSearchRange(
        in text: String,
        fullRange: NSRange,
        startLiteral: NSRegularExpression
    ) -> NSRange {
        var seen = 0
        var lastTriedStart: Int?
        var searchFrom = fullRange.location
        let end = NSMaxRange(fullRange)
        while searchFrom < end,
              let match = startLiteral.firstMatch(
                in: text,
                options: [],
                range: NSRange(location: searchFrom, length: end - searchFrom)
              ) {
            seen += 1
            if seen > quotedAttributionStartLimit, let lastTriedStart {
                var cut = min(end, lastTriedStart + quotedAttributionSearchTail)
                // Never between the two halves of a surrogate pair.
                if cut < end, UTF16.isLeadSurrogate((text as NSString).character(at: cut - 1)) {
                    cut -= 1
                }
                return NSRange(location: fullRange.location, length: cut - fullRange.location)
            }
            lastTriedStart = match.range.location
            searchFrom = match.range.location + max(1, match.range.length)
        }
        return fullRange
    }

    /// Pre-compiled regex for collapsing excessive newlines (performance optimization)
    private static let excessiveNewlinesPattern: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "\n{3,}", options: [])
    }()

    // Pre-computed lowercased header prefixes for efficient case-insensitive matching
    // Using Set for O(1) lookup and automatic deduplication
    // Include both with and without space before colon for French patterns (some clients vary)
    private static let headerPrefixesLowercased: Set<String> = [
        // English
        "from:", "sent:", "to:", "subject:", "date:", "cc:",
        // German
        "von:", "gesendet:", "an:", "betreff:", "datum:",
        // French (both with and without space before colon - varies by client)
        "de:", "de :", "envoyé:", "envoyé :", "à:", "à :", "objet:", "objet :",
        // Spanish (de:, enviado: already in French/Portuguese)
        "para:", "asunto:",
        // Italian
        "da:", "inviato:", "oggetto:",
        // Portuguese (de:, enviado: already covered)
        "assunto:",
        // Dutch
        "van:", "verzonden:", "aan:", "onderwerp:"
    ]

    // Header groups used for structural quote boundary detection.
    private static let fromHeaderPrefixesLowercased = QuoteHeaderPatterns.fromPrefixes

    private static let toHeaderPrefixesLowercased = QuoteHeaderPatterns.toPrefixes

    private static let sentOrDateHeaderPrefixesLowercased = QuoteHeaderPatterns.sentOrDatePrefixes

    private static let subjectHeaderPrefixesLowercased = QuoteHeaderPatterns.subjectPrefixes

    // Pre-computed lowercased forward markers for efficient matching
    private static let forwardMarkersLowercased: [String] = [
        "-----original message-----",
        "begin forwarded message",
        "forwarded message",
        "________________________________",
        "weitergeleitete nachricht",
        "message transféré",
        "mensaje reenviado",
        "messaggio inoltrato",
        "mensagem encaminhada",
        "doorgestuurd bericht"
    ]

    /// Cleans up quoted text by removing quote markers and excessive whitespace
    /// Returns both the cleaned text and the maximum nesting level found
    private static func cleanQuotedText(_ text: String) -> (cleanedText: String, maxNestingLevel: Int) {
        let lines = text.components(separatedBy: .newlines)
        var cleanedLines: [String] = []
        var maxNestingLevel = 0

        for line in lines {
            // Count and strip leading ">" quote markers efficiently in a single pass
            let (cleanLine, lineNestingLevel) = stripQuoteMarkers(from: line)

            // Track maximum nesting level across all lines
            maxNestingLevel = max(maxNestingLevel, lineNestingLevel)

            // Skip empty lines early to avoid unnecessary lowercasing
            let trimmedLine = cleanLine.trimmingCharacters(in: .whitespaces)
            if trimmedLine.isEmpty {
                cleanedLines.append(cleanLine)
                continue
            }

            // Only lowercase once per line for all pattern matching
            let lowercased = cleanLine.lowercased()

            // Skip "On ... wrote:" patterns (English and international)
            if isQuoteAttributionLine(lowercased) {
                continue
            }

            // Skip header lines (From/Sent/To/Subject and international equivalents)
            if headerPrefixesLowercased.contains(where: { lowercased.hasPrefix($0) }) {
                continue
            }

            // Skip forward/original message markers
            if forwardMarkersLowercased.contains(where: { lowercased.contains($0) }) {
                continue
            }

            cleanedLines.append(cleanLine)
        }

        // Join and clean up excessive whitespace
        var result = cleanedLines.joined(separator: "\n")

        // Use pre-compiled regex for performance
        if let regex = excessiveNewlinesPattern {
            result = regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: NSRange(location: 0, length: result.utf16.count),
                withTemplate: "\n\n"
            )
        } else {
            // Fallback if regex compilation failed
            result = result.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        }

        return (result.trimmingCharacters(in: .whitespacesAndNewlines), maxNestingLevel)
    }

    /// Strips leading ">" quote markers from a line and returns the clean line with nesting level
    /// Optimized to count markers and slice once instead of creating intermediate strings
    private static func stripQuoteMarkers(from line: String) -> (cleanedLine: String, nestingLevel: Int) {
        var index = line.startIndex
        var nestingLevel = 0

        // Count leading ">" markers and whitespace in a single pass
        while index < line.endIndex {
            let char = line[index]
            if char == ">" {
                nestingLevel += 1
                index = line.index(after: index)
                // Skip optional space after ">"
                if index < line.endIndex && line[index] == " " {
                    index = line.index(after: index)
                }
            } else if char == " " || char == "\t" {
                // Skip leading whitespace before quote markers
                index = line.index(after: index)
            } else {
                break
            }
        }

        // Return the substring from the current index
        let cleanedLine = String(line[index...])
        return (cleanedLine, nestingLevel)
    }

    /// Checks if a lowercased line is a quote attribution (e.g., "On Jan 1, John wrote:" or "John wrote:")
    private static func isQuoteAttributionLine(_ lowercased: String) -> Bool {
        let wrotePatterns = ["wrote:", "schrieb:", "a écrit", "escribió:", "ha scritto:", "escreveu:", "schreef:"]

        // Must contain a "wrote" pattern
        guard wrotePatterns.contains(where: { lowercased.contains($0) }) else {
            return false
        }

        // Accept if line ends with the "wrote" pattern (e.g., "John wrote:")
        // This handles simple attributions without date prefixes
        if wrotePatterns.contains(where: { lowercased.hasSuffix($0) }) {
            return true
        }

        // Also accept if has a date prefix pattern (e.g., "On Jan 1, John wrote:")
        let datePatterns = ["on ", "am ", "le ", "el ", "il ", "em ", "op "]
        return datePatterns.contains(where: { lowercased.contains($0) })
    }

    /// Finds the start of consecutive ">" quoted lines (2+ lines)
    /// Also looks backwards for attribution lines (e.g., "John wrote:") to include them
    /// Returns both the index and any detected attribution
    private static func findConsecutiveQuoteLinesWithAttribution(in text: String) -> (Int, String?) {
        let lines = text.components(separatedBy: .newlines)
        var consecutiveQuoteLines = 0

        for (index, line) in lines.enumerated() {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.hasPrefix(">") {
                consecutiveQuoteLines += 1
                // If we find 2+ consecutive quote lines, consider it quoted text
                if consecutiveQuoteLines >= 2 {
                    var firstQuoteLineIndex = index - consecutiveQuoteLines + 1
                    var attribution: String?

                    // Check if the line before the first quote line is an attribution
                    // (e.g., "John wrote:", "Hans schrieb:")
                    if firstQuoteLineIndex > 0 {
                        let precedingLineIndex = firstQuoteLineIndex - 1
                        let precedingLine = lines[precedingLineIndex].trimmingCharacters(in: .whitespaces)
                        if isAttributionLine(precedingLine.lowercased()) {
                            firstQuoteLineIndex = precedingLineIndex
                            attribution = precedingLine
                        }
                    }

                    let precedingLines = lines[0..<firstQuoteLineIndex]
                    let precedingText = precedingLines.joined(separator: "\n")
                    return (precedingText.count, attribution)
                }
            } else {
                consecutiveQuoteLines = 0
            }
        }

        return (text.count, nil)
    }

    /// Detects header-style quoted blocks with optional blank/wrapped lines, such as:
    /// From: Name
    /// <email@x.com>
    ///
    /// Sent: Saturday...
    /// To: Person...
    private static func findHeaderBlockQuoteBoundaryWithAttribution(in text: String) -> (Int, String?) {
        let lines = text.components(separatedBy: .newlines)
        guard !lines.isEmpty else { return (text.count, nil) }

        // Track absolute character offset for each line start.
        var lineStartOffsets: [Int] = []
        lineStartOffsets.reserveCapacity(lines.count)
        var runningOffset = 0
        for (index, line) in lines.enumerated() {
            lineStartOffsets.append(runningOffset)
            runningOffset += line.count
            if index < lines.count - 1 {
                runningOffset += 1 // newline separator
            }
        }

        let lookaheadLimit = 24

        for index in lines.indices {
            let trimmed = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let lowercased = trimmed.lowercased()
            guard fromHeaderPrefixesLowercased.contains(where: { lowercased.hasPrefix($0) }) else {
                continue
            }

            // Quote headers usually start after a blank line; skip mid-paragraph "From:" mentions.
            if index > 0 {
                let previousLine = lines[index - 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !previousLine.isEmpty {
                    continue
                }
            }

            var sawTo = false
            var sawSentOrDate = false
            var sawSubject = false
            let upperBound = min(lines.count, index + lookaheadLimit)

            if index + 1 < upperBound {
                for candidateIndex in (index + 1)..<upperBound {
                    let candidate = lines[candidateIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !candidate.isEmpty else { continue }

                    let candidateLower = candidate.lowercased()
                    if toHeaderPrefixesLowercased.contains(where: { candidateLower.hasPrefix($0) }) {
                        sawTo = true
                    }
                    if sentOrDateHeaderPrefixesLowercased.contains(where: { candidateLower.hasPrefix($0) }) {
                        sawSentOrDate = true
                    }
                    if subjectHeaderPrefixesLowercased.contains(where: { candidateLower.hasPrefix($0) }) {
                        sawSubject = true
                    }

                    if sawTo && (sawSentOrDate || sawSubject) {
                        return (lineStartOffsets[index], trimmed)
                    }
                }
            }
        }

        return (text.count, nil)
    }

    /// Checks if a line looks like a quote attribution (e.g., "John wrote:", "On Jan 1, Mary wrote:")
    /// This is used to extend quote boundaries to include attribution lines
    private static func isAttributionLine(_ lowercased: String) -> Bool {
        // Must end with a "wrote:" pattern (or international equivalent)
        let wrotePatterns = ["wrote:", "schrieb:", "a écrit :", "a écrit:", "escribió:", "ha scritto:", "escreveu:", "schreef:"]

        return wrotePatterns.contains(where: { lowercased.hasSuffix($0) })
    }
}
