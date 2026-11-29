import Foundation

/// One JSON file the user can share from the app: the app's version, the OS, every record
/// `DiagnosticsRecordStore` keeps, and the last background-task runs
/// (`BackgroundRunJournal`, iOS). It is made when the user shares it
/// (`DiagnosticsReportFile`), and goes only where the user sends it.
///
/// It names no account and holds no mail: the records are MetricKit payloads already cut
/// down to `DiagnosticsPayloadProjection`'s allowlist. Logs are not included: a shipped
/// build keeps warnings and errors only in the unified log, which holds identifiers the
/// redaction allowlist lets through, and a sysdiagnose is the way to collect it.
///
/// `health` is `MailboxHealthSnapshot` (architecture review 2026-11, observability-errors#3),
/// read when the report is made, and these fields and nothing else. Each value is a number, or
/// `"unreadable"` where its read failed, never 0 for a failed read:
/// - `availability`: `available`, or `signedOut` or `leaseRefused`, when it is the only field.
///   `signedOut` is no published session (a held account included). A session whose credentials
///   were revoked is still read: its mail is still on the device, it is this account's, and why
///   it stopped syncing is what the counts help tell;
/// - `messages`, `conversations`: rows;
/// - `evictedBodies`, `evictedOriginals`: messages whose body, and attachments whose original,
///   the content eviction pass removed (`Message.bodyEvicted`, `Attachment.originalEvicted`);
/// - `attachmentsByState`: attachment rows by `Attachment.State` (`queued`, `uploading`,
///   `uploaded`, `failed`, `downloaded`), and `other` for a state no case names; they sum to the
///   attachment rows;
/// - `syncLedger`: `AbandonedSyncMessage` rows `deferred`, `exhausted`, `stalled` and `abandoned`,
///   disjoint and summing to the ledger: `abandoned` is every row that is none of the other three;
/// - `pendingActionsByStatus`: pending actions by `PendingAction.Status` (`pending`,
///   `processing`, `failed`, `completed`, `abandoned`);
/// - `outboundSends`: send records `sending`, `deliveryUnknown`, `notSent`;
/// - `syncFailureStrikes`: the escape hatch's strike count for the account signed in;
/// - `accountCursorStored`: 1 where the Account row holds a history cursor, else 0;
/// - `secondsSinceLastSuccessfulSync`: null where none is recorded, negative where the stamp is
///   ahead of the device's clock;
/// - `storeFileBytes`, `storeWriteAheadLogBytes`: the store's `.sqlite` and `-wal` files;
/// - `volumeFreeBytes`: `StoreVolumeFreeSpace`'s reading, rounded down to 100 MB;
/// - `storeModelOrdinal`, `buildModelOrdinal`: the model ordinal the store was stamped with,
///   and this build's.
/// No identifier, address, subject, name, path or date of a message is in it. Folder sizes of
/// `Messages` and `Attachments` are left out on purpose: on a large mailbox they are a walk of
/// up to 150,000 files while the user waits for the share sheet.
///
/// `storeHygiene` is `StoreHygieneRecord` (architecture review 2026-11, coredata-stack#5): for
/// each job (`historyPurge`, `maintenancePasses`, `orphanFileSweeps`, `analyze`,
/// `contentEviction`) and each path
/// that runs it (`storeMaintenance`, the 6-hour run after a sync; `dailyTask`, the daily
/// background task), the seconds since it last succeeded, or null where it never has. The
/// device's, not the account's, so it is given whatever `health`'s availability.
///
/// `storeLoad` is the store's last deterministic load failure (`StoreLoadFailureRecord`),
/// absent when there is none: `kind` (`migrationFailed` or `storeFromNewerVersion`),
/// `storeModelOrdinal` and `buildModelOrdinal` (null where unknown), `writtenByThisBuild`,
/// the underlying error's `errorDomain` and `errorCode`, `count` (load failures),
/// `secondsSinceFirstFailure` and `secondsSinceLastFailure`, and the space refusals apart:
/// `spaceRefusals` (launches in which the migration was not started for want of space) and
/// `secondsSinceLastSpaceRefusal` (null where none). Ordinals, codes, counts and ages only:
/// not the store's identifier, not a build number, not a date.
enum DiagnosticsReport {
    static let formatVersion = 1

    static func makeData(
        records recordContents: [(name: String, data: Data?)],
        appVersion: String?,
        appBuild: String?,
        osVersion: String,
        generatedAt: Date,
        backgroundRuns: [Any],
        health: [String: Any]? = nil,
        storeHygiene: [String: Any]? = nil,
        storeLoad: [String: Any]? = nil
    ) -> Data {
        let records: [[String: Any]] = recordContents.map { name, data in
            var record: [String: Any] = ["file": name]
            if let data, let payload = try? JSONSerialization.jsonObject(with: data) {
                record["payload"] = payload
            } else {
                record["unreadable"] = true
            }
            return record
        }
        var report: [String: Any] = [
            "formatVersion": formatVersion,
            "generatedAt": ISO8601DateFormatter().string(from: generatedAt),
            "appVersion": appVersion ?? "unknown",
            "appBuild": appBuild ?? "unknown",
            "os": osVersion,
            "records": records,
            "backgroundRuns": backgroundRuns
        ]
        report["health"] = health
        report["storeHygiene"] = storeHygiene
        report["storeLoad"] = storeLoad
        return (try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]))
            ?? Data("{}".utf8)
    }

    /// Writes the report into a folder of its own under `temporaryDirectory/DiagnosticsReport`,
    /// and removes the folders of earlier reports older than `staleReportAge`, so shares do
    /// not pile up, while two at once (or a share sheet still reading the last file) keep
    /// their own files.
    static func writeFile(
        store: DiagnosticsRecordStore,
        bundle: Bundle = .main,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date(),
        health: [String: Any]? = nil,
        storeHygieneRecord: StoreHygieneRecord = .shared
    ) throws -> URL {
        let data = makeData(
            records: store.recordContents(),
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            appBuild: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            generatedAt: now,
            backgroundRuns: backgroundRunsForReport(),
            health: health,
            storeHygiene: storeHygieneRecord.jsonObject(now: now),
            storeLoad: StoreLoadFailureRecord.shared.jsonObject(now: now)
        )
        let parent = temporaryDirectory.appendingPathComponent("DiagnosticsReport", isDirectory: true)
        removeStaleReports(in: parent, now: now)
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let url = directory.appendingPathComponent("MushMail Diagnostics \(formatter.string(from: now)).json")
        try data.write(to: url, options: [.atomic])
        return url
    }

    /// The background-task journal (`BackgroundRunJournal`) as JSON values. iOS only: the
    /// Mac has no background tasks.
    static func backgroundRunsForReport() -> [Any] {
        #if os(iOS)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(BackgroundRunJournal.shared.entries()),
              let runs = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        return runs
        #else
        return []
        #endif
    }

    static let staleReportAge: TimeInterval = 10 * 60

    /// Removes the report folders in `parent` made more than `staleReportAge` ago. Only
    /// folders directly in `parent`, which this type alone writes.
    static func removeStaleReports(in parent: URL, now: Date) {
        let fileManager = FileManager.default
        let folders = (try? fileManager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for folder in folders {
            // A folder whose age cannot be read is treated as new: removing it could be
            // removing another share's file while it is read.
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
            if now.timeIntervalSince(created) > staleReportAge {
                try? fileManager.removeItem(at: folder)
            }
        }
    }
}
