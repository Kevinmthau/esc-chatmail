import Foundation

/// The relative timestamp of a conversation row and of a bubble's metadata: the time for
/// today, "Yesterday", the weekday for two to six days ago, and the date for anything older
/// or ahead of now.
///
/// Days are calendar days, counted as `ChatTimestampSeparatorPolicy.dayForm` counts them (the
/// days between the two dates' starts of day), never 24-hour periods: counted in 24-hour
/// periods, last Wednesday at 8 PM read "Wednesday" on Wednesday morning, which names the day
/// it is read on (architecture review 2026-11, gap-wall-clock-time#5). Everything is read in
/// the calendar handed in, its time zone and locale included, so a list redrawn after a change
/// of zone reads both the day and the time in the new one. The words and the fixed patterns
/// are as before: localized patterns are a decision of their own.
class TimestampFormatter {
    /// One calendar's formatters, made once and never changed after, so formatting with them
    /// needs no lock.
    private struct Formatters {
        let time: DateFormatter
        let weekday: DateFormatter
        let date: DateFormatter
    }

    private static let lock = NSLock()
    /// A handful at most in practice (the current calendar, and the one before a change of
    /// zone), and emptied past `maximumCachedCalendars` all the same.
    nonisolated(unsafe) private static var formattersByCalendar: [Calendar: Formatters] = [:]
    private static let maximumCachedCalendars = 8

    /// The label for `date` now, in the current calendar.
    static func format(_ date: Date) -> String {
        format(date, now: Date(), calendar: .current)
    }

    /// The label for `date` as read at `now` in `calendar`.
    static func format(_ date: Date, now: Date, calendar: Calendar) -> String {
        let formatters = formatters(for: calendar)
        switch daysBetween(date, and: now, calendar: calendar) {
        case 0:
            return formatters.time.string(from: date)
        case 1:
            return "Yesterday"
        case 2...6:
            return formatters.weekday.string(from: date)
        default:
            // A week or more ago, and a day ahead of `now` (a wrong clock, a scheduled
            // message), as before.
            return formatters.date.string(from: date)
        }
    }

    /// How many calendar days `date`'s day is before `now`'s: 0 for the same day, negative for
    /// a day ahead of `now`.
    private static func daysBetween(_ date: Date, and now: Date, calendar: Calendar) -> Int {
        let startOfDate = calendar.startOfDay(for: date)
        let startOfNow = calendar.startOfDay(for: now)
        return calendar.dateComponents([.day], from: startOfDate, to: startOfNow).day ?? Int.max
    }

    private static func formatters(for calendar: Calendar) -> Formatters {
        lock.lock()
        defer { lock.unlock() }
        if let cached = formattersByCalendar[calendar] {
            return cached
        }
        if formattersByCalendar.count >= maximumCachedCalendars {
            formattersByCalendar.removeAll()
        }
        func makeFormatter(_ dateFormat: String) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = calendar.locale ?? .current
            formatter.dateFormat = dateFormat
            return formatter
        }
        let made = Formatters(
            time: makeFormatter("h:mm a"),
            weekday: makeFormatter("EEEE"),
            date: makeFormatter("MM/dd/yy")
        )
        formattersByCalendar[calendar] = made
        return made
    }
}
