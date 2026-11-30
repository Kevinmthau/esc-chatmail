import Foundation

/// Whether a directory holds anything, read up to its first entry and no
/// further (architecture review 2026-11, concurrency-model#4, step 2).
///
/// `HTMLContentHandler.hasStoredHTMLFiles` asks this under the HTML boundary's
/// lock, which every body read and write and every context save with something
/// to invalidate also takes. It listed the whole directory there
/// (`contentsOfDirectory`), one name for every stored body, to answer a yes or
/// no; with a store's worth of bodies that held the lock for the whole listing.
/// This reads entries with `readdir` and stops at the first one that is neither
/// `.` nor `..`.
///
/// It answers as the listing did. Every entry counts, a hidden file included
/// (`contentsOfDirectory` with no options lists those too). Only a missing
/// directory is "empty"; any other failure throws, because a directory that
/// cannot be read does not prove nothing is in it.
enum DirectoryEntryProbe {
    static func hasAnyEntry(at directory: URL) throws -> Bool {
        guard let handle = opendir(directory.path) else {
            let code = errno
            if code == ENOENT {
                return false
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { closedir(handle) }
        while true {
            errno = 0
            guard let entry = readdir(handle) else {
                let code = errno
                if code != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
                return false
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                return true
            }
        }
    }
}
