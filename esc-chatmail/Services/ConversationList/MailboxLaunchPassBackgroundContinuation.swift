import Foundation

/// Where `MailboxLaunchPassService` keeps a background continuation of the passes submitted
/// (`LaunchRepairBackgroundTask` on iOS).
@MainActor
protocol MailboxLaunchPassBackgroundContinuation: AnyObject {
    /// Submits the task where `isNeeded` and none is waiting already (a submit over a waiting
    /// one replaces it, which moves its date out); takes back the one waiting where not.
    func keepSubmitted(_ isNeeded: Bool) async

    /// The same at the end of the task's own run, with no pending check: the request that
    /// fired was consumed, and the check waits on the system's callback with no bound, which
    /// would hold a run past its expiry.
    func resubmitAfterRun(_ isNeeded: Bool)
}
