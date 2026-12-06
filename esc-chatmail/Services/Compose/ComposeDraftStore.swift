import CoreData
import Foundation

/// What a compose sheet holds of the user's, as its stored draft (`UnsentComposeDraft.data`;
/// architecture review 2026-11, outbound-and-actions#5). A New Message, a new email or a
/// Forward held its recipients, subject, text and attachments in memory alone, so a process
/// kill, a crash or a Mac quit with the sheet open lost them.
///
/// The attachments are not in it: they are `Attachment` rows the draft owns
/// (`Attachment.composeDraft`), so the daily row sweep and the orphan file sweep keep them. Nor
/// is the forwarded email (`forward`), which is fixed for the sheet's life and can be a whole
/// HTML body: it is stored apart (`UnsentComposeDraft.forwardData`) and encoded once a row,
/// where `data` is encoded again at each save.
struct StoredComposeDraft: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case newMessage
        case newEmail
        case forward
    }

    struct Recipient: Codable, Equatable, Sendable {
        let email: String
        let displayName: String?
    }

    /// What a Forward sheet shows of the email it forwards, which it cannot read again: the
    /// message may be gone by the time the draft is opened.
    struct Forward: Codable, Equatable, Sendable {
        let plainTextBody: String
        let htmlBody: String?
        /// The Not-sent forward this one replaces at admission (`ComposeForwardModeContext`).
        let recoveredMessageID: String?
        /// False when `plainTextBody`'s note is a snippet standing in for a missing body.
        /// Absent on a draft written before the flag. `var` so a missing key decodes as nil:
        /// a `let` with a default is not decoded.
        var plainTextBodyIsComplete: Bool? = nil
    }

    static let currentVersion = 1

    let version: Int
    let kind: Kind
    let recipients: [Recipient]
    /// A recipient half typed.
    let recipientInput: String
    let subject: String
    let body: String
    /// Not in `data` (`CodingKeys`): see the type's comment.
    var forward: Forward?

    private enum CodingKeys: String, CodingKey {
        case version, kind, recipients, recipientInput, subject, body
    }

    init(
        kind: Kind,
        recipients: [Recipient],
        recipientInput: String,
        subject: String,
        body: String,
        forward: Forward?
    ) {
        self.version = Self.currentVersion
        self.kind = kind
        self.recipients = recipients
        self.recipientInput = recipientInput
        self.subject = subject
        self.body = body
        self.forward = forward
    }
}

/// A compose sheet's draft as a send takes it over (`OutboundMessageRequest`): the send's
/// optimistic save deletes the stored row in its own transaction, and a rollback to the
/// composer puts it back in the rollback's save (`GmailSendService`), so a crash leaves a
/// draft or a send, never both and never neither.
struct ComposeDraftHandOff: Sendable {
    let draftID: UUID
    let snapshot: StoredComposeDraft
}

/// The stored draft a launch re-opens (`ComposeDraftRestorePolicy`).
struct RestoredComposeDraft: Identifiable {
    let draftID: UUID
    let snapshot: StoredComposeDraft
    let attachments: [Attachment]

    var id: UUID { draftID }
}

/// The one stored compose draft (`UnsentComposeDraft`): iOS and the Mac each show one compose
/// sheet at a time, so a store holds at most one row, and a sheet's save replaces any other.
///
/// Every write runs inside the cleanup-sensitive gate, on the context the optimistic send saves
/// (the view context), because the send deletes the row in its own transaction and a rollback
/// writes it back in its own; the view model owns the gate and the guards
/// (`ComposeViewModel`), as `ChatViewModel` does for reply drafts. The row is account data
/// (`AuthSession.accountScopedEntityNames`), so a store reset for another account removes it.
@MainActor
struct ComposeDraftStore {
    let context: NSManagedObjectContext

