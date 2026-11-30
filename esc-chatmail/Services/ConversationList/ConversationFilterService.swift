import Foundation
import CoreData
import Contacts
import Combine

/// Service for filtering conversations by type (contacts/other) and managing contact cache
@MainActor
final class ConversationFilterService: ObservableObject {
    typealias ContactEmailLoader = (Bool) async -> Set<String>?

    // MARK: - Published State

    @Published var currentFilter: ConversationFilter = .all {
        didSet {
            guard currentFilter != oldValue else { return }
            if currentFilter.requiresContactCache && !hasLoadedContactsCache {
                // The set is read first and the list switches once it is
                // (`finishContactsLoad`): switched at once, Contacts showed an empty list
                // and Other every row, then shrank, for one walk of the address book, now
                // that nothing reads the set ahead of the switch (architecture review
                // 2026-11, contacts-person#5).
                filterChangeAwaitsContactSet = true
                if !isLoadingContactsCache {
                    loadContactsCache(requestAccessIfNeeded: true)
                }
                return
            }
            filterChangeAwaitsContactSet = false
            onFilterStateChange?()
        }
    }
    @Published private(set) var contactEmailsCache: Set<String> = [] {
        didSet {
            guard contactEmailsCache != oldValue else { return }
            onFilterStateChange?()
        }
    }
    /// A switch to a filter that reads the contact set, held until the set is read.
    /// `currentFilter` already names the new filter meanwhile, while the list still shows the
    /// old one's window, so the list pages nothing until the switch reaches it.
    private(set) var filterChangeAwaitsContactSet = false

    // MARK: - Dependencies

    private let notificationCenter: NotificationCenter
    private let contactEmailLoader: ContactEmailLoader

    // MARK: - Private State

    private var contactsLoadTask: Task<Void, Never>?
    private var contactStoreDidChangeObserver: NSObjectProtocol?
    private var isLoadingContactsCache = false
    private var hasLoadedContactsCache = false
    private var pendingContactsCacheInvalidation = false
    var onFilterStateChange: (() -> Void)?

    // MARK: - Initialization

