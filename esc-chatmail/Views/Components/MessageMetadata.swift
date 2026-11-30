import SwiftUI

/// Displays message metadata: unread indicator and timestamp.
///
/// The timestamp reads the transcript's `calendarDay`, which `CalendarDayClock` changes at
/// midnight, at a clock or zone change and at a return on another day, so a bubble that stays
/// mounted across midnight says "Yesterday" the next morning instead of a bare time (architecture
/// review 2026-11, gap-wall-clock-time#5). Now is `Date()` at every draw, as in
/// `ConversationRowTimestamp`: the day says when to draw again, never what now is. A leaf of its
/// own, so a new day redraws this text and not the bubble around it.
struct MessageMetadata: View {
    let date: Date
    let isUnread: Bool
    var showUnreadIndicator: Bool = true
    @Environment(\.calendarDay) private var calendarDay

    var body: some View {
        HStack(spacing: 8) {
            if showUnreadIndicator && isUnread {
                Circle()
                    .fill(Color.blue)
                    .frame(width: 6, height: 6)
            }

            Text(TimestampFormatter.format(date, now: Date(), calendar: calendarDay.calendar))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }
}
