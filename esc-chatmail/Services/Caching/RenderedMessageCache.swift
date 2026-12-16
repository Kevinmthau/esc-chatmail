import Foundation

struct RenderedMessageKey: Hashable, Sendable {
    let messageId: String
    let sourceSignature: String
}

struct RenderedMessageVariantKey: Hashable, Sendable, ExpressibleByStringLiteral {
    let rawValue: String

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    init(stringLiteral value: StringLiteralType) {
        self.rawValue = value
    }
}

struct RenderedMessageChatBubbleText: Equatable, Sendable {
    let plainText: String?
    let hasRichContent: Bool
    let quotedParts: [QuotedPart]

    init(plainText: String?, hasRichContent: Bool, quotedParts: [QuotedPart] = []) {
        self.plainText = plainText
        self.hasRichContent = hasRichContent
        self.quotedParts = quotedParts
    }
}

struct RenderedMessageSnapshotMetadata: Equatable, Sendable {
    let snapshotCacheKey: String
    let displayHeight: Double
    let pixelScale: Double
    let createdAt: Date
}

struct RenderedMessageArtifacts: Sendable {
    let sourceSignature: String
    var canonicalPlainText: String?
    var chatBubbleTextByVariant: [RenderedMessageVariantKey: RenderedMessageChatBubbleText] = [:]
    var htmlAnalysisByVariant: [RenderedMessageVariantKey: MessageBubbleHTMLAnalysis] = [:]
    var richContentClassificationByVariant: [RenderedMessageVariantKey: Bool] = [:]
    var previewSourceByVariant: [RenderedMessageVariantKey: EmailPreviewSource] = [:]
    var previewRenderModelByVariant: [RenderedMessageVariantKey: EmailPreviewRenderModel] = [:]
    var wrappedPreviewHTMLByVariant: [RenderedMessageVariantKey: HTMLPreviewPayload] = [:]
    var wrappedOriginalHTMLByVariant: [RenderedMessageVariantKey: PreparedOriginalHTML] = [:]
    var snapshotMetadataByVariant: [RenderedMessageVariantKey: RenderedMessageSnapshotMetadata] = [:]
}

enum RenderedMessageArtifactType: String, Sendable {
    case canonicalPlainText
    case chatBubbleText
    case htmlAnalysis
    case richContentClassification
    case previewSource
    case previewRenderModel
    case wrappedPreviewHTML
    case wrappedOriginalHTML
    case snapshotMetadata
}

enum RenderedMessageInvalidationReason: String, Sendable {
    case sourceSignatureChanged
    case explicit
    case memoryWarning
    case backgroundTrim
    case capacity
}

struct RenderedMessageCacheStatistics: Equatable, Sendable {
    var hits = 0
    var misses = 0
    var producedArtifacts = 0
    var invalidations = 0
    var duplicateWorkAvoided = 0
    var currentEntryCount = 0
}

private struct RenderedMessageCacheEntry: Sendable {
    var artifacts: RenderedMessageArtifacts
    var accessSequence: UInt64
    var estimatedSizeBytes: Int
}

private struct RenderedMessageInFlightKey: Hashable, Sendable {
    let messageKey: RenderedMessageKey
    let artifactType: RenderedMessageArtifactType
    let variantKey: RenderedMessageVariantKey?
}

private struct AnyRenderedArtifactBox: @unchecked Sendable {
    let value: Any?
}

private struct RenderedMessageInvalidationSnapshot: Equatable, Sendable {
    let globalGeneration: UInt64
    let messageGeneration: UInt64
    let sourceGeneration: UInt64
}

struct RenderedMessageCacheAccountGeneration: Hashable, Sendable {
    fileprivate let value: UInt64
}

private struct RenderedMessageInFlightWork: Sendable {
    let id: UUID
    let task: Task<AnyRenderedArtifactBox, Never>
    let invalidationSnapshot: RenderedMessageInvalidationSnapshot
    /// `RenderedMessageCache.memoryPurgeGeneration` when the work began: work begun before a
    /// memory warning or a background trim hands its value to its callers and stores nothing.
    let memoryPurgeGeneration: UInt64
    /// Whether the producer is cancelled once none of its callers is left. A warm's is not: it
    /// exists to have the original ready for a tap, so it finishes without a caller, and stores
    /// what it made unless a memory warning or a background trim came while it ran (an app
    /// switch during the warm leaves the tap to make the original again).
    let cancelsWithItsCallers: Bool
    /// The callers awaiting the work.
    var waiterCount: Int
    /// Bumped each time the last caller leaves, so that only the latest leave's grace can cancel
    /// the work: a caller that came and left within an earlier grace gets a grace of its own.
    var leaveSequence: UInt64 = 0
}

/// A producer's value for one caller, and whether that caller may store it: only the caller that
/// started the work, while the work is still registered for its key and began after the last
/// memory warning or background trim.
private struct RenderedMessageProducedArtifact: Sendable {
    let box: AnyRenderedArtifactBox
    let mayStore: Bool
}

