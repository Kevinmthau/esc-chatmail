import Foundation

/// Utility for safe file system operations with automatic error logging.
/// Replaces silent `try?` patterns with explicit error handling.
///
/// A warning names a file by `Log.hashIdentifier` of its name, never the name
/// or its path, and carries the error's redacted chain (architecture review
/// 2026-11, security-privacy#4). Release keeps warnings in the unified log, and
/// these names are account data: an avatar's file name is base64 of the
/// address it shows (`AvatarStorage`), and an attachment's is its Gmail ID.
/// The hash still lets two lines about one file be read together. Debug lines
/// keep the name: a Release build drops them.
///
/// Usage:
/// ```swift
/// // Instead of:
/// try? FileManager.default.createDirectory(at: url, ...)
///
/// // Use:
/// FileSystemErrorHandler.createDirectory(at: url, category: .attachment)
/// ```
enum FileSystemErrorHandler {

    private static let fileManager = FileManager.default
    private static var loggedExpectedMisses = Set<String>()
    private static let expectedMissesLock = NSLock()

    /// Logs expected misses only once per key per launch to avoid debug-log spam.
    private static func logExpectedMissOnce(key: String, message: @autoclosure () -> String, category: LogCategory) {
        expectedMissesLock.lock()
        if loggedExpectedMisses.count > 2_000 {
            loggedExpectedMisses.removeAll(keepingCapacity: true)
        }
        let shouldLog = loggedExpectedMisses.insert(key).inserted
        expectedMissesLock.unlock()

        guard shouldLog else { return }
        Log.debug(message(), category: category)
    }

    // MARK: - Directory Operations

    /// Creates a directory at the specified URL with intermediate directories.
    /// - Parameters:
    ///   - url: The URL at which to create the directory
    ///   - category: The log category for error reporting
    /// - Returns: `true` if the directory was created or already exists, `false` on failure
    @discardableResult
    static func createDirectory(at url: URL, category: LogCategory) -> Bool {
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return true
        } catch {
            Log.warning(
                "Failed to create directory \(hashed: url.lastPathComponent): \(error: error)",
                category: category
            )
            return false
        }
    }

    // MARK: - File Removal

    /// Removes the item at the specified URL.
    /// Logs a warning if the removal fails (except for "file not found" which is expected).
    /// - Parameters:
    ///   - url: The URL of the item to remove
    ///   - category: The log category for error reporting
    static func removeItem(at url: URL, category: LogCategory) {
        do {
            try fileManager.removeItem(at: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
            // File doesn't exist - this is often expected.
            logExpectedMissOnce(
                key: "remove-url:\(url.path)",
                message: "Item to remove does not exist: \(url.lastPathComponent)",
                category: category
            )
        } catch {
            Log.warning(
                "Failed to remove item \(hashed: url.lastPathComponent): \(error: error)",
                category: category
            )
        }
    }

    // MARK: - Data Loading

    /// Loads data from the specified URL.
    /// - Parameters:
    ///   - url: The URL to load data from
    ///   - category: The log category for error reporting
    /// - Returns: The data if successfully loaded, `nil` on failure
    static func loadData(from url: URL, category: LogCategory) -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            // File not found is often expected (cache miss).
            logExpectedMissOnce(
                key: "load:\(url.path)",
                message: "File not found: \(url.lastPathComponent)",
                category: category
            )
            return nil
        } catch {
            Log.warning(
                "Failed to load data from \(hashed: url.lastPathComponent): \(error: error)",
                category: category
            )
            return nil
        }
    }

    // MARK: - Data Writing

    /// Writes data to the specified URL.
    /// - Parameters:
    ///   - data: The data to write
    ///   - url: The URL to write to
    ///   - options: Writing options (default: .atomic for safety)
    ///   - category: The log category for error reporting
    /// - Returns: `true` if successfully written, `false` on failure
    @discardableResult
    static func writeData(_ data: Data, to url: URL, options: Data.WritingOptions = .atomic, category: LogCategory) -> Bool {
        do {
            try data.write(to: url, options: options)
            return true
        } catch {
            Log.warning(
                "Failed to write data to \(hashed: url.lastPathComponent): \(error: error)",
                category: category
            )
            return false
        }
    }

    // MARK: - Directory Contents

    /// Lists the contents of a directory.
    /// - Parameters:
    ///   - url: The directory URL
    ///   - category: The log category for error reporting
    /// - Returns: Array of URLs for items in the directory, or empty array on failure
    static func contentsOfDirectory(at url: URL, category: LogCategory) -> [URL] {
        do {
            return try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        } catch {
            Log.debug("Failed to list contents of \(url.lastPathComponent)", category: category)
            return []
        }
    }
}
