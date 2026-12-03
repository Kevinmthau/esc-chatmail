import Foundation

/// Why `DraftAttachmentRowWriter` stored no row. The import then finalizes the file in place on
/// the view context, as before.
enum DraftAttachmentRowWriteError: LocalizedError {
    /// The stored placeholder the write was to update is no longer in the store (another
    /// context deleted it), or the view context could not find the row the write saved.
    case storedPlaceholderMissing

    var errorDescription: String? {
        switch self {
        case .storedPlaceholderMissing:
            return "The attachment's row could not be found to finish it."
        }
    }
}
