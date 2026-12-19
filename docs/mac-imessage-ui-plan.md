# Plan: make the Mac app look and work like Messages on the Mac

Written 2026-11-10 against `main` at `fd9b773d`, from a screenshot of Messages on macOS 26 and from reading the app's views. **Status (2026-12-19): the spike is done (2026-11-10), PR 1 is merged (PR 381, 2026-11-11, with PRs 382 and 385 after it), PR 2 is merged (PR 387, 2026-11-12, with PR 388 after it), PR 3 is merged (PR 389, 2026-11-12, with PRs 390 and 392 after it), PR 4 is merged (PR 394, 2026-11-12, with PRs 395 and 396 after it) and PR 5 is merged (PR 397, 2026-11-12, with PRs 400 and 402 after it); PR 6, which is optional, has not started: New Message is still a sheet (`MacMailboxView`).** The spike's results are under "Spike results". PRs 1 to 5 are compiled and unit-tested on both platforms but have not been seen in the app; "PR 1 as built" to "PR 5 as built" list what to check there. The Mac app's current look was read from the code, not seen: the app holds real mail, so nobody launches it to check UI (see "How each PR is checked"). **The first native build was used on 2026-11-12 (build 528), and its sidebar drew the wrong rows after the first sync.** The cause and the fix (PR 399, merged 2026-11-12) are under "Found in the app"; a Debug build with the fix was used on the real mailbox the same day, and its rows stayed right. The two changes to the selection guard that followed are merged too (PRs 401 and 403). After Kevin saw the sidebar's filter badge read as an unread count, a "Showing only" line replaced it (PR 734, merged 2026-12-07; "The filter badge, replaced"), which also lists what is still to check in the app.

This plan is the detailed version of the Windows, Layout, Toolbar and Selection items of Phase 2 in `docs/mac-app-plan.md`, plus a restyle that Phase 2 did not ask for. The Settings scene, file drag and drop, Save Attachment, the name and the icon stay in that document.

## Summary

- **Mac only.** iOS keeps its `NavigationStack`, its bottom bar and its bubbles exactly as they are. The rule from Phase 1 holds: iOS behavior doesn't change, and the full iOS suite stays green after every PR.
- **The big change is structure, not paint.** Today the Mac shows the iPhone UI in a window: one column that pushes a chat and pops back. Messages is two columns, a sidebar of conversations and the open chat beside it. That needs a `NavigationSplitView`, a selection the root owns, and a chat that no longer leaves by calling `dismiss()`.
- **A chat that stays open all day changes one behavior.** Opening a chat marks it read. In a split view a chat is "open" whenever it is selected, including while the app sits behind other windows. The mark-read gate needs the window's focus added to it on the Mac (PR 1).
- **Six PRs after one spike** (done; see "Spike results"). Split view first; then sidebar, header, bubbles and composer, each in its own files; inline New Message last and optional.
- **Views share code through values, not `#if`.** Row metrics, bubble style and status-line arrangement become values with an iOS case that equals today's constants, and tests pin that. Mac-only views are whole files in `#if os(macOS)`.

## What the screenshot shows, and what the app has

Sizes are read off the screenshot and are approximate (it may have been scaled). The final constants get measured against Messages on the Mac, side by side, the way the iOS row was (`ConversationRowView.swift:55`).

| Surface | Messages on the Mac | The app today (`file`) |
|---|---|---|
| Window | One window, no title. Sidebar about 35% of the width, glass, full height, with the traffic lights in it | `WindowGroup` holding `NavigationStack { ConversationListView }` (`ContentView.swift:19`) |
| Sidebar top | Filter button (glass circle, badge) at the trailing edge; search field below it, full width | Select and Filter in the toolbar; search and compose in a bottom bar (`ConversationListView.swift:266`) |
| Compose button | Leading edge of the chat's toolbar | Bottom bar, opens a sheet |
| Row | Unread dot, avatar about half the row's height, bold name, time at top right, two-line preview. No chevron. Separator starts at the text | Same parts at iPhone sizes, plus a chevron (`ConversationRowView.swift:184`) |
| Selected row | Rounded fill in the accent color, white text | No selection: a tap pushes the chat (`ConversationListView.swift:88`) |
| Chat header | Avatar centered, name in a glass capsule with a chevron under it; one button at the trailing edge. The transcript blurs as it scrolls under | Title text and a ⋯ menu (`ChatView.swift:68`) |
| Bubbles | Radius about 17, a tail on the last bubble of a run. Blue with white text, gray with black text. Width grows with the window | Radius 12, no tail, gray at 20% opacity, 280 points wide at most (`MessageBubbleStyle.swift`) |
| Time | A centered line ("**Today** 2:14 PM") between groups of messages | A timestamp and an unread dot under every bubble (`MessageMetadata.swift`) |
| Receipt | "Delivered" under the newest sent bubble, at the trailing edge | "Sent · 2:41 PM" on the newest row (`MessageSendStatusLinePolicy`) |
| Avatars in the chat | None in a one-to-one chat | A 24-point avatar beside incoming messages in every chat (`MessageBubble.swift:307`) |
| Emoji-only message | Large emoji, no bubble | A normal bubble |
| Image | About 60% of the transcript's width, radius 16 | 280 points wide at most (`ImageAttachmentBubble.swift:12`) |
| Composer | "+" glass circle, capsule field, emoji button. No send button, no divider; the transcript shows through | Photo and paperclip buttons, field, send button, divider, opaque background (`ChatReplyBar.swift:85`, `ChatMessagesView.swift:1058`) |

Things Messages has that mail does not, and this plan leaves out: FaceTime, tapbacks, typing indicators, message effects, read receipts, the pinned-conversation grid, dictation in the field.

## Decisions

Each has a recommendation; none blocks the spike or PR 1.

1. **Bubbles on iOS too?** Recommended: Mac first. The new shape is a `MessageBubbleStyle` case, so iOS can adopt it later by changing one value.
2. **Send button.** Messages on the Mac has none: Return sends. Recommended: Return sends, and a send arrow appears inside the field while it has content. Without it there is no way to send with the mouse, and nowhere to show that send is waiting on an attachment. A mail send can't be unsent. The spike adds one fact: left alone, Shift-Return sends too, so PR 5 makes it a new line.
3. **Time separators instead of a timestamp under every bubble.** Recommended: yes on the Mac, with the exact time as a hover tooltip. The per-message unread dot goes with it; the sidebar's dot stays.
4. **Subject lines.** Messages has none. Recommended: leave them as they are in this pass (above the bubble). Showing a subject only when it changes is a separate product decision.
5. **What is selected at launch.** Messages selects the newest conversation. Recommended: select nothing and show a placeholder, because selecting a chat marks it read.
6. **New Message.** Messages writes a new message in the chat column, not in a sheet. Recommended: keep the sheet until PR 6. Compose holds its sheet until transmission admission, and the inline version has to keep that contract.
7. **The header's trailing button.** FaceTime has no meaning here. Recommended: the existing ⋯ menu (Archive, Report Spam, Discard draft).
8. **Selection color.** Decided by the spike: the system accent. This Mac's accent is `#2E676B`, the teal in the screenshot, and a native selected row drew in it. The app's `AccentColor` asset is empty, so it already follows the system.
9. **The selected row while you type** (new, from the spike). A native list shows its selection in the accent color only while the list itself has keyboard focus. With the caret in the reply field, the selected conversation turns gray; in Messages it stays colored. Recommended: the row draws its own fill, which the spike showed covers the native one exactly. The cost is that the row also sets its own text colors. **PR 2 built the recommendation** (2026-11-11). Kevin had been told it was unconfirmed and has not said otherwise; going back to the list's own selection means deleting the row's `listRowBackground` and its palette argument in `MacConversationSidebar`.

## Spike results (2026-11-10)

**How.** Four throwaway programs outside the repo, built for macOS 26 and run on macOS 27.2: bare `swiftc` executables, each window at (-30000, -30000), with no activation policy set. None was ever the active app. Geometry was read from view frames, colors from pixels of the rendered views.

**Header: the avatar goes in the toolbar, the name capsule in a bar under it.**

- The window toolbar is 52 points tall and does not grow. A `.principal` item holding a 40-point avatar over the capsule is 60 points tall: it sticks out 4 points above the window's top edge and 4 below the toolbar.
- A 40-point avatar alone fits as the `.principal` item (6 to 46 points from the top) and takes clicks.
- The capsule in `safeAreaBar(edge: .top)` sits right under the toolbar, 30 points tall with its padding, and takes clicks. The transcript's first row starts under it, 82 points from the window's top; Messages' header is about 79.
- A view the chat column draws up into the toolbar's 52 points gets no clicks there: they go to the toolbar. So the avatar has to be a toolbar item, not an overlay.
- The `.principal` item is centered 2.5 points to the right of the chat column's center, at both window widths tried and whatever the trailing item's width. Offset the capsule by the same 2.5 points. That is for an item on the toolbar's glass. PR 3 takes the avatar off it, and the item is then centered 0.5 points to the right ("PR 3 as built").

**Sidebar: `.listStyle(.inset)` draws Messages' list; `.sidebar` does not.**

| | `.inset` | `.sidebar` |
|---|---|---|
| Selection with the list focused | Rounded fill, 10 points in from each edge, accent color (`#376368` here); the name turns white and the preview light | A lighter tint (`#4C787D`) |
| Selection without focus | Gray (`#E2E2E2`), text unchanged | Not captured |
| Separators | Drawn by default, from the text column's leading edge; none next to the selected row | None unless `.listRowSeparator(.visible)` |

- Both styles give a row 16 points of margin on each side and 4 points above and below its content.
- `Color.primary` and `Color.secondary` text adapt in a selected, focused row on their own. A blue unread dot does not; the row has to turn it white.
- `backgroundProminence` did not change when a row became emphasized in the probe. Do not build on it: pass the row whether it is selected.
- A fill the row draws itself (`listRowBackground`: 10 points in, radius 8, `selectedContentBackgroundColor`) covered the native gray selection with no pixel of it left showing (decision 9).
- Through `List(selection:)` over a `Set`: Down moved the selection, Shift-Down extended it, Delete reached `onDeleteCommand`, and the table offered the trailing and leading swipe actions.

**Toolbar and search.**

- `.searchable(placement: .sidebar)` puts the field under the toolbar row, 10 points in from the sidebar's edges, 28 points tall. That is where Messages has it.
- A toolbar item in the sidebar lands right after the traffic lights. With `ToolbarSpacer(.flexible)` before it, it sits at the sidebar's trailing edge, as in Messages.
- There is no `.badge` on toolbar content. `.badge(1)` on the `Menu` inside the item draws a count badge on the button (red by default).
- `.toolbar(removing: .sidebarToggle)` removes the Hide Sidebar button, which Messages does not have. `.toolbar(removing: .title)` hides the title.
- A `.navigation` item in the chat column sits 8 points right of the sidebar's edge. A `.primaryAction` menu with `.menuIndicator(.hidden)` is a 36-point circle at the trailing edge.

**Return in `TextField(axis: .vertical)`.**

