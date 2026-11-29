import Foundation

/// What VoiceOver is told of a transcript row besides its controls (architecture review 2026-11,
/// gap-accessibility-architecture#1): who wrote it, its send state where it has one, when, and
/// its subject, said once, on the row's lead element, before that element's own label.
///
/// Every control of a row stays an element of its own: the bubble, each attachment, each
/// shared-document card, the recovery badge. A row's column is never combined into one element,
/// because a combined element takes the first button's label and activation alone and turns
/// every other button into a custom action (measured: an image row with text was read as the
/// image's name, and double-tap did not open the reader the hint named). The prefix goes on the
/// lead (`MessageBubble`): the content's first element, else the first attachment's. It never
/// holds content: a label rebuilt from the row model's text would re-derive what the bubble's
/// routing and the stored verdict decide.
enum MessageRowAccessibilityPolicy {
    /// Whether the prefix is said at all: where `accessibilityLabel(content:)` exists (iOS 18 and
    /// the Mac). Below that, nothing is hidden and nothing is added, so the avatar, the sender's
    /// name, the subject and the time line stay the elements they were.
    static var saysPrefix: Bool {
        if #available(iOS 18.0, *) {
            return true
        }
        return false
    }

    /// "You" for the user's own message; else the sender's name as the row's load resolved it,
    /// unless that is the resolver's placeholder; else the From header's display name, cleaned
    /// as the resolver cleans it (an address-shaped name is no name: `"Boss <boss@corp.example>"`
    /// and the like are hidden there, and must be here); else the sender's address; nil where
    /// the row knows none of them.
    static func speaker(
        isFromMe: Bool,
        loadedSenderName: String?,
        headerSenderName: String?,
        senderEmail: String?
    ) -> String? {
        if isFromMe { return "You" }
        if let loaded = loadedSenderName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !loaded.isEmpty,
           loaded != PersonDisplayNameResolver.fallbackSenderName() {
            return loaded
        }
        let address = senderEmail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let header = PersonDisplayNameResolver.sanitizedExplicitDisplayName(
            headerSenderName,
            forEmail: address
        ) {
            return header
        }
        return address.isEmpty ? nil : address
    }

    /// The prefix: the speaker, the send-status line's label where the row shows one ("Sent",
    /// "Not sent"), the time where the row draws it, and the subject the row draws, joined with
    /// commas, leaving out what is nil or blank.
    static func labelPrefix(
        speaker: String?,
        statusLabel: String?,
        time: String?,
        subject: String?
    ) -> String {
        [speaker, statusLabel, time, subject]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}
