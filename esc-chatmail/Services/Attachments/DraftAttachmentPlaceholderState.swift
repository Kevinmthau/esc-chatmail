import CoreData
import Foundation

/// What `DraftAttachmentFinalizationRoutePolicy` reads of the row a composer shows for a file
/// still being imported, in the main-actor turn that starts the file's finalization.
enum DraftAttachmentPlaceholderState: Equatable {
    /// The import shows no row until the file is written (the photo import).
    case none
    /// A row inserted in the view context and never saved (the document import's placeholder).
    case unsavedInsert
    /// A row the store has, with no unsaved change in the view context: a placeholder an
    /// unrelated save of the view context stored.
    case storedUnchanged(NSManagedObjectID)
    /// Anything else: changed and not saved, deleted, or another context's.
    case other

    /// Reads `placeholder` as the view context holds it now.
    @MainActor
    static func of(_ placeholder: Attachment?, in viewContext: NSManagedObjectContext) -> Self {
        guard let placeholder else { return .none }
        guard placeholder.managedObjectContext === viewContext, !placeholder.isDeleted else { return .other }
        if placeholder.isInserted { return .unsavedInsert }
        guard !placeholder.hasChanges, !placeholder.objectID.isTemporaryID else { return .other }
        return .storedUnchanged(placeholder.objectID)
    }
}
