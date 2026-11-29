import Foundation
import Contacts

/// What `ContactsResolver` reads of the address book: the two reads it makes, so a test
/// can stand in for the device's Contacts and count them. Production reads
/// `SystemContactStore`, a `CNContactStore`.
///
/// Both reads are synchronous and run on the resolver's actor, as the store's own calls
/// did.
protocol ContactStoreReading {
    /// The contacts the store finds for one address (its predicate search,
    /// `CNContact.predicateForContacts(matchingEmailAddress:)`).
    func contacts(matchingEmailAddress email: String, keysToFetch: [CNKeyDescriptor]) throws -> [CNContact]

    /// Walks every contact in the store's order. `body` answers true to stop.
    func enumerateContacts(keysToFetch: [CNKeyDescriptor], _ body: (CNContact) -> Bool) throws
}
