import Foundation
import os

/// The warning a background task's expiry leaves as the system calls the expiration handler
/// (architecture review 2026-11, observability-errors#5). One line, after the latches have
/// recorded the expiry, naming the task (an app-made name), how long it had run and the budget
/// its sync is judged against where it has one (`SyncRunDurationPolicy`). Nothing of the
/// mailbox's. The run journal's line follows it once the cancelled run completes
/// (`BackgroundRunJournal.record`); this is the one that remains where the process does not
/// live that long, and the only one that names the budget.
enum BackgroundTaskExpiryReport {
    static func message(task: String, elapsed: TimeInterval, budget: SyncRunDurationPolicy.Budget?) -> String {
        var line = "Background task \(task) expired after \(SyncTimingRecorder.formatDuration(max(0, elapsed)))"
        if let budget {
            line += " (budget \(budget.rawValue) \(Int(budget.seconds))s)"
        }
        return line
    }

    /// The default reporter: one warning line.
    static let warning: @Sendable (String) -> Void = { message in
        Log.warning(LogMessage(unredacted: message), category: .background)
    }

    /// Reports once however often it is called: an expiration handler is the system's to call.
    final class Once: Sendable {
        private let reported = OSAllocatedUnfairLock(initialState: false)
        private let report: @Sendable (String) -> Void

        init(report: @escaping @Sendable (String) -> Void) {
            self.report = report
        }

        func callAsFunction(_ message: @autoclosure () -> String) {
            let isFirst = reported.withLock { reported -> Bool in
                defer { reported = true }
                return !reported
            }
            guard isFirst else { return }
            report(message())
        }
    }
}
