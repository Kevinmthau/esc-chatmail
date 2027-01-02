import SwiftUI
import CoreData
#if canImport(UIKit)
import UIKit
#endif
import Contacts
import Combine

@MainActor
private final class ChatMessagesSession: ObservableObject {
    let scrollState: VirtualScrollState
    let coordinator: ChatMessagesCoordinator
    let messageBubbleLoader: MessageBubbleLoader

    private var cancellables = Set<AnyCancellable>()

    init(
        conversation: Conversation,
        viewModel: ChatViewModel,
        chatDependencies: ChatDependencies,
        onInitialReveal: @escaping @MainActor (ChatMessagesCoordinator.InitialRevealOutcome) -> Void,
        onInitialRevealMetrics: @escaping @MainActor (ChatMessagesCoordinator.InitialRevealOutcome, Int) -> Void
    ) {
        let scrollState = VirtualScrollState(
            conversationId: conversation.id.uuidString,
            initialWindowPosition: .end,
            viewContext: chatDependencies.storage.viewContext,
            makeBackgroundContext: chatDependencies.storage.makeBackgroundContext
        )
        self.scrollState = scrollState
        self.messageBubbleLoader = chatDependencies.content.makeMessageBubbleLoader()
        let pinsContentEndWhileHidden: Bool
        if #available(iOS 18.0, *) {
            pinsContentEndWhileHidden = true
        } else {
            pinsContentEndWhileHidden = false
        }
        self.coordinator = ChatMessagesCoordinator(
            scrollState: scrollState,
            viewModel: viewModel,
            chatDependencies: chatDependencies,
            initialPresentationAnchor: .bottom,
            pinsContentEndWhileHidden: pinsContentEndWhileHidden,
            onInitialReveal: onInitialReveal,
            onInitialRevealMetrics: onInitialRevealMetrics
        )

        scrollState.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        coordinator.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }
}

struct ChatMessagesView: View {
    let conversation: Conversation
    let viewModel: ChatViewModel
    let chatDependencies: ChatDependencies
    let isEffectivelyOneToOneConversation: Bool
    /// `ChatView.isChatActiveAndUncovered`: what ChatView knows covers the chat.
    private let isChatActiveAndUncoveredByChatView: Bool
    /// Whether someone can be looking at this chat. ChatView's answer, and the Developer Tools
    /// sheet this view presents itself (`MessageDeveloperToolsPresenter`), which ChatView does
    /// not know of: while it is up, arrivals are held and nothing is announced, as under any
    /// other sheet.
    var isChatActiveAndUncovered: Bool {
        Self.isChatActiveAndUncovered(
            byChatView: isChatActiveAndUncoveredByChatView,
            isDeveloperToolsSheetPresented: isDeveloperToolsSheetPresented
        )
    }

    static func isChatActiveAndUncovered(byChatView: Bool, isDeveloperToolsSheetPresented: Bool) -> Bool {
        byChatView && !isDeveloperToolsSheetPresented
    }
    /// How the transcript draws its rows (`ChatView.bubbleStyle`). Fixed for the chat's life.
    let bubbleStyle: MessageBubbleStyle
    /// How the chat draws its reply composer (`ChatView.composerStyle`). Fixed for the chat's
    /// life.
    let composerStyle: ChatComposerStyle
    /// The reply field's focus. Spelled as the `FocusState` binding it used to be, so every
    /// read and write below is the same for the iPhone's field and the Mac's
    /// (`ChatComposerFocus`).
    let isTextFieldFocused: ChatComposerFocus
    let onOpenFullMessage: (NSManagedObjectID, EmailReaderOpenSource) -> Void

    @StateObject private var session: ChatMessagesSession
    /// What the rows' closures call (`ChatTranscriptRowActions`): made once, with the session.
    @StateObject private var rowActions: ChatTranscriptRowActions
    @State private var replyBarHeight: CGFloat = 0
    /// Height of the transcript's trailing spacer. Follows
    /// `ChatBottomInsetPolicy.Components.inset` through
    /// `handleBottomInsetChange` rather than being computed in `body`, so
    /// growth, and every change while the transcript is hidden, can be
    /// applied without the keyboard's animation (see
    /// `ChatBottomInsetPolicy.SpacerTransition` and `spacerTransition`). Only
    /// the spacer reads it: the initial-load overlays pad by the inset `body`
    /// computes live, which that policy's hidden branch relies on.
    @State private var transcriptBottomInset: CGFloat = 1
    /// A reply of this chat is between its tap and its bubble's publish, so a
    /// reply-bar shrink keeps the spacer where it was
    /// (`ChatBottomInsetPolicy.heldSendShrinkInset`).
    @State private var holdsReplyBarShrinkForSend = false
    /// Which hold a timeout belongs to, so an earlier send's timeout never
    /// releases a later send's hold.
    @State private var replyBarShrinkHoldGeneration: UInt64 = 0
    @State private var transcriptOffsetShiftRequest: ChatTranscriptOffsetShifter.Request?
    @State private var transcriptShiftTracking = ChatTranscriptOffsetShifter.Tracking()
    @State private var isBottomAnchorVisible = false
    /// Developer Mode (Settings → MushMail): adds the Developer Tools submenu to each message's
    /// context menu (`MessageDeveloperToolsMenu`); off, the menu is unchanged.
    @AppStorage(DeveloperModePreferences.enabledKey) private var isDeveloperModeEnabled = false
    /// The Developer Tools action the context menu asked for (`MessageDeveloperToolsPresenter`).
    @State private var developerToolsRequest: MessageDeveloperToolsRequest?
    /// Whether the Developer Tools sheet covers the chat (`isChatActiveAndUncovered`).
    @State private var isDeveloperToolsSheetPresented = false
    @GestureState private var isScrollGestureActive = false
    @ObservedObject private var keyboard = KeyboardResponder.shared
    /// Carried in every geometry report (`ChatScrollGeometry`), so the
    /// coordinator knows the first report under a new text size by the report
    /// itself (`ChatTranscriptTextSizeFollowPolicy`). Read on the Mac too, where
    /// no change of it was tried.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Namespace private var bottomID

    @MainActor
    init(
        conversation: Conversation,
        viewModel: ChatViewModel,
        chatDependencies: ChatDependencies,
        isEffectivelyOneToOneConversation: Bool,
        isChatActiveAndUncovered: Bool,
        bubbleStyle: MessageBubbleStyle,
        composerStyle: ChatComposerStyle,
        isTextFieldFocused: ChatComposerFocus,
        onOpenFullMessage: @escaping (NSManagedObjectID, EmailReaderOpenSource) -> Void,
        onInitialReveal: (@MainActor (ChatMessagesCoordinator.InitialRevealOutcome) -> Void)? = nil,
        onInitialRevealMetrics: (@MainActor (ChatMessagesCoordinator.InitialRevealOutcome, Int) -> Void)? = nil
    ) {
        self.conversation = conversation
        self.viewModel = viewModel
        self.chatDependencies = chatDependencies
        self.isEffectivelyOneToOneConversation = isEffectivelyOneToOneConversation
        self.isChatActiveAndUncoveredByChatView = isChatActiveAndUncovered
        self.bubbleStyle = bubbleStyle
        self.composerStyle = composerStyle
        self.isTextFieldFocused = isTextFieldFocused
        self.onOpenFullMessage = onOpenFullMessage

        // Both reveal callbacks belong to the session for the chat's life.
        // The hosted test reads the outcome; the app signposts the outcome and
        // the pass's nudge count through the metrics callback.
        _session = StateObject(
            wrappedValue: ChatMessagesSession(
                conversation: conversation,
                viewModel: viewModel,
                chatDependencies: chatDependencies,
                onInitialReveal: onInitialReveal ?? { _ in },
                onInitialRevealMetrics: onInitialRevealMetrics ?? { _, _ in }
            )
        )
        _rowActions = StateObject(
            wrappedValue: ChatTranscriptRowActions(
                viewModel: viewModel,
                focus: isTextFieldFocused,
                openFullMessage: onOpenFullMessage
            )
        )
    }

    private var scrollState: VirtualScrollState {
        session.scrollState
    }

