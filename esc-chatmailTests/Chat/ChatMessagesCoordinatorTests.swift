import XCTest
import CoreData
import Combine
import SwiftUI
@testable import esc_chatmail

/// Every fixture, save, and assertion goes through the suite's `viewContext`, a
/// main-queue context from `TestCoreDataStack.makeMainQueueViewContext()`,
/// never `stack.viewContext`, which is private-queue. These `@MainActor` test
/// bodies build and save managed objects on it directly, and
/// `testReplyPublicationAndAdmissionPublishTargetWithRealVirtualScrollState`
/// hands it to `VirtualScrollState`, which
/// re-resolves its row cache on that context (`VirtualScrollState+RowCache.swift:41`)
/// — both on-queue only for a main-queue context. See that helper for what the
/// private-queue shape races. Background contexts stay private-queue.
///
/// HONEST SCOPE: no test here can reproduce that race on demand. With
/// `-com.apple.CoreData.ConcurrencyDebug 1` the old shape traps and this shape
/// runs clean.
@MainActor
final class ChatMessagesCoordinatorTests: XCTestCase {
    private var stack: TestCoreDataStack!
    private var viewContext: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        stack = TestCoreDataStack()
        viewContext = stack.makeMainQueueViewContext()
    }

    override func tearDown() {
        viewContext = nil
        stack = nil
        super.tearDown()
    }

    func testTopPresentation_revealsLoadedRowsWithoutLoadingLatestOrScrolling() throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var latestWindowRequests: [Int?] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            initialPresentationAnchor: .top,
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                latestWindowRequests.append(knownTotalCount)
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        let geometryCheckBeforeAppear = coordinator.initialAnchorGeometryCheckID
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertTrue(latestWindowRequests.isEmpty)
        XCTAssertTrue(anchorSteps.isEmpty)
        XCTAssertEqual(
            coordinator.initialAnchorGeometryCheckID,
            geometryCheckBeforeAppear
        )

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertTrue(anchorSteps.isEmpty)
    }

    func testTopPresentation_initialCountPublicationPreservesBeginningWindow() throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var latestWindowRequests: [Int?] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            initialPresentationAnchor: .top,
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                latestWindowRequests.append(knownTotalCount)
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: [],
            senderGroupingMessages: [],
            totalMessageCount: messages.count,
            isInitialWindowLoaded: false
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleMessageCountChange(
            oldCount: 0,
            newCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: messages.count,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: false,
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertTrue(latestWindowRequests.isEmpty)
        XCTAssertTrue(anchorSteps.isEmpty)
    }

    func testTopPresentation_incomingMessageOnlyFollowsWhenBottomIsVisible() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var latestWindowRequests: [Int?] = []
        var updatedReplyTargets: [String?] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            initialPresentationAnchor: .top,
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                latestWindowRequests.append(knownTotalCount)
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { lastMessage in
                updatedReplyTargets.append(lastMessage?.id)
            },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 1,
            lastMessage: messages[0],
            visibleMessages: [rows[0]],
            senderGroupingMessages: [rows[0]],
            totalMessageCount: 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertTrue(coordinator.isReadyToShow)

        coordinator.handleMessageCountChange(
            oldCount: 1,
            newCount: 2,
            lastMessage: messages[1],
            visibleMessages: Array(rows.prefix(2)),
            totalMessageCount: 2,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertTrue(latestWindowRequests.isEmpty)
        XCTAssertEqual(updatedReplyTargets, [messages[1].id])
        XCTAssertTrue(anchorSteps.isEmpty)

        coordinator.handleMessageCountChange(
            oldCount: 2,
            newCount: 3,
            lastMessage: messages[2],
            visibleMessages: rows,
            totalMessageCount: 3,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }

        XCTAssertEqual(latestWindowRequests, [3, 3])
        XCTAssertEqual(updatedReplyTargets, [messages[1].id, messages[2].id])
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
    }

    func testHandleAppear_waitsForLayoutConfirmationAndRefreshesGrouping() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "Alice@Example.com",
            "alice@example.com",
            "bob@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var loadLatestWindowCount = 0
        var markConversationAsReadCount = 0
        var initializedReplyTargets: [String?] = []
        var loadResolvedDisplayNameCount = 0
        var prefetchedSenderEmailBatches: [[String]] = []
        var groupingRequests: [[String]] = []
        var sleepCalls: [UInt64] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                loadLatestWindowCount += 1
            },
            markConversationAsReadIfNeeded: {
                markConversationAsReadCount += 1
            },
            initializeReplyingTo: { lastMessage in
                initializedReplyTargets.append(lastMessage?.id)
            },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {
                loadResolvedDisplayNameCount += 1
            },
            prefetchSenderContacts: { senderEmails in
                prefetchedSenderEmailBatches.append(senderEmails)
            },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { senderEmails in
                groupingRequests.append(senderEmails)
                return Dictionary(
                    uniqueKeysWithValues: senderEmails.map { email in
                        let normalizedEmail = EmailNormalizer.normalize(email)
                        return (normalizedEmail, "group:\(normalizedEmail)")
                    }
                )
            },
            sleep: { nanoseconds in
                sleepCalls.append(nanoseconds)
            }
        )

        let geometryCheckBeforeAppear = coordinator.initialAnchorGeometryCheckID
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            loadLatestWindowCount == 1 && groupingRequests.count == 1
        }

        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertTrue(anchorSteps.isEmpty)
        XCTAssertNotEqual(
            coordinator.initialAnchorGeometryCheckID,
            geometryCheckBeforeAppear
        )

        let geometryCheckBeforeScroll = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckBeforeScroll
        }
        XCTAssertNotEqual(
            coordinator.initialAnchorGeometryCheckID,
            geometryCheckBeforeScroll
        )

        await confirmInitialBottomAnchor(coordinator)

        XCTAssertEqual(loadLatestWindowCount, 1)
        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(markConversationAsReadCount, 1)
        XCTAssertEqual(initializedReplyTargets, [messages.last?.id])
        XCTAssertEqual(loadResolvedDisplayNameCount, 1)
        XCTAssertEqual(
            prefetchedSenderEmailBatches,
            [[
                "Alice@Example.com",
                "alice@example.com",
                "bob@example.com"
            ]]
        )
        XCTAssertEqual(groupingRequests, [["Alice@Example.com", "bob@example.com"]])
        // Two paced waits: the offscreen retry's geometry recheck (sleep-paced
        // so it samples settled layout, not the first unconverged pass) and
        // the visibility confirmation.
        XCTAssertEqual(
            sleepCalls,
            [
                UInt64(UIConfig.initialScrollDelay * 1_000_000_000),
                UInt64(UIConfig.initialScrollDelay * 1_000_000_000)
            ]
        )
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                )
            ]
        )
        XCTAssertEqual(
            coordinator.senderGroupingKeysByEmail,
            [
                "alice@example.com": "group:alice@example.com",
                "bob@example.com": "group:bob@example.com"
            ]
        )
        XCTAssertEqual(
            coordinator.senderRunKey(
                for: rows[0],
                isEffectivelyOneToOneConversation: true
            ),
            "group:alice@example.com"
        )
        XCTAssertEqual(
            coordinator.senderRunKey(
                for: rows[0],
                isEffectivelyOneToOneConversation: false
            ),
            "email:alice@example.com"
        )
    }

    func testHandleAppear_defersInitialBottomAnchorUntilInitialWindowLoaded() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var loadLatestWindowCount = 0
        var markConversationAsReadCount = 0
        var initializedReplyTargets: [String?] = []
        var loadResolvedDisplayNameCount = 0
        var prefetchedSenderEmailBatches: [[String]] = []
        var groupingRequests: [[String]] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                loadLatestWindowCount += 1
            },
            markConversationAsReadIfNeeded: {
                markConversationAsReadCount += 1
            },
            initializeReplyingTo: { lastMessage in
                initializedReplyTargets.append(lastMessage?.id)
            },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {
                loadResolvedDisplayNameCount += 1
            },
            prefetchSenderContacts: { senderEmails in
                prefetchedSenderEmailBatches.append(senderEmails)
            },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { senderEmails in
                groupingRequests.append(senderEmails)
                return [:]
            },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: [],
            senderGroupingMessages: [],
            totalMessageCount: 0,
            isInitialWindowLoaded: false
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            groupingRequests.count == 1
        }

        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertTrue(anchorSteps.isEmpty)
        XCTAssertEqual(loadLatestWindowCount, 0)
        XCTAssertEqual(markConversationAsReadCount, 1)
        XCTAssertEqual(initializedReplyTargets, [messages.last?.id])
        XCTAssertEqual(loadResolvedDisplayNameCount, 1)
        XCTAssertEqual(prefetchedSenderEmailBatches, [[]])
        XCTAssertEqual(groupingRequests, [[]])

        coordinator.handleInitialWindowLoaded(
            messageCount: messages.count,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            loadLatestWindowCount == 1
        }

        XCTAssertFalse(coordinator.isReadyToShow)
        var geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertEqual(loadLatestWindowCount, 1)
        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout retry -> bottom anchor"
                )
            ]
        )

        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        await confirmInitialBottomAnchor(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)
    }

    func testPermanentlyOffscreenInitialAnchorStopsAfterBoundedRetriesAndReveals() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        for _ in 0..<2 {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false
            ) { step in
                anchorSteps.append(step)
            }
            XCTAssertFalse(coordinator.isReadyToShow)
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { _ in
            XCTFail("Exhausting initial retries must not issue a third scroll")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout retry -> bottom anchor"
                )
            ]
        )

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true
        ) { _ in
            XCTFail("Fallback reveal must not activate post-reveal following")
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { _ in
            XCTFail("Fallback reveal must make initial anchoring terminal")
        }
    }

    func testSynchronousVisibleGeometryDuringScrollPreservesConfirmationTimer() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var sleepCalls: [UInt64] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { nanoseconds in
                sleepCalls.append(nanoseconds)
            }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: true
            ) { _ in
                XCTFail("Reentrant visible geometry must not request another scroll")
            }
        }

        await waitUntil {
            sleepCalls.count == 1
                && coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true
        ) { _ in
            XCTFail("Stable visible geometry must not request another scroll")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(
            sleepCalls,
            [UInt64(UIConfig.initialScrollDelay * 1_000_000_000)]
        )
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                )
            ]
        )
    }

    func testVisiblyConfirmedRevealRetriesConsecutiveOffscreenLayoutsUntilVisible() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var sleepCalls: [UInt64] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { nanoseconds in
                sleepCalls.append(nanoseconds)
            }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)
        sleepCalls.removeAll()

        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 120
        ) { step in
            anchorSteps.append(step)
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false,
                contentMinY: 0,
                contentHeight: 120
            ) { _ in
                XCTFail("A reentrant repeated offscreen callback must not scroll again")
            }
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 160
        ) { _ in
            XCTFail("A consecutive resize should be coalesced into the pending geometry check")
        }

        // The resize swallowed during the validation window is latched, so
        // after the first corrective pair exhausts, the latch buys one more
        // pair instead of stranding the moved anchor target.
        await waitUntil {
            anchorSteps.count == 4 && sleepCalls.count == 4
        }

        XCTAssertEqual(coordinator.initialAnchorGeometryCheckID, geometryCheckID)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout retry -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout retry -> bottom anchor"
                )
            ]
        )

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -60,
            contentHeight: 160
        ) { _ in
            XCTFail("Returning onscreen must not request a scroll")
        }
        coordinator.handleUserScrollInteraction()
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -60,
            contentHeight: 200
        ) { _ in
            XCTFail("User interaction must cancel post-reveal bottom following")
        }

        XCTAssertEqual(anchorSteps.count, 4)
    }

    func testPostRevealBottomFollowDoesNotOverrideNonLayoutScroll() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 100,
            contentHeight: 140
        ) { _ in
            XCTFail("Content moving toward history must be treated as user scrolling")
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 100,
            contentHeight: 180
        ) { _ in
            XCTFail("Cancelled following must not resume after later layout growth")
        }
    }

    func testPostRevealBottomFollowRespondsToViewportShrink() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 80
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -20,
            contentHeight: 100,
            viewportHeight: 80
        ) { _ in
            XCTFail("Returning onscreen after a viewport resize must not request a scroll")
        }

        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                )
            ]
        )
    }

    func testPostRevealBottomFollowExpiresAfterGracePeriod() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 120
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -20,
            contentHeight: 120
        ) { _ in
            XCTFail("Returning onscreen must not request a scroll")
        }

        currentTime += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -20,
            contentHeight: 140
        ) { _ in
            XCTFail("Expired post-reveal following must not override later scrolling")
        }

        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                )
            ]
        )
    }

    // MARK: - A sent reply's echo (the review of PR 748)

    /// The reader is at rest at the bottom, every follow long expired, when sync replaces a
    /// reply of theirs with Gmail's copy: the swap is heard of first, and the report that then
    /// carries the copy's growth, with the anchor pushed off, is answered with one unanimated
    /// scroll to the bottom.
    ///
    /// Revert-check: deleting `armFreshPostRevealBottomFollow()` from
    /// `ChatMessagesCoordinator.handleSentReplyEchoSwap` fails this (no scroll).
    func testSentReplyEchoSwap_atRestAtTheBottomAfterTheFollowExpired_scrollsToTheBottomOnce() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleSentReplyEchoSwap(messageCount: 2, stabilizeBottomAnchor: false)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll])
    }

    /// The layout that shows the copy is published and no geometry report carrying its growth
    /// reaches the coordinator, as on CI's iOS 26.5 (the review of PR 748): the swap still
    /// scrolls the transcript to the bottom, with the scroll an arrival's count change makes
    /// once its layout is published, and its correction, from no report at all.
    ///
    /// Revert-check: without the `countScrollAwaitingArrivalRefresh` request in
    /// `ChatMessagesCoordinator.handleSentReplyEchoSwap` nothing scrolls.
    func testSentReplyEchoSwap_withNoGrowthReport_scrollsOnceTheEchosLayoutIsPublished() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let echoID = makeMessageObjectID("echo")

        coordinator.handleSentReplyEchoSwap(messageCount: 2, stabilizeBottomAnchor: false)
        // The echo is an insertion of the change, so it is handed on as one and its layout
        // published, as `VirtualScrollState` does for the swap.
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [echoID])
        coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(eventID: event.id, layoutID: UUID(), messageIDsInLatestWindow: [echoID])
        ) { anchorSteps.append($0) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(anchorSteps.map(\.animated), [true, false], "One slide and its correction: \(anchorSteps)")
        XCTAssertEqual(anchorSteps.first?.logMessage, "ChatView animated scroll -> bottom anchor")
    }

    /// The reader starts dragging between the swap and the publication of the echo's layout:
    /// the scroll the swap parked is dropped with the drag, as an arrival's is, so the layout
    /// moves no reader who has taken the transcript over (third review of PR 748).
    ///
    /// Revert-check: dropping `countScrollAwaitingArrivalRefresh = nil` from
    /// `ChatMessagesCoordinator.discardPendingArrivals` scrolls at the layout.
    func testSentReplyEchoSwap_thenADrag_scrollsNothingAtTheEchosLayout() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        let echoID = makeMessageObjectID("echo")

        coordinator.handleSentReplyEchoSwap(messageCount: 2, stabilizeBottomAnchor: false)
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [echoID])
        coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
        coordinator.handleUserScrollInteraction()
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(eventID: event.id, layoutID: UUID(), messageIDsInLatestWindow: [echoID])
        ) { _ in XCTFail("A reader who took the transcript over must not be scrolled at the echo's layout") }
        await coordinator.waitForBottomAnchorScrollCompletion()
    }

    /// A reader moved into history has the anchor off screen, and their own reply's echo must
    /// not pull them back to the bottom: no takeover is needed to say so (a trackpad, a mouse
    /// wheel and VoiceOver set none). Neither the follow nor the scroll once the echo's layout
    /// is published.
    ///
    /// Revert-check: passing `wasBottomAnchorVisible: true` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoSwap` fails this.
    func testSentReplyEchoSwap_withTheAnchorOffscreen_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 300
        ) { _ in XCTFail("A scroll into history must not be answered") }

        coordinator.handleSentReplyEchoSwap(messageCount: 2, stabilizeBottomAnchor: false)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 500
        ) { _ in XCTFail("A reader in history must not be pulled to the bottom by their reply's echo") }
        let echoID = makeMessageObjectID("echo")
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [echoID])
        coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: false)
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(eventID: event.id, layoutID: UUID(), messageIDsInLatestWindow: [echoID])
        ) { _ in XCTFail("The echo's layout must not scroll a reader in history to the bottom") }
        await coordinator.waitForBottomAnchorScrollCompletion()
    }

    /// At the end of a historical window the anchor reads as on screen too, and a follow there
    /// would chase each page that loads below the reader.
    ///
    /// Revert-check: passing `isShowingLatestWindow: true` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoSwap` fails this.
    func testSentReplyEchoSwap_atTheEndOfAHistoricalWindow_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -200,
            contentHeight: 300,
            isShowingLatestWindow: false
        ) { _ in XCTFail("A report at the window's end must not scroll") }

        coordinator.handleSentReplyEchoSwap(messageCount: 2, stabilizeBottomAnchor: false)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            isShowingLatestWindow: false
        ) { _ in XCTFail("A swap at the end of a historical window must not follow") }
    }

    // MARK: - A sent reply's echo published in its bubble (the flaky taller-echo test, 2027-01-01)

    /// The slide and its correction that answer an echo's content published in its bubble.
    private static let echoContentScroll = [
        "ChatView animated scroll -> bottom anchor",
        "ChatView stabilization scroll after content change -> bottom anchor"
    ]

    /// The swap as the view reports it, through the scroll it parks: the echo's insertion, and
    /// the window that publishes it.
    private func swapSentReplyForItsEcho(
        in coordinator: ChatMessagesCoordinator,
        scrollAction: @escaping ChatMessagesCoordinator.BottomAnchorAction
    ) {
        let echoID = makeMessageObjectID("echo")
        coordinator.handleSentReplyEchoSwap(messageCount: 2, stabilizeBottomAnchor: false)
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [echoID])
        coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(eventID: event.id, layoutID: UUID(), messageIDsInLatestWindow: [echoID]),
            scrollAction: scrollAction
        )
    }

    /// The echo's bubble publishes its content after the swap's own scroll has run, and no
    /// geometry report carries the growth, as on CI's iOS 26.5: the reader at rest at the
    /// bottom is slid to it once more, and corrected after the slide. Until this the swap's
    /// scroll was the only answer there, and it ran `UIConfig.contentChangeScrollDelay` after
    /// the swap's layout was published, whenever the bubble's load ended
    /// (`MessageBubbleViewModel.loadIfNeeded` keeps the sent text until then): the mounted
    /// test ended 484 points above the content's end in two CI runs.
    ///
    /// Revert-check: without `scrollToBottom` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoContentPublished` no scroll is made, and
    /// with `includeStabilizationStep: false` there the slide has no correction.
    func testSentReplyEchoContentPublished_afterTheSwapsScrollRan_withNoGrowthReport_slidesToTheBottomAndCorrects() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        swapSentReplyForItsEcho(in: coordinator) { anchorSteps.append($0) }
        await coordinator.waitForBottomAnchorScrollCompletion()
        let stepsOfTheSwap = anchorSteps.count
        XCTAssertGreaterThan(stepsOfTheSwap, 0, "The swap's own scroll did not run")

        // Long after: past the swap's follow too, which so answers nothing here.
        clock.now += 5
        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { anchorSteps.append($0) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            anchorSteps.dropFirst(stepsOfTheSwap).map(\.logMessage), Self.echoContentScroll,
            "The echo's content was published and the transcript was not taken to its end: \(anchorSteps)"
        )
    }

    /// The state the mounted test was in when the first build of this fix left it 484 points
    /// short (iOS 27.3 simulator, 2027-01-01): the scroll view still calls a slide under way,
    /// as it does from a slide over no distance until its next scroll, and the echo is an
    /// arrival no geometry report has confirmed, whose slide the swap's scroll started. An
    /// arrival's scroll leaves its slide to the one under way and holds its correction until
    /// that ends, so sent as one, the publication's scroll was never made.
    ///
    /// Revert-check: with `scheduleCountChangeScroll` in place of `scrollToBottom` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoContentPublished` no step is made.
    func testSentReplyEchoContentPublished_whileTheScrollViewStillCallsTheSwapsSlideUnderWay_scrollsAllTheSame() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        // The reply's own slide, over no distance, which the scroll view never reports over.
        coordinator.handleProgrammaticScrollPhaseChange(isAnimating: true) { anchorSteps.append($0) }

        swapSentReplyForItsEcho(in: coordinator) { anchorSteps.append($0) }
        await coordinator.waitForBottomAnchorScrollCompletion()
        XCTAssertEqual(
            anchorSteps.map(\.animated), [true],
            "The swap's slide is made and its correction held until the slide is reported over"
        )

        clock.now += 5
        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { anchorSteps.append($0) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            anchorSteps.dropFirst().map(\.logMessage), Self.echoContentScroll,
            "A slide the scroll view still calls under way swallowed the publication's scroll: \(anchorSteps)"
        )
    }

    /// Where a geometry report does carry the copy's growth it comes between the publication
    /// and its slide (iOS 27.3 simulator, 2027-01-01: 4 ms after the one, 55 ms before the
    /// other), with the anchor pushed off screen by the copy itself and no reader having
    /// moved. The slide is made all the same: the swap's terms are the publication's, read
    /// before the copy was laid out. The swap's follow has expired here, so the report is
    /// answered by nothing else.
    ///
    /// Revert-check: with `isCurrent` in `handleSentReplyEchoContentPublished`'s
    /// `scrollToBottom` also asking `isTrackedBottomAnchorVisible` when a step is due, no
    /// step is made.
    func testSentReplyEchoContentPublished_thenItsGrowthIsReportedBeforeTheSlide_scrollsAllTheSame() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        swapSentReplyForItsEcho(in: coordinator) { anchorSteps.append($0) }
        await coordinator.waitForBottomAnchorScrollCompletion()
        let stepsOfTheSwap = anchorSteps.count

        clock.now += 5
        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { anchorSteps.append($0) }
        // The copy laid out 200 points taller with the offset where it was.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500
        ) { anchorSteps.append($0) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            anchorSteps.dropFirst(stepsOfTheSwap).map(\.logMessage), Self.echoContentScroll,
            "The copy's own growth, reported before the slide, ended the slide: \(anchorSteps)"
        )
    }

    /// The echo's content is published while the swap's scroll still waits out its delay: the
    /// two are one slide, made after the content, not two slides one over the other.
    ///
    /// Revert-check: giving `handleSentReplyEchoContentPublished`'s scroll a task key of its
    /// own (not `scrollToBottom`'s) makes two animated scrolls.
    func testSentReplyEchoContentPublished_whileTheSwapsScrollWaits_makesOneSlide() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        swapSentReplyForItsEcho(in: coordinator) { anchorSteps.append($0) }
        // In the same turn, so before the swap's scroll has slept its delay.
        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { anchorSteps.append($0) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            anchorSteps.map(\.logMessage), Self.echoContentScroll,
            "One slide for the swap and its content: \(anchorSteps)"
        )
    }

    /// The reader starts dragging between the swap and the echo's content: the publication
    /// moves no reader who has taken the transcript over.
    ///
    /// Revert-check: passing `isUserScrollTakeoverActive: false` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoContentPublished` scrolls.
    func testSentReplyEchoContentPublished_afterADrag_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)

        coordinator.handleSentReplyEchoSwap(messageCount: 2, stabilizeBottomAnchor: false)
        coordinator.handleUserScrollInteraction()
        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { _ in
            XCTFail("A reader who took the transcript over must not be scrolled when the echo's content is published")
        }
        await coordinator.waitForBottomAnchorScrollCompletion()
    }

    /// The reader takes the transcript over after the publication and before its scroll has
    /// waited out its delay, by a drag or by a trackpad, a mouse wheel or an interactive
    /// dismissal, which begin a scroll phase and set no takeover: neither step is made.
    ///
    /// Revert-check: without `isCurrent` in `handleSentReplyEchoContentPublished`'s
    /// `scrollToBottom` the phase's case scrolls; the drag's is
    /// `handleUserScrollInteraction`'s cancel of the task.
    func testSentReplyEchoContentPublished_thenTheReaderTakesOverBeforeItsScroll_scrollsNothing() async throws {
        for takeOver in [
            { (coordinator: ChatMessagesCoordinator) in coordinator.handleUserScrollInteraction() },
            { (coordinator: ChatMessagesCoordinator) in coordinator.handleUserScrollPhaseBegan() }
        ] {
            let clock = TextSizeTestClock()
            let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)

            coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { _ in
                XCTFail("A reader who took the transcript over must not be scrolled by an echo published before")
            }
            takeOver(coordinator)
            await coordinator.waitForBottomAnchorScrollCompletion()
        }
    }

    /// A reader moved into history, by a trackpad, a mouse wheel or VoiceOver, which set no
    /// takeover: their own reply's echo must not pull them back to the bottom when its bubble
    /// publishes it.
    ///
    /// Revert-check: passing `wasBottomAnchorVisible: true` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoContentPublished` scrolls.
    func testSentReplyEchoContentPublished_withTheAnchorOffscreen_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleSentReplyEchoSwap(messageCount: 2, stabilizeBottomAnchor: false)
        // After the swap: the reader was at the bottom when it was heard, and has moved since.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 300
        ) { _ in XCTFail("A scroll into history must not be answered") }

        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { _ in
            XCTFail("A reader in history must not be pulled to the bottom by their reply's echo")
        }
        await coordinator.waitForBottomAnchorScrollCompletion()
    }

    /// At the end of a historical window the anchor reads as on screen too, and the bottom
    /// there is not the chat's.
    ///
    /// Revert-check: passing `isShowingLatestWindow: true` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoContentPublished` scrolls.
    func testSentReplyEchoContentPublished_atTheEndOfAHistoricalWindow_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -200,
            contentHeight: 300,
            isShowingLatestWindow: false
        ) { _ in XCTFail("A report at the window's end must not scroll") }

        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { _ in
            XCTFail("An echo published at the end of a historical window must not scroll")
        }
        await coordinator.waitForBottomAnchorScrollCompletion()
    }

    // MARK: - The echo's scroll in the place of one that waits (review of PR 777, 2027-01-01)

    /// An arrival's count change with the reader at the bottom. With no layout of its own
    /// published yet its scroll loads the latest window before it slides; after
    /// `publishArrival` the window is published and it loads none; and where its insertion
    /// has been heard of and its layout not yet published, it is parked and nothing is
    /// scheduled (`parkAScrollForACountThatCameFirst`).
    private func countRises(
        to count: Int,
        in coordinator: ChatMessagesCoordinator,
        scrollAction: @escaping ChatMessagesCoordinator.BottomAnchorAction
    ) {
        coordinator.handleMessageCountChange(
            oldCount: count - 1, newCount: count, lastMessage: nil, visibleMessages: [],
            totalMessageCount: count, stabilizeBottomAnchor: false, isInitialWindowLoaded: true,
            isShowingLatestWindow: true, isBottomAnchorVisible: true, scrollAction: scrollAction
        )
    }

    /// An arrival laid out at the bottom that no geometry report has confirmed there yet.
    private func publishArrival(_ name: String, in coordinator: ChatMessagesCoordinator) {
        let arrivalID = makeMessageObjectID(name)
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(eventID: event.id, layoutID: UUID(), messageIDsInLatestWindow: [arrivalID])
        )
    }

    /// An arrival whose count comes before its layout: its scroll is parked for that layout,
    /// which closes the gate of a scroll still waiting (`countScrollRevision`) and leaves that
    /// scroll's task under the key.
    private func parkAScrollForACountThatCameFirst(
        _ name: String,
        count: Int,
        in coordinator: ChatMessagesCoordinator
    ) -> (eventID: UUID, messageID: NSManagedObjectID) {
        let messageID = makeMessageObjectID(name)
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [messageID])
        coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
        countRises(to: count, in: coordinator) { _ in
            XCTFail("A count that came before its layout scrolls when the layout is published")
        }
        return (event.id, messageID)
    }

    /// The echo's content is published while an arrival's scroll is inside a load of the
    /// latest window (the one before its steps with its gate open, that one or the one before
    /// its slide with its gate closed by a count that came before its layout), or before that
    /// scroll has started, once or twice. The scrolls `scrollToBottom`
    /// schedules run under one task key, so the publication's takes the arrival's place, and
    /// the load cancelled under the arrival's scroll publishes nothing
    /// (`VirtualScrollState.loadLatestWindow`; the loader here does the same). As first
    /// written the publication's scroll loaded no window, so it slid to the end of the old one
    /// and the message the count rose for stayed unpublished. It loads the window as the
    /// scroll it replaces would have: before its slide, and for the count that scroll asked
    /// with, which the guarded load answers where it would not the transcript's own.
    ///
    /// Revert-check: with `reloadLatestWindow: false` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoContentPublished`'s `scrollToBottom` no
    /// window is loaded, and with `knownTotalCount: messageCount` there it is loaded for 2.
    /// In its `takesOverWindowLoad`, without `replaced.windowLoad.isInFlight` the loads with
    /// the gate closed are lost, and without `replaced.isCurrent()` the one before the scroll
    /// starts. Without `windowLoad.isInFlight = true` in `scheduleBottomAnchor`, before the
    /// load ahead of the steps or before a step's, the one with the gate closed inside that
    /// load is lost.
    func testSentReplyEchoContentPublished_overAnArrivalsScrollThatLoadsTheWindow_loadsItBeforeItsSlide() async throws {
        enum Moment: CaseIterable {
            case insideTheLoad, insideTheLoadWithItsGateClosed
            case insideTheLoadBeforeItsSlideWithItsGateClosed
            case beforeTheScrollStarts, twiceBeforeTheScrollStarts
        }
        for moment in Moment.allCases {
            let clock = TextSizeTestClock()
            var events: [String] = []
            var publishDuringLoad: (() -> Void)?
            var loadsToLetPassFirst = 0
            let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(
                clock: clock,
                loadLatestWindowIfNeeded: { knownTotalCount in
                    if let publish = publishDuringLoad {
                        if loadsToLetPassFirst > 0 {
                            loadsToLetPassFirst -= 1
                        } else {
                            publishDuringLoad = nil
                            publish()
                        }
                    }
                    // As the window's own load: one cancelled under its scroll publishes nothing.
                    guard !Task.isCancelled else { return }
                    let count = knownTotalCount.map { "\($0)" } ?? "no count"
                    events.append("window loaded for \(count)")
                }
            )
            // The reveal's own load.
            events.removeAll()
            let publishEcho = {
                coordinator.handleSentReplyEchoContentPublished(messageCount: 2) {
                    events.append($0.animated ? "slide" : "correction")
                }
            }
            switch moment {
            case .insideTheLoad:
                publishDuringLoad = publishEcho
            case .insideTheLoadWithItsGateClosed:
                publishDuringLoad = {
                    _ = self.parkAScrollForACountThatCameFirst("second", count: 4, in: coordinator)
                    publishEcho()
                }
            case .insideTheLoadBeforeItsSlideWithItsGateClosed:
                // The arrival's scroll has loaded the window once, before its steps.
                loadsToLetPassFirst = 1
                publishDuringLoad = {
                    XCTAssertEqual(events, ["window loaded for 3"], "The arrival's scroll loads before its steps")
                    events.removeAll()
                    _ = self.parkAScrollForACountThatCameFirst("second", count: 4, in: coordinator)
                    publishEcho()
                }
            case .beforeTheScrollStarts, .twiceBeforeTheScrollStarts:
                break
            }

            countRises(to: 3, in: coordinator) { _ in
                XCTFail("The arrival's scroll was replaced before its slide (\(moment))")
            }
            switch moment {
            case .insideTheLoad, .insideTheLoadWithItsGateClosed, .insideTheLoadBeforeItsSlideWithItsGateClosed:
                break
            case .beforeTheScrollStarts:
                publishEcho()
            case .twiceBeforeTheScrollStarts:
                publishEcho()
                publishEcho()
            }
            // The arrival's scroll, then the one that took its place inside its load.
            await coordinator.waitForBottomAnchorScrollCompletion()
            await coordinator.waitForBottomAnchorScrollCompletion()

            XCTAssertEqual(
                events.filter { !$0.hasPrefix("window") }, ["slide", "correction"],
                "One slide and its correction (\(moment)): \(events)"
            )
            XCTAssertEqual(
                events.first, "window loaded for 3",
                "The window the arrival's scroll was to load was not loaded before the slide (\(moment)): \(events)"
            )
        }
    }

    /// An arrival's scroll that loads the window is outside a load (asleep before its slide,
    /// or at its slide, after the load before it) when a second arrival's count closes its
    /// gate: it would find the gate closed and ask for nothing more, and the second arrival's
    /// merge reloads the window itself. The publication's scroll in its place loads none
    /// either. A load started there takes the place of the merge's own, and a drag then
    /// cancels it with nothing published (the review of this fix, read and not reproduced).
    ///
    /// Revert-check: with `takesOverWindowLoad` true for every scroll that loads the window
    /// in `ChatMessagesCoordinator.handleSentReplyEchoContentPublished` (no
    /// `replaced.isCurrent() || replaced.windowLoad.isInFlight`) the window is loaded three
    /// times more at either moment. Without `windowLoad.isInFlight = false` in
    /// `scheduleBottomAnchor` it is too: after the load ahead of the steps, in the sleep, and
    /// after a step's load, at the slide.
    ///
    /// HONEST SCOPE: this passes on the scroll as first written, which loaded no window
    /// anywhere. It pins the limit of the load taken over.
    func testSentReplyEchoContentPublished_overAnArrivalsScrollWhoseGateClosedOutsideALoad_loadsNoWindow() async throws {
        enum Moment: CaseIterable {
            case inItsSleepBeforeItsSlide, atItsSlide
        }
        for moment in Moment.allCases {
            let clock = TextSizeTestClock()
            var loadRequests: [Int?] = []
            var steps: [Bool] = []
            var duringTheArrivalsSleep: (() -> Void)?
            let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(
                clock: clock,
                loadLatestWindowIfNeeded: { loadRequests.append($0) },
                sleep: { _ in
                    if let act = duringTheArrivalsSleep {
                        duringTheArrivalsSleep = nil
                        act()
                    }
                }
            )
            loadRequests.removeAll()
            var loadsBeforeThePublication: Int?
            let closeTheGateAndPublish = {
                _ = self.parkAScrollForACountThatCameFirst("second", count: 4, in: coordinator)
                loadsBeforeThePublication = loadRequests.count
                coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { steps.append($0.animated) }
            }

            switch moment {
            case .inItsSleepBeforeItsSlide:
                duringTheArrivalsSleep = closeTheGateAndPublish
                countRises(to: 3, in: coordinator) { _ in
                    XCTFail("The arrival's scroll was replaced before its slide")
                }
            case .atItsSlide:
                // Its only step: a count with no layout published and no composer to settle
                // for has no correction.
                countRises(to: 3, in: coordinator) { _ in
                    closeTheGateAndPublish()
                }
            }
            // The arrival's scroll, then the one that took its place.
            await coordinator.waitForBottomAnchorScrollCompletion()
            await coordinator.waitForBottomAnchorScrollCompletion()

            XCTAssertEqual(steps, [true, false], "One slide and its correction (\(moment))")
            XCTAssertEqual(
                loadsBeforeThePublication, moment == .atItsSlide ? 2 : 1,
                "The arrival's scroll loads the window before its steps and before its slide (\(moment))"
            )
            XCTAssertEqual(
                loadRequests.count, loadsBeforeThePublication,
                "A window was loaded in the place of a scroll that would have loaded none (\(moment)): \(loadRequests)"
            )
        }
    }

    /// The keyboard's scroll and the field's load the latest window too, with no count, and
    /// the publication's scroll in their place loads it as they would have.
    ///
    /// Revert-check: with `reloadLatestWindow: false` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoContentPublished`'s `scrollToBottom` no
    /// window is loaded.
    func testSentReplyEchoContentPublished_overTheKeyboardsOrTheFieldsWaitingScroll_loadsTheWindowBeforeItsSlide() async throws {
        let waitingScrolls: [(name: String, schedule: (ChatMessagesCoordinator) -> Void)] = [
            ("keyboard", { coordinator in
                coordinator.handleKeyboardHeightChange(
                    oldHeight: 0, newHeight: 300, messageCount: 2, isInitialWindowLoaded: true
                ) { _ in XCTFail("The keyboard's scroll was replaced before its slide") }
            }),
            ("field", { coordinator in
                coordinator.handleTextFieldFocusChange(
                    isFocused: false, messageCount: 2, isInitialWindowLoaded: true
                ) { _ in XCTFail("The field's scroll was replaced before its slide") }
            })
        ]
        for waitingScroll in waitingScrolls {
            let clock = TextSizeTestClock()
            var events: [String] = []
            let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(
                clock: clock,
                loadLatestWindowIfNeeded: { knownTotalCount in
                    guard !Task.isCancelled else { return }
                    let count = knownTotalCount.map { "\($0)" } ?? "no count"
                    events.append("window loaded for \(count)")
                }
            )
            events.removeAll()

            waitingScroll.schedule(coordinator)
            coordinator.handleSentReplyEchoContentPublished(messageCount: 2) {
                events.append($0.animated ? "slide" : "correction")
            }
            await coordinator.waitForBottomAnchorScrollCompletion()

            XCTAssertEqual(
                events.filter { !$0.hasPrefix("window") }, ["slide", "correction"],
                "One slide and its correction (\(waitingScroll.name)): \(events)"
            )
            XCTAssertEqual(
                events.first, "window loaded for no count",
                "The window the \(waitingScroll.name)'s scroll was to load was not loaded before the slide: \(events)"
            )
        }
    }

    /// Where no scroll that loads the window waits, the publication's scroll loads none:
    /// with nothing under the key, over the scroll its own swap parked, whose window is
    /// published, over an arrival's whose layout is, and after an arrival's scroll that
    /// loaded the window has ended. A load started there could only take the place of the
    /// merge's own (`testArrivalScrollUsesThePublishedLatestWindowInEitherCallbackOrder`).
    ///
    /// Revert-check: with `reloadLatestWindow: true` in
    /// `ChatMessagesCoordinator.handleSentReplyEchoContentPublished`'s `scrollToBottom` a
    /// window is loaded in every case; with `taskManager.hasTask(TaskKey.bottomAnchor)` for
    /// its `takesOverWindowLoad`, over the swap's scroll and over the arrival's (the second
    /// and third); and with `waitingBottomScroll` believing its record whatever task holds
    /// the key (no `taskManager.task(for:)` there), in the last.
    ///
    /// HONEST SCOPE: this passes on the scroll as first written, which loaded no window
    /// anywhere. It pins the fix's own limit.
    func testSentReplyEchoContentPublished_whereNoWaitingScrollLoadsTheWindow_loadsNone() async throws {
        enum Waiting: CaseIterable {
            case nothing, theSwapsOwnScroll, anArrivalsScrollWithItsLayoutPublished
            case nothingAfterAnArrivalsScrollThatLoadedTheWindow
        }
        for waiting in Waiting.allCases {
            let clock = TextSizeTestClock()
            var loadRequests: [Int?] = []
            var steps: [Bool] = []
            let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(
                clock: clock,
                loadLatestWindowIfNeeded: { loadRequests.append($0) }
            )
            loadRequests.removeAll()

            switch waiting {
            case .nothing:
                break
            case .theSwapsOwnScroll:
                swapSentReplyForItsEcho(in: coordinator) { _ in
                    XCTFail("The swap's scroll was replaced before its slide")
                }
            case .anArrivalsScrollWithItsLayoutPublished:
                publishArrival("arrival", in: coordinator)
                countRises(to: 3, in: coordinator) { _ in
                    XCTFail("The arrival's scroll was replaced before its slide")
                }
            case .nothingAfterAnArrivalsScrollThatLoadedTheWindow:
                countRises(to: 3, in: coordinator) { _ in }
                await coordinator.waitForBottomAnchorScrollCompletion()
                XCTAssertEqual(loadRequests.first, .some(3), "The arrival's scroll loaded the window")
                loadRequests.removeAll()
            }
            coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { steps.append($0.animated) }
            await coordinator.waitForBottomAnchorScrollCompletion()

            XCTAssertEqual(steps, [true, false], "One slide and its correction (\(waiting))")
            XCTAssertTrue(loadRequests.isEmpty, "A window was loaded that no scroll was to load (\(waiting)): \(loadRequests)")
        }
    }

    /// The publication's scroll takes the place of an arrival's before its slide, for an
    /// arrival laid out and not yet confirmed at the bottom, and a second copy's scroll the
    /// place of the first's. That slide would have been recorded as the arrival's own
    /// (`arrivalSlideSettlesAt`), so that an arrival published during it shares its landing
    /// and starts no second animation, which near the end of the first can scroll back toward
    /// history. The publication's slide is recorded in its stead.
    ///
    /// Revert-check: with `recordSlide: nil` in `scheduleCountChangeScroll`'s
    /// `scrollToBottom`, or without `recordReplacedScrollsSlide?()` in
    /// `handleSentReplyEchoContentPublished`'s step, the later arrival slides again; with
    /// `recordSlide: nil` in that function's `scrollToBottom`, after two publications.
    func testSentReplyEchoContentPublished_overAnArrivalsWaitingScroll_itsSlideIsSharedByAnArrivalPublishedDuringIt() async throws {
        for publications in [1, 2] {
            let clock = TextSizeTestClock()
            let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
            var echoSteps: [Bool] = []
            var laterArrivalSteps: [Bool] = []

            publishArrival("first", in: coordinator)
            countRises(to: 3, in: coordinator) { _ in
                XCTFail("The arrival's scroll was replaced before its slide")
            }
            for _ in 0..<publications {
                coordinator.handleSentReplyEchoContentPublished(messageCount: 3) { echoSteps.append($0.animated) }
            }
            await coordinator.waitForBottomAnchorScrollCompletion()
            XCTAssertEqual(echoSteps, [true, false], "One slide and its correction after \(publications) publications")

            // The clock has not moved: the slide is still in flight.
            publishArrival("second", in: coordinator)
            countRises(to: 4, in: coordinator) { laterArrivalSteps.append($0.animated) }
            await coordinator.waitForBottomAnchorScrollCompletion()

            XCTAssertEqual(
                laterArrivalSteps, [false],
                "An arrival published during the slide started a second one over it (\(publications) publications)"
            )
        }
    }

    /// The slide made in an arrival's scroll's place is not recorded again at the correction
    /// a slide's length later: an arrival published after the correction finds the slide over
    /// and makes its own.
    ///
    /// Revert-check: without `if step.animated` around `recordReplacedScrollsSlide?()` in
    /// `handleSentReplyEchoContentPublished`'s step the later arrival makes no slide.
    ///
    /// HONEST SCOPE: this passes on the scroll as first written, which recorded nothing. It
    /// pins that the record is made at the slide only; that it is made there is
    /// `..._itsSlideIsSharedByAnArrivalPublishedDuringIt`'s.
    func testSentReplyEchoContentPublished_overAnArrivalsWaitingScroll_doesNotRecordItsCorrection() async throws {
        let clock = TextSizeTestClock()
        var timePassesInSleeps = false
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(
            clock: clock,
            sleep: { nanoseconds in
                if timePassesInSleeps { clock.now += TimeInterval(nanoseconds) / 1_000_000_000 }
            }
        )
        timePassesInSleeps = true
        var echoSteps: [Bool] = []
        var laterArrivalSteps: [Bool] = []

        publishArrival("first", in: coordinator)
        countRises(to: 3, in: coordinator) { _ in
            XCTFail("The arrival's scroll was replaced before its slide")
        }
        coordinator.handleSentReplyEchoContentPublished(messageCount: 3) { echoSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()
        XCTAssertEqual(echoSteps, [true, false])

        // The correction came a slide's length after the slide, so the slide is just over.
        clock.now += 0.01
        publishArrival("second", in: coordinator)
        countRises(to: 4, in: coordinator) { laterArrivalSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            laterArrivalSteps, [true, false],
            "An arrival published after the slide was over was left to it"
        )
    }

    /// The arrival's scroll whose place is taken was itself leaving its slide to one under
    /// way (`sharesArrivalSlide`). The slide made in its place is a slide of its own, half a
    /// slide's length after the first, and is recorded: an arrival published after the first
    /// slide was to settle and before this one has shares it.
    ///
    /// Revert-check: with nil for `recordSlideOwed` in `scheduleCountChangeScroll` where
    /// `sharesArrivalSlide` holds, the third arrival slides again.
    func testSentReplyEchoContentPublished_overAnArrivalsScrollThatSharedASlide_recordsItsOwnSlide() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var firstArrivalSteps: [Bool] = []
        var echoSteps: [Bool] = []
        var thirdArrivalSteps: [Bool] = []

        publishArrival("first", in: coordinator)
        countRises(to: 3, in: coordinator) { firstArrivalSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()
        XCTAssertEqual(firstArrivalSteps, [true, false], "The first arrival's own slide, which it records")

        // Half way through the first arrival's slide.
        clock.now += UIConfig.scrollAnimationDuration * 0.5
        publishArrival("second", in: coordinator)
        countRises(to: 4, in: coordinator) { _ in
            XCTFail("The second arrival's scroll was replaced before its step")
        }
        coordinator.handleSentReplyEchoContentPublished(messageCount: 4) { echoSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()
        XCTAssertEqual(echoSteps, [true, false])

        // Past the first slide's end, and inside the one made in the second arrival's place.
        clock.now += UIConfig.scrollAnimationDuration * 0.75
        publishArrival("third", in: coordinator)
        countRises(to: 5, in: coordinator) { thirdArrivalSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            thirdArrivalSteps, [false],
            "An arrival published during the slide made in a sharing scroll's place started another over it"
        )
    }

    /// The arrival's scroll whose place is taken has closed its gate: a second arrival's
    /// count came before its layout. It would have made no slide, but the first arrival still
    /// waits at the bottom to be confirmed there, so the slide made in its place is recorded
    /// all the same, and the second arrival, laid out during it, shares it.
    ///
    /// Revert-check: with `recordReplacedScrollsSlide` in
    /// `handleSentReplyEchoContentPublished` taken only where `replaced?.isCurrent()` holds,
    /// the second arrival slides again.
    func testSentReplyEchoContentPublished_overAnArrivalsScrollWhoseGateClosed_stillRecordsItsSlide() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var echoSteps: [Bool] = []
        var secondArrivalSteps: [Bool] = []

        publishArrival("first", in: coordinator)
        countRises(to: 3, in: coordinator) { _ in
            XCTFail("The arrival's scroll was replaced before its slide")
        }
        let second = parkAScrollForACountThatCameFirst("second", count: 4, in: coordinator)
        coordinator.handleSentReplyEchoContentPublished(messageCount: 3) { echoSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()
        XCTAssertEqual(echoSteps, [true, false])

        // The second arrival's layout is published with the clock where it was.
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(eventID: second.eventID, layoutID: UUID(), messageIDsInLatestWindow: [second.messageID])
        ) { secondArrivalSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            secondArrivalSteps, [false],
            "An arrival laid out during the slide started a second one over it"
        )
    }

    /// The publication's scroll takes the place of the scroll its own swap parked, before
    /// that one's slide, and records no arrival's slide: the PR's fast path, as it was. A
    /// slide over no distance, which that one is where the copy is the reply's size, can
    /// leave the scroll view calling a slide under way until its next scroll, and a recorded
    /// slide the scroll view calls under way drops every later arrival's slide
    /// (`sharesArrivalSlide`).
    ///
    /// Revert-check: with `recordArrivalSlide` for `recordSlideOwed` in
    /// `scheduleCountChangeScroll` whatever `request.isSentReplyEchoSwaps` says, the later
    /// arrival's slide is not made.
    ///
    /// HONEST SCOPE: this passes on the scroll as first written, which recorded nothing. It
    /// pins what the fix must not take over.
    func testSentReplyEchoContentPublished_overItsOwnSwapsWaitingScroll_leavesALaterArrivalItsSlide() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var echoSteps: [Bool] = []
        var laterArrivalSteps: [Bool] = []

        swapSentReplyForItsEcho(in: coordinator) { _ in
            XCTFail("The swap's scroll was replaced before its slide")
        }
        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { echoSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()
        XCTAssertEqual(echoSteps, [true, false])
        // The slide was over no distance, and the scroll view goes on calling it under way.
        coordinator.handleProgrammaticScrollPhaseChange(isAnimating: true) { _ in
            XCTFail("A slide under way lands nothing")
        }

        clock.now += 5
        publishArrival("later", in: coordinator)
        countRises(to: 3, in: coordinator) { laterArrivalSteps.append($0.animated) }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            laterArrivalSteps, [true],
            "The arrival's slide is made, and its correction held for the end of the slide under way"
        )
    }

    /// The publication's scroll takes the place of a send's before its slide: another reply
    /// sent while the first one's copy loads, whose copy is published once or twice. The
    /// send's slide is what admission waits out before it decides on its correction
    /// (`postSendAnimatedScrollSettlesAt`), so that it does not snap over a slide whose anchor
    /// reads off screen until it lands. The publication's slide is recorded in its stead. A
    /// send's scroll loads no window, and neither does the one in its place.
    ///
    /// Revert-check: with `recordSlide: nil` in `handleReplyOptimisticMessagePersisted`'s
    /// `scrollToBottom`, or without `recordReplacedScrollsSlide?()` in
    /// `handleSentReplyEchoContentPublished`'s step, admission does not wait and the second
    /// sleep is missing; with `recordSlide: nil` in that function's `scrollToBottom`, after
    /// two publications.
    func testSentReplyEchoContentPublished_overASendsWaitingScroll_admissionStillWaitsOutTheSlide() async throws {
        for publications in [1, 2] {
            let (_, messages) = try makeConversationWithMessages(senderEmails: [
                "first@example.com",
                "second@example.com"
            ])
            let rows = messages.map { ChatMessageRowModelMapper.map($0) }
            var sleeps: [UInt64] = []
            var loadRequests: [Int?] = []
            var publishDuringSleep: (() -> Void)?
            let coordinator = makeUnreadCoordinator(
                markConversationAsReadIfNeeded: {},
                markUnreadInboxMessagesAsReadIfNeeded: { _ in },
                loadLatestWindowIfNeeded: { loadRequests.append($0) },
                sleep: { nanoseconds in
                    sleeps.append(nanoseconds)
                    if let publish = publishDuringSleep {
                        publishDuringSleep = nil
                        publish()
                    }
                },
                now: { 1_000 },
                isMessagePublished: { _ in true }
            )
            var sendSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
            var echoSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
            var admissionSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

            coordinator.handleAppear(
                messageCount: messages.count,
                lastMessage: messages.last,
                visibleMessages: rows,
                senderGroupingMessages: rows,
                totalMessageCount: messages.count,
                isInitialWindowLoaded: true
            ) { _ in }
            await confirmInitialBottomAnchor(coordinator)
            loadRequests.removeAll()

            let targetMessageID = messages.last!.objectID
            let anchorIntent = coordinator.beginLocalReplySend()
            // The send's scroll sleeps one frame before its slide, and the copy is published then.
            publishDuringSleep = {
                for _ in 0..<publications {
                    coordinator.handleSentReplyEchoContentPublished(messageCount: messages.count) {
                        echoSteps.append($0)
                    }
                }
            }
            coordinator.handleReplyOptimisticMessagePersisted(
                targetMessageID: targetMessageID,
                anchorIntent: anchorIntent,
                messageCount: messages.count,
                totalMessageCount: messages.count,
                isInitialWindowLoaded: true
            ) { step in
                sendSteps.append(step)
            }
            await waitUntil { echoSteps.count == 2 }
            XCTAssertTrue(sendSteps.isEmpty, "The send's scroll was replaced before its slide: \(sendSteps)")
            XCTAssertEqual(echoSteps.map(\.logMessage), Self.echoContentScroll)
            XCTAssertTrue(loadRequests.isEmpty, "A send's scroll loads no window: \(loadRequests)")
            reportBottomAnchorOffscreenWithoutGrowth(coordinator)
            sleeps.removeAll()

            // The fake clock has not advanced: the 0.2s slide is still in flight.
            coordinator.handleReplySendAdmitted(
                targetMessageID: targetMessageID,
                anchorIntent: anchorIntent,
                messageCount: messages.count,
                totalMessageCount: messages.count,
                isInitialWindowLoaded: true
            ) { step in
                admissionSteps.append(step)
            }
            await waitUntil { admissionSteps.count == 1 }

            let slideNanoseconds = UInt64(UIConfig.scrollAnimationDuration * 1_000_000_000)
            let admissionDelayNanoseconds = UInt64(
                max(UIConfig.initialScrollDelay, UIConfig.scrollAnimationDuration) * 1_000_000_000
            )
            XCTAssertEqual(
                sleeps, [admissionDelayNanoseconds, slideNanoseconds],
                "Admission did not wait out the slide made in the send's place (\(publications) publications)"
            )
            XCTAssertEqual(admissionSteps.last?.logMessage, "ChatView reply-admission stabilization -> bottom anchor")
        }
    }

    /// The publication's scroll keeps its own gate in another's place (`countScrollRevision`),
    /// also where that one had none (the field's here): a reader who takes the transcript
    /// over before it starts is neither scrolled nor has the latest window loaded under them,
    /// which would take a reader in history to the newest messages.
    ///
    /// Revert-check: without `isCurrent` in `handleSentReplyEchoContentPublished`'s
    /// `scrollToBottom` the window is loaded and the transcript scrolled.
    ///
    /// HONEST SCOPE: this passes on the scroll as first written, which had the gate and
    /// loaded no window. It pins that the load taken over stays behind the gate.
    func testSentReplyEchoContentPublished_overTheFieldsWaitingScroll_thenTheReaderTakesOver_loadsAndScrollsNothing() async throws {
        let clock = TextSizeTestClock()
        var loadRequests: [Int?] = []
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(
            clock: clock,
            loadLatestWindowIfNeeded: { loadRequests.append($0) }
        )
        loadRequests.removeAll()

        coordinator.handleTextFieldFocusChange(
            isFocused: false, messageCount: 2, isInitialWindowLoaded: true
        ) { _ in XCTFail("The field's scroll was replaced before its slide") }
        coordinator.handleSentReplyEchoContentPublished(messageCount: 2) { _ in
            XCTFail("A reader who took the transcript over must not be scrolled by an echo published before")
        }
        // A trackpad, a mouse wheel or an interactive dismissal: it does not cancel the
        // scroll's task, as a drag does (`handleUserScrollInteraction`).
        coordinator.handleUserScrollPhaseBegan()
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertTrue(loadRequests.isEmpty, "The latest window was loaded under a reader who took over: \(loadRequests)")
    }

    // MARK: - Text size (architecture review 2026-11, gap-accessibility-architecture#4)

    /// The reader is at rest at the bottom, the reveal's follow long expired, and changes the text
    /// size: the first report under the new size carries the growth with the anchor pushed off,
    /// and the follow that change arms answers it with one unanimated scroll to the bottom.
    ///
    /// Revert-check: deleting `armFreshPostRevealBottomFollow()` from
    /// `ChatMessagesCoordinator.armBottomFollowForTextSizeChangeIfDue` fails this (no scroll).
    func testTextSizeChange_atRestAtTheBottomAfterTheFollowExpired_scrollsToTheBottomOnce() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            textSize: .accessibility2
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll])
    }

    /// The same growth under an unchanged text size goes unanswered: an expired follow stays deaf
    /// to ordinary growth, and only a change of size arms a new one.
    ///
    /// Revert-check: setting `isFirstReportUnderNewTextSize` to `true` for every report in
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` fails this.
    func testGrowthUnderTheSameTextSize_afterTheFollowExpired_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            textSize: .large
        ) { _ in
            XCTFail("Growth with no change of text size must not revive an expired follow")
        }
    }

    /// The follow a change of size arms is an ordinary bounded one: it answers later growth (the
    /// composer's, a row the lazy stack measures again) within its grace, and nothing after it.
    ///
    /// Revert-check: lengthening the grace in `ChatMessagesCoordinator.armFreshPostRevealBottomFollow`
    /// (`postRevealBottomFollowGracePeriod` replaced by `maximumPostRevealBottomFollowLifetime`)
    /// fails the last assertion.
    func testTextSizeChange_armsABoundedFollow_thatAnswersLaterGrowthOnlyWithinItsGrace() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            textSize: .accessibility2
        ) { anchorSteps.append($0) }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -400,
            contentHeight: 500,
            textSize: .accessibility2
        ) { _ in XCTFail("The scroll landing at the bottom must not scroll again") }

        clock.now += 1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -400,
            contentHeight: 560,
            textSize: .accessibility2
        ) { anchorSteps.append($0) }
        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll, Self.postRevealLayoutScroll])
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -460,
            contentHeight: 560,
            textSize: .accessibility2
        ) { _ in XCTFail("The scroll landing at the bottom must not scroll again") }

        clock.now += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -460,
            contentHeight: 620,
            textSize: .accessibility2
        ) { anchorSteps.append($0) }
        XCTAssertEqual(anchorSteps.count, 2, "The follow must expire like any other: \(anchorSteps)")
    }

    /// A reader moved into history by a trackpad, a mouse wheel or VoiceOver has no takeover;
    /// what keeps them there is that the anchor was not on screen before the change.
    ///
    /// Revert-check: dropping `wasBottomAnchorVisible` from
    /// `ChatTranscriptTextSizeFollowPolicy.armsFollow` fails this.
    func testTextSizeChange_withTheAnchorOffscreenBeforeTheChange_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 300,
            textSize: .large
        ) { _ in XCTFail("A scroll into history must not be answered") }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 500,
            textSize: .accessibility2
        ) { _ in
            XCTFail("A reader in history must not be pulled to the bottom by a change of text size")
        }
    }

    /// A change refused (the reader was in history) is still the size the coordinator knows from
    /// then on: coming back to the bottom later, under that same size, arms nothing, and later
    /// growth there goes unanswered like any growth after the follow expired.
    ///
    /// Revert-check: remembering the size only on a successful arm (`trackedTextSize` set where
    /// the follow is armed in `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate`, not on
    /// every report) fails this: the report back at the bottom is then "first" again, and the
    /// growth after it scrolls.
    func testRefusedTextSizeChange_isRemembered_soReturningToTheBottomLaterArmsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 300,
            textSize: .large
        ) { _ in XCTFail("A scroll into history must not be answered") }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 500,
            textSize: .accessibility2
        ) { _ in XCTFail("A reader in history must not be pulled to the bottom by a change of text size") }

        clock.now += 1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -400,
            contentHeight: 500,
            textSize: .accessibility2
        ) { _ in XCTFail("Returning to the bottom must not scroll") }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -400,
            contentHeight: 560,
            textSize: .accessibility2
        ) { _ in XCTFail("Growth under a size already known must not be answered after the follow expired") }
    }

    /// Revert-check: dropping `isUserScrollTakeoverActive` from
    /// `ChatTranscriptTextSizeFollowPolicy.armsFollow` fails this.
    func testTextSizeChange_duringAUserScrollTakeover_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleUserScrollInteraction()

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            textSize: .accessibility2
        ) { _ in XCTFail("A takeover must keep the change of text size from scrolling") }
    }

    /// Revert-check: dropping `isUserScrollInteractionActive` from
    /// `ChatTranscriptTextSizeFollowPolicy.armsFollow` fails this.
    func testTextSizeChange_withAFingerOnTheTranscript_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            isUserScrollInteractionActive: true,
            contentMinY: -200,
            contentHeight: 500,
            textSize: .accessibility2
        ) { _ in XCTFail("A finger on the transcript must keep the change of text size from scrolling") }
    }

    /// Revert-check: dropping `isScrollPhaseUserDriven` from
    /// `ChatTranscriptTextSizeFollowPolicy.armsFollow` fails this.
    func testTextSizeChange_inAUserDrivenScrollPhase_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleUserScrollPhaseChange(isUserDriven: true) { _ in
            XCTFail("Entering a user-driven phase at the bottom must not scroll")
        }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            textSize: .accessibility2
        ) { _ in XCTFail("A user-driven scroll phase must keep the change of text size from scrolling") }
    }

    /// Revert-check: dropping `isChatVisible` from `ChatTranscriptTextSizeFollowPolicy.armsFollow`
    /// fails this (a disappeared chat keeps its reveal and its last anchor reading).
    func testTextSizeChange_afterTheChatDisappeared_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleDisappear()

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            textSize: .accessibility2
        ) { _ in XCTFail("A chat that is not on screen must not scroll for a change of text size") }
    }

    /// The hidden pass owns scrolling until the reveal: a change of size during it arms no
    /// follow, which would take the pass's reports from it, and the pass answers the report itself.
    ///
    /// Revert-check: dropping `isTranscriptRevealed` from
    /// `ChatTranscriptTextSizeFollowPolicy.armsFollow` fails this (the step is the follow's).
    func testTextSizeChange_duringTheHiddenPass_leavesTheReportToThePass() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { anchorSteps.append($0) }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100,
            textSize: .large
        ) { anchorSteps.append($0) }
        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 300,
            viewportHeight: 100,
            textSize: .accessibility2
        ) { anchorSteps.append($0) }

        XCTAssertFalse(
            anchorSteps.contains(Self.postRevealLayoutScroll),
            "A follow must not take the hidden pass's reports: \(anchorSteps)"
        )
    }

    /// During a compensated shift the hold's settle check owns the anchor: the report carrying
    /// the new size's growth starts no scroll of its own, follow armed or not.
    ///
    /// Revert-check: deleting `if isPostRevealBottomFollowArmed { return }` from the
    /// compensated-shift branch of `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate`
    /// fails this. HONEST SCOPE: it passes with the text-size arm deleted too; it pins only that
    /// the arm starts no scroll mid-shift.
    func testTextSizeChange_duringACompensatedShift_leavesTheAnchorToTheSettleCheck() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.5) { anchorSteps.append($0) }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            textSize: .accessibility2
        ) { anchorSteps.append($0) }

        XCTAssertFalse(
            anchorSteps.contains(Self.postRevealLayoutScroll),
            "Mid-shift the settle check owns the anchor: \(anchorSteps)"
        )
    }

    // MARK: - Resize (architecture review 2026-11, gap-ipad-and-os-floor#5)

    /// The reader is at rest at the bottom, the reveal's follow long expired, and the viewport
    /// is made shorter (a Mac window resized, a phone turned): the report carrying the new size
    /// has the anchor pushed off, and the follow the resize arms answers it with one unanimated
    /// scroll to the bottom.
    ///
    /// Revert-check: deleting `armFreshPostRevealBottomFollow()` from
    /// `ChatMessagesCoordinator.armBottomFollowForResizeIfDue` fails this (no scroll).
    func testViewportShrink_restingAtBottomAfterFollowExpired_reanchorsOnce() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -220,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { _ in XCTFail("The scroll landing at the bottom must not scroll again") }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll])
    }

    /// A narrower viewport whose rows have not reflowed yet, with the content's origin moved
    /// by the safe area, is still answered: the follow takes the resize as growth, and the
    /// moved origin is not read as a scroll into history.
    ///
    /// Revert-check: either `didObserveFollowGrowth` reduced to `didObserveGrowth`, or the
    /// `if viewportSizeChanged { contentMovedTowardHistory = false }` branch removed, in
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` fails this (no scroll).
    func testViewportWidthChange_movedOriginNoGrowth_restingAtBottom_reanchors() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -180,
            contentHeight: 300,
            viewportHeight: 100,
            viewportWidth: 300
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll])
    }

    /// A follow armed by one resize that reached its deadline before the next one does not
    /// swallow it: the next resize arms a fresh follow, as on a Mac window held still a few
    /// seconds and then resized again.
    ///
    /// Revert-check: `isPostRevealBottomFollowLive` in `ChatMessagesCoordinator` answering
    /// `isPostRevealBottomFollowArmed` (a passed deadline still counted as live) fails this.
    func testSecondResizeAfterTheFirstFollowsDeadline_reanchorsAgain() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -220,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { _ in XCTFail("The scroll landing at the bottom must not scroll again") }

        clock.now += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -220,
            contentHeight: 300,
            viewportHeight: 60,
            viewportWidth: 390
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll, Self.postRevealLayoutScroll])
    }

    /// A reader in history (moved there by a trackpad, a mouse wheel or VoiceOver, which set no
    /// takeover) stays there through a resize.
    ///
    /// Revert-check: dropping `wasBottomAnchorVisible` from the terms
    /// `ChatTranscriptResizeFollowPolicy.armsFollow` hands on fails this.
    func testViewportShrink_withTheAnchorOffscreenBeforeIt_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 300,
            viewportHeight: 100,
            viewportWidth: 390
        ) { _ in XCTFail("A scroll into history must not be answered") }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -100,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { _ in XCTFail("A reader in history must not be pulled to the bottom by a resize") }
    }

    /// Revert-check: dropping `isUserScrollTakeoverActive` from the terms
    /// `ChatTranscriptResizeFollowPolicy.armsFollow` hands on fails this.
    func testViewportShrink_duringAUserScrollTakeover_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)
        coordinator.handleUserScrollInteraction()

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { _ in XCTFail("A takeover must keep a resize from scrolling") }
    }

    /// An expired follow stays deaf to the same anchor loss with no resize: only a change of
    /// the viewport's size arms one.
    ///
    /// Revert-check: passing `viewportSizeChanged: true` for every report (the
    /// `if viewportSizeChanged` around `armBottomFollowForResizeIfDue` removed) in
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` fails this.
    func testAnchorLossWithoutAResize_afterTheFollowExpired_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 340,
            viewportHeight: 100,
            viewportWidth: 390
        ) { _ in XCTFail("Growth with no resize must not revive an expired follow") }
    }

    /// A trackpad or wheel scroll into history whose first report also carries a resize (a
    /// tiling shortcut, full screen, a display change) is the reader's scroll: it cancels the
    /// live follow and is not pulled back to the bottom. Found by the review's probe.
    ///
    /// Revert-check: `readsResizeAsLayout` reduced to `viewportSizeChanged` in
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` scrolls to the bottom again.
    func testScrollIntoHistoryInAResizesReport_inAUserDrivenPhase_cancelsTheFollow() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -220,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { _ in XCTFail("The scroll landing at the bottom must not scroll again") }
        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll])

        coordinator.handleUserScrollPhaseChange(isUserDriven: true) { _ in
            XCTFail("Entering a user-driven phase must not scroll")
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -150,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 389
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll], "The scroll into history is the reader's")
    }

    /// During a compensated shift the hold's settle check owns the anchor: the report carrying
    /// a resize starts no scroll of its own, though the resize arms a follow. Found by the
    /// review's probe.
    ///
    /// Revert-check: moving the `if viewportSizeChanged { armBottomFollowForResizeIfDue(…) }`
    /// block after the `isHoldingForCompensatedShift` block in
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` scrolls unanimated mid-shift.
    func testViewportShrink_duringACompensatedShift_leavesTheAnchorToTheSettleCheck() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)
        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.5) { anchorSteps.append($0) }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }

        XCTAssertFalse(
            anchorSteps.contains(Self.postRevealLayoutScroll),
            "Mid-shift the settle check owns the anchor: \(anchorSteps)"
        )
    }

    /// Two resize reports inside one follow arm it once: the second, while the first one's
    /// scroll is still being checked, is growth to the live follow and scrolls nothing of its own.
    ///
    /// Revert-check: passing `isFollowLive: false` in
    /// `ChatMessagesCoordinator.armBottomFollowForResizeIfDue` re-arms on the second report,
    /// cancels the first scroll's check and scrolls again.
    func testTwoResizeReportsInOneFollow_scrollOnce() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 70,
            viewportWidth: 390
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll])
    }

    /// The hidden pass owns scrolling until the reveal: a resize during it arms no follow, and
    /// the pass answers the report itself.
    ///
    /// Revert-check: passing `isTranscriptRevealed: true` in
    /// `ChatMessagesCoordinator.armBottomFollowForResizeIfDue` fails this (the step is the
    /// follow's).
    func testViewportShrink_duringTheHiddenPass_leavesTheReportToThePass() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { anchorSteps.append($0) }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }

        XCTAssertFalse(
            anchorSteps.contains(Self.postRevealLayoutScroll),
            "A follow must not take the hidden pass's reports: \(anchorSteps)"
        )
    }

    /// A follow that reached its deadline with no report since (the window dragged on past the
    /// follow, its last report having the anchor pushed off) was keeping the reader at the
    /// bottom, and nothing cancelled it: the next resize follows on.
    ///
    /// Revert-check: dropping `|| isPostRevealBottomFollowArmed` from
    /// `ChatMessagesCoordinator.armBottomFollowForResizeIfDue` strands the reader (no second
    /// scroll).
    func testResizeAfterTheFollowExpiredWithNoReportBetween_followsOn() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }

        clock.now += 31
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 60,
            viewportWidth: 390
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll, Self.postRevealLayoutScroll])
    }

    /// At the end of a historical window the anchor reads as on screen too, but a follow there
    /// would chase each page that loads below the reader: a resize arms none.
    ///
    /// Revert-check: passing `isShowingLatestWindow: true` in
    /// `ChatMessagesCoordinator.armBottomFollowForResizeIfDue` fails this.
    func testViewportShrink_atTheEndOfAHistoricalWindow_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 100,
            viewportWidth: 390,
            isShowingLatestWindow: false
        ) { _ in XCTFail("A report at the window's end must not scroll") }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390,
            isShowingLatestWindow: false
        ) { _ in XCTFail("A resize at the end of a historical window must not follow") }
    }

    /// The same for a change of text size.
    ///
    /// Revert-check: passing `isShowingLatestWindow: true` in
    /// `ChatMessagesCoordinator.armBottomFollowForTextSizeChangeIfDue` fails this.
    func testTextSizeChange_atTheEndOfAHistoricalWindow_scrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -200,
            contentHeight: 300,
            isShowingLatestWindow: false,
            textSize: .large
        ) { _ in XCTFail("A report at the window's end must not scroll") }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 500,
            isShowingLatestWindow: false,
            textSize: .accessibility2
        ) { _ in XCTFail("A change of text size at the end of a historical window must not follow") }
    }

    /// A slow scroll into history (half a point a report, so no single report reads as one)
    /// during a live follow ends the follow: the reader is scrolling with the anchor off
    /// screen. A resize a minute later then finds no follow to follow on from, and leaves the
    /// reader where they scrolled. Found by the review's probe of bd8b8de8: the follow stayed
    /// armed, and the resize pulled the reader 100 points down.
    ///
    /// Revert-check: dropping `|| isReaderScrolling` from the `.following` branch of
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` scrolls on the resize.
    func testSlowDriftDuringALiveFollow_endsIt_soALaterResizeScrollsNothing() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -220,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { _ in XCTFail("The scroll landing at the bottom must not scroll again") }
        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll])

        coordinator.handleUserScrollPhaseChange(isUserDriven: true) { _ in
            XCTFail("Entering a user-driven phase must not scroll")
        }
        for step in 1...200 {
            clock.now += 0.01
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false,
                contentMinY: -220 + CGFloat(step) * 0.5,
                contentHeight: 300,
                viewportHeight: 80,
                viewportWidth: 390
            ) { anchorSteps.append($0) }
        }
        coordinator.handleUserScrollPhaseChange(isUserDriven: false) { anchorSteps.append($0) }

        clock.now += 60
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -120,
            contentHeight: 300,
            viewportHeight: 70,
            viewportWidth: 390
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll], "The reader stays where they scrolled")
    }

    /// The same drift while a follow scroll is being checked ends the follow too, and its check
    /// does not retry the scroll. On main the check retried and scrolled back (the review's
    /// probe).
    ///
    /// Revert-check: dropping `!isReaderScrolling` from the `.checkingAfterScroll` branch of
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` lets the check retry.
    func testSlowDriftDuringAFollowScrollsCheck_endsIt_withNoRetry() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll])

        coordinator.handleUserScrollPhaseChange(isUserDriven: true) { _ in
            XCTFail("Entering a user-driven phase must not scroll")
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -199.5,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        // Gives the check, whose sleep the coordinator here answers at once, its turn.
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(anchorSteps, [Self.postRevealLayoutScroll], "No retry: \(anchorSteps)")
    }

    /// A follow parked waiting for growth (its scroll and retry both left the anchor off
    /// screen) ends when the reader scrolls, and the growth in that report is not followed.
    ///
    /// Revert-check: dropping `|| isReaderScrolling` from the `.waitingForGrowth` branch of
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` scrolls on that growth.
    func testReaderScrollingWhileAFollowWaitsForGrowth_endsIt() async throws {
        let clock = TextSizeTestClock()
        let coordinator = try await makeRevealedCoordinatorAtRestWithExpiredFollow(clock: clock)
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportRestingAtBottom(coordinator, viewportWidth: 390, viewportHeight: 100)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }
        // The scroll's check and its retry's both find the anchor still off screen.
        await waitUntil { anchorSteps.count == 2 }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(anchorSteps.count, 2, "\(anchorSteps)")

        coordinator.handleUserScrollPhaseChange(isUserDriven: true) { _ in
            XCTFail("Entering a user-driven phase must not scroll")
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -200,
            contentHeight: 360,
            viewportHeight: 80,
            viewportWidth: 390
        ) { anchorSteps.append($0) }

        XCTAssertEqual(anchorSteps.count, 2, "The growth is not followed while the reader scrolls: \(anchorSteps)")
    }

    /// A report of the resting reader at the bottom carrying the viewport's size, the size the
    /// next report's is compared with. The helper's own reports carry none.
    private func reportRestingAtBottom(
        _ coordinator: ChatMessagesCoordinator,
        viewportWidth: CGFloat,
        viewportHeight: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -200,
            contentHeight: 300,
            viewportHeight: viewportHeight,
            viewportWidth: viewportWidth
        ) { _ in XCTFail("A report at rest at the bottom must not scroll", file: file, line: line) }
    }

    func testPostRevealBottomFollowStopsOnDisappear() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleDisappear()
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { _ in
            XCTFail("Disappearing must cancel post-reveal bottom following")
        }
    }

    func testUserScrollDuringPendingStabilizationCancelsForcedAnchoring() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }

        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true
        ) { _ in
            XCTFail("A visible anchor should begin confirmation without scrolling")
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleUserScrollInteraction()

        XCTAssertTrue(coordinator.isReadyToShow)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { _ in
            XCTFail("User interaction must cancel later initial scroll attempts")
        }
    }

    /// Every drag start reports a user scroll, and the session forwards each coordinator
    /// publish to the transcript's body. A takeover that is already on publishes nothing.
    ///
    /// Revert-check: assigning `isUserScrollTakeoverActive = true` unconditionally in
    /// `ChatMessagesCoordinator.handleUserScrollInteraction` publishes once more.
    func testUserScrollInteraction_takeoverAlreadyActive_publishesNothing() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        coordinator.handleUserScrollInteraction()
        XCTAssertTrue(coordinator.isUserScrollTakeoverActive)

        var publishes = 0
        let cancellable = coordinator.objectWillChange.sink { publishes += 1 }
        coordinator.handleUserScrollInteraction()

        XCTAssertEqual(publishes, 0)
        withExtendedLifetime(cancellable) {}
    }

    func testUserScrollDuringInitialRevealCancelsLatestWindowLoads() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com",
            "fourth@example.com"
        ])
        let visibleRows = messages.prefix(3).map { ChatMessageRowModelMapper.map($0) }
        let initialLoadStarted = expectation(description: "Initial latest-window load started")
        let refreshLoadStarted = expectation(description: "Arrival latest-window load started")
        let loadsCancelled = expectation(description: "Latest-window loads cancelled")
        loadsCancelled.expectedFulfillmentCount = 2
        let unexpectedRestart = expectation(
            description: "User takeover must prevent a later latest-window restart"
        )
        unexpectedRestart.isInverted = true
        var hasUserTakenOver = false
        var cancelledKnownCounts: [Int?] = []
        var completedKnownCounts: [Int?] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                if hasUserTakenOver {
                    unexpectedRestart.fulfill()
                    return
                }
                if knownTotalCount == nil {
                    initialLoadStarted.fulfill()
                } else if knownTotalCount == 4 {
                    refreshLoadStarted.fulfill()
                }

                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                    completedKnownCounts.append(knownTotalCount)
                } catch {
                    guard Task.isCancelled else { return }
                    cancelledKnownCounts.append(knownTotalCount)
                    loadsCancelled.fulfill()
                }
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 3,
            lastMessage: messages[2],
            visibleMessages: visibleRows,
            senderGroupingMessages: visibleRows,
            totalMessageCount: 3,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await fulfillment(of: [initialLoadStarted], timeout: 1)

        coordinator.handleMessageCountChange(
            oldCount: 3,
            newCount: 4,
            lastMessage: messages[3],
            visibleMessages: visibleRows,
            totalMessageCount: 4,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        await fulfillment(of: [refreshLoadStarted], timeout: 1)

        coordinator.handleUserScrollInteraction()
        await fulfillment(of: [loadsCancelled], timeout: 1)

        hasUserTakenOver = true
        coordinator.handleMessageCountChange(
            oldCount: 3,
            newCount: 4,
            lastMessage: messages[3],
            visibleMessages: visibleRows,
            totalMessageCount: 4,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        await fulfillment(of: [unexpectedRestart], timeout: 0.1)

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertTrue(anchorSteps.isEmpty)
        XCTAssertEqual(
            cancelledKnownCounts.map { $0 ?? -1 }.sorted(),
            [-1, 4]
        )
        XCTAssertTrue(completedKnownCounts.isEmpty)
    }

    func testBottomMovingOffscreenDuringStabilizationReanchorsAndRequiresFreshConfirmation() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        let geometryCheckBeforeReanchor = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                )
            ]
        )
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckBeforeReanchor
        }

        let geometryCheckBeforeConfirmation = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckBeforeConfirmation
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(anchorSteps.count, 1)
    }

    func testTransientReappearanceDoesNotRecaptureUnreadOrConsumeHiddenArrival() {
        var markConversationAsReadCount = 0
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: { markConversationAsReadCount += 1 },
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let arrivalID = makeMessageObjectID("hidden-arrival")

        handleEmptyAppear(coordinator)
        coordinator.handleDisappear()
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        handleRefreshAndLayout(
            coordinator,
            event: event,
            messageIDsInLatestWindow: [arrivalID]
        )
        handleEmptyAppear(coordinator)

        XCTAssertEqual(markConversationAsReadCount, 1)
        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    func testArrivalAtLatestVisibleWindowAfterReadyMarksUnreadAsRead() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let arrivalID = makeMessageObjectID("visible-arrival")
        handleEmptyAppear(coordinator)

        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        XCTAssertTrue(markedArrivalIDs.isEmpty)

        let layoutID = UUID()
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(
                eventID: event.id,
                layoutID: layoutID,
                messageIDsInLatestWindow: [arrivalID]
            )
        )
        XCTAssertTrue(markedArrivalIDs.isEmpty)

        coordinator.handleLatestWindowLayout(
            layoutID: layoutID,
            hasBottomAnchorGeometry: true,
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        XCTAssertEqual(markedArrivalIDs, [[arrivalID]])
    }

    /// An arrival marked read at the bottom of the open chat is announced in the same turn
    /// (architecture review 2026-11, gap-accessibility-architecture#2). Which of a layout's IDs
    /// are announced is `testArrivalAtLatestVisibleWindow_announcesOnlyTheIDsTheMarkMarked`'s.
    ///
    /// Revert-check: dropping the `announceArrivals(markedMessageIDs)` call in
    /// `ChatMessagesCoordinator.markArrivalsReadAndAnnounce` leaves the announcements empty.
    func testArrivalAtLatestVisibleWindow_announcesTheArrivalInTheTurnItIsMarked() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        var announcedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) },
            announceArrivals: { announcedArrivalIDs.append($0) }
        )
        let arrivalID = makeMessageObjectID("announced-arrival")
        handleEmptyAppear(coordinator)
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        handleRefreshAndLayout(coordinator, event: event, messageIDsInLatestWindow: [arrivalID])

        XCTAssertEqual(markedArrivalIDs, [[arrivalID]])
        XCTAssertEqual(announcedArrivalIDs, markedArrivalIDs)
    }

    /// Only what the mark actually marked is announced: of a layout's arrivals, the mark answers
    /// the unread INBOX ones alone (`ChatViewModel.markUnreadInboxMessagesAsReadIfNeeded`), so the
    /// echo of the user's reply and a message already read are left out.
    ///
    /// Revert-check: `announceArrivals(messageIDs)` in place of
    /// `announceArrivals(markedMessageIDs)` in `ChatMessagesCoordinator.markArrivalsReadAndAnnounce`
    /// fails this.
    func testArrivalAtLatestVisibleWindow_announcesOnlyTheIDsTheMarkMarked() {
        var announcedArrivalIDs: [[NSManagedObjectID]] = []
        let arrivalID = makeMessageObjectID("marked-arrival")
        let echoID = makeMessageObjectID("reply-echo")
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            markedUnreadInboxMessageIDs: { ids in ids.filter { $0 == arrivalID } },
            announceArrivals: { announcedArrivalIDs.append($0) }
        )
        handleEmptyAppear(coordinator)
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID, echoID])
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        handleRefreshAndLayout(coordinator, event: event, messageIDsInLatestWindow: [arrivalID, echoID])

        XCTAssertEqual(announcedArrivalIDs, [[arrivalID]])
    }

    /// An arrival the chat does not mark read (the chat covered, or in the background) is not
    /// announced either.
    ///
    /// Revert-check: announcing before the `isChatActiveAndUncovered` guard in
    /// `ChatMessagesCoordinator.handleLatestWindowLayout` fails this.
    func testArrivalWhileCovered_announcesNothing() {
        var announcedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            announceArrivals: { announcedArrivalIDs.append($0) }
        )
        let arrivalID = makeMessageObjectID("covered-arrival")
        handleEmptyAppear(coordinator)
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        handleRefreshAndLayout(
            coordinator,
            event: event,
            messageIDsInLatestWindow: [arrivalID],
            isChatActiveAtLayout: false
        )

        XCTAssertTrue(announcedArrivalIDs.isEmpty)
    }

    /// A reply of the user's that leaves `.sending` for Not sent is announced while someone
    /// can be looking at the chat, and not while it is covered.
    ///
    /// Revert-check: dropping `isChatActiveAndUncovered` from the guard in
    /// `ChatMessagesCoordinator.handleOwnSendStatusesChange` fails the second assertion;
    /// dropping the `announcer.announceSendOutcomes` call fails the first.
    func testOwnSendStatusChange_announcesAFailedReplyOnlyWhileUncovered() {
        var spoken: [String] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            announcer: ChatAnnouncer(post: { spoken.append($0) })
        )
        handleEmptyAppear(coordinator)
        let reply = ChatMessageDisplayIdentity.outboundSend(optimisticMessageID: "reply-\(UUID().uuidString)")

        coordinator.handleOwnSendStatusesChange(
            old: [reply: .sending],
            new: [reply: .notSent],
            isChatActiveAndUncovered: true
        )
        XCTAssertEqual(spoken, ["Your message was not sent"])

        coordinator.handleOwnSendStatusesChange(
            old: [reply: .sending],
            new: [reply: .deliveryUnknown],
            isChatActiveAndUncovered: false
        )
        XCTAssertEqual(spoken, ["Your message was not sent"])
    }

    func testArrivalWhileScrolledUpDoesNotMarkUnreadAsRead() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        handleEmptyAppear(coordinator)

        let arrivalID = makeMessageObjectID("scrolled-arrival")
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        )
        handleRefreshAndLayout(
            coordinator,
            event: event,
            messageIDsInLatestWindow: [arrivalID]
        )

        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    func testArrivalBeforeChatIsReadyDoesNotMarkUnreadAsRead() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        coordinator.handleAppear(
            messageCount: 2,
            lastMessage: nil,
            visibleMessages: [],
            senderGroupingMessages: [],
            totalMessageCount: 2,
            isInitialWindowLoaded: false
        ) { _ in }

        let arrivalID = makeMessageObjectID("pre-ready-arrival")
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        handleRefreshAndLayout(
            coordinator,
            event: event,
            messageIDsInLatestWindow: [arrivalID]
        )

        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    /// An arrival laid out while the chat is covered or its window inactive is not marked read
    /// then. Whether anyone can be looking is asked at the layout that shows the arrival
    /// (`handleLatestWindowLayout`), no longer at the event too.
    func testArrivalWhileChatIsCoveredOrInactiveDoesNotMarkUnreadAsRead() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        handleEmptyAppear(coordinator)

        let arrivalID = makeMessageObjectID("covered-arrival")
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        handleRefreshAndLayout(
            coordinator,
            event: event,
            messageIDsInLatestWindow: [arrivalID],
            isChatActiveAtLayout: false
        )

        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    /// A layout report that has no bottom-anchor geometry decides nothing about the arrivals
    /// its layout shows: they wait for the report that says where the anchor is. The view's
    /// first report for a new layout has a null frame (measured in
    /// `ChatTranscriptReturnMarksReadHostedTests`), and read as "the anchor is off screen" it
    /// consumed the arrivals and dropped them, so the report with the anchor in view that
    /// followed marked nothing.
    ///
    /// Consuming the arrival on the geometry-less report leaves nothing for the visible
    /// report. The mounted suite also exercises measured frames outside the viewport.
    func testLayoutReportWithNoBottomAnchorGeometry_leavesTheArrivalForTheReportThatHasIt() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let arrivalID = makeMessageObjectID("arrival-before-anchor-geometry")
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        let layoutID = UUID()
        handleEmptyAppear(coordinator)
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(
                eventID: event.id,
                layoutID: layoutID,
                messageIDsInLatestWindow: [arrivalID]
            )
        )

        // The anchor's reader appeared under the new layout; the anchor is not laid out yet.
        coordinator.handleLatestWindowLayout(
            layoutID: layoutID,
            hasBottomAnchorGeometry: false,
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        )
        XCTAssertTrue(markedArrivalIDs.isEmpty)

        coordinator.handleLatestWindowLayout(
            layoutID: layoutID,
            hasBottomAnchorGeometry: true,
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        XCTAssertEqual(markedArrivalIDs, [[arrivalID]])
    }

    // MARK: - Arrivals shown with nobody looking, and the return to the chat

    /// Mail that is laid out at the chat's bottom while nobody can be looking at it (the Mac's
    /// window behind another app, the iPhone's scene not active, a sheet over the chat) is
    /// marked read, and announced, when the chat is one someone can look at again with the
    /// transcript still at its bottom. It used to be dropped, so the chat kept its unread dot
    /// after the user came back and read it (Kevin, 2026-12-01).
    ///
    /// Revert-check: returning at the `guard isChatActiveAndUncovered` in
    /// `ChatMessagesCoordinator.handleLatestWindowLayout` without appending to
    /// `arrivalsShownWithNobodyLooking` leaves the return nothing to mark, and so does deleting
    /// the `markArrivalsReadAndAnnounce(heldMessageIDs)` call from
    /// `handleChatActiveAndUncoveredChange`.
    func testArrivalShownWithNobodyLooking_isMarkedAndAnnouncedWhenTheChatIsActiveAgainAtItsBottom() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        var announcedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) },
            announceArrivals: { announcedArrivalIDs.append($0) }
        )
        handleEmptyAppear(coordinator)
        let firstID = makeMessageObjectID("first-unseen-arrival")
        let secondID = makeMessageObjectID("second-unseen-arrival")

        // Two arrivals, each with a layout of its own, the second naming the first again.
        showArrivalWithNobodyLooking([firstID], on: coordinator)
        showArrivalWithNobodyLooking([firstID, secondID], on: coordinator)
        XCTAssertTrue(markedArrivalIDs.isEmpty, "Nothing is marked while nobody can be looking")
        XCTAssertTrue(announcedArrivalIDs.isEmpty)

        coordinator.handleChatActiveAndUncoveredChange(
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        XCTAssertEqual(markedArrivalIDs, [[firstID, secondID]], "In the order they came, each once")
        XCTAssertEqual(announcedArrivalIDs, markedArrivalIDs)

        // Asked once: a second return has nothing left to mark.
        coordinator.handleChatActiveAndUncoveredChange(
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        XCTAssertEqual(markedArrivalIDs, [[firstID, secondID]])
    }

    /// A return marks only the arrivals shown while nobody was looking, never the
    /// conversation's unread mail whole: a chat the user marked unread on purpose (Mark as
    /// Unread on the open chat) stays unread through a switch to another app and back.
    ///
    /// Revert-check: calling `markConversationAsReadIfNeeded()` from
    /// `ChatMessagesCoordinator.handleChatActiveAndUncoveredChange` counts a second mark of the
    /// conversation.
    func testReturnToTheChat_withNoArrivalHeld_marksNothing() {
        var markConversationAsReadCount = 0
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: { markConversationAsReadCount += 1 },
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        handleEmptyAppear(coordinator)
        XCTAssertEqual(markConversationAsReadCount, 1, "The chat's first appearance marks it")

        for isChatActiveAndUncovered in [false, true, false, true] {
            coordinator.handleChatActiveAndUncoveredChange(
                isChatActiveAndUncovered: isChatActiveAndUncovered,
                isShowingLatestWindow: true,
                isBottomAnchorVisible: true
            )
        }

        XCTAssertEqual(markConversationAsReadCount, 1)
        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    /// A reader who comes back to the chat scrolled away from its bottom has not been shown
    /// the arrivals: they are not marked then, and not at a later return either, as an arrival
    /// that comes while the reader is scrolled away is never marked.
    ///
    /// Revert-check: dropping `isBottomAnchorVisible` (or `isShowingLatestWindow`) from the
    /// guard in `ChatMessagesCoordinator.handleChatActiveAndUncoveredChange` marks at the first
    /// return; taking `arrivalsShownWithNobodyLooking.removeAll()` out of it, or moving it
    /// below that guard, marks at the last.
    func testReturnToTheChat_awayFromItsBottom_marksNothingThenOrAtALaterReturn() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        handleEmptyAppear(coordinator)

        for (isShowingLatestWindow, isBottomAnchorVisible) in [(true, false), (false, true)] {
            showArrivalWithNobodyLooking(
                [makeMessageObjectID("unseen-\(isShowingLatestWindow)-\(isBottomAnchorVisible)")],
                on: coordinator
            )
            coordinator.handleChatActiveAndUncoveredChange(
                isChatActiveAndUncovered: true,
                isShowingLatestWindow: isShowingLatestWindow,
                isBottomAnchorVisible: isBottomAnchorVisible
            )
            XCTAssertTrue(markedArrivalIDs.isEmpty)

            coordinator.handleChatActiveAndUncoveredChange(
                isChatActiveAndUncovered: true,
                isShowingLatestWindow: true,
                isBottomAnchorVisible: true
            )
            XCTAssertTrue(markedArrivalIDs.isEmpty, "Forgotten at the return that did not mark them")
        }
    }

    /// The chat turning inactive marks nothing and forgets nothing: only the turn to active
    /// is a return.
    ///
    /// Revert-check: without `guard isChatActiveAndUncovered else { return }` at the top of
    /// `ChatMessagesCoordinator.handleChatActiveAndUncoveredChange`, the change to inactive
    /// marks the held arrival with nobody looking.
    func testChatTurningInactive_marksNothingAndKeepsWhatIsHeld() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        handleEmptyAppear(coordinator)
        let arrivalID = makeMessageObjectID("unseen-kept-arrival")
        showArrivalWithNobodyLooking([arrivalID], on: coordinator)

        coordinator.handleChatActiveAndUncoveredChange(
            isChatActiveAndUncovered: false,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        XCTAssertTrue(markedArrivalIDs.isEmpty)

        coordinator.handleChatActiveAndUncoveredChange(
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        XCTAssertEqual(markedArrivalIDs, [[arrivalID]])
    }

    /// Leaving the chat forgets the arrivals it held: the next appearance of the same
    /// coordinator (a reader pushed over the chat and popped) starts with none, as it starts
    /// with no pending arrival.
    ///
    /// Revert-check: without `arrivalsShownWithNobodyLooking.removeAll()` in
    /// `ChatMessagesCoordinator.handleDisappear`, the return after the reappearance marks the
    /// arrival held before the chat left the screen.
    func testArrivalsShownWithNobodyLooking_areForgottenWhenTheChatDisappears() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        handleEmptyAppear(coordinator)
        showArrivalWithNobodyLooking([makeMessageObjectID("unseen-then-left")], on: coordinator)

        coordinator.handleDisappear()
        handleEmptyAppear(coordinator)
        coordinator.handleChatActiveAndUncoveredChange(
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    func testArrivalExcludedFromRefreshedLatestWindowDoesNotMarkUnreadAsRead() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let event = VirtualScrollInsertedMessageEvent(
            id: UUID(),
            messageIDs: [makeMessageObjectID("historical-arrival")]
        )
        handleEmptyAppear(coordinator)

        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        handleRefreshAndLayout(
            coordinator,
            event: event,
            messageIDsInLatestWindow: []
        )

        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    /// Mail that comes in while nobody can be looking and is laid out only after the chat is
    /// active again (a window that was hidden lays nothing out until it is shown) is marked at
    /// that layout, as any arrival is: the return found nothing held yet, and the layout must
    /// not lose the arrival for having started with nobody looking. This scenario was
    /// `testArrivalThatBecomesCoveredBeforeRefreshDoesNotMarkUnreadAsRead` while the event and
    /// the refresh each asked whether the chat was active and dropped the arrival if not.
    ///
    /// HONEST SCOPE: the event and the refresh no longer take the chat's activity at all, so
    /// this cannot show either of them dropping an arrival. What it pins is that a return with
    /// nothing held leaves alone the arrivals still on their way to a layout.
    ///
    /// Revert-check: clearing `pendingAutoReadMessageIDsByEventID` in
    /// `ChatMessagesCoordinator.handleChatActiveAndUncoveredChange`, as `handleDisappear`
    /// does, leaves the arrival unmarked here.
    func testArrivalLaidOutAfterTheChatIsActiveAgain_isMarkedAtThatLayout() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let arrivalID = makeMessageObjectID("laid-out-after-return")
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        handleEmptyAppear(coordinator)

        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        coordinator.handleChatActiveAndUncoveredChange(
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        XCTAssertTrue(markedArrivalIDs.isEmpty, "Nothing was held when the chat came back")

        handleRefreshAndLayout(
            coordinator,
            event: event,
            messageIDsInLatestWindow: [arrivalID]
        )

        XCTAssertEqual(markedArrivalIDs, [[arrivalID]])
    }

    func testArrivalThatPushesBottomAnchorOffscreenAfterRefreshDoesNotMarkUnreadAsRead() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let arrivalID = makeMessageObjectID("offscreen-after-layout")
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        let layoutID = UUID()
        handleEmptyAppear(coordinator)

        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(
                eventID: event.id,
                layoutID: layoutID,
                messageIDsInLatestWindow: [arrivalID]
            )
        )

        XCTAssertTrue(markedArrivalIDs.isEmpty)

        coordinator.handleLatestWindowLayout(
            layoutID: layoutID,
            hasBottomAnchorGeometry: true,
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        )

        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    func testReaderTakingOverAnArrivalSlide_discardsItsPendingRead() {
        enum Interruption: CaseIterable { case drag, scrollPhase, movementTowardHistory, disappear }
        for interruption in Interruption.allCases {
            var marked: [NSManagedObjectID] = []
            let coordinator = makeUnreadCoordinator(
                markConversationAsReadIfNeeded: {},
                markUnreadInboxMessagesAsReadIfNeeded: { marked += $0 }
            )
            handleEmptyAppear(coordinator)
            let event = VirtualScrollInsertedMessageEvent(
                id: UUID(), messageIDs: [makeMessageObjectID("interrupted-arrival")]
            )
            let layoutID = UUID()
            coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
            coordinator.handleRefreshedInsertedMessageEvent(
                .init(eventID: event.id, layoutID: layoutID, messageIDsInLatestWindow: event.messageIDs)
            )
            coordinator.handleLatestWindowLayout(
                layoutID: layoutID, hasBottomAnchorGeometry: true, isChatActiveAndUncovered: true,
                isShowingLatestWindow: true, isBottomAnchorVisible: false
            )
            XCTAssertTrue(coordinator.hasPendingArrivals(for: layoutID), "\(interruption)")

            switch interruption {
            case .drag:
                coordinator.handleUserScrollInteraction()
            case .scrollPhase:
                coordinator.handleUserScrollPhaseBegan()
            case .movementTowardHistory:
                for origin in [-200.0, -170.0] {
                    coordinator.handleBottomAnchorGeometryUpdate(
                        isBottomAnchorVisible: false, contentMinY: origin, contentHeight: 800
                    ) { _ in }
                }
            case .disappear:
                coordinator.handleDisappear()
                handleEmptyAppear(coordinator)
            }
            XCTAssertFalse(coordinator.hasPendingArrivals(for: layoutID), "\(interruption)")
            coordinator.handleLatestWindowLayout(
                layoutID: layoutID, hasBottomAnchorGeometry: true, isChatActiveAndUncovered: true,
                isShowingLatestWindow: true, isBottomAnchorVisible: true
            )
            XCTAssertTrue(marked.isEmpty, "\(interruption)")
        }
    }

    func testArrivalThatBecomesCoveredBeforeLayoutDoesNotMarkUnreadAsRead() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let arrivalID = makeMessageObjectID("covered-before-layout")
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrivalID])
        let layoutID = UUID()
        handleEmptyAppear(coordinator)

        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(
                eventID: event.id,
                layoutID: layoutID,
                messageIDsInLatestWindow: [arrivalID]
            )
        )
        coordinator.handleLatestWindowLayout(
            layoutID: layoutID,
            hasBottomAnchorGeometry: true,
            isChatActiveAndUncovered: false,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        XCTAssertTrue(markedArrivalIDs.isEmpty)
    }

    func testRapidArrivalEventsAreResolvedIndependently() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let firstID = makeMessageObjectID("first-rapid-arrival")
        let secondID = makeMessageObjectID("second-rapid-arrival")
        let firstEvent = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [firstID])
        let secondEvent = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [secondID])
        handleEmptyAppear(coordinator)

        for event in [firstEvent, secondEvent] {
            coordinator.handleInsertedVisibleMessageEvent(
                event,
                isShowingLatestWindow: true,
                isBottomAnchorVisible: true
            )
        }
        let layoutID = UUID()
        for event in [firstEvent, secondEvent] {
            coordinator.handleRefreshedInsertedMessageEvent(
                .init(
                    eventID: event.id,
                    layoutID: layoutID,
                    messageIDsInLatestWindow: event.messageIDs
                )
            )
        }
        coordinator.handleLatestWindowLayout(
            layoutID: layoutID,
            hasBottomAnchorGeometry: true,
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        XCTAssertEqual(markedArrivalIDs, [[firstID, secondID]])
    }

    func testNewerLayoutResolvesEarlierPendingLayoutBatches() {
        var markedArrivalIDs: [[NSManagedObjectID]] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { markedArrivalIDs.append($0) }
        )
        let firstID = makeMessageObjectID("first-layout-arrival")
        let secondID = makeMessageObjectID("second-layout-arrival")
        let firstEvent = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [firstID])
        let secondEvent = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [secondID])
        handleEmptyAppear(coordinator)

        for event in [firstEvent, secondEvent] {
            coordinator.handleInsertedVisibleMessageEvent(
                event,
                isShowingLatestWindow: true,
                isBottomAnchorVisible: true
            )
        }
        let firstLayoutID = UUID()
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(eventID: firstEvent.id, layoutID: firstLayoutID, messageIDsInLatestWindow: [firstID])
        )
        let secondLayoutID = UUID()
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(eventID: secondEvent.id, layoutID: secondLayoutID, messageIDsInLatestWindow: [secondID], publishedLatestWindowIDs: [firstID, secondID])
        )

        // SwiftUI can still deliver an earlier layout's callback after the next refresh.
        // Its old bottom is no evidence that either arrival has landed.
        coordinator.handleLatestWindowLayout(
            layoutID: firstLayoutID,
            hasBottomAnchorGeometry: true,
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        XCTAssertTrue(markedArrivalIDs.isEmpty)

        coordinator.handleLatestWindowLayout(
            layoutID: secondLayoutID,
            hasBottomAnchorGeometry: true,
            isChatActiveAndUncovered: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )

        XCTAssertEqual(markedArrivalIDs, [[firstID, secondID]])
    }

    /// Count-first reconciliation, in-place append, and two events coalesced into a single
    /// render all scroll the published rows. A backdated insert advances the layout but
    /// contributes no read; one of the previously eligible IDs has fallen out of the window.
    func testArrivalScrollUsesThePublishedLatestWindowInEitherCallbackOrder() async {
        for countFirst in [true, false] {
            let firstID = makeMessageObjectID("first")
            let removedID = makeMessageObjectID("removed")
            let backdatedID = makeMessageObjectID("backdated")
            let secondID = makeMessageObjectID("second")
            var marked: [NSManagedObjectID] = []
            var steps: [Bool] = []
            var loadRequests: [Int?] = []
            let coordinator = makeUnreadCoordinator(
                markConversationAsReadIfNeeded: {},
                markUnreadInboxMessagesAsReadIfNeeded: { marked += $0 },
                loadLatestWindowIfNeeded: { loadRequests.append($0) }
            )
            handleEmptyAppear(coordinator)
            func register(_ ids: [NSManagedObjectID]) -> UUID {
                let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: ids)
                coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
                return event.id
            }
            let oldLayout = UUID()
            let first = register([firstID, removedID])
            coordinator.handleRefreshedInsertedMessageEvent(
                .init(eventID: first, layoutID: oldLayout, messageIDsInLatestWindow: [firstID, removedID])
            )

            // A's slide is already scheduled when B arrives. A count-first B invalidates
            // the old task before it runs and waits for the new publication.
            coordinator.handleMessageCountChange(
                oldCount: 3, newCount: 4, lastMessage: nil, visibleMessages: [], totalMessageCount: 4,
                stabilizeBottomAnchor: false, isInitialWindowLoaded: true, isShowingLatestWindow: true,
                isBottomAnchorVisible: true
            ) { steps.append($0.animated) }
            let backdated = register([backdatedID])
            let second = register([secondID])
            func countChanged() {
                coordinator.handleMessageCountChange(
                    oldCount: 4, newCount: 6, lastMessage: nil, visibleMessages: [],
                    totalMessageCount: 6, stabilizeBottomAnchor: false, isInitialWindowLoaded: true,
                    isShowingLatestWindow: true, isBottomAnchorVisible: true
                ) { steps.append($0.animated) }
            }
            if countFirst {
                countChanged()
                await coordinator.waitForBottomAnchorScrollCompletion()
                XCTAssertTrue(steps.isEmpty, "Wait for the reload, even when an older layout owes a read")
            }
            let currentLayout = UUID()
            let currentIDs: Set<NSManagedObjectID> = [firstID, backdatedID, secondID]
            coordinator.handleRefreshedInsertedMessageEvent(
                .init(eventID: backdated, layoutID: currentLayout, messageIDsInLatestWindow: [],
                      publishedLatestWindowIDs: currentIDs)
            ) { steps.append($0.animated) }
            XCTAssertTrue(coordinator.hasPendingArrivals(for: currentLayout), "The backdated insert carries the earlier arrival")
            XCTAssertFalse(coordinator.hasPendingArrivals(for: oldLayout))
            coordinator.handleRefreshedInsertedMessageEvent(
                .init(eventID: second, layoutID: currentLayout, messageIDsInLatestWindow: [secondID],
                      publishedLatestWindowIDs: currentIDs)
            ) { steps.append($0.animated) }
            coordinator.handleRefreshedInsertedMessageEvent(
                .init(eventID: first, layoutID: oldLayout, messageIDsInLatestWindow: [firstID, removedID]),
                currentLayoutID: currentLayout
            ) { _ in XCTFail("A stale publication must not take over the current slide") }
            if !countFirst { countChanged() }
            await coordinator.waitForBottomAnchorScrollCompletion()
            XCTAssertEqual(steps, [true, false], "One slide and one still-owed correction")
            XCTAssertTrue(loadRequests.isEmpty, "Follow the reload already published by the window")
            coordinator.handleLatestWindowLayout(
                layoutID: currentLayout, hasBottomAnchorGeometry: true, isChatActiveAndUncovered: true,
                isShowingLatestWindow: true, isBottomAnchorVisible: true
            )
            XCTAssertEqual(marked, [firstID, secondID])
        }
    }

    func testArrivalDuringAnAnimatedCountScrollSharesItsLanding() async {
        for readerTakesOver in [false, true] {
            var time: TimeInterval = 10
            var steps: [Bool] = []
            var marked: [NSManagedObjectID] = []
            let coordinator = makeUnreadCoordinator(
                markConversationAsReadIfNeeded: {},
                markUnreadInboxMessagesAsReadIfNeeded: { marked += $0 },
                now: { time }
            )
            handleEmptyAppear(coordinator)
            let first = makeMessageObjectID("first")
            let second = makeMessageObjectID("second")
            func publish(_ id: NSManagedObjectID, window: Set<NSManagedObjectID>) -> UUID {
                let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [id])
                let layout = UUID()
                coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
                coordinator.handleRefreshedInsertedMessageEvent(
                    .init(eventID: event.id, layoutID: layout, messageIDsInLatestWindow: [id],
                          publishedLatestWindowIDs: window)
                )
                return layout
            }
            func countChanged(to count: Int, scroll: @escaping ChatMessagesCoordinator.BottomAnchorAction) {
                coordinator.handleMessageCountChange(
                    oldCount: count - 1, newCount: count, lastMessage: nil, visibleMessages: [],
                    totalMessageCount: count, stabilizeBottomAnchor: false, isInitialWindowLoaded: true,
                    isShowingLatestWindow: true, isBottomAnchorVisible: true, scrollAction: scroll
                )
            }
            var landingLayout = publish(first, window: [first])
            func land(_ step: ChatMessagesCoordinator.BottomAnchorStep) {
                steps.append(step.animated)
                guard !step.animated else { return }
                coordinator.handleLatestWindowLayout(
                    layoutID: landingLayout, hasBottomAnchorGeometry: true, isChatActiveAndUncovered: true,
                    isShowingLatestWindow: true, isBottomAnchorVisible: true
                )
            }
            countChanged(to: 61) { firstStep in
                steps.append(firstStep.animated)
                guard firstStep.animated else { return }
                coordinator.handleProgrammaticScrollPhaseChange(isAnimating: true, scrollAction: land)
                // The native animation can still own the scroll beyond its nominal duration.
                time += UIConfig.scrollAnimationDuration
                landingLayout = publish(second, window: [first, second])
                countChanged(to: 62, scroll: land)
            }
            // The first scroll scheduled its replacement from inside its animated step.
            await coordinator.waitForBottomAnchorScrollCompletion()
            await coordinator.waitForBottomAnchorScrollCompletion()
            XCTAssertEqual(steps, [true], "The scheduled correction waits for the native animation to finish")
            XCTAssertTrue(marked.isEmpty)
            if readerTakesOver { coordinator.handleUserScrollPhaseBegan() }
            coordinator.handleProgrammaticScrollPhaseChange(isAnimating: false, scrollAction: land)
            XCTAssertEqual(steps, readerTakesOver ? [true] : [true, false])
            XCTAssertEqual(marked, readerTakesOver ? [] : [first, second])
        }
    }

    func testComposerStabilizationSurvivesArrivalReadButYieldsToSubsequentTakeover() async {
        for takesOver in [false, true] {
            let arrival = makeMessageObjectID("composer-arrival")
            let layout = UUID()
            var marked: [NSManagedObjectID] = []
            var steps: [Bool] = []
            let coordinator = makeUnreadCoordinator(
                markConversationAsReadIfNeeded: {}, markUnreadInboxMessagesAsReadIfNeeded: { marked += $0 }
            )
            handleEmptyAppear(coordinator)
            let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: [arrival])
            coordinator.handleInsertedVisibleMessageEvent(event, isShowingLatestWindow: true, isBottomAnchorVisible: true)
            coordinator.handleRefreshedInsertedMessageEvent(
                .init(eventID: event.id, layoutID: layout, messageIDsInLatestWindow: [arrival])
            )
            coordinator.handleMessageCountChange(
                oldCount: 2, newCount: 3, lastMessage: nil, visibleMessages: [], totalMessageCount: 3,
                stabilizeBottomAnchor: true, isInitialWindowLoaded: true, isShowingLatestWindow: true,
                isBottomAnchorVisible: true
            ) { step in
                steps.append(step.animated)
                guard step.animated else { return }
                coordinator.handleLatestWindowLayout(
                    layoutID: layout, hasBottomAnchorGeometry: true, isChatActiveAndUncovered: true,
                    isShowingLatestWindow: true, isBottomAnchorVisible: true
                )
                if takesOver { coordinator.handleUserScrollPhaseBegan() }
            }
            await coordinator.waitForBottomAnchorScrollCompletion()
            XCTAssertEqual(marked, [arrival])
            XCTAssertEqual(steps, takesOver ? [true] : [true, false])
        }
    }

    func testCountScrollChecksUserIntentBeforeEachWindowLoad() async {
        for interruptBeforeTaskStarts in [true, false] {
            var requests: [Int?] = []
            var interruptDuringDelay: (() -> Void)?
            let coordinator = makeUnreadCoordinator(
                markConversationAsReadIfNeeded: {}, markUnreadInboxMessagesAsReadIfNeeded: { _ in },
                loadLatestWindowIfNeeded: { requests.append($0) },
                sleep: { _ in interruptDuringDelay?() }
            )
            handleEmptyAppear(coordinator)
            coordinator.handleBottomAnchorGeometryUpdate(isBottomAnchorVisible: true, contentMinY: -200) { _ in }
            interruptDuringDelay = {
                coordinator.handleBottomAnchorGeometryUpdate(isBottomAnchorVisible: false, contentMinY: -170) { _ in }
            }
            coordinator.handleMessageCountChange(
                oldCount: 2, newCount: 3, lastMessage: nil, visibleMessages: [], totalMessageCount: 3,
                stabilizeBottomAnchor: false, isInitialWindowLoaded: true, isShowingLatestWindow: true,
                isBottomAnchorVisible: true
            ) { _ in XCTFail("A cancelled count-change scroll must leave history in place") }
            if interruptBeforeTaskStarts { coordinator.handleUserScrollPhaseBegan() }
            await coordinator.waitForBottomAnchorScrollCompletion()
            XCTAssertEqual(requests, interruptBeforeTaskStarts ? [] : [3])
            interruptDuringDelay = nil
        }
    }

    func testHandleDisplayedMessagesChange_prefetchesTrailingVisibleWindow() async throws {
        let senderEmails = (0..<35).map { index in
            "sender-\(index)@example.com"
        }
        let (_, messages) = try makeConversationWithMessages(senderEmails: senderEmails)
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var prefetchedSenderEmailBatches: [[String]] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { senderEmails in
                prefetchedSenderEmailBatches.append(senderEmails)
            },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleDisplayedMessagesChange(
            oldIDs: [],
            newIDs: rows.map(\.objectID),
            visibleMessages: rows,
            senderGroupingMessages: rows,
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            prefetchedSenderEmailBatches.count == 1
        }

        XCTAssertTrue(anchorSteps.isEmpty)
        let expectedPrefetchMessages = Array(messages.suffix(30))
        XCTAssertEqual(prefetchedSenderEmailBatches, [expectedPrefetchMessages.compactMap(\.senderEmail)])
    }

    func testScrollHandlers_doNotScheduleBottomAnchorsBeforeInitialWindowLoaded() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com"
        ])

        var loadLatestWindowCount = 0
        var loadResolvedDisplayNameCount = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                loadLatestWindowCount += 1
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {
                loadResolvedDisplayNameCount += 1
            },
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleMessageCountChange(
            oldCount: 2,
            newCount: 3,
            lastMessage: messages.last,
            visibleMessages: [],
            totalMessageCount: 0,
            stabilizeBottomAnchor: true,
            isInitialWindowLoaded: false,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        coordinator.handleKeyboardHeightChange(
            oldHeight: 0,
            newHeight: 240,
            messageCount: 3,
            isInitialWindowLoaded: false
        ) { step in
            anchorSteps.append(step)
        }

        coordinator.handleTextFieldFocusChange(
            isFocused: false,
            messageCount: 3,
            isInitialWindowLoaded: false
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertTrue(anchorSteps.isEmpty)
        XCTAssertEqual(loadLatestWindowCount, 0)
        XCTAssertEqual(loadResolvedDisplayNameCount, 1)
        XCTAssertFalse(coordinator.isReadyToShow)
    }

    func testHandleAppear_refreshesGroupingAcrossVisibleWindowBoundary() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "alice+work@example.com",
            "alice+personal@example.com",
            "alice@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var groupingRequests: [[String]] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { senderEmails in
                groupingRequests.append(senderEmails)
                return [
                    "alice+work@example.com": "group:alice@example.com",
                    "alice+personal@example.com": "group:alice@example.com",
                    "alice@example.com": "group:alice@example.com"
                ]
            },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: rows.count,
            lastMessage: messages.last,
            visibleMessages: Array(rows.prefix(2)),
            senderGroupingMessages: Array(rows.prefix(3)),
            totalMessageCount: rows.count,
            isInitialWindowLoaded: true
        ) { _ in }

        await waitUntil {
            groupingRequests.count == 1
        }

        XCTAssertEqual(
            groupingRequests,
            [["alice+work@example.com", "alice+personal@example.com", "alice@example.com"]]
        )
        XCTAssertFalse(
            ChatMessageRowGrouping.isLastFromSender(
                current: rows[1],
                next: rows[2],
                senderRunKey: { message in
                    coordinator.senderRunKey(
                        for: message,
                        isEffectivelyOneToOneConversation: true
                    )
                }
            )
        )
    }

    func testHandlePersonDisplayInfoDidChangeRefreshesSenderDependentState() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "info@bonbonwhims.com",
            "other@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var loadResolvedDisplayNameCount = 0
        var groupingRequests: [[String]] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {
                loadResolvedDisplayNameCount += 1
            },
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { senderEmails in
                groupingRequests.append(senderEmails)
                return Dictionary(
                    uniqueKeysWithValues: senderEmails.map { email in
                        let normalizedEmail = EmailNormalizer.normalize(email)
                        return (normalizedEmail, "group:\(normalizedEmail)")
                    }
                )
            },
            sleep: { _ in }
        )

        coordinator.handlePersonDisplayInfoDidChange(senderGroupingMessages: rows)

        XCTAssertEqual(coordinator.contactRefreshToken, 1)
        XCTAssertEqual(loadResolvedDisplayNameCount, 1)
        await waitUntil {
            groupingRequests.count == 1
        }
        XCTAssertEqual(groupingRequests, [["info@bonbonwhims.com", "other@example.com"]])
    }

    func testHandleMessageCountChange_emptyToLoadedUsesAlreadyPublishedRows() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var latestWindowKnownCounts: [Int?] = []
        var updatedReplyTargets: [String?] = []
        var loadResolvedDisplayNameCount = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                latestWindowKnownCounts.append(knownTotalCount)
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { lastMessage in
                updatedReplyTargets.append(lastMessage?.id)
            },
            loadResolvedDisplayName: {
                loadResolvedDisplayNameCount += 1
            },
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 0,
            lastMessage: nil,
            visibleMessages: [],
            senderGroupingMessages: [],
            totalMessageCount: 0,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("Empty appear should not schedule bottom anchoring")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        loadResolvedDisplayNameCount = 0

        coordinator.handleMessageCountChange(
            oldCount: 0,
            newCount: 2,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: 2,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            latestWindowKnownCounts.contains(2)
        }

        await confirmInitialBottomAnchor(coordinator)

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(updatedReplyTargets, [messages.last?.id])
        XCTAssertEqual(loadResolvedDisplayNameCount, 1)
        XCTAssertTrue(anchorSteps.isEmpty)
    }

    func testHandleMessageCountChange_duringInitialRevealRefreshesLatestWindowWithNewCount() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com",
            "fourth@example.com"
        ])
        let visibleRows = messages.prefix(3).map { ChatMessageRowModelMapper.map($0) }

        var latestWindowKnownCounts: [Int?] = []
        var loadResolvedDisplayNameCount = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                latestWindowKnownCounts.append(knownTotalCount)
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {
                loadResolvedDisplayNameCount += 1
            },
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 3,
            lastMessage: messages[2],
            visibleMessages: visibleRows,
            senderGroupingMessages: visibleRows,
            totalMessageCount: 3,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertFalse(coordinator.isReadyToShow)
        loadResolvedDisplayNameCount = 0

        coordinator.handleMessageCountChange(
            oldCount: 3,
            newCount: 4,
            lastMessage: messages[3],
            visibleMessages: visibleRows,
            totalMessageCount: 3,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            latestWindowKnownCounts.contains(4)
        }

        await confirmInitialBottomAnchor(coordinator)

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(loadResolvedDisplayNameCount, 1)
        XCTAssertTrue(anchorSteps.isEmpty)
    }

    func testHandleMessageCountChange_afterReadyRequestsAnimatedBottomAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var loadLatestWindowCount = 0
        var latestWindowKnownCounts: [Int?] = []
        var updatedReplyTargets: [String?] = []
        var loadResolvedDisplayNameCount = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                loadLatestWindowCount += 1
                latestWindowKnownCounts.append(knownTotalCount)
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { lastMessage in
                updatedReplyTargets.append(lastMessage?.id)
            },
            loadResolvedDisplayName: {
                loadResolvedDisplayNameCount += 1
            },
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 1,
            lastMessage: messages.first,
            visibleMessages: [rows.first].compactMap { $0 },
            senderGroupingMessages: [rows.first].compactMap { $0 },
            totalMessageCount: 1,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("Single-message appear should not require a bottom scroll")
        }

        await confirmInitialBottomAnchor(coordinator)

        loadLatestWindowCount = 0
        loadResolvedDisplayNameCount = 0

        coordinator.handleMessageCountChange(
            oldCount: 1,
            newCount: 2,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: 2,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }

        XCTAssertEqual(loadLatestWindowCount, 2)
        XCTAssertEqual(latestWindowKnownCounts, [2, 2])
        XCTAssertEqual(updatedReplyTargets, [messages.last?.id])
        XCTAssertEqual(loadResolvedDisplayNameCount, 1)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
    }

    func testBottomPresentationUserTakeoverRejectsStaleBottomUntilGeometryReconfirms() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let unexpectedLatestLoad = expectation(
            description: "Incoming message must not reload the latest window"
        )
        unexpectedLatestLoad.isInverted = true
        let firstTakeoverReleaseSleepStarted = expectation(
            description: "First takeover release settle delay started"
        )
        let firstTakeoverReleaseSleepCancelled = expectation(
            description: "Continued visible scrolling cancelled first release delay"
        )
        let replacementTakeoverReleaseSleepStarted = expectation(
            description: "Replacement takeover release settle delay started"
        )
        let replacementTakeoverReleaseSleepCancelled = expectation(
            description: "Further visible scrolling cancelled replacement release delay"
        )
        var isRejectingLatestLoads = false
        var isTrackingTakeoverReleaseSleeps = false
        var takeoverReleaseSleepDelays: [UInt64] = []
        var latestWindowKnownCounts: [Int?] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                if isRejectingLatestLoads {
                    unexpectedLatestLoad.fulfill()
                } else {
                    latestWindowKnownCounts.append(knownTotalCount)
                }
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { delay in
                guard isTrackingTakeoverReleaseSleeps else { return }
                takeoverReleaseSleepDelays.append(delay)
                let invocation = takeoverReleaseSleepDelays.count
                guard invocation <= 2 else { return }
                if invocation == 1 {
                    firstTakeoverReleaseSleepStarted.fulfill()
                } else {
                    replacementTakeoverReleaseSleepStarted.fulfill()
                }
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                } catch {
                    guard Task.isCancelled else { return }
                    if invocation == 1 {
                        firstTakeoverReleaseSleepCancelled.fulfill()
                    } else {
                        replacementTakeoverReleaseSleepCancelled.fulfill()
                    }
                }
            }
        )

        coordinator.handleAppear(
            messageCount: 1,
            lastMessage: messages[0],
            visibleMessages: [rows[0]],
            senderGroupingMessages: [rows[0]],
            totalMessageCount: 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await confirmInitialBottomAnchor(coordinator)

        latestWindowKnownCounts.removeAll()
        isRejectingLatestLoads = true
        coordinator.handleUserScrollInteraction()
        coordinator.handleMessageCountChange(
            oldCount: 1,
            newCount: 2,
            lastMessage: messages[1],
            visibleMessages: rows,
            totalMessageCount: 2,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        await fulfillment(of: [unexpectedLatestLoad], timeout: 0.1)
        XCTAssertTrue(anchorSteps.isEmpty)
        XCTAssertTrue(coordinator.isUserScrollTakeoverActive)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            isUserScrollInteractionActive: true
        ) { _ in
            XCTFail("Active user scrolling must keep passive following disabled")
        }
        XCTAssertTrue(coordinator.isUserScrollTakeoverActive)

        isTrackingTakeoverReleaseSleeps = true
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            isUserScrollInteractionActive: false
        ) { _ in
            XCTFail("Bottom reconfirmation should wait for geometry to settle")
        }
        await fulfillment(of: [firstTakeoverReleaseSleepStarted], timeout: 1)
        XCTAssertTrue(coordinator.isUserScrollTakeoverActive)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            isUserScrollInteractionActive: false
        ) { _ in
            XCTFail("Continued visible geometry should restart the settle delay")
        }
        await fulfillment(
            of: [
                firstTakeoverReleaseSleepCancelled,
                replacementTakeoverReleaseSleepStarted
            ],
            timeout: 1
        )
        XCTAssertTrue(coordinator.isUserScrollTakeoverActive)

        isRejectingLatestLoads = false
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            isUserScrollInteractionActive: false
        ) { _ in
            XCTFail("Settled visible geometry should only re-enable passive following")
        }
        await fulfillment(of: [replacementTakeoverReleaseSleepCancelled], timeout: 1)
        await waitUntil {
            !coordinator.isUserScrollTakeoverActive
        }
        XCTAssertEqual(
            takeoverReleaseSleepDelays,
            Array(
                repeating: UInt64(UIConfig.initialScrollDelay * 1_000_000_000),
                count: 3
            )
        )
        coordinator.handleMessageCountChange(
            oldCount: 2,
            newCount: 3,
            lastMessage: messages[2],
            visibleMessages: rows,
            totalMessageCount: 3,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }
        XCTAssertEqual(latestWindowKnownCounts, [3, 3])
    }

    func testHandleMessageCountChange_afterReadyAwayFromLatestDoesNotRequestBottomAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var loadLatestWindowCount = 0
        var updatedReplyTargets: [String?] = []
        var loadResolvedDisplayNameCount = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                loadLatestWindowCount += 1
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { lastMessage in
                updatedReplyTargets.append(lastMessage?.id)
            },
            loadResolvedDisplayName: {
                loadResolvedDisplayNameCount += 1
            },
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 1,
            lastMessage: messages.first,
            visibleMessages: [rows[0]],
            senderGroupingMessages: [rows[0]],
            totalMessageCount: 1,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("Single-message appear should not require a bottom scroll")
        }

        await confirmInitialBottomAnchor(coordinator)
        loadResolvedDisplayNameCount = 0

        coordinator.handleMessageCountChange(
            oldCount: 8,
            newCount: 9,
            lastMessage: messages.last,
            visibleMessages: Array(rows.prefix(2)),
            totalMessageCount: 9,
            stabilizeBottomAnchor: true,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: false,
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertEqual(loadLatestWindowCount, 0)
        XCTAssertTrue(anchorSteps.isEmpty)
        XCTAssertTrue(updatedReplyTargets.isEmpty)
        XCTAssertEqual(loadResolvedDisplayNameCount, 1)
    }

    func testHandleMessageCountChange_withActiveComposerAddsStabilizationScroll() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var loadLatestWindowCount = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                loadLatestWindowCount += 1
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 1,
            lastMessage: messages.first,
            visibleMessages: [rows.first].compactMap { $0 },
            senderGroupingMessages: [rows.first].compactMap { $0 },
            totalMessageCount: 1,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("Single-message appear should not require a bottom scroll")
        }

        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleMessageCountChange(
            oldCount: 1,
            newCount: 2,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: 2,
            stabilizeBottomAnchor: true,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 2
        }

        XCTAssertEqual(loadLatestWindowCount, 3)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                ),
                .init(
                    delay: max(UIConfig.initialScrollDelay, UIConfig.scrollAnimationDuration),
                    animated: false,
                    logMessage: "ChatView stabilization scroll after content change -> bottom anchor"
                )
            ]
        )
    }

    func testPersistedOptimisticReply_targetNotYetPublished_publishesThenScrollsOnceAnimated() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var latestWindowKnownCounts: [Int?] = []
        var ensuredMessageIDs: [NSManagedObjectID] = []
        var presentationEvents: [String] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                latestWindowKnownCounts.append(knownTotalCount)
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in },
            ensureVisibleMessage: { messageObjectID in
                ensuredMessageIDs.append(messageObjectID)
                presentationEvents.append("target-published")
                return true
            }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }

        await confirmInitialBottomAnchor(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)
        latestWindowKnownCounts.removeAll()

        let targetMessageID = messages.last!.objectID
        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            presentationEvents.append("anchor")
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }

        XCTAssertEqual(ensuredMessageIDs, [targetMessageID])
        XCTAssertTrue(latestWindowKnownCounts.isEmpty)
        XCTAssertEqual(
            presentationEvents,
            ["target-published", "anchor"]
        )
        XCTAssertEqual(
            anchorSteps,
            [
                // One animated scroll, no unanimated stabilization after it:
                // the re-armed follow owns late growth. The row was not yet
                // published when the handler ran, so it waits for layout.
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
    }

    func testReplyAdmission_bottomAnchorOffscreen_addsOneUnanimatedStabilization() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let targetMessageID = messages.last!.objectID
        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 1 }
        // Late layout left the bottom anchor offscreen by admission time.
        reportBottomAnchorOffscreenWithoutGrowth(coordinator)

        coordinator.handleReplySendAdmitted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 2 }

        XCTAssertEqual(
            anchorSteps.last,
            .init(
                delay: max(UIConfig.initialScrollDelay, UIConfig.scrollAnimationDuration),
                animated: false,
                logMessage: "ChatView reply-admission stabilization -> bottom anchor"
            )
        )
    }

    /// A local send gets exactly one scroll, animated: the count bump from the
    /// optimistic save reaches `handleMessageCountChange` first and must stand
    /// down for the publication anchor, which — the tail-append fast path
    /// having already published the row — scrolls one frame later, not after
    /// the 50ms a row it has to load waits. Once the send ends, count changes
    /// scroll again.
    ///
    /// Revert-check: removing the `localReplySendsAwaitingPublication` clause
    /// of `isCountChangeOwnedByLocalReplySend` lets this count change (whose
    /// `lastMessage` is not an optimistic row) schedule its own scroll, which
    /// the joined bottom-anchor task lands and the empty-steps assertion
    /// catches; `UIConfig.postSendLayoutCommitDelay` in
    /// `handleReplyOptimisticMessagePersisted` reverted to `0` fails the
    /// step's delay and the recorded sleep.
    func testLocalReplySend_countChangeThenPublishedRow_scrollsOnceAnimatedAfterOneFrame() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var sleeps: [UInt64] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { sleeps.append($0) },
            isMessagePublished: { $0 == messages.last!.objectID }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count - 1,
            lastMessage: messages.first,
            visibleMessages: Array(rows.prefix(1)),
            senderGroupingMessages: Array(rows.prefix(1)),
            totalMessageCount: messages.count - 1,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        sleeps.removeAll()

        let anchorIntent = coordinator.beginLocalReplySend()
        // The optimistic save bumped the count before the send's persisted
        // callback ran.
        coordinator.handleMessageCountChange(
            oldCount: messages.count - 1,
            newCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: messages.count,
            stabilizeBottomAnchor: true,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }
        // A count-change scroll, had one been scheduled, has landed by now.
        await coordinator.waitForBottomAnchorScrollCompletion()
        XCTAssertTrue(
            anchorSteps.isEmpty,
            "The send's own count bump must defer to its publication anchor"
        )

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 1 }
        await coordinator.waitForBottomAnchorScrollCompletion()

        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.postSendLayoutCommitDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
        XCTAssertEqual(
            sleeps,
            [UInt64(UIConfig.postSendLayoutCommitDelay * 1_000_000_000)],
            "A published row waits one frame for its layout, not a fixed 50ms"
        )

        coordinator.endLocalReplySend(anchorIntent)
        anchorSteps.removeAll()
        coordinator.handleMessageCountChange(
            oldCount: messages.count,
            newCount: messages.count + 1,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: messages.count + 1,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 1 }
        XCTAssertEqual(anchorSteps.first?.logMessage, "ChatView animated scroll -> bottom anchor")
    }

    /// Another party's message arriving while the reply is still in its
    /// (possibly long) attachment preflight keeps the animated count-change
    /// scroll. Suppressing every count change for the whole send left it
    /// below the fold once the post-send follow expired, until admission's
    /// unanimated snap.
    ///
    /// Revert-check: making `isCountChangeOwnedByLocalReplySend` return
    /// `!localReplySendsInFlight.isEmpty` (the whole-send suppression) drops
    /// the incoming message's scroll and times out the second wait.
    func testLocalReplySend_incomingCountChangeAfterPublication_scrollsAnimated() async throws {
        let (conversation, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let optimisticReply = try makeLocalOptimisticReply(in: conversation, date: 10)
        let incoming = MessageBuilder()
            .withId("incoming-during-send")
            .withDate(Date(timeIntervalSince1970: 20))
            .withSender(email: "first@example.com")
            .inConversation(conversation)
            .build(in: viewContext)
        try viewContext.save()
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            isMessagePublished: { _ in true }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let anchorIntent = coordinator.beginLocalReplySend()
        coordinator.handleMessageCountChange(
            oldCount: messages.count,
            newCount: messages.count + 1,
            lastMessage: optimisticReply,
            visibleMessages: rows,
            totalMessageCount: messages.count + 1,
            stabilizeBottomAnchor: true,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: optimisticReply.objectID,
            anchorIntent: anchorIntent,
            messageCount: messages.count + 1,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 1 }
        await coordinator.waitForOptimisticReplyPublicationCompletion(
            targetMessageID: optimisticReply.objectID
        )

        // Still in preflight: `endLocalReplySend` has not run.
        coordinator.handleMessageCountChange(
            oldCount: messages.count + 1,
            newCount: messages.count + 2,
            lastMessage: incoming,
            visibleMessages: rows,
            totalMessageCount: messages.count + 2,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 2 }
        XCTAssertEqual(
            anchorSteps.last,
            .init(
                delay: UIConfig.contentChangeScrollDelay,
                animated: true,
                logMessage: "ChatView animated scroll -> bottom anchor"
            )
        )
        coordinator.endLocalReplySend(anchorIntent)
    }

    /// The send's own count bump can reach `handleMessageCountChange` after
    /// the publication anchor has already scrolled. With the optimistic row
    /// as the newest message it still defers, so the send keeps its one
    /// animation.
    ///
    /// Revert-check: dropping the `localOptimisticMessageID(for: lastMessage)`
    /// clause of `isCountChangeOwnedByLocalReplySend` (returning false) lets
    /// the late bump schedule a second scroll, which the joined bottom-anchor
    /// task lands and the single-step assertion catches.
    func testLocalReplySend_ownCountChangeAfterPublicationScroll_staysDeferred() async throws {
        let (conversation, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let optimisticReply = try makeLocalOptimisticReply(in: conversation, date: 10)
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            isMessagePublished: { _ in true }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let anchorIntent = coordinator.beginLocalReplySend()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: optimisticReply.objectID,
            anchorIntent: anchorIntent,
            messageCount: messages.count + 1,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 1 }
        await coordinator.waitForOptimisticReplyPublicationCompletion(
            targetMessageID: optimisticReply.objectID
        )

        coordinator.handleMessageCountChange(
            oldCount: messages.count,
            newCount: messages.count + 1,
            lastMessage: optimisticReply,
            visibleMessages: rows,
            totalMessageCount: messages.count + 1,
            stabilizeBottomAnchor: true,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }
        await coordinator.waitForBottomAnchorScrollCompletion()
        XCTAssertEqual(
            anchorSteps.count,
            1,
            "The send's late count bump must not add a second scroll"
        )
        coordinator.endLocalReplySend(anchorIntent)
    }

    /// A publication anchor that ends without scrolling (the row could not be
    /// published) stops owning count changes; it must not silence the rest
    /// of the send's preflight.
    ///
    /// Revert-check: removing the `defer` that clears
    /// `localReplySendsAwaitingPublication` in
    /// `handleReplyOptimisticMessagePersisted` keeps the count change
    /// suppressed and times out the wait.
    func testLocalReplySend_publicationSkipped_releasesCountChangeScroll() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            ensureVisibleMessage: { _ in false }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let targetMessageID = makeMessageObjectID("unpublished-reply")
        let anchorIntent = coordinator.beginLocalReplySend()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await coordinator.waitForOptimisticReplyPublicationCompletion(
            targetMessageID: targetMessageID
        )
        XCTAssertTrue(anchorSteps.isEmpty)

        coordinator.handleMessageCountChange(
            oldCount: messages.count,
            newCount: messages.count + 1,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: messages.count + 1,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 1 }
        XCTAssertEqual(anchorSteps.first?.logMessage, "ChatView animated scroll -> bottom anchor")
        coordinator.endLocalReplySend(anchorIntent)
    }

    /// At admission the reply has usually been on screen for a while; with the
    /// bottom anchor visible the old unanimated correction had nothing to fix,
    /// and when admission was fast it cut the slide short. It must not scroll —
    /// but still refresh the post-send follow for late growth.
    ///
    /// Revert-check: dropping the `isTrackedBottomAnchorVisible` check in
    /// `handleReplySendAdmitted` adds the admission step and fails the
    /// single-step assertion.
    func testReplyAdmission_bottomAnchorVisible_skipsStabilizationButKeepsFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let admissionDelayStarted = expectation(description: "Reply-admission delay started")
        var shouldObserveAdmissionDelay = false
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in
                if shouldObserveAdmissionDelay {
                    shouldObserveAdmissionDelay = false
                    admissionDelayStarted.fulfill()
                }
            },
            now: { currentTime },
            isMessagePublished: { _ in true }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let targetMessageID = messages.last!.objectID
        let anchorIntent = coordinator.beginLocalReplySend()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 1 }

        // The slide landed: the anchor reads visible again.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100
        ) { _ in
            XCTFail("A visible anchor must not request a scroll")
        }
        currentTime += 2.0
        shouldObserveAdmissionDelay = true
        coordinator.handleReplySendAdmitted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await fulfillment(of: [admissionDelayStarted], timeout: 1)
        // Join the admission task: any step it was going to request has
        // landed by now.
        await coordinator.waitForReplyAdmissionCompletion(targetMessageID: targetMessageID)
        coordinator.endLocalReplySend(anchorIntent)
        XCTAssertEqual(anchorSteps.count, 1, "A visible bottom anchor needs no admission scroll")

        // Past the publication's 3s follow but inside the one admission armed
        // 2s later: growth with the anchor offscreen must still re-anchor,
        // which proves admission ran to completion and only skipped the step.
        currentTime += 1.5
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 400,
            viewportHeight: 100
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertEqual(anchorSteps.count, 2)
        XCTAssertEqual(anchorSteps.last?.logMessage, "ChatView post-reveal layout scroll -> bottom anchor")
    }

    /// Admission arriving while the post-send slide is still animating waits it
    /// out before deciding, instead of snapping over a slide whose anchor reads
    /// offscreen until it lands.
    ///
    /// Revert-check: removing the `postSendAnimatedScrollSettlesAt` wait in
    /// `handleReplySendAdmitted` drops the second sleep and fails the
    /// recorded-sleeps assertion.
    func testReplyAdmission_duringPostSendSlide_waitsForSlideToSettle() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var sleeps: [UInt64] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { sleeps.append($0) },
            now: { 1_000 },
            isMessagePublished: { _ in true }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let targetMessageID = messages.last!.objectID
        let anchorIntent = coordinator.beginLocalReplySend()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 1 }
        reportBottomAnchorOffscreenWithoutGrowth(coordinator)
        sleeps.removeAll()

        // The fake clock has not advanced: the 0.2s slide is still in flight.
        coordinator.handleReplySendAdmitted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { anchorSteps.count == 2 }

        let slideNanoseconds = UInt64(UIConfig.scrollAnimationDuration * 1_000_000_000)
        let admissionDelayNanoseconds = UInt64(
            max(UIConfig.initialScrollDelay, UIConfig.scrollAnimationDuration) * 1_000_000_000
        )
        XCTAssertEqual(sleeps, [admissionDelayNanoseconds, slideNanoseconds])
        XCTAssertEqual(anchorSteps.last?.logMessage, "ChatView reply-admission stabilization -> bottom anchor")
    }

    func testReplyAdmissionAfterSuccessfulPublicationPreservesNewerUserScroll() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let admissionDelayStarted = expectation(
            description: "Reply-admission delay started"
        )
        var shouldObserveAdmissionDelay = false
        var visibilityAttempts = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in
                if shouldObserveAdmissionDelay {
                    shouldObserveAdmissionDelay = false
                    admissionDelayStarted.fulfill()
                }
            },
            ensureVisibleMessage: { messageObjectID in
                XCTAssertEqual(messageObjectID, messages.last!.objectID)
                visibilityAttempts += 1
                return true
            }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let targetMessageID = messages.last!.objectID
        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            visibilityAttempts == 1 && anchorSteps.count == 1
        }

        coordinator.handleUserScrollInteraction()
        // Offscreen, so only the newer scroll can explain a skipped step.
        reportBottomAnchorOffscreenWithoutGrowth(coordinator)
        shouldObserveAdmissionDelay = true
        coordinator.handleReplySendAdmitted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await fulfillment(of: [admissionDelayStarted], timeout: 1)
        for _ in 0..<20 {
            await Task.yield()
        }

        XCTAssertEqual(
            visibilityAttempts,
            1,
            "Admission must consume the successful early publication instead of reloading latest"
        )
        XCTAssertEqual(
            anchorSteps.count,
            1,
            "A newer user scroll must suppress admission stabilization"
        )
    }

    func testReplyAdmissionRetriesExactPublicationWhenEarlyOptimisticPublicationFails() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let earlyAttemptCompleted = expectation(
            description: "Early optimistic publication attempted"
        )
        var visibilityAttempts = 0
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            ensureVisibleMessage: { messageObjectID in
                XCTAssertEqual(messageObjectID, messages.last!.objectID)
                visibilityAttempts += 1
                if visibilityAttempts == 1 {
                    earlyAttemptCompleted.fulfill()
                    return false
                }
                return true
            }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let targetMessageID = messages.last!.objectID
        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await fulfillment(of: [earlyAttemptCompleted], timeout: 1)
        XCTAssertTrue(anchorSteps.isEmpty)
        // The row the retry publishes leaves the anchor offscreen.
        reportBottomAnchorOffscreenWithoutGrowth(coordinator)

        coordinator.handleReplySendAdmitted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil { visibilityAttempts == 2 && anchorSteps.count == 1 }

        XCTAssertEqual(visibilityAttempts, 2)
        XCTAssertEqual(anchorSteps.first?.animated, false)
        XCTAssertEqual(
            anchorSteps.first?.logMessage,
            "ChatView reply-admission stabilization -> bottom anchor"
        )
    }

    func testReplyAdmissionJoinsInFlightOptimisticPublicationBeforeStabilizing() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let earlyPublicationStarted = expectation(
            description: "Early optimistic publication started"
        )
        var mayPublishTarget = false
        var observedCancellation = false
        var visibilityAttempts = 0
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            ensureVisibleMessage: { messageObjectID in
                XCTAssertEqual(messageObjectID, messages.last!.objectID)
                visibilityAttempts += 1
                if visibilityAttempts == 1 {
                    earlyPublicationStarted.fulfill()
                }
                while !mayPublishTarget && !Task.isCancelled {
                    await Task.yield()
                }
                observedCancellation = Task.isCancelled
                return !Task.isCancelled
            }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let targetMessageID = messages.last!.objectID
        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await fulfillment(of: [earlyPublicationStarted], timeout: 1)
        reportBottomAnchorOffscreenWithoutGrowth(coordinator)

        coordinator.handleReplySendAdmitted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        for _ in 0..<20 {
            await Task.yield()
        }

        XCTAssertEqual(
            visibilityAttempts,
            1,
            "Admission must join the in-flight publication instead of starting another"
        )
        XCTAssertFalse(observedCancellation)
        XCTAssertTrue(anchorSteps.isEmpty)

        mayPublishTarget = true
        await waitUntil { anchorSteps.count == 2 }

        XCTAssertFalse(observedCancellation)
        XCTAssertEqual(visibilityAttempts, 1)
        XCTAssertEqual(
            anchorSteps.filter { $0.animated }.count,
            1,
            "The early animated anchor must survive fast admission"
        )
    }

    func testReplyPublicationAndAdmissionPublishTargetWithRealVirtualScrollState() async throws {
        let (conversation, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com",
            "third@example.com",
            "fourth@example.com",
            "fifth@example.com",
            "sixth@example.com"
        ])
        let configuration = VirtualScrollConfiguration(
            visibleItemCount: 3,
            bufferSize: 1,
            pageSize: 3,
            preloadThreshold: 1
        )
        let stack = self.stack!
        let scrollState = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            configuration: configuration,
            initialWindowPosition: .beginning,
            viewContext: viewContext,
            makeBackgroundContext: { stack.newBackgroundContext() }
        )
        defer { scrollState.cleanup() }

        let initialMessageIDs = Array(messages.prefix(3)).map(\.objectID)
        await waitUntil {
            scrollState.initialLoadPhase == .loaded &&
                scrollState.visibleMessages.map(\.objectID) == initialMessageIDs
        }
        scrollState.setFollowsLatestInsertions(false)

        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            ensureVisibleMessage: { messageObjectID in
                await scrollState.ensureVisibleMessage(messageObjectID)
            }
        )
        defer { coordinator.handleDisappear() }
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        coordinator.handleAppear(
            messageCount: scrollState.visibleMessages.count,
            lastMessage: messages.last,
            visibleMessages: scrollState.visibleMessages,
            senderGroupingMessages: scrollState.visibleMessages,
            totalMessageCount: scrollState.totalMessageCount,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let targetMessageID = messages.last!.objectID
        XCTAssertFalse(
            scrollState.visibleMessages.contains { $0.objectID == targetMessageID }
        )
        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: scrollState.visibleMessages.count,
            totalMessageCount: scrollState.totalMessageCount,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        reportBottomAnchorOffscreenWithoutGrowth(coordinator)

        coordinator.handleReplySendAdmitted(
            targetMessageID: targetMessageID,
            anchorIntent: anchorIntent,
            messageCount: scrollState.visibleMessages.count,
            totalMessageCount: scrollState.totalMessageCount,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            scrollState.visibleMessages.contains { $0.objectID == targetMessageID } &&
                anchorSteps.count == 2
        }

        XCTAssertEqual(anchorSteps.filter(\.animated).count, 1)
        XCTAssertEqual(
            Set(anchorSteps.map(\.logMessage)),
            Set([
                "ChatView animated scroll -> bottom anchor",
                "ChatView reply-admission stabilization -> bottom anchor"
            ])
        )
    }

    func testPersistedOptimisticReplyWaitsForExactTargetPublicationBeforeAnchoring() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let visibilityEnsureStarted = expectation(
            description: "Exact-message publication started"
        )
        var mayPublishTarget = false
        var didPublishTarget = false
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            ensureVisibleMessage: { messageObjectID in
                XCTAssertEqual(messageObjectID, messages.last!.objectID)
                visibilityEnsureStarted.fulfill()
                while !mayPublishTarget && !Task.isCancelled {
                    await Task.yield()
                }
                guard !Task.isCancelled else { return false }
                didPublishTarget = true
                return true
            }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            XCTAssertTrue(
                didPublishTarget,
                "The exact target must publish before any anchor callback"
            )
            anchorSteps.append(step)
        }

        await fulfillment(of: [visibilityEnsureStarted], timeout: 1)
        XCTAssertFalse(didPublishTarget)
        XCTAssertTrue(anchorSteps.isEmpty)

        mayPublishTarget = true
        await waitUntil {
            anchorSteps.count == 1
        }
        XCTAssertTrue(didPublishTarget)
    }

    func testNewUserTakeoverDuringPostSendPublicationSuppressesOnlyAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let visibilityEnsureStarted = expectation(
            description: "Exact-message publication started"
        )
        let visibilityEnsureCompleted = expectation(
            description: "Exact-message publication completed"
        )
        let unexpectedAnchor = expectation(
            description: "A newer user interaction must suppress post-send anchoring"
        )
        unexpectedAnchor.isInverted = true
        var mayPublishTarget = false

        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            ensureVisibleMessage: { messageObjectID in
                XCTAssertEqual(messageObjectID, messages.last!.objectID)
                visibilityEnsureStarted.fulfill()
                while !mayPublishTarget && !Task.isCancelled {
                    await Task.yield()
                }
                guard !Task.isCancelled else { return false }
                visibilityEnsureCompleted.fulfill()
                return true
            }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            unexpectedAnchor.fulfill()
        }

        await fulfillment(of: [visibilityEnsureStarted], timeout: 1)
        coordinator.handleUserScrollInteraction()
        mayPublishTarget = true

        await fulfillment(
            of: [visibilityEnsureCompleted, unexpectedAnchor],
            timeout: 0.1
        )
        XCTAssertTrue(coordinator.isUserScrollTakeoverActive)
    }

    func testRapidReplyCompletionsKeepBothMandatoryPublicationTasks() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let visibilityEnsuresStarted = expectation(
            description: "Both exact-message publications started"
        )
        visibilityEnsuresStarted.expectedFulfillmentCount = 2
        let visibilityEnsuresCompleted = expectation(
            description: "Both exact-message publications completed"
        )
        visibilityEnsuresCompleted.expectedFulfillmentCount = 2
        let unexpectedAnchor = expectation(
            description: "Newer takeover must suppress both optional anchors"
        )
        unexpectedAnchor.isInverted = true
        var mayPublishTargets = false
        var publishedMessageIDs: [NSManagedObjectID] = []

        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            ensureVisibleMessage: { messageObjectID in
                visibilityEnsuresStarted.fulfill()
                while !mayPublishTargets && !Task.isCancelled {
                    await Task.yield()
                }
                guard !Task.isCancelled else { return false }
                publishedMessageIDs.append(messageObjectID)
                visibilityEnsuresCompleted.fulfill()
                return true
            }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        for message in messages {
            coordinator.handleReplyOptimisticMessagePersisted(
                targetMessageID: message.objectID,
                anchorIntent: anchorIntent,
                messageCount: messages.count,
                totalMessageCount: messages.count,
                isInitialWindowLoaded: true
            ) { _ in
                unexpectedAnchor.fulfill()
            }
        }

        await fulfillment(of: [visibilityEnsuresStarted], timeout: 1)
        coordinator.handleUserScrollInteraction()
        mayPublishTargets = true

        await fulfillment(
            of: [visibilityEnsuresCompleted, unexpectedAnchor],
            timeout: 0.1
        )
        XCTAssertEqual(Set(publishedMessageIDs), Set(messages.map(\.objectID)))
    }

    func testFailedPostSendTargetPublicationDoesNotAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let visibilityEnsureCompleted = expectation(
            description: "Exact-message publication was attempted"
        )
        let unexpectedAnchor = expectation(
            description: "An absent target must not be reported as anchored"
        )
        unexpectedAnchor.isInverted = true

        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            ensureVisibleMessage: { messageObjectID in
                XCTAssertEqual(messageObjectID, messages.last!.objectID)
                visibilityEnsureCompleted.fulfill()
                return false
            }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            unexpectedAnchor.fulfill()
        }

        await fulfillment(
            of: [visibilityEnsureCompleted, unexpectedAnchor],
            timeout: 0.1
        )
    }

    func testOptimisticReplyPublicationRearmsBottomFollowForLateContentGrowth() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        // The initial post-reveal grace has expired by the time a user reads,
        // types, and sends; late growth must be ignored at this point.
        currentTime += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { _ in
            XCTFail("Expired initial grace must not follow late growth")
        }

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 1
        }

        // Content growing while the bottom anchor is offscreen — a bubble
        // re-resolving its body after the send — must now re-anchor.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 700
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 3
        }
        XCTAssertEqual(
            Array(anchorSteps.suffix(2)),
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout retry -> bottom anchor"
                )
            ]
        )
    }

    func testUserScrollAfterReplySendCancelsRearmedBottomFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)
        currentTime += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { _ in
            XCTFail("Expired initial grace must not follow late growth")
        }

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 1
        }

        coordinator.handleUserScrollInteraction()
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 700
        ) { _ in
            XCTFail("User scrolling after a send must cancel the re-armed follow")
        }
        XCTAssertEqual(anchorSteps.count, 1)
    }

    func testRearmedBottomFollowExpiresAfterGracePeriod() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)
        currentTime += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { _ in
            XCTFail("Expired initial grace must not follow late growth")
        }

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 1
        }

        currentTime += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 700
        ) { _ in
            XCTFail("The re-armed follow must expire after its grace period")
        }
        XCTAssertEqual(anchorSteps.count, 1)
    }

    func testFailedPostSendPublicationDoesNotRearmBottomFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let visibilityEnsureCompleted = expectation(
            description: "Exact-message publication was attempted"
        )
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime },
            ensureVisibleMessage: { _ in
                visibilityEnsureCompleted.fulfill()
                return false
            }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)
        currentTime += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { _ in
            XCTFail("Expired initial grace must not follow late growth")
        }

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("An unpublished target must not anchor")
        }
        await fulfillment(of: [visibilityEnsureCompleted], timeout: 1)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 700
        ) { _ in
            XCTFail("A failed publication must not re-arm bottom following")
        }
    }

    func testFirstSendIntoEmptyConversationDoesNotStarveRestartedReveal() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        handleEmptyAppear(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)

        // The first send into the empty conversation: the publication task
        // completes, then the 0 -> 1 count change restarts the initial reveal.
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: 1,
            totalMessageCount: 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 1
        }

        coordinator.handleMessageCountChange(
            oldCount: 0,
            newCount: 1,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: 1,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        // The restarted reveal must still be able to confirm and complete; a
        // lingering post-send bottom follow would swallow these geometry
        // updates before the pending reveal machine could run.
        await confirmInitialBottomAnchor(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)
    }

    func testSendPublicationAfterRevealRestartDoesNotRearmBottomFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let currentTime: TimeInterval = 1_000
        var mayPublishTarget = false
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime },
            ensureVisibleMessage: { _ in
                while !mayPublishTarget && !Task.isCancelled {
                    await Task.yield()
                }
                return !Task.isCancelled
            }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        handleEmptyAppear(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: 1,
            totalMessageCount: 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        // The 0 -> 1 count change restarts the initial reveal while the
        // publication is still in flight.
        coordinator.handleMessageCountChange(
            oldCount: 0,
            newCount: 1,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: 1,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        mayPublishTarget = true
        await waitUntil {
            anchorSteps.count == 1
        }

        // The publication completed after the restart; it must not have armed
        // a follow over the pending reveal.
        await confirmInitialBottomAnchor(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)
    }

    func testDisappearClearsRearmedBottomFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)
        currentTime += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { _ in
            XCTFail("Expired initial grace must not follow late growth")
        }

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 1
        }

        coordinator.handleDisappear()
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 700
        ) { _ in
            XCTFail("Disappearing must cancel a send's re-armed bottom follow")
        }
        XCTAssertEqual(anchorSteps.count, 1)
    }

    func testSecondReplySendRefreshesBottomFollowGrace() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)
        currentTime += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { _ in
            XCTFail("Expired initial grace must not follow late growth")
        }

        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages[0].objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 1
        }

        currentTime += 2.0
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages[1].objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count + 2,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 2
        }

        // Past the first send's grace but inside the second's: growth while
        // the anchor is offscreen must still re-anchor.
        currentTime += 2.0
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 700
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 4
        }
        XCTAssertEqual(
            Array(anchorSteps.suffix(2)),
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout retry -> bottom anchor"
                )
            ]
        )
    }

    func testUserTakeoverAfterPostSendPublicationCancelsOptionalAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let visibilityEnsureCompleted = expectation(
            description: "Exact-message publication completed"
        )
        let anchorDelayStarted = expectation(
            description: "Optional post-send anchor delay started"
        )
        let anchorDelayCancelled = expectation(
            description: "Optional post-send anchor delay was cancelled"
        )
        let unexpectedAnchor = expectation(
            description: "Cancelled optional anchor must not run"
        )
        unexpectedAnchor.isInverted = true
        var shouldBlockAnchorDelay = false
        var mayFinishAnchorDelay = false

        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in
                guard shouldBlockAnchorDelay else { return }
                anchorDelayStarted.fulfill()
                while !mayFinishAnchorDelay && !Task.isCancelled {
                    await Task.yield()
                }
                if Task.isCancelled {
                    anchorDelayCancelled.fulfill()
                }
            },
            ensureVisibleMessage: { messageObjectID in
                XCTAssertEqual(messageObjectID, messages.last!.objectID)
                visibilityEnsureCompleted.fulfill()
                return true
            }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        shouldBlockAnchorDelay = true
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            unexpectedAnchor.fulfill()
        }

        await fulfillment(
            of: [visibilityEnsureCompleted, anchorDelayStarted],
            timeout: 1
        )
        coordinator.handleUserScrollInteraction()
        mayFinishAnchorDelay = true

        await fulfillment(
            of: [anchorDelayCancelled, unexpectedAnchor],
            timeout: 0.1
        )
    }

    func testUserScrollTakeoverSuppressesKeyboardAndFocusAnchorsButNotSend() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let unexpectedPassiveLatestLoad = expectation(
            description: "Keyboard and focus changes must not reload after user takeover"
        )
        unexpectedPassiveLatestLoad.isInverted = true
        var isRejectingPassiveLatestLoads = false
        var latestWindowKnownCounts: [Int?] = []
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { knownTotalCount in
                if isRejectingPassiveLatestLoads {
                    unexpectedPassiveLatestLoad.fulfill()
                } else {
                    latestWindowKnownCounts.append(knownTotalCount)
                }
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        latestWindowKnownCounts.removeAll()
        isRejectingPassiveLatestLoads = true
        coordinator.handleUserScrollInteraction()
        coordinator.handleKeyboardHeightChange(
            oldHeight: 0,
            newHeight: 240,
            messageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleKeyboardHeightChange(
            oldHeight: 240,
            newHeight: 0,
            messageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleTextFieldFocusChange(
            isFocused: false,
            messageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await fulfillment(of: [unexpectedPassiveLatestLoad], timeout: 0.1)
        XCTAssertTrue(latestWindowKnownCounts.isEmpty)
        XCTAssertTrue(anchorSteps.isEmpty)

        isRejectingPassiveLatestLoads = false
        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }
        XCTAssertTrue(latestWindowKnownCounts.isEmpty)
    }

    func testOptimisticReplyPublicationAfterDisappearDoesNotRestartAnchorWork() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let unexpectedPostDisappearLatestLoad = expectation(
            description: "Late optimistic publication must not reload after disappear"
        )
        unexpectedPostDisappearLatestLoad.isInverted = true
        let unexpectedPostDisappearEnsure = expectation(
            description: "Late optimistic publication must not run after disappear"
        )
        unexpectedPostDisappearEnsure.isInverted = true
        var isRejectingPostDisappearLoads = false
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                if isRejectingPostDisappearLoads {
                    unexpectedPostDisappearLatestLoad.fulfill()
                }
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in },
            ensureVisibleMessage: { _ in
                unexpectedPostDisappearEnsure.fulfill()
                return true
            }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let anchorIntent = coordinator.capturePostSendAnchorIntent()
        isRejectingPostDisappearLoads = true
        coordinator.handleDisappear()
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: anchorIntent,
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await fulfillment(
            of: [unexpectedPostDisappearLatestLoad, unexpectedPostDisappearEnsure],
            timeout: 0.1
        )

        XCTAssertTrue(anchorSteps.isEmpty)
    }

    func testKeyboardAndFocusChanges_requestExpectedBottomAnchors() async {
        var loadLatestWindowCount = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                loadLatestWindowCount += 1
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 0,
            lastMessage: nil,
            visibleMessages: [],
            senderGroupingMessages: [],
            totalMessageCount: 0,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("Empty appear should not schedule bottom anchoring")
        }

        XCTAssertTrue(coordinator.isReadyToShow)

        coordinator.handleKeyboardHeightChange(
            oldHeight: 0,
            newHeight: 240,
            messageCount: 2,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }

        XCTAssertEqual(loadLatestWindowCount, 2)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )

        anchorSteps.removeAll()

        coordinator.handleKeyboardHeightChange(
            oldHeight: 240,
            newHeight: 0,
            messageCount: 2,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }

        XCTAssertEqual(loadLatestWindowCount, 4)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )

        anchorSteps.removeAll()

        coordinator.handleTextFieldFocusChange(
            isFocused: false,
            messageCount: 2,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }

        XCTAssertEqual(loadLatestWindowCount, 6)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.initialScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
    }

    func testKeyboardAndFocusChanges_singleMessageThreadStillAnchorsBottom() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "only@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var loadLatestWindowCount = 0
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                loadLatestWindowCount += 1
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: 1,
            lastMessage: messages.first,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: 1,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("Single-message appear should not require a bottom scroll")
        }

        await confirmInitialBottomAnchor(coordinator)

        XCTAssertEqual(loadLatestWindowCount, 0)

        coordinator.handleKeyboardHeightChange(
            oldHeight: 0,
            newHeight: 240,
            messageCount: 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }

        XCTAssertEqual(loadLatestWindowCount, 2)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )

        anchorSteps.removeAll()

        coordinator.handleTextFieldFocusChange(
            isFocused: false,
            messageCount: 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }

        XCTAssertEqual(loadLatestWindowCount, 4)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.initialScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
    }

    /// At the bottom the view's transcript shift already lands on the new
    /// bottom, so a compensated keyboard show must not also schedule the
    /// animated scroll-to-bottom (a second scroll ~50ms into the shift).
    ///
    /// Revert-check: deleting the `isInsetGrowthCompensated` early return in
    /// `ChatMessagesCoordinator.handleKeyboardHeightChange` requests the
    /// bottom anchor and its latest-window loads again.
    func testKeyboardGrowth_compensatedAtBottom_requestsNoBottomAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let unexpectedLatestLoad = expectation(
            description: "A compensated keyboard show must not reload the latest window"
        )
        unexpectedLatestLoad.isInverted = true
        // A reverted skip reloads twice (before and inside the step loop);
        // over-fulfilling would crash the test host instead of failing here.
        unexpectedLatestLoad.assertForOverFulfill = false
        var isRejectingLatestLoads = false
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in
                if isRejectingLatestLoads {
                    unexpectedLatestLoad.fulfill()
                }
            },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        XCTAssertFalse(coordinator.isUserScrollTakeoverActive)

        isRejectingLatestLoads = true
        coordinator.handleKeyboardHeightChange(
            oldHeight: 0,
            newHeight: 335,
            messageCount: messages.count,
            isInitialWindowLoaded: true,
            isInsetGrowthCompensated: true
        ) { step in
            anchorSteps.append(step)
        }

        await fulfillment(of: [unexpectedLatestLoad], timeout: 0.1)
        XCTAssertTrue(anchorSteps.isEmpty)
    }

    /// Off the bottom without a takeover (a stranded reveal, or late bubble
    /// growth after the bottom follow expired) the shift alone would keep the
    /// reader off the latest message, so the keyboard show still scrolls to
    /// the bottom as it did before the shift existed.
    ///
    /// Revert-check: dropping the whole at-bottom condition
    /// (`isTrackedBottomAnchorVisible || isCompensatedShiftFromBottomInFlight`)
    /// from the compensated early return in
    /// `ChatMessagesCoordinator.handleKeyboardHeightChange` skips this anchor.
    func testKeyboardGrowth_compensatedWithBottomAnchorOffscreenWithoutTakeover_stillAnchorsBottom() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        // Same content geometry, anchor now below the viewport: no growth and
        // no movement toward history, so the post-reveal follow stays idle.
        var geometryScrollSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100
        ) { step in
            geometryScrollSteps.append(step)
        }
        XCTAssertTrue(geometryScrollSteps.isEmpty)
        XCTAssertFalse(coordinator.isUserScrollTakeoverActive)

        coordinator.handleKeyboardHeightChange(
            oldHeight: 0,
            newHeight: 335,
            messageCount: messages.count,
            isInitialWindowLoaded: true,
            isInsetGrowthCompensated: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
    }

    /// Only growth skips the coordinator's scroll. A hide gets the view's
    /// return shift and still keeps its scroll-to-bottom; at the bottom both
    /// land on the same offset (the simulator showed one monotonic
    /// trajectory).
    ///
    /// Revert-check: dropping `newHeight > oldHeight` from the compensated
    /// early return in `ChatMessagesCoordinator.handleKeyboardHeightChange`
    /// skips this hide anchor.
    func testKeyboardHide_withGrowthCompensationAvailable_stillAnchorsBottom() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleKeyboardHeightChange(
            oldHeight: 335,
            newHeight: 0,
            messageCount: messages.count,
            isInitialWindowLoaded: true,
            isInsetGrowthCompensated: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
    }

    /// Without compensation (before iOS 26, a covered chat, a drag in
    /// progress) a keyboard show at the bottom keeps its scroll-to-bottom.
    ///
    /// Revert-check: dropping the `isInsetGrowthCompensated` conjunct from the
    /// compensated early return in
    /// `ChatMessagesCoordinator.handleKeyboardHeightChange` skips this anchor.
    func testKeyboardGrowth_uncompensatedAtBottom_stillAnchorsBottom() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        coordinator.handleKeyboardHeightChange(
            oldHeight: 0,
            newHeight: 335,
            messageCount: messages.count,
            isInitialWindowLoaded: true,
            isInsetGrowthCompensated: false
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil {
            anchorSteps.count == 1
        }
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: UIConfig.contentChangeScrollDelay,
                    animated: true,
                    logMessage: "ChatView animated scroll -> bottom anchor"
                )
            ]
        )
    }

    /// Opening a chat and tapping the field inside the post-reveal follow
    /// window: the view animates the transcript to the new bottom itself. The
    /// spacer growth and the lazy stack's re-estimates arrive with the anchor
    /// briefly offscreen; the follow must hold instead of jumping over the
    /// shift, and stay quiet at the settle check when the shift ended at the
    /// bottom.
    ///
    /// Revert-check: deleting the `isHoldingForCompensatedShift` early return
    /// in `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` requests
    /// the unanimated post-reveal layout scroll on the first offscreen event.
    func testCompensatedShift_armedBottomFollow_holdsThroughShiftAndStaysQuietAtBottom() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var settleSleeps = 0
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in settleSleeps += 1 },
            now: { 1_000 }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        settleSleeps = 0

        let unexpectedFollowScroll = expectation(
            description: "A shift that ends at the bottom needs no follow scroll"
        )
        unexpectedFollowScroll.isInverted = true
        unexpectedFollowScroll.assertForOverFulfill = false
        var followSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordFollowStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            followSteps.append(step)
            unexpectedFollowScroll.fulfill()
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordFollowStep)
        // Spacer growth, then a lazy re-estimate, both with the anchor
        // offscreen mid-shift; then the shift lands on the bottom.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100 + 303,
            viewportHeight: 100,
            scrollAction: recordFollowStep
        )
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -150,
            contentHeight: 100 + 303 + 136,
            viewportHeight: 100,
            scrollAction: recordFollowStep
        )
        XCTAssertTrue(followSteps.isEmpty)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -439,
            contentHeight: 100 + 303 + 136,
            viewportHeight: 100,
            scrollAction: recordFollowStep
        )

        await waitUntil { settleSleeps >= 1 }
        await fulfillment(of: [unexpectedFollowScroll], timeout: 0.1)
        XCTAssertTrue(followSteps.isEmpty)
    }

    /// A bubble that finished loading during a shift from the bottom left the
    /// anchor offscreen when the shift ended; the settle check re-anchors with
    /// its own animated scroll rather than the follow's unanimated jump.
    ///
    /// Revert-check: making `finishCompensatedShiftHold` in
    /// `ChatMessagesCoordinator` only clear the hold (no scroll) leaves the
    /// anchor offscreen and this test times out.
    func testCompensatedShift_bubbleGrowthLeavesAnchorOffscreen_reanchorsAtSettle() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        var followSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordFollowStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            followSteps.append(step)
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordFollowStep)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -301,
            contentHeight: 100 + 301 + 120,
            viewportHeight: 100,
            scrollAction: recordFollowStep
        )
        XCTAssertTrue(followSteps.isEmpty)

        await waitUntil { !followSteps.isEmpty }
        XCTAssertEqual(
            followSteps.first,
            .init(
                delay: 0,
                animated: true,
                logMessage: "ChatView compensated shift settle -> bottom anchor"
            )
        )
    }

    /// The follow's grace can run out during the hold. The settle check still
    /// finishes a shift that started at the bottom with one anchor (and its
    /// own 1s follow), but must not slide the expired 3s deadline back to
    /// life.
    ///
    /// Revert-check: deleting the `startedAtBottom && anchorsAtSettle` anchor
    /// branch from `ChatMessagesCoordinator.finishCompensatedShiftHold` falls
    /// through to the expired follow, which never scrolls; this test times
    /// out.
    func testCompensatedShift_followExpiresDuringHold_anchorsOnceWithoutRevivingFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        var advancesClockOnSleep = false
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in
                if advancesClockOnSleep {
                    // The follow's 3s grace ends while the shift is in flight.
                    currentTime += 1
                }
            },
            now: { currentTime }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        // The follow was armed at 1_000 with a 3s grace.
        currentTime = 1_002.8
        advancesClockOnSleep = true
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordStep)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -301,
            contentHeight: 100 + 301 + 120,
            viewportHeight: 100,
            scrollAction: recordStep
        )

        await waitUntil { !steps.isEmpty }
        XCTAssertEqual(
            steps,
            [
                .init(
                    delay: 0,
                    animated: true,
                    logMessage: "ChatView compensated shift settle -> bottom anchor"
                )
            ]
        )

        // Only the settle's own 1s follow is left; once it has passed, further
        // growth with the anchor offscreen does not scroll.
        advancesClockOnSleep = false
        currentTime += 2
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -301,
            contentHeight: 100 + 301 + 160,
            viewportHeight: 100,
            scrollAction: recordStep
        )
        XCTAssertEqual(steps.count, 1)
    }

    /// The most common reply: open a chat, wait past the follow's grace, tap
    /// the field at the bottom. The shift can land a couple of points short
    /// (a lazy re-estimate mid-shift), and with the coordinator's own scroll
    /// skipped, nothing else would finish it; the anchor would stay offscreen
    /// and the transcript would stop following new messages while composing.
    ///
    /// Revert-check: deleting the `startedAtBottom` anchor at the end of
    /// `ChatMessagesCoordinator.finishCompensatedShiftHold` leaves the shift
    /// short and this test times out.
    func testCompensatedShift_inactiveFollowShiftLandsShortOfBottom_anchorsOnceAtSettle() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        // Long past the follow's grace; the next event retires it.
        currentTime = 1_100
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100
        ) { _ in
            XCTFail("An expired follow must not scroll")
        }
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordStep)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -301,
            contentHeight: 100 + 303,
            viewportHeight: 100,
            scrollAction: recordStep
        )
        XCTAssertTrue(steps.isEmpty)

        await waitUntil { !steps.isEmpty }
        XCTAssertEqual(
            steps,
            [
                .init(
                    delay: 0,
                    animated: true,
                    logMessage: "ChatView compensated shift settle -> bottom anchor"
                )
            ]
        )
    }

    /// A reader scrolled up in history keeps their place: the settle check
    /// only finishes shifts that started at the bottom.
    ///
    /// Revert-check: removing `guard hold.startedAtBottom` from
    /// `ChatMessagesCoordinator.finishCompensatedShiftHold` yanks this reader
    /// to the bottom.
    func testCompensatedShift_scrolledUpReader_settleDoesNotScroll() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var settleSleeps = 0
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in settleSleeps += 1 },
            now: { 1_000 }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        coordinator.handleUserScrollInteraction()
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 150,
            contentHeight: 100,
            viewportHeight: 100
        ) { _ in }
        settleSleeps = 0

        let unexpectedScroll = expectation(description: "A scrolled-up reader stays put")
        unexpectedScroll.isInverted = true
        unexpectedScroll.assertForOverFulfill = false
        let failOnScroll: ChatMessagesCoordinator.BottomAnchorAction = { _ in
            unexpectedScroll.fulfill()
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: failOnScroll)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 150 - 301,
            contentHeight: 100 + 301,
            viewportHeight: 100,
            scrollAction: failOnScroll
        )

        await waitUntil { settleSleeps >= 1 }
        await fulfillment(of: [unexpectedScroll], timeout: 0.1)
    }

    /// A reader who grabs the transcript mid-shift owns the scroll: the
    /// pending settle check must not pull them back to the bottom.
    ///
    /// Revert-check: removing the `handleUserScrollPhaseBegan()` call from
    /// `ChatMessagesCoordinator.handleUserScrollInteraction` (which drops
    /// both the hold reset and the settle-task cancel) lets the settle check
    /// anchor the reader to the bottom.
    func testCompensatedShift_userScrollDuringHold_cancelsSettleAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let unexpectedScroll = expectation(description: "The reader's scroll wins")
        unexpectedScroll.isInverted = true
        unexpectedScroll.assertForOverFulfill = false
        let failOnScroll: ChatMessagesCoordinator.BottomAnchorAction = { _ in
            unexpectedScroll.fulfill()
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: failOnScroll)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -120,
            contentHeight: 100 + 301,
            viewportHeight: 100,
            scrollAction: failOnScroll
        )
        coordinator.handleUserScrollInteraction()

        await fulfillment(of: [unexpectedScroll], timeout: 0.1)
    }

    /// Trackpad, mouse-wheel and pan-driven scrolls never trip the
    /// transcript's drag gesture; the scroll view's phase reports them, and
    /// they must cancel a pending settle check the same way.
    ///
    /// Revert-check: emptying
    /// `ChatMessagesCoordinator.handleUserScrollPhaseBegan` lets the settle
    /// check anchor the reader to the bottom.
    func testCompensatedShift_nonDragUserScrollDuringHold_cancelsSettleAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let unexpectedScroll = expectation(description: "The reader's scroll wins")
        unexpectedScroll.isInverted = true
        unexpectedScroll.assertForOverFulfill = false
        let failOnScroll: ChatMessagesCoordinator.BottomAnchorAction = { _ in
            unexpectedScroll.fulfill()
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: failOnScroll)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -120,
            contentHeight: 100 + 301,
            viewportHeight: 100,
            scrollAction: failOnScroll
        )
        coordinator.handleUserScrollPhaseBegan()

        await fulfillment(of: [unexpectedScroll], timeout: 0.1)
    }

    /// A message that syncs in during an at-bottom shift is appended only
    /// once latest-insertion following resumes, after the settle; the settle
    /// arms a short follow so that append still lands above the composer.
    /// (The settle's own anchor makes the check's completion observable; the
    /// follow is armed the same way when the shift lands exactly.)
    ///
    /// Revert-check: removing `armCompensatedShiftSettleFollowIfIdle()` from
    /// `ChatMessagesCoordinator.finishCompensatedShiftHold` leaves the
    /// appended message offscreen and this test times out.
    func testCompensatedShift_settlesAtBottom_followsDeferredAppend() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        // Past the post-reveal follow; retire it.
        currentTime = 1_100
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100
        ) { _ in
            XCTFail("An expired follow must not scroll")
        }
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordStep)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -301,
            contentHeight: 100 + 303,
            viewportHeight: 100,
            scrollAction: recordStep
        )
        await waitUntil { steps.count == 1 }
        // The settle anchor lands on the bottom.
        currentTime += 0.5
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -303,
            contentHeight: 100 + 303,
            viewportHeight: 100,
            scrollAction: recordStep
        )
        XCTAssertEqual(steps.count, 1)

        // Following resumed; the deferred message is appended below the anchor.
        currentTime += 0.2
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -303,
            contentHeight: 100 + 303 + 90,
            viewportHeight: 100,
            scrollAction: recordStep
        )

        await waitUntil { steps.count >= 2 }
        XCTAssertEqual(
            Array(steps.prefix(2)),
            [
                .init(
                    delay: 0,
                    animated: true,
                    logMessage: "ChatView compensated shift settle -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                )
            ]
        )
    }

    /// A chat left open at the bottom never retires its expired post-reveal
    /// follow (no geometry event arrives after the grace). Arming the settle
    /// follow over it must start a fresh lifetime; extending it kept the old
    /// arm time, capped every slide in the past, and the follow died on the
    /// first append, leaving it under the composer.
    ///
    /// Revert-check: arming with the unretired follow's arm time
    /// (`BottomFollow(armedAt: current.armedAt, …)` in place of
    /// `armedAt: now()`) in
    /// `ChatMessagesCoordinator.armCompensatedShiftSettleFollowIfIdle`
    /// makes this test time out.
    func testCompensatedShift_settleOverUnretiredExpiredFollow_armsFreshFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        var settleSleeps = 0
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in settleSleeps += 1 },
            now: { currentTime }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        // Long after the grace, with no event that would retire the follow.
        currentTime = 1_100
        settleSleeps = 0
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordStep)
        // The shift lands exactly on the bottom.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -301,
            contentHeight: 100 + 301,
            viewportHeight: 100,
            scrollAction: recordStep
        )
        await waitUntil { settleSleeps >= 1 }
        XCTAssertTrue(steps.isEmpty)

        currentTime += 0.2
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -301,
            contentHeight: 100 + 301 + 90,
            viewportHeight: 100,
            scrollAction: recordStep
        )

        await waitUntil { !steps.isEmpty }
        XCTAssertEqual(
            steps.first,
            .init(
                delay: 0,
                animated: false,
                logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
            )
        )
    }

    /// A shift that did not start at the bottom (the keyboard re-showing
    /// mid-return after a send) but ended there leaves the same deferred
    /// append; the settle check arms the follow for it too.
    ///
    /// Revert-check: making the at-bottom branch of
    /// `ChatMessagesCoordinator.finishCompensatedShiftHold` arm only holds
    /// that started at the bottom makes this test time out.
    func testCompensatedShift_notFromBottomButEndsAtBottom_armsSettleFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        var settleSleeps = 0
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in settleSleeps += 1 },
            now: { currentTime }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        // Retire the reveal follow, with the anchor offscreen mid-return.
        currentTime = 1_100
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -150,
            contentHeight: 100 + 301,
            viewportHeight: 100
        ) { _ in
            XCTFail("An expired follow must not scroll")
        }
        settleSleeps = 0
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordStep)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -301,
            contentHeight: 100 + 301,
            viewportHeight: 100,
            scrollAction: recordStep
        )
        await waitUntil { settleSleeps >= 1 }
        XCTAssertTrue(steps.isEmpty)

        currentTime += 0.2
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -301,
            contentHeight: 100 + 301 + 90,
            viewportHeight: 100,
            scrollAction: recordStep
        )

        await waitUntil { !steps.isEmpty }
        XCTAssertEqual(
            steps.first,
            .init(
                delay: 0,
                animated: false,
                logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
            )
        )
    }

    /// A shift that did not start at the bottom, with the post-send follow
    /// still live: growth that left the anchor offscreen at the settle is the
    /// follow's to absorb.
    ///
    /// Revert-check: deleting the live-follow branch from
    /// `ChatMessagesCoordinator.finishCompensatedShiftHold` makes this test
    /// time out.
    func testCompensatedShift_notFromBottomWithLiveFollow_followAbsorbsGrowthAtSettle() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        // Anchor offscreen mid-return, no growth: the live follow stays idle.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100
        ) { _ in
            XCTFail("No growth, no follow scroll")
        }
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordStep)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100 + 90,
            viewportHeight: 100,
            scrollAction: recordStep
        )
        XCTAssertTrue(steps.isEmpty)

        await waitUntil { !steps.isEmpty }
        XCTAssertEqual(
            steps.first,
            .init(
                delay: 0,
                animated: false,
                logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
            )
        )
    }

    /// Same, but the follow's grace runs out during the hold: the settle check
    /// must not slide the expired deadline back to life.
    ///
    /// Revert-check: sliding the deadline without the `now() < deadline`
    /// check in `ChatMessagesCoordinator.finishCompensatedShiftHold` revives
    /// the follow and requests a layout scroll here.
    func testCompensatedShift_notFromBottomFollowExpiresDuringHold_isNotRevived() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        var settleSleeps = 0
        var advancesClockOnSleep = false
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in
                settleSleeps += 1
                if advancesClockOnSleep {
                    currentTime += 1
                }
            },
            now: { currentTime }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100
        ) { _ in
            XCTFail("No growth, no follow scroll")
        }
        // The follow was armed at 1_000 with a 3s grace.
        currentTime = 1_002.8
        settleSleeps = 0
        advancesClockOnSleep = true
        let unexpectedScroll = expectation(description: "An expired follow must stay expired")
        unexpectedScroll.isInverted = true
        unexpectedScroll.assertForOverFulfill = false
        let failOnScroll: ChatMessagesCoordinator.BottomAnchorAction = { _ in
            unexpectedScroll.fulfill()
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: failOnScroll)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100 + 90,
            viewportHeight: 100,
            scrollAction: failOnScroll
        )

        await waitUntil { settleSleeps >= 1 }
        await fulfillment(of: [unexpectedScroll], timeout: 0.1)
    }

    /// While the settle check's animated anchor runs, a lazy re-estimate of a
    /// point or two must not trigger the freshly armed follow's unanimated
    /// jump over it (a message that arrived mid-shift snapped ~180pt in one
    /// frame in the simulator).
    ///
    /// Revert-check: emptying `ChatMessagesCoordinator.holdThroughSettleAnchor`
    /// lets the follow answer the re-estimate with a post-reveal layout scroll.
    func testCompensatedShift_settleAnchorAnimation_isNotInterruptedByFollow() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        var sleepCalls = 0
        var parksFromSleepCall = Int.max
        let settleAnchorGate = ParkedSleepGate()
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in
                sleepCalls += 1
                guard sleepCalls >= parksFromSleepCall else { return }
                while await !settleAnchorGate.isReleased(), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            },
            now: { currentTime }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)
        // Retire the reveal follow.
        currentTime = 1_100
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100
        ) { _ in
            XCTFail("An expired follow must not scroll")
        }
        // Sleep 1 is the shift's settle; sleep 2, the settle anchor's hold,
        // stays parked for the rest of the test.
        sleepCalls = 0
        parksFromSleepCall = 2
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordStep)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -301,
            contentHeight: 100 + 301 + 182,
            viewportHeight: 100,
            scrollAction: recordStep
        )
        await waitUntil { steps.count == 1 }
        XCTAssertEqual(steps.first?.logMessage, "ChatView compensated shift settle -> bottom anchor")

        // Mid-animation: the anchor is still offscreen and a row re-estimates.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -400,
            contentHeight: 100 + 301 + 182 + 2,
            viewportHeight: 100,
            scrollAction: recordStep
        )

        XCTAssertEqual(steps.count, 1)
        await settleAnchorGate.release()
    }

    /// A keyboard publishing its height in two steps: the first step's
    /// unanimated spacer growth already pushed the anchor offscreen, but the
    /// shift in flight started at the bottom and still ends there.
    ///
    /// Revert-check: dropping `isCompensatedShiftFromBottomInFlight` from the
    /// compensated early return in
    /// `ChatMessagesCoordinator.handleKeyboardHeightChange` schedules the
    /// double scroll-to-bottom again.
    func testKeyboardGrowth_secondStepDuringShiftFromBottom_requestsNoBottomAnchor() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }
        await confirmInitialBottomAnchor(coordinator)

        let unexpectedBottomAnchor = expectation(
            description: "The second keyboard step lands with the shift"
        )
        unexpectedBottomAnchor.isInverted = true
        unexpectedBottomAnchor.assertForOverFulfill = false

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483) { _ in }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -40,
            contentHeight: 100 + 301,
            viewportHeight: 100
        ) { _ in }
        coordinator.handleKeyboardHeightChange(
            oldHeight: 335,
            newHeight: 380,
            messageCount: messages.count,
            isInitialWindowLoaded: true,
            isInsetGrowthCompensated: true
        ) { _ in
            unexpectedBottomAnchor.fulfill()
        }

        await fulfillment(of: [unexpectedBottomAnchor], timeout: 0.1)
    }

    func testKeyboardChangeDuringInitialLoad_doesNotBlockReadyStateOrFutureAnimatedScrolls() async throws {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }

        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        let coordinator = ChatMessagesCoordinator(
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { nanoseconds in
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        coordinator.handleKeyboardHeightChange(
            oldHeight: 0,
            newHeight: 240,
            messageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertTrue(anchorSteps.isEmpty)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        await confirmInitialBottomAnchor(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                )
            ]
        )

        let animatedScrollCount = anchorSteps.filter {
            $0.logMessage == "ChatView animated scroll -> bottom anchor"
        }.count

        coordinator.handleMessageCountChange(
            oldCount: messages.count,
            newCount: messages.count + 1,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: messages.count,
            stabilizeBottomAnchor: true,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        ) { step in
            anchorSteps.append(step)
        }

        await waitUntil(timeout: 1.0) {
            anchorSteps.contains {
                $0.logMessage == "ChatView stabilization scroll after content change -> bottom anchor"
            }
        }

        XCTAssertEqual(
            anchorSteps.filter { $0.logMessage == "ChatView animated scroll -> bottom anchor" }.count,
            animatedScrollCount + 1
        )
    }

    func testInitialAnchor_contentGrowth_resetsRetryBudgetUntilGeometrySettles() async throws {
        // Revert-check: the growth-aware attempt reset (contentHeightIncreased /
        // viewportHeightDecreased zeroing the retry budget) in
        // ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate's pending
        // branch. Without it, the offscreen events at heights 200 and 300 burn
        // both attempts and the height-300 repeat reveals the fallback early.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        let growingHeights: [CGFloat] = [100, 200, 300]
        for height in growingHeights {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false,
                contentMinY: 0,
                contentHeight: height
            ) { step in
                anchorSteps.append(step)
            }
            XCTAssertFalse(
                coordinator.isReadyToShow,
                "Growing content must keep resetting the retry budget"
            )
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }

        // Once the content stops growing, the bounded budget must still
        // terminate: one settled offscreen repeat charges the second attempt,
        // the next reveals the fallback.
        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 300
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 300
        ) { _ in
            XCTFail("Exhausting the settled-geometry budget must not scroll again")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout retry -> bottom anchor"
                )
            ]
        )

        // Attempts-exhausted fallback must keep its original no-follow
        // contract (see testPermanentlyOffscreenInitialAnchorStopsAfterBoundedRetriesAndReveals).
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 400
        ) { _ in
            XCTFail("Attempts-exhausted fallback must not arm post-reveal following")
        }
    }

    func testInitialAnchor_anchorGeometryNeverLaidOut_doesNotChargeRetryBudget() async throws {
        // Revert-check: ChatMessagesCoordinator.InitialPass.hasObservedBottomAnchorGeometry.
        // Without the never-laid-out exemption, the four null-geometry events
        // exhaust the budget and reveal the fallback before the anchor exists.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        for _ in 0..<4 {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false,
                hasBottomAnchorGeometry: false,
                isNewestRowRealized: true,
                isShowingLatestWindow: true,
                textSize: .large
            ) { step in
                anchorSteps.append(step)
            }
            XCTAssertFalse(
                coordinator.isReadyToShow,
                "Never-laid-out anchor geometry must not consume the retry budget"
            )
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }
        XCTAssertEqual(anchorSteps.count, 4)

        // The moment real anchor geometry exists, the bounded budget applies.
        for _ in 0..<2 {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false
            ) { step in
                anchorSteps.append(step)
            }
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { _ in
            XCTFail("Exhausting laid-out-geometry retries must not scroll again")
        }
        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(anchorSteps.count, 6)
    }

    func testInitialAnchor_wallClockExpiryAfterObservedGrowth_revealsAndArmsFollow() async throws {
        // Revert-check: ChatMessagesCoordinator.InitialPass.revealDeadline.
        // Without the wall-clock terminator, growth events keep resetting the
        // budget and the transcript stays hidden past the reveal time limit;
        // without the follow arming on that path, the post-expiry growth event
        // would not re-anchor.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        for (elapsed, height) in [(0.0, CGFloat(100)), (1.0, 200), (2.0, 300)] {
            currentTime = 1_000 + elapsed
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false,
                contentMinY: 0,
                contentHeight: height
            ) { step in
                anchorSteps.append(step)
            }
            XCTAssertFalse(coordinator.isReadyToShow)
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }
        XCTAssertEqual(anchorSteps.count, 3)

        // Past the reveal time limit, still-growing content must reveal the
        // transcript rather than hold the spinner forever...
        currentTime = 1_003.2
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 400
        ) { _ in
            XCTFail("The wall-clock fallback reveal must not issue an initial scroll")
        }
        XCTAssertTrue(coordinator.isReadyToShow)

        // ...and, because the geometry signal demonstrably works (it reported
        // growth), post-reveal bottom-follow must be armed so the late growth
        // keeps re-anchoring.
        currentTime = 1_003.3
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 500
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 5
        }
        XCTAssertEqual(
            Array(anchorSteps.suffix(2)),
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout retry -> bottom anchor"
                )
            ]
        )

        coordinator.handleUserScrollInteraction()
        currentTime = 1_003.4
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 600
        ) { _ in
            XCTFail("User interaction must cancel the wall-clock-armed bottom follow")
        }
    }

    func testInitialAnchor_offscreenRecheck_isPacedByInjectedSleep() async throws {
        // Revert-check: the injected sleep(initialScrollDelay) pacing the
        // initial geometry recheck task in
        // ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate. Reverting
        // to a bare Task.yield() leaves sleepCalls empty.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var sleepCalls: [UInt64] = []
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { nanoseconds in
                sleepCalls.append(nanoseconds)
            }
        )

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in }

        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false
        ) { _ in }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        XCTAssertEqual(
            sleepCalls,
            [UInt64(UIConfig.initialScrollDelay * 1_000_000_000)]
        )
    }

    func testPostRevealBottomFollow_contentKeepsGrowing_graceSlides() async throws {
        // Revert-check: slidPostRevealFollow(extending:) and its use
        // in ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate's
        // .following / .checkingAfterScroll / .waitingForGrowth branches —
        // including the visible-anchor arms. With the fixed deadline, the
        // t=1006 growth event is silently dropped (it is past the original
        // t=1003 expiry); with only the offscreen arms slid, it is still
        // dropped (past the offscreen-only 1005.5), and the viewport strands
        // above the last message.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        // Growth inside the original grace corrects and slides the deadline
        // (offscreen arm): 1003 -> 1005.5.
        currentTime = 1_002.5
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 2
        }

        // Growth while the anchor stays visible needs no scroll but must also
        // slide (visible arm): 1005.5 -> 1006.5. Bubbles resolving in place
        // keep the follow alive without ever going offscreen.
        currentTime = 1_003.5
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -40,
            contentHeight: 180
        ) { _ in
            XCTFail("Growth with the anchor visible must not request a scroll")
        }

        // Past what the offscreen-only slide would allow (1005.5), but inside
        // the visible slide's 1006.5: growth must still re-anchor.
        currentTime = 1_006
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -40,
            contentHeight: 220
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 4
        }
        XCTAssertEqual(
            Array(anchorSteps.suffix(2)),
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout retry -> bottom anchor"
                )
            ]
        )

        // A quiet gap longer than the grace still expires the follow: sliding
        // extends the deadline only while growth keeps arriving.
        currentTime = 1_012
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: -40,
            contentHeight: 260
        ) { _ in
            XCTFail("A quiet gap past the slid grace must expire the follow")
        }
        XCTAssertEqual(anchorSteps.count, 4)
    }

    func testInitialAnchor_growthDuringRecheckWindow_stillResetsRetryBudget() async throws {
        // Revert-check: ChatMessagesCoordinator.InitialPass.didObserveGrowthDuringRecheck.
        // Growth events overwhelmingly land while the machine sits in
        // .checkingAfterScroll (entered synchronously on every probe); the
        // tracker overwrite consumes their deltas before the phase guard
        // swallows them, so without the latch the next probe sees no growth,
        // charges the budget, and the pass falls back early — reproducing the
        // original open-above-the-bottom bug.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        // Probe 1 charges an attempt and enters .checkingAfterScroll; the
        // growth event delivered synchronously afterwards lands in that
        // checking window and is swallowed — with only its latch surviving.
        var geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("An event during the recheck window must be coalesced, not scrolled")
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        // Probe 2 carries no delta of its own (the swallowed event already
        // consumed it), but the latch must reset the budget: this is still
        // the first attempt against the newest layout.
        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(
            coordinator.isReadyToShow,
            "Latched growth must keep resetting the retry budget"
        )
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        // With the growth settled and the latch spent, the bounded budget
        // still terminates.
        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("Exhausting the settled-geometry budget must not scroll again")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout retry -> bottom anchor"
                )
            ]
        )
    }

    func testPostRevealBottomFollow_growthDuringValidation_spendsLatchInsteadOfStranding() async throws {
        // Revert-check: the consumption of the growth latch
        // (`.checkingAfterScroll`'s `didObserveGrowth`, read as
        // `didLatchGrowth`) in
        // ChatMessagesCoordinator.validatePostRevealBottomScroll's
        // exhausted-attempts branch. Without it, growth swallowed while the
        // second corrective scroll's validation was in flight parks the
        // machine in .waitingForGrowth with the delta already consumed — no
        // later event re-reports it, and the viewport strands above the last
        // message by exactly that delta.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        // Growth starts a corrective pair; a further resize lands
        // synchronously inside the checking window and is latched.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("An event during the validation window must be coalesced, not scrolled")
        }

        // The exhausted first pair spends the latch on a second pair instead
        // of parking in .waitingForGrowth with the target already moved.
        await waitUntil {
            anchorSteps.count == 4
        }
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout retry -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView post-reveal layout retry -> bottom anchor"
                )
            ]
        )

        // Once the latch is spent and nothing grows, no further scrolls.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("A settled offscreen anchor must wait for growth, not scroll")
        }
        XCTAssertEqual(anchorSteps.count, 4)
    }

    func testPostRevealBottomFollow_sustainedGrowth_absoluteLifetimeCapsSliding() async throws {
        // Revert-check: the maximumPostRevealBottomFollowLifetime clamp in
        // ChatMessagesCoordinator.slidPostRevealFollow(extending:).
        // Without it, a layout whose height never converges slides the
        // deadline forever and the follow's scroll bursts never go quiet.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        // Sustained visible growth keeps sliding the deadline — but only up
        // to the absolute lifetime (arm time 1000 + 30).
        var height: CGFloat = 100
        var time: TimeInterval = 1_002
        while time <= 1_028 {
            currentTime = time
            height += 10
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: true,
                contentMinY: 0,
                contentHeight: height
            ) { _ in
                XCTFail("Growth with the anchor visible must not request a scroll")
            }
            time += 2
        }

        // Still inside the capped lifetime: growth pushing the anchor
        // offscreen re-anchors.
        currentTime = 1_029.5
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: height + 10
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 2
        }

        // Past armTime + lifetime, growth can no longer extend the follow.
        currentTime = 1_030.5
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: height + 20
        ) { _ in
            XCTFail("Growth past the absolute follow lifetime must not scroll")
        }
        XCTAssertEqual(anchorSteps.count, 2)
    }

    func testInitialAnchor_wallClockExpiryWithoutGeometry_doesNotArmFollow() async throws {
        // Revert-check: the armsBottomFollowAfterFallback:
        // hasObservedBottomAnchorGeometry argument at the wall-clock
        // completeInitialReveal call in
        // ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate. A pass
        // whose bottom anchor never laid out has an unproven geometry
        // signal; arming bottom-follow on it would drive forced scrolls off
        // phantom offscreen/growth reports after the fallback reveal.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        var currentTime: TimeInterval = 1_000
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { currentTime }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        for elapsed in [0.0, 1.0, 2.0] {
            currentTime = 1_000 + elapsed
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false,
                hasBottomAnchorGeometry: false,
                isNewestRowRealized: true,
                isShowingLatestWindow: true,
                textSize: .large
            ) { step in
                anchorSteps.append(step)
            }
            XCTAssertFalse(coordinator.isReadyToShow)
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }
        XCTAssertEqual(anchorSteps.count, 3)

        // The time limit reveals, but with the anchor never laid out the
        // geometry signal is unproven — no bottom-follow.
        currentTime = 1_003.2
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            hasBottomAnchorGeometry: false,
            isNewestRowRealized: true,
            isShowingLatestWindow: true,
            textSize: .large
        ) { _ in
            XCTFail("The wall-clock fallback reveal must not issue an initial scroll")
        }
        XCTAssertTrue(coordinator.isReadyToShow)

        currentTime = 1_003.3
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100
        ) { _ in
            XCTFail("No follow may be armed after a never-laid-out fallback")
        }
        currentTime = 1_003.4
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("Growth after a never-laid-out fallback must not scroll")
        }
        XCTAssertEqual(anchorSteps.count, 3)
    }

    func testPostRevealBottomFollow_historyScrollWhileWaitingForGrowth_cancels() async throws {
        // Revert-check: the cancelPostRevealBottomFollowForNonLayoutScroll()
        // calls in the .waitingForGrowth and .checkingAfterScroll branches of
        // ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate. Without
        // them, the growth event after the history move re-anchors and fights
        // the user's scroll position.
        // HONEST SCOPE: the second corrective scroll's validation task races
        // this test's next event, so the history-move event may land in either
        // .checkingAfterScroll or .waitingForGrowth — removing only one
        // branch's cancel can survive this test on a lucky interleaving.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        // Exhaust both post-reveal corrective scrolls to park the machine in
        // .waitingForGrowth.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 2
        }

        // The content frame moving down means the offset moved toward older
        // messages — a user scroll, not a layout change.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 40,
            contentHeight: 140
        ) { _ in
            XCTFail("A history-ward content move must not request a scroll")
        }

        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 40,
            contentHeight: 220
        ) { _ in
            XCTFail("Growth after a history-ward move must not re-anchor")
        }
        XCTAssertEqual(anchorSteps.count, 2)
    }

    func testInitialAnchor_growthDuringVisibilityConfirmation_stillResetsRetryBudget() async throws {
        // Revert-check: the growth latch in the .confirmingVisibility swallow
        // guard of ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate's
        // pending visible branch. Without it, growth landing mid-confirmation
        // is consumed by the tracker overwrite, and the offscreen probes that
        // follow charge the budget as if nothing grew.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        // Charge attempt 1, then let the recheck re-arm the probe.
        var geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        // The anchor lands and confirmation begins; a bubble then grows while
        // the confirmation timer runs. The growth event is swallowed by the
        // confirming guard — only its latch may survive.
        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 100
        ) { _ in
            XCTFail("A visible anchor must not request a scroll")
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("Growth during confirmation must be coalesced, not scrolled")
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        // The growth pushed the anchor offscreen. This probe carries no delta
        // of its own (the swallowed event consumed it); the latch must reset
        // the budget so this is attempt 1 against the newest layout.
        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(
            coordinator.isReadyToShow,
            "Latched confirmation-window growth must keep resetting the budget"
        )
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("Exhausting the settled-geometry budget must not scroll again")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout retry -> bottom anchor"
                )
            ]
        )
    }

    func testOptimisticReplyPublication_staleGrowthLatchFromPreSendFollow_doesNotLeak() async throws {
        // Revert-check: the growth latch living in
        // `PostRevealBottomFollowState.checkingAfterScroll`, which
        // handleReplyOptimisticMessagePersisted's bottom-follow re-arm
        // (`armPostSendBottomFollow`) replaces. Kept anywhere that outlives
        // the case (a stored property the re-arm does not clear, as it was
        // before it moved into the case), growth latched during a pre-send
        // validation window buys the re-armed follow an unearned corrective
        // scroll pair after its own attempts exhaust.
        // HONEST SCOPE: the re-arm's companion postRevealGeometryCheck cancel
        // is not detectable here — the parked task dies on its state guard
        // either way, and the final drive's same-key run cancels it anyway.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        // Sleep call 1 is the visibility confirmation; call 2 is the pre-send
        // follow's validation timer, which stays parked until released so the
        // send provably re-arms over a live validation window; calls 3+ are
        // the optimistic publication step delay and pass through. The actor
        // keeps the cross-executor flag reads race-free, and the parked loop
        // exits on cancellation (the re-arm cancels the parked task).
        let sleepGate = ParkedSleepGate()
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: { _ in
                let call = await sleepGate.arrive()
                if call == 2 {
                    while await !sleepGate.isReleased(), !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 10_000_000)
                    }
                }
            },
            now: { 1_000 }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        await confirmInitialBottomAnchor(coordinator)

        // Park the follow's validation task mid-sleep, then latch growth
        // into the pre-send .checkingAfterScroll window.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 140
        ) { step in
            anchorSteps.append(step)
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("An event during the validation window must be coalesced, not scrolled")
        }

        // The optimistic message persists while validation is still parked; the
        // re-arm must replace the follow cycle wholesale. The publication
        // steps landing proves the re-arm ran (it precedes them in the same
        // optimistic-publication continuation): pre-send corrective scroll
        // (1) + the reply's one publication step.
        coordinator.handleReplyOptimisticMessagePersisted(
            targetMessageID: messages.last!.objectID,
            anchorIntent: coordinator.capturePostSendAnchorIntent(),
            messageCount: messages.count,
            totalMessageCount: messages.count + 1,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 2
        }
        await sleepGate.release()

        // Drive the re-armed follow to exhaustion: exactly one corrective
        // pair. A leaked latch would spend itself on a second pair here.
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 300
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            anchorSteps.count == 4
        }
        // Negative assertion: give a leaked latch's extra pair time to land.
        try? await Task.sleep(nanoseconds: 100_000_000)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 300
        ) { _ in
            XCTFail("A settled offscreen anchor must wait for growth, not scroll")
        }
        XCTAssertEqual(anchorSteps.count, 4)
    }

    func testIsRevealRestartableFromEmpty_tracksEmptyReadinessOnly() async throws {
        // Revert-check: ChatMessagesCoordinator.isRevealRestartableFromEmpty.
        // The view consults it before releasing the initial-anchor hold on a
        // re-publish: empty-conversation readiness is the one ready state the
        // coordinator restarts a hidden reveal from, so it must not count as
        // a terminal reveal.
        // HONEST SCOPE: this pins only the accessor's truth-table. The
        // consuming release gate (`&& !coordinator.isRevealRestartableFromEmpty`
        // in ChatMessagesView.handleInitialWindowLoaded) is SwiftUI view glue
        // no unit test drives — reverting the gate alone stays green here.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in }
        )

        handleEmptyAppear(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertTrue(coordinator.isRevealRestartableFromEmpty)

        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        coordinator.handleMessageCountChange(
            oldCount: 0,
            newCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            totalMessageCount: messages.count,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertFalse(coordinator.isRevealRestartableFromEmpty)

        await confirmInitialBottomAnchor(coordinator)
        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertFalse(
            coordinator.isRevealRestartableFromEmpty,
            "A reveal completed over real rows is terminal"
        )
    }

    func testInitialAnchor_growthOnConfirmationEntry_stillResetsRetryBudget() async throws {
        // Revert-check: the growth latch on the confirmation-entry seam of
        // ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate's pending
        // visible branch (before beginInitialVisibilityConfirmation). A
        // visible event that lands the anchor can carry the very growth that
        // then pushes it back off; unlatched, the follow-up offscreen probes
        // charge the budget as if nothing grew.
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            now: { 1_000 }
        )
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { step in
            anchorSteps.append(step)
        }

        var geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100
        ) { step in
            anchorSteps.append(step)
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        // The scroll lands as a coalesced visible-plus-growth event: the
        // anchor is momentarily visible while a bubble resolves in the same
        // layout pass. Confirmation begins; the growth must be latched.
        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("A visible anchor must not request a scroll")
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        // The growth's offscreen consequence arrives with no delta of its
        // own; the latch must reset the budget.
        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(
            coordinator.isReadyToShow,
            "Latched confirmation-entry growth must keep resetting the budget"
        )
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { step in
            anchorSteps.append(step)
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 200
        ) { _ in
            XCTFail("Exhausting the settled-geometry budget must not scroll again")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout retry -> bottom anchor"
                )
            ]
        )
    }

    // MARK: - Parked past the content end

    /// iPhone-sized geometry for the past-end tests: a 1000pt transcript in
    /// a 724pt viewport sits on its content end at contentMinY -276.
    private static let parkedTestViewportHeight: CGFloat = 724
    private static let parkedTestContentHeight: CGFloat = 1000
    private static let contentEndMinY: CGFloat = -276
    /// 674pt past the end (content end at y 50): the 1pt anchor still
    /// intersects the viewport near its top, and with any composer spacer over
    /// ~33pt every bubble sits above the top edge. The blank-transcript band.
    private static let parkedPastEndMinY: CGFloat = -950
    private static let pastContentEndCorrectionStep = ChatMessagesCoordinator.BottomAnchorStep(
        delay: 0,
        animated: false,
        logMessage: "ChatView parked past content end -> bottom anchor"
    )

    /// Opening a chat intermittently showed an empty transcript, with no
    /// spinner, until the first touch. The suspected cause: the hidden pass
    /// confirmed the reveal because the 1pt anchor still intersected the
    /// viewport while the transcript sat parked past its content end.
    ///
    /// Revert-check: dropping `!isTrackedContentParkedPastEnd` from the
    /// pending reveal gate in
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` starts the
    /// visibility confirmation instead of scrolling.
    func testInitialReveal_anchorVisibleButParkedPastContentEnd_scrollsInsteadOfRevealing() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        appear(coordinator, rows: rows) { anchorSteps.append($0) }

        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY) {
            anchorSteps.append($0)
        }

        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                )
            ]
        )
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }

        // The scroll lands on the content end, which reveals as usual.
        await confirmInitialBottomAnchor(
            coordinator,
            contentMinY: Self.contentEndMinY,
            contentHeight: Self.parkedTestContentHeight,
            viewportHeight: Self.parkedTestViewportHeight
        )
        XCTAssertEqual(anchorSteps.count, 1)
    }

    /// Late layout parking the transcript during the visibility confirmation
    /// must not complete the reveal on the second sample.
    ///
    /// Revert-check: same gate as above
    /// (`!isTrackedContentParkedPastEnd` in the pending branch of
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate`); without
    /// it the validating sample reveals the parked transcript.
    func testInitialReveal_parkedDuringVisibilityValidation_scrollsInsteadOfRevealing() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        appear(coordinator, rows: rows) { anchorSteps.append($0) }

        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, contentMinY: Self.contentEndMinY) {
            anchorSteps.append($0)
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY) {
            anchorSteps.append($0)
        }

        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                )
            ]
        )
    }

    // MARK: - Tail realization (ChatTranscriptRealizationPolicy)

    private static let realizationNudgeStep = ChatMessagesCoordinator.BottomAnchorStep(
        delay: 0,
        animated: false,
        logMessage: "ChatView initial layout nudge -> second-newest row",
        kind: .realizationNudge
    )
    private static let realizationNudgeReturnStep = ChatMessagesCoordinator.BottomAnchorStep(
        delay: 0,
        animated: false,
        logMessage: "ChatView realization nudge return -> bottom anchor"
    )

    /// The anchor reads at the content end on the validating sample, but the
    /// newest row's view is not in the hierarchy (the lazy stack released it,
    /// or a republish made an unrealized row the newest, after the
    /// confirmation sample): confirming would reveal a blank transcript. The
    /// pass nudges the offset for real, scrolls back to the anchor a frame
    /// later, and re-confirms once the row is realized.
    ///
    /// Revert-check: dropping the `isNewestRowRealized` condition from the
    /// `.validatingVisibility` branch of
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` reveals on
    /// the second sample with no step.
    func testInitialReveal_newestRowUnrealizedAtValidation_nudgesInsteadOfRevealing() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        appear(coordinator, rows: rows) { anchorSteps.append($0) }

        var geometryCheckID = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, contentMinY: Self.contentEndMinY) {
            anchorSteps.append($0)
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertTrue(anchorSteps.isEmpty)

        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(
            coordinator,
            isNewestRowRealized: false,
            contentMinY: Self.contentEndMinY
        ) {
            anchorSteps.append($0)
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertEqual(anchorSteps, [Self.realizationNudgeStep])

        // The return scroll follows a frame later, then the re-probe.
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        XCTAssertEqual(
            anchorSteps,
            [Self.realizationNudgeStep, Self.realizationNudgeReturnStep]
        )
        XCTAssertFalse(coordinator.isReadyToShow)

        // With the newest row realized at the content end, the pass confirms.
        await confirmInitialBottomAnchor(
            coordinator,
            contentMinY: Self.contentEndMinY,
            contentHeight: Self.parkedTestContentHeight,
            viewportHeight: Self.parkedTestViewportHeight
        )
        XCTAssertEqual(anchorSteps.count, 2)
    }

    /// The anchor stays at the content end through the confirmation delay,
    /// but the newest row's view never enters the hierarchy: the wake-up
    /// nudges instead of validating, and the pass confirms once the row is
    /// realized.
    ///
    /// Revert-check: dropping the `isTrackedNewestRowRealized` guard from the
    /// wake-up in `ChatMessagesCoordinator.beginInitialVisibilityConfirmation`
    /// validates and reveals on the next sample without a step.
    func testInitialReveal_newestRowUnrealizedThroughConfirmation_nudgesInsteadOfValidating() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        appear(coordinator, rows: rows) { anchorSteps.append($0) }

        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(
            coordinator,
            isNewestRowRealized: false,
            contentMinY: Self.contentEndMinY
        ) {
            anchorSteps.append($0)
        }
        // The confirmation wakes (the injected sleep returns at once), finds
        // the tail unrealized, nudges, returns, and schedules the re-probe.
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [Self.realizationNudgeStep, Self.realizationNudgeReturnStep]
        )

        await confirmInitialBottomAnchor(
            coordinator,
            contentMinY: Self.contentEndMinY,
            contentHeight: Self.parkedTestContentHeight,
            viewportHeight: Self.parkedTestViewportHeight
        )
        XCTAssertEqual(anchorSteps.count, 2)
    }

    /// A probe for a trailing anchor that has never laid out is a nudge while
    /// the newest row is unrealized: scrolling to the pinned end would move
    /// nothing. The budget stays untouched, as for every never-laid-out probe.
    ///
    /// Revert-check: `ChatTranscriptRealizationPolicy.probeKind(isNewestRowRealized:)`
    /// returning `.bottomAnchor` for an unrealized row makes every first step
    /// the plain bottom-anchor scroll.
    func testInitialAnchor_anchorNeverLaidOutWithNewestRowUnrealized_probesWithNudge() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        appear(coordinator, rows: rows) { anchorSteps.append($0) }

        for probe in 0..<3 {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false,
                hasBottomAnchorGeometry: false,
                isNewestRowRealized: false,
                isShowingLatestWindow: true,
                textSize: .large
            ) { anchorSteps.append($0) }
            XCTAssertEqual(anchorSteps.dropFirst(2 * probe).first, Self.realizationNudgeStep)
            XCTAssertFalse(
                coordinator.isReadyToShow,
                "Never-laid-out probes must not consume the retry budget (probe \(probe))"
            )
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
            XCTAssertEqual(anchorSteps.count, 2 * (probe + 1))
            XCTAssertEqual(
                anchorSteps.dropFirst(2 * probe + 1).first,
                Self.realizationNudgeReturnStep
            )
        }

        // Once the tail is realized at the content end, the pass confirms.
        await confirmInitialBottomAnchor(
            coordinator,
            contentMinY: Self.contentEndMinY,
            contentHeight: Self.parkedTestContentHeight,
            viewportHeight: Self.parkedTestViewportHeight
        )
        XCTAssertEqual(anchorSteps.count, 6)
    }

    /// A pass issues at most three nudges. Growth resets the retry budget
    /// and a nudge's own re-estimation can read as growth, so without the cap
    /// a tail that never reports realized would nudge until the time limit;
    /// past it the probes are the plain bottom-anchor scroll and the budget
    /// ends the pass as before.
    ///
    /// Revert-check: `ChatMessagesCoordinator.maximumRealizationNudgesPerInitialPass`
    /// and the downgrade at the top of `continueInitialPass`; without them the
    /// fourth probe is a nudge with a return step.
    func testInitialAnchor_realizationNudges_areCappedPerPass() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        appear(coordinator, rows: rows) { anchorSteps.append($0) }

        for _ in 0..<3 {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(
                isBottomAnchorVisible: false,
                hasBottomAnchorGeometry: false,
                isNewestRowRealized: false,
                isShowingLatestWindow: true,
                textSize: .large
            ) { anchorSteps.append($0) }
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }
        XCTAssertEqual(anchorSteps.count, 6)
        XCTAssertEqual(anchorSteps.filter { $0.kind == .realizationNudge }.count, 3)

        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            hasBottomAnchorGeometry: false,
            isNewestRowRealized: false,
            isShowingLatestWindow: true,
            textSize: .large
        ) { anchorSteps.append($0) }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        XCTAssertEqual(anchorSteps.count, 7)
        XCTAssertEqual(
            anchorSteps.last,
            .init(
                delay: 0,
                animated: false,
                logMessage: "ChatView initial layout scroll -> bottom anchor"
            )
        )
        XCTAssertFalse(coordinator.isReadyToShow)
    }

    /// An offscreen anchor with the newest row in the hierarchy is the growth
    /// case (bubbles above pushed the anchor off) and keeps the plain
    /// bottom-anchor scroll, which lands on the realized anchor; no return
    /// step follows it.
    ///
    /// Revert-check: routing every probe through `.realizationNudge` in
    /// `ChatMessagesCoordinator.continueInitialPass` (or
    /// `ChatTranscriptRealizationPolicy.probeKind` returning it for a
    /// realized row) changes the step and adds the return scroll.
    func testInitialAnchor_anchorOffscreenWithNewestRowRealized_keepsBottomAnchorProbe() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        appear(coordinator, rows: rows) { anchorSteps.append($0) }

        let geometryCheckID = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(
            coordinator,
            isBottomAnchorVisible: false,
            isNewestRowRealized: true,
            contentMinY: Self.contentEndMinY
        ) {
            anchorSteps.append($0)
        }
        await waitUntil {
            coordinator.initialAnchorGeometryCheckID != geometryCheckID
        }
        XCTAssertFalse(coordinator.isReadyToShow)
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                )
            ]
        )
        XCTAssertEqual(anchorSteps.first?.kind, .bottomAnchor)
    }

    /// A revealed transcript that ends up parked past its content end is
    /// scrolled back to it. The armed bottom follow returns early for a
    /// visible anchor, so nothing else would move it.
    ///
    /// Revert-check: removing the deferred `updatePastContentEndCorrection`
    /// call from `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate`
    /// leaves the transcript parked and this test times out.
    func testPostReveal_parkedPastContentEnd_scrollsBackToContentEnd() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY) {
            steps.append($0)
        }
        await waitUntil { steps.count == 1 }
        XCTAssertEqual(steps, [Self.pastContentEndCorrectionStep])
    }

    /// Parked more than a viewport past the end, the anchor is offscreen too,
    /// but the follow answers only growth, and this is none.
    ///
    /// Revert-check: removing the deferred `updatePastContentEndCorrection`
    /// call from `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate`.
    func testPostReveal_parkedAWholeViewportPastContentEnd_scrollsBackToContentEnd() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []

        reportParkedTestGeometry(
            coordinator,
            isBottomAnchorVisible: false,
            contentMinY: Self.contentEndMinY - 800
        ) {
            steps.append($0)
        }
        await waitUntil { steps.count == 1 }
        XCTAssertEqual(steps, [Self.pastContentEndCorrectionStep])
    }

    /// The correction never scrolls under the reader's finger, but a scroll
    /// takeover does not block it once the finger lifts: moving back to the
    /// content end is what the next touch would do, not a jump into history.
    ///
    /// Revert-check: dropping `!isTrackedUserScrollInteractionActive` from
    /// `ChatMessagesCoordinator.canCorrectPastContentEnd` scrolls under the
    /// finger and fails the inverted expectation.
    func testPostReveal_parkedPastContentEndUnderFinger_waitsForRelease() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        let scrollUnderFinger = expectation(description: "No correction under the finger")
        scrollUnderFinger.isInverted = true

        coordinator.handleUserScrollInteraction()
        reportParkedTestGeometry(
            coordinator,
            isUserScrollInteractionActive: true,
            contentMinY: Self.parkedPastEndMinY
        ) { _ in
            scrollUnderFinger.fulfill()
        }
        await fulfillment(of: [scrollUnderFinger], timeout: 0.15)
        XCTAssertTrue(coordinator.isUserScrollTakeoverActive)

        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY) {
            steps.append($0)
        }
        await waitUntil { steps.count == 1 }
        XCTAssertEqual(steps, [Self.pastContentEndCorrectionStep])
    }

    /// A transcript passing through a parked-looking position on its own (a
    /// rubber-band bounce settling back onto the end) is left to finish: each
    /// update re-arms the delayed check, and an in-range update cancels it.
    ///
    /// Revert-check: the in-range `taskManager.cancel` in
    /// `ChatMessagesCoordinator.updatePastContentEndCorrection` together with
    /// the task's post-sleep `isTrackedContentParkedPastEnd` re-check.
    /// HONEST SCOPE: either one alone keeps this test green.
    func testPostReveal_parkedGeometryThatSettlesOnItsOwn_isNotCorrected() async throws {
        let correctionGate = ParkedSleepGate()
        var gatesCorrectionSleeps = false
        let (coordinator, rows) = try makeParkedTestCoordinator(
            sleep: { nanoseconds in
                guard gatesCorrectionSleeps,
                      nanoseconds == UInt64(UIConfig.initialScrollDelay * 1_000_000_000) else {
                    return
                }
                _ = await correctionGate.arrive()
                while await !correctionGate.isReleased(), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
        )
        await revealAtContentEnd(coordinator, rows: rows)
        gatesCorrectionSleeps = true
        let unexpectedCorrection = expectation(description: "A self-settling bounce is not corrected")
        unexpectedCorrection.isInverted = true
        let failOnScroll: ChatMessagesCoordinator.BottomAnchorAction = { _ in
            unexpectedCorrection.fulfill()
        }

        for minY in [Self.parkedPastEndMinY, Self.contentEndMinY - 120, Self.contentEndMinY] {
            reportParkedTestGeometry(coordinator, contentMinY: minY, scrollAction: failOnScroll)
        }
        await correctionGate.release()
        await fulfillment(of: [unexpectedCorrection], timeout: 0.15)
    }

    /// A geometry signal that keeps reading as parked after each correction
    /// must not scroll on every quiet beat; an in-range report re-arms it.
    ///
    /// Revert-check: dropping the
    /// `maximumConsecutivePastContentEndCorrections` guard from
    /// `ChatMessagesCoordinator.updatePastContentEndCorrection` lets the third
    /// report scroll again.
    func testPostReveal_geometryStuckParked_correctionsAreBounded() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { steps.append($0) }

        for expectedCount in 1...2 {
            reportParkedTestGeometry(
                coordinator,
                contentMinY: Self.parkedPastEndMinY - CGFloat(expectedCount),
                scrollAction: recordStep
            )
            await waitUntil { steps.count == expectedCount }
        }

        let thirdCorrection = expectation(description: "Corrections stop at the bound")
        thirdCorrection.isInverted = true
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY) { _ in
            thirdCorrection.fulfill()
        }
        await fulfillment(of: [thirdCorrection], timeout: 0.15)

        reportParkedTestGeometry(coordinator, contentMinY: Self.contentEndMinY, scrollAction: recordStep)
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY, scrollAction: recordStep)
        await waitUntil { steps.count == 3 }
        XCTAssertEqual(steps, Array(repeating: Self.pastContentEndCorrectionStep, count: 3))
    }

    /// The attempts-exhausted fallback reveals whatever the geometry says,
    /// parked included; the correction follows the reveal.
    ///
    /// Revert-check: replacing the `defer` around
    /// `updatePastContentEndCorrection` in
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` with a plain
    /// call at the same spot evaluates before this event completes the
    /// reveal, so no correction follows it.
    func testFallbackReveal_parkedPastContentEnd_correctsAfterReveal() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { anchorSteps.append($0) }
        appear(coordinator, rows: rows, scrollAction: recordStep)

        for _ in 0..<2 {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            reportParkedTestGeometry(
                coordinator,
                contentMinY: Self.parkedPastEndMinY,
                scrollAction: recordStep
            )
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }
        reportParkedTestGeometry(
            coordinator,
            contentMinY: Self.parkedPastEndMinY,
            scrollAction: recordStep
        )
        XCTAssertTrue(coordinator.isReadyToShow)

        await waitUntil { anchorSteps.count == 3 }
        XCTAssertEqual(
            anchorSteps,
            [
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout scroll -> bottom anchor"
                ),
                .init(
                    delay: 0,
                    animated: false,
                    logMessage: "ChatView initial layout retry -> bottom anchor"
                ),
                Self.pastContentEndCorrectionStep
            ]
        )
    }

    /// Parked reports charge the retry budget, but they are measured
    /// geometry, so the attempts-exhausted fallback they cause must still arm
    /// the bottom follow. Otherwise the async bubble growth that follows
    /// opening a chat, landing after the correction, is left below the
    /// viewport.
    ///
    /// Revert-check: passing `false` instead of
    /// `pass.didObserveParkedPastEnd` to the attempts-exhausted
    /// `completeInitialReveal` in
    /// `ChatMessagesCoordinator.continueInitialPass` leaves the
    /// follow inactive and this test times out on the growth.
    func testFallbackReveal_parkedPastContentEnd_armsBottomFollowForLaterGrowth() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        var anchorSteps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { anchorSteps.append($0) }
        appear(coordinator, rows: rows, scrollAction: recordStep)
        for _ in 0..<2 {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            reportParkedTestGeometry(
                coordinator,
                contentMinY: Self.parkedPastEndMinY,
                scrollAction: recordStep
            )
            await waitUntil {
                coordinator.initialAnchorGeometryCheckID != geometryCheckID
            }
        }
        reportParkedTestGeometry(
            coordinator,
            contentMinY: Self.parkedPastEndMinY,
            scrollAction: recordStep
        )
        await waitUntil { anchorSteps.contains(Self.pastContentEndCorrectionStep) }

        // The correction lands on the content end; then a bubble finishes
        // loading and pushes the anchor below the viewport.
        reportParkedTestGeometry(coordinator, contentMinY: Self.contentEndMinY, scrollAction: recordStep)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: Self.contentEndMinY,
            contentHeight: Self.parkedTestContentHeight + 200,
            viewportHeight: Self.parkedTestViewportHeight,
            scrollAction: recordStep
        )
        await waitUntil {
            anchorSteps.contains {
                $0.logMessage == "ChatView post-reveal layout scroll -> bottom anchor"
            }
        }
    }

    /// Leaving the chat resets the correction bound, so a transcript that
    /// used it up before a push is still corrected after the reader comes
    /// back.
    ///
    /// Revert-check: removing `consecutivePastContentEndCorrections = 0` from
    /// `ChatMessagesCoordinator.handleDisappear` keeps the bound latched
    /// across the push and this test times out.
    func testPastContentEndCorrection_boundReachedThenDisappearAndReappear_correctsAgain() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { steps.append($0) }
        for expectedCount in 1...2 {
            reportParkedTestGeometry(
                coordinator,
                contentMinY: Self.parkedPastEndMinY - CGFloat(expectedCount),
                scrollAction: recordStep
            )
            await waitUntil { steps.count == expectedCount }
        }

        coordinator.handleDisappear()
        appear(coordinator, rows: rows) { _ in
            XCTFail("Re-appearing after a completed reveal must not re-run the initial anchor")
        }
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY, scrollAction: recordStep)

        await waitUntil { steps.count == 3 }
        XCTAssertEqual(steps.last, Self.pastContentEndCorrectionStep)
    }

    /// Trackpad and mouse-wheel scrolling, and a finger resting before it
    /// moves 2pt, never trip the transcript's drag gesture; the scroll view's
    /// own phase blocks the correction instead, and its end re-runs the check
    /// because no further geometry update would.
    ///
    /// Revert-check: dropping `!isTrackedScrollPhaseUserDriven` from
    /// `ChatMessagesCoordinator.canCorrectPastContentEnd` corrects mid-phase
    /// (the inverted expectation fails); making `handleUserScrollPhaseChange`
    /// skip `updatePastContentEndCorrection` leaves the parked transcript after
    /// the phase ends (times out).
    func testPastContentEndCorrection_scrollPhaseUserDrivenWithoutDrag_waitsForPhaseEnd() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let midPhaseCorrection = expectation(description: "No correction during a user-driven scroll phase")
        midPhaseCorrection.isInverted = true
        var hasPhaseEnded = false
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
            if !hasPhaseEnded {
                midPhaseCorrection.fulfill()
            }
        }

        coordinator.handleUserScrollPhaseChange(isUserDriven: true, scrollAction: recordStep)
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY, scrollAction: recordStep)
        await fulfillment(of: [midPhaseCorrection], timeout: 0.15)

        hasPhaseEnded = true
        coordinator.handleUserScrollPhaseChange(isUserDriven: false, scrollAction: recordStep)
        await waitUntil { steps == [Self.pastContentEndCorrectionStep] }
    }

    /// A chat that is off screen (another screen pushed over it) does not
    /// scroll itself: `handleDisappear` cancelled every task, and a late
    /// report that reads as parked must not schedule a new one against the
    /// hidden transcript. The reveal survives the push, so without the
    /// visibility check nothing else would stop it.
    ///
    /// Revert-check: dropping `isVisible` from
    /// `ChatMessagesCoordinator.canCorrectPastContentEnd` corrects the hidden
    /// transcript and fails the inverted expectation.
    func testPastContentEndCorrection_parkedReportWhileDisappeared_isNotCorrected() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        let hiddenCorrection = expectation(description: "No correction while the chat is off screen")
        hiddenCorrection.isInverted = true

        coordinator.handleDisappear()
        XCTAssertTrue(coordinator.isReadyToShow)
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY) { step in
            if step == Self.pastContentEndCorrectionStep {
                hiddenCorrection.fulfill()
            }
        }
        await fulfillment(of: [hiddenCorrection], timeout: 0.15)
    }

    /// The chat can leave mid-phase (a trackpad scroll or a deceleration
    /// still running when another screen is pushed), and nothing guarantees
    /// the scroll view reports the phase ending to a view that is gone. Leaving
    /// the chat therefore clears the phase, or its latch would block every
    /// correction after the reader comes back.
    ///
    /// Revert-check: removing `isTrackedScrollPhaseUserDriven = false` from
    /// `ChatMessagesCoordinator.handleDisappear` keeps the phase latched
    /// across the push and this test times out.
    func testPastContentEndCorrection_phaseLeftUserDrivenAcrossDisappear_correctsAfterReappear() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { steps.append($0) }

        coordinator.handleUserScrollPhaseChange(isUserDriven: true, scrollAction: recordStep)
        coordinator.handleDisappear()
        appear(coordinator, rows: rows) { _ in
            XCTFail("Re-appearing after a completed reveal must not re-run the initial anchor")
        }
        XCTAssertTrue(coordinator.isReadyToShow)
        reportParkedTestGeometry(coordinator, contentMinY: Self.parkedPastEndMinY, scrollAction: recordStep)

        await waitUntil { steps == [Self.pastContentEndCorrectionStep] }
    }

    /// Geometry that is not past the end never scrolls: the bottom landing
    /// the simulator measured (content end 0.7pt below the viewport bottom), a
    /// landing a few points short, and a transcript shorter than the viewport,
    /// which the view floors to the viewport height.
    ///
    /// HONEST SCOPE: guards `ChatMessagesCoordinator.pastContentEndTolerance`
    /// and the floored-content reading of `isTrackedContentParkedPastEnd`,
    /// not a fix. The measured landing guards only the comparison's sign; it
    /// stays green at any tolerance. Revert-check: a tolerance of 2pt corrects
    /// the 3pt-short landing, the size of the two-step keyboard return's
    /// recorded miss (`ChatTranscriptOffsetShifter`), whose direction was not
    /// recorded. Each report gets its own wait, because an in-range report
    /// cancels a correction the previous one scheduled.
    func testPostReveal_contentEndWithinRoundingOrFlooredToViewport_isNotCorrected() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)

        for (label, minY) in [
            ("measured bottom landing", Self.contentEndMinY + 0.7),
            ("landing 3pt short", Self.contentEndMinY - 3)
        ] {
            let correction = expectation(description: "\(label) is not corrected")
            correction.isInverted = true
            reportParkedTestGeometry(coordinator, contentMinY: minY) { _ in
                correction.fulfill()
            }
            await fulfillment(of: [correction], timeout: 0.15)
        }

        let flooredCorrection = expectation(description: "A floored short transcript is not corrected")
        flooredCorrection.isInverted = true
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 0,
            contentHeight: Self.parkedTestViewportHeight,
            viewportHeight: Self.parkedTestViewportHeight
        ) { _ in
            flooredCorrection.fulfill()
        }
        await fulfillment(of: [flooredCorrection], timeout: 0.15)
    }

    /// A compensated shift owns the scroll until it settles, so a parked
    /// report mid-shift waits; the settle re-runs the check, because the
    /// shift's last geometry update can arrive while the hold still stands.
    ///
    /// Revert-check: dropping `!self.isHoldingForCompensatedShift` from the
    /// correction task in `ChatMessagesCoordinator.updatePastContentEndCorrection`
    /// scrolls mid-shift (the inverted expectation fails); dropping the
    /// `defer` in `finishCompensatedShiftHold` leaves the parked transcript
    /// after the settle (times out).
    func testPastContentEndCorrection_duringCompensatedShift_waitsForSettle() async throws {
        let settleGate = ParkedSleepGate()
        let (coordinator, rows) = try makeParkedTestCoordinator(
            sleep: { nanoseconds in
                // Only the shift's settle parks; the correction's delay and
                // the reveal's confirmation run through.
                guard nanoseconds != UInt64(UIConfig.initialScrollDelay * 1_000_000_000) else {
                    return
                }
                _ = await settleGate.arrive()
                while await !settleGate.isReleased(), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            },
            now: { 1_000 }
        )
        await revealAtContentEnd(coordinator, rows: rows)
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let midShiftCorrection = expectation(description: "No correction while the shift holds")
        midShiftCorrection.isInverted = true
        var isShiftSettled = false
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { step in
            steps.append(step)
            if !isShiftSettled {
                midShiftCorrection.fulfill()
            }
        }

        coordinator.handleCompensatedInsetGrowth(settlingIn: 0.483, scrollAction: recordStep)
        reportParkedTestGeometry(
            coordinator,
            contentMinY: Self.parkedPastEndMinY,
            scrollAction: recordStep
        )
        await fulfillment(of: [midShiftCorrection], timeout: 0.15)

        isShiftSettled = true
        await settleGate.release()
        await waitUntil { steps.contains(Self.pastContentEndCorrectionStep) }
    }

    /// Each correction realizes rows whose real heights come in under the
    /// lazy stack's estimates, so the report right after it already reads
    /// parked again, with shorter content. Corrections making that progress
    /// must not run out at the bound meant for a stuck signal.
    ///
    /// Revert-check: removing the shrink reset (the `if` comparing
    /// `trackedContentHeight` with `smallestParkedContentHeight`) in
    /// `ChatMessagesCoordinator.updatePastContentEndCorrection` leaves the
    /// third report at the bound and this test times out.
    func testPastContentEndCorrection_reparkedWithShrinkingContent_correctsPastBound() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator()
        await revealAtContentEnd(coordinator, rows: rows)
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { steps.append($0) }

        for (expectedCount, contentHeight) in [(1, CGFloat(1000)), (2, 900), (3, 800)] {
            reportParkedGeometry(coordinator, contentHeight: contentHeight, scrollAction: recordStep)
            await waitUntil { steps.count == expectedCount }
        }
        XCTAssertEqual(steps, Array(repeating: Self.pastContentEndCorrectionStep, count: 3))
    }

    /// Content that keeps reading parked while it alternates between two
    /// heights is a stuck signal, not progress: only a height below every
    /// height the parked stretch has seen restarts the count, so the bound
    /// still ends the corrections. Paced so that each swing reports its low
    /// and the re-estimated height back before the quiet beat fires: the
    /// correction then only ever fires at the higher height, and the low is
    /// never a corrected height. Recording lows only at correction time let
    /// that low read as new on every swing.
    ///
    /// Revert-check: dropping the `smallestParkedContentHeight =
    /// trackedContentHeight` assignment from the restart branch of
    /// `ChatMessagesCoordinator.updatePastContentEndCorrection` restarts the
    /// count on every swing back down and the inverted expectation fails.
    func testPastContentEndCorrection_parkedContentAlternatingHeights_staysBounded() async throws {
        let correctionGate = PermitGate()
        var gatesCorrectionSleeps = false
        let (coordinator, rows) = try makeParkedTestCoordinator(
            sleep: { nanoseconds in
                guard gatesCorrectionSleeps,
                      nanoseconds == UInt64(UIConfig.initialScrollDelay * 1_000_000_000) else {
                    return
                }
                await correctionGate.consume()
            }
        )
        await revealAtContentEnd(coordinator, rows: rows)
        gatesCorrectionSleeps = true
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let recordStep: ChatMessagesCoordinator.BottomAnchorAction = { steps.append($0) }

        // Swing 1 corrects at 1000 with no low recorded yet. Swing 2's 990 is
        // below it and restarts the count, recording 990; its correction fires
        // at 1000 again. Swing 3's 990 is no longer below the recorded low, so
        // its correction is the second of the restarted count: the bound.
        for expectedCount in 1...3 {
            reportParkedGeometry(coordinator, contentHeight: 1000, scrollAction: recordStep)
            reportParkedGeometry(coordinator, contentHeight: 990, scrollAction: recordStep)
            reportParkedGeometry(coordinator, contentHeight: 1000, scrollAction: recordStep)
            await correctionGate.grant()
            await waitUntil { steps.count == expectedCount }
        }
        XCTAssertEqual(steps, Array(repeating: Self.pastContentEndCorrectionStep, count: 3))

        let fourthCorrection = expectation(description: "990 is no new low")
        fourthCorrection.isInverted = true
        let failOnScroll: ChatMessagesCoordinator.BottomAnchorAction = { _ in
            fourthCorrection.fulfill()
        }
        reportParkedGeometry(coordinator, contentHeight: 990, scrollAction: failOnScroll)
        reportParkedGeometry(coordinator, contentHeight: 1000, scrollAction: failOnScroll)
        await correctionGate.grant()
        await fulfillment(of: [fourthCorrection], timeout: 0.15)
        XCTAssertEqual(steps.count, 3)
    }

    /// The pass's time limit is otherwise evaluated only by a geometry
    /// report. If none arrives (a dropped SwiftUI delivery), the watchdog
    /// must still reveal the transcript once the limit has passed, instead of
    /// leaving it behind the spinner's cover, which takes every touch.
    ///
    /// Revert-check: removing the `armInitialRevealWatchdog` call from
    /// `ChatMessagesCoordinator.performInitialScroll` leaves the transcript
    /// hidden and this test times out.
    func testInitialRevealWatchdog_noGeometryReportByTimeLimit_revealsTranscript() async throws {
        let watchdogGate = ParkedSleepGate()
        let watchdogWaits = WatchdogWaitRecorder()
        var currentTime: TimeInterval = 1_000
        let (coordinator, rows) = try makeParkedTestCoordinator(
            now: { currentTime },
            watchdogSleep: { nanoseconds in
                await watchdogWaits.record(nanoseconds)
                while await !watchdogGate.isReleased(), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
        )
        appear(coordinator, rows: rows) { _ in
            XCTFail("Without geometry nothing may scroll")
        }
        XCTAssertFalse(coordinator.isReadyToShow)

        // No geometry report follows the appear.
        currentTime = 1_003.5
        await watchdogGate.release()

        await waitUntil { coordinator.isReadyToShow }
        // The 3s time limit plus the 1s grace, in one sleep (a watchdog armed
        // with the grace dropped, or in seconds, would reveal here just the
        // same); the clock is already past the limit when it returns, so
        // nothing re-arms. The trailing 1s is the post-reveal audit, which
        // the reveal schedules on the same `watchdogSleep`; it is awaited so
        // the sequence is read after it has been recorded, not raced.
        await watchdogWaits.waitForRecordedCount(2)
        let waits = await watchdogWaits.nanoseconds
        XCTAssertEqual(waits, [4_000_000_000, 1_000_000_000])
    }

    /// A watchdog that wakes before the time limit leaves the pass to the
    /// geometry reports.
    ///
    /// Revert-check: dropping the `self.now() >= deadline` guard from
    /// `ChatMessagesCoordinator.armInitialRevealWatchdog` reveals as soon as
    /// the watchdog wakes and the inverted expectation fails.
    func testInitialRevealWatchdog_wakesBeforeTimeLimit_keepsTranscriptHidden() async throws {
        let (coordinator, rows) = try makeParkedTestCoordinator(
            now: { 1_000 },
            watchdogSleep: { _ in }
        )
        let revealed = expectation(description: "No reveal before the time limit")
        revealed.isInverted = true
        let cancellable = coordinator.$isReadyToShow.sink { isReady in
            if isReady { revealed.fulfill() }
        }
        defer { cancellable.cancel() }

        appear(coordinator, rows: rows) { _ in
            XCTFail("Without geometry nothing may scroll")
        }
        await fulfillment(of: [revealed], timeout: 0.15)
        XCTAssertFalse(coordinator.isReadyToShow)
    }

    /// A watchdog whose sleep returns before the deadline on the
    /// coordinator's clock (`systemUptime` stops while the device sleeps; the
    /// sleep's clock need not) re-arms once for the time left instead of
    /// giving up, so a pass with no geometry reports still reveals.
    ///
    /// Revert-check: removing the re-arm (the `remaining > 0` sleep) from
    /// `ChatMessagesCoordinator.armInitialRevealWatchdog` leaves the
    /// transcript hidden and this test times out.
    func testInitialRevealWatchdog_wakesEarly_reArmsForRemainingTimeThenReveals() async throws {
        let watchdogWaits = WatchdogWaitRecorder()
        var currentTime: TimeInterval = 1_000
        let (coordinator, rows) = try makeParkedTestCoordinator(
            now: { currentTime },
            watchdogSleep: { nanoseconds in
                await watchdogWaits.record(nanoseconds)
                // The 4s sleep returns 0.5s short of the 3s deadline on the
                // coordinator's clock; the re-armed sleep returns past it.
                let returnedSleeps = await watchdogWaits.nanoseconds.count
                currentTime = returnedSleeps == 1 ? 1_002.5 : 1_003.2
            }
        )
        appear(coordinator, rows: rows) { _ in
            XCTFail("Without geometry nothing may scroll")
        }

        await waitUntil { coordinator.isReadyToShow }
        // The trailing 1s is the post-reveal audit, scheduled by the reveal on
        // the same `watchdogSleep` (its call leaves the clock past the deadline
        // too, which changes nothing after the reveal).
        await watchdogWaits.waitForRecordedCount(3)
        let waits = await watchdogWaits.nanoseconds
        XCTAssertEqual(waits, [4_000_000_000, 500_000_000, 1_000_000_000])
    }

    func testInitialReveal_confirmationAfterAProbe_waitsOnlyTheRestOfTheMinimum() async throws {
        var clock: TimeInterval = 100
        var waits: [UInt64] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(
            pinsContentEndWhileHidden: true,
            sleep: { nanos in waits.append(nanos); clock += Double(nanos) / 1_000_000_000 },
            now: { clock }
        )
        appear(coordinator, rows: rows) { _ in }
        let check = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, isBottomAnchorVisible: false,
                                 isNewestRowRealized: false, contentMinY: Self.contentEndMinY) { _ in }
        await waitUntil { coordinator.initialAnchorGeometryCheckID != check }
        await confirmInitialBottomAnchor(coordinator, contentMinY: Self.contentEndMinY,
                                         contentHeight: Self.parkedTestContentHeight,
                                         viewportHeight: Self.parkedTestViewportHeight)
        XCTAssertEqual(waits.count, 3)
        XCTAssertEqual(Double(waits[2]) / 1_000_000_000, 0.10, accuracy: 0.001)
    }

    func testInitialReveal_nudgeReturnWithNoReport_rechecksAfterTwoFrames() async throws {
        var waits: [UInt64] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(
            pinsContentEndWhileHidden: true, sleep: { waits.append($0) }
        )
        appear(coordinator, rows: rows) { _ in }
        let check = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, isBottomAnchorVisible: false,
                                 isNewestRowRealized: false, contentMinY: Self.contentEndMinY) { _ in }
        await waitUntil { coordinator.initialAnchorGeometryCheckID != check }
        XCTAssertEqual(waits, [UInt64(UIConfig.postSendLayoutCommitDelay * 1_000_000_000),
                               UInt64(2 * UIConfig.postSendLayoutCommitDelay * 1_000_000_000)])
    }

    func testInitialReveal_firstVisibleReport_stillWaitsTheMinimumFromThePassStart() async throws {
        var clock: TimeInterval = 100
        var waits: [UInt64] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(
            pinsContentEndWhileHidden: true,
            sleep: { nanos in waits.append(nanos); clock += Double(nanos) / 1_000_000_000 },
            now: { clock }
        )
        appear(coordinator, rows: rows) { _ in }
        clock += 0.02
        await confirmInitialBottomAnchor(coordinator)
        XCTAssertEqual(waits.count, 1)
        XCTAssertEqual(Double(waits[0]) / 1_000_000_000, 0.13, accuracy: 0.001)
    }

    func testInitialReveal_withoutPinnedEnd_keepsTheFullConfirmation() async throws {
        var clock: TimeInterval = 100
        var waits: [UInt64] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(
            pinsContentEndWhileHidden: false,
            sleep: { nanos in waits.append(nanos); clock += Double(nanos) / 1_000_000_000 },
            now: { clock }
        )
        appear(coordinator, rows: rows) { _ in }
        clock += 0.12
        await confirmInitialBottomAnchor(coordinator)
        XCTAssertEqual(waits, [UInt64(UIConfig.initialScrollDelay * 1_000_000_000)])
    }

    func testInitialReveal_firstReportNudge_thenLateRealization_logsNoSecondNudge() async throws {
        let confirmationGate = ParkedSleepGate()
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        var steps: [ChatMessagesCoordinator.BottomAnchorStep] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(
            pinsContentEndWhileHidden: true,
            sleep: { nanos in
                if nanos > UInt64(2 * UIConfig.postSendLayoutCommitDelay * 1_000_000_000) {
                    _ = await confirmationGate.arrive()
                    while await !confirmationGate.isReleased(), !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000)
                    }
                }
            },
            onInitialReveal: { outcomes.append($0) }
        )
        appear(coordinator, rows: rows) { steps.append($0) }
        let firstCheck = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, isBottomAnchorVisible: false,
                                 isNewestRowRealized: false, contentMinY: Self.contentEndMinY) { steps.append($0) }
        await waitUntil { coordinator.initialAnchorGeometryCheckID != firstCheck }
        let confirmationCheck = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, isNewestRowRealized: false,
                                 contentMinY: Self.contentEndMinY) { steps.append($0) }
        let deadline = Date().addingTimeInterval(2)
        while await confirmationGate.arrivalCount() < 1, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        let arrivals = await confirmationGate.arrivalCount()
        XCTAssertEqual(arrivals, 1)
        reportParkedTestGeometry(coordinator, isNewestRowRealized: true,
                                 contentMinY: Self.contentEndMinY) { steps.append($0) }
        await confirmationGate.release()
        await waitUntil { coordinator.initialAnchorGeometryCheckID != confirmationCheck }
        reportParkedTestGeometry(coordinator, contentMinY: Self.contentEndMinY) { steps.append($0) }
        XCTAssertEqual(outcomes, [.confirmed(realizationNudges: 1)])
    }

    func testInitialReveal_nudgeReturnLandingAFrameLate_stillConfirms() async throws {
        let returnGate = ParkedSleepGate()
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(
            pinsContentEndWhileHidden: true,
            sleep: { nanos in
                if nanos == UInt64(2 * UIConfig.postSendLayoutCommitDelay * 1_000_000_000) {
                    _ = await returnGate.arrive()
                    while await !returnGate.isReleased(), !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000)
                    }
                }
            },
            onInitialReveal: { outcomes.append($0) }
        )
        appear(coordinator, rows: rows) { _ in }
        let firstCheck = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, isBottomAnchorVisible: false,
                                 isNewestRowRealized: false, contentMinY: Self.contentEndMinY) { _ in }
        let deadline = Date().addingTimeInterval(2)
        while await returnGate.arrivalCount() < 1, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        let arrivals = await returnGate.arrivalCount()
        XCTAssertEqual(arrivals, 1)
        await returnGate.release()
        await waitUntil { coordinator.initialAnchorGeometryCheckID != firstCheck }
        // The return's visible report arrives after the scheduled re-read.
        await confirmInitialBottomAnchor(coordinator, contentMinY: Self.contentEndMinY,
                                         contentHeight: Self.parkedTestContentHeight,
                                         viewportHeight: Self.parkedTestViewportHeight)
        XCTAssertEqual(outcomes, [.confirmed(realizationNudges: 1)])
    }

    // MARK: - Reveal outcome

    /// A pass that sees the anchor and the newest row through its
    /// stabilization reports `.confirmed`, once, after it has revealed.
    ///
    /// Revert-check: reporting `.timeLimitReached` for every reveal in
    /// `ChatMessagesCoordinator.completeInitialReveal` (in place of its
    /// `outcome`) fails the comparison.
    func testRevealOutcome_confirmedPass_reportsConfirmedOnceAfterTheReveal() async throws {
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        var wasReadyAtReport: [Bool] = []
        // Weak: the coordinator holds this closure, and a strong box would keep it alive past
        // the test.
        weak var coordinatorForReport: ChatMessagesCoordinator?
        let (coordinator, rows) = try makeParkedTestCoordinator(onInitialReveal: { outcome in
            outcomes.append(outcome)
            wasReadyAtReport.append(coordinatorForReport?.isReadyToShow ?? false)
        })
        coordinatorForReport = coordinator

        appear(coordinator, rows: rows) { _ in
            XCTFail("A visible initial anchor must not request a scroll")
        }
        XCTAssertEqual(outcomes, [], "Nothing is reported before the reveal")
        await confirmInitialBottomAnchor(coordinator)

        XCTAssertEqual(outcomes, [.confirmed(realizationNudges: 0)])
        XCTAssertEqual(wasReadyAtReport, [true], "Reported once `isReadyToShow` is published")
    }

    /// A pass that had to nudge the newest row into the hierarchy before it
    /// confirmed says so: a runtime that leaves the tail unrealized and is
    /// rescued by the nudge reads differently from one that realizes it.
    ///
    /// Revert-check: `.confirmed(realizationNudges: 0)` in place of
    /// `pass.realizationNudgesIssued` at the confirming call in
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` fails the
    /// comparison.
    func testRevealOutcome_confirmedAfterANudge_reportsOneNudge() async throws {
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(onInitialReveal: { outcomes.append($0) })
        appear(coordinator, rows: rows) { _ in }

        var geometryCheckID = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, contentMinY: Self.contentEndMinY) { _ in }
        await waitUntil { coordinator.initialAnchorGeometryCheckID != geometryCheckID }
        geometryCheckID = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(
            coordinator,
            isNewestRowRealized: false,
            contentMinY: Self.contentEndMinY
        ) { _ in }
        await waitUntil { coordinator.initialAnchorGeometryCheckID != geometryCheckID }
        await confirmInitialBottomAnchor(
            coordinator,
            contentMinY: Self.contentEndMinY,
            contentHeight: Self.parkedTestContentHeight,
            viewportHeight: Self.parkedTestViewportHeight
        )

        XCTAssertEqual(outcomes, [.confirmed(realizationNudges: 1)])
    }

    /// Offscreen reports with no growth spend the retry budget, and the
    /// reveal that ends it reports `.attemptsExhausted`.
    ///
    /// Revert-check: `outcome: .attemptsExhausted` in the budget branch of
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` replaced by
    /// `.confirmed` fails the comparison.
    func testRevealOutcome_retryBudgetSpent_reportsAttemptsExhausted() async throws {
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(onInitialReveal: { outcomes.append($0) })
        appear(coordinator, rows: rows) { _ in }

        for _ in 0..<2 {
            let geometryCheckID = coordinator.initialAnchorGeometryCheckID
            coordinator.handleBottomAnchorGeometryUpdate(isBottomAnchorVisible: false) { _ in }
            await waitUntil { coordinator.initialAnchorGeometryCheckID != geometryCheckID }
        }
        coordinator.handleBottomAnchorGeometryUpdate(isBottomAnchorVisible: false) { _ in }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(outcomes, [.attemptsExhausted])
    }

    /// A geometry report after the pass's wall-clock deadline reveals it and
    /// reports `.timeLimitReached`.
    ///
    /// Revert-check: `outcome: .timeLimitReached` in the deadline branch of
    /// `ChatMessagesCoordinator.handleBottomAnchorGeometryUpdate` replaced by
    /// `.attemptsExhausted` fails the comparison.
    func testRevealOutcome_reportPastTheDeadline_reportsTimeLimitReached() async throws {
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        var currentTime: TimeInterval = 1_000
        let (coordinator, rows) = try makeParkedTestCoordinator(
            now: { currentTime },
            onInitialReveal: { outcomes.append($0) }
        )
        appear(coordinator, rows: rows) { _ in }

        currentTime = 1_003.2
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100
        ) { _ in
            XCTFail("The time-limit reveal must not scroll")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(outcomes, [.timeLimitReached])
    }

    func testRevealMetrics_deadlineAfterNudge_reportsActualNudgeCount() async throws {
        var clock: TimeInterval = 1_000
        var reports: [(ChatMessagesCoordinator.InitialRevealOutcome, Int)] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(
            now: { clock },
            onInitialRevealMetrics: { reports.append(($0, $1)) }
        )
        appear(coordinator, rows: rows) { _ in }
        let check = coordinator.initialAnchorGeometryCheckID
        reportParkedTestGeometry(coordinator, isBottomAnchorVisible: false,
                                 isNewestRowRealized: false, contentMinY: Self.contentEndMinY) { _ in }
        await waitUntil { coordinator.initialAnchorGeometryCheckID != check }
        clock += 4
        reportParkedTestGeometry(coordinator, isBottomAnchorVisible: false,
                                 isNewestRowRealized: false, contentMinY: Self.contentEndMinY) { _ in }
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first?.0, .timeLimitReached)
        XCTAssertEqual(reports.first?.1, 1)
    }

    /// A pass that no geometry report reaches by its deadline is revealed by
    /// its watchdog, which reports `.watchdog`.
    ///
    /// Revert-check: `outcome: .watchdog` in
    /// `ChatMessagesCoordinator.armInitialRevealWatchdog` replaced by
    /// `.timeLimitReached` fails the comparison.
    func testRevealOutcome_noGeometryByTheDeadline_reportsWatchdog() async throws {
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let watchdogGate = ParkedSleepGate()
        var currentTime: TimeInterval = 1_000
        let (coordinator, rows) = try makeParkedTestCoordinator(
            now: { currentTime },
            watchdogSleep: { _ in
                while await !watchdogGate.isReleased(), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            },
            onInitialReveal: { outcomes.append($0) }
        )
        appear(coordinator, rows: rows) { _ in
            XCTFail("Without geometry nothing may scroll")
        }

        currentTime = 1_003.5
        await watchdogGate.release()
        await waitUntil { coordinator.isReadyToShow }

        XCTAssertEqual(outcomes, [.watchdog])
    }

    /// A drag during the pass reveals the transcript at once and reports
    /// `.userScroll`; a second drag, with the transcript revealed, reports
    /// nothing.
    ///
    /// Revert-check: dropping `onInitialReveal(.userScroll)` from
    /// `ChatMessagesCoordinator.handleUserScrollInteraction` fails the
    /// comparison.
    func testRevealOutcome_userScrollDuringThePass_reportsUserScrollOnce() async throws {
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(onInitialReveal: { outcomes.append($0) })
        appear(coordinator, rows: rows) { _ in }
        XCTAssertFalse(coordinator.isReadyToShow)

        coordinator.handleUserScrollInteraction()
        coordinator.handleUserScrollInteraction()

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(outcomes, [.userScroll])
    }

    /// A conversation with no messages is revealed with nothing to anchor and
    /// reports `.emptyConversation`; the pass its first message restarts
    /// reports again when it reveals.
    ///
    /// Revert-check: dropping `onInitialReveal(.emptyConversation)` from
    /// `ChatMessagesCoordinator.startInitialAnchorIfPossible` fails the first
    /// comparison.
    func testRevealOutcome_emptyConversationThenFirstMessage_reportsEachReveal() async throws {
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let (coordinator, rows) = try makeParkedTestCoordinator(onInitialReveal: { outcomes.append($0) })
        coordinator.handleAppear(
            messageCount: 0,
            lastMessage: nil,
            visibleMessages: [],
            senderGroupingMessages: [],
            totalMessageCount: 0,
            isInitialWindowLoaded: true
        ) { _ in }
        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(outcomes, [.emptyConversation])

        coordinator.handleMessageCountChange(
            oldCount: 0,
            newCount: rows.count,
            lastMessage: nil,
            visibleMessages: rows,
            totalMessageCount: rows.count,
            stabilizeBottomAnchor: false,
            isInitialWindowLoaded: true,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: false
        ) { _ in }
        XCTAssertFalse(coordinator.isReadyToShow, "The first message restarts a hidden pass")
        await confirmInitialBottomAnchor(coordinator)

        XCTAssertEqual(outcomes, [.emptyConversation, .confirmed(realizationNudges: 0)])
    }

    /// A top-anchored presentation reveals its rows without a pass and
    /// reports `.revealedAtTop`.
    ///
    /// Revert-check: dropping `onInitialReveal(.revealedAtTop)` from
    /// `ChatMessagesCoordinator.startInitialAnchorIfPossible` fails the
    /// comparison.
    func testRevealOutcome_topPresentation_reportsRevealedAtTop() throws {
        var outcomes: [ChatMessagesCoordinator.InitialRevealOutcome] = []
        let (_, messages) = try makeConversationWithMessages(senderEmails: ["first@example.com"])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = ChatMessagesCoordinator(
            initialPresentationAnchor: .top,
            pinsContentEndWhileHidden: false,
            loadLatestWindowIfNeeded: { _ in },
            markConversationAsReadIfNeeded: {},
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: { _ in },
            onInitialReveal: { outcomes.append($0) }
        )

        appear(coordinator, rows: rows) { _ in
            XCTFail("A top-anchored reveal must not scroll")
        }

        XCTAssertTrue(coordinator.isReadyToShow)
        XCTAssertEqual(outcomes, [.revealedAtTop])
    }

    private func makeParkedTestCoordinator(
        pinsContentEndWhileHidden: Bool = false,
        sleep: @escaping ChatMessagesCoordinator.Sleep = { _ in },
        now: @escaping ChatMessagesCoordinator.Now = {
            ProcessInfo.processInfo.systemUptime
        },
        watchdogSleep: @escaping ChatMessagesCoordinator.Sleep = ChatMessagesCoordinator.systemSleep,
        onInitialReveal: @escaping @MainActor (ChatMessagesCoordinator.InitialRevealOutcome) -> Void = { _ in },
        onInitialRevealMetrics: @escaping @MainActor (ChatMessagesCoordinator.InitialRevealOutcome, Int) -> Void = { _, _ in }
    ) throws -> (ChatMessagesCoordinator, [ChatMessageRowModel]) {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let coordinator = makeUnreadCoordinator(
            pinsContentEndWhileHidden: pinsContentEndWhileHidden,
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            sleep: sleep,
            now: now,
            watchdogSleep: watchdogSleep,
            onInitialReveal: onInitialReveal,
            onInitialRevealMetrics: onInitialRevealMetrics
        )
        return (coordinator, messages.map { ChatMessageRowModelMapper.map($0) })
    }

    private func appear(
        _ coordinator: ChatMessagesCoordinator,
        rows: [ChatMessageRowModel],
        scrollAction: @escaping ChatMessagesCoordinator.BottomAnchorAction
    ) {
        coordinator.handleAppear(
            messageCount: rows.count,
            lastMessage: nil,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: rows.count,
            isInitialWindowLoaded: true,
            scrollAction: scrollAction
        )
    }

    private func revealAtContentEnd(
        _ coordinator: ChatMessagesCoordinator,
        rows: [ChatMessageRowModel],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        appear(coordinator, rows: rows) { _ in
            XCTFail("A visible initial anchor must not request a scroll", file: file, line: line)
        }
        await confirmInitialBottomAnchor(
            coordinator,
            contentMinY: Self.contentEndMinY,
            contentHeight: Self.parkedTestContentHeight,
            viewportHeight: Self.parkedTestViewportHeight,
            file: file,
            line: line
        )
    }

    private func reportParkedTestGeometry(
        _ coordinator: ChatMessagesCoordinator,
        isBottomAnchorVisible: Bool = true,
        isNewestRowRealized: Bool = true,
        isUserScrollInteractionActive: Bool = false,
        contentMinY: CGFloat,
        scrollAction: @escaping ChatMessagesCoordinator.BottomAnchorAction
    ) {
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: isBottomAnchorVisible,
            isNewestRowRealized: isNewestRowRealized,
            isUserScrollInteractionActive: isUserScrollInteractionActive,
            contentMinY: contentMinY,
            contentHeight: Self.parkedTestContentHeight,
            viewportHeight: Self.parkedTestViewportHeight,
            scrollAction: scrollAction
        )
    }

    /// A parked report (content end at y 50, the 1pt anchor still visible
    /// near the viewport top) with the given content height, for the tests
    /// whose transcript re-measures between reports.
    private func reportParkedGeometry(
        _ coordinator: ChatMessagesCoordinator,
        contentHeight: CGFloat,
        scrollAction: @escaping ChatMessagesCoordinator.BottomAnchorAction
    ) {
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: 50 - contentHeight,
            contentHeight: contentHeight,
            viewportHeight: Self.parkedTestViewportHeight,
            scrollAction: scrollAction
        )
    }

    private func makeConversationWithMessages(
        senderEmails: [String]
    ) throws -> (Conversation, [Message]) {
        let conversation = ConversationBuilder()
            .visible()
            .recentlyActive()
            .build(in: viewContext)

        var messages: [Message] = []
        for (index, senderEmail) in senderEmails.enumerated() {
            let message = MessageBuilder()
                .withId("chat-message-\(index)")
                .withSubject("Message \(index)")
                .withDate(Date(timeIntervalSince1970: TimeInterval(index)))
                .withSender(email: senderEmail)
                .inConversation(conversation)
                .build(in: viewContext)
            messages.append(message)
        }

        try viewContext.save()
        return (conversation, messages)
    }

    /// The text-size tests' clock, which the coordinator reads through its `now`.
    private final class TextSizeTestClock {
        var now: TimeInterval = 1_000
    }

    private static let postRevealLayoutScroll = ChatMessagesCoordinator.BottomAnchorStep(
        delay: 0,
        animated: false,
        logMessage: "ChatView post-reveal layout scroll -> bottom anchor"
    )

    /// A revealed transcript whose reveal follow has expired, at rest with the bottom anchor on
    /// screen under the default text size: content 300 points tall from -200 in a 100-point
    /// viewport, so its end is the viewport's bottom.
    private func makeRevealedCoordinatorAtRestWithExpiredFollow(
        clock: TextSizeTestClock,
        loadLatestWindowIfNeeded: @escaping (Int?) async -> Void = { _ in },
        sleep: @escaping ChatMessagesCoordinator.Sleep = { _ in },
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> ChatMessagesCoordinator {
        let (_, messages) = try makeConversationWithMessages(senderEmails: [
            "first@example.com",
            "second@example.com"
        ])
        let rows = messages.map { ChatMessageRowModelMapper.map($0) }
        let coordinator = makeUnreadCoordinator(
            markConversationAsReadIfNeeded: {},
            markUnreadInboxMessagesAsReadIfNeeded: { _ in },
            loadLatestWindowIfNeeded: loadLatestWindowIfNeeded,
            sleep: sleep,
            now: { clock.now }
        )
        coordinator.handleAppear(
            messageCount: messages.count,
            lastMessage: messages.last,
            visibleMessages: rows,
            senderGroupingMessages: rows,
            totalMessageCount: messages.count,
            isInitialWindowLoaded: true
        ) { _ in
            XCTFail("A visible initial anchor must not request a scroll", file: file, line: line)
        }
        await confirmInitialBottomAnchor(coordinator, file: file, line: line)

        clock.now += 3.1
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: -200,
            contentHeight: 300,
            textSize: .large
        ) { _ in
            XCTFail("An expired follow must not answer growth", file: file, line: line)
        }
        return coordinator
    }

    private func makeUnreadCoordinator(
        pinsContentEndWhileHidden: Bool = false,
        markConversationAsReadIfNeeded: @escaping () -> Void,
        markUnreadInboxMessagesAsReadIfNeeded: @escaping ([NSManagedObjectID]) -> Void,
        markedUnreadInboxMessageIDs: (([NSManagedObjectID]) -> [NSManagedObjectID])? = nil,
        announceArrivals: @escaping ([NSManagedObjectID]) -> Void = { _ in },
        announcer: ChatAnnouncer? = nil,
        loadLatestWindowIfNeeded: @escaping (Int?) async -> Void = { _ in },
        sleep: @escaping ChatMessagesCoordinator.Sleep = { _ in },
        now: @escaping ChatMessagesCoordinator.Now = {
            ProcessInfo.processInfo.systemUptime
        },
        ensureVisibleMessage: @escaping ChatMessagesCoordinator.MessageVisibilityEnsurer = {
            _ in true
        },
        isMessagePublished: @escaping ChatMessagesCoordinator.MessagePublicationCheck = {
            _ in false
        },
        watchdogSleep: @escaping ChatMessagesCoordinator.Sleep = ChatMessagesCoordinator.systemSleep,
        onInitialReveal: @escaping @MainActor (ChatMessagesCoordinator.InitialRevealOutcome) -> Void = { _ in },
        onInitialRevealMetrics: @escaping @MainActor (ChatMessagesCoordinator.InitialRevealOutcome, Int) -> Void = { _, _ in }
    ) -> ChatMessagesCoordinator {
        ChatMessagesCoordinator(
            pinsContentEndWhileHidden: pinsContentEndWhileHidden,
            loadLatestWindowIfNeeded: loadLatestWindowIfNeeded,
            markConversationAsReadIfNeeded: markConversationAsReadIfNeeded,
            markUnreadInboxMessagesAsReadIfNeeded: markUnreadInboxMessagesAsReadIfNeeded,
            markedUnreadInboxMessageIDs: markedUnreadInboxMessageIDs,
            announceArrivals: announceArrivals,
            announcer: announcer,
            initializeReplyingTo: { _ in },
            updateReplyingToIfNewSubject: { _ in },
            loadResolvedDisplayName: {},
            prefetchSenderContacts: { _ in },
            cancelPrefetch: {},
            loadSenderGroupingKeys: { _ in [:] },
            sleep: sleep,
            now: now,
            ensureVisibleMessage: ensureVisibleMessage,
            isMessagePublished: isMessagePublished,
            watchdogSleep: watchdogSleep,
            onInitialReveal: onInitialReveal,
            onInitialRevealMetrics: onInitialRevealMetrics
        )
    }

    /// The bottom anchor reads offscreen with the content height unchanged
    /// from `confirmInitialBottomAnchor`'s default, as after a just-published
    /// row pushed it below the viewport — without the growth that would
    /// trigger an armed bottom follow.
    private func reportBottomAnchorOffscreenWithoutGrowth(
        _ coordinator: ChatMessagesCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: false,
            contentMinY: 0,
            contentHeight: 100,
            viewportHeight: 100
        ) { _ in
            XCTFail("An offscreen report without growth must not scroll", file: file, line: line)
        }
    }

    /// The user's just-sent reply as the optimistic save leaves it: from me,
    /// with the deterministic RFC Message-ID that encodes its own ID
    /// (`OutboundSendDeliveryState.localOptimisticMessageID`).
    private func makeLocalOptimisticReply(
        in conversation: Conversation,
        date: TimeInterval
    ) throws -> Message {
        let optimisticID = UUID().uuidString
        let reply = MessageBuilder()
            .withId(optimisticID)
            .withDate(Date(timeIntervalSince1970: date))
            .fromMe()
            .inConversation(conversation)
            .build(in: viewContext)
        reply.messageId = MimeBuilder.messageId(forOptimisticMessageID: optimisticID)
        try viewContext.save()
        XCTAssertNotNil(OutboundSendDeliveryState.localOptimisticMessageID(for: reply))
        return reply
    }

    private func makeMessageObjectID(_ id: String) -> NSManagedObjectID {
        MessageBuilder()
            .withId(id)
            .build(in: viewContext)
            .objectID
    }

    private func handleEmptyAppear(_ coordinator: ChatMessagesCoordinator) {
        coordinator.handleAppear(
            messageCount: 0,
            lastMessage: nil,
            visibleMessages: [],
            senderGroupingMessages: [],
            totalMessageCount: 0,
            isInitialWindowLoaded: true
        ) { _ in }
    }

    /// Takes `messageIDs` through an arrival's three steps with the transcript at the bottom
    /// of its latest window and nobody able to look at the chat at the layout, which holds
    /// them for the return (`ChatMessagesCoordinator.handleChatActiveAndUncoveredChange`).
    private func showArrivalWithNobodyLooking(
        _ messageIDs: [NSManagedObjectID],
        on coordinator: ChatMessagesCoordinator
    ) {
        let event = VirtualScrollInsertedMessageEvent(id: UUID(), messageIDs: messageIDs)
        coordinator.handleInsertedVisibleMessageEvent(
            event,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: true
        )
        handleRefreshAndLayout(
            coordinator,
            event: event,
            messageIDsInLatestWindow: messageIDs,
            isChatActiveAtLayout: false
        )
    }

    private func handleRefreshAndLayout(
        _ coordinator: ChatMessagesCoordinator,
        event: VirtualScrollInsertedMessageEvent,
        messageIDsInLatestWindow: [NSManagedObjectID],
        isChatActiveAtLayout: Bool = true,
        isBottomAnchorVisible: Bool = true
    ) {
        let layoutID = UUID()
        coordinator.handleRefreshedInsertedMessageEvent(
            .init(
                eventID: event.id,
                layoutID: layoutID,
                messageIDsInLatestWindow: messageIDsInLatestWindow
            )
        )
        coordinator.handleLatestWindowLayout(
            layoutID: layoutID,
            hasBottomAnchorGeometry: true,
            isChatActiveAndUncovered: isChatActiveAtLayout,
            isShowingLatestWindow: true,
            isBottomAnchorVisible: isBottomAnchorVisible
        )
    }

    private func confirmInitialBottomAnchor(
        _ coordinator: ChatMessagesCoordinator,
        contentMinY: CGFloat = 0,
        contentHeight: CGFloat = 100,
        viewportHeight: CGFloat = 100,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let geometryCheckBeforeConfirmation = coordinator.initialAnchorGeometryCheckID
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: contentMinY,
            contentHeight: contentHeight,
            viewportHeight: viewportHeight
        ) { _ in
            XCTFail(
                "A visible initial anchor should not request a scroll",
                file: file,
                line: line
            )
        }
        await waitUntil(file: file, line: line) {
            coordinator.initialAnchorGeometryCheckID != geometryCheckBeforeConfirmation
        }
        XCTAssertFalse(coordinator.isReadyToShow, file: file, line: line)
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: true,
            contentMinY: contentMinY,
            contentHeight: contentHeight,
            viewportHeight: viewportHeight
        ) { _ in
            XCTFail(
                "A stable visible initial anchor should not request a scroll",
                file: file,
                line: line
            )
        }
        XCTAssertTrue(coordinator.isReadyToShow, file: file, line: line)
    }

    /// Polls `condition` until it holds or `timeout` elapses. The condition is
    /// checked before the deadline on every pass, so a main-thread stall longer
    /// than the timeout cannot fail a condition that came true during the stall.
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 20_000_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)

        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
    }
}

