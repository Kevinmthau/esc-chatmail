import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Publishes the `CalendarDay` the conversation lists draw their row timestamps for, and
/// publishes again only when it changes: at midnight, when the clock or the time zone is
/// changed, and when the app comes back (becomes active, and on the Mac wakes) on another day
/// than the one drawn (architecture review 2026-11, gap-wall-clock-time#5, mac-platform#5).
///
/// A row's timestamp is worked out when its body runs, and a row's body runs again only when
/// its snapshot changes or it remounts. So a list left open past midnight (the Mac sidebar, an
/// iOS app resumed the next morning) kept yesterday's bare "11:40 PM" on every row that got no
/// new mail, which reads as today's. Each list's `List` carries a `CalendarDayClockModifier`,
/// which holds a clock and sets its day in the list's environment (`calendarDay`), so a new day
/// re-runs no list view's body, and only the rows' timestamp leaf reads it
/// (`ConversationRowTimestamp`), so a new day redraws a few texts and nothing else: never the
/// rows' snapshots, the list store or a window reload (the full re-snapshot of every row on the
/// main thread), and never the open chat, whose rows must not change after they mount.
///
/// Its observations are its own, never `MacSystemLifecycleObserver.start`, whose one handler
/// the foreground sync session holds and a second caller would replace.
@MainActor
final class CalendarDayClock: ObservableObject {
    /// A notification after which the day is worked out again.
    struct Trigger {
        let center: NotificationCenter
        let name: Notification.Name
        /// Whether the system time zone is read again first: Foundation keeps the zone it read
        /// until it is told to forget it (`NSTimeZone.resetSystemTimeZone`).
        let rereadsSystemTimeZone: Bool
    }

    @Published private(set) var day: CalendarDay

    private let now: () -> Date
    private let calendar: () -> Calendar
    private let resetSystemTimeZone: () -> Void
    private let observations = NotificationObservations()

    /// The parameters are seams for tests, which post to a center of their own and set now and
    /// the calendar: a notification posted to the default center reaches every observer in the
    /// test host. `triggers` nil is `platformTriggers`, read here on the main actor and not in a
    /// default argument, which is evaluated outside it.
    init(
        triggers: [Trigger]? = nil,
        now: @escaping () -> Date = { Date() },
        calendar: @escaping () -> Calendar = { .current },
        resetSystemTimeZone: @escaping () -> Void = { NSTimeZone.resetSystemTimeZone() }
    ) {
        self.now = now
        self.calendar = calendar
        self.resetSystemTimeZone = resetSystemTimeZone
        self.day = CalendarDay(now: now(), calendar: calendar())
        for trigger in triggers ?? Self.platformTriggers {
            let rereadsSystemTimeZone = trigger.rereadsSystemTimeZone
            let token = trigger.center.addObserver(
                forName: trigger.name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh(rereadingSystemTimeZone: rereadsSystemTimeZone)
                }
            }
            observations.add(token, in: trigger.center)
        }
    }

    /// Works the day out again and publishes it if it is not the one published.
    func refresh(rereadingSystemTimeZone: Bool) {
        if rereadingSystemTimeZone {
            resetSystemTimeZone()
        }
        let current = CalendarDay(now: now(), calendar: calendar())
        guard current != day else { return }
        day = current
    }

    /// The day changed (midnight), the clock or the zone was set, or the app came back. The
    /// return is the last: a day, clock or zone change made while the app was suspended or the
    /// Mac asleep is not counted on to be delivered.
    static var platformTriggers: [Trigger] {
        let center = NotificationCenter.default
        var triggers = [
            Trigger(center: center, name: .NSCalendarDayChanged, rereadsSystemTimeZone: false),
            Trigger(center: center, name: .NSSystemClockDidChange, rereadsSystemTimeZone: false),
            Trigger(center: center, name: .NSSystemTimeZoneDidChange, rereadsSystemTimeZone: true),
            Trigger(
                center: center,
                name: PlatformNotificationNames.applicationDidBecomeActive,
                rereadsSystemTimeZone: false
            )
        ]
        #if canImport(UIKit)
        // UIKit's own: midnight, a carrier's time update, and a change to or from daylight
        // saving time, delivered when a suspended app returns.
        triggers.append(Trigger(
            center: center,
            name: UIApplication.significantTimeChangeNotification,
            rereadsSystemTimeZone: true
        ))
        #elseif canImport(AppKit)
        // A wake is posted to the workspace's center, not the default one.
        triggers.append(Trigger(
            center: NSWorkspace.shared.notificationCenter,
            name: NSWorkspace.didWakeNotification,
            rereadsSystemTimeZone: false
        ))
        #endif
        return triggers
    }
}

/// The clock's notification observations, removed when the clock is freed. A class of its own
/// so that removing them touches nothing of the main-actor clock from its `deinit`.
///
/// `@unchecked Sendable`: `add` is called only from the clock's initializer, on the main actor,
/// and `deinit` runs after the last reference is gone, so the array is never touched from two
/// places at once.
private final class NotificationObservations: @unchecked Sendable {
    private var entries: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    func add(_ token: any NSObjectProtocol, in center: NotificationCenter) {
        entries.append((center, token))
    }

    deinit {
        for entry in entries {
            entry.center.removeObserver(entry.token)
        }
    }
}
