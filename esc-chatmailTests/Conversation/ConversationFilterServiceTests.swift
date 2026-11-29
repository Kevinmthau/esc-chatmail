import XCTest
import Contacts
@testable import esc_chatmail

@MainActor
final class ConversationFilterServiceTests: XCTestCase {
    // Revert-check: finishContactsLoad's pendingContactsCacheInvalidation
    // branch (fed by handleContactStoreDidChange's mid-load latch) — without
    // it the stale first result would publish into contactEmailsCache and no
    // follow-up load would run, failing the loadCalls == 2 assertion.
    // Under the Contacts filter, which reads the set: under All a store change
    // reads nothing (testContactStoreChangeDuringLoad_underAll_keepsNothing…).
    func testContactStoreChangeDuringLoad_discardsStaleResultAndRunsFollowUpRefresh() async {
        let notificationCenter = NotificationCenter()
        let firstLoadCanFinish = AsyncGate()
        let secondLoadCanFinish = AsyncGate()
        let firstLoadStarted = expectation(description: "first load started")
        let secondLoadStarted = expectation(description: "second load started")
        let finalCacheUpdated = expectation(description: "final cache updated")

        var loadCalls = 0
        let service = ConversationFilterService(
            contactEmailLoader: { requestAccessIfNeeded in
                loadCalls += 1
                // The first load is the switch to the Contacts filter's, which asks.
                XCTAssertEqual(requestAccessIfNeeded, loadCalls == 1)

                switch loadCalls {
                case 1:
                    firstLoadStarted.fulfill()
                    await firstLoadCanFinish.wait()
                    return ["stale@example.com"]
                case 2:
                    secondLoadStarted.fulfill()
                    await secondLoadCanFinish.wait()
                    return ["fresh@example.com"]
                default:
                    XCTFail("Unexpected extra contact cache load")
                    return []
                }
            },
            notificationCenter: notificationCenter
        )

        service.onFilterStateChange = {
            if service.contactEmailsCache == Set(["fresh@example.com"]) {
                finalCacheUpdated.fulfill()
            }
        }

        service.currentFilter = .contacts
        await fulfillment(of: [firstLoadStarted], timeout: 1.0)

        notificationCenter.post(name: .CNContactStoreDidChange, object: nil)
        await firstLoadCanFinish.open()

        await fulfillment(of: [secondLoadStarted], timeout: 1.0)
        XCTAssertTrue(service.contactEmailsCache.isEmpty)

        await secondLoadCanFinish.open()

        await fulfillment(of: [finalCacheUpdated], timeout: 1.0)
        XCTAssertEqual(service.contactEmailsCache, Set(["fresh@example.com"]))
        XCTAssertEqual(loadCalls, 2)
    }

    // Revert-check: handleContactStoreDidChange's mid-load
    // pendingContactsCacheInvalidation latch — repeated notifications during
    // one load set the same Bool, so finishContactsLoad runs exactly one
    // follow-up refresh; a per-notification reload would trip the
    // loadCalls-limiting XCTFail in the loader. Under the Contacts filter, which
    // reads the set.
    func testRepeatedContactStoreChangesDuringLoad_coalesceIntoSingleFollowUpRefresh() async {
        let notificationCenter = NotificationCenter()
        let firstLoadCanFinish = AsyncGate()
        let secondLoadStarted = expectation(description: "second load started")
        let finalCacheUpdated = expectation(description: "final cache updated")

        var loadCalls = 0
        let service = ConversationFilterService(
            contactEmailLoader: { requestAccessIfNeeded in
                loadCalls += 1
                // The first load is the switch to the Contacts filter's, which asks.
                XCTAssertEqual(requestAccessIfNeeded, loadCalls == 1)

                switch loadCalls {
                case 1:
                    await firstLoadCanFinish.wait()
                    return ["stale@example.com"]
                case 2:
                    secondLoadStarted.fulfill()
                    return ["fresh@example.com"]
                default:
                    XCTFail("Expected invalidations to coalesce into one follow-up refresh")
                    return []
                }
            },
            notificationCenter: notificationCenter
        )

        service.onFilterStateChange = {
            if service.contactEmailsCache == Set(["fresh@example.com"]) {
                finalCacheUpdated.fulfill()
            }
        }

        service.currentFilter = .contacts

        notificationCenter.post(name: .CNContactStoreDidChange, object: nil)
        notificationCenter.post(name: .CNContactStoreDidChange, object: nil)
        await firstLoadCanFinish.open()

        await fulfillment(of: [secondLoadStarted, finalCacheUpdated], timeout: 1.0)
        XCTAssertEqual(service.contactEmailsCache, Set(["fresh@example.com"]))
        XCTAssertEqual(loadCalls, 2)
    }

