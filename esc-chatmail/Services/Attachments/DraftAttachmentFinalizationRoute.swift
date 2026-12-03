import CoreData
import Foundation

/// Where a chat composer's finished file is made a row (`DraftAttachmentFinalizationRoutePolicy`).
enum DraftAttachmentFinalizationRoute: Equatable {
    /// Set on the view context in place, unsaved, as every import did before.
    case viewContext
    /// Stored off the main actor (`DraftAttachmentRowWriter`): a new row, or the stored
    /// placeholder named here updated.
    case offMainWriter(updating: NSManagedObjectID?)
}
