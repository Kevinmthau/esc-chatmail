import Foundation

/// The note a sender wrote above a calendar invite's event details ("Hi, a gentle reminder of
/// our meeting this afternoon…"), so the chat can show it as a text bubble of its own beside the
/// invite's card (`MessageContentView`), the way the email shows it above the event.
///
/// Google Calendar puts the organizer's message (the "Email guests" mail, or the message added
/// when inviting) above the event block, and the event block opens with one of a few lines
/// Google always writes: "Join with Google Meet", the event's title, its date line ("Thursday
/// Dec 3, 2026 ⋅ 4:30pm – 4:55pm"), "Invitation from Google Calendar", a field label. The note
/// is the text before the first of them (`eventBlockStart`). An invite with no note opens with
/// that block, so it has none, and a body in which no line opens the block has none either: the
/// note is never a guess at where the event begins, and the card alone is what such a row
/// showed before.
///
/// Some of those lines are ones a sender could also type: a sentence Google writes ("This event
/// has been changed."), a field written with its value ("Where: Room 4"), a pasted Meet link, a
/// rule of dashes. Such a line opens the block only where the lines with text after it, past
/// any more such lines, reach one only the block writes or the event's title above its date
/// line (`LineSignal.opensBlockIfFollowed`), so "This event has been moved to Room 4, see the
/// deck first." in the middle of a note does not cut the note there. And because Google writes
/// the event's title on the line right above its date line, a date line that opens the block
/// takes the line above it along (`eventBlockStart`): the title is the event's, never the
/// note's, however the subject names it (a title holding " @ ", an "Email guests" subject the
/// organizer edited).
///
/// Read from the row's stored plain body (`Message.bodyText`), never a file, so the row model
/// carries the note and the bubble mounts with it
/// (`Message.calendarInviteNote(isLikelyCalendarInvite:)`). The body is put through the
/// raw-source sanitizer whole, as `Message.isLikelyCalendarInvite` puts it, and only then cut:
/// the first `scannedCharacterLimit` characters of its display text are read for the note and
/// the line that ends it, and the card check reads at most `eventBlockHeadLineLimit` lines of
/// the block. Every step is linear in what is read
/// (`docs/contracts/mail-content.md`, text derivation), and the one regex is anchored at a
/// line's start (`CalendarInviteSignals.startsWithEventDate`).
enum CalendarInviteNoteExtractor {
    /// The most characters of the body's display text read for a note and the line that ends
    /// it. A body whose event block starts past this has no note.
    static let scannedCharacterLimit = 8_000

    /// The most lines of the event block, from the line that opens it, that the card check
    /// reads (`noteBesideInviteCard`). Google writes the event's title and date line within
    /// the block's first lines, below at most the Meet joining info; the bound keeps the
    /// builder's per-line date detection off the rest of a long body on the main actor.
    static let eventBlockHeadLineLimit = 60

    /// Bound the builder's line comparisons on cold transcript mapping as well as warming.
    static func storedTextBuildsCard(bodyText: String?, subject: String?) -> Bool {
        guard let bodyText, !bodyText.isEmpty else { return false }
        let displayText = RawEmailSourceSanitizer.extractDisplayText(from: bodyText)
        let scannedText = CalendarInviteSignals.normalizedSignalText(
            String(displayText.prefix(scannedCharacterLimit))
        )
        let lines = scannedText.components(separatedBy: "\n")
        let title = comparableLine(CalendarInviteSignals.eventTitle(fromSubject: subject))
        let start = eventBlockStart(in: lines, eventTitle: title) ?? 0
        let end = min(lines.count, start + eventBlockHeadLineLimit)
        return CalendarInvitePreviewBuilder().canBuildPreview(
            canonicalHTML: "", bodyText: lines[start..<end].joined(separator: "\n"), subject: subject
        )
    }

    /// The note above `bodyText`'s event block, cleaned as a plain-text chat bubble is
    /// (`ChatBubbleTextProcessor.plainTextOnlyFallback`), or nil where there is none.
    ///
    /// - Parameter subject: the message's subject, whose event title
    ///   (`CalendarInviteSignals.eventTitle(fromSubject:)`) is one of the lines that open the
    ///   event block.
    static func note(bodyText: String?, subject: String?) -> String? {
        split(bodyText: bodyText, subject: subject)?.note
    }

