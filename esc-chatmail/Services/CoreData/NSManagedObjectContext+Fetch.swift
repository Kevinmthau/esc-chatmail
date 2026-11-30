import Foundation
import CoreData

// MARK: - Generic Fetch Helpers

extension NSManagedObjectContext {

    /// Fetches the first entity matching the predicate
    /// - Parameters:
    ///   - type: The NSManagedObject subclass to fetch
    ///   - predicate: Optional predicate to filter results
    ///   - sortDescriptors: Optional sort descriptors
    /// - Returns: The first matching entity, or nil if none found
    func fetchFirst<T: NSManagedObject>(
        _ type: T.Type,
        where predicate: NSPredicate? = nil,
        sortedBy sortDescriptors: [NSSortDescriptor]? = nil
    ) throws -> T? {
        let request = T.fetchRequest()
        request.predicate = predicate
        request.sortDescriptors = sortDescriptors
        request.fetchLimit = 1
        return try fetch(request).first as? T
    }

    /// Fetches all entities matching the predicate
    /// - Parameters:
    ///   - type: The NSManagedObject subclass to fetch
    ///   - predicate: Optional predicate to filter results
    ///   - sortDescriptors: Optional sort descriptors
    ///   - limit: Optional fetch limit
    /// - Returns: Array of matching entities
    func fetchAll<T: NSManagedObject>(
        _ type: T.Type,
        where predicate: NSPredicate? = nil,
        sortedBy sortDescriptors: [NSSortDescriptor]? = nil,
        limit: Int? = nil
    ) throws -> [T] {
        let request = T.fetchRequest()
        request.predicate = predicate
        request.sortDescriptors = sortDescriptors
        if let limit = limit {
            request.fetchLimit = limit
        }
        return try fetch(request) as? [T] ?? []
    }

    /// Counts entities matching the predicate
    /// - Parameters:
    ///   - type: The NSManagedObject subclass to count
    ///   - predicate: Optional predicate to filter
    /// - Returns: Count of matching entities
    func count<T: NSManagedObject>(
        _ type: T.Type,
        where predicate: NSPredicate? = nil
    ) throws -> Int {
        let request = T.fetchRequest()
        request.predicate = predicate
        return try count(for: request)
    }

    /// Checks if any entity matches the predicate
    /// - Parameters:
    ///   - type: The NSManagedObject subclass to check
    ///   - predicate: Optional predicate to filter
    /// - Returns: true if at least one entity matches
    func exists<T: NSManagedObject>(
        _ type: T.Type,
        where predicate: NSPredicate? = nil
    ) throws -> Bool {
        try count(type, where: predicate) > 0
    }

    /// Fetches dictionary results for lightweight queries
    /// - Parameters:
    ///   - type: The NSManagedObject subclass to query
    ///   - properties: Property names to fetch
    ///   - predicate: Optional predicate to filter
    ///   - sortDescriptors: Optional sort descriptors
    /// - Returns: Array of dictionaries with requested properties
    func fetchDictionary<T: NSManagedObject>(
        _ type: T.Type,
        properties: [String],
        where predicate: NSPredicate? = nil,
        sortedBy sortDescriptors: [NSSortDescriptor]? = nil
    ) throws -> [[String: Any]] {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: String(describing: type))
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = properties
        request.predicate = predicate
        request.sortDescriptors = sortDescriptors
        return try fetch(request) as? [[String: Any]] ?? []
    }
}

// MARK: - Entity-Specific Fetch Helpers

extension NSManagedObjectContext {

    // MARK: Message

    /// Fetches a Message by its Gmail ID
    func fetchMessage(byId id: String) throws -> Message? {
        try fetchFirst(Message.self, where: MessagePredicates.id(id))
    }

    /// Fetches multiple Messages by their Gmail IDs
    func fetchMessages(byIds ids: [String]) throws -> [Message] {
        guard !ids.isEmpty else { return [] }
        return try fetchAll(Message.self, where: MessagePredicates.ids(ids))
    }

