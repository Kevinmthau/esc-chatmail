import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

/// Resolves profile photos for email addresses from the device's Contacts, through the
/// resolver's cache, and keeps each answer, a miss included, in memory
/// (`CacheConfig.photoCacheTTL`) until a change in Contacts, an authorization change or a
/// memory warning clears it.
///
/// A photo is the live match's or none. Until 2026-11-28 a match's photo was written to a
/// file under `Documents/Avatars`, named in `Person.avatarURL`, and that file was shown
/// before Contacts was asked, so a photo changed or removed in Contacts, or no longer
/// readable once access was withdrawn, stayed on rows and headers until sign-out
/// (architecture review 2026-11, contacts-person#4). Nothing reads or writes
/// `Person.avatarURL` now, and the files are removed once (`RetiredContactAvatarFiles`).
/// A row draws an avatar per mount, so after the first read the answer comes from memory;
/// the resolver it asks is an actor, so no Contacts read runs on the main thread.
actor ProfilePhotoResolver: MemoryWarningHandler {
    static let shared = ProfilePhotoResolver()

    private struct RequestKey: Hashable, Sendable {
        let accountGeneration: UInt64
        /// The cache's generation when the request started: a request made after a
        /// clear never joins one made before it.
        let cacheGeneration: UInt64
        let email: String
    }

    private struct InFlightRequest {
        let id: UUID
        let task: Task<ProfilePhoto?, Never>
    }

    private let contactsResolver: any ContactsResolving
    /// `nonisolated(unsafe)` for one reader off the actor, `cachedPhoto(forEmail:capturedIn:)`,
    /// which only reads it: NSCache synchronizes its own reads, writes and evictions across
    /// threads, and every write and clear is still made on the actor. A debt marker like
    /// `@unchecked Sendable`: `NSCache` is not declared `Sendable`, so the compiler keeps a
    /// plain `let` of it on the actor.
    private nonisolated(unsafe) let cache: NSCache<NSString, CachedPhoto>
    private let memoryObserver = MemoryWarningObserver()
    private var inFlightRequests: [RequestKey: InFlightRequest] = [:]
    /// Moves at every `clearCache()`. An answer read before a clear is never stored
    /// after it: a request in flight when a change in Contacts cleared the cache would
    /// otherwise keep the old photo, or the old miss, for the TTL (24 hours), and a
    /// re-ask would join it. The memory tier is all the resolver stores: it writes no
    /// avatar file and no `Person.avatarURL` (contacts-person#4).
    private var cacheGeneration: UInt64 = 0
    private var accountGeneration: UInt64 = 0
    // A row must capture the account synchronously with the cache result it draws.
    // Lifecycle changes still run on the actor. Nil closes capture for all readers.
    private let accountGenerationToken = OSAllocatedUnfairLock<ParticipantCacheAccountGenerationToken?>(
        initialState: ParticipantCacheAccountGenerationToken(value: 0)
    )
    private var activeOperationCounts: [UInt64: Int] = [:]
    private var drainWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]

    /// The cache and contactsResolver parameters are testing seams (cost-recording
    /// spy, hermetic contacts stub); production code uses `shared`.
    init(
        cache: NSCache<NSString, CachedPhoto> = NSCache(),
        contactsResolver: any ContactsResolving = ContactsResolver.shared
    ) {
        self.cache = cache
        self.contactsResolver = contactsResolver
        cache.countLimit = CacheConfig.photoCacheSize
        // Set memory limit (assume ~50KB average per photo, allows ~25MB)
        cache.totalCostLimit = 25 * 1024 * 1024

        // Observe memory warnings
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.memoryObserver.start(handler: self)
        }
    }

    // MARK: - MemoryWarningHandler

    func handleMemoryWarning() async {
        clearCache()
    }

    // MARK: - Public API

    /// Resolves a profile photo for an email address
    /// Returns cached result immediately if available, otherwise fetches from sources
    func resolvePhoto(for email: String) async -> ProfilePhoto? {
        guard let generation = beginAccountOperation() else { return nil }
        defer { finishAccountOperation(generation) }

        let normalizedEmail = EmailNormalizer.normalize(email)
        let cacheGenerationAtStart = cacheGeneration

        // Check memory cache first
        if let cached = unexpiredCachedPhoto(forNormalizedEmail: normalizedEmail) {
            return cached.photo
        }

        // Include the account generation in the key. If a close is draining
        // while a newer generation reopens, the new caller must never join the
        // old account's email-keyed request.
        let requestKey = RequestKey(
            accountGeneration: generation.value,
            cacheGeneration: cacheGenerationAtStart,
            email: normalizedEmail
        )
        let request: InFlightRequest
        if let existing = inFlightRequests[requestKey] {
            request = existing
        } else {
            let id = UUID()
            let task = Task<ProfilePhoto?, Never> { [weak self] in
                guard let self else { return nil }
                return await self.fetchPhoto(
                    for: normalizedEmail,
                    accountGeneration: generation
                )
            }
            request = InFlightRequest(id: id, task: task)
            inFlightRequests[requestKey] = request
        }

        let photo = await request.task.value
        if inFlightRequests[requestKey]?.id == request.id {
            inFlightRequests[requestKey] = nil
        }
        guard isCurrentAccountGeneration(generation) else { return nil }
        // Read before a clear: this caller gets it, the cache does not.
        guard cacheGeneration == cacheGenerationAtStart else { return photo }

        // Cache the result (even if nil, to avoid repeated lookups).
        // Cost is the compressed data size; nil negative-cache entries cost ~0.
        let cached = CachedPhoto(photo: photo, timestamp: Date())
        cache.setObject(cached, forKey: normalizedEmail as NSString, cost: cached.estimatedCacheCost)

        return photo
    }

    /// Batch resolve photos for multiple emails, keyed by normalized email, with the account
    /// generation they were read in: nil, with no photos, where the resolver is closed or the
    /// generation ended before they were returned. A caller that keeps where the photos are
    /// rather than the photos asks `cachedPhoto(forEmail:capturedIn:)` with it
    /// (`ParticipantRollupCache`).
    func resolvePhotos(
        for emails: [String]
    ) async -> (photos: [String: ProfilePhoto], generation: ProfilePhotoAccountGeneration?) {
        guard let generation = beginAccountOperation() else { return ([:], nil) }
        defer { finishAccountOperation(generation) }

        var results: [String: ProfilePhoto] = [:]

        await withTaskGroup(of: (String, ProfilePhoto?).self) { group in
            for email in emails {
                group.addTask {
                    let photo = await self.resolvePhoto(for: email)
                    return (email, photo)
                }
            }

            for await (email, photo) in group {
                if let photo = photo {
                    results[EmailNormalizer.normalize(email)] = photo
                }
            }
        }

        guard isCurrentAccountGeneration(generation) else { return ([:], nil) }
        return (results, ProfilePhotoAccountGeneration(generation))
    }

    /// The photo held in memory for `email`, read without a hop onto the actor, for a lookup a
    /// row's body makes on the main thread: the rollup cache keeps which address fills each
    /// photo slot and never the photo's bytes, and reads them here at each lookup
    /// (`ParticipantRollupCache`; architecture review 2026-11, conversation-list-ui#1).
    ///
    /// Nil where nothing is held (never read, cleared by a memory warning or a change in
    /// Contacts, evicted by the cache's limits), where only an expired entry or a miss is held,
    /// and where `generation` is no longer active: after `closeAccountWorkAndClear`, and so in
    /// every later generation, a peek with a token from before the close answers nothing. The
    /// token's lock is held across the read, and the close invalidates the token before it
    /// clears the cache, so a peek either reads before the close or answers nothing.
    nonisolated func cachedPhoto(
        forEmail email: String,
        capturedIn generation: ProfilePhotoAccountGeneration
    ) -> ProfilePhoto? {
        let key = EmailNormalizer.normalize(email) as NSString
        let photo = generation.token.withActiveGeneration { () -> ProfilePhoto? in
            guard let cached = cache.object(forKey: key), !cached.isExpired else { return nil }
            return cached.photo
        }
        return photo ?? nil
    }

    /// Clears the memory cache
    func clearCache() {
        cache.removeAllObjects()
        cacheGeneration &+= 1
    }

    /// Prefetch photos for multiple emails without blocking.
    /// Uses batch contact lookup for efficiency, then caches results in memory.
    /// Emails the memory cache already resolves are skipped up front, so
    /// recurring callers (chat-list reloads, sync batches) do not re-run the
    /// Contacts enumeration for warm entries.
    func prefetchPhotos(for emails: [String]) async {
        guard !emails.isEmpty else { return }
        guard let generation = beginAccountOperation() else { return }
        defer { finishAccountOperation(generation) }
        let cacheGenerationAtStart = cacheGeneration

        // The same gate resolvePhoto(for:) applies: an unexpired memory-cache
        // entry — photo or negative — answers without any lookup, so
        // prefetching it would only repeat the batch lookup.
        let uncachedEmails = emails.filter { email in
            unexpiredCachedPhoto(forNormalizedEmail: EmailNormalizer.normalize(email)) == nil
        }
        guard !uncachedEmails.isEmpty else { return }

        // The caller may already be superseded (the chat list replaces its
        // detached prefetch task on every reload); the Contacts enumeration
        // is the expensive part, so never start it for a cancelled task.
        guard !Task.isCancelled else { return }

        // First, batch lookup from Contacts for efficiency
        let contactPhotos = await contactsResolver.resolveAvatarDataBatch(for: uncachedEmails)
        guard isCurrentAccountGeneration(generation) else { return }

        // Keep the found photos in memory
        for (normalizedEmail, imageData) in contactPhotos {
            guard isCurrentAccountGeneration(generation) else { return }
            // Read before a clear: not stored after it.
            guard cacheGeneration == cacheGenerationAtStart else { return }
            let photo = ProfilePhoto(source: .contacts, imageData: imageData, url: nil)
            let cached = CachedPhoto(photo: photo, timestamp: Date())
            cache.setObject(cached, forKey: normalizedEmail as NSString, cost: cached.estimatedCacheCost)
        }

        // For emails not found in contacts, check cache individually
        let foundEmails = Set(contactPhotos.keys)
        let remainingEmails = uncachedEmails
            .map { EmailNormalizer.normalize($0) }
            .filter { !foundEmails.contains($0) }

        // Resolve remaining emails with structured concurrency
        await withTaskGroup(of: Void.self) { group in
            for email in remainingEmails {
                group.addTask {
                    _ = await self.resolvePhoto(for: email)
                }
            }
        }
    }

    // MARK: - Private Methods

    /// Memory-cache read shared by `resolvePhoto(for:)` and the
    /// `prefetchPhotos(for:)` gate: returns the unexpired cached entry
    /// (photo or negative) for an already-normalized email, evicting an
    /// expired entry so both callers agree the email needs re-resolving.
    private func unexpiredCachedPhoto(forNormalizedEmail normalizedEmail: String) -> CachedPhoto? {
        if let cached = cache.object(forKey: normalizedEmail as NSString) {
            if !cached.isExpired {
                return cached
            }
            cache.removeObject(forKey: normalizedEmail as NSString)
        }
        return nil
    }

    private func fetchPhoto(
        for email: String,
        accountGeneration: ParticipantCacheAccountGenerationToken
    ) async -> ProfilePhoto? {
        guard isCurrentAccountGeneration(accountGeneration), !Task.isCancelled else { return nil }
        guard let contactPhoto = await fetchFromContacts(email: email),
              isCurrentAccountGeneration(accountGeneration),
              !Task.isCancelled else { return nil }
        return ProfilePhoto(source: .contacts, imageData: contactPhoto, url: nil)
    }

    private func fetchFromContacts(email: String) async -> Data? {
        return await contactsResolver.resolveAvatarData(for: email)
    }

    // MARK: - Account Lifecycle

    /// Invalidates old results synchronously, cancels their request tasks, and
    /// drains every old-generation caller before AuthSession resets Core Data.
    ///
    /// The token is invalidated before the cache is cleared: `cachedPhoto(forEmail:capturedIn:)`
    /// reads the cache off the actor under the token's lock, so a peek with the old token is
    /// over before the clear or answers nothing.
    func closeAccountWorkAndClear() async {
        let closingGeneration = accountGeneration
        accountGenerationToken.withLock { token in
            token?.invalidate()
            token = nil
        }
        cache.removeAllObjects()

        let oldRequests = inFlightRequests.filter {
            $0.key.accountGeneration == closingGeneration
        }
        oldRequests.values.forEach { $0.task.cancel() }

        await waitForAccountOperationsToDrain(generation: closingGeneration)
        for (key, request) in oldRequests
        where inFlightRequests[key]?.id == request.id {
            inFlightRequests[key] = nil
        }
    }

    func reopenAccountWork() {
        guard captureAccountGeneration() == nil else { return }
        accountGeneration &+= 1
        let token = ParticipantCacheAccountGenerationToken(value: accountGeneration)
        accountGenerationToken.withLock { $0 = token }
    }

    nonisolated func captureAccountGeneration() -> ParticipantCacheAccountGenerationToken? {
        accountGenerationToken.withLock { $0 }
    }

    private func beginAccountOperation() -> ParticipantCacheAccountGenerationToken? {
        guard let generation = captureAccountGeneration(), generation.isActive else { return nil }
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

    private func isCurrentAccountGeneration(
        _ generation: ParticipantCacheAccountGenerationToken
    ) -> Bool {
        generation.value == accountGeneration && generation === captureAccountGeneration() && generation.isActive
    }
}

