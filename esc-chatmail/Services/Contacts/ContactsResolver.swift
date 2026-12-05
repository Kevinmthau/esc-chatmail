import Foundation
import Contacts

// MARK: - ContactsResolver

/// Actor-based contacts resolver for avatar and display name lookup.
/// Uses actor isolation instead of manual DispatchQueue synchronization.
///
/// The implementation is split across multiple files:
/// - `Contacts/ContactMatch.swift`: ContactMatch class, protocol, errors
/// - `Contacts/ContactSearchService.swift`: CNContact search and matching
///
/// A lookup only reads: it writes no `Person` row and no avatar file. Until 2026-11-28 a
/// cold match overwrote `Person.displayName` with the card's name ("address book name
/// always takes precedence") and wrote the card's photo to a file, while the sync writers
/// put back any header name that ranks better, so a nickname card flipped the stored name
/// at most once per launch and the next message flipped it back, each time with a save,
/// a file write and a reload of the rows; and with access withdrawn the card's name and
/// photo stayed (architecture review 2026-11, contacts-person#4). The display ranks the
/// live contact name first wherever it shows one (`PersonDisplayNameResolver`), so the
/// stored name is the header ranking's alone, and the photo is the live match's.
///
/// A match is cached (`cache`, cleared by `invalidateAllCache`), and so is a search
/// that found no card (`missCache`), stamped with the Contacts generation read before
/// the search and taken only while that generation is current. The generation is bumped
/// by the resolver's own `CNContactStoreDidChange` observer, at once on the posting
/// thread, by an authorization change and by `invalidateAllCache`; an edit's
/// `invalidateCache(for:)` and a settled change's `invalidateMatchesAfterStoreChange`
/// leave it, the post having moved it already. Until 2026-11-28 no miss
/// was cached, and a Gmail address on no card (the predicate cannot match it once dots
/// and +tags are stripped) walked the whole address book with thumbnails on every bubble
/// load, rollup rebuild and prewarm (architecture review 2026-11, contacts-person#2,
/// scalability step 13). A search that failed is no miss and is never cached, and a miss
/// is cached only with full access: under limited access a card the user did not share
/// can still list the address. What Contacts answer before the device's first unlock
/// has not been measured: a read that answers empty there without throwing is cached as
/// a miss until the next change in Contacts or authorization. The email index walked
/// then would answer "no card" for every address until that change, so an index in which
/// no card lists an address is not kept (`currentEmailIndex`): the next use walks again.
/// An empty index is inconclusive and does not establish a miss.
actor ContactsResolver: ContactsResolving, MemoryWarningHandler {
    static let shared = ContactsResolver()

    // MARK: - Dependencies (internal for extensions)

    let contactReader: ContactStoreReading

    // MARK: - State

    private let cache = NSCache<NSString, ContactMatch>()
    /// Addresses a search found on no card, each with the Contacts generation read
    /// before its search (`ContactsReadGeneration`); an entry from an earlier
    /// generation is no answer.
    private let missCache = NSCache<NSString, NSNumber>()
    private nonisolated let contactsGeneration: ContactsReadGeneration
    /// The address book's addresses, walked once per Contacts generation
    /// (`ContactEmailIndex`); nil until a Gmail miss, a photo batch or a card name
    /// search needs it, and after the caches were cleared, a memory warning, or a settled
    /// change in Contacts that left it stale. Its size has not been measured: it holds
    /// every address and identifier of the address book, and every card that lists an
    /// address until a search formats their names.
    private var emailIndex: ContactEmailIndex?
    private let memoryObserver = MemoryWarningObserver()
    private let notificationCenter: NotificationCenter
    private let storeChangeObserver: NSObjectProtocol

    /// The Contacts generation now, for tests of what moves it.
    var currentContactsGeneration: UInt64 {
        contactsGeneration.current
    }

    /// Whether an email index is kept, for tests of what drops it.
    var holdsEmailIndex: Bool {
        emailIndex != nil
    }
    private var authorizationStatus: CNAuthorizationStatus
    // The system status read is thread-safe; tests supply a synchronized provider.
    // Compose also reads it synchronously before exposing an already-published row.
    private nonisolated(unsafe) let authorizationStatusProvider: () -> CNAuthorizationStatus
    private let accessRequester: () async throws -> Bool
    private let contactLookup: ((String) -> ContactMatch?)?
    /// Deduplicates concurrent permission requests: CNContactStore misbehaves
    /// when requestAccess is invoked multiple times in flight (the CI/on-device
    /// hang class), so every caller awaits the one stored request.
    private var accessRequestTask: Task<CNAuthorizationStatus, Never>?
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0
    private var accountGenerationToken = ParticipantCacheAccountGenerationToken(value: 0)
    private var activeOperationCounts: [UInt64: Int] = [:]
    private var drainWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]

    // MARK: - Initialization

    /// The status-provider, access-requester, contact-reader and notification-center
    /// parameters are testing seams; production code uses `shared`, which reads the
    /// device's Contacts and observes `.default`.
    init(
        authorizationStatusProvider: @escaping () -> CNAuthorizationStatus = {
            CNContactStore.authorizationStatus(for: .contacts)
        },
        accessRequester: (() async throws -> Bool)? = nil,
        contactLookup: ((String) -> ContactMatch?)? = nil,
        contactReader: ContactStoreReading? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        let store = CNContactStore()
        self.contactReader = contactReader ?? SystemContactStore(store: store)
        self.contactLookup = contactLookup
        self.cache.countLimit = 500
        self.missCache.countLimit = 2_000
        self.notificationCenter = notificationCenter
        let generation = ContactsReadGeneration()
        self.contactsGeneration = generation
        // On the posting thread, not the actor's: a search running when Contacts change
        // must find its generation already gone when it would stamp a miss.
        self.storeChangeObserver = notificationCenter.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: nil
        ) { _ in
            generation.bump()
        }
        self.authorizationStatusProvider = authorizationStatusProvider
        self.accessRequester = accessRequester ?? { try await store.requestAccess(for: .contacts) }
        self.authorizationStatus = authorizationStatusProvider()

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.memoryObserver.start(handler: self)
        }
    }

    // MARK: - MemoryWarningHandler

    /// Drops the email index, the one thing here that `NSCache` does not let go of by
    /// itself; the next use walks the address book again.
    func handleMemoryWarning() async {
        emailIndex = nil
    }

    deinit {
        notificationCenter.removeObserver(storeChangeObserver)
    }

    // MARK: - ContactsResolving Protocol

    /// Verifies contacts access without ever presenting the permission dialog.
    /// `.notDetermined` throws immediately so lookups degrade to header/stored
    /// names instead of suspending behind the prompt; the deliberate prompt
    /// lives in `requestAccessIfNeeded()`.
    public func ensureAuthorization() async throws {
        let status = authorizationStatusProvider()
        if status != authorizationStatus {
            // A grant, a withdrawal or limited access changes what a search can see.
            contactsGeneration.bump()
        }
        authorizationStatus = status

        if status == .authorized {
            return
        }

        if status.isLimitedAccess {
            // Limited access is treated as authorized for our purposes.
            return
        }

        if status == .notDetermined {
            throw ContactsError.accessNotDetermined
        }

        if status == .denied {
            throw ContactsError.accessDenied
        }

        if status == .restricted {
            throw ContactsError.accessRestricted
        }

        // Fail closed for any future/unknown status values.
        throw ContactsError.accessDenied
    }

    /// The single deliberate permission entry point. Presents the system dialog
    /// when status is `.notDetermined`, deduplicating concurrent callers onto
    /// one CNContactStore request. On grant, drops cached negative matches so
    /// resolution picks up address-book data immediately.
    @discardableResult
    public func requestAccessIfNeeded() async -> CNAuthorizationStatus {
        if let accessRequestTask {
            return await accessRequestTask.value
        }

        let status = authorizationStatusProvider()
        if status != authorizationStatus {
            // As in `ensureAuthorization`: what a search can see changed.
            contactsGeneration.bump()
        }
        authorizationStatus = status
        guard status == .notDetermined else {
            return status
        }

        let requestTask = Task<CNAuthorizationStatus, Never> { [accessRequester, authorizationStatusProvider] in
            _ = try? await accessRequester()
            return authorizationStatusProvider()
        }
        accessRequestTask = requestTask
        let updatedStatus = await requestTask.value
        accessRequestTask = nil
        if updatedStatus != authorizationStatus {
            contactsGeneration.bump()
        }
        authorizationStatus = updatedStatus

        if isUsableAuthorizationStatus(updatedStatus) {
            invalidateAllCache()
        }

        return updatedStatus
    }

    private func isUsableAuthorizationStatus(_ status: CNAuthorizationStatus) -> Bool {
        if status == .authorized {
            return true
        }
        if status.isLimitedAccess {
            return true
        }
        return false
    }

    public func lookup(email: String) async -> ContactMatch? {
        guard let generation = beginAccountOperation() else { return nil }
        defer { finishAccountOperation(generation) }

        let normalizedEmail = EmailNormalizer.normalize(email)

        // Check cache first
        if let cached = cache.object(forKey: normalizedEmail as NSString) {
            return cached
        }

        // Ensure we have authorization
        do {
            try await ensureAuthorization()
        } catch {
            logAuthorizationFailure(error, operation: "lookup")
            return nil
        }
        guard isCurrentAccountGeneration(generation) else { return nil }
        if isKnownMiss(normalizedEmail) {
            return nil
        }

        // Search contacts (uses extension method). The `contactLookup` seam replaces the
        // whole search, so what it answers is never taken for a miss.
        let match: ContactMatch?
        if let contactLookup {
            match = contactLookup(normalizedEmail)
        } else {
            match = searchAndRecordMiss(for: normalizedEmail)
        }

        // Cache the result
        if let match = match {
            cache.setObject(match, forKey: normalizedEmail as NSString)
        }

        return isCurrentAccountGeneration(generation) ? match : nil
    }

    public func prewarm(emails: [String]) async {
        guard let generation = beginAccountOperation() else { return }
        defer { finishAccountOperation(generation) }

        // Ensure authorization once before batch lookups
        do {
            try await ensureAuthorization()
        } catch {
            logAuthorizationFailure(error, operation: "prewarm")
            return
        }
        guard isCurrentAccountGeneration(generation) else { return }

        // Dedupe and normalize emails
        let uniqueEmails = Set(emails.map { EmailNormalizer.normalize($0) })

        // Populate cache for all unique emails
        for email in uniqueEmails {
            // Skip if already cached, as a match or as a miss
            if cache.object(forKey: email as NSString) != nil || isKnownMiss(email) {
                continue
            }
            // Search and cache
            if let match = searchAndRecordMiss(for: email) {
                cache.setObject(match, forKey: email as NSString)
            }
        }
    }

    /// The search, recording a miss for an address it found on no card, under the
    /// generation read before it, and only with full access.
    private func searchAndRecordMiss(for normalizedEmail: String) -> ContactMatch? {
        let readGeneration = contactsGeneration.current
        switch searchContactResult(for: normalizedEmail) {
        case .found(let match):
            return match
        case .notFound:
            recordMiss(normalizedEmail, readGeneration: readGeneration)
            return nil
        case .failed:
            return nil
        }
    }

    /// Record only an answer read with full access that is still current.
    func recordMiss(_ email: String, readGeneration: UInt64) {
        guard authorizationStatus == .authorized, authorizationStatusProvider() == .authorized,
              contactsGeneration.current == readGeneration else { return }
        missCache.setObject(NSNumber(value: readGeneration), forKey: email as NSString)
    }

    /// The email index for the current Contacts generation, walking the address book
    /// when there is none (`ContactEmailIndex`). Throws when the walk failed. Only from an
    /// admitted account operation (lookup, prewarm, a photo batch).
    ///
    /// Kept only with full access, as a miss is: under limited access the user can share
    /// more cards, and nothing says when, so a kept index would hide them as a cached miss
    /// would. There each answer walks, as before the index. Not kept either when no card
    /// lists an address (see the type's note on the first unlock).
    ///
    /// Rebuilds are not debounced: each change in Contacts moves the generation, and the
    /// first use after it walks again, so a burst of changes (an import, an iCloud sync)
    /// with lookups between them walks once for each change that a lookup follows.
    func currentEmailIndex() throws -> ContactEmailIndex {
        // Read before the walk: a change reported during it leaves this index stale.
        let generation = contactsGeneration.current
        if let emailIndex, emailIndex.generation == generation {
            return emailIndex
        }
        let index = try ContactEmailIndex(generation: generation, reading: contactReader)
        emailIndex = authorizationStatus == .authorized && authorizationStatusProvider() == .authorized
            && contactsGeneration.current == generation && !index.isEmpty ? index : nil
        return index
    }

    /// Whether a search under the current Contacts generation found no card for the
    /// address.
    private func isKnownMiss(_ normalizedEmail: String) -> Bool {
        guard let stamp = missCache.object(forKey: normalizedEmail as NSString) else { return false }
        return stamp.uint64Value == contactsGeneration.current
    }

    /// The addresses, normalized, of every card whose name contains `query`, for the
    /// conversation list's search: a row titled by a contact's name its stored title does
    /// not carry is found by that name (the stored title is the senders' header names, and
    /// a lookup writes no card name into it). Answered from the email index, on this actor,
    /// never on the main thread; empty without access or when the index cannot be read.
    ///
    /// Under limited access the email index is not kept (`currentEmailIndex`), so each
    /// debounced query walks the cards the user shared; that walk is small and off the main
    /// thread.
    ///
    /// - Parameter excluding: Addresses never answered, normalized: the user's own, which
    ///   every conversation has and no list title shows, so the user's own card matching
    ///   would match every chat.
    func addressesOfCards(matching query: String, excluding: Set<String> = []) async -> Set<String> {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, let generation = beginAccountOperation() else { return [] }
        defer { finishAccountOperation(generation) }
        do {
            try await ensureAuthorization()
        } catch {
            logAuthorizationFailure(error, operation: "card name search")
            return []
        }
        guard isCurrentAccountGeneration(generation) else { return [] }
        do {
            let addresses = try currentEmailIndex().addresses(ofCardsNamedLike: trimmedQuery)
                .subtracting(excluding.map(EmailNormalizer.normalize))
            return isCurrentAccountGeneration(generation) ? addresses : []
        } catch {
            Log.error("Contact index read failed for a card name search", category: .general, error: error)
            return []
        }
    }

    struct SuggestionResult: Sendable {
        let contactsGeneration: UInt64
        let accountGeneration: ParticipantCacheAccountGenerationToken
        let authorizationStatus: CNAuthorizationStatus
        let suggestions: [ContactSuggestion]
        let photos: [String: Data]
        let fetchedIdentifiers: Set<String>
    }

    /// Reads only matching cards' thumbnails, in one identifier batch. The caller may
    /// reuse its sheet-local photos only while both generations still match.
    func composeSuggestions(matching query: String, cachedGeneration: UInt64?, cachedAccount: ParticipantCacheAccountGenerationToken?, cachedIdentifiers: Set<String>) async -> SuggestionResult? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled, let account = beginAccountOperation() else { return nil }
        defer { finishAccountOperation(account) }
        do { try await ensureAuthorization() } catch { return nil }
        guard isCurrentAccountGeneration(account), !Task.isCancelled else { return nil }
        let generation = contactsGeneration.current
        do {
            let suggestions = try currentEmailIndex().suggestions(matching: trimmed)
            guard !Task.isCancelled, contactsGeneration.current == generation else { return nil }
            let identifiers = Set(suggestions.map(\.cardIdentifier))
            let missing = identifiers.subtracting(authorizationStatus == .authorized && cachedGeneration == generation && cachedAccount === account ? cachedIdentifiers : [])
            var photos: [String: Data] = [:]
            var fetched = Set<String>()
            if !missing.isEmpty {
                let keys: [CNKeyDescriptor] = [CNContactIdentifierKey as CNKeyDescriptor, CNContactImageDataAvailableKey as CNKeyDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor]
                do {
                    for card in try contactReader.contacts(withIdentifiers: Array(missing), keysToFetch: keys) {
                        if card.imageDataAvailable, let data = card.thumbnailImageData { photos[card.identifier] = data }
                    }
                    fetched = missing
                } catch {
                    Log.error("Contact suggestion photo read failed", category: .general, error: error)
                }
            }
            guard !Task.isCancelled, isCurrentAccountGeneration(account), contactsGeneration.current == generation,
                  authorizationStatusProvider() == authorizationStatus else { return nil }
            return SuggestionResult(contactsGeneration: generation, accountGeneration: account, authorizationStatus: authorizationStatus, suggestions: suggestions, photos: photos, fetchedIdentifiers: fetched)
        } catch is CancellationError {
            return nil
        } catch {
            Log.error("Contact suggestion read failed", category: .general, error: error)
            return nil
        }
    }

    func suggestionResultIsCurrent(_ result: SuggestionResult) -> Bool {
        !Task.isCancelled && isCurrentAccountGeneration(result.accountGeneration)
            && contactsGeneration.current == result.contactsGeneration
            && authorizationStatus == result.authorizationStatus
            && authorizationStatusProvider() == result.authorizationStatus && isUsableAuthorizationStatus(authorizationStatus)
    }

    nonisolated func suggestionAuthorizationIsCurrent(_ expected: CNAuthorizationStatus) -> Bool {
        let status = authorizationStatusProvider()
        return status == expected && (status == .authorized || status.isLimitedAccess)
    }

    nonisolated func suggestionContactsGenerationIsCurrent(_ expected: UInt64) -> Bool {
        contactsGeneration.current == expected
    }

    // MARK: - Cache Management

    /// Invalidates cached contact data for a specific email, and tells the rows that show
    /// it (`PersonCache` cleared, then `.personDisplayInfoDidChange` for the address).
    /// Call this after adding or editing a contact. The post was the lookup's, after it
    /// wrote the card's name into the Person row; a lookup writes nothing now, so the
    /// edit's own invalidation is what makes the rows read the card again.
    ///
    /// Removes that address's cache entries only. The Contacts change the edit makes is
    /// posted, and the resolver's observer moves the generation for it; a bump here as
    /// well dropped every cached miss of the process once per edited address.
    public func invalidateCache(for email: String) async {
        let normalizedEmail = EmailNormalizer.normalize(email)
        cache.removeObject(forKey: normalizedEmail as NSString)
        missCache.removeObject(forKey: normalizedEmail as NSString)
        ParticipantRollupDependencyTracker.shared.invalidate(email: normalizedEmail)
        await PersonDisplayInfoChangeNotification.invalidatePersonCacheAndPost(emails: [normalizedEmail])
    }

    /// What a settled change in Contacts clears (`ContactsAuthorizationCoordinator`'s
    /// store-change reaction): the matches, then the rollups that hold them, and an email
    /// index walked before the change, which is no answer now and would otherwise be held
    /// until the next use replaced it. Not the misses, not an index walked since, and not
    /// the generation: the resolver's own observer moved the generation when the change
    /// was posted, which made every miss and index read before it no answer, and a second
    /// move here dropped the misses cached since, read after the change, and walked the
    /// address book again for them.
    public func invalidateMatchesAfterStoreChange() {
        cache.removeAllObjects()
        if let emailIndex, emailIndex.generation != contactsGeneration.current {
            self.emailIndex = nil
        }
        ParticipantRollupDependencyTracker.shared.invalidateAll()
    }

    /// Invalidates all cached contact data.
    /// Call this if a contact was modified and we don't know which emails changed.
    public func invalidateAllCache() {
        cache.removeAllObjects()
        missCache.removeAllObjects()
        emailIndex = nil
        contactsGeneration.bump()
        ParticipantRollupDependencyTracker.shared.invalidateAll()
    }

    // MARK: - Account Lifecycle

    /// Drains the lookups in flight as well as clearing contact memory. A lookup writes
    /// nothing, but its cache holds matches made for the account being closed, and a
    /// lookup in flight would cache one after the clear, so AuthSession keeps this actor in
    /// the participant boundary.
    func closeAccountWorkAndClear() async {
        let closingGeneration = accountGeneration
        if acceptsAccountWork {
            acceptsAccountWork = false
            accountGenerationToken.invalidate()
        }
        invalidateAllCache()
        await waitForAccountOperationsToDrain(generation: closingGeneration)
    }

    func reopenAccountWork() {
        guard !acceptsAccountWork else { return }
        accountGeneration &+= 1
        accountGenerationToken = ParticipantCacheAccountGenerationToken(value: accountGeneration)
        acceptsAccountWork = true
    }

    func captureAccountGeneration() -> ParticipantCacheAccountGenerationToken? {
        guard acceptsAccountWork else { return nil }
        return accountGenerationToken
    }

    private func beginAccountOperation() -> ParticipantCacheAccountGenerationToken? {
        guard acceptsAccountWork, accountGenerationToken.isActive else { return nil }
        let generation = accountGenerationToken
        activeOperationCounts[generation.value, default: 0] += 1
        return generation
    }

    private func finishAccountOperation(_ generation: ParticipantCacheAccountGenerationToken) {
        let remaining = max((activeOperationCounts[generation.value] ?? 1) - 1, 0)
        if remaining == 0 {
            activeOperationCounts[generation.value] = nil
            let waiters = drainWaiters.removeValue(forKey: generation.value) ?? []
            waiters.forEach { $0.resume() }
        } else {
            activeOperationCounts[generation.value] = remaining
        }
    }

    private func waitForAccountOperationsToDrain(generation: UInt64) async {
        guard (activeOperationCounts[generation] ?? 0) > 0 else { return }
        await withCheckedContinuation { continuation in
            drainWaiters[generation, default: []].append(continuation)
        }
    }

    func isCurrentAccountGeneration(
        _ generation: ParticipantCacheAccountGenerationToken
    ) -> Bool {
        acceptsAccountWork
            && generation.value == accountGeneration
            && generation === accountGenerationToken
            && generation.isActive
    }

    private func logAuthorizationFailure(_ error: Error, operation: String) {
        // Not-determined is the normal pre-prompt state on fresh installs and
        // hits every lookup until the deliberate request runs; don't warn-spam.
        if case ContactsError.accessNotDetermined = error {
            Log.debug("Contacts \(operation) skipped: authorization not determined", category: .general)
        } else {
            Log.warning("Contacts authorization failed for \(unredacted: operation): \(error: error)", category: .general)
        }
    }
}