| Key | What happened |
|---|---|
| Return | `onSubmit` ran; the text stayed |
| Shift-Return | `onSubmit` ran, the same as Return |
| Option-Return | A new line, no submit |
| Control-Return | One whitespace character, no submit |

- **Shift-Return would send.** The web app taught the opposite. An `onKeyPress(.return)` that acts only on Shift, and sends the field its own "new line" command (`insertNewlineIgnoringFieldEditor:`), added the line and did not submit.
- **`onKeyPress` runs before the text system.** A handler that took a bare Return left marked text marked: an input method never saw the key. So a bare Return must never be handled there. `onSubmit` comes from the field's own command path, after the input method.
- **After `onSubmit` the field selects all of its text, and it stays selected.** The next key replaced the whole draft. Resetting the selection through `TextField(text:selection:)` did not prevent it. A send that clears the field hides this. A send that is refused (an attachment still processing, a reply target gone) would leave the draft one keystroke from being replaced.

**Bubble tail.** One `Shape` drew both directions in light and dark: radius 17, capped at half the bubble's height; a tail 4 points wide; the incoming shape is the mirror image. The shape keeps those 4 points free on the tail's side whether or not it draws a tail, so the bubbles of a run line up.

**Not seen, and why.**

- **Glass and blur.** The captures draw none. Not seen: the glass behind the avatar's toolbar item and whether `sharedBackgroundVisibility(.hidden)` removes it, the capsule's glass, the scroll edge effect under the header, the sidebar's material behind an `.inset` list (it may need `scrollContentBackground(.hidden)`).
- **A real key window.** "Focused" was simulated by setting the row's `isEmphasized`, the way AppKit does. Menus and `Commands` were not run.
- **A real input method.** With text marked by hand and no input method running, one Return both committed the text and ran `onSubmit`. A real input method should take that first Return for itself. Check with Japanese input in the app before PR 5 ships.
- **Sidebar width.** In the probe's hand-made window, `navigationSplitViewColumnWidth(min: 240, ideal: 310, max: 420)` was ignored and the sidebar came up 144 points wide; it was set to 310 by hand. Check it in the app's `Window` scene. Answered 2026-11-11: the hand-made window was not the cause. The probe applied `toolbar(removing: .sidebarToggle)` after the width, as PR 1 then did, and that order is what makes the split view ignore the width (see "Fixed after the review of PR 382").
- **Rows inside the split view.** They did not draw in any capture, so the list was measured in a window of its own. Its frames inside the split view matched.

## PR 1: window and split view (structure only)

The largest PR, and the only one that changes behavior. Nothing is restyled.

- **Window.** On the Mac, a single `Window` scene instead of `WindowGroup`, with no title, a default size near the screenshot's, and a minimum size. One window, because `ChatReplyComposerDirectory` lets only the newest composer write a conversation's draft (`mac-app-plan.md`, "Windows").
- **Root.** `ContentView` branches: iOS keeps `NavigationStack { ConversationListView }` untouched; the Mac shows a new `MacMailboxView` (`NavigationSplitView`, sidebar and detail).
- **Sidebar.** A new `MacConversationSidebar` with `.listStyle(.inset)` (spike), not a second mode of `ConversationListView`. The iOS list's body is iOS chrome (bottom bar, selection checkboxes, a tap gesture that would swallow the click a selection needs, `navigationDestination`), and its comments record identity bugs specific to it. The two share what matters:
  - `ConversationListViewModel`, so live updates still come from its `objectsDidChange` pipeline. No `@FetchRequest` (CLAUDE.md).
  - `ConversationRowView`, the two banners, and the `onAppear`/`onDisappear` work, moved into one shared modifier so the two lists can't drift.
- **Selection.** `List(selection:)` over a `Set<NSManagedObjectID>`.
  - One selected: the detail column shows that chat, as `ChatView(...).id(objectID)`.
  - None: a "No Conversation Selected" placeholder.
  - Several (Shift-click, Cmd-click): a count with Archive and Report Spam, which call the existing selection service's batch actions.
  - A pure `MacSidebarSelectionPolicy` decides what happens when the selected conversation leaves the list: archived or deleted clears it (or moves to the next row); hidden by search or a filter keeps the chat open.
- **Leaving a chat.** `ChatView` calls `dismiss()` in three places: the drained-conversation exit, Archive and Report Spam (`ChatView.swift:172`, `303`, `307`). In a detail column there is nothing to dismiss. Give `ChatView` an `onExit` closure: iOS passes `dismiss`, the Mac clears the selection. `performConversationExitAction` already takes the closure, so the mid-send hold (`ChatConversationExitActionPolicy`) is unchanged.
- **Mark-read gate.** `isChatActiveAndUncovered` is true when the scene is active and no sheet covers the chat (`ChatView.swift:210`). On the Mac, add "this window is key and the app is active" (`appearsActive`). Not verified: what `scenePhase` reports for a Mac window behind other apps. If it stays `.active`, then without this change mail that arrives while the app is in the background is marked read unseen.
- **Composer directory.** Switching rows replaces the detail's `ChatView`. Check that the old one's `onDisappear` still calls `composerDidDisappear`, and that the unsent text of chat A is in its draft when the user comes back to A.
- **Commands and menus.**
  - Toolbar: New Message at `.navigation` in the chat column; the filter menu in the sidebar with `ToolbarSpacer(.flexible)` before it; `.searchable(placement: .sidebar)`; the sidebar toggle and the title removed. All as measured in the spike.
  - Column width: check that `navigationSplitViewColumnWidth` holds in the `Window` scene; the probe's window ignored it.
  - Keys: Cmd-N new message, Cmd-F search, Cmd-R sync (`.refreshable` has no gesture on the Mac), Delete archives, arrows move the selection.
  - Right-click on a row: Archive, Mark as Read or Unread, Report Spam.
- **Tests.** `MacSidebarSelectionPolicy`, the exit routing and the mark-read gate are pure functions with suites in `Mac.xctestplan`.

### PR 1 as built (2026-11-10)

**What is there.**

- `MailboxRootView` picks the shape: iOS is unchanged; the Mac shows `MacMailboxView`, a `NavigationSplitView` of `MacConversationSidebar` and `MacMailboxDetail`. The Mac app is one `Window` scene.
- The sidebar is an `.inset` list with `List(selection:)`, search at `.sidebar`, the filter menu at the sidebar's trailing edge, swipe actions, a right-click menu and Delete. The rows are still the iPhone's (chevron, iPhone metrics) until PR 2.
- Menu commands (`MailboxCommands`): New Message (Cmd-N, in place of New Window), Get New Mail (Cmd-R), Search (Cmd-F).
- Shared by both lists, so they cannot drift: the view model, the row, the banners, `ConversationFilterMenu`, `conversationListLifecycle` and `ConversationReference.openableConversation`.

**Where it differs from the plan above, or settles what the plan left open.**

- **What is selected after a conversation leaves.**
  - Your own Archive or Report Spam on the list (Delete, the menu, a swipe) moves the selection to the next row, so Delete, Delete, Delete works from the keyboard.
  - Everything else selects nothing: the chat's own ⋯ menu, a conversation that drains, one archived from another device. Selecting a row marks it read, and in those cases you did not pick one.
- **Closing the window quits the app.** SwiftUI does that for an app whose only scene is a `Window`. Before, with a window group, the app kept running. A quit still waits for a send in flight. Kevin decided on 2026-11-11 to keep this, over an app that stays running with its window closed (`mac-app-plan.md`, decision 7).
- **The sidebar's selection is its own,** not the select-mode set in `ConversationSelectionService`. That set is pruned to the visible rows on every list publish; bound to it, typing in the search field would close the open chat. Batch actions take the row IDs instead (`archiveConversations(withIDs:)`).
- **`dismiss()` in the chat column closes the window,** which is worse than the "nothing to dismiss" this plan assumed, since closing the window quits. `ChatView` now closes itself only through `exitChat()`, and a test reads the source to keep it that way.
- **The chat column is `Equatable` on the selection.** The mailbox view re-evaluates on every list publish, including each search keystroke; without the check each one would re-evaluate the open transcript.

**Checked.**

- The Mac app and its test target compile, unsigned, with no new warnings. The unsigned app was deleted and never launched.
- The full iOS suite passes: 4,847 tests.
- `Mac.xctestplan` passes in the signed, sandboxed test host: 237 tests in 19 suites, the two new ones (`MacSidebarSelectionPolicyTests`, `ChatViewExitTests`) among them. That host is the app itself, so the new `Window` scene and its commands at least start. It stays on the loading view (`initializeApp()` does nothing under tests), so it never builds the mailbox.
- Each new regression test was run against the change it guards, with that change undone: 11 of 12 failed as they should. The twelfth cannot fail that way and says so (`HONEST SCOPE`: the per-call task key in `ConversationSelectionService`).
- In an off-screen stand-in for the chat column (the spike's harness, not the app's views):
  - A chat swapped out by a selection change gets its `onDisappear`, which is what saves its draft and withdraws its composer. The new chat's `onAppear` runs first, then the old one's `onDisappear`.
  - 20 unrelated changes in the parent re-evaluated the column 20 times without the `Equatable` conformance, and not once with it.
- **Rebased 2026-11-11** onto `main` at `01fa227a`, which had gained the sheet presenter (PRs 379 and 380).
  - One change was needed: the New Message sheet in `MacMailboxView` is now presented with `appSheet(isPresented:mac:)`, as `main` requires of every sheet the Mac compiles. Before that the Mac build did not compile, because `macSheetSize(_:)` is gone.
  - Run again on the rebased tree: the full iOS suite, 4,880 tests, and `Mac.xctestplan` in the signed, sandboxed test host, 237 tests in 19 suites. All passed.
  - The revert-checks above were not repeated, and the app has still not been launched with this.

**Found by reading, not fixed here.**

- **A draft can lose its last words on a very fast A, B, A.** Leaving chat A schedules its draft save, which waits its turn behind other conversation mutations. If A is selected again before that save runs, the new composer loads the older stored draft and the pending save is dropped as stale (`ChatReplyComposerDirectory`). iOS has the same order of events but a pop and a push take half a second; arrow keys take none. The loss is the text typed since the last autosave (350 ms after a keystroke, longer if a sync holds the queue). It belongs with PR 5.
  - **Fixed 2026-11-12, in a PR of its own** (PR 5 left it out: it changes who holds the draft, not how the composer is drawn). A composer created for a chat now takes the draft from the composer that just left it, when that one's save has not run yet: its text, its reply target and its finalized attachments (`ChatViewModel.handOverOwedReplyDraft`, found through `ChatReplyComposerDirectory.withdrawnDraftOwner`). The new composer then makes the save the old one owed. The old composer is emptied of what it gave, so the newest composer is still the draft's only writer.
  - It takes the draft only from a composer that left the screen and still owes its save. One whose save has run gives nothing, and the stored draft is loaded as before: the store can then hold more than that composer does (an unsent reply merged in while no composer was open). A composer that is sending is left alone too. What was typed after its tap is handed on when the send releases it, as before, and nothing on the send path changed.
  - Not handed over: an attachment still importing when the chat was left. Its importer finds it through the old composer and may yet remove it. If the import finishes later, the file stays with that composer and reaches no draft, which was already so.
  - Checked with tests (`ChatViewModelTests`, "A chat reopened before the composer that left it has saved"), each run against its change undone. Not seen in the app.
