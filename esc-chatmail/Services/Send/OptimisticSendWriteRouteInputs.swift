import Foundation

/// What an optimistic send's write route is decided from (`OptimisticSendWriteRoutePolicy`), read
/// inside the cleanup-sensitive gate and the anchored conversations' turns, from the objects
/// themselves.
struct OptimisticSendWriteRouteInputs: Equatable, Sendable {
    /// Whether the view context holds any change it has not saved
    /// (`NSManagedObjectContext.hasUnsavedObjectChanges`, not `hasChanges`, which a placeholder
    /// inserted and deleted unsaved leaves true with nothing to save). A row a compose sheet adds
    /// (`ComposeAttachmentManager`, its importers), a file a chat composer finalized in place
    /// because its writer wrote nothing (`DraftAttachmentRowWriter`), and every conversation
    /// inserted and not saved yet is one, and a private context cannot see any of them.
    let viewContextHasChanges: Bool
    /// The send's attachments. They are view-context rows, saved or not.
    let attachmentCount: Int
    /// Whether the send is a chat reply (`OutboundMessageRequest.reply`: reply metadata and no
    /// forward envelope), the only send whose attachments the writer takes (architecture review
    /// 2026-11, concurrency-model#3 (D)): a chat composer stores each file's row as its import
    /// finishes (`DraftAttachmentRowWriter`). A compose sheet's rows stay unsaved in the view
    /// context until its draft save, whose hand-off keeps its send there
    /// (`carriesComposeDraft`), and its rollback to the composer with files was never built on
    /// the writer.
    let isChatReply: Bool
    /// Whether every attachment the send names is a row the store has: its reference resolves
    /// to a permanent ID that the view context holds neither inserted, changed nor deleted.
    /// True with no attachments.
    let attachmentsAreStoredRows: Bool
    /// Whether the conversation the send names is a row the store does not have yet (a temporary
    /// ID, or one inserted in the view context with a permanent ID obtained).
    let anchorIsUnsaved: Bool
    /// Whether the send hands a compose sheet's stored draft over (`ComposeDraftHandOff`). Only
    /// the view-context path deletes the draft in the graph's own save and writes it back on a
    /// rollback to the composer; on the writer the draft would stay beside its send and open
    /// again, and its Send would deliver the message twice.
    let carriesComposeDraft: Bool
}
