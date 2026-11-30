import Foundation

/// How often the foreground session's periodic loop syncs (architecture review 2026-11,
/// background-energy#4 step 2; Kevin, 2026-11-30). Pure: `ForegroundSyncCoordinator` reads the
/// device's state and the quiet-run streak at each tick of its loop and asks `isDue`.
///
/// Every interval is a whole number of the loop's base interval, which is 60 s in the app, so a
/// sync lands on a tick:
/// - **In front** (always on iOS, whose session runs only while the scene is active; on the
///   Mac, while the app is the active app): every base interval, as before, or every second one
///   while the device is constrained (Low Power Mode, a serious or critical thermal state, or a
///   Low Data Mode path).
/// - **Not in front** (the Mac with another app active, or MushMail hidden): the interval doubles
///   after each quiet run there, 1, 2, 4, then 5 base intervals at most, or from 2 up to 15 at
///   most while constrained. Quiet runs in front are not counted, so leaving the front starts
///   the ramp at one.
///
/// Every bound holds within half a base interval (±30 s in the app), measured from the last
/// sync's start, depending on where between two ticks that start fell (another trigger can
/// start a sync off the tick): the tolerance that lets a tick one interval after a run ask also
/// lets a constrained sync in front come 90 s after the last start, and stretches the 5-minute
/// cap to about 5.5 minutes.
///
/// Three things fail silently.
/// - The loop never stops for it. A tick that is not due only lets the tick pass: the Mac's
///   session must keep syncing while hidden or minimized (`docs/mac-app-plan.md`, PR B), and
///   `scheduleImmediateFollowUp` refuses while the loop is gone.
/// - The streak comes back to zero on anything that is not a quiet run (`ForegroundSyncCoordinator`
///   resets it on a run that found anything or holds its cursor, on every forced request, and at
///   every start and stop of the session, so an account transition starts the next account at the
///   base interval), or a long interval outlives the reason it was taken. A run that throws or is
///   refused leaves it as it was, so a failing Gmail is asked at the interval reached, on
///   purpose; a forced request's own quiet completion counts it up again; and the network's
///   return syncs at once without a reset.
/// - In front and unconstrained every tick is due, whatever the time since the last sync, and
///   the session's minimum gap decides as it did before the policy: a sync started 40 s before a
///   tick by another trigger does not hold that tick back.
///
/// A change of state (the app coming to the front, Low Power Mode off) is read at the next tick,
/// at most a base interval late, and nothing observes it. Coming to the front also starts the
/// session again (`AppLifecyclePolicy`), which syncs at once and resets the streak.
enum SyncCadencePolicy {
    /// What the interval is decided from, read at each tick.
    struct Conditions: Equatable, Sendable {
        /// iOS: always, since the session runs only while the scene is active. Mac: the app is
        /// the active app. A window minimized while the app stays active counts as in front,
        /// which errs toward the cadence the app had before the policy.
        var isInFront: Bool
        var isLowPowerModeEnabled: Bool
        var thermalState: ProcessInfo.ThermalState
        /// The path is constrained (`NWPath.isConstrained`): Low Data Mode is on for it.
        var isLowDataMode: Bool

        /// Low Power Mode, a serious or critical thermal state (as `LaunchPassPowerPolicy`
        /// reads heat), or Low Data Mode.
        var isConstrained: Bool {
            isLowPowerModeEnabled
                || thermalState == .serious
                || thermalState == .critical
                || isLowDataMode
        }

        /// In front, with nothing constraining the device.
        static let unconstrainedInFront = Conditions(
            isInFront: true,
            isLowPowerModeEnabled: false,
            thermalState: .nominal,
            isLowDataMode: false
        )
    }

    /// Base intervals between syncs in front while constrained, and the least anywhere then.
    static let constrainedFloorMultiple = 2
    /// The most base intervals between syncs not in front: 5 minutes in the app.
    static let notInFrontCapMultiple = 5
    /// The same while constrained: 15 minutes in the app.
    static let constrainedNotInFrontCapMultiple = 15
    /// Quiet runs past which the doubling stops counting: 2 to this power already passes both
    /// caps.
    static let maximumCountedQuietRuns = 4

    /// How many base intervals the next periodic sync waits after the last one started.
    ///
    /// - Parameter quietRuns: quiet runs in a row since the streak last came back to zero.
    static func intervalMultiple(quietRuns: Int, conditions: Conditions) -> Int {
        let floor = conditions.isConstrained ? constrainedFloorMultiple : 1
        guard !conditions.isInFront else { return floor }
        let cap = conditions.isConstrained ? constrainedNotInFrontCapMultiple : notInFrontCapMultiple
        let doubled = 1 << min(max(quietRuns, 0), maximumCountedQuietRuns)
        return min(cap, max(floor, doubled))
    }

    /// Whether a tick of the loop should ask for a sync.
    ///
    /// Within half a base interval of the interval counts as due: ticks come every base interval,
    /// and a run is stamped when the engine admits it, a little after the tick that asked for
    /// it, so the tick one interval later finds a hair less than the interval gone.
    ///
    /// - Parameters:
    ///   - sinceLastStart: time since the last sync started, from any trigger; nil while none has
    ///     in this process.
    ///   - intervalMultiple: `intervalMultiple(quietRuns:conditions:)`.
    static func isDue(
        sinceLastStart: Duration?,
        intervalMultiple: Int,
        baseInterval: Duration
    ) -> Bool {
        guard intervalMultiple > 1, let sinceLastStart else { return true }
        return sinceLastStart + baseInterval / 2 >= baseInterval * intervalMultiple
    }
}