    /// A switch to Contacts before the set has been read reaches the list once, after the
    /// set is read: switched at once, Contacts showed an empty list for one walk (and
    /// Other every row, then shrank), now that no appearance reads the set ahead of the
    /// switch (architecture review 2026-11, contacts-person#5).
    // Revert-check: the `return` after the load in `currentFilter`'s didSet (the list
    // switches at once, with no set: two announcements, the first with an empty set).
    func testSwitchToContactsBeforeTheSetIsRead_reachesTheListOnceItIsRead() async throws {
        let loadCanFinish = AsyncGate()
        let service = ConversationFilterService(
            contactEmailLoader: { _ in
                await loadCanFinish.wait()
                return ["contact@example.com"]
            },
            notificationCenter: NotificationCenter()
        )
        var setsAtAnnouncement: [Set<String>] = []
        service.onFilterStateChange = { setsAtAnnouncement.append(service.contactEmailsCache) }

        service.currentFilter = .contacts
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(setsAtAnnouncement, [], "Held while the set is read")

        await loadCanFinish.open()
        let deadline = Date().addingTimeInterval(2)
        while setsAtAnnouncement.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(setsAtAnnouncement, [["contact@example.com"]])
    }

    /// The held switch reaches the list even when the set read is the one it had (no
    /// contacts), which announces nothing of its own.
    // Revert-check: `releaseFilterChangeAwaitingContactSet()` where the read set is
    // unchanged in `finishContactsLoad` (the switch never reaches the list).
    func testSwitchToContacts_anEmptySetStillReachesTheList() async throws {
        let service = ConversationFilterService(
            contactEmailLoader: { _ in [] },
            notificationCenter: NotificationCenter()
        )
        var announcements = 0
        service.onFilterStateChange = { announcements += 1 }

        service.currentFilter = .contacts
        let deadline = Date().addingTimeInterval(2)
        while announcements == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(announcements, 1)
    }

    // Revert-check: the loadContactsCache(requestAccessIfNeeded: true) trigger
    // in ConversationFilterService.currentFilter's didSet — removing the
    // trigger (or downgrading its requestAccessIfNeeded flag to false) fails
    // the recorded-flags assertion below.
    func testCurrentFilter_switchToContactsWithColdCache_requestsAccessAndPopulatesCache() async {
        let notificationCenter = NotificationCenter()
        let cachePopulated = expectation(description: "contacts cache populated")

        var recordedAccessRequests: [Bool] = []
        let service = ConversationFilterService(
            contactEmailLoader: { requestAccessIfNeeded in
                recordedAccessRequests.append(requestAccessIfNeeded)
                return ["contact@example.com"]
            },
            notificationCenter: notificationCenter
        )
        service.onFilterStateChange = {
            if service.contactEmailsCache == Set(["contact@example.com"]) {
                cachePopulated.fulfill()
            }
        }

        service.currentFilter = .contacts

        await fulfillment(of: [cachePopulated], timeout: 1.0)
        XCTAssertEqual(recordedAccessRequests, [true])
        XCTAssertEqual(service.contactEmailsCache, Set(["contact@example.com"]))
    }

