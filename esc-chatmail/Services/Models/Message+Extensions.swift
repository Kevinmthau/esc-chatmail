import Foundation
import CoreData

/// NSCache entry for the memoized calendar-invite likelihood.
private final class CalendarInviteLikelihoodEntry {
    let fingerprint: Int
    let value: Bool

    init(fingerprint: Int, value: Bool) {
        self.fingerprint = fingerprint
        self.value = value
    }
}

/// NSCache entry for the memoized stored shared-document links.
private final class StoredSharedDocumentLinksEntry {
    let fingerprint: Int
    let value: [SharedDocumentLink]

    init(fingerprint: Int, value: [SharedDocumentLink]) {
        self.fingerprint = fingerprint
        self.value = value
    }
}

/// NSCache entry for the memoized calendar-invite note.
private final class CalendarInviteNoteEntry {
    let fingerprint: Int
    let value: String?
    let buildsCard: Bool?

    init(fingerprint: Int, value: String?, buildsCard: Bool?) {
        self.fingerprint = fingerprint
        self.value = value
        self.buildsCard = buildsCard
    }
}

enum MessagePreviewText {
    static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A stored text as one list line. It is asked with strings alone (a row's stored
    /// preview or snippet, by `conversationPreview`'s default and the row model's fallback),
    /// so it passes no sender: the plain-text scorer it reaches has no sender rule.
    static func compactListText(_ text: String?) -> String? {
        let snippet = TextSnippetCreator.createSnippet(
            from: text,
            maxLength: Int.max,
            firstSentenceOnly: false,
            sender: .unknown
        )
        return nonEmpty(snippet)
    }

    static func firstNonEmpty(_ candidates: String?...) -> String? {
        for candidate in candidates {
            if let text = nonEmpty(candidate) {
                return text
            }
        }
        return nil
    }

    static func preservingExisting(incoming: String?, existing: String?) -> String? {
        nonEmpty(incoming) ?? nonEmpty(existing)
    }

    /// Subject-prefix forward detection shared with ProcessedMessage.
    /// Only the subject prefix is checked - body content can contain forward
    /// indicators from quoted messages in reply threads (false positives).
    static func isForwardedSubject(_ subject: String?) -> Bool {
        guard let subject, !subject.isEmpty else { return false }

        let subjectLower = subject.lowercased().trimmingCharacters(in: .whitespaces)
        return subjectLower.hasPrefix("fwd:") || subjectLower.hasPrefix("fw:")
    }

    /// Compiled once: `normalizedForwardSubject` compiled this on every pass of
    /// its loop, per preview derivation. Case-insensitivity is the inline
    /// `(?i)`, so no option is passed, as before.
    private static let forwardPrefixPattern: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"^(?i)\s*(?:fwd|fw)\s*:\s*"#)
    }()

    static func normalizedForwardSubject(from subject: String) -> String {
        var normalized = subject
        while true {
            // A nil regex breaks out and still falls through to the
            // trimmed-or-original return below, exactly as a compile failure did.
            guard let regex = forwardPrefixPattern,
                  let match = regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)),
                  let range = Range(match.range, in: normalized) else {
                break
            }
            normalized.removeSubrange(range)
        }
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? subject : trimmed
    }

    /// Chooses the one-line conversation-list preview from a message's fields.
    /// Shared by Message.conversationPreviewText and ProcessedMessage so the
    /// conversation-shell seed and the persisted message path cannot drift.
    static func conversationPreview(
        isForwarded: Bool,
        isNewsletter: Bool,
        subject: String?,
        cleanedSnippet: String?,
        chatPreviewText: String?,
        snippet: String?,
        compact: (String?) -> String? = compactListText
    ) -> String? {
        if isForwarded, let forwardedSubject = nonEmpty(subject) {
            return "Fwd: \"\(normalizedForwardSubject(from: forwardedSubject))\""
        }

        if isNewsletter, let subject = nonEmpty(subject) {
            return subject
        }

        if let cleanedSnippet = nonEmpty(cleanedSnippet) {
            return cleanedSnippet
        }

        return firstNonEmpty(
            compact(chatPreviewText),
            snippet,
            subject
        )
    }
}

extension Message {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<Message> {
        return NSFetchRequest<Message>(entityName: "Message")
    }

