import CoreData
import Foundation

/// One job of store hygiene that the 6-hour store maintenance runs after its passes, on a
/// cadence of its own (`DataCleanupService.storeHygieneSteps`, run by
/// `runStoreHygieneSteps(in:)`).
///
/// A step does a bounded share of its job each time it runs and answers whether that was all
/// of it. Only `.done` marks its cadence and records its success (`StoreHygieneRecord`), so a
/// job with more left is asked again at the next 6-hour run, and a job cut short is not a
/// success. A step runs inside the store maintenance's exclusive `.maintenance` run, with the
/// store loaded and attached, and must stop at its next safe point once the task is cancelled
/// (a background task's expiration, a sign-out's quiescence): it answers `.stopped`, and the
/// rest is left to the next run.
struct StoreHygieneStep: Sendable {
    enum Result: Equatable, Sendable {
        /// The job is done: nothing is left for it until its cadence is due again.
        case done
        /// A bounded share was done and more is left: the cadence stays due.
        case moreToDo
        /// Cancelled, or a read or write failed, or no store was attached: nothing is marked.
        case stopped
    }

    let job: StoreHygieneRecord.Job
    /// How long after `.done` the step is due again.
    let interval: TimeInterval
    let run: @Sendable (NSManagedObjectContext) async -> Result
}
