import Foundation
import Combine

/// Manages recipient list validation, deduplication, and setup for different compose modes
@MainActor
final class RecipientManager: ObservableObject {
    @Published var recipients: [Recipient] = []
    @Published var recipientInput = ""

    var pendingInput: RecipientInputPolicy {
        RecipientInputPolicy.classify(recipientInput, recipients: recipients)
    }

    func addRecipient(_ recipient: Recipient) {
        guard !recipients.contains(where: {
            $0.email == recipient.email || ($0.isValid && recipient.isValid && $0.email.caseInsensitiveCompare(recipient.email) == .orderedSame)
        }) else { return }
        recipients.append(recipient)
    }

    func addRecipient(email: String, displayName: String? = nil, preserveAddressCase: Bool = false) {
        let recipient = Recipient(email: email, displayName: displayName, preserveAddressCase: preserveAddressCase)
        addRecipient(recipient)
    }

    func removeRecipient(_ recipient: Recipient) {
        recipients.removeAll { $0.id == recipient.id }
    }

    func addRecipientFromInput() -> Bool {
        switch pendingInput {
        case .address(let email):
            recipients.append(Recipient(email: email))
        case .alreadyRecipient:
            break
        case .empty, .notAnAddress:
            return false
        }
        recipientInput = ""
        return true
    }

    func setupRecipients(_ recipients: [Recipient]) {
        for recipient in recipients {
            addRecipient(recipient)
        }
    }

    func clear() {
        recipients.removeAll()
        recipientInput = ""
    }
}