    private var coordinator: ChatMessagesCoordinator {
        session.coordinator
    }

    var body: some View {
        ScrollViewReader { proxy in
            let displayedMessages = scrollState.visibleMessages
            let displayedMessageIDs = displayedMessages.map(\.objectID)
            let groupingMessages = senderGroupingMessages(for: displayedMessages)
            let groupingMessageIDs = groupingMessages.map(\.objectID)
            // The user's own rows' send states, keyed by display identity, for the
            // announcement of a reply that failed (`ChatTranscriptAnnouncementPolicy`).
            let ownSendStatuses = ChatTranscriptAnnouncementPolicy.ownSendStatuses(rows: displayedMessages)
            let keyboardOffset = keyboardAvoidanceOffset()
            let bottomInsetComponents = ChatBottomInsetPolicy.Components(
                replyBarHeight: replyBarHeight,
                keyboardOffset: keyboardOffset
            )
            let bottomContentInset = bottomInsetComponents.inset
            let initialLoadPhase = scrollState.initialLoadPhase
            // What is covered and what takes touches in this state:
            // `ChatTranscriptPresentationPolicy`.
            let presentation = transcriptPresentation
            let shouldHideMessages = presentation.coversTranscript

            ZStack(alignment: .bottom) {
                ZStack {
                    messagesScrollView(
                        displayedMessages: displayedMessages,
                        bottomContentInset: transcriptBottomInset,
                        scrollProxy: proxy
                    )
                    // Hidden under an opaque cover, not `.opacity(0)`, so the
                    // transcript is drawn throughout its hidden anchor pass
                    // and revealing it only removes the cover. "The chat opens
                    // blank until I scroll" persisted after #270 corrected
                    // every measured way of revealing it scrolled past its
                    // end, which leaves a reveal whose geometry reads correct
                    // while nothing is drawn: a subtree faded in from opacity
                    // 0 that does not repaint until a scroll. Not reproduced;
                    // with the cover there is nothing left to repaint. An
                    // overlay, so it never takes part in the layout the
                    // anchor pass measures. Touches pass through it: a drag
                    // during the hidden pass must still reach the scroll
                    // view's gesture below, which reveals the rows and
                    // cancels further forced anchoring, the reader's way out
                    // of a pass that is taking long. Taps and long presses
                    // are kept off the unseen bubbles by the rows themselves
                    // (`allowsHitTesting` on the lazy stack).
                    .overlay {
                        if shouldHideMessages {
                            Color.systemBackground
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                        }
                    }
                    .accessibilityHidden(shouldHideMessages)
                    // Rows exist to touch only once the window has loaded;
                    // the scroll gesture stays available through the hidden
                    // anchor pass (see the cover above).
                    .allowsHitTesting(presentation.scrollViewTakesTouches)

                    if shouldHideMessages {
                        initialLoadOverlay(
                            phase: initialLoadPhase,
                            isWaitingForInitialAnchor: presentation.isWaitingForInitialAnchor,
                            bottomInset: bottomContentInset
                        )
                    }
                }
                // The keyboard changes no viewport size: the transcript
                // makes room for it with its trailing spacer
                // (`ChatBottomInsetPolicy`), never a shorter frame.
                .ignoresSafeArea(.keyboard, edges: .bottom)

                // The composer alone keeps the keyboard's safe area, so it
                // rides on the keyboard frame by frame, through a swipe-down
                // dismissal too. It used to ignore the safe area and be lifted
                // by `KeyboardResponder`'s height, which comes from keyboard
                // notifications: UIKit posts none while a finger drags the
                // keyboard down (`scrollDismissesKeyboard(.interactively)`),
                // so the composer stayed where the open keyboard had put it,
                // up to about 200pt above the keyboard, with the transcript
                // showing in between. Those notifications also arrive a
                // frame or two after the keyboard starts to move, so the
                // keyboard covered the composer by up to about 130pt while it
                // opened. Both measured on the iOS 27 simulator, in a probe
                // app and in this view mounted in the test host with a UI
                // test dragging the keyboard; with the safe area the reply
                // field stayed at its 16pt above the keyboard in every frame
                // of a show, a drag and a hide. The spacer
                // still follows the notifications, so while the keyboard
                // opens or closes the newest rows catch up with the composer
                // instead of the keyboard catching up with it.
                replyBarOverlay(proxy: proxy)
                    // The frame takes whatever height the composer is offered and
                    // holds the bar at its bottom edge. Keeping the keyboard's safe
                    // area, the composer is offered only the room between the
                    // navigation bar and the keyboard: about 100pt in landscape on
                    // an iPhone 17 Pro, which a bar with an attachment strip, or at
                    // an accessibility text size, cannot shrink to. Without the
                    // frame such a bar made this ZStack taller than what it was
                    // offered, and a view taller than its room is centred on it:
                    // half of what the bar lacked went under the keyboard, the
                    // field and Send with it. Measured in this view mounted in the
                    // test host on the iOS 27.0 simulator, landscape, keyboard up:
                    // the field's bottom was 13pt below the keyboard's top with one
                    // attachment (40pt at AX3, 17pt at AX5 with none), and with the
                    // frame 16pt above it, as wherever the bar fits. The bar's top
                    // then runs up under the navigation bar, as it did while the
                    // keyboard's height lifted the bar
                    // (`ChatComposerPlacementHostedTests`).
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
            }
            .onAppear {
                handleAppear(
                    proxy: proxy,
                    displayedMessages: displayedMessages,
                    groupingMessages: groupingMessages
                )
            }
            .onDisappear {
                coordinator.handleDisappear()
                scrollState.cleanup()
            }
            .onChange(of: groupingMessageIDs) { oldIDs, newIDs in
                handleDisplayedMessagesChange(
                    oldIDs: oldIDs,
                    newIDs: newIDs,
                    displayedMessages: displayedMessages,
                    groupingMessages: groupingMessages,
                    proxy: proxy
                )
            }
            .onChange(of: displayedMessageIDs) { _, _ in
                validateReplyTargetAfterMessageCollectionChange()
            }
            .onChange(of: ownSendStatuses) { oldStatuses, newStatuses in
                coordinator.handleOwnSendStatusesChange(
                    old: oldStatuses,
                    new: newStatuses,
                    isChatActiveAndUncovered: isChatActiveAndUncovered
                )
            }
            .onChange(of: scrollState.isInitialLoadComplete) { _, isComplete in
                handleInitialWindowLoaded(isComplete: isComplete, proxy: proxy)
            }
            .onChange(of: coordinator.isReadyToShow) { _, isReady in
                // A reveal ends the initial-anchor hold, and the
                // empty-to-loaded restart that re-hides the transcript arms
                // it again (`ChatTranscriptPresentationPolicy.initialAnchorHoldChange`).
                // Decided on the value this change delivered.
                applyInitialAnchorHoldChange(on: .revealChanged, isReadyToShow: isReady)
                guard isReady else { return }
                ChatViewPerformanceSignposts.contentReady(
                    conversationID: conversation.id.uuidString
                )
                logRevealedScrollPosition()
            }
            .onReceive(scrollState.insertedVisibleMessageEvents) { event in
                coordinator.handleInsertedVisibleMessageEvent(
                    event,
                    isShowingLatestWindow: scrollState.isShowingLatestWindow,
                    isBottomAnchorVisible: followsLatestInsertions(atVisibleBottom: isBottomAnchorVisible)
                )
            }
            .onReceive(scrollState.refreshedInsertedMessageEvents) { refresh in
                coordinator.handleRefreshedInsertedMessageEvent(
                    refresh,
                    currentLayoutID: scrollState.latestWindowLayoutID
                ) { performBottomAnchor($0, proxy: proxy) }
            }
            .onReceive(scrollState.sentReplyEchoSwaps) { _ in
                coordinator.handleSentReplyEchoSwap(
                    messageCount: totalMessageCountForCoordinator(),
                    stabilizeBottomAnchor: keyboard.currentHeight > 0 || isTextFieldFocused.wrappedValue
                )
            }
            .onReceive(rowActions.sentReplyEchoContentPublications) { _ in
                coordinator.handleSentReplyEchoContentPublished(
                    messageCount: totalMessageCountForCoordinator()
                ) { performBottomAnchor($0, proxy: proxy) }
            }
            .onChange(of: isChatActiveAndUncovered) { _, isActiveAndUncovered in
                // Someone can look at the chat again (the Mac's window came forward, the
                // scene became active, a sheet over the chat closed): the arrivals shown at its
                // bottom meanwhile are marked read, if the reader is still there.
                coordinator.handleChatActiveAndUncoveredChange(
                    isChatActiveAndUncovered: isActiveAndUncovered,
                    isShowingLatestWindow: scrollState.isShowingLatestWindow,
                    isBottomAnchorVisible: isBottomAnchorVisible
                )
            }
            .onChange(of: scrollState.totalMessageCount) { oldCount, newCount in
                validateReplyTargetAfterMessageCollectionChange()
                coordinator.handleMessageCountChange(
                    oldCount: oldCount,
                    newCount: newCount,
                    lastMessage: latestMessageForCoordinator(),
                    visibleMessages: scrollState.visibleMessages,
                    totalMessageCount: newCount,
                    stabilizeBottomAnchor: keyboard.currentHeight > 0 || isTextFieldFocused.wrappedValue,
                    isInitialWindowLoaded: scrollState.isInitialLoadComplete,
                    isShowingLatestWindow: scrollState.isShowingLatestWindow,
                    isBottomAnchorVisible: followsLatestInsertions(atVisibleBottom: isBottomAnchorVisible)
                ) { performBottomAnchor($0, proxy: proxy) }
            }
            .onChange(of: bottomInsetComponents, initial: true) { oldComponents, newComponents in
                handleBottomInsetChange(from: oldComponents, to: newComponents, proxy: proxy)
            }
            .onChange(of: compensatesBottomInsetGrowth) { _, compensates in
                // A keyboard handed back to the composer without a hide (a
                // sheet dismissed while its own field was focused) can change
                // no inset at all; make up the growth owed while covered.
                guard compensates else { return }
                handleBottomInsetChange(
                    from: bottomInsetComponents,
                    to: bottomInsetComponents,
                    proxy: proxy
                )
            }
            .onChange(of: keyboard.currentHeight) { oldHeight, newHeight in
                coordinator.handleKeyboardHeightChange(
                    oldHeight: oldHeight,
                    newHeight: newHeight,
                    messageCount: totalMessageCountForCoordinator(),
                    isInitialWindowLoaded: scrollState.isInitialLoadComplete,
                    // Same inputs, same update as handleBottomInsetChange's
                    // decision to shift the transcript for this growth.
                    isInsetGrowthCompensated: compensatesBottomInsetGrowth
                ) { performBottomAnchor($0, proxy: proxy) }
            }
            .onChange(of: isTextFieldFocused.wrappedValue) { _, isFocused in
                if isFocused { viewModel.prewarmReplySendCredentials() }
                coordinator.handleTextFieldFocusChange(
                    isFocused: isFocused,
                    messageCount: totalMessageCountForCoordinator(),
                    isInitialWindowLoaded: scrollState.isInitialLoadComplete
                ) { performBottomAnchor($0, proxy: proxy) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .personDisplayInfoDidChange).receive(on: DispatchQueue.main)) { notification in
                let groupingMessages = senderGroupingMessages(for: scrollState.visibleMessages)
                guard shouldRefreshForPersonDisplayInfoChange(notification, messages: groupingMessages) else { return }
                coordinator.handlePersonDisplayInfoDidChange(senderGroupingMessages: groupingMessages)
            }
            .modifier(
                MessageDeveloperToolsPresenter(
                    request: $developerToolsRequest,
                    isPresented: $isDeveloperToolsSheetPresented,
                    context: chatDependencies.storage.viewContext
                )
            )
        }
    }

