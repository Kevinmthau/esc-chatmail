import Foundation

/// The note a sender wrote above a calendar invite's event details ("Hi, a gentle reminder of
/// our meeting this afternoon…"), so the chat can show it as a text bubble of its own beside the
/// invite's card (`MessageContentView`), the way the email shows it above the event.
///
/// Google Calendar puts the organizer's message (the "Email guests" mail, or the message added
/// when inviting) above the event block, and the event block opens with one of a few lines
/// Google always writes: "Join with Google Meet", the event's title, its date line ("Thursday
/// Dec 3, 2026 ⋅ 4:30pm – 4:55pm"), "Invitation from Google Calendar", a field label. The note
/// is the text before the first of them (`isEventBlockLine`). An invite with no note opens with
/// that block, so it has none, and a body in which no line opens the block has none either: the
/// note is never a guess at where the event begins, and the card alone is what such a row
/// showed before.
///
/// Read from the row's stored plain body (`Message.bodyText`), never a file, so the row model
/// carries the note and the bubble mounts with it (`Message.calendarInviteNote`). Only the first
/// `scannedCharacterLimit` characters are read: a note is the top of the body, and the mapper
/// that asks runs on the main actor. Every step is linear in what is read
/// (`docs/contracts/mail-content.md`, text derivation), and the one regex is anchored at a
/// line's start (`CalendarInviteSignals.startsWithEventDate`).
enum CalendarInviteNoteExtractor {
    /// The most characters of the body read for a note and the line that ends it. A body whose
    /// event block starts past this has no note.
    static let scannedCharacterLimit = 8_000

    /// The note above `bodyText`'s event block, cleaned as a plain-text chat bubble is
    /// (`ChatBubbleTextProcessor.plainTextOnlyFallback`), or nil where there is none.
    ///
    /// - Parameter subject: the message's subject, whose event title
    ///   (`CalendarInviteSignals.eventTitle(fromSubject:)`) is one of the lines that open the
    ///   event block.
    static func note(bodyText: String?, subject: String?) -> String? {
        guard let bodyText, !bodyText.isEmpty else {
            return nil
        }

        let displayText = RawEmailSourceSanitizer.extractDisplayText(from: bodyText)
        let scannedText = CalendarInviteSignals.normalizedSignalText(
            String(displayText.prefix(scannedCharacterLimit))
        )
        let lines = scannedText.components(separatedBy: "\n")
        let eventTitle = comparableLine(CalendarInviteSignals.eventTitle(fromSubject: subject))

        guard let boundary = lines.firstIndex(where: { isEventBlockLine($0, eventTitle: eventTitle) }),
              boundary > 0 else {
            return nil
        }

        let noteText = lines[..<boundary].joined(separator: "\n")
        // Already sanitized and entity-decoded above (`normalizedSignalText`): decoding again
        // would turn a literal "&lt;" the sender typed into "<".
        return ChatBubbleTextProcessor.plainTextOnlyFallback(
            from: noteText,
            sanitizeRawEmailSource: false,
            decodeHTMLEntities: false
        ).mainText
    }

    /// Whether `line` opens the event block Google Calendar writes below a note.
    ///
    /// - Parameter eventTitle: the subject's event title, already `comparableLine`; a line
    ///   equal to it is the event's heading. Nil, empty or shorter than three characters, it
    ///   matches nothing.
    static func isEventBlockLine(_ line: String, eventTitle: String?) -> Bool {
        let comparable = comparableLine(line)
        guard !comparable.isEmpty else {
            return false
        }

        if isSeparatorLine(comparable) {
            return true
        }

        let label = comparable.hasSuffix(":") ? String(comparable.dropLast()) : comparable
        if eventBlockLabels.contains(label) {
            return true
        }

        if eventBlockLinePrefixes.contains(where: { comparable.hasPrefix($0) }) {
            return true
        }

        if eventBlockPhrases.contains(where: { comparable.contains($0) }) {
            return true
        }

        if let eventTitle, eventTitle.count >= 3, comparable == eventTitle {
            return true
        }

        return CalendarInviteSignals.startsWithEventDate(line)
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

    /// Lines that are a field label of the event block, with or without a trailing colon.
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
        "invitation from google calendar"
    ]

    /// Lines the event block opens with, or that only it writes.
    private static let eventBlockLinePrefixes: [String] = [
        "join with google meet",
        "join google meet",
        "join zoom meeting",
        "join microsoft teams meeting",
        "microsoft teams meeting",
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
        "https://meet.google.com",
        "meet.google.com/",
        "https://calendar.google.com",
        "https://www.google.com/calendar"
    ]

    /// Sentences Google Calendar writes at the top of an invite, an update, a reminder or a
    /// reply, which a row with no note opens with, and which are never the sender's own words.
    private static let eventBlockPhrases: [String] = [
        "invitation from google calendar",
        "you have been invited to",
        "has invited you to",
        "has accepted this invitation",
        "has declined this invitation",
        "has tentatively accepted this invitation",
        "has proposed a new time",
        "this event has been",
        "this is a reminder for",
        "google meet joining info",
        "you are receiving this"
    ]
}
