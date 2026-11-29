import Foundation

/// The day a list's row timestamps are drawn for: the start of today in a calendar, and that
/// calendar, which carries the time zone and locale the labels are read in. Equal from one
/// notification to the next unless the day, the zone or the calendar changed, so
/// `CalendarDayClock` publishes a new day and nothing more often.
///
/// It says when to draw the labels again, never what time it is: a label is worked out with
/// `Date()` as now (`ConversationRowTimestamp`), so a change the clock missed leaves a label as
/// it was drawn, never one drawn for a stale now, which would be wrong on every row drawn
/// after it.
struct CalendarDay: Equatable {
    let startOfToday: Date
    let calendar: Calendar

    init(now: Date, calendar: Calendar) {
        self.startOfToday = calendar.startOfDay(for: now)
        self.calendar = calendar
    }
}
