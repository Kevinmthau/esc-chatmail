import XCTest
@testable import esc_chatmail

/// Direct coverage for the debounce and Contacts grace. SearchTestClock
/// completes the debounce immediately and holds the grace until released or cancelled.
@MainActor
final class ConversationSearchServiceTests: XCTestCase {
    // Revert-check: ConversationSearchService.debounceSearch's
    // `searchDebounceTask?.cancel()` — without cancelling the superseded
    // task, its sleep is recorded on the fake clock and the sleeps
    // assertion below fails.
    func testConversationSearchService_rapidSuccessiveQueries_publishesOnlyLatestQuery() async {
        let clock = SearchTestClock()
        let answer = AnswerGate()
        let service = ConversationSearchService(
            debounceInterval: 5_000_000,
            clock: clock,
            cardAddressLookup: { _ in
                await answer.wait()
                return []
            }
        )
        var published: [String] = []
        service.onDebouncedSearchTextChange = { [weak service] in
            published.append(service?.debouncedSearchText ?? "")
        }

        // Both assignments land synchronously on the main actor, so the
        // first debounce task is cancelled before its body ever runs: it
        // bails inside `clock.sleep` without recording a sleep and can
        // never publish, no matter when the scheduler runs it.
        service.searchText = "a"
        service.searchText = "ab"

        await waitUntil { clock.sleeps.contains(50_000_000) }
        await answer.open()
        await waitUntil { published == ["ab"] }

        XCTAssertEqual(published, ["ab"])
        XCTAssertEqual(clock.sleeps, [5_000_000, 50_000_000])
    }

    /// The card lookup of a query the user has typed past is not taken for the new
    /// query's: the addresses land only while the text they were asked for is the
    /// debounced one (architecture review 2026-11, contacts-person#4).
    // Revert-check: `cardAddressTask?.cancel()` and the `debouncedSearchText … == query`
    // guard in `lookUpCardAddresses`, together (either one alone keeps the late answer
    // out; without both, the first query's late answer replaces the second's).
    func testCardAddresses_anAnswerForASupersededQuery_neverLands() async {
        let firstAnswer = AnswerGate()
        let service = ConversationSearchService(
            debounceInterval: 0,
            clock: SearchTestClock(),
            cardAddressLookup: { query in
                if query == "smi" {
                    await firstAnswer.wait()
                    return ["first@x.example"]
                }
                return ["second@x.example"]
            }
        )
        var changes = 0
        service.onCardAddressesChange = { changes += 1 }

        service.searchText = "smi"
        await waitUntil { service.debouncedSearchText == "smi" }
        service.searchText = "smith"
        await waitUntil { service.cardAddresses == ["second@x.example"] }
        await firstAnswer.open()
        // The first lookup was cancelled when the text changed; give a late answer a
        // chance to land before checking that it did not.
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(service.cardAddresses, ["second@x.example"])
        XCTAssertEqual(changes, 0)
    }

    /// A card renamed while the search is on screen changes its results without another
    /// keystroke: the Contacts coordinator's broadcast asks again, and a card renamed away
    /// stops matching. A sync's name write, which names its addresses, asks nothing.
    // Revert-check: `self?.lookUpCardAddresses()` in the broadcast's observer (the old
    // card's address stays); publishing only a non-empty answer (with `!addresses.isEmpty`
    // back in the guard, the renamed card keeps matching); and the observer's guard on an
    // all-names change (the sync's write asks again and its answer lands).
    func testCardAddresses_theContactsBroadcast_asksAgain() async throws {
        let center = NotificationCenter()
        let cards = CardAnswer(["bob@x.example"])
        let service = ConversationSearchService(
            debounceInterval: 0,
            clock: SearchTestClock(),
            cardAddressLookup: { _ in cards.addresses },
            notificationCenter: center
        )
        var changes = 0
        service.onCardAddressesChange = { changes += 1 }

        service.searchText = "smith"
        await waitUntil { service.cardAddresses == ["bob@x.example"] }
        cards.addresses = []
        center.post(name: .personDisplayInfoDidChange, object: nil)
        await waitUntil { service.cardAddresses.isEmpty }
        XCTAssertEqual(changes, 1)

        cards.addresses = ["carol@x.example"]
        center.post(
            name: .personDisplayInfoDidChange,
            object: nil,
            userInfo: [PersonDisplayInfoChangeNotification.emailsUserInfoKey: ["bob@x.example"]]
        )
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(service.cardAddresses, [])
        XCTAssertEqual(changes, 1)
    }

    // Revert-check: the `searchText.isEmpty` fast path in
    // ConversationSearchService.debounceSearch — routing the empty query
    // through the debounce task would leave `debouncedSearchText` at "abc"
    // at the synchronous assertion below and record an extra sleep.
    func testConversationSearchService_emptySearchText_publishesImmediatelyWithoutClockSleep() async {
        let clock = SearchTestClock()
        let service = ConversationSearchService(debounceInterval: 5_000_000, clock: clock)

        service.searchText = "abc"
        await waitUntil { service.debouncedSearchText == "abc" }
        let sleepCountBeforeClear = clock.sleeps.count

        service.searchText = ""

        // No suspension between the assignment and these assertions: the
        // empty publish must happen synchronously, with no clock sleep.
        XCTAssertEqual(service.debouncedSearchText, "")
        XCTAssertEqual(clock.sleeps.count, sleepCountBeforeClear)
    }

