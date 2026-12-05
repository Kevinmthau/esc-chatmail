import Foundation
import Contacts

/// Unified recipient model for message composition
/// Consolidates RecipientField.Recipient, RecipientToken, and inline tuples
struct Recipient: Identifiable, Equatable, Hashable {
    let id: UUID
    let email: String
    let displayName: String?
    let isValid: Bool

    /// Normalized email used for matching/deduplication (Gmail dots removed, etc.)
    let normalizedEmail: String

    /// Display text - shows name if available, otherwise email
    var display: String {
        if let displayName = displayName, !displayName.isEmpty {
            return displayName
        }
        return email
    }

    init(email: String, displayName: String? = nil, preserveAddressCase: Bool = false) {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = UUID()
        self.isValid = EmailValidator.isValid(trimmed)
        // Drafts store this spelling. Lowercasing a rejected Unicode address can turn it
        // into a different, sendable ASCII address when the draft reopens (e.g. K → k).
        self.email = isValid && !preserveAddressCase ? trimmed.lowercased() : trimmed
        self.normalizedEmail = EmailNormalizer.normalize(trimmed)
        self.displayName = displayName
    }

    init(from contact: CNContact) {
        let fullName = "\(contact.givenName) \(contact.familyName)".trimmingCharacters(in: .whitespaces)
        let email = contact.emailAddresses.first?.value as String? ?? ""
        self.init(email: email, displayName: fullName.isEmpty ? nil : fullName)
    }

    init(from person: Person) {
        self.init(email: person.email, displayName: person.name)
    }

    init(from match: ContactsService.ContactMatch, email: String? = nil) {
        self.init(email: email ?? match.primaryEmail, displayName: match.displayName)
    }

    // MARK: - Hashable

    func hash(into hasher: inout Hasher) {
        hasher.combine(normalizedEmail)
    }

    static func == (lhs: Recipient, rhs: Recipient) -> Bool {
        lhs.normalizedEmail == rhs.normalizedEmail
    }
}
