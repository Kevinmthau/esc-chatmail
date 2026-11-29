import Foundation
import Contacts

/// The device's Contacts, read through one `CNContactStore`.
struct SystemContactStore: ContactStoreReading {
    let store: CNContactStore

    func contacts(matchingEmailAddress email: String, keysToFetch: [CNKeyDescriptor]) throws -> [CNContact] {
        try store.unifiedContacts(
            matching: CNContact.predicateForContacts(matchingEmailAddress: email),
            keysToFetch: keysToFetch
        )
    }

    func enumerateContacts(keysToFetch: [CNKeyDescriptor], _ body: (CNContact) -> Bool) throws {
        try store.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keysToFetch)) { contact, stop in
            if body(contact) {
                stop.pointee = true
            }
        }
    }

    func contacts(withIdentifiers identifiers: [String], keysToFetch: [CNKeyDescriptor]) throws -> [CNContact] {
        try store.unifiedContacts(
            matching: CNContact.predicateForContacts(withIdentifiers: identifiers),
            keysToFetch: keysToFetch
        )
    }
}
