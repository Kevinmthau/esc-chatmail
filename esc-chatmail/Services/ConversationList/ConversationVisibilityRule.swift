import Foundation

/// Which conversations a list query shows, as values: the search text, the addresses of the
/// Contacts cards whose name contains it, the filter, and the contact set. The one definition
/// of a row's visibility: the main thread asks it through `ConversationFilterService.matches`,
/// and the list's off-main scan carries it to a private context
/// (`ConversationWindowProvider.scanStoredRows`), so the two cannot disagree (architecture
/// review 2026-11, conversation-list-ui#2).
///
/// `matches` reads only the conversation's title, snippet, unread count and its participants'
/// addresses, on whatever queue its caller is on; the caller is on the conversation's context's
/// queue.
struct ConversationVisibilityRule: Sendable, Equatable {
    /// Trimmed; empty for no search.
    let searchText: String
    /// Normalized, as `Person.email` is stored.
    let searchCardAddresses: Set<String>
    let filter: ConversationFilter
    /// Normalized; what `.contacts` and `.other` ask a participant's address against.
    let contactEmails: Set<String>

    init(
        searchText: String,
        searchCardAddresses: Set<String>,
        filter: ConversationFilter,
        contactEmails: Set<String>
    ) {
        self.searchText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.searchCardAddresses = searchCardAddresses
        self.filter = filter
        self.contactEmails = contactEmails
    }

    /// Whether the conversation is shown: it matches the search, and the filter.
    func matches(_ conversation: Conversation) -> Bool {
        matchesSearch(conversation) && matchesFilter(conversation)
    }

    private func matchesSearch(_ conversation: Conversation) -> Bool {
        guard !searchText.isEmpty else { return true }

        let comparisonOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return conversation.displayName?.range(of: searchText, options: comparisonOptions) != nil
            || conversation.snippet?.range(of: searchText, options: comparisonOptions) != nil
            || hasParticipant(of: conversation, in: searchCardAddresses)
    }

    private func matchesFilter(_ conversation: Conversation) -> Bool {
        switch filter {
        case .all:
            return true
        case .unread:
            return conversation.inboxUnreadCount > 0
        case .contacts:
            return hasParticipant(of: conversation, in: contactEmails)
        case .other:
            return !hasParticipant(of: conversation, in: contactEmails)
        }
    }

    /// Whether a participant's address, normalized, is one of `addresses`: the in-memory mirror
    /// of the window predicate's card-conversation term, and the contact filters' membership.
    private func hasParticipant(of conversation: Conversation, in addresses: Set<String>) -> Bool {
        guard !addresses.isEmpty else { return false }
        return (conversation.participants ?? []).contains { participant in
            guard let email = participant.person?.email else { return false }
            return addresses.contains(EmailNormalizer.normalize(email))
        }
    }
}