    /// Every stored draft, the most recently written first.
    func fetchAll() throws -> [UnsentComposeDraft] {
        let request = NSFetchRequest<UnsentComposeDraft>(entityName: "UnsentComposeDraft")
        request.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]
        return try context.fetch(request)
    }

    func fetch(draftID: UUID) throws -> UnsentComposeDraft? {
        let request = NSFetchRequest<UnsentComposeDraft>(entityName: "UnsentComposeDraft")
        request.predicate = NSPredicate(format: "id == %@", draftID as CVarArg)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    /// The draft to open again: the most recent one that decodes, with the attachments it
    /// owns that no message has taken.
    func loadNewest() throws -> RestoredComposeDraft? {
        for record in try fetchAll() {
            guard let data = record.data,
                  var snapshot = try? JSONDecoder().decode(StoredComposeDraft.self, from: data),
                  snapshot.version == StoredComposeDraft.currentVersion else {
                continue
            }
            if snapshot.kind == .forward {
                guard let forwardData = record.forwardData,
                      let forward = try? JSONDecoder().decode(StoredComposeDraft.Forward.self, from: forwardData) else {
                    continue
                }
                snapshot.forward = forward
            }
            let attachments = Array(record.attachments ?? [])
                .filter { !$0.isDeleted && $0.message == nil }
                .sorted { ($0.id ?? "") < ($1.id ?? "") }
            return RestoredComposeDraft(draftID: record.id, snapshot: snapshot, attachments: attachments)
        }
        return nil
    }

    /// Writes this sheet's draft and removes any other: the newer sheet's is the one kept.
    func save(
        _ snapshot: StoredComposeDraft,
        attachments: [Attachment],
        draftID: UUID,
        persist: Bool = true
    ) throws {
        try write(snapshot, attachments: attachments, draftID: draftID)
        for other in try fetchAll() where other.id != draftID {
            context.delete(other)
        }
        if persist, context.hasChanges { try context.save() }
    }

    /// Called inside the optimistic send's transaction, after the message has adopted the
    /// attachments: they are taken off the row first, so its cascade cannot delete them.
    func remove(draftID: UUID) throws {
        guard let record = try fetch(draftID: draftID) else { return }
        record.attachments = []
        context.delete(record)
    }

    /// Writes a draft back without saving: a rollback to the composer does it in its own
    /// save, with the attachments the rollback took back from the message.
    func insert(_ handOff: ComposeDraftHandOff, attachments: [Attachment]) throws {
        try write(handOff.snapshot, attachments: attachments, draftID: handOff.draftID)
    }

    /// Removes the sheet's draft row and saves. Its attachments are the composer's to delete
    /// (`ComposeAttachmentManager.clear`); taken off the row first, so a message that owns one
    /// keeps it. Changes the context already held are saved first, so that a removal whose save
    /// fails is rolled back alone: the row and its attachments' ownership come back in memory,
    /// and the clear that follows spares them, where left detached it unlinked files the store
    /// still named.
    func discard(draftID: UUID) throws {
        if context.hasChanges { try context.save() }
        do {
            try remove(draftID: draftID)
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }

    private func write(_ snapshot: StoredComposeDraft, attachments: [Attachment], draftID: UUID) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(snapshot)
        let record = try fetch(draftID: draftID) ?? UnsentComposeDraft(context: context)
        if record.isInserted || record.id != draftID { record.id = draftID }
        if record.data != data {
            record.data = data
            record.updatedAt = Date()
        }
        // The forwarded email does not change while the sheet is open: written when the row
        // has none, never encoded or compared again (a whole HTML body, on the main actor).
        if let forward = snapshot.forward, record.forwardData == nil {
            record.forwardData = try encoder.encode(forward)
            record.updatedAt = Date()
        }
        let owned = Set(attachments.filter { !$0.isDeleted && $0.message == nil && $0.managedObjectContext === context })
        if record.attachments ?? [] != owned {
            record.attachments = owned
            record.updatedAt = Date()
        }
    }
}

/// Whether the mailbox re-opens the stored compose draft (architecture review 2026-11,
/// outbound-and-actions#5). One definition, so that offering the draft in place of opening
/// it is a change here: at the first appearance of a mailbox (its list or the Mac's window
/// content) with the mailbox on screen (an authenticated, published session; a held account
/// has no mailbox), and never over another sheet.
enum ComposeDraftRestorePolicy {
    static func reopensStoredDraft(
        hasStoredDraft: Bool,
        mailboxAlreadyAsked: Bool,
        canAccessMailbox: Bool,
        hasSheetUp: Bool
    ) -> Bool {
        hasStoredDraft && !mailboxAlreadyAsked && canAccessMailbox && !hasSheetUp
    }
}

/// The once-a-mailbox half of `ComposeDraftRestorePolicy`, and the sheet the quit flushes
/// (`MacAppDelegate`): iOS and the Mac show one compose sheet at a time.
@MainActor
final class ComposeSheetDirectory {
    static let shared = ComposeSheetDirectory()

    /// The mailbox mounts that have had their one ask (`draftToReopen`).
    private var askedMailboxMounts: Set<UUID> = []
    /// Set once the app has begun quitting (the Mac's `applicationShouldTerminate`). A sheet
    /// SwiftUI takes down as the app quits is not one the user discarded, so its draft stays.
    private(set) var isTerminating = false
    /// The compose sheet on screen, if any.
    weak var presented: ComposeViewModel?

    /// The stored draft to open now, or nil. A mailbox mount (a `@State` identifier of the iOS
    /// list or the Mac's mailbox, made new when the view is mounted again, as after a sign-in)
    /// asks at each appearance, and only its first appearance with the mailbox on screen can
    /// open anything: that one uses the mount's ask whatever it finds. The iOS list appears
    /// again whenever a chat is popped, and a draft a swipe-away or a teardown kept in this
    /// mount, or an empty store at its first appearance, must not have a later appearance
    /// open the sheet over the list unasked. The kept draft waits for the next mount, or for
    /// the next launch.
    func draftToReopen(
        forMailboxMount mountID: UUID,
        in context: NSManagedObjectContext,
        canAccessMailbox: Bool,
        hasSheetUp: Bool
    ) -> RestoredComposeDraft? {
        let mailboxAlreadyAsked = askedMailboxMounts.contains(mountID)
        // Asked with the mailbox on screen: the ask is used, whatever follows.
        if canAccessMailbox {
            askedMailboxMounts.insert(mountID)
        }
        guard !mailboxAlreadyAsked, canAccessMailbox else { return nil }
        let stored: RestoredComposeDraft?
        do {
            stored = try ComposeDraftStore(context: context).loadNewest()
        } catch {
            Log.error("Could not read the stored compose draft", category: .message, error: error)
            return nil
        }
        guard ComposeDraftRestorePolicy.reopensStoredDraft(
            hasStoredDraft: stored != nil,
            mailboxAlreadyAsked: mailboxAlreadyAsked,
            canAccessMailbox: canAccessMailbox,
            hasSheetUp: hasSheetUp
        ) else {
            return nil
        }
        return stored
    }

    /// The app is quitting: the sheet on screen starts the save it still owes, and no
    /// teardown of the sheet from here on counts as a discard.
    func flushForTermination() {
        isTerminating = true
        presented?.saveDraftForTermination()
    }

    #if DEBUG
    /// Tests only: a fresh process's state.
    func resetForTesting() {
        askedMailboxMounts = []
        isTerminating = false
        presented = nil
    }
    #endif
}