    /// `note(bodyText:subject:)`, only where the stored text alone builds the invite's card
    /// (`CalendarInvitePreviewBuilder.canBuildPreview`, asked of the event block's head and the
    /// subject). What the bubble draws (`Message.calendarInviteNote(isLikelyCalendarInvite:)`).
    ///
    /// A row that is likely an invite (`Message.isLikelyCalendarInvite`: any mail naming
    /// meet.google.com, say) routes to a card, but the card the pipeline then draws is the
    /// invite's only where its builder succeeds; elsewhere it is another card or the email's
    /// own snapshot, which already shows the text above the "event", and a note bubble above it
    /// said that text twice. Where the HTML builds the card and the stored text does not, the
    /// row has no note bubble: the card alone, as before notes were drawn.
    static func noteBesideInviteCard(bodyText: String?, subject: String?) -> String? {
        guard let split = split(bodyText: bodyText, subject: subject),
              CalendarInvitePreviewBuilder().canBuildPreview(
                canonicalHTML: "",
                bodyText: split.eventBlockHead,
                subject: subject
              ) else {
            return nil
        }
        return split.note
    }

    /// The note and the first lines of the event block below it.
    private struct Split {
        let note: String?
        let eventBlockHead: String
    }

    private static func split(bodyText: String?, subject: String?) -> Split? {
        guard let bodyText, !bodyText.isEmpty else {
            return nil
        }

        let displayText = RawEmailSourceSanitizer.extractDisplayText(from: bodyText)
        let scannedText = CalendarInviteSignals.normalizedSignalText(
            String(displayText.prefix(scannedCharacterLimit))
        )
        let lines = scannedText.components(separatedBy: "\n")
        let eventTitle = comparableLine(CalendarInviteSignals.eventTitle(fromSubject: subject))

        guard let boundary = eventBlockStart(in: lines, eventTitle: eventTitle),
              boundary > 0 else {
            return nil
        }

        let noteText = lines[..<boundary].joined(separator: "\n")
        // Already sanitized and entity-decoded above (`normalizedSignalText`): decoding again
        // would turn a literal "&lt;" the sender typed into "<".
        let note = ChatBubbleTextProcessor.plainTextOnlyFallback(
            from: noteText,
            sanitizeRawEmailSource: false,
            decodeHTMLEntities: false
        ).mainText
        let headEnd = min(lines.count, boundary + eventBlockHeadLineLimit)
        return Split(
            note: note,
            eventBlockHead: lines[boundary..<headEnd].joined(separator: "\n")
        )
    }

    /// The index of the line that opens the event block, or nil where no line does.
    ///
    /// Each line is read a bounded number of times: a run of lines a sender could type that
    /// does not open the block is passed over whole (`runOfTypableLines`), since every line in
    /// it ends at the same line and gets the same answer.
    ///
    /// - Parameter eventTitle: the subject's event title, already `comparableLine`.
    private static func eventBlockStart(in lines: [String], eventTitle: String) -> Int? {
        var index = 0
        while index < lines.count {
            switch lineSignal(lines[index], eventTitle: eventTitle) {
            case .notInBlock:
                index += 1
            case .opensBlock:
                return index
            case .eventDate:
                // Google writes the event's title on the line right above its date line, and a
                // title the subject does not name exactly is not matched above: it is the
                // event's, never the note's last line.
                if index > 0, !comparableLine(lines[index - 1]).isEmpty {
                    return index - 1
                }
                return index
            case .opensBlockIfFollowed:
                let run = runOfTypableLines(from: index, in: lines, eventTitle: eventTitle)
                if run.opensBlock {
                    return index
                }
                index = run.end
            }
        }
        return nil
    }

    /// What a line says about where the event block opens.
    private enum LineSignal {
        /// Not a line of the event block.
        case notInBlock
        /// A line only the event block writes.
        case opensBlock
        /// A line that starts with the event's date (`CalendarInviteSignals.startsWithEventDate`).
        case eventDate
        /// A line the event block writes but a sender could type too: it opens the block only
        /// where the lines with text after it, past any more such lines, reach a line only the
        /// block writes (`runOfTypableLines`).
        case opensBlockIfFollowed
    }

    private static func lineSignal(_ line: String, eventTitle: String) -> LineSignal {
        let comparable = comparableLine(line)
        guard !comparable.isEmpty else {
            return .notInBlock
        }

        let label = comparable.hasSuffix(":") ? String(comparable.dropLast()) : comparable
        if eventBlockLabels.contains(label) {
            return .opensBlock
        }

        if eventBlockLinePrefixes.contains(where: { comparable.hasPrefix($0) }) {
            return .opensBlock
        }

        if eventTitle.count >= 3, comparable == eventTitle {
            return .opensBlock
        }

        if CalendarInviteSignals.startsWithEventDate(line) {
            return .eventDate
        }

        if isSeparatorLine(comparable) ||
            eventBlockFieldPrefixes.contains(where: { comparable.hasPrefix($0) }) ||
            eventBlockSentenceOpenings.contains(where: { comparable.hasPrefix($0) }) ||
            eventBlockSentencePhrases.contains(where: { comparable.contains($0) }) {
            return .opensBlockIfFollowed
        }

        return .notInBlock
    }

