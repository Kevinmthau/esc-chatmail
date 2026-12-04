import SwiftUI
#if os(macOS)
// `.quickLookPreview` comes from SwiftUI's QuickLook overlay.
import QuickLook
#endif

/// Shows `AttachmentGridView`'s Quick Look presentation and clears it: on iOS once it has tried to
/// present it, on the Mac when the panel closes.
///
/// iOS presents Quick Look as its own UIKit modal rather than in a SwiftUI sheet: inside a sheet
/// it had no Done button and a drag on the document only scrolled it (see
/// `QuickLookPreviewController`). The attempt to present clears the state once it has finished,
/// whether it presented or not, or the task would present it again when the view reappears,
/// which a full-screen Quick Look's own close makes happen. It never clears a newer tap's
/// presentation (`QuickLookPresentationPolicy`).
///
/// The Mac uses SwiftUI's `.quickLookPreview`, which shows the system Quick Look panel and pages
/// through the presentation's files there. Closing the panel clears the selection, which clears
/// the presentation.
///
/// On both, the files shown have their backup mark taken off for as long as Quick Look can
/// show them, because its share button hands them on (`QuickLookBackupMark`).
struct AttachmentQuickLookModifier: ViewModifier {
    @Binding var presentation: QuickLookPresentation?
    #if os(macOS)
    @State private var selectedURL: URL?
    /// The files the panel was given, whose backup mark is off while it can show them
    /// (`QuickLookBackupMark`): its share menu hands on the file it shows.
    @State private var handedOverURLs: [URL] = []
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .task(id: presentation?.id) {
                await Self.presentRequestedQuickLook(
                    current: { presentation },
                    clear: { presentation = nil },
                    present: { await QuickLookPreviewController.present($0) }
                )
            }
        #else
        content
            .quickLookPreview($selectedURL, in: presentation?.itemURLs ?? [])
            .onChange(of: presentation?.id, initial: true) {
                QuickLookBackupMark.takeBack(handedOverURLs)
                handedOverURLs = presentation?.itemURLs ?? []
                QuickLookBackupMark.handOver(handedOverURLs)
                selectedURL = presentation?.selectedItemURL
            }
            .onChange(of: selectedURL) { _, newURL in
                guard newURL == nil, presentation != nil else { return }
                presentation = nil
            }
            .onDisappear {
                QuickLookBackupMark.takeBack(handedOverURLs)
                handedOverURLs = []
            }
        #endif
    }
}

#if os(iOS)
extension AttachmentQuickLookModifier {
    /// One run of the iOS `.task(id:)`: presents the requested Quick Look, then clears the
    /// request if it is still the one stored (`QuickLookPresentationPolicy`).
    ///
    /// SwiftUI starts the task again each time its view appears, and a full-screen Quick Look
    /// makes the chat under it disappear and appear again as Quick Look closes. A request
    /// still stored then was presented a second time, so the attachment closed and opened again.
    ///
    /// - Parameters:
    ///   - current: The stored request, read before presenting and again after.
    ///   - clear: Clears the stored request.
    ///   - present: Presents a request and reports what it did; tests inject one that counts.
    @MainActor
    static func presentRequestedQuickLook(
        current: () -> QuickLookPresentation?,
        clear: () -> Void,
        present: @MainActor (QuickLookPresentation) async -> TopPresentableViewController.Outcome
    ) async {
        guard let attempted = current() else { return }
        let outcome = await present(attempted)
        if outcome == .noPresenter {
            Log.error("Quick Look found no presenter for attachment preview", category: .ui)
        }
        guard QuickLookPresentationPolicy.shouldClearAfterPresentAttempt(
            attempted.id,
            current: current()?.id
        ) else { return }
        clear()
    }
}
#endif
