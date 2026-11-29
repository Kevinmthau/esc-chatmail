#if os(macOS)
import SwiftUI

/// The menu a right-click on an attachment in a Mac chat opens
/// (`View.macAttachmentExportMenu`): Quick Look, Open for a kind of file that is opened
/// (`AttachmentOpenPolicy`, `MacAttachmentOpener`), Save Attachment…, and Save All
/// Attachments… where the message shows more than one (`AttachmentExportPolicy.menu`), then
/// the entries of the message the attachment is in.
///
/// The message's row has a menu of its own (Reply, Forward, View original email). A right-click
/// on a view with its own context menu opens that one and not the one around it: measured in
/// the sandboxed test host on macOS 27.2 (2026-11-13), by asking the hosting view for the menu
/// of a right-click, where a `contextMenu` inside another with a preview answered with the
/// inner one's entries. So on an attachment this menu replaces the message's, which stays on
/// the rest of the row, and the message's entries are in this menu because the row hands
/// them down (`MacEnclosingMessageMenu`). Without them a message that is only a photo had
/// no Reply or Forward in any menu. An attachment drawn outside a message's row is handed
/// none and has its own entries only.
///
/// The attachments are managed objects of the view context, read when an entry is chosen and
/// handed on as values (`AttachmentExportItem`): the row can be gone, and its message replaced
/// by its echo, before a save panel closes.
struct MacAttachmentExportMenu: ViewModifier {
    /// The attachment that was right-clicked.
    let attachment: Attachment
    /// Every attachment the message shows, the clicked one among them.
    let shownAttachments: [Attachment]
    let onQuickLook: () -> Void
    var exporter: MacAttachmentExporter = .shared
    var opener: MacAttachmentOpener = .shared
    /// The attachment's file and name, nil where it has no file. A parameter so the tests can
    /// keep their files in a temporary directory.
    var resolveItem: (Attachment) -> AttachmentExportItem? = { AttachmentExportItem(attachment: $0) }
    /// Downloads an original the content eviction pass removed (`Attachment.originalEvicted`)
    /// before an entry that needs the whole file reads it: without it Open and Save found no
    /// file and Save All left the attachment out. Only such an attachment waits for it; every
    /// other one is still read in the turn its entry is chosen. A parameter so the tests
    /// download nothing.
    var fetchEvictedOriginal: (Attachment) async -> Void = {
        await AttachmentDownloader.shared.downloadAttachmentIfNeeded(for: $0)
    }

    private static func hasEvictedOriginal(_ attachment: Attachment) -> Bool {
        attachment.originalEvicted && attachment.needsRedownload
    }
    /// In a property wrapper, which neither of the two compilers this builds with makes a
    /// parameter of the memberwise initializer the tests use.
    @Environment(\.macEnclosingMessageMenu) private var messageMenu

    func body(content: Content) -> some View {
        content.contextMenu {
            let entries = AttachmentExportPolicy.menu(
                isReady: attachment.isReady,
                isOpenable: AttachmentOpenPolicy.isOpenable(
                    filename: AttachmentExportItem.exportFilename(of: attachment)
                ),
                readyCount: shownAttachments.filter(\.isReady).count,
                shownCount: shownAttachments.count
            )
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                Button(AttachmentExportPolicy.title(for: entry.item)) {
                    perform(entry.item)
                }
                .disabled(!entry.isEnabled)
            }
            if let messageMenu {
                Divider()
                messageMenu.entries()
            }
        }
    }

    private func perform(_ item: AttachmentExportPolicy.MenuItem) {
        switch item {
        case .quickLook:
            onQuickLook()
        case .open:
            let displayFilename = AttachmentExportItem.displayFilename(of: attachment)
            guard Self.hasEvictedOriginal(attachment) else {
                let exportItem = resolveItem(attachment)
                Task {
                    await opener.open(exportItem, displayFilename: displayFilename)
                }
                return
            }
            Task {
                await fetchEvictedOriginal(attachment)
                await opener.open(resolveItem(attachment), displayFilename: displayFilename)
            }
        case .save:
            let displayFilename = AttachmentExportItem.displayFilename(of: attachment)
            guard Self.hasEvictedOriginal(attachment) else {
                let exportItem = resolveItem(attachment)
                Task {
                    await exporter.save(exportItem, displayFilename: displayFilename)
                }
                return
            }
            Task {
                await fetchEvictedOriginal(attachment)
                await exporter.save(resolveItem(attachment), displayFilename: displayFilename)
            }
        case .saveAll:
            let attachments = shownAttachments
            let evicted = attachments.filter(Self.hasEvictedOriginal)
            guard !evicted.isEmpty else {
                let resolved = AttachmentExportItem.resolve(attachments, resolveItem: resolveItem)
                Task {
                    await exporter.saveAll(resolved.items, missingFilenames: resolved.missingFilenames)
                }
                return
            }
            Task {
                for attachment in evicted {
                    await fetchEvictedOriginal(attachment)
                }
                let resolved = AttachmentExportItem.resolve(attachments, resolveItem: resolveItem)
                await exporter.saveAll(resolved.items, missingFilenames: resolved.missingFilenames)
            }
        }
    }
}
#endif
