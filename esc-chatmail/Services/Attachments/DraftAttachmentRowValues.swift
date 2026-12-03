import Foundation

/// A composer file's finished row, as its importer knows it once the file and its preview are
/// written: what `DraftAttachmentRowWriter` stores off the main actor and what an importer sets
/// on its row in place where it does not (architecture review 2026-11, concurrency-model#3 (D)).
/// One definition for both, so the two routes store the same row.
struct DraftAttachmentRowValues: Equatable, Sendable {
    /// `local_` and a UUID: the row's `id`, and the stem of its files' names.
    let id: String
    let filename: String
    let mimeType: String
    let byteSize: Int64
    let localURL: String
    let previewURL: String?
    let width: Int16
    let height: Int16
    let pageCount: Int16

    /// The files the row names, which its lease protects (`ComposeAttachmentLeaseRegistry`).
    var filePaths: Set<String> {
        Set([localURL, previewURL].compactMap { $0 })
    }

    /// Sets every value on `attachment`, and the `queued` state every importer gives a file of
    /// the user's.
    func apply(to attachment: Attachment) {
        attachment.id = id
        attachment.filename = filename
        attachment.mimeType = mimeType
        attachment.byteSize = byteSize
        attachment.localURL = localURL
        attachment.previewURL = previewURL
        attachment.width = width
        attachment.height = height
        attachment.pageCount = pageCount
        attachment.stateRaw = Attachment.State.queued.rawValue
    }
}
