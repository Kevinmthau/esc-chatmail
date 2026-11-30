import Foundation
import CoreData

/// Gmail's system labels as the store holds them: flags on `Message`, never
/// `Label` rows (model 10; architecture review 2026-11, sync-persist-path#1,
/// data-model#3).
///
/// Why: `Label.messages` is the inverse of `Message.labels`, and Core Data
/// reads a label's whole membership into any context that changes a
/// message's membership of it, which an add, a removal and the deletion of a
/// message carrying it all do. INBOX alone was 97,031 of the S2 store's
/// 120,000 messages, and UNREAD, IMPORTANT, SENT and the categories were each
/// a large share, so every new message, label change, archive and deletion
/// read at least one of them into the run's fresh context (97,039 objects for
/// one new message; `ScaleHubFaultTests`). Model 10 keeps them off the
/// relationship:
/// - The six the app reads from the store are this type's cases, one Boolean
///   attribute each (`attributeName`), optional with no default, and NULL is
///   NO everywhere: a scalar read gives false, and `predicate(present: false)`
///   matches NULL too. Optional on purpose: a non-optional column with a
///   default is added by a migration that writes it into every message row
///   (`UPDATE ZMESSAGE SET … = ?`, once a column), which rewrote the S2
///   store's message table six times (3.0 to 5.9 s with its small bodies; a
///   real mailbox's bodies are inline in the same rows), where an optional
///   one is an `ALTER TABLE … ADD COLUMN` alone.
/// - UNREAD is `Message.isUnread`, which every writer already kept beside the
///   join.
/// - The others (IMPORTANT, CHAT and the categories) are not stored: nothing
///   reads them from the store. Sync reads them from Gmail's own message
///   (`MessageProcessor`'s newsletter scoring).
///
/// A system label never has a `Label` row (`LabelPersister.saveLabels` skips
/// them, and the load's `SystemLabelFlagConversion` removed the rows earlier
/// builds stored), and `Message.addToLabels(_:)` turns one into its flag, so no
/// writer can put a system label on the relationship. `Label.messages` keeps
/// its inverse, which a many-to-many needs (`InverselessSelfEdgeV9MigrationTests`
/// says what dropping it did), and holds user labels only; a user label with a
/// mailbox-sized membership is still read whole by a write, which no store
/// measured so far has.
enum SystemLabel: String, CaseIterable, Sendable {
    case inbox = "INBOX"
    case sent = "SENT"
    case starred = "STARRED"
    case spam = "SPAM"
    case trash = "TRASH"
    case draft = "DRAFT"

    /// The `Message` attribute that holds the label.
    var attributeName: String {
        switch self {
        case .inbox: return "hasInboxLabel"
        case .sent: return "hasSentLabel"
        case .starred: return "hasStarredLabel"
        case .spam: return "hasSpamLabel"
        case .trash: return "hasTrashLabel"
        case .draft: return "hasDraftLabel"
        }
    }

    /// The labels a chat transcript leaves out (`MessagePredicates.visibleInChat`),
    /// as `MessagePersister.excludedMailboxLabelIDs` names them.
    static let chatExcluded: [SystemLabel] = [.draft, .spam, .trash]

    static let unreadLabelID = "UNREAD"

    /// Every label ID Gmail reserves for a system label (its API's `type:
    /// system`): never a `Label` row and never on `Message.labels`. An ID not
    /// listed here is a user label, which is joined.
    static let reservedIDs: Set<String> = Set(allCases.map(\.rawValue)).union([
        unreadLabelID, "IMPORTANT", "CHAT",
        "CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"
    ])

    static func isReserved(_ labelID: String) -> Bool {
        reservedIDs.contains(labelID)
    }

    /// The messages that carry the label (`present`) or do not, for SQLite
    /// and in memory alike. Not carrying it includes NULL, which a row whose
    /// flag was never set holds: `== NO` alone, or `!= YES`, is NULL on SQLite
    /// and drops the row.
    func predicate(present: Bool = true) -> NSPredicate {
        present
            ? NSPredicate(format: "%K == YES", attributeName)
            : NSPredicate(format: "%K == nil OR %K == NO", attributeName, attributeName)
    }

    /// `predicate(present: false)` as a fragment of a format string, for a
    /// SUBQUERY over messages bound to `variable` (`$message`).
    func absentFormat(on variable: String) -> String {
        "(\(variable).\(attributeName) == nil OR \(variable).\(attributeName) == NO)"
    }
}

extension Message {
    func hasSystemLabel(_ label: SystemLabel) -> Bool {
        switch label {
        case .inbox: return hasInboxLabel
        case .sent: return hasSentLabel
        case .starred: return hasStarredLabel
        case .spam: return hasSpamLabel
        case .trash: return hasTrashLabel
        case .draft: return hasDraftLabel
        }
    }

    /// Sets the label's flag, and assigns nothing where it already holds the
    /// value: an equal assignment still marks the row updated, which a
    /// refetch that changed nothing must not do.
    func setSystemLabel(_ label: SystemLabel, present: Bool) {
        guard hasSystemLabel(label) != present else { return }
        switch label {
        case .inbox: hasInboxLabel = present
        case .sent: hasSentLabel = present
        case .starred: hasStarredLabel = present
        case .spam: hasSpamLabel = present
        case .trash: hasTrashLabel = present
        case .draft: hasDraftLabel = present
        }
    }

    /// Sets every flag from the label IDs Gmail reports for the message.
    /// `isUnread` is left to its own writers, which set it from UNREAD.
    func setSystemLabels(fromGmailLabelIDs labelIDs: Set<String>) {
        for label in SystemLabel.allCases {
            setSystemLabel(label, present: labelIDs.contains(label.rawValue))
        }
    }

    /// The system label IDs the row holds: its flags, and UNREAD from
    /// `isUnread`.
    var systemLabelIDs: Set<String> {
        var ids = Set(SystemLabel.allCases.filter(hasSystemLabel).map(\.rawValue))
        if isUnread { ids.insert(SystemLabel.unreadLabelID) }
        return ids
    }

    /// Every label ID the row holds: `systemLabelIDs` and its user labels.
    var storedLabelIDs: Set<String> {
        systemLabelIDs.union((labels ?? []).map(\.id))
    }
}