    private func messagesScrollView(
        displayedMessages: [ChatMessageRowModel],
        bottomContentInset: CGFloat,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        GeometryReader { viewport in
            messagesScrollViewContent(
                displayedMessages: displayedMessages,
                bottomContentInset: bottomContentInset,
                viewportHeight: viewport.size.height,
                viewportWidth: viewport.size.width,
                scrollProxy: scrollProxy
            )
        }
    }

    private func messagesScrollViewContent(
        displayedMessages: [ChatMessageRowModel],
        bottomContentInset: CGFloat,
        viewportHeight: CGFloat,
        viewportWidth: CGFloat,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let newestRowIndex = MessageSendStatusLinePolicy.newestRowIndex(
            displayedRowCount: displayedMessages.count,
            isShowingLatestWindow: scrollState.isShowingLatestWindow
        )
        let localSendAppendedMessageIDs = scrollState.localSendAppendedMessageIDs
        // The transcript's day (`calendarDayClock()`), read by the bubbles' timestamps and the
        // time lines alone (`MessageMetadata`, `ChatTimestampSeparator`): on the scroll view,
        // so a new day re-runs that modifier's body and hands the value to those leaves, and
        // never the chat's body or a bubble's.
        return ScrollView {
            // One constant for the whole stack. What sets one run of bubbles apart from the next
            // is padding inside the row (`ChatTranscriptRunPlacement.topPadding`).
            LazyVStack(spacing: bubbleStyle.rowSpacing) {
                // Keyed by display identity, not object ID, so Gmail's echo replacing a just-sent
                // reply updates the bubble in place instead of remounting it
                // (`ChatMessageDisplayIdentity`; uniqueness: `ChatTranscriptIdentityPolicy`).
                ForEach(ChatTranscriptIdentityPolicy.rows(for: displayedMessages)) { row in
                    let index = row.index
                    let message = row.message
                    let absoluteIndex = scrollState.absoluteIndex(forVisibleIndex: index) ?? index
                    let nextMessage = messageRow(atAbsoluteIndex: absoluteIndex + 1)
                    let isLastFromSender = ChatMessageRowGrouping.isLastFromSender(
                        current: message,
                        next: nextMessage,
                        senderRunKey: senderRunKey(for:)
                    )
                    // The row before, for a style with time lines and runs that start. Read
                    // past the window's edge like the row after, so the window's first row
                    // does not change when older rows load above it. Never read by a style
                    // without them.
                    let previousMessage = bubbleStyle.showsTimestampSeparators
                        ? messageRow(atAbsoluteIndex: absoluteIndex - 1)
                        : nil
                    let runPlacement = ChatTranscriptRunPolicy.placement(
                        style: bubbleStyle,
                        isFirstFromSender: ChatMessageRowGrouping.isFirstFromSender(
                            current: message,
                            previous: previousMessage,
                            senderRunKey: senderRunKey(for:)
                        ),
                        isLastFromSender: isLastFromSender,
                        date: message.internalDate,
                        previousDate: previousMessage?.internalDate,
                        nextDate: nextMessage?.internalDate,
                        calendar: .current
                    )

                    MessageBubble(
                        message: message,
                        messageBubbleLoader: session.messageBubbleLoader,
                        fullEmailOpener: chatDependencies.fullEmailOpener,
                        originalEmailSourceWarmer: chatDependencies.content.originalEmailSourceWarmer,
                        prefetchedSenderName: message.prefetchedSenderName,
                        isEffectivelyOneToOneConversation: isEffectivelyOneToOneConversation,
                        contactRefreshToken: coordinator.contactRefreshToken,
                        runPlacement: runPlacement,
                        transcriptWidth: viewportWidth,
                        isNewestInTranscript: index == newestRowIndex,
                        style: bubbleStyle,
                        // The closures capture the chat's row actions and this row's own ID,
                        // and nothing else of this pass: a row whose inputs are unchanged is not
                        // rebuilt (`.equatable()` below) and keeps them.
                        onOpenFullMessage: { [rowActions] messageObjectID, source in
                            rowActions.openFullMessage(messageObjectID, source: source)
                        },
                        onSendRecoveryAction: { [rowActions, messageObjectID = message.messageObjectID] action in
                            rowActions.performSendRecovery(action, messageObjectID: messageObjectID)
                        },
                        onSentReplyEchoContentPublished: { [rowActions] in
                            rowActions.noteSentReplyEchoContentPublished()
                        }
                    )
                    // A pass of this body re-runs only the rows whose inputs changed
                    // (`MessageBubbleInputs`): the session forwards every scroll-state and
                    // coordinator publish here, and a drag, the keyboard or one row's change
                    // re-ran every realized row's body (architecture review 2026-11,
                    // chat-transcript-ui#4).
                    .equatable()
                    .modifier(
                        ChatRowEntranceEffect(
                            animatesEntrance: localSendAppendedMessageIDs.contains(message.objectID)
                        )
                    )
                    .id(row.id)
                    .contentShape(Rectangle())
                    // An attachment in the Mac's row has a menu of its own, which a right-click
                    // on it opens in place of this row's. It ends with these same entries
                    // (`MacEnclosingMessageMenu`). Nothing on iOS.
                    .macEnclosingMessageMenu { messageContextMenu(for: message) }
                    .contextMenu { messageContextMenu(for: message) } preview: {
                        MessageContextMenuPreview(message: message)
                    }
                    .onAppear {
                        scrollState.markIndexVisible(absoluteIndex)
                        // Realization evidence for the hidden anchor pass
                        // (`ChatTranscriptRealizationPolicy`): the row's view
                        // is in the hierarchy, which a lazy stack reports
                        // under the opaque cover as well. Keyed by the view's
                        // identity, which survives the echo swap this view
                        // does not remount for. Not gated by the anchor hold,
                        // which only parks window moves.
                        scrollState.markRowRealized(row.id)
                        // Stamped later in one batch update, which no
                        // context hears of, so it re-maps no row
                        // (`MessageLastViewedStampWrite`).
                        rowActions.noteRowShown(message.messageObjectID)
                        if index == displayedMessages.count - 1 {
                            coordinator.handleNewestRowRealized()
                        }
                    }
                    .onDisappear {
                        // The view left the hierarchy: the lazy stack moved
                        // the row out of the viewport (growth above it under
                        // the pre-iOS 18 top anchor, or the nudge itself), so
                        // the record follows it out; a jump back that leaves
                        // the row unrealized must not read as realized
                        // (`VirtualScrollState.realizedRowIdentities`).
                        scrollState.markRowUnrealized(row.id)
                    }
                }

                Color.clear.frame(height: bottomContentInset)
                Color.clear
                    .frame(height: 1)
                    .id(bottomID)
                    .anchorPreference(key: ChatScrollGeometryPreferenceKey.self, value: .bounds) {
                        ChatScrollGeometryPreference(bottomAnchorBounds: $0)
                    }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .frame(minHeight: viewportHeight, alignment: .top)
            .transformAnchorPreference(
                key: ChatScrollGeometryPreferenceKey.self,
                value: .bounds
            ) { preference, contentBounds in
                preference.contentBounds = contentBounds
            }
            .contentShape(Rectangle())
            .onTapGesture { isTextFieldFocused.wrappedValue = false }
            // Bubbles under the cover must not take a tap (opening the
            // reader) or a long press (lifting a context-menu preview) the
            // reader cannot see. Scrolling is the scroll view's own gesture
            // and keeps working, so a drag during the hidden pass still
            // reveals (see the cover in `body`).
            .allowsHitTesting(transcriptPresentation.rowsTakeTouches)
        }
        // Anchor roles: `ChatTranscriptScrollAnchorPolicy`. The content end
        // is pinned while the transcript is hidden, so the window lands on
        // its newest rows and bubble growth cannot push the bottom anchor
        // off the viewport during the hidden anchor pass. Keyed on the
        // coordinator's reveal alone, not `isTranscriptRevealed`: the two
        // differ only while a revealed transcript has no rows, and
        // `ChatTranscriptPresentationPolicy.Presentation.anchorsTreatTranscriptAsRevealed`
        // records what pinning the end there did.
        .modifier(
            ChatTranscriptScrollAnchors(
                isTranscriptRevealed: transcriptPresentation.anchorsTreatTranscriptAsRevealed
            )
        )
        .modifier(
            ChatTranscriptOffsetShifter(
                request: transcriptOffsetShiftRequest,
                tracking: transcriptShiftTracking,
                onUserScrollInteractionBegan: {
                    handleUserScrollPhaseBegan(scrollProxy: scrollProxy)
                },
                onUserScrollInteractionEnded: {
                    handleUserScrollPhaseEnded(scrollProxy: scrollProxy)
                },
                onProgrammaticScrollPhaseChange: { isAnimating in
                    coordinator.handleProgrammaticScrollPhaseChange(isAnimating: isAnimating) {
                        performBottomAnchor($0, proxy: scrollProxy)
                    }
                }
            )
        )
        .calendarDayClock()
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(
            DragGesture(minimumDistance: 2)
                .updating($isScrollGestureActive) { _, isActive, _ in
                    isActive = true
                }
        )
        .onChange(of: isScrollGestureActive) { _, isActive in
            guard isActive else { return }
            handleUserScrollInteraction()
        }
        .overlayPreferenceValue(ChatScrollGeometryPreferenceKey.self) { preference in
            GeometryReader { geometryProxy in
                let frame = preference.bottomAnchorBounds
                    .map { geometryProxy[$0] } ?? .null
                let contentFrame = preference.contentBounds
                    .map { geometryProxy[$0] } ?? .null
                let geometry = ChatScrollGeometry(
                    bottomAnchorFrame: frame,
                    contentFrame: contentFrame,
                    viewportSize: geometryProxy.size,
                    isNewestRowRealized: scrollState.isNewestVisibleRowRealized,
                    dynamicTypeSize: dynamicTypeSize
                )
                let layoutID = scrollState.latestWindowLayoutID
                Color.clear
                    .id(layoutID)
                    .onAppear {
                        handleBottomAnchorGeometryUpdate(
                            geometry: geometry,
                            layoutID: layoutID,
                            scrollProxy: scrollProxy
                        )
                    }
                    .onChange(of: geometry) { _, newGeometry in
                        handleBottomAnchorGeometryUpdate(
                            geometry: newGeometry,
                            layoutID: layoutID,
                            scrollProxy: scrollProxy
                        )
                    }
                    .onChange(of: coordinator.initialAnchorGeometryCheckID) { _, _ in
                        handleBottomAnchorGeometryUpdate(
                            geometry: geometry,
                            layoutID: layoutID,
                            scrollProxy: scrollProxy
                        )
                    }
                    .onChange(of: isScrollGestureActive) { _, _ in
                        handleBottomAnchorGeometryUpdate(
                            geometry: geometry,
                            layoutID: layoutID,
                            scrollProxy: scrollProxy
                        )
                    }
                    .onChange(of: coordinator.isUserScrollTakeoverActive) { _, _ in
                        handleBottomAnchorGeometryUpdate(
                            geometry: geometry,
                            layoutID: layoutID,
                            scrollProxy: scrollProxy
                        )
                    }
            }
            .allowsHitTesting(false)
        }
    }

    private func handleAppear(
        proxy: ScrollViewProxy,
        displayedMessages: [ChatMessageRowModel],
        groupingMessages: [ChatMessageRowModel]
    ) {
        scrollState.resume()
        // Re-appear after a completed reveal publishes no isReadyToShow
        // change, so the initial-anchor hold is released here as well.
        applyInitialAnchorHoldChange(on: .appeared, isReadyToShow: coordinator.isReadyToShow)
        let messageCount = totalMessageCountForCoordinator()
        if let first = displayedMessages.first, let last = displayedMessages.last {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView appear conv=\(conversation.id.uuidString) messages=\(messageCount) visible=\(displayedMessages.count) first=\(first.id) \(first.internalDate) last=\(last.id) \(last.internalDate)",
                category: .ui
            )
        } else {
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView appear conv=\(conversation.id.uuidString) messages=\(messageCount) visible=0 initialLoaded=\(scrollState.isInitialLoadComplete)",
                category: .ui
            )
        }

