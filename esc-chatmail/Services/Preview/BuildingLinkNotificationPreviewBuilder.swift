import Foundation

/// Builds the summary card for a BuildingLink event notification: the mail an apartment
/// building's front desk sends through BuildingLink when it logs a package or another event
/// for a unit ("You have an Amazon delivery.").
///
/// The mail is a few label lines over BuildingLink's footer and app badges:
///
///     To: 9,10C, 1040 Fifth Avenue
///     The following Event has been closed by: Henry Abrego on 12/02/2026 14:35
///     Event Description: Amazon TBA337088696064, Additional Comment: Placed by the service door.
///     This is an automatic notification from BuildingLink. Do not reply to this E-mail. …
///     Go mobile with the BuildingLink Resident App!   BuildingLink is Alexa enabled!
///
/// and the chat drew each one as the HTML snapshot: a tall card of tiny serif text, most of it
/// the badges. Transcribed from the Mac app on 2026-12-02; the mail's own source was not
/// available, so the reader takes the fields from the text with its whitespace flattened and
/// does not depend on how the HTML lays the labels out.
///
/// Self-gating, like `NetlifyDeployPreviewBuilder`: nil for anything but one of these
/// notifications, so the pipeline asks it ahead of the classifier's routes. The gate is the
/// mail's own structure, not its sender: BuildingLink sends from the building's address (here
/// a verizon.net mailbox), so there is no domain to anchor on. The card says only what the mail
/// says and adds no link or action; a tap opens the original, as on every card. Replies,
/// forwards and quoted history are refused: a thread quoting a notification is a conversation.
struct BuildingLinkNotificationPreviewBuilder {
    /// The locale the event's time is written in; tests pin it.
    private let locale: Locale

    init(locale: Locale = .autoupdatingCurrent) {
        self.locale = locale
    }

    func buildPreview(
        canonicalHTML: String,
        plainText: String?,
        extractedText: String?,
        senderName: String?,
        subject: String?
    ) -> BuildingNotificationPreviewModel? {
        // The pipeline asks this about every previewed message: the subject and one scan of
        // the HTML for the product's name come before any text is built.
        guard !PreviewTextUtilities.isReplyOrForwardSubject(PreviewTextUtilities.normalizedComparableText(subject)),
              canonicalHTML.range(of: "buildinglink", options: .caseInsensitive) != nil else {
            return nil
        }

        // The first source whose text reads as a notification: the stored plain text, the
        // HTML's extracted text, then the canonical HTML's own text when neither was extracted.
        let candidates: [() -> String?] = [
            { plainText },
            { extractedText },
            { TextProcessing.extractPlainText(from: canonicalHTML) }
        ]
        for candidate in candidates {
            guard let text = candidate(), !text.isEmpty,
                  let notice = Self.parse(Self.flattened(text)) else {
                continue
            }
            return model(for: notice, senderName: senderName, subject: subject)
        }
        return nil
    }

    // MARK: - Reading the notification

    /// The fields as the mail states them, before any is shaped for the card.
    struct Notice: Equatable {
        var recipient: String?
        var verb: String
        var staffName: String?
        var eventTime: EventTime?
        var description: String
        var comment: String?
        var location: String?
    }

    /// The event's date and time as written: the building's wall clock, with no zone.
    struct EventTime: Equatable {
        var year: Int
        var month: Int
        var day: Int
        var hour: Int?
        var minute: Int?
    }

    /// The longest text read: the fields sit at the top of a short mail, and this bounds the
    /// work a long body costs.
    private static let maximumReadLength = 20_000

