import Foundation

/// Single source of truth for the textual signals that identify a Google
/// Calendar invite email. `Message.isLikelyCalendarInvite` (the cheap
/// row-model gate) and `CalendarInvitePreviewBuilder` (card construction)
/// both match against these definitions so the two layers cannot drift.
enum CalendarInviteSignals {
    static let googleCalendarMarkers = [
        "google calendar",
        "calendar.google.com",
        "meet.google.com",
        "reply for ",
        "view all guest info"
    ]

    static let inviteSubjectPrefixes = [
        "invitation:",
        "updated invitation:",
        "canceled:",
        "cancelled:"
    ]

    /// Invite field labels as they appear in flattened plain text, where each
    /// label sits on its own line.
    static let structuralTextMarkers = [
        "\nwhen\n",
        "\nwhere\n",
        "\nguests\n",
        "\nmore options\n",
        "yes no maybe"
    ]

    /// The date-and-time signal: a weekday or month name, then any run of word characters,
    /// spaces and `, . : ( ) - – •`, then a time with am or pm, matched ignoring case. The rule's
    /// spelling, built from its three parts below, which `containsDateTimeSignal` searches for
    /// apart. It is never searched for whole: as one search it is quadratic in the text, the
    /// sender's (the gap after each weekday or month name is tried out to the end of its run
    /// before giving up), and 50,000 characters of "may " took 55 s on the iOS 27.0 simulator,
    /// on the main thread when the row was first mapped (`Message.isLikelyCalendarInvite`).
    static let dateTimePattern = dateWordPattern + "[" + gapCharacters + "]*" + timePattern

    /// A weekday or month name standing as a word.
    private static let dateWordPattern =
        #"\b(?:mon(?:day)?|tue(?:sday)?|wed(?:nesday)?|thu(?:rsday)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?|jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)\b"#
    /// What may stand between the name and the time. A time's own characters (digits, the
    /// colon, spaces, the letters of am or pm) are all among them, which `containsDateTimeSignal`
    /// relies on.
    private static let gapCharacters = #"\w\s,.:()\-–•"#
    /// A time with am or pm, standing as a word.
    private static let timePattern = #"\b\d{1,2}:\d{2}\s*(?:am|pm)\b"#

    /// The parts, compiled once, with the semantics `String.range(of:options:)` gives
    /// `[.regularExpression, .caseInsensitive]`, which is how the whole pattern was searched for:
    /// on the iOS 27.0 simulator that search is Swift's `Regex` matching by `Character`, ignoring
    /// case, with simple word boundaries, and not ICU's (`NSRegularExpression` answered
    /// differently on a long s, a zero-width joiner or a combining mark). Nil only where a
    /// pattern does not compile, which these do.
    private static let dateWordRegex = compiled(dateWordPattern)
    private static let gapRunRegex = compiled("[" + gapCharacters + "]+")
    private static let timeRegex = compiled(timePattern)

    private static func compiled(_ pattern: String) -> Regex<AnyRegexOutput>? {
        (try? Regex(pattern))?.ignoresCase().wordBoundaryKind(.simple)
    }

    static func containsGoogleCalendarMarker(_ lowercasedText: String) -> Bool {
        googleCalendarMarkers.contains { lowercasedText.contains($0) }
    }

    static func hasInviteSubjectPrefix(_ lowercasedSubject: String) -> Bool {
        inviteSubjectPrefixes.contains { lowercasedSubject.hasPrefix($0) }
    }

