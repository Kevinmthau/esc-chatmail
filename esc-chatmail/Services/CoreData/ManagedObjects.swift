import Foundation
import CoreData

@objc(Account)
public class Account: NSManagedObject {
}

@objc(Attachment)
public class Attachment: NSManagedObject, Identifiable {
}

@objc(Person)  
public class Person: NSManagedObject, Identifiable {
}

@objc(ChatReplyDraft)
public class ChatReplyDraft: NSManagedObject {
    @NSManaged public var conversationId: UUID
    @NSManaged public var data: Data?
    @NSManaged public var attachments: Set<Attachment>?
}

/// The one unsent compose sheet's draft: a New Message, a new email or a Forward
/// (`ComposeDraftStore`; architecture review 2026-11, outbound-and-actions#5). Its
/// attachments are owned through `Attachment.composeDraft`.
///
/// Named to sort after every other entity: Core Data numbers entities by name, and an
/// entity named before others renumbers them, which renames the label join table
/// (`Z_7MESSAGES`) and has the migration rebuild it, every row copied.
@objc(UnsentComposeDraft)
public class UnsentComposeDraft: NSManagedObject {
    @NSManaged public var id: UUID
    @NSManaged public var data: Data?
    /// The forwarded email a Forward draft shows (`StoredComposeDraft.Forward`), apart from
    /// `data` because it is fixed for the sheet's life and written once (`ComposeDraftStore`).
    @NSManaged public var forwardData: Data?
    @NSManaged public var updatedAt: Date?
    @NSManaged public var attachments: Set<Attachment>?
}

@objc(Conversation)
public class Conversation: NSManagedObject, Identifiable {
}

@objc(ConversationParticipant)
public class ConversationParticipant: NSManagedObject, Identifiable {
}

@objc(Message)
public class Message: NSManagedObject, Identifiable {
}

@objc(MessageParticipant)
public class MessageParticipant: NSManagedObject, Identifiable {
}

@objc(Label)
public class Label: NSManagedObject, Identifiable {
}

@objc(PendingAction)
public class PendingAction: NSManagedObject, Identifiable {
}

@objc(OutboundSendMutationRecord)
public class OutboundSendMutationRecord: NSManagedObject, Identifiable {
}

@objc(AbandonedSyncMessage)
public class AbandonedSyncMessage: NSManagedObject, Identifiable {
}

@objc(SyncCheckpoint)
public class SyncCheckpoint: NSManagedObject, Identifiable {
}

extension Attachment {
    @NSManaged public var replyDraft: ChatReplyDraft?
    @NSManaged public var composeDraft: UnsentComposeDraft?

    /// `CaseIterable` for the diagnostics snapshot's counts (`MailboxHealthSnapshotReader`).
    enum State: String, CaseIterable {
        case queued = "queued"
        case uploading = "uploading"
        case uploaded = "uploaded"
        case failed = "failed"
        case downloaded = "downloaded"
    }

    var state: State {
        get { State(rawValue: stateRaw) ?? .queued }
        set { stateRaw = newValue.rawValue }
    }

    var isImage: Bool {
        mimeType.starts(with: "image/")
    }

    var isVideo: Bool {
        mimeType.starts(with: "video/")
    }

    var isPDF: Bool {
        mimeType == "application/pdf"
    }

    var isDownloaded: Bool {
        state == .downloaded || state == .uploaded
    }

    var isReady: Bool {
        state == .downloaded || state == .uploaded
    }
}

extension PendingAction {
    enum ActionType: String {
        case markRead = "markRead"
        case markUnread = "markUnread"
        case archive = "archive"
        case archiveConversation = "archiveConversation"
        case star = "star"
        case unstar = "unstar"
        case reportSpam = "reportSpam"
    }

    /// `CaseIterable` for the diagnostics snapshot's counts (`MailboxHealthSnapshotReader`).
    enum Status: String, CaseIterable {
        case pending = "pending"
        case processing = "processing"
        case failed = "failed"
        case completed = "completed"
        case abandoned = "abandoned"
    }

    var actionTypeEnum: ActionType? {
        get { ActionType(rawValue: actionType) }
        set { actionType = newValue?.rawValue ?? "" }
    }

    var statusEnum: Status {
        get { Status(rawValue: status) ?? .pending }
        set { status = newValue.rawValue }
    }
}

extension OutboundSendMutationRecord {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<OutboundSendMutationRecord> {
        NSFetchRequest<OutboundSendMutationRecord>(entityName: "OutboundSendMutationRecord")
    }

    /// When the send crossed the transmission barrier (`recordRemoteSendAdmission`),
    /// read only by the "Delivery unknown" probe (`DeliveryUnknownProbePolicy`).
    /// Nil on every record admitted before model 7, which the probe never
    /// resolves: the oldest of them carried another Message-ID in their MIME, so
    /// a search for the deterministic one proves nothing about them, and nothing
    /// else tells them apart.
    @NSManaged public var admittedAt: Date?
    @NSManaged public var archivedAt: Date?
    @NSManaged public var conversationId: UUID?
    @NSManaged public var conversationURI: String?
    @NSManaged public var createdAt: Date
    /// When the probe last asked about this send without resolving it (found
    /// but not consumed by its echo, or no verdict); it waits
    /// `DeliveryUnknownProbePolicy.reprobeInterval` before asking again.
    @NSManaged public var deliveryProbedAt: Date?
    @NSManaged public var displayName: String?
    @NSManaged public var hidden: Bool
    @NSManaged public var id: String
    @NSManaged public var lastMessageDate: Date?
    @NSManaged public var newlyInsertedConversation: Bool
    @NSManaged public var remoteCommittedMessageId: String?
    @NSManaged public var remoteCommittedThreadId: String?
    @NSManaged public var replyEnvelopeData: Data?
    @NSManaged public var failureReason: String?
    @NSManaged public var snippet: String?
}

extension Message {
    /// Puts the message in `value`'s label. A system label (`SystemLabel`)
    /// is never joined: one the store keeps sets its flag, and any other
    /// (UNREAD, which is `isUnread`, IMPORTANT, the categories) changes
    /// nothing, so no path can put a system label on the relationship, whose
    /// inverse is mailbox-sized for those labels.
    func addToLabels(_ value: Label) {
        if let systemLabel = SystemLabel(rawValue: value.id) {
            setSystemLabel(systemLabel, present: true)
            return
        }
        guard !SystemLabel.isReserved(value.id) else { return }
        let items = self.mutableSetValue(forKey: "labels")
        items.add(value)
    }

    /// Takes the message out of `value`'s label, by the same rule as
    /// `addToLabels(_:)`.
    func removeFromLabels(_ value: Label) {
        if let systemLabel = SystemLabel(rawValue: value.id) {
            setSystemLabel(systemLabel, present: false)
            return
        }
        guard !SystemLabel.isReserved(value.id) else { return }
        let items = self.mutableSetValue(forKey: "labels")
        items.remove(value)
    }
    
    func addToAttachments(_ value: Attachment) {
        let items = self.mutableSetValue(forKey: "attachments")
        items.add(value)
    }
    
    func removeFromAttachments(_ value: Attachment) {
        let items = self.mutableSetValue(forKey: "attachments")
        items.remove(value)
    }
}