    /// Designated initializer: the service depends only on a loader closure,
    /// so tests inject one directly without building a throwaway
    /// `ContactsService`.
    init(
        contactEmailLoader: @escaping ContactEmailLoader,
        notificationCenter: NotificationCenter = .default
    ) {
        self.notificationCenter = notificationCenter
        self.contactEmailLoader = contactEmailLoader

        // Keep contact-based filtering fresh when the user edits contacts (in-app or via system UI).
        contactStoreDidChangeObserver = notificationCenter.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleContactStoreDidChange()
            }
        }
    }

    /// Production convenience: sources the contact-email cache from
    /// `ContactsService.allContactEmails`, which owns the Contacts-domain
    /// access check and store enumeration.
    convenience init(
        contactsService: ContactsService,
        notificationCenter: NotificationCenter = .default
    ) {
        self.init(
            contactEmailLoader: {
                await contactsService.allContactEmails(requestAccessIfNeeded: $0)
            },
            notificationCenter: notificationCenter
        )
    }

    deinit {
        if let observer = contactStoreDidChangeObserver {
            notificationCenter.removeObserver(observer)
        }
    }

    // MARK: - Filtering

    /// Returns true when the conversation should be visible for the current filter state.
    /// - Parameter searchCardAddresses: Under a search, the addresses of the Contacts
    ///   cards whose name contains the text: a conversation with one of them matches.
    func matches(_ conversation: Conversation, searchText: String, searchCardAddresses: Set<String> = []) -> Bool {
        matchesSearch(conversation, searchText: searchText, searchCardAddresses: searchCardAddresses) &&
        matchesCurrentFilter(conversation)
    }

    /// Checks if a conversation includes a participant from the user's contacts
    private func isConversationWithContact(_ conversation: Conversation) -> Bool {
        guard let participants = conversation.participants else { return false }

        for participant in participants {
            if let email = participant.person?.email {
                if contactEmailsCache.contains(EmailNormalizer.normalize(email)) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Contact Cache Loading

    /// Loads all contact emails into cache for filtering
    func loadContactsCache(requestAccessIfNeeded: Bool = false) {
        // Skip when the cache is already loaded and this call would not request
        // access: every list onAppear re-enumerated the whole address book for
        // an identical result. CNContactStoreDidChange already resets
        // hasLoadedContactsCache, so contact edits still trigger a reload.
        guard !isLoadingContactsCache, !(hasLoadedContactsCache && !requestAccessIfNeeded) else { return }

        isLoadingContactsCache = true
        contactsLoadTask = Task { [weak self] in
            guard let self else { return }

            let loadedEmails = await self.contactEmailLoader(requestAccessIfNeeded)
            guard !Task.isCancelled else { return }

            self.finishContactsLoad(with: loadedEmails)
        }
    }

    /// Cancels any pending tasks
    func cancelTasks() {
        contactsLoadTask?.cancel()
        contactsLoadTask = nil
        isLoadingContactsCache = false
        pendingContactsCacheInvalidation = false
    }

    private func matchesSearch(
        _ conversation: Conversation,
        searchText: String,
        searchCardAddresses: Set<String>
    ) -> Bool {
        let trimmedSearchText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSearchText.isEmpty else { return true }

        let comparisonOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return conversation.displayName?.range(
            of: trimmedSearchText,
            options: comparisonOptions
        ) != nil || conversation.snippet?.range(
            of: trimmedSearchText,
            options: comparisonOptions
        ) != nil || hasParticipant(of: conversation, in: searchCardAddresses)
    }

    /// Whether a participant's address is one of `addresses` (normalized, as
    /// `Person.email` is stored): the in-memory mirror of the window predicate's
    /// `ANY participants.person.email IN` term.
    private func hasParticipant(of conversation: Conversation, in addresses: Set<String>) -> Bool {
        guard !addresses.isEmpty else { return false }
        return (conversation.participants ?? []).contains { participant in
            guard let email = participant.person?.email else { return false }
            return addresses.contains(EmailNormalizer.normalize(email))
        }
    }

    private func matchesCurrentFilter(_ conversation: Conversation) -> Bool {
        switch currentFilter {
        case .all:
            return true
        case .unread:
            return conversation.inboxUnreadCount > 0
        case .contacts:
            return isConversationWithContact(conversation)
        case .other:
            return !isConversationWithContact(conversation)
        }
    }

    /// Marks the set stale and reads it again only for a filter that reads it
    /// (`requiresContactCache`); the switch to such a filter reads it then. Until
    /// 2026-11-28 every change in Contacts walked the whole address book again and
    /// re-filtered the list, under All too (architecture review 2026-11,
    /// contacts-person#5). A load in flight is still read again when it ends, so
    /// its answer, read before the change, is never taken as current.
    private func handleContactStoreDidChange() {
        hasLoadedContactsCache = false

        guard !isLoadingContactsCache else {
            pendingContactsCacheInvalidation = true
            return
        }

        guard currentFilter.requiresContactCache else { return }
        loadContactsCache()
    }

    private func finishContactsLoad(with loadedEmails: Set<String>?) {
        isLoadingContactsCache = false
        contactsLoadTask = nil

        if pendingContactsCacheInvalidation {
            pendingContactsCacheInvalidation = false
            // Stale either way, so it is not kept; it is read again now only for a
            // filter that reads it.
            if currentFilter.requiresContactCache {
                loadContactsCache()
                return
            }
            releaseFilterChangeAwaitingContactSet()
            return
        }

        guard let loadedEmails else {
            // A failed read: the held switch shows what there is rather than waiting.
            releaseFilterChangeAwaitingContactSet()
            return
        }

        let setChanged = contactEmailsCache != loadedEmails
        contactEmailsCache = loadedEmails
        hasLoadedContactsCache = true
        // A set that changed has announced the filter state already (its didSet).
        if setChanged {
            filterChangeAwaitsContactSet = false
        } else {
            releaseFilterChangeAwaitingContactSet()
        }
    }

    /// Lets a switch held for the contact set reach the list.
    private func releaseFilterChangeAwaitingContactSet() {
        guard filterChangeAwaitsContactSet else { return }
        filterChangeAwaitsContactSet = false
        onFilterStateChange?()
    }
}
