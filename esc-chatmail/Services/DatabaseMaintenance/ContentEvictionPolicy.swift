import CoreData
import Foundation

/// What the content eviction pass may remove, as store predicates and as the rules it asks in
/// memory of what a fetch returned (`ContentEvictionPass`; scalability review step 12, Kevin's
/// rule: mail not opened for 90 days).
///
/// The pass removes two kinds of file, and only where the chat routes and draws the message at
/// mount exactly as it did with the file:
/// - the original of a received image whose preview was made from it at a smaller size, or of a
///   received PDF, whose preview is its first page. The views draw those from the preview, which
///   stays; an image of 1,600 px or less is its own preview (a clone of the original's file, or
///   for a download before 2026-11-28 a copy of its bytes), so removing the original would free
///   nothing or leave nothing to draw, and a transparent logo's view reads its original
///   (`ImageProcessor.thumbnailFlattensTransparency`). A video's card draws its frame from the
///   original, and a document's card its icon, so neither is a candidate.
/// - the HTML body of a received message whose bubble does not read it at mount: a stored
///   `chatPreviewText` and a verdict known under the current epoch (`RichContentVerdict`). A
///   row with no stored preview goes through the bubble's compatibility path, whose recovery
///   gate opens only where `bodyText` is blank too, so it would show its plain text and fetch
///   nothing; a row whose verdict is unknown would publish "not rich" with no body to classify.
///   A text bubble is drawn from its stored preview, and its HTML analysis is the same without
///   the body wherever `bubbleReadsTheBody` says no. A card is not: a rich or a received
///   forwarded card still reads the body when it is shown, fetching it from Gmail again
///   (`EmailPreviewPipeline`, through the content loader's recovery), and offline it falls back
///   to a card built from `bodyText`. That is accepted (the design's third decision): the row
///   is a card at mount as before, and a card shown is opened, which stamps it as viewed.
///
/// `lastViewedAt` is named here and in the pass's re-check, inside fetch predicates only:
/// its writer's batch update reaches no context (`MessageLastViewedStampWrite`), so a
/// context's copy is stale and nothing may read it off an object.
enum ContentEvictionPolicy {
    /// How long a message must go unopened, and unreceived, before its files are removed.
    static let unviewedAge: TimeInterval = 90 * 86_400

    /// How long after the pass first ran on this device it removes nothing at all. A nil
    /// `lastViewedAt` cannot say whether mail from before the writer was opened, so the pass
    /// waits until the writer has been running for the whole of `unviewedAge` before a nil
    /// stamp counts as "not opened" (`ContentEvictionGraceAnchor`).
    static let graceInterval: TimeInterval = unviewedAge

    /// Rows read, and files removed, per turn: each chunk's unlinks are one turn under a lock
    /// every body or attachment read takes too.
    static let chunkSize = 100

    /// How long each of the two passes may run in one 6-hour maintenance, on a monotonic
    /// clock. A first backlog clears over several runs, which is what keeps one run's
    /// exclusive hold of the store short: pending actions and the next sync wait behind it.
    static let passDurationBudget: Duration = .seconds(1)

    /// The newest a message's `localModifiedAt` may be for the pass to touch it, as for the
    /// history recovery repair. A marker dated ahead of now (a clock that was ahead) is newer
    /// and keeps the row too: the safe side.
    static let localModificationShield: TimeInterval = SyncConfig.maxLocalModificationAge

    /// A preview is the original's own bytes for an image of at most this many pixels on its
    /// longer side (`ImageProcessor.imageThumbnailPlan`).
    static let largestImageWhosePreviewIsTheOriginal = Int(ImageProcessor.maxThumbnailDimension)

    static func cutoff(now: Date) -> Date {
        now.addingTimeInterval(-unviewedAge)
    }

    /// The two stored verdict values that read as known under `epoch`, built from the
    /// verdict's own encoding so that an epoch bump moves them with it.
    static func knownVerdictValues(epoch: Int16 = CacheVersioning.richContentVerdictEpoch) -> [Int16] {
        [
            RichContentVerdict.notRich.storedValue(epoch: epoch),
            RichContentVerdict.rich.storedValue(epoch: epoch)
        ]
    }

    // MARK: - Age

