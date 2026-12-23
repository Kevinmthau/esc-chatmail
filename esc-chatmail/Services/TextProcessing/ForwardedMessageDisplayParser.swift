import Foundation

struct ForwardedMessageDisplayContent: Equatable, Sendable {
    let leadInText: String?
    let senderDisplayName: String?
    let senderEmail: String?
    let subject: String?
    fileprivate(set) var timestampText: String?
    let recipientSummary: String?
    let previewSnippet: String?

    /// The UTF-16 storage cost of every string retained by the forward-summary memo.
    var retainedStringBytes: Int {
        [leadInText, senderDisplayName, senderEmail, subject, timestampText, recipientSummary, previewSnippet]
            .reduce(0) { $0 + ($1?.utf16.count ?? 0) * 2 }
    }

    var hasVisibleSummary: Bool {
        senderDisplayName != nil ||
        subject != nil ||
        timestampText != nil ||
        recipientSummary != nil ||
        previewSnippet != nil
    }
}

enum ForwardedMessageDisplayParser {
    private static let markerPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?i)(?:Begin forwarded message:|-{2,}[ \t]*Forwarded message\b(?:[ \t]*-{2,})?)"#,
            options: []
        )
    }()

    private static let knownHeaderNames: Set<String> = [
        "from",
        "date",
        "sent",
        "subject",
        "to",
        "cc"
    ]

    private static let leadingHeaderNoisePattern: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"^[\s>\-]+"#, options: [])
    }()

    private static let dateDetector: NSDataDetector? = {
        try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
    }()

    private static let inlineHeaderPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?i)\b(from|date|subject|to|cc):"#,
            options: []
        )
    }()

    private static let leadingEmailPattern: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"^[^@\s<>,]+@[^@\s<>,]+"#,
            options: []
        )
    }()

    /// Date detection can scan a flattened forward's entire body. Preserve both a
    /// detected date and an unrecognized header's verbatim display value during the parse.
    struct ParsedForward {
        fileprivate let fields: ForwardedMessageDisplayContent
        fileprivate let detectedDate: Date?

        func displayContent(
            calendar: Calendar = .current,
            now: Date = Date(),
            makeFormatter: (Bool) -> DateFormatter = ForwardedMessageDisplayParser.makeTimestampFormatter
        ) -> ForwardedMessageDisplayContent {
            guard let detectedDate else { return fields }
            var content = fields
            let includesYear = calendar.component(.year, from: detectedDate) != calendar.component(.year, from: now)
            content.timestampText = makeFormatter(includesYear).string(from: detectedDate)
            return content
        }
    }

    static func parseForward(from text: String?, environment: ForwardDateDetectionEnvironment = .init()) -> ForwardedMessageDisplayContent? {
        parseFields(from: text)?.displayContent(calendar: environment.calendar, now: environment.localDay) { includesYear in
            let formatter = DateFormatter()
            formatter.locale = environment.locale
            formatter.calendar = environment.calendar
            formatter.timeZone = environment.calendar.timeZone
            let hourTemplate: String
            switch environment.hourCycle {
            case .zeroToEleven: hourTemplate = "K:mm a"
            case .oneToTwelve: hourTemplate = "h:mm a"
            case .zeroToTwentyThree: hourTemplate = "HH:mm"
            case .oneToTwentyFour: hourTemplate = "k:mm"
            @unknown default: hourTemplate = "j:mm"
            }
            formatter.setLocalizedDateFormatFromTemplate((includesYear ? "MMM d yyyy " : "MMM d ") + hourTemplate)
            return formatter
        }
    }

    static func parseFields(from text: String?) -> ParsedForward? {
        guard let text = normalized(text), !text.isEmpty else {
            return nil
        }

        if let markerRange = markerRange(in: text) {
            return parseForwardContent(
                leadInRaw: String(text[..<markerRange.lowerBound]),
                forwardedBlock: String(text[markerRange.upperBound...])
            )
        }

        guard let headerRange = inferredForwardedHeaderRange(in: text) else {
            return nil
        }

        return parseForwardContent(
            leadInRaw: String(text[..<headerRange.lowerBound]),
            forwardedBlock: String(text[headerRange.lowerBound...])
        )
    }

    static func parseOutgoingForward(from text: String?) -> ForwardedMessageDisplayContent? {
        parseForward(from: text)
    }

    /// The forwarded message's own text, the header lines left out. Nil when `text` is not a
    /// forward. An empty string is a forward whose body is empty: the Forward sheet must not
    /// fall back to the whole block, headers included.
    static func forwardedBody(from text: String?) -> String? {
        guard let block = forwardedBlock(in: text) else { return nil }
        return trimmed(block.body) ?? ""
    }

    /// Display names on one forwarded header (`to` or `cc`), in the header's order. The chat
    /// card collapses these to "Name +N" (`resolvedRecipientSummary`); the Forward sheet lists them.
    static func forwardedNames(from text: String?, header: String) -> [String] {
        guard let raw = forwardedBlock(in: text)?.headers[header] else { return [] }
        return recipientNames(from: raw)
    }

    private static func forwardedBlock(in text: String?) -> (headers: [String: String], body: String)? {
        guard let text = normalized(text), !text.isEmpty else { return nil }
        let block: String
        if let markerRange = markerRange(in: text) {
            block = String(text[markerRange.upperBound...])
        } else if let headerRange = inferredForwardedHeaderRange(in: text) {
            block = String(text[headerRange.lowerBound...])
        } else {
            return nil
        }
        return parseForwardedBlock(trimLeadingBlankLines(block))
    }

    private static func parseForwardContent(
        leadInRaw: String,
        forwardedBlock: String
    ) -> ParsedForward? {
        let trimmedForwardedBlock = trimLeadingBlankLines(forwardedBlock)

        let parsedForward = parseForwardedBlock(trimmedForwardedBlock)
        let leadInText = cleanedLeadInText(from: leadInRaw)
        let sender = resolvedParticipant(from: parsedForward.headers["from"])
        let subject = cleanedHeaderValue(parsedForward.headers["subject"])
        let timestampHeader = cleanedHeaderValue(parsedForward.headers["date"])
        let detectedDate = timestampHeader.flatMap { firstDateMatch(in: $0)?.date }
        let recipientSummary = resolvedRecipientSummary(from: parsedForward.headers["to"])
        let previewSnippet = resolvedPreviewSnippet(from: parsedForward.body)

        let content = ForwardedMessageDisplayContent(
            leadInText: leadInText,
            senderDisplayName: sender.displayName,
            senderEmail: sender.email,
            subject: subject,
            timestampText: detectedDate == nil ? timestampHeader : nil,
            recipientSummary: recipientSummary,
            previewSnippet: previewSnippet
        )

        guard content.hasVisibleSummary || detectedDate != nil else { return nil }
        return ParsedForward(fields: content, detectedDate: detectedDate)
    }

    private static func markerRange(in text: String) -> Range<String.Index>? {
        guard let markerPattern,
              let match = markerPattern.firstMatch(
                in: text,
                range: NSRange(text.startIndex..., in: text)
              ),
              let range = Range(match.range, in: text) else {
            return nil
        }

        return range
    }

    private static func inferredForwardedHeaderRange(in text: String) -> Range<String.Index>? {
        inferredMultiLineForwardedHeaderRange(in: text)
    }

    private static func inferredMultiLineForwardedHeaderRange(in text: String) -> Range<String.Index>? {
        var lineStart = text.startIndex

        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let line = String(text[lineStart..<lineEnd])

            if parseHeaderLine(line)?.name == "from",
               hasForwardedHeaderRun(in: text, startingAt: lineStart) {
                return lineStart..<lineStart
            }

            guard lineEnd < text.endIndex else {
                break
            }

            lineStart = text.index(after: lineEnd)
        }

        return nil
    }

    private static func hasForwardedHeaderRun(
        in text: String,
        startingAt startIndex: String.Index
    ) -> Bool {
        var lineStart = startIndex
        var headerNames = Set<String>()
        var hasDateLikeHeader = false

        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let line = String(text[lineStart..<lineEnd])
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmedLine.isEmpty {
                break
            }

            if let parsedHeader = parseHeaderLine(line) {
                if headerNames.isEmpty, parsedHeader.name != "from" {
                    break
                }

                if parsedHeader.name == "date" {
                    guard hasDateLikeHeaderValue(parsedHeader.value) else {
                        break
                    }
                    hasDateLikeHeader = true
                }

                headerNames.insert(parsedHeader.name)
            } else if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard !headerNames.isEmpty else {
                    break
                }
            } else {
                break
            }

            guard lineEnd < text.endIndex else {
                break
            }

            lineStart = text.index(after: lineEnd)
        }

        return isPlausibleForwardedHeaderRun(
            headerNames,
            hasDateLikeHeader: hasDateLikeHeader
        )
    }

    private static func isPlausibleForwardedHeaderRun(
        _ headerNames: Set<String>,
        hasDateLikeHeader: Bool
    ) -> Bool {
        guard headerNames.contains("from"),
              hasDateLikeHeader else {
            return false
        }

        let supportingHeaderNames: Set<String> = ["subject", "to", "cc"]
        return !headerNames.intersection(supportingHeaderNames).isEmpty
    }

    private static func normalized(_ text: String?) -> String? {
        guard let text else { return nil }

        let decoded = HTMLEntityDecoder.decode(text)
        return decoded
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func trimLeadingBlankLines(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        let trimmedLines = Array(lines.drop(while: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
        return trimmedLines.joined(separator: "\n")
    }

    /// The parser is given text alone (a row's stored texts, or the compose sheet's), so
    /// the lead-in is cleaned with no sender; its memo's key holds none either
    /// (`ForwardSummaryMemo`).
    private static func cleanedLeadInText(from text: String) -> String? {
        let result = ChatBubbleTextProcessor.plainTextOnlyFallback(
            from: text,
            sanitizeRawEmailSource: true,
            decodeHTMLEntities: false,
            sender: .unknown
        )
        if let mainText = trimmed(result.mainText) {
            return mainText
        }

        let fallbackText = RawEmailSourceSanitizer.extractDisplayText(from: text)
        let unwrapped = TextProcessing.unwrapEmailLineBreaks(from: fallbackText)
        let formatted = TextProcessing.formatSignOffLineBreaks(in: unwrapped)
        return trimmed(formatted)
    }

    private static func cleanedHeaderValue(_ value: String?) -> String? {
        guard let decoded = normalized(value) else {
            return nil
        }

        // Forwarded blocks quote another message's headers as body text, so
        // raw RFC 2047 encoded-words survive here even though Gmail decodes
        // real headers — decode them or the card shows "=?utf-8?B?...?=".
        return trimmed(RFC2047Decoder.decode(decoded))
    }

    #if DEBUG
    static let didScanDate = Notification.Name("ForwardedMessageDisplayParser.didScanDate")
    #endif

    private static func firstDateMatch(in text: String) -> NSTextCheckingResult? {
        let range = NSRange(text.startIndex..., in: text)
        #if DEBUG
        NotificationCenter.default.post(name: didScanDate, object: NSNumber(value: range.length))
        #endif
        return dateDetector?.firstMatch(in: text, options: [], range: range)
    }

    fileprivate static func makeTimestampFormatter(includesYear: Bool) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate(includesYear ? "MMM d yyyy h:mm a" : "MMM d h:mm a")
        return formatter
    }

    private static func resolvedParticipant(
        from rawValue: String?
    ) -> (displayName: String?, email: String?) {
        guard let rawValue = trimmed(normalized(rawValue)) else {
            return (nil, nil)
        }

        let email = EmailNormalizer.extractEmail(from: rawValue)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "<>\"' "))
        let displayName = EmailNormalizer.extractDisplayName(from: rawValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedDisplayName: String?
        if let email {
            sanitizedDisplayName = PersonDisplayNameResolver.sanitizedExplicitDisplayName(
                displayName,
                forEmail: email
            )
        } else {
            sanitizedDisplayName = trimmed(displayName) ?? cleanedHeaderValue(rawValue)
        }

        return (
            sanitizedDisplayName,
            trimmed(email)
        )
    }

    private static func resolvedRecipientSummary(from rawValue: String?) -> String? {
        let recipients = recipientNames(from: rawValue)
        guard let firstRecipient = recipients.first else {
            return nil
        }

        guard recipients.count > 1 else {
            return firstRecipient
        }

        return "\(firstRecipient) +\(recipients.count - 1)"
    }

    private static func recipientNames(from rawValue: String?) -> [String] {
        guard let rawValue = trimmed(normalized(rawValue)) else { return [] }
        return EmailAddressListParser.addressTokens(from: rawValue).compactMap { token in
            let participant = resolvedParticipant(from: token)
            return participant.displayName ?? participant.email ?? cleanedHeaderValue(token)
        }
    }

    /// The forwarded message's own body, whose sender is whoever the forwarded block
    /// names, not this message's: cleaned with no sender.
    private static func resolvedPreviewSnippet(from body: String) -> String? {
        let snippet = TextSnippetCreator.createSnippet(
            from: body,
            maxLength: 180,
            firstSentenceOnly: false,
            sender: .unknown
        )

        return trimmed(snippet)
    }

    private static func parseForwardedBlock(_ text: String) -> (headers: [String: String], body: String) {
        if !text.contains("\n"),
           let parsedSingleLineBlock = parseSingleLineForwardedBlock(text) {
            return parsedSingleLineBlock
        }

        return parseMultiLineForwardedBlock(text)
    }

    private static func parseSingleLineForwardedBlock(
        _ text: String
    ) -> (headers: [String: String], body: String)? {
        guard let inlineHeaderPattern else {
            return nil
        }

        let matches = inlineHeaderPattern.matches(
            in: text,
            options: [],
            range: NSRange(text.startIndex..., in: text)
        )
        guard !matches.isEmpty else {
            return nil
        }

        var headers: [String: String] = [:]
        var orderedHeaderNames: [String] = []

        for index in matches.indices {
            let match = matches[index]
            guard let nameRange = Range(match.range(at: 1), in: text),
                  let fullMatchRange = Range(match.range, in: text) else {
                continue
            }

            let valueStart = fullMatchRange.upperBound
            let valueEnd: String.Index
            if index + 1 < matches.count,
               let nextRange = Range(matches[index + 1].range, in: text) {
                valueEnd = nextRange.lowerBound
            } else {
                valueEnd = text.endIndex
            }

            let headerName = canonicalHeaderName(String(text[nameRange]).lowercased())
            let value = String(text[valueStart..<valueEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                continue
            }

            if let existingValue = headers[headerName], !existingValue.isEmpty {
                headers[headerName] = existingValue + ", " + value
            } else {
                orderedHeaderNames.append(headerName)
                headers[headerName] = value
            }
        }

        guard let lastHeaderName = orderedHeaderNames.last,
              let lastHeaderValue = headers[lastHeaderName] else {
            return nil
        }

        let splitValue = splitTrailingBody(from: lastHeaderValue, headerName: lastHeaderName)
        headers[lastHeaderName] = splitValue.headerValue

        return (headers, splitValue.body)
    }

    private static func splitTrailingBody(
        from rawValue: String,
        headerName: String
    ) -> (headerValue: String, body: String) {
        switch headerName {
        case "date":
            return splitTrailingBodyFromDate(rawValue)
        case "to", "cc":
            return splitTrailingBodyFromRecipientList(rawValue)
        default:
            return (rawValue, "")
        }
    }

    private static func splitTrailingBodyFromDate(_ rawValue: String) -> (headerValue: String, body: String) {
        guard let match = firstDateMatch(in: rawValue),
              let dateRange = Range(match.range, in: rawValue) else {
            return (rawValue, "")
        }

        let dateValue = trimmed(String(rawValue[dateRange])) ?? rawValue
        let trailingBody = trimmed(String(rawValue[dateRange.upperBound...])) ?? ""
        return (dateValue, trailingBody)
    }

    private static func splitTrailingBodyFromRecipientList(
        _ rawValue: String
    ) -> (headerValue: String, body: String) {
        let tokens = EmailAddressListParser.addressTokens(from: rawValue)
        guard !tokens.isEmpty else {
            return (rawValue, "")
        }

        var recipients: [String] = []

        for index in tokens.indices {
            let token = tokens[index]
            guard let parsedToken = parseRecipientToken(token) else {
                let remainder = ([token] + Array(tokens.dropFirst(index + 1))).joined(separator: ", ")
                let body = trimmed(remainder) ?? ""
                let headerValue = recipients.joined(separator: ", ")
                return (headerValue.isEmpty ? rawValue : headerValue, body)
            }

            recipients.append(parsedToken.recipient)

            if let remainder = trimmed(parsedToken.remainder) {
                let trailingTokens = Array(tokens.dropFirst(index + 1))
                let body = ([remainder] + trailingTokens).joined(separator: ", ")
                return (recipients.joined(separator: ", "), body)
            }
        }

        return (recipients.joined(separator: ", "), "")
    }

    private static func parseRecipientToken(
        _ token: String
    ) -> (recipient: String, remainder: String?)? {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            return nil
        }

        if let angleStart = trimmedToken.firstIndex(of: "<"),
           let angleEnd = trimmedToken[angleStart...].firstIndex(of: ">") {
            let recipient = String(trimmedToken[...angleEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            let remainder = String(trimmedToken[trimmedToken.index(after: angleEnd)...])
            return (recipient, remainder)
        }

        guard let leadingEmailPattern,
              let match = leadingEmailPattern.firstMatch(
                in: trimmedToken,
                options: [],
                range: NSRange(trimmedToken.startIndex..., in: trimmedToken)
              ),
              let emailRange = Range(match.range, in: trimmedToken) else {
            return nil
        }

        let recipient = String(trimmedToken[emailRange])
        let remainder = String(trimmedToken[emailRange.upperBound...])
        return (recipient, remainder)
    }

    private static func parseMultiLineForwardedBlock(_ text: String) -> (headers: [String: String], body: String) {
        let lines = text.components(separatedBy: .newlines)
        var headers: [String: String] = [:]
        var currentHeaderName: String?
        var currentIndex = 0

        while currentIndex < lines.count {
            let rawLine = lines[currentIndex]
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmedLine.isEmpty {
                if !headers.isEmpty {
                    currentIndex += 1
                    break
                }

                currentIndex += 1
                continue
            }

            let parsedHeader = parseHeaderLine(rawLine)
            if let currentHeaderName,
               parsedHeader == nil,
               rawLine.hasPrefix(" ") || rawLine.hasPrefix("\t") {
                let previousValue = headers[currentHeaderName] ?? ""
                headers[currentHeaderName] = previousValue + " " + trimmedLine
                currentIndex += 1
                continue
            }

            guard let parsedHeader else {
                break
            }

            let existingValue = headers[parsedHeader.name]
            if let existingValue, !existingValue.isEmpty {
                headers[parsedHeader.name] = existingValue + ", " + parsedHeader.value
            } else {
                headers[parsedHeader.name] = parsedHeader.value
            }
            currentHeaderName = parsedHeader.name
            currentIndex += 1
        }

        let body = lines.dropFirst(currentIndex).joined(separator: "\n")
        return (headers, body)
    }

    private static func parseHeaderLine(_ line: String) -> (name: String, value: String)? {
        let lineWithoutNoise: String
        if let leadingHeaderNoisePattern {
            lineWithoutNoise = leadingHeaderNoisePattern.stringByReplacingMatches(
                in: line,
                options: [],
                range: NSRange(line.startIndex..., in: line),
                withTemplate: ""
            )
        } else {
            lineWithoutNoise = line.trimmingCharacters(in: CharacterSet(charactersIn: "-> \t"))
        }

        guard let separatorIndex = lineWithoutNoise.firstIndex(of: ":") else {
            return nil
        }

        let parsedHeaderName = lineWithoutNoise[..<separatorIndex]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard knownHeaderNames.contains(parsedHeaderName) else {
            return nil
        }

        let headerName = canonicalHeaderName(parsedHeaderName)

        let value = String(lineWithoutNoise[lineWithoutNoise.index(after: separatorIndex)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard parsedHeaderName != "sent" || hasDateLikeHeaderValue(value) else {
            return nil
        }

        return (headerName, value)
    }

    private static func canonicalHeaderName(_ headerName: String) -> String {
        headerName == "sent" ? "date" : headerName
    }

    private static func hasDateLikeHeaderValue(_ value: String) -> Bool {
        guard value.rangeOfCharacter(from: .decimalDigits) != nil else {
            return false
        }

        return firstDateMatch(in: value)?.date != nil
    }
}
