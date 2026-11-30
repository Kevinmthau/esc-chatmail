import Foundation
@testable import esc_chatmail

/// Collects what a `GateStallWatch` reports, and makes one that reports at once: its threshold
/// is zero and its sleep returns immediately, so a test sees the report of a wait as soon as the
/// wait has begun, and no test waits out the app's five seconds.
///
/// `@unchecked Sendable`: `lock` guards `messages`; the watch reports from a detached task.
final class GateStallReportRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    var reports: [String] {
        lock.withLock { messages }
    }

    var immediateWatch: GateStallWatch {
        GateStallWatch(
            threshold: 0,
            sleep: { _ in },
            now: { ContinuousClock.now },
            report: { [weak self] message in self?.record(message) }
        )
    }

    private func record(_ message: String) {
        lock.withLock { messages.append(message) }
    }
}