    /// The age rule on a Message, for the candidate fetch and the re-check before an unlink.
    /// `keyPathPrefix` is "" on Message and "message." on Attachment.
    static func agePredicate(cutoff: Date, keyPathPrefix: String = "") -> NSPredicate {
        NSPredicate(
            format: "%K < %@ AND (%K == nil OR %K < %@)",
            "\(keyPathPrefix)internalDate", cutoff as NSDate,
            "\(keyPathPrefix)lastViewedAt", "\(keyPathPrefix)lastViewedAt", cutoff as NSDate
        )
    }

    // MARK: - Bodies

    /// The bodies the pass may remove, oldest first in the fetch, from `startingAt` on
    /// (`ContentEvictionCursor`), less what `excluding` names.
    static func bodyCandidatePredicate(
        cutoff: Date,
        now: Date,
        startingAt: Date? = nil,
        excluding exclusions: ContentEvictionExclusions,
        skipping skipped: Set<NSManagedObjectID>
    ) -> NSPredicate {
        var terms: [NSPredicate] = [
            agePredicate(cutoff: cutoff),
            NSPredicate(format: "bodyEvicted == NO"),
            NSPredicate(format: "bodyStorageURI != nil"),
            NSPredicate(format: "isFromMe == NO"),
            NSPredicate(format: "chatPreviewText != nil AND chatPreviewText != %@", ""),
            NSPredicate(format: "richContentVerdict IN %@", knownVerdictValues()),
            localModificationPredicate(now: now, keyPathPrefix: "")
        ]
        if let startingAt {
            terms.append(NSPredicate(format: "internalDate >= %@", startingAt as NSDate))
        }
        terms.append(contentsOf: exclusionPredicates(exclusions, skipped: skipped, messageKeyPathPrefix: ""))
        return NSCompoundPredicate(andPredicateWithSubpredicates: terms)
    }