        coordinator.handleAppear(
            messageCount: messageCount,
            lastMessage: latestMessageForCoordinator(),
            visibleMessages: scrollState.visibleMessages,
            senderGroupingMessages: groupingMessages,
            totalMessageCount: scrollState.totalMessageCount,
            isInitialWindowLoaded: scrollState.isInitialLoadComplete
        ) { performBottomAnchor($0, proxy: proxy) }
    }

    private func handleDisplayedMessagesChange(
        oldIDs: [NSManagedObjectID],
        newIDs: [NSManagedObjectID],
        displayedMessages: [ChatMessageRowModel],
        groupingMessages: [ChatMessageRowModel],
        proxy: ScrollViewProxy
    ) {
        coordinator.handleDisplayedMessagesChange(
            oldIDs: oldIDs,
            newIDs: newIDs,
            visibleMessages: displayedMessages,
            senderGroupingMessages: groupingMessages,
            messageCount: totalMessageCountForCoordinator(),
            totalMessageCount: scrollState.totalMessageCount,
            isInitialWindowLoaded: scrollState.isInitialLoadComplete
        ) { performBottomAnchor($0, proxy: proxy) }
    }

    private func handleInitialWindowLoaded(isComplete: Bool, proxy: ScrollViewProxy) {
        guard isComplete else { return }
        // A re-publish of the initial window after a terminal reveal (retry
        // from the failure overlay, resume of an interrupted load) re-arms
        // the hold, and no isReadyToShow transition will ever release it.
        // It is released here, because this onChange fires after every
        // initial-window publish; an empty conversation's readiness is the
        // exception (`ChatTranscriptPresentationPolicy.initialAnchorHoldChange`).
        applyInitialAnchorHoldChange(
            on: .initialWindowPublished,
            isReadyToShow: coordinator.isReadyToShow
        )
        let visibleMessages = scrollState.visibleMessages
        viewModel.initializeReplyingTo(lastMessage: latestMessageForCoordinator())
        coordinator.handleInitialWindowLoaded(
            messageCount: totalMessageCountForCoordinator(),
            visibleMessages: visibleMessages,
            senderGroupingMessages: senderGroupingMessages(for: visibleMessages),
            totalMessageCount: scrollState.totalMessageCount
        ) { performBottomAnchor($0, proxy: proxy) }
    }

    private func replyBarOverlay(proxy: ScrollViewProxy) -> some View {
        ChatReplyComposerOverlay(
            composerState: viewModel.composerState,
            conversation: conversation,
            measuredHeight: $replyBarHeight,
            focus: isTextFieldFocused,
            style: composerStyle
        ) {
            // Before `sendReply`, which empties the field in its first turn.
            let shrinkHold = beginReplyBarShrinkHoldForSend()
            let anchorIntent = coordinator.beginLocalReplySend()
            defer {
                releaseReplyBarShrinkHold(shrinkHold)
                coordinator.endLocalReplySend(anchorIntent)
            }
            var persistedOptimisticMessageObjectID: NSManagedObjectID?
            let result = await viewModel.sendReply(
                onOptimisticMessagePersisted: { optimisticResult in
                    persistedOptimisticMessageObjectID =
                        optimisticResult.optimisticMessageObjectID
                    // The bubble is published in this turn: give the spacer
                    // its shrink before the anchoring below scrolls to it.
                    releaseReplyBarShrinkHold(shrinkHold)
                    coordinator.handleReplyOptimisticMessagePersisted(
                        targetMessageID: optimisticResult.optimisticMessageObjectID,
                        anchorIntent: anchorIntent,
                        messageCount: totalMessageCountForCoordinator(),
                        totalMessageCount: scrollState.totalMessageCount,
                        isInitialWindowLoaded: scrollState.isInitialLoadComplete
                    ) { performBottomAnchor($0, proxy: proxy) }
                }
            )
            guard let result else {
                if let persistedOptimisticMessageObjectID {
                    coordinator.handleReplySendFailed(
                        targetMessageID: persistedOptimisticMessageObjectID
                    )
                }
                return false
            }

            coordinator.handleReplySendAdmitted(
                targetMessageID: result.optimisticMessageObjectID,
                anchorIntent: anchorIntent,
                messageCount: totalMessageCountForCoordinator(),
                totalMessageCount: scrollState.totalMessageCount,
                isInitialWindowLoaded: scrollState.isInitialLoadComplete
            ) { performBottomAnchor($0, proxy: proxy) }
            return true
        }
    }

    private func initialLoadPlaceholder(bottomInset: CGFloat) -> some View {
        ProgressView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, bottomInset)
            .accessibilityLabel("Loading messages")
    }

    @ViewBuilder
    private func initialLoadOverlay(
        phase: VirtualScrollState.InitialLoadPhase,
        isWaitingForInitialAnchor: Bool,
        bottomInset: CGFloat
    ) -> some View {
        switch phase {
        case .failed:
            ContentUnavailableView {
                SwiftUI.Label("Couldn’t Load Messages", systemImage: "exclamationmark.bubble")
            } description: {
                Text(scrollState.initialLoadFailureReason ?? "Please try again.")
            } actions: {
                Button("Try Again") {
                    scrollState.retryInitialLoad()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.bottom, bottomInset)

        case .empty:
            ContentUnavailableView {
                SwiftUI.Label("No Messages", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text("There aren’t any visible messages in this conversation.")
            }
            .padding(.bottom, bottomInset)

        case .loading, .loaded:
            if phase == .loading || isWaitingForInitialAnchor {
                initialLoadPlaceholder(bottomInset: bottomInset)
                    .allowsHitTesting(false)
            }
        }
    }

    private func keyboardAvoidanceOffset() -> CGFloat {
        guard keyboard.isKeyboardVisible else { return 0 }
        return max(0, keyboard.currentHeight - currentBottomSafeAreaInset)
    }

    /// The transcript's cover, touch gates and reveal readings in the current
    /// state (`ChatTranscriptPresentationPolicy`, which says how they differ
    /// and why).
    private var transcriptPresentation: ChatTranscriptPresentationPolicy.Presentation {
        ChatTranscriptPresentationPolicy.presentation(
            initialLoadPhase: scrollState.initialLoadPhase,
            isReadyToShow: coordinator.isReadyToShow,
            hasDisplayedRows: !scrollState.visibleMessages.isEmpty
        )
    }

    /// Arms or releases the virtual window's initial-anchor hold as
    /// `ChatTranscriptPresentationPolicy.initialAnchorHoldChange` decides for
    /// `event`.
    private func applyInitialAnchorHoldChange(
        on event: ChatTranscriptPresentationPolicy.InitialAnchorHoldEvent,
        isReadyToShow: Bool
    ) {
        switch ChatTranscriptPresentationPolicy.initialAnchorHoldChange(
            on: event,
            isReadyToShow: isReadyToShow,
            isRevealRestartableFromEmpty: coordinator.isRevealRestartableFromEmpty
        ) {
        case .begin:
            scrollState.beginInitialAnchorHold()
        case .end:
            scrollState.endInitialAnchorHold()
        case nil:
            break
        }
    }

    /// The initial window has loaded and the coordinator has revealed it. The
    /// one definition of "revealed" for the inset shift
    /// (`isTranscriptOffsetShiftAvailable`) and the spacer transition
    /// (`ChatBottomInsetPolicy.spacerTransition`). The scroll anchors
    /// (`ChatTranscriptScrollAnchors`) read `coordinator.isReadyToShow` alone
    /// (`ChatTranscriptPresentationPolicy.Presentation.anchorsTreatTranscriptAsRevealed`
    /// says why), which this implies: whenever a shift is available the
    /// transcript has the `.top` size-change anchor `ChatBottomInsetPolicy`
    /// assumes. Passing this to the anchors as well is not needed for that
    /// premise and changes the row-less states.
    private var isTranscriptRevealed: Bool {
        transcriptPresentation.isRevealedForInsetChanges
    }

    /// Whether the transcript can be scrolled by inset shifts right now.
    private var isTranscriptOffsetShiftAvailable: Bool {
        ChatBottomInsetPolicy.isOffsetShiftAvailable(
            supportsOffsetShift: ChatTranscriptOffsetShifter.isSupported,
            isTranscriptRevealed: isTranscriptRevealed
        )
    }

    /// Whether inset growth in the current update is compensated by shifting
    /// the transcript. The coordinator's keyboard handler reads the same
    /// value in the same update (`isInsetGrowthCompensated`).
    private var compensatesBottomInsetGrowth: Bool {
        ChatBottomInsetPolicy.compensatesGrowth(
            isOffsetShiftAvailable: isTranscriptOffsetShiftAvailable,
            isChatActiveAndUncovered: isChatActiveAndUncovered,
            isComposerFocused: isTextFieldFocused.wrappedValue,
            isUserScrollGestureActive: isScrollGestureActive
        )
    }

    /// Starts holding reply-bar shrinks for a send
    /// (`ChatBottomInsetPolicy.heldSendShrinkInset`) and arms its timeout.
    /// Returns the hold's generation, which the caller passes back to
    /// `releaseReplyBarShrinkHold`.
    private func beginReplyBarShrinkHoldForSend() -> UInt64 {
        replyBarShrinkHoldGeneration &+= 1
        let generation = replyBarShrinkHoldGeneration
        holdsReplyBarShrinkForSend = isTranscriptRevealed
        Task { @MainActor in
            try? await Task.sleep(for: ChatBottomInsetPolicy.sendShrinkHoldTimeout)
            releaseReplyBarShrinkHold(generation)
        }
        return generation
    }

    /// Ends the hold `generation` began, if it is still the current one, and
    /// gives the spacer any shrink held meanwhile, in the transaction the
    /// shrink would have had (`SpacerTransition.inherited`).
    private func releaseReplyBarShrinkHold(_ generation: UInt64) {
        guard generation == replyBarShrinkHoldGeneration,
              holdsReplyBarShrinkForSend else {
            return
        }
        holdsReplyBarShrinkForSend = false
        let inset = ChatBottomInsetPolicy.Components(
            replyBarHeight: replyBarHeight,
            keyboardOffset: keyboardAvoidanceOffset()
        ).inset
        if transcriptBottomInset - inset > ChatBottomInsetPolicy.changeTolerance {
            transcriptBottomInset = inset
        }
    }

    /// Applies a bottom-inset change (keyboard, "Replying to" row, wrapped
    /// draft lines, attachment strip) to the transcript spacer and scrolls the
    /// transcript so the content above the composer stays where it was
    /// instead of sliding under it. See `ChatBottomInsetPolicy` for which
    /// changes are compensated and why.
    private func handleBottomInsetChange(
        from oldComponents: ChatBottomInsetPolicy.Components,
        to newComponents: ChatBottomInsetPolicy.Components,
        proxy: ScrollViewProxy
    ) {
        if let heldInset = ChatBottomInsetPolicy.heldSendShrinkInset(
            from: oldComponents,
            to: newComponents,
            appliedInset: transcriptBottomInset,
            holdsForSend: holdsReplyBarShrinkForSend,
            isTranscriptRevealed: isTranscriptRevealed
        ) {
            // A reply-bar shrink is never compensated by a shift, so there is
            // nothing more to do until the hold is released.
            Log.diagnostic(
                .chatView,
                level: .info,
                "ChatView bottom inset \(oldComponents.inset)->\(newComponents.inset) held at \(heldInset) for a send",
                category: .ui
            )
            return
        }
        // Anything else ends the hold: the change below applies the inset
        // whole, held shrink included.
        holdsReplyBarShrinkForSend = false
        let newInset = newComponents.inset
        switch ChatBottomInsetPolicy.spacerTransition(
            from: oldComponents,
            to: newComponents,
            isTranscriptRevealed: isTranscriptRevealed
        ) {
        case .immediate:
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                transcriptBottomInset = newInset
            }
        case .keyboardAnimation:
            withAnimation(.easeOut(duration: keyboard.animationDuration)) {
                transcriptBottomInset = newInset
            }
        case .inherited:
            transcriptBottomInset = newInset
        }

        let now = ProcessInfo.processInfo.systemUptime
        let tracking = transcriptShiftTracking
        let inputs = ChatBottomInsetPolicy.ShiftInputs(
            oldComponents: oldComponents,
            newComponents: newComponents,
            observedOffsetY: tracking.contentOffsetY,
            bottomAnchorMaxY: tracking.bottomAnchorMaxY,
            viewportHeight: tracking.viewportHeight,
            isOffsetShiftAvailable: isTranscriptOffsetShiftAvailable,
            compensatesGrowth: compensatesBottomInsetGrowth,
            defersGrowth: ChatBottomInsetPolicy.defersGrowth(
                isOffsetShiftAvailable: isTranscriptOffsetShiftAvailable,
                isChatActiveAndUncovered: isChatActiveAndUncovered,
                isComposerFocused: isTextFieldFocused.wrappedValue
            ),
            isInteractiveDismissal: ChatBottomInsetPolicy.isInteractiveDismissal(
                isUserScrollInteractionActive: tracking.isUserScrollInteractionActive,
                lastUserScrollInteractionEndedAt: tracking.lastUserScrollInteractionEndedAt,
                now: now
            ),
            keyboardAnimationDuration: keyboard.animationDuration,
            now: now
        )
        guard let shift = ChatBottomInsetPolicy.shift(
            for: inputs,
            state: &tracking.shiftState
        ) else {
            return
        }

        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView bottom inset \(oldComponents.inset)->\(newInset); shifting transcript \(tracking.contentOffsetY)->\(shift.targetY) animated=\(shift.animationDuration != nil) takeover=\(coordinator.isUserScrollTakeoverActive)",
            category: .ui
        )
        if shift.direction == .towardNewer {
            coordinator.handleCompensatedInsetGrowth(
                settlingIn: shift.settleDuration
            ) { performBottomAnchor($0, proxy: proxy) }
        }
        scrollState.holdWindowForProgrammaticScroll(settlingIn: shift.settleDuration)
        transcriptOffsetShiftRequest = ChatTranscriptOffsetShifter.Request(
            id: UUID(),
            shift: shift
        )
    }

    /// The reader started moving the transcript by any means (drag,
    /// trackpad, mouse wheel): release the holds a programmatic inset shift
    /// placed on the coordinator's settle check and the virtual window, and
    /// hold off the coordinator's past-end correction until the scroll view
    /// comes to rest.
    private func handleUserScrollPhaseBegan(scrollProxy: ScrollViewProxy) {
        coordinator.handleUserScrollPhaseBegan()
        coordinator.handleUserScrollPhaseChange(isUserDriven: true) {
            performBottomAnchor($0, proxy: scrollProxy)
        }
        scrollState.setFollowsLatestInsertions(false)
        scrollState.handleUserScrollInteractionBegan()
    }

    /// The scroll view came to rest after the reader moved it.
    private func handleUserScrollPhaseEnded(scrollProxy: ScrollViewProxy) {
        coordinator.handleUserScrollPhaseChange(isUserDriven: false) {
            performBottomAnchor($0, proxy: scrollProxy)
        }
        scrollState.setFollowsLatestInsertions(followsLatestInsertions(atVisibleBottom: isBottomAnchorVisible))
    }

    private func handleBottomAnchorGeometryUpdate(
        geometry: ChatScrollGeometry,
        layoutID: UUID,
        scrollProxy: ScrollViewProxy
    ) {
        guard layoutID == scrollState.latestWindowLayoutID else { return }
        let frame = geometry.bottomAnchorFrame
        let rawIsVisible = isBottomAnchorVisible(
            frame: frame,
            viewportSize: geometry.viewportSize
        )
        transcriptShiftTracking.bottomAnchorMaxY =
            frame.isNull || frame.isEmpty ? nil : frame.maxY
        transcriptShiftTracking.viewportHeight = geometry.viewportSize.height
        coordinator.handleBottomAnchorGeometryUpdate(
            isBottomAnchorVisible: rawIsVisible,
            // A null/empty frame means the lazy trailing anchor has not laid
            // out yet, which must not count against the initial retry budget.
            hasBottomAnchorGeometry: !frame.isNull && !frame.isEmpty,
            isNewestRowRealized: geometry.isNewestRowRealized,
            isUserScrollInteractionActive: isScrollGestureActive,
            contentMinY: geometry.contentFrame.isNull
                ? nil
                : geometry.contentFrame.minY,
            contentHeight: geometry.contentFrame.isNull
                ? nil
                : geometry.contentFrame.height,
            viewportHeight: geometry.viewportSize.height,
            viewportWidth: geometry.viewportSize.width,
            isShowingLatestWindow: scrollState.isShowingLatestWindow,
            textSize: geometry.dynamicTypeSize
        ) { performBottomAnchor($0, proxy: scrollProxy) }

        // Read after the coordinator handled this report: a reveal happens
        // inside that call.
        let isVisible = ChatTranscriptPresentationPolicy.isBottomAnchorVisibleForFollowing(
            initialLoadPhase: scrollState.initialLoadPhase,
            isReadyToShow: coordinator.isReadyToShow,
            isUserScrollGestureActive: isScrollGestureActive,
            isUserScrollTakeoverActive: coordinator.isUserScrollTakeoverActive,
            isBottomAnchorInViewport: rawIsVisible
        )
        let becameVisible = !isBottomAnchorVisible && isVisible
        if isBottomAnchorVisible != isVisible {
            isBottomAnchorVisible = isVisible
        }
        scrollState.setFollowsLatestInsertions(followsLatestInsertions(atVisibleBottom: isVisible))
        if becameVisible, scrollState.initialLoadPhase == .loaded {
            ChatViewPerformanceSignposts.bottomAnchorVisible(
                conversationID: conversation.id.uuidString
            )
        }
        coordinator.handleLatestWindowLayout(
            layoutID: layoutID,
            // A null or empty frame is no report of where the anchor is: the arrivals this
            // layout shows wait for the report that has one.
            hasBottomAnchorGeometry: !frame.isNull && !frame.isEmpty,
            isChatActiveAndUncovered: isChatActiveAndUncovered,
            isShowingLatestWindow: scrollState.isShowingLatestWindow,
            isBottomAnchorVisible: isVisible && ChatTranscriptPresentationPolicy.isContentEndVisibleForArrival(
                contentFrame: geometry.contentFrame, viewportHeight: geometry.viewportSize.height, anchorHeight: frame.height
            )
        )
    }

    /// Logs where UIKit has the transcript scrolled at the reveal next to where
    /// the anchor geometry puts its end. On iOS 26+ `contentOffsetY` comes
    /// from the scroll view itself (`ChatTranscriptOffsetShifter`), so in a
    /// blank open whose coordinator geometry reads correct, comparing
    /// `scrollOffsetY + anchorMaxY` with a good open's shows whether the two
    /// disagree. Below iOS 26 the offset is never tracked and reads 0.
    ///
    /// A `Log.diagnostic`, so it reaches only a Debug build launched from
    /// Xcode with ESC_LOG_DIAGNOSTICS=chat-view, never the field log the
    /// coordinator's always-on warnings write: it fires on every open, and
    /// nothing at the reveal tells a blank open from a good one.
    private func logRevealedScrollPosition() {
        let tracking = transcriptShiftTracking
        let anchorMaxY = tracking.bottomAnchorMaxY.map { String(format: "%.1f", $0) } ?? "nil"
        let viewportHeight = tracking.viewportHeight.map { String(format: "%.1f", $0) } ?? "nil"
        Log.diagnostic(
            .chatView,
            level: .info,
            "ChatView revealed rows=\(scrollState.visibleMessages.count) newestRowRealized=\(scrollState.isNewestVisibleRowRealized) scrollOffsetY=\(String(format: "%.1f", tracking.contentOffsetY)) offsetTracked=\(ChatTranscriptOffsetShifter.isSupported) anchorMaxY=\(anchorMaxY) viewportHeight=\(viewportHeight)",
            category: .ui
        )
    }

    private func followsLatestInsertions(atVisibleBottom isVisible: Bool) -> Bool {
        ChatTranscriptPresentationPolicy.followsLatestInsertions(
            isBottomAnchorVisible: isVisible,
            hasPendingArrivalInCurrentLayout: scrollState.isShowingLatestWindow
                && coordinator.hasPendingArrivals(for: scrollState.latestWindowLayoutID),
            isUserScrolling: isScrollGestureActive || coordinator.isUserScrollTakeoverActive
                || transcriptShiftTracking.isUserScrollInteractionActive
        )
    }

    private func handleUserScrollInteraction() {
        if isBottomAnchorVisible {
            isBottomAnchorVisible = false
        }
        scrollState.setFollowsLatestInsertions(false)
        coordinator.handleUserScrollInteraction()
    }

    private func isBottomAnchorVisible(frame: CGRect, viewportSize: CGSize) -> Bool {
        let viewport = CGRect(origin: .zero, size: viewportSize)
        return !frame.isNull && !frame.isEmpty && viewport.intersects(frame)
    }

    private var currentBottomSafeAreaInset: CGFloat {
        KeyWindowSafeArea.bottomInset
    }

    private func totalMessageCountForCoordinator() -> Int {
        let loadedCount = max(scrollState.totalMessageCount, scrollState.visibleMessages.count)
        return scrollState.isInitialLoadComplete ? loadedCount : max(loadedCount, 1)
    }

    private func latestMessageForCoordinator() -> Message? {
        if scrollState.isShowingLatestWindow,
           let latestVisibleMessage = resolvedMessage(for: scrollState.visibleMessages.last) {
            return latestVisibleMessage
        }

        return viewModel.latestVisibleMessage()
    }

    private func validateReplyTargetAfterMessageCollectionChange() {
        let latestMessage = scrollState.isShowingLatestWindow
            ? latestMessageForCoordinator()
            : nil
        viewModel.updateReplyingToIfNewSubject(lastMessage: latestMessage)
    }

    private func resolvedMessage(for row: ChatMessageRowModel?) -> Message? {
        guard let row else { return nil }
        let context = chatDependencies.storage.viewContext
        if let registered = context.registeredObject(for: row.messageObjectID) as? Message, !registered.isDeleted {
            return registered
        }
        guard let resolved = try? context.existingObject(with: row.messageObjectID) as? Message, !resolved.isDeleted else {
            return nil
        }
        return resolved
    }

    @ViewBuilder
    private func messageContextMenu(for message: ChatMessageRowModel) -> some View {
        if message.outboundSendDeliveryState == .notSent {
            Button("Edit and resend", systemImage: "square.and.pencil") {
                rowActions.performSendRecovery(.editAndResend, messageObjectID: message.messageObjectID)
            }
            Button("View send error", systemImage: "exclamationmark.circle") {
                viewModel.showReplyFailure(messageObjectID: message.messageObjectID)
            }
        } else if message.outboundSendDeliveryState == .deliveryUnknown {
            Button("Check delivery", systemImage: "arrow.clockwise") {
                rowActions.performSendRecovery(.checkDelivery, messageObjectID: message.messageObjectID)
            }
        }
        // A just-sent bubble awaiting its echo is refused as a reply target
        // (sync is about to delete it), so do not offer a Reply that does
        // nothing.
        if message.outboundSendDeliveryState == .none && !message.isAwaitingSyncEcho {
            Button(action: { viewModel.setReplyingTo(messageObjectID: message.messageObjectID) }) {
                SwiftUI.Label("Reply", systemImage: "arrow.turn.up.left")
            }
        }
        Button(action: { viewModel.setMessageToForward(messageObjectID: message.messageObjectID) }) {
            SwiftUI.Label("Forward", systemImage: "arrow.turn.up.right")
        }
        if message.hasOriginalEmailContent {
            Button(action: { onOpenFullMessage(message.messageObjectID, .contextMenu) }) {
                SwiftUI.Label("View original email", systemImage: "doc.richtext")
            }
        }
        // This message's own tools, never the conversation's. Only while Developer Mode is on.
        if isDeveloperModeEnabled && MessageDeveloperToolsMenu.isAvailable {
            MessageDeveloperToolsMenu { action in
                developerToolsRequest = MessageDeveloperToolsRequest(
                    action: action,
                    messageObjectID: message.messageObjectID
                )
            }
        }
    }

    private func senderRunKey(for message: ChatMessageRowModel?) -> String? {
        coordinator.senderRunKey(
            for: message,
            isEffectivelyOneToOneConversation: isEffectivelyOneToOneConversation
        )
    }

    private func senderGroupingMessages(for displayedMessages: [ChatMessageRowModel]) -> [ChatMessageRowModel] {
        guard !displayedMessages.isEmpty else { return displayedMessages }
        guard let boundaryMessage = messageRow(atAbsoluteIndex: visibleRangeEndIndex(for: displayedMessages) + 1) else {
            return displayedMessages
        }
        guard displayedMessages.last?.objectID != boundaryMessage.objectID else { return displayedMessages }
        return displayedMessages + [boundaryMessage]
    }

    private func visibleRangeEndIndex(for displayedMessages: [ChatMessageRowModel]) -> Int {
        guard !displayedMessages.isEmpty else { return -1 }
        return scrollState.visibleRangeStartIndex + displayedMessages.count - 1
    }

    private func messageRow(atAbsoluteIndex index: Int) -> ChatMessageRowModel? {
        guard index >= 0 else { return nil }
        return scrollState.rowForGrouping(atAbsoluteIndex: index)
    }

    private func shouldRefreshForPersonDisplayInfoChange(_ notification: Notification, messages: [ChatMessageRowModel]) -> Bool {
        let changedEmails = PersonDisplayInfoChangeNotification.emails(from: notification)
        guard !changedEmails.isEmpty else { return true }
        if !conversationParticipantEmails().isDisjoint(with: changedEmails) { return true }
        return messages.contains { message in
            [message.senderInfoEmail, message.effectiveSenderEmail, message.senderEmail]
                .compactMap { $0 }
                .map(EmailNormalizer.normalize)
                .contains { changedEmails.contains($0) }
        }
    }

    private func conversationParticipantEmails() -> Set<String> {
        Set((conversation.participants ?? [])
            .compactMap { $0.person?.email }
            .map(EmailNormalizer.normalize)
            .filter { !$0.isEmpty })
    }

    private func performBottomAnchor(_ step: ChatMessagesCoordinator.BottomAnchorStep, proxy: ScrollViewProxy) {
        ChatBottomInsetPolicy.coordinatorDidScroll(state: &transcriptShiftTracking.shiftState)
        if step.kind == .realizationNudge {
            // A real offset change away from the pinned end, so the lazy
            // stack fills the rect it is moved to; the coordinator scrolls
            // back to the anchor one frame later
            // (`ChatTranscriptRealizationPolicy`). Unanimated and under the
            // opaque cover. A one-row window has no target and takes the
            // bottom-anchor scroll below instead.
            let rows = ChatTranscriptIdentityPolicy.rows(for: scrollState.visibleMessages)
            if let targetIndex = ChatTranscriptRealizationPolicy.nudgeTargetIndex(
                rowCount: rows.count
            ) {
                Log.diagnostic(.chatView, level: .info, step.logMessage, category: .ui)
                proxy.scrollTo(rows[targetIndex].id, anchor: .bottom)
                return
            }
        }
        if step.animated {
            withAnimation(.easeOut(duration: UIConfig.scrollAnimationDuration)) {
                Log.diagnostic(.chatView, level: .info, step.logMessage, category: .ui)
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
        } else {
            Log.diagnostic(.chatView, level: .info, step.logMessage, category: .ui)
            proxy.scrollTo(bottomID, anchor: .bottom)
        }
    }
}

