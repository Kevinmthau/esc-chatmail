import Foundation
import CoreData

extension Conversation {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<Conversation> {
        return NSFetchRequest<Conversation>(entityName: "Conversation")
    }

    @NSManaged public var id: UUID
    @NSManaged public var type: String
    @NSManaged public var keyHash: String
    @NSManaged public var participantHash: String?
    /// Normalized List-Id for mailing-list conversations (nil otherwise).
    /// participantHash for these rows is the one-way "l|" hash; this attribute
    /// keeps the grouping key recoverable for debugging and future backfill.
    @NSManaged public var listId: String?
    @NSManaged public var displayName: String?
    /// Where a list conversation's `displayName` came from: the raw value of a
    /// `ConversationDisplayNameSource`, read and written through
    /// `listTitleSource`. Nil on every other conversation, and on a list row
    /// stored before model 12 until the per-launch repair classifies it.
    @NSManaged public var displayNameSource: String?
    @NSManaged public var lastMessageDate: Date?
    @NSManaged public var snippet: String?
    @NSManaged public var pinned: Bool
    @NSManaged public var muted: Bool
    @NSManaged public var hasInbox: Bool
    @NSManaged public var inboxUnreadCount: Int32
    @NSManaged public var latestInboxDate: Date?
    @NSManaged public var hidden: Bool
    @NSManaged public var archivedAt: Date?
    /// When this conversation row was inserted locally. Optional because rows
    /// created before this attribute existed have no value.
    @NSManaged public var createdAt: Date?
    @NSManaged public var messages: Set<Message>?
    @NSManaged public var participants: Set<ConversationParticipant>?

    /// The setter leaves the attribute alone when the raw value is unchanged:
    /// Core Data marks the row updated on an equal-value assignment, and the
    /// migration pass re-asserts every conversation's type on every run. It
    /// compares the raw string, not the getter's value, so an unknown stored
    /// raw value is still normalized rather than read back as `.oneToOne`.
    var conversationType: ConversationType {
        get { ConversationType(rawValue: type) ?? .oneToOne }
        set {
            if type != newValue.rawValue {
                type = newValue.rawValue
            }
        }
    }

    /// `displayNameSource` as its enum. An unknown stored raw value reads nil,
    /// as an unclassified row does. The setter leaves the attribute alone when
    /// the raw value is unchanged, as `conversationType`'s does: an equal-value
    /// assignment still marks the row updated.
    var listTitleSource: ConversationDisplayNameSource? {
        get { displayNameSource.flatMap(ConversationDisplayNameSource.init(rawValue:)) }
        set {
            if displayNameSource != newValue?.rawValue {
                displayNameSource = newValue?.rawValue
            }
        }
    }

    /// Returns participant emails from this conversation.
    /// - Warning: Triggers Core Data faults for each participant's Person relationship.
    ///   Ensure fetch requests include `relationshipKeyPathsForPrefetching = ["participants", "participants.person"]`
    ///   before accessing this property in loops.
    var participantsArray: [String] {
        guard let participants = participants else { return [] }
        return participants.compactMap { $0.person?.email }
    }

    var lastMessageTime: Date? {
        get { lastMessageDate }
        set { lastMessageDate = newValue }
    }

    var lastMessagePreview: String? {
        get { snippet }
        set { snippet = newValue }
    }

    /// Returns true if this conversation is archived (has been dismissed by the user)
    var isArchived: Bool {
        return archivedAt != nil
    }

    /// A retained source shell left behind after every message reroutes away.
    ///
    /// These rows stay durable so pending actions and optimistic-send anchors
    /// cannot be orphaned, but they are no longer valid reply destinations.
    var isRetainedDrainedShell: Bool {
        Self.isRetainedDrainedShell(
            hidden: hidden,
            archivedAt: archivedAt,
            lastMessageDate: lastMessageDate
        )
    }

    static func isRetainedDrainedShell(
        hidden: Bool,
        archivedAt: Date?,
        lastMessageDate: Date?
    ) -> Bool {
        hidden && archivedAt != nil && lastMessageDate == nil
    }
}