    // Revert-check: the hasLoadedContactsCache clause in
    // ConversationFilterService.loadContactsCache's entry guard (F12) —
    // reverting the guard to !isLoadingContactsCache alone makes the
    // requestAccessIfNeeded: false call below start a load, so the recorded
    // flags become [true, false] and the final assertion fails.
    func testLoadContactsCache_warmCache_skipsNonAccessRequestingReload() async {
        let notificationCenter = NotificationCenter()
        let firstCachePopulated = expectation(description: "first load populated the cache")
        let reloadCachePopulated = expectation(description: "access-requesting reload populated the cache")

        var recordedAccessRequests: [Bool] = []
        let service = ConversationFilterService(
            contactEmailLoader: { requestAccessIfNeeded in
                recordedAccessRequests.append(requestAccessIfNeeded)
                return recordedAccessRequests.count == 1
                    ? ["first@example.com"]
                    : ["reloaded@example.com"]
            },
            notificationCenter: notificationCenter
        )
        service.onFilterStateChange = {
            if service.contactEmailsCache == Set(["first@example.com"]) {
                firstCachePopulated.fulfill()
            }
            if service.contactEmailsCache == Set(["reloaded@example.com"]) {
                reloadCachePopulated.fulfill()
            }
        }

        service.loadContactsCache(requestAccessIfNeeded: true)
        await fulfillment(of: [firstCachePopulated], timeout: 1.0)

        // Warm cache: this call must return without invoking the loader…
        service.loadContactsCache(requestAccessIfNeeded: false)
        // …while an access-requesting call still reloads. It doubles as the
        // ordering probe: had the skipped call above started a load, this one
        // would have been rejected as concurrent by the entry guard and the
        // recorded flags could not read [true, true].
        service.loadContactsCache(requestAccessIfNeeded: true)

        await fulfillment(of: [reloadCachePopulated], timeout: 1.0)
        XCTAssertEqual(recordedAccessRequests, [true, true])
        XCTAssertEqual(service.contactEmailsCache, Set(["reloaded@example.com"]))
    }

    // Revert-check: the hasLoadedContactsCache = false reset in
    // ConversationFilterService.handleContactStoreDidChange — without it the
    // warm-cache guard (F12) would skip the post-notification reload and this
    // test would time out waiting for the refreshed cache. Under the Contacts
    // filter, which reads the set.
    func testLoadContactsCache_contactStoreChangeAfterWarmCache_reloadsCache() async {
        let notificationCenter = NotificationCenter()
        let firstCachePopulated = expectation(description: "first load populated the cache")
        let refreshedCachePopulated = expectation(description: "post-notification reload populated the cache")

        var loadCalls = 0
        let service = ConversationFilterService(
            contactEmailLoader: { _ in
                loadCalls += 1
                return loadCalls == 1
                    ? ["first@example.com"]
                    : ["refreshed@example.com"]
            },
            notificationCenter: notificationCenter
        )
        service.onFilterStateChange = {
            if service.contactEmailsCache == Set(["first@example.com"]) {
                firstCachePopulated.fulfill()
            }
            if service.contactEmailsCache == Set(["refreshed@example.com"]) {
                refreshedCachePopulated.fulfill()
            }
        }

        service.currentFilter = .contacts
        await fulfillment(of: [firstCachePopulated], timeout: 1.0)

        notificationCenter.post(name: .CNContactStoreDidChange, object: nil)

        await fulfillment(of: [refreshedCachePopulated], timeout: 1.0)
        XCTAssertEqual(loadCalls, 2)
        XCTAssertEqual(service.contactEmailsCache, Set(["refreshed@example.com"]))
    }

    /// Under All the set is read by nothing, so a change in Contacts marks it stale
    /// and walks no address book; the switch to the Contacts filter reads it then.
    /// Until 2026-11-28 every change re-read it whatever the filter
    /// (architecture review 2026-11, contacts-person#5).
    // Revert-check: `guard currentFilter.requiresContactCache` in
    // `handleContactStoreDidChange` (the change reloads at once, with
    // `requestAccessIfNeeded` false, and the switch then finds the set loaded and
    // reads nothing: the flags read [false, false]).
    func testContactStoreChange_underAll_readsNothing_andTheSwitchToContactsReadsTheSet() async throws {
        let notificationCenter = NotificationCenter()
        let firstCachePopulated = expectation(description: "first load populated the cache")
        let switchedCachePopulated = expectation(description: "the switch to Contacts populated the cache")
        // Each filter change and each new set calls `onFilterStateChange`, so the
        // same set can be seen more than once.
        firstCachePopulated.assertForOverFulfill = false
        switchedCachePopulated.assertForOverFulfill = false

        var recordedAccessRequests: [Bool] = []
        let service = ConversationFilterService(
            contactEmailLoader: { requestAccessIfNeeded in
                recordedAccessRequests.append(requestAccessIfNeeded)
                return recordedAccessRequests.count == 1 ? ["first@example.com"] : ["changed@example.com"]
            },
            notificationCenter: notificationCenter
        )
        service.onFilterStateChange = {
            if service.contactEmailsCache == Set(["first@example.com"]) {
                firstCachePopulated.fulfill()
            }
            if service.contactEmailsCache == Set(["changed@example.com"]) {
                switchedCachePopulated.fulfill()
            }
        }
        XCTAssertEqual(service.currentFilter, .all)
        service.loadContactsCache()
        await fulfillment(of: [firstCachePopulated], timeout: 1.0)

        notificationCenter.post(name: .CNContactStoreDidChange, object: nil)
        // Long enough for the observer's main-actor task and a load it started.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(recordedAccessRequests, [false], "A change under All reads no address book")

        service.currentFilter = .contacts

        await fulfillment(of: [switchedCachePopulated], timeout: 1.0)
        XCTAssertEqual(recordedAccessRequests, [false, true])
    }

