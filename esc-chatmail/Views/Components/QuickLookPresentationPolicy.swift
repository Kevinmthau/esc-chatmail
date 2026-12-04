#if os(iOS)
// Rules for iOS's present-and-retry loop (`QuickLookPreviewController.present`). The Mac's
// `.quickLookPreview` presents synchronously and needs neither.
import Foundation

/// When `AttachmentGridView` clears its Quick Look state.
///
/// The state is a request to show Quick Look, and the attempt that serves it uses it up:
/// once an attempt has finished (presented, cancelled or with no presenter) the state is
/// cleared. It used to be kept until Quick Look closed, and that opened every attachment
/// twice: Quick Look covers the whole screen, so the chat under it disappears, and when Quick
/// Look is closed the chat appears again before Quick Look reports its dismissal
/// (`previewControllerDidDismiss`). `.task(id:)` starts again when its view appears, found
/// the state still set and showed the same attachment again, so it closed and reopened.
/// Quick Look keeps its own snapshot of the files (`QuickLookPreviewController`), so nothing
/// on screen needs the state once it is shown.
///
/// Each tap stores a new `QuickLookPresentation`, and the `.task(id:)` keyed on its
/// id cancels the run for the one it replaced. A replaced run must not clear the
/// state: treating its cancellation as "no presenter" logged a bogus error and
/// wiped the newer presentation, cancelling its run before it could present.
///
/// A run cancelled while it still owns the state (the view disappeared mid-retry)
/// clears it too. Kept, the state would restart the `.task` when the view
/// reappears and open Quick Look unprompted, and the snapshot would keep holding
/// its `Attachment` objects.
enum QuickLookPresentationPolicy {
    /// Whether a finished present attempt for `attempted` clears the state: every
    /// attempt, whatever it did, while it still owns the state.
    static func shouldClearAfterPresentAttempt(
        _ attempted: QuickLookPresentation.ID,
        current: QuickLookPresentation.ID?
    ) -> Bool {
        current == attempted
    }
}
#endif
