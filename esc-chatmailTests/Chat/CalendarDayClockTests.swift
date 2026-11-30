import Combine
import XCTest
@testable import esc_chatmail

/// `CalendarDayClock` publishes a new day after midnight and after a clock or zone change, and
/// nothing on a return the same day (architecture review 2026-11, gap-wall-clock-time#5,
/// mac-platform#5). Its notifications are posted to a center of the test's own, on the main
/// thread, where an observer on the main queue runs before `post` returns (measured on macOS
/// 27.2); each test that expects nothing has a control in which the same post publishes.
@MainActor
final class CalendarDayClockTests: XCTestCase {
    private var center: NotificationCenter!
    private var now: Date!
    private var calendar: Calendar!
    private var timeZoneRereads = 0
    private var published: [CalendarDay] = []
    private var subscription: AnyCancellable?

    override func setUp() async throws {
        try await super.setUp()
        center = NotificationCenter()
        calendar = Self.newYorkCalendar
        // Wednesday 18 November 2026, 11:58 PM in New York.
        now = date(2026, 11, 18, 23, 58)
        timeZoneRereads = 0
        published = []
    }

    override func tearDown() async throws {
        subscription = nil
        try await super.tearDown()
    }

    func testDayChanged_pastMidnight_publishesTheNewDayOnce() {
        let clock = makeClock()
        XCTAssertEqual(clock.day.startOfToday, date(2026, 11, 18, 0, 0), "Precondition")

        now = date(2026, 11, 19, 0, 0)
        center.post(name: .NSCalendarDayChanged, object: nil)
        center.post(name: .NSCalendarDayChanged, object: nil)

        // Revert-check: dropping `guard current != day` from `refresh` publishes the same day
        // twice.
        XCTAssertEqual(published.map(\.startOfToday), [date(2026, 11, 19, 0, 0)])
        XCTAssertEqual(clock.day.startOfToday, date(2026, 11, 19, 0, 0))
    }

    func testActivation_onTheSameDay_publishesNothing() {
        let clock = makeClock()

        now = date(2026, 11, 18, 23, 59)
        center.post(name: Self.activation, object: nil)
        XCTAssertTrue(published.isEmpty)

        // Control: the same post on the next day publishes it.
        now = date(2026, 11, 19, 8, 0)
        center.post(name: Self.activation, object: nil)
        XCTAssertEqual(published.map(\.startOfToday), [date(2026, 11, 19, 0, 0)])
        XCTAssertEqual(clock.day.startOfToday, date(2026, 11, 19, 0, 0))
    }

    func testClockSetBack_toTheDayBefore_publishesThatDay() {
        let clock = makeClock()

        now = date(2026, 11, 17, 12, 0)
        center.post(name: .NSSystemClockDidChange, object: nil)

        XCTAssertEqual(published.map(\.startOfToday), [date(2026, 11, 17, 0, 0)])
        XCTAssertEqual(clock.day.startOfToday, date(2026, 11, 17, 0, 0))
        XCTAssertEqual(timeZoneRereads, 0, "A clock change keeps the zone")
    }

    /// At 11:58 PM in New York it is already Thursday in London.
    func testZoneChange_rereadsTheSystemZone_andPublishesTheNewZonesDay() throws {
        let clock = makeClock()
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        calendar.timeZone = london

        center.post(name: .NSSystemTimeZoneDidChange, object: nil)

        // Revert-check: dropping `resetSystemTimeZone()` from `refresh` leaves this 0, and in the
        // app the calendar keeps the zone Foundation read before.
        XCTAssertEqual(timeZoneRereads, 1)
        XCTAssertEqual(published.count, 1)
        XCTAssertEqual(clock.day.calendar.timeZone, london)
        XCTAssertEqual(clock.day.startOfToday, calendar.startOfDay(for: now))
    }

    func testPlatformTriggers_rereadTheZoneOnAZoneChange_andObserveTheDayAndTheClock() {
        let triggers = CalendarDayClock.platformTriggers
        func trigger(_ name: Notification.Name) -> CalendarDayClock.Trigger? {
            triggers.first { $0.name == name }
        }

        // Revert-check: `rereadsSystemTimeZone: false` on the zone change's platform trigger
        // fails this.
        XCTAssertEqual(trigger(.NSSystemTimeZoneDidChange)?.rereadsSystemTimeZone, true)
        XCTAssertEqual(trigger(.NSCalendarDayChanged)?.rereadsSystemTimeZone, false)
        XCTAssertEqual(trigger(.NSSystemClockDidChange)?.rereadsSystemTimeZone, false)
        XCTAssertNotNil(trigger(PlatformNotificationNames.applicationDidBecomeActive))
    }