    @NSManaged public var id: String
    @NSManaged public var gmThreadId: String
    @NSManaged public var internalDate: Date
    @NSManaged public var subject: String?
    @NSManaged public var snippet: String?
    @NSManaged public var cleanedSnippet: String?
    @NSManaged public var chatPreviewText: String?
    @NSManaged public var deliveredToAddress: String?
    @NSManaged public var isFromMe: Bool
    @NSManaged public var isUnread: Bool
    @NSManaged public var isNewsletter: Bool
    /// Normalized List-Id header value (see `ParsedListId.parse`); nil for
    /// non-list mail and for rows persisted before this attribute existed.
    @NSManaged public var listId: String?
    @NSManaged public var hasAttachments: Bool
    @NSManaged public var bodyStorageURI: String?
    /// True once a retention pass has removed this message's HTML body from disk to save
    /// space (model 8; scalability review steps 10 and 12). Nothing sets it yet. When the
    /// eviction lands, an evicted body must read as "fetch it again", never as "this
    /// message has no HTML": the recovery gate opens for it and the rich-content verdict
    /// and preview it stored are kept. Not optional, default NO: model 8's migration
    /// gives every existing row NO (`IndexesAndBodyEvictedV8MigrationTests`).
    @NSManaged public var bodyEvicted: Bool
    @NSManaged public var bodyText: String?
    @NSManaged public var senderName: String?
    @NSManaged public var senderEmail: String?
    /// Original recipient headers, before normalization or contact-name enrichment.
    /// Nil means the header was not supplied, including historical rows awaiting refetch.
    @NSManaged public var rawToHeader: String?
    @NSManaged public var rawCcHeader: String?
    @NSManaged public var messageId: String?
    @NSManaged public var references: String?
    @NSManaged public var replyFromAddress: String?
    /// Raw RFC Reply-To header. A single header may contain a mailbox list.
    @NSManaged public var replyTo: String?
    /// Raw persisted rich-content verdict (`RichContentVerdict.storedValue`);
    /// read and write it through `storedRichContentVerdict`. Optional in the
    /// model, so a row can hold NULL, which this scalar reads as 0 but a
    /// `richContentVerdict == 0` predicate does not match on SQLite. The v4
    /// to v5 migration wrote the default 0 into existing rows on the runtime
    /// it was tested on (`RichContentVerdictV5MigrationTests`), but that is
    /// Core Data's choice, not this model's. Never filter on it without the
    /// `== nil` disjunct.
    @NSManaged public var richContentVerdict: Int16
    @NSManaged public var localModifiedAt: Date?
    /// When the message was last shown to the user (model 9), for the
    /// attachments-disk line's eviction pass: shown in an open chat or in the
    /// reader, stamped at most once a day. Written only by a batch update
    /// against the store (`MessageLastViewedStampWrite`), which reaches no
    /// context, so a context's copy of a message keeps whatever value it read
    /// and nothing may read this through a context expecting a stamp; the
    /// eviction pass reads it in its fetch's predicate. Nil on a message not
    /// shown since this build's writer first ran.
    /// Nothing in the UI reads it, and it stays out of every load signature.
    /// Its counterpart for attachments, for eviction too and not yet written,
    /// is `Attachment.originalEvicted`.
    @NSManaged public var lastViewedAt: Date?
    /// Gmail's system labels the app reads, one flag each (model 10,
    /// `SystemLabel`): read and write them through `hasSystemLabel(_:)` and
    /// `setSystemLabel(_:present:)`. Optional with no default, and NULL is NO:
    /// this scalar reads it as false, and a predicate for "not carrying it"
    /// needs the `== nil` disjunct (`SystemLabel.predicate(present:)`).
    @NSManaged public var hasInboxLabel: Bool
    @NSManaged public var hasSentLabel: Bool
    @NSManaged public var hasStarredLabel: Bool
    @NSManaged public var hasSpamLabel: Bool
    @NSManaged public var hasTrashLabel: Bool
    @NSManaged public var hasDraftLabel: Bool
    @NSManaged public var conversation: Conversation?
    /// The message's user labels. Never a system label (`SystemLabel`), which
    /// is a flag: `addToLabels(_:)` routes one there. Read every label the
    /// row holds through `storedLabelIDs`.
    @NSManaged public var labels: Set<Label>?
    @NSManaged public var participants: Set<MessageParticipant>?
    @NSManaged public var attachments: Set<Attachment>?

    var content: String? {
        get { cleanedSnippet }
        set { cleanedSnippet = newValue }
    }

