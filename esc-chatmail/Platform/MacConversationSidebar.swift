#if os(macOS)
import SwiftUI
import CoreData

/// The Mac window's sidebar: the conversation list, its search field and its filter menu
/// (`MacMailboxView` owns it; `docs/mac-imessage-ui-plan.md`, PR 1).
///
/// It is the Mac's counterpart of `ConversationListView`, not a second mode of it. That list's
/// body is iOS chrome: a bottom bar, a Select mode with checkboxes, a tap gesture that would
/// swallow the click a selection needs, and a `navigationDestination`. What the two share is what
/// has to stay the same: the view model (so live updates still come from its `objectsDidChange`
/// pipeline, never a `@FetchRequest`), the row view, the banners, the filter menu and the
/// lifecycle work.
///
/// The selection is the list's own (`List(selection:)`): a click selects, Shift-click and
/// Command-click extend, and the arrow keys move it. One selected row is the open chat
/// (`MacSidebarSelectionPolicy`).
///
/// A row's id in the list is a `MacSidebarRowID`, never the conversation's `NSManagedObjectID`
/// itself: identified by object IDs, the list drew the wrong rows once any row had moved. The
/// mailbox's selection stays a set of object IDs, and this view converts at the list's edge
/// (`rowSelection`).
///
/// How a selected row looks is the sidebar's, not the list's: the row sits on a fill the sidebar
/// draws, in colors to match, so the open conversation stays in the accent color while the caret
/// is in the reply field (`MacSidebarRowSelectionPolicy`). The list draws no selection of its
/// own under the fill: a guard behind the list turns that off as the sidebar opens, before any
/// row is selected (`MacSidebarListSelectionGuardView`).
struct MacConversationSidebar: View {
    @ObservedObject var viewModel: ConversationListViewModel
    @ObservedObject var abandonedActions: AbandonedPendingActionsModel
    @ObservedObject var exhaustedMessages: ExhaustedSyncMessagesModel
    /// Observed only for `isBlockedByInsufficientStorage`, as in `ConversationListView`.
    @ObservedObject var syncEngine: SyncEngine
    @Binding var selection: Set<NSManagedObjectID>
    let currentUserEmail: String
    let participantLoader: ParticipantLoader
    let viewContext: NSManagedObjectContext
    /// Archive and Report Spam for rows of this list: the Delete key and the context menu.
    /// `MacMailboxView` runs them, because they also move the selection.
    let onArchive: @MainActor (Set<NSManagedObjectID>) -> Void
    let onReportSpam: @MainActor (Set<NSManagedObjectID>) -> Void
    /// A row's swipe: its Archive, and its Report Spam once the question is answered.
    /// `MacMailboxView` runs it through the single-conversation actions, as the iPhone's swipe
    /// does, after moving the selection.
    let onSwipeAction: @MainActor (ConversationRowSwipePolicy.TrailingAction, NSManagedObjectID) -> Void
    let onNewMessage: @MainActor () -> Void

