import Foundation

/// The store's last deterministic load failure, kept across launches (architecture review
/// 2026-11, coredata-stack#3). A failed migration latches for the rest of the process
/// (`CoreDataStack.isDeterministicLoadFailure`), but each new process tried again, a
/// background task's included, so a large store whose migration kept failing ran it again
/// at every wake until the user opened the app. With this record a background launch
/// declines before it opens the store (`AppStartupBootstrap.preparePersistenceForBackgroundTask`),
/// and Share Diagnostics says what failed (`DiagnosticsReport`'s `storeLoad`).
///
/// One entry, for the store as its metadata names it (`NSStoreUUIDKey`), written when a load
/// latches `.migrationFailed` or `.storeFromNewerVersion`, or when the foreground does not start
/// a migration below its free-space floor, and removed by a load that attaches the store. It counts only for the store and the build it was written for
/// (`matchingEntry`): a new store (a Reset Mailbox) or another build (which may have fixed
/// the migration) is tried again. The build is `CFBundleVersion`, which Xcode Cloud numbers
/// for every shipped build; a local development build is always 1, so one dev build's record
/// is not voided by the next, and background work on a dev install keeps declining that store
/// until a foreground load succeeds and removes the record (accepted: dev installs only). The foreground still makes one attempt each process, and
/// Try Again another.
///
/// The device's and not the account's: it holds ordinals, an error's domain and code, a
/// count and two dates, no mail, so a sign-out leaves it. Hosted unit tests get a throwaway
/// defaults suite from `.shared`.
///
/// `@unchecked Sendable`: `lock` serializes every read and write of the stored entry; the
/// stored properties are immutable.
final class StoreLoadFailureRecord: @unchecked Sendable {
    enum Kind: String, Codable, Sendable {
        /// The migration to this build's model failed (`PersistentStoreLoadError.migrationFailed`).
        case migrationFailed
        /// The store was written by a newer model (`PersistentStoreLoadError.storeFromNewerVersion`).
        case storeFromNewerVersion
        /// The foreground did not start the store's migration below its free-space floor
        /// (`StoreMigrationSpaceRefusal`); nothing was opened.
        case insufficientSpaceForMigration
    }

    struct Entry: Codable, Equatable, Sendable {
        /// The store's `NSStoreUUIDKey`.
        let storeIdentifier: String
        let kind: Kind
        /// The model ordinal the store was stamped with, nil for a store written before the stamp.
        let storeModelOrdinal: Int?
        /// This build's model ordinal when the failure was written.
        let buildModelOrdinal: Int?
        /// `CFBundleVersion` of the build the failure was written by.
        let buildVersion: String?
        /// The underlying error's domain and code: a system name and a number, no message.
        let errorDomain: String
        let errorCode: Int
        /// Failures of this store with this build, counted across launches.
        let count: Int
        let firstFailureAt: Date
        let lastFailureAt: Date
    }

    static let defaultsKey = "storeLoadFailureRecord.v1"

    static let shared: StoreLoadFailureRecord = RuntimeEnvironment.isRunningUnitTests
        ? StoreLoadFailureRecord(defaults: UserDefaults(suiteName: "StoreLoadFailureRecord.unitTests.\(UUID().uuidString)")!)
        : StoreLoadFailureRecord(defaults: .standard)

    private let defaults: UserDefaults
    /// This build's `CFBundleVersion`.
    private let buildVersion: String?
    private let lock = NSLock()

    init(
        defaults: UserDefaults,
        buildVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    ) {
        self.defaults = defaults
        self.buildVersion = buildVersion
    }

    /// The stored entry, whatever store and build it was written for.
    func entry() -> Entry? {
        lock.withLock { entryLocked() }
    }

    /// How many times the stored entry's store has failed with this build, or nil when the
    /// entry is another build's or there is none. For the launch screen, which knows the
    /// failure but not the store's identifier; there is one store, and one entry.
    func failureCountForThisBuild() -> Int? {
        lock.withLock {
            guard let entry = entryLocked(), entry.buildVersion == buildVersion else { return nil }
            return entry.count
        }
    }

    /// The stored entry when it is for this store and this build, else nil.
    func matchingEntry(storeIdentifier: String?) -> Entry? {
        guard let storeIdentifier else { return nil }
        return lock.withLock {
            guard let entry = entryLocked(),
                  entry.storeIdentifier == storeIdentifier,
                  entry.buildVersion == buildVersion else {
                return nil
            }
            return entry
        }
    }

    /// Records a failure of the store named `storeIdentifier`. A failure of the same store
    /// with the same build adds to the count; any other replaces the entry.
    func recordFailure(
        storeIdentifier: String,
        kind: Kind,
        storeModelOrdinal: Int?,
        buildModelOrdinal: Int?,
        error: Error,
        at date: Date = Date()
    ) {
        let nsError = error as NSError
        lock.withLock {
            let earlier = entryLocked().flatMap { entry in
                entry.storeIdentifier == storeIdentifier && entry.buildVersion == buildVersion ? entry : nil
            }
            let entry = Entry(
                storeIdentifier: storeIdentifier,
                kind: kind,
                storeModelOrdinal: storeModelOrdinal,
                buildModelOrdinal: buildModelOrdinal,
                buildVersion: buildVersion,
                errorDomain: nsError.domain,
                errorCode: nsError.code,
                count: (earlier?.count ?? 0) + 1,
                firstFailureAt: earlier?.firstFailureAt ?? date,
                lastFailureAt: date
            )
            guard let data = try? JSONEncoder().encode(entry) else { return }
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Removes the entry: the store has loaded.
    func clear() {
        lock.withLock {
            guard defaults.object(forKey: Self.defaultsKey) != nil else { return }
            defaults.removeObject(forKey: Self.defaultsKey)
        }
    }

    /// The entry for Share Diagnostics: its kind, ordinals, error code, count and ages, and
    /// whether it was written by this build. No identifier and no date: the store's UUID and
    /// the build number stay out, and the dates are ages in seconds. Nil when there is none.
    func jsonObject(now: Date = Date()) -> [String: Any]? {
        guard let entry = entry() else { return nil }
        return [
            "kind": entry.kind.rawValue,
            "storeModelOrdinal": entry.storeModelOrdinal.map { $0 as Any } ?? NSNull(),
            "buildModelOrdinal": entry.buildModelOrdinal.map { $0 as Any } ?? NSNull(),
            "writtenByThisBuild": entry.buildVersion == buildVersion,
            "errorDomain": entry.errorDomain,
            "errorCode": entry.errorCode,
            "count": entry.count,
            "secondsSinceFirstFailure": Int(now.timeIntervalSince(entry.firstFailureAt).rounded(.down)),
            "secondsSinceLastFailure": Int(now.timeIntervalSince(entry.lastFailureAt).rounded(.down))
        ]
    }

    private func entryLocked() -> Entry? {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }
}
