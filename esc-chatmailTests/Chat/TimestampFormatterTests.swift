import XCTest
@testable import esc_chatmail

/// `TimestampFormatter.format(_:now:calendar:)` against a fixed now and calendar
/// (architecture review 2026-11, gap-wall-clock-time#5). The calendar's locale is
/// `en_US_POSIX`, so the words are the same on every machine.
final class TimestampFormatterTests: XCTestCase {
    /// Wednesday 18 November 2026, 9:00 AM in New York.
    private lazy var now = date(2026, 11, 18, 9, 0)

    func testFormat_earlierTheSameDay_isTheTime() {
        XCTAssertEqual(format(date(2026, 11, 18, 7, 5)), "7:05 AM")
    }

    func testFormat_yesterdayAfternoon_isYesterday() {
        XCTAssertEqual(format(date(2026, 11, 17, 15, 42)), "Yesterday")
    }

    func testFormat_twoToSixCalendarDaysAgo_isTheWeekday() {
        XCTAssertEqual(format(date(2026, 11, 16, 23, 30)), "Monday")
        XCTAssertEqual(format(date(2026, 11, 12, 20, 0)), "Thursday")
    }

    /// Six days and thirteen hours ago, which is seven calendar days.
    func testFormat_lastWeeksSameWeekdayInTheEvening_isADate() {
        // Revert-check: counting 24-hour periods again (`dateComponents([.day], from: date,
        // to: now)` in place of `daysBetween`'s starts of day) makes this "Wednesday", the
        // name of the day it is read on.
        XCTAssertEqual(format(date(2026, 11, 11, 20, 0)), "11/11/26")
    }

    func testFormat_aDayAheadOfNow_isADate() {
        XCTAssertEqual(format(date(2026, 11, 19, 10, 0)), "11/19/26")
    }

    /// 03:30 UTC on the 18th is 9:15 AM in Kathmandu, the same day as a now of 19:45 there.
    func testFormat_readsTheTimeInTheCalendarsZone() throws {
        var kathmandu = Self.calendar
        kathmandu.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Kathmandu"))
        let date = Date(timeIntervalSince1970: 1_794_972_600) // 2026-11-18 03:30 UTC
        let now = date.addingTimeInterval(10.5 * 3600)

        // Revert-check: leaving `formatter.timeZone = calendar.timeZone` out reads the time in
        // the machine's zone ("10:30 PM" in New York, "3:30 AM" in UTC).
        XCTAssertEqual(TimestampFormatter.format(date, now: now, calendar: kathmandu), "9:15 AM")
        // The same instant is yesterday evening in New York.
        XCTAssertEqual(TimestampFormatter.format(date, now: now, calendar: Self.calendar), "Yesterday")
    }

    // MARK: - Helpers

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }()

    private func format(_ date: Date) -> String {
        TimestampFormatter.format(date, now: now, calendar: Self.calendar)
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        Self.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }
}
