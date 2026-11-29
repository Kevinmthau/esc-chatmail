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
    /// answer the whole pattern gives.
    ///
    /// Everything the pattern matches after the name is a gap character (the time's own
    /// characters are too), so it matches exactly where a name and a time sit in one maximal run
    /// of gap characters with the name first: the name's last letter and every character from
    /// it up to the time's first are in the run. Each of the three parts is searched for once,
    /// over the whole text, with the whole pattern's semantics, so `\b`, `\d`, `\s` and case
    /// mean what they meant in it; none retries from a start the way the whole pattern's gap
    /// did. Matches of one part never overlap one another: a name is a whole word, a time ends
    /// in am or pm with no colon after its minutes, and a run is maximal.
    /// `CalendarInviteSignalsTests` compares this with the whole pattern over generated text.
    static func containsDateTimeSignal(_ text: String) -> Bool {
        guard let dateWordRegex, let gapRunRegex, let timeRegex else {
            return text.range(of: dateTimePattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        // Most text has no time: the cheapest question first.
        let timeStarts = text.matches(of: timeRegex).map(\.range.lowerBound)
        guard !timeStarts.isEmpty else { return false }
        let wordEnds = text.matches(of: dateWordRegex).map(\.range.upperBound)
        guard !wordEnds.isEmpty else { return false }
        let runs = text.matches(of: gapRunRegex).map(\.range)

        var wordIndex = 0
        var runIndex = 0
        // Where the run holding the last name ending at or before the time ends: the time
        // matches with that name if it starts no later.
        var reach: String.Index?
        for timeStart in timeStarts {
            while wordIndex < wordEnds.count, wordEnds[wordIndex] <= timeStart {
                let lastLetter = text.index(before: wordEnds[wordIndex])
                while runIndex < runs.count, runs[runIndex].upperBound <= lastLetter {
                    runIndex += 1
                }
                // A name's last letter is a word character, so it is always in a run; the
                // `else` is for an engine that disagreed, and answers no match rather than a
                // wrong one.
                if runIndex < runs.count, runs[runIndex].lowerBound <= lastLetter {
                    reach = runs[runIndex].upperBound
                } else {
                    reach = nil
                }
                wordIndex += 1
            }
            if let reach, timeStart <= reach {
                return true
            }
        }
        return false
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