    /// The text with every run of whitespace, line breaks and no-break spaces included, made one
    /// space, so a label and its value read alike whether the HTML put them in one cell, two
    /// cells or two lines.
    static func flattened(_ text: String) -> String {
        String(HTMLEntityDecoder.decode(text).prefix(maximumReadLength))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static let quotedConversationMarkers = [
        " wrote:",
        "-----original message-----",
        "---------- forwarded message"
    ]

    private static let footerMarkers = [
        "This is an automatic notification from BuildingLink",
        "automatic notification from BuildingLink"
    ]

    private static let fieldLabels = ["Event Description:", "Additional Comment:", "Location:"]

    /// Nil unless the text carries BuildingLink's footer and, above it, the event line and an
    /// event description, with no quoted conversation anywhere in it.
    static func parse(_ text: String) -> Notice? {
        guard !quotedConversationMarkers.contains(where: { text.range(of: $0, options: .caseInsensitive) != nil }),
              let footer = footerMarkers.lazy.compactMap({ text.range(of: $0, options: .caseInsensitive) }).first else {
            return nil
        }

        let body = String(text[..<footer.lowerBound])
        guard let eventLine = body.range(
            of: #"The following Event has been [A-Za-z]+ by:"#,
            options: [.regularExpression, .caseInsensitive]
        ),
              let descriptionLabel = body.range(
                of: "Event Description:",
                options: .caseInsensitive,
                range: eventLine.upperBound..<body.endIndex
              ),
              let description = fieldValue(in: body, after: descriptionLabel, maximumLength: 300) else {
            return nil
        }

        let verb = body[eventLine]
            .dropFirst("The following Event has been ".count)
            .dropLast(" by:".count)
            .lowercased()
        let actor = actorAndTime(in: String(body[eventLine.upperBound..<descriptionLabel.lowerBound]))

        return Notice(
            recipient: recipient(in: body, before: eventLine.lowerBound),
            verb: verb,
            staffName: actor.staffName,
            eventTime: actor.eventTime,
            description: description,
            comment: labeledValue("Additional Comment:", in: body, from: descriptionLabel.lowerBound, maximumLength: 200),
            location: labeledValue("Location:", in: body, from: descriptionLabel.lowerBound, maximumLength: 120)
        )
    }

    /// "Henry Abrego on 12/02/2026 14:35": the name before " on ", and the date and time after
    /// it. Without a date the whole text is the name, when it is short enough to be one.
    static func actorAndTime(in text: String) -> (staffName: String?, eventTime: EventTime?) {
        let pattern = #"^\s*(.*?)\s*\bon\s+(\d{1,2})/(\d{1,2})/(\d{4})(?:\s+(\d{1,2}):(\d{2})(?:\s*([AaPp])\.?\s?[Mm]\.?)?)?"#
        guard let captures = PreviewTextUtilities.firstRegexCaptures(in: text, pattern: pattern) else {
            let name = text.trimmingCharacters(in: .whitespaces)
            return (name.isEmpty || name.count > 60 ? nil : name, nil)
        }

        let name = captures[0].isEmpty ? nil : captures[0]
        return (name, eventTime(
            first: Int(captures[1]),
            second: Int(captures[2]),
            year: Int(captures[3]),
            hour: Int(captures[4]),
            minute: Int(captures[5]),
            meridiem: captures[6].lowercased()
        ))
    }

    /// BuildingLink writes the US order, month first. A first number past 12 can only be a day,
    /// so that order is read the other way round; anything still impossible is no time at all.
    private static func eventTime(
        first: Int?,
        second: Int?,
        year: Int?,
        hour: Int?,
        minute: Int?,
        meridiem: String
    ) -> EventTime? {
        guard let first, let second, let year else { return nil }
        let (month, day) = first > 12 && second <= 12 ? (second, first) : (first, second)
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }

        guard var hour, let minute, (0...59).contains(minute) else {
            return EventTime(year: year, month: month, day: day, hour: nil, minute: nil)
        }
        if !meridiem.isEmpty {
            guard (1...12).contains(hour) else { return EventTime(year: year, month: month, day: day, hour: nil, minute: nil) }
            hour = hour % 12 + (meridiem == "p" ? 12 : 0)
        }
        guard (0...23).contains(hour) else {
            return EventTime(year: year, month: month, day: day, hour: nil, minute: nil)
        }
        return EventTime(year: year, month: month, day: day, hour: hour, minute: minute)
    }

    /// The text after the last "To:" that starts a word within the 200 characters before the
    /// event line: "9,10C, 1040 Fifth Avenue".
    private static func recipient(in body: String, before eventLineStart: String.Index) -> String? {
        let windowStart = body.index(eventLineStart, offsetBy: -200, limitedBy: body.startIndex) ?? body.startIndex
        guard let label = body.range(of: "To:", options: .backwards, range: windowStart..<eventLineStart),
              label.lowerBound == body.startIndex || body[body.index(before: label.lowerBound)] == " " else {
            return nil
        }
        let value = body[label.upperBound..<eventLineStart].trimmingCharacters(in: .whitespaces)
        return value.isEmpty || value.count > 160 ? nil : value
    }

    /// A field's value: from `label` to the nearest other field's label, at most `maximumLength`
    /// characters, without the commas or the one full stop that end it in the mail.
    private static func labeledValue(
        _ label: String,
        in body: String,
        from start: String.Index,
        maximumLength: Int
    ) -> String? {
        guard let labelRange = body.range(of: label, options: .caseInsensitive, range: start..<body.endIndex) else {
            return nil
        }
        return fieldValue(in: body, after: labelRange, maximumLength: maximumLength)
    }

