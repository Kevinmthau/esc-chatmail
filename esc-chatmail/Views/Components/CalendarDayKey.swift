import SwiftUI

private struct CalendarDayKey: EnvironmentKey {
    /// Today in the current calendar, worked out where it is read: a view outside the two lists
    /// draws its timestamp for the day it is drawn on, as before.
    static var defaultValue: CalendarDay {
        CalendarDay(now: Date(), calendar: .current)
    }
}

extension EnvironmentValues {
    /// The day the conversation rows' timestamps are drawn for. Each list sets it on its own
    /// `List` with `calendarDayClock()` (the iOS `ConversationListView` and the Mac's
    /// `MacConversationSidebar`), never above it and never from a clock the list view holds:
    /// the open chat must not be re-evaluated at a change of day.
    var calendarDay: CalendarDay {
        get { self[CalendarDayKey.self] }
        set { self[CalendarDayKey.self] = newValue }
    }
}
