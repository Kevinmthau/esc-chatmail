import Foundation

/// What an optimistic send's write route is decided from (`OptimisticSendWriteRoutePolicy`), read
/// inside the cleanup-sensitive gate and the anchored conversations' turns, from the objects
/// themselves.
struct OptimisticSendWriteRouteInputs: Equatable, Sendable {
    /// Whether the view context holds any change it has not saved. Every row the composer adds
    /// (`ComposeAttachmentManager`, the importers) and every conversation inserted and not saved
    /// yet is one, and a private context cannot see any of them.
    let viewContextHasChanges: Bool
    /// The send's attachments. They are view-context rows, saved or not.
    let attachmentCount: Int
    /// Whether the conversation the send names is a row the store does not have yet (a temporary
    /// ID, or one inserted in the view context with a permanent ID obtained).
    let anchorIsUnsaved: Bool
    /// Whether the send hands a compose sheet's stored draft over (`ComposeDraftHandOff`). Only
    /// the view-context path deletes the draft in the graph's own save and writes it back on a
    /// rollback to the composer; on the writer the draft would stay beside its send and open
    /// again, and its Send would deliver the message twice.
    let carriesComposeDraft: Bool
}
