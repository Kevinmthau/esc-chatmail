import Foundation
import CryptoKit

struct AttachmentPaths {
    struct SynthesizedInlinePayload: Sendable {
        let attachmentId: String
        let data: Data
        let filename: String
        let mimeType: String
        let contentId: String?
        let size: Int
    }

    /// CANONICAL directory names — account-boundary inspection and cleanup
    /// (AccountScopedMailboxFileInspector, FreshInstallHandler) reference
    /// these; never duplicate the literals.
    static let attachmentsFolder = "Attachments"
    static let previewsFolder = "Previews"
    /// Legacy caches-directory folder: nothing creates it anymore, it is only
    /// inspected and removed during account cleanup.
    static let legacyAttachmentCacheFolder = "AttachmentCache"
    
    static func setupDirectories() {
        let fileManager = FileManager.default
        guard let appSupportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }

        let attachmentsURL = appSupportURL.appendingPathComponent(attachmentsFolder)
        let previewsURL = appSupportURL.appendingPathComponent(previewsFolder)

        FileSystemErrorHandler.createDirectory(at: attachmentsURL, category: .attachment)
        FileSystemErrorHandler.createDirectory(at: previewsURL, category: .attachment)
        // Both are left out of backups whole, marked on every call, not only when created
        // (`BackupExclusion`). `Attachments` also holds the `local_` originals of attachments
        // the user added, which cannot be downloaded again. They are left out with the store
        // they belong to (`CoreDataStack.leaveStoreFilesOutOfBackups`): restored without it,
        // a `local_` original is a mailbox file with no row, and the isolation gate
        // (`AccountScopedMailboxFileInspector`) answers a restored session with a full reset
        // that moves the mailbox's start to now. Until 2026-11-28 `Attachments` was not
        // marked and only its downloaded files were, one by one, which they still are
        // (`applyBackupPolicy`) (architecture review 2026-11, security-privacy#5).
        BackupExclusion.exclude(attachmentsURL, category: .attachment)
        BackupExclusion.exclude(previewsURL, category: .attachment)
    }

    /// The start of the file name of every attachment stored under a message ID and an
    /// attachment ID (`remoteStorageIdentifier`): a Gmail attachment, or a part of a
    /// received message stored as one. Such a file can be downloaded again.
    private static let remoteStoragePrefix = "remote_"

    /// The start of the file name of every attachment stored under an ID the app made
    /// (`local_<UUID>`): an attachment the user added to a message, the copy a forward makes
    /// of one, and the preview of each. A legacy `local_inline_` file of a received message
    /// starts the same way.
    private static let localStoragePrefix = "local_"

    /// Whether the file at `relativePath`, in `Attachments` or `Previews`, is stored under an
    /// ID the app made: what the user added to a message, a forward's copy of it, or the
    /// preview of either. Such a file cannot be downloaded again. Read from the name alone.
    static func isStoredUnderLocalID(_ relativePath: String) -> Bool {
        (relativePath as NSString).lastPathComponent.hasPrefix(localStoragePrefix)
    }

    /// Whether the file at `relativePath` is an attachment the app can download again.
    /// Read from the name alone, so a sweep can ask it of a file with no row at hand.
    /// A `local_` original of an attachment the user added answers false; so does a file
    /// still on a legacy ID-only path. Neither carries a mark of its own; the directory's
    /// keeps both out of backups (`setupDirectories`).
    static func isRedownloadable(_ relativePath: String) -> Bool {
        guard relativePath.hasPrefix("\(attachmentsFolder)/") else { return false }
        return (relativePath as NSString).lastPathComponent.hasPrefix(remoteStoragePrefix)
    }

    /// The start of every stored path of a file directly in `Attachments` that
    /// `isRedownloadable` answers true for: that rule's spelling for a store predicate, which
    /// cannot read a path's last component (`ContentEvictionPolicy`). Narrower than the rule,
    /// never wider: a `remote_` file in a folder inside `Attachments` does not match it.
    static let redownloadableOriginalPathPrefix = "\(attachmentsFolder)/\(remoteStoragePrefix)"

    /// Gives a file just written or copied to `relativePath` its own backup mark: set where
    /// it can be downloaded again, and otherwise none, with a mark that came with a copy
    /// taken off (`BackupExclusion`). While the file is in `Attachments` the directory's
    /// mark keeps it out of backups either way; the file's own mark is what a copy of it
    /// carries out of the directory. A file in `Previews` is left alone: its directory is
    /// marked.
    static func applyBackupPolicy(toFileAt relativePath: String) {
        guard relativePath.hasPrefix("\(attachmentsFolder)/"),
              let url = fullURL(for: relativePath) else {
            return
        }
        if isRedownloadable(relativePath) {
            BackupExclusion.exclude(url, category: .attachment)
        } else {
            BackupExclusion.include(url, category: .attachment)
        }
    }
    
    static func originalPath(idOrUUID: String, ext: String) -> String {
        let filename = sanitizeFilename(idOrUUID)
        return "\(attachmentsFolder)/\(filename).\(ext)"
    }

    /// Returns a message-scoped path for a remote Gmail attachment.
    ///
    /// Gmail attachment IDs are only meaningful together with their message ID.
    /// Keeping both values in the storage identity prevents two messages that
    /// happen to reuse an attachment ID from sharing one file on disk.
    static func originalPath(messageId: String, attachmentId: String, ext: String) -> String {
        "\(attachmentsFolder)/\(remoteStorageIdentifier(messageId: messageId, attachmentId: attachmentId)).\(ext)"
    }
    
    static func previewPath(idOrUUID: String, ext: String = "jpg") -> String {
        let filename = sanitizeFilename(idOrUUID)
        return "\(previewsFolder)/\(filename).\(ext)"
    }

    static func previewPath(
        messageId: String,
        attachmentId: String,
        ext: String = "jpg"
    ) -> String {
        "\(previewsFolder)/\(remoteStorageIdentifier(messageId: messageId, attachmentId: attachmentId)).\(ext)"
    }

    /// An opaque, stable identity suitable for in-memory attachment caches.
    /// Any attachment linked to a message uses the composite identity. This
    /// includes synthesized `local_inline_*` rows whose IDs can repeat across
    /// messages. Nil-message compose attachments retain ID-only compatibility.
    static func cacheIdentity(messageId: String?, attachmentId: String) -> String {
        guard let messageId, !messageId.isEmpty else {
            return attachmentId
        }
        return remoteStorageIdentifier(messageId: messageId, attachmentId: attachmentId)
    }

    /// Whether a persisted remote attachment path uses the current composite
    /// identity. Existing ID-only paths remain persisted only to identify rows
    /// that need lazy migration; readers must not expose their bytes.
    static func usesRemoteIdentity(
        _ relativePath: String?,
        messageId: String,
        attachmentId: String
    ) -> Bool {
        guard let relativePath else { return false }
        let identity = remoteStorageIdentifier(messageId: messageId, attachmentId: attachmentId)
        if isCanonicalRemotePath(relativePath, identity: identity) { return true }
        let filename = URL(fileURLWithPath: relativePath)
            .deletingPathExtension()
            .lastPathComponent
        return filename == identity
    }

    /// The exact generated folders and identity, followed by a nonempty ASCII extension.
    /// Everything else must retain Foundation's historical path interpretation.
    static func isCanonicalRemotePath(_ path: String, identity: String) -> Bool {
        for folder in [attachmentsFolder, previewsFolder] {
            let prefix = "\(folder)/\(identity)."
            if path.hasPrefix(prefix) {
                let ext = path.dropFirst(prefix.count)
                return !ext.isEmpty && ext.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                }
            }
        }
        return false
    }

    /// Whether a stored attachment path is safe to read for the supplied
    /// attachment identity. Remote attachment IDs are not globally unique, so
    /// their files are usable only when the path proves the composite message
    /// and attachment identity. Locally-created compose attachments retain
    /// their ID-only storage layout.
    static func isReadableStoragePath(
        _ relativePath: String?,
        messageId: String?,
        attachmentId: String
    ) -> Bool {
        guard let relativePath, !relativePath.isEmpty else { return false }
        // `local_inline_*` rows are synthesized from received message parts.
        // Their deterministic IDs can repeat across messages, so they require
        // the same composite identity as Gmail-backed remote attachments.
        if attachmentId.hasPrefix("local_") && !attachmentId.hasPrefix("local_inline_") {
            return true
        }
        guard let messageId, !messageId.isEmpty else { return false }
        return usesRemoteIdentity(
            relativePath,
            messageId: messageId,
            attachmentId: attachmentId
        )
    }

    /// Extracts authoritative embedded attachment bytes from a full Gmail
    /// message. Legacy `local_inline_*` files used an attachment-only path that
    /// could be shared by sibling messages, so those bytes must never be copied
    /// into message-scoped storage. Recomputing the deterministic ID from this
    /// message's MIME part proves the recovered payload belongs to this row.
    static func synthesizedInlinePayloads(
        in gmailMessage: GmailMessage
    ) -> [String: SynthesizedInlinePayload] {
        guard let payload = gmailMessage.payload else { return [:] }

        var recovered: [String: SynthesizedInlinePayload] = [:]

        func traverse(_ part: MessagePart) {
            let trimmedFilename = part.filename?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let mimeType = part.mimeType ?? "application/octet-stream"
            let contentId = part.headers?
                .first(where: { $0.name.caseInsensitiveCompare("Content-ID") == .orderedSame })?
                .value
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))

            if part.body?.attachmentId == nil,
               !(part.mimeType?.hasPrefix("multipart/") ?? false),
               let encodedData = part.body?.data,
               shouldTreatInlineDataPartAsAttachment(
                   part,
                   trimmedFilename: trimmedFilename,
                   contentId: contentId
               ),
               let decodedData = decodeGmailBase64Data(encodedData) {
                let size = part.body?.size ?? decodedData.count
                let attachmentId = synthesizedInlineAttachmentID(
                    partId: part.partId,
                    trimmedFilename: trimmedFilename,
                    mimeType: mimeType,
                    contentId: contentId,
                    size: size
                )
                if recovered[attachmentId] == nil {
                    let filename = trimmedFilename.isEmpty
                        ? "attachment.\(fileExtension(for: mimeType))"
                        : trimmedFilename
                    recovered[attachmentId] = SynthesizedInlinePayload(
                        attachmentId: attachmentId,
                        data: decodedData,
                        filename: filename,
                        mimeType: mimeType,
                        contentId: contentId,
                        size: size
                    )
                }
            }

            part.parts?.forEach(traverse)
        }

        traverse(payload)
        return recovered
    }

    static func synthesizedInlineAttachmentID(
        partId: String?,
        trimmedFilename: String,
        mimeType: String,
        contentId: String?,
        size: Int
    ) -> String {
        let fingerprint = "\(partId ?? "")|\(trimmedFilename)|\(mimeType)|\(contentId ?? "")|\(size)"
        let hash = SHA256.hash(data: Data(fingerprint.utf8))
        let hashHex = hash.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "local_inline_\(hashHex)"
    }

    static func shouldTreatInlineDataPartAsAttachment(
        _ part: MessagePart,
        trimmedFilename: String,
        contentId: String?
    ) -> Bool {
        let contentDisposition = part.headers?
            .first(where: { $0.name.caseInsensitiveCompare("Content-Disposition") == .orderedSame })?
            .value
            .lowercased() ?? ""

        if contentDisposition.contains("attachment") || !trimmedFilename.isEmpty {
            return true
        }
        if contentDisposition.contains("inline"), contentId?.isEmpty == false {
            return true
        }
        return (part.mimeType?.lowercased().hasPrefix("image/") ?? false) &&
            contentId?.isEmpty == false
    }

    private static func decodeGmailBase64Data(_ encodedData: String) -> Data? {
        let normalized = encodedData
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: " ", with: "")
        let remainder = normalized.count % 4
        let padded = remainder == 0
            ? normalized
            : normalized + String(repeating: "=", count: 4 - remainder)
        return Data(base64Encoded: padded, options: [.ignoreUnknownCharacters])
    }

    private static func remoteStorageIdentifier(
        messageId: String,
        attachmentId: String
    ) -> String {
        // Length-prefix both values so concatenation is unambiguous before
        // hashing. Forty hex characters provide a compact 160-bit identity
        // while keeping filenames comfortably below filesystem limits.
        let identity = "\(messageId.utf8.count):\(messageId)\(attachmentId.utf8.count):\(attachmentId)"
        let hashed = SHA256.hash(data: Data(identity.utf8))
        let hex = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(40)
        for byte in hashed.prefix(20) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 0x0f)])
        }
        return "remote_" + String(decoding: bytes, as: UTF8.self)
    }
    
    /// The name, less its extension, of the files `originalPath(idOrUUID:ext:)` and
    /// `previewPath(idOrUUID:ext:)` store an attachment under.
    static func storageFileStem(idOrUUID: String) -> String {
        sanitizeFilename(idOrUUID)
    }

    private static func sanitizeFilename(_ id: String) -> String {
        // If the ID is too long (>50 chars), use a hash instead
        // iOS has a 255 byte filename limit, but we want to be conservative
        if id.count > 50 {
            // Create a stable SHA256 hash of the long ID
            let inputData = Data(id.utf8)
            let hashed = SHA256.hash(data: inputData)
            // Convert to hex string (64 chars)
            let hashString = hashed.compactMap { String(format: "%02x", $0) }.joined()
            // Take first 32 chars of hash for a reasonable filename
            return String(hashString.prefix(32))
        }
        // Also sanitize any potentially problematic characters
        let sanitized = id.replacingOccurrences(of: "/", with: "_")
                          .replacingOccurrences(of: "\\", with: "_")
                          .replacingOccurrences(of: ":", with: "_")
        return sanitized
    }
    
    static func fullURL(for relativePath: String?) -> URL? {
        guard let relativePath = relativePath,
              let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupportURL.appendingPathComponent(relativePath)
    }
    
    static func relativePath(from url: URL) -> String? {
        guard let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        
        let appSupportPath = appSupportURL.path
        let urlPath = url.path
        
        if urlPath.hasPrefix(appSupportPath) {
            return String(urlPath.dropFirst(appSupportPath.count + 1))
        }
        return nil
    }
    
    /// Whether `data` is now stored at `relativePath`. For a caller that answers a full disk
    /// as it answers any other failure; one that must tell them apart calls `writeData`.
    static func saveData(_ data: Data, to relativePath: String) -> Bool {
        writeData(data, to: relativePath) == .saved
    }

    /// Writes `data` to `relativePath`, atomically, and gives it its backup mark; the one
    /// writer of attachment bytes, which `saveData` wraps.
    static func writeData(_ data: Data, to relativePath: String) -> AttachmentWriteResult {
        guard let url = fullURL(for: relativePath) else { return .failed }

        do {
            // Atomic: readers treat file presence as validity (`needsRedownload`,
            // the local_inline_ confirmation), so an in-place write killed midway
            // would leave a truncated file nothing ever re-downloads.
            try data.write(to: url, options: .atomic)
            // After the write, and after every write: an atomic write makes a new file,
            // which has no mark. Only a downloaded file gets one, so there is nothing to
            // take off a new file here.
            if isRedownloadable(relativePath) {
                BackupExclusion.exclude(url, category: .attachment)
            }
            return .saved
        } catch {
            let result = AttachmentWriteResult(classifying: error)
            Log.error(
                result == .outOfSpace
                    ? "Failed to save attachment data: the disk is full"
                    : "Failed to save attachment data",
                category: .attachment,
                error: error
            )
            return result
        }
    }
    
    /// Stores at `destinationPath` a file with the bytes of the one at `sourcePath`, as a clone
    /// where the volume makes one (`clonefile`, APFS), which shares the source's blocks and costs
    /// no second copy of them, and as a copy where it does not. For a preview that is its
    /// original's own bytes (`ImageProcessor.Preview.original`): until 2026-11-28 such a preview
    /// was written again from memory, every image of 1,600 px or less stored twice (architecture
    /// review 2026-11, attachments-storage-disk#3). `FileManager.copyItem`, the fallback, makes a
    /// clone on APFS too (measured on the iOS 27.0 simulator, through `EF_MAY_SHARE_BLOCKS`); the
    /// explicit `clonefile` says what is wanted rather than leaning on that.
    ///
    /// Made under a staging name beside the destination and renamed over it, so the destination
    /// is never a file cut short: readers take a file's presence as its validity. A staging file
    /// a killed process left starts with `.clone-`, never `remote_` or `local_`, so it is no
    /// attachment by its name, and the orphan sweep removes it. The result is classified as a
    /// write's is. The clone carries the source's own backup mark, which `clonefile` and the
    /// `copyItem` fallback both copy (measured on macOS 27.2), and `applyBackupPolicy` then sets
    /// the mark a file in `Attachments` should have; a preview in `Previews` is left with the
    /// copied mark, and its directory's mark keeps it out of backups either way. And the clone
    /// keeps its source's dates, which the orphan sweep's grace period
    /// (`AttachmentDownloader.isOldEnoughToSweep`) and the deleted-row check
    /// (`DeletedRowFileReclamation.wasWrittenAfter`) read, so the staging file's modification
    /// date is set to now before the rename: a preview cloned from an older original is a file
    /// written now, never one the sweep could take before its row is saved.
    static func storeClone(ofFileAt sourcePath: String, at destinationPath: String) -> AttachmentWriteResult {
        guard let source = fullURL(for: sourcePath),
              let destination = fullURL(for: destinationPath) else {
            return .failed
        }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".clone-\(UUID().uuidString)", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: staging) }

        if clonefile(source.path, staging.path, 0) != 0 {
            let cloneError = errno
            guard cloneError == ENOTSUP || cloneError == EXDEV else {
                return storeCloneFailure(posixCode: cloneError)
            }
            // Not a volume that clones: an ordinary copy, still made under the staging name.
            do {
                try FileManager.default.copyItem(at: source, to: staging)
            } catch {
                let result = AttachmentWriteResult(classifying: error)
                Log.error("Failed to store a copy of an attachment file", category: .attachment, error: error)
                return result
            }
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: staging.path)
        guard rename(staging.path, destination.path) == 0 else {
            return storeCloneFailure(posixCode: errno)
        }
        applyBackupPolicy(toFileAt: destinationPath)
        return .saved
    }

    private static func storeCloneFailure(posixCode: Int32) -> AttachmentWriteResult {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(posixCode))
        let result = AttachmentWriteResult(classifying: error)
        Log.error("Failed to store a clone of an attachment file", category: .attachment, error: error)
        return result
    }

    /// Moves a downloaded file (`GmailAPIClient.downloadAttachmentFile`, staged in `Attachments`)
    /// to `relativePath`, replacing what is there, and gives it its backup mark. A rename on one
    /// volume, so the bytes are not written again and the destination is never a file cut short.
    static func storeDownloadedFile(at downloadedFile: URL, as relativePath: String) -> AttachmentWriteResult {
        guard let destination = fullURL(for: relativePath) else { return .failed }
        guard rename(downloadedFile.path, destination.path) == 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            Log.error("Failed to move a downloaded attachment into place", category: .attachment, error: error)
            return AttachmentWriteResult(classifying: error)
        }
        applyBackupPolicy(toFileAt: relativePath)
        return .saved
    }

    static func loadData(from relativePath: String?) -> Data? {
        guard let url = fullURL(for: relativePath) else { return nil }
        return FileSystemErrorHandler.loadData(from: url, category: .attachment)
    }

    static func deleteFile(at relativePath: String?) {
        guard let url = fullURL(for: relativePath) else { return }
        FileSystemErrorHandler.removeItem(at: url, category: .attachment)
    }
    
    /// The extension a received attachment is stored under: its filename's, where that is an
    /// extension by the export's rules (`AttachmentExportPolicy.splitExtension`: a few characters,
    /// no space, not all digits), lowercased; otherwise its type's. The filename is the sender's,
    /// and its extension used whole could make the stored name longer than the file system
    /// allows, so every write of the attachment failed and a kept inline row fetched its whole
    /// message again at every showing.
    static func storedFileExtension(filename: String, mimeType: String) -> String {
        let name = (filename as NSString).lastPathComponent
        let candidate = AttachmentExportPolicy.splitExtension(of: name).pathExtension.lowercased()
        guard !candidate.isEmpty, !candidate.contains("/"), !candidate.contains(":") else {
            return fileExtension(for: mimeType)
        }
        return candidate
    }

    static func fileExtension(for mimeType: String) -> String {
        switch mimeType.lowercased() {
        // Images
        case "image/jpeg", "image/jpg":
            return "jpg"
        case "image/png":
            return "png"
        case "image/heic", "image/heif":
            return "heic"
        case "image/gif":
            return "gif"
        case "image/webp":
            return "webp"
        case "image/bmp":
            return "bmp"
        case "image/tiff":
            return "tiff"

        // PDF
        case "application/pdf":
            return "pdf"

        // Video
        case "video/mp4":
            return "mp4"
        case "video/quicktime":
            return "mov"
        case "video/x-m4v":
            return "m4v"

        // Microsoft Word
        case "application/msword":
            return "doc"
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document":
            return "docx"

        // Microsoft Excel
        case "application/vnd.ms-excel":
            return "xls"
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet":
            return "xlsx"

        // Microsoft PowerPoint
        case "application/vnd.ms-powerpoint":
            return "ppt"
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation":
            return "pptx"

        // Apple iWork
        case "application/vnd.apple.pages", "application/x-iwork-pages-sffpages":
            return "pages"
        case "application/vnd.apple.numbers", "application/x-iwork-numbers-sffnumbers":
            return "numbers"
        case "application/vnd.apple.keynote", "application/x-iwork-keynote-sffkey":
            return "keynote"

        // Text files
        case "text/plain":
            return "txt"
        case "text/csv":
            return "csv"
        case "text/rtf", "application/rtf":
            return "rtf"
        case "text/html":
            return "html"
        case "text/xml", "application/xml":
            return "xml"
        case "application/json":
            return "json"

        // Archives
        case "application/zip", "application/x-zip-compressed":
            return "zip"
        case "application/x-rar-compressed":
            return "rar"
        case "application/x-7z-compressed":
            return "7z"
        case "application/gzip":
            return "gz"
        case "application/x-tar":
            return "tar"

        // Fallbacks with pattern matching
        case let type where type.contains("image"):
            return "jpg"
        case let type where type.contains("pdf"):
            return "pdf"
        case let type where type.contains("word"):
            return "docx"
        case let type where type.contains("excel") || type.contains("spreadsheet"):
            return "xlsx"
        case let type where type.contains("powerpoint") || type.contains("presentation"):
            return "pptx"
        case let type where type.contains("pages"):
            return "pages"
        case let type where type.contains("numbers"):
            return "numbers"
        case let type where type.contains("keynote"):
            return "keynote"
        case let type where type.contains("video"):
            return "mp4"

        default:
            return "dat"
        }
    }
}