    /// Type-safe accessor for attachments with empty set fallback
    var typedAttachments: Set<Attachment> {
        attachments ?? []
    }

    /// True when the message has local HTML content available via storage URI or message-id file.
    var hasHTMLSource: Bool {
        bodyStorageURI != nil || HTMLContentHandler.shared.htmlFileExists(for: id)
    }

    /// The verdict `RichContentVerdictResolver` last gave this row's stored
    /// state, under the current epoch. The setter leaves the attribute alone
    /// when the encoded value is unchanged, so re-stamping a row does not mark
    /// it dirty and cannot conflict with a fresher writer over nothing.
    var storedRichContentVerdict: RichContentVerdict {
        get { RichContentVerdict(storedValue: richContentVerdict) }
        set {
            let storedValue = newValue.storedValue()
            if richContentVerdict != storedValue {
                richContentVerdict = storedValue
            }
        }
    }

    /// This row's stored state as the rich-content verdict reads it.
    var richContentVerdictInputs: RichContentVerdictInputs {
        RichContentVerdictInputs(
            messageID: id,
            isFromMe: isFromMe,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            snippet: snippet,
            sender: signatureSender
        )
    }

    /// Who sent this row, as its signature decisions read it: the row's own stored header
    /// name and address, and `.unknown` for an own row. Every site that derives from a
    /// `Message` (the verdict's writers, the launch repair) passes this, so they clean with
    /// the sender ingest and the bubble's request (`ChatMessageRowModel.makeContentRequest`)
    /// clean with.
    var signatureSender: SignatureSender {
        SignatureSender.of(senderName: senderName, senderEmail: senderEmail, isFromMe: isFromMe)
    }

    /// Array of attachments for convenient iteration
    var attachmentsArray: [Attachment] {
        Array(typedAttachments)
    }

    /// True when this outgoing message still has local attachments being uploaded.
    var isSendingLocalAttachments: Bool {
        guard isFromMe else { return false }
        return attachmentsArray.contains { attachment in
            attachment.isLocalAttachment &&
            (attachment.state == .queued || attachment.state == .uploading)
        }
    }

    /// True when a local attachment upload failed for this outgoing message.
    var hasFailedLocalAttachmentUploads: Bool {
        guard isFromMe else { return false }
        return attachmentsArray.contains { attachment in
            attachment.isLocalAttachment && attachment.state == .failed
        }
    }

    /// Window loads warm this memo on a private context before main-actor row
    /// mapping. Both contexts key the signal result by object ID and the exact
    /// input fields. A changed field or an evicted entry runs the normal
    /// evaluation on the caller's context.
    var isLikelyCalendarInvite: Bool {
        let fingerprint = calendarInviteSignalFingerprint
        if let cached = Self.calendarInviteLikelihoodCache.object(forKey: objectID),
           cached.fingerprint == fingerprint {
            return cached.value
        }

        let value = computeIsLikelyCalendarInvite()
        #if DEBUG
        NotificationCenter.default.post(name: Self.didComputeCalendarInviteLikelihood, object: objectID)
        #endif
        Self.calendarInviteLikelihoodCache.setObject(
            CalendarInviteLikelihoodEntry(fingerprint: fingerprint, value: value),
            forKey: objectID
        )
        return value
    }

    #if DEBUG
    static let didComputeCalendarInviteLikelihood = Notification.Name("Message.didComputeCalendarInviteLikelihood")
    #endif

    private static let calendarInviteLikelihoodCache: NSCache<NSManagedObjectID, CalendarInviteLikelihoodEntry> = {
        let cache = NSCache<NSManagedObjectID, CalendarInviteLikelihoodEntry>()
        cache.countLimit = 512
        return cache
    }()

    private var calendarInviteSignalFingerprint: Int {
        var hasher = Hasher()
        hasher.combineTranscriptText(subject)
        hasher.combineTranscriptText(cleanedSnippet ?? snippet)
        hasher.combineTranscriptText(bodyText)
        hasher.combine(attachmentsArray.contains { $0.isCalendarInviteAttachment })
        return hasher.finalize()
    }

    /// What `isLikelyCalendarInvite` and `mayBeLikelyCalendarInvite` read: the normalized
    /// subject, the subject, snippet and body text joined, and whether an attachment is a
    /// calendar file.
    private struct CalendarInviteSignalInputs {
        let normalizedSubject: String
        let combinedText: String
        let hasCalendarAttachment: Bool
    }

