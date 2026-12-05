import Foundation

/// The pending To field, before a separator, focus change, or Send commits it.
enum RecipientInputPolicy: Equatable {
    case empty
    case address(String)
    case alreadyRecipient
    case notAnAddress

    /// A separator commits only a complete address; spaces in names remain editable.
    static func separatorInput(_ input: String, recipients: [Recipient]) -> String? {
        guard let last = input.last, last == "," || last == " " else { return nil }
        let candidate = String(input.dropLast())
        switch classify(candidate, recipients: recipients) {
        case .address, .alreadyRecipient: return candidate
        case .empty, .notAnAddress: return nil
        }
    }

    static func classify(_ input: String, recipients: [Recipient]) -> Self {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard EmailValidator.isValid(trimmed) else { return .notAnAddress }
        let normalized = EmailNormalizer.normalize(trimmed)
        if recipients.contains(where: { $0.isValid && $0.normalizedEmail == normalized }) {
            return .alreadyRecipient
        }
        return .address(trimmed)
    }
}
