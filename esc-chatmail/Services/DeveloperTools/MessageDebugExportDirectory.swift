import Foundation

/// The one place Developer Tools writes files: `tmp/MessageDebugExports/<UUID>/`, a folder per
/// sheet, so the share sheet reads a real file and two exports never share one.
///
/// Every file here is mail (a raw message, its HTML, a debug package), so it never outlives its
/// use: the sheet removes its folder when it closes (`remove(_:)`), each new folder removes the
/// ones older than `staleAge` first (a sheet the app was killed under), and a sign-out removes
/// them all (`AuthSession.clearMailDerivedCaches`). The folder is in `tmp`, which the system
/// also purges and backups leave out.
enum MessageDebugExportDirectory {
    static let folderName = "MessageDebugExports"
    static let staleAge: TimeInterval = 30 * 60

    static func parent(in temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> URL {
        temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    /// A new, empty folder of its own, after removing stale ones.
    static func makeFolder(
        in temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date()
    ) throws -> URL {
        let parent = parent(in: temporaryDirectory)
        removeStale(in: parent, now: now)
        let folder = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Writes `data` as `filename` into `folder`, readable by the owner alone.
    static func write(_ data: Data, named filename: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(sanitized(filename), isDirectory: false)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        return url
    }

    static func remove(_ folder: URL) {
        guard folder.deletingLastPathComponent().lastPathComponent == folderName else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Every export, for a sign-out.
    static func removeAll(in temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        try? FileManager.default.removeItem(at: parent(in: temporaryDirectory))
    }

    static func removeStale(in parent: URL, now: Date) {
        let fileManager = FileManager.default
        guard let folders = try? fileManager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for folder in folders {
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if now.timeIntervalSince(created) > staleAge {
                try? fileManager.removeItem(at: folder)
            }
        }
    }

    /// A file name with no path separator or leading dot.
    static func sanitized(_ filename: String) -> String {
        let cleaned = filename
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? "export" : cleaned
    }
}
