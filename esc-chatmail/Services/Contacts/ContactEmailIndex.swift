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
/// lookup the first card in the store's order that lists the address; a photo batch
/// only uses an unambiguous card.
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
    /// Each card that lists an address, including nameless cards: its display names,
    /// normalized addresses, and listed addresses in order. Nil until a search asks.
    private var namedCards: [NamedCard]?
    private var composeNameWords: [[[String]]]?
    var hasComposeNameWords: Bool { composeNameWords != nil }
    private let formatFullName: (CNContact) -> String?
    private let validateAddress: (String) -> Bool

    private struct UnnamedCard {
        let contact: CNContact
        let addresses: Set<String>
        let listedAddresses: [String]
    }

    private struct NamedCard {
        let identifier: String
        let names: [String]
        let nameComponents: [String]
        let addresses: Set<String>
        let listedAddresses: [String]
    }

    /// What the walk fetches: addresses, identifiers and what a full name and an
    /// organization need; no thumbnail.
    static let keysToFetch: [CNKeyDescriptor] = [
        CNContactIdentifierKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactNamePrefixKey as CNKeyDescriptor,
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactMiddleNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactPreviousFamilyNameKey as CNKeyDescriptor,
        CNContactNameSuffixKey as CNKeyDescriptor,
        CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
    ]

    /// Walks the address book once. A walk that failed throws: a failed read is no
    /// index, and no address is "on no card" because of it.
    ///
    /// - Parameter formatFullName: How a card's full name is made, called only when a
    ///   search first asks for names; a seam for tests, which count the calls.
    convenience init(
        generation: UInt64,
        reading store: ContactStoreReading,
        formatFullName: @escaping (CNContact) -> String? = { CNContactFormatter.string(from: $0, style: .fullName) }
    ) throws {
        try self.init(generation: generation, reading: store, validateAddress: EmailValidator.isValid, formatFullName: formatFullName)
    }

    init(
        generation: UInt64,
        reading store: ContactStoreReading,
        validateAddress: @escaping (String) -> Bool,
        formatFullName: @escaping (CNContact) -> String? = { CNContactFormatter.string(from: $0, style: .fullName) }
    ) throws {
        var identifiersByEmail: [String: [String]] = [:]
        var unnamedCards: [UnnamedCard] = []
        try AppSignposts.measure("ContactEmailIndexEnumeration") {
            try store.enumerateContacts(keysToFetch: Self.keysToFetch) { contact in
                guard !Task.isCancelled else { return true }
                var listed = Set<String>()
                var listedAddresses: [String] = []
                for labeledAddress in contact.emailAddresses {
                    let address = (labeledAddress.value as String).trimmingCharacters(in: .whitespacesAndNewlines)
                    let email = EmailNormalizer.normalize(address)
                    guard !email.isEmpty else { continue }
                    if listed.insert(email).inserted {
                        identifiersByEmail[email, default: []].append(contact.identifier)
                    }
                    listedAddresses.append(address)
                }
                if !listed.isEmpty {
                    unnamedCards.append(UnnamedCard(contact: contact, addresses: listed, listedAddresses: listedAddresses))
                }
                return false
            }
        }
        try Task.checkCancellation()
        self.generation = generation
        self.identifiersByEmail = identifiersByEmail
        self.unnamedCards = unnamedCards
        self.validateAddress = validateAddress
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

    /// Compose keeps the spelling and order on the card, while deduplicating addresses.
    func suggestions(matching query: String) -> [ContactSuggestion] {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let separators = CharacterSet.alphanumerics.union(.nonBaseCharacters).inverted
        let words = query.components(separatedBy: separators).filter { !$0.isEmpty }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        var nameMatches: [ContactSuggestion] = []
        var addressMatches: [ContactSuggestion] = []
        let cards = namedCardsFormattingIfNeeded()
        let cardWords = composeNameWordsFormattingIfNeeded(cards)
        guard cardWords.count == cards.count else { return [] }
        for (card, groups) in zip(cards, cardWords) {
            guard !Task.isCancelled else { return [] }
            let matchesName = !words.isEmpty && groups.contains { nameWords in
                return words.allSatisfy { word in
                    nameWords.contains { $0.range(of: word, options: options.union(.anchored)) != nil }
                }
            }
            for address in card.listedAddresses {
                guard matchesName || address.range(of: query, options: options) != nil else { continue }
                guard validateAddress(address) else { continue }
                let suggestion = ContactSuggestion(cardIdentifier: card.identifier, displayName: card.names.first ?? address, email: address, imageData: nil)
                if matchesName { nameMatches.append(suggestion) }
                else { addressMatches.append(suggestion) }
            }
        }
        var seen = Set<String>()
        return (nameMatches + addressMatches).filter { seen.insert(EmailNormalizer.normalize($0.email)).inserted }
    }

    /// The cards' names, formatted at the first call and kept; the walked cards are let
    /// go then, as the names are all a search reads of them.
    private func namedCardsFormattingIfNeeded() -> [NamedCard] {
        if let namedCards {
            return namedCards
        }
        var named: [NamedCard] = []
        named.reserveCapacity(unnamedCards.count)
        for card in unnamedCards {
            guard !Task.isCancelled else { return [] }
            let names = [formatFullName(card.contact), card.contact.organizationName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let components = [card.contact.namePrefix, card.contact.givenName, card.contact.middleName,
                              card.contact.familyName, card.contact.previousFamilyName, card.contact.nameSuffix]
                .filter { !$0.isEmpty }
            named.append(NamedCard(identifier: card.contact.identifier, names: names, nameComponents: components,
                                   addresses: card.addresses, listedAddresses: card.listedAddresses))
        }
        namedCards = named
        unnamedCards = []
        return named
    }

    /// Compose needs word prefixes and the card's separate name components; inbox search
    /// needs neither, so build this projection only for the first compose query.
    private func composeNameWordsFormattingIfNeeded(_ cards: [NamedCard]) -> [[[String]]] {
        if let composeNameWords { return composeNameWords }
        let separators = CharacterSet.alphanumerics.union(.nonBaseCharacters).inverted
        var result: [[[String]]] = []
        result.reserveCapacity(cards.count)
        for card in cards {
            guard !Task.isCancelled else { return [] }
            var groups = card.names.map { $0.components(separatedBy: separators).filter { !$0.isEmpty } }
            let components = card.nameComponents.flatMap { $0.components(separatedBy: separators).filter { !$0.isEmpty } }
            if !components.isEmpty { groups.append(components) }
            result.append(groups)
        }
        composeNameWords = result
        return result
    }
}
