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
/// restore by comparing Gmail's dates with the device's. So the stamp starts from
/// `ServerTimeSource.conservativeNow()`, the earlier of the device's time and Gmail's, which
/// a clock set ahead cannot move past Gmail's; and where the conversation's last message is
/// at or after that (a slow clock, or two taps either side of a clock set back) it is one
/// millisecond after that message, so the reply is the newest in its chat and a later tap
/// sorts after an earlier one. Only within `maximumClampAhead` of now: a last message dated
/// further ahead (a wrong `Date` header, a scheduled send seen early) is not followed, and the
/// reply takes now.
enum OptimisticSendStampPolicy {
    /// How far past now a stamp may follow the conversation's last message.
    static let maximumClampAhead: TimeInterval = 15 * 60

    /// How far after the conversation's last message the stamp lands.
    static let stepAfterLastMessage: TimeInterval = 0.001

    /// The stamp for a send at `now` (`conservativeNow()`) into a conversation whose last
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