    private static func fieldValue(
        in body: String,
        after labelRange: Range<String.Index>,
        maximumLength: Int
    ) -> String? {
        let rest = body[labelRange.upperBound...]
        let end = fieldLabels
            .compactMap { rest.range(of: $0, options: .caseInsensitive)?.lowerBound }
            .min() ?? rest.endIndex
        var value = String(rest[..<end].prefix(maximumLength))
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;")))
        if value.hasSuffix("."), !value.hasSuffix("..") {
            value.removeLast()
        }
        value = value.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    // MARK: - Shaping the card

    private func model(
        for notice: Notice,
        senderName: String?,
        subject: String?
    ) -> BuildingNotificationPreviewModel {
        let item = Self.itemAndTrackingNumber(in: notice.description)
        let carrier = Self.knownCarrier(item.item)
        let isDelivery = item.trackingNumber != nil || carrier != nil || Self.subjectNamesDelivery(subject)
        let address = Self.addressParts(notice.recipient)
        let sender = senderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let senderLabel = sender.flatMap { $0.isEmpty ? nil : $0 }

        return BuildingNotificationPreviewModel(
            title: Self.title(item: item.item, carrier: carrier, subject: subject, isDelivery: isDelivery),
            isDelivery: isDelivery,
            status: Self.status(verb: notice.verb, isDelivery: isDelivery),
            comment: notice.comment,
            locationLine: notice.location,
            eventTimeLine: notice.eventTime.flatMap(formattedTime),
            staffName: notice.staffName,
            trackingNumber: item.trackingNumber,
            sourceLabel: address.building ?? senderLabel ?? "Building",
            unitLabel: address.unit
        )
    }

    /// "Amazon TBA337088696064" and "Fedex TRK# 385737861133": what came before the first
    /// tracking-number-shaped token, without the "TRK#" that labels it, and the token. A
    /// description with no such token ("Dry cleaning") is all item.
    static func itemAndTrackingNumber(in description: String) -> (item: String, trackingNumber: String?) {
        let tokens = description.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let index = tokens.firstIndex(where: { trackingNumber(in: $0) != nil }),
              let number = trackingNumber(in: tokens[index]) else {
            return (description, nil)
        }

        var itemTokens = Array(tokens[..<index])
        while let last = itemTokens.last, isTrackingLabel(last) {
            itemTokens.removeLast()
        }
        let item = itemTokens.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",:;-")))
        return (item, number)
    }

    /// A token of 8 to 40 letters and digits, at least 6 of them digits, once a "TRK#"-style
    /// label glued to it and its punctuation are taken off.
    private static func trackingNumber(in token: String) -> String? {
        var candidate = token.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:()[]"))
        if let hash = candidate.lastIndex(of: "#") {
            candidate = String(candidate[candidate.index(after: hash)...])
        }
        guard (8...40).contains(candidate.count),
              candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              candidate.filter(\.isNumber).count >= 6 else {
            return nil
        }
        return candidate
    }

    private static func isTrackingLabel(_ token: String) -> Bool {
        token.range(of: #"^(?:trk|tracking|track|no|num|number)?[#:.]*$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let carrierNames: [String: String] = [
        "amazon": "Amazon",
        "amazon.com": "Amazon",
        "fedex": "FedEx",
        "ups": "UPS",
        "usps": "USPS",
        "dhl": "DHL",
        "ontrac": "OnTrac",
        "lasership": "LaserShip"
    ]

    private static func knownCarrier(_ item: String) -> String? {
        carrierNames[item.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))]
    }

    private static func subjectNamesDelivery(_ subject: String?) -> Bool {
        guard let subject else { return false }
        return subject.range(of: #"\b(?:deliver(?:y|ies)|packages?|parcels?)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The carrier as the app knows it ("FedEx" for "Fedex"), else as the subject spells the
    /// same word ("You have a UniUni delivery."), else as the description has it.
    private static func title(item: String, carrier: String?, subject: String?, isDelivery: Bool) -> String {
        if let carrier {
            return carrier
        }
        if let subject,
           let subjectItem = PreviewTextUtilities.firstRegexCaptures(
            in: subject,
            pattern: #"^\s*You have an? (.+?) (?:delivery|package|parcel)\b"#
           )?.first,
           subjectItem.caseInsensitiveCompare(item) == .orderedSame {
            return subjectItem
        }
        if !item.isEmpty {
            return item
        }
        return isDelivery ? "Package" : "Building notice"
    }

    private static func status(verb: String, isDelivery: Bool) -> BuildingNotificationStatus? {
        switch verb {
        case "opened", "logged", "created", "added", "received":
            return isDelivery ? .arrived : .opened
        case "closed", "released", "delivered", "completed":
            return isDelivery ? .delivered : .closed
        default:
            return nil
        }
    }

    /// "9,10C, 1040 Fifth Avenue": the building is the last part after a comma and a space, and
    /// the unit the part before it. A lone part with a space in it is a building, one without is
    /// a unit.
    private static func addressParts(_ recipient: String?) -> (unit: String?, building: String?) {
        guard let recipient else { return (nil, nil) }
        let parts = recipient
            .components(separatedBy: ", ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let building = parts.last else { return (nil, nil) }
        if parts.count == 1 {
            return building.contains(" ") ? (nil, building) : (building, nil)
        }
        return (parts[parts.count - 2], building)
    }

    /// The building's wall-clock time as the mail wrote it, in the reader's format: the date and
    /// the formatter share one fixed zone, so no zone shifts it.
    private func formattedTime(_ time: EventTime) -> String? {
        guard let zone = TimeZone(secondsFromGMT: 0) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let components = DateComponents(
            year: time.year,
            month: time.month,
            day: time.day,
            hour: time.hour ?? 12,
            minute: time.minute ?? 0
        )
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == time.day else {
            return nil
        }

        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(time.hour == nil ? "MMMd" : "MMMdjmm")
        return formatter.string(from: date)
    }
}
