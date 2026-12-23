#if os(iOS)
import UIKit
import XCTest
@testable import esc_chatmail

final class RenderedMessageCacheTests: XCTestCase {
    func testConcurrentRequestsCoalesceWork() async throws {
        let cache = RenderedMessageCache()
        let counter = Counter()

        async let first = cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return "canonical text"
        }

        async let second = cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return "canonical text"
        }

        let results = await (first, second)

        XCTAssertEqual(results.0, "canonical text")
        XCTAssertEqual(results.1, "canonical text")
        let producedCount = await counter.value()
        XCTAssertEqual(producedCount, 1)

        let statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.duplicateWorkAvoided, 1)
    }

    func testDifferentSourceSignaturesCanCoexist() async throws {
        let cache = RenderedMessageCache()

        _ = await cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            "old text"
        }

        _ = await cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-2"
        ) {
            "new text"
        }

        let staleArtifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let currentArtifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-2")

        XCTAssertEqual(staleArtifacts?.canonicalPlainText, "old text")
        XCTAssertEqual(currentArtifacts?.canonicalPlainText, "new text")
    }

    func testBaseSourceLookupDoesNotPruneFallbackSourceArtifact() async throws {
        let cache = RenderedMessageCache()
        let variantKey = RenderedMessageVariantKey("chat-bubble-preview")
        let baseSourceSignature = "html:123|456"
        let fallbackSourceSignature = "html:123|456|fallback-body:sha256:body"

        await cache.storeChatBubbleText(
            RenderedMessageChatBubbleText(plainText: "fallback", hasRichContent: false),
            messageId: "message-1",
            sourceSignature: fallbackSourceSignature,
            variantKey: variantKey
        )

        let baseResult = await cache.cachedChatBubbleText(
            messageId: "message-1",
            sourceSignature: baseSourceSignature,
            variantKey: variantKey
        )
        let fallbackResult = await cache.cachedChatBubbleText(
            messageId: "message-1",
            sourceSignature: fallbackSourceSignature,
            variantKey: variantKey
        )

        XCTAssertNil(baseResult)
        XCTAssertEqual(fallbackResult?.plainText, "fallback")
    }

    func testInvalidationCancelsInFlightWorkAndDoesNotStoreResult() async throws {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()

        async let result = cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            await gate.markStarted()
            await gate.waitForRelease()
            return "stale text"
        }

        await gate.waitForStart()
        await cache.invalidate(messageId: "message-1")
        await gate.release()

        let produced = await result
        let artifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")

        XCTAssertNil(produced)
        XCTAssertNil(artifacts)
    }

    func testInvalidationPreventsWrappedOriginalHTMLFromReusingStaleInFlightWork() async throws {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()
        let freshProducer = Counter()
        let variantKey = RenderedMessageVariantKey("original")

        async let staleResult = cache.cacheAwareWrappedOriginalHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: variantKey
        ) {
            await gate.markStarted()
            await gate.waitForRelease()
            return PreparedOriginalHTML(html: "<html>stale</html>", shouldCache: false)
        }

        await gate.waitForStart()
        await cache.invalidate(messageId: "message-1")

        let freshResult = await cache.cacheAwareWrappedOriginalHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: variantKey
        ) {
            await freshProducer.increment()
            return PreparedOriginalHTML(html: "<html>fresh</html>", shouldCache: true)
        }

        await gate.release()
        let stale = await staleResult
        let artifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let freshProducerCount = await freshProducer.value()

        XCTAssertNil(stale)
        XCTAssertEqual(freshResult?.html, "<html>fresh</html>")
        XCTAssertEqual(freshProducerCount, 1)
        XCTAssertEqual(artifacts?.wrappedOriginalHTMLByVariant[variantKey]?.html, "<html>fresh</html>")
    }

    func testWrappedOriginalHTMLRejectsStaleAccountGenerationAfterReopen() async throws {
        let cache = RenderedMessageCache()
        let capturedOldGeneration = await cache.captureAccountGeneration()
        let oldGeneration = try XCTUnwrap(capturedOldGeneration)
        let producer = Counter()
        let variantKey = RenderedMessageVariantKey("original-account-boundary")

        await cache.closeAccountWorkAndClear()
        await cache.reopenAccountWork()

        let staleResult = await cache.cacheAwareWrappedOriginalHTML(
            messageId: "shared-message",
            sourceSignature: "old-account-source",
            variantKey: variantKey,
            expectedAccountGeneration: oldGeneration
        ) {
            await producer.increment()
            return PreparedOriginalHTML(html: "<html>old account</html>", shouldCache: true)
        }

        let producerCount = await producer.value()
        let staleArtifacts = await cache.artifacts(
            messageId: "shared-message",
            sourceSignature: "old-account-source"
        )

        XCTAssertNil(staleResult)
        XCTAssertEqual(producerCount, 0)
        XCTAssertNil(staleArtifacts)
    }

    func testClearCancelsInFlightWorkAndDoesNotStoreResult() async throws {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()

        async let result = cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            await gate.markStarted()
            await gate.waitForRelease()
            return "stale text"
        }

        await gate.waitForStart()
        await cache.clear()
        await gate.release()

        let produced = await result
        let artifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")

        XCTAssertNil(produced)
        XCTAssertNil(artifacts)
    }

    func testPartialArtifactPopulationWorks() async throws {
        let cache = RenderedMessageCache()
        let analysis = MessageBubbleHTMLAnalysis.placeholder(hasHTMLSource: true)

        _ = await cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            "plain text"
        }

        _ = await cache.htmlAnalysis(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: "analysis-v1"
        ) {
            analysis
        }

        let artifactsCandidate = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let artifacts = try XCTUnwrap(artifactsCandidate)

        XCTAssertEqual(artifacts.canonicalPlainText, "plain text")
        XCTAssertEqual(artifacts.htmlAnalysisByVariant["analysis-v1"], analysis)
        XCTAssertTrue(artifacts.chatBubbleTextByVariant.isEmpty)
    }

    func testMemoryPressureClearsEntries() async throws {
        let cache = RenderedMessageCache()

        _ = await cache.canonicalPlainText(
            messageId: "message-1",
            sourceSignature: "source-1"
        ) {
            "plain text"
        }

        await cache.handleMemoryWarning()

        let artifacts = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let statistics = await cache.getStatistics()

        XCTAssertNil(artifacts)
        XCTAssertEqual(statistics.currentEntryCount, 0)
        XCTAssertEqual(statistics.invalidations, 1)
    }

    // MARK: - Memory warning (architecture review 2026-11, caching-memory#3)

    /// A memory warning while a producer runs: the producer's caller and a caller that joined it
    /// both get its value, and nothing is stored, so the cache is still empty after the warning.
    ///
    /// Revert-check: `cancelAllInFlight()` in `handleMemoryWarning`, or an advance of the global
    /// generation there with a caller holding a snapshot (dropping the `snapshotHolderCount == 0`
    /// guard), fails the callers' assertions; storing regardless of `memoryPurgeGeneration` in
    /// `produceOrJoin` fails the later request's (each run alone).
    func testMemoryWarning_duringAProducer_givesItsValueToItsCallers_andStoresNothing() async {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()
        let runs = Counter()
        let owner = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await runs.increment()
                await gate.markStarted()
                await gate.waitForRelease()
                return "text"
            }
        }
        await gate.waitForStart()
        let joined = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await runs.increment()
                return "not run"
            }
        }
        await waitUntil { await cache.getStatistics().duplicateWorkAvoided == 1 }

        await cache.handleMemoryWarning()
        await gate.release()

        let ownerValue = await owner.value
        let joinedValue = await joined.value
        XCTAssertEqual(ownerValue, "text")
        XCTAssertEqual(joinedValue, "text")
        let later = await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
            await runs.increment()
            return "later"
        }
        XCTAssertEqual(later, "later", "Nothing begun before the warning was stored")
        let runCount = await runs.value()
        XCTAssertEqual(runCount, 2)
    }

    /// The per-message and per-source generation maps are emptied by a warning while no caller
    /// holds a snapshot, by advancing the global generation, the only safe way to empty them.
    ///
    /// Revert-check: dropping the advance from `handleMemoryWarning` fails this.
    func testMemoryWarning_withNoProducerRunning_compactsTheGenerationMaps() async {
        let cache = RenderedMessageCache()
        await cache.invalidate(messageId: "message-1")
        await cache.invalidate(messageId: "message-2", sourceSignature: "source-2")
        let before = await cache.debugInvalidationMapCounts()
        XCTAssertEqual(before.messages, 1)
        XCTAssertEqual(before.sources, 1)

        await cache.handleMemoryWarning()

        let after = await cache.debugInvalidationMapCounts()
        XCTAssertEqual(after.messages, 0)
        XCTAssertEqual(after.sources, 0)
    }

    // MARK: - Producers follow their callers (architecture review 2026-11, chat-transcript-ui#5)

    /// A producer whose only caller is cancelled (a row that left the screen) is cancelled, and
    /// what it built then is neither returned nor stored; a new request runs a new producer.
    ///
    /// Revert-check: not cancelling the producer in `cancelIfStillWithoutCallers` (moving it to `retired` without
    /// `task.cancel()`) fails the producer's ending: it then runs to the end of its work, and its
    /// caller still answers nothing only because the work is no longer registered. HONEST SCOPE:
    /// the gate opens by itself after two seconds, so the reverted run ends rather than hangs.
    func testProducer_whoseOnlyCallerIsCancelled_isCancelledAndAnswersNothing() async {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()
        let runs = Counter()
        let ending = Ending()
        let caller = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await runs.increment()
                let value = await Self.valueUnlessCancelled(gate, value: "text")
                await ending.record(value)
                return value
            }
        }
        await gate.waitForStart()
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await gate.release()
        }

        caller.cancel()
        let answered = await caller.value
        watchdog.cancel()

        XCTAssertNil(answered)
        let producerEnded = await ending.value
        XCTAssertEqual(producerEnded, "degraded", "The producer saw its cancellation and stopped")
        let fresh = await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
            await runs.increment()
            return "fresh"
        }
        XCTAssertEqual(fresh, "fresh", "The cancelled producer stored nothing and was not joined")
        let runCount = await runs.value()
        XCTAssertEqual(runCount, 2)
        let registered = await cache.debugRegisteredProducerCount()
        XCTAssertEqual(registered, 0)
    }

    /// One of two callers cancelled leaves the producer running for the other.
    ///
    /// Revert-check: cancelling the producer whenever a caller leaves (dropping the
    /// `waiterCount <= 0` checks in `waiterLeft` and `cancelIfStillWithoutCallers`) fails this;
    /// the one in `waiterLeft` alone only spares scheduling a cancellation the other refuses.
    func testProducer_withOneOfTwoCallersCancelled_keepsRunningForTheOther() async {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()
        let first = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await Self.valueUnlessCancelled(gate, value: "text")
            }
        }
        await gate.waitForStart()
        let second = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                "not run"
            }
        }
        await waitUntil { await cache.getStatistics().duplicateWorkAvoided == 1 }

        first.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)
        await gate.release()

        let secondValue = await second.value
        _ = await first.value
        XCTAssertEqual(secondValue, "text")
    }

    /// Close awaits a producer an invalidation took out of the registry: it still holds the
    /// account's content. Until 2026-11-28 close awaited only the registered ones.
    ///
    /// Revert-check: leaving `retired` out of the tasks `closeAccountWorkAndClear` awaits fails
    /// this. HONEST SCOPE: that close waits is read over a bounded window.
    func testClose_awaitsAProducerAnInvalidationRemoved() async {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()
        let request = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await gate.markStarted()
                await gate.waitForRelease()
                return "text"
            }
        }
        await gate.waitForStart()
        await cache.invalidate(messageId: "message-1")

        let closed = Flag()
        let close = Task {
            await cache.closeAccountWorkAndClear()
            await closed.set()
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let closedEarly = await closed.value
        XCTAssertFalse(closedEarly, "Close waits for the invalidated producer")

        await gate.release()
        await close.value
        _ = await request.value
        await cache.reopenAccountWork()
    }

    /// Close awaits a producer whose callers all left, which is cancelled and kept until it
    /// unwinds (one that does not watch for cancellation unwinds only when its work ends).
    ///
    /// Revert-check: dropping the producer in `cancelIfStillWithoutCallers` instead of retiring it
    /// (`retire(work)`) fails this. HONEST SCOPE: read over a bounded window.
    func testClose_awaitsAProducerWhoseCallersLeft() async {
        let cache = RenderedMessageCache(producerCancellationGraceNanoseconds: 0)
        let gate = AsyncGate()
        let caller = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await gate.markStarted()
                await gate.waitForRelease()
                return "text"
            }
        }
        await gate.waitForStart()
        caller.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let closed = Flag()
        let close = Task {
            await cache.closeAccountWorkAndClear()
            await closed.set()
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let closedEarly = await closed.value
        XCTAssertFalse(closedEarly, "Close waits for the producer its callers left")

        await gate.release()
        await close.value
        _ = await caller.value
        await cache.reopenAccountWork()
    }

    /// A warm (`wrappedOriginalHTML`) whose caller is cancelled finishes and stores: it exists to
    /// have the original ready for a tap, whoever asked for it has left.
    ///
    /// Revert-check: `cancelsWithItsCallers: true` for `wrappedOriginalHTML` fails this.
    func testWarm_whoseCallerIsCancelled_finishesAndStores() async {
        let cache = RenderedMessageCache(producerCancellationGraceNanoseconds: 0)
        let gate = AsyncGate()
        let runs = Counter()
        let caller = Task {
            await cache.wrappedOriginalHTML(
                messageId: "message-1",
                sourceSignature: "source-1",
                variantKey: "original"
            ) {
                await runs.increment()
                await gate.markStarted()
                await gate.waitForRelease()
                return "<p>original</p>"
            }
        }
        await gate.waitForStart()
        caller.cancel()
        try? await Task.sleep(nanoseconds: 200_000_000)
        await gate.release()
        _ = await caller.value

        let again = await cache.wrappedOriginalHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: "original"
        ) {
            await runs.increment()
            return "<p>again</p>"
        }
        XCTAssertEqual(again, "<p>original</p>", "The warm stored what it prepared")
        let runCount = await runs.value()
        XCTAssertEqual(runCount, 1)
    }

    /// A caller for the same key that comes within the grace takes the producer back: a card's
    /// load restarts at a change of its load key, and the new task reaches the cache after the
    /// old one's cancellation. It gets the producer's full value, which runs once.
    ///
    /// Revert-check: cancelling at once in `waiterLeft` (calling `cancelIfStillWithoutCallers`
    /// without waiting out the grace) fails this.
    func testProducer_takenBackWithinTheGrace_byANewCallerForItsKey() async {
        let cache = RenderedMessageCache(producerCancellationGraceNanoseconds: 1_000_000_000)
        let gate = AsyncGate()
        let runs = Counter()
        let producer: @Sendable () async -> String? = {
            await runs.increment()
            return await Self.valueUnlessCancelled(gate, value: "text")
        }
        let first = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1", producer: producer)
        }
        await gate.waitForStart()
        first.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let second = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1", producer: producer)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        await gate.release()
        let secondValue = await second.value
        _ = await first.value

        XCTAssertEqual(secondValue, "text")
        let runCount = await runs.value()
        XCTAssertEqual(runCount, 1, "The new caller took the running producer back")
    }

    /// Each leave has a grace of its own: a caller that joins within the first leave's grace and
    /// then leaves too is not cut short by the first leave's timer. With a grace of 1 s, A leaves
    /// at 0, B joins at 0.3 s and leaves at 0.9 s, and C, at 1.3 s, still takes the producer back.
    ///
    /// Revert-check: dropping the `leaveSequence` check from `cancelIfStillWithoutCallers` fails
    /// this (A's timer cancels the producer at 1 s, and C runs a second one).
    func testSecondLeave_getsAGraceOfItsOwn() async {
        let cache = RenderedMessageCache(producerCancellationGraceNanoseconds: 1_000_000_000)
        let gate = AsyncGate()
        let runs = Counter()
        let producer: @Sendable () async -> String? = {
            await runs.increment()
            return await Self.valueUnlessCancelled(gate, value: "text")
        }
        let a = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1", producer: producer)
        }
        await gate.waitForStart()
        a.cancel()
        try? await Task.sleep(nanoseconds: 300_000_000)

        let b = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1", producer: producer)
        }
        await waitUntil { await cache.getStatistics().duplicateWorkAvoided == 1 }
        try? await Task.sleep(nanoseconds: 600_000_000)
        b.cancel()
        try? await Task.sleep(nanoseconds: 400_000_000)

        let c = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1", producer: producer)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        await gate.release()
        let cValue = await c.value
        _ = await (a.value, b.value)

        XCTAssertEqual(cValue, "text")
        let runCount = await runs.value()
        XCTAssertEqual(runCount, 1, "C took the producer back within B's grace")
    }

    /// A caller's hold on its snapshot ends once it has checked it, so a warning after a
    /// producer has run still compacts the generation maps.
    ///
    /// Revert-check: dropping `snapshotHolderCount -= 1` from `releaseSnapshotHold` fails this
    /// (compaction is then off for good).
    func testSnapshotHold_endsWithItsCheck_soALaterWarningCompacts() async {
        let cache = RenderedMessageCache()
        _ = await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") { "text" }
        await cache.invalidate(messageId: "message-2")
        let before = await cache.debugInvalidationMapCounts()
        XCTAssertEqual(before.messages, 1)

        await cache.handleMemoryWarning()

        let after = await cache.debugInvalidationMapCounts()
        XCTAssertEqual(after.messages, 0)
    }

    /// A warning that finds a snapshot held owes its compaction, which is made when the last
    /// hold is released, after that caller's check: the caller still gets its value.
    ///
    /// Revert-check: ignoring `isCompactionOwed` in `releaseSnapshotHold` fails this.
    func testCompactionOwed_whileASnapshotIsHeld_isMadeWhenTheLastIsReleased() async {
        let cache = RenderedMessageCache()
        let gate = AsyncGate()
        let owner = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await gate.markStarted()
                await gate.waitForRelease()
                return "text"
            }
        }
        await gate.waitForStart()
        await cache.invalidate(messageId: "message-2")

        await cache.handleMemoryWarning()
        let whileHeld = await cache.debugInvalidationMapCounts()
        XCTAssertEqual(whileHeld.messages, 1, "Not compacted while a snapshot is held")

        await gate.release()
        let ownerValue = await owner.value
        let afterRelease = await cache.debugInvalidationMapCounts()
        XCTAssertEqual(ownerValue, "text")
        XCTAssertEqual(afterRelease.messages, 0, "The owed compaction was made")
    }

    /// A joined caller whose producer was cancelled because all of its callers left, this one
    /// too, gets nothing, even though the producer, which did not watch for cancellation, ran
    /// to its full value.
    ///
    /// Revert-check: dropping the joiner's `!work.task.isCancelled` in `produceOrJoin` fails
    /// this.
    func testJoinedCaller_whoseProducersCallersAllLeft_getsNothing() async {
        let cache = RenderedMessageCache(producerCancellationGraceNanoseconds: 0)
        let gate = AsyncGate()
        let owner = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") {
                await gate.markStarted()
                await gate.waitForRelease()
                return "text"
            }
        }
        await gate.waitForStart()
        let joined = Task {
            await cache.canonicalPlainText(messageId: "message-1", sourceSignature: "source-1") { "not run" }
        }
        await waitUntil { await cache.getStatistics().duplicateWorkAvoided == 1 }

        owner.cancel()
        joined.cancel()
        try? await Task.sleep(nanoseconds: 200_000_000)
        await gate.release()
        let ownerValue = await owner.value
        let joinedValue = await joined.value

        XCTAssertNil(ownerValue)
        XCTAssertNil(joinedValue)
    }

    /// Waits for the gate's release or for its task's cancellation; answers "degraded" for the
    /// latter, as a real producer cancelled mid-run answers a placeholder.
    private static func valueUnlessCancelled(_ gate: AsyncGate, value: String) async -> String {
        await gate.markStarted()
        while !(await gate.isReleased) {
            if Task.isCancelled { return "degraded" }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return Task.isCancelled ? "degraded" : value
    }

    /// Through the shared `pollUntil`, which asks the condition once more after the deadline:
    /// this suite's own loop did not, so a runner that stalled past the deadline failed a
    /// condition that already held.
    private func waitUntil(
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        let held = await pollUntil(timeout: timeout, condition)
        XCTAssertTrue(held, "Timed out waiting for the condition", file: file, line: line)
    }

    /// `enforceLimits()` reads a running size total that `storeValue`
    /// maintains (subtract the replaced entry, add the new one) and `remove`
    /// maintains (subtract). Either sign wrong evicts here: counting the
    /// replaced A twice puts A' + B over the limit before C arrives, and not
    /// subtracting the evicted B keeps the total over the limit so A' goes
    /// too.
    ///
    /// Revert-check: the `totalEstimatedSizeBytes` bookkeeping in
    /// `RenderedMessageCache.storeValue` / `remove`.
    func testStoreValue_replacingEntryUnderMemoryLimit_evictsByRunningTotal() async throws {
        // An entry's size is its payload's UTF-8 count plus a fixed overhead
        // of under 200 bytes; the limit leaves ~750 bytes of slack for it.
        let payload = String(repeating: "x", count: 4_000)
        let cache = RenderedMessageCache(countLimit: 100, memoryLimitBytes: 13_000)
        let variantKey = RenderedMessageVariantKey("running-total")

        _ = await cache.canonicalPlainText(messageId: "message-a", sourceSignature: "source") { payload }
        _ = await cache.canonicalPlainText(messageId: "message-b", sourceSignature: "source") { payload }
        // Replace A's entry with a larger one: A' (~8k) + B (~4k) fits, while
        // A + A' + B (~16k) would not.
        await cache.storeChatBubbleText(
            RenderedMessageChatBubbleText(plainText: payload, hasRichContent: false),
            messageId: "message-a",
            sourceSignature: "source",
            variantKey: variantKey
        )

        var statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 2)
        XCTAssertEqual(statistics.invalidations, 0)

        // C (~4k) takes the total to ~16k: the least recently used entry, B,
        // is evicted, after which A' + C (~12k) fits without evicting A'.
        _ = await cache.canonicalPlainText(messageId: "message-c", sourceSignature: "source") { payload }

        statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 2)
        XCTAssertEqual(statistics.invalidations, 1)
        let aArtifacts = await cache.artifacts(messageId: "message-a", sourceSignature: "source")
        let bArtifacts = await cache.artifacts(messageId: "message-b", sourceSignature: "source")
        let cArtifacts = await cache.artifacts(messageId: "message-c", sourceSignature: "source")
        XCTAssertEqual(aArtifacts?.canonicalPlainText, payload)
        XCTAssertEqual(aArtifacts?.chatBubbleTextByVariant[variantKey]?.plainText, payload)
        XCTAssertNil(bArtifacts)
        XCTAssertEqual(cArtifacts?.canonicalPlainText, payload)
    }

    func testEstimatedSize_htmlRenderModelSharingItsWrappedPreview_countsThePayloadOnce() async {
        let cache = RenderedMessageCache(countLimit: 100, memoryLimitBytes: 10_000)
        let payload = HTMLPreviewPayload(html: String(repeating: "x", count: 4_000), previewCacheKey: "key")

        for messageId in ["one", "two"] {
            _ = await cache.wrappedPreviewHTML(messageId: messageId, sourceSignature: "source", variantKey: "wrapped") { payload }
            _ = await cache.previewRenderModel(messageId: messageId, sourceSignature: "source", variantKey: "model") { .html(payload) }
        }

        let statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 2)
        XCTAssertEqual(statistics.invalidations, 0)
    }

    func testEstimatedSize_fallbackHTMLWithoutMatchingWrappedPreview_isCounted() async {
        let cache = RenderedMessageCache(countLimit: 100, memoryLimitBytes: 7_000)
        let wrapped = HTMLPreviewPayload(html: String(repeating: "x", count: 4_000), previewCacheKey: "key")
        let fallback = HTMLPreviewPayload(html: String(repeating: "y", count: 4_000), previewCacheKey: "key")

        _ = await cache.wrappedPreviewHTML(messageId: "one", sourceSignature: "source", variantKey: "wrapped") { wrapped }
        _ = await cache.previewRenderModel(messageId: "one", sourceSignature: "source", variantKey: "model") { .html(fallback) }
        let statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 0)
        XCTAssertEqual(statistics.invalidations, 1)

        let fallbackOnly = RenderedMessageCache(countLimit: 100, memoryLimitBytes: 3_000)
        _ = await fallbackOnly.previewRenderModel(messageId: "one", sourceSignature: "source", variantKey: "model") { .html(fallback) }
        let fallbackStatistics = await fallbackOnly.getStatistics()
        XCTAssertEqual(fallbackStatistics.currentEntryCount, 0)
        XCTAssertEqual(fallbackStatistics.invalidations, 1)
    }

    func testEstimatedSize_equalButIndependentHTML_isCountedSeparately() async {
        let bytes = Array(String(repeating: "synthetic", count: 500).utf8)
        var first = String(decoding: bytes, as: UTF8.self)
        var second = String(decoding: bytes, as: UTF8.self)
        XCTAssertEqual(first, second)
        first.withUTF8 { firstBytes in
            second.withUTF8 { secondBytes in
                XCTAssertNotEqual(firstBytes.baseAddress, secondBytes.baseAddress)
            }
        }
        XCTAssertEqual(HTMLPreviewPayload(html: first, previewCacheKey: "key"),
                       HTMLPreviewPayload(html: second, previewCacheKey: "key"))
        await assertIndependentHTMLIsCounted(first, second)
    }

    func testEstimatedSize_canonicallyEquivalentHTML_isCountedSeparately() async {
        let first = String(repeating: "é", count: 2_000)
        let second = String(repeating: "e\u{301}", count: 2_000)
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(Array(first.utf8), Array(second.utf8))
        await assertIndependentHTMLIsCounted(first, second)
    }

    private func assertIndependentHTMLIsCounted(_ first: String, _ second: String) async {
        let cache = RenderedMessageCache(countLimit: 100, memoryLimitBytes: 7_000)
        let wrapped = HTMLPreviewPayload(html: first, previewCacheKey: "key")
        let fallback = HTMLPreviewPayload(html: second, previewCacheKey: "key")
        _ = await cache.wrappedPreviewHTML(messageId: "one", sourceSignature: "source", variantKey: "wrapped") { wrapped }
        _ = await cache.previewRenderModel(messageId: "one", sourceSignature: "source", variantKey: "model") { .html(fallback) }
        let statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 0)
        XCTAssertEqual(statistics.invalidations, 1)
    }

    func testEstimatedSize_twoRenderVariantsShareOneWrappedPayload() async {
        let cache = RenderedMessageCache(countLimit: 100, memoryLimitBytes: 6_000)
        let payload = HTMLPreviewPayload(html: String(repeating: "x", count: 4_000), previewCacheKey: "key")
        _ = await cache.wrappedPreviewHTML(messageId: "one", sourceSignature: "source", variantKey: "wrapped") { payload }
        for variant: RenderedMessageVariantKey in ["model-one", "model-two"] {
            _ = await cache.previewRenderModel(messageId: "one", sourceSignature: "source", variantKey: variant) { .html(payload) }
        }
        let statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 1)
        XCTAssertEqual(statistics.invalidations, 0)
    }

    func testPreviewAndOriginalHTMLVariantsDoNotCollide() async throws {
        let cache = RenderedMessageCache()
        let variantKey = RenderedMessageVariantKey("shared-variant")

        let preview = await cache.wrappedPreviewHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: variantKey
        ) {
            HTMLPreviewPayload(html: "<p>Preview</p>", previewCacheKey: "preview-key")
        }

        let original = await cache.wrappedOriginalHTML(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: variantKey
        ) {
            "<html><body>Original</body></html>"
        }

        let artifactsCandidate = await cache.artifacts(messageId: "message-1", sourceSignature: "source-1")
        let artifacts = try XCTUnwrap(artifactsCandidate)

        XCTAssertEqual(preview?.html, "<p>Preview</p>")
        XCTAssertEqual(original, "<html><body>Original</body></html>")
        XCTAssertEqual(artifacts.wrappedPreviewHTMLByVariant[variantKey]?.html, "<p>Preview</p>")
        XCTAssertEqual(artifacts.wrappedOriginalHTMLByVariant[variantKey]?.html, "<html><body>Original</body></html>")
    }

    func testSnapshotDiskCacheWorksIndependentlyOfRenderedMetadata() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RenderedMessageCacheSnapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let renderedCache = RenderedMessageCache()
        let snapshotCache = EmailPreviewSnapshotCache(cacheDirectory: tempDirectory)
        let image = try XCTUnwrap(Self.image())
        let snapshotKey = "snapshot-cache-key"

        let storedCandidate = await snapshotCache.store(
            image: image,
            displayHeight: 144,
            pixelScale: 2,
            isComplete: true,
            for: snapshotKey
        )
        let stored = try XCTUnwrap(storedCandidate)

        await renderedCache.recordSnapshotMetadata(
            RenderedMessageSnapshotMetadata(
                snapshotCacheKey: snapshotKey,
                displayHeight: Double(stored.displayHeight),
                pixelScale: Double(stored.pixelScale),
                createdAt: stored.createdAt
            ),
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: "snapshot"
        )

        // `clear` (an account transition's) and not a memory warning, which keeps the records.
        await renderedCache.clear()

        let diskEntry = await snapshotCache.load(for: snapshotKey)
        let metadata = await renderedCache.snapshotMetadata(
            messageId: "message-1",
            sourceSignature: "source-1",
            variantKey: "snapshot"
        )

        XCTAssertNotNil(diskEntry)
        XCTAssertNil(metadata)
    }

    func testLatestSnapshotMetadataReturnsMostRecentAcrossSourceSignatures() async throws {
        let renderedCache = RenderedMessageCache()

        await renderedCache.recordSnapshotMetadata(
            RenderedMessageSnapshotMetadata(
                snapshotCacheKey: "snapshot-old",
                displayHeight: 100,
                pixelScale: 2,
                createdAt: Date(timeIntervalSince1970: 1_000)
            ),
            messageId: "message-1",
            sourceSignature: "source-old",
            variantKey: "snapshot:old"
        )
        await renderedCache.recordSnapshotMetadata(
            RenderedMessageSnapshotMetadata(
                snapshotCacheKey: "snapshot-new",
                displayHeight: 120,
                pixelScale: 2,
                createdAt: Date(timeIntervalSince1970: 2_000)
            ),
            messageId: "message-1",
            sourceSignature: "source-new",
            variantKey: "snapshot:new"
        )

        let latest = await renderedCache.snapshotMetadataNewestFirst(messageId: "message-1").first
        XCTAssertEqual(latest?.snapshotCacheKey, "snapshot-new")

        let missing = await renderedCache.snapshotMetadataNewestFirst(messageId: "unknown-message").first
        XCTAssertNil(missing)
    }

    /// The reader's placeholder candidates: the newest record's source only, newest first, one
    /// per snapshot key.
    ///
    /// Revert-check: dropping the source restriction from
    /// `RenderedMessageCache.snapshotMetadataNewestFirst` (taking every source's records) fails
    /// this.
    func testSnapshotMetadataNewestFirst_isTheNewestSourcesVariants_newestFirst() async {
        let renderedCache = RenderedMessageCache()
        func record(_ key: String, source: String, variant: String, at seconds: TimeInterval) async {
            await renderedCache.recordSnapshotMetadata(
                RenderedMessageSnapshotMetadata(
                    snapshotCacheKey: key,
                    displayHeight: 100,
                    pixelScale: 2,
                    createdAt: Date(timeIntervalSince1970: seconds)
                ),
                messageId: "message-1",
                sourceSignature: source,
                variantKey: RenderedMessageVariantKey(variant)
            )
        }
        await record("old-source", source: "source-old", variant: "snapshot:light", at: 3_000)
        await record("current-light", source: "source-current", variant: "snapshot:light", at: 1_000)
        await record("current-dark", source: "source-current", variant: "snapshot:dark", at: 4_000)

        let candidates = await renderedCache.snapshotMetadataNewestFirst(messageId: "message-1")

        XCTAssertEqual(candidates.map(\.snapshotCacheKey), ["current-dark", "current-light"])
        let latest = await renderedCache.snapshotMetadataNewestFirst(messageId: "message-1").first
        XCTAssertEqual(latest?.snapshotCacheKey, "current-dark")
        let none = await renderedCache.snapshotMetadataNewestFirst(messageId: "unknown-message")
        XCTAssertTrue(none.isEmpty)
    }

    // MARK: - Snapshot records across a purge

    /// A background trim keeps the preview snapshot records, which are the reader's only way to
    /// its placeholder bitmap and are recorded again only when a card mounts: after it,
    /// `snapshotMetadataNewestFirst` still returns what was recorded. Everything else the entry
    /// held is gone, and an entry with no record is removed whole.
    ///
    /// Revert-check: `RenderedMessageCache.snapshotRecordsOnly(of:)` answering nil (every entry
    /// removed whole, as before) fails the records assertion; answering `entry` (the whole entry
    /// kept) fails the "produced again" one.
    func testBackgroundTrim_keepsThePreviewSnapshotRecords_andDropsTheRest() async {
        let cache = RenderedMessageCache()
        let counter = Counter()
        await Self.fillForPurge(cache, counter: counter)

        await cache.trimForBackground()

        await Self.assertOnlyTheSnapshotRecordsWereKept(cache, counter: counter)
    }

    /// A memory warning keeps them too: it comes with the app in front and the cards mounted,
    /// where the reader is opened from a card that will not record its snapshot again.
    ///
    /// Revert-check: as for the trim, `snapshotRecordsOnly(of:)` answering nil fails the records
    /// assertion and answering `entry` the "produced again" one.
    func testMemoryWarning_keepsThePreviewSnapshotRecords_andDropsTheRest() async {
        let cache = RenderedMessageCache()
        let counter = Counter()
        await Self.fillForPurge(cache, counter: counter)

        await cache.handleMemoryWarning()

        await Self.assertOnlyTheSnapshotRecordsWereKept(cache, counter: counter)
    }

    /// Two snapshot records and a plain-text artifact for message-1, a plain-text artifact alone
    /// for message-2.
    private static func fillForPurge(_ cache: RenderedMessageCache, counter: Counter) async {
        for (key, seconds) in [("snapshot-light", 1_000.0), ("snapshot-dark", 2_000.0)] {
            await cache.recordSnapshotMetadata(
                RenderedMessageSnapshotMetadata(
                    snapshotCacheKey: key,
                    displayHeight: 144,
                    pixelScale: 2,
                    createdAt: Date(timeIntervalSince1970: seconds)
                ),
                messageId: "message-1",
                sourceSignature: "source-1",
                variantKey: RenderedMessageVariantKey("snapshot:\(key)")
            )
        }
        for messageId in ["message-1", "message-2"] {
            _ = await cache.canonicalPlainText(messageId: messageId, sourceSignature: "source-1") {
                await counter.increment()
                return "text"
            }
        }
    }

    private static func assertOnlyTheSnapshotRecordsWereKept(
        _ cache: RenderedMessageCache,
        counter: Counter,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let records = await cache.snapshotMetadataNewestFirst(messageId: "message-1")
        XCTAssertEqual(
            records.map(\.snapshotCacheKey), ["snapshot-dark", "snapshot-light"],
            "The snapshot records were kept", file: file, line: line
        )
        let statistics = await cache.getStatistics()
        XCTAssertEqual(statistics.currentEntryCount, 1, "message-2's entry was removed whole", file: file, line: line)

        for messageId in ["message-1", "message-2"] {
            _ = await cache.canonicalPlainText(messageId: messageId, sourceSignature: "source-1") {
                await counter.increment()
                return "text"
            }
        }
        let produced = await counter.value()
        XCTAssertEqual(produced, 4, "Both plain texts were produced again", file: file, line: line)
    }

    private static func image() -> UIImage? {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }
}

private actor Counter {
    private var count = 0

    func increment() {
        count += 1
    }

    func value() -> Int {
        count
    }
}

/// What a producer ended with, recorded by the producer.
private actor Ending {
    private(set) var value: String?

    func record(_ value: String) {
        self.value = value
    }
}

private actor Flag {
    private(set) var value = false

    func set() {
        value = true
    }
}

private actor AsyncGate {
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForStart() async {
        if started {
            return
        }

        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    var isReleased: Bool {
        released
    }

    func waitForRelease() async {
        if released {
            return
        }

        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }
}
#endif
