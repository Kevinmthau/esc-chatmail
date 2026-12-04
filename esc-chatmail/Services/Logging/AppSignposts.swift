import os

/// The app's one signposter for Instruments' Points of Interest (architecture review 2026-11,
/// observability-errors#5, concurrency-model#3 step 3): the sync run and its phases, the store
/// maintenance run, the launch, a conversation-wide message action, and the writes the main
/// actor still commits (the optimistic send's graph, its pre-transmission and marker saves, a
/// reply draft's save). Every interval is named by a literal and carries nothing else: no
/// metadata, no identifier, nothing of the mailbox's. The chat's open
/// (`ChatViewPerformanceSignposts`) keeps its own.
///
/// An interval measures where it is begun and ended, with nothing awaited in between that was
/// not awaited before: it is never a reason to add a suspension.
enum AppSignposts {
    private static let signposter = OSSignposter(subsystem: "com.esc.inboxchat", category: .pointsOfInterest)

    /// One begun interval, to hand back to `end`.
    struct Interval: @unchecked Sendable {
        /// `OSSignpostIntervalState` is an immutable token; the struct carries it across a
        /// suspension and nothing writes it.
        fileprivate let name: StaticString
        fileprivate let state: OSSignpostIntervalState
    }

    static func begin(_ name: StaticString) -> Interval {
        Interval(name: name, state: signposter.beginInterval(name))
    }

    static func event(_ name: StaticString) {
        signposter.emitEvent(name)
    }

    static func end(_ interval: Interval) {
        signposter.endInterval(interval.name, interval.state)
    }

    /// `body` inside an interval named `name`.
    static func measure<Value>(_ name: StaticString, _ body: () throws -> Value) rethrows -> Value {
        let interval = begin(name)
        defer { end(interval) }
        return try body()
    }
}
