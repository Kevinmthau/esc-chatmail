import Foundation

enum ChatBubbleTextInputKind: Sendable {
    case html
    case plainText
    case autoDetectHTML
}

struct ChatBubbleTextProcessorOptions: Sendable {
    let inputKind: ChatBubbleTextInputKind
    let sanitizeRawEmailSource: Bool
    let decodeHTMLEntities: Bool
    let formatSignOffLineBreaks: Bool
    let classifyRichContent: Bool
    /// Who sent the message the content is the body of, for every signature decision the
    /// derivation makes; `.unknown` for own mail and for text with no message. It has no
    /// default: ingest, the repair and the bubble loader must derive with the same sender,
    /// and one that left it out would still compile.
    let sender: SignatureSender

    init(
        inputKind: ChatBubbleTextInputKind,
        sanitizeRawEmailSource: Bool = true,
        decodeHTMLEntities: Bool = true,
        formatSignOffLineBreaks: Bool = true,
        classifyRichContent: Bool = false,
        sender: SignatureSender
    ) {
        self.inputKind = inputKind
        self.sanitizeRawEmailSource = sanitizeRawEmailSource
        self.decodeHTMLEntities = decodeHTMLEntities
        self.formatSignOffLineBreaks = formatSignOffLineBreaks
        self.classifyRichContent = classifyRichContent
        self.sender = sender
    }
}

struct ChatBubbleTextProcessingResult: Sendable {
    let mainText: String?
    /// The same derivation as one line, for the conversation list and its search
    /// (`Message.cleanedSnippet`): what the bubble shows, less a signature the bubble was not sure
    /// of (`PlainTextSignatureRemover.removeSignatureForListLine`), so never a word the bubble
    /// does not show. Read before sign-off formatting, which writes a comma of its own after a
    /// closing and is off for own mail, and never capped: a long body's text past
    /// `ChatBubbleTextProcessor.extractedTextUTF16Limit` follows, unless a quote or a signature
    /// was cut from the text before it, when everything below that cut is quote or signature too.
    let listLine: String?
    let quotedParts: [QuotedPart]
    let hasRichContent: Bool
}

/// Derives chat-bubble text from HTML or plain-text email content for the
/// compatibility path (messages without a stored `chatPreviewText`) and for
/// ingest-time preview derivation.
///
/// Split across:
/// - `ChatBubbleTextProcessor.swift` — option/result types and the HTML vs
///   plain-text dispatch.
/// - `ChatBubbleTextProcessor+HTMLTextExtraction.swift` — the HTML cleanup
///   degradation chain and HTML-to-text quote/attribution cleanup.
///
/// Rich-content classification lives in `RichContentClassifier`; loading a
/// stored message body and its cache source signature lives in
/// `MessageBubbleContentSource`.
enum ChatBubbleTextProcessor {
    /// The most text, in UTF-16 units, the bubble derivation reads from one
    /// body (`cappedExtractedText`).
    static let extractedTextUTF16Limit = 65_536

    /// `text`, or its first `extractedTextUTF16Limit` UTF-16 units, cut back
    /// to the last line break in their second half, or to a character
    /// boundary where that half has none (so a short first line before one
    /// long one does not leave the bubble nearly empty).
    ///
    /// The quote and signature passes after extraction read all of the text,
    /// several of them more than once, and nothing bounded a body's size: a
    /// megabyte log stalled the sync batch it was in. So derivation reads at
    /// most this much, and the bubble of a longer body ends there (it has no
    /// line limit; the original email still opens whole). The cap is a pure function of
    /// the extracted text, so ingest, both `ChatPreviewRepair` passes and the
    /// bubble loader, which all derive through here, still agree. Text under
    /// it derives exactly as before, and no stored verdict reads text past it
    /// (the verdict reads the HTML), so there is no `CacheVersioning` bump: a
    /// preview already stored for a longer body keeps the text it has. It
    /// caps extracted text only:
    /// never the HTML (the rich-content verdict reads that) nor the stored
    /// `bodyText` or `cleanedSnippet`, and it is not inside the shared
    /// primitives (`unwrapEmailLineBreaks`, `PlainTextQuoteRemover`), which
    /// also build the reader and outgoing reply quotes.
    static func cappedExtractedText(_ text: String) -> String {
        splitAtExtractedTextLimit(text).capped
    }