actor RenderedMessageCache: MemoryWarningHandler {
    static let shared = RenderedMessageCache(startsMemoryWarningObserver: true)

    private let countLimit: Int
    private let memoryLimitBytes: Int
    private let memoryObserver = MemoryWarningObserver()
    private var entries: [RenderedMessageKey: RenderedMessageCacheEntry] = [:]
    /// Running sum of `entries[*].estimatedSizeBytes`, so `enforceLimits()`,
    /// which runs on every store, does not reduce over every entry. Three
    /// sites write `entries`: `storeValue` adds the new entry's size and
    /// subtracts the replaced one's, `remove` subtracts, and `touch` only
    /// re-stamps `accessSequence`, so it must leave `estimatedSizeBytes`
    /// unchanged or this total drifts from the sum.
    private var totalEstimatedSizeBytes = 0
    private var keysByMessageId: [String: Set<RenderedMessageKey>] = [:]
    private var inFlight: [RenderedMessageInFlightKey: RenderedMessageInFlightWork] = [:]
    /// Producers taken out of `inFlight` (by an invalidation, `clear`, or their last waiter
    /// leaving) and cancelled, kept until they return so that close can await them: a producer
    /// holds the account's HTML whether or not its value is stored.
    private var retired: [UUID: Task<AnyRenderedArtifactBox, Never>] = [:]
    /// Bumped by each memory warning (`handleMemoryWarning`) and each background trim
    /// (`trimForBackground`), through `removeStoredEntries`.
    private var memoryPurgeGeneration: UInt64 = 0
    /// Callers that hold an invalidation snapshot across an await, from registering or joining a
    /// work to checking its snapshot. The generation maps are compacted only while there is none.
    private var snapshotHolderCount = 0
    /// A memory warning (or a background trim) found a snapshot held and left the compaction to
    /// the moment the last one is released (`releaseSnapshotHold`); left for the next warning,
    /// the maps grew until a warning found none.
    private var isCompactionOwed = false
    /// How long a producer whose callers have all left runs on before it is cancelled. A caller
    /// for the same key that comes within it takes the producer back with its full value: a
    /// card's load is restarted, not given up, at every change of its load key or appearance,
    /// and its new task reaches this actor after the old one's cancellation.
    private let producerCancellationGraceNanoseconds: UInt64
    private var globalInvalidationGeneration: UInt64 = 0
    private var messageInvalidationGenerations: [String: UInt64] = [:]
    private var sourceInvalidationGenerations: [RenderedMessageKey: UInt64] = [:]
    private var accessSequence: UInt64 = 0
    private var statistics = RenderedMessageCacheStatistics()
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0

    init(
        countLimit: Int = 500,
        memoryLimitBytes: Int = 20 * 1024 * 1024,
        producerCancellationGraceNanoseconds: UInt64 = 100_000_000,
        startsMemoryWarningObserver: Bool = false
    ) {
        self.countLimit = countLimit
        self.memoryLimitBytes = memoryLimitBytes
        self.producerCancellationGraceNanoseconds = producerCancellationGraceNanoseconds

        if startsMemoryWarningObserver {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.memoryObserver.start(handler: self)
            }
        }
    }

    func canonicalPlainText(
        messageId: String,
        sourceSignature: String,
        producer: @escaping @Sendable () async -> String?
    ) async -> String? {
        await cachedOrProduce(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .canonicalPlainText,
            variantKey: nil,
            lookup: { $0.canonicalPlainText },
            store: { $0.canonicalPlainText = $1 },
            producer: producer
        )
    }

    func chatBubbleText(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        producer: @escaping @Sendable () async -> RenderedMessageChatBubbleText?
    ) async -> RenderedMessageChatBubbleText? {
        await cachedOrProduce(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .chatBubbleText,
            variantKey: variantKey,
            lookup: { $0.chatBubbleTextByVariant[variantKey] },
            store: { $0.chatBubbleTextByVariant[variantKey] = $1 },
            producer: producer
        )
    }

    func cachedChatBubbleText(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil
    ) -> RenderedMessageChatBubbleText? {
        cachedValue(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .chatBubbleText,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: { $0.chatBubbleTextByVariant[variantKey] }
        )
    }

    func storeChatBubbleText(
        _ value: RenderedMessageChatBubbleText,
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil
    ) {
        storeValue(
            value,
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .chatBubbleText,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration
        ) { artifacts, value in
            artifacts.chatBubbleTextByVariant[variantKey] = value
        }
    }

    func htmlAnalysis(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        producer: @escaping @Sendable () async -> MessageBubbleHTMLAnalysis?
    ) async -> MessageBubbleHTMLAnalysis? {
        await cachedOrProduce(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .htmlAnalysis,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: { $0.htmlAnalysisByVariant[variantKey] },
            store: { $0.htmlAnalysisByVariant[variantKey] = $1 },
            producer: producer
        )
    }

    func richContentClassification(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        producer: @escaping @Sendable () async -> Bool?
    ) async -> Bool? {
        await cachedOrProduce(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .richContentClassification,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: { $0.richContentClassificationByVariant[variantKey] },
            store: { $0.richContentClassificationByVariant[variantKey] = $1 },
            producer: producer
        )
    }

    func cachedRichContentClassification(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey
    ) -> Bool? {
        cachedValue(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .richContentClassification,
            variantKey: variantKey,
            lookup: { $0.richContentClassificationByVariant[variantKey] }
        )
    }

    func storeRichContentClassification(
        _ value: Bool,
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey
    ) {
        storeValue(
            value,
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .richContentClassification,
            variantKey: variantKey
        ) { artifacts, value in
            artifacts.richContentClassificationByVariant[variantKey] = value
        }
    }

    func previewSource(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        producer: @escaping @Sendable () async -> EmailPreviewSource?
    ) async -> EmailPreviewSource? {
        await cachedOrProduce(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .previewSource,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: { $0.previewSourceByVariant[variantKey] },
            store: { $0.previewSourceByVariant[variantKey] = $1 },
            producer: producer
        )
    }

    func previewRenderModel(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        producer: @escaping @Sendable () async -> EmailPreviewRenderModel?
    ) async -> EmailPreviewRenderModel? {
        await cachedOrProduce(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .previewRenderModel,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: { $0.previewRenderModelByVariant[variantKey] },
            store: { $0.previewRenderModelByVariant[variantKey] = $1 },
            producer: producer
        )
    }

    func wrappedPreviewHTML(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        producer: @escaping @Sendable () async -> HTMLPreviewPayload?
    ) async -> HTMLPreviewPayload? {
        await cachedOrProduce(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .wrappedPreviewHTML,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: { $0.wrappedPreviewHTMLByVariant[variantKey] },
            store: { $0.wrappedPreviewHTMLByVariant[variantKey] = $1 },
            producer: producer
        )
    }

    func wrappedOriginalHTML(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        producer: @escaping @Sendable () async -> String?
    ) async -> String? {
        await cacheAwareWrappedOriginalHTML(
            messageId: messageId,
            sourceSignature: sourceSignature,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            producer: {
                guard let html = await producer() else {
                    return nil
                }
                return PreparedOriginalHTML(html: html, shouldCache: true)
            }
        )?.html
    }

    func cacheAwareWrappedOriginalHTML(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        producer: @escaping @Sendable () async -> PreparedOriginalHTML?
    ) async -> PreparedOriginalHTML? {
        guard accepts(expectedAccountGeneration) else { return nil }
        let key = RenderedMessageKey(messageId: messageId, sourceSignature: sourceSignature)

        if let cached = cachedValue(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .wrappedOriginalHTML,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: { $0.wrappedOriginalHTMLByVariant[variantKey] }
        ) {
            return cached
        }

        guard let result = await produceOrJoin(
            key: key,
            artifactType: .wrappedOriginalHTML,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            // A warm (`OriginalEmailSourceLoader`) has the original ready for a tap, so it
            // finishes and stores when the row that asked for it leaves the screen.
            cancelsWithItsCallers: false,
            producer: producer
        ), let produced = result.box.value as? PreparedOriginalHTML else {
            return nil
        }

        guard result.mayStore, produced.shouldCache else {
            return produced
        }

        storeValue(
            produced,
            key: key,
            artifactType: .wrappedOriginalHTML,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration
        ) { artifacts, value in
            artifacts.wrappedOriginalHTMLByVariant[variantKey] = value
        }
        statistics.producedArtifacts += 1
        return produced
    }

    func recordSnapshotMetadata(
        _ metadata: RenderedMessageSnapshotMetadata,
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil
    ) {
        storeValue(
            metadata,
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .snapshotMetadata,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration
        ) { artifacts, value in
            artifacts.snapshotMetadataByVariant[variantKey] = value
        }
    }

    func snapshotMetadata(
        messageId: String,
        sourceSignature: String,
        variantKey: RenderedMessageVariantKey
    ) -> RenderedMessageSnapshotMetadata? {
        cachedValue(
            messageId: messageId,
            sourceSignature: sourceSignature,
            artifactType: .snapshotMetadata,
            variantKey: variantKey,
            lookup: { $0.snapshotMetadataByVariant[variantKey] }
        )
    }

    /// Returns the most recently rendered preview snapshot metadata for a message across all cached
    /// source signatures and variants. Used by the full-view "Original Email" reader to show the
    /// already-rendered preview bitmap instantly while the live WebView paints, without having to
    /// reconstruct the exact (width/dark-mode/source-signature) snapshot cache key.
    func latestSnapshotMetadata(messageId: String) -> RenderedMessageSnapshotMetadata? {
        snapshotMetadataNewestFirst(messageId: messageId).first
    }

    /// The snapshots recorded for the message's newest source, newest first, each key once: the
    /// variants of the content the newest record is for (another appearance, another width). The
    /// reader tries them in turn for its placeholder (`FullEmailReaderSnapshotPlaceholderLookup`),
    /// because the newest can name a snapshot kept in memory only, an incomplete render, which
    /// lapses while an older complete one is still on disk. Records of other sources are left
    /// out: their snapshot is of content the message no longer has.
    func snapshotMetadataNewestFirst(messageId: String) -> [RenderedMessageSnapshotMetadata] {
        guard let keys = keysByMessageId[messageId] else {
            return []
        }

        var newestSource: (key: RenderedMessageKey, createdAt: Date)?
        for key in keys {
            guard let entry = entries[key] else { continue }
            for metadata in entry.artifacts.snapshotMetadataByVariant.values
            where newestSource.map({ metadata.createdAt > $0.createdAt }) ?? true {
                newestSource = (key, metadata.createdAt)
            }
        }
        guard let newestSource, let entry = entries[newestSource.key] else {
            return []
        }
        var seenKeys = Set<String>()
        return entry.artifacts.snapshotMetadataByVariant.values
            .sorted { $0.createdAt > $1.createdAt }
            .filter { seenKeys.insert($0.snapshotCacheKey).inserted }
    }

    func artifacts(messageId: String, sourceSignature: String) -> RenderedMessageArtifacts? {
        let key = RenderedMessageKey(messageId: messageId, sourceSignature: sourceSignature)
        guard let entry = entries[key] else {
            return nil
        }

        touch(key)
        return entry.artifacts
    }

    func invalidateWrappedOriginalHTML(messageId: String, expectedAccountGeneration: RenderedMessageCacheAccountGeneration) {
        guard accepts(expectedAccountGeneration) else { return }
        for key in keysByMessageId[messageId] ?? [] {
            guard var entry = entries[key], !entry.artifacts.wrappedOriginalHTMLByVariant.isEmpty else { continue }
            totalEstimatedSizeBytes -= entry.estimatedSizeBytes
            entry.artifacts.wrappedOriginalHTMLByVariant.removeAll()
            entry.estimatedSizeBytes = Self.estimatedSizeBytes(for: entry.artifacts)
            totalEstimatedSizeBytes += entry.estimatedSizeBytes
            entries[key] = entry
        }
        cancelInFlight(messageId: messageId, sourceSignature: nil, artifactType: .wrappedOriginalHTML)
    }

    func invalidate(
        messageId: String,
        sourceSignature: String? = nil,
        reason: RenderedMessageInvalidationReason = .explicit,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil
    ) {
        guard accepts(expectedAccountGeneration) else { return }
        let keys = keysByMessageId[messageId] ?? []
        let keysToRemove = keys.filter { key in
            sourceSignature.map { key.sourceSignature == $0 } ?? true
        }
        remove(keysToRemove, reason: reason)
        cancelInFlight(messageId: messageId, sourceSignature: sourceSignature)
        advanceInvalidationGeneration(messageId: messageId, sourceSignature: sourceSignature)
    }

    func clear() {
        let keys = Set(entries.keys)
        remove(keys, reason: .explicit)
        cancelAllInFlight()
        advanceGlobalInvalidationGeneration()
    }

    func closeAccountWorkAndClear() async {
        acceptsAccountWork = false
        accountGeneration &+= 1
        // Keep handles before `clear()` removes them. Producer closures can
        // retain canonical HTML and other old-account inputs even when their
        // final cache write is generation-rejected, so account teardown must
        // drain them before storage is reopened.
        let producerTasks = inFlight.values.map(\.task) + Array(retired.values)
        clear()
        for task in producerTasks {
            _ = await task.value
        }
    }

    func reopenAccountWork() {
        accountGeneration &+= 1
        acceptsAccountWork = true
    }

    func captureAccountGeneration() -> RenderedMessageCacheAccountGeneration? {
        guard acceptsAccountWork else { return nil }
        return RenderedMessageCacheAccountGeneration(value: accountGeneration)
    }

    func isAccountGenerationCurrent(_ generation: RenderedMessageCacheAccountGeneration) -> Bool {
        acceptsAccountWork && generation.value == accountGeneration
    }

    /// Removes the stored entries and nothing else (architecture review 2026-11,
    /// caching-memory#3). It used to cancel every producer in flight and advance the global
    /// generation as well, so a card, bubble or reader warm whose producer was running answered
    /// nil, which the preview pipeline read as no content: the generic snapshot or "Preview
    /// unavailable" until the row was mounted again. Work begun before the warning now hands its
    /// value to its callers and stores nothing (`memoryPurgeGeneration`), so the cache stays
    /// empty after it, but for the preview snapshot records.
    ///
    /// A message's preview snapshot records (`snapshotMetadataByVariant`, a few hundred bytes
    /// each) are kept, each entry that has some cut down to them (`snapshotRecordsOnly`): they
    /// are the reader's only way to its placeholder bitmap (`snapshotMetadataNewestFirst`), and
    /// the card's snapshot task, which alone records them, does not run again for a card still
    /// mounted, so after a purge that took them a tap on the card showed "Loading full email…"
    /// instead of the bitmap, and on a failed load "Unavailable" instead of the bitmap with
    /// Reload. A memory warning keeps them as the trim does: it comes with the app in front and
    /// the cards mounted, which is that case exactly, and the bitmaps they name are
    /// `EmailPreviewSnapshotCache`'s, which handles memory pressure itself; a record whose bitmap
    /// is gone is skipped by the reader (`FullEmailReaderSnapshotPlaceholderLookup`). They stay
    /// within the cache's count and byte limits, which evict them least recently used, and an
    /// account transition's `clear` takes them with everything else.
    ///
    /// The generation maps grow with every per-message invalidation, and advancing the global
    /// generation is the only safe way to empty them (pruning one key can let an old snapshot
    /// read as current again), so a warning still compacts them, but only while no caller holds
    /// a snapshot (`snapshotHolderCount`), when the advance invalidates nothing; with one held,
    /// it is owed and made when the last is released (`isCompactionOwed`).
    ///
    /// No typed outcome and no retry: a nil now means the caller was cancelled (the commonest:
    /// a row that left the screen, or whose load restarted), the account was closed, the
    /// producer had nothing, or the message's content was invalidated while it ran. That last
    /// one comes from a change of the card's own inputs (an HTML save, the body text, the
    /// snippet), which reload it through its load key, except a change of `chatPreviewText`
    /// alone, which changes nothing a card shows; such a card answers nil once and loads again
    /// at its next mount.
    func handleMemoryWarning() async {
        removeStoredEntries(reason: .memoryWarning)
        Log.info("RenderedMessageCache cleared due to memory warning", category: .ui)
    }

    /// The app's entry into the background, on iOS (`BackgroundMemoryTrim`): what a memory
    /// warning does, for the same reason. Reused for every app switch, the warning's old clear
    /// would have dropped the bubble loads in flight at each one; this one leaves them to answer
    /// their callers, and stores nothing they produce, so the suspended process keeps no entry
    /// but the preview snapshot records, which every app switch would otherwise take from the
    /// reader of a card still on screen (see `handleMemoryWarning`).
    func trimForBackground() {
        removeStoredEntries(reason: .backgroundTrim)
    }

    private func removeStoredEntries(reason: RenderedMessageInvalidationReason) {
        var keysToRemove: [RenderedMessageKey] = []
        var keptEntries: [(key: RenderedMessageKey, entry: RenderedMessageCacheEntry)] = []
        for (key, entry) in entries {
            if let kept = Self.snapshotRecordsOnly(of: entry) {
                keptEntries.append((key, kept))
            } else {
                keysToRemove.append(key)
            }
        }
        remove(keysToRemove, reason: reason)
        for (key, kept) in keptEntries {
            if let replaced = entries.updateValue(kept, forKey: key) {
                totalEstimatedSizeBytes -= replaced.estimatedSizeBytes
            }
            totalEstimatedSizeBytes += kept.estimatedSizeBytes
        }
        memoryPurgeGeneration &+= 1
        if snapshotHolderCount == 0 {
            advanceGlobalInvalidationGeneration()
        } else {
            isCompactionOwed = true
        }
    }

