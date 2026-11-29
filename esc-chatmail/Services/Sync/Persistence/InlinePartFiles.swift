import Foundation

/// What was written for one synthesized inline part (`AttachmentInfo.inlineData`) before its
/// message was inserted (`MessagePersister.writeInlineParts`): its original's path, its
/// preview's where one was written, and what was read from its bytes. Applied to the part's row
/// inside the creation's `perform` (`apply(to:)`), which writes no file.
struct InlinePartFiles: Sendable, Equatable {
    let originalPath: String
    let previewPath: String?
    let byteSize: Int64
    let width: Int16?
    let height: Int16?
    let pageCount: Int16?

    /// The row as an inline part whose bytes are on disk. Call inside the row's context.
    func apply(to attachment: Attachment) {
        attachment.localURL = originalPath
        attachment.byteSize = byteSize
        if let width { attachment.width = width }
        if let height { attachment.height = height }
        if let pageCount { attachment.pageCount = pageCount }
        attachment.previewURL = previewPath
        attachment.state = .downloaded
        attachment.lastDownloadFailedAt = nil
    }
}