    /// Whether `text` holds a match of `dateTimePattern`, in time linear in the text, with the
    /// answer the whole pattern gives, stopping at the first match.
    ///
    /// Everything the pattern matches after the name is a gap character (the time's own
    /// characters are too), so it matches exactly where a name is followed by a time with only
    /// gap characters between them. So the scan finds the next name and the first time after
    /// it, and asks whether gap characters run from the name's last letter up to that time; if
    /// they break before it, no name before the break reaches a time, and the scan goes on from
    /// the break. The first time after a position is kept while it lies ahead of the next name,
    /// so each stretch of text is searched once by each part. Each search is of one part, with
    /// the whole pattern's semantics, so `\b`, `\d`, `\s` and case mean what they meant in it;
    /// none retries from a start the way the whole pattern's gap did. A search of a stretch sees
    /// its ends as the text's ends, which changes nothing: a name cannot start where gap
    /// characters break (the character there is no gap character), and a time cannot start
    /// where a name ends (the character there is no word character).
    /// `CalendarInviteSignalsTests` compares this with the whole pattern over generated text.
    static func containsDateTimeSignal(_ text: String) -> Bool {
        guard let dateWordRegex, let gapRunRegex, let timeRegex else {
            return text.range(of: dateTimePattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        var searchStart = text.startIndex
        // The first time at or after the last name's end, while it lies ahead of the next name.
        var nextTimeStart: String.Index?
        while searchStart < text.endIndex,
              let name = text[searchStart...].firstMatch(of: dateWordRegex) {
            let nameEnd = name.range.upperBound
            if nextTimeStart.map({ $0 < nameEnd }) ?? true {
                guard let time = text[nameEnd...].firstMatch(of: timeRegex) else {
                    // No time follows this name, so none follows any later one.
                    return false
                }
                nextTimeStart = time.range.lowerBound
            }
            guard let timeStart = nextTimeStart, nameEnd <= timeStart else { return false }
            let lastLetter = text.index(before: nameEnd)
            // A name's last letter is a word character, so gap characters always start there;
            // the `else` is for an engine that disagreed, and goes on past the name.
            guard let run = text[lastLetter..<timeStart].prefixMatch(of: gapRunRegex) else {
                searchStart = nameEnd
                continue
            }
            if run.range.upperBound == timeStart {
                return true
            }
            searchStart = max(run.range.upperBound, nameEnd)
        }
        return false
    }

    /// Whether `line` opens with an event's date as Google Calendar writes it, weekday first,
    /// in the two orders its locales use: "Thursday Dec 3, 2026 ⋅ 4:30pm – 4:55pm" and
    /// "Thursday 3 Dec 2026 ⋅ 16:30 – 16:55". A date in the middle of a sentence ("see you
    /// Thursday Dec 3, 2026") does not count, and neither does a day with no year ("this
    /// afternoon", "Thursday"), which a data detector reads as a date. The card's time line
    /// (`CalendarInvitePreviewBuilder`) prefers such a line to any other a date is found in, and
    /// it is one of the lines that open the event block below a sender's note
    /// (`CalendarInviteNoteExtractor`).
    static func startsWithEventDate(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return false
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return eventDateRegexes.contains { regex in
            regex.firstMatch(in: trimmed, options: [.anchored], range: range) != nil
        }
    }

    private static let eventDateWeekdayPattern = #"(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*\.?,?"#
    private static let eventDateMonthPattern = #"(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?"#

    /// Compiled once. Matched only at a line's start (`.anchored`), and every quantifier is
    /// bounded or reads one run of letters, so a line is read once.
    private static let eventDateRegexes: [NSRegularExpression] = {
        let spaces = #" {1,3}"#
        let day = #"\d{1,2}"#
        let year = #"\d{4}\b"#
        let comma = ",?"
        let monthFirst: [String] = [
            eventDateWeekdayPattern, spaces, eventDateMonthPattern, spaces, day, comma, spaces, year
        ]
        let dayFirst: [String] = [
            eventDateWeekdayPattern, spaces, day, spaces, eventDateMonthPattern, comma, spaces, year
        ]
        return [monthFirst.joined(), dayFirst.joined()].compactMap { pattern in
            try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
    }()

    /// The event's title as an invite's subject names it: "Invitation: Board sync @ Mon May 5,
    /// 2026 9am" is "Board sync", and a subject with no prefix and no " @ " is the title whole
    /// (the organizer's "Email guests" mail). Nil for no subject. The card's title
    /// (`CalendarInvitePreviewBuilder`) and the line that opens the event block below a
    /// sender's note (`CalendarInviteNoteExtractor`) both read it.
    static func eventTitle(fromSubject subject: String?) -> String? {
        let normalizedSubject = normalizedSignalText(subject)
        guard !normalizedSubject.isEmpty else {
            return nil
        }

        let strippedPrefix = normalizedSubject.replacingOccurrences(
            of: #"^(?:updated\s+invitation|invitation|canceled|cancelled):\s*"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )

        if let range = strippedPrefix.range(of: " @ ") {
            return String(strippedPrefix[..<range.lowerBound])
        }

        return strippedPrefix
    }

    static func normalizedSignalText(_ text: String?) -> String {
        guard let text else {
            return ""
        }

        return HTMLEntityDecoder.decode(text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