    /// Where the run of lines a sender could type that starts at `index` ends, passing blank
    /// lines: whether it ends at the event block's own lines (a line only the block writes, the
    /// event's date line, or the event's title above its date line), and the index of the line
    /// that ended it (`lines.count` at the text's end).
    ///
    /// Google's own run is fields under a sentence ("You have been invited to the following
    /// event.", "Title: …", "When: …", "Who:"), and it reaches the block's lines. A sender's
    /// ("This event has been moved to Room 4.", "Where: the lobby.", "Thanks, Sam") ends at a
    /// line of the note.
    private static func runOfTypableLines(
        from index: Int,
        in lines: [String],
        eventTitle: String
    ) -> (opensBlock: Bool, end: Int) {
        var next = index + 1
        while next < lines.count {
            if comparableLine(lines[next]).isEmpty {
                next += 1
                continue
            }
            switch lineSignal(lines[next], eventTitle: eventTitle) {
            case .opensBlock, .eventDate:
                return (opensBlock: true, end: next)
            case .opensBlockIfFollowed:
                next += 1
            case .notInBlock:
                let isTitleAboveDateLine = next + 1 < lines.count &&
                    CalendarInviteSignals.startsWithEventDate(lines[next + 1])
                return (opensBlock: isTitleAboveDateLine, end: next)
            }
        }
        return (opensBlock: false, end: lines.count)
    }

    /// Lowercased, trimmed, with runs of white space as one space and dashes as "-", so a line
    /// compares with a label or the subject's title however the body spaced it.
    private static func comparableLine(_ line: String?) -> String {
        guard let line else {
            return ""
        }
        return line
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    /// A rule Google draws between a note and its event, or around the Meet joining info in
    /// the plain text ("-::~:~::~:~…::-"): three or more of these characters and nothing else.
    private static func isSeparatorLine(_ comparable: String) -> Bool {
        let rule = comparable.filter { !$0.isWhitespace }
        return rule.count >= 3 && rule.allSatisfy { separatorCharacters.contains($0) }
    }

    private static let separatorCharacters: Set<Character> = ["-", "_", "=", "~", ":", "*", "•", "⋅", "·"]

    /// Lines that are a field label of the event block, with or without a trailing colon, and
    /// nothing else.
    private static let eventBlockLabels: Set<String> = [
        "when",
        "where",
        "who",
        "guests",
        "organizer",
        "calendar",
        "joining info",
        "meeting link",
        "join by phone",
        "more phone numbers",
        "view all guest info",
        "more options",
        "going?",
        "invitation from google calendar",
        "microsoft teams meeting"
    ]

    /// Lines the event block opens with that no sender writes as a line of a note.
    private static let eventBlockLinePrefixes: [String] = [
        "join with google meet",
        "join google meet",
        "join zoom meeting",
        "join microsoft teams meeting"
    ]

    /// A field of the event block written with its value ("Where: Room 4"), or a link it
    /// writes, which a sender could still type or paste in a note.
    private static let eventBlockFieldPrefixes: [String] = [
        "https://meet.google.com",
        "meet.google.com/",
        "video call link:",
        "meeting link:",
        "title:",
        "when:",
        "where:",
        "who:",
        "calendar:",
        "organizer:",
        "reply for ",
        "view all guest info",
        "https://calendar.google.com",
        "https://www.google.com/calendar"
    ]

    /// Sentences Google Calendar opens a line of an invite, an update, a reminder or its footer
    /// with.
    private static let eventBlockSentenceOpenings: [String] = [
        "invitation from google calendar",
        "you have been invited to",
        "this event has been",
        "this is a reminder for",
        "google meet joining info",
        "you are receiving this"
    ]

    /// Sentences Google Calendar writes after a guest's name ("Alex Guest has accepted this
    /// invitation.").
    private static let eventBlockSentencePhrases: [String] = [
        "has invited you to",
        "has accepted this invitation",
        "has declined this invitation",
        "has tentatively accepted this invitation",
        "has proposed a new time"
    ]
}