private actor ParkedSleepGate {
    private var calls = 0
    private var released = false

    func arrive() -> Int {
        calls += 1
        return calls
    }

    func arrivalCount() -> Int { calls }
    func release() { released = true }
    func isReleased() -> Bool { released }
}

/// Releases gated sleeps one at a time: each `grant` lets exactly one live
/// sleep return. A sleep whose task was cancelled meanwhile (the coordinator
/// re-arms its correction on every geometry report, cancelling the previous
/// task) returns without taking the permit, so the permit reaches the live
/// one.
private actor PermitGate {
    private var granted = 0
    private var consumed = 0

    func grant() { granted += 1 }

    func consume() async {
        while true {
            if Task.isCancelled { return }
            if consumed < granted {
                consumed += 1
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// Records the durations the watchdog asked to sleep for.
private actor WatchdogWaitRecorder {
    private(set) var nanoseconds: [UInt64] = []

    func record(_ value: UInt64) { nanoseconds.append(value) }

    /// Waits, bounded by wall clock, until `count` durations have been
    /// recorded, so a test reads the sequence after the task recording the
    /// last one has run rather than racing it. Sleeping suspends the actor,
    /// so `record` calls land meanwhile.
    func waitForRecordedCount(_ count: Int, timeout: TimeInterval = 2.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        while nanoseconds.count < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

/// Test convenience restoring the defaulted geometry flag: production callers
/// must decide `hasBottomAnchorGeometry` explicitly (a never-laid-out anchor
/// frame must not charge the initial retry budget), while the vast majority
/// of coordinator tests model a laid-out anchor.
private extension VirtualScrollInsertedMessageRefresh {
    init(eventID: UUID, layoutID: UUID, messageIDsInLatestWindow: [NSManagedObjectID]) {
        self.init(
            eventID: eventID, layoutID: layoutID, messageIDsInLatestWindow: messageIDsInLatestWindow,
            publishedLatestWindowIDs: Set(messageIDsInLatestWindow)
        )
    }
}

private extension ChatMessagesCoordinator {
    func handleRefreshedInsertedMessageEvent(
        _ refresh: VirtualScrollInsertedMessageRefresh, scrollAction: @escaping BottomAnchorAction = { _ in }
    ) {
        handleRefreshedInsertedMessageEvent(refresh, currentLayoutID: refresh.layoutID, scrollAction: scrollAction)
    }

    /// `isNewestRowRealized` defaults to true for the same reason: production
    /// callers pass the view's realization evidence explicitly, while the
    /// vast majority of coordinator tests model a tail the lazy stack has
    /// realized (the state every test predating the evidence assumed).
    /// `textSize` defaults to the default text size for the same reason
    /// again: only the text-size tests change it (a test that calls the
    /// production method for `hasBottomAnchorGeometry: false` passes it).
    func handleBottomAnchorGeometryUpdate(
        isBottomAnchorVisible: Bool,
        isNewestRowRealized: Bool = true,
        isUserScrollInteractionActive: Bool = false,
        contentMinY: CGFloat? = nil,
        contentHeight: CGFloat? = nil,
        viewportHeight: CGFloat? = nil,
        viewportWidth: CGFloat? = nil,
        isShowingLatestWindow: Bool = true,
        textSize: DynamicTypeSize = .large,
        scrollAction: @escaping BottomAnchorAction
    ) {
        handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: isBottomAnchorVisible,
            hasBottomAnchorGeometry: true,
            isNewestRowRealized: isNewestRowRealized,
            isUserScrollInteractionActive: isUserScrollInteractionActive,
            contentMinY: contentMinY,
            contentHeight: contentHeight,
            viewportHeight: viewportHeight,
            viewportWidth: viewportWidth,
            isShowingLatestWindow: isShowingLatestWindow,
            textSize: textSize,
            scrollAction: scrollAction
        )
    }

    /// Production callers must decide `isInsetGrowthCompensated` explicitly
    /// (it mirrors the view's same-update transcript shift); tests that
    /// predate the shift model the uncompensated path.
    func handleKeyboardHeightChange(
        oldHeight: CGFloat,
        newHeight: CGFloat,
        messageCount: Int,
        isInitialWindowLoaded: Bool,
        scrollAction: @escaping BottomAnchorAction
    ) {
        handleKeyboardHeightChange(
            oldHeight: oldHeight,
            newHeight: newHeight,
            messageCount: messageCount,
            isInitialWindowLoaded: isInitialWindowLoaded,
            isInsetGrowthCompensated: false,
            scrollAction: scrollAction
        )
    }
}
