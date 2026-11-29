import Foundation

/// Whether a cadence kept as a persisted wall-clock stamp is due (architecture review 2026-11,
/// gap-wall-clock-time#3).
///
/// Each such cadence asked `now - lastRun >= interval`, so a stamp written before the device's
/// clock was set back read as a run in the future, and the cadence was not due again for as long
/// as the clock went back: days, for a clock set ahead and then corrected. A stamp more than
/// `futureTolerance` ahead of now is therefore taken as a clock set back, and the cadence is due.
/// A small lead is not, so an NTP correction of seconds changes nothing. Every caller stamps the
/// time again when its work succeeds, so this writes nothing on its read path.
///
/// Only for cadences. Never for a query floor (`lastSuccessfulSyncTime`, the mailbox start), a
/// retry deadline (`nextRetryAt`) or `localModifiedAt`, whose meaning a clamp would change.
enum WallClockCadence {
    /// How far ahead of now a stamp may be and still count as a run that just happened.
    static let futureTolerance: TimeInterval = 5 * 60

    /// Due when there is no stamp (zero or less), when `interval` has passed since it, or when it
    /// is more than `futureTolerance` ahead of `now`. Seconds since 1970 throughout.
    static func isDue(
        lastRun: TimeInterval,
        interval: TimeInterval,
        now: TimeInterval,
        futureTolerance: TimeInterval = futureTolerance
    ) -> Bool {
        guard lastRun > 0 else { return true }
        let elapsed = now - lastRun
        if elapsed < -futureTolerance { return true }
        return elapsed >= interval
    }
}
