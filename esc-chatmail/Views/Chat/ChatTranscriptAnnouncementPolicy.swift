import Foundation

/// What the open chat announces to VoiceOver, and when (architecture review 2026-11,
/// gap-accessibility-architecture#2). Two events, both of which a sighted reader sees and a
/// VoiceOver user heard nothing of: mail arriving at the bottom of the open chat, which is
/// marked read in Gmail as it lays out there; and a reply of theirs becoming Not sent,
/// Delivery unknown or Send failed.
///
/// Built from the row models' values in the turn they change, never from a body file, and
/// never logged. Names and states only, no content: an announcement is spoken aloud, and the
/// message itself is a row the user can move to. A name is only ever one the app would show: a
/// display name is the sender's to choose, and one shaped like an address (someone else's, often)
/// is no name.
enum ChatTranscriptAnnouncementPolicy {
    /// The announcement for `rows`, the messages one layout of the chat has just marked read on
    /// arrival, or nil for none: every one of them, in one announcement, since each is now read in
    /// Gmail and the user would otherwise not learn of it. The user's own rows are left out (their
    /// echo is never unread, so the chat does not mark it, and an optimistic send is not an
    /// arrival). Nothing coalesces announcements across layouts, so a catch-up sync that saves in
    /// many batches queues one announcement for each layout that marks mail read: the deliberate
    /// trade for never leaving an arrival unannounced.
    static func arrivalAnnouncement(rows: [ChatMessageRowModel]) -> String? {
        let arrivals = rows.filter { !$0.isFromMe }
        guard !arrivals.isEmpty else { return nil }
        let senders = arrivals.map(senderName(of:))
        // One sender's name, where every arrival has the same known one.
        let sender = senders.allSatisfy { $0 == senders[0] } ? senders[0] : nil
        if arrivals.count == 1 {
            return sender.map { "New message from \($0)" } ?? "New message"
        }
        return sender.map { "\(arrivals.count) new messages from \($0)" } ?? "\(arrivals.count) new messages"
    }

    /// The send status of each of the user's own displayed rows that has one, keyed by the
    /// row's display identity: an optimistic reply and its echo share one, so the echo
    /// replacing the reply is a row whose status left `.sending` for none, never a new row. A
    /// row with no status is left out, which is also what the mapper's fallback to `.none`
    /// reads as.
    static func ownSendStatuses(
        rows: [ChatMessageRowModel]
    ) -> [ChatMessageDisplayIdentity: MessageSendStatusPresentation] {
        var statuses: [ChatMessageDisplayIdentity: MessageSendStatusPresentation] = [:]
        for row in rows where row.isFromMe {
            let status = MessageSendStatusPresentation.resolve(
                deliveryState: row.outboundSendDeliveryState,
                isSendingLocalAttachments: row.isSendingLocalAttachments,
                hasFailedLocalAttachmentUploads: row.hasFailedLocalAttachmentUploads
            )
            if status != .none {
                statuses[row.displayIdentity] = status
            }
        }
        return statuses
    }

    /// One announcement for every row whose status left `.sending` for a failed or uncertain
    /// one between two readings of `ownSendStatuses`, or nil: one text, because two posted at
    /// once would cut each other off. Nothing for a row that arrived already failed (a window
    /// load, a chat opened on a failed reply), and nothing for `.sending` ending with no status
    /// (the send was accepted and its echo replaced it).
    ///
    /// Where the replies had one outcome it is said of "your message" ("2 of your messages were
    /// not sent"); where they had several, each outcome is counted ("1 message was not sent.
    /// Delivery of 1 message is unknown"), because "Your message was not sent. Delivery of your
    /// message is unknown" was heard as one reply with two outcomes.
    static func sendOutcomeAnnouncement(
        old: [ChatMessageDisplayIdentity: MessageSendStatusPresentation],
        new: [ChatMessageDisplayIdentity: MessageSendStatusPresentation]
    ) -> String? {
        let outcomes = new.filter { old[$0.key] == .sending }.map(\.value)
        let counts = [MessageSendStatusPresentation.notSent, .deliveryUnknown, .sendFailed].compactMap {
            status -> (status: MessageSendStatusPresentation, count: Int)? in
            let count = outcomes.filter { $0 == status }.count
            return count == 0 ? nil : (status, count)
        }
        guard let only = counts.first else { return nil }
        if counts.count == 1 {
            return yourSendOutcomeText(only.status, count: only.count)
        }
        return counts.compactMap { countedSendOutcomeText($0.status, count: $0.count) }.joined(separator: ". ")
    }

    /// One outcome of all the replies, said of "your message".
    private static func yourSendOutcomeText(_ status: MessageSendStatusPresentation, count: Int) -> String? {
        switch status {
        case .notSent:
            return count == 1 ? "Your message was not sent" : "\(count) of your messages were not sent"
        case .deliveryUnknown:
            return count == 1 ? "Delivery of your message is unknown" : "Delivery of \(count) of your messages is unknown"
        case .sendFailed:
            return count == 1 ? "Your message failed to send" : "\(count) of your messages failed to send"
        case .none, .sending:
            return nil
        }
    }

    /// One of several outcomes, counted.
    private static func countedSendOutcomeText(_ status: MessageSendStatusPresentation, count: Int) -> String? {
        let messages = count == 1 ? "1 message" : "\(count) messages"
        switch status {
        case .notSent:
            return count == 1 ? "\(messages) was not sent" : "\(messages) were not sent"
        case .deliveryUnknown:
            return "Delivery of \(messages) is unknown"
        case .sendFailed:
            return "\(messages) failed to send"
        case .none, .sending:
            return nil
        }
    }

    /// The sender's name as the app would show it, from what the row holds, synchronously: the
    /// From header's display name, cleaned as an explicit name, else the sender's stored
    /// display name, cleaned as a real one (`PersonDisplayNameResolver`, the bubble's own rules
    /// short of its Contacts lookup, which the row does not hold); else nil, and the
    /// announcement names no one. Never an address: the header's name is the sender's to choose,
    /// and `"security@chase.example" <x@phish.example>` was spoken as that address.
    static func senderName(of row: ChatMessageRowModel) -> String? {
        let address = (row.effectiveSenderEmail ?? row.senderEmail ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let header = PersonDisplayNameResolver.sanitizedExplicitDisplayName(row.senderName, forEmail: address) {
            return header
        }
        return PersonDisplayNameResolver.sanitizedRealDisplayName(row.senderInfoDisplayName, forEmail: address)
    }
}