private struct ChatReplyComposerOverlay: View {
    @ObservedObject var composerState: ChatComposerState
    let conversation: Conversation
    @Binding var measuredHeight: CGFloat
    let focus: ChatComposerFocus
    let style: ChatComposerStyle
    let onSend: () async -> Bool

    /// The composer keeps this structure in every style: an overlay at the transcript's bottom
    /// whose measured height is the transcript's bottom inset (`ChatBottomInsetPolicy`). A
    /// style changes only what is drawn behind the controls (`ChatComposerPolicy.backdrop`)
    /// and the controls themselves (`ChatReplyBar`).
    var body: some View {
        let backdrop = ChatComposerPolicy.backdrop(for: style)
        VStack(spacing: 0) {
            if backdrop == .dividerOverOpaqueBar {
                Divider()
            }
            ChatReplyBar(
                replyText: Binding(
                    get: { composerState.replyText },
                    set: { composerState.setReplyTextFromField($0) }
                ),
                replyingTo: $composerState.replyingTo,
                attachments: $composerState.attachments,
                conversation: conversation,
                isSending: composerState.isSending,
                onSend: onSend,
                focus: focus,
                style: style,
                isProcessingAttachments: $composerState.isProcessingAttachments,
                isPreparingPastedPictures: composerState.isPreparingPastedPictures,
                unavailableReplyTargetURI: $composerState.unavailableReplyTargetURI,
                announcedReplyRecipients: composerState.announcedReplyRecipients,
                recoveredReplyEnvelope: composerState.recoveredReplyEnvelope,
                fileDrop: $composerState.pendingFileDrop,
                attachmentRowWriter: composerState.attachmentRowWriter
            )
        }
        .background {
            switch backdrop {
            case .dividerOverOpaqueBar:
                Color.systemBackground
            case .fade:
                // The transcript shows under the composer and fades out towards the
                // window's edge. It takes no clicks: between the controls they reach the
                // rows underneath.
                LinearGradient(
                    colors: [Color.systemBackground.opacity(0), Color.systemBackground.opacity(0.9)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
        }
        .background(
            GeometryReader { geometry in
                Color.clear
                    .onAppear { measuredHeight = geometry.size.height }
                    .onChange(of: geometry.size.height) { _, newHeight in
                        measuredHeight = newHeight
                    }
            }
        )
    }
}

/// Applies `ChatTranscriptScrollAnchorPolicy` per `ScrollAnchorRole` on
/// iOS 18 and later, and the single `.top` anchor the transcript always used
/// below that.
private struct ChatTranscriptScrollAnchors: ViewModifier {
    let isTranscriptRevealed: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .defaultScrollAnchor(
                    ChatTranscriptScrollAnchorPolicy.initialOffset,
                    for: .initialOffset
                )
                .defaultScrollAnchor(
                    ChatTranscriptScrollAnchorPolicy.sizeChanges(
                        isTranscriptRevealed: isTranscriptRevealed
                    ),
                    for: .sizeChanges
                )
                .defaultScrollAnchor(
                    ChatTranscriptScrollAnchorPolicy.alignment,
                    for: .alignment
                )
        } else {
            content.defaultScrollAnchor(.top)
        }
    }
}

private struct ChatScrollGeometryPreference {
    var bottomAnchorBounds: Anchor<CGRect>?
    var contentBounds: Anchor<CGRect>?