    private func calendarInviteSignalInputs() -> CalendarInviteSignalInputs {
        let normalizedSubject = CalendarInviteSignals.normalizedSignalText(subject).lowercased()
        let normalizedSnippet = CalendarInviteSignals.normalizedSignalText(cleanedSnippet ?? snippet).lowercased()
        let normalizedBody = CalendarInviteSignals.normalizedSignalText(
            bodyText.map { RawEmailSourceSanitizer.extractDisplayText(from: $0) }
        ).lowercased()
        return CalendarInviteSignalInputs(
            normalizedSubject: normalizedSubject,
            combinedText: [normalizedSubject, normalizedSnippet, normalizedBody]
                .filter { !$0.isEmpty }
                .joined(separator: "\n"),
            hasCalendarAttachment: attachmentsArray.contains { $0.isCalendarInviteAttachment }
        )
    }

    /// True wherever `isLikelyCalendarInvite` is, and possibly elsewhere: its signals less the
    /// date-and-time pattern (`CalendarInviteSignals.dateTimePattern`) and the reservation
    /// parse, each of which only ever adds to signals this answers true for already (a calendar
    /// attachment, an invite subject with the invite's structure). For a caller that asks it of
    /// rows nobody is looking at and for which "maybe" is the safe answer: the content eviction
    /// pass, which keeps such a body (`ContentEvictionPolicy.bubbleReadsTheBody`). Both left-out
    /// steps were quadratic in the sender's text when this was written (the date pattern took
    /// 55 s on 50,000 characters of "may ", and the raw-source sanitizer this shares 4.75 s on
    /// 100,000 of a source declaring many boundaries); both are linear now
    /// (`CalendarInviteSignals.containsDateTimeSignal`, `MIMEBoundaryPrefixes`), but the
    /// reservation parse has not been measured on hostile text, and this asks neither. Not
    /// memoized: that caller asks once for each candidate.
    var mayBeLikelyCalendarInvite: Bool {
        let inputs = calendarInviteSignalInputs()
        if inputs.hasCalendarAttachment || CalendarInviteSignals.containsGoogleCalendarMarker(inputs.combinedText) {
            return true
        }
        let hasCalendarStructure =
            CalendarInviteSignals.structuralTextMarkers.filter { inputs.combinedText.contains($0) }.count >= 2
        return CalendarInviteSignals.hasInviteSubjectPrefix(inputs.normalizedSubject) && hasCalendarStructure
    }

    private func computeIsLikelyCalendarInvite() -> Bool {
        let inputs = calendarInviteSignalInputs()
        let normalizedSubject = inputs.normalizedSubject
        let combinedText = inputs.combinedText

        let hasCalendarAttachment = inputs.hasCalendarAttachment
        let hasGoogleCalendarMarker = CalendarInviteSignals.containsGoogleCalendarMarker(combinedText)
        let hasInviteSubjectPrefix = CalendarInviteSignals.hasInviteSubjectPrefix(normalizedSubject)
        if hasGoogleCalendarMarker || (hasCalendarAttachment && hasInviteSubjectPrefix) {
            return true
        }
        guard hasCalendarAttachment || hasInviteSubjectPrefix else { return false }

        let hasCalendarStructure =
            CalendarInviteSignals.structuralTextMarkers.filter { combinedText.contains($0) }.count >= 2
        guard hasCalendarAttachment else {
            return hasCalendarStructure && CalendarInviteSignals.containsDateTimeSignal(combinedText)
        }
        if hasCalendarStructure || CalendarInviteSignals.containsDateTimeSignal(combinedText) {
            return true
        }

        // A booking system's reservation mail with its .ics ("Sunday, 11/01/2026 ...
        // 01:00 PM - 02:00 PM", "Court:" / "Players:"): its numeric date never matches
        // `hasDateSignal`, and without this the row stayed a long text bubble. Parsed from
        // the stored body alone, the prefix of what `ReservationSummaryPreviewBuilder`
        // parses, so a row routed here is one the pipeline cards.
        return ReservationSummaryParser.parse(
            subject: subject,
            lines: ReservationSummaryPreviewBuilder.lines(bodyText: bodyText)
        ) != nil
    }