    func testClock_isFreedWithItsList() {
        weak var freed: CalendarDayClock?
        do {
            let clock = makeClock()
            freed = clock
            subscription = nil
        }

        // Revert-check: capturing `self` strongly in the observer's block keeps the clock alive
        // for as long as the center is.
        XCTAssertNil(freed)
        center.post(name: .NSSystemTimeZoneDidChange, object: nil)
        XCTAssertEqual(timeZoneRereads, 0)
    }

    /// Only the timestamp leaves read the day: the rows' (`ConversationRowTimestamp`), and in the
    /// transcript the bubbles' (`MessageMetadata`) and the time lines' labels
    /// (`ChatTimestampSeparator`; gap-wall-clock-time#5's rest). The two lists set it on their
    /// `List`, and the transcript on its own scroll view, each through the modifier that holds
    /// the clock: never the open chat's body or the split view around it, whose rows must not
    /// change after they mount, never through `ConversationSnapshot`, and never from a clock
    /// the list view holds, whose publish re-runs that view's body and with it the iOS list's
    /// `navigationDestination`.
    ///
    /// HONEST SCOPE: from source. SwiftUI's redraw of a leaf at a new day is not observed here,
    /// and that a new day re-evaluates no bubble around its timestamp is SwiftUI's environment
    /// tracking, not measured; nothing in the test host shows a list or a chat across midnight.
    func testDay_isReadByTheTimestampLeavesAlone_andSetOnTheListsAndTheTranscript() throws {
        // Revert-check: the row drawing `Text(TimestampFormatter.format(date))` itself again
        // fails this, and so does a list holding the clock as a `@StateObject` again.
        let leaf = try repositorySource("esc-chatmail/Views/Chat/ConversationRowTimestamp.swift")
        XCTAssertTrue(leaf.contains("TimestampFormatter.format(date, now: Date(), calendar: calendarDay.calendar)"))

        let row = try repositorySource("esc-chatmail/Views/Chat/ConversationRowView.swift")
        XCTAssertTrue(row.contains("ConversationRowTimestamp(date: date)"))
        XCTAssertFalse(row.contains("TimestampFormatter.format("), "The row draws its time through the leaf")

        for list in [
            "esc-chatmail/Views/Main/ConversationListView.swift",
            "esc-chatmail/Platform/MacConversationSidebar.swift",
            // The transcript's own, on its scroll view (gap-wall-clock-time#5's rest).
            "esc-chatmail/Views/Chat/ChatMessagesView.swift"
        ] {
            XCTAssertTrue(try repositorySource(list).contains(".calendarDayClock()"), list)
        }
        var clockHolders: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            if try repositorySource(path).contains("CalendarDayClock()") {
                clockHolders.append(path)
            }
        }
        XCTAssertEqual(clockHolders, ["esc-chatmail/Views/Components/CalendarDayClockModifier.swift"])

        var readers: [String] = []
        for path in try repositorySwiftFilePaths(under: "esc-chatmail") {
            if try repositorySource(path).contains("\\.calendarDay") {
                readers.append(path)
            }
        }
        XCTAssertEqual(readers, [
            "esc-chatmail/Views/Chat/ChatTimestampSeparator.swift",
            "esc-chatmail/Views/Chat/ConversationRowTimestamp.swift",
            "esc-chatmail/Views/Components/CalendarDayClockModifier.swift",
            "esc-chatmail/Views/Components/MessageMetadata.swift"
        ])
        // The transcript's leaves draw their labels from the day, never a bare `format(date)`.
        // Revert-check: `MessageMetadata` drawing `Text(TimestampFormatter.format(date))` again
        // fails this.
        let metadata = try repositorySource("esc-chatmail/Views/Components/MessageMetadata.swift")
        XCTAssertTrue(metadata.contains("TimestampFormatter.format(date, now: Date(), calendar: calendarDay.calendar)"))
        let separator = try repositorySource("esc-chatmail/Views/Chat/ChatTimestampSeparator.swift")
        XCTAssertTrue(separator.contains("calendar: calendarDay.calendar,"))
    }

    // MARK: - Helpers

    private static let activation = Notification.Name("CalendarDayClockTests.activation")

    private static let newYorkCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }()

    private func makeClock() -> CalendarDayClock {
        let clock = CalendarDayClock(
            triggers: [
                .init(center: center, name: .NSCalendarDayChanged, rereadsSystemTimeZone: false),
                .init(center: center, name: .NSSystemClockDidChange, rereadsSystemTimeZone: false),
                .init(center: center, name: .NSSystemTimeZoneDidChange, rereadsSystemTimeZone: true),
                .init(center: center, name: Self.activation, rereadsSystemTimeZone: false)
            ],
            now: { [unowned self] in now },
            calendar: { [unowned self] in calendar },
            resetSystemTimeZone: { [unowned self] in timeZoneRereads += 1 }
        )
        subscription = clock.$day.dropFirst().sink { [unowned self] day in published.append(day) }
        return clock
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        Self.newYorkCalendar.date(
            from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        )!
    }
}