    /// Fetches Messages for a conversation
    func fetchMessages(forConversation conversation: Conversation, sortedByDate ascending: Bool = true) throws -> [Message] {
        try fetchAll(
            Message.self,
            where: MessagePredicates.inConversation(conversation),
            sortedBy: [NSSortDescriptor(key: "internalDate", ascending: ascending)]
        )
    }

    // MARK: Conversation

    /// Fetches a Conversation by its UUID
    func fetchConversation(byId id: UUID) throws -> Conversation? {
        try fetchFirst(Conversation.self, where: ConversationPredicates.id(id))
    }

    /// Fetches a Conversation by its keyHash
    func fetchConversation(byKeyHash keyHash: String) throws -> Conversation? {
        try fetchFirst(Conversation.self, where: ConversationPredicates.keyHash(keyHash))
    }

    /// Fetches active (non-archived) Conversations by participantHash
    func fetchActiveConversation(byParticipantHash hash: String) throws -> Conversation? {
        try fetchFirst(Conversation.self, where: ConversationPredicates.activeWithParticipantHash(hash))
    }

    // MARK: Person

    /// Fetches a Person by email
    func fetchPerson(byEmail email: String) throws -> Person? {
        try fetchFirst(Person.self, where: PersonPredicates.email(email))
    }

    /// Fetches multiple Persons by emails
    func fetchPersons(byEmails emails: [String]) throws -> [Person] {
        guard !emails.isEmpty else { return [] }
        return try fetchAll(Person.self, where: PersonPredicates.emails(emails))
    }

    // MARK: Label

    /// Fetches a Label by its Gmail ID
    func fetchLabel(byId id: String) throws -> Label? {
        try fetchFirst(Label.self, where: LabelPredicates.id(id))
    }

    /// Fetches multiple Labels by their IDs
    func fetchLabels(byIds ids: [String]) throws -> [Label] {
        guard !ids.isEmpty else { return [] }
        return try fetchAll(Label.self, where: LabelPredicates.ids(ids))
    }

    // MARK: PendingAction

    /// Fetches pending actions ready for processing
    func fetchPendingActions(limit: Int? = nil) throws -> [PendingAction] {
        try fetchAll(
            PendingAction.self,
            where: PendingActionPredicates.pendingOrFailed,
            sortedBy: [NSSortDescriptor(key: "createdAt", ascending: true)],
            limit: limit
        )
    }

    /// Fetches the next pending action to process
    func fetchNextPendingAction(maxRetries: Int) throws -> PendingAction? {
        try fetchFirst(
            PendingAction.self,
            where: PendingActionPredicates.readyToProcess(maxRetries: maxRetries),
            sortedBy: [NSSortDescriptor(key: "createdAt", ascending: true)]
        )
    }

    // MARK: Account

    /// Fetches the first Account (typically there's only one)
    func fetchAccount() throws -> Account? {
        try fetchFirst(Account.self)
    }
}

// MARK: - Predicate Builders

/// Type-safe predicates for Message entity
enum MessagePredicates {
    static let chatExcludedLabelIDs = SystemLabel.chatExcluded.map(\.rawValue)

    /// Not in Drafts, Spam or Trash: flags since model 10 (`SystemLabel`).
    /// Until then a SUBQUERY over `labels`, because the SQLite store compiled
    /// `NONE labels.id IN %@` to a label join, which dropped messages with no
    /// labels at all and kept excluded ones that also carried an allowed label
    /// (SPAM + INBOX). In-memory stores (and so every unit test) evaluated
    /// `NONE` correctly, hiding the bug. The dropped messages included every
    /// just-sent reply: the optimistic row has no labels until its sync echo
    /// arrives, so the transcript could not publish or scroll to it, and the
    /// sent bubble appeared only with the echo, often under the keyboard. Flags
    /// carry none of that: a row with no labels holds NO in each.
    /// `MessagePredicatesSQLiteTests` pins the overloads against a real SQLite
    /// store.
    static let notInExcludedMailbox = NSCompoundPredicate(
        andPredicateWithSubpredicates: SystemLabel.chatExcluded.map { $0.predicate(present: false) }
    )