    /// The shared-document links this row's bubble load will publish, from stored fields
    /// alone (`SharedDocumentLinkExtractor.storedRowLinks`, which says where they decide
    /// them), so the row model can carry them and the bubble mount in its final form.
    ///
    /// Window loads warm the data detector's whole-body result alongside the invite
    /// likelihood. The cheap gate precedes the fingerprint, so most rows pay only the
    /// substring check. An entry belongs to one object ID and its three source texts,
    /// including when the read and the warm use different contexts.
    var storedSharedDocumentLinks: [SharedDocumentLink] {
        let chatPreviewText = chatPreviewText
        let bodyText = bodyText
        let snippet = snippet
        let isForwardedEmail = isForwardedEmail
        guard SharedDocumentLinkExtractor.storedRowMayCarryLinks(
            chatPreviewText: chatPreviewText,
            bodyText: bodyText,
            snippet: snippet,
            isForwardedEmail: isForwardedEmail
        ) else {
            return []
        }

        var hasher = Hasher()
        hasher.combineTranscriptText(chatPreviewText)
        hasher.combineTranscriptText(bodyText)
        hasher.combineTranscriptText(snippet)
        let fingerprint = hasher.finalize()
        if let cached = Self.storedSharedDocumentLinksCache.object(forKey: objectID),
           cached.fingerprint == fingerprint {
            return cached.value
        }

        let value = SharedDocumentLinkExtractor.storedRowLinks(
            chatPreviewText: chatPreviewText,
            bodyText: bodyText,
            snippet: snippet,
            isForwardedEmail: isForwardedEmail
        )
        Self.storedSharedDocumentLinksCache.setObject(
            StoredSharedDocumentLinksEntry(fingerprint: fingerprint, value: value),
            forKey: objectID
        )
        return value
    }

    private static let storedSharedDocumentLinksCache: NSCache<NSManagedObjectID, StoredSharedDocumentLinksEntry> = {
        let cache = NSCache<NSManagedObjectID, StoredSharedDocumentLinksEntry>()
        cache.countLimit = 512
        return cache
    }()

    /// The note the sender wrote above this calendar invite's event details, which the bubble
    /// draws as a text bubble above the invite's card (`CalendarInviteNoteExtractor`, which says
    /// how it is found). Nil for a row that is not an incoming invite, for an invite with no
    /// note, and for one whose stored text does not build the invite's card
    /// (`CalendarInviteNoteExtractor.noteBesideInviteCard`). Own and forwarded rows never take
    /// it: the routing never cards an own row, and a forward has its own card.
    ///
    /// - Parameter isLikelyCalendarInvite: this row's `isLikelyCalendarInvite`, which the caller
    ///   has already read. Asking the flag here again would hash the row's body a second time
    ///   (its memo's fingerprint), on every row, for nearly every row's answer of nil.
    ///
    /// Window loads warm the note alongside the likelihood. Only an incoming invite
    /// reaches the fingerprint, which binds the entry to its body, subject and cleaned snippet.
    func calendarInviteNote(isLikelyCalendarInvite: Bool) -> String? {
        calendarInviteDetails(isLikelyCalendarInvite: isLikelyCalendarInvite, computeCard: false)?.value
    }

    func storedTextBuildsInviteCard(isLikelyCalendarInvite: Bool) -> Bool {
        calendarInviteDetails(isLikelyCalendarInvite: isLikelyCalendarInvite, computeCard: false)?.buildsCard ?? false
    }

    /// Called by the private-context page warmer. Cold mapping does not run the full builder.
    func warmCalendarInviteDetails(isLikelyCalendarInvite: Bool) {
        _ = calendarInviteDetails(isLikelyCalendarInvite: isLikelyCalendarInvite, computeCard: true)
    }

    private func calendarInviteDetails(isLikelyCalendarInvite: Bool, computeCard: Bool) -> CalendarInviteNoteEntry? {
        guard !isFromMe, !isForwardedEmail, isLikelyCalendarInvite else { return nil }

        let bodyText = bodyText
        let subject = subject
        let cleanedSnippet = cleanedSnippet
        var hasher = Hasher()
        hasher.combineTranscriptText(bodyText)
        hasher.combineTranscriptText(subject)
        hasher.combineTranscriptText(cleanedSnippet)
        let fingerprint = hasher.finalize()
        let cached = Self.calendarInviteNoteCache.object(forKey: objectID)
        let matching = cached?.fingerprint == fingerprint ? cached : nil
        if let matching, !computeCard || matching.buildsCard != nil {
            return matching
        }

        let value = matching.map { $0.value } ?? CalendarInviteNoteExtractor.noteBesideInviteCard(bodyText: bodyText, subject: subject)
        let buildsCard = computeCard ? CalendarInvitePreviewBuilder().canBuildPreview(
            canonicalHTML: "", bodyText: bodyText, cleanedSnippet: cleanedSnippet, subject: subject
        ) : nil
        let entry = CalendarInviteNoteEntry(fingerprint: fingerprint, value: value, buildsCard: buildsCard)
        Self.calendarInviteNoteCache.setObject(entry, forKey: objectID)
        return entry
    }