- **Mail that arrives while the app is in the background stays unread after you come back** to the chat it is in, until you select another row and return. The gate only stops the marking; nothing marks on return. iOS behaves the same when you return to an open chat. Decide in PR 5 whether returning should mark it.
- **Arrow keys open, and mark read, every conversation they pass,** because that is what selecting does. If that is wrong for mail, the fix is a short pause before a newly selected chat opens.

**Fixed after the review of PR 381 (2026-11-11).** Two findings from that review. Neither fix has been seen in the app.

- **The sidebar could be dragged closed, with no control to reopen it.** Removing the toggle button does not stop a drag of the divider from closing the sidebar. `MacMailboxView` now owns the split view's column visibility and puts both columns back when the split view reports the sidebar closed (`MacSidebarVisibilityPolicy`).
  - Measured in a throwaway off-screen program on macOS 27.2, with a mouse drag of the divider sent to the split view. With no binding, and with `.constant(.all)`, the sidebar closed and stayed closed. With the reset it closed and reopened four times while the drag was held past the edge, and it was open when the drag ended.
  - That program's window ignored the column's minimum width, as the spike's did, so where the divider comes to rest in the app is not known.
- **New Message from the menu while a sheet is up.** Command-N under the reader, Participants or the Sign Out… confirmation asked for a second sheet on the same window. A Mac window shows one sheet at a time, so it would wait behind the first and appear when that one closed. The command now beeps and opens nothing while the focused window has a sheet attached (`MailboxMenuPolicy`), the rule the Sign Out… command already follows. Search and Get New Mail are unchanged.

**Fixed after the review of PR 382 (2026-11-11).** That review's two findings about the sidebar fix above, and one thing the measuring turned up. None of it has been seen in the app.

Measured on macOS 27.2 in a second throwaway program, this one a SwiftUI app with a `Window` scene, an invisible window and a sidebar carrying `MacConversationSidebar`'s modifiers. The divider was dragged from 320 points to 40 points past the window's leading edge with mouse events 16 ms apart, twice (70 events, then 30).

- **The reset alone is not a fix.** With only the visibility reset, the sidebar closed and reopened 69 times in those two drags: once a drag had gone far enough to close it, nearly every further event closed it again. The window ended 320 points wider: AppKit widens the window when it reopens a sidebar. The earlier measurement counted four in its one drag; how many events that drag had was not recorded.
- **The sidebar can no longer be dragged closed.** `macSplitViewColumnCannotCollapse()` puts an empty AppKit view in the sidebar column. It finds the `NSSplitViewItem` it is inside and turns `canCollapse` off (`MacSidebarCollapseGuardView`). With it the sidebar never closed, the visibility binding was never written, the divider stopped at the 260-point minimum and the window kept its width.
  - SwiftUI turns `canCollapse` back on: at each of six state changes of the split view's content, and after each write of the visibility binding. One assignment did not last, so the view holds it off with a key-value observation, which turned it off again every time.
  - The reset stays as the fallback (`MacSidebarVisibilityPolicy`). A sidebar closed in code (`NSSplitViewItem.isCollapsed`) was still reported as `.detailOnly` and reopened. `toggleSidebar(_:)` did nothing while `canCollapse` was off.
  - The guard depends on how SwiftUI builds a split view on macOS 27.2: an `NSSplitView` whose delegate is an `NSSplitViewController`, with the column's content inside one item's view. If a later system builds it another way, the guard finds nothing and the reset is all there is.
- **The sidebar's width was being ignored.** With `navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 480)` applied before `toolbar(removing: .sidebarToggle)`, the order PR 1 shipped, the sidebar came up 144 points wide with a 140-point minimum and no maximum. With the width applied last it came up 320 wide with a 260 minimum and a 480 maximum. `MacMailboxView` now applies it last, and `MacMailboxViewSourceTests` pins the order.
- **The review's second finding needed no change.** It asked whether a sidebar could end up closed without the reset hearing of it. A launch whose saved split view frames had the sidebar closed opened it with nothing reported: the state starts at `.all` and SwiftUI applies it. And on macOS 27.2 `.automatic` compares equal to `.doubleColumn`, so `.detailOnly` is the only one of the four values that does not show the sidebar, and a rule correcting "everything not known to be open" would be the same rule.
- Narrowing the window in code to 300 points, below its 700-point minimum, closed nothing whether `canCollapse` was on or off, and SwiftUI put the window back at 700.

**Not seen: check in the signed, sandboxed app.**

- The whole window: column widths, the toolbar, the empty and multiple-selection states.
- Selecting, Shift- and Cmd-click, arrows, Delete, the right-click menu, swipes.
- That closing a chat by its ⋯ menu's Archive clears the column and does not close the window.
- That mail arriving with the app in the background stays unread.
- The three menu commands, and whether `.searchable` adds a Find command of its own beside Search.
- Typing in the search field with a long chat open: the transcript should not stutter.
- Whether the sidebar's width holds: it should open 320 points wide and resize between 260 and 480.
- Dragging the sidebar's divider to the window's left edge: the divider should stop at 260 points and the sidebar should never close. If it closes and reopens, the guard did not find its split view item.
- Command-N with the reader or Participants open: a beep, and no New Message sheet when that sheet closes.

## PR 2: the sidebar's look

- **Row metrics as a value.** `ConversationRowView` takes a `ConversationRowMetrics`: `.iOS` holds today's constants unchanged, `.mac` holds the Mac's (avatar about 40 points, 13-point bold name, 13-point preview, no chevron). A test pins `.iOS` to today's numbers.
- **Selection** (decision 9). The sidebar passes each row whether it is selected. If the row draws its own fill: `listRowBackground` with the spike's geometry (10 points in, radius 8), in the accent color while the window is active and gray while it is not, and the row sets white text and a white unread dot to match. If the native selection stays: only the dot needs the row's help.
- **Separators** come with the `.inset` style, from the text column. Keep the row's `listRowSeparatorLeading` guide so an initials avatar doesn't pull them left (`ConversationRowView.swift:73`).
- **Filter button.** `.badge` on the `Menu` while a filter other than All is on.
- **Check in the app:** the sidebar's material behind the `.inset` list, which the captures could not show.

### PR 2 as built (2026-11-11)

**What is there.**

- **The row's numbers are a value.** `ConversationRowMetrics` holds the row's sizes, spacing and fonts, and `ConversationRowPalette` its colors. `ConversationRowView` takes its metrics as a required argument, so each list names its own: `.iOS` in `ConversationListView`, `.mac` in `MacConversationSidebar`.
  - `.iOS` and the standard palette are the literals the row held, moved. `ConversationRowMetricsTests` pins every field.
  - `.mac`: a 40-point avatar, an 8-point unread dot, the name 13 points bold (`.headline` on macOS), the preview and the time 13 points regular (`.body`), no chevron.
- **The avatar takes a diameter.** `AvatarStackView(…diameter:)`, 44 points by default. Everything inside it was a literal for 44 points and now scales from that: the small avatars of a group, their offsets, the initials' font. PR 3's 40-point header avatar can pass 40.
- **The sidebar draws the selection** (decision 9). `MacSidebarRowSelectionPolicy` decides two things from one input, and the sidebar applies both:
  - The fill behind the row (`listRowBackground`, `MacSidebarRowSelectionBackground`): the system's selection color while the window appears active, whether or not the list has the keyboard focus, and the system's gray while it does not. It has the spike's geometry, 10 points in with a radius of 8.
  - The row's colors on it: on the accent color the name, the unread dot and the pin are white, and the preview and the time are white at 80% (`ConversationRowPalette.onSelectionFill`). On the gray and on no fill the row keeps its standard colors.
- **The filter button has a badge** while a filter other than All is on (`MacSidebarFilterBadgePolicy`).

**Where it differs from the plan above, or settles what the plan left open.**

- **Selected rows that touch are drawn as one shape.** The list draws them so, rounded only at the ends, and that shape is still there under the fills. With every fill rounded at all four corners, the list's gray showed at the corners between two selected rows; this was seen in the first off-screen drawing. The fill is now square at an edge it shares with another selected row (`MacSidebarRowSelectionPolicy.joins`).
- **The badge is the number 1.** `badge(_:)` on a toolbar button's menu draws a count, and zero draws nothing, so the count is the number of filters on. The spike saw such a badge drawn red.
- **The time is in the preview's font,** as on iOS. The plan gave sizes for the name and the preview only.
- **The row is 73.5 points tall** in the sidebar's list, where the iPhone's row was 80.5. The list adds 16 points on each side of the row's content, as the spike measured, and the separator starts at the text, 80 points in.
- **The initials avatar keeps its white ring.** It is the avatar's own border and the iOS list has it too. It shows in a dark window and on a selected row; Messages has none.
- **The selection drew blue, not teal.** In the app's own process (the test host) the system's selection color was `#0064E1` in a light window and `#0059D1` in a dark one. The spike's program, on this Mac, drew `#2E676B`. This Mac has no accent color set (`defaults read -g AppleAccentColor` finds no key), and the app's `AccentColor` asset is empty. The fill uses the system's color whatever it is, so nothing here depends on the answer; decision 8 may.

**Checked.**

- **iOS draws the same pixels.** A throwaway hosted test drew the row and the avatar views on the simulator (iOS 27.0), on `main` at `b52b7f3d` and on this branch: six pictures, and each pair of PNG files is byte for byte the same.
  - Rows: a mailing list, a named person, a person with no name, the generic icon, unread, pinned, an empty snippet and a name that truncates, at the default text size and at accessibility 3, light and dark.
  - Avatars: initials, the generic icon, a photo, a group's fallback initials and its empty circle, groups of two, three and four, and a group with photos.
- **The Mac row was drawn off screen** by a second throwaway hosted test, in the signed, sandboxed test host on macOS 27.2: the real `ConversationRowView` with the Mac metrics, in a real `.inset` `List(selection:)`, with the sidebar's own row background. 24 pictures: light and dark, one row selected and several, the active fill and the gray one, with the list's rows marked emphasized (as AppKit marks them when the list has the focus) and not.
  - No pixel of the list's own gray selection was left showing inside the selected rows, in any of the eight active-fill pictures.
  - An unselected row is pixel for pixel the same with the sidebar's clear row background as without it.
  - With the list's own selection and the standard colors, an emphasized row's unread dot stayed blue on the blue fill, and its pin orange. That is what the palette is for.
- **Tests.** The full iOS suite passes: 4,912 tests. `Mac.xctestplan` passes in the signed, sandboxed test host: 270 tests in 26 suites, four of them new (`ConversationRowMetricsTests`, `AvatarStackViewLayoutTests`, `MacSidebarRowSelectionPolicyTests`, `MacSidebarFilterBadgePolicyTests`).
- **Revert-checks.** Each of the 22 changes named in the new tests' `Revert-check:` comments was undone alone, and each time the test that names it failed.

