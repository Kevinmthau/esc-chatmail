import Foundation
import Combine

/// Service for handling search input with debouncing in the conversation list
@MainActor
final class ConversationSearchService: ObservableObject {
    // MARK: - Published State

    @Published var searchText = "" {
        didSet {
            debounceSearch()
        }
    }
    @Published private(set) var debouncedSearchText = "" {
        didSet {
            guard debouncedSearchText != oldValue else { return }
            cardAddresses = []
            onDebouncedSearchTextChange?()
            lookUpCardAddresses()
        }
    }
    /// The addresses, normalized, of the Contacts cards whose name contains the debounced
    /// text: the search also finds a conversation with one of them, whose stored title
    /// may show the address and not the card's name. Empty until the lookup answers.
    private(set) var cardAddresses: Set<String> = []

    // MARK: - Private State

    private var searchDebounceTask: Task<Void, Never>?
    private var cardAddressTask: Task<Void, Never>?
    private let debounceInterval: UInt64
    private let clock: any SyncClock
    private let cardAddressLookup: @Sendable (String) async -> Set<String>
    var onDebouncedSearchTextChange: (() -> Void)?
    /// Called when the card lookup for the current text answered addresses.
    var onCardAddressesChange: (() -> Void)?

    // MARK: - Initialization

    /// Creates a new search service
    /// - Parameters:
    ///   - debounceInterval: Debounce interval in nanoseconds (default: 150ms)
    ///   - clock: Sleep source for the debounce delay. Inject `FakeSyncClock`
    ///     in tests to drive the debounce deterministically.
    ///   - cardAddressLookup: The addresses of the Contacts cards whose name contains
    ///     the text (`ContactsResolver.addressesOfCards(matching:)` in the app); none in
    ///     a test that does not give its own.
    init(
        debounceInterval: UInt64 = 150_000_000,
        clock: any SyncClock = SystemSyncClock(),
        cardAddressLookup: @escaping @Sendable (String) async -> Set<String> = { _ in [] }
    ) {
        self.debounceInterval = debounceInterval
        self.clock = clock
        self.cardAddressLookup = cardAddressLookup
    }

    // MARK: - Public API

    /// Called when the view disappears to clean up resources
    func cleanup() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        cardAddressTask?.cancel()
        cardAddressTask = nil
    }

    // MARK: - Private Methods

    private func debounceSearch() {
        searchDebounceTask?.cancel()

        if searchText.isEmpty {
            debouncedSearchText = ""
            return
        }

        let pendingQuery = searchText
        let clock = clock
        let debounceInterval = debounceInterval

        searchDebounceTask = Task { [weak self] in
            do {
                try await clock.sleep(nanoseconds: debounceInterval)
            } catch {
                // Cancellation must bail explicitly here: a cancelled sleep
                // that fell through would skip the debounce delay and publish
                // a superseded query anyway (#119 lineage).
                return
            }

            guard let self, self.searchText == pendingQuery else { return }
            self.debouncedSearchText = pendingQuery
        }
    }

    /// Asks Contacts, off the main thread, for the cards whose name contains the
    /// debounced text, and publishes their addresses only while that text is current: a
    /// later query's answer never lands under an earlier one.
    private func lookUpCardAddresses() {
        cardAddressTask?.cancel()
        let query = debouncedSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            cardAddressTask = nil
            return
        }
        let lookup = cardAddressLookup
        cardAddressTask = Task { [weak self] in
            let addresses = await lookup(query)
            guard !Task.isCancelled, let self,
                  self.debouncedSearchText.trimmingCharacters(in: .whitespacesAndNewlines) == query,
                  !addresses.isEmpty, addresses != self.cardAddresses else { return }
            self.cardAddresses = addresses
            self.onCardAddressesChange?()
        }
    }
}
