import SwiftUI

/// Speaks the open chat's announcements to VoiceOver (`ChatTranscriptAnnouncementPolicy`;
/// architecture review 2026-11, gap-accessibility-architecture#2). One for the chat's life, made
/// with its coordinator. It holds no state: every layout's arrivals are announced, and nothing is
/// timed.
///
/// It posts through `post`, in the app `AccessibilityNotification.Announcement` of the text as a
/// queued announcement (`queued(_:)`), which UIKit documents as spoken after VoiceOver's current
/// speech instead of interrupting it (`UIAccessibilityPriorityLow`), so two layouts close
/// together are both spoken, the second after the first. That has not been heard, and what the
/// Mac does with the priority is not measured. Nothing is spoken while VoiceOver is off. Tests
/// record instead. Nothing here reads a body file or logs a text.
@MainActor
final class ChatAnnouncer {
    private let post: @MainActor (String) -> Void

    init(
        post: @escaping @MainActor (String) -> Void = { text in
            AccessibilityNotification.Announcement(ChatAnnouncer.queued(text)).post()
        }
    ) {
        self.post = post
    }

    /// `text` as an announcement VoiceOver queues behind its current speech instead of
    /// interrupting it (`accessibilitySpeechAnnouncementPriority` `.low`).
    nonisolated static func queued(_ text: String) -> AttributedString {
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = .low
        return announcement
    }

    /// Announces `rows`, the messages one layout of the chat has just marked read on arrival.
    func announceArrivals(_ rows: [ChatMessageRowModel]) {
        guard let text = ChatTranscriptAnnouncementPolicy.arrivalAnnouncement(rows: rows) else {
            return
        }
        post(text)
    }

    /// Announces, in one text, the user's replies that became Not sent, Delivery unknown or Send
    /// failed between two readings of `ChatTranscriptAnnouncementPolicy.ownSendStatuses`.
    func announceSendOutcomes(
        old: [ChatMessageDisplayIdentity: MessageSendStatusPresentation],
        new: [ChatMessageDisplayIdentity: MessageSendStatusPresentation]
    ) {
        guard let text = ChatTranscriptAnnouncementPolicy.sendOutcomeAnnouncement(old: old, new: new) else {
            return
        }
        post(text)
    }
}
