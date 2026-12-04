import CoreData
import os
import XCTest
@testable import esc_chatmail

#if DEBUG
@MainActor
final class VirtualScrollStateRowMemoWarmTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var view: MainQueueFetchRecordingContext!
    private var conversation: Conversation!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack(storeKind: .sqlite)
        view = MainQueueFetchRecordingContext.make(retiredWith: stack)
        conversation = ConversationBuilder().visible().recentlyActive().build(in: view)
    }

    override func tearDown() {
        conversation = nil
        view = nil
        stack = nil
        super.tearDown()
    }

    private func insert(_ index: Int) -> Message {
        MessageBuilder()
            .withId("warm-\(index)")
            .withSubject("Reply \(index)")
            .withBody("Sample synthetic reply \(index)")
            .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
            .inConversation(conversation)
            .build(in: view)
    }

    private func state(
        position: VirtualScrollState.InitialWindowPosition = .end,
        warmer: @escaping VirtualScrollState.RowMemoWarmer = VirtualScrollState.warmRowMemos
    ) -> VirtualScrollState {
        let stack = self.stack!
        return VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: VirtualScrollConfiguration(visibleItemCount: 5, bufferSize: 1, pageSize: 5, preloadThreshold: 0),
            initialWindowPosition: position,
            viewContext: view,
            makeBackgroundContext: { stack.newBackgroundContext() },
            rowMemoWarmer: warmer,
            autoLoad: false
        )
    }

    func testWarm_longInviteUsesCompleteStoredTextAndInvalidatesOnChange() async throws {
        let filler = (0..<80).map { "Synthetic line \($0)" }.joined(separator: "\n")
        let body = "Invitation from Google Calendar\n" + filler + "\nWhen\nFriday Apr 24, 2026 • 5:30pm – 6:30pm"
        let message = MessageBuilder().withSubject("Invitation: Synthetic planning").withBody(body)
            .inConversation(conversation).build(in: view)
        try view.save()
        XCTAssertTrue(CalendarInvitePreviewBuilder().canBuildPreview(canonicalHTML: "", bodyText: body, subject: message.subject))
        XCTAssertFalse(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
        await VirtualScrollState.warmRowMemos([message.objectID], in: stack.newBackgroundContext())
        XCTAssertTrue(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
        message.bodyText = "Invitation from Google Calendar\nNo event date"
        XCTAssertFalse(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
    }

    func testWarm_inviteEligibilityTracksCleanedSnippet() async throws {
        let body = "Invitation from Google Calendar\nSynthetic planning\nWhen"
        let message = MessageBuilder().withSubject("Invitation: Synthetic planning").withBody(body)
            .inConversation(conversation).build(in: view)
        message.cleanedSnippet = "Friday Apr 24, 2026 • 5:30pm – 6:30pm"
        try view.save()
        XCTAssertTrue(CalendarInvitePreviewBuilder().canBuildPreview(canonicalHTML: "", bodyText: body,
            cleanedSnippet: message.cleanedSnippet, subject: message.subject))
        await VirtualScrollState.warmRowMemos([message.objectID], in: stack.newBackgroundContext())
        XCTAssertTrue(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
        message.cleanedSnippet = "No event date"
        XCTAssertFalse(ChatMessageRowModelMapper.map(message).storedTextBuildsInviteCard)
    }

    func testDelayedPageWarmCannotRepopulateForwardCacheAfterAccountReopen() async throws {
        let message = MessageBuilder().withSubject("Fwd: Synthetic").withBody("""
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: Private synthetic subject

        Private excerpt.
        """).inConversation(conversation).build(in: view)
        try view.save()
        let entered = expectation(description: "page warmer is parked")
        let gate = ForwardWarmTestGate()
        let state = state { ids, context, memo in
            entered.fulfill()
            await gate.wait()
            await VirtualScrollState.warmRowMemos(ids, in: context, forwardMemo: memo)
        }
        defer { state.cleanup(); ForwardSummaryMemo.reopenAccountWork() }
        let id = message.objectID
        let task = Task { await state.warmRows(for: [id]) }
        await fulfillment(of: [entered], timeout: 5)
        ForwardSummaryMemo.closeAccountWorkAndClear()
        ForwardSummaryMemo.reopenAccountWork()
        await gate.release()
        await task.value
        XCTAssertFalse(state.forwardMemo.containsCachedEntry(for: id))
        XCTAssertNil(ChatMessageRowModelMapper.map(message).forwardedRowSummary)
    }

    func testLoadWindow_pageWithReceivedForward_fillsMemoBeforeMapping() async throws {
        let body = """
        ---------- Forwarded message ---------
        From: Jamie <jamie@example.test>
        Subject: Synthetic meeting

        Synthetic details.
        """
        let message = MessageBuilder().withSubject("Fwd: Synthetic meeting").withBody(body)
            .inConversation(conversation).build(in: view)
        message.internalDate = Date(timeIntervalSince1970: 0)
        for index in 1...10 { _ = insert(index) }
        try view.save()
        let state = state()
        defer { state.cleanup() }
        state.loadInitialMessages()
        await state.taskManager.waitForCompletion(of: "loadInitial")
        let count = OSAllocatedUnfairLock(initialState: (main: 0, background: 0))
        let observer = NotificationCenter.default.addObserver(forName: ForwardedRowSummary.didParse, object: nil, queue: nil) { _ in
            count.withLock { if Thread.isMainThread { $0.main += 1 } else { $0.background += 1 } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        _ = await state.loadWindow(startIndex: 0, endIndex: 5)
        let row = try XCTUnwrap(state.visibleMessages.first { $0.objectID == message.objectID })
        XCTAssertEqual(row.forwardedRowSummary?.subject, "Synthetic meeting")
        XCTAssertEqual(count.withLock { $0.background }, 1)
        XCTAssertEqual(count.withLock { $0.main }, 0)
        let result = MessageBubbleLoader().forwardedDisplayContent(from: row.makeContentRequest())
        XCTAssertEqual(result, row.forwardedRowSummary)
        XCTAssertEqual(count.withLock { $0.background + $0.main }, 1)
    }

    private func syntheticForward() throws -> Message {
        let message = MessageBuilder().fromMe().withSubject("Fwd: Plan").withBody("""
            ---------- Forwarded message ---------
            From: Jamie <jamie@example.test>
            Subject: Plan

            Synthetic body.
            """).inConversation(conversation).build(in: view)
        try view.save()
        return message
    }

    func testClosingAccountDropsWarmForwardAndRefusesFurtherWrites() throws {
        let message = try syntheticForward()
        let previous = ForwardSummaryMemo.current
        let parses = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: ForwardedRowSummary.didParse, object: message.objectID, queue: nil
        ) { _ in parses.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        func read(_ memo: ForwardSummaryMemo) {
            XCTAssertEqual(message.forwardedRowSummary(computeOnMiss: true, memo: memo)?.subject, "Plan")
        }
        read(previous)
        read(previous)
        XCTAssertEqual(parses.withLock { $0 }, 1)
        ForwardSummaryMemo.closeAccountWorkAndClear()
        defer { ForwardSummaryMemo.reopenAccountWork() }
        XCTAssertNil(message.forwardedRowSummary(computeOnMiss: true, memo: previous))
        XCTAssertNil(message.forwardedRowSummary(computeOnMiss: true, memo: .current))
        XCTAssertEqual(parses.withLock { $0 }, 1, "A retired memo refuses reads and writes")
    }

    func testOversizedForwardHeaderIsDisplayedButNotRetainedInMemo() throws {
        let raw = String(repeating: "undated synthetic prose ", count: 6_000)
        let expected = raw.trimmingCharacters(in: .whitespaces)
        for isFromMe in [true, false] {
            let message = try syntheticForward()
            message.isFromMe = isFromMe
            let memo = ForwardSummaryMemo()
            let loader = MessageBubbleLoader(forwardMemo: memo)
            let smallRow = ChatMessageRowModelMapper.map(message, forwardMemo: memo)
            if !isFromMe { _ = loader.forwardedDisplayContent(from: smallRow.makeContentRequest()) }
            XCTAssertTrue(memo.containsCachedEntry(for: message.objectID))
            message.bodyText = "---------- Forwarded message --------- From: Jamie <jamie@example.test> Subject: Plan Date: " + raw
            let parses = OSAllocatedUnfairLock(initialState: 0)
            let observer = NotificationCenter.default.addObserver(
                forName: ForwardedRowSummary.didParse, object: message.objectID, queue: nil
            ) { _ in parses.withLock { $0 += 1 } }
            defer { NotificationCenter.default.removeObserver(observer) }
            let row = ChatMessageRowModelMapper.map(message, forwardMemo: memo)
            if isFromMe {
                XCTAssertEqual(row.forwardedRowSummary?.timestampText, expected)
                XCTAssertEqual(ChatMessageRowModelMapper.map(message, forwardMemo: memo).forwardedRowSummary?.timestampText, expected)
            } else {
                XCTAssertNil(row.forwardedRowSummary)
                XCTAssertEqual(loader.forwardedDisplayContent(from: row.makeContentRequest())?.timestampText, expected)
                XCTAssertNil(ChatMessageRowModelMapper.map(message, forwardMemo: memo).forwardedRowSummary)
                XCTAssertEqual(loader.forwardedDisplayContent(from: row.makeContentRequest())?.timestampText, expected)
            }
            XCTAssertFalse(memo.containsCachedEntry(for: message.objectID))
            XCTAssertEqual(parses.withLock { $0 }, 2, "Oversized summaries must not remain in the memo")
        }
    }

    func testOversizedForwardLeadInIsDisplayedButNotRetained() throws {
        let lead = String(repeating: "Synthetic lead text ", count: 7_000)
        for isFromMe in [true, false] {
            let message = try syntheticForward()
            message.isFromMe = isFromMe
            message.chatPreviewText = lead
            let memo = ForwardSummaryMemo()
            let row = ChatMessageRowModelMapper.map(message, forwardMemo: memo)
            let content = isFromMe ? row.forwardedRowSummary
                : MessageBubbleLoader(forwardMemo: memo).forwardedDisplayContent(from: row.makeContentRequest())
            XCTAssertEqual(content?.leadInText, lead)
            XCTAssertFalse(memo.containsCachedEntry(for: message.objectID))
        }
    }

    func testForwardSummaryCostIncludesAllRetainedFields() {
        let content = ForwardedMessageDisplayContent(
            leadInText: "a", senderDisplayName: "bb", senderEmail: "ccc", subject: "dddd",
            timestampText: "eeeee", recipientSummary: "ffffff", previewSnippet: "😀"
        )
        XCTAssertEqual(content.retainedStringBytes, 46)
    }

    func testForwardParseFinishingAfterReopenCannotRefillEitherAccountMemo() throws {
        let message = try syntheticForward()
        let previous = ForwardSummaryMemo.current
        let parses = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: ForwardedRowSummary.didParse, object: message.objectID, queue: nil
        ) { _ in
            let first = parses.withLock { count in
                count += 1
                return count == 1
            }
            if first {
                // parseFields has returned, and its result has yet to enter the memo.
                ForwardSummaryMemo.closeAccountWorkAndClear()
                ForwardSummaryMemo.reopenAccountWork()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        _ = message.forwardedRowSummary(computeOnMiss: true, memo: previous)
        _ = message.forwardedRowSummary(computeOnMiss: true, memo: previous)
        XCTAssertEqual(parses.withLock { $0 }, 1)
        _ = message.forwardedRowSummary(computeOnMiss: true, memo: .current)
        _ = message.forwardedRowSummary(computeOnMiss: true, memo: .current)
        XCTAssertEqual(parses.withLock { $0 }, 2)
    }

    func testOldTranscriptStartingItsWarmAndMapAfterReopenCannotFillNewMemo() async throws {
        // A normal account switch closes first. A restore can reopen directly.
        for closeFirst in [true, false] {
            let message = try syntheticForward()
            let old = state()
            defer { old.cleanup() }
            let parses = OSAllocatedUnfairLock(initialState: 0)
            let observer = NotificationCenter.default.addObserver(
                forName: ForwardedRowSummary.didParse, object: message.objectID, queue: nil
            ) { _ in parses.withLock { $0 += 1 } }
            defer { NotificationCenter.default.removeObserver(observer) }

            if closeFirst {
                ForwardSummaryMemo.closeAccountWorkAndClear()
            }
            ForwardSummaryMemo.reopenAccountWork()
            // Model an old page request reaching either Core Data queue only after reopen.
            let ids = [message.objectID]
            await old.warmRows(for: ids)
            _ = try old.resolveRowsOnViewContextThrowing(for: ids)
            XCTAssertEqual(parses.withLock { $0 }, 0)
            let fresh = state()
            defer { fresh.cleanup() }
            _ = try fresh.resolveRowsOnViewContextThrowing(for: ids)
            _ = try fresh.resolveRowsOnViewContextThrowing(for: ids)
            XCTAssertEqual(parses.withLock { $0 }, 1, "Only the new transcript can populate its memo")
        }
    }

    /// A final Date in a flattened forward can contain all the following prose, and a
    /// multiline header can simply be long. On a miss the whole header stays visible.
    /// Revert-check: moving date detection back to displayContent rescans every row on main.
    func testWarmedMalformedForwardDatesNeverRescanTheirBodiesOnRemap() async throws {
        let state = state()
        defer { state.cleanup() }
        for repeatCount in [100, 800] {
            let raw = String(repeating: "Unrecognized date and synthetic trailing prose, still undated. ", count: repeatCount)
                .trimmingCharacters(in: .whitespaces)
            var rows = [Message]()
            for index in 0..<20 {
                let separator = index.isMultiple(of: 2) ? " " : "\n"
                let body = ["---------- Forwarded message ---------", "From: Jamie <jamie@example.test>",
                            "Subject: Notice", "Date: " + raw].joined(separator: separator)
                rows.append(MessageBuilder().withSubject("Fwd: Notice").withBody(body).fromMe()
                    .inConversation(conversation).build(in: view))
            }
            try view.save()
            let ids = rows.map(\.objectID)
            let counts = OSAllocatedUnfairLock(initialState: (main: 0, background: 0))
            let observer = NotificationCenter.default.addObserver(
                forName: ForwardedMessageDisplayParser.didScanDate, object: nil, queue: nil
            ) { note in
                guard let length = note.object as? NSNumber, length.intValue >= 6000 else { return }
                counts.withLock {
                    if Thread.isMainThread { $0.main += 1 } else { $0.background += 1 }
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            await VirtualScrollState.warmRowMemos(ids, in: stack.newBackgroundContext())
            let start = ProcessInfo.processInfo.systemUptime
            let first = try state.resolveRowsOnViewContextThrowing(for: ids)
            let middle = ProcessInfo.processInfo.systemUptime
            let second = try state.resolveRowsOnViewContextThrowing(for: ids)
            let end = ProcessInfo.processInfo.systemUptime
            let times = String(format: "Forward date remap: %d rows × %d bytes; first %.3f ms, second %.3f ms",
                               ids.count, raw.utf8.count, (middle - start) * 1000, (end - middle) * 1000)
            let attachment = XCTAttachment(string: times)
            attachment.name = "SQLite malformed forward date remap"
            attachment.lifetime = .keepAlways
            add(attachment)
            print(times)
            XCTAssertEqual(first.map { $0.outgoingForwardedDisplayContent?.timestampText }, Array(repeating: raw, count: 20))
            XCTAssertEqual(first, second)
            let warmCounts = counts.withLock { $0 }
            XCTAssertGreaterThanOrEqual(warmCounts.background, ids.count)
            XCTAssertEqual(warmCounts.main, 0)
            let changed = try XCTUnwrap(rows.last)
            changed.bodyText = try XCTUnwrap(changed.bodyText) + " edited"
            XCTAssertEqual(ChatMessageRowModelMapper.map(changed, forwardMemo: state.forwardMemo).outgoingForwardedDisplayContent?.timestampText, raw + " edited")
            XCTAssertEqual(ChatMessageRowModelMapper.map(changed, forwardMemo: state.forwardMemo).outgoingForwardedDisplayContent?.timestampText, raw + " edited")
            XCTAssertEqual(counts.withLock { $0.main } - warmCounts.main, 1)
        }
    }

    // Revert-check: bypass the warm in the corresponding load. The cold computation
    // notifications move from the context's private queue to the main thread.
    func testInitialAndBothHistoryDirectionsDeriveOnlyOnThePrivateQueue() async throws {
        let ids = (0..<25).map { insert($0) }
        try view.save()
        let targetIDs = Set(ids.map(\.objectID))
        let computations = OSAllocatedUnfairLock(initialState: [NSManagedObjectID: Bool]())
        let observer = NotificationCenter.default.addObserver(
            forName: Message.didComputeCalendarInviteLikelihood, object: nil, queue: nil
        ) { notification in
            guard let id = notification.object as? NSManagedObjectID, targetIDs.contains(id) else { return }
            computations.withLock { $0[id] = Thread.isMainThread }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let state = state()
        defer { state.cleanup() }
        state.loadInitialMessages()
        await state.taskManager.waitForCompletion(of: "loadInitial")
        XCTAssertEqual(state.visibleMessages.map(\.objectID), ids.suffix(5).map(\.objectID))
        state.preloadPrevious()
        await state.taskManager.waitForCompletion(of: "preloadPrevious")
        XCTAssertEqual(state.visibleMessages.map(\.objectID), ids.suffix(10).map(\.objectID))

        _ = await state.loadWindow(startIndex: 0, endIndex: 5)
        state.preloadNext()
        await state.taskManager.waitForCompletion(of: "preloadNext")
        XCTAssertEqual(state.visibleMessages.map(\.objectID), ids.prefix(10).map(\.objectID))
        let observed = computations.withLock { $0 }
        XCTAssertEqual(Set(observed.keys), Set(ids.prefix(10).map(\.objectID) + ids.suffix(10).map(\.objectID)))
        XCTAssertFalse(observed.values.contains(true))
    }

    func testSlideWarmsOnlyTheRowsItsWindowDoesNotAlreadyHold() async throws {
        let rows = (0..<25).map { insert($0) }
        try view.save()
        let warmed = OSAllocatedUnfairLock(initialState: [NSManagedObjectID]())
        let state = state(position: .beginning) { ids, context, memo in
            warmed.withLock { $0 += ids }
            await VirtualScrollState.warmRowMemos(ids, in: context, forwardMemo: memo)
        }
        defer { state.cleanup() }
        state.loadInitialMessages()
        await state.taskManager.waitForCompletion(of: "loadInitial")
        let initial = Set(state.visibleMessages.map(\.objectID))
        warmed.withLock { $0.removeAll() }
        state.markIndexVisible(4)
        await state.taskManager.waitForCompletion(of: "loadWindow")
        let new = Set(state.visibleMessages.map(\.objectID)).subtracting(initial)
        XCTAssertFalse(new.isEmpty)
        XCTAssertTrue(new.contains(rows[5].objectID))
        XCTAssertEqual(Set(warmed.withLock { $0 }), new)
    }

    func testUserInitiatedWarmKeepsInteractiveLoadPriorityOnItsPrivateQueue() async throws {
        let message = insert(0)
        try view.save()
        let id = message.objectID
        let qos = OSAllocatedUnfairLock(initialState: QOS_CLASS_UNSPECIFIED)
        let observer = NotificationCenter.default.addObserver(
            forName: Message.didComputeCalendarInviteLikelihood, object: id, queue: nil
        ) { _ in
            qos.withLock { $0 = qos_class_self() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let context = stack.newBackgroundContext()
        let work = Task(priority: .userInitiated) {
            await VirtualScrollState.warmRowMemos([id], in: context)
        }
        await work.value
        XCTAssertGreaterThanOrEqual(qos.withLock { $0.rawValue }, QOS_CLASS_USER_INITIATED.rawValue)
    }

    func testCancellingDuringFirstDerivationSkipsRestOfThePage() async throws {
        let rows = (0..<12).map { insert($0) }
        try view.save()
        let ids = rows.map(\.objectID)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let entered = expectation(description: "first derivation")
        let resume = DispatchSemaphore(value: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: Message.didComputeCalendarInviteLikelihood, object: nil, queue: nil
        ) { notification in
            guard let id = notification.object as? NSManagedObjectID, ids.contains(id) else { return }
            let first = count.withLock { count in
                count += 1
                return count == 1
            }
            if first {
                entered.fulfill()
                _ = resume.wait(timeout: .now() + 5)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let context = stack.newBackgroundContext()
        let task = Task { await VirtualScrollState.warmRowMemos(ids, in: context) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        resume.signal()
        await task.value
        XCTAssertEqual(count.withLock { $0 }, 1)
    }

    func testTemporaryOptimisticIDIsMappedOnTheViewContext() async throws {
        let saved = insert(0)
        try view.save()
        let unsaved = insert(1)
        XCTAssertTrue(unsaved.objectID.isTemporaryID)
        let warmed = OSAllocatedUnfairLock(initialState: [NSManagedObjectID]())
        let state = state { ids, context, memo in
            warmed.withLock { $0 += ids }
            await VirtualScrollState.warmRowMemos(ids, in: context, forwardMemo: memo)
        }
        defer { state.cleanup() }
        state.loadInitialMessages()
        await state.taskManager.waitForCompletion(of: "loadInitial")
        XCTAssertEqual(warmed.withLock { $0 }, [saved.objectID])
        XCTAssertEqual(state.visibleMessages.map(\.objectID), [saved.objectID, unsaved.objectID])
    }

    func testTwoSavedInsertionsMergedDuringWarmRereadTheLatestPage() async throws {
        let initial = (0..<5).map { insert($0) }
        try view.save()
        let conversationID = conversation.objectID
        var mergedIDs = [NSManagedObjectID]()
        let state = state { @MainActor [self] ids, context, memo in
            await VirtualScrollState.warmRowMemos(ids, in: context, forwardMemo: memo)
            guard mergedIDs.count < 2 else { return }
            let index = 5 + mergedIDs.count
            let writer = stack.newBackgroundContext()
            let id: NSManagedObjectID
            do {
                id = try await writer.perform {
                    let conversation = try XCTUnwrap(writer.existingObject(with: conversationID) as? Conversation)
                    let inserted = MessageBuilder()
                        .withId("merged-\(index)")
                        .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                        .inConversation(conversation)
                        .build(in: writer)
                    try writer.save()
                    return inserted.objectID
                }
            } catch {
                XCTFail("Could not insert a synthetic row: \(error)")
                return
            }
            NSManagedObjectContext.mergeChanges(fromRemoteContextSave: [NSInsertedObjectsKey: [id]], into: [view])
            view.processPendingChanges()
            mergedIDs.append(id)
        }
        defer { state.cleanup() }
        state.loadInitialMessages()
        await state.taskManager.waitForCompletion(of: "loadInitial")
        XCTAssertEqual(mergedIDs.count, 2)
        XCTAssertEqual(state.initialLoadPhase, .loaded)
        XCTAssertEqual(state.totalMessageCount, 7)
        XCTAssertEqual(state.visibleMessages.map(\.objectID), initial.suffix(3).map(\.objectID) + mergedIDs)
    }

    func testSupersededPreloadDoesNotMapItsColdRows() async throws {
        let all = (0..<25).map { insert($0) }
        try view.save()
        let stalePage = Set(all[15..<20].map(\.objectID))
        var state: VirtualScrollState!
        state = self.state { @MainActor [self] ids, context, memo in
            if Set(ids) == stalePage {
                _ = await state.loadWindow(startIndex: 2, endIndex: 7)
                view.resetRecordedFetches()
            } else {
                await VirtualScrollState.warmRowMemos(ids, in: context, forwardMemo: memo)
            }
        }
        defer { state.cleanup(); state = nil }
        state.loadInitialMessages()
        await state.taskManager.waitForCompletion(of: "loadInitial")
        state.preloadPrevious()
        await state.taskManager.waitForCompletion(of: "preloadPrevious")
        XCTAssertEqual(state.visibleMessages.map(\.objectID), all[2..<7].map(\.objectID))
        XCTAssertTrue(view.messageFetches.isEmpty)
    }

    func testFailedWarmStillPublishesTheRowsFromTheViewContext() async throws {
        let message = insert(0)
        try view.save()
        let failure = FailingWarmContext(concurrencyType: .privateQueueConcurrencyType)
        failure.persistentStoreCoordinator = stack.persistentContainer.persistentStoreCoordinator
        let state = state { ids, _, memo in
            await VirtualScrollState.warmRowMemos(ids, in: failure, forwardMemo: memo)
        }
        defer { state.cleanup() }
        state.loadInitialMessages()
        await state.taskManager.waitForCompletion(of: "loadInitial")
        XCTAssertEqual(state.visibleMessages.map(\.objectID), [message.objectID])
    }
}

private actor ForwardWarmTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class FailingWarmContext: NSManagedObjectContext, @unchecked Sendable {
    override func __execute(_ request: NSFetchRequest<NSFetchRequestResult>) throws -> [Any] {
        throw CocoaError(.fileReadUnknown)
    }
}

#endif