**Fixed after the review of PR 387 (2026-11-12).** That review's seven findings below the one that held the merge (the sidebar did not compile under CI's Swift 6.3, fixed in the PR itself). None of it has been seen in the app.

Measured on macOS 27.2 in two more throwaway programs, each an `.inset` `List(selection:)` in a window never put on screen, and then drawn in the test host with the real row.

- **The list no longer draws a selection of its own under the fill.** The fill covered the list's selection only because the two had the same shape, and that shape was measured on one system: the app also runs on macOS 26, where nothing here was run. A list that drew another shape would show gray around the fill whenever it did not have the keyboard focus. The fill now carries an empty AppKit view (`MacSidebarListSelectionGuardView`) that finds the `NSTableView` behind the list and sets its `selectionHighlightStyle` to `.none`, so there is one selection on screen.
  - The list is an `NSTableView` (a `SwiftUIOutlineListView`), and a view in a row's `listRowBackground` is inside it, four superviews down. `layout()` is the call that found it: the view is not inside the table yet when it joins its window.
  - With the style `.none` the list drew none of its gray selection, and none of its accent-colored one with its rows marked emphasized. A selection set from SwiftUI still reached the table's selected rows. The separators next to a selected row stayed hidden. The line between two selected rows stayed, darker without the focus and lighter with it, as under the list's own selection.
  - SwiftUI never set the style back: not when a row's content changed, the selection changed or was emptied, every row was replaced, or the list was resized, scrolled, disabled, or switched between light and dark. So the guard assigns it, again at each `layout()`, and holds no observation, unlike `MacSidebarCollapseGuardView`.
  - In the test host, 16 pictures of the real row in a real list (light and dark, one row selected and three, the active fill with the rows emphasized and not, the gray fill, and a control with no fill): the table's style was `.none` in every picture with a fill, and three selected rows drew as one shape.
  - It depends on how SwiftUI builds a list on macOS 27.2. Where the guard finds no table, the list's selection is still drawn under the fill and the fill covers it where the shapes agree, which is what PR 2 had. That is why the fill keeps the list's shape and its square joins. `MacSidebarRowSelectionBackgroundTests` mounts a real list in the Mac plan, so on the system those tests run on, a change in how a list is built fails a test.
  - Until the first row is selected there is no fill, so the table still has its own style then. Whether it draws that first selection for a frame was not measured.
- **A row that is not selected has no background view.** `MacSidebarRowSelectionBackground.init` returns nil for it, and `listRowBackground` takes nil as the list's own background. Before, every row carried a clear shape.
- **The walk for the joins stops at the last selected row.** The sidebar asks for the joins at every evaluation of its body. With several rows selected that was a pass over every loaded row; now it ends where the selection does, unless a selected row is hidden by a search or a filter.
- **A group's avatar takes its disc and its rings from the row's palette** (`GroupAvatarColors`). They were literals chosen for the list's background, so in a dark window a selected group's avatar was a near-black disc with black rings on the accent color. On the accent color they are now white rings on a disc of white at 25%, the same in light and dark. On the gray fill and on no fill they are the literals, unchanged. Drawn off screen in both appearances, beside the old colors.
  - **iOS draws the same pixels.** Six pictures from a throwaway hosted test on the simulator (iOS 27.0), on `main` at `1160dd23` and with these changes: rows at the default text size and at accessibility 3, and the avatar views (initials, the generic icon, photos, groups of two, three and four, a group's fallback initials and its empty disc), each in light and dark. Each pair of PNG files is byte for byte the same.
  - The single initials avatar keeps its white ring, as before.
- **The filter button says what its badge counts.** The badge is still the number 1. The button now has the filter's name as its accessibility value and a tooltip ("Showing only: Unread"; "Filter conversations" with All). Not checked with VoiceOver: whether it reads the badge's number as well is not known.
- **Tests.** `MacConversationSidebarSourceTests` now pins that the fill is decided from the window's active state and given its joins, which nothing did. The two joins tests without a `Revert-check:` have one, or say why none exists. The full iOS suite passes: 4,927 tests. `Mac.xctestplan` passes in the signed, sandboxed test host: 292 tests in 28 suites, two of them new (`MacSidebarListSelectionGuardViewTests`, `MacSidebarRowSelectionBackgroundTests`).
- **Revert-checks.** Each of the 26 changes named in these tests' `Revert-check:` comments was undone alone, and each time the test that names it failed.

**Not seen: check in the signed, sandboxed app.**

- The sidebar with real mail, beside Messages: the row's height, spacing and text sizes. `.mac` is a first reading of a screenshot, not a measurement.
- That the open conversation stays in the accent color with the caret in the reply field, and turns gray when another app comes to the front. The off-screen window was never active, so the pictures were drawn with the fill given, not decided from the window.
- Several selected rows: one shape, with no gray between them.
- A row for a person, and a photo at 40 points. The Mac pictures are of mailing-list rows, which ask Contacts nothing; a Mac test host cannot be given Contacts access.
- The filter badge: that it appears with a filter on and goes with All, and its color. With VoiceOver on: what it reads for the button with a filter on.
- A right-click on a row that is not selected: the ring the list draws around it while the menu is open. The list's own selection is turned off now, and the measuring could not show whether the ring goes with it.
- A selected group conversation, in a light window and a dark one: the avatar's disc and rings on the accent color.
- On a Mac running macOS 26, if one is to hand: a selected row with the caret in the reply field. No gray should show around the fill.
- The sidebar's material behind the list.
- A swipe and a right-click on a row that has the fill. Their code did not change.

### The filter badge, replaced (2026-12-03)

**Seen in the app.** The badge on the filter button read as one unread message. Kevin asked why a 1 was showing, over a sidebar that was empty because the Contacts filter was on. Nothing else on screen said a filter was hiding the mail: only the button's icon had changed, and the tooltip shows only when the pointer rests on the button.

**What changed.**

- **The filter button has no badge.** A toolbar button's `badge(_:)` draws only a count, so it cannot say what it counts. `MacConversationSidebarSourceTests` pins that the sidebar badges nothing.
- **A line above the conversations names the filter** while one is on: "Showing only: Contacts", with a Show All button that does what choosing All from the menu does (`MacSidebarFilterNotice`, `MacSidebarFilterNoticePolicy`, which replaces `MacSidebarFilterBadgePolicy`). Mail on the Mac shows a "Filtered by:" line at the top of its message list for the same reason. It is a row of the list, after the banners and before the first conversation, and it is not a row the selection can take.
- The button keeps its icon, its tooltip and its accessibility value, which name the filter.
- The filter itself is unchanged: it starts at All at every launch, and the sidebar still shows nothing more when a filter matches nothing. The line now sits alone at the top of the list then.

**Checked.** The line was drawn off screen in the ad-hoc-signed Mac test host (macOS 27.2) in an `.inset` `List(selection:)`, light and dark, 260 and 320 points wide, for each filter. With the filter's icon in front, "Showing only: Other" was cut to "Showing only:…" at 260 points, and with that fixed "Showing only: Contacts" wrapped after "Showing". So the line has no icon and wraps rather than truncates: every filter's words now fit on one line at 260 points. `Mac.xctestplan` passes under `--ci-mac-host` (1,050 tests), and so do the changed suites on iOS. Each of the 11 changes named in the new tests' `Revert-check:` comments was undone alone, and each time the test that names it failed.

**Not seen: check in the app.** The line with a filter on and its going with All, Show All, and the list's arrow keys moving past the line as they move past the banners.

## PR 3: the chat header

- **Avatar and name capsule,** as the spike measured: the avatar (`AvatarStackView`, 40 points) is the `.principal` toolbar item; the capsule is the content of `safeAreaBar(edge: .top)` on the transcript, shifted 2.5 points right to sit under it. Both open Participants.
- **The bar changes the transcript's top inset** by 30 points, a constant for every chat. The reveal pass anchors at the bottom, so this should not disturb it; check a short chat (fewer rows than fill the window) and a long one.
- **Check in the app:** the glass the toolbar puts behind the avatar (`sharedBackgroundVisibility(.hidden)` if it shows), and the blur under the header.
- **Photos.** `ChatViewModel` already loads `ParticipantInfo` for the title (`ChatViewModel.swift:1400`) and keeps only the name and the count. Publish the photos and names it already has, with the same `maxParticipants: 4`, or the row and the chat fork the rollup cache (`ConversationRowView.swift:6`).
- **Click on the capsule** opens Participants, as the title does today, and not for a list conversation (`allowsParticipantListPresentation`). It stays a sheet; a popover is later polish.
- **Trailing edge:** the ⋯ menu.

### PR 3 as built (2026-11-12)

**What is there.**

- **A chat takes its header from whoever shows it.** `ChatView` has a required `headerStyle` (`ChatHeaderStyle`): `.navigationTitle` in `ConversationListView`, `.avatarOverNameCapsule(.mac)` in `MacMailboxDetail`. `ChatHeaderPolicy` says what a style means, so `ChatView`'s body holds no platform check:
  - What the toolbar's principal item is: the name, as before, or the avatar at 40 points (`ChatHeaderAvatarButton`).
  - Whether there is a name bar, and its sizes (`ChatHeaderMetrics.mac`).
  - Whether the principal item keeps the toolbar's glass (below).
  - Whether a click opens Participants: not for a mailing list, the rule the iOS title's tap already had. (Changed 2026-11-16: a list's header opens the sheet too, on both platforms, and the policy no longer has this question. See the next note.)
- **The name is in a capsule in a bar on the transcript** (`MacChatHeaderNameBar`, put there by `View.macChatHeaderNameBar` with `safeAreaBar(edge: .top)`): the name and a chevron, on glass. The bar is 30 points tall whatever the name is, and whether a chat has one is fixed by its style, so the transcript's top inset is one number from the moment the chat mounts. `ChatMessagesView` did not change.
- **The avatar and the capsule both open Participants,** the same sheet through the same `appSheet`. For a mailing list neither is a button, and the capsule has no chevron. (Changed 2026-11-16: a header that did nothing on a tap read as broken on the iPhone, so every conversation's header now opens the sheet. A list's sheet is titled Senders and lists the people who have written to it, read from its messages, never its participant rows: `ParticipantsListPolicy`, `ParticipantLoader.resolveSenders`. Not seen on the Mac.)
- **The avatar is the row's.** `ChatHeaderPolicy.avatar` builds it from `ConversationRowPolicy`'s rules, so the header and the row cannot show different faces for one conversation.
  - `ChatViewModel` keeps the `ParticipantInfo` its title load already fetched (`participantInfo`), and asks for the row's four participants by one constant (`rollupMaxParticipants`).
  - Until that load lands the avatar is drawn from the row's entry in the rollup cache (`cachedParticipantInfo()`), so a chat opened from its row has its photo at once.
- **The trailing edge** is the chat's own ⋯ menu, as it was.

**Where it differs from the plan above, or settles what the plan left open.**

