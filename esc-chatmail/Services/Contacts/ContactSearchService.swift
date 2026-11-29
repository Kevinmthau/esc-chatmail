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
    /// address book per Contacts generation, and reads the card by its identifier: the
    /// first card in the store's order that lists the address, which the walk this
    /// replaced took. Used for Gmail addresses, which the predicate cannot match once
    /// their dots are stripped.
    private func searchContactByIndex(for email: String, keysToFetch: [CNKeyDescriptor]) -> ContactSearchResult {
        let normalizedTarget = EmailNormalizer.normalize(email)
        do {
            guard let identifier = try currentEmailIndex().identifiers(listing: normalizedTarget).first else {
                return .notFound
            }
            guard let contact = try contactReader.contacts(withIdentifiers: [identifier], keysToFetch: keysToFetch).first else {
                // The card left after the index was walked: no answer, and no miss either.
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
        var results: [String: Data] = [:]

        let keysToFetch: [CNKeyDescriptor] = [
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactImageDataAvailableKey as CNKeyDescriptor,
            CNContactThumbnailImageDataKey as CNKeyDescriptor
        ]

        // For large batches, find the cards in the email index and read only their
        // photos, by identifier: each address takes the last of its cards, in the
        // store's order, that has a photo, as the walk of the whole address book with
        // thumbnails that this replaced did. For small batches, use individual predicates.
        if normalizedEmails.count > 10 {
            do {
                let index = try currentEmailIndex()
                var cardsByEmail: [String: [String]] = [:]
                for email in normalizedEmails {
                    let identifiers = index.identifiers(listing: email)
                    if !identifiers.isEmpty {
                        cardsByEmail[email] = identifiers
                    }
                }
                let identifiers = Array(Set(cardsByEmail.values.joined()))
                guard !identifiers.isEmpty else { return results }
                var photosByIdentifier: [String: Data] = [:]
                for contact in try contactReader.contacts(withIdentifiers: identifiers, keysToFetch: keysToFetch) {
                    if contact.imageDataAvailable, let imageData = contact.thumbnailImageData {
                        photosByIdentifier[contact.identifier] = imageData
                    }
                }
                for (email, cards) in cardsByEmail {
                    if let card = cards.last(where: { photosByIdentifier[$0] != nil }) {
                        results[email] = photosByIdentifier[card]
                    }
                }
            } catch {
                Log.error("Batch contact photo read failed", category: .general, error: error)
            }
        } else {
            // For smaller batches, use individual predicates (avoids full scan)
            for email in normalizedEmails {
                do {
                    let contacts = try contactReader.contacts(matchingEmailAddress: email, keysToFetch: keysToFetch)
                    if let contact = contacts.first,
                       contact.imageDataAvailable,
                       let imageData = contact.thumbnailImageData {
                        results[email] = imageData
                    }
                } catch {
                    // Individual lookup failed, continue with others
                    continue
                }
            }
        }

        return results
    }
}
