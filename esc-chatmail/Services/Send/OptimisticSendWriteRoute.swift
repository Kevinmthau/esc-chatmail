import Foundation

/// Which context an optimistic send's graph is written through (architecture review 2026-11,
/// concurrency-model#3 step 3, Part B). `OptimisticSendWriteRoutePolicy` decides it.
enum OptimisticSendWriteRoute: Equatable, Sendable {
    /// Today's path, unchanged: the graph is built on the view context and saved there, on the
    /// main actor.
    case viewContext
    /// The graph is built on a private context of the store and saved off the main actor, and
    /// the save reaches the view context once before the send's handle is returned
    /// (`ViewContextMergingWriter`).
    case offMainWriter
}
