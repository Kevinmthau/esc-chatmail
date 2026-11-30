import SwiftUI
import CoreData

struct ConversationListView: View {
    @ObservedObject private var authSession: AuthSession
    @StateObject private var viewModel: ConversationListViewModel
    @StateObject private var abandonedActions: AbandonedPendingActionsModel
    @StateObject private var exhaustedMessages: ExhaustedSyncMessagesModel
    /// Observed only for `isBlockedByInsufficientStorage`; sync progress publishes through its
    /// own `SyncUIState`, so this does not re-render the list while a run is in flight.
    @ObservedObject private var syncEngine: SyncEngine
    private let deps: Dependencies
    private let viewContext: NSManagedObjectContext
    /// Built once at init instead of inside `navigationDestination`: the bundle
    /// holds only stable service references, stateless service instances, and
    /// factory closures — nothing per-conversation — so rebuilding it on every
    /// destination body evaluation only churned fresh service instances.
    /// `ContentView` recreates this view across sign-out/sign-in, so the bundle
    /// never outlives the account it was built for.
    private let chatDependencies: ChatDependencies

    @MainActor
    init(deps: Dependencies? = nil) {
        let resolvedDeps = deps ?? Dependencies.shared
        self.deps = resolvedDeps
        self.viewContext = resolvedDeps.viewContext
        self.chatDependencies = resolvedDeps.makeChatDependencies()
        _authSession = ObservedObject(wrappedValue: resolvedDeps.authSession)
        _syncEngine = ObservedObject(wrappedValue: resolvedDeps.syncEngine)
        _viewModel = StateObject(
            wrappedValue: ConversationListViewModel(
                dependencies: resolvedDeps.makeConversationListDependencies()
            )
        )
        _abandonedActions = StateObject(
            wrappedValue: AbandonedPendingActionsModel(manager: resolvedDeps.pendingActionsManager)
        )
        _exhaustedMessages = StateObject(
            wrappedValue: ExhaustedSyncMessagesModel(deps: resolvedDeps)
        )
    }

    var body: some View {
        conversationList
            .conversationListBottomBar(bottomBar)
            .environment(\.managedObjectContext, viewContext)
            .environmentObject(deps)
            .environmentObject(authSession)
    }

    // MARK: - Conversation List

    @State private var selectedConversation: Conversation?
    @State private var pendingConversationReference: ConversationReference?
    @State private var showingComposer = false
    /// The stored compose draft the launch re-opened (`ComposeDraftRestorePolicy`).
    @State private var restoredComposeDraft: RestoredComposeDraft?
    /// This mount's identity for the stored draft's one re-open (`ComposeSheetDirectory`): a
    /// remount, as after a sign-in, asks again.
    @State private var composeDraftMailboxMount = UUID()
    /// The row's Report Spam waiting for its answer (`conversationSpamConfirmation`).
    @State private var spamReportAwaitingAnswer: ConversationRowSwipePolicy.SpamReportRequest?
    @FocusState private var isSearchFieldFocused: Bool

