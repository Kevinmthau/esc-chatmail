import Foundation

/// Why `DraftAttachmentRowWriter` stored no row. The import then finalizes the file in place on
/// the view context, as before.
enum DraftAttachmentRowWriteError: LocalizedError {
    /// The stored placeholder the write was to update is no longer in the store (another
    /// context deleted it). Nothing was saved.
    case storedPlaceholderMissing
    /// The write saved its row, but the view context could not find it after the merge. The
    /// file is not finished in place then, which would make a second row with its `id`.
    case savedRowNotFound

    var errorDescription: String? {
        switch self {
        case .storedPlaceholderMissing:
            return "The attachment's row could not be found to finish it."
        case .savedRowNotFound:
            return "The attachment's row was saved but could not be found again."
        }
    }
}
