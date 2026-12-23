import XCTest
import CoreData
import ImageIO
import UniformTypeIdentifiers
@testable import esc_chatmail

/// Every fixture and measured fetch goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue. The measured paths are
/// `@MainActor` production paths — a new `ConversationListViewModel`'s `onAppear(in:)`
/// runs the window fetch (`ConversationWindowProvider.fetchWindowReportingCompleteness`),
/// `ParticipantLoader` and `MessageBubbleLoader` are main-actor — and they use
/// that context directly, which is on-queue only for a main-queue context
/// (`ParticipantLoader` reads a saved conversation's snapshot on a private-queue
/// context of its own, and asks this one, in its `perform`, only for its parent, its
/// coordinator and whether it holds unsaved changes). See
/// that helper for what the private-queue shape races. `measureAsync` runs its
/// operation on the main actor for the same reason (see its doc comment).
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean. These tests run only under `./Scripts/codex-test.sh
/// --performance`.
@MainActor
final class PerformanceRegressionTests: XCTestCase {
    func testPerformance_referencedContentIDs_largeNewsletter() {
        let html = PerformanceFixtureFactory.largeNewsletterHTML()
        measure { _ = EmailDocument.referencedContentIDs(in: html) }
    }

    func testPerformance_fullEmailWarm_secondWarmOfLargeNewsletter() async throws {
        let fixture = FullEmailWebViewPoolFixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(html: PerformanceFixtureFactory.largeNewsletterHTML())
        // XCTest's synchronous measurement wait blocks the main actor when invoked from an
        // async test. Measure completed warms directly while letting the actor make progress.
        var elapsedMilliseconds: [Double] = []
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            await fixture.manager.warm(request: prepared.request, message: nil)
            elapsedMilliseconds.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            let artifact = try XCTUnwrap(fixture.manager.preparedOpenArtifact(
                request: prepared.request, message: nil, width: 390
            ))
            XCTAssertEqual(artifact.artifact.sourceSignature, prepared.sourceSignature)
        }
        XCTAssertEqual(elapsedMilliseconds.count, 3)
        let report = "Completed repeat warm times (ms): " + elapsedMilliseconds.map { String(format: "%.3f", $0) }.joined(separator: ", ")
        print(report)
        let attachment = XCTAttachment(string: report)
        attachment.name = "Large newsletter repeat warm"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testPerformance_previewScalingWrapperOneMegabyte() {
        let html = "<html><head></head><body>" + String(repeating: "a", count: 1_000_000) + "</body></html>"
        measure { _ = HTMLPreviewScalingWrapper.wrap(html, scale: 0.5) }
    }

    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!
    private var contentHandler: HTMLContentHandler!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
        contentHandler = HTMLContentHandler()
    }

    override func tearDown() {
        contentHandler = nil
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    /// The two loads emit ChatInitialLoad and ChatRowMapping for the same 20 SQLite
    /// rows, first cold and then on a fresh scroll state with the process memos warm.
    func testPerformance_initialTranscriptColdAndReopened() async throws {
        let sqlite = TestCoreDataStack(storeKind: .sqlite)
        let view = sqlite.makeMainQueueViewContext()
        for newsletter in [false, true] {
            let conversation = ConversationBuilder().visible().recentlyActive().build(in: view)
            let id = conversation.id.uuidString
            let line = newsletter
                ? "A Montréal edition with a tracked link https://example.test/read?a=1&b=2 and a zero-width mark\u{200B}.\n"
                : "A personal reply about our next café meeting. Here are the details for tomorrow.\n"
            let body = String(repeating: line, count: 10_240 / line.utf8.count)
            for index in 0..<20 {
                let builder = MessageBuilder().withId("\(id)-\(index)").withBody(body)
                    .withDate(Date(timeIntervalSince1970: TimeInterval(index))).inConversation(conversation)
                if newsletter { _ = builder.asNewsletter() }
                let message = builder.build(in: view)
                message.cleanedSnippet = newsletter ? body : "Our next café meeting."
            }
            try view.save()
            view.reset()
            for opened in ["cold", "reopened"] {
                let state = VirtualScrollState(
                    conversationId: id, initialWindowPosition: .end, viewContext: view,
                    makeBackgroundContext: { sqlite.newBackgroundContext() }, autoLoad: false
                )
                let start = ProcessInfo.processInfo.systemUptime
                state.loadInitialMessages()
                await state.taskManager.waitForCompletion(of: "loadInitial")
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                XCTAssertEqual(state.visibleMessages.count, 20)
                let attachment = XCTAttachment(string: "\(id) \(opened) \(elapsed) ms")
                attachment.name = "20 synthetic \(newsletter ? "newsletters" : "replies") \(opened)"
                attachment.lifetime = .keepAlways
                add(attachment)
                state.cleanup()
                view.reset()
            }
        }
    }

    /// Map the same 20 stored forwards twice, including the real row-model,
    /// timestamp and signature costs on both passes. Synthetic text only.
    func testPerformance_remapOutgoingForwards() throws {
        let sqlite = TestCoreDataStack(storeKind: .sqlite)
        let context = sqlite.makeMainQueueViewContext()
        let text = String(repeating: "Résumé of the planning meeting. ", count: 940)
        for index in 0..<20 {
            MessageBuilder().fromMe().withId("forward-\(index)").withSubject("Fwd: Schedule")
                .withBody("""
                ---------- Forwarded message ---------
                From: Jamie <jamie@example.test>
                Date: Tue, Jun 16, 2026 22:15:00 GMT
                Subject: Schedule \(index)

                \(text)
                """).build(in: context)
        }
        try context.save()
        context.reset()
        let request = NSFetchRequest<Message>(entityName: "Message")
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person", "attachments"]
        let messages = try context.fetch(request)
        XCTAssertEqual(messages.count, 20)

        let start = ProcessInfo.processInfo.systemUptime
        let first = ChatMessageRowModelMapper.map(messages)
        let midpoint = ProcessInfo.processInfo.systemUptime
        let second = ChatMessageRowModelMapper.map(messages)
        let end = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(first.compactMap(\.outgoingForwardedDisplayContent).count, 20)
        XCTAssertEqual(first, second)
        let report = String(format: "20 synthetic forwards, %.0f KB/body: cold %.3f ms, warm %.3f ms",
                            Double(text.utf8.count) / 1000, (midpoint - start) * 1000, (end - midpoint) * 1000)
        let attachment = XCTAttachment(string: report)
        attachment.name = "Outgoing forward row mapping"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Protects the inbox-open path: fetch active conversations, materialize row snapshots,
    /// and publish the bounded visible list model on a realistically large seeded dataset.
    /// The first iteration runs cold; later iterations re-fetch against registered objects.
    /// Deliberately no per-iteration `context.reset()`: once onAppear(in:) subscribes the
    /// view model to the context's objectsDidChange, resetting that context segfaulted
    /// inside -[NSManagedObjectContext reset] while it tore down registered objects.
    func testPerformance_conversationListOpen_fetchSnapshotAndRefresh_largeInboxDataset() throws {
        let context: NSManagedObjectContext = viewContext
        let conversations = try PerformanceFixtureFactory.seedConversationList(in: context)
        let searchService = ConversationSearchService(debounceInterval: 60_000_000_000)
        // The inert contactEmailLoader keeps the deferred contacts-cache load
        // from touching the real Contacts store or refetching mid-measure.
        let filterService = ConversationFilterService(
            contactEmailLoader: { _ in [] }
        )
        let windowProvider = ConversationWindowProvider()
        let options = makePerformanceOptions(iterationCount: 3)

        measure(metrics: [XCTClockMetric(), XCTCPUMetric()], options: options) {
            let request = Self.makeConversationFetchRequest()
            let fetched = try! context.fetch(request)
            let snapshots = fetched.map(ConversationSnapshot.init(from:))
            let newsletterSubset = fetched.filter { filterService.matches($0, searchText: "weekly") }

            MainActor.assumeIsolated {
                // A new list's first appearance runs the production window fetch
                // (reloadConversationWindowFromStore) on every iteration. Not one view
                // model appearing again: that keeps its current window and reads nothing
                // (conversation-list-ui#3).
                let viewModel = ConversationListViewModel(
                    dependencies: .forTesting(
                        stack: stack,
                        viewContext: viewContext,
                        searchService: searchService,
                        filterService: filterService
                    ),
                    windowProvider: windowProvider
                )
                viewModel.onAppear(in: context)
                XCTAssertEqual(viewModel.filteredConversationItems.count, windowProvider.initialLimit)
            }

            XCTAssertEqual(fetched.count, conversations.count)
            XCTAssertEqual(snapshots.count, conversations.count)
            XCTAssertFalse(newsletterSubset.isEmpty)
        }
    }

    /// Protects the hot inbox-update path so small batches of changed conversations can update
    /// row snapshots and ordering without rebuilding the whole visible list model.
    func testPerformance_conversationListIncrementalRefresh_smallChangedSubset_largeInboxDataset() throws {
        let seededConversations = try PerformanceFixtureFactory.seedConversationList(
            in: viewContext,
            conversationCount: 220
        )
        let changedObjectIDs = Array(seededConversations.prefix(8)).map(\.objectID)
        let searchService = ConversationSearchService(debounceInterval: 60_000_000_000)
        // The inert contactEmailLoader keeps the deferred contacts-cache load
        // from touching the real Contacts store or refetching mid-measure.
        let filterService = ConversationFilterService(
            contactEmailLoader: { _ in [] }
        )
        let windowProvider = ConversationWindowProvider()
        let viewModel = ConversationListViewModel(
            dependencies: .forTesting(
                stack: stack,
                viewContext: viewContext,
                searchService: searchService,
                filterService: filterService
            ),
            windowProvider: windowProvider
        )
        let options = makePerformanceOptions(iterationCount: 5)
        let context: NSManagedObjectContext = viewContext

        viewModel.onAppear(in: context)
        XCTAssertEqual(viewModel.filteredConversationItems.count, windowProvider.initialLimit)

        var iteration = 0
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()], options: options) {
            iteration += 1
            let changedConversations = changedObjectIDs.compactMap { objectID in
                try? context.existingObject(with: objectID) as? Conversation
            }

            for (offset, conversation) in changedConversations.enumerated() {
                conversation.snippet = "Incremental update \(iteration)-\(offset)"
                conversation.inboxUnreadCount = Int32(iteration + offset)
            }

            changedConversations.first?.lastMessageDate = Date(
                timeIntervalSince1970: 10_000 + Double(iteration)
            )

            MainActor.assumeIsolated {
                viewModel.applyConversationChanges(updatedConversations: changedConversations)
                XCTAssertEqual(viewModel.filteredConversationItems.count, windowProvider.initialLimit)
            }
        }
    }

    /// Protects row hydration at scroll-like scale by resolving participant display models for a
    /// large window of conversations without involving Contacts or avatar I/O.
    func testPerformance_conversationRowParticipantHydration_scrollWindow() throws {
        let conversations = try PerformanceFixtureFactory.seedConversationList(
            in: viewContext,
            conversationCount: 220
        )
        let snapshots = Array(conversations.prefix(120)).map(ConversationSnapshot.init(from:))
        let contactMap = makeContactMap(from: conversations)
        let loader = ParticipantLoader(
            contactsResolver: PerformanceMockContactsResolver(contactMap: contactMap),
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] }
        )
        let options = makePerformanceOptions(iterationCount: 3)

        measureAsync(
            metrics: [XCTClockMetric(), XCTCPUMetric()],
            options: options,
            timeout: 30.0
        ) {
            var loadedDisplayNames: [String] = []

            for snapshot in snapshots {
                let info = await loader.loadParticipants(
                    from: snapshot.objectID,
                    in: self.viewContext,
                    currentUserEmail: PerformanceFixtureFactory.currentUserEmail,
                    maxParticipants: 4,
                    participantHash: snapshot.participantHash,
                    includePhotos: false
                )
                loadedDisplayNames.append(info.formattedDisplayName)
            }

            for snapshot in snapshots {
                let info = await loader.loadParticipants(
                    from: snapshot.objectID,
                    in: self.viewContext,
                    currentUserEmail: PerformanceFixtureFactory.currentUserEmail,
                    maxParticipants: 4,
                    participantHash: snapshot.participantHash,
                    includePhotos: false
                )
                loadedDisplayNames.append(info.formattedDisplayName)
            }

            XCTAssertEqual(loadedDisplayNames.count, snapshots.count * 2)
            XCTAssertFalse(loadedDisplayNames.contains(where: \.isEmpty))
        }
    }

    /// Protects the chat-thread open path by fetching a long thread, deriving sender grouping keys,
    /// and preparing visible bubble content for the most recent messages.
    func testPerformance_chatThreadOpen_fetchGroupingAndVisibleBubbleLoading_longConversation() throws {
        let context: NSManagedObjectContext = viewContext
        let contentHandler = try XCTUnwrap(contentHandler)
        let seededThread = try PerformanceFixtureFactory.seedLongThread(
            in: viewContext,
            htmlContentHandler: contentHandler
        )
        defer {
            PerformanceFixtureFactory.cleanupHTMLArtifacts(
                for: seededThread.htmlMessageIDs,
                using: contentHandler
            )
        }

        let recentMessageIDs = Array(seededThread.messages.suffix(30)).map(\.id)
        let contactsResolver = PerformanceMockContactsResolver(contactMap: makeContactMap(from: seededThread.messages))
        let participantLoader = ParticipantLoader(
            contactsResolver: contactsResolver,
            prefetchDisplayNames: { _ in },
            cachedDisplayNameProvider: { _ in nil },
            photoLoader: { _ in [] }
        )
        let bubbleLoader = MessageBubbleLoader(
            contactsResolver: contactsResolver,
            htmlContentRecoveryService: EmptyHTMLContentRecoverer()
        )
        let conversationID = seededThread.conversation.objectID
        let options = makePerformanceOptions(iterationCount: 3)

        measureAsync(
            metrics: [XCTClockMetric(), XCTCPUMetric()],
            options: options,
            timeout: 45.0
        ) {
            for messageID in recentMessageIDs {
                await RenderedMessageCache.shared.invalidate(messageId: messageID)
            }

            context.performAndWait { context.reset() }

            let conversation = try XCTUnwrap(
                context.existingObject(with: conversationID) as? Conversation
            )
            let fetchedMessages = try context.fetch(Self.makeThreadFetchRequest(for: conversation))
            let uniqueSenderEmails = Array(Set(fetchedMessages.compactMap(\.senderEmailValue)))
            let groupingKeys = await participantLoader.senderGroupingKeys(for: uniqueSenderEmails)

            XCTAssertFalse(groupingKeys.isEmpty)
            XCTAssertEqual(fetchedMessages.count, seededThread.messages.count)

            for message in fetchedMessages.suffix(30) {
                let request = Self.makeBubbleContentRequest(from: message)
                let result = await bubbleLoader.loadContent(from: request)

                XCTAssertTrue(
                    result.fullTextContent != nil || result.hasRichHTMLContent || !message.hasHTMLSource,
                    "Expected visible content or rich HTML marker for message \(message.id)"
                )
            }
        }
    }

    /// Protects the common HTML email path so medium-sized messages do not regress on preview and
    /// full-message rendering after sanitizer or wrapper changes.
    func testPerformance_htmlContentLoader_mediumHTML_previewAndOriginalPaths() {
        let loader = makeHTMLLoader()
        let messageId = "perf-medium-\(UUID().uuidString)"
        let html = PerformanceFixtureFactory.mediumHTMLMessage()
        _ = contentHandler.saveHTML(html, for: messageId)
        defer { contentHandler.deleteHTML(for: messageId) }

        let options = makePerformanceOptions(iterationCount: 3)
        measureAsync(
            metrics: [XCTClockMetric(), XCTCPUMetric()],
            options: options,
            timeout: 30.0
        ) {
            loader.invalidate(messageId: messageId)

            let preview = await loader.loadContent(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: nil,
                senderEmail: "updates@example.com",
                subject: "Project Update",
                isDarkMode: false,
                cleanupMode: .none,
                displayPurpose: .preview
            )
            let original = await loader.loadContent(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: nil,
                senderEmail: "updates@example.com",
                subject: "Project Update",
                isDarkMode: false,
                cleanupMode: .none,
                displayPurpose: .original
            )

            XCTAssertNotNil(preview.html)
            XCTAssertEqual(preview.source, .messageId)
            XCTAssertEqual(original.presentation, .html)
            XCTAssertNotNil(original.html)
        }
    }

    /// Protects the heaviest HTML loader path with both time and memory metrics for large
    /// newsletter-style messages that contain many sections and images.
    func testPerformance_htmlContentLoader_largeNewsletter_previewAndOriginalPaths() {
        let loader = makeHTMLLoader()
        let messageId = "perf-newsletter-\(UUID().uuidString)"
        let html = PerformanceFixtureFactory.largeNewsletterHTML()
        _ = contentHandler.saveHTML(html, for: messageId)
        defer { contentHandler.deleteHTML(for: messageId) }

        let options = makePerformanceOptions(iterationCount: 3)
        measureAsync(
            metrics: [XCTClockMetric(), XCTMemoryMetric()],
            options: options,
            timeout: 45.0
        ) {
            loader.invalidate(messageId: messageId)

            let preview = await loader.loadContent(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: nil,
                senderEmail: "newsletter@example.com",
                subject: "Weekly Product Dispatch",
                isDarkMode: false,
                cleanupMode: .none,
                displayPurpose: .preview
            )
            let original = await loader.loadContent(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: nil,
                senderEmail: "newsletter@example.com",
                subject: "Weekly Product Dispatch",
                isDarkMode: false,
                cleanupMode: .none,
                displayPurpose: .original
            )

            XCTAssertNotNil(preview.html)
            XCTAssertEqual(original.presentation, .html)
            XCTAssertNotNil(original.html)
        }
    }

    func testPerformance_calendarInviteBuilder_largeNewsletterNamingGoogleCalendar() {
        let html = PerformanceFixtureFactory.largeNewsletterHTML() + "<p>Google Calendar</p>"
        let builder = CalendarInvitePreviewBuilder()
        measure(metrics: [XCTClockMetric()]) {
            _ = builder.buildPreview(canonicalHTML: html, bodyText: nil, senderEmail: nil, subject: "Newsletter")
        }
    }

    /// Protects the plain-text fallback path used when HTML is missing or intentionally bypassed.
    func testPerformance_htmlContentLoader_plainTextFallback_largeBody() {
        let loader = makeHTMLLoader()
        let messageId = "perf-plain-\(UUID().uuidString)"
        let bodyText = PerformanceFixtureFactory.plainTextFallbackBody()
        let options = makePerformanceOptions(iterationCount: 3)

        measureAsync(
            metrics: [XCTClockMetric(), XCTCPUMetric()],
            options: options,
            timeout: 20.0
        ) {
            loader.invalidate(messageId: messageId)

            let result = await loader.loadContent(
                messageId: messageId,
                bodyStorageURI: nil,
                bodyText: bodyText,
                senderEmail: "plain@example.com",
                subject: "Plain Text Fallback",
                isDarkMode: false,
                cleanupMode: .none,
                displayPurpose: .preview
            )

            XCTAssertEqual(result.source, .plainTextFallback)
            XCTAssertNotNil(result.html)
        }
    }

    func testClassifierSearchExhaustiveScalarSweep() {
        func check(_ original: String, needle: String) {
            let text = original.lowercased()
            if ClassifierNeedleSearch.contains(needle, in: text) != text.contains(needle) {
                XCTFail("Mismatch for \(needle): \(text.debugDescription)")
            }
        }
        for needle in ClassifierNeedleSearch.verifiedContainsNeedles {
            let chars = Array(needle.unicodeScalars)
            for value in classifierSweepScalars {
                guard let scalar = Unicode.Scalar(value) else { continue }
                for i in chars.indices {
                    var altered = chars
                    altered[i] = scalar
                    let input = String(String.UnicodeScalarView(altered))
                    check(input, needle: needle)
                    check(input.uppercased(), needle: needle)
                }
                for i in 0...chars.count {
                    var altered = chars
                    altered.insert(scalar, at: i)
                    check(String(String.UnicodeScalarView(altered)), needle: needle)
                }
            }
            // Case-folding expansions can replace more than one ASCII character.
            for (scalar, folded) in [("ß", "ss"), ("ẞ", "ss"), ("ﬀ", "ff"), ("ﬁ", "fi"), ("ﬂ", "fl"), ("ﬃ", "ffi"), ("ﬄ", "ffl"), ("ﬅ", "st"), ("ﬆ", "st")] {
                var start = needle.startIndex
                while let range = needle.range(of: folded, options: .literal, range: start..<needle.endIndex) {
                    check(needle.replacingCharacters(in: range, with: scalar), needle: needle)
                    start = needle.index(after: range.lowerBound)
                }
            }
        }
        // Sweep every scalar for ignorables, including those without ASCII mappings.
        for value in UInt32(0x80)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let input = "<i" + String(scalar) + "mg"
            check(input, needle: "<img")
            if let count = ClassifierNeedleSearch.asciiBoundedCaseInsensitiveCount(of: "<img", in: input),
               count != (input.range(of: "<img", options: .caseInsensitive) == nil ? 0 : 1) {
                XCTFail("Count mismatch: \(input.debugDescription)")
            }
        }
        for needle in ClassifierNeedleSearch.verifiedCountNeedles {
            for value in classifierSweepScalars {
                guard let scalar = Unicode.Scalar(value) else { continue }
                for variant in [needle, needle.uppercased()] {
                    let chars = Array(variant.unicodeScalars)
                    for i in 0...chars.count {
                        var inserted = chars
                        inserted.insert(scalar, at: i)
                        var variants = [inserted]
                        if i < chars.count {
                            var replaced = chars
                            replaced[i] = scalar
                            variants.append(replaced)
                        }
                        for altered in variants {
                            let input = " " + String(String.UnicodeScalarView(altered)) + " "
                            if let count = ClassifierNeedleSearch.asciiBoundedCaseInsensitiveCount(of: needle, in: input),
                               count != (input.range(of: needle, options: .caseInsensitive) == nil ? 0 : 1) {
                                XCTFail("Count mismatch for \(needle): \(input.debugDescription)")
                            }
                        }
                    }
                }
            }
        }
        let marker = "apple-rich-lin"
        for value in classifierSweepScalars {
            guard let scalar = Unicode.Scalar(value) else { continue }
            for variant in [marker, marker.uppercased()] {
                let chars = Array(variant.unicodeScalars)
                for i in 0...chars.count {
                    var inserted = chars
                    inserted.insert(scalar, at: i)
                    var variants = [inserted]
                    if i < chars.count {
                        var replaced = chars
                        replaced[i] = scalar
                        variants.append(replaced)
                    }
                    for altered in variants {
                        let input = String(String.UnicodeScalarView(altered)) + "k"
                        if ClassifierNeedleSearch.asciiFoldedBytesLackMarker(marker, in: input),
                           input.range(of: "apple-rich-link", options: .caseInsensitive) != nil {
                            XCTFail("Rich link marker missed: \(input.debugDescription)")
                        }
                    }
                }
            }
        }
    }

    func testPerformancePreviewClassifier() {
        let html = PerformanceFixtureFactory.largeNewsletterHTML()
        measure {
            _ = EmailPreviewClassifier().classify(canonicalHTML: html, bodyText: nil, senderEmail: "news@example.com")
        }
    }

    func testPerformanceRichContentClassifier() {
        let html = PerformanceFixtureFactory.largeNewsletterHTML()
        measure { _ = RichContentClassifier.hasGenuineRichContent(html) }
    }

    /// Guards against repeated large-message opens accumulating HTML cache variants or stale
    /// artifacts within the scope of a single test run.
    func testMemory_htmlContentLoader_repeatedLargeNewsletterOpen_keepsCacheBounded() {
        let loader = makeHTMLLoader()
        let messageId = "perf-memory-\(UUID().uuidString)"
        let html = PerformanceFixtureFactory.largeNewsletterHTML(sectionCount: 28, repeatedParagraphCount: 4)
        _ = contentHandler.saveHTML(html, for: messageId)
        defer { contentHandler.deleteHTML(for: messageId) }

        waitForAsync(timeout: 30.0) {
            for _ in 0..<10 {
                _ = await loader.loadContent(
                    messageId: messageId,
                    bodyStorageURI: nil,
                    bodyText: nil,
                    senderEmail: "newsletter@example.com",
                    subject: "Weekly Product Dispatch",
                    isDarkMode: false,
                    cleanupMode: .none,
                    displayPurpose: .preview
                )
                _ = await loader.loadContent(
                    messageId: messageId,
                    bodyStorageURI: nil,
                    bodyText: nil,
                    senderEmail: "newsletter@example.com",
                    subject: "Weekly Product Dispatch",
                    isDarkMode: false,
                    cleanupMode: .none,
                    displayPurpose: .original
                )
            }
        }

        XCTAssertEqual(loader.debugCachedVariantCount(for: messageId), 2)
        XCTAssertEqual(loader.debugTotalCachedVariantCount(), 2)

        loader.invalidate(messageId: messageId)

        XCTAssertEqual(loader.debugCachedVariantCount(for: messageId), 0)
        XCTAssertEqual(loader.debugTotalCachedVariantCount(), 0)
    }

    private func makeHTMLLoader() -> HTMLContentLoader {
        HTMLContentLoader(
            contentHandler: contentHandler,
            sanitizer: .shared,
            remoteImageAttachmentFallback: HTMLRemoteImageAttachmentFallback(
                requestExecutor: { _ in throw URLError(.unsupportedURL) }
            )
        )
    }

    private func makeContactMap(from conversations: [Conversation]) -> [String: ContactMatch] {
        let participants = conversations
            .flatMap { Array($0.participants ?? []) }
            .compactMap(\.person)

        return makeContactMap(
            from: participants.map { person in
                (person.email, person.displayName ?? PersonDisplayNameResolver.fallbackConversationName())
            }
        )
    }

    private func makeContactMap(from messages: [Message]) -> [String: ContactMatch] {
        let senderPairs = messages.compactMap { message -> (String, String)? in
            guard let email = message.senderEmailValue else { return nil }
            let name = message.senderNameValue ?? PersonDisplayNameResolver.fallbackSenderName()
            return (email, name)
        }

        return makeContactMap(from: senderPairs)
    }

    private func makeContactMap(from entries: [(String, String)]) -> [String: ContactMatch] {
        var contactMap: [String: ContactMatch] = [:]

        for (email, name) in entries {
            let normalizedEmail = EmailNormalizer.normalize(email)
            guard normalizedEmail != EmailNormalizer.normalize(PerformanceFixtureFactory.currentUserEmail) else {
                continue
            }

            if contactMap[normalizedEmail] == nil {
                contactMap[normalizedEmail] = ContactMatch(
                    displayName: name,
                    email: email,
                    imageData: nil,
                    contactIdentifier: "contact-\(normalizedEmail)"
                )
            }
        }

        return contactMap
    }

    private func makePerformanceOptions(iterationCount: Int) -> XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = iterationCount
        return options
    }

    private static func makeConversationFetchRequest() -> NSFetchRequest<Conversation> {
        let request = NSFetchRequest<Conversation>(entityName: "Conversation")
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \Conversation.pinned, ascending: false),
            NSSortDescriptor(keyPath: \Conversation.lastMessageDate, ascending: false)
        ]
        request.predicate = NSPredicate(format: "archivedAt == nil")
        request.fetchBatchSize = 20
        request.relationshipKeyPathsForPrefetching = ["participants", "participants.person"]
        return request
    }

    private static func makeThreadFetchRequest(for conversation: Conversation) -> NSFetchRequest<Message> {
        let request = NSFetchRequest<Message>(entityName: "Message")
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Message.internalDate, ascending: true)]
        // DRAFT is a flag since model 10 (`SystemLabel`), and the transcript reads no
        // `labels`, so nothing joins or prefetches them.
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "conversation == %@", conversation),
            SystemLabel.draft.predicate(present: false)
        ])
        request.fetchBatchSize = CoreDataConfig.fetchBatchSize
        request.relationshipKeyPathsForPrefetching = [
            "participants",
            "participants.person",
            "attachments"
        ]
        return request
    }

    func testPrepareImage_24MegapixelP3HEIC_recordsTimeAndPeakMemory() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try XCTUnwrap(CGContext(data: nil, width: 6000, height: 4000, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.2, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 6000, height: 4000))
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.heic.identifier as CFString, 1, nil) else {
            throw XCTSkip("HEIC encoding is unavailable")
        }
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        guard CGImageDestinationFinalize(destination) else { throw XCTSkip("HEIC encoding is unavailable") }
        let data = bytes as Data
        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            do {
                _ = try DraftAttachmentImport.prepareImage(data: data, filename: "photo.heic", existingByteCount: 0)
            } catch {
                XCTFail("Image preparation failed: \(error)")
            }
        }
    }

    private static func makeBubbleContentRequest(from message: Message) -> MessageBubbleContentRequest {
        MessageBubbleContentRequest(
            messageID: message.id,
            bodyText: message.bodyTextValue,
            bodyStorageURI: message.bodyStorageURI,
            cleanedSnippet: message.cleanedSnippet,
            snippet: message.snippet,
            subject: message.subject,
            senderName: message.senderName,
            hasHTMLSource: message.hasHTMLSource,
            hasAttachments: message.hasAttachments,
            isFromMe: message.isFromMe,
            isForwardedEmail: message.isForwardedEmail,
            isLikelyCalendarInvite: message.isLikelyCalendarInvite,
            effectiveSenderEmail: message.senderEmailValue,
            attachmentSnapshots: message.attachmentsArray.map(\.bubbleSnapshot)
        )
    }
}

private final class PerformanceMockContactsResolver: ContactsResolving, @unchecked Sendable {
    private let contactMap: [String: ContactMatch]

    init(contactMap: [String: ContactMatch]) {
        self.contactMap = contactMap
    }

    func ensureAuthorization() async throws {}

    func lookup(email: String) async -> ContactMatch? {
        let normalizedEmail = EmailNormalizer.normalize(email)
        return contactMap[normalizedEmail] ?? contactMap[email]
    }

    func prewarm(emails: [String]) async {}
}

private struct EmptyHTMLContentRecoverer: HTMLContentRecovering {
    func recoverHTMLContent(messageId: String) async -> String? { nil }
}