    private static let calendarInviteNoteCache: NSCache<NSManagedObjectID, CalendarInviteNoteEntry> = {
        let cache = NSCache<NSManagedObjectID, CalendarInviteNoteEntry>()
        cache.countLimit = 512
        return cache
    }()

    /// Attachments suitable for display in the chat UI, filtered against a
    /// precomputed HTML analysis (the live render path builds the analysis via
    /// MessageBubbleHTMLAnalysisBuilder; ChatMessageRowModel carries the
    /// snapshot equivalent for bubbles).
    func displayableAttachments(
        using htmlAnalysis: MessageBubbleHTMLAnalysis,
        hidingInlineReferencedInHTML: Bool,
        hidingCalendarInviteAttachments: Bool? = nil
    ) -> [Attachment] {
        AttachmentDisplayFilter.displayableAttachments(
            in: attachmentsArray,
            using: htmlAnalysis,
            isFromMe: isFromMe,
            hidingInlineReferencedInHTML: hidingInlineReferencedInHTML,
            hidingCalendarInviteAttachments: hidingCalendarInviteAttachments
        )
    }

    var attachmentsForForwarding: [Attachment] {
        // Display fingerprints are deliberately lossy: two different MIME
        // parts can have the same name, media type and size. Preserve every
        // source attachment when forwarding, collapsing only repeated rows
        // with the same message-scoped attachment ID.
        var seenIDs = Set<String>()
        return attachmentsArray.sorted {
            let firstID = $0.id ?? $0.objectID.uriRepresentation().absoluteString
            let secondID = $1.id ?? $1.objectID.uriRepresentation().absoluteString
            if firstID == secondID {
                return $0.readableLocalURLValue != nil && $1.readableLocalURLValue == nil
            }
            return firstID < secondID
        }.filter { attachment in
            guard let id = attachment.id, !id.isEmpty else { return true }
            return seenIDs.insert(id).inserted
        }
    }

    /// A full source read can prove that several old Gmail tokens refer to a
    /// single MIME part. Keep unmappable rows (including local compose files)
    /// as removable chips, after the parts whose source order is known.
    func attachmentsForForwarding(using source: GmailAttachmentSource?) -> [Attachment] {
        let candidates = attachmentsForForwarding
        guard let source else {
            guard candidates.contains(where: { $0.gmailPartID != nil }) else { return candidates }
            let groups = Dictionary(grouping: candidates, by: \.verifiedGmailPartID)
            var excluded = Set<NSManagedObjectID>()
            var position: [NSManagedObjectID: Int] = [:]
            for (id, rows) in groups where id != nil {
                guard let preferred = ForwardAttachmentRecovery.preferredCopy(in: rows) else { continue }
                position[preferred.objectID] = rows.compactMap { $0.gmailPartOrdinal?.intValue }.min()
                for row in rows where row !== preferred { excluded.insert(row.objectID) }
            }
            // Unknown rows retain their deterministic storage-ID order after the known parts.
            return candidates.filter { !excluded.contains($0.objectID) }.sorted {
                position[$0.objectID, default: .max] < position[$1.objectID, default: .max]
            }
        }
        guard !candidates.isEmpty else { return [] }
        let partsByID = Dictionary(uniqueKeysWithValues: source.parts.map { ($0.attachmentID, $0) })
        let partsByMIMEID = Dictionary(uniqueKeysWithValues: source.parts.map { ($0.partID, $0) })
        let byMetadata = Dictionary(grouping: source.parts.filter { !$0.attachmentID.hasPrefix("local_") }, by: \.metadata)
        var rowsByPart: [String: [Attachment]] = [:]
        var ambiguous: [Attachment] = []
        for row in candidates {
            if let proven = row.verifiedGmailPartID {
                if let part = partsByMIMEID[proven], part.metadata == GmailAttachmentSource.Metadata(row) {
                    rowsByPart[proven, default: []].append(row)
                } else {
                    ambiguous.append(row)
                }
            } else if let id = row.id, let part = partsByID[id] {
                rowsByPart[part.partID, default: []].append(row)
            } else {
                ambiguous.append(row)
            }
        }
        let ordered: [Attachment] = source.parts.compactMap { part in
            guard let rows = rowsByPart[part.partID] else { return nil }
            return ForwardAttachmentRecovery.preferredCopy(in: rows, currentToken: part.attachmentID)
        }
        guard !ambiguous.isEmpty else { return ordered }
        // When every source part is present, an unproven preview contributes
        // no original to the draft. Its row and thumbnail stay in the cache.
        let complete = Set(byMetadata.compactMap { metadata, parts in
            parts.allSatisfy { part in
                rowsByPart[part.partID]?.contains { row in
                    (row.gmailPartID == part.partID || row.id == part.attachmentID) && row.readableLocalURLValue != nil &&
                        !ForwardAttachmentDownloadPolicy.needsDownload(row)
                } == true
            } ? metadata : nil
        })
        return ordered + ambiguous.filter { row in
            if row.isLocalAttachment || !complete.contains(GmailAttachmentSource.Metadata(row)) { return true }
            guard let original = AttachmentPaths.fullURL(for: row.localURL) else { return false }
            return FileManager.default.fileExists(atPath: original.path)
        }
    }

