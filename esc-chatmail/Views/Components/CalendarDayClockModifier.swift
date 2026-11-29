import SwiftUI

/// Holds a `CalendarDayClock` and sets its day in the environment of the view it modifies
/// (`calendarDay`). Each conversation list applies it to its own `List`
/// (`View.calendarDayClock()`).
///
/// A modifier of its own, not a `@StateObject` of the list view: an object a view holds re-runs
/// that view's body when it publishes, and the iOS list's body holds its `navigationDestination`,
/// so a new day could rebuild the open `ChatView` (review of gap-wall-clock-time#5). Here a new
/// day re-runs this modifier's body alone, and SwiftUI hands the new value to the views below
/// that read it: the rows' `ConversationRowTimestamp`.
struct CalendarDayClockModifier: ViewModifier {
    @StateObject private var clock = CalendarDayClock()

    func body(content: Content) -> some View {
        content.environment(\.calendarDay, clock.day)
    }
}

extension View {
    /// Redraws the row timestamps below at a new day (`CalendarDayClockModifier`).
    func calendarDayClock() -> some View {
        modifier(CalendarDayClockModifier())
    }
}
