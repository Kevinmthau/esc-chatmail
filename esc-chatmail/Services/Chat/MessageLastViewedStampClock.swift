import Foundation

/// The date a viewed-message stamp is written with (`MessageLastViewedStamper`): the later of
/// the device's time and Gmail's estimated time (`ServerClockEstimate.estimatedServerNow`,
/// believed within `ServerClockEstimate.maximumPlausibleSkew` of the device's), or the
/// device's alone before any response of the process has told Gmail's.
///
/// The eviction pass measures its cutoff back from the earlier of the two
/// (`ServerTimeSource.conservativeNow()`), so a stamp is never earlier than either clock and
/// its cutoff never later than either: a clock set behind by hand cannot make a message shown
/// today read older than it is once the clock is put right, which a stamp with the device's
/// time alone did. The estimate is the process's shared one by default, the one Gmail's
/// responses feed (`GmailAPIClient`); a stamper that stamped with `Date()` would build and
/// pass everything else, so `MessageLastViewedStamperTests` pins the default and the date.
struct MessageLastViewedStampClock: Sendable {
    /// The estimate of Gmail's time. `.shared` in the app.
    let serverClock: ServerClockEstimate
    private let deviceNow: @Sendable () -> Date

    init(
        serverClock: ServerClockEstimate = .shared,
        deviceNow: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.serverClock = serverClock
        self.deviceNow = deviceNow
    }

    func now() -> Date {
        Self.stampDate(device: deviceNow(), estimatedServer: serverClock.estimatedServerNow)
    }

    static func stampDate(device: Date, estimatedServer: Date?) -> Date {
        guard let estimatedServer else { return device }
        return max(device, estimatedServer)
    }
}