    /// A load in flight under All when Contacts change: its answer was read before
    /// the change, so it is not kept, and nothing reads the set again until a
    /// filter needs it (architecture review 2026-11, contacts-person#5).
    // Revert-check: `if currentFilter.requiresContactCache` in
    // `finishContactsLoad`'s pending branch (the follow-up load runs under All:
    // `loadCalls` reads 2 before the switch).
    func testContactStoreChangeDuringLoad_underAll_keepsNothing_andReadsAgainOnlyForContacts() async throws {
        let notificationCenter = NotificationCenter()
        let firstLoadStarted = expectation(description: "first load started")
        let firstLoadCanFinish = AsyncGate()
        let switchedCachePopulated = expectation(description: "the switch to Contacts populated the cache")
        switchedCachePopulated.assertForOverFulfill = false

        var loadCalls = 0
        let service = ConversationFilterService(
            contactEmailLoader: { _ in
                loadCalls += 1
                if loadCalls == 1 {
                    firstLoadStarted.fulfill()
                    await firstLoadCanFinish.wait()
                    return ["stale@example.com"]
                }
                return ["fresh@example.com"]
            },
            notificationCenter: notificationCenter
        )
        service.onFilterStateChange = {
            if service.contactEmailsCache == Set(["fresh@example.com"]) {
                switchedCachePopulated.fulfill()
            }
        }

        service.loadContactsCache()
        await fulfillment(of: [firstLoadStarted], timeout: 1.0)
        notificationCenter.post(name: .CNContactStoreDidChange, object: nil)
        // The observer's main-actor task latches the change before the load ends.
        try await Task.sleep(nanoseconds: 100_000_000)
        await firstLoadCanFinish.open()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(loadCalls, 1, "Nothing reads the set again under All")
        XCTAssertTrue(service.contactEmailsCache.isEmpty, "The answer read before the change is not kept")

        service.currentFilter = .contacts

        await fulfillment(of: [switchedCachePopulated], timeout: 1.0)
        XCTAssertEqual(loadCalls, 2)
    }

    // Revert-check: the isLoadingContactsCache = false reset in
    // ConversationFilterService.cancelTasks() — without it a cancelled
    // in-flight load latches the entry guard closed and the follow-up
    // loadContactsCache() here never invokes the loader, timing out the test.
    func testCancelTasks_midLoad_leavesSubsequentLoadAdmissible() async {
        let notificationCenter = NotificationCenter()
        let firstLoadStarted = expectation(description: "first load started")
        let firstLoadCanFinish = AsyncGate()
        let secondCachePopulated = expectation(description: "second load populated the cache")

        var loadCalls = 0
        let service = ConversationFilterService(
            contactEmailLoader: { _ in
                loadCalls += 1
                if loadCalls == 1 {
                    firstLoadStarted.fulfill()
                    await firstLoadCanFinish.wait()
                    return ["stale@example.com"]
                }
                return ["fresh@example.com"]
            },
            notificationCenter: notificationCenter
        )
        service.onFilterStateChange = {
            if service.contactEmailsCache == Set(["fresh@example.com"]) {
                secondCachePopulated.fulfill()
            }
        }

        service.loadContactsCache()
        await fulfillment(of: [firstLoadStarted], timeout: 1.0)

        service.cancelTasks()
        await firstLoadCanFinish.open()

        service.loadContactsCache()

        await fulfillment(of: [secondCachePopulated], timeout: 1.0)
        XCTAssertEqual(loadCalls, 2)
        XCTAssertEqual(service.contactEmailsCache, Set(["fresh@example.com"]))
    }
}

private actor AsyncGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pendingContinuations = continuations
        continuations.removeAll()
        pendingContinuations.forEach { $0.resume() }
    }
}