- **The avatar is taken off the toolbar's glass, and the capsule is offset 0.5 points, not 2.5.** Measured with the header's own views under a real window toolbar: a `NavigationSplitView` in a window the test host made and never showed, 900 and 1200 points wide, with a New Message button and a ⋯ menu beside the avatar.
  - Left as the toolbar draws it, the avatar's item sits inside an `NSToolbarPlatterView` holding an `NSGlassEffectView`, 40 by 40, and the drawing shows a crescent of it under the avatar. Its center is 2.5 points right of the chat column's center, the spike's number.
  - With `sharedBackgroundVisibility(.hidden)` (`ToolbarContent.macSharedBackgroundHidden`) there is no platter and no glass view, the drawing shows the avatar alone, and its center is 0.5 points right of the column's center.
  - So the two are one choice: `ChatHeaderPolicy.hidesPrincipalItemGlass` and `ChatHeaderMetrics.principalItemCenterOffset`. With both, the capsule's name and chevron drew centered 0.25 points left of the avatar's center.
- **The capsule stops 48 points short of the chat column's edges.** A name long enough would otherwise carry it to 16 points from them, and at that distance an off-screen drawing lost the transcript.
  - A glass capsule within 20 points of both edges of the scroll view under it took that scroll view's content out of the drawing. The first drawing after the view mounted had it; 14 of the 15 that followed, over a second and a half, did not. At 22 points and more it stayed.
  - The same at 520, 800 and 1100 points wide. It did not matter whether the name was truncated, whether the glass was interactive, or whether the capsule was a button. The rows' frames were the same either way, and the same bar without glass lost nothing.
  - Whether the app loses its transcript that way is not known: it has been seen neither way. `MacChatHeaderNameBarLayoutTests` pins that a name too long for the column leaves the transcript in the drawing.
- **The photo does not wait for the load.** The plan had the view model publish what its load fetched. The avatar also reads the row's cached entry until then; without it every chat opened with initials and changed to its photo a moment later.
- **The first bubble starts 90 points from the window's top:** 52 of toolbar, 30 of bar, and the transcript's own 8 points of padding. The spike's 82 is where the transcript starts.
- **`safeAreaBar` adds no spacing of its own** on macOS 27.2: the inset measured 30 points with `spacing: 0` and with no spacing given. The modifier still says 0.

**Checked.**

- **iOS draws the same pixels.** A throwaway hosted test mounted the real `ChatView` in a `NavigationStack` on the simulator (iOS 27.0) over test fixtures, and drew the whole window: the navigation bar, a four-message transcript and the reply bar. On `main` at `1160dd23` and on this branch.
  - A one-to-one chat and a mailing list, light and dark, each drawn twice: all eight PNG files are byte for byte the same as `main`'s.
  - A group, light and dark, drawn nine times each. Its title lists the participants in a different order from one mount to the next (below), so the pictures were matched by content: every order both trees drew, four light and three dark, is byte for byte the same. The pictures left over on either side were opened and are orders the other tree did not happen to draw.
- **The Mac header was drawn off screen** by a second throwaway test, in the signed, sandboxed test host on macOS 27.2: 19 pictures, light and dark.
  - The header's two views over a stand-in transcript: a person with initials, with a photo, and before any participant info; a group with and without photos; a mailing list; a name too long for the column.
  - The same views under the real window toolbar described above, with and without the toolbar's glass behind the avatar, and with a long name in a dark window.
  - The pictures were opened. They show the avatar, the name and the chevron where the measurements put them, the name truncating short of the column's edges, and no chevron for a mailing list. They draw no glass, and they cannot be trusted for the colors of anything on glass ("Not seen").
- **Tests.** The full iOS suite passes: 4,939 tests. `Mac.xctestplan` passes in the signed, sandboxed test host: 293 tests in 28 suites, two of them new (`ChatHeaderPolicyTests`, `MacChatHeaderNameBarLayoutTests`). Two more new suites run on iOS only: `ChatViewModelHeaderParticipantsTests` and `ChatHeaderStyleSourceTests`.
- **Revert-checks.** Each of the 30 changes named in the new tests' `Revert-check:` comments was made alone, 32 runs in all because one comment names three numbers, and each time the test that names it failed. Two tests did not fail at first, and were wrong, not the code:
  - The inset test claimed that deleting `spacing: 0` would fail it. It does not, as above; the test now names a change that does and says so.
  - The long-name drawing test looked at one drawing, taken at once, which still has the transcript. It now watches for a second and a half.
- **Compiled on the Mac.** The app compiled unsigned once, and that product was deleted unlaunched. The signed test host is the only Mac build that ran: sandboxed, and it never builds the mailbox.
- **The memberwise initializer CI's compiler makes private** (`CLAUDE.md`, Traps): the new views were read for a plain `private var x = value` and hold none. Only CI's own build can confirm it.

**Found, not changed here.**

- **A group's title lists its participants in whatever order a `Set` gives them** (`ConversationParticipantExtractor.extractNonMeParticipants`). The iOS drawings showed "Grace, Ada, Alan" and "Alan, Ada, Grace" for one conversation, on `main` as well. The rollup cache holds one order for five minutes; after that it can change. Fixed since, in a pull request of its own: the participants are shown in ascending order of normalized email address (`ConversationParticipantExtractor.participantsInDisplayOrder`), and the stored title is written in the same order.
- **The chat's ⋯ menu draws with a disclosure chevron beside it** on the Mac. The spike's 36-point circle was a menu with `menuIndicator(.hidden)`, which `ChatView`'s menu does not have.

**Not seen: check in the signed, sandboxed app.**

- The header beside Messages. The capsule's height (22 points), its text size (11 points, medium) and the 10 points between the avatar and the capsule are a first reading of a screenshot.
- The capsule's glass, and whether the name can be read on it in a dark window. An off-screen drawing draws no glass, and in these the name came out black in a dark window as well as a light one, while the chevron did not show in a light one. Glass picks a light or a dark look for what is on it from what is behind it, and off screen nothing is. The name and the chevron use the styles meant for glass (the default and `.secondary`), not colors by name.
- The avatar alone in the toolbar, with no glass behind it, centered over the capsule.
- The blur where the transcript scrolls under the header. With the transcript at rest the drawing shows a hairline across the column under the bar, 82 points down.
- A click on the avatar and one on the capsule: each opens Participants. In a mailing list neither does anything, and the capsule has no chevron.
- A short chat (fewer rows than fill the window) and a long one: each opens at its newest message, and nothing moves when the avatar's photo arrives.
- A conversation with a very long name: the name truncates, and the transcript is there.
- A person's photo at 40 points, and a group's. The pictures used stand-in photos; a Mac test host cannot be given Contacts access.
- VoiceOver on the header. The capsule is the control that is read; the avatar is hidden from it as a second copy of the same button.

## PR 4: bubbles and the transcript

The transcript's scroll timing is delicate (AGENTS.md), and the reveal pass depends on row identity and on rows not changing height after they mount. So every item below is decided from the row model at mount, and row identity does not change.

- **Style.** A new `MessageBubbleStyle` case for the Mac: radius, padding, 13-point text, opaque gray for incoming (it sits on a white pane), system blue for outgoing.
- **Tail.** A `BubbleShape` (drawn in the spike: radius 17 capped at half the height, a 4-point tail, 4 points kept free on the tail's side in every bubble) replaces `.cornerRadius(style.bubbleCornerRadius)` at its three sites in `MessageContentView.swift` (the loading pill, the text bubble, the forwarded bubble) and the literal 12 on the no-preview placeholder. The tail goes on the last bubble of a run; `ChatMessageRowGrouping.isLastFromSender` already computes that for both directions.
- **Spacing.** Tight inside a run, wider between runs, as padding inside the row. The `LazyVStack`'s own spacing stays one constant.
- **Width.**
  - Text bubbles take a share of the transcript's width (measure Messages; about 65%), from the `GeometryReader` the transcript already has (`ChatMessagesView.swift:300`), so text reflows when the window resizes.
  - Images get a larger fixed cap, and preview cards keep theirs. `ImageAttachmentBubble` reserves its geometry at mount on purpose, and AGENTS.md warns that preview sizing changes destabilize scrolling.
- **Avatars.** None in a one-to-one chat. In a group, on the last bubble of an incoming run, with the sender's name above the first.
- **Time separators.** A centered line above a row when the day changes or the gap since the previous message passes a threshold.
  - It is drawn inside that row, not as a row of its own, so `ChatTranscriptIdentityPolicy`, `markRowRealized` and the newest-row check are untouched.
  - A pure `ChatTimestampSeparatorPolicy` decides from the previous row's date, read the way `nextMessage` is read today (`rowForGrouping`, which already reads past the window's edge).
  - Risk: the first row of a loaded window. If its separator appears or disappears when older rows load above it, the content above the viewport changes height. Test paging up through a long chat.
- **Status line.** A Mac arrangement in `MessageSendStatusLinePolicy`: "Sent" alone under the newest sent bubble. "Sending…", "Not sent", "Delivery unknown" and the failed-send badge keep their meaning and colors. Not "Delivered": Gmail does not report delivery.
- **Large emoji.** A message of one to three emoji draws without a bubble. A pure policy over the stored preview text, so the row's height is known at mount.

### PR 4 as built (2026-11-12)

**What is there.**

- **A chat takes its bubble style from whoever shows it.** `ChatView` has a required `bubbleStyle` (`MessageBubbleStyle`): `.standard` in `ConversationListView`, the new `.mac` in `MacMailboxDetail`. It goes through `ChatMessagesView` to every `MessageBubble`. What the style means is in the style's own values and in four pure policies, so no view checks the platform.
- **Bubbles.** Radius 17, capped at half the height, so a one-line bubble is a capsule. Padding 6 and 12 points. Text at the body size, 13 points on the Mac. Incoming is an opaque gray (`systemGray5`), outgoing the system blue.
- **Tail.** `BubbleShape` draws it on the last bubble of a run, at the bottom corner on the row's own side: on the text bubble, the forwarded bubble, the loading pill and the no-preview placeholder (`MessageBubbleChrome`). The tail is drawn outside the bubble's frame, and every row keeps 4 points free on that side, so a bubble with a tail and one without line up, and so do images and cards.
- **Runs.** The stack's spacing is one constant, 2 points on the Mac and the old 8 on iOS. A row that starts a run has 8 more points above it, inside the row (`ChatTranscriptRunPolicy`). A time line breaks a run even between two messages from one sender.
- **Width.** A text bubble takes up to 65% of the transcript's width, from the `GeometryReader` the transcript already had, and never less than 280 points. The text carries that cap itself (`MessageTextWidthCap`), because the row's column is as wide as an image where an image is wider. Cards keep 280. An image is up to 400 points wide, a fixed number (`imageAttachmentMaxWidth` in the environment), and less only in a chat column under 496 points, where 400 would not fit beside the row's padding (`MessageBubbleStyle.imageMaxWidth(transcriptWidth:)`): the window's minimum leaves the column as little as 220.
- **Avatars.** None in a one-to-one chat. In a group, on the last row of an incoming run, with the sender's name above the first (`MessageBubbleRowPolicy`).
- **Time lines.** A centered line above a row whose day differs from the row before it, or that follows it by an hour or more, and above the conversation's first message (`ChatTimestampSeparatorPolicy`). The day is bold: "**Today** 2:14 PM", "**Yesterday**", the weekday for the five days before that, then the date. It is drawn inside the row (`ChatTranscriptRowLeadIn`), so the transcript's `ForEach` still holds one view per message. The row before is read with `rowForGrouping`, past the window's edge.
- **No timestamp under the bubble,** and no per-message unread dot. The exact time is the bubble's tooltip.
- **Status line.** "Sent" alone, on a line of its own under the newest sent bubble (`MessageSendStatusLinePolicy.Arrangement.captionOnly`). "Sending…", "Not sent", "Delivery unknown", "Send failed" and the badge keep their meaning and colors.
- **Large emoji.** A message of one to three emoji and nothing else is drawn at 40 points with no bubble (`ChatLargeEmojiPolicy`).