// MARK: - Convenience Methods

extension ContactsResolver {

    /// Resolves just the display name for an email, with a safe placeholder fallback.
    public func resolveDisplayName(for email: String) async -> String {
        let match = await lookup(email: email)
        return PersonDisplayNameResolver.participantDisplayName(
            email: email,
            contactDisplayName: match?.displayName,
            headerDisplayName: nil,
            storedDisplayName: nil
        ).name
    }

    /// Resolves just the avatar data for an email.
    public func resolveAvatarData(for email: String) async -> Data? {
        return await lookup(email: email)?.imageData
    }

    /// Batch resolve avatar data for multiple emails.
    /// Much more efficient than individual lookups when prefetching.
    public func resolveAvatarDataBatch(for emails: [String]) async -> [String: Data] {
        guard !emails.isEmpty else { return [:] }
        guard let generation = beginAccountOperation() else { return [:] }
        defer { finishAccountOperation(generation) }

        // Ensure we have authorization
        do {
            try await ensureAuthorization()
        } catch {
            logAuthorizationFailure(error, operation: "batch lookup")
            return [:]
        }
        guard isCurrentAccountGeneration(generation) else { return [:] }

        // An address a search found on no card under this generation has no photo.
        let normalizedEmails = Set(emails.map { EmailNormalizer.normalize($0) })
            .filter { !isKnownMiss($0) }
        guard !normalizedEmails.isEmpty else { return [:] }

        // Uses extension method
        let results = performBatchLookup(for: normalizedEmails)
        return isCurrentAccountGeneration(generation) ? results : [:]
    }
}
