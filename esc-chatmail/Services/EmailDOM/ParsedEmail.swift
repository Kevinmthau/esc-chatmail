import Foundation

struct ParsedEmailKey: Hashable, Sendable {
    let messageId: String
    let sourceSignature: String
}

struct ParsedEmailAccountGeneration: Equatable, Sendable {
    fileprivate let value: UInt64
}

struct ParsedEmailRenderQualityFacts: Equatable, Sendable {
    let renderableHTML: String
    let metrics: EmailDocumentRenderQualityMetrics
    let visibleText: String
    let hiddenPrimaryContentCount: Int
}

enum EmailRenderQualityHints {
    static let footerLineHints = [
        "unsubscribe",
        "manage preferences",
        "privacy policy",
        "view in browser",
        "view online",
        "do not reply",
        "do-not-reply",
        "all rights reserved",
        "mailing address",
        "terms of use",
        "security center"
    ]

    static let primaryContentHints = [
        "action",
        "button",
        "cta",
        "primary"
    ]
}

/// Immutable value facts derived from one canonical parsed HTML email.
///
/// `EmailDocument` is parsed only while constructing this value. The mutable
/// DOM is not retained, so parsed facts can safely cross concurrency boundaries.
struct ParsedEmail: Equatable, Sendable {
    let key: ParsedEmailKey
    let canonicalHTML: String
    let plainText: String
    let previewPlainText: String?
    let referencedInlineContentIDs: Set<String>
    let htmlMetrics: EmailDocumentHTMLMetrics
    let renderQuality: ParsedEmailRenderQualityFacts?
    let htmlSummary: EmailPreviewHTMLSummary
    let previewImages: [EmailPreviewImage]?

    private init(
        key: ParsedEmailKey,
        canonicalHTML: String,
        plainText: String,
        previewPlainText: String?,
        referencedInlineContentIDs: Set<String>,
        htmlMetrics: EmailDocumentHTMLMetrics,
        renderQuality: ParsedEmailRenderQualityFacts?,
        htmlSummary: EmailPreviewHTMLSummary,
        previewImages: [EmailPreviewImage]?
    ) {
        self.key = key
        self.canonicalHTML = canonicalHTML
        self.plainText = plainText
        self.previewPlainText = previewPlainText
        self.referencedInlineContentIDs = referencedInlineContentIDs
        self.htmlMetrics = htmlMetrics
        self.renderQuality = renderQuality
        self.htmlSummary = htmlSummary
        self.previewImages = previewImages
    }

    private static func makeRenderQualityFacts(
        canonicalHTML: String,
        document: EmailDocument
    ) -> ParsedEmailRenderQualityFacts {
        let renderableHTML = HTMLMeaningfulContentChecker.renderableHTML(from: canonicalHTML)
        let renderableMetrics = document.renderableQualityMetrics(
            footerLineHints: EmailRenderQualityHints.footerLineHints,
            primaryContentHints: EmailRenderQualityHints.primaryContentHints
        )
        return ParsedEmailRenderQualityFacts(
            renderableHTML: renderableHTML,
            metrics: renderableMetrics,
            visibleText: document.renderablePlainText(preserveParagraphs: true),
            hiddenPrimaryContentCount: document.hiddenPrimaryContentCount(
                primaryContentHints: EmailRenderQualityHints.primaryContentHints
            )
        )
    }

    static func parse(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool = false,
        includePreviewImages: Bool = false,
        parser: (String) throws -> EmailDocument? = { try EmailDocument.parse($0) }
    ) throws -> ParsedEmail? {
        guard let document = try parser(canonicalHTML) else {
            return nil
        }
        return ParsedEmail(
            key: ParsedEmailKey(messageId: messageId, sourceSignature: sourceSignature),
            canonicalHTML: canonicalHTML,
            plainText: document.plainText(preserveParagraphs: true),
            previewPlainText: document.previewPlainText(),
            referencedInlineContentIDs: document.referencedInlineContentIDs(),
            htmlMetrics: EmailDocumentHTMLMetrics(classificationHTML: canonicalHTML),
            renderQuality: includeRenderQuality
                ? Self.makeRenderQualityFacts(canonicalHTML: canonicalHTML, document: document)
                : nil,
            htmlSummary: document.previewHTMLSummary(),
            previewImages: includePreviewImages
                ? EmailPreviewImageExtractor().extractImages(from: canonicalHTML)
                : nil
        )
    }
}

