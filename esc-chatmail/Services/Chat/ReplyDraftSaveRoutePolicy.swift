import Foundation

/// Where a chat composer's debounced draft save is written (architecture review 2026-11,
/// concurrency-model#3 (b)): off the main actor through `ViewContextMergingWriter`
/// (`ChatReplyDraftStore.saveThroughWriter`), or on the view context as before
/// (`ChatReplyDraftStore.save`), whose code is unchanged.
///
/// Why the writer: a main-actor save that lands while another context commits waits for that
/// commit's write transaction, and beside a commit of 20,000 messages a draft save held the main
/// thread for 770 to 986 ms (PR 620's signposts, S2 store, iOS 27.0 simulator).
///
/// Why so narrow, every condition the "any doubt" of `OptimisticSendWriteRoutePolicy`:
/// - A draft with content only. A removal (the composer emptied) stays on the view context, so
///   the writer never deletes a draft the view context has loaded, whose merged deletion would
///   leave the view context changed until its next save.
/// - Nothing unsaved in the view context. A view-context save would have saved those changes
///   too, and a draft row changed there and not saved would be written back over the writer's
///   by the merge policy at the view context's next save. It also answers for the attachments,
///   which a private context finds only where the store has them: the composer's are the view
///   context's, so one not stored yet is an inserted row. A chat composer's importers store each
///   file's row as the file is finalized (`DraftAttachmentRowWriter`; concurrency-model#3 (D)),
///   so the save after a file was added finds nothing unsaved; a file finalized in place because
///   that write wrote nothing keeps the first save after it on the view context, which stores
///   it. A row another context deleted under the composer, before the view context has
///   heard, makes the writer's `existingObject(with:)` throw: that save writes nothing and is
///   owed again, as any failed save is.
/// - An account-work lease held across the write, which account teardown's quiescence waits
///   for. The cleanup-sensitive gate the save holds is not one teardown drains, so without the
///   lease a write read before a sign-out could land in the store that replaced it. No lease
///   (teardown under way) takes the view context, as every save did before.
enum ReplyDraftSaveRoutePolicy {
    static func route(for inputs: ReplyDraftSaveRouteInputs) -> ReplyDraftSaveRoute {
        guard inputs.hasDraftContent,
              !inputs.viewContextHasChanges,
              inputs.holdsAccountWorkLease else {
            return .viewContext
        }
        return .offMainWriter
    }
}

/// What `ReplyDraftSaveRoutePolicy` reads, in the turn that reads the composer.
struct ReplyDraftSaveRouteInputs: Equatable {
    let hasDraftContent: Bool
    /// `NSManagedObjectContext.hasUnsavedObjectChanges`, not `hasChanges`, which a placeholder
    /// inserted and deleted unsaved leaves true with nothing to save.
    let viewContextHasChanges: Bool
    let holdsAccountWorkLease: Bool
}

enum ReplyDraftSaveRoute: Equatable {
    case viewContext
    case offMainWriter
}
