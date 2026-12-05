#if os(iOS)
import SwiftUI
import Contacts
import ContactsUI

enum ComposeContactPickerPolicy {
    static let usableAddressPattern = EmailNormalizer.bareAddressPattern
    static let usableCount = "SUBQUERY(emailAddresses, $address, $address.value MATCHES %@).@count"

    static var enabled: NSPredicate {
        NSPredicate(format: "\(usableCount) > 0", usableAddressPattern)
    }
    static var selectContact: NSPredicate {
        NSPredicate(format: "\(usableCount) == 1", usableAddressPattern)
    }
    static var selectProperty: NSPredicate {
        NSPredicate(format: "key == %@ AND value MATCHES %@", CNContactEmailAddressesKey, usableAddressPattern)
    }
    static func address(on contact: CNContact) -> String? {
        contact.emailAddresses.map { $0.value as String }.first(where: EmailValidator.isValid)
    }
    static func name(on contact: CNContact) -> String? {
        if contact.areKeysAvailable([CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]),
           let name = CNContactFormatter.string(from: contact, style: .fullName)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        guard contact.isKeyAvailable(CNContactOrganizationNameKey) else { return nil }
        let organization = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        return organization.isEmpty ? nil : organization
    }
}

/// Compose chooses an email property; the chat's contact picker keeps its own contract.
struct ComposeContactPicker: UIViewControllerRepresentable {
    let onSelection: (String, String?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        picker.displayedPropertyKeys = [CNContactEmailAddressesKey]
        picker.predicateForEnablingContact = ComposeContactPickerPolicy.enabled
        picker.predicateForSelectionOfContact = ComposeContactPickerPolicy.selectContact
        picker.predicateForSelectionOfProperty = ComposeContactPickerPolicy.selectProperty
        return picker
    }

    func updateUIViewController(_ controller: CNContactPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection, dismiss: { [dismiss] in dismiss() }) }

    final class Coordinator: NSObject, CNContactPickerDelegate {
        let onSelection: (String, String?) -> Void
        let dismiss: () -> Void
        init(onSelection: @escaping (String, String?) -> Void, dismiss: @escaping () -> Void) {
            self.onSelection = onSelection
            self.dismiss = dismiss
        }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            guard let address = ComposeContactPickerPolicy.address(on: contact) else { return }
            onSelection(address, ComposeContactPickerPolicy.name(on: contact))
            dismiss()
        }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contactProperty: CNContactProperty) {
            guard let address = contactProperty.value as? String, EmailValidator.isValid(address) else { return }
            onSelection(address, ComposeContactPickerPolicy.name(on: contactProperty.contact))
            dismiss()
        }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { dismiss() }
    }
}
#endif