extension ParsedEmail {
    /// This parse with `previewImages` set: the images-only upgrade, which keeps every other
    /// fact and the HTML they were read from.
    fileprivate func withPreviewImages(_ images: [EmailPreviewImage]) -> ParsedEmail {
        ParsedEmail(
            key: key,
            canonicalHTML: canonicalHTML,
            plainText: plainText,
            previewPlainText: previewPlainText,
            referencedInlineContentIDs: referencedInlineContentIDs,
            htmlMetrics: htmlMetrics,
            renderQuality: renderQuality,
            htmlSummary: htmlSummary,
            previewImages: images
        )
    }

    /// The UTF-8 bytes of the strings this parse holds, which `ParsedEmailProvider` budgets:
    /// the HTML first, then the texts, the render-quality HTML and the images' strings.
    var estimatedByteCost: Int {
        var bytes = canonicalHTML.utf8.count + plainText.utf8.count + (previewPlainText?.utf8.count ?? 0)
        bytes += referencedInlineContentIDs.reduce(0) { $0 + $1.utf8.count }
        if let renderQuality {
            bytes += renderQuality.renderableHTML.utf8.count + renderQuality.visibleText.utf8.count
        }
        for image in previewImages ?? [] {
            bytes += image.sourceURL.utf8.count + image.descriptor.utf8.count
                + (image.altText?.utf8.count ?? 0) + image.followingText.utf8.count
        }
        let summary = htmlSummary
        bytes += [summary.h1Text, summary.h2Text, summary.titleText, summary.preheaderText]
            .reduce(0) { $0 + ($1?.utf8.count ?? 0) }
        bytes += summary.actionLinkTexts.reduce(0) { $0 + $1.utf8.count }
        return bytes
    }
}

protocol ParsedEmailProviding: Sendable {
    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool,
        includePreviewImages: Bool
    ) async -> ParsedEmail?

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool,
        includePreviewImages: Bool,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async -> ParsedEmail?

    func captureAccountGeneration() async -> ParsedEmailAccountGeneration?
    func isAccountGenerationCurrent(_ generation: ParsedEmailAccountGeneration) async -> Bool

    func invalidate(messageId: String) async
    func invalidate(
        messageId: String,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async
}

extension ParsedEmailProviding {
    func captureAccountGeneration() async -> ParsedEmailAccountGeneration? {
        nil
    }