#if DEBUG
    /// The sizes of the per-message and per-source generation maps, which a memory warning
    /// compacts only while no caller holds a snapshot.
    func debugInvalidationMapCounts() -> (messages: Int, sources: Int) {
        (messageInvalidationGenerations.count, sourceInvalidationGenerations.count)
    }

    func debugRegisteredProducerCount() -> Int {
        inFlight.count + retired.count
    }
#endif

    func getStatistics() -> RenderedMessageCacheStatistics {
        var snapshot = statistics
        snapshot.currentEntryCount = entries.count
        return snapshot
    }

    private func cachedOrProduce<T: Sendable>(
        messageId: String,
        sourceSignature: String,
        artifactType: RenderedMessageArtifactType,
        variantKey: RenderedMessageVariantKey?,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        lookup: (RenderedMessageArtifacts) -> T?,
        store: (inout RenderedMessageArtifacts, T) -> Void,
        producer: @escaping @Sendable () async -> T?
    ) async -> T? {
        guard accepts(expectedAccountGeneration) else { return nil }
        let key = RenderedMessageKey(messageId: messageId, sourceSignature: sourceSignature)

        if let cached = cachedValue(
            key: key,
            artifactType: artifactType,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: lookup
        ) {
            return cached
        }

        guard let result = await produceOrJoin(
            key: key,
            artifactType: artifactType,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            cancelsWithItsCallers: true,
            producer: producer
        ), let produced = result.box.value as? T else {
            return nil
        }

        guard result.mayStore else {
            return produced
        }

        storeValue(
            produced,
            key: key,
            artifactType: artifactType,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            store: store
        )
        statistics.producedArtifacts += 1
        return produced
    }

    private func cachedValue<T>(
        messageId: String,
        sourceSignature: String,
        artifactType: RenderedMessageArtifactType,
        variantKey: RenderedMessageVariantKey?,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        lookup: (RenderedMessageArtifacts) -> T?
    ) -> T? {
        let key = RenderedMessageKey(messageId: messageId, sourceSignature: sourceSignature)
        return cachedValue(
            key: key,
            artifactType: artifactType,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            lookup: lookup
        )
    }

    private func cachedValue<T>(
        key: RenderedMessageKey,
        artifactType: RenderedMessageArtifactType,
        variantKey: RenderedMessageVariantKey?,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        lookup: (RenderedMessageArtifacts) -> T?
    ) -> T? {
        guard accepts(expectedAccountGeneration) else { return nil }
        guard let entry = entries[key],
              let value = lookup(entry.artifacts) else {
            statistics.misses += 1
            log(event: "cache-miss", key: key, artifactType: artifactType, variantKey: variantKey)
            return nil
        }

        touch(key)
        statistics.hits += 1
        log(event: "cache-hit", key: key, artifactType: artifactType, variantKey: variantKey)
        return value
    }

    private func storeValue<T>(
        _ value: T,
        messageId: String,
        sourceSignature: String,
        artifactType: RenderedMessageArtifactType,
        variantKey: RenderedMessageVariantKey?,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        store: (inout RenderedMessageArtifacts, T) -> Void
    ) {
        let key = RenderedMessageKey(messageId: messageId, sourceSignature: sourceSignature)
        storeValue(
            value,
            key: key,
            artifactType: artifactType,
            variantKey: variantKey,
            expectedAccountGeneration: expectedAccountGeneration,
            store: store
        )
    }

    private func storeValue<T>(
        _ value: T,
        key: RenderedMessageKey,
        artifactType: RenderedMessageArtifactType,
        variantKey: RenderedMessageVariantKey?,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration? = nil,
        store: (inout RenderedMessageArtifacts, T) -> Void
    ) {
        guard accepts(expectedAccountGeneration) else { return }
        var artifacts = entries[key]?.artifacts ?? RenderedMessageArtifacts(sourceSignature: key.sourceSignature)
        store(&artifacts, value)

        accessSequence &+= 1
        let entry = RenderedMessageCacheEntry(
            artifacts: artifacts,
            accessSequence: accessSequence,
            estimatedSizeBytes: Self.estimatedSizeBytes(for: artifacts)
        )
        if let replaced = entries.updateValue(entry, forKey: key) {
            totalEstimatedSizeBytes -= replaced.estimatedSizeBytes
        }
        totalEstimatedSizeBytes += entry.estimatedSizeBytes
        keysByMessageId[key.messageId, default: []].insert(key)
        enforceLimits()
        log(event: "artifact-produced", key: key, artifactType: artifactType, variantKey: variantKey)
    }

    private func accepts(_ expectedGeneration: RenderedMessageCacheAccountGeneration?) -> Bool {
        guard acceptsAccountWork else { return false }
        return expectedGeneration.map { $0.value == accountGeneration } ?? true
    }

    private func touch(_ key: RenderedMessageKey) {
        guard var entry = entries[key] else { return }
        accessSequence &+= 1
        entry.accessSequence = accessSequence
        // Same artifacts, same `estimatedSizeBytes`, so
        // `totalEstimatedSizeBytes` is deliberately left alone here. A
        // re-estimate belongs in `storeValue`, which maintains the total.
        entries[key] = entry
    }

    private func enforceLimits() {
        while entries.count > countLimit {
            evictLeastRecentlyUsed()
        }

        while currentEstimatedSizeBytes() > memoryLimitBytes, !entries.isEmpty {
            evictLeastRecentlyUsed()
        }
    }

    private func evictLeastRecentlyUsed() {
        guard let key = entries.min(by: { $0.value.accessSequence < $1.value.accessSequence })?.key else {
            return
        }
        remove([key], reason: .capacity)
    }

    private func cancelInFlight(messageId: String, sourceSignature: String?, artifactType: RenderedMessageArtifactType? = nil) {
        let keysToCancel = inFlight.keys.filter { key in
            key.messageKey.messageId == messageId &&
                (artifactType == nil || key.artifactType == artifactType) &&
                (sourceSignature.map { key.messageKey.sourceSignature == $0 } ?? true)
        }

        for key in keysToCancel {
            if let work = inFlight.removeValue(forKey: key) {
                retire(work)
            }
        }
    }

    private func cancelAllInFlight() {
        for work in inFlight.values {
            retire(work)
        }
        inFlight.removeAll()
    }

    /// Cancels a producer taken out of `inFlight` and keeps it until it returns, so that close
    /// awaits it.
    private func retire(_ work: RenderedMessageInFlightWork) {
        work.task.cancel()
        retired[work.id] = work.task
    }

    /// Runs the producer for the key's artifact, or joins the one already running, and answers its
    /// value with whether this caller may store it; nil where the answer must be nil (the account
    /// rejected, the snapshot invalidated, the producer cancelled). Three things fail silently
    /// (architecture review 2026-11, chat-transcript-ui#5, stage 2). Producers run in tasks of
    /// their own, so a caller's cancellation never reached them: a row flung past kept its card's
    /// producer, and the parses under it, running ahead of the rows on screen. Now each caller is
    /// counted, and the producer is cancelled once its last caller is cancelled
    /// (`waiterLeft`), once `producerCancellationGraceNanoseconds` has passed with no caller for
    /// its key, unless it is a warm (`cancelsWithItsCallers`). A cancelled producer's value is
    /// never returned or stored: it may be degraded (a placeholder analysis, a source with no
    /// HTML), though with producers that do not watch for cancellation it is usually the full
    /// value, discarded. And a cancelled producer still holds the account's content until it
    /// unwinds, so it stays in `retired`, which close awaits, and a new request never joins it.
    private func produceOrJoin<T: Sendable>(
        key: RenderedMessageKey,
        artifactType: RenderedMessageArtifactType,
        variantKey: RenderedMessageVariantKey?,
        expectedAccountGeneration: RenderedMessageCacheAccountGeneration?,
        cancelsWithItsCallers: Bool,
        producer: @escaping @Sendable () async -> T?
    ) async -> RenderedMessageProducedArtifact? {
        let inFlightKey = RenderedMessageInFlightKey(
            messageKey: key,
            artifactType: artifactType,
            variantKey: variantKey
        )

        if var work = inFlight[inFlightKey], !work.task.isCancelled {
            statistics.duplicateWorkAvoided += 1
            log(
                event: "duplicate-work-avoided",
                key: key,
                artifactType: artifactType,
                variantKey: variantKey
            )
            work.waiterCount += 1
            inFlight[inFlightKey] = work
            let box = await awaitWork(work, inFlightKey: inFlightKey)
            defer { releaseSnapshotHold() }
            // Cancelled while this caller waited: its callers all left, this one too (a work a
            // caller still waits for is never cancelled for leaving), or the work was retired,
            // whose snapshot check fails as well.
            guard !work.task.isCancelled,
                  accepts(expectedAccountGeneration),
                  isCurrent(work.invalidationSnapshot, for: key) else {
                return nil
            }
            return RenderedMessageProducedArtifact(box: box, mayStore: false)
        }

        // A registered work this caller did not join is a cancelled one, which nothing leaves
        // registered today; were one left, it is retired rather than replaced unawaited.
        if let stale = inFlight.removeValue(forKey: inFlightKey) {
            retire(stale)
        }
        let task = Task<AnyRenderedArtifactBox, Never> {
            AnyRenderedArtifactBox(value: await producer())
        }
        let work = RenderedMessageInFlightWork(
            id: UUID(),
            task: task,
            invalidationSnapshot: invalidationSnapshot(for: key),
            memoryPurgeGeneration: memoryPurgeGeneration,
            cancelsWithItsCallers: cancelsWithItsCallers,
            waiterCount: 1
        )
        inFlight[inFlightKey] = work

        let box = await awaitWork(work, inFlightKey: inFlightKey)
        defer { releaseSnapshotHold() }
        let isCurrentWork = inFlight[inFlightKey]?.id == work.id
        if isCurrentWork {
            inFlight.removeValue(forKey: inFlightKey)
        }

        // A cancelled work is always one taken out of the registry (`retire`), so
        // `isCurrentWork` already answers for its cancellation.
        guard isCurrentWork,
              accepts(expectedAccountGeneration),
              isCurrent(work.invalidationSnapshot, for: key) else {
            return nil
        }
        return RenderedMessageProducedArtifact(
            box: box,
            mayStore: work.memoryPurgeGeneration == memoryPurgeGeneration
        )
    }

    /// Awaits a registered work as one of its callers, counted as holding its snapshot until the
    /// caller has checked it and released it (`releaseSnapshotHold`), in the same turn. A caller
    /// whose task is cancelled stops counting as a waiter.
    private func awaitWork(
        _ work: RenderedMessageInFlightWork,
        inFlightKey: RenderedMessageInFlightKey
    ) async -> AnyRenderedArtifactBox {
        snapshotHolderCount += 1
        let workID = work.id
        let task = work.task
        let box = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.waiterLeft(workID: workID, inFlightKey: inFlightKey) }
        }
        retired.removeValue(forKey: workID)
        return box
    }

    /// Ends a caller's hold on its snapshot, after its check. The last one makes a compaction a
    /// memory warning left owed.
    private func releaseSnapshotHold() {
        snapshotHolderCount -= 1
        guard snapshotHolderCount == 0, isCompactionOwed else { return }
        isCompactionOwed = false
        advanceGlobalInvalidationGeneration()
    }

    /// A caller of the work was cancelled. Once none is left, and the work cancels with its
    /// callers, its cancellation waits out the grace (`cancelIfStillWithoutCallers`), in which
    /// a caller for the same key takes it back.
    private func waiterLeft(workID: UUID, inFlightKey: RenderedMessageInFlightKey) {
        guard var work = inFlight[inFlightKey], work.id == workID else { return }
        work.waiterCount -= 1
        inFlight[inFlightKey] = work
        guard work.waiterCount <= 0, work.cancelsWithItsCallers else { return }
        work.leaveSequence &+= 1
        inFlight[inFlightKey] = work
        let leaveSequence = work.leaveSequence
        let grace = producerCancellationGraceNanoseconds
        // Isolated to this actor (it captures `self`), so its sleep holds no turn.
        Task {
            if grace > 0 {
                try? await Task.sleep(nanoseconds: grace)
            }
            self.cancelIfStillWithoutCallers(
                workID: workID,
                inFlightKey: inFlightKey,
                leaveSequence: leaveSequence
            )
        }
    }

    /// Cancels the producer and moves it to `retired`, if it is still registered with no caller
    /// after the grace of its latest leave, so a new request starts afresh and close still
    /// awaits it. An earlier leave's grace acts on nothing: the caller that came in it and left
    /// has a grace of its own, which an earlier timer would cut short.
    private func cancelIfStillWithoutCallers(
        workID: UUID,
        inFlightKey: RenderedMessageInFlightKey,
        leaveSequence: UInt64
    ) {
        guard let work = inFlight[inFlightKey],
              work.id == workID,
              work.waiterCount <= 0,
              work.leaveSequence == leaveSequence else { return }
        inFlight.removeValue(forKey: inFlightKey)
        retire(work)
    }

    private func invalidationSnapshot(for key: RenderedMessageKey) -> RenderedMessageInvalidationSnapshot {
        RenderedMessageInvalidationSnapshot(
            globalGeneration: globalInvalidationGeneration,
            messageGeneration: messageInvalidationGenerations[key.messageId] ?? 0,
            sourceGeneration: sourceInvalidationGenerations[key] ?? 0
        )
    }

    private func isCurrent(
        _ snapshot: RenderedMessageInvalidationSnapshot,
        for key: RenderedMessageKey
    ) -> Bool {
        snapshot == invalidationSnapshot(for: key)
    }

    private func advanceInvalidationGeneration(messageId: String, sourceSignature: String?) {
        if let sourceSignature {
            let key = RenderedMessageKey(messageId: messageId, sourceSignature: sourceSignature)
            sourceInvalidationGenerations[key, default: 0] &+= 1
        } else {
            messageInvalidationGenerations[messageId, default: 0] &+= 1
            sourceInvalidationGenerations = sourceInvalidationGenerations.filter { entry in
                entry.key.messageId != messageId
            }
        }
    }

    private func advanceGlobalInvalidationGeneration() {
        globalInvalidationGeneration &+= 1
        messageInvalidationGenerations.removeAll()
        sourceInvalidationGenerations.removeAll()
    }

    private func remove<S: Sequence>(
        _ keys: S,
        reason: RenderedMessageInvalidationReason
    ) where S.Element == RenderedMessageKey {
        var removedKeys: [RenderedMessageKey] = []
        for key in keys {
            if let removed = entries.removeValue(forKey: key) {
                totalEstimatedSizeBytes -= removed.estimatedSizeBytes
                removedKeys.append(key)
                keysByMessageId[key.messageId]?.remove(key)
                if keysByMessageId[key.messageId]?.isEmpty == true {
                    keysByMessageId.removeValue(forKey: key.messageId)
                }
            }
        }

        guard !removedKeys.isEmpty else { return }
        statistics.invalidations += removedKeys.count
        for key in removedKeys {
            logInvalidation(key: key, reason: reason)
        }
    }

    private func currentEstimatedSizeBytes() -> Int {
        totalEstimatedSizeBytes
    }

    /// `entry` with its preview snapshot records and nothing else, at the same recency, or nil
    /// where it has none (`removeStoredEntries`).
    private static func snapshotRecordsOnly(of entry: RenderedMessageCacheEntry) -> RenderedMessageCacheEntry? {
        guard !entry.artifacts.snapshotMetadataByVariant.isEmpty else { return nil }
        var artifacts = RenderedMessageArtifacts(sourceSignature: entry.artifacts.sourceSignature)
        artifacts.snapshotMetadataByVariant = entry.artifacts.snapshotMetadataByVariant
        return RenderedMessageCacheEntry(
            artifacts: artifacts,
            accessSequence: entry.accessSequence,
            estimatedSizeBytes: estimatedSizeBytes(for: artifacts)
        )
    }

    private static func estimatedSizeBytes(for artifacts: RenderedMessageArtifacts) -> Int {
        var size = 96
        size += stringSize(artifacts.sourceSignature)
        size += stringSize(artifacts.canonicalPlainText)
        size += artifacts.chatBubbleTextByVariant.reduce(0) { total, pair in
            total + stringSize(pair.key.rawValue) + stringSize(pair.value.plainText) + quotedPartsSize(pair.value.quotedParts) + 32
        }
        size += artifacts.htmlAnalysisByVariant.count * 256
        size += artifacts.richContentClassificationByVariant.count * 48
        size += artifacts.previewSourceByVariant.reduce(0) { total, pair in
            total + stringSize(pair.key.rawValue) + previewSourceSize(pair.value)
        }
        let wrappedHTMLIdentities = Set(artifacts.wrappedPreviewHTMLByVariant.values.map(\.htmlStorageIdentity))
        size += artifacts.previewRenderModelByVariant.reduce(0) { total, pair in
            total + stringSize(pair.key.rawValue) + previewRenderModelSize(
                pair.value, wrappedHTMLIdentities: wrappedHTMLIdentities
            )
        }
        size += artifacts.wrappedPreviewHTMLByVariant.reduce(0) { total, pair in
            total + stringSize(pair.key.rawValue) + stringSize(pair.value.html) + stringSize(pair.value.previewCacheKey)
        }
        size += artifacts.wrappedOriginalHTMLByVariant.reduce(0) { total, pair in
            total + stringSize(pair.key.rawValue) + stringSize(pair.value.html) + (pair.value.imageRepairContext?.estimatedSizeBytes ?? 0)
        }
        size += artifacts.snapshotMetadataByVariant.reduce(0) { total, pair in
            total + stringSize(pair.key.rawValue) + stringSize(pair.value.snapshotCacheKey) + 48
        }
        return size
    }

    private static func previewSourceSize(_ source: EmailPreviewSource) -> Int {
        stringSize(source.messageId) +
            stringSize(source.sourceSignature) +
            stringSize(source.canonicalHTML) +
            stringSize(source.plainText) +
            stringSize(source.extractedText) +
            source.extractedImages.reduce(0) { total, image in
                total +
                    stringSize(image.sourceURL) +
                    stringSize(image.descriptor) +
                    stringSize(image.altText) +
                    stringSize(image.followingText) +
                    48
            } +
            256
    }

    private static func previewRenderModelSize(
        _ model: EmailPreviewRenderModel,
        wrappedHTMLIdentities: Set<ObjectIdentifier>
    ) -> Int {
        switch model {
        case .calendarInvite, .reservationSummary:
            return 512
        case .newsletter(let model):
            return stringSize(model.title) +
                stringSize(model.subtitle) +
                stringSize(model.snippet) +
                stringSize(model.heroImageURL) +
                stringSize(model.sourceLabel) +
                stringSize(model.sourceDomain) +
                128
        case .transactional(let model):
            return stringSize(model.title) +
                stringSize(model.subtitle) +
                stringSize(model.amount) +
                stringSize(model.status) +
                stringSize(model.actionLabel) +
                stringSize(model.detailLine) +
                stringSize(model.imageURL) +
                stringSize(model.sourceLabel) +
                stringSize(model.sourceDomain) +
                128
        case .netlifyDeploy, .buildingNotification, .verificationCode:
            return 512
        case .sharedLink(let model):
            return stringSize(model.title) +
                stringSize(model.pageURL) +
                stringSize(model.sourceLabel) +
                stringSize(model.excerpt) +
                stringSize(model.imageURL) +
                stringSize(model.note) +
                128
        case .html(let payload):
            let htmlSize = wrappedHTMLIdentities.contains(payload.htmlStorageIdentity) ? 0 : stringSize(payload.html)
            return htmlSize + stringSize(payload.previewCacheKey) + 64
        }
    }

    private static func quotedPartsSize(_ quotedParts: [QuotedPart]) -> Int {
        quotedParts.reduce(0) { total, part in
            total + stringSize(part.text) + stringSize(part.attribution) + 32
        }
    }

    private static func stringSize(_ value: String?) -> Int {
        value?.utf8.count ?? 0
    }

    private static func stringSize(_ value: String) -> Int {
        value.utf8.count
    }

    private func log(
        event: String,
        key: RenderedMessageKey,
        artifactType: RenderedMessageArtifactType,
        variantKey: RenderedMessageVariantKey?
    ) {
        var components = [
            "RenderedMessageCache",
            "event=\(event)",
            "message=\(key.messageId)",
            "sourceSignature=\(key.sourceSignature)",
            "artifact=\(artifactType.rawValue)"
        ]
        if let variantKey {
            components.append("variant=\(variantKey.rawValue)")
        }
        Log.diagnostic(.htmlPreview, level: .debug, components.joined(separator: " "), category: .ui)
    }

    private func logInvalidation(
        key: RenderedMessageKey,
        reason: RenderedMessageInvalidationReason
    ) {
        Log.diagnostic(
            .htmlPreview,
            level: .debug,
            "RenderedMessageCache event=invalidated message=\(key.messageId) sourceSignature=\(key.sourceSignature) reason=\(reason.rawValue)",
            category: .ui
        )
    }
}
