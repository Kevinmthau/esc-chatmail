import CoreData
import Foundation

/// The conversations and messages the content eviction pass leaves alone this chunk, whatever
/// their age, and the files it leaves alone because something holds them
/// (`ContentEvictionPass`).
///
/// Each is a place where a body or an original may be read again soon, or is read only from
/// this device:
/// - every conversation an `OutboundSendMutationRecord` names, in any state, and every message
///   it names: a reply in flight reads its quote's body when its MIME is built, and a Not-sent
///   row's content is what Edit and resend reads back;
/// - every conversation with a stored `ChatReplyDraft`: the draft keeps its reply target, and
///   its stored quote reads the quoted message's body file when the reply is sent
///   (`ReplyQuotedHTMLResolver`, `HTMLContentLoader.loadReplyQuotedOriginalHTML`);
/// - every message a live pending action still has to change
///   (`PendingActionTargets.liveTargetMessageIDs`);
/// - the open chat: every conversation with a composer on screen, a draft owner whose save is
///   still to come, or a reply send whose content has no durable owner yet
///   (`ChatReplyComposerDirectory.conversationsInUse`). That is the chat the Mac shows in its
///   chat column, which presents a composer as any chat does, and on iOS the chat on screen:
///   a forward or a reply started from it is covered while its sheet is over the chat. A full
///   screen Quick Look takes the chat off screen on iOS, so the files Quick Look shows are
///   named apart (`QuickLookBackupMark.shownRelativePaths`), with the messages whose
///   attachments are downloading (`AttachmentDownloader.downloadingMessageIDs`).
///
/// A read of any of them that fails throws, and the pass then removes nothing: a failed read is
/// never "nothing to leave alone".
struct ContentEvictionExclusions: Sendable {
    var conversationObjectIDs: Set<NSManagedObjectID> = []
    var messageIDs: Set<String> = []
    /// Relative paths of files the pass must not remove (Quick Look shows them).
    var heldFilePaths: Set<String> = []

    /// What only the main actor knows: the chats in use, the downloads in flight and the files
    /// Quick Look shows.
    struct OnScreen: Sendable {
        var conversationObjectIDs: Set<NSManagedObjectID> = []
        var downloadingMessageIDs: Set<String> = []
        var quickLookPaths: Set<String> = []

        /// The app's sources where nil (resolved here, not as default arguments: those are
        /// evaluated outside the main actor, where the `.shared` instances are not reachable);
        /// a test hands its own.
        @MainActor
        static func current(
            composers: ChatReplyComposerDirectory? = nil,
            downloader: AttachmentDownloader? = nil,
            quickLookPaths: (() -> Set<String>)? = nil
        ) -> OnScreen {
            OnScreen(
                conversationObjectIDs: (composers ?? .shared).conversationsInUse(),
                downloadingMessageIDs: (downloader ?? .shared).downloadingMessageIDs(),
                quickLookPaths: (quickLookPaths ?? QuickLookBackupMark.shownRelativePaths)()
            )
        }
    }

    /// Reads the store's exclusions and adds `onScreen`'s. Call inside `context`'s `perform`.
    static func read(
        in context: NSManagedObjectContext,
        onScreen: OnScreen
    ) throws -> ContentEvictionExclusions {
        var exclusions = ContentEvictionExclusions(
            conversationObjectIDs: Set(onScreen.conversationObjectIDs.filter { !$0.isTemporaryID }),
            messageIDs: onScreen.downloadingMessageIDs,
            heldFilePaths: onScreen.quickLookPaths
        )

        var conversationUUIDs = Set<UUID>()

        let records = NSFetchRequest<NSDictionary>(entityName: "OutboundSendMutationRecord")
        records.resultType = .dictionaryResultType
        records.propertiesToFetch = ["id", "conversationId", "conversationURI"]
            + OutboundSendRecordState.gmailMessageIDFetchProperties
        for row in try context.fetch(records) {
            if let id = row["id"] as? String { exclusions.messageIDs.insert(id) }
            // A committed send's Gmail ID. A marker names no message; until 2026-11-29 its
            // raw string was inserted here too, which matched no row and excluded nothing.
            if let id = OutboundSendRecordState.gmailMessageID(inFetchedRow: row) { exclusions.messageIDs.insert(id) }
            if let uuid = row["conversationId"] as? UUID { conversationUUIDs.insert(uuid) }
            if let uri = (row["conversationURI"] as? String).flatMap(URL.init(string:)),
               let objectID = context.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: uri) {
                exclusions.conversationObjectIDs.insert(objectID)
            }
        }

        let drafts = NSFetchRequest<NSDictionary>(entityName: "ChatReplyDraft")
        drafts.resultType = .dictionaryResultType
        drafts.propertiesToFetch = ["conversationId"]
        for row in try context.fetch(drafts) {
            if let uuid = row["conversationId"] as? UUID { conversationUUIDs.insert(uuid) }
        }

        if !conversationUUIDs.isEmpty {
            let conversations = NSFetchRequest<NSManagedObjectID>(entityName: "Conversation")
            conversations.resultType = .managedObjectIDResultType
            conversations.predicate = NSPredicate(format: "id IN %@", Array(conversationUUIDs))
            exclusions.conversationObjectIDs.formUnion(try context.fetch(conversations))
        }

        exclusions.messageIDs.formUnion(try PendingActionTargets.liveTargetMessageIDs(in: context))
        return exclusions
    }
}
