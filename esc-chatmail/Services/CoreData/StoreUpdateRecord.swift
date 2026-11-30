import Foundation

/// The store whose update has started and has not been seen to finish, kept across launches,
/// so a launch reads it as a store to update even where its header already says otherwise
/// (architecture review 2026-11, coredata-stack#3 step 5, with model 10's conversion).
///
/// An update is a migration and the load's own conversion after it (`SystemLabelFlagConversion`,
/// run inside the load before it is reported). The migration commits the new model's header
/// first, so a process killed during the conversion (the user swiping the app away while
/// "Updating your mailbox…" is up) leaves a store the preflight reads as `.compatible`, though
/// most of its update is still to run. Read as compatible, the next foreground launch would run
/// the rest with no update screen, no background time and no free-space floor
/// (`ForegroundStoreLoader`), and a background launch would run it inside a task's budget, which
/// is what `BackgroundStoreAdmission` exists to stop. So the preflight reads a store named here
/// as one whose update has not finished (`StoreMigrationPreflight.Verdict.unfinishedUpdate`).
///
/// One entry, for the store as its header names it (`NSStoreUUIDKey`, which a lightweight
/// migration keeps: `SystemLabelFlagsV10MigrationTests` checks it). Written by the foreground
/// before a load that migrates, and by the conversion before it changes anything; removed by a
/// load that attaches the store, which is reported only once the conversion has finished. A
/// store this entry does not name (a Reset Mailbox's new one) is not affected, and its first
/// load removes the entry.
///
/// The device's and not the account's: it holds a store's identifier and a date, no mail, and
/// nothing of the account boundary removes it. A sign-out's or a Reset Mailbox's store reset
/// does, through the load that attaches the new store, as any such load does. Hosted unit tests
/// get a throwaway defaults suite from `.shared`.
///
/// `@unchecked Sendable`: `lock` serializes every read and write of the stored entry; the
/// stored properties are immutable.
final class StoreUpdateRecord: @unchecked Sendable {
    struct Entry: Codable, Equatable, Sendable {
        /// The store's `NSStoreUUIDKey`.
        let storeIdentifier: String
        let startedAt: Date
    }

    static let defaultsKey = "storeUpdateRecord.v1"

    static let shared: StoreUpdateRecord = RuntimeEnvironment.isRunningUnitTests
        ? StoreUpdateRecord(defaults: UserDefaults(suiteName: "StoreUpdateRecord.unitTests.\(UUID().uuidString)")!)
        : StoreUpdateRecord(defaults: .standard)

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The stored entry, whatever store it names.
    func entry() -> Entry? {
        lock.withLock { entryLocked() }
    }

    /// Whether the store named `storeIdentifier` has an update that started and was not seen to
    /// finish.
    func isUnfinished(storeIdentifier: String) -> Bool {
        lock.withLock { entryLocked()?.storeIdentifier == storeIdentifier }
    }

    /// Records that an update of the store named `storeIdentifier` is starting. Kept as it is when
    /// it already names that store, so the date is the first attempt's.
    func markStarted(storeIdentifier: String, at date: Date = Date()) {
        lock.withLock {
            guard entryLocked()?.storeIdentifier != storeIdentifier,
                  let data = try? JSONEncoder().encode(Entry(storeIdentifier: storeIdentifier, startedAt: date)) else {
                return
            }
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Removes the entry: a load has attached the store, its conversion done.
    func clear() {
        lock.withLock {
            guard defaults.object(forKey: Self.defaultsKey) != nil else { return }
            defaults.removeObject(forKey: Self.defaultsKey)
        }
    }

    private func entryLocked() -> Entry? {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }
}
