import Foundation
import Contacts

/// Extension containing contact search logic for ContactsResolver.
///
/// These methods handle the actual CNContact lookups and matching.
/// All methods run synchronously within the actor's isolation.
extension ContactsResolver {

    /// What one search of the address book answered. A failed read is not a miss: only
    /// `.notFound` may be cached as one.
    enum ContactSearchResult {
        case found(ContactMatch)
        case notFound
        case failed
    }

    /// Searches for a contact by email address.
    /// Runs synchronously within actor isolation.
    /// - Parameter email: The normalized email to search for
    func searchContactResult(for email: String) -> ContactSearchResult {
        let keysToFetch: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactMiddleNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactImageDataAvailableKey as CNKeyDescriptor,
            CNContactThumbnailImageDataKey as CNKeyDescriptor,
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
        ]

        do {
            // Try predicate search first (fast path)
            let contacts = try contactReader.contacts(matchingEmailAddress: email, keysToFetch: keysToFetch)

            if let contact = findBestContact(from: contacts, for: email) {
                return .found(createMatch(from: contact, email: email))
            }

            // A Gmail address is normalized without its dots and +tags, which the
            // predicate cannot match (a card has firstname.lastname@gmail.com, the search
            // is for firstnamelastname@gmail.com), so it is looked up in the email index.
            if EmailNormalizer.isGmailAddress(email) {
                return searchContactByIndex(for: email, keysToFetch: keysToFetch)
            }
        } catch {
            Log.error("Error fetching contacts", category: .general, error: error)
            return .failed
        }