**Where it differs from the plan above, or settles what the plan left open.**

- **The row's line for "Sent" is reserved, not added.** The plan asked for no height changes after a row mounts. A caption on its own line is one, unless the line is already there. So the user's newest row has the line from its first frame, empty through the grace period, and a row with any durable status has it wherever it is (`reservesCaptionLine`). Two changes of height remain, both unanimated:
  - A newer message takes the receipt, as in Messages. The old row gives up its line, about 13 points, in the update that appends the new row.
  - A reply sent before an earlier one was accepted: the earlier row gives up its line when Gmail answers.
- **Status changes are not animated across the row on the Mac.** On iOS the row animates them, which is safe because the row's height does not change. On the Mac that animation would animate the line leaving, and with it the transcript's content size (`ChatRowEntranceEffect` says why that is a fault). The caption crossfades inside its line instead. The failed-send badge appears without a fade.
- **The tail is outside the bubble's frame,** where the spike's shape kept 4 points free inside it. The row keeps the 4 points instead, so attachments and cards line up with the bubbles too.
- **The tail's fill is a union of two paths.** As two subpaths the first drawing showed a sliver of tail beside a notched corner: the rounded rectangle and the tail wind in opposite directions, and their overlap filled as a hole.
- **The emoji rule reads the text the bubble shows,** not only the stored preview. For a row with a stored preview they are the same text from the first frame. A row without one (it shows the loading pill first) learns its form when its load lands, as it learns its text.
- **A time line also ends the run before it.** The bubble above a time line gets its tail, and in a group the row below it names its sender again.
- **The time line's label is computed when the row is drawn.** "Today" becomes "Yesterday" at the next redraw after midnight, not at midnight.

**Checked.**

- **iOS draws the same pixels.** A throwaway hosted test mounted the real `ChatView` in a `NavigationStack` on the simulator (iOS 27.0) over test fixtures and drew the whole window, on `main` at `c5457dc1` and on this branch: a one-to-one chat of ten messages (long and short text, a subject, emoji-only messages, the "Sent" receipt) and a group of seven, each in light and dark. All four pairs of PNG files are byte for byte the same.
  - Not in those pictures: the loading pill, a forwarded bubble, the no-preview placeholder, attachments, a failed send, and accessibility text sizes. Their code on iOS is the same calls in the same order, moved into `MessageBubbleChrome`.
- **The Mac transcript was drawn off screen** by the same test in the signed, sandboxed test host on macOS 27.2: the same two chats in the `.mac` style, light and dark, 520 and 900 points wide. Eight pictures, opened.
  - They show tails on the last bubble of each run and none inside a run, the time lines with the day in bold, large emoji with no bubble, "Sent" under the newest bubble, no avatar in the one-to-one chat, and in the group the avatar on a run's last row and the name above its first.
  - Text follows the width: the long incoming message is two lines at 900 points and three at 520.
- **Tests.** The full iOS suite passes: 5,007 tests. `Mac.xctestplan` passes in the signed, sandboxed test host: 369 tests in 37 suites, seven of them new to the plan (`MessageBubbleStyleTests`, `BubbleShapeTests`, `ChatTimestampSeparatorPolicyTests`, `ChatLargeEmojiPolicyTests`, `ChatTranscriptRunPolicyTests`, `MessageBubbleRowPolicyTests`, and `MessageSendStatusLinePolicyTests`, which is not new but was iOS-only). Two more new suites run on iOS only: `ChatMessageRowGroupingTests` and `ChatBubbleStyleSourceTests`.
- **Revert-checks.** Each of the 65 changes named in the new tests' `Revert-check:` comments was made alone. 63 made the test that names it fail. One does not compile, which the comment now says. One test cannot fail that way and says so (`HONEST SCOPE`: a tail of no width).
- **The memberwise initializer CI's compiler makes private** (`CLAUDE.md`, Traps): the new views hold no plain `private var x = value`. Only CI's own build can confirm it.

**Not seen: check in the signed, sandboxed app.**

- The transcript beside Messages. Every number in `.mac` is a first reading of a screenshot: the radius, the padding, the 2 and 8 points between rows, the 65%, the 400-point image, the 40-point emoji, the time line's 11-point text, the one-hour gap.
- The tail's shape, at the Mac's real scale. It was judged from drawings enlarged four times.
- The incoming gray in a dark window. It drew only a little lighter than the pane behind it; Messages' is lighter.
- Sending a reply: the row arrives with its empty line, then "Sent". Then a second reply: the first row loses its line as the second arrives. The transcript should end at its bottom both times.
- Mail arriving under your own newest message, with the transcript at its bottom and scrolled up.
- Paging up through a long chat: the first row of each loaded window keeps or lacks its time line as older rows load.
- Resizing the window over a long chat: text reflows, and the transcript keeps its place.
- A chat with images and one with a newsletter card: the image up to 400 points wide, the card at 280, both lined up with the bubbles.
- The tooltip with the exact time, on hover.
- A group: names and avatars with real contacts. The pictures used people Contacts does not know.
- A right-to-left layout was not drawn. The tail's side follows the layout direction by a tested rule.

## Found in the app (2026-11-12): the sidebar drew the wrong rows

Build 528 was the first native build TestFlight installed, and the first time PRs 1 to 4 ran with real mail.

- **What Kevin saw.** After the first sync the sidebar showed some conversations twice and some rows with nothing but an avatar, the selection sat on a row whose chat was not the open one, and a click on one row opened another conversation.
- **Cause.** The list's rows were identified by `NSManagedObjectID` (`ConversationListItem.id`). Identified by an object of that class, a Mac `List` draws the wrong rows as soon as one row moves: each row from the top down to the moved row's old place draws the conversation that stands at its *old* index in the new order. The table's own rows stay right, so a click selects the conversation the data has there, which is not the one drawn. A sync moves a conversation to the top with every message, so the first sync scrambled the whole visible list. The rows with nothing but an avatar fit that: the open conversation's cell in its selected colors, white on white, in rows the fill was not behind. That last part is read from the screenshot, not measured.
- **Fix.** A row's id is a `MacSidebarRowID`, a struct holding the object ID. The mailbox's selection is still a set of object IDs; `MacConversationSidebar` converts at the list's edge. The type's comment has the measurements.
- **How it was found.**
  - The system log of that run (`/usr/bin/log show --predicate 'process == "MushMail"'`) had no SwiftUI duplicate-id fault, so the list's data was not at fault.
  - The real sidebar with the real view model in the Mac test host, read without touching its rows: SwiftUI's own row objects say which conversation each table row and each cell is bound to (`ListOutlineItem.viewID`, `ListTableCellView.viewListID`), and the table can be drawn with `cacheDisplay`. One conversation moved to the top, and every visible cell was wrong.
  - A program with no app code: 100 `Text` rows identified by `NSManagedObjectID`, row 13 moved to 0. Wrong the same way with object IDs from a SQLite store, an in-memory store and temporary ones, and with `NSUUID` and `NSString` ids. Right with a struct, a `URL`, a Swift class, and an `NSObject` subclass written in Swift.
- **Why nothing caught it before the app ran.** The sidebar had only been measured in probes, and the one in the repo (`MacSidebarRowSelectionBackgroundTests`) identifies its rows by `Int` and moves none. The probes written on 2026-11-12 to find the fault then missed it for hours, through hundreds of moves, because each wrapped its rows in an `if`/`else`: a `ForEach` whose content is a conditional does not go wrong. A probe of a list gives the `ForEach` the row and nothing around it, identifies the rows as the app does, and moves one.
- **Seen on the way, and not the cause.**
  - AppKit logs "Application performed a reentrant operation in its NSTableView delegate" when the list takes a large change in one update (about 224 rows from empty, or 100 rows reordered). That run's log has it within seconds of each time the sidebar appeared. The list stayed right through it in every probe. It is SwiftUI's own doing, and is left as it is.
  - The selection fill's first write of `selectionHighlightStyle` (`MacSidebarListSelectionGuardView`) logged "NSHostingView is being laid out reentrantly", and on a list of a few hundred rows the AppKit warning too. That one was the app's own doing: the write was made inside the list's layout. This fix left it as it was. It is fixed since: "The selection guard's write", below.
- **Tests.** `MacConversationSidebarRowIdentityTests` (Mac plan) draws the real sidebar's table after a conversation moves to the top and compares it with a freshly mounted sidebar's, and keeps a list identified by object IDs as the case that fails. `MacConversationSidebarSourceTests` pins the row id from source, which is the part CI runs.
- **Seen in the app (2026-11-12).** Kevin ran a Debug build of the fix on the real mailbox for four and a half minutes. It carried a temporary checker that is not in the tree. Once a second, and after every publish of the list, table operation and selection change, the checker read which conversation SwiftUI's row object and the row's cell were bound to, for each visible row, and compared both with the list's data at that row.
  - The list opened with 30 conversations. A sync added 15, one publish each. One more publish then took 19 out, added 1 and moved 2, which the table took as two `moveItem` calls. One move was enough to scramble build 528's list.
  - None of about 290 checks found a difference. Kevin clicked seven rows, and each time the table's selected row held the conversation the data has there. His report: "it seems to be working now".
  - The selection guard found the table: `selectionHighlightStyle` read 0 until the first selection and -1 from then on. That write logged "NSHostingView is being laid out reentrantly" once, as it does in the test host. AppKit's reentrancy warning did not appear; the list never held more than 45 rows.
  - Also in that run's log, from the transcript and not looked into: SwiftUI logged "onChange(of: ChatScrollGeometry) action tried to update multiple times per frame" twice, each as a chat opened.
- **Still to check in the app:** the same in a TestFlight build, and how the accent fill looks on a row's first click. Kevin reported that the list works, not what the fill looked like.

### The selection guard's write (2026-11-12)

The second message of "Seen on the way" above, fixed on its own. None of the fix has been seen in the app.

**What was wrong.**

- `MacSidebarListSelectionGuardView` was only in a selected row's fill, and set the table's `selectionHighlightStyle` from `layout()`, from joining its superview or its window, and from SwiftUI's update of the view. So the first write came at the first selection, from inside SwiftUI's drawing of the selected row.
- In the app, SwiftUI logged "NSHostingView is being laid out reentrantly while rendering its SwiftUI content. This is not supported and the current layout pass will be skipped": build 528 once, 75 ms after a click, and the Debug build above at its first click on a row, 34 ms after the guard's write. AppKit's message says its warning "will become an assert in the future", and on a long list this write got that warning too. If it does become one, the first click on a row would end the app.

