import Foundation

/// Where a chat composer's finished file is made a row (architecture review 2026-11,
/// concurrency-model#3 (D)): stored through `ViewContextMergingWriter` off the main actor
/// (`DraftAttachmentRowWriter`), or set on the view context in place, unsaved, as every import
/// did before, which leaves the next save of the view context to store it.
///
/// Why the writer: an inserted row is an unsaved change of the view context, so the draft save
/// after a file was attached, and a send of it, both had to save the view context on the main
/// actor (`ReplyDraftSaveRoutePolicy`, `OptimisticSendWriteRoutePolicy`), which beside a commit
/// of 20,000 messages waits for that commit's write transaction: up to 1.3 s for a send's graph
/// and 986 ms for a draft save (S2 store, iOS 27.0 simulator). A stored row leaves the view
/// context with nothing unsaved.
///
/// What the writer can do with the row the composer shows meanwhile (`placeholder`):
/// - none (the photo import makes the row only once its file is written): insert it;
/// - an unsaved insert of the view context (the document import's placeholder): insert a row
///   with the same `id` in its place, after which the placeholder is deleted unsaved, which
///   leaves the view context no object to save (`hasUnsavedObjectChanges`, which the routes
///   read; `hasChanges` stays true until the next save);
/// - a stored row with nothing unsaved (a placeholder an unrelated save of the view context
///   stored while its file was read): update that row, never a second row with its `id`;
/// - anything else, any doubt (a change of its own unsaved, deleted, another context's): the
///   view context, in place, as before.
enum DraftAttachmentFinalizationRoutePolicy {
    static func route(for placeholder: DraftAttachmentPlaceholderState) -> DraftAttachmentFinalizationRoute {
        switch placeholder {
        case .none:
            return .offMainWriter(updating: nil)
        case .unsavedInsert:
            return .offMainWriter(updating: nil)
        case .storedUnchanged(let objectID):
            return .offMainWriter(updating: objectID)
        case .other:
            return .viewContext
        }
    }
}