    func isAccountGenerationCurrent(_ generation: ParsedEmailAccountGeneration) async -> Bool {
        false
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool,
        includePreviewImages: Bool,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async -> ParsedEmail? {
        guard expectedAccountGeneration == nil else { return nil }
        return await parsedEmail(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: includeRenderQuality,
            includePreviewImages: includePreviewImages
        )
    }

    func invalidate(
        messageId: String,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async {
        guard expectedAccountGeneration == nil else { return }
        await invalidate(messageId: messageId)
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String
    ) async -> ParsedEmail? {
        await parsedEmail(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: false,
            includePreviewImages: false
        )
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async -> ParsedEmail? {
        await parsedEmail(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: false,
            includePreviewImages: false,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool
    ) async -> ParsedEmail? {
        await parsedEmail(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: includeRenderQuality,
            includePreviewImages: false
        )
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async -> ParsedEmail? {
        await parsedEmail(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: includeRenderQuality,
            includePreviewImages: false,
            expectedAccountGeneration: expectedAccountGeneration
        )
    }
}

/// Parses received HTML into `ParsedEmail` facts and keeps them, keyed by message and source
/// signature.
///
/// The actor only deduplicates, caches and stores; each parse runs in a detached task
/// (architecture review 2026-11, caching-memory#4, content-pipeline-cpu#4,
/// chat-transcript-ui#5). Until 2026-11-28 the parse ran inside the actor with no suspension:
/// a preview card's request is three DOM parses (the document, the sanitizer's and the image
/// query), so a chat of cards parsed one at a time, the rows a reader had already flung past
/// ahead of the ones on screen, and every bubble's account-generation check waited behind
/// them. Every capture and check of the generation is still an async call on this actor, and
/// none is read from another executor, so it needs no lock. Four things fail silently.
///
/// - Close drains. The synchronous parse used to be the drain: nothing could close the
///   account in the middle of one. Now every parse is registered (`inFlight`, and `abandoned`
///   for those `invalidate` or a newer signature took out of the dedup map) until its task
///   returns, and `closeAccountWorkAndClear` cancels and awaits each one before it clears, so
///   no old-account HTML outlives a sign-out.
/// - A result is stored only by the work still registered for its key, under the generation
///   captured when the request came in (`entryGeneration`): a caller that passed no expected
///   generation is accepted across a close and reopen, so the open flag alone would let it
///   store the old account's parse in the new account's cache.
/// - At most `parsePermitCount` parses run at once, newest first (`ParsedEmailParsePermits`),
///   and a parse still waiting for a permit is cancelled once none of its callers is waiting
///   for it (`waiterCancelled`), registered or abandoned. A SwiftSoup parse that has started
///   cannot be stopped. Both callers production reaches (`MessageBubbleLoader+HTMLAnalysis`,
///   `EmailPreviewSourceLoader`) ask from inside `RenderedMessageCache` producers, which run
///   in tasks of their own and, since PR 576, are cancelled once their last caller has left
///   and a short grace has passed (`produceOrJoin`; neither is a warm). So a row that leaves
///   the screen cancels its caller here once that grace has passed with no new caller, and
///   a parse still waiting for a permit when its last caller goes takes none. The third
///   call site, `HTMLContentLoader+SourcePreparation`'s quality check of an `.original` load
///   with the `.automatic` preference, is reached only by tests: every production
///   `.original` load passes `.preferHTML`.
/// - A memory warning clears the stored entries only (`clearAll`) and never the generation:
///   the same asymmetry as `AttachmentCacheActor`. Parses in flight still store.
///
/// The cache is bounded by count and by the UTF-8 bytes of what each entry holds
/// (`ParsedEmail.estimatedByteCost`), least recently used first, and keeps no entry above a
/// quarter of the byte budget (`maximumEntryShareOfByteLimit`): kept, one would evict every
/// other entry, and be evicted by the next store.
actor ParsedEmailProvider: ParsedEmailProviding, MemoryWarningHandler {
    static let shared = ParsedEmailProvider(startsMemoryWarningObserver: true)

    static let defaultParsePermitCount = 2
    static let defaultByteLimit = 16 * 1024 * 1024
    /// The largest share of the byte budget one entry may take and still be kept.
    static let maximumEntryShareOfByteLimit = 4

    /// What one parse was asked for: a parse that covers a request is joined by it.
    private struct RequestedFacts: Equatable, Sendable {
        let renderQuality: Bool
        let previewImages: Bool

        func covers(_ other: RequestedFacts) -> Bool {
            (renderQuality || !other.renderQuality) && (previewImages || !other.previewImages)
        }

        func areHeld(by parsed: ParsedEmail) -> Bool {
            (!renderQuality || parsed.renderQuality != nil) && (!previewImages || parsed.previewImages != nil)
        }
    }

    private struct ParseWork {
        let id: UUID
        let facts: RequestedFacts
        let task: Task<ParsedEmail?, Never>
        let startedAt: Date
        /// A cached parse of the key existed when this one began, so this one upgrades it.
        let isUpgrade: Bool
        var waiterCount: Int
    }

    private struct Entry {
        let parsed: ParsedEmail
        let byteCost: Int
        var lastAccess: UInt64
    }

    private let parser: @Sendable (String) throws -> EmailDocument?
    private let countLimit: Int
    private let byteLimit: Int
    private let parsePermits: ParsedEmailParsePermits
    private let memoryObserver = MemoryWarningObserver()
    private var cache: [ParsedEmailKey: Entry] = [:]
    private var totalByteCost = 0
    private var accessCounter: UInt64 = 0
    private var inFlight: [ParsedEmailKey: ParseWork] = [:]
    /// Parses taken out of `inFlight` (by `invalidate`, a newer signature of the message, or a
    /// cancellation), kept with their callers' count until they return, so that close can await
    /// them and a queued one is still cancelled once its callers leave.
    private var abandoned: [UUID: ParseWork] = [:]
    private var parseAttemptCount = 0
    private var parseFailureCount = 0
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0

    init(
        countLimit: Int = 256,
        byteLimit: Int = ParsedEmailProvider.defaultByteLimit,
        parsePermitCount: Int = ParsedEmailProvider.defaultParsePermitCount,
        startsMemoryWarningObserver: Bool = false,
        parser: @escaping @Sendable (String) throws -> EmailDocument? = { try EmailDocument.parse($0) }
    ) {
        self.countLimit = countLimit
        self.byteLimit = byteLimit
        self.parsePermits = ParsedEmailParsePermits(count: parsePermitCount)
        self.parser = parser

        if startsMemoryWarningObserver {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.memoryObserver.start(handler: self)
            }
        }
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool = false,
        includePreviewImages: Bool = false
    ) async -> ParsedEmail? {
        await parsedEmail(
            messageId: messageId,
            sourceSignature: sourceSignature,
            canonicalHTML: canonicalHTML,
            includeRenderQuality: includeRenderQuality,
            includePreviewImages: includePreviewImages,
            expectedAccountGeneration: nil
        )
    }

    func parsedEmail(
        messageId: String,
        sourceSignature: String,
        canonicalHTML: String,
        includeRenderQuality: Bool = false,
        includePreviewImages: Bool = false,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async -> ParsedEmail? {
        guard accepts(expectedAccountGeneration) else { return nil }
        let entryGeneration = accountGeneration
        let key = ParsedEmailKey(messageId: messageId, sourceSignature: sourceSignature)
        let requested = RequestedFacts(
            renderQuality: includeRenderQuality,
            previewImages: includePreviewImages
        )

        // Three passes at most: a parse in flight that does not cover the request is awaited, and
        // the request then upgrades what that parse stored, or what a second one stored.
        for pass in 0..<3 {
            guard isStillAccepting(expectedAccountGeneration, entryGeneration: entryGeneration) else {
                return nil
            }
            if let entry = cache[key], requested.areHeld(by: entry.parsed) {
                touch(key)
                logCacheEvent("cache-hit", key: key)
                return entry.parsed
            }
            // A caller already cancelled starts and joins nothing, though it is still answered
            // what is stored: its cancellation handler, which would leave a parse, runs only once
            // a parse is awaited.
            guard !Task.isCancelled else { return nil }
            if let work = inFlight[key], work.task.isCancelled {
                // Its callers all left. Cancelled before it took a permit it parses nothing;
                // cancelled after, it parses to the end and stores nothing, since it is taken out
                // of the map here, and this request parses the key again: a duplicate parse,
                // accepted, for a row back on screen as its parse was given up.
                inFlight.removeValue(forKey: key)
                abandoned[work.id] = work
            }
            if pass == 2, let work = inFlight[key], !work.facts.covers(requested) {
                // The last pass joins only a parse that answers it. The entry an earlier pass
                // awaited can be gone by now (a clear, an eviction, an invalidate, a body over a
                // quarter of the budget, which is never kept) with a fresh plain parse
                // registered meanwhile; joined, it would leave this request with no pass.
                inFlight.removeValue(forKey: key)
                abandoned[work.id] = work
            }
            if var work = inFlight[key] {
                work.waiterCount += 1
                inFlight[key] = work
                let parsed = await awaitParse(work, key: key)
                // Whichever caller resumes first completes the parse, a joiner too: until
                // 2026-11-28 only the caller that started it did, and a joiner that resumed first
                // found it still registered, joined it again (a finished task's value does not
                // suspend) and answered nil once its passes ran out.
                complete(
                    work,
                    key: key,
                    parsed: parsed,
                    expectedAccountGeneration: expectedAccountGeneration,
                    entryGeneration: entryGeneration
                )
                guard work.facts.covers(requested) else { continue }
                guard isStillAccepting(expectedAccountGeneration, entryGeneration: entryGeneration) else {
                    return nil
                }
                return parsed
            }
            return await startParse(
                key: key,
                canonicalHTML: canonicalHTML,
                requested: requested,
                expectedAccountGeneration: expectedAccountGeneration,
                entryGeneration: entryGeneration
            )
        }
        return nil
    }

    func invalidate(messageId: String) async {
        await invalidate(messageId: messageId, expectedAccountGeneration: nil)
    }

    func invalidate(
        messageId: String,
        expectedAccountGeneration: ParsedEmailAccountGeneration?
    ) async {
        guard accepts(expectedAccountGeneration) else { return }
        removeEntries { $0.messageId == messageId }
        abandonInFlight { $0.messageId == messageId }
    }

    /// The stored entries, and nothing else: parses in flight still store, and the account
    /// generation stays (a memory warning's clear, `AttachmentCacheActor`'s asymmetry).
    func clearAll() {
        cache.removeAll()
        totalByteCost = 0
    }

    func handleMemoryWarning() async {
        clearAll()
    }

    /// Closes the account's work: refuses new requests, cancels every parse running or waiting
    /// for a permit, the abandoned ones included, takes them out of the registry and awaits
    /// each, then clears. Its caller (`HTMLContentLoader.closeAccountWorkAndClearCaches`, part
    /// of the account transition's fan-out) awaits it, so no parse of the old account is left
    /// when the transition reopens account work; the account's HTML files were already moved out
    /// of use before that fan-out (`AuthSession`). A request that came in before the close stores
    /// nothing after it: its captured generation is behind.
    func closeAccountWorkAndClear() async {
        acceptsAccountWork = false
        accountGeneration &+= 1
        let tasks = inFlight.values.map(\.task) + abandoned.values.map(\.task)
        inFlight.removeAll()
        abandoned.removeAll()
        for task in tasks {
            task.cancel()
        }
        clearAll()
        for task in tasks {
            _ = await task.value
        }
    }

    func reopenAccountWork() {
        accountGeneration &+= 1
        acceptsAccountWork = true
    }

    func captureAccountGeneration() async -> ParsedEmailAccountGeneration? {
        guard acceptsAccountWork else { return nil }
        return ParsedEmailAccountGeneration(value: accountGeneration)
    }

    func isAccountGenerationCurrent(_ generation: ParsedEmailAccountGeneration) async -> Bool {
        accepts(generation)
    }

#if DEBUG
    func debugParseAttemptCount() -> Int {
        parseAttemptCount
    }

    func debugParseFailureCount() -> Int {
        parseFailureCount
    }

    func debugCachedCount() -> Int {
        cache.count
    }

    func debugCachedSourceSignatures(messageId: String) -> Set<String> {
        Set(cache.keys.filter { $0.messageId == messageId }.map(\.sourceSignature))
    }

    func debugCachedByteCost() -> Int {
        totalByteCost
    }

    func debugRegisteredParseCount() -> Int {
        inFlight.count + abandoned.count
    }
#endif

    // MARK: - Parsing

    private func startParse(
        key: ParsedEmailKey,
        canonicalHTML: String,
        requested: RequestedFacts,
        expectedAccountGeneration: ParsedEmailAccountGeneration?,
        entryGeneration: UInt64
    ) async -> ParsedEmail? {
        let cached = cache[key]?.parsed
        let facts = RequestedFacts(
            renderQuality: requested.renderQuality || cached?.renderQuality != nil,
            previewImages: requested.previewImages || cached?.previewImages != nil
        )
        let parser = self.parser
        let permits = self.parsePermits
        let task: Task<ParsedEmail?, Never>
        if let cached, cached.renderQuality != nil || !facts.renderQuality {
            // Only the images are missing: they are extracted from the stored HTML (sanitize,
            // then query, as for a first parse) and the other facts kept, instead of parsing
            // the whole document again.
            task = Task.detached(priority: Task.currentPriority) {
                guard await permits.acquire() else { return nil }
                defer { permits.release() }
                guard !Task.isCancelled else { return nil }
                let images = EmailPreviewImageExtractor().extractImages(from: cached.canonicalHTML)
                return cached.withPreviewImages(images)
            }
        } else {
            parseAttemptCount += 1
            if cached == nil {
                pruneStaleEntries(for: key.messageId, keeping: key)
            }
            // A render-quality upgrade keeps the images already extracted.
            let carriedImages = cached?.previewImages
            task = Task.detached(priority: Task.currentPriority) {
                guard await permits.acquire() else { return nil }
                defer { permits.release() }
                guard !Task.isCancelled else { return nil }
                guard let parsed = try? ParsedEmail.parse(
                    messageId: key.messageId,
                    sourceSignature: key.sourceSignature,
                    canonicalHTML: canonicalHTML,
                    includeRenderQuality: facts.renderQuality,
                    includePreviewImages: facts.previewImages && carriedImages == nil,
                    parser: parser
                ) else {
                    return nil
                }
                return carriedImages.map(parsed.withPreviewImages) ?? parsed
            }
        }

        let work = ParseWork(
            id: UUID(),
            facts: facts,
            task: task,
            startedAt: Date(),
            isUpgrade: cached != nil,
            waiterCount: 1
        )
        inFlight[key] = work
        let parsed = await awaitParse(work, key: key)
        complete(
            work,
            key: key,
            parsed: parsed,
            expectedAccountGeneration: expectedAccountGeneration,
            entryGeneration: entryGeneration
        )
        guard let parsed,
              isStillAccepting(expectedAccountGeneration, entryGeneration: entryGeneration) else {
            return nil
        }
        return parsed
    }

    /// Awaits a registered parse as one of its callers. A caller whose task is cancelled stops
    /// counting, and once none is left a parse still waiting for a permit is cancelled.
    private func awaitParse(_ work: ParseWork, key: ParsedEmailKey) async -> ParsedEmail? {
        let workID = work.id
        let task = work.task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.waiterCancelled(workID: workID, key: key) }
        }
    }

    /// A caller of the work was cancelled. Once none is left the work is cancelled, whether it
    /// is still registered or was abandoned: an abandoned parse still waiting for a permit would
    /// otherwise take one for nobody.
    private func waiterCancelled(workID: UUID, key: ParsedEmailKey) {
        if var work = inFlight[key], work.id == workID {
            work.waiterCount -= 1
            inFlight[key] = work
            if work.waiterCount <= 0 {
                work.task.cancel()
            }
        } else if var work = abandoned[workID] {
            work.waiterCount -= 1
            abandoned[workID] = work
            if work.waiterCount <= 0 {
                work.task.cancel()
            }
        }
    }

    /// Completes a finished parse, once, by whichever of its callers resumes first: takes it out
    /// of the registry and, if it was still the key's work and parsed something, stores it under
    /// that caller's account checks, pruning any other signature of the message stored while it
    /// ran. The other callers find it gone and change nothing.
    private func complete(
        _ work: ParseWork,
        key: ParsedEmailKey,
        parsed: ParsedEmail?,
        expectedAccountGeneration: ParsedEmailAccountGeneration?,
        entryGeneration: UInt64
    ) {
        abandoned.removeValue(forKey: work.id)
        guard inFlight[key]?.id == work.id else { return }
        inFlight.removeValue(forKey: key)

        guard let parsed else {
            if !work.task.isCancelled {
                parseFailureCount += 1
                logFailure(key: key, duration: Date().timeIntervalSince(work.startedAt))
            }
            return
        }
        guard isStillAccepting(expectedAccountGeneration, entryGeneration: entryGeneration) else {
            return
        }
        pruneStaleEntries(for: key.messageId, keeping: key)
        store(parsed, for: key)
        logCacheEvent(
            work.isUpgrade ? "cache-upgrade" : "cache-miss",
            key: key,
            duration: Date().timeIntervalSince(work.startedAt)
        )
    }

    private func abandonInFlight(where shouldAbandon: (ParsedEmailKey) -> Bool) {
        for (key, work) in inFlight where shouldAbandon(key) {
            inFlight.removeValue(forKey: key)
            abandoned[work.id] = work
        }
    }

    // MARK: - Storage

    private func store(_ parsed: ParsedEmail, for key: ParsedEmailKey) {
        let byteCost = parsed.estimatedByteCost
        guard byteCost <= byteLimit / Self.maximumEntryShareOfByteLimit else {
            // Kept, it would evict every other entry and be evicted by the next store.
            return
        }
        if let replaced = cache[key] {
            totalByteCost -= replaced.byteCost
        }
        accessCounter &+= 1
        let entry = Entry(parsed: parsed, byteCost: byteCost, lastAccess: accessCounter)
        cache[key] = entry
        totalByteCost += entry.byteCost
        enforceLimits(sparing: key)
    }

    private func touch(_ key: ParsedEmailKey) {
        guard var entry = cache[key] else { return }
        accessCounter &+= 1
        entry.lastAccess = accessCounter
        cache[key] = entry
    }

    /// Least recently used first, until both the count and the byte budget are met, sparing the
    /// entry just stored (which `store` keeps below a quarter of the budget).
    private func enforceLimits(sparing spared: ParsedEmailKey) {
        guard countLimit > 0 else {
            clearAll()
            return
        }
        while cache.count > countLimit || (totalByteCost > byteLimit && cache.count > 1) {
            var oldest: (key: ParsedEmailKey, lastAccess: UInt64)?
            for (key, entry) in cache where key != spared {
                if oldest.map({ entry.lastAccess < $0.lastAccess }) ?? true {
                    oldest = (key, entry.lastAccess)
                }
            }
            guard let oldest else { return }
            removeEntries { $0 == oldest.key }
        }
    }

    private func removeEntries(where shouldRemove: (ParsedEmailKey) -> Bool) {
        for key in cache.keys where shouldRemove(key) {
            if let removed = cache.removeValue(forKey: key) {
                totalByteCost -= removed.byteCost
            }
        }
    }

    private func pruneStaleEntries(for messageId: String, keeping key: ParsedEmailKey) {
        removeEntries { $0.messageId == messageId && $0 != key }
        abandonInFlight { $0.messageId == messageId && $0 != key }
    }

    // MARK: - Account

    private func accepts(_ expectedGeneration: ParsedEmailAccountGeneration?) -> Bool {
        guard acceptsAccountWork else { return false }
        return expectedGeneration.map { $0.value == accountGeneration } ?? true
    }

    private func isStillAccepting(
        _ expectedGeneration: ParsedEmailAccountGeneration?,
        entryGeneration: UInt64
    ) -> Bool {
        accepts(expectedGeneration) && accountGeneration == entryGeneration
    }

    private func logCacheEvent(
        _ event: String,
        key: ParsedEmailKey,
        duration: TimeInterval? = nil
    ) {
        var components = [
            "ParsedEmailProvider",
            "event=\(event)",
            "message=\(key.messageId)",
            "sourceSignature=\(key.sourceSignature)"
        ]
        if let duration {
            components.append("duration=\(String(format: "%.3f", duration))s")
        }

        Log.diagnostic(.htmlPreview, level: .debug, components.joined(separator: " "), category: .ui)
    }

    private func logFailure(key: ParsedEmailKey, duration: TimeInterval) {
        Log.diagnostic(
            .htmlPreview,
            level: .debug,
            "ParsedEmailProvider event=parse-failure message=\(key.messageId) sourceSignature=\(key.sourceSignature) duration=\(String(format: "%.3f", duration))s failures=\(parseFailureCount)",
            category: .ui
        )
    }
}