// MARK: - Supporting Types

/// The photo resolver's account generation, as `resolvePhotos(for:)` hands it out, and the
/// only thing `cachedPhoto(forEmail:capturedIn:)` takes. Only this file can make one: the
/// token it wraps is the type `PersonCache` and `ContactsResolver` mint too, and theirs stay
/// active through this resolver's close, so a peek admitted by one of them would answer
/// across it. The wrapped token is the resolver's own, whose lock fences the peek.
struct ProfilePhotoAccountGeneration: Sendable {
    fileprivate let token: ParticipantCacheAccountGenerationToken

    fileprivate init(_ token: ParticipantCacheAccountGenerationToken) {
        self.token = token
    }
}

struct ProfilePhoto: Equatable {
    enum Source {
        case contacts
        case cached
    }

    let source: Source
    let imageData: Data?
    let url: String?

    /// Returns PlatformImage from either imageData or by loading from URL
    func loadImage() async -> PlatformImage? {
        if let data = imageData {
            return PlatformImage(data: data)
        }

        if let urlString = url {
            return await RemoteImageFetcher.shared.image(from: urlString)
        }

        return nil
    }
}

/// Internal (not private) and NSObject-backed so tests can construct the
/// resolver's cache type and subclass NSCache with it (ObjC representability).
final class CachedPhoto: NSObject {
    let photo: ProfilePhoto?
    let timestamp: Date

    init(photo: ProfilePhoto?, timestamp: Date) {
        self.photo = photo
        self.timestamp = timestamp
    }

    var isExpired: Bool {
        Date().timeIntervalSince(timestamp) > CacheConfig.photoCacheTTL
    }

    /// NSCache cost: size of the compressed photo bytes. URL-only and nil
    /// (negative-cache) entries are effectively free.
    var estimatedCacheCost: Int {
        photo?.imageData?.count ?? 0
    }
}