    /// Type-safe accessor for bodyText (alias for consistency)
    var bodyTextValue: String? {
        bodyText
    }

    /// Type-safe accessor for chatPreviewText (alias for consistency)
    var chatPreviewTextValue: String? {
        chatPreviewText
    }

    /// Type-safe accessor for senderName (alias for consistency)
    var senderNameValue: String? {
        senderName
    }

    /// Type-safe accessor for senderEmail (alias for consistency)
    var senderEmailValue: String? {
        senderEmail
    }

    /// Type-safe accessor for messageId (alias for consistency)
    var messageIdValue: String? {
        messageId
    }

    /// Type-safe accessor for references (alias for consistency)
    var referencesValue: String? {
        references
    }

    /// Type-safe accessor for localModifiedAt (alias for consistency)
    var localModifiedAtValue: Date? {
        localModifiedAt
    }

    var timestamp: Date {
        get { internalDate }
        set { internalDate = newValue }
    }

    /// Checks if the message is a forwarded email by looking for forward indicators in the subject
    var isForwardedEmail: Bool {
        MessagePreviewText.isForwardedSubject(subject)
    }

    /// Chooses how aggressively to clean HTML before rendering in previews/full views.
    /// Sent, forwarded, and newsletter messages keep original structure by default.
    var htmlDisplayCleanupMode: HTMLContentCleanupMode {
        if isFromMe || isForwardedEmail || isNewsletter {
            return .none
        }
        return .quotedAndSignature
    }

    /// Preferred one-line preview for conversation list rows.
    /// Forwarded messages use subject-based preview for better readability.
    var conversationPreviewText: String? {
        MessagePreviewText.conversationPreview(
            isForwarded: isForwardedEmail,
            isNewsletter: isNewsletter,
            subject: subject,
            cleanedSnippet: cleanedSnippet,
            chatPreviewText: chatPreviewText,
            snippet: snippet
        )
    }

    var forwardedDisplaySubject: String? {
        guard isForwardedEmail,
              let subject = subject?.trimmingCharacters(in: .whitespacesAndNewlines),
              !subject.isEmpty else {
            return nil
        }

        return normalizedForwardSubject(from: subject)
    }

    /// A store-scoped memo of the exact summary the bubble loader recomputes. A received
    /// row only reads it; page warming and the loader fill it away from the main actor.
    func forwardedRowSummary(computeOnMiss: Bool, memo: ForwardSummaryMemo = .current,
                             environment: ForwardDateDetectionEnvironment? = nil) -> ForwardedMessageDisplayContent? {
        memo.value(objectID: objectID, isForwardedEmail: isForwardedEmail, isFromMe: isFromMe,
            chatPreviewText: chatPreviewText, bodyText: bodyText, cleanedSnippet: cleanedSnippet,
            snippet: snippet, computeOnMiss: computeOnMiss, environment: environment)
    }

    private func normalizedForwardSubject(from subject: String) -> String {
        MessagePreviewText.normalizedForwardSubject(from: subject)
    }
}
