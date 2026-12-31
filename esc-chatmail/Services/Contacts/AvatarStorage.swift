import Foundation

/// The folder earlier builds kept contact photos in. Nothing writes a file there any more: a
/// photo is the live Contacts match's (`ProfilePhotoResolver`). What is left removes the
/// folder (`RetiredContactAvatarFiles`, a sign-out) and reads a stored `file://` URL.
actor AvatarStorage {
    static let shared = AvatarStorage(
        avatarsDirectory: (
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
        ).appendingPathComponent("Avatars")
    )

    private nonisolated let avatarsDirectory: URL
    private let fileManager = FileManager.default

    /// The app uses `shared`. A test gives a directory of its own.
    init(avatarsDirectory: URL) {
        self.avatarsDirectory = avatarsDirectory
        Self.createDirectoryIfNeeded(at: avatarsDirectory)
    }

    private static func createDirectoryIfNeeded(at directory: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            FileSystemErrorHandler.createDirectory(at: directory, category: .general)
        }
        // Contact photos are fetched again. Marked on every call: `deleteAllAvatars` makes
        // the directory again, and the mark is the directory's own (`BackupExclusion`).
        BackupExclusion.exclude(directory)
    }

    // MARK: - Public API

    /// Loads avatar image data from a file:// URL
    func loadAvatar(from urlString: String) -> Data? {
        guard urlString.hasPrefix("file://"),
              let url = URL(string: urlString) else {
            return nil
        }

        return FileSystemErrorHandler.loadData(from: url, category: .general)
    }

    /// Deletes all cached avatars
    func deleteAllAvatars() {
        FileSystemErrorHandler.removeItem(at: avatarsDirectory, category: .general)
        Self.createDirectoryIfNeeded(at: avatarsDirectory)
    }

    /// Removes the folder of cached avatars and does not make it again, answering whether
    /// it is gone: nothing writes an avatar file any more (`RetiredContactAvatarFiles`).
    /// The same removal as `deleteAllAvatars`, which a sign-out runs.
    func removeAvatarsDirectory() -> Bool {
        FileSystemErrorHandler.removeItem(at: avatarsDirectory, category: .general)
        return !fileManager.fileExists(atPath: avatarsDirectory.path)
    }
}
