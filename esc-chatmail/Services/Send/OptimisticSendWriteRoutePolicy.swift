import Foundation

/// Which context an optimistic send's graph is written through (architecture review 2026-11,
/// concurrency-model#3 step 3, Part B).
enum OptimisticSendWriteRoute: Equatable, Sendable {
    /// Today's path, unchanged: the graph is built on the view context and saved there, on the
    /// main actor.
    case viewContext
    /// The graph is built on a private context of the store and saved off the main actor, then
    /// merged into the view context before the send's handle is returned
    /// (`ViewContextMergingWriter`).
    case offMainWriter
}

/// What the route is decided from, read inside the cleanup-sensitive gate and the anchored
/// conversations' turns, from the objects themselves.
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
}

/// The writer path is taken only for a graph that names nothing but stored rows and adds no
/// attachment, with nothing unsaved in the view context; anything else, and any doubt, takes
/// today's view-context path, whose code is unchanged.
///
/// Why the writer at all: a main-actor save that lands while another context commits waits for
/// that commit's write transaction, which for an Archive of 20,000 messages blocked the main
/// thread for up to 1.3 s (`ViewContextMergingWriter`). Why so narrow: a private context sees
/// only what the store has, so a graph that names an unsaved row cannot be built there, and a
/// view context with unsaved changes would have saved them with today's send. A send with
/// attachments, and the send's markers, still save on the main actor and still wait.
enum OptimisticSendWriteRoutePolicy {
    static func route(for inputs: OptimisticSendWriteRouteInputs) -> OptimisticSendWriteRoute {
        guard !inputs.viewContextHasChanges,
              inputs.attachmentCount == 0,
              !inputs.anchorIsUnsaved else {
            return .viewContext
        }
        return .offMainWriter
    }
}