    private var conversationList: some View {
        List {
            if syncEngine.isBlockedByInsufficientStorage {
                InsufficientStorageBanner(onTryAgain: {
                    Task { await viewModel.performSync() }
                })
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden, edges: .top)
            }
            if let summary = abandonedActions.summary {
                AbandonedPendingActionsBanner(
                    summary: summary,
                    onRetry: abandonedActions.retryAll,
                    onDismiss: abandonedActions.dismissAll
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden, edges: .top)
            }
            if let summary = exhaustedMessages.summary {
                ExhaustedSyncMessagesBanner(
                    summary: summary,
                    gmailURL: exhaustedMessages.gmailURL,
                    onRetry: exhaustedMessages.retryAll
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden, edges: .top)
            }
            ForEach(Array(viewModel.filteredConversationItems.enumerated()), id: \.element.id) { index, item in
                let isLeavingList = viewModel.conversationIDsLeavingList.contains(item.id)
                let offersSwipes = ConversationRowSwipePolicy.offersSwipes(
                    isSelecting: viewModel.isSelecting,
                    isLeavingList: isLeavingList
                )
                // One structural path for both selection modes: an if/else here
                // would make the arms `_ConditionalContent`, so toggling Select
                // tore down and rebuilt every visible row subtree (row @State
                // reset, `.task(id:)` re-fired, avatar loaders recreated) —
                // the same identity swap PR #182 removed inside the row view.
                // Mode differences live inside stable modifiers instead: the
                // checkbox is a conditional sibling, the tap gesture routes by
                // mode, and the swipe-action content empties while selecting
                // (empty content yields no swipe actions).
                HStack(spacing: 0) {
                    if viewModel.isSelecting {
                        selectionButton(for: item.id)
                    }
                    conversationRow(for: item)
                        .contentShape(Rectangle())
                        .onTapGesture { activateRow(item.id) }
                }
                // One element for VoiceOver and Voice Control: the row's own (its texts, and
                // its unread and pinned state as its value), a button that does what a tap does,
                // selected while it is in the selection; the checkbox is hidden, since the row
                // says the same (architecture review 2026-11, gap-accessibility-architecture#5).
                // Values passed to modifiers that are always applied, as the selection mode is,
                // never a Button around the row: its tint would recolor the name, whose standard
                // color is left to the row's surroundings.
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(ConversationRowAccessibilityPolicy.listRowTraits(
                    isSelecting: viewModel.isSelecting,
                    isSelected: viewModel.selectedConversationIDs.contains(item.id)
                ))
                .accessibilityAction { activateRow(item.id) }
                // The swipes' commands as the row's own actions, through the swipes' own calls
                // (`ConversationRowAccessibilityPolicy.rowActions`): SwiftUI does not give a
                // combined row its swipe actions on every iOS. Where it does (iOS 27.0), an
                // action of the same name is merged with the swipe's, so none is doubled.
                // Reversed because SwiftUI hands these to VoiceOver last first: reversed, they
                // come in the policy's order (both measured in the test host on iOS 27.0,
                // 2026-11-28; the order iOS 26 gives is not measured).
                .accessibilityActions {
                    ForEach(
                        ConversationRowAccessibilityPolicy.rowActions(
                            offersSwipes: offersSwipes,
                            isUnread: item.snapshot.inboxUnreadCount > 0
                        ).reversed(),
                        id: \.self
                    ) { action in
                        Button(action.name) {
                            switch action {
                            case .readState:
                                viewModel.toggleConversationReadState(withID: item.id)
                            case .reportSpam:
                                spamReportAwaitingAnswer = .init(
                                    conversationID: item.id,
                                    shownName: ConversationRowView.displayedName(
                                        snapshot: item.snapshot,
                                        conversationObjectID: item.id,
                                        currentUserEmail: authSession.userEmail ?? "",
                                        participantLoader: deps.participantLoader
                                    )
                                )
                            case .archive:
                                viewModel.archiveConversation(withID: item.id)
                            }
                        }
                    }
                }
                // A row whose archive or report is running stays until its save lands; dimmed,
                // it shows the action was taken (`conversationIDsLeavingList`).
                .opacity(ConversationRowSwipePolicy.rowOpacity(isLeavingList: isLeavingList))
                .listRowInsets(EdgeInsets())
                .listRowSeparator(index == 0 ? .hidden : .visible, edges: .top)
                // A full swipe archives; Report Spam is a partial swipe's and asks first
                // (`conversationRowTrailingSwipeActions`, shared with the Mac's sidebar).
                .conversationRowTrailingSwipeActions(
                    isEnabled: offersSwipes,
                    onArchive: { viewModel.archiveConversation(withID: item.id) },
                    onReportSpam: {
                        spamReportAwaitingAnswer = .init(
                            conversationID: item.id,
                            shownName: ConversationRowView.displayedName(
                                snapshot: item.snapshot,
                                conversationObjectID: item.id,
                                currentUserEmail: authSession.userEmail ?? "",
                                participantLoader: deps.participantLoader
                            )
                        )
                    }
                )
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if offersSwipes {
                        Button {
                            viewModel.toggleConversationReadState(withID: item.id)
                        } label: {
                            // Named as the row's accessibility action for it is.
                            if item.snapshot.inboxUnreadCount > 0 {
                                SwiftUI.Label(
                                    ConversationRowAccessibilityPolicy.RowAction.readState(isUnread: true).name,
                                    systemImage: "envelope.open"
                                )
                            } else {
                                SwiftUI.Label(
                                    ConversationRowAccessibilityPolicy.RowAction.readState(isUnread: false).name,
                                    systemImage: "envelope.badge"
                                )
                            }
                        }
                        .tint(.blue)
                    }
                }
            }
        }
        // The rows' timestamps redraw when the day changes; the clock is the modifier's, so a
        // new day re-runs no body of this view, whose `navigationDestination` holds the open
        // chat (`CalendarDayClockModifier`).
        .calendarDayClock()
        .listStyle(.plain)
        .animation(nil, value: viewModel.filteredConversationItems.count)
        .scrollDismissesKeyboard(.immediately)
        .conversationSpamConfirmation(
            for: $spamReportAwaitingAnswer,
            isListed: { viewModel.listsConversation(withID: $0) },
            onConfirm: { viewModel.reportSpamConversation(withID: $0) }
        )
        .navigationTitle(
            ConversationListChromePolicy.navigationTitle(
                isSelecting: viewModel.isSelecting,
                selectedCount: viewModel.selectedConversationIDs.count
            )
        )
        .navigationDestination(item: $selectedConversation) { conversation in
            ChatView(
                conversation: conversation,
                chatDependencies: chatDependencies,
                headerStyle: .navigationTitle,
                bubbleStyle: .standard,
                composerStyle: .bar,
                makeForwardComposeView: { context in
                    ComposeView(mode: .forward(context), deps: deps)
                }
            )
            .id(conversation.objectID)
        }
        .toolbar { toolbarContent }
        .refreshable { await viewModel.performSync() }
        .appSheet(isPresented: $showingComposer, mac: .sized(.compose), onDismiss: handleComposerDismiss) {
            ComposeView(
                mode: .newMessage,
                presentationStyle: .iMessage,
                deps: deps,
                onSendConversation: { conversationReference in
                    openConversationIfAvailable(conversationReference: conversationReference)
                }
            )
        }
        .appSheet(item: $restoredComposeDraft, mac: { _ in .sized(.compose) }, onDismiss: handleComposerDismiss) { draft in
            ComposeView(
                restoring: draft,
                deps: deps,
                onSendConversation: { conversationReference in
                    openConversationIfAvailable(conversationReference: conversationReference)
                }
            )
        }
        .onAppear { reopenStoredComposeDraftIfOwed() }
        // The list's own part of leaving the screen; the view model's teardown
        // is in the shared lifecycle below. Neither depends on the other.
        .onDisappear {
            isSearchFieldFocused = false
        }
        .conversationListLifecycle(
            viewModel: viewModel,
            abandonedActions: abandonedActions,
            exhaustedMessages: exhaustedMessages,
            viewContext: viewContext,
            authSession: authSession
        )
    }

    private func conversationRow(for item: ConversationListItem) -> some View {
        ConversationRowView(
            snapshot: item.snapshot,
            conversationObjectID: item.id,
            conversationContext: viewContext,
            currentUserEmail: authSession.userEmail ?? "",
            participantLoader: deps.participantLoader,
            metrics: .iOS
        )
        .onAppear {
            viewModel.loadMoreIfNeeded(currentItem: item)
        }
    }

    /// What a tap on a row does, and its accessibility default action: toggles its selection
    /// while the list is selecting, else opens its chat.
    private func activateRow(_ objectID: NSManagedObjectID) {
        if viewModel.isSelecting {
            viewModel.toggleSelection(for: objectID)
        } else {
            isSearchFieldFocused = false
            selectedConversation = resolveConversation(with: objectID)
        }
    }

    private func selectionButton(for objectID: NSManagedObjectID) -> some View {
        Button {
            viewModel.toggleSelection(for: objectID)
        } label: {
            Image(systemName: viewModel.selectedConversationIDs.contains(objectID) ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 22))
                .foregroundColor(viewModel.selectedConversationIDs.contains(objectID) ? .blue : .gray)
        }
        .buttonStyle(.plain)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        // The row it sits in is a button that toggles the same selection and says whether it
        // is selected (`ConversationRowAccessibilityPolicy.listRowTraits`).
        .accessibilityHidden(true)
    }

    // MARK: - Toolbar

    /// Select (Cancel while selecting) leads and the filter menu (Select All
    /// while selecting) trails, as in Messages. They stay plain toolbar items so
    /// the system styles them — glass capsule and circle on iOS 26.
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .leadingBarEdge) {
            Button(ConversationListChromePolicy.leadingButtonTitle(isSelecting: viewModel.isSelecting)) {
                isSearchFieldFocused = false
                withAnimation {
                    viewModel.toggleSelectionMode()
                }
            }
        }
        switch trailingToolbarItem {
        case .filterMenu:
            ToolbarItem(placement: .trailingBarEdge) {
                filterMenu
            }
        case let .selectAll(title, isEnabled):
            ToolbarItem(placement: .trailingBarEdge) {
                Button(title) {
                    viewModel.selectAllVisibleConversations()
                }
                .disabled(!isEnabled)
            }
        }
    }

    private var trailingToolbarItem: ConversationListChromePolicy.TrailingItem {
        ConversationListChromePolicy.trailingItem(
            isSelecting: viewModel.isSelecting,
            selectedCount: viewModel.selectedConversationIDs.count,
            visibleCount: viewModel.filteredConversationItems.count
        )
    }

    private var filterMenu: some View {
        ConversationFilterMenu(
            currentFilter: viewModel.currentFilter,
            showsDiagnosticsShare: AppPlatform.current == .iOS
        ) { filter in
            // Each choice resigns search focus itself: the menu now
            // sits in the navigation bar, where SwiftUI hosts it as a
            // native bar-button menu and a gesture on its label (the
            // old `simultaneousGesture` resign) is not reliably
            // delivered, and Menu has no pre-presentation hook.
            isSearchFieldFocused = false
            viewModel.currentFilter = filter
        }
    }

    // MARK: - Bottom Bar

    /// The compose button's height, and the search field's at the default text size, as in
    /// Messages. The field grows past it with Dynamic Type (about 84 points at the largest
    /// accessibility size) while the button stays this height.
    private static let bottomBarControlHeight: CGFloat = 48
    private static let bottomBarHorizontalPadding: CGFloat = 20
    private static let bottomBarBottomPadding: CGFloat = 8

    private var bottomBar: some View {
        Group {
            switch ConversationListChromePolicy.bottomBar(
                isSelecting: viewModel.isSelecting,
                selectedCount: viewModel.selectedConversationIDs.count
            ) {
            case .selectionActions:
                selectionActionBar
            case .searchAndCompose:
                searchAndComposeBar
            }
        }
    }

    private var selectionActionBar: some View {
        HStack(spacing: 20) {
            actionCapsuleButton(title: "Archive", systemImage: "archivebox") {
                viewModel.archiveSelectedConversations()
            }
            actionCapsuleButton(title: "Spam", systemImage: "exclamationmark.triangle") {
                viewModel.reportSpamSelectedConversations()
            }
        }
        .conversationListGlassGroup()
        .padding(.horizontal, Self.bottomBarHorizontalPadding)
        .padding(.bottom, Self.bottomBarBottomPadding)
    }

    /// Capsule-shaped action-bar button; the archive and spam buttons were
    /// byte-for-byte twins apart from icon, title, and action.
    private func actionCapsuleButton(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .medium))
                Text(title)
                    .font(.system(size: 17, weight: .medium))
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .conversationListGlassBackground(Capsule(), legacyMaterial: .thinMaterial)
        }
    }

    /// Messages' bottom bar: the search field takes all the width the compose
    /// button leaves.
    private var searchAndComposeBar: some View {
        HStack(spacing: 12) {
            searchBar
            composeButton
        }
        .conversationListGlassGroup()
        .padding(.horizontal, Self.bottomBarHorizontalPadding)
        .padding(.bottom, Self.bottomBarBottomPadding)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
                .font(.system(size: 18, weight: .medium))

            TextField("Search", text: $viewModel.searchText, prompt: Text("Search").foregroundColor(.secondary))
                .textFieldStyle(.plain)
                // 17 points at the default text size, as it was, and with Dynamic Type beyond
                // it (architecture review 2026-11, gap-accessibility-architecture#3).
                .font(.body)
                .focused($isSearchFieldFocused)

            if !viewModel.searchText.isEmpty {
                Button(action: { viewModel.searchText = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(.system(size: 18, weight: .medium))
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: Self.bottomBarControlHeight)
        .conversationListGlassBackground(Capsule(), isInteractive: false)
    }

    private var composeButton: some View {
        Button(action: {
            isSearchFieldFocused = false
            showingComposer = true
        }) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: Self.bottomBarControlHeight, height: Self.bottomBarControlHeight)
                .contentShape(Circle())
                .conversationListGlassBackground(Circle())
        }
        .accessibilityLabel("Compose new message")
        .accessibilityIdentifier("ComposeNewMessageButton")
    }

    /// Re-opens the compose draft a process killed with its sheet open left behind, at this
    /// list's first appearance and over no other sheet (`ComposeSheetDirectory.draftToReopen`).
    @MainActor
    private func reopenStoredComposeDraftIfOwed() {
        guard restoredComposeDraft == nil,
              let draft = ComposeSheetDirectory.shared.draftToReopen(
                  forMailboxMount: composeDraftMailboxMount,
                  in: viewContext,
                  canAccessMailbox: authSession.canAccessMailbox,
                  hasSheetUp: showingComposer
              ) else { return }
        restoredComposeDraft = draft
    }

    @MainActor
    private func handleComposerDismiss() {
        guard let conversationReference = pendingConversationReference else { return }
        openConversationIfAvailable(conversationReference: conversationReference)
    }

    /// Attempts immediate navigation to a conversation by persistent conversation reference.
    /// If the conversation is not resolvable yet, defers navigation until next sheet dismissal.
    @MainActor
    private func openConversationIfAvailable(conversationReference: ConversationReference) {
        isSearchFieldFocused = false
        guard let conversation = conversationReference.openableConversation(in: viewContext) else {
            pendingConversationReference = conversationReference
            return
        }

        selectedConversation = conversation
        pendingConversationReference = nil
    }

    private func resolveConversation(with objectID: NSManagedObjectID) -> Conversation? {
        try? viewContext.existingObject(with: objectID) as? Conversation
    }
}
