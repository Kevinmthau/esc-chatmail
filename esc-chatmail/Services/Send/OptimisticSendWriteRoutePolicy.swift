import Foundation

/// The writer path is taken only for a graph that names nothing but stored rows, with nothing
/// unsaved in the view context, and that adds no attachment unless it is a chat reply's; anything
/// else, and any doubt, takes today's view-context path, whose code is unchanged.
///
/// Why the writer at all: a main-actor save that lands while another context commits waits for
/// that commit's write transaction, which for an Archive of 20,000 messages blocked the main
/// thread for up to 1.3 s (`ViewContextMergingWriter`). Why so narrow: a private context sees
/// only what the store has, so a graph that names an unsaved row cannot be built there, and a
/// view context with unsaved changes would have saved them with today's send. A chat reply's
/// attachments are stored rows by the time it is sent: its composer stores each file's row as
/// the file's import finishes (`DraftAttachmentRowWriter`; architecture review 2026-11,
/// concurrency-model#3 (D)), and a send is refused while one is importing. A compose sheet's
/// send with attachments, and every send's markers, still save on the main actor and still wait.
/// A compose send that hands its stored draft over stays on the view context too: its delete of
/// the draft in the graph's save, and the draft's write-back on a rollback to the composer, are
/// that path's (`ComposeDraftHandOff`), and a draft left beside its send would be sent again.
enum OptimisticSendWriteRoutePolicy {
    static func route(for inputs: OptimisticSendWriteRouteInputs) -> OptimisticSendWriteRoute {
        guard !inputs.viewContextHasChanges,
              inputs.attachmentCount == 0 || (inputs.isChatReply && inputs.attachmentsAreStoredRows),
              !inputs.anchorIsUnsaved,
              !inputs.carriesComposeDraft else {
            return .viewContext
        }
        return .offMainWriter
    }
}
