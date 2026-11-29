import Foundation

/// The device state a test hands `ConversationLaunchRepairCoordinator` (`deviceIsConstrained`)
/// in place of `ProcessInfo`'s, so a test machine in Low Power Mode or running hot changes no
/// result. Unconstrained until a test says otherwise.
///
/// `@unchecked Sendable`: every access to the mutable state takes `lock`.
final class LaunchPassDeviceStateStub: @unchecked Sendable {
    private let lock = NSLock()
    private var constrained = false
    private var unconstrainedAnswersLeft: Int?
    private var asks = 0

    /// How many times a pass has asked.
    var askCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return asks
    }

    func setConstrained(_ isConstrained: Bool) {
        lock.lock()
        constrained = isConstrained
        unconstrainedAnswersLeft = nil
        lock.unlock()
    }

    /// Answers unconstrained `count` more times, then constrained.
    func becomeConstrained(afterUnconstrainedAnswers count: Int) {
        lock.lock()
        constrained = false
        unconstrainedAnswersLeft = count
        lock.unlock()
    }

    func isConstrained() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        asks += 1
        if let left = unconstrainedAnswersLeft {
            guard left > 0 else {
                constrained = true
                unconstrainedAnswersLeft = nil
                return true
            }
            unconstrainedAnswersLeft = left - 1
            return false
        }
        return constrained
    }
}