    static func id(_ id: String) -> NSPredicate {
        NSPredicate(format: "id == %@", id)
    }

    static func ids(_ ids: [String]) -> NSPredicate {
        NSPredicate(format: "id IN %@", ids)
    }

    static func inConversation(_ conversation: Conversation) -> NSPredicate {
        NSPredicate(format: "conversation == %@", conversation)
    }

    /// Messages shown in a chat transcript: everything in the conversation
    /// except drafts, spam and trash (`notInExcludedMailbox`).
    static func visibleInChat(conversation: Conversation) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "conversation == %@", conversation),
            notInExcludedMailbox
        ])
    }

    /// `visibleInChat(conversation:)` for a caller that holds the
    /// conversation's objectID and not the object, such as a page load on a
    /// background context. The ID must be permanent: a temporary ID names a
    /// conversation the store has no row for yet, so SQLite cannot find its
    /// messages by it. `visibleInChat(conversationId:)` is the form for those.
    static func visibleInChat(conversationObjectID: NSManagedObjectID) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "conversation == %@", conversationObjectID),
            notInExcludedMailbox
        ])
    }

    /// See `visibleInChat(conversation:)`. This form joins every message to
    /// its conversation to compare a UUID. Before model 8 no index covered
    /// that UUID, and on a store without SQLite statistics the join walked
    /// the whole message table (`docs/scalability-review.md`,
    /// `chat-transcript-uuid-join-offset-paging`); model 8's
    /// `byConversationIdIndex` lets SQLite find the conversation first, but
    /// which side it starts from is still its cost choice, and the objectID
    /// form needs no join at all.
    /// Use it only where the conversation has no permanent objectID yet.
    static func visibleInChat(conversationId: UUID) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "conversation.id == %@", conversationId as CVarArg),
            notInExcludedMailbox
        ])
    }

    /// The unread INBOX messages of one conversation, which is what opening a
    /// chat marks read and what the conversation's unread count counts.
    ///
    /// `isUnread != NO`, not `isUnread == YES`, was deliberate while model 7
    /// had the store-wide `byIsUnreadIndex`: with the equality SQLite drove
    /// the fetch from it, with or without statistics, visiting every unread
    /// message in the mailbox to find the few in this conversation
    /// (`docs/scalability-review.md`, `chat-open-unread-snapshot`). SQLite
    /// never drives a search from an inequality, so this spelling left it the
    /// conversation's own index. Model 8 drops that index and adds
    /// (conversation, isUnread), so either spelling is now driven by the
    /// conversation; this one stays because it is the one the plan tests have
    /// measured. `isUnread` is not optional, so the two select the same rows.
    /// `ScaleQueryPlanTests` pins the plan. INBOX is a flag since model 10
    /// (`SystemLabel`), so the fetch joins no label.
    static func unreadInInbox(conversationObjectID: NSManagedObjectID) -> NSPredicate {
        NSPredicate(
            format: "conversation == %@ AND isUnread != NO AND hasInboxLabel == YES",
            conversationObjectID
        )
    }

    /// The messages that carry a system label: its flag (`SystemLabel`).
    ///
    /// Takes the label's type, not an ID: an ID that is reserved and has no
    /// flag (UNREAD, IMPORTANT, CHAT, the categories) has no row and no join
    /// since model 10, so as `ANY labels.id == …` it would match nothing and
    /// raise nothing. UNREAD is `isUnread` (`unread`); the others are not
    /// stored. A user label's predicate is a join of its own, which nothing
    /// asks for yet.
    static func hasLabel(_ label: SystemLabel) -> NSPredicate {
        label.predicate()
    }

    /// The messages that do not carry a system label, those whose flag is
    /// NULL included (`SystemLabel.predicate(present:)`).
    static func notHavingLabel(_ label: SystemLabel) -> NSPredicate {
        label.predicate(present: false)
    }

    static let unread = NSPredicate(format: "isUnread == YES")
    static let read = NSPredicate(format: "isUnread == NO")
    static let inbox = hasLabel(.inbox)
    static let drafts = hasLabel(.draft)
    static let excludingDrafts = notHavingLabel(.draft)

    static func olderThan(_ date: Date) -> NSPredicate {
        NSPredicate(format: "internalDate < %@", date as CVarArg)
    }
}

