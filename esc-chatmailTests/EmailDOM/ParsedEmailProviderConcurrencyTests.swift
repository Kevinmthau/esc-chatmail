import XCTest
@testable import esc_chatmail

/// `ParsedEmailProvider` parses off its actor, at most two at once and the newest first, keeps
/// what it parsed by count and bytes, least recently used first, and drains its parses at an
/// account close (architecture review 2026-11, caching-memory#4, content-pipeline-cpu#4,
/// chat-transcript-ui#5, caching-memory#5 step 2).
///
/// The parser here blocks the cooperative-pool thread it runs on until the test releases it, so
/// a test that holds two parses needs a pool two wide. The pool is as wide as the CPU count, and
/// every machine these run on has more than two.
final class ParsedEmailProviderConcurrencyTests: XCTestCase {
    private static func html(_ name: String) -> String {
        "<html><body><p>\(name)</p></body></html>"
    }

    private func parse(
        _ provider: ParsedEmailProvider,
        _ name: String,
        messageId: String? = nil,
        expectedAccountGeneration: ParsedEmailAccountGeneration? = nil
    ) -> Task<ParsedEmail?, Never> {
        Task {
            await provider.parsedEmail(
                messageId: messageId ?? "message-\(name)",
                sourceSignature: "sha256:\(name)",
                canonicalHTML: Self.html(name),
                expectedAccountGeneration: expectedAccountGeneration
            )
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await condition()
    }

    // MARK: - Off the actor

    /// A generation check, which every bubble load makes, answers while a parse runs: the parse
    /// ran on the actor before and every check waited behind it.
    ///
    /// Revert-check: parsing inline on the actor in `ParsedEmailProvider.startParse`, as before,
    /// with the detached task handing back the result, fails this. A plain `Task` in place of
    /// `Task.detached` does not: its closure does not capture `self`, so it is not isolated to
    /// the actor and parses off it all the same.
    func testGenerationCheck_answersWhileAParseIsBlocked() async throws {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let captured = await provider.captureAccountGeneration()
        let generation = try XCTUnwrap(captured)
        let blocked = parse(provider, "blocked")
        let didEnter = await waitUntil { parser.enteredHTML == [Self.html("blocked")] }
        XCTAssertTrue(didEnter, "Precondition: the parse is running")

        let answered = Answered()
        let check = Task {
            let isCurrent = await provider.isAccountGenerationCurrent(generation)
            answered.set(isCurrent)
        }
        let didAnswer = await waitUntil(timeout: 2) { answered.value != nil }

        parser.release(Self.html("blocked"))
        _ = await blocked.value
        await check.value
        XCTAssertTrue(didAnswer, "The check waited for the parse")
        XCTAssertEqual(answered.value, true)
    }

    /// Two keys parse at the same time, and a third waits for one of them: two permits.
    ///
    /// Revert-check: `defaultParsePermitCount` of 1 fails the first assertion; of 3 fails the
    /// second (each run alone). HONEST SCOPE: the third parse's wait is read over a bounded
    /// window.
    func testTwoParsesRunAtOnce_andAThirdWaitsForOne() async {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let first = parse(provider, "first")
        let second = parse(provider, "second")
        let bothEntered = await waitUntil { parser.enteredHTML.count == 2 }
        XCTAssertTrue(bothEntered, "Two parses run at once")

        let third = parse(provider, "third")
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(parser.enteredHTML.count, 2, "The third waits for a permit")

        parser.release(Self.html("first"))
        let thirdEntered = await waitUntil { parser.enteredHTML.contains(Self.html("third")) }
        XCTAssertTrue(thirdEntered, "A released permit starts the third")
        parser.release(Self.html("second"))
        parser.release(Self.html("third"))
        _ = await (first.value, second.value, third.value)
    }

    /// Concurrent callers for one key share one parse.
    ///
    /// Revert-check: dropping the join of a parse in flight (`inFlight[key]` in
    /// `ParsedEmailProvider.parsedEmail`) fails this.
    func testOneKey_concurrentCallers_shareOneParse() async throws {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let first = parse(provider, "shared")
        let didEnter = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(didEnter)
        let second = parse(provider, "shared")
        try? await Task.sleep(nanoseconds: 100_000_000)

        parser.release(Self.html("shared"))
        let firstParsed = await first.value
        let secondParsed = await second.value

        XCTAssertEqual(parser.enteredHTML.count, 1)
        XCTAssertNotNil(firstParsed)
        XCTAssertEqual(firstParsed, secondParsed)
    }

    /// A parse waiting for a permit goes to the newest request first: the oldest are mostly
    /// rows a reader has scrolled past.
    ///
    /// Revert-check: taking the oldest waiter (`waiters.removeFirst()`) in
    /// `ParsedEmailParsePermits.release` fails this.
    func testQueuedParses_theNewestStartsFirst() async {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parsePermitCount: 1, parser: parser.parse)
        let holder = parse(provider, "holder")
        let holding = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(holding)
        let older = parse(provider, "older")
        try? await Task.sleep(nanoseconds: 100_000_000)
        let newer = parse(provider, "newer")
        try? await Task.sleep(nanoseconds: 100_000_000)

        parser.release(Self.html("holder"))
        let nextEntered = await waitUntil { parser.enteredHTML.count == 2 }
        XCTAssertTrue(nextEntered)
        XCTAssertEqual(parser.enteredHTML.last, Self.html("newer"))

        parser.release(Self.html("newer"))
        parser.release(Self.html("older"))
        _ = await (holder.value, older.value, newer.value)
        XCTAssertEqual(parser.enteredHTML, [Self.html("holder"), Self.html("newer"), Self.html("older")])
    }

