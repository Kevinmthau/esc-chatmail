import Foundation

/// Where `MailboxLaunchPassService` keeps a background continuation of the passes submitted
/// (`LaunchRepairBackgroundTask` on iOS).
@MainActor
protocol MailboxLaunchPassBackgroundContinuation: AnyObject {
    /// Submits the task where `isNeeded` and none is waiting already (a submit over a waiting
    /// one replaces it, which moves its date out); takes back the one waiting where not.
    func keepSubmitted(_ isNeeded: Bool) async
}
