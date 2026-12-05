import Foundation
import Combine
import Contacts

/// Handles contact searching, autocomplete UI state, and access permissions
@MainActor
final class ContactAutocompleteService: ObservableObject {
    @Published private var storedAutocompleteContacts: [ContactSuggestion] = []
    var autocompleteContacts: [ContactSuggestion] {
        get { cachedAccount?.isActive == false || !authorizationIsCurrent ? [] : storedAutocompleteContacts }
        set { storedAutocompleteContacts = newValue }
    }
    @Published private var hasAutocomplete = false
    var showAutocomplete: Bool {
        get { hasAutocomplete && cachedAccount?.isActive != false && authorizationIsCurrent }
        set { hasAutocomplete = newValue }
    }

    private let resolver: ContactsResolver
    private var cachedGeneration: UInt64?
    private var cachedAccount: ParticipantCacheAccountGenerationToken?
    private var cachedAuthorization: CNAuthorizationStatus?
    private var authorizationIsCurrent: Bool {
        // The resolver observes store changes immediately, before the settled UI broadcast.
        if let cachedGeneration, !resolver.suggestionContactsGenerationIsCurrent(cachedGeneration) { return false }
        guard let cachedAuthorization else { return true }
        return resolver.suggestionAuthorizationIsCurrent(cachedAuthorization)
    }
    private var cachedIdentifiers = Set<String>()
    private var cachedPhotos: [String: Data] = [:]
    private var contactsChangeObserver: AnyCancellable?
    private var selectionInvalidated = false
    private var searchTask: Task<Void, Never>?
    var pendingSearch: Task<Void, Never>? { searchTask }
    private var currentQuery: String?
    private let searchDebounceInterval: UInt64 = 150_000_000 // 150ms in nanoseconds

    init(resolver: ContactsResolver = .shared) {
        self.resolver = resolver
        contactsChangeObserver = NotificationCenter.default.publisher(for: .personDisplayInfoDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard PersonDisplayInfoChangeNotification.emails(from: notification).isEmpty else { return }
                self?.clearAutocomplete()
                self?.selectionInvalidated = true
                self?.cachedPhotos = [:]
                self?.cachedIdentifiers = []
                self?.cachedGeneration = nil
                self?.cachedAccount = nil
                self?.cachedAuthorization = nil
            }
    }

    func requestAccess() async {
        _ = await resolver.requestAccessIfNeeded()
    }

    func searchContacts(query: String) {
        if cachedAccount?.isActive == false || !authorizationIsCurrent {
            clearAutocomplete()
            selectionInvalidated = true
            cachedAccount = nil
            cachedAuthorization = nil
            cachedGeneration = nil
            cachedIdentifiers = []
            cachedPhotos = [:]
        }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query != currentQuery else { return }
        currentQuery = query
        // Cancel any pending search
        searchTask?.cancel()
        autocompleteContacts = []
        showAutocomplete = false

        guard !query.isEmpty else {
            clearAutocomplete()
            return
        }

        // Debounce: wait before searching
        searchTask = Task {
            do {
                try await Task.sleep(nanoseconds: searchDebounceInterval)
            } catch {
                return // Task was cancelled
            }

            guard !Task.isCancelled else { return }

            let result = await resolver.composeSuggestions(matching: query, cachedGeneration: cachedGeneration, cachedAccount: cachedAccount, cachedIdentifiers: cachedIdentifiers)
            guard !Task.isCancelled else { return }
            guard let result, await resolver.suggestionResultIsCurrent(result), !Task.isCancelled else {
                if !Task.isCancelled {
                    currentQuery = nil
                    selectionInvalidated = true
                    cachedGeneration = nil
                    cachedAccount = nil
                    cachedAuthorization = nil
                    cachedIdentifiers = []
                    cachedPhotos = [:]
                }
                return
            }
            let suggestions = result.accountGeneration.withActiveGeneration {
                if cachedGeneration != result.contactsGeneration || cachedAccount !== result.accountGeneration {
                    cachedPhotos = [:]
                    cachedIdentifiers = []
                }
                cachedGeneration = result.contactsGeneration
                cachedAccount = result.accountGeneration
                cachedAuthorization = result.authorizationStatus
                for identifier in result.fetchedIdentifiers { cachedPhotos.removeValue(forKey: identifier) }
                cachedPhotos.merge(result.photos) { _, new in new }
                cachedIdentifiers.formUnion(result.fetchedIdentifiers)
                return result.suggestions.map { suggestion in
                    ContactSuggestion(cardIdentifier: suggestion.cardIdentifier, displayName: suggestion.displayName,
                                      email: suggestion.email, imageData: cachedPhotos[suggestion.cardIdentifier])
                }
            }
            guard let suggestions, result.accountGeneration.isActive, !Task.isCancelled else { return }
            selectionInvalidated = false
            autocompleteContacts = suggestions
            showAutocomplete = !suggestions.isEmpty
        }
    }

    func selectContact(_ contact: ContactSuggestion) -> (email: String, displayName: String)? {
        guard !selectionInvalidated, cachedAccount?.isActive != false, authorizationIsCurrent else {
            clearAutocomplete()
            return nil
        }
        guard currentQuery != nil, showAutocomplete, autocompleteContacts.contains(contact) else { return nil }
        clearAutocomplete()
        return (contact.email, contact.displayName)
    }

    func clearAutocomplete() {
        searchTask?.cancel()
        currentQuery = nil
        autocompleteContacts = []
        showAutocomplete = false
    }
}