    /// `text` as `cappedExtractedText` cuts it, and what it cut off.
    static func splitAtExtractedTextLimit(_ text: String) -> (capped: String, remainder: String) {
        let utf16 = text.utf16
        guard utf16.count > extractedTextUTF16Limit else { return (text, "") }
        let nsText = text as NSString
        var cut = nsText.rangeOfComposedCharacterSequence(at: extractedTextUTF16Limit).location
        // One character can be any length (a base and 70,000 combining
        // marks): cut inside it, between scalars, rather than drop the
        // text before it.
        if cut < extractedTextUTF16Limit / 2 {
            cut = extractedTextUTF16Limit
            if UTF16.isTrailSurrogate(nsText.character(at: cut)) {
                cut -= 1
            }
        }
        let secondHalf = NSRange(location: cut / 2, length: cut - cut / 2)
        let lastLineBreak = nsText.range(of: "\n", options: .backwards, range: secondHalf)
        if lastLineBreak.location != NSNotFound {
            cut = lastLineBreak.location
        }
        return (nsText.substring(to: cut), nsText.substring(from: cut))
    }

    /// `text` on one line, its runs of white space each one space, with `remainder` after it
    /// where no pass between `capped` and `text` cut the end off. Every such pass keeps a prefix
    /// (a quote and all below it, a signature and all below it), so what lies past the cap is
    /// then below the cut, and appending it put a quoted thread back into the list line. A cut
    /// shows as text missing: the passes otherwise move white space alone.
    ///
    /// HONEST SCOPE: an appended remainder has had the HTML cleanup and no pass over its text.
    /// `droppedLinesInside` is for the one cleanup mode that takes attribution lines out of the
    /// middle, where the text's own end is compared instead of its length.
    ///
    /// `asReceived` is the same text with its lines as they came, for the signature the bubble
    /// keeps and the list does not. It is used only where what it leaves is how the line begins,
    /// and where nothing lies past the cap: the end of a capped text is no message's end, and a
    /// digest whose cap fell under one entry's signature lost every entry after it.
    static func listLine(
        of text: String, capped: String, remainder: String, droppedLinesInside: Bool = false,
        asReceived: String, sender: SignatureSender
    ) -> String? {
        var line = condensed(text)
        if remainder.isEmpty,
           let unsigned = PlainTextSignatureRemover.removeSignatureForListLine(from: asReceived, sender: sender).map(condensed),
           !unsigned.isEmpty, line.hasPrefix(unsigned) {
            line = unsigned
        } else if !remainder.isEmpty {
            func visible(_ text: String) -> String { text.filter { !$0.isWhitespace } }
            let kept = visible(text), whole = visible(capped)
            let isWhole = droppedLinesInside ? whole.hasSuffix(kept.suffix(64)) : kept == whole
            if isWhole, !kept.isEmpty {
                line += " " + condensed(remainder)
            }
        }
        line = line.trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    private static func condensed(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func process(
        content: String?,
        options: ChatBubbleTextProcessorOptions
    ) -> ChatBubbleTextProcessingResult {
        guard let content, !content.isEmpty else {
            return ChatBubbleTextProcessingResult(mainText: nil, listLine: nil, quotedParts: [], hasRichContent: false)
        }

        let inputKind = resolvedInputKind(for: content, requestedKind: options.inputKind)
        if inputKind == .html {
            return processHTML(
                content,
                decodeHTMLEntities: options.decodeHTMLEntities,
                formatSignOffLineBreaks: options.formatSignOffLineBreaks,
                classifyRichContent: options.classifyRichContent,
                sender: options.sender
            )
        }

        return processPlainText(
            content,
            sanitizeRawEmailSource: options.sanitizeRawEmailSource,
            decodeHTMLEntities: options.decodeHTMLEntities,
            formatSignOffLineBreaks: options.formatSignOffLineBreaks,
            sender: options.sender
        )
    }

    private static func resolvedInputKind(
        for content: String,
        requestedKind: ChatBubbleTextInputKind
    ) -> ChatBubbleTextInputKind {
        switch requestedKind {
        case .autoDetectHTML:
            containsHTMLTags(content) ? .html : .plainText
        case .html, .plainText:
            requestedKind
        }
    }

    /// - Parameter formatSignOffLineBreaks: false for text the user wrote
    ///   (`OwnTextSignOffPolicy`); every other caller keeps the default.
    /// - Parameter sender: who sent the message (`ChatBubbleTextProcessorOptions.sender`).
    static func htmlCompatibilityFallback(
        from html: String?,
        classifyRichContent: Bool,
        formatSignOffLineBreaks: Bool = true,
        sender: SignatureSender
    ) -> ChatBubbleTextProcessingResult {
        process(
            content: html,
            options: ChatBubbleTextProcessorOptions(
                inputKind: .html,
                sanitizeRawEmailSource: false,
                decodeHTMLEntities: true,
                formatSignOffLineBreaks: formatSignOffLineBreaks,
                classifyRichContent: classifyRichContent,
                sender: sender
            )
        )
    }

    /// - Parameter formatSignOffLineBreaks: false for text the user wrote
    ///   (`OwnTextSignOffPolicy`); every other caller keeps the default.
    /// - Parameter sender: who sent the message (`ChatBubbleTextProcessorOptions.sender`).
    static func plainTextOnlyFallback(
        from text: String?,
        sanitizeRawEmailSource: Bool = true,
        decodeHTMLEntities: Bool = true,
        formatSignOffLineBreaks: Bool = true,
        sender: SignatureSender
    ) -> ChatBubbleTextProcessingResult {
        process(
            content: text,
            options: ChatBubbleTextProcessorOptions(
                inputKind: .plainText,
                sanitizeRawEmailSource: sanitizeRawEmailSource,
                decodeHTMLEntities: decodeHTMLEntities,
                formatSignOffLineBreaks: formatSignOffLineBreaks,
                classifyRichContent: false,
                sender: sender
            )
        )
    }

    /// - Parameter sender: who sent the message (`ChatBubbleTextProcessorOptions.sender`).
    static func legacyAutoDetectedFallback(
        from text: String?,
        sanitizeRawEmailSource: Bool = true,
        classifyRichContent: Bool,
        sender: SignatureSender
    ) -> ChatBubbleTextProcessingResult {
        process(
            content: text,
            options: ChatBubbleTextProcessorOptions(
                inputKind: .autoDetectHTML,
                sanitizeRawEmailSource: sanitizeRawEmailSource,
                decodeHTMLEntities: true,
                formatSignOffLineBreaks: true,
                classifyRichContent: classifyRichContent,
                sender: sender
            )
        )
    }

    private static func processHTML(
        _ html: String,
        decodeHTMLEntities: Bool,
        formatSignOffLineBreaks: Bool,
        classifyRichContent: Bool,
        sender: SignatureSender
    ) -> ChatBubbleTextProcessingResult {
        // Strip quoted/signature content from HTML first. If that pass removes too much
        // (e.g., transactional templates), fall back to quote-only cleanup or original HTML.
        let cleanup = cleanedHTMLForProcessing(html, sender: sender)

        var extracted = extractPlainTextFromHTML(
            from: cleanup.html,
            decodeHTMLEntities: decodeHTMLEntities,
            formatSignOffLineBreaks: formatSignOffLineBreaks,
            applyPlainTextQuoteRemoval: cleanup.applyPlainTextQuoteRemoval,
            stripStandaloneQuoteAttributionLines: cleanup.stripStandaloneQuoteAttributionLines,
            applyTrailingContactSignatureRemoval: cleanup.applyTrailingContactSignatureRemoval,
            applyListLineSignatureRemoval: !cleanup.tookFirmTemplate,
            sender: sender
        )

        // A signature with a logo is all there is of some messages, and the cleanup the sender
        // emptied of text still holds the image, which counts as content (`HTMLCleanupFallback`).
        // What follows would show the whole signature where the line shapes alone leave a name.
        if extracted == nil, !sender.isUnknown {
            return processHTML(
                html, decodeHTMLEntities: decodeHTMLEntities, formatSignOffLineBreaks: formatSignOffLineBreaks,
                classifyRichContent: classifyRichContent, sender: .unknown
            )
        }

        if extracted == nil {
            extracted = extractPlainTextFromHTML(
                from: html,
                decodeHTMLEntities: decodeHTMLEntities,
                formatSignOffLineBreaks: formatSignOffLineBreaks,
                applyPlainTextQuoteRemoval: true,
                sender: sender
            )
        }

        var mainText = extracted?.text
        var listLine = extracted?.listLine
        if cleanup.applyTrailingContactSignatureRemoval, let extracted {
            // Projected once, for the two texts below and only where one of them asks.
            var history: String?
            func quotedHistory() -> String {
                if let history { return history }
                // Only project the source for a surviving, corroborated contact block.
                // History is evidence for preview cleanup; canonical HTML remains untouched.
                // Without its hidden text, as the text it is compared with word for word: a
                // signature that holds one hidden element otherwise matched no quoted copy.
                let sourceText = cappedExtractedText(TextProcessing.extractPlainText(from: html, skippingHidden: true))
                let projected = PlainTextQuoteRemover.extractQuotes(from: sourceText, removingSignature: false, sender: .unknown)
                    .quotedParts.map(\.text).joined(separator: "\n")
                history = projected
                return projected
            }
            let withoutRepeat = RepeatedSignatureRemover.removeSignature(from: extracted.text, quotedText: quotedHistory)
            mainText = withoutRepeat
            if withoutRepeat != extracted.text {
                // The rule found the signature in the formatted text, which may be what put its
                // closing on a line of its own; then the list takes that text.
                let unformatted = RepeatedSignatureRemover.removeSignature(from: extracted.unformatted, quotedText: quotedHistory)
                let text = unformatted == extracted.unformatted ? withoutRepeat : unformatted
                listLine = Self.listLine(of: text, capped: "", remainder: "", asReceived: text, sender: sender)
            }
        }

        // Without its template a message keeps rows the passes hide by what stands with it: a title typed
        // under the name, where the thread repeats the signature (`RepeatedSignatureRemover`).
        if cleanup.tookFirmTemplate {
            let answer = processHTML(
                html, decodeHTMLEntities: decodeHTMLEntities, formatSignOffLineBreaks: formatSignOffLineBreaks,
                classifyRichContent: false, sender: sender.withoutFirmTemplates
            )
            mainText = start(mainText, of: answer.mainText)
            listLine = start(listLine, of: answer.listLine)
        }

        let hasRichContent = classifyRichContent ? RichContentClassifier.hasGenuineRichContent(cleanup.html) : false
        return ChatBubbleTextProcessingResult(
            mainText: mainText,
            listLine: listLine,
            quotedParts: [],
            hasRichContent: hasRichContent
        )
    }

    /// `text` where it is how `answer` starts, and `answer` where it is not. White space is not compared,
    /// and nor is a comma: sign-off formatting writes one of its own.
    private static func start(_ text: String?, of answer: String?) -> String? {
        func visible(_ text: String) -> [Unicode.Scalar] {
            text.unicodeScalars.filter { !$0.properties.isWhitespace && $0 != "," }
        }
        guard let text, let answer, !visible(answer).starts(with: visible(text)) else { return text }
        return answer
    }

    private static func processPlainText(
        _ text: String,
        sanitizeRawEmailSource: Bool,
        decodeHTMLEntities: Bool,
        formatSignOffLineBreaks: Bool,
        sender: SignatureSender
    ) -> ChatBubbleTextProcessingResult {
        // Legacy/plain-text-only fallback. Normal chat bubbles should use the
        // persisted Message.chatPreviewText and avoid this quote/signature path.
        var processed = text
        if sanitizeRawEmailSource {
            processed = RawEmailSourceSanitizer.extractDisplayText(from: processed)
        }

        if decodeHTMLEntities {
            processed = HTMLEntityDecoder.decode(processed)
        }
        let (capped, remainder) = splitAtExtractedTextLimit(processed)

        let unwrapped = TextProcessing.unwrapEmailLineBreaks(from: capped)
        let extractionResult = PlainTextQuoteRemover.extractQuotes(from: unwrapped, sender: sender)
        let asReceived = PlainTextQuoteRemover.extractQuotes(from: capped, removingSignature: false, sender: .unknown).mainContent
        let line = listLine(
            of: extractionResult.mainContent, capped: capped, remainder: remainder, asReceived: asReceived, sender: sender
        )
        // A firm's template is taken off what the passes answered, so nothing above it is read
        // differently. The end of a capped text is no message's end.
        let template = remainder.isEmpty ? FirmTemplateSignature.ending(of: asReceived, sender: sender) : nil
        func withoutTemplate(_ text: String) -> String { template?.removed(from: text) ?? text }
        let message = withoutTemplate(extractionResult.mainContent)
        let mainContent = formatSignOffLineBreaks ? TextProcessing.formatSignOffLineBreaks(in: message) : message
        let trimmed = mainContent.trimmingCharacters(in: .whitespacesAndNewlines)

        return ChatBubbleTextProcessingResult(
            mainText: trimmed.isEmpty ? nil : trimmed,
            listLine: line.map(withoutTemplate),
            quotedParts: extractionResult.quotedParts,
            hasRichContent: false
        )
    }

    /// Whether `text` holds what reads as an HTML tag, while `5 < 10 > 3` does not: a
    /// `<name>`, a `<name` and white space with a `>` anywhere after them, a `</name>`, or a
    /// `<name`, optionally white space and then no `>` or line feed, ending the text. A name
    /// is an ASCII letter, then ASCII letters and digits.
    ///
    /// It is the answer of the regex it replaced, which `ChatBubbleTextProcessorHTMLTagScanTests`
    /// keeps and compares it with over generated text:
    /// `<[a-zA-Z][a-zA-Z0-9]*(?:\s[^>]*)?>|</[a-zA-Z][a-zA-Z0-9]*>|<[a-zA-Z][a-zA-Z0-9]*(?:\s[^>\n]*)?$`.
    /// From every `<name` and white space with no `>` after it that regex read to the end of
    /// the text, so a plain-text body of `<a` lines took 6.4 s at 60 KB on the persist path
    /// (`RichContentVerdictResolver`; architecture review 2026-11, content-pipeline-cpu#1).
    /// This reads the text a fixed number of times. Two of ICU's rules are written out, and were
    /// measured on macOS 27.2: its `\s` is `isRegexWhiteSpace`, and its `$`, without
    /// multiline, matches at the end of the text and before one line terminator that ends it.
    /// No answer changes, so it needs no verdict epoch of its own.
    static func containsHTMLTags(_ text: String) -> Bool {
        let units = Array(text.utf16)
        let count = units.count
        // Before a final `\r\n` ICU's `$` matches at the `\r` (count - 2), never between the two;
        // the scan anchors before the `\n` (count - 1) instead, and the answers are the same,
        // because `\r` is white space and stops nothing. It is not a slip to correct: anchoring
        // at count - 2 as well changes no answer.
        var endAnchors = [count]
        if count >= 1, isRegexLineTerminator(units[count - 1]) {
            endAnchors.append(count - 1)
        }
        let lastGreaterThan = units.lastIndex(of: UTF16Unit.greaterThan) ?? -1
        // For each end anchor, the last `>` or line feed before it: a tag start's line
        // reaches that anchor only from after it.
        let lastStopBeforeAnchor = endAnchors.map { anchor in
            units[..<anchor].lastIndex { $0 == UTF16Unit.greaterThan || $0 == UTF16Unit.lineFeed } ?? -1
        }

        var index = 0
        while index < count {
            guard units[index] == UTF16Unit.lessThan else {
                index += 1
                continue
            }
            let next = index + 1
            guard next < count else { return false }
            if isASCIILetter(units[next]) {
                var nameEnd = next + 1
                while nameEnd < count, isASCIILetterOrDigit(units[nameEnd]) {
                    nameEnd += 1
                }
                if endAnchors.contains(nameEnd) {
                    return true
                }
                if nameEnd < count {
                    let following = units[nameEnd]
                    if following == UTF16Unit.greaterThan {
                        return true
                    }
                    if isRegexWhiteSpace(following) {
                        if lastGreaterThan > nameEnd {
                            return true
                        }
                        for (slot, anchor) in endAnchors.enumerated()
                        where anchor > nameEnd && lastStopBeforeAnchor[slot] <= nameEnd {
                            return true
                        }
                    }
                }
                // Nothing from here to `nameEnd` is a `<`.
                index = nameEnd
            } else if units[next] == UTF16Unit.slash, next + 1 < count, isASCIILetter(units[next + 1]) {
                var nameEnd = next + 2
                while nameEnd < count, isASCIILetterOrDigit(units[nameEnd]) {
                    nameEnd += 1
                }
                if nameEnd < count, units[nameEnd] == UTF16Unit.greaterThan {
                    return true
                }
                index = nameEnd
            } else {
                index = next
            }
        }
        return false
    }

    private enum UTF16Unit {
        static let lineFeed: UInt16 = 0x0A
        static let slash: UInt16 = 0x2F
        static let lessThan: UInt16 = 0x3C
        static let greaterThan: UInt16 = 0x3E
    }

    private static func isASCIILetter(_ unit: UInt16) -> Bool {
        (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
    }

    private static func isASCIILetterOrDigit(_ unit: UInt16) -> Bool {
        isASCIILetter(unit) || (0x30...0x39).contains(unit)
    }

    /// What ICU's `\s` matches, all of it in the Basic Multilingual Plane (measured over
    /// every code point there): tab through carriage return, space, U+0085, U+00A0, U+1680,
    /// U+2000 through U+200A, U+2028, U+2029, U+202F, U+205F and U+3000.
    private static func isRegexWhiteSpace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    /// What ICU's `$` takes as a line terminator: line feed through carriage return, U+0085,
    /// U+2028 and U+2029.
    private static func isRegexLineTerminator(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x0A...0x0D, 0x85, 0x2028, 0x2029:
            return true
        default:
            return false
        }
    }
}
