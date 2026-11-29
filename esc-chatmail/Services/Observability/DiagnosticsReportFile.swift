import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// What the Share Diagnostics item hands the share sheet, on iOS (`ConversationFilterMenu`) and
/// in the Mac's Settings window (`MacSettingsView`): the report, with the mailbox's health
/// (`MailboxHealthSnapshotReader`), made only when the user picks where to send it.
struct DiagnosticsReportFile: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { _ in
            let health = await MailboxHealthSnapshotReader().read()
            return SentTransferredFile(
                try DiagnosticsReport.writeFile(store: .shared, health: health.jsonObject)
            )
        }
    }
}
