import Foundation

/// Where each of the content eviction pass's two passes stopped: the received date of the last
/// row it read, kept across runs (`ContentEvictionPass`).
///
/// The candidates are read oldest first along the index on `internalDate`, and a row the pass
/// removed the files of stays in that range with its marker set, so a pass that started from the
/// oldest message every run read every row it had already done before it reached one it had not:
/// on the S2 store a read of the whole range took 0.3 to 0.6 s on the simulator (with and without
/// statistics), which is a run's whole budget on a slower device, so a first backlog would have
/// cleared a hundred rows a run. So a pass resumes at its cursor (rows at or after it), and
/// forgets it once it finds nothing more: the next run then reads from the oldest again, which is
/// how a row the pass left behind meanwhile (one a draft or a send held, which no longer does) is
/// reached. A pass that stopped keeps its cursor: what it did before it stopped is done.
///
/// The device's, like the grace anchor. A sign-out's new store can start with a cursor the old
/// one left; its rows older than that are reached once the pass has found nothing after it, a
/// delay of a run, never a removal it should not make.
struct ContentEvictionCursor: Sendable {
    enum Pass: String, Sendable {
        case attachmentOriginals
        case bodies
    }

    /// UserDefaults is thread-safe; `nonisolated(unsafe)` because it is not `Sendable`.
    nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    static func key(for pass: Pass) -> String {
        "contentEviction.cursor.\(pass.rawValue)"
    }

    func cursor(for pass: Pass) -> Date? {
        (defaults.object(forKey: Self.key(for: pass)) as? Double).map(Date.init(timeIntervalSince1970:))
    }

    func set(_ cursor: Date, for pass: Pass) {
        defaults.set(cursor.timeIntervalSince1970, forKey: Self.key(for: pass))
    }

    func clear(_ pass: Pass) {
        defaults.removeObject(forKey: Self.key(for: pass))
    }
}