    // Revert-check: `searchDebounceTask?.cancel()` in
    // ConversationSearchService.cleanup() together with the explicit
    // `catch { return }` cancellation bail in debounceSearch. searchText
    // still equals the pending query here, so the stale-query guard would
    // pass — only cancellation keeps the publish from happening, and with
    // FakeSyncClock an uncancelled task publishes within microseconds and
    // trips the inverted expectation.
    func testConversationSearchService_cleanup_cancelsPendingDebounceWithoutPublishing() async {
        let clock = SearchTestClock()
        let service = ConversationSearchService(debounceInterval: 5_000_000, clock: clock)
        // Inverted expectation: a bounded window in which any publish fails
        // the test. The suite's waitUntil cannot wait on "nothing happens".
        let publishHappened = expectation(description: "cancelled debounce must not publish")
        publishHappened.isInverted = true
        service.onDebouncedSearchTextChange = { publishHappened.fulfill() }

        service.searchText = "doomed"
        service.cleanup()

        await fulfillment(of: [publishHappened], timeout: 1.0)
        XCTAssertEqual(service.debouncedSearchText, "")
        XCTAssertTrue(clock.sleeps.isEmpty)
    }

    // Revert-check: the `guard debouncedSearchText != oldValue` dedupe in
    // ConversationSearchService.debouncedSearchText's didSet — without it
    // the second empty assignment below fires a third callback.
    func testConversationSearchService_duplicateDebouncedValue_firesChangeCallbackOncePerDistinctValue() async {
        let clock = FakeSyncClock()
        let service = ConversationSearchService(debounceInterval: 5_000_000, clock: clock)
        var published: [String] = []
        service.onDebouncedSearchTextChange = { [weak service] in
            published.append(service?.debouncedSearchText ?? "")
        }

        service.searchText = "a"
        await waitUntil { published == ["a"] }

        // Both empty publishes run synchronously through the fast path; the
        // second assigns the value `debouncedSearchText` already holds, so
        // the didSet dedupe must swallow the callback.
        service.searchText = ""
        service.searchText = ""

        XCTAssertEqual(published, ["a", ""])
    }

    func testDebouncedChange_supersededDuringGrace_publishesOnlyNewQuery() async {
        let gate = AnswerGate()
        let service = ConversationSearchService(debounceInterval: 0, clock: SearchTestClock(),
            cardAddressLookup: { query in
                if query == "old" { await gate.wait() }
                return [query + "@example.com"]
            })
        var events: [String] = []
        service.onDebouncedSearchTextChange = { events.append(service.debouncedSearchText) }
        service.onCardAddressesChange = { events.append("cards") }
        service.searchText = "old"
        await waitUntil { service.debouncedSearchText == "old" }
        service.searchText = "new"
        await waitUntil { events == ["new"] }
        await gate.open()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(events, ["new"])
        XCTAssertEqual(service.cardAddresses, ["new@example.com"])
    }

    func testDebouncedChange_lookupAnswersInsideTheGrace_firesOneChangeWithCardAddressesSet() async {
        let service = ConversationSearchService(debounceInterval: 0, clock: SearchTestClock(),
            cardAddressLookup: { _ in ["person@example.com"] })
        var events: [String] = []
        service.onDebouncedSearchTextChange = { events.append("text:\(service.cardAddresses.count)") }
        service.onCardAddressesChange = { events.append("cards") }
        service.searchText = "person"
        await waitUntil { !events.isEmpty }
        XCTAssertEqual(events, ["text:1"])
    }

    func testDebouncedChange_lookupAnswersAfterTheGrace_firesTheChangeThenTheCardChange() async {
        let gate = AnswerGate()
        let clock = SearchTestClock()
        let service = ConversationSearchService(debounceInterval: 0, clock: clock,
            cardAddressLookup: { _ in await gate.wait(); return ["person@example.com"] })
        var events: [String] = []
        service.onDebouncedSearchTextChange = { events.append("text") }
        service.onCardAddressesChange = { events.append("cards") }
        service.searchText = "person"
        await waitUntil { clock.sleeps.contains(50_000_000) }
        clock.expireGrace()
        await waitUntil { events == ["text"] }
        await gate.open()
        await waitUntil { events.count == 2 }
        XCTAssertEqual(events, ["text", "cards"])
    }

    /// Copied shape from ConversationLaunchRepairCoordinatorTests. Each
    /// caller waits on a positive publish condition; the fake clock makes
    /// the debounce complete in microseconds, so the first successful poll
    /// normally returns — the deadline is a generous bound, not a pace.
    /// The condition is checked before the deadline on every pass, so a
    /// main-thread stall longer than the timeout cannot fail a condition that
    /// came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 30.0,
        pollIntervalNanoseconds: UInt64 = 50_000_000,
        condition: @escaping @MainActor () throws -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while (try? condition()) != true {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

/// Holds the first card lookup until the test lets it answer.
private actor AnswerGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

/// What the card lookup answers, changed by the test; `lock` guards it.
private final class CardAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Set<String>

    init(_ addresses: Set<String>) {
        stored = addresses
    }

    var addresses: Set<String> {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class SearchTestClock: SyncClock, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [UInt64] = []
    private var parked: [UUID: CheckedContinuation<Void, Error>] = [:]
    var sleeps: [UInt64] { lock.withLock { recorded } }
    func now() -> Date { Date() }
    func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        if nanoseconds != 50_000_000 {
            lock.withLock { recorded.append(nanoseconds) }
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let cancelled = lock.withLock {
                    recorded.append(nanoseconds)
                    if Task.isCancelled { return true }
                    parked[id] = continuation
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let continuation = lock.withLock { parked.removeValue(forKey: id) }
            continuation?.resume(throwing: CancellationError())
        }
    }
    func expireGrace() {
        let continuations = lock.withLock {
            let values = Array(parked.values)
            parked.removeAll()
            return values
        }
        continuations.forEach { $0.resume() }
    }
}