**Measured** on macOS 27.2: first in a throwaway program with the table's style setter hooked (an `.inset` `List(selection:)` with the sidebar's fill, the `ForEach` given the row and nothing around it), then with the real sidebar in the Mac test host. Every window was off screen or at alpha 0.

- **The setter reloads the table.** `-[NSOutlineView setSelectionHighlightStyle:]` calls `_reloadTableForStyleDataChange`: every row view is thrown away, the selected rows are selected again, and SwiftUI's delegate writes the list's selection binding once more, with the same value. In a split view the rows were built again before the setter returned.
- **Where the old write was made.** In the guard's `layout()`, in a layout pass SwiftUI runs while it renders the row: adding the guard's platform view calls `layoutSubtreeIfNeeded` from inside the row's own `NSHostingView.layout()`.
- **The fault needs a split view.** With the list alone in a window nothing was logged, though the write was made in the same place: at 6 to 500 rows, with rows identified by a struct, an `NSUUID` or an `NSString`, selected from the table or from the binding, in a window never ordered in, ordered in off screen, or on screen at alpha 0. As the sidebar of a `NavigationSplitView`, in a window that was ordered in, the fault came at the first selection in every run. Finding that took most of the measuring. A split view in a window that is never ordered in does not lay its list out reliably, and those runs say nothing.
- **AppKit's warning comes from the reload, not from where the write is made.** On 220 rows and more it was logged inside the setter: with the write in `layout()`, with the write on the next turn of the main queue, and with no row selected. With 200 rows and fewer it never was. SwiftUI's own load of 230 rows into an empty list logs it once with no guard at all, which is the first message of "Seen on the way".
- **A view behind the list finds the table.** A view in the list's `background` is not inside the table. Both are under one `NSHostingView`, the sidebar column's, which is the view's second superview. The list's views join the window after its background's, and the view's second `layout()` found the table.
- **The options, in the split view.** What was logged, and when:

  | | 27 rows | 230 rows |
  |---|---|---|
  | As it was: the guard in the fill, writing in `layout()` | the fault, at the first selection | the fault and AppKit's warning, at the first selection |
  | The guard in the fill, writing on the next turn of the main queue | nothing | AppKit's warning, at the first selection |
  | A guard behind the list, rows loaded after it opens, as in the app | nothing | nothing from the guard |
  | A guard behind the list, rows there when it opens | nothing | AppKit's warning once, as the list opens |

  With a guard behind the list nothing was written at the first selection in any run: 27, 230 and 500 rows, selected from the table and from the binding.
- **The real sidebar, before and after.** `MacConversationSidebar` over the real view model, as the sidebar column of a `NavigationSplitView` in the test host, with 27 and 300 conversations, selected from the mailbox and from the table. Before: the fault at four first selections of four, and AppKit's warning at both with 300. After: neither, at the same four. The table's style was written once, as the sidebar opened, from a turn of the main queue, and not at the first or the second selection. The table drew the same picture before and after, with no row selected and with one (compared by a hash of the PNG data), and a row's right-click menu had the same three items.

**What changed.**

- **The sidebar's list has a guard behind it** (the `background` of the `List` in `MacConversationSidebar`). It turns the list's own selection off as the sidebar opens, with no row selected and, in the app, the rows yet to load. Nothing is left to write at the first selection.
- **The guard never writes from inside a call made into it.** `layout()` and the rest look for the table and leave the write to the next turn of the main queue.
- **It finds the table from either place:** the one it is inside, or else the one drawn over it. A table elsewhere in the window is left alone.
- **The fill keeps its guard,** for a list with none behind it.

**What is left.**

- A sidebar that opens with 220 rows or more already loaded gets AppKit's warning once as it opens, from the reload. The app's sidebar opens empty: `MacMailboxView` builds the list's view model with the view.
- AppKit's warning on SwiftUI's own large updates, the first message of "Seen on the way". Nothing here changes it.
- A fill in a list with no guard behind it still reloads its table at the first selection, a turn later.

**Tests.**

- `MacSidebarListSelectionGuardViewTests` (Mac plan, twelve tests, six of them new): nothing is written during the layout pass in which a table makes the rows that hold the guards, nor inside any call into the guard; the table behind a list is found, also when it joins after the guard; a table beside the guard is left alone.
- `MacConversationSidebarSelectionGuardTests` (Mac plan, new): the real sidebar has its list's selection off before any row is selected, and selecting the first row writes nothing to the table's style.
- `MacConversationSidebarSourceTests` pins from source that the list has the guard behind it, which is the part CI runs.
- `MacSidebarRowSelectionBackgroundTests` has the tests it had: a list with the fill alone still has its selection turned off.
- `Mac.xctestplan` passes in the signed, sandboxed test host: 451 tests in 46 suites, one of them new, and the run's log has neither message. The full iOS suite passes: 5,085 tests.

**Revert-checks.** Each of the eleven changes named in these tests' `Revert-check:` comments was undone alone, and each time the test that names it failed. One of them is the write moved back into `layout()`. One test did not fail at first: the guard's turn of the main queue when it finds no table was covered by a later `layout()` from the window, so that test now has its views in no window.

**Check in the signed, sandboxed app.**

- The first click on a row after launch: the row has the accent fill, and the log has no "laid out reentrantly" (`/usr/bin/log show --predicate 'process == "MushMail"'`).
- With the caret in the reply field, the open conversation's row: no gray around the fill.
- A right-click on a row that is not selected: the menu, and whether the list still draws its ring around the row. The list's own selection is now off before the first click, where it used to be on until then.

### The selection guard's two bounds (2026-11-12)

Two findings from the review of "The selection guard's write", fixed after it merged. Neither fault was seen: the first is what happens if a call the measurements relied on does not come, the second if a system's table behaves as none measured did. None of this has been seen in the app.

**What was wrong.**

- **The guard behind the list looked for its table once more and then stopped.** It finds no table when it joins the window, because the list's views join after it. It asked for one turn of the main queue and looked again. If the table was still not there, only a later `layout()` of the guard could find it, and a view with no size is owed none. The table's own selection then stayed on until the first row was selected, and the fill's guard made the write there, a turn later: the reload at the first click that the guard behind the list exists to avoid, with AppKit's warning on a list of 220 rows or more.
- **Nothing ended the writes if a table did not keep `.none`.** Each write reloads the table. The reload builds the selected row's fill again, the guard in the new fill is laid out, finds the style set back and asks for a turn, and the turn writes: a reload of the table at every turn of the main queue for as long as a row is selected. The table kept the style through everything measured, on macOS 27.2. Nothing was run on macOS 26.

**What changed** (`MacSidebarListSelectionGuardView`).

- **A turn that finds no table looks again later:** after 0.05, 0.1, 0.2, 0.4, 0.8 and 1.6 seconds, about three seconds in all (`standardLaterLookDelays`), and then not until the list calls the guard again. It stops because a system that builds a list another way has no table to find, and each look searches the window's views. Any call from the list (`layout()`, joining a superview or a window, SwiftUI's update) looks at once and starts the later looks over. A guard in no window asks for none: a fill's guard is in none when it joins its superview, and every selection would otherwise start three seconds of looks.
- **One table's style is written three times and no more** (`tableWriteLimit`), by however many guards. The first write is the one the measurements needed, and the other two are for a style something set back once or twice. After the third the table is left alone, and it draws its own selection under the fill, which is what the sidebar had before the guard. The third write logs a warning. The count is kept on the table, as an associated object: the guard in a fill is a new view after every reload, so a count kept by the guard would start again each time and end nothing.

**Tests.** `MacSidebarListSelectionGuardViewTests` (Mac plan, nineteen tests, seven of them new): a table that joins after the guard's turn is found on a later look; the looks end; a call from the list starts them over; a guard in no window asks for none; a table that never keeps the style is written three times, by one guard and by a new guard each time; a style set back once is still turned off again. `Mac.xctestplan` passes in the signed, sandboxed test host: 463 tests in 46 suites, and the run's log has neither message. The iOS suite was not run here; the two Swift files changed are Mac-only.

**Revert-checks.** Each of the six changes named in the new tests' `Revert-check:` comments was undone alone, and each time the test that names it failed. One test did not fail at first: in a window, the layout pass the window owes its new views came after the table had joined and found it with no later look, so the tests in a window now run that pass before the table joins. That is also the fault itself, seen in the test host: after that pass nothing laid the guard out again, and without the later looks the table was never found.

**HONEST SCOPE.** The table that does not keep the style is a test's own subclass, which reads as `.regular` after every write. No real table was seen to do that, so what a real one that did would draw, and whether three reloads there log anything, is not known.

## PR 5: the composer

- **Keep the structure, change the drawing.** `ChatReplyComposerOverlay` stays an overlay whose measured height feeds `ChatBottomInsetPolicy`. Do not move it to `safeAreaBar`: the transcript's bottom inset and anchor pass are built on that measurement. On the Mac it loses the divider and the opaque background.
- **Layout.** A "+" glass circle that opens a menu of the two pickers `AttachmentPicker` already has (Photos, Files); a capsule field; an emoji button that opens the system character palette.
- **Return sends** (decision 2), through the same `onSend` closure and the same `canSend` check as the button. Nothing on the send path moves, and nothing is added between the barrier and the request. Shift-Return and Option-Return add a line.
- **The field.** Recommended: a Mac-only `NSTextView` in an `NSViewRepresentable` under `Platform/`, whose delegate maps the text system's commands (`insertNewline:` sends, the Shift and Option forms add a line). Commands arrive after an input method has had the key, and a text view does not select its text after Return. The spike found two problems with keeping SwiftUI's `TextField`: Shift-Return submits, and after any submit that leaves the text in place the whole draft is selected. If `TextField` stays, it needs the Shift-only `onKeyPress` and a way to clear that selection, and never an `onKeyPress` that takes a bare Return.
- **Check in the app, with Japanese input:** the Return that confirms a word does not send.
- **Focus.** Selecting a conversation puts the caret in the field. Escape clears a reply target.
- **Reply indicator and attachment strip** sit above the capsule, restyled to match.

### PR 5 as built (2026-11-12)

**The composer is a value, like the header and the transcript.** `ChatView` takes a required `ChatComposerStyle`: `.bar` where the iOS list pushes a chat, `.floating(.mac)` in the Mac's chat column. `ChatComposerPolicy` says what each draws and does, so no view checks the platform. The structure did not move: the composer is still `ChatReplyComposerOverlay`, whose measured height feeds `ChatBottomInsetPolicy`, and nothing on the send path changed.

