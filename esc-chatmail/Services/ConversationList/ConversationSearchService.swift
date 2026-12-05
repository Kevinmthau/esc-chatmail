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
            graceTask?.cancel()
            heldChange = true
            lookUpCardAddresses()
            guard !debouncedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                publishHeldChange()
                return
            }
            let clock = clock
            graceTask = Task { [weak self] in
                do { try await clock.sleep(nanoseconds: 50_000_000) } catch { return }
                self?.publishHeldChange()
            }
        }
    }
    /// The addresses, normalized, of the Contacts cards whose name contains the debounced
    /// text: the search also finds a conversation with one of them, whose stored title
    /// may show the address and not the card's name. Empty until the lookup answers. Asked
    /// again on the Contacts coordinator's broadcast (a `.personDisplayInfoDidChange` with
    /// no addresses, after a change in Contacts or of access), so a card renamed while the
    /// search is on screen changes its results without another keystroke.
    private(set) var cardAddresses: Set<String> = []

    // MARK: - Private State

    private var searchDebounceTask: Task<Void, Never>?
    private var cardAddressTask: Task<Void, Never>?
    private var graceTask: Task<Void, Never>?
    private var heldChange = false
    private let debounceInterval: UInt64
    private let clock: any SyncClock
    private let cardAddressLookup: @Sendable (String) async -> Set<String>
    private let notificationCenter: NotificationCenter
    private var contactsChangeObserver: NSObjectProtocol?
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
    ///   - notificationCenter: Source of the Contacts coordinator's broadcast.
    init(
        debounceInterval: UInt64 = 150_000_000,
        clock: any SyncClock = SystemSyncClock(),
        cardAddressLookup: @escaping @Sendable (String) async -> Set<String> = { _ in [] },
        notificationCenter: NotificationCenter = .default
    ) {
        self.debounceInterval = debounceInterval
        self.clock = clock
        self.cardAddressLookup = cardAddressLookup
        self.notificationCenter = notificationCenter
        contactsChangeObserver = notificationCenter.addObserver(
            forName: .personDisplayInfoDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Only the broadcast of every name: a sync's name write names its addresses,
            // and no card changed for it.
            guard PersonDisplayInfoChangeNotification.emails(from: notification).isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.lookUpCardAddresses()
            }
        }
    }

    deinit {
        if let contactsChangeObserver {
            notificationCenter.removeObserver(contactsChangeObserver)
        }
    }

    // MARK: - Public API

    /// Called when the view disappears to clean up resources
    func cleanup() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        cardAddressTask?.cancel()
        cardAddressTask = nil
        graceTask?.cancel()
        graceTask = nil
        heldChange = false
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

    private func publishHeldChange() {
        guard heldChange else { return }
        heldChange = false
        graceTask?.cancel()
        graceTask = nil
        onDebouncedSearchTextChange?()
    }

    /// Asks Contacts, off the main thread, for the cards whose name contains the
    /// debounced text, and publishes their addresses only while that text is current: a
    /// later query's answer never lands under an earlier one. An answer that changed is
    /// published even when empty: a card renamed away no longer matches.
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
                  self.debouncedSearchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            let changed = addresses != self.cardAddresses
            self.cardAddresses = addresses
            if self.heldChange {
                self.publishHeldChange()
            } else if changed {
                self.onCardAddressesChange?()
            }
        }
    }
}
