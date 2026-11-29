import SwiftUI

/// A conversation row's relative timestamp ("3:42 PM", "Yesterday", a weekday, a date).
///
/// A view of its own so that a new day redraws this text and nothing else of the row: it reads
/// the list's `calendarDay`, which `CalendarDayClock` changes at midnight, at a clock or zone
/// change and at a return on another day (architecture review 2026-11, gap-wall-clock-time#5,
/// mac-platform#5). Read in the row, the day would re-evaluate the whole row, its avatar and
/// its participant load included.
///
/// Now is `Date()` at every draw, never the day's start: the day says when to draw again, and a
/// change the clock missed must leave the label as drawn rather than draw every later row for a
/// stale now. The calendar is the day's, so the label and the day it was drawn for are read in
/// the same zone.
struct ConversationRowTimestamp: View {
    let date: Date
    @Environment(\.calendarDay) private var calendarDay

    var body: some View {
        Text(TimestampFormatter.format(date, now: Date(), calendar: calendarDay.calendar))
    }
}
