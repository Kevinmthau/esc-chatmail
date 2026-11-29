import Foundation
import Contacts

/// Every address the address book lists, normalized, with the identifiers of the cards
/// that list it in the store's order, and each card's name: one walk of the address book
/// that fetches no photo, which answers every Gmail address the predicate cannot match,
/// every batch of photos and every search by a card's name until Contacts change. The
/// card's photo, and its name for a lookup, are then read by identifier, for the cards an
/// answer names.
///
/// Until 2026-11-28 each of those was its own walk of the whole address book with
/// thumbnails and formatter keys: a Gmail miss walked it until it found a card, and a
/// batch of more than ten photos walked it to the end (architecture review 2026-11,
/// contacts-person#2, scalability step 13). Each answer keeps the card the walk took: a
/// lookup the first card in the store's order that lists the address, a batch the last
/// one with a photo.
///
/// It is the device's Contacts, not account data, but it is held by `ContactsResolver`,
/// an account participant, which builds it inside an admitted operation and drops it
/// with its caches when the account's work closes.
///
/// A class, not a struct, so that it can format the cards' names once, at the first
/// search that asks for them (`addresses(ofCardsNamedLike:)`): the walk fetches what a
/// name needs, but a lookup or a photo batch reads no name, and formatting every card's
/// name at each walk cost a `CNContactFormatter` call per card for them. It is used only
/// on the resolver's actor, which is what makes that memo safe.
final class ContactEmailIndex {
    /// The Contacts generation read before the walk (`ContactsReadGeneration`). The
    /// index answers only while it is current: a change in Contacts reported during or
    /// after the walk makes the next answer walk again.
    let generation: UInt64
    private let identifiersByEmail: [String: [String]]
    /// The cards that list an address, as the walk fetched them, until a search first
    /// asks for names; then empty.
    private var unnamedCards: [UnnamedCard]
    /// Each card that lists an address: the names it is shown by (its full name and its
    /// organization) and its addresses. Nil until a search first asks for names.
    private var namedCards: [NamedCard]?
    private let formatFullName: (CNContact) -> String?

    private struct UnnamedCard {
        let contact: CNContact
        let addresses: Set<String>
    }

    private struct NamedCard {
        let names: [String]
        let addresses: Set<String>
    }

    /// What the walk fetches: addresses, identifiers and what a full name and an
    /// organization need; no thumbnail.
    static let keysToFetch: [CNKeyDescriptor] = [
        CNContactIdentifierKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
    ]

    /// Walks the address book once. A walk that failed throws: a failed read is no
    /// index, and no address is "on no card" because of it.
    ///
    /// - Parameter formatFullName: How a card's full name is made, called only when a
    ///   search first asks for names; a seam for tests, which count the calls.
    init(
        generation: UInt64,
        reading store: ContactStoreReading,
        formatFullName: @escaping (CNContact) -> String? = { CNContactFormatter.string(from: $0, style: .fullName) }
    ) throws {
        var identifiersByEmail: [String: [String]] = [:]
        var unnamedCards: [UnnamedCard] = []
        try store.enumerateContacts(keysToFetch: Self.keysToFetch) { contact in
            var listed = Set<String>()
            for labeledAddress in contact.emailAddresses {
                let email = EmailNormalizer.normalize(labeledAddress.value as String)
                guard !email.isEmpty, listed.insert(email).inserted else { continue }
                identifiersByEmail[email, default: []].append(contact.identifier)
            }
            if !listed.isEmpty {
                unnamedCards.append(UnnamedCard(contact: contact, addresses: listed))
            }
            return false
        }
        self.generation = generation
        self.identifiersByEmail = identifiersByEmail
        self.unnamedCards = unnamedCards
        self.formatFullName = formatFullName
    }

    /// Whether no card lists an address: what a walk of an empty address book answers,
    /// and what one before the device's first unlock may answer, which is why the
    /// resolver keeps no empty index.
    var isEmpty: Bool {
        identifiersByEmail.isEmpty
    }

    /// The identifiers of the cards that list the address, in the store's order.
    func identifiers(listing normalizedEmail: String) -> [String] {
        identifiersByEmail[normalizedEmail] ?? []
    }

    /// The addresses, normalized, of every card whose full name or organization contains
    /// `query`, ignoring case and diacritics as the conversation list's search does.
    func addresses(ofCardsNamedLike query: String) -> Set<String> {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var addresses = Set<String>()
        for card in namedCardsFormattingIfNeeded()
        where card.names.contains(where: { $0.range(of: query, options: options) != nil }) {
            addresses.formUnion(card.addresses)
        }
        return addresses
    }

    /// The cards' names, formatted at the first call and kept; the walked cards are let
    /// go then, as the names are all a search reads of them.
    private func namedCardsFormattingIfNeeded() -> [NamedCard] {
        if let namedCards {
            return namedCards
        }
        let named = unnamedCards.compactMap { card -> NamedCard? in
            let names = [formatFullName(card.contact), card.contact.organizationName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return names.isEmpty ? nil : NamedCard(names: names, addresses: card.addresses)
        }
        namedCards = named
        unnamedCards = []
        return named
    }
}
