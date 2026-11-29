import Foundation

/// When the content eviction pass first ran on this device, which starts its grace
/// (`ContentEvictionPolicy.graceInterval`): it removes nothing until Gmail's time, read
/// conservatively (the earlier of the device's time and Gmail's), is that long past the anchor.
///
/// A message's `lastViewedAt` is nil until it is shown with the writer running, so mail the user
/// opened before the writer shipped reads as never opened. Kevin's rule is "not opened for 90
/// days", which a nil stamp cannot answer for that mail; after the grace, a nil stamp means not
/// shown in all the time the writer has run, which is at least the 90 days.
///
/// Written once, the first time the pass runs with Gmail's time known, with the later of the
/// device's time and Gmail's (`ContentEvictionPass.GmailTime.latest`), and never moved: a later
/// write would extend the grace for nothing, an earlier one would shorten it. The later clock,
/// never the conservative one the grace is measured with: earlier is the safe direction for a
/// cutoff and the unsafe one for the start of a grace, which a device clock behind at the first
/// run would have started early. The device's, not the account's, like the build
/// that wrote it: a sign-out leaves it (`clearAccountScopedSyncDefaults` does not name it), and
/// mail of the account signed in after it is older than 90 days only once it has been on the
/// device that long, since the mailbox starts at the sign-in.
struct ContentEvictionGraceAnchor: Sendable {
    static let key = "contentEviction.graceAnchor"

    /// UserDefaults is thread-safe; `nonisolated(unsafe)` because it is not `Sendable`.
    nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The stored anchor, or `now` once it has been stored as the anchor.
    func anchor(recordingIfAbsent now: Date) -> Date {
        if let stored = defaults.object(forKey: Self.key) as? Double {
            return Date(timeIntervalSince1970: stored)
        }
        defaults.set(now.timeIntervalSince1970, forKey: Self.key)
        return now
    }

    /// Whether the grace that started at `anchor` has ended by `now`.
    static func graceHasEnded(anchor: Date, now: Date) -> Bool {
        now >= anchor.addingTimeInterval(ContentEvictionPolicy.graceInterval)
    }
}