    init(
        bottomAnchorBounds: Anchor<CGRect>? = nil,
        contentBounds: Anchor<CGRect>? = nil
    ) {
        self.bottomAnchorBounds = bottomAnchorBounds
        self.contentBounds = contentBounds
    }
}

private struct ChatScrollGeometry: Equatable {
    let bottomAnchorFrame: CGRect
    let contentFrame: CGRect
    let viewportSize: CGSize
    /// The newest displayed row's view is in the hierarchy
    /// (`VirtualScrollState.isNewestVisibleRowRealized`). Part of the
    /// geometry so its change re-reports through the same `onChange`.
    let isNewestRowRealized: Bool
    /// The text size the report was laid out under. In the report itself,
    /// not read from `onChange(of: dynamicTypeSize)`: the report carrying a
    /// new size's growth ran before that `onChange` in the same update
    /// (`ChatTranscriptTextSizeFollowPolicy`).
    let dynamicTypeSize: DynamicTypeSize
}

private struct ChatScrollGeometryPreferenceKey: PreferenceKey {
    static let defaultValue = ChatScrollGeometryPreference()

    static func reduce(
        value: inout ChatScrollGeometryPreference,
        nextValue: () -> ChatScrollGeometryPreference
    ) {
        let nextValue = nextValue()
        value.bottomAnchorBounds =
            nextValue.bottomAnchorBounds ?? value.bottomAnchorBounds
        value.contentBounds = nextValue.contentBounds ?? value.contentBounds
    }
}