    /// The re-check made just before a chunk's unlinks: the rows still eligible by age and
    /// still holding their body, so a stamp written since the fetch keeps its file.
    static func bodyRecheckPredicate(cutoff: Date, objectIDs: [NSManagedObjectID]) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "SELF IN %@", objectIDs),
            agePredicate(cutoff: cutoff),
            NSPredicate(format: "bodyEvicted == NO")
        ])
    }

    /// Whether a received message's bubble reads its body beyond the stored preview, so that
    /// removing the body would change the bubble for good. Its HTML analysis
    /// (`MessageBubbleHTMLAnalysisBuilder`) reads the body file, comes back empty once the file
    /// is gone, and nothing on the stored-preview branch fetches the body again. That analysis
    /// reaches the bubble in two ways only: through attachments with a Content-ID (which inline
    /// images it hides as a signature or as referenced in the HTML, `AttachmentDisplayFilter`,
    /// and which it draws small, `InlineImagePresentationPolicy`: an inline image of 900 px or
    /// less is drawn compact, not standard, once the analysis is empty), and through the
    /// calendar-invite card (`supportsCalendarInvitePreviewCard`, which needs
    /// `isLikelyCalendarInvite`: with the body gone the card is not drawn and its `.ics` shows
    /// as an attachment). A message with neither draws its stored preview the same without its
    /// body. Asked of the fetched candidates in memory: neither has a store predicate, the
    /// invite signals being read from the text. The invite term is
    /// `mayBeLikelyCalendarInvite`, a superset of `isLikelyCalendarInvite` with no date pattern
    /// and no reservation parse, the cheaper question inside the exclusive run: the date pattern
    /// was quadratic in the sender's text when the pass was written (55 s on one body of 50,000
    /// characters), it is linear now (`CalendarInviteSignals.containsDateTimeSignal`), and the
    /// reservation parse has not been measured on hostile text.
    static func bubbleReadsTheBody(of message: Message) -> Bool {
        message.attachmentsArray.contains { EmailDocument.normalizedContentID($0.contentId) != nil }
            || message.mayBeLikelyCalendarInvite
    }

    /// Whether a stored preview fetched as a candidate has something to show. The store
    /// predicate leaves out nil and "" only.
    static func hasMeaningfulPreview(_ preview: String?) -> Bool {
        guard let preview else { return false }
        return !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Attachment originals

    /// The originals the pass may remove, oldest message first in the fetch, from `startingAt`
    /// on (`ContentEvictionCursor`), less what `excluding` names.
    static func attachmentCandidatePredicate(
        cutoff: Date,
        now: Date,
        startingAt: Date? = nil,
        excluding exclusions: ContentEvictionExclusions,
        skipping skipped: Set<NSManagedObjectID>
    ) -> NSPredicate {
        let largest = largestImageWhosePreviewIsTheOriginal
        var terms: [NSPredicate] = [
            agePredicate(cutoff: cutoff, keyPathPrefix: "message."),
            NSPredicate(format: "message.isFromMe == NO"),
            NSPredicate(format: "originalEvicted == NO"),
            NSPredicate(format: "stateRaw == %@", Attachment.State.downloaded.rawValue),
            NSPredicate(format: "localURL BEGINSWITH %@", AttachmentPaths.redownloadableOriginalPathPrefix),
            // A synthesized inline part (`local_inline_`, stored under a message-scoped `remote_`
            // name) comes back only by fetching its whole message, and that recovery marks a
            // fetch that failed `.failed`, which would turn the photo the chat drew into a failed
            // card: never removed. Every other `local_` ID is the user's own file, which the path
            // terms refuse already.
            NSPredicate(format: "NOT (id BEGINSWITH %@)", "local_"),
            NSPredicate(format: "previewURL != nil"),
            NSPredicate(
                format: "(mimeType BEGINSWITH %@ AND (width > %d OR height > %d)) OR mimeType == %@",
                "image/", largest, largest, "application/pdf"
            ),
            localModificationPredicate(now: now, keyPathPrefix: "message.")
        ]
        if let startingAt {
            terms.append(NSPredicate(format: "message.internalDate >= %@", startingAt as NSDate))
        }
        terms.append(contentsOf: exclusionPredicates(exclusions, skipped: skipped, messageKeyPathPrefix: "message."))
        return NSCompoundPredicate(andPredicateWithSubpredicates: terms)
    }

    /// The re-check made just before a chunk's unlinks, on Attachment.
    static func attachmentRecheckPredicate(cutoff: Date, objectIDs: [NSManagedObjectID]) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "SELF IN %@", objectIDs),
            agePredicate(cutoff: cutoff, keyPathPrefix: "message."),
            NSPredicate(format: "originalEvicted == NO"),
            NSPredicate(format: "stateRaw == %@", Attachment.State.downloaded.rawValue)
        ])
    }

    /// What the store predicate cannot ask of a fetched attachment: whether its view reads the
    /// original even though a preview exists (a transparent logo), whether the original's path
    /// passes `AttachmentPaths.isRedownloadable` itself, which the predicate's prefix only
    /// approximates from the narrow side, and whether both paths carry the message-scoped
    /// identity: a legacy ID-only path is one the views already download again
    /// (`Attachment.needsRedownload`), and its preview is no preview they would draw.
    static func admitsAttachment(
        originalPath: String,
        previewPath: String,
        messageId: String,
        attachmentId: String,
        width: Int16,
        height: Int16,
        mimeType: String
    ) -> Bool {
        guard AttachmentPaths.isRedownloadable(originalPath),
              AttachmentPaths.usesRemoteIdentity(originalPath, messageId: messageId, attachmentId: attachmentId),
              AttachmentPaths.usesRemoteIdentity(previewPath, messageId: messageId, attachmentId: attachmentId) else {
            return false
        }
        return !ImageProcessor.thumbnailFlattensTransparency(
            pixelWidth: CGFloat(width),
            pixelHeight: CGFloat(height),
            mimeType: mimeType
        )
    }

    // MARK: - Shared terms

    private static func localModificationPredicate(now: Date, keyPathPrefix: String) -> NSPredicate {
        NSPredicate(
            format: "%K == nil OR %K < %@",
            "\(keyPathPrefix)localModifiedAt", "\(keyPathPrefix)localModifiedAt",
            now.addingTimeInterval(-localModificationShield) as NSDate
        )
    }

    private static func exclusionPredicates(
        _ exclusions: ContentEvictionExclusions,
        skipped: Set<NSManagedObjectID>,
        messageKeyPathPrefix: String
    ) -> [NSPredicate] {
        var terms: [NSPredicate] = []
        if !exclusions.conversationObjectIDs.isEmpty {
            terms.append(NSPredicate(
                format: "NOT (%K IN %@)",
                "\(messageKeyPathPrefix)conversation", Array(exclusions.conversationObjectIDs)
            ))
        }
        if !exclusions.messageIDs.isEmpty {
            terms.append(NSPredicate(
                format: "NOT (%K IN %@)",
                "\(messageKeyPathPrefix)id", Array(exclusions.messageIDs)
            ))
        }
        if !skipped.isEmpty {
            terms.append(NSPredicate(format: "NOT (SELF IN %@)", Array(skipped)))
        }
        return terms
    }
}