    /// A parse waiting for a permit whose only caller was cancelled (a row that left the
    /// screen, once its producer is cancelled) never parses, and leaves nothing registered.
    ///
    /// Revert-check: not cancelling the work in `ParsedEmailProvider.waiterCancelled` fails this.
    func testQueuedParse_whoseCallerIsCancelled_neverParses() async {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parsePermitCount: 1, parser: parser.parse)
        let holder = parse(provider, "holder")
        let holding = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(holding)
        let abandoned = parse(provider, "abandoned")
        try? await Task.sleep(nanoseconds: 100_000_000)

        abandoned.cancel()
        let abandonedResult = await abandoned.value
        parser.release(Self.html("holder"))
        _ = await holder.value
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertNil(abandonedResult)
        XCTAssertEqual(parser.enteredHTML, [Self.html("holder")])
        let registered = await provider.debugRegisteredParseCount()
        XCTAssertEqual(registered, 0)
    }

    // MARK: - Account boundary

    /// Close waits for a parse that is running, and nothing it parsed is stored or returned.
    ///
    /// Revert-check: dropping the awaits of `closeAccountWorkAndClear` fails this. HONEST SCOPE:
    /// that close waits is read over a bounded window.
    func testClose_duringARunningParse_returnsOnlyAfterIt_andCachesNothing() async throws {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let captured = await provider.captureAccountGeneration()
        let generation = try XCTUnwrap(captured)
        let running = parse(provider, "running", expectedAccountGeneration: generation)
        let didEnter = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(didEnter)

        let closed = Answered()
        let close = Task {
            await provider.closeAccountWorkAndClear()
            closed.set(true)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(closed.value, "Close waits for the running parse")

        parser.release(Self.html("running"))
        await close.value
        let result = await running.value
        let cachedCount = await provider.debugCachedCount()
        let registered = await provider.debugRegisteredParseCount()

        XCTAssertNil(result)
        XCTAssertEqual(cachedCount, 0)
        XCTAssertEqual(registered, 0)
        await provider.reopenAccountWork()
    }

    /// A parse `invalidate` took out of the dedup map is still awaited by close.
    ///
    /// Revert-check: leaving `abandoned` out of the tasks `closeAccountWorkAndClear` awaits
    /// fails this. HONEST SCOPE: read over a bounded window.
    func testClose_awaitsAParseInvalidateAbandoned() async {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let running = parse(provider, "invalidated")
        let didEnter = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(didEnter)
        await provider.invalidate(messageId: "message-invalidated")

        let closed = Answered()
        let close = Task {
            await provider.closeAccountWorkAndClear()
            closed.set(true)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(closed.value, "Close waits for the abandoned parse")

        parser.release(Self.html("invalidated"))
        await close.value
        _ = await running.value
        let cachedCount = await provider.debugCachedCount()
        XCTAssertEqual(cachedCount, 0)
        await provider.reopenAccountWork()
    }

    /// A parse `invalidate` dropped while it ran does not store what it parsed: the content it
    /// read is no longer the message's.
    ///
    /// Revert-check: storing without `wasCurrentWork` in `ParsedEmailProvider.startParse` fails
    /// this.
    func testInvalidate_duringAParse_theParseStoresNothing() async {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let running = parse(provider, "changed")
        let didEnter = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(didEnter)

        await provider.invalidate(messageId: "message-changed")
        parser.release(Self.html("changed"))
        _ = await running.value

        let cachedCount = await provider.debugCachedCount()
        XCTAssertEqual(cachedCount, 0)
    }

    // MARK: - Memory

    /// A memory warning clears what is stored and nothing else: the generation stays current
    /// and a parse in flight still stores.
    ///
    /// Revert-check: closing the account's work in `ParsedEmailProvider.handleMemoryWarning`
    /// (`closeAccountWorkAndClear` in place of `clearAll`) fails this.
    func testMemoryWarning_clearsEntriesOnly() async throws {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let stored = parse(provider, "stored")
        parser.release(Self.html("stored"))
        _ = await stored.value
        let captured = await provider.captureAccountGeneration()
        let generation = try XCTUnwrap(captured)
        let running = parse(provider, "running")
        let didEnter = await waitUntil { parser.enteredHTML.count == 2 }
        XCTAssertTrue(didEnter)

        let warning = Task { await provider.handleMemoryWarning() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        parser.release(Self.html("running"))
        await warning.value
        _ = await running.value

        let isCurrent = await provider.isAccountGenerationCurrent(generation)
        let signatures = await provider.debugCachedSourceSignatures(messageId: "message-running")
        let clearedSignatures = await provider.debugCachedSourceSignatures(messageId: "message-stored")
        XCTAssertTrue(isCurrent)
        XCTAssertEqual(signatures, ["sha256:running"], "The parse in flight stored")
        XCTAssertTrue(clearedSignatures.isEmpty, "The stored entry was cleared")
    }

    /// The shared provider, and only it, answers memory warnings, as `RenderedMessageCache` does:
    /// a test's own provider must not be emptied by a warning another test posts.
    func testOnlyTheSharedProvider_observesMemoryWarnings() throws {
        let source = try repositorySource("esc-chatmail/Services/EmailDOM/ParsedEmail.swift")
        XCTAssertTrue(source.contains("static let shared = ParsedEmailProvider(startsMemoryWarningObserver: true)"))
        XCTAssertTrue(source.contains("startsMemoryWarningObserver: Bool = false"))
    }

    /// What is kept is bounded by bytes as well as count, and a hit makes an entry the most
    /// recently used, so the one evicted is the least recently used and not the first stored.
    ///
    /// Revert-check: dropping `touch(key)` from the cache hit fails the LRU assertion (FIFO
    /// evicts `a`); dropping the byte term from `enforceLimits` fails the budget assertion
    /// (each run alone).
    func testEviction_isLeastRecentlyUsed_andBoundedByBytes() async throws {
        let parser = GatedParser(gatesNothing: true)
        let probe = ParsedEmailProvider(parser: parser.parse)
        let probeTask = parse(probe, "a")
        let probeParsed = await probeTask.value
        let oneEntry = try XCTUnwrap(probeParsed).estimatedByteCost
        // Room for four of these entries, not five, each under a quarter of the budget.
        let budget = oneEntry * 4 + oneEntry / 2
        let provider = ParsedEmailProvider(byteLimit: budget, parser: parser.parse)

        for name in ["a", "b", "c", "d", "a", "e"] {
            _ = await parse(provider, name).value
        }

        let a = await provider.debugCachedSourceSignatures(messageId: "message-a")
        let b = await provider.debugCachedSourceSignatures(messageId: "message-b")
        let e = await provider.debugCachedSourceSignatures(messageId: "message-e")
        let count = await provider.debugCachedCount()
        let bytes = await provider.debugCachedByteCost()
        XCTAssertEqual(a, ["sha256:a"], "Used again after b, it stays")
        XCTAssertTrue(b.isEmpty, "The least recently used goes")
        XCTAssertEqual(e, ["sha256:e"])
        XCTAssertEqual(count, 4)
        XCTAssertLessThanOrEqual(bytes, budget)
    }

    /// An entry above a quarter of the byte budget is not kept: kept, it would evict every other
    /// entry and be evicted by the next store.
    ///
    /// Revert-check: dropping the quarter guard from `ParsedEmailProvider.store` fails this.
    func testEntryAboveAQuarterOfTheBudget_isNotKept() async throws {
        let parser = GatedParser(gatesNothing: true)
        let probe = ParsedEmailProvider(parser: parser.parse)
        let probeParsed = await parse(probe, "small").value
        let oneEntry = try XCTUnwrap(probeParsed).estimatedByteCost
        let provider = ParsedEmailProvider(byteLimit: oneEntry * 8, parser: parser.parse)
        _ = await parse(provider, "small").value
        let large = "<html><body><p>" + String(repeating: "large ", count: oneEntry * 2) + "</p></body></html>"

        let parsedLarge = await provider.parsedEmail(
            messageId: "message-large",
            sourceSignature: "sha256:large",
            canonicalHTML: large
        )

        XCTAssertNotNil(parsedLarge, "It is still answered")
        let largeKept = await provider.debugCachedSourceSignatures(messageId: "message-large")
        let smallKept = await provider.debugCachedSourceSignatures(messageId: "message-small")
        XCTAssertTrue(largeKept.isEmpty)
        XCTAssertEqual(smallKept, ["sha256:small"], "Nothing was evicted for it")
    }

    // MARK: - Joins that do not cover the request

    private static let imageHTML = """
    <html><body><p>Hero story</p><img src="https://cdn.example.com/hero.jpg" width="640" height="320" alt="Hero"><p>After.</p></body></html>
    """

    private func parse(
        _ provider: ParsedEmailProvider,
        html: String,
        renderQuality: Bool = false,
        images: Bool = false
    ) -> Task<ParsedEmail?, Never> {
        Task {
            await provider.parsedEmail(
                messageId: "message-joined",
                sourceSignature: "sha256:joined",
                canonicalHTML: html,
                includeRenderQuality: renderQuality,
                includePreviewImages: images
            )
        }
    }

    /// A request for images that joins a plain parse of the key gets its images. It resumes
    /// first, completes the plain parse, and upgrades what that stored; it found the finished
    /// parse still registered before, joined it again and answered nil (30 of 30 in review).
    ///
    /// Revert-check: dropping the `complete` call after a join in
    /// `ParsedEmailProvider.parsedEmail` fails this.
    func testNonCoveringJoin_getsItsFacts_andTheUpgradeIsStored() async throws {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let plain = parse(provider, html: Self.imageHTML)
        let didEnter = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(didEnter)
        let withImages = parse(provider, html: Self.imageHTML, images: true)
        try? await Task.sleep(nanoseconds: 50_000_000)

        parser.release(Self.imageHTML)
        let plainParsed = await plain.value
        let upgraded = await withImages.value

        XCTAssertNotNil(plainParsed)
        let images = try XCTUnwrap(upgraded?.previewImages)
        XCTAssertEqual(images.first?.sourceURL, "https://cdn.example.com/hero.jpg")
        let attempts = await provider.debugParseAttemptCount()
        XCTAssertEqual(attempts, 1, "The upgrade parsed no document")
        let again = await parse(provider, html: Self.imageHTML, images: true).value
        XCTAssertEqual(again, upgraded, "The upgrade was stored")
    }

    /// An images request and then a render-quality request join one plain parse, and both are
    /// answered: the second needs a third pass (the plain parse, the images upgrade, its own).
    ///
    /// Revert-check: dropping the `complete` call after a join fails this.
    func testTwoNonCoveringJoins_areBothAnswered() async throws {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let plain = parse(provider, html: Self.imageHTML)
        let didEnter = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(didEnter)
        let withImages = parse(provider, html: Self.imageHTML, images: true)
        try? await Task.sleep(nanoseconds: 20_000_000)
        let withQuality = parse(provider, html: Self.imageHTML, renderQuality: true)
        try? await Task.sleep(nanoseconds: 50_000_000)

        // The render-quality pass parses the document again; its gate is the same HTML's.
        parser.release(Self.imageHTML)
        parser.release(Self.imageHTML)
        _ = await plain.value
        let imagesParsed = await withImages.value
        let qualityParsed = await withQuality.value

        XCTAssertNotNil(imagesParsed?.previewImages)
        XCTAssertNotNil(qualityParsed?.renderQuality)
    }

    /// A request whose entry is lost between its passes, each time with a fresh plain parse
    /// registered meanwhile (here two invalidates, each followed by a plain request): its last
    /// pass starts a parse of its own instead of joining the third plain one, and is answered.
    ///
    /// Revert-check: dropping the last pass's refusal of a non-covering parse in
    /// `ParsedEmailProvider.parsedEmail` fails this (the request answers nil).
    func testLastPass_startsItsOwnParse_ratherThanJoinAnotherThatDoesNotCoverIt() async throws {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        func plainHTML(_ name: String) -> String {
            "<html><body><p>\(name)</p></body></html>"
        }
        let first = parse(provider, html: plainHTML("first"))
        let firstEntered = await waitUntil { parser.enteredHTML.contains(plainHTML("first")) }
        XCTAssertTrue(firstEntered)
        let withImages = parse(provider, html: Self.imageHTML, images: true)
        try? await Task.sleep(nanoseconds: 50_000_000)

        await provider.invalidate(messageId: "message-joined")
        let second = parse(provider, html: plainHTML("second"))
        let secondEntered = await waitUntil { parser.enteredHTML.contains(plainHTML("second")) }
        XCTAssertTrue(secondEntered)
        parser.release(plainHTML("first"))
        try? await Task.sleep(nanoseconds: 50_000_000)

        await provider.invalidate(messageId: "message-joined")
        let third = parse(provider, html: plainHTML("third"))
        let thirdEntered = await waitUntil { parser.enteredHTML.contains(plainHTML("third")) }
        XCTAssertTrue(thirdEntered)
        parser.release(plainHTML("second"))

        let ownParse = await waitUntil { parser.enteredHTML.contains(Self.imageHTML) }
        XCTAssertTrue(ownParse, "The last pass started a parse of its own")
        parser.release(Self.imageHTML)
        parser.release(plainHTML("third"))
        let answered = await withImages.value
        _ = await (first.value, second.value, third.value)

        XCTAssertNotNil(answered?.previewImages)
    }

    /// A caller cancelled before it asks is still answered what is stored.
    ///
    /// Revert-check: putting the `Task.isCancelled` guard back above the cache hit in
    /// `ParsedEmailProvider.parsedEmail` fails this.
    func testAlreadyCancelledCaller_isAnsweredAStoredEntry() async {
        let parser = GatedParser(gatesNothing: true)
        let provider = ParsedEmailProvider(parser: parser.parse)
        let stored = await parse(provider, "stored").value
        XCTAssertNotNil(stored)

        let request = Task { () -> ParsedEmail? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await provider.parsedEmail(
                messageId: "message-stored",
                sourceSignature: "sha256:stored",
                canonicalHTML: Self.html("stored")
            )
        }

        let answered = await request.value
        XCTAssertEqual(answered, stored)
    }

    // MARK: - Cancellation

    /// A caller already cancelled when it asks starts no parse: its cancellation handler, which
    /// would leave the parse, runs only once a parse is awaited.
    ///
    /// Revert-check: dropping the `Task.isCancelled` guard at the top of
    /// `ParsedEmailProvider.parsedEmail`'s passes fails this.
    func testAlreadyCancelledCaller_startsNoParse() async {
        let parser = GatedParser(gatesNothing: true)
        let provider = ParsedEmailProvider(parser: parser.parse)
        let request = Task { () -> ParsedEmail? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await provider.parsedEmail(
                messageId: "message-cancelled",
                sourceSignature: "sha256:cancelled",
                canonicalHTML: Self.html("cancelled")
            )
        }

        let result = await request.value
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertNil(result)
        let attempts = await provider.debugParseAttemptCount()
        XCTAssertEqual(attempts, 0)
    }

    /// A queued parse that `invalidate` abandoned is still cancelled once its callers leave, so
    /// it takes no permit for nobody.
    ///
    /// Revert-check: `waiterCancelled` looking in `inFlight` alone (not `abandoned`) fails this.
    func testAbandonedQueuedParse_whoseCallersLeave_takesNoPermit() async {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parsePermitCount: 1, parser: parser.parse)
        let holder = parse(provider, "holder")
        let holding = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(holding)
        let queued = parse(provider, "queued")
        try? await Task.sleep(nanoseconds: 100_000_000)
        await provider.invalidate(messageId: "message-queued")

        queued.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)
        parser.release(Self.html("holder"))
        parser.release(Self.html("queued"))
        _ = await holder.value
        _ = await queued.value
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(parser.enteredHTML, [Self.html("holder")])
    }

    // MARK: - Entry generation

    /// A joined caller with no expected generation, whose request the parse it joined does not
    /// cover, waits across a close and a reopen (made while the close waits for the parse). Its
    /// second pass must store nothing: the account it asked for is gone.
    ///
    /// Revert-check: dropping `accountGeneration == entryGeneration` from `isStillAccepting`
    /// fails this (the old account's caller stores in the reopened cache).
    func testJoinedCaller_acrossACloseAndReopen_storesNothing() async {
        let parser = GatedParser()
        let provider = ParsedEmailProvider(parser: parser.parse)
        let plain = parse(provider, html: Self.imageHTML)
        let didEnter = await waitUntil { parser.enteredHTML.count == 1 }
        XCTAssertTrue(didEnter)
        let joined = parse(provider, html: Self.imageHTML, images: true)
        try? await Task.sleep(nanoseconds: 50_000_000)

        let close = Task { await provider.closeAccountWorkAndClear() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        await provider.reopenAccountWork()
        // Twice: a second pass that wrongly parsed again would otherwise wait out the gate.
        parser.release(Self.imageHTML)
        parser.release(Self.imageHTML)
        await close.value
        _ = await plain.value
        let joinedResult = await joined.value
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertNil(joinedResult)
        let cachedCount = await provider.debugCachedCount()
        XCTAssertEqual(cachedCount, 0, "The old account's caller stored after the reopen")
    }
}

/// A parser that records each call and, unless made with `gatesNothing`, waits for the test to
/// release the HTML it was handed. `@unchecked Sendable`: `lock` guards `entered` and `gates`.
private final class GatedParser: @unchecked Sendable {
    private let lock = NSLock()
    private var entered: [String] = []
    private var gates: [String: DispatchSemaphore] = [:]
    private let gatesNothing: Bool

    init(gatesNothing: Bool = false) {
        self.gatesNothing = gatesNothing
    }

    var enteredHTML: [String] {
        lock.withLock { entered }
    }

    func release(_ html: String) {
        gate(for: html).signal()
    }

    private func gate(for html: String) -> DispatchSemaphore {
        lock.withLock {
            if let gate = gates[html] { return gate }
            let gate = DispatchSemaphore(value: 0)
            gates[html] = gate
            return gate
        }
    }

    var parse: @Sendable (String) throws -> EmailDocument? {
        { [self] html in
            lock.withLock { entered.append(html) }
            if !gatesNothing {
                // Bounded, so a test that fails to release ends instead of hanging.
                _ = gate(for: html).wait(timeout: .now() + 10)
            }
            return try EmailDocument.parse(html)
        }
    }
}

/// A value one task sets and another reads. `@unchecked Sendable`: `lock` guards `stored`.
private final class Answered: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool?

    var value: Bool? {
        lock.withLock { stored }
    }

    func set(_ value: Bool) {
        lock.withLock { stored = value }
    }
}