- **Layout** (`MacChatReplyBarLayout`). A "+" glass circle that opens a menu of the two pickers (`AttachmentPicker` with `style: .plusMenu`; the pickers and what they return are unchanged), and a field with an emoji button inside it that opens the system character palette. The reply indicator sits above as a small capsule (`MacReplyIndicator`) and offers what the iPhone's row does. The attachment strip sits between them, without its gray band.
- **The field is not glass.** It is a capsule with the window's background as its fill and a hairline border, so the draft is always read against the same color. Only the "+" button is glass. That also keeps PR 3's finding out of reach: a wide glass shape over a scroll view took the scroll view's content out of an off-screen drawing.
- **No divider and no opaque bar.** Behind the composer the transcript fades out towards the window's edge (`ChatComposerPolicy.Backdrop.fade`): a gradient to 90% of the window's background, which takes no clicks. The plan asked only for the bar to go; the fade is an addition, so that a bubble passing under the controls does not read as one of them. Deleting the `.fade` case's gradient in `ChatReplyComposerOverlay` removes it.
- **Send arrow** (decision 2). Inside the field, only while there is something to send (`ChatComposerPolicy.showsSendArrow`), gray while the composer cannot send. The field is no taller for having it.
- **The field is an `NSTextView`** (`MacReplyTextField`, `MacReplyTextView`, `MacReplyTextFieldCoordinator`), as recommended. Its delegate takes four of the text system's commands and asks `ReplyFieldKeyPolicy` what each does:
  - Return sends, if the composer can send. If it cannot (nothing to send, a send that owns the draft, an attachment still being read) Return does nothing, and adds no line.
  - Shift-Return, Option-Return and Control-Return add a line. Control-Return adds a plain newline, not the U+2028 a text view inserts for it.
  - A held Return does not send again.
  - A Return or an Escape that arrives over an input method's marked text commits the word, or does nothing. It never sends.
  - Escape is taken, because left alone it opens a text view's completion list, and offered to the composer.
- **One send.** The iPhone's button, the Mac's arrow and Return all call `ChatReplyBar.sendIfAllowed`, the only caller of `onSend`, behind `canSend`. Return asks `canSend` about the text in the view at that moment, and hands the composer that text before the send, in case the composer's copy has not caught up with the last key.
- **Escape drops the quote**, as the indicator's X does, and only where there is an X: not for a recovered reply, not for an unavailable target, and not while a send owns the draft (`ChatComposerPolicy.escapeDropsQuote`). The reply's destination is kept, as with the X.
- **Focus.** `FocusState` does not reach an `NSTextView`, so the Mac's field reports to, and takes requests from, a `ReplyFieldFocusBridge` the chat owns. `ChatComposerFocus` wraps that and the chat's `FocusState` behind the one `wrappedValue` every existing read and write already used, so the transcript's focus handling is the same code for both fields.
- **Selecting a conversation puts the caret in its field, unless a key selected it** (`ChatComposerPolicy.focusesFieldWhenChatAppears`). This is narrower than the plan's "selecting a conversation puts the caret in the field", on purpose: with the focus taken from the sidebar's list on every selection, the arrow keys would stop after one row, and Delete pressed on row after row would archive one conversation and then type into an empty field. A click, a menu command or a swipe focuses the field; an arrow key or Delete leaves the focus with the list. Which it was is read from the event the app is handling when the chat appears (`ChatAppearanceTrigger`).
- **Undo after a send does not bring the sent text back**: when the composer replaces the field's text, the field's undo history is emptied.

**After review (2026-11-12, a follow-up PR).** Four changes from reviewing PR 397. What each rests on was measured in the test host, with the real text view, before anything was changed.

- **A word still being composed, and the composer replacing its text.** The view tells the composer nothing about a word an input method is composing (measured with marked text set by hand: the composer's copy stayed without it), so the field used to leave its text alone whenever it held marked text. A send made with the arrow in the middle of a word then emptied the composer but not the view, and the view's next change gave the whole text back: the mail just sent was a draft again. Now the field remembers the composer's text as it last knew it (`composerTextKnownToField`). If the composer's text is not that, it was replaced from outside, and it wins: the view takes it and the composition is dropped. If it is that, the view is only ahead by the word being composed and is left alone, as before.
- **The send arrow commits the word first** (`ReplyFieldFocusBridge.commitPendingInput`). A click on the arrow does not end a composition, and the composer's copy lacked the word, so the reply went without it. Return needs no such step: the field decides that key itself.
- **The field has its own undo manager.** A text view's default is its window's (measured: the same object), so emptying it after a send also emptied the undo history of the search field and anything else in the window.
- **The two tests over marked text and undo fail where they used to skip** if the view takes no marked text, or registers no undo, off screen. On macOS 27.2 both run. CI runs no Mac tests, so a skip there would have been seen by nobody.
- Measured and left alone: a click over the text is the text view's. Hit testing over the text returns the text view, and the capsule's tap gesture adds no gesture recognizer above it. A real click could not be delivered to a window that is not shown, so placing the caret with the mouse is still on the list below.

**Not built here.**

- **The draft lost on a very fast A, B, A** ("PR 1 as built"). It is a change to who owns the stored draft (`ChatReplyComposerDirectory`), with attachments to hand over as well as text. That is its own change with its own tests, not part of the composer's drawing.
- **Marking mail read on returning to the window.** Still a decision: nothing marks on return, as on iOS.
- **Type-to-focus.** With the focus on the sidebar's list, typing a letter does not start a reply; click the field first.

**Checked.**

- **Both platforms compile**, and the iOS chat draws the same pixels: the real `ChatView` in a `NavigationStack`, over fixture messages, drawn in light and in dark from this branch and from a copy of `main`, and the four PNGs compared byte for byte. That picture has no "Replying to" row in it, so the row's drawing was not compared; its code changed only in that its X now calls a function shared with Escape.
- **Drawn off screen on the Mac**: the real `ChatView` with the floating composer under a transcript, and the composer alone in six states (empty, with a reply row, one line, four lines, an unavailable target, a recovered reply), each in light and dark. The transcript ends above the composer; the field grows upward and its buttons stay on its last line.
  - A drawing made with `cacheDisplay` shows a short tick at each end of every stroked capsule. `ImageRenderer` draws the same view without them, so they are the drawing's, not the view's.
  - The "+" button's glass does not draw off screen, and its plus sign drew white in a dark window and not at all in a light one, as PR 3 found for content on glass.
- **Tests.** The full iOS suite passes: 5,072 tests. `Mac.xctestplan` passes in the signed, sandboxed test host: 433 tests in 43 suites. New suites: `ReplyFieldKeyPolicyTests`, `ChatComposerPolicyTests`, `ReplyFieldFocusBridgeTests` (both platforms), `MacReplyTextFieldTests`, `MacChatReplyBarLayoutTests` (Mac plan) and `ChatComposerStyleSourceTests` (iOS, reading source). `MacReplyTextFieldTests` mounts the real field in a window that is never shown and gives its text view the commands directly, with marked text set by hand.
- **Revert-checks.** Each change named in the new tests' `Revert-check:` comments was made alone: 69 made the test that names it fail. Two do not, and their comments say so (`HONEST SCOPE`): the field's own `invalidateIntrinsicContentSize()` on typing, because SwiftUI asks for the size again anyway, and the field's minimum height, because one line of text and the padding already come to it.

**Not seen: check in the signed, sandboxed app.**

- **With Japanese input, the Return that confirms a word does not send.** The tests set marked text by hand and no input method ran. This is the check the plan names before PR 5 ships.
- Return sends; Shift-Return, Option-Return and Control-Return add a line; a held Return sends once.
- Return with an attachment still being read: nothing happens, and the draft is not selected.
- Clicking a conversation puts the caret in the field. Arrow keys in the sidebar keep the focus in the list, and Delete on row after row archives each one. Whether the event that selected the row is still the current one when the chat appears was not measured (`ChatAppearanceTrigger`): if it is not, an arrow key would take the focus too.
- Clicking in the transcript takes the caret out of the field (as on iOS, where it lowers the keyboard), and typing then goes nowhere until the field is clicked. That may want changing once seen.
- Escape drops the quote. Escape with no quote does nothing, and no completion list opens.
- The emoji button opens the character palette, and a character chosen there lands in the field.
- The "+" menu: Photos and Files open their pickers, and what is picked appears in the strip above the field.
- The composer over a transcript: the "+" button's glass, the fade under the controls, and a click between the controls reaching the row underneath.
- The field growing to five lines and then scrolling, with the transcript's last row staying above it; and scrolling the transcript with the pointer over a one-line field.
- Every number in `ChatComposerMetrics.mac` is a first reading of a screenshot.
- Undo and redo while typing, spelling correction, and dictation in the field.
- With Japanese input, clicking the send arrow in the middle of a word: the word is confirmed and goes with the reply, and the field is empty afterwards. Whether a real input method tells the field of each change to the word it is composing was not measured; the fix does not depend on it.
- Clicking in the middle of a draft places the caret there.

## PR 6 (optional): New Message in the chat column

Messages shows a "New Message" row in the sidebar and writes the message where the chat goes.

- `ComposeView(mode: .newMessage)` moves from a sheet into the detail column, with the "To:" field at the top and the composer at the bottom.
- The contract to keep: compose keeps its content until transmission admission, and a pre-barrier failure rolls back to the composer (`.rollBackToComposer`). Selecting another row mid-compose is the new "sheet dismissed" and needs the same answer the sheet gives today.
- Extend `ComposeSendOrchestratorTests` and `OutboundMessageCoordinatorTests`. Forward stays a sheet.

## How each PR is checked

- **Compile, both platforms.** The iOS build, and `DESTINATION='platform=macOS' ./Scripts/codex-build.sh --for-testing CODE_SIGNING_ALLOWED=NO`. Delete the unsigned `MushMail.app` afterwards; it is unsandboxed and must never be launched.
- **Tests.** The narrowest iOS suites while working and the full iOS suite before merge. New policy suites go into `Mac.xctestplan`, with `Revert-check:` comments.
- **Look.** Compile the real view files into the off-screen probe where they have no app dependencies (row, bubble shape, composer bar, header), render to PNG, and compare with the screenshot in light and dark.
- **A list.** Give the probe's `ForEach` the row itself, with no `if`/`else` around it, identify the rows the way the app does, and move a row before reading anything ("Found in the app"). Put the list where the app has it, in the sidebar of a `NavigationSplitView`: with the list alone in its window SwiftUI never logged the fault the app logged ("The selection guard's write").
- **Not checkable without the app:** the split view with real data, focus, menus, the mark-read gate, trackpad scrolling under the header, and window resizing over a long chat. Kevin checks those in the signed, sandboxed build, and each PR lists what was not seen.

## Risks

- **Mail marked read that nobody saw** (PR 1). The worst outcome here; it lands with the split view, not after.
- **The transcript's reveal and anchoring** were tuned on iOS inside a `NavigationStack`. PR 1 changes its container and PR 4 its row heights. Keep both changes free of post-mount height changes, and test long chats and resizing.
- **A send by accident.** Return sends mail that can't be unsent. The marked-text case is measured in the spike before PR 5 is written.
- **Two lists drifting.** The Mac sidebar and the iOS list share the view model, the row and the lifecycle modifier; only the chrome differs.
- **What the spike could not see.** Glass, a real key window and a real input method ("Not seen, and why"). Each is a named check in the PR it belongs to.