        return .notFound
    }

    /// Looks the address up in the email index (`ContactEmailIndex`), one walk of the
    /// address book per Contacts generation, and reads the cards by their identifiers: the
    /// first card in the store's order that lists the address, which the walk this
    /// replaced took, or the next one where that card has left the address book since the
    /// walk. Used for Gmail addresses, which the predicate cannot match once their dots
    /// are stripped.
    private func searchContactByIndex(for email: String, keysToFetch: [CNKeyDescriptor]) -> ContactSearchResult {
        let normalizedTarget = EmailNormalizer.normalize(email)
        do {
            let index = try currentEmailIndex()
            let identifiers = index.identifiers(listing: normalizedTarget)
            guard !identifiers.isEmpty else {
                return index.isEmpty ? .failed : .notFound
            }
            // One read for every card that lists it; the store answers in no set order,
            // so the index's order decides.
            let cardsByIdentifier = Dictionary(
                try contactReader.contacts(withIdentifiers: identifiers, keysToFetch: keysToFetch)
                    .map { ($0.identifier, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            guard let contact = identifiers.lazy.compactMap({ cardsByIdentifier[$0] }).first else {
                // Every card left after the index was walked: no answer, and no miss
                // either.
                return .failed
            }
            return .found(createMatch(from: contact, email: email))
        } catch {
            Log.error("Contact index read failed", category: .general, error: error)
            return .failed
        }
    }

    /// Finds the best matching contact from a list.
    /// Prefers contacts with work or iCloud email labels.
    func findBestContact(from contacts: [CNContact], for email: String) -> CNContact? {
        guard !contacts.isEmpty else { return nil }

        let normalizedEmail = EmailNormalizer.normalize(email)

        // Prefer exact email match with work or iCloud label
        for contact in contacts {
            for emailAddress in contact.emailAddresses {
                if EmailNormalizer.normalize(emailAddress.value as String) == normalizedEmail {
                    if let label = emailAddress.label {
                        if label == CNLabelWork || label.contains("iCloud") {
                            return contact
                        }
                    }
                }
            }
        }

        // Return first match
        return contacts.first
    }

    /// Creates a ContactMatch from a CNContact.
    func createMatch(from contact: CNContact, email: String) -> ContactMatch {
        let displayName = contactDisplayName(from: contact)

        var imageData: Data?
        if contact.imageDataAvailable {
            imageData = contact.thumbnailImageData
        }

        return ContactMatch(
            displayName: displayName,
            email: EmailNormalizer.normalize(email),
            imageData: imageData,
            contactIdentifier: contact.identifier
        )
    }

    private func contactDisplayName(from contact: CNContact) -> String? {
        if let fullName = CNContactFormatter.string(from: contact, style: .fullName)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fullName.isEmpty {
            return fullName
        }

        guard contact.isKeyAvailable(CNContactOrganizationNameKey) else {
            return nil
        }

        let organizationName = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        return organizationName.isEmpty ? nil : organizationName
    }

    /// Performs batch contact lookup for avatar data.
    /// Uses different strategies for small vs large batches.
    func performBatchLookup(for normalizedEmails: Set<String>) -> [String: Data] {
        // For large batches, find the cards in the email index and read only their
        // photos, by identifier. For small batches, use individual predicates, and the
        // email index for Gmail addresses, whose normalized forms can hide other cards
        // from a predicate search.
        guard normalizedEmails.count <= 10 else {
            return photosFromEmailIndex(for: normalizedEmails)
        }

        var results: [String: Data] = [:]
        var unmatchedGmailAddresses = Set<String>()
        for email in normalizedEmails {
            // A predicate can miss another Gmail card whose dots or tag differ.
            if EmailNormalizer.isGmailAddress(email) {
                unmatchedGmailAddresses.insert(email)
                continue
            }
            do {
                let readGeneration = currentContactsGeneration
                let contacts = try contactReader.contacts(matchingEmailAddress: email, keysToFetch: Self.batchPhotoKeys)
                if contacts.count == 1, let contact = contacts.first {
                    if contact.imageDataAvailable, let imageData = contact.thumbnailImageData {
                        results[email] = imageData
                    }
                } else if contacts.isEmpty {
                    recordMiss(email, readGeneration: readGeneration)
                }
            } catch {
                // Individual lookup failed, continue with others
                continue
            }
        }
        if !unmatchedGmailAddresses.isEmpty {
            results.merge(photosFromEmailIndex(for: unmatchedGmailAddresses)) { predicate, _ in predicate }
        }
        return results
    }

    /// What a photo batch reads of a card.
    private static let batchPhotoKeys: [CNKeyDescriptor] = [
        CNContactEmailAddressesKey as CNKeyDescriptor,
        CNContactImageDataAvailableKey as CNKeyDescriptor,
        CNContactThumbnailImageDataKey as CNKeyDescriptor
    ]

    /// The photos of the cards the email index names for the addresses, read by
    /// identifier. Ambiguous addresses are left for the authoritative lookup, so its
    /// chosen name and photo come from the same card.
    private func photosFromEmailIndex(for normalizedEmails: Set<String>) -> [String: Data] {
        var results: [String: Data] = [:]
        do {
            let index = try currentEmailIndex()
            var cardsByEmail: [String: String] = [:]
            for email in normalizedEmails {
                let identifiers = index.identifiers(listing: email)
                if identifiers.count == 1 {
                    cardsByEmail[email] = identifiers[0]
                } else if identifiers.isEmpty && !index.isEmpty {
                    recordMiss(email, readGeneration: index.generation)
                }
            }
            let identifiers = Array(Set(cardsByEmail.values))
            guard !identifiers.isEmpty else { return results }
            var photosByIdentifier: [String: Data] = [:]
            for contact in try contactReader.contacts(withIdentifiers: identifiers, keysToFetch: Self.batchPhotoKeys) {
                if contact.imageDataAvailable, let imageData = contact.thumbnailImageData {
                    photosByIdentifier[contact.identifier] = imageData
                }
            }
            for (email, card) in cardsByEmail {
                results[email] = photosByIdentifier[card]
            }
        } catch {
            Log.error("Batch contact photo read failed", category: .general, error: error)
        }
        return results
    }
}
