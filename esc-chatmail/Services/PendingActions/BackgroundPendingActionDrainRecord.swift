import Foundation

/// What the background run journal keeps of a task's drain of the pending-action queue
/// (`BackgroundRunJournal.Entry.pendingActionDrain`): fixed names and a count, no mail. The
/// drain's outcome was logged at info alone, which a Release build drops, so nothing told a
/// drain that sent ten actions from one that never ran.
struct BackgroundPendingActionDrainRecord: Codable, Equatable, Sendable {
    enum Result: String, Codable, Equatable, Sendable {
        case gated
        case offline
        case boundaryBusy
        case ran
    }

    let result: Result
    /// Actions sent or refused; zero for a drain that did not run.
    let attempted: Int
    let stop: BackgroundPendingActionDrainOutcome.Stop?

    init(_ outcome: BackgroundPendingActionDrainOutcome) {
        switch outcome {
        case .gated:
            self.init(result: .gated, attempted: 0, stop: nil)
        case .offline:
            self.init(result: .offline, attempted: 0, stop: nil)
        case .boundaryBusy:
            self.init(result: .boundaryBusy, attempted: 0, stop: nil)
        case .ran(let attempted, let stop):
            self.init(result: .ran, attempted: attempted, stop: stop)
        }
    }

    init(result: Result, attempted: Int, stop: BackgroundPendingActionDrainOutcome.Stop?) {
        self.result = result
        self.attempted = attempted
        self.stop = stop
    }
}
