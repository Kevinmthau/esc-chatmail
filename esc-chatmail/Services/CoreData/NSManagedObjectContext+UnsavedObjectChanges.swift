import CoreData

extension NSManagedObjectContext {
    /// Whether the context holds an inserted, updated or deleted object it has not saved: what a
    /// save of it would write. The off-main write routes read this for the view context
    /// (`OptimisticSendWriteRouteInputs.viewContextHasChanges`, `ReplyDraftSaveRouteInputs`;
    /// architecture review 2026-11, concurrency-model#3 (D)).
    ///
    /// Not `hasChanges`: an object inserted and then deleted before any save leaves `hasChanges`
    /// true with all three sets empty, and so until the context's next save (`rollback()` does
    /// not clear it either; measured on the iOS 27.0 simulator, 2026-12-02). The document
    /// import's placeholder is such an object once the stored row replaces it in a chat composer
    /// (`DraftAttachmentRowWriter`), and read through `hasChanges` it kept the next draft save and
    /// send on the main actor, with nothing to save. A deletion merged from another context's save
    /// is in `deletedObjects` and still counts, so the routes' rule for it is unchanged.
    var hasUnsavedObjectChanges: Bool {
        !insertedObjects.isEmpty || !updatedObjects.isEmpty || !deletedObjects.isEmpty
    }
}
