import Foundation

/// The date an optimistic send is stamped with: its message's `internalDate`, its
/// conversation's `lastMessageDate` and its rollback snapshot's `createdAt`, until the echo's
/// own `internalDate` replaces the message's (architecture review 2026-11,
/// gap-wall-clock-time#6).
///
/// Everything the reply is ordered against carries Gmail's time: the transcript sorts by
/// `internalDate`, and a rollback asks whether a remaining message is newer than the reply
/// (its `internalDate`, or the snapshot's `createdAt` once the message is gone). Stamped with
/// the device's clock, a reply sent from a clock set
/// minutes off sat among the messages received within that skew of it until its echo landed
/// (and a Not-sent one for good), and a failed send to an archived chat decided its archive
/// restore by comparing Gmail's dates with the device's.
///
/// So the stamp starts from Gmail's time as this process last heard it
/// (`ServerClockEstimate.estimatedServerNow`, through `OptimisticSendClock`), where that is
/// within `maximumServerSkew` of the device's, and from the device's time otherwise
/// (`startingNow(device:estimatedServer:)`). Not `ServerTimeSource.conservativeNow()`, the
/// earlier of the two: earlier is the safe direction for a floor, not for the user's own reply.
/// The estimate believes any 2xx `Date` header within 30 days, so behind a TLS-intercepting
/// proxy three days slow every reply would have sorted three days up its transcript, its chat
/// down the list until the echo, and a Not-sent one for good; and the earlier of the two never
/// corrects a slow device clock. Within the bound both a slow and a fast clock are corrected;
/// beyond it a broken header is ignored.
///
/// Then, where the conversation's last message is at or after that now (a slow clock the
/// estimate did not correct, or two taps either side of a clock set back), the stamp is one
/// millisecond after that message, so the reply is the newest in its chat and a later tap
/// sorts after an earlier one. Only within `maximumClampAhead` of now: a last message dated
/// further ahead (a wrong `Date` header, a scheduled send seen early) is not followed, and the
/// reply takes now.
enum OptimisticSendStampPolicy {
    /// How far past now a stamp may follow the conversation's last message.
    static let maximumClampAhead: TimeInterval = 15 * 60

    /// How far Gmail's estimated time may be from the device's, either way, and still be the
    /// now a stamp starts from. The same bound as `maximumClampAhead`.
    static let maximumServerSkew: TimeInterval = 15 * 60

    /// Gmail's estimated time where it is within `maximumServerSkew` of the device's, the
    /// device's time otherwise (no estimate yet, or one further off).
    static func startingNow(device: Date, estimatedServer: Date?) -> Date {
        guard let estimatedServer,
              abs(estimatedServer.timeIntervalSince(device)) <= maximumServerSkew else {
            return device
        }
        return estimatedServer
    }

    /// How far after the conversation's last message the stamp lands.
    static let stepAfterLastMessage: TimeInterval = 0.001

    /// The stamp for a send at `now` (`startingNow(device:estimatedServer:)`) into a conversation whose last
    /// message is dated `lastMessageDate` (nil for a conversation the send creates).
    static func stamp(now: Date, lastMessageDate: Date?) -> Date {
        guard let lastMessageDate else { return now }
        let afterLastMessage = lastMessageDate.addingTimeInterval(stepAfterLastMessage)
        guard afterLastMessage > now,
              afterLastMessage.timeIntervalSince(now) <= maximumClampAhead else {
            return now
        }
        return afterLastMessage
    }
}
