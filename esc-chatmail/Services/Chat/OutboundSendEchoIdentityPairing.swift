import Foundation

/// Pairs a sync echo with the optimistic reply it replaced when the echo's
/// Message-ID no longer names the send, so the transcript keeps one view across
/// the swap (`ChatMessageDisplayIdentity.outboundSend`).
///
/// Why: the shared identity was decoded from the `<esc-…>` Message-ID the app
/// writes (`MimeBuilder.messageId(forOptimisticMessageID:)`), on the premise
/// that the echo stores the header it was sent with. Gmail replaced it on a
/// reply sent from the iPhone (2026-12-10: the echo's source read
/// `Message-Id: <CALGRnD8…>`). Sync still consumed the optimistic row, matching
/// the echo by the Gmail message ID the send recorded, but the echo's identity
/// fell back to its own object ID: SwiftUI animated the optimistic bubble out
/// and the echo in, two bubbles for a few frames, then the transcript jumped
/// (2026-12 screen recording).
///
/// The pairing reads one view-context change, the save that consumes the send:
/// the optimistic rows it deleted (with the Gmail message ID their deleted
/// mutation record names, where that record was loaded or its save's
/// will-save was read, `VirtualScrollState.sendEchoIDs(ofRecordsDeletedIn:)`)
/// and the user's own inserted rows whose Message-ID decodes to nothing. A
/// record's Gmail ID pairs exactly; otherwise a change that deletes exactly one
/// such optimistic row and inserts exactly one such echo pairs them, which is
/// the swap's shape. Anything else pairs nothing and the rows keep their own
/// identities, as before.
/// View identity only (`ChatMessageDisplayIdentity`): never key a cache or a row
/// lookup by it.
enum OutboundSendEchoIdentityPairing {
    struct DeletedOptimisticRow: Equatable {
        /// The optimistic message ID (the row's `id`).
        let optimisticMessageID: String
        /// Gmail's message ID from the row's deleted mutation record, where the
        /// change carried it readable or the will-save of the save that deleted
        /// it was read (`VirtualScrollState.consumedSendEchoIDs`).
        let gmailMessageID: String?
    }

    /// Gmail message ID to optimistic message ID, for the echoes this change
    /// pairs.
    ///
    /// - Parameter insertedEchoMessageIDs: the Gmail message IDs (`Message.id`)
    ///   of the user's own rows this change inserted into the conversation
    ///   whose Message-ID decodes to no optimistic ID.
    static func aliases(
        deletedOptimisticRows: [DeletedOptimisticRow],
        insertedEchoMessageIDs: Set<String>
    ) -> [String: String] {
        guard !deletedOptimisticRows.isEmpty, !insertedEchoMessageIDs.isEmpty else {
            return [:]
        }
        var aliases: [String: String] = [:]
        var unpairedRows: [DeletedOptimisticRow] = []
        for row in deletedOptimisticRows {
            guard let gmailMessageID = row.gmailMessageID else {
                unpairedRows.append(row)
                continue
            }
            // A row whose record names another message is that message's,
            // never a candidate for the one-to-one pairing below.
            if insertedEchoMessageIDs.contains(gmailMessageID),
               aliases[gmailMessageID] == nil {
                aliases[gmailMessageID] = row.optimisticMessageID
            }
        }
        let unpairedEchoes = insertedEchoMessageIDs.subtracting(aliases.keys)
        if unpairedRows.count == 1,
           unpairedEchoes.count == 1,
           let row = unpairedRows.first,
           let echo = unpairedEchoes.first {
            aliases[echo] = row.optimisticMessageID
        }
        return aliases
    }
}