/// Type-safe predicates for Conversation entity
enum ConversationPredicates {
    static func id(_ id: UUID) -> NSPredicate {
        NSPredicate(format: "id == %@", id as CVarArg)
    }

    static func keyHash(_ hash: String) -> NSPredicate {
        NSPredicate(format: "keyHash == %@", hash)
    }

    static func participantHash(_ hash: String) -> NSPredicate {
        NSPredicate(format: "participantHash == %@", hash)
    }

    static func activeWithParticipantHash(_ hash: String) -> NSPredicate {
        NSPredicate(format: "participantHash == %@ AND archivedAt == nil", hash)
    }

    static let active = NSPredicate(format: "archivedAt == nil")
    static let archived = NSPredicate(format: "archivedAt != nil")
    static let hasInbox = NSPredicate(format: "hasInbox == YES")
    static let hidden = NSPredicate(format: "hidden == YES")
    static let visible = NSPredicate(format: "hidden == NO")

    static func keyHashes(_ hashes: [String]) -> NSPredicate {
        NSPredicate(format: "keyHash IN %@", hashes)
    }

    static let empty = NSPredicate(format: "messages.@count == 0 AND participants.@count == 0")
    static let emptyMessages = NSPredicate(format: "messages.@count == 0")
    /// List conversations, exactly. `listId` is set if and only if the row was
    /// created for a List-Id identity; rows predating the attribute have nil
    /// and are useless to title repair anyway (the heuristic needs the id).
    static let hasListId = NSPredicate(format: "listId != nil")
}

/// Type-safe predicates for Person entity
enum PersonPredicates {
    static func email(_ email: String) -> NSPredicate {
        NSPredicate(format: "email == %@", email)
    }

    static func emails(_ emails: [String]) -> NSPredicate {
        NSPredicate(format: "email IN %@", emails)
    }

    static func emailContains(_ substring: String) -> NSPredicate {
        NSPredicate(format: "email CONTAINS[cd] %@", substring)
    }
}

/// Type-safe predicates for Label entity
enum LabelPredicates {
    static func id(_ id: String) -> NSPredicate {
        NSPredicate(format: "id == %@", id)
    }

    static func ids(_ ids: [String]) -> NSPredicate {
        NSPredicate(format: "id IN %@", ids)
    }

    static func name(_ name: String) -> NSPredicate {
        NSPredicate(format: "name == %@", name)
    }
}

/// Type-safe predicates for PendingAction entity
enum PendingActionPredicates {
    static func id(_ id: UUID) -> NSPredicate {
        NSPredicate(format: "id == %@", id as CVarArg)
    }

    static func messageId(_ messageId: String) -> NSPredicate {
        NSPredicate(format: "messageId == %@", messageId)
    }

    static let pending = NSPredicate(format: "status == %@", "pending")
    static let failed = NSPredicate(format: "status == %@", "failed")
    static let completed = NSPredicate(format: "status == %@", "completed")
    static let pendingOrFailed = NSPredicate(format: "status == %@ OR status == %@", "pending", "failed")

    static func readyToProcess(maxRetries: Int) -> NSPredicate {
        NSPredicate(format: "status == %@ OR (status == %@ AND retryCount < %d)", "pending", "failed", maxRetries)
    }
}

/// Type-safe predicates for Attachment entity
enum AttachmentPredicates {
    static func id(_ id: String) -> NSPredicate {
        NSPredicate(format: "id == %@", id)
    }

    static func messageId(_ messageId: String) -> NSPredicate {
        NSPredicate(format: "messageId == %@", messageId)
    }

    static let orphaned = NSPredicate(format: "message == nil AND replyDraft == nil AND composeDraft == nil")
}