    @FocusState private var isSearchFieldFocused: Bool
    /// The row's Report Spam waiting for its answer (`conversationSpamConfirmation`). The context
    /// menu's Report Spam does not ask: it is chosen from a menu, not one tap away from Archive.
    /// A property wrapper, so it is no parameter of the memberwise initializer `MacMailboxView`
    /// uses (see `appearsActive`).
    @State private var spamReportAwaitingAnswer: ConversationRowSwipePolicy.SpamReportRequest?
    /// Whether this window is the one the user is working in (`WindowAppearsActive` says what
    /// that means on the Mac). A selected row is gray in a window that is not.
    ///
    /// Read from the environment here, not through a `WindowAppearsActive` property as in
    /// `ChatView`. `MacMailboxView` builds this view with its memberwise initializer, and
    /// `private var x = WindowAppearsActive()` is a parameter of that initializer under Swift
    /// 6.3 (Xcode 26, which CI builds with), which makes the initializer private. A private
    /// property with a property wrapper is not a parameter under either compiler. Swift 6.4
    /// (Xcode 27) leaves the plain property out too, so that spelling builds on this Mac and
    /// fails only CI's "Build (macOS)".
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        // Empty unless several rows are selected, and then one pass over the rows down to the
        // last selected one.
        let selectionJoins = MacSidebarRowSelectionPolicy.joins(
            orderedIDs: viewModel.filteredConversationItems.lazy.map(\.id),
            selection: selection
        )
        // What Command-Shift-U acts on. One selected row, the usual case, costs no pass over
        // the rows.
        let readStateTargets = MacSidebarSelectionPolicy.readStateTargets(
            selection: selection,
            visibleIDs: viewModel.filteredConversationItems.lazy.map(\.id)
        )
        List(selection: rowSelection) {
            if syncEngine.isBlockedByInsufficientStorage {
                InsufficientStorageBanner(onTryAgain: {
                    Task { await viewModel.performSync() }
                })
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden, edges: .top)
                // A banner is not a conversation: it must not join the selection, which
                // decides the open chat.
                .selectionDisabled()
            }
            if let summary = abandonedActions.summary {
                AbandonedPendingActionsBanner(
                    summary: summary,
                    onRetry: abandonedActions.retryAll,
                    onDismiss: abandonedActions.dismissAll
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden, edges: .top)
                .selectionDisabled()
            }
            if let summary = exhaustedMessages.summary {
                ExhaustedSyncMessagesBanner(
                    summary: summary,
                    gmailURL: exhaustedMessages.gmailURL,
                    onRetry: exhaustedMessages.retryAll
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden, edges: .top)
                .selectionDisabled()
            }
            // While a filter is on, a line right above the conversations says which, with a
            // button that shows them all again: the filter button carries no badge, whose bare
            // 1 read as an unread message (`MacSidebarFilterNoticePolicy`).
            if let filterNotice = MacSidebarFilterNoticePolicy.noticeText(for: viewModel.currentFilter) {
                MacSidebarFilterNotice(
                    text: filterNotice,
                    onShowAll: { viewModel.currentFilter = .all }
                )
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden, edges: .top)
                // Not a conversation either: it must not join the selection.
                .selectionDisabled()
            }
            // The row's identity, and so its selection value, is the conversation's object ID
            // inside a `MacSidebarRowID`. Never `ConversationListItem.id` itself: identified by
            // object IDs, the list draws stale rows after a row moves.
            ForEach(viewModel.filteredConversationItems, id: \.sidebarRowID) { item in
                let selectionFill = MacSidebarRowSelectionPolicy.fill(
                    isSelected: selection.contains(item.id),
                    windowAppearsActive: appearsActive
                )
                let isLeavingList = viewModel.conversationIDsLeavingList.contains(item.id)
                let offersSwipes = ConversationRowSwipePolicy.offersSwipes(
                    isSelecting: false,
                    isLeavingList: isLeavingList
                )
                ConversationRowView(
                    snapshot: item.snapshot,
                    conversationObjectID: item.id,
                    conversationContext: viewContext,
                    currentUserEmail: currentUserEmail,
                    participantLoader: participantLoader,
                    metrics: .mac,
                    palette: MacSidebarRowSelectionPolicy.palette(on: selectionFill)
                )
                // A row whose archive or report is running stays until its save lands; dimmed,
                // it shows the action was taken (`conversationIDsLeavingList`). The row only,
                // not the selection fill behind it.
                .opacity(ConversationRowSwipePolicy.rowOpacity(isLeavingList: isLeavingList))
                // The fill and the palette above come from one decision and go together:
                // without this the row's white text sits on the list's own gray selection.
                // Nil for a row that is not selected, which then has the list's own background.
                .listRowBackground(
                    MacSidebarRowSelectionBackground(
                        fill: selectionFill,
                        joins: selectionJoins[item.id] ?? .none
                    )
                )
                .onAppear {
                    viewModel.loadMoreIfNeeded(currentItem: item)
                }
                // A full swipe archives; Report Spam is a partial swipe's and asks first
                // (`conversationRowTrailingSwipeActions`, shared with the iPhone's list).
                .conversationRowTrailingSwipeActions(
                    isEnabled: offersSwipes,
                    onArchive: { onSwipeAction(.archive, item.id) },
                    onReportSpam: {
                        spamReportAwaitingAnswer = .init(
                            conversationID: item.id,
                            shownName: ConversationRowView.displayedName(
                                snapshot: item.snapshot,
                                conversationObjectID: item.id,
                                currentUserEmail: currentUserEmail,
                                participantLoader: participantLoader
                            )
                        )
                    }
                )
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if offersSwipes {
                        Button {
                            viewModel.toggleConversationReadState(withID: item.id)
                        } label: {
                            // Named as the iPhone row's accessibility action for it is.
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
        // The rows' timestamps redraw when the day changes (`CalendarDayClockModifier`): the
        // sidebar stays on screen for the whole sign-in, often past midnight. Set on the list,
        // not above the split view, where the open chat is.
        .calendarDayClock()
        // The style that draws Messages' list on the Mac: an inset, rounded selection and
        // separators that start at the text. `.sidebar` draws neither (measured off screen on
        // macOS 27.2; `docs/mac-imessage-ui-plan.md`, "Spike results").
        .listStyle(.inset)
        // Turns the list's own selection off, so the rows' fills are the only selection drawn.
        // Behind the list, not only in a selected row's fill: turning it off reloads the
        // list's table, and here that happens as the sidebar opens, with no row selected and
        // the rows yet to load. Left to the fill, it happened at the first click on a row,
        // inside SwiftUI's drawing of that row (`MacSidebarListSelectionGuardView`).
        .background {
            MacSidebarListSelectionGuard()
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .animation(nil, value: viewModel.filteredConversationItems.count)
        // The question is a sheet on the mailbox window, so the menu commands that refuse under
        // a sheet (New Message, Sign Out…) refuse while it asks (`FocusedWindowSheet`,
        // `MailboxWindowSheet`); not seen in the app. The answer goes through `onSwipeAction`,
        // once the sheet is gone, so `MacMailboxView` moves the selection off the row, where it
        // was the open chat, as it does for the context menu.
        .conversationSpamConfirmation(
            for: $spamReportAwaitingAnswer,
            isListed: { viewModel.listsConversation(withID: $0) },
            onConfirm: { onSwipeAction(.reportSpam, $0) }
        )
        // The menu's rows are the ones right-clicked: the whole selection when the click is
        // inside it, otherwise just the clicked row, which the selection then does not follow.
        .contextMenu(forSelectionType: MacSidebarRowID.self) { rowIDs in
            contextMenuItems(for: MacSidebarRowID.conversationIDs(for: rowIDs))
        }
        // Delete archives the selected rows, as it removes the selected rows of any Mac list.
        // It reaches here only while the list has the keyboard focus, not while a text field
        // does.
        .onDeleteCommand {
            onArchive(selection)
        }
        .searchable(text: $viewModel.searchText, placement: .sidebar, prompt: Text("Search"))
        .searchFocused($isSearchFieldFocused)
        .toolbar {
            // Pushes the filter menu to the sidebar's trailing edge, where Messages has it.
            // Without it the item sits right after the window's close, minimize and zoom
            // buttons.
            ToolbarSpacer(.flexible)
            ToolbarItem {
                ConversationFilterMenu(currentFilter: viewModel.currentFilter) { filter in
                    viewModel.currentFilter = filter
                }
                // No `badge(_:)`: on a toolbar button it draws only a count, and a 1 there read
                // as one unread message. The line above the list's rows says a filter is on
                // (`MacSidebarFilterNotice`). These name the filter: to VoiceOver as the button's
                // value and to the pointer as its tooltip.
                .accessibilityValue(MacSidebarFilterNoticePolicy.spokenValue(for: viewModel.currentFilter))
                .help(MacSidebarFilterNoticePolicy.helpText(for: viewModel.currentFilter))
            }
        }
        .focusedSceneValue(
            \.mailboxMenuActions,
            MailboxMenuActions(
                newMessage: onNewMessage,
                search: { isSearchFieldFocused = true },
                sync: { Task { await viewModel.performSync() } },
                readState: viewModel.readStateCommand(forConversationsWithIDs: readStateTargets),
                changeReadState: { viewModel.changeReadState(ofConversationsWithIDs: readStateTargets) }
            )
        )
    }

    /// The list's selection: the mailbox's (`selection`), as the list's row ids.
    private var rowSelection: Binding<Set<MacSidebarRowID>> {
        Binding(
            get: { MacSidebarRowID.rowIDs(for: selection) },
            set: { selection = MacSidebarRowID.conversationIDs(for: $0) }
        )
    }

    @ViewBuilder
    private func contextMenuItems(for conversationIDs: Set<NSManagedObjectID>) -> some View {
        // Empty for a right-click on a banner or on the space below the last row.
        if !conversationIDs.isEmpty {
            Button("Archive", systemImage: "archivebox") {
                onArchive(conversationIDs)
            }
            if conversationIDs.count == 1,
               let conversationID = conversationIDs.first,
               let item = viewModel.filteredConversationItems.first(where: { $0.id == conversationID }) {
                Button(
                    item.snapshot.inboxUnreadCount > 0 ? "Mark as Read" : "Mark as Unread",
                    systemImage: item.snapshot.inboxUnreadCount > 0 ? "envelope.open" : "envelope.badge"
                ) {
                    viewModel.toggleConversationReadState(withID: conversationID)
                }
            }
            Button("Report Spam", systemImage: "exclamationmark.triangle") {
                onReportSpam(conversationIDs)
            }
        }
    }
}
#endif
