# App performance review and implementation plan

December 4, 2026 · Reviewed revision `265aa4bf` · iOS and macOS

> **Status, 2026-12-10.** Archived. Every work item from 1.1 to 4.8 merged on 2026-12-05 as the `codex/perf-*` PRs #676–#731. Two items are still open, and both wait on a decision: [3.10](#pr-3-10), the index-only migration, which would now be model 12 because model 11 went to Gmail attachment part IDs; and [3.11](#pr-3-11), the pacer quota. Citations read at `265aa4bf`, not at today's main.

**Start with open-chat read state and outgoing mail.** In two runs of the mounted iOS transcript, a new message could be visible at the bottom yet never queue its read action. In the Mac compose-sheet replica, Send could omit the last typed address, and pressing Return in a new draft selected its entire body. These affect what the user reads or sends. PRs [1.1](#pr-1-1), [1.2](#pr-1-2) and [1.3](#pr-1-3) put those behaviors under regression tests. The recipient fix comes before changing Return.

**The largest measured costs are concentrated in three places.** The Mac app’s label check accounted for about 63% of requests in the observed log. On the iOS simulator, mapping 20 cold chat rows consumed 40–538 ms on the main actor. After two wakes, the missed-message check fetched newly arrived mail twice before the app could save it. Each has a bounded change and a count or timing that can establish whether it worked.

| Priority | Baseline | First acceptance check |
|---|---|---|
| [Mark arrivals read](#pr-1-1) | With one arrival 3.5 s after reveal, 0/1 read actions even within 1 pt of the bottom. With two arrivals 100 ms apart, 0/2 and 10 pt above the end. Both inside-follow controls passed. | Queue one read action per visible arrival while resting at the bottom. A reader who scrolls back keeps their place. |
| [Preserve recipients and drafts](#pr-1-2) | In a Mac sheet replica, a typed second address could be left out of the request. Return selected the entire body in New Message. | Send to both intended addresses, or hold the send when the typed input is invalid. The next keystroke after Return must never replace a draft unintentionally. |
| [Eliminate duplicate wake fetches](#pr-1-13) | 23 of 90 runs that fetched mail had a duplicate-fetch signature. Both observed catch-ups held their final save. | In fake Gmail, one full GET per new ID, including when the sync context holds unsaved inserts. Preserve the deletion and cursor rules. |
| [Move row analysis off the main actor](#pr-1-14) | 20 rows with 20 KB bodies took 148 ms cold. Twenty of the user’s own forwards took 782 ms cold and 635 ms warm. | Compare main-actor time, end-to-end reveal time and row output on the same corpus. Moving the wait to another queue alone does not make a chat open faster. |
| [Reduce Gmail label requests](#pr-1-15) | A full pass used 1 list plus 100 metadata GETs, about 430 KiB and 1.5–2.1 s. | Target three lists and zero GETs on a drift-free pass. Each potential mismatch still needs direct confirmation before a local write. |
| [Retire interrupted uploads](#pr-1-16) | A process interrupted during upload can leave the complete outgoing MIME file in a live temporary directory that sign-out omits. | With synthetic files, sign-out retires the directory and a new account starts with an empty one. Exposure demonstrated here is local file retention. |

The appendix records **138 review items across 65 clusters**. Final item severities are 7 high, 64 medium, 62 low and 5 with no remaining impact. By the highest-rated item in each cluster, 6 clusters are high, 39 medium and 20 low. Counts include duplicates identified by the verification process. The roadmap has 16 phase-one work items, 17 user-facing latency items, 11 sync and storage items, and a final group of optional changes. Severity describes impact. The first phase also includes small, infrequent defects where send fidelity or account cleanup matters. The [plan index](#every-pr-at-a-glance), [product decisions](#decisions-for-kevin) and [evidence companion](performance-review-2026-12-evidence.md) give three ways into the detail.

## Baseline and limits

The installed Mac TestFlight app used roughly 95 MB and 0% CPU at the idle observation. Its quiet foreground sync usually made two requests per minute, with a median of 107 ms per request. Five launches reached the mailbox in 370–557 ms. A one-message sync took 0.43 s. The captured diagnostics contained no crash or hang report for the app. These measurements describe one installation.

| Measurement | Observed result | Scope |
|---|---|---|
| Network traffic | About 63% of 2,721 requests attributed to label reconciliation over the capture, and 1,520 of 2,337 (65%) in the steady window. The verifier attributed about 38% of response bytes to it. | Installed Mac app, Dec 3. CFNetwork summaries omit URLs, so request types are inferred from sizes and timing. These figures use the verified request classification. |
| Sync duration | 42 runs, median 265 ms, p90 917 ms, maximum 2.41 s. | Mac signposts, one hour on Dec 4. |
| Catch-up after sleep | In two runs, 5.4 and 5.7 s from the missed-message list to the last request. This includes repeated full GETs and label reconciliation. | Mac network log. Time savings and post-change request counts are projections. |
| Small chats | Rows loaded in a median 72 ms, p90 93 ms, in 11 opens of 1–9-message chats. Reveal was observed 236–446 ms after load began. | Mac signposts. The time spent before rows loaded has not been broken down by stage. |
| Transcript reveal | Five 60-row opens reached reveal in 210–229 ms. A separate run measured 151–154 ms from layout to reveal. Warm 1–5-row opens took 183–198 ms. | Mounted iOS 27.0 simulator, optimized build on M5 Pro. |
| Preview and ingest | At 27 KB the preview and rich-content classifiers took 44 and 39 ms respectively. At 80 KB they took 173 and 168 ms. One 80 KB newsletter took 471 ms through message processing. | Hosted iOS simulator. Calls overlap other work in some flows. Do not add nested timings. |
| Rollup preview text | Compacting one candidate took 1.1 ms at 300 bytes, 5.9 ms at 10 KB and 20.7 ms at 40 KB, even when an earlier snippet would win. | Hosted simulator. A 200-row aggregate depends on the row sizes and fallback rate. |
| Quoted replies | Repeated preparation took 64–68 ms at 27 KB, 297–300 ms at 80 KB and 520–530 ms at 194 KB. | Hosted local-source preparation. A previous send can hide some of the wait. |
| Existing performance suite | 8/8 passed in the original run and again at handoff verification. The original Debug baseline measured about 0.46 s for a cold 30-bubble open and 13 ms for a 220-conversation list. | iOS simulator, stock performance suite. Thresholds in this suite do not cover every user-visible regression. |

Fourteen area reviews traced syncing, the inbox and chat surfaces, previews, the reader, compose and send paths, forwarding, Contacts, startup and memory. Seven additional reviews followed the main thread, SwiftUI updates, store access, CPU and allocation, network traffic, idle work and fixed delays. Findings were clustered by shared code. Verifiers looked for pre-existing guards, caches, tests and contract exceptions. Fourteen clusters received a separate challenge. Each PR below distinguishes the proposed change from its evidence and names how to check it.

A coverage pass inventoried 79 user operations. It identified one more issue in snapshot cards during appearance changes, now in [2.2](#pr-2-2). The resume pass also checked the inbox filter lifecycle, draft restoration, the participants sheet and contact editing. Forty-four existing iOS tests covering filter state, compose drafts and participants passed. Neither a physical iPhone, an authenticated live Gmail round trip, nor a locally launched Mac app was part of this review. Mac UI reproductions used standalone controls. Initial sign-in to the first inbox rows, background refresh under device limits, real address-book edit latency, and a device under memory pressure remain unmeasured. The [coverage inventory and methods](performance-review-2026-12-evidence.md#coverage) detail which conclusions came from each source.

All source citations use `265aa4bf`. At assembly the primary checkout was on `main` at `64a0466f`. The intervening PR changed iOS Quick Look presentation and its tests. This review did not re-baseline that newer attachment presenter.

## Implementation and verification

1. **Use one scoped PR per numbered change.** Phase 4 is a menu of independent options. Follow this repo’s Git workflow. Review the affected contracts before implementation. A descriptive PR number is stable even when a prerequisite comes from a later phase.
2. **Establish the baseline before editing.** Start from the normal app entry point or an identified hot function. Record platform, build configuration, fixture size and cold or warm state. An optional change proceeds only when its measurement reproduces the cost.
3. **Protect correctness first.** Make a defect test fail on the old behavior, pass on the fix and fail again when the relevant hunk is reverted. Record the `Revert-check:` for that behavior. Preserve account transitions, pending sends, source fidelity, scroll ownership and Core Data boundaries. Compare output as well as elapsed time.
4. **Review and merge in dependency order.** Have a reviewer check each diff and its stated acceptance criteria in a fresh context. Run focused suites first, followed by affected shared suites. Test the combined iOS tree before merging related PRs. Use isolated, repo-supported Mac validation for future implementation. Never launch a local Mac app against the installed TestFlight container.
5. **Stop when evidence or scope changes.** Record a disproved premise and close that optimization. Keep unrelated discoveries out of the PR. Escalate crashes, data loss, wrong recipients or a broken build. A change to visible behavior, retention or an existing contract waits on the decision listed for it.

### Merge order

PR numbers express priority. The index states actual prerequisites or labels the step they apply to. Begin the independent correctness and network fixes in parallel when they touch different files. For the reader, fix duplicate reloads in **2.11**, then reveal the first screen earlier in **1.11**, then change snapshot loads in **2.4**. For chat, fix arrivals in **1.1**, stabilize row and card height in **2.1/2.2**, and only then lower the reveal minimum in **2.3**. For sync, measure the duplicate-fetch fix in **1.13** and the cheaper label pass in **1.15** before deciding whether to defer a still-expensive pass or change pacing in **3.11**.


### Every PR at a glance

| PR | What changes | Severity | Effort | Platforms | Depends on |
|---|---|---|---|---|---|
| [1.1](#pr-1-1) | Mark arrivals read when an open chat is resting at the bottom | High | M | iOS confirmed, Mac app unmeasured | — |
| [1.2](#pr-1-2) | Include typed recipients in Send and align address validation | High | M | iOS and Mac | — |
| [1.3](#pr-1-3) | Preserve the Mac draft when Return is pressed | High | M | Mac | 1.2 · Return behavior decision |
| [1.4](#pr-1-4) | Sync starts after a held account recovers or a sign-in, and a Mac sign-out stops it | Medium | S | iOS and Mac | — |
| [1.5](#pr-1-5) | Names and titles stop flipping | Medium | M | iOS and Mac | — |
| [1.6](#pr-1-6) | Quick replies go straight to Sent | Medium | S | iOS and Mac | — |
| [1.7](#pr-1-7) | Joined emoji and joiner scripts survive text derivation | Medium | S | iOS and Mac | — |
| [1.8](#pr-1-8) | A forward lists attached files in its sheet and sends them as attachments | Medium | S | iOS and Mac | — |
| [1.9](#pr-1-9) | Preserve original attachment counts when forwarding and refetching | Medium | M | iOS and Mac | Sequence the shared forward builder with 1.8 |
| [1.10](#pr-1-10) | Mail taken out of Spam or Trash in Gmail is fetched | Medium | M | iOS and Mac | — |
| [1.11](#pr-1-11) | The full email shows when its first screen is ready, and a tap on the cover opens no link | Medium | M | iOS and Mac | 2.11 (reload fixes) |
| [1.12](#pr-1-12) | Private Docs, Sheets and Slides cards stop stalling; card images keep their transparency and recover | High | M | iOS and Mac | — |
| [1.13](#pr-1-13) | Fetch new mail once during wake catch-up | High | S | iOS and Mac | 1.15 only for optional reconciliation deferral |
| [1.14](#pr-1-14) | Map transcript rows without scanning their bodies on the main thread | High | M | iOS and Mac | — |
| [1.15](#pr-1-15) | Verify Gmail labels only for messages whose listings disagree | Medium | M | iOS and Mac | — |
| [1.16](#pr-1-16) | Retire interrupted send uploads at the account boundary | Low | S | iOS and Mac | — |
| [2.1](#pr-2-1) | Transcript rows mount in their final form | Medium | M | iOS and Mac | 1.14 for row analysis |
| [2.2](#pr-2-2) | Cards mount at their remembered height | Medium | M | iOS and Mac | Coordinate snapshot decode with 1.12 |
| [2.3](#pr-2-3) | A chat is revealed without a fixed wait | Medium | M | iOS and Mac | 1.1 · remeasure after 1.14. Lower the reveal minimum after 2.1 and 2.2 |
| [2.4](#pr-2-4) | Snapshot cards: render cheaper, settle sooner, skip most images they cannot show | Medium | M | iOS and Mac | 1.11 |
| [2.5](#pr-2-5) | Row and header avatars draw their photo at first mount | Medium | S | iOS and Mac | — |
| [2.6](#pr-2-6) | Photo grids draw from previews, sharp on a Retina Mac | Medium | S | iOS and Mac | — |
| [2.7](#pr-2-7) | Photos on screen download first, and inline images finish downloading when scrolled past | Medium | M | iOS and Mac | — |
| [2.8](#pr-2-8) | One post-send sync per burst of replies | Low | S | iOS and Mac | — |
| [2.9](#pr-2-9) | The open chat stays steady through a send's echo | Medium | M | iOS and Mac | 2.8 · sequence shared attachment ordering with 1.9 |
| [2.10](#pr-2-10) | Prepare the quoted email while the user writes a reply | Medium | M | iOS and Mac | — |
| [2.11](#pr-2-11) | The reader stops loading an email twice, and stops fetching images WebKit can draw | Medium | M | iOS and Mac | — |
| [2.12](#pr-2-12) | Opening the full email skips repeated scans; idle reader views are released | Medium | M | iOS and Mac | Coordinate reader cache invalidation with 2.11 |
| [2.13](#pr-2-13) | Invite cards only for invites, and other cards stop waiting on the invite builder | Medium | S | iOS and Mac | — |
| [2.14](#pr-2-14) | Show one recipient suggestion per address from the Contacts index | Medium | M | iOS and Mac, system picker on iOS | 1.2 · 2.5 for photos · take the 3.6 walk counter here if needed |
| [2.15](#pr-2-15) | Big photos import through ImageIO; pasted pictures off the main thread | Medium | M | iOS and Mac | — |
| [2.16](#pr-2-16) | Inbox: one search scan per keystroke, short previews, quiet banners | Medium | M | iOS and Mac | — |
| [2.17](#pr-2-17) | Sync stops reading free space on the main thread, caching Gmail answers, and asking for token refreshes that change nothing | Medium | S | iOS and Mac | — |
| [3.1](#pr-3-1) | Skip discarded rollup text and bound large-chat rollbacks | Medium | M | iOS and Mac | — |
| [3.2](#pr-3-2) | Reduce repeated text processing during ingest | Medium | S | iOS and Mac | 1.7 (joiner handling) |
| [3.3](#pr-3-3) | Short-circuit expensive searches in the two mail classifiers | Medium | M | iOS and Mac | — |
| [3.4](#pr-3-4) | Let history echoes pass without rewriting unchanged messages | Medium | S | iOS and Mac | Sequence label processing with 1.10 |
| [3.5](#pr-3-5) | Remove the recurring draft sweep and let daily maintenance finish | Medium | S | iOS and Mac | — |
| [3.6](#pr-3-6) | Reuse Contacts photo misses and resolve ambiguous cards consistently | Medium | S | iOS and Mac | — |
| [3.7](#pr-3-7) | Remove photo lookups from message persistence | Low | S | iOS and Mac | — |
| [3.8](#pr-3-8) | Skip full fetches for messages deleted in the same history slice | Low | S | iOS and Mac | — |
| [3.9](#pr-3-9) | Save paged re-lists after each 100 IDs | Medium | S | iOS and Mac | 3.1 (early snippet return) |
| [3.10](#pr-3-10) | Cover per-chat reads with model 11 indexes | Medium | M | iOS and Mac | Migration decision |
| [3.11](#pr-3-11) | Pace Gmail GETs using the project's effective unit allowance | Medium | M | iOS and Mac | 1.13 and 1.15 · verify project quota |
| [4](#pr-4) | Optional changes and when to make them | Low | S per change, M for streamed MIME | iOS and Mac | See each option |

### Decisions for Kevin

Most PRs can start with their regression test. These choices affect a particular step, and the plan uses the stated default until the choice is made.

| Work item | Decision and proposed default |
|---|---|
| [1.3 · Mac New Message](#pr-1-3) | Should Return send, matching chat, or insert a line with Command-Return to send? Both need to preserve the caret and Undo. Keep Tab moving focus and paste as text unless compose should also attach pasted files. |
| [1.5 · Contacts changes](#pr-1-5) | May an already displayed row keep its last name and avatar while refreshed Contacts data arrives? It avoids a flicker but can show a briefly outdated name. Keep account and dependency checks strict. |
| [1.7 · Stored emoji](#pr-1-7) | Correct newly derived text immediately. Decide whether old previews justify a potentially expensive mailbox-wide re-derivation. Default to the next planned version bump. |
| [1.9 · Preparing a forward](#pr-1-9) | Show a progress label for a slow preparation or keep the existing presentation? Decide after measuring the parallel downloads. |
| [1.10 · Spam and Trash rescue](#pr-1-10) | Should a restored message older than the mailbox start enter the app? Keep the existing mailbox boundary by default. Verify the Gmail history event shape with a synthetic mailbox before changing retrieval. |
| [1.11 · Full email cover](#pr-1-11) | Cap the cover at three seconds after commit if a first-screen resource stalls, or keep waiting for all first-screen content? The bound affects what a user can see and tap while loading. |
| [1.13 · Catch-up](#pr-1-13) | Decide whether to narrow the destructive-slice save hold only after measuring how often it protects an affected local row. The duplicate GET fix can land immediately. |
| [2.2 · Light and dark cards](#pr-2-2) | Keep a same-height placeholder or briefly show the prior appearance while the replacement snapshot renders? Both preserve scroll geometry. |
| [2.9 · Reply order](#pr-2-9) | May a pending later reply be re-stamped when an earlier reply receives its server echo? Start with post-send sync coalescing. The second stamp changes the outbound ordering contract. |
| [2.13 · Invite cards](#pr-2-13) | Is a Meet or Calendar marker enough for an invite card, or must the message also supply an event date in its own structure? The latter avoids false cards but may reclassify third-party invitations. |
| [3.10 · Store migration](#pr-3-10) | Approve an index-only model migration after measuring its launch time, disk growth and write overhead on a representative iPhone. |
| [3.11 · Gmail quota](#pr-3-11) | Confirm the production project's effective tier and unit limit before the April 1, 2027 transition. This determines whether proactive pacing is needed. [Google’s Gmail quota reference](https://developers.google.com/workspace/gmail/api/guides/quotas) |
| [4 · Optional changes](#pr-4) | Decide whether frequently viewed snapshots can be up to 30 days old and whether an encoded/normalized Google Docs host should produce a card. Keep current freshness and recognition until those choices change. |
| Quiet sync | An unchanged history cursor and a previously completed missed-message check could eliminate the second request on a quiet run. That request is the independent missed-mail safety check. Retain it unless Kevin accepts a different recovery contract, with explicit handling for deferred work and periodic catch-up. |


## Phase 1 · Correctness and largest costs

Correctness fixes and the three largest measured costs. Work that depends on another phase is identified in the index.

<a id="pr-1-1"></a>

### 1.1. Mark arrivals read when an open chat is resting at the bottom

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| High | M | iOS confirmed, Mac app unmeasured | chat-transcript-5, chat-transcript-6 |

**What goes wrong.** Someone can read a new message at the bottom of an active chat and still have it counted as unread. The review mounted the actual iOS transcript with 60 rows, waited 3.5 seconds after its reveal, then inserted one incoming message. The transcript finished within one point of its bottom, yet queued zero read actions for that message. The result was the same after moving away and back before the insert. With two messages 100 ms apart, neither was marked and the transcript finished ten points above its bottom. Controls inside the initial follow window marked the message in both 12- and 60-row chats. An independent repeat of all five hosted cases reproduced the mark counts and final distances. These cases distinguish a missing read action from scroll position. The single-message run establishes the former. The exact handler order and the behavior of a mounted Mac app are still open.

**The change.** Start with the failing hosted case in `ChatTranscriptReturnMarksReadHostedTests`. Trace the new object ID from `ChatMessagesCoordinator.handleInsertedVisibleMessageEvent` to its registered layout, the count-change scroll, and the first geometry report that resolves it (`ChatMessagesCoordinator.swift` lines 718–811 and 1713–1737, `ChatMessagesView.swift` lines 282–295 and 543–589). A report with geometry currently consumes the pending entry before it decides whether to mark it. Establish whether the failing run never registers the arrival, misses the scroll, or drops a registered entry before the scroll lands. Mac replicas gave opposite callback orders when an otherwise irrelevant conditional view was added. Implementation must work with either order.

Use the narrowest change that fixes that trace. If the count handler loses its pre-insert bottom reading, let a pending arrival for the **current layout** authorize the existing scroll. If an intermediate report consumes it before landing, retain the pending IDs through that programmatic scroll until a valid report of the visible bottom resolves them. For overlapping arrivals, only preserve a previously true bottom reading while the current layout has a pending arrival. End the hold on a gesture, user-driven scroll phase, takeover, or movement toward history. Keep that decision in `ChatTranscriptPresentationPolicy` and discard stale registrations on reset or chat change. Preserve the local-send scroll owner, the history reader's position, the inactive/covered-chat return behavior and the existing ordering of read actions and accessibility announcements.

**Tests and measurement.** Reproduce both single-arrival cases after the initial follow expires. Insert the second message when the first slide actually starts, and separately exercise two inserts coalescing into one render. Require the expected message IDs to be marked exactly once and the transcript to settle within two points of the bottom. Revert the change and verify the new test fails again. Add negative cases for someone reading history, a reader dragging away mid-slide, a covered chat, and an older layout reporting after a newer one. Keep the successful in-follow controls. Report the read count and final distance separately for iOS and any safely isolated Mac validation.

**Depends on.** None. Land before changing transcript geometry or reveal timing.

[Evidence for 1.1](performance-review-2026-12-evidence.md#pr-1-1)

<a id="pr-1-2"></a>

### 1.2. Include typed recipients in Send and align address validation

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| High | M | iOS and Mac | compose-3 (confirmed), EmailValidator pattern (confirmed by the lead reviewer's reading) |

**What goes wrong.** In New Message, Forward and every re-opened draft, an address typed in To: becomes a recipient only on Return, a comma or a space. Measured on macOS 27.2.1 in standalone SwiftUI programs (Swift 6.4.2, -O, a real `.sheet` shaped as `ComposeView`): Tab, a click on the message field and a first-responder move ran `onSubmit` 0 times and made no chip; Send (or Command-Return on the standard-style sheet) sent to the chip alone (`["amy@example.com"]`) with `bob@example.com` still in the field; with no chip Send stayed grey. iOS was read, not measured; a Forward opens with no recipients (ComposeForwardModeContextBuilder.swift:22), so typing the address and pressing Send is refused every time. Separately, `EmailValidator` refuses `o'brien@example.com` (typed, no chip forms; picked from Contacts, a red chip holds Send) and accepts `a..b@example.com`, which its bare-address header reader can misparse. A standalone Python translation of it and of the To: reader's pattern disagrees on 10 of 18 test addresses.

**Why.** The To: `TextField` commits only in `onSubmit` (RecipientInputSection.swift:119) and on a trailing comma or space (128); nothing observes `focusedField` (ComposeView.swift:14), `canSend` reads the chips alone (ComposeViewModel.swift:131-147), `send()` never commits `recipientInput` (711-735), and the iOS + picker clears it (ComposeView.swift:342-346). `EmailValidator.swift:7` allows only `[a-zA-Z0-9._%+-]` before the @ and ASCII after it, and `RecipientManager.addRecipientFromInput` (RecipientManager.swift:26) and `Recipient.isValid` (Recipient.swift:30-61), which `canSend` requires of every chip, ask it.

**The change.** Steps 1-5 are one commit; 6 and 7 one each.

1. A pure `RecipientInputPolicy` classifies the To: text: empty, an address, already a recipient (`EmailNormalizer.normalize` on both sides, as `Recipient.==` compares) or not an address. `RecipientManager.addRecipientFromInput` asks it and clears a text already a recipient. 2.14 puts its trailing-space rule here and 1.3 makes a send one Return away, so this lands before or with both.
2. Commit when the focus leaves `.recipient` for anything, nil included: an `onChange` of `focusedField.wrappedValue` in `RecipientInputSection`'s body, no stored property. 1.3's `NSTextView` body and a dismissed sheet both read as nil, so `addRecipientFromInput` refuses once `hasDiscarded`, as it does while `isSending` (ComposeViewModel.swift:390).
3. `canSend` counts a valid typed address and is false while text that is not an address remains, drawn red while the field is unfocused, as an invalid chip is (RecipientChip.swift:12, 27-30).
4. `send()` commits after `guard canSend` (713), before `isSending = true` (715) and the `ComposeDraftHandOff` snapshot (731), so a `.rollBackToComposer` rollback writes back what the sheet showed.
5. `ComposeView.handleContactPickerSelection` commits a valid typed address, then adds the contact and clears the rest, as today. The autocomplete pick commits nothing: suggestions match by substring (ContactsService.swift:175, 194), so a typed `bob@example.co` would send beside `bob@example.com`. The first verifier had the picker keep the text and counted on dedup; kept, `jo` holds Send under step 3, and the addresses differ.
6. `EmailValidator.isValid` takes the grammar the echo's To: line is read with, `EmailNormalizer.bareEmailRegex`'s atom, label and TLD (EmailNormalizer.swift:46-53), shared, not copied, anchored: every RFC 5322 dot-atom character, no leading, trailing or doubled dot, letter-digit-hyphen labels. `o'brien@`, `a&b@`, `a=b@` pass; `a..b@`, `@-b.com` fail. Read, not measured: the echo is routed by its own To: line (`EmailAddressListParser.mailboxes(from:)`, SendAsAlias.swift:306-318), an unreadable address drops out of its hash, and `consumeRemoteCommittedSendMutation` (MessagePersister+Helpers.swift:326) takes the mail out of the chat it was sent from.
7. Gate internationalized addresses on a successful outbound-and-echo round trip with a synthetic test mailbox. A candidate encoding for an IDN domain or UTF-8 local part is `MimeBuilder` writing it as an angle-addr in its three To: lines (MimeBuilder+SimpleMessage.swift:20, +MultipartMessage.swift:23, +Alternative.swift:80), which `mailboxAddress(inToken:)` reads whole (EmailNormalizer.swift:467-478). Gmail's answer to a raw UTF-8 address was not measured.

**Rules it must keep.** outbound-send.md: deterministic refusals before optimistic creation (here before `outboundMessageCoordinator.send`, ComposeViewModel.swift:736); the compose draft deleted only in the optimistic save, written back only by `.rollBackToComposer` from the hand-off snapshot; `isSending` guards (111, 390) stay. mac.md: `ComposeCancelPolicy`, `hasUserEdits` unchanged; Send keeps `macSendKeyboardShortcut()`. accessibility.md: no third `.font(.body)` in RecipientInputSection.swift (`DynamicTypeAndContrastSourceTests`). people-and-conversations.md: the header reader is not widened. CLAUDE.md: no `private var x = value` in the memberwise-built section (CI's Swift 6.3); Mac hosted suites use `MacOffscreenHost` in `makeTestHostWindow()`, leak no window, join `Mac.xctestplan`.

**Tests.**

- New `RecipientInputPolicyTests` (default and Mac plans): `testClassify_addressWithSpaceOrMixedCase_isAddress`, `testClassify_gmailDotOrPlusFormOfAChip_isAlreadyARecipient`, `testClassify_partialOrNamedText_isNotAnAddress` (`jo`, `bob@exam`, `Name <a@x.com>`); Revert-check: `RecipientInputPolicy`'s classification.

- `ComposeViewModelTests`: `testSend_chipPlusTypedAddress_sendsToBothAndHandsOffTwoChips` (Revert-check: the commit in `ComposeViewModel.send`); `testCanSend_typedAddressAlone_isTrueAndRequestNamesIt` (Revert-check: the typed-address term in `canSend`); `testCanSend_chipPlusNonAddressText_isFalseAndSendMakesNoRequest` (Revert-check: the not-an-address term). `testSend_freezesStructuralDraftMutationUntilTransmissionAdmission` and `testHasUserEdits_halfTypedRecipient_isTrue` pass unchanged.

- New Mac hosted suite (`#if os(macOS)`): `testRecipientField_tabFieldMoveOrNilResponder_commitsTypedAddress` (Revert-check: the focus-loss `onChange`); `testRecipientField_suggestionClickAfterTypedPrefix_addsOnlyTheSuggestion` (HONEST SCOPE: measured not to race; it pins that). Move the responder with `makeFirstResponder`, not a synthesized click.

- `ComposeDraftTests`: `testRollBackToComposer_afterSendCommittedTypedAddress_restoresItAsChip`; Revert-check: the snapshot taken after the commit.

- New `EmailValidatorTests`: `testIsValid_dotAtomPunctuation_isTrue`, `testIsValid_addressTheReaderCannotReadBack_isFalse` (Revert-check: `EmailValidator`'s pattern); `testIsValid_everyTableAddress_agreesWithTheEchoReader`, reading `MimeBuilder.buildSimpleMessage`'s To: line through `EmailAddressListParser.mailboxes(from:)` (Revert-check: the shared grammar); step 7 adds IDN and UTF-8 rows (Revert-check: the angle-addr form).

**Measure.** `ComposeViewModelTests` with chip `friend@example.com`, typed `second@example.com`, body `Hello`: `lastRequest` names one address today, both after; typed alone: `canSend` false today, true after. Mac hosted test: `recipients.count` after a Tab out of To: is 0 today, 1 after. The validator's agreement table: 10 of 18 rows disagree today, 0 after. Step 7: one send to an IDN address, whose echo stays in its chat.

[Evidence for 1.2](performance-review-2026-12-evidence.md#pr-1-2)

<a id="pr-1-3"></a>

### 1.3. Preserve the Mac draft when Return is pressed

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| High | M | Mac | compose-4 (confirmed) |

**What goes wrong.** In the Mac's New Message body, fresh or restored, Return and Shift-Return send nothing and add no line: the whole draft turns selected, and the next key replaces it. Both verifiers measured it on macOS 27.2.1 with `PlaceholderTextField` copied verbatim into a standalone `ComposeView`-shaped sheet (swiftc -O; the second also in a key window): after "Hello there" and Return the selection is {0, 11}, still 1 s later, and X leaves "X". Command-Z then restores the screen but not the binding until another key (measured), so Send clicked right after would send the one-character replacement, which cannot be unsent (read; not run in the app). No key sends, and only Option-Return adds a line; chat replies are not affected.

**Why.** The Mac draws New Message, and a restored one, as `ComposeView(.newMessage, .iMessage)` (MacMailboxView.swift:130-148, ComposeView.swift:72), whose body is `ComposeInputBar`'s `PlaceholderTextField` (ComposeInputBar.swift:81-96), a `TextField(axis: .vertical)` backed by an `NSTextField` (PlaceholderTextField.swift:30). Return ends its editing, and `-[NSTextField textDidEndEditing:]` calls `selectText:` (stack measured; no `onSubmit` is involved); its TextKit 2 field editor posts nothing on Undo. This sheet has no default button and no Command-Return Send (MacSheetChrome.swift:19, ComposeView.swift:163, 189).

**The change.** Mac only, onto the chat's `NSTextView` field, built for exactly these faults (MacReplyTextField.swift:8-13); iOS keeps `PlaceholderTextField`.

1. In `ComposeInputBar`'s `.iMessage` style on macOS, draw `MacReplyTextField` in today's rounded fill, padding and 46-point minimum, the placeholder drawn over it and hidden from accessibility as in `MacChatReplyBarLayout`; 13 points (the Mac's `.body`), `maximumLineCount: 4`, `accessibilityLabel: MessageFieldPolicy.placeholder`. Keep its TextKit 1 build, which reaches `textDidChange` on Undo (second verifier, measured); a TextKit 2 `NSTextView(frame:)`, the first verifier's stand-in, does not.
2. One send function in `ComposeInputBar` for `SendButton` and the field's `onSend`: on the Mac the bridge's `commitPendingInput()`, then today's `Task { if await viewModel.send() { onSendSuccess() } }`. The field's `canSend` asks a new `ComposeViewModel.canSend(body:)` of its text, as `ChatReplyBar.canSend(replyText:)`. Keys stay `ReplyFieldKeyPolicy`'s; a second Return before the `Task` runs meets `send()`'s guard (ComposeViewModel.swift:711-715).
3. `ComposeInputBar`'s `init` takes `onCancel`; `ComposeView` passes `cancel()`. The text view takes a keyDown Escape from the close button (0 presses against 1, measured); wired, one Escape calls `cancel()` once whichever path the app takes.
4. `ComposeView` owns a `ReplyFieldFocusBridge` (`@StateObject`, handed to both bars); on the Mac the To field's `onSubmit` (RecipientInputSection.swift:119-125) and a click on the field's padding call its `requestFocus(true)`, as `FocusState` does not reach a text view.
5. `MacReplyTextField` gains `isEditable`, a non-private `var` defaulting to `true`, set in `updateNSView`; New Message passes `!viewModel.isSending`, as `.disabled` (ComposeInputBar.swift:118) does not reach a text view.
6. Tab and Shift-Tab move the focus to To today, and the text view would type a tab (measured): this field takes `insertTab:` and `insertBacktab:` through a `ReplyFieldKeyPolicy` input the chat does not set, and sets `.recipient`.
7. mac.md:17 names this field and its send function.

**Rules it must keep.** docs/contracts/mac.md:17 (keys are `ReplyFieldKeyPolicy` alone, never a send over marked text, on a repeat or when `canSend` says no, no `onKeyPress`, one send route, focus through a bridge, the field's own undo manager); mac.md:11 (Escape asks before discarding; interactive dismissal stays off); outbound-send.md (compose holds its sheet until admission and sends only through `ComposeViewModel.send`); accessibility.md:9, 13 (word and name from `MessageFieldPolicy.placeholder`, the name set in `updateNSView`); CLAUDE.md's Mac paste rule (`answerPaste` before `super`); build-and-ci.md's Swift 6.3 memberwise rule.

**Tests.** New `ComposeMessageFieldMacTests` (`#if os(macOS)`, in `Mac.xctestplan`), mounting `ComposeInputBar(.iMessage)` with `MacOffscreenHost` in `makeTestHostWindow()` and driving `doCommand(by:)` as `MacReplyTextFieldTests` does: `testComposeMessageField_returnWhenCannotSend_keepsTheCaretAndSendsNothing` (selection (n, 0), the next key appends), `testComposeMessageField_modifiedReturn_addsALine`, `testComposeMessageField_returnWhenCanSend_sendsOnce` (two Returns before the `Task` runs), `testComposeMessageField_escape_callsCancelOnce`, `testComposeMessageField_whileSending_takesNoTyping`, `testComposeMessageField_undo_givesTheComposerTheRestoredText`, `testComposeMessageField_focusRequest_makesTheTextViewFirstResponder` and `testComposeMessageField_tab_movesTheFocusToTo`. Revert-checks: `PlaceholderTextField` back as the Mac field fails the Return tests and Undo (measured: (0, n) after `insertNewline:`); `NSTextView(frame:)` fails Undo; unwiring `onSend`, `onCancel`, `isEditable` in `updateNSView`, `ComposeView`'s bridge or the tab input fails its test. Update `MessageFieldSourceTests.testReplyFieldsAndNewMessageField_takeTheirWordFromThePolicy` and `DynamicTypeAndContrastSourceTests.testNewMessageBody_takesTheBodyStyle` for the Mac branch; `ReplyFieldKeyPolicyTests` gains each new input.

**Measure.** Before: the standalone Mac compose-sheet probe (about 10 s; give it the default prohibited activation policy, since with `.accessory` it took the front) shows {0, 11} selected and "X" replacing the draft; the Undo probe shows the binding "X" beside "Hi Bob" after Undo. After: the suite passes, and the probe with the new field keeps the caret at (n, 0) and appends the next key.

**Depends on.** 1.2, first or in this PR: with Return sending, an address typed in To: but not yet a chip (compose-3) is one key from a send without it. 1.2 commits it on any focus move to `nil`, which is how a move into this text view reads, and changes `canSend`, so step 2 goes on top.

**Kevin decides.**

- Return: send, as the chat's field, Messages and PR 6 of docs/mac-imessage-ui-plan.md, or add a line with Command-Return sending (`macSendKeyboardShortcut()` on `SendButton`, a `ReplyFieldKeyPolicy` input, never `onKeyPress`)? Both need the text view. Lean: send (the first verifier; the second leaves it to Kevin).

- Paste: attach pasted files and pictures through the sheet's drop overlay, as the chat's field does, or keep text only (docs/mac-app-plan.md:592)? Neither verifier leans.

- Tab: move the focus to To, as today (step 6), or type a tab, as the chat's field does?

**Related Undo behavior.** The standalone Mac probes found that Undo restored the visible TextKit 2 text while its SwiftUI binding still held the replacement. The same control family also supplies To, Subject, the Forward body and search. Add a hosted Undo-then-Send check for recipient, subject and body, and Undo-then-search for the query before extending this field change. Those other production flows were source-traced. The probes did not send a message.

**Left out.** The finding's Command-Return-only step (it sends, measured, but keeps the select-all and the stale Undo) and a `TextEditor` body (measured: Undo leaves its binding stale and `.disabled` leaves it editable; it also loses the 1-to-4-line growth).

[Evidence for 1.3](performance-review-2026-12-evidence.md#pr-1-3)

<a id="pr-1-4"></a>

### 1.4. Sync starts after a held account recovers or a sign-in, and a Mac sign-out stops it

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | launch-store-d1 (corrected), sync-run-8 (partly) |

**What goes wrong.** After a held account comes back in the same process, or a sign-in in a process that launched signed out, the mailbox shows but nothing syncs on its own (no first sync, no 60 s loop, no launch passes, queued actions wait) until the next iOS `.inactive` to `.active` or Mac activation or wake. On the Mac a sign-out or a revocation never stops the running session. A standalone macOS 27.2.1 probe of the App's shape (built -O) showed why: the App-level `onChange` skipped the publish and fired only at an unrelated App `@State` change 2.5 s later, while an observing modifier fired within 1 ms. iOS is read, not measured; there is no field data, and a fresh install's first sign-in is usually rescued by the Contacts prompt.

**Why.** The two `.onChange(of: dependencies.authSession…)` observers sit in the App's scene content (esc_chatmailApp.swift:190, 193), and the App sees the session only through `Dependencies` (:20), which never publishes (Dependencies.swift:22), so a publish (AuthSession.swift:1717) is compared only at the next App body evaluation. Nothing else starts the session: a held or signed-out launch starts nothing (AppLifecyclePolicy.swift:99), `ForegroundSyncCoordinator.start` has one caller (esc_chatmailApp.swift:528), and `LaunchRestoreRetryCoordinator` relies on the observers (LaunchRestoreRetryCoordinator.swift:12-14). On the Mac `scenePhase` stays `.active` while the app is inactive (measured), so only miniaturize, hide or close evaluate the body again.

**The change.**

1. Add `AuthSessionTransitionObservers: ViewModifier` (own file): `@ObservedObject var authSession: AuthSession` and two `(Bool) -> Void` closures, `onAuthenticationChange` and `onReauthenticationRequirementChange`, called from its `.onChange(of:)` on `authSession.isAuthenticated` and on `authSession.requiresReauthentication`. No `private var` with an initial value (CI's Swift 6.3 would make the memberwise initializer private).
2. In `rootContent`, in the same place inside `if isInitialized`, replace the two observers with the modifier, given `dependencies.authSession` and closures that call the unchanged `handleAuthStateChange` and `handleReauthenticationRequirementChange`. Every scene-phase change evaluates the App body, which rebuilds the closures, so the `scenePhase` they read stays current; the modifier mounts after `initializeApp` started any launch-time session, and `onChange` has no initial fire, so nothing starts twice.
3. Not `@ObservedObject` on the App, which works but re-evaluates every scene, the Mac's commands and Settings too, at each token adoption. Never `onReceive(authSession.$isAuthenticated)`, which fires in `willSet`, before `canAccessMailbox` changes.
4. Correct `LaunchRestoreRetryCoordinator`'s doc comment (LaunchRestoreRetryCoordinator.swift:12-14).

Now live, as designed: a Mac sign-out or revocation stops the session and cancels the passes; a held recovery runs the abandoned-send reconcile; an iOS publish in the background arms the BGTasks.

**Rules it must keep.** `docs/contracts/account-boundary.md`, held account: a hold publishes nothing, the handler still gates on `canAccessMailbox`, and `pendingActionAuthenticationDidRecover` stays in `AuthSession`'s publish paths. `docs/contracts/sync.md`: `start` subscribes to the path's return, `stop` cancels it. `docs/contracts/build-and-ci.md`: CI's Swift 6.3 memberwise rule.

**Tests.**

- New hosted `AuthSessionTransitionObserversHostedTests`, also in `Mac.xctestplan`: mount `Color.clear.modifier(AuthSessionTransitionObservers(...))` with `mountInTestWindow(_:)`, the session built from mocks and a UUID-named defaults suite, and poll with a deadline. `testAuthSessionTransitionObservers_isAuthenticatedPublished_callsHandlerOnce` (only `isAuthenticated` changes) and `testAuthSessionTransitionObservers_reauthenticationRequired_callsHandlerOnce` (then `requireReauthentication()`): each handler called once with true. Revert-check: `AuthSessionTransitionObservers.authSession` a plain `let`.

- `LaunchRestoreRetrySourceTests.testRootContent_authObservers_applyThroughTheModifier`: `rootContent` applies `AuthSessionTransitionObservers(` and the file has no `.onChange(of: dependencies.authSession.`. Revert-check: an observer moved back into the App body.

- `MailboxLaunchPassServiceSourceTests` and `AppLifecyclePolicyTests` stay green unchanged.

**Measure.** The hosted test fails unobserved and passes observed. On the installed Mac app, before and after: launch offline so the account is held, switch to another app, reconnect. CFNetwork's per-task summaries (Release logs no `Log.debug` or `Log.info`) should show the 60 s two-request cadence starting at the recovery, not at the next activation.

**Left out.** sync-run-8 (a failed run's 30 s-gap stamp throttles a path return to the next tick, at most 60 s): rare, unseen in the field, and clearing `lastSyncTriggerAt` breaks sync.md's cadence and flap rules; a narrower exemption changes the path-return rule and needs Kevin's OK.

[Evidence for 1.4](performance-review-2026-12-evidence.md#pr-1-4)

<a id="pr-1-5"></a>

### 1.5. Names and titles stop flipping

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | contacts-6 (confirmed), inbox-6 (duplicate), inbox-1 (corrected), contacts-7 (corrected) |

**What goes wrong.** Every chat opens under its stored title and switches to its row's name when its own load lands: 7 of 10 participant shapes change text ('Ada & Bob' to 'Ada, Bob', 'Robert Smith' to 'Dad'; standalone program, verbatim formatter), and the Mac's name capsule changes width. A standalone model shows the first title for 3.5 ms on an idle main actor, 94-244 ms behind 90-240 ms of assumed queued work; the app was not measured. Past five minutes, rows that return after a search or filter round trip draw stored titles and initials until each reloads, and the Mac header's avatar waits a whole load (read from the code); a model of launch caches 0 of 20 first-wave row loads, so after a launch the top chats miss every cache read until they reload. At each settled Contacts change every realized row shows its stored title and initials for about 0.4 s (estimated from the installed Mac app's launch log; not seen on screen); that app's fault log has 12-13 Contacts change bursts in 24 h, not proven to each post a change.

**Why.** The title is `displayNameForNavigation ?? fallbackDisplayName` (ChatView.swift:270-276); `resolvedDisplayName` is nil until `loadResolvedDisplayName` lands (ChatViewModel.swift:370-379, 2396), and that load, naming no display-name fingerprint, reads the snapshot before any cache lookup (ParticipantLoader.swift:244-279); only the Mac avatar reads the cache meanwhile (ChatView.swift:305-313). Stored titles join with `formatGroupNames` ('A & B'), rows with `formatForRow` ('A, B'; DisplayNameFormatter.swift:32, 76). The cache answers nothing past 300 s (ParticipantRollupCache.swift:341-345) or for loads marked before `AliasManager.cacheAliases`' first `invalidateAll()` (AliasManager.swift:157-159). A Contacts broadcast names no address, and `ConversationRowView.refreshParticipantInfoIfNeeded` clears `uncachedLoad` (419-433) just after every entry was invalidated.

**The change.**

1. Title (contacts-6, inbox-6). Add `ChatHeaderPolicy.title(displayNameForNavigation:cached:conversationType:fallback:)`: the loaded name (lists keep their stored title), else for a non-list the cached rollup's `formattedDisplayName`, else the stored-title fallback; `cached` and `fallback` are autoclosures. `ChatView` computes it once per body and shares one `cachedParticipantInfo()` read, made only while `viewModel.participantInfo` is nil, with `headerAvatar`. `cachedParticipantInfo()` keeps its display-name fingerprint and falls back to `includePhotos: false`, so a dropped photo never costs the name.
2. Alias warm-up. Before `ConversationListViewModel` publishes its first window, await one injected alias load (default `AliasManager.shared.getAliases(from: viewContext)`), so the first `invalidateAll()` precedes every row's mark; each load still marks before its own alias read (ParticipantLoader.swift:236-242). Cost: one Account fetch. Update the HONEST SCOPE note (ConversationRowView.swift:293-304).
3. Last-known read (inbox-1). `ParticipantRollupCache` keeps expired entries; strict lookups (`cachedParticipantRollup`) still miss them, so every expiry reloads and re-reads From-header names. Add `lastKnownParticipantInfo(...)`: the strict key, token (participant hash, stored title, display-name fingerprint) and dependency check, age waived; photos through `photoInfo(of:)`, else the base rollup. `ConversationRowPolicy.resolvedParticipantInfo` takes it last, after the row's own load and only on a strict miss; `needsParticipantLoad` keeps the strict `cachedFull`; `displayedName` and `cachedParticipantInfo()` read the same order.
4. Its own commit, only with Kevin's yes (contacts-7). `refreshParticipantInfoIfNeeded` bumps `participantRefreshToken` and stops clearing `uncachedLoad`. `UncachedParticipantLoad` holds the token apart from the key; the body draws through a new accessor that accepts a load differing only in the token, while `needsParticipantLoad` keeps the exact-key `uncachedParticipantInfo(for:)`, or rows with no participant hash stop reloading (ConversationRowView.swift:390-394; the first verifier had one accessor serve both). Rewrite the notes at 31-33 and 340-341.

**Rules it must keep.** people-and-conversations.md: no photo bytes in the rollup cache; nothing cached still shows the stored title; Contacts reach rows only through the broadcast and `invalidateCache(for:)`. gap-change-propagation-pipeline#4 (ParticipantRollupCache.swift:10-23): never a name from before a change; waive age only. CLAUDE.md account boundary: the dependency check fails old-account entries after a sign-out. architecture-review-2026-11.md:3938: strict expiry stays the From-header backstop. mac.md: one name-bar height; draw the iOS row and chat header before and after. accessibility.md: the row stays one element. testing.md: hosted tests wait for an element they name.

**Tests.**

- ChatHeaderPolicyTests: testTitle_loadHasNotLanded_isTheRowsCachedName (Revert-check: `ChatHeaderPolicy.title`'s cached branch), plus the list, nothing-cached and loaded cases.

- ChatViewModelHeaderParticipantsTests: testCachedParticipantInfo_photoGoneFromTheResolver_stillGivesTheNames (Revert-check: the `includePhotos: false` fallback), testCachedParticipantInfo_rowsEntryOlderThanTheTTL_isStillTheRowsEntry (Revert-check: the last-known fallback); extend the rename test to the title.

- ConversationListViewModelTests: testFirstWindow_rowsLoadedTogether_areCached (Revert-check: the warm-up).

- ParticipantLoaderTests, TTL 0.05 s: testLastKnown_entryOlderThanTheTTL_isDrawnWhileTheStrictLookupMisses (Revert-check: `lastKnownParticipantInfo`'s age waiver), testLastKnown_afterInvalidateAll_isNil (Revert-check: its dependency guard), testLoadParticipants_afterTheTTL_readsTheSnapshotAgain (Revert-check: `cachedParticipantRollup`'s expiry guard); testLoadParticipants_invalidationDuringTheAliasRead_cachesNothing stays green.

- ConversationRowViewTests: testResolvedParticipantInfo_strictMissWithLastKnown_isTheLastKnown (Revert-check: the `lastKnown` argument); step 4, hosted (HostedAccessibility, MacOffscreenHost): testContactsBroadcast_reloadHeld_rowKeepsItsLoadedName (Revert-check: `uncachedLoad = nil` in `refreshParticipantInfoIfNeeded`), testContactsBroadcast_rowWithoutParticipantHash_stillReloads (Revert-check: `needsParticipantLoad`'s exact-key check).

**Measure.** Tests: a cached two-person group opens on 'Ada & Bob' at HEAD, 'Ada, Bob' after; first-window loads cache 0 of 20 at HEAD, 20 after; past a 0.05 s TTL a re-mounted row resolves nil at HEAD, its names after; across a held reload after `postAllChanged` a row draws [loaded, stored title, reloaded] at HEAD, [loaded, reloaded] after. App, debug signposts: title changes after a chat's first body (one per group-chat open today; zero after, except chats whose participants just got mail, MessagePersister+Creation.swift:236-239) and rows drawn with no participant info after a search round trip or a Contacts broadcast (near zero after). The Mac header avatar keeps its initials-first until PR 2.5.

**Kevin decides.** Step 4 relaxes the recorded rule that a load for an outdated key is never drawn (ConversationRowView.swift:340-341): through a Contacts change or a sync's name broadcast, should rows keep their last names and photos until the reload lands (the changed card's old name for about 0.4 s, as bubbles and the open chat's header already do), or drop to stored titles and initials as today? Both verifiers lean yes.

**Left out.** inbox-6 duplicates contacts-6. Dropped: drawing invalidated cache entries (contacts-7's first idea: pre-change names, no sign-out fence) and a sliding TTL or `cachedAt` re-stamp (breaks the From-header backstop).

[Evidence for 1.5](performance-review-2026-12-evidence.md#pr-1-5)

<a id="pr-1-6"></a>

### 1.6. Quick replies go straight to Sent

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | lens-waits-2 (confirmed) |

**What goes wrong.** A reply Gmail accepts within 0.7 s of its stamp is meant to go straight to "Sent". The model estimates that about 9 in 10 replies on the sampled Mac connection would show "Sending…" first, for 0.42 s on average (p90 0.69 s); by design about 3 in 10 would, for about 0.1 s. These come from a 200,000-trial model over two measurements: the estimate's lag behind the device's clock, 0.056-1.003 s (median 0.42 s), taken live on this Mac by verbatim copies of the production code fed 60 `Date` headers from gmail.googleapis.com (401s from the same frontend); and five messages.send transactions of 500-639 ms in the installed Mac app's field log. The model's mount and answer delays are estimates; the app logs no reveal. iOS shares the code. Its Wi-Fi and cellular behavior was not measured. The flash adds no change of height.

**Why.** `MessageBubble.revealSendingAfterGracePeriod` (MessageBubble.swift:617-634, run by `.task(id: isSendPending)` at 377-379) passes `pendingSince: message.internalDate, now: Date()` to `MessageSendStatusLinePolicy.remainingSendingRevealDelay` (132-135). Since 2026-11-28 `internalDate` starts from Gmail's estimated time wherever that is within 15 minutes of the device's (`OptimisticSendStampPolicy.startingNow`, 43-49; stamped at GmailSendService+OptimisticUpdates.swift:384-387 and 431, off-main at 236-240). The estimate trails Gmail by the `Date` header's lost fraction plus transit (ServerClockEstimate.swift:17-19), so that lag counts as time already pending. The grace was set on 2026-10-01, when the stamp was `Date()`.

**The change.**

1. In `MessageSendStatusLinePolicy`, replace `remainingSendingRevealDelay(pendingSince:now:)` with `remainingSendingRevealDelay(pendingSince:deviceNow:estimatedServerNow:)`, which measures from `now = OptimisticSendStampPolicy.startingNow(device: deviceNow, estimatedServer: estimatedServerNow)` with the same 0.7 s and clamp.
2. In `MessageBubble.revealSendingAfterGracePeriod`, read both from a local `OptimisticSendClock()`, the stamp's own source (`GmailSendService.stampClock`'s default), instead of `Date()`. Local, not stored: `MessageBubbleInputs`, the initializer and the task's key stay as they are.
3. Docs: the policy's doc (128-131) says the grace is measured in the stamp's frame; `ServerClockEstimate`'s readers (5-9) and `OptimisticSendClock`'s header add the bubble's read; outbound-send.md:17's parenthetical says its device-clock grace is the empty-conversation one (DataCleanupService+Migration.swift:1622-1623), not "Sending…".

The stamp is unchanged. The fix is exact unless a 2xx read re-anchors the estimate in the 20-60 ms between stamp and task (estimated 0.1-0.2% of sends), and then errs within the 0.7 s cap. With no estimate, or one over 15 minutes off, stamp and grace both use the device's clock. Rejected: a device-time dead band in `startingNow` (reverses the never-`Date()` stamp rule).

**Rules it must keep.**

- outbound-send.md:17: one stamp, never `Date()` or `conservativeNow()`.

- sync.md:29: the estimate is fed only by 2xx retransmittable reads, never messages.send's response; the bubble only reads it.

- list-and-transcript.md: `MessageBubble` stays `Equatable` on `MessageBubbleInputs` alone.

- mac.md:15: `reservesCaptionLine` and the `captionOnly` crossfade stay.

**Tests.** In `MessageSendStatusLinePolicyTests`:

- `testRemainingSendingRevealDelay_stampFromLaggingServerEstimate_keepsTheWholeGracePeriod`: stamp from device d, estimate d-0.6; at d+0.05 (estimate d-0.55) 0.65 s remain, 0.05 s today. Revert-check: `deviceNow` in place of `OptimisticSendStampPolicy.startingNow(device:estimatedServer:)` in the new `remainingSendingRevealDelay`.

- `testRemainingSendingRevealDelay_estimateBeyondFifteenMinutesOrMissing_measuresOnTheDeviceClock`: a 3-day-slow and a nil estimate leave 0.2 s after 0.5 s. Revert-check: `estimatedServerNow ?? deviceNow` fails the 3-day case.

- `testRemainingSendingRevealDelay_anchorsOnSendStartAndClamps` passes `estimatedServerNow: nil`.

- `testRevealSendingAfterGracePeriod_source_readsOptimisticSendClockNotDate`: a `repositorySource` pin on MessageBubble.swift, HONEST SCOPE (the `.task` has no hosted test). Revert-check: `now: Date()` back in `MessageBubble.revealSendingAfterGracePeriod`.

**Measure.** The first test: 0.05 s left before, 0.65 s after. Re-run the server-clock lag measurement and send-state simulation with the new policy copied in: "Sending…" on 90% of sends today (mean 0.42 s), about 30% after (mean 0.10 s; 20% for 50 ms or more).

[Evidence for 1.6](performance-review-2026-12-evidence.md#pr-1-6)

<a id="pr-1-7"></a>

### 1.7. Joined emoji and joiner scripts survive text derivation

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | zwj-emoji (confirmed) |

**What goes wrong.** In tested messages whose bubble text comes from HTML, an emoji built with zero-width joiners (a gendered shrug, a family, the rainbow flag) shows in the bubble, the list row and card lines as 2 to 4 emoji where the sender wrote one. A standalone macOS program at -O, with `EmailDOMTextExtractor.swift` byte-identical to HEAD, dropped the joiner from Apple Mail, Gmail-app, entity-encoded and the app's own reply HTML; CoreText drew 2 glyphs (4 for the family) where the joined sequence draws 1. Persian words lose their ZWNJ (two letters change joining form) and the Sinhala conjunct ශ්‍රී draws 2 glyphs instead of 1. The user's own reply shows right while sending and splits when its echo syncs, on iOS and the Mac (read from the code). The full email view is right; prevalence in the owner's mailbox was not measured.

**Why.** `EmailDOMTextExtractor.TextBuffer.appendText` runs `stripZeroWidth` on every text node (`EmailDOMTextExtractor.swift:162`), dropping every U+200B, U+200C, U+200D and U+FEFF (268-278); `TextProcessing.extractPlainText`'s tag-free and malformed routes drop U+200B to U+200D too (`TextProcessing.swift:158-160`, 206-208), and `EmailPreviewContentExtractor.normalizePreviewScalars` strips U+200B to U+200F from card text again (`EmailPreviewSourceLoader.swift:371`). Ingest derives `chatPreviewText` (`MessageProcessor.swift:879`) and `cleanedSnippet` (827) from the HTML first, and the bubble and list show them first; a reply's echo is multipart/alternative (`MimeBuilder.swift:108`), so it takes the HTML-derived preview (`MessagePersister+Creation.swift:128`) in place of the typed one. The strip was meant for preheader padding (`&zwnj;&nbsp;`, U+034F U+200C U+00A0).

**The change.**

1. Add `ZeroWidthJoinerPolicy` (`Services/TextProcessing/`), pure and linear: drop U+200B and U+FEFF; keep U+200C or U+200D only where the last kept scalar (looking past variation selectors) and the next scalar are both visible non-ASCII (above 0x7F, not `isWhitespace`, not `isDefaultIgnorableCodePoint`); return text holding none of the four unchanged. Expose the joiner test for callers with their own loop. Not a grapheme-cluster test: a Persian ZWNJ ends the cluster before it exactly as a stray ZWJ after a Latin letter does (measured).
2. `EmailDOMTextExtractor.stripZeroWidth` calls it (bubble text, `cleanedSnippet`, HTML-only `bodyText`, DOM card text, preserved sign-offs). Rewrite line 161's comment: padding still goes, joiners between visible non-ASCII characters stay.
3. `TextProcessing.normalizePlainTextInput` and `recoverPlainTextFromMalformedHTML` use it in place of their filters, so the three routes agree (and drop U+FEFF, as the DOM route does).
4. `EmailPreviewContentExtractor.normalizePreviewScalars` decides U+200C and U+200D by the helper's test; U+200B, U+200E, U+200F and the other invisibles stay stripped. Without this, cards still split emoji.
5. Bump neither `CacheVersioning.chatPreviewDerivationVersion` nor `richContentVerdictEpoch`; record why in `CacheVersioning` and `mail-content.md`, as the raw-source charset change did. Stored previews stay split until refetched or a bump made for another reason (none in this plan). Extracted text reaches the classifier only through preserved sign-offs (`EmailDOMQuoteRemover+Signatures.swift:76`), so a verdict moves only at a threshold's exact margin, and `MessageBubbleLoader.loadContent` recomputes one a load disagrees with.

**Rules it must keep.**

- Text derivation stays linear (`docs/contracts/mail-content.md`).

- Both bump rules (`CacheVersioning.swift`, CLAUDE.md): kept by step 5's recorded reasons.

- Load-bearing comments (CLAUDE.md): line 161's reason stays.

- Cleaning regressions go into the golden corpus (CLAUDE.md).

- `HTMLMeaningfulContentChecker` answers the same; preheader padding still strips.

**Tests.**

- `EmailDocumentTests`: `testPlainText_emojiZWJSequences_keepsJoiners` (raw, `&#8205;`, `&zwj;`) and `testPlainText_persianWordWithZWNJ_keepsJoiner`, Revert-check: `EmailDOMTextExtractor.stripZeroWidth`; `testPlainText_joinerPadding_dropsJoiners` (a div of 40 `&zwnj;&nbsp;` before `<div>Body</div>` gives "Body"; `<p><span>&zwnj;</span>Hi</p>` gives "Hi"), Revert-check: the helper's visible-neighbour test.

- `ChatBubbleTextProcessorTests`: `testExtractPlainText_tagFreeAndMalformedInputWithZWJEmoji_keepsJoiner`, with raw U+200D (those routes map `&zwj;` to nothing first), Revert-check: each route's helper call.

- Golden corpus: `htmlToBubbleTextCases` and `cleanedSnippetCases` entries (Apple Mail HTML with a ZWJ emoji; a Persian ZWNJ word) for `GoldenCorpusReplayTests`, Revert-check: the helper.

- `MessageProcessorTests`: `testProcessGmailMessage_ownReplyWithZWJEmoji_keepsJoinerInPreviewAndSnippet` (a `MimeBuilder.buildReply` reply), Revert-check: `EmailDOMTextExtractor.stripZeroWidth`.

- `NewsletterPreviewBuilderTests`: `testBuildPreview_cardTextWithZWJEmoji_keepsJoiner`, Revert-check: `EmailPreviewContentExtractor.normalizePreviewScalars`; its U+034F U+200C U+00A0 padding case still passes.

- The pins `testPlainText_stripsZeroWidthCharacters` and `testExtractPlainText_handlesZeroWidthCharacters` stay as they are and pass (measured).

**Measure.** `TextProcessing.extractPlainText(from: "<div>No idea 🤦‍♀️</div>")` gives 1F926 2640 FE0F today (10 Characters, the emoji 2 glyphs in CoreText) and must give 1F926 200D 2640 FE0F (9 Characters, 1 glyph). `EmailDOMTextExtractor.paragraphAwareText` on one parsed document (standalone, -O, best of 5): 38.3 ms on 487 KB of joiner-free HTML and 39.7 ms on 595 KB with joiners today; 29.7 ms (the unchanged-input shortcut) and 49.0 ms with the probe's version of the rule. Joiner-free mail must not get slower.

**Kevin decides.** Bump `chatPreviewDerivationVersion` so stored received previews are re-derived (a walk of every received row while the app is in use, estimated at 10 to 35 minutes of CPU for a 105k-row mailbox; own replies are never reached), or leave them split until refetched or a later bump? The verifier leans to no bump.

[Evidence for 1.7](performance-review-2026-12-evidence.md#pr-1-7)

<a id="pr-1-8"></a>

### 1.8. A forward lists attached files in its sheet and sends them as attachments

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | forward-5 (confirmed) |

**What goes wrong.** Gmail's composer has been observed to stamp a Content-ID (`<f_…>`) on attached files (a 2024 sample, Webklex/php-imap#475), as some Exchange mail does. Forward such a message: the bubble shows the PDF, but the Forward sheet shows no chip for it, cannot leave it out, and sends it as an inline part. Recipients still get it (by Exchange's documented rule, MS-OXCMAIL 2.2.3.4.1.4.1, an unreferenced PDF shows as an ordinary attachment; Gmail and Apple Mail were not checked), so the misstatement is the sender's; but if the forward's own download of such a file fails, which is rare (offline, a Gmail error, the 200 MB floor), the forward is refused ("… is still being prepared") instead of opening with "1 attachment could not be included", and over 25 MB of them refuses at open instead of offering one to remove. Reproduced with standalone copies of the split and `attachmentPartHeaders` (-O, macOS 27.2, M5 Pro) and read in the code; not run in the app or counted in the owner's mailbox.

**Why.** `ChatViewModel.makeForwardAttachmentPayload` (ChatViewModel.swift:2493-2510) calls any attachment with a non-empty `contentId` inline without reading the HTML, and sync stores every part's Content-ID whatever its disposition (MessageProcessor.swift:1029-1030). Inline rows must have a file and fit 25 MB at open (`buildInlineAttachmentInfos`, OutboundAttachmentContextBuilder.swift:66-81), land in `ComposeAttachmentManager.inlineAttachments`, which the sheet never lists (ComposeView.swift:122-134), and leave as `Content-Disposition: inline` in multipart/related (MimeBuilder+Alternative.swift:151-168). The chat hides such a file only where its HTML references it (AttachmentDisplayFiltering.swift:72-82).

**The change.**

1. `ChatViewModel.makeForwardModeInput` builds the source first and passes `source.originalHTML` to `makeForwardAttachmentPayload`; no second load. The forwarded HTML keeps the original's `cid:` references (MessageFormatBuilder.swift:224-233).
2. New pure `enum ForwardInlineAttachmentPolicy`: only with HTML and an attachment whose `EmailDocument.normalizedContentID(_:)` is non-nil, it scans once with `EmailDocument.referencedContentIDs(in:terminators: .cssAndWhitespace)`, the reader's generous set (FullEmailReaderWebView.swift:820), so a referenced image stays inline; otherwise the set is empty. An attachment is inline only if its normalized Content-ID is in the set.
3. Inline rows go through `buildInlineAttachmentInfos` as today (a referenced image with no file still refuses); the rest through `makeForwardAttachmentSnapshot`: a removable chip, counted in `skippedForwardAttachmentCount` without a file, sent as `Content-Disposition: attachment` with no Content-ID.
4. Leave `ComposeForwardModeContextBuilder`, `ComposeAttachmentManager`, `MimeBuilder`, `ForwardAttachmentDownloadPolicy` and the send path alone. Drafts and recovered forwards re-split by the copies' `contentId`, which `copyAttachmentForForward` leaves nil.

The scan runs on the main actor once per Forward tap, against the reader's off-main direction (web-content-rendering#4), and passes 100 ms only near 2 MB of HTML; with PR 2.12's fast negative in `scanReferencedContentIDs`, HTML with no `cid:` (the Gmail-composer case) scans nearly free. Expected: unreferenced signature-sized images the chat hides (`isLikelySignatureImage`) become chips (sent today, unseen); the literal scanner can miss HTML-encoded references such as `&#99;id:`. Resolve ambiguous references using decoded attribute values from the same source before splitting the files. If preparation cannot confidently classify such a part, preserve its existing inline disposition. Avoid rewriting the forwarded source. PR 1.9 edits the same function; the second to land rebases.

**Rules it must keep.**

- outbound-send.md:11, :13, :25: barrier, outcome matrix, creation route and compose drafts untouched; a copy without a Content-ID meets its echo by name, type and size (MessagePersister+Updates.swift:856-876).

- mail-content.md:13, :15: the forward still downloads first and reads `readableLocalURLValue`; no SwiftSoup parse.

- store-and-schema.md:21: forward copies lose the backup mark, as now.

- mac.md:27: nothing is added to a Forward; the sheet lists the message's own files.

**Tests.**

- `ChatViewModelTests`: `testSetMessageToForward_gmailComposedFileWithUnreferencedContentID_isRegularAttachment` (PDF `f_lrosxhxg0`, no `cid:` in the HTML), `testSetMessageToForward_noStoredHTML_contentIDFileIsRegular`, `testSetMessageToForward_failedDownloadOfUnreferencedContentIDFile_opensDraftNotAlert` (`skippedForwardAttachmentCount` 1). Revert-check: the referenced-Content-ID test in `makeForwardAttachmentPayload`.

- Change `testSetMessageToForward_buildsForwardSnapshotsAtViewModelEdge` and `testSetMessageToForward_rejectsUnreadableInlineAttachmentWithVisibleError`, which rely on unreferenced Content-IDs being inline, so their HTML references them in another case, percent-encoded (`src='CID:Inline%40example.com'`). Revert-check: comparing raw `contentId` strings instead of `EmailDocument.normalizedContentID`.

- New `ForwardInlineAttachmentPolicyTests`: `testInlineContentIDs_cssURLReference_staysInline` (Revert-check: `.attribute` for `.cssAndWhitespace`); unquoted `src`, `srcset`, no HTML and an unreferenced Content-ID; `testInlineContentIDs_entityEncodedReferencedImage_keepsContentIDAndInlineMIME`.

- `ComposeViewModelTests`: the file is in `attachments`, not `inlineAttachments`; `ComposeDraftTests`, `ForwardSendRecoveryTests`, `GmailSendServiceTests` stay green.

**Measure.** The Gmail-composer test: before, the PDF is in `forwardedInlineAttachmentInfos` and `forwardedRegularAttachments` is empty; after, the reverse. The added main-thread scan, by an `AppSignposts` interval around `makeForwardAttachmentPayload` on an iPhone: none without a Content-ID attachment, else about 65 ns per byte of HTML (about 20 ms per 300 KB and 124-139 ms per 2 MB standalone on the M5 Pro, 12.9 ms for 194 KB in the iOS 27.0 simulator probe).

[Evidence for 1.8](performance-review-2026-12-evidence.md#pr-1-8)

<a id="pr-1-9"></a>

### 1.9. Preserve original attachment counts when forwarding and refetching

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | forward-6 (confirmed), forward-3 (partly) |

**What goes wrong.** Gmail attachment download IDs can change between reads. In one reported sample 13 of 13 changed while part ID, filename, type and size stayed stable. A refetch of a stored message (history recovery, the body-damage repair, a replay while a send record exists; before b2d71222, every replay) can therefore add another row for a part without a Content-ID. The chat shows one; Forward downloads, lists and sends every copy, and copies of a big file can pass the 25 MB budget. Its downloads are awaited one at a time, silently for files with no view: an arithmetic model (Wi-Fi inputs from the Mac app's field log, 107 ms median request; cellular estimated) puts three 5 KB files at 0.48 s against 0.27 s together on Wi-Fi, 0.91 s against 0.56 s on cellular. Nothing was measured in the app; most forwards wait on zero or one download.

**Why.** A remote row's id is the attachmentId of the read that stored it (MessageProcessor.swift:1047-1061), and `performExistingMessageUpdate` skips an incoming part only on an equal id or Content-ID, or a `local_inline_` name and type (MessagePersister+Updates.swift:525-541). `attachmentsForForwarding` drops only equal ids (Message+Extensions.swift:508-525), and `setMessageToForward` awaits each download in turn (ChatViewModel.swift:990-999) though `AttachmentDownloadSlots` runs two.

**The change.**

1. In `MessagePersister.performExistingMessageUpdate`, pool the stored rows that are not `local_`, have no Content-ID and whose id no incoming part has. An incoming part with no Content-ID or `inlineData` that passes the existing checks consumes one pooled row of equal `normalizedAttachmentFilename`, MIME type and `byteSize` instead of `createAttachment`, which runs only for the surplus. Keep an already-downloaded file. For a missing file use a current, unambiguously associated token, or recover it from the current source part if an older download token fails. Test both cases. The existing model does not persist partId.
2. For legacy rows, compare against the original message's authoritative MIME part list when already available from preparation or recovery. Use part identity and multiplicity to omit only proven surplus copies from the forward. A MIME message can deliberately attach the same bytes under the same name twice. A name/type/size or byte match alone cannot identify a duplicate. Where the original parts cannot be recovered or mapped unambiguously, preserve all candidate files as removable chips. Keep known parts in their source order. The photo echo change in 2.9 uses that same rule.
3. Replace the loop at 990-999: start `recoverBodyForForwarding` and one unstructured `Task` per missing file at once, each resolved through `liveAttachment(with:)` as it starts, and await them all. No task group: its cancellation would reach downloads a bubble waits for. The downloader's two slots and per-key joins bound it. A replaced forward's started downloads finish as asked ones.

**Rules it must keep.** mail-content.md:7 (the update path only adds attachment rows), :13 (two slots, `asked` first, no preemption; `readableLocalURLValue`) and :15 (download before the draft, open only if nothing covers the chat); sync.md's label diff before the body write; account-boundary.md (downloads stay `AttachmentDownloader` operations teardown drains).

**Tests.** `MessagePersisterUpdateTests`: `testUpdateExistingMessage_refetchedPartUnderNewAttachmentID_addsNoRow` and `testUpdateExistingMessage_refetchOfTwoEqualMetadataParts_keepsTwoRows`, Revert-check: the pooled match before `createAttachment`; `testUpdateExistingMessage_moreEqualPartsThanStoredRows_addsTheSurplus`, Revert-check: consuming the match. `ForwardAttachmentSelectionTests` should forward one part when two stored rows map to one source part, both parts when the source contains two intentionally byte-identical parts, and every ambiguous candidate when the source list is unavailable. Include equal metadata with different bytes and verify ordered MIME parts as well as the chip count. Reverting the source multiplicity check must fail the one-source/two-rows fixture. `ChatViewModelTests`: `testSetMessageToForward_missingFiles_areAllAskedForAtOnce` (parked continuations), Revert-check: the serial loop. Existing forward and reconcile tests stay green.

**Measure.** With at least two missing files, two transfers can run concurrently (the downloader's limit). Across refetches of a synthetic message with a single PDF and rotated attachment IDs, require one stored and forwarded part. If the source contains two identical parts, require two. Time forward-to-sheet on three small missing files. The model estimated 0.48 s serial and 0.27 s overlapping on Wi-Fi. Verify token behavior using synthetic mail, including a future download after token rotation.

**Depends on.** Nothing first. 1.8 changes the same split in `makeForwardAttachmentPayload`; whichever lands second rebases.

**Kevin decides.** Show "Preparing forward…" after about 0.5 s of waiting (new UI, a published flag, an accessibility label), or keep hidden files' wait silent (about 0.3 to 0.6 s for three small ones after this change)? The verifier leaves it out unless asked.

**Left out.** forward-3's claims that drawn files wait silently (they show spinners) and that a forward dropped under a sheet or Quick Look is a defect (mail-content.md:15 requires it).

[Evidence for 1.9](performance-review-2026-12-evidence.md#pr-1-9)

<a id="pr-1-10"></a>

### 1.10. Mail taken out of Spam or Trash in Gmail is fetched

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | sync-persist-7 (corrected) |

**What goes wrong.** The current sync can silently miss mail moved out of Spam or Trash when Gmail reports only label changes. In the simulated steady-state history pattern it falls outside the independent missed-message scan once it is older than 300 to 355 s at the 60 s cadence (iOS, the Mac in front), or 315 to 590 s at the 5-minute cadence of a Mac not in front. A stored message trashed in Gmail and then restored or Undone can remain absent until a re-list covering its date unless under about 4 minutes old, and even at 4 minutes when trash and Undo fall in one history slice; a chat reported as spam in the app, which has no Not spam, cannot come back through Gmail's Not spam. These ages come from the second verifier's standalone simulation, which copies the window code verbatim; nothing was measured in the app or against Gmail. A re-list through Reset Mailbox or recovery can restore an older message if it covers the date. The frequency of this history pattern was not measured.

**Why.** `HistoryProcessor.extractNewMessageIds` skips mail that arrives in Spam, Trash or Drafts (HistoryProcessor.swift:65-75). The later Not spam or untrash comes, by the API reference, only as `labelsRemoved`/`labelsAdded`, which `LabelOperationProcessor.process` skips when the message has no row (LabelOperationProcessor.swift:99-105); a stored row was already deleted by the excluded-label add (117-123). The missed-message check, the only other path that adds rows, lists after the last sync less 300 s, outside Spam and Trash (SyncReconciliation.swift:156-163, SyncTimeCalculator.swift:140-153), and label reconciliation stores none (SyncReconciliation.swift:1046-1050). Within one slice, `findMissingMessages`' dictionary fetch (SyncReconciliation.swift:751-772) reads the label phase's pending delete as a stored row (probed), since an excluded-label add turns off the intermediate saves (IncrementalSyncOrchestrator.swift:1570-1590).

**The change.**

1. `LabelOperationProcessor.process`: where a `.remove` item's labels include one of `MessagePersister.excludedMailboxLabelIDs` and the function's own managed-object fetch (67-73) has no row, return the ID as a restore candidate beside the conversation IDs, in history order, each once. Decide it there, where pending deletes are left out (probed), never through `findMissingMessages`. Optional: drop a candidate that a later record deletes or puts back in Spam, Trash or Drafts, or that its own record's `labelsAdded` puts there (additions run before removals); it saves the GET for spam moved to Trash, and PR 3.8's deleted-ID set can feed it.
2. Thread the candidates through `processLabelRemovals`, `processLightweightOperations` and `LabelProcessingPhase` (`Output` becomes `[String]`); `IncrementalSyncOrchestrator` passes them in a new `ReconciliationInput` field.
3. `ReconciliationPhase.execute` appends them, deduplicated, to `missedIds` without `findMissingMessages`, at most `SyncConfig.maxReconciliationMessages` (500) a run, the rest to `deferMissedMessageFetches`, because one slice can carry up to 5,000 records (the first verifier set no bound); an app refresh defers them all. Failures join `failedMissedIds`, settled after the final save by `settleMissedMessageFetches`. One still excluded is `.excludedMailbox`; a 404 is gone.
4. In the missed fetch's handler (ReconciliationPhase.swift:116-128), apply the check's own cutoff (no listed message is below it): a message dated before `min(mailbox start, last sync)` less 300 s (SyncTimeCalculator.swift:150-153) is recorded `.excluded` in its `MessagePersistenceReport`, not saved. The first verifier had no floor, believing only mail within 30 days of a sign-in could be rescued; Gmail purges Spam and Trash 30 days after a message entered them, whatever its date, so a bulk Not spam could bring back years-old mail.
5. Leave the excluded-add delete (117-123) as it is: a delete and re-store of one `id` in one save leaves one row (probed), and `DeletedRowFileReclamation` (7-17) keeps the files.
6. One sentence in docs/contracts/sync.md:19.

PR 3.4 edits the same loop in `process`; whichever lands second rebases. PR 1.13 makes `findMissingMessages` count pending inserts, not deletes, so step 1 stands.

**Rules it must keep.** One disposition bucket per attempted ID, and missed-fetch failures never freeze the cursor (docs/contracts/sync.md:9, :19); an app refresh fetches nothing, and the deferred key stays account data cleared in `clearAccountScopedSyncDefaults` (:19); a sign-in brings no earlier mail back (:31); a writer after the flush tracks its conversations, as `saveMessages` does (:33); a quiet run commits nothing (:39). Cancellation and account-scoped errors rethrow, a failed read is never empty, persistence stays chronological (CLAUDE.md sync invariants).

**Tests.** Extend `FakeGmailIncrementalSyncTests`, every message dated an hour back: `makeMessage` dates mail `Date()` (line 368), which the window stores before the fix. HONEST SCOPE: Gmail's record shape is the fake's.

- `testSpamRescuedInGmail_olderThanTheMissedMessageWindow_isStoredByTheNextRun`, `testTrashRestoredInGmail_inALaterSlice_storesTheMessageAgain`. Revert-check: the candidate arm in `LabelOperationProcessor.process`.

- `testTrashAndUndoInOneSlice_storesTheMessageInThatRun`. Revert-check: filtering candidates through `SyncReconciliation.findMissingMessages`.

- `testAppRefresh_defersTheRescuedId_andTheNextFullRunStoresIt`. Revert-check: the `defersMissedMessageFetches` arm for candidates in `ReconciliationPhase.execute`.

- `testRescuedMessageDatedBeforeTheMailboxStart_isNotStored`, `testBulkRescue_fetchesAtMostTheCapInOneRun_andDefersTheRest`, `testRescuedMessageFetchFailure_advancesTheCursor_andTheNextRunStoresIt`. Revert-checks: the floor, the cap, failed candidates kept in `failedMissedIds`.

- `testSpamMovedToTrash_storesNothing`; with the optional drop, zero full GETs (Revert-check: the drop).

- In `HistoryLabelAdditionTests`' style, `testLabelRemoval_excludedLabelOfUnstoredMessage_returnsRestoreCandidate`, and none for a stored row or another label.

**Measure.** The first test: before, zero rows and zero `format=full` GETs for the rescued ID; after, one inbox row and `fetchCount(of:format: "full") == 1`. The second verifier's simulation with the fix stores rescues aged 1 h to 29 days.

**Kevin decides.**

- Store a rescued message dated before the mailbox start? Keep the floor (this plan's default and the second verifier's lean; keeps sync.md:31), or store any age (the first verifier's lean, on the wrong 30-day premise).

- Capture the record types and label directions in a disposable test mailbox after a Not spam and an untrash before building? Both verifiers lean yes: the fix and the fake assume label records with no `messagesAdded`.

[Evidence for 1.10](performance-review-2026-12-evidence.md#pr-1-10)

<a id="pr-1-11"></a>

### 1.11. The full email shows when its first screen is ready, and a tap on the cover opens no link

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | full-email-2 (corrected), full-email-10 (corrected) |

**What goes wrong.** The first open of an email whose card is an HTML snapshot shows an upscaled picture of the card, with no progress indicator, until the slowest image, font or pixel anywhere in the email has loaded or failed. In a standalone macOS 27.2 program with the production gate copied, the first screen at commit+300 ms was byte-identical to what the gate revealed 2.8 s later (one 3 s image below the fold), and an image host that never answered held the cover for the whole 336 s run. Real mail is estimated at 0.3-1.5 s extra on Wi-Fi, not measured. In the same program a click on the picture reached the hidden page as `.linkActivated`, which production opens in the browser. iOS was not measured.

**Why.** On a live load the cover (`FullEmailReaderView.swift:116-120`) leaves only through `completePaintGate` (`FullEmailReaderWebView.swift:736-752`), whose snapshot confirmation only didFinish starts (600-608); `didCommit` is a no-op (610-614), and the session's 5 s timeout bounds source preparation only. The no-op's reason holds while text is invisible: with a remote `@font-face` loading, a snapshot at commit+300 ms had no text pixels, so a fixed deadline would reveal blank text. Under the cover's `.allowsHitTesting(false)` (:119), `decidePolicyFor` opens every public `.linkActivated` (583-597).

**The change.**

1. `FullEmailReaderWebView.Coordinator.init` takes, defaulted like `paintConfirmer`, a scheduler, a readiness prober (one `evaluateJavaScript`) and the link opener (`ExternalURLOpener.open`, used at :595).
2. Ready: `document.readyState` is not `'loading'`, `document.fonts.status` is `'loaded'`, and no `<img>` whose box meets the viewport, zero height included, is `!complete`. Not `HTMLPreviewSnapshotImageOutcomeScript`'s filter, which this PR's verifier proposed: its 2×2 floor misses an unsized image still loading (measured in 2.4's review). Read `images` and `fonts` through `Document.prototype` getters (a sender's `<img name="images">` clobbers `document.images`); an error is not ready. CSS backgrounds are not counted: measure what they show.
3. `webView(_:didCommit:)` of a live load captures `paintConfirmationGeneration` and checks about every 150 ms; ready calls `confirmPaintIfNeeded(in:)`. Checks stop at didFinish, the reveal, invalidation, a `needsReload` deferral or a moved generation. Rewrite 610-614's comment, keeping its reason.
4. Cap at commit + 3 s (WebKit's web-font block period), same guard: confirm whatever the prober says (Kevin decides).
5. `webView(_:didFinish:)` resets `paintConfirmationAttemptCount`, so a failed early attempt leaves both post-finish attempts (705, 717-728).
6. A pure `FullEmailReaderCoverPolicy` decides the cover's `if` (:116) and a new `suppressesLinkActivation`, a plain `var` defaulting to false (not `private`: CI's Swift 6.3 rule) passed through `HTMLMessageView` and `HTMLWebView` to `FullEmailReaderWebView`. `decidePolicyFor` cancels `.linkActivated` while it is true, before the shared pure `navigationDecision`. Never key it off `hasConfirmedPaintForCurrentLoad`: false in every live load, it would drop taps on uncovered pages. Scrolls still pass through.

**Rules it must keep.**

- `docs/contracts/mail-content.md`, WebContent termination: both branches bump the paint generation (676, 679), so checks and cap compare the commit's, or a dead document is uncovered.

- `mail-content.md:23`, image consent: the check only reads; what loads, the CSP and `allowsContentJavaScript = false` stay.

- PR 564: `completePaintGate`'s `needsReload` guard (740-747) stays.

- Hand-over keeps `!isLoading` (448-453).

- Signposts carry nothing of the mailbox (`AppSignposts`).

**Tests.** Revert-checks in parentheses. `FullEmailReaderWebViewTests` (iOS), fakes beside `DeferredPaintConfirmer`: `testLiveLoadCommit_firstScreenReady_revealsBeforeFinish` (the arming in `didCommit`); `testLiveLoadCommit_firstScreenNotReady_keepsTheCover` (the prober's answer); `testReadinessCheck_afterWebContentTermination_revealsNothing` (the generation compare); `testCoverCap_withoutFinish_revealsOnce` (the cap); `testPaintConfirmation_failedBeforeFinish_keepsBothPostFinishAttempts` (the reset); `testLinkActivation_underTheCover_opensNothing` (the flag's check); `testLinkActivation_uncoveredLiveLoad_opensExternally` (fails if keyed off paint confirmation). Rewrite `testLiveLoadCommitDoesNotStartPaintConfirmationBeforeFinish`: a commit only arms. `FullEmailReaderHandOverTests`: `testEarlyReveal_closedBeforeFinish_isNotHandedOver` (`!isLoading`). A `FullEmailReaderCoverPolicy` test (its `webViewPainted` term). Hosted WebKit through `HTMLDisplayWrapper`, a handler holding responses: text alone and an image below the viewport are ready; a first-screen `cid:` image, an unsized one (no floor), a font (the fonts term) and `<img name="images">` beside a held image (the getter) are not.

**Measure.** Rerun the first-screen WebKit timing fixture with the check and cap. Today the 3 s-image page reveals 3,150 ms after commit, and the stalled page had not revealed after 336 s. Worked: within 300 ms, first screen byte-identical; the font page waits for its font; the stalled page reveals at 3 s and a click on its cover opens nothing. In the app: an `AppSignposts` interval from `loadContent` to `completePaintGate` on an image-heavy snapshot email under Network Link Conditioner, on the iOS simulator, and on the Mac from the installed build once shipped.

**Depends on.** 2.11 first: an inline image downloaded during the first load makes the reader load again and jump to its top, today under the cover; revealed early, a reader whose `cid:` image lies below the first screen sees the jump. Keep 2.11's broken-image probe on didFinish. 2.4, which wants this PR first, needs the same pending-image rule: one function for both scripts.

**Kevin decides.** Should the cover come off 3 s after commit even with a first-screen image still loading, or wait for the first screen (today a stalled host holds it as long as its connection lasts)? The verifier leans to the cap, based on the font fixture. A stalled page may still be incomplete at that deadline.

[Evidence for 1.11](performance-review-2026-12-evidence.md#pr-1-11)

<a id="pr-1-12"></a>

### 1.12. Private Docs, Sheets and Slides cards stop stalling; card images keep their transparency and recover

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| High | M | iOS and Mac | memory-images-2 (corrected), summary-cards-8 (confirmed), memory-images-9 (duplicate), summary-cards-9 (corrected), memory-images-6 (confirmed) |

**What goes wrong.** When an anonymous Docs, Sheets or Slides metadata lookup returns a sign-in page, the card can fetch and parse it again on remount. A standalone M5 Pro benchmark used the provider's request and regexes with Docs' create page as a stand-in. The 950 KB sign-in response arrived in 322 ms and took 6.3–6.8 s to parse. Reopen latency on a private file and on iPhone remains unmeasured. A card image with transparency draws on a white box whenever it next comes from disk, for up to 7 days (iOS after any app switch, the Mac after a relaunch), plainest in dark mode: a standalone macOS probe of the app's decode and JPEG shim read the transparent corner back as 255,255,255 (iOS read from the SDK header, not run). A card image whose first fetch failed for now stays an icon while its card stays on screen, until it reappears 30 s or more later (traced, not measured). A card image within 1,440 px decodes at its first draw, 2.5 to 5.8 ms in a standalone macOS benchmark; macOS 27 already does that off the main thread (avatar-decode verifier), and iOS was not measured.

**Why.** `GoogleDriveSharedFileMetadataProvider.metadata(for:)` caches only a parsed page (`GoogleDriveSharedFileMetadataProvider.swift:49`), `InFlightRequestManager.deduplicated` never reads `failedKeys` (`InFlightRequestManager.swift:38`), and `extractMetaContent`'s content-first pattern (`GoogleDriveSharedFileMetadataProvider.swift:155`) lets `([\s\S]*?)\1` run past its tag to every later quote, super-linear on a page with no `og:title`. `DiskImageCache.save(_:for:compressionQuality:)` always writes `jpegData(0.8)`, flattening alpha onto white (`DiskImageCache.swift:145`). Card images ask once per appearance, and `ImageRequestManager` refuses a transient failure for 30 s, then fetches only when asked (`ImageRequestManager.swift:50`). `ImageDownsampler.decode` returns a lazy `PlatformImage(data:)` within the cap (`ImageDownsampler.swift:59`), and the JPEG save decodes it again, 6 to 16 ms, on the actor `EnhancedImageCache.get` waits on (`EnhancedImageCache.swift:49`).

**The change.** Each step has its own Revert-checked test; split step 4 off if the PR grows.

1. `extractMetaContent` bounds the value by its own quote in both patterns, `(["'])((?:(?!\1)[\s\S])*?)\1`, group numbers unchanged. `fetchMetadata` says why it found nothing, and the provider remembers a nil per request URL (`link.url.absoluteString`) on an injected `now:` clock, answering `fallbackMetadata(for:)` with no request meanwhile: a blocked page or a 4xx for 10 minutes, anything else for 30 s, in a map bounded like `ImageRequestManager.transientFailures`. `AuthSession.clearMailDerivedCaches` forgets it and `cachedMetadata` beside `EnhancedImageCache.clearAll()`. Ride along: `GoogleDriveSharedFileCardView.loadMetadata` clears `isLoadingMetadata` when cancelled (line 47); today line 38's early return then keeps the skeleton for the row's life.
2. `DiskImageCache.save(_:for:compressionQuality:)` writes `pngData()` where `alphaInfo` has alpha (as `ImageBackdropPolicy.mayHaveTransparency` reads it) and the capped bitmap contains a non-opaque pixel. A small sample can prove transparency quickly. Before using JPEG for an alpha-capable bitmap, confirm that every pixel is opaque, or keep PNG if the format prevents a reliable inspection. Opaque RGBA photos can then use the smaller JPEG. Measure the full alpha check alongside encode time. Keep the filename, the `.cache` name (`getImage` sniffs the format) and the capped image; old entries expire in 7 days.
3. `EmailPreviewCardImageLoader.loadImageReasking(using:sleep:onFirstMiss:)` takes the view's load closure, an injected sleep and a callback where the view drops its spinner: after a nil it sleeps 30, then 60, then 120 s inside the view's task, asking after each, until an image, the third re-ask or cancellation. `NewsletterPreviewHeroImage` and `TransactionalPreviewThumbnail` pass `EmailPreviewCardImageLoader.loadImage(from:)`, `GoogleDriveSharedFilePreview` its `EnhancedImageCache.shared.loadImage(from:)`, so no gate moves.
4. `ImageDownsampler.decode` decodes within-cap images as its over-cap branch does, eagerly, at the source's longer side (`AttachmentCacheActor.decodedThumbnail`'s shape), and `EnhancedImageCache.get` decodes `DiskImageCache.getData(for:)` off the disk actor in a nonisolated static async helper, as `RemoteImageFetcher.decodedImage` does. Orientation is baked in and the Mac sizes in pixels; the cards read only aspect ratios. PR 2.2 wants the same `decode` change: land it once, here.

**Rules it must keep.** `docs/contracts/mail-content.md` (untrusted URLs): Drive fetches stay on `SSRFGuardingURLSession.shared` behind the allowlist and `isPrivateOrReserved`; the Drive memory and the re-ask are times, never reconnect hooks; `ImageRequestManager` alone remembers failed image URLs, by `RemoteImageFailurePolicy`; fetched bytes decode through `ImageDownsampler.decode`, and the disk keeps a re-encode of the capped image, never the sender's bytes. The April 2026 retry after a blocked page (47fe4a05) stays, by interval. `docs/scalability-review.md` item 3: bound the new map. `docs/contracts/account-boundary.md`: `clearMailDerivedCaches` stays best effort.

**Tests.**

- `GoogleDriveSharedFileMetadataProviderTests`: `testParseMetadata_metaContentValueStopsAtItsClosingQuote_returnsTheOgTitle`, a `>` in an earlier meta's content (Revert-check: the quote-bounded value atom in `extractMetaContent`); `testMetadata_blockedPage_isAnsweredFromMemoryWithinTheInterval_andFetchedAfterIt`, 1 request, then 2 past 10 minutes (Revert-check: the blocked-answer memory). `testMetadata_retriesAfterBlockedPageResponse` moves the clock instead of being removed; the URL key keeps `testMetadata_fetchesNewURLVariantAfterInitialFailureForSameResource` passing.

- `DiskImageCacheTests`: `testSaveImage_transparentCorner_readsBackTransparent` (Revert-check: the alpha branch of `DiskImageCache.save(_:for:compressionQuality:)`); `testSaveImage_opaqueBitmapWithAlphaChannel_isStoredAsJPEG` (Revert-check: the full opacity check). Include one partly transparent pixel outside the sample so a lossy fallback fails the test. CoreGraphics only, so both build for the Mac.

- New `EmailPreviewCardImageLoaderTests`: `testLoadImageReasking_nilThenImage_returnsTheImageAfterOneSleep` (Revert-check: the re-ask loop in `loadImageReasking`), `testLoadImageReasking_alwaysNil_asksOnceThenThreeTimesMore`, `testLoadImageReasking_cancelledDuringSleep_asksNoMore`.

- `ImageDownsamplerTests` (iOS): `testDecode_withinCapImage_isDecodedUpright`, EXIF orientation 6 back as `.up` (Revert-check: the within-cap branch of `ImageDownsampler.decode`).

- HONEST SCOPE: the `isLoadingMetadata` reset has no hosted test.

**Measure.** The parse test on a saved sign-in page: 6,346 ms before, about 9 ms after; two `metadata(for:)` calls answered with it: 2 requests before, 1 after. Corner alpha: 255 before, 0 after. A load that fails once: no second ask before, the image at the first re-ask after. Step 4: Time Profiler in the iOS simulator opening a chat of newsletter cards, the main-thread ImageIO decode under the commit gone; standalone first draw 2.46 to 1.25 ms at 1200x630.

**Left out.** memory-images-9: duplicate of summary-cards-8.

[Evidence for 1.12](performance-review-2026-12-evidence.md#pr-1-12)

<a id="pr-1-13"></a>

### 1.13. Fetch new mail once during wake catch-up

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| High | S | iOS and Mac | sync-persist-2 (corrected), sync-run-3 (corrected) |

**What goes wrong.** On both platforms a run whose history slice holds a destructive record saves nothing until its final save, and the missed-message check before that save fetches the run's own unsaved mail again. In the installed Mac app's field log (11 hours of CFNetwork task summaries, request kinds inferred from response sizes) that is 23 of 90 runs that fetched mail, both catch-ups after sleep among them. Their last requests came 8.4 s and 11.3 s after their first, 5.7 s and 5.4 s after the missed-message list, where a run allowed to flush has already saved: the refetch took 2.5 s and 3.9 s, label reconciliation 2.9 s and 1.5 s. Meanwhile a new sender's row, saved at once, opens an empty chat (read in code, not measured). Each of the log's about 90 duplicate full GETs (1.6 MB) re-ran `processGmailMessage`, 10-471 ms a message in the iOS simulator at -O.

**Why.** `IncrementalSyncOrchestrator.allowsIntermediateContextSaves(for:)` (IncrementalSyncOrchestrator.swift:1570-1590), read from the records alone at :407, refuses every batch save (MessageFetchPhase.swift:52) and the orchestrator's post-label flush (IncrementalSyncOrchestrator.swift:526-536) for any deletion, label-less add or SPAM/TRASH/DRAFT add, even one whose message has no stored row. The one save is then finalize's (IncrementalSyncOrchestrator.swift:642), after `SyncReconciliation.findMissingMessages` (SyncReconciliation.swift:751-772), whose `.dictionaryResultType` fetch never sees unsaved inserts (standalone Core Data probes), so the slice's messages are fetched, prepared and applied again (ReconciliationPhase.swift:111-128), and after label reconciliation, due on its 20-minute TTL alone (IncrementalSyncOrchestrator.swift:548): a list and up to 100 metadata GETs.

**The change.**

1. `SyncReconciliation.findMissingMessages(ids:in:)`: inside the same `perform`, after a successful fetch, add the `id` of each `Message` in `context.insertedObjects` to `existingIds`; both failure branches still answer every ID missing. For its other caller, `deferredMissedMessageIds(in:)`, a deferred ID the run inserted is not fetched, and `settleMissedMessageFetches` forgets it after the save as it does a stored one. This step is also the first change PR 3.11 recommends.
2. **Conditional follow-up after 1.15.** Measure the reduced three-list pass on a non-flushing slice. Only if that pass still materially delays the save, change `IncrementalSyncOrchestrator.performSyncWithinWaitBudget`: when `allowsIntermediateContextSaves` is false, `fetchResult.successfulCount > 0` and the label pass is due, skip it (`.notRequested`, so no `lastReconciliationTime` is written and it stays due), unless the previous run deferred it. Keep that in a private Bool on the orchestrator: set by a run that defers, cleared by a run with deferrable work that does not, untouched by an app refresh, reset in `SyncEngine.resetStorageStateForAccountTransition()`. Leave the repair plan (IncrementalSyncOrchestrator.swift:577-584) alone.
3. Classify each refusing slice by what sync-persist-2's narrowing would do: refuse (a destructive record names a stored ID, or a SPAM/TRASH/DRAFT add one in `historyResult.newMessageIds`), release, or unknown (failed read), from one `MessagePredicates.ids` dictionary fetch at IncrementalSyncOrchestrator.swift:407, made only when the flag is false. Release builds drop `Log.info` (LoggerConfiguration.swift:41-48), so record the class as an `AppSignposts` event (added beside `begin`/`end`) named by a literal, not the info line the verifier asked for; this review read the installed app's `SyncRun` signposts the same way. Build the narrowing only if "release" proves common; it reworks `makeDeletionOnlySlice` (IncrementalSyncCursorTests.swift:1283) and its copies to delete a seeded row.

**Rules it must keep.**

- CLAUDE.md: only the orchestrator's save points save the sync context (none added or moved, the flush still refused); a failed read is never "absent"; account-scoped state with nothing to drain resets through `resetSyncStorageState`.

- docs/contracts/sync.md: missed IDs settle only after the save; a skipped label pass writes no reconciliation time; each eligible run still plans one repair batch.

- docs/contracts/outbound-send.md: no "Delivery unknown" witness narrowed (its store witness already reads pending rows).

- docs/contracts/logging-and-diagnostics.md: signposts carry no metadata; list the new event there.

**Tests.**

- SyncReconciliationTests: `testCheckForMissedMessages_unsavedRowInTheRunsContext_isNotMissing`, `testDeferredMissedMessageIds_idTheRunInsertedUnsaved_isNotStillMissing`. Revert-check: the `context.insertedObjects` term in `SyncReconciliation.findMissingMessages`.

- FakeGmailIncrementalSyncTests, over `FakeGmailMailbox` (docs/contracts/testing.md): `testNonFlushingSlice_missedMessageCheckFetchesEachNewMessageOnce` (new mail beside a message added and deleted between runs: one format=full GET per new ID; same Revert-check); `testNonFlushingSliceWithMail_leavesADueLabelReconciliationToTheNextRun_once` (no metadata GET and `lastReconciliationTime` unchanged, then the next such run reconciles). Revert-check: the deferral term, then the previous-run term, of `shouldSkipReconciliation` in `performSyncWithinWaitBudget`.

- IncrementalSyncOrchestratorTests: `testSaveHoldClass_deletionOfAnUnstoredUnfetchedMessage_isReleased`, `testSaveHoldClass_trashAddOfAFetchedMessage_stillRefuses`. Revert-check: the classifier's stored and fetched terms.

- Rerun IncrementalSyncCursorTests (single-save device unchanged), HistoryMutationFailureTests, SyncRunCommitTests.

**Measure.** Count full GETs per new ID in a non-flushing slice. The acceptance target is 2 → 1 on fake Gmail. Compare the same metric in a later local CFNetwork sample. At baseline, 23 of 90 mail-fetching runs had the duplicate signature. The two catch-ups spent 2.5 s and 3.9 s on refetches. Time the remaining gap from the missed-message list to the save after 1.15. Only exercise the separate deferral test and maintain its per-account state if the cheaper pass still warrants it. A week of step 3’s signposts gives the share of slices a narrower hold would release.

**Kevin decides.** With that week's data, should a destructive slice (a) stay as this PR leaves it, (b) take sync-persist-2's narrowing, which keeps CLAUDE.md's rule as worded, or (c) always run the post-label flush, safe by the verifier's reading since commit 37b89bfe but a change to that rule and to the "a deletion keeps the run whole" test device, which also lets the missed-message check bring back a recent message a stale TRASH add deleted? Lean: decide on the data; (b) only if "release" is common.

**Left out.** From sync-run-3's original fix: deferring the repair batch (docs/contracts/sync.md plans one per eligible run) and an age cap on the deferral (it would defeat the morning catch-up, whose last pass is hours old).

[Evidence for 1.13](performance-review-2026-12-evidence.md#pr-1-13)

<a id="pr-1-14"></a>

### 1.14. Map transcript rows without scanning their bodies on the main thread

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| High | M | iOS and Mac | lens-main-thread-1, chat-transcript-1, chat-bubbles-5, forward-1 |

**What goes wrong.** An open or history page maps its rows on the main actor. A cold invite check builds and scans the stored text even for an ordinary reply. Warm rows still hash bridged body strings. The user's own forwards are parsed on every mapping. The hosted probe measured about 40–540 ms per 20 cold rows across its fixtures. An independent optimized standalone probe measured 29–88 ms for 20 personal replies and 170–306 ms for 20 newsletters. These numbers measure row mapping. The opening animation adds its own delay.

**The change.** In `Message+Extensions.swift`, evaluate the invite structure and date only on branches that use them. Use length-delimited UTF-16 inputs in the three memo fingerprints and transcript load signature. Memoize the outgoing-forward display result by object ID, content and formatting environment, including year, locale and time zone. Keep shared entity-decoder work in the single text-derivation edit described in 3.2.

Before the initial page, window reload and both history preloads map uncached rows, warm their existing derivations on a background Core Data context at the load's priority. Pass permanent object IDs across contexts, prefetch attachments, check cancellation between rows, and keep the current mapping fallback when warming fails or a row has a temporary ID. Recheck the window and dataset after the await. Read the page again if the dataset changed. A slide still maps only uncached rows. Leave the post-sync validation, count-only and tail-append paths alone. Update `docs/contracts/list-and-transcript.md` and `docs/contracts/mail-content.md` where they describe the initial mapping and cache rules.

**Tests and measurement.** On a SQLite test store, count cold invite computations on the main thread during initial open and previous-page preload. Removing the warm must restore those computations. Test a temporary optimistic row, a superseded preload and a merge during the warm. Add a `ScaleQueryPlanTests` assertion for the new background fetch by object ID. Compare displayed values across invite signal combinations. Re-map an outgoing forward, then change its body and its time zone to verify the memo invalidates. Record both main-thread mapping and end-to-end `ChatInitialLoad` on the same fixtures. A serial background warm can unblock interaction while leaving total open time unchanged.

**Sequencing.** Re-measure the reveal after this PR and before tuning 2.3. The optional From-only prefetch for large groups belongs to phase 4.

**Depends on.** No prerequisite.

[Evidence for 1.14](performance-review-2026-12-evidence.md#pr-1-14)

<a id="pr-1-15"></a>

### 1.15. Verify Gmail labels only for messages whose listings disagree

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | sync-run-1, sync-run-9, recon-account-abort, lens-idle-growth-1/2, store-leads E |

**What goes wrong.** A due reconciliation lists up to 100 recent IDs and fetches metadata on each to compare two flags. In a full pass that costs 101 requests, about 2,005 quota units, and roughly 430 KiB in the observed Mac sample. A pass added about 1.5–2.1 seconds. The field request attribution came from task sizes and timing.

**The change.** Issue three parallel listings in `SyncReconciliation.reconcileLabelStatesWithDiagnostics`. Keep today's 24-hour query and 100-ID base page. Prefix the same query with `in:inbox` and `is:unread` for the two comparison pages, allowing 150 IDs each for arrivals between requests. Project the stored base rows into dictionaries, with flags, timestamps, conversation and an object ID for the eventual write. Keep duplicate resolution and the failure path. Skip fresh local changes and live pending-action targets. Fetch `format=minimal` only for eligible stored rows whose Gmail listings contradict either local flag. Recheck local protections at apply time. Only a direct GET may change a row. A listing error leaves the pass incomplete. A 404 or an undecodable individual answer is terminal for that ID and leaves its row untouched. A failed store read leaves the whole pass incomplete. Preserve completed-only timestamps and retry genuinely transient failures at the existing cadence.

Propagate cancellation and account-scoped failures from the missed-message check and the label pass through the orchestrator's existing rollback path. Stop starting chunks once the error is known. Ordinary transient failures retain their current handling. Update the shared recovery-repair helper's documented response format. Keep the current TTL, app-refresh skip and rate-limit policy. The early suggestion of a separate attempt stamp and a slower background cadence loses its value once a clean pass costs three lists.

**Tests and measurement.** In `SyncReconciliationTests` and the fake Gmail integration, assert three lists and zero GETs with 30 matching stored rows, then one minimal GET with one disagreement. Omit an ID from one listing and return the local value on its GET. The row must stay unchanged. Check pending-action races, duplicates, failed lists, undecodable responses, an unstored ID and account failure before a second chunk. Removing nomination must restore the per-ID GETs. Estimate for a full, drift-free pass is 101 → 3 requests and 2,005 → 15 units. Compare field signposts and bytes after rollout. Gmail search indexing can delay discovery of drift by another pass.

**Sequencing.** Re-evaluate the costly-pass deferral in 1.13 after this change. Price later pacing against the smaller pass in 3.11.

**Depends on.** No prerequisite.

[Evidence for 1.15](performance-review-2026-12-evidence.md#pr-1-15)

<a id="pr-1-16"></a>

### 1.16. Retire interrupted send uploads at the account boundary

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Low | S | iOS and Mac | upload-file-signout |

**What goes wrong.** Killing the app during a send can leave the outgoing message and its attachments in `tmp/OutboundSendUploads`. Signing out leaves it there. The writer checks for old files only on the next send. In a standalone reproduction, a 15 MiB synthetic upload survived a send 30 minutes later and disappeared on a send 61 minutes later. The account-transition omission was verified in source. No cross-account display was observed.

**The change.** Pass the production upload directory into the existing throwing retirement loop behind the Mac sandbox guard in `AuthSession` (lines 1052–1103). Add the same URL to `RetiredAccountDirectory.accountDirectories()` so fresh-install cleanup retires it and the ordinary launch sweep recognizes its tombstones. Include its live files in the accountless-store check, covering an upgrade with a leftover upload as its only mailbox file. Use temporary roots in tests.

**Rules it must keep.** Close send admission and drain registered sends before renaming. The next account may create its own live directory immediately. Background cleanup touches only the retired name and retries on a later launch. Preserve the first-error handling and durable cleanup marker. Each send retains ownership of normal cleanup and the transmission barrier.

**Tests and measurement.** Extend the real-files sign-out case in `AuthSessionTests` with a synthetic upload younger than an hour. Hold tombstone deletion, complete the reset and check that the old live file is gone. Create a new-account upload and finish the old sweep. The new upload must survive. Exercise fresh-install retirement and an otherwise empty store with one legacy orphan. Remove each registration separately to establish that its test fails. The seeded old account has one live upload after sign-out today and should have zero. Keep the age and normal-removal tests in `GmailMultipartSendUploadTests`.

**Depends on.** Independent of the transport and MIME memory changes.

[Evidence for 1.16](performance-review-2026-12-evidence.md#pr-1-16)


## Phase 2 · User-facing latency

User-facing waits in chats, cards, the full reader, compose, photo loading and post-send sync.

<a id="pr-2-1"></a>

### 2.1. Transcript rows mount in their final form

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | chat-bubbles-2 (corrected), forward-2 (confirmed), chat-bubbles-7 (corrected), chat-bubbles-3 (duplicate) |

**What goes wrong.** Three parts of an incoming row arrive after its first layout and change its height; a chat open hides this under its cover, so it shows on rows that mount after the reveal, mostly while scrolling back. In group and list chats the sender's name line arrives with the Contacts lookup and adds 17.0 pt, 2.7-10 ms after the first layout and 22-25 ms under load, when 9-18 of 18-30 rows were drawn nameless for 1-3 frames at 120 Hz (standalone SwiftUI probe, macOS 27.2, -O, on a cache hit; a cold Contacts search is slower); on iOS the avatar ending each run, in every chat, draws "?" first. Every received Fwd:/FW: row, warm or cold, mounts as the "Loading..." pill and grows an estimated 100-160 pt into its card after its load parses the body: 6.8, 22.4 and 38.7 ms a parse at 2, 10 and 30 KB, twice where both texts hold the block (standalone benchmark, macOS -O). A row's first mount in a process (on iOS, every relaunch) draws "invite.ics", an invite's subject and Content-ID images that its HTML analysis then hides, so an invite shrinks an estimated 105-125 pt (read, not measured), and each such view starts a download the settled row never asks for. On the Mac each is a row changing height after it mounts; below iOS 18, growth inside the hidden pass holds the reveal.

**Why.** Nothing feeds `prefetchedSenderName` (ChatMessagesView.swift:407-427), and `MessageBubbleViewModel` publishes `senderName` only after an actor hop to `ContactsResolver`, even on a cache hit (MessageBubbleViewModel.swift:120-125); until then the name line draws nothing and the avatar "?" (MessageBubble.swift:416-437). A received forward stays on the pill until its load publishes (MessageDisplayPolicy.swift:262-263, MessageBubble.swift:91), because only own forwards carry a summary on the row (Message+Extensions.swift:604-611), and each mount's load re-parses (MessageBubbleLoader.swift:75). The analysis seed comes only from a 512-entry memory cache that the bubble's own load fills (MessageBubbleLoader+HTMLAnalysis.swift:5-21), so a first mount filters with `.placeholder`, which hides none of the Content-ID images, .ics files (AttachmentDisplayFiltering.swift:49-91) or subject (MessageBubble.swift:442-449) that the real analysis hides in `apply` (MessageBubbleViewModel.swift:159-168).

**The change.** Three independent parts, no model change.

1. Sender line (chat-bubbles-2). `ChatMessageRowModelMapper.map` carries on `ChatMessageRowModel`, for an incoming row with a `senderInfoEmail`, the name `PersonDisplayNameResolver.senderDisplayName` ranks from that address, the header `senderName` and `senderInfoDisplayName`, with `contactDisplayName: nil`. `ChatMessagesView` passes it as `prefetchedSenderName`, which stays.
2. `MessageBubble.init` hands it to a new `MessageBubbleViewModel.init(initialSenderName:)`, which sets `senderName` beside the `htmlAnalysis` seed: the parameter alone is read only in the `.task`'s fresh-load reset (MessageBubbleViewModel.swift:111), after the first layout. The reset keeps it until `applySender` puts the live ranking in place, so a differing Contacts name changes text, not height, and the avatar starts with initials. Add no memo of the live answer: it would be an account-boundary participant.
3. Received forwards (forward-2). Move `MessageBubbleLoader.forwardedDisplayContent(from:)`'s rule (MessageBubbleLoader+ForwardedContent.swift:40-152) into one static function of `isFromMe`, `chatPreviewText`, `bodyText`, `cleanedSnippet` and `snippet`, gated on `isForwardedEmail`. The loader and the row both use it, own forwards included, so a card never changes when its load lands.
4. Memoize it by widening PR 1.14's own-forward memo: keyed on objectID, a fingerprint of the four texts in PR 1.14's UTF-16 hashing and its year, time-zone and locale terms, behind the `isForwardedEmail` gate before any hashing. Fill it off the main actor: in the loader, and in PR 1.14's warm before a page is mapped. For a received forward the mapper only looks the memo up, never parsing on a miss; a miss (a live change, a tail append) keeps the pill. Own forwards keep PR 1.14's handling. `MessageBubble.resolvedForwardedDisplayContent` prefers the load's value, then the row's.
5. Held attachments (chat-bubbles-7). A pure `MessageBubbleAnalysisHoldPolicy`, asked by `MessageBubble.body` while `hasResolvedHTMLAnalysis` is false, holds the Content-ID attachments of an incoming row routed to a card, and a likely invite's calendar files and subject where a new row flag says its stored text builds the invite card: `CalendarInvitePreviewBuilder.canBuildPreview` on stored text (the builder is Google-specific), memoized beside `calendarInviteNote(isLikelyCalendarInvite:)` behind its gate and read in PR 1.14's warm. Text bubbles' signature and quoted images stay as today.
6. A held attachment mounts no view, so no `onAppear` download starts (DocumentAttachmentCard.swift:50-53, ImageAttachmentBubble.swift:98-108); `InlineAttachmentDownloadTrigger` keeps owning queued unknown-size inline images; `attachmentsDrawAnElement` follows the held set, so the prefix moves to the content; an incomplete load never applies, so the hold stays on, as the pill does. Never publish the analysis early instead: its `hasHTMLSource` routes the row (MessageBubble.swift:104).

Part 3's complete fix, the analysis's facts persisted per message (the archive's not-built attachments-storage-disk#3), needs a model version and its own PR.

**Rules it must keep.**

- `list-and-transcript.md` (`MessageBubbleInputs`): the seed and the summary ride the row and `prefetchedSenderName`.

- CLAUDE.md Traps, `mail-content.md:31`: `RenderedMessageCache` stays the only bubble-text memo; the forward memo holds a row field equal to a recompute, and its doc comment says so.

- `mail-content.md`: `knownRichContentVerdict` stays nil for forwards and the summary out of `MessageBubbleLoadSignatureComponents`; attachments download only when asked.

- `people-and-conversations.md`: the seed writes nothing and adds no Person field to `shownSender`. `accessibility.md`: no conditional structure; the speaker already skips "Unknown Sender". `mac.md:15`: served.

**Tests.**

- `MessageBubbleViewModelTests`: `testInit_withInitialSenderName_publishesItBeforeAnyLoad` (Revert-check: the `senderName` assignment in `MessageBubbleViewModel.init`); `testLoadIfNeeded_freshLoadWhileLookupPending_keepsTheSeed` (Revert-check: the reset's `senderName = context.prefetchedSenderName`).

- `ChatMessageRowModelTests`: `testMap_incomingRow_seedsHeaderNameNotAddressShapedStoredName` (Revert-check: the seed in `ChatMessageRowModelMapper.map`); `testMap_receivedForwardMemoMiss_carriesNilWithoutParsing` (Revert-check: the memo lookup); `testMap_googleInviteStoredText_setsInviteCardFlag` (Revert-check: the flag beside `calendarInviteNote`).

- `MessageBubbleLoaderTests`: `testForwardedDisplayContent_receivedAndOwnForwards_matchSharedRule` (Revert-check: the loader's call of the shared function). VirtualScrollState: `testLoadWindow_pageWithReceivedForward_fillsMemoBeforeMapping` (Revert-check: the warm's forward read).

- New `MessageBubbleAnalysisHoldPolicyTests`, default and Mac plans: `testHold_unresolvedIncomingCardRow_holdsContentIDAttachments`, `testHold_resolvedAnalysis_holdsNothing` (Revert-check: the policy's hold term).

- Hosted iOS mounts, gated `MockMessageBubbleLoader`, empty `MessageBubbleHTMLAnalysisCache`: `testGroupRow_senderLookupGated_keepsOneHeight` beside `MessageBubbleSourceRevisionHostedTests`, also on the Mac through `MacOffscreenHost` (Revert-check: `MessageBubble.init` passing the seed); on `MessageRowAccessibilityHostedTests`' harness, `testReceivedForward_memoFilled_firstTreeHasCardNotLoading` (Revert-check: the row term in `resolvedForwardedDisplayContent`) and `testInviteRow_analysisUnresolved_noICSNoSubjectNoDownload` with a counting downloader (Revert-check: the policy call in `MessageBubble.body`).

**Measure.** First layout against settled state in the hosted tests: a gated group row's height, 17 pt apart today, equal after; a received forward's first tree, the pill today, the card after, with a parse counter on the shared function at one or two parses per mount today and none on a warm mount after; an unresolved invite row, about 105-125 pt taller with one .ics download today, equal with none after.

**Depends on.** PR 1.14, for parts 2 and 3: part 2 widens its own-forward memo (forward-1) and keys on its UTF-16 fingerprint (chat-bubbles-5), and its off-main warm fills both new memos before mapping. Part 1 needs nothing. PR 2.3's step that lowers the reveal minimum below 150 ms waits for part 1.

**Left out.** chat-bubbles-3, a duplicate of forward-2: its memo of each row's whole content result would be a second bubble-text memo beside `RenderedMessageCache`, and its mapper parse on a miss would cost the main actor 7-39 ms a parse.

[Evidence for 2.1](performance-review-2026-12-evidence.md#pr-2-1)

<a id="pr-2-2"></a>

### 2.2. Cards mount at their remembered height

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | lens-swiftui-3 (confirmed), summary-cards-4 (duplicate), memory-images-3 (duplicate), summary-cards-7 (confirmed), lens-main-thread-5 (duplicate), coverage-appearance-change (corrected) |

**What goes wrong.** Read from the code, not measured in the app: a card row's first mount in a chat shows a 160-pt placeholder for one to three frames, then the card at its own height; an HTML card goes 160, 180, then its stored 120-320 pt, even with every stage cached. After the reveal the rows below jump by the difference (estimated up to about 180 pt for a newsletter card, -60 to +140 pt for a snapshot). A SwiftUI probe on the Mac showed a `LazyVStack` keeps a realized row's state, so this is once per row per chat mount: the 150 ms reveal wait hides warm swaps at the open, but not cold builds that outlast it, nor cards first realized by scrolling up or a window slide. The warm load's string work alone is 4.3-6.1 ms per 100 KB body (standalone, M5 Pro, -O). On the Mac it breaks the rule that no row changes height after it mounts. A snapshot's JPEG then decodes at its first draw, 1.0-4.4 ms in a standalone CPU draw; on macOS 27 SwiftUI does that off the main thread (PR 2.5's verifier), and iOS is unmeasured.

**Why.** `EmailContentSection.renderedPreview` is `@State`, nil at every mount (EmailContentSection.swift:51), and its `.task` (134) swaps the card in at `finishLoad` (224-232), after the placeholder's frame. `EmailPreviewSnapshotViewModel` starts each mount at 180 pt (EmailPreviewSnapshotView.swift:137), resets to 180 in `loadSnapshot` (237) and publishes the stored height after fourteen awaits and a disk read (281-282). Once revealed, `ChatTranscriptScrollAnchorPolicy.sizeChanges` answers `.top` (59-61).

**The change.**

1. Add `EmailPreviewCardHeightMemo`: heights only, main-actor, about 1,024 entries, keyed by message ID and `MessageBubbleInputs.transcriptWidth`; a participant in `MessageBubbleHTMLAnalysisCache`'s shape with its own token struct, refusing writes while closed or under a stale generation.
2. Close and reopen it in `AuthSession`'s `cleanupHTMLContent` and `reopenHTMLContent` beside `MessageBubbleHTMLAnalysisCache` (AuthSession.swift:498, 518); add its row to `AccountBoundaryParticipantInventoryTests`.
3. Pass `transcriptWidth` from `MessageBubble` through `MessageContentView` to `EmailContentSection`, whose `init` reads the memo once into `@State` (as MiniEmailWebView.swift:40 does) and frames the placeholder at that height, 160 only for a card not laid out before in this process. It records the settled height while it shows a card, under the generation captured at mount.
4. `EmailPreviewSnapshotView` gives its view model the same seed as its first `displayHeight`, and `loadSnapshot`'s reset (235-237) keeps it instead of 180; `revokeAccountWork` still resets to 180 and drops the seed. Loads, snapshot reads and fences are unchanged: a seed shows no content, so a stale one costs today's one change.
5. Amend list-and-transcript.md:33 and EmailContentCard.swift:28-34's comment for a card laid out before; name the memo among the caches the background trim leaves (list-and-transcript.md:17).
6. Own commit, iOS only, and only if Time Profiler shows ImageIO decode under the iOS main thread's commit while scrolling back through snapshot cards: decode the snapshot hit with `AttachmentCacheActor.decodedThumbnail(from:decodeSize: nil)` in a detached task, keeping the `isActive` checks after it, and compare the footprint.

7. In the same height-reset change, carry the generating appearance with `HTMLPreviewPayload` into `EmailPreviewSnapshotView`. Today a switch can issue a snapshot request using the old HTML and the new appearance, clear the image and reset to 180 pt before the correct payload arrives. Keep the settled height for an appearance-only transition. Clear old content when the message, source or account changes. Count native-model rebuilds before sharing a cache entry across appearances. Wrapped HTML and snapshots retain appearance-specific keys.

**Kevin decides.** During an appearance-only transition, keep a same-height placeholder or show the last image until its replacement is ready. Both choices avoid a height jump.

**Rules it must keep.** Participant contract and inventory row (CLAUDE.md, account-boundary.md:9). Heights only: `RenderedMessageCache` stays the only memo of bubble text (mail-content.md:31). Incomplete snapshots stay memory-only (mail-content.md:27). `MessageBubble` stays `Equatable` on `MessageBubbleInputs` alone (list-and-transcript.md). Trim steps remove stored entries only (list-and-transcript.md:17). Card sizes stay fixed points (list-and-transcript.md:33).

**Tests.**

- `EmailPreviewCardHeightMemoTests` (new): `testRecord_generationFromBeforeCloseAndReopen_isRefused`, `testCloseAccountWorkAndClear_withStoredHeights_emptiesTheMemo`, `testRecord_pastTheEntryBound_keepsTheBound`; Revert-check: `EmailPreviewCardHeightMemo.closeAccountWorkAndClear`.

- `EmailContentSectionTests` (NewsletterPreviewBuilderTests.swift:878), hosted: `testFirstLayout_withRememberedHeight_isThatHeightBeforeTheLoadReturns`; Revert-check: the seeded placeholder frame in `EmailContentSection`.

- `EmailPreviewSnapshotCacheTests`: `testLoadSnapshot_seededOverStoredSnapshotOfThatHeight_neverPublishes180`; Revert-check: the seed-keeping reset in `EmailPreviewSnapshotViewModel.loadSnapshot`.

- `AccountBoundaryParticipantInventoryTests`: the memo's row. With step 6, a `repositorySource` pin that the iOS snapshot hit no longer calls `PlatformImage(data:)` (HONEST SCOPE: a forced decode is not observable).

- In a mounted card, hold delivery of the new preview while switching Light/Dark, then release it. Record every renderer key, displayed height and account generation. The goal is zero old-HTML/new-appearance requests and no height reset attributable only to the switch. Repeat with a cold target appearance and a sign-out during the wait.

**Measure.** A hosted XCTest mounts a card row, unmounts it and mounts it again with warm caches, recording `EmailContentSection`'s heights through a `GeometryReader` preference: on the second mount [160, H] for a native card and [160, 180, h] for a snapshot today, [H] and [h] after. Step 6: no ImageIO decode under the iOS main thread's commit in the same Time Profiler run.

**Left out.** summary-cards-4 and memory-images-3 duplicate lens-swiftui-3. summary-cards-4's extra (the plain-text marker check, CanonicalEmailContentLoader.swift:425-439 and two copies, which the row's warm repeats) goes to PR 2.12: a fast negative, since its verifier found a full byte scan answering differently on 3,966 of 50,000 generated inputs, and an early return from a current warm. lens-main-thread-5 duplicates summary-cards-7; its daily file touch costs the user nothing. summary-cards-7's `ImageDownsampler.decode` half is PR 1.12's (memory-images-6). Not built: a render-model seed (Kevin's call on mail-content.md:31, with PR 4's deferred tier) and a decoded snapshot tier (a trim decision). A card never laid out in this process still changes height once.

[Evidence for 2.2](performance-review-2026-12-evidence.md#pr-2-2)

<a id="pr-2-3"></a>

### 2.3. A chat is revealed without a fixed wait

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | lens-swiftui-2 (corrected), chat-transcript-2 (duplicate), chat-transcript-7 (partly), lens-swiftui-1 (duplicate), lens-swiftui-4 (corrected) |

**What goes wrong.** Every Mac chat selection mounts a new chat and runs a full hidden pass (MacMailboxDetail.swift:54), so the column shows a spinner over a blank transcript for about a quarter of a second. In the installed Mac app's signposts (11 opens of 1-9-message chats, 2026-12-04) the load took 64-156 ms, median 72 ms, and the window's publish to `ChatContentReady` 162-206 ms in 10 opens and 366 ms in one; with AppKit's click times from the unified log, click to reveal was 253-377 ms (median about 265 ms) in seven opens and 452 ms in the stacked one. 150 ms of every open is a fixed sleep after the transcript is laid out, and the stacked open slept 150 ms twice. In the iOS 27.0 simulator (-O, probes F, F2, F3) a 60-row chat is laid out about 60 ms after mount and stays hidden 151-154 ms more, one nudge every run; one- and five-row chats stay hidden 159-171 ms after their first rows; physical-device push-to-reveal time was not measured. Separately, SwiftUI refuses the third and later geometry reports of a chat's opening update (the log's per-frame faults, in 7 of 11 field opens, six of them revealed on time): the pass re-reads the geometry, but the tracked scroll offset stays stale (43 pt for 12 frames in a macOS replica), so the first composer growth in an unscrolled long chat plans its shift from it, clamped on the Mac (replica) and unmeasured on iOS 26+, where a short blank strip for about 0.3-0.5 s is possible.

**Why.** `ChatMessagesCoordinator.beginInitialVisibilityConfirmation` sleeps `UIConfig.initialScrollDelay` (0.15 s, Constants.swift:399) before it reads anything (ChatMessagesCoordinator.swift:2522); `.confirmed` completes only after it (2550, 1157-1161), and reports meanwhile only latch growth (1178). A stacked open first waits out the re-probe pacing, 150 ms after a probe or a nudge's 1/60 s return (1341, 1358) for a report the scroll may not draw, then a fresh full confirmation (1200); which probe stacked the field's 366 ms one-row open is not known. The 0.15 s fixed no bug: it became the reveal's stabilization while one `.top` anchor let late layout push the anchor off (e41b1277), and the end pinned while hidden (ChatTranscriptScrollAnchorPolicy.swift:60, a545f6e8) removed that need on iOS 18+ and the Mac, where it now only keeps rows that grow after mount under the cover (MessageDisplayPolicy.swift:177-182). `Tracking.contentOffsetY` is written only by the `onScrollGeometryChange` action (ChatTranscriptOffsetShifter.swift:109-117) and at scroll-phase changes (124), SwiftUI runs an action at most twice per update and records a third value as seen (standalone probe, macOS 27.2.1), and `handleBottomInsetChange` plans from it (ChatMessagesView.swift:864, ChatBottomInsetPolicy.swift:383-385).

**The change.** Three commits; the timing moves in stages (AGENTS.md:136).

Commit 1, the reveal, where the content end is pinned while hidden (iOS 18+ and the Mac):

1. A required `pinsContentEndWhileHidden: Bool` on both `ChatMessagesCoordinator` initializers, no default, which `ChatMessagesSession` sets from the `#available(iOS 18.0, *)` test that applies `ChatTranscriptScrollAnchorPolicy` (ChatMessagesView.swift:1239; true on the Mac). False is today's code: below iOS 18 each confirmation keeps its full 150 ms.
2. `InitialPass.startedAt`, set beside `revealDeadline` in `performInitialScroll` (2441), and a constant of its own, `UIConfig.initialRevealMinimumHiddenTime` = 0.15 s (`initialScrollDelay` keeps its other uses). `beginInitialVisibilityConfirmation` sleeps max(two frames, `startedAt` + minimum - `now()`), two frames being 2 x `postSendLayoutCommitDelay`. Everything after the sleep stays: its guards, the realization check and nudge at the wake (2536), validation through a check-ID bump (2550-2551).
3. After a realization nudge's return (1346), `continueInitialPass`'s task bumps the check ID two frames later instead of sleeping 150 ms (1358). Plain `.bottomAnchor` probes keep 150 ms: a bare `Task.yield` there once burned the budget (0e72d93a). Every pending phase still ends in a check-ID re-read (1364-1365, 2550-2551, 2560-2563), which commit 2 rests on.
4. `ChatView` (ChatView.swift:78) passes an `onInitialReveal` that emits a new `ChatViewPerformanceSignposts` event, `ChatRevealOutcome`, with the conversation ID, the outcome and its nudge count. Amend list-and-transcript.md:29's "the app passes no closure" and ChatMessagesView.swift:113-117's comment.

The first verifier also moved the realization check to a two-frame beat and kept the re-probe pacing; the second's replica found the beat gains nothing at a 150 ms minimum and can issue a second nudge on iOS, the always-on warning (ChatTranscriptRealizationPolicy.swift:88-97), at every open, and left stacked opens at 208-214 ms without step 3, so this plan follows the second.

Commit 2, the stale offset (low priority):

5. In `ChatTranscriptOffsetShifter.ScrollPositionShift`, also assign `tracking.contentOffsetY` in the `onScrollGeometryChange` transform (`geometry.contentOffset.y + geometry.contentInsets.top`, stored, then returned), keeping the action's write, with a comment that the transform sees every value and the action at most two per update.
6. In the reveal watchdog's comment (ChatMessagesCoordinator.swift:2465-2466), replace "Nothing in this repo is known to cause that" with: SwiftUI drops a chat-open update's third and later geometry reports, and the check-ID re-read ending each pending phase covers them. The geometry handler, `ChatScrollGeometry`'s equality and the probe timing stay.

Commit 3, after PRs 2.1 and 2.2:

7. Lower `initialRevealMinimumHiddenTime` to two frames once the installed Mac app's signposts show no `ChatBottomAnchorVisible` re-fire after `ChatContentReady` (2 of 11 opens re-anchored 23-158 ms after the reveal today; after PR 2.2 a card never laid out in this process still grows once). Replica: 35-61 ms after the publish for ordinary windows, 92-96 ms for tall rows, about 115-120 ms off every open.

**Rules it must keep.**

- list-and-transcript.md:21: a reveal needs `isNewestVisibleRowRealized` at the confirmation's wake and at validation; `markRowRealized`/`markRowUnrealized` untouched; a probe without that evidence stays the out-and-back nudge.

- list-and-transcript.md:27: `startedAt` lives in `InitialPass`; `isReadyToShow` is set only by `initialRevealState`'s `didSet`; the resize and text-size follows (:27, :31) get no replayed report.

- list-and-transcript.md:29: every `.ready` reports one outcome; the hosted test stays `.confirmed`; a second nudge stays the warning, so the realization check stays after the sleep.

- Kevin's iOS 17.6 floor (docs/archive/architecture-review-2026-11.md:7030): the `.top` branch keeps its full confirmation.

- `Tracking` never publishes (ChatTranscriptOffsetShifter.swift:35-39) and the transform writes nothing else; under CI's Swift 6.3 (CLAUDE.md Traps) its capture compiles as the action's does.

- logging-and-diagnostics.md: the signpost carries app-made values only.

**Tests.**

- `ChatMessagesCoordinatorTests`, flag on, with a `now` that the scripted `sleep` advances: `testInitialReveal_confirmationAfterAProbe_waitsOnlyTheRestOfTheMinimum` (Revert-check: `InitialPass.startedAt` and the `max` in `beginInitialVisibilityConfirmation`); `testInitialReveal_firstVisibleReport_stillWaitsTheMinimumFromThePassStart` (Revert-check: the minimum term); `testInitialReveal_nudgeReturnWithNoReport_rechecksAfterTwoFrames` (Revert-check: the post-return pacing in `continueInitialPass`); `testInitialReveal_firstReportNudge_thenLateRealization_logsNoSecondNudge`, ending `.confirmed(realizationNudges: 1)` (Revert-check: the realization check after the sleep); `testInitialReveal_nudgeReturnLandingAFrameLate_stillConfirms` (HONEST SCOPE: passes today too; it guards 0e72d93a's budget burn). Flag off: `testInitialReveal_withoutPinnedEnd_keepsTheFullConfirmation` (Revert-check: the `pinsContentEndWhileHidden` branch). Update the sleeps keyed on `initialScrollDelay` at ChatMessagesCoordinatorTests.swift:347-348, 634, 3301, 8619, 8952 and 9028.

- `ChatTranscriptRevealHostedTests`: still `.confirmed`; print mount-to-outcome ms beside the nudge count, no time assertion.

- New `ChatTranscriptOffsetShifterHostedTests`, Mac plan (`MacOffscreenHost`, `makeTestHostWindow()`), default plan too if iOS refuses: `testTrackedOffset_whenSwiftUIRefusesTheOpeningUpdatesThirdOffset_matchesTheScrollView` mounts the real shifter (`request: nil`) on an end-pinned `LazyVStack` of 40-60 mixed-height rows published in one update, requires a test-local transform that saw more values than its action, then asserts `tracking.contentOffsetY` equals the platform scroll view's offset plus its top inset. Revert-check: the transform's assignment in `ScrollPositionShift`. HONEST SCOPE: it needs a runtime that refuses; the precondition keeps it from passing vacuously.

**Measure.** Mac, in the installed app before and after the TestFlight build that carries it: `/usr/bin/log stream --signpost --predicate 'process == "MushMail" AND category == "PointsOfInterest"'` while switching chats, `ChatInitialLoad` end to `ChatContentReady`: 162-206 ms in 10 of 11 opens and 366 ms in one today; after commit 1 about 150-165 ms, a stacked open about 155 ms after a nudge and under about 200 ms after a plain probe (replica and code); after step 7 about 40-60 ms. Also count `ChatBottomAnchorVisible` re-fires after `ChatContentReady` (2 of 11 today) and "ChatView" warnings (none since 2026-11-27; must stay none). iOS: the hosted test's printed time, 208-229 ms today, about the same after commit 1, an estimated 100 ms less after step 7. Offset: tracked minus actual after the 40-row publish, 43 pt before (replica), 0 after.

**Depends on.** Step 7 only: PR 2.1 (the sender line at mount) and PR 2.2 (cards at their remembered height), because today's cover hides their post-mount growth and the field shows such growth escaping a 150 ms cover already. Land PR 1.1 first because it changes the same geometry reporting. Remeasure the mounted reveal after PR 1.14 moves row work off the main actor. Establish the geometry reread in commit 2 against the final timing from commit 1 before lowering the minimum.

**Left out.** chat-transcript-2 duplicates lens-swiftui-2, and its two-frame minimum now would lift the cover before rows stop growing; lens-swiftui-1 duplicates chat-transcript-7. Dropped because the pass re-reads what SwiftUI refuses and no post-reveal loss reproduced: lens-swiftui-1's other parts (`isNewestRowRealized` out of `ChatScrollGeometry`, a deferred probe, a replay task), chat-transcript-7's quiet-beat re-read and lens-swiftui-4's overlay write; also the original 250 ms spinner delay, which changes what users see for no need.

[Evidence for 2.3](performance-review-2026-12-evidence.md#pr-2-3)

<a id="pr-2-4"></a>

### 2.4. Snapshot cards: render cheaper, settle sooner, skip most images they cannot show

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | lens-waits-1 (corrected), summary-cards-3 (corrected), lens-main-thread-3 (duplicate), lens-network-1 (corrected) |

**What goes wrong.** An HTML email no native card claims (unflagged rich mail, forwards) is drawn as a snapshot, rendered cold when first shown and again when shown a week after its capture, after a light/dark switch, or at a mount ten minutes after an incomplete capture. On the Mac each render start blocks the main thread 21-27 ms for a 40-110 KB email, 46 ms at 318 KB and 42-61 ms when two start together (standalone macOS 27.2 benchmark of the production code; iOS not measured); the installed Mac app logs about 22 WebContent launches a day. The 180-pt spinner then stays about 1.1 s even for a page ready in 0.3-0.4 s, a wait rather than a block (standalone macOS probe: 1.04-1.17 s today, 0.31-0.52 s with step 2, same pixels on 11 pages); how many cards reach the 320-pt clamp where step 2 applies is unmeasured, likely most (a 600-px email reaches it at 713 CSS px). The render also fetches every `<img>`, hidden variants and inline `cid:` images from Gmail included: a 24-image, 599 KB newsletter fetched all 24 where 4 are captured, 72% of its bytes outside the capture (standalone macOS probe). The spinner lasts until the slowest image plus 1 s (under 0.1 s extra on fast Wi-Fi, estimated; +0.19 s at 10 Mbps and +1.0 s at 2 Mbps, measured), a stalled image host gives a 5 s spinner, a live web view and a retry, and with two render slots each delay holds the cards queued behind it.

**Why.** `EmailPreviewSnapshotRenderSession.init` builds a new `WKWebViewConfiguration`, `CIDSchemeHandler` and `LayoutAwareWKWebView` per render (EmailPreviewSnapshotRenderer.swift:493-513), and `render()` (:533-539) runs `HTMLPreviewScalingWrapper.wrap`, whose already-injected check is a whole-document Swift case-insensitive search (HTMLPreviewRenderingSupport.swift:46, 65 ns a byte), then `loadHTMLString`, all one main-actor job once the rule list is ready (EmailWebContentNetworkRules.swift:219). `finishAfterLoadSettles` (EmailPreviewSnapshotRenderer.swift:586-604) sleeps 250 ms, measures, sleeps 750 ms, measures again and takes `clampedHeight(max(180, first, second))`, so at 320 pt the second reading is moot. Nothing marks an `<img>` lazy, capture starts only at `didFinish` (:705-709), the load event, and the 5 s timeout (:531, :547-556) and the two FIFO slots (:115, :236-261) are held throughout; web-content-rendering#3 left the sleeps alone because `didFinish` already waits for non-lazy images (architecture-review-2026-11.md:4187).

**The change.** Separate commits in this order; steps 2 to 4 all edit `finishAfterLoadSettles` and `finish` (EmailPreviewSnapshotRenderer.swift:569-644). If step 4 must wait for an iOS measurement, ship steps 1 to 3 without it.

1. **Wrapper prefilter** (summary-cards-3 part A). In `HTMLPreviewScalingWrapper.injectScaleStyles`, test for the marker with `(html as NSString).range(of: "id=\"esc-preview-scale\"", options: [.caseInsensitive, .literal])` and run today's `html.range(of:options: .caseInsensitive)` only on a hit; keep that confirmation, since the NSString search alone finds the marker before a combining mark where today's does not (measured). Output stays byte-identical, so `snapshot-v7` stays; it saves about 6.4 ms per 100 KB per snapshot and live-fallback load.
2. **Settle skip at the clamp** (lens-waits-1). Add a pure `EmailPreviewSnapshotSettlePolicy.needsSecondReading(firstHeight:hasWorkInFlight:)`, true below `HTMLPreviewSizing.maximumPreviewHeight` or with work in flight, whose `///` note says why: the clamp makes the reading moot, but the 750 ms is the only window a sender's own `loading="lazy"` image has, and a 0-height loading image is invisible to the outcome probe (HTMLPreviewRenderingSupport.swift:222-234). After the first reading, and only when it is at the clamp, `finishAfterLoadSettles` evaluates one script that answers true if any `document.images` entry is not `complete` or `document.getAnimations()` holds a running animation (an error answers true); when the policy says no, it skips the 750 ms sleep and the second reading (`secondHeight = firstHeight`), keeping `checkCancellation` and the `didComplete` guard. The 250 ms wait and everything after the readings stay (frame, `layoutIfNeeded`, the outcome probe, `takeSnapshot`). Inject the settle sleep (`Task.sleep` by default) so a test can record it. No version bump: `didFinish` awaited fonts, CSS backgrounds and eager images (measured). Never ship the skip unguarded: it missed an in-capture lazy image answering in 300 ms and, without a height attribute, read that capture complete, which goes to disk for 7 days.
3. **Lazy image loads** (lens-network-1, confidence medium). Its first commit is an iOS hosted measurement that WebKit runs lazy loads in the off-window view (seen only on macOS 27.2.1). If it does:
   - (a) Mark every `<img>` `loading="lazy"` in the session's own copy of the HTML, in one linear UTF-8 pass off the main actor; not in `HTMLPreviewScalingWrapper.wrap` (`MiniEmailWebView` shares it) nor in the payload (its digest keys the cache). Backgrounds and fonts stay eager.
   - (b) After `didFinish` and before the settle, poll every 100 ms until no `<img>` with a box (`getClientRects().length > 0`) whose top lies inside the frame is still not `complete`: no size floor, any scheme. The box test keeps never-loaded `display:none` variants from holding it (4.1 s without it, measured). The 5 s timeout bounds the poll, so a capture region that does not load still fails into the live fallback, and it runs in the settle task `finish()` cancels (EmailPreviewSnapshotRenderer.swift:575-578), so the close still drains.
   - (c) Report such pending images from `HTMLPreviewSnapshotImageOutcomeScript` and make `HTMLPreviewSnapshotImageOutcome.isComplete` false for any: today the 2x2 floor (HTMLPreviewRenderingSupport.swift:223) and `couldLoadAtALaterRender` (:329-333) read a pending 0-px or `cid:` image as complete (measured), which would store a capture missing its top images for 7 days.
   - (d) Give step 2's script the same position rule, plus animations: judged over every image, the deferred images below the capture would stop the skip from ever firing.
   - (e) Bump `previewSnapshotRendererVersion` to `snapshot-v8` (CacheVersioning.swift:65): what the snapshot loads changes.

   If iOS does not run lazy loads, ship instead an eager page captured once the parsed page's boxed images in the frame have loaded, keeping any capture taken before `didFinish` in memory only: it ends the stall case (1.3 s measured) and saves no bytes.
4. **Kept web views** (summary-cards-3 part B). A renderer-owned main-actor `EmailPreviewSnapshotWebViewPool` of at most `maxConcurrentRenders` views, each made once with the rule list attached, content JavaScript off and `makeNonInteractive()`, whose `cid:` handler forwards each scheme task to a per-render `CIDSchemeHandler`, so the message and `unavailableContentIDs` stay per render (CIDSchemeHandler.swift:25). A render checks a view out after the rule-list wait, never before, sets frame (width x 320), delegate, interface style and background as today, and at `finish` runs today's teardown (`stopLoading`, delegate nil, `cidHandler.message = nil`, `loadHTMLString("")`) before checking it in. Drop a view whose WebContent process dies (the session's `webViewWebContentProcessDidTerminate` and an idle delegate implementing it; never warmed again) and one made without the list while the list is `.ready` (`FullEmailWebViewManager.isUsable`'s rule, FullEmailWebViewManager.swift:761). Drop every idle view in the renderer's `closeAccountWorkAndAwait` after the scheduler's drain (a kept view holds the old account's WebContent memory, architecture-review-2026-11.md:4182), on memory pressure and iOS background (the reader pool's sources, FullEmailWebViewManager.swift:147-160) and when a chat disappears (ChatView.swift:257). Measured on the Mac: about 1 ms per start with step 1 in (a sender on another site still gets a new WebContent process, off the main thread), and no pixel differs from a new view's after a dark render.
5. **Optional, failed-render path only** (lens-main-thread-3). Build BaseEmailWebView.swift:146's width estimate inside the `Log.diagnostic` message (an autoclosure, skipped while the area is off), and pass `MiniEmailWebView` the payload's `derivedValues.estimatedLayoutWidth` instead of re-deriving it at each `GeometryReader` evaluation (MiniEmailWebView.swift:47, 3.2 ms per 100 KB).

**Rules it must keep.**

- docs/contracts/mail-content.md, web views: a kept view takes `EmailWebContentNetworkRules`, is checked out only after the bounded, cancellable rule-list wait and never without the list once it is ready; the base stays `documentBaseURL(from:html:)`; every delegate implements `webViewWebContentProcessDidTerminate`; a dead view is never warmed again.

- mail-content.md, snapshots: the outcome probe runs after the last measurement; complete means every image in the capture loaded; `cid:` state stays per render; a blocking of image loads is answered in `isBlockedOnPurpose` (a lazy load WebKit never runs would be one, hence the iOS gate); a change to what a snapshot loads bumps `previewSnapshotRendererVersion` (step 3 only; steps 1, 2 and 4 keep `snapshot-v7`).

- CLAUDE.md, account boundary: closing must drain; the pool empties after the scheduler's drain and holds no work, so the reopen guard is untouched.

- docs/contracts/list-and-transcript.md, background trim: `BackgroundMemoryTrim`'s steps stay as they are; the pool releases on its own source.

- web-content-rendering#3's owner decisions stay: the 5 s timeout and the live fallback with its retry.

**Tests.**

- New `HTMLPreviewScalingWrapperTests` (default and Mac plans): `testWrap_corpusAndMarkerSpellings_matchesFrozenCopyOfTodaysWrap` (golden corpus, `garmentory_lower_prices.html`, the marker exact, upper case, with a long s, with a combining mark). HONEST SCOPE: identity survives a revert of a speed change, so add a 1 MB wrap measure case to `PerformanceRegressionTests`.

- New `EmailPreviewSnapshotSettlePolicyTests` (both plans): `testNeedsSecondReading_atClampNothingInFlight_returnsFalse` (Revert-check: `EmailPreviewSnapshotSettlePolicy.needsSecondReading` returning true), `testNeedsSecondReading_justBelowClamp_returnsTrue`, `testNeedsSecondReading_atClampWorkInFlight_returnsTrue` (Revert-check: `needsSecondReading` reduced to the height test).

- `EmailPreviewSnapshotCompletenessTests` (iOS, real renderer, injected sleep recorded, `LoopbackConnectionRecorder` with a loopback-admitting list from `EmailWebContentNetworkRules(compile:encodedRuleList:)`): `testRender_tallPageNothingInFlight_sleepsOnlyFirstSettle` (Revert-check: the early exit in `finishAfterLoadSettles`), `testRender_shortPage_sleepsBothSettles`, `testSettleProbeScript_pendingSchemeHandlerImage_answersInFlight` and `testSettleProbeScript_dataImage_answersIdle` (Revert-check: the script answering false); `testRender_imagesBelowTheCapture_areNotRequested` (4 in, 20 dimensioned below: about 8 requests at most; also the iOS gate) and `testRender_slowImageBelowTheCapture_doesNotHoldTheRender` (6 s: complete well under 5 s), both Revert-check: the lazy marking; `testRender_slowDimensionlessImageInTheCapture_isWaitedFor` (Revert-check: the wait in `finishAfterLoadSettles`); `testRender_hiddenImageInTheCapture_doesNotHoldTheRender` (Revert-check: the wait's box test). `testRender_brokenPixelOrImageOutsideTheCapture_isComplete` and `testRender_unavailableCIDImage_isIncompleteOnlyInsideTheCapture` now take the early path and must stay green.

- Pure: `testImageOutcome_pendingImage_isIncomplete` (Revert-check: the pending term in `HTMLPreviewSnapshotImageOutcome.isComplete`); `testLazyImageMarker_tagVariants_marksOnlyImgElements` (case, `<img/>`, an existing `loading`, `<imgx>`, a 5 MB input).

- Pool: `EmailPreviewSnapshotCacheTests` `testRenderer_secondRender_reusesItsWebView` (Revert-check: `EmailPreviewSnapshotWebViewPool.checkout`), `testRenderer_keptViewAfterDarkRender_matchesNewViewPixels` (Revert-check: the appearance set at checkout), `testRenderSchedulerClose_pooledViews_areDropped` (Revert-check: the pool's `removeAll` in `closeAccountWorkAndAwait`); `EmailPreviewSnapshotRenderSessionTests` `testRenderSession_webContentTermination_dropsPooledView` (during a render and idle; Revert-check: the pool's discard), `testPool_viewMadeWithoutRules_isNotReusedOnceRulesReady` (Revert-check: the usability check); `EmailWebContentPrivateNetworkLoadTests` `testSnapshot_secondRenderInKeptView_refusesLoopbackListener`; `CIDSchemeHandlerTests` `testForwarder_stop_reachesStartingHandler`, `testForwarder_newRender_startsWithEmptyUnavailableSet`.

**Measure.**

- Render start: an `AppSignposts` interval from session init to `loadHTMLString` (EmailPreviewSnapshotRenderer.swift:425-539), opening a chat with four or more uncached HTML cards on the Mac and in the iOS simulator: 21-27 ms per start and 42-61 ms per pair before (Mac, standalone); worked at about 1 ms per start.

- Settle: time the real renderer in the iOS test host on a 2,000-px page with no lazy image and compare the resulting pixels. The Mac replica's reference is about 1.05–1.17 s before and 0.3–0.5 s after. In the app, the `htmlPreview` diagnostic's `render-success duration=` for `height=320` renders.

- Images: step 3's iOS tests before and after. Worked: the 24-image fixture drops from 24 requests and 599 KB to about 8 and 306 KB, and a 6 s image below the capture ends complete in about 1.4-2.6 s, not at the 5 s timeout (macOS numbers). In the field, `EmailPreviewSnapshotDiagnostics`' durations and timeout counts with `htmlPreview` on.

**Depends on.** 1.11: lazy snapshots stop warming the shared HTTP cache (AuthSession.swift:1171) with an email's lower images, so an opened card's reader fetches them at open, and its cover, which waits for every image until 1.11's first-screen reveal lands, would last longer. 1.11's readiness check also reuses `HTMLPreviewSnapshotImageOutcomeScript`, which step 3c changes.

**Left out.** lens-main-thread-3 is a duplicate of summary-cards-3 (steps 1 and 5). Dropped: summary-cards-3's 150 ms debounce (slows every cold card, unneeded at a 1 ms start) and its finishing of renders after their row leaves (holds both slots for off-screen cards), lens-waits-1's unguarded skip and its store reorder (tens of ms, and it reorders the account-boundary re-check), and lens-network-1's poll of today's outcome script (blind to pending 0-px and `cid:` images).

[Evidence for 2.4](performance-review-2026-12-evidence.md#pr-2-4)

<a id="pr-2-5"></a>

### 2.5. Row and header avatars draw their photo at first mount

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | inbox-2 (corrected), contacts-1 (partly), memory-images-5 (duplicate) |

**What goes wrong.** On the Mac, each chat open with a Contacts-photo participant shows initials in the toolbar avatar before the face, though the photo's bytes are in hand: 41 ms median (4-7 vsyncs at 120 Hz) in a standalone stand-in of the loader and view (macOS 27.2, -O); the real chat open was not measured. In the stand-in a list's first screen showed initials for one frame (about 6 ms), and rows scrolled into view did so in 12-18% of mounts. Nothing stalls: SwiftUI on macOS 27 reads the lazy image's pixels off the main thread, and a new 320 px photo costs the main thread about 0.25 ms. iOS (the same list view, no header avatar) was not measured.

**Why.** `CachedAsyncImage` makes a new `@StateObject` loader at every mount (CachedAsyncImage.swift:84) with `image` and `loadedSource` nil (:18-19), so its first body draws the placeholder (:110, :126), though the row (ConversationRowView.swift:89 → ProfilePhotoResolver.swift:180) and the Mac header (ChatView.swift:305, ChatHeaderPolicy.swift:66-68) hand it the bytes in that body. `.task(id:)` (:129) then runs `load(for:)`, which republishes nils (:42-44) and awaits a detached, lazy `PlatformImage(data:)` (ImageUtilities.swift:24). `.id(conversationID)` (MacMailboxDetail.swift:54) remounts the header at every chat open. A header whose rollup entry is past 300 s has no bytes at mount (PR 1.5's case).

**The change.**

1. `CachedAsyncImageLoader.init` gains `initialSource: CachedAsyncImageSource? = nil`. When its `imageData` makes a `PlatformImage(data:)` (lazy, 0.06 ms on the Mac), the init sets `image`, `loadedSource` and `currentSource`; otherwise nothing, and the mount's task runs as today.
2. `CachedAsyncImage` declares `@StateObject private var loader: CachedAsyncImageLoader`, and its existing `init` assigns `_loader = StateObject(wrappedValue: CachedAsyncImageLoader(initialSource: CachedAsyncImageSource(imageData: imageData, imageURL: imageURL)))`, whose autoclosure runs once per mount (as at MessageBubble.swift:193), with a comment saying why.
3. `load(for:)` is unchanged: its guard (:39) returns at once for a seeded mount; later source changes and URL-only sources keep the async path, and `canPublish`'s superseded-source check (:69-71) stays.
4. Add no cache, and never write `ProfilePhotoResolver`'s cache from a view (its writes are actor-only, ProfilePhotoResolver.swift:36-40); the account fences stay as they are.

**Rules it must keep.** No new cache: no new account-work participant (account-boundary.md), no photo bytes in the rollup (people-and-conversations.md); `ImageDownsampler.decode` is for a sender's images, not Contacts thumbnails (mail-content.md); keep `CachedAsyncImage`'s explicit `init` (Swift 6.3 memberwise-init trap, build-and-ci.md); UIKit tests in `#if os(iOS)`, deadline waits (testing.md).

**Tests.** In `AvatarStackViewTests` (iOS only): `testCachedImageLoader_initialSourceWithImageData_publishesImageWithoutLoading` (PNG bytes; `image` and `loadedSource` set before any await) and `testCachedImageLoader_seededSource_loadDoesNotDecodeAgain` (a counting `decodeImageData` spy stays at 0 after `load(for:)`); Revert-check for both: `CachedAsyncImageLoader.init(initialSource:)`'s seeding. New hosted `CachedAsyncImageHostedTests` in `#if os(iOS)`: `testCachedAsyncImage_mountWithImageData_neverShowsPlaceholder` mounts the view over PNG bytes with a placeholder counting `onAppear` (1 today, 0 after), asserting once a sibling marker has appeared; Revert-check: the `_loader = StateObject(wrappedValue:)` seed in `CachedAsyncImage.init`. `testCachedImageLoaderIgnoresCompletionFromSupersededSource` stays green.

**Measure.** The hosted test's placeholder count per mount: 1 before, 0 after (stand-in: placeholder first in 149 of 149 mounts before, 0 of 149 seeded). In a signed, sandboxed Mac build, a signpost in the placeholder's `onAppear` when the source has bytes, over 20 chat opens with a Contacts-photo participant: 20 before, 0 after. On an iPhone, time a seeded mount's first commit in Instruments and determine which thread decodes. The iOS first-draw behavior has not been measured. Only at 1 ms or more per avatar, add a follow-up cache: a 132 px thumbnail made on `ProfilePhotoResolver`'s actor when an entry is stored, kept in `CachedPhoto`, charged by `estimatedCacheCost`.

**Left out.** contacts-1's bubble half (`BubbleAvatarView` waits for `ContactsResolver.lookup`, MessageBubbleViewModel.swift:113, :156) has another cause: a low follow-up seeds `senderImageData` at `MessageBubbleViewModel.init` from `ProfilePhotoResolver.cachedPhoto(forEmail:capturedIn:)`. memory-images-5 duplicates inbox-2; its autocomplete part goes to PR 2.14. The findings' decoded-image cache is not built: a synchronous draw needs none.

[Evidence for 2.5](performance-review-2026-12-evidence.md#pr-2-5)

<a id="pr-2-6"></a>

### 2.6. Photo grids draw from previews, sharp on a Retina Mac

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | memory-images-1 (corrected), chat-bubbles-1 (duplicate), memory-images-10 (confirmed) |

**What goes wrong.** A multi-photo message's cells show spinners until each full-size original decodes, at the grid's first sight in a process and again after four six-photo grids push it out of the 20-entry cache. A standalone benchmark of the app's decode code (swiftc -O, M5 Pro Mac, synthetic photos) puts six cells at 20-80 ms for JPEG and 150-310 ms for HEIC, the app's own sent iPhone photos, against 3-6 ms from the stored previews, reading 23-94 MB of originals for 1.7 MB of previews. The iPhone decode time is unmeasured. The cells are also soft: on a Retina Mac a 198-pt cell (396 px, a layout probe) draws a decode capped at 400 px on the longer side, so 4:3 photos draw 1.32x upscaled, 16:9 1.76x and screenshots 2.15x; on a 3x iPhone 16:9 draws 1.23x and screenshots 1.5x (decode sizes measured, not seen on a screen).

**Why.** `AttachmentGridItem.loadThumbnail` (AttachmentGridItem.swift:84-92) calls `loadDownsampled`, which decodes the original first at a 200x200-pt target in a `Task.detached` cached in the 20-entry `fullImageCache` (AttachmentThumbnailLoader.swift:225-241, AttachmentCacheActor.swift:343-355); the single-photo bubble reads the preview unless it flattened transparency (ImageAttachmentBubble.swift:126-153). `downsampleImage` fits the longer side to `max(target) x scale` (AttachmentCacheActor.swift:422) where an aspect-fill cell needs a cover.

**The change.**

1. Add a pure `@MainActor` policy beside `ImageAttachmentLayout.previewDecodeSize`, e.g. `AttachmentGridLayout.cellDecodeSize(style:displayScale:)`: a `ThumbnailDecodeSize` for a square of (max(`maxBubbleWidth`, `imageMaxWidth` ?? 0) - 4) / 2, 138 pt for `.standard` and 198 pt for `.mac` (512 px at 3x and 2x). The widest cell, never the current one or the 200-pt target, which at 3x decodes a preview to 854x640 in 10-13 ms, not 683x512 in 4.7 ms.
2. `AttachmentGridItem.loadThumbnail` mirrors the bubble (`.mac` at `PlatformScreen.scale` on the Mac, `.standard` at `\.displayScale` on iOS): with a `readablePreviewURLValue` and `thumbnailFlattensTransparency` false, `load(attachmentId:messageId:previewPath:decodeSize:)`; else `loadDownsampled` with the `readable*Value` paths, the cell as `targetSize` and its decode size as `previewDecodeSize`, so a row with no preview and an oversized PNG/WebP/GIF/AVIF/TIFF keep the original. The `needsRedownloadToDraw` download and the `cancel()` on disappear stay. Accepted: as in the bubble, P3 photos draw from sRGB previews and an oversized transparent HEIC has no card; a Mac cell grows from 0.46 to 1.34 MB.
3. `AttachmentCacheActor.downsampleImage` covers its target, after `isWithinDecodeBudget`: its `kCGImageSourceThumbnailMaxPixelSize` follows `ThumbnailDecodeSize.longerSide(forSourceOf:)`'s rule (target x scale, no 128-px rounding) on the size `ImageProcessor.orientedPixelSize(of:)` reads, never past the source's longer side. The bubble's flattened route passes its image's own shape, so its decode is unchanged.
4. Rewrite `ImageBackdropPolicy`'s header (lines 11-15) and docs/contracts/mail-content.md:17 ("a grid cell's to its cell") for the preview route, adding `AttachmentGridItem` to the views that pass a `ThumbnailDecodeSize`.

**Rules it must keep.** mail-content.md:17: previews decoded to the widest frame, on the Mac at the style's width and `PlatformScreen.scale`; load on appear, cancel on disappear. store-and-schema.md:19: an evicted original draws from its preview. CLAUDE.md Conventions: `readable*Value` paths; downloads only on demand. account-boundary.md: the thumbnail key's generation checks, reused.

**Tests.**

- `AttachmentThumbnailDecodeSizeTests`: `testGridCellDecodeSize_onTheMac_coversTheWidestCellAtTheLargestScale` (198 pt at 2x: 512 px; 683x512 from a 1,600x1,200 preview) and `testGridCellDecodeSize_oniPhone_isTheCellNotTheTwoHundredPointTarget` (138 pt at 3x: 512 px), `@MainActor`, the style passed in so `.mac` runs in the iOS plan; Revert-check: the cell decode-size policy. Add the grid item to the source pin `testPreviewViews_passTheirFrame_andTheCacheForcesTheDecode` (HONEST SCOPE).

- `ImageBackdropPolicyTests`: `testMountedGridItem_photoWithPreview_drawsThePreview`: a red 4,032x3,024 JPEG with a green 1,600x1,200 preview mounts green; Revert-check: `AttachmentGridItem.loadThumbnail`'s preview branch. Give `makeDownloadedAttachment` a MIME type (its PNG rows take the original route); `testMountedGridItem_darkLogo_showsTheLogoOnALightCard` (no preview) stays green.

- `ImageThumbnailDecodeBudgetTests`: `testLoadDownsampledImage_tallScreenshot_coversASquareTarget`: a 1,179x2,556 PNG at 200x200 returns a shorter side of at least 200 x `PlatformScreen.scale`; Revert-check: the cover in `downsampleImage`.

**Measure.** Rerun the optimized six-photo grid benchmark, six cells at once: 12 MP JPEG from 19.6 ms wall and 117 ms CPU to about 3-6 ms and 15 ms, 12 MP HEIC (183 ms) and 48 MP JPEG (80 ms) to about 5 ms; on the Mac a 4:3 decode from 400x300 to 683x512, a screenshot's from 184x400 to 512x1110. In the app, an `AppSignposts` interval from the loader's load to its publish for a six-photo grid sent from the iPhone picker, before and after.

**Left out.** chat-bubbles-1 duplicates memory-images-1; its `fullImageCache` cap raise and `loadDownsampledImage` dedup are dropped, since afterwards only flattened formats use that tier.

[Evidence for 2.6](performance-review-2026-12-evidence.md#pr-2-6)

<a id="pr-2-7"></a>

### 2.7. Photos on screen download first, and inline images finish downloading when scrolled past

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | memory-images-4 (corrected), memory-images-8 (confirmed) |

**What goes wrong.** Scrolling up through a chat of never-downloaded photos faster than two transfers keep up leaves the photos on screen as placeholders while those already scrolled past download first. A model of the two slots (not measured in the app), at 4 photos/s and 1.5 s a transfer, has the 3 on screen done 11.2 s after the stop past 20 photos and 21.2 s past 40; newest first, 3.8 s and 3.2 s. The installed Mac app's CFNetwork log shows 2.57 MB in 195 ms, so no backlog forms on that link; slower links pay it. An inline (`cid:`) image of unknown size scrolled past mid-download also loses its transfer or slot wait, its row's later inline images are not started, and the next visit starts from nothing; nothing on screen is wrong. In a standalone macOS probe a `scrollTo` cancelled every row's `.task` within 3 ms, while `onAppear` + `Task` twins ran on.

**Why.** `AttachmentDownloadSlots.release()` serves the first `asked` wait, else the oldest (`waiters.indices.first`, AttachmentDownloadSlots.swift:93). Photo views ask from `onAppear` at `.shown` and never cancel (ImageAttachmentBubble.swift:104-107, AttachmentGridItem.swift:57-60); one that appears again only joins, since the join branch promotes `.asked` alone (AttachmentDownloader.swift:820-827), and a queued photo ignores taps. The transcript's `LazyVStack` cancels `InlineAttachmentDownloadTrigger`'s `.task(id:)` (InlineAttachmentDownloadTrigger.swift:28) as its row leaves; `awaitDownloadOperation` passes the cancel on (AttachmentDownloader.swift:657-658), leaving the row `.queued` (:1228-1230).

**The change.** Steps 1-3 land with or before step 4, whose surviving loops add off-screen `shown` waits that today's order would serve first.

1. `AttachmentDownloadSlots.release()`: `waiters.firstIndex { $0.priority == .asked } ?? waiters.indices.last`. Update the type's "first come first served within each" doc.
2. Add `AttachmentDownloadSlots.touch(_ ticket: UUID)`: moves a queued `.shown` wait to the end of `waiters`; nothing for a ticket still reserved (its `acquire` appends it last), ended, or `.asked`.
3. In the join branch of `AttachmentDownloader.performAttachmentDownload`, for `.shown`, touch the ticket in `queuedSlotTickets[downloadKey]` in an unawaited `Task`, as the promote does; await nothing before `waitForActiveDownload`. An old `shown` wait is passed over while new views appear, never dropped.
4. `InlineAttachmentDownloadTrigger`: replace `.task(id:)` with `.onAppear` starting the pending IDs and `.onChange(of:)` starting only newly pending ones, the difference a static function on `InlineAttachmentDownloadPolicy` (the list shrinks at each completion; restarting it whole duplicates loops). Start each batch synchronously through the existing `AttachmentAccountWorkRegistry.startOperation` so leaving the screen does not cancel it but an account transition cancels and drains the whole producer. Hold object IDs, re-resolve on the view context, and check the registered generation before each next download. Registering just the individual downloads would leave a gap where an old loop could enqueue its next one after admission reopened.

**Rules it must keep.** mail-content.md:13: `asked` before `shown`, a wait ends with its task's cancellation (`withdraw` unchanged), a slot held around the transfer alone, no cancellation at disappearance, no preemption; add the new order there. mail-content.md:15: downloads on demand only. account-boundary.md: every download stays an `AttachmentDownloader` operation that `cancelAndAwaitAllDownloads` drains. build-and-ci.md (CI's Swift 6.3): build the `Task` in a View method capturing main-actor values, as the grid does.

**Tests.** AttachmentDownloadSlotsTests: `testRelease_servesTheNewestShownWaitFirst_afterEveryAskedOne` (shown A, B, C, then asked D: D, C, B, A; Revert-check: `.last` back to `.first` in `AttachmentDownloadSlots.release`); `testTouch_movesAQueuedShownWaitToTheNewest_andLeavesAnAskedWaitInPlace` (Revert-check, one at a time: the move in `touch`, its `.shown` guard). AttachmentDownloaderTests: `testShownJoin_ofAQueuedDownload_isServedNext` (A then B queued, A shown again: A first; Revert-check: the join branch's touch `Task`). `testAskedJoin_movesAQueuedDownloadAheadOfAnEarlierShownOne` (:1430) and `testAskedJoin_beforeTheOwnerHasQueued_isServedAsAsked` (:1474) queue the asked attachment's wait as the newest `shown` one, so under newest first they pass with their guarded code reverted: queue it first, a plain `shown` wait after, and rerun their Revert-checks. `testRelease_servesAnAskedWaitFirst_andAPromotedOneInItsPlace` still holds; its first Revert-check note becomes "the newest wait is served first". A hosted iOS suite in `#if os(iOS)`, in the default plan, not Mac.xctestplan (the downloader writes into `Attachments`): `InlineAttachmentDownloadTriggerTests.testTrigger_removedMidTransfer_downloadRunsToItsEnd` mounts the trigger with `Dependencies(attachmentDownloader:)` over a gated `MockGmailAPIClient` transfer, unmounts it once the transfer waits at the gate, opens the gate, and asserts `.downloaded` and no cancellation (Revert-check: the `.task(id:)` form of `InlineAttachmentDownloadTrigger.body`); `testNewlyPending_afterOneCompletes_isEmpty` (Revert-check: starting the whole list in `onChange`).

Also pause a two-image batch during its first request, close and reopen admission, then release it. The old batch must never start the second download under the new account. The normal row-disappearance case should finish both.

**Measure.** The slots test's served order: D, A, B, C today; D, C, B, A after. In the verifier's model: past 20 photos, 11.2 s to 3.8 s; scrolling back down to the first photos, 0.0 s to 2.1 s at most (6.6 s and 14.1 s without `touch`). In the app: log ask to transfer start (after `acquire`) on a never-downloaded 20-photo chat scrolled up under Network Link Conditioner's LTE profile; the photos on screen at the stop start next. The trigger test: 1 cancellation and `.queued` before, 0 and `.downloaded` after.

[Evidence for 2.7](performance-review-2026-12-evidence.md#pr-2-7)

<a id="pr-2-8"></a>

### 2.8. One post-send sync per burst of replies

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Low | S | iOS and Mac | reply-send-4 (corrected), actions-maintenance-4 (partly) |

**What goes wrong.** Each chat reply Gmail accepts asks at once for a forced sync to fetch its echo, so replies tapped back to back in one chat, each before Gmail answered the one before, cost a run each: 2, 3 and 5 text replies give 2, 3 and 5 runs where one would do (a model of the sequencer and the sync slot fed field timings, not run in the app). Each extra run adds two requests of about 100 ms (history.list, messages.list), a `.syncCompleted` fan-out and a main-queue reload of the open chat's window: 3.1 ms median at 2,000 messages, 15.5 ms at 20,000 (an earlier hosted probe, iOS 27.0 simulator, VirtualScrollState+TailAppend.swift:19). What shows is reply-send-5 (PR 2.9): between the two runs the earlier reply's echo sorts below the later reply, for about 0.55 s when a text follows a photo and for the whole upload (4 s assumed) when photos follow a text. It is rare: in 14 h of the installed Mac app's field log all 5 sends were single, each answered in 0.50-0.64 s and followed by one 3-request run ending 0.40-0.47 s later; iPhone use was not observed.

**Why.** The worker finishes the reply's turn when Gmail answers (ComposeSendOrchestrator.swift:412), then calls `syncPerformer.performIncrementalSync()` (:473-480) whether or not a later reply of the chat is queued in `OutboundConversationSendSequencer`. `ForegroundSyncCoordinator.performIncrementalSync` (ForegroundSyncCoordinator.swift:158-171) coalesces only into the one slot behind an active run (:231-245), and the later reply's answer comes after the earlier run, about 0.45 s, has ended.

**The change.**

1. `OutboundConversationSendSequencer`: a set of conversations owed a post-send sync, and two main-actor methods reached through `Turn` as `finish()` is. `defersPostSendSync(for:)`, asked once the accepted send's turn has finished: if the conversation still has a queued turn, insert it and answer true, else remove it and answer false. `takesOwedPostSendSync(for:)`: if the conversation is in the set with no queued turn, remove it and answer true.
2. Success path of `ComposeSendOrchestrator.executeInBackground` (:473-480), after the cancelled-task return (:468-471): skip the request where `defersPostSendSync` answers true. A send with no turn (compose, forward) asks as today.
3. After the trailing `finish()` and `backgroundLease.end()` (:560-561), only for a send that went through the catch (Not sent, rollback, Delivery unknown): where `takesOwedPostSendSync` answers true, call `performIncrementalSync()` unless `cancellationRelay.teardownRequested`. A local flag keeps the success path out, or a later reply answered in between would let it take back the mark it just set.
4. `ForegroundSyncCoordinator.performIncrementalSync`, which `checkDelivery()` shares, is unchanged, and the request stays forced.

Meanwhile the earlier reply shows Sent but offers no Reply (`isAwaitingSyncEcho`) until the later send ends; a lost mark costs latency only (the periodic loop or the next start fetches the echo). PR 2.9 keeps the rest of reply-send-5: a periodic sync between the two acceptances, and a reply tapped after the first's decision but before its echo landed. Land this before PR 2.9, and apart from PR 4's reply-send-3, which edits the same success hop (:441-458).

**Rules it must keep.**

- CLAUDE.md, Outbound send: every path `finish()`es its turn and nothing is retransmitted; sync alone replaces the optimistic row, in the echo's save.

- sync.md:39 (cadence): a trigger that wants fresh mail is forced; the loop is untouched.

- ComposeSendOrchestrator.swift:455-457: the optional sync never extends the send's background allowance.

**Tests.** `ComposeSendOrchestratorTests`, shaped like `testExecuteInBackground_sameConversationSecondSendWaitsForFirstToFinish`; `MockComposeSendService` gains a per-body gate before `beforeTransmission` and a per-body preflight error, so the second reply is still queued when the first decides.

- `testExecuteInBackground_overlappingRepliesToOneChat_askOnePostSendSyncAfterTheLast`: `performIncrementalSyncCalls` 0 after the first's task, 1 after the second's. Revert-check: `OutboundConversationSendSequencer.defersPostSendSync(for:)`.

- `testExecuteInBackground_deferredPostSendSync_isAskedWhenTheLastReplyFailsBeforeGmail` and `testExecuteInBackground_deferredPostSendSync_isAskedWhenTheLastReplyIsAmbiguous`: 1 each. Revert-check: the `takesOwedPostSendSync(for:)` call after `finish()`.

- `testExecuteInBackground_laterReplyCancelledBeforeTransmission_asksNoPostSendSync`: 0, then 1 for a later lone reply. Revert-check: the `teardownRequested` test in step 3.

- `testExecuteInBackground_repliesThatDoNotOverlap_eachAskTheirOwnSync`: 2 (HONEST SCOPE: passes today).

- Extend `OutboundMessageCoordinatorTests.testSend_rapidChatRepliesToOneConversationReachGmailInTapOrder`: second reply gated too, one post-send sync. Revert-check: `defersPostSendSync(for:)`.

**Measure.** Two overlapping replies in the first test: `performIncrementalSyncCalls` 2 today, 1 after. Check field CFNetwork counts on an observed overlap. The review found no overlapping sends in its five-send sample. Six requests before (two three-request runs) and four after are estimates for the queued case.

**Left out.** actions-maintenance-4 (one batchModify for queued label actions): at most 2 of 51 requests in 14 h of field use could have been joined, multi-select already queues one row, the iOS drain counts actions (Kevin, 2026-11-30) so a join saves no wakes, and it reworks per-row failure attribution for no visible gain.

[Evidence for 2.8](performance-review-2026-12-evidence.md#pr-2-8)

<a id="pr-2-9"></a>

### 2.9. The open chat stays steady through a send's echo

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | chat-transcript-3 (corrected), reply-send-5 (corrected), reply-send-6 (corrected) |

**What goes wrong.** About 0.3 s after Gmail answers a reply (field log, installed Mac app), sync saves its echo and deletes the optimistic row, and the open chat reloads its latest window on the main thread: two COUNTs and an OFFSET page that read every row of the conversation, then a re-map of up to 300 rows. A standalone Core Data benchmark (M5 Pro Mac, -O, 3 KB bodies) puts that at 2.8-8.4 ms in a 2,000-message chat and 57-67 ms at 20,000; an arrival dated inside the window, a deletion or a re-dating pays it too. A reply tapped before the previous one's echo lands is drawn above it when that echo lands and moves back when its own does: about 0.6 s with text, the whole upload with photos, while the list row shows the earlier reply's preview (a timeline model on the field log's timings; the order is read from code, not reproduced). Each photo just sent is rebuilt at the echo and shows a spinner until its copy decodes: a frame or two for one photo (read, not measured), 150-310 ms for a six-photo HEIC grid on an M5 Pro, whose cells decode originals (2.6's benchmark). The field log has 5 sends in 14 hours, none overlapping.

**Why.** A change with a deletion is never appended (VirtualScrollState+ChangeObservation.swift:93-103), so `reconcileWindowAfterDatasetMutation` calls `loadLatestWindow(forceViewContext: true)` (+Reconciliation.swift:15), which runs `loadPendingMessagePage` on the main-queue view context whether or not anything is unsaved (+WindowLoading.swift:80-81, 630-636); its label-flag terms read each row with its inline `bodyText` (NSManagedObjectContext+Fetch.swift:212-214, 242). A later reply's stamp starts from `ServerClockEstimate`, up to 1 s behind Gmail, and clamps only after the earlier reply's optimistic stamp (OptimisticSendStampPolicy.swift:43-64), while the echo carries Gmail's acceptance time and the transcript sorts by `internalDate`. The echo's attachments are new rows, and SingleAttachmentView.swift:25 and AttachmentGrid.swift:20 key image views by their IDs, so each gets a new `AttachmentThumbnailLoader` whose cache key misses (AttachmentCacheActor.swift:698-705).

**The change.** Three commits; the third only with Kevin's yes.

1. Reload. Add `hasUnsavedMessageChangesInConversation` beside `hasPendingInsertedMessagesInConversation` (VirtualScrollState.swift:594): an inserted, updated or deleted `Message` of the view context that `belongsToCurrentConversation(_:)` accepts (it reads a deleted row's committed conversation). Pass it as `forceViewContext` in `reconcileWindowAfterDatasetMutation` and the deferred `.latest` replay (:15, :51). With nothing unsaved, the count and ID page come from the injected `pageLoader` (`loadMessagePage`, RowCache.swift:275-341); `resolveRowsOnViewContextThrowing` still re-maps every row, and the dataset-generation retry (WindowLoading.swift:404-416, 539-551) catches a save in between. `ensureVisibleMessage` keeps `true`. Never move `loadPendingMessagePage` to the ID result type, as the finding first proposed: with a pending change an ID page came back out of order, with rows from before its offset (measured). Reword list-and-transcript.md:25's "full main-queue reload".
2. Photos. Keep stable view identity independent of display order. For an outbound-send row use its existing display identity plus the attachment fingerprint that the persister compares (sanitized normalized filename, sanitized MIME type and byte size, `MessagePersister+Updates.swift` lines 866–875). Use this only where the fingerprint occurs once in that message. For collisions and other messages, keep object IDs. A matching in-flight view keeps its last image while the loader fetches the new preview and replaces it. Verify that two intentionally identical attachments still appear as two cells. The chat receives a Set and Forward orders by opaque Gmail attachment ID. Defer changes to ordering until chat and Forward can use the same source MIME part order and can handle previously stored rows with no source ordinal. A filename sort would introduce a new display order without recovering the sender's sequence.
3. Order. In the echo's save, `consumeRemoteCommittedSendMutation` (MessagePersister+Helpers.swift:326-364) moves each still-unechoed optimistic row of the conversation whose record sorts after the consumed one, and whose `internalDate` is not after the echo's, to 1 ms steps after the echo's date: `internalDate` and record `createdAt` together, in `createdAt` order, the conversation tracked for the rollup. Write the clause into outbound-send.md:17 and `OptimisticSendStampPolicy`'s header.

**Rules it must keep.** list-and-transcript.md: dataset reloads re-map every row; never widen the append to a change with a deletion. store-and-schema.md: messages by the conversation's objectID. CLAUDE.md: managed objects never cross contexts. `ChatMessageDisplayIdentity` (:19-26): view identity only, never a cache key. ImageAttachmentBubble's `onChange` note: a new path's decode still replaces the image. mail-content.md: load on appear, cancel on disappear. mac.md: no row changes height after mount. outbound-send.md:17: dates only from an earlier echo's date plus 1 ms steps, never `Date()` or `conservativeNow()`; CLAUDE.md: record state only through `OutboundSendRecordState`. sync.md: staged in the run's context, saved at its save points.

**Tests.**

- VirtualScrollStateTests: `testReconcileWindowAfterDatasetMutation_echoSwapMerged_readsCountAndPageThroughPageLoader` (a counting `pageLoader`; the `MainQueueFetchRecordingContext` sees only the `SELF IN` resolve). Revert-check: `forceViewContext: true` restored in `reconcileWindowAfterDatasetMutation`. `testReconcileWindowAfterDatasetMutation_unsavedTrashUpdate_readsViewContext` (the trashed row is not published). Revert-check: the `updatedObjects` term of `hasUnsavedMessageChangesInConversation`. VirtualScrollStateArrivalTests and VirtualScrollStateSlideReuseTests stay green.

- In `ChatMessageRowModelTests`, give the optimistic send and its echo different object IDs and shuffled storage order. Each unique attachment should retain the same photo identity across the swap. Two attachments with identical fingerprints must keep distinct cells. Reverting the fingerprint identity should fail the unique-attachment case. Hosted, also in Mac.xctestplan: `testAttachmentGridView_echoReplacesOwnPhoto_neverDropsImage` (a `FileBackedAttachmentFixture` photo, the loader's image sampled across the swap). Revert-check: the fingerprint identity, and separately the kept image in `prepare(for:)`.

- New MessagePersisterEchoOrderTests: `testSaveMessages_echoDatedAfterLaterReply_movesReplyAfterEcho` (A at t, B at t+0.5 s, A's echo at t+0.7 s). Revert-check: the move in `consumeRemoteCommittedSendMutation`. GmailSendServiceOptimisticStampTests: rolling B back after the move restores the same state (HONEST SCOPE pin).

**Measure.** View-context fetches for one echo reload of a 300-row window (`MainQueueFetchRecordingContext` or SQLDebug): 4 requests plus 16 batch faults today, 1 request plus 3 prefetches after. The TailAppend comment's hosted probe at 2,000 and 20,000 messages (3.1 and 15.5 ms today): main-actor time stops growing with the conversation. The photo test: imageless samples today, none after. Echo order: B, A today; A, B after.

**Depends on.** 2.8: its owed post-send sync removes the swap in the queued case (text during a photo upload, replies within one round trip) with no second stamp; land it before or with this PR, and decide commit 3 with it in hand. Coordinate the grid changes with PR 2.6 and the stamp wording with PR 1.6. Any new attachment ordering also requires the chat and Forward agreement above. The mapping and database-index optimizations reduce residual cost independently.

**Kevin decides.** Should a reply still waiting for its echo move to 1 ms after an earlier reply's echo, in that echo's save? It is a second stamp, so outbound-send.md:17's "stamped once" needs a clause. Without it, after 2.8 the swap remains for a reply tapped in the 0.3 s between Gmail's answer and the echo, a periodic sync between the two acceptances, and a later reply that fails. Lean: land 2.8, then decide.

[Evidence for 2.9](performance-review-2026-12-evidence.md#pr-2-9)

<a id="pr-2-10"></a>

### 2.10. Prepare the quoted email while the user writes a reply

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | reply-quoted-html (corrected) |

**What goes wrong.** A quoted reply sanitizes and classifies its source before the conversation's send turn, even when it just quoted the same message. Three calls per fixture in the hosted simulator took 5–8 ms at 1 KB, 64–68 ms at 27 KB, 297–300 ms at 80 KB and 520–530 ms at 194 KB. A cleared quote skips this cost. The bubble has already appeared, and preflight can overlap an earlier upload. These timings measure quote resolution. Physical-device and tap-to-acceptance timings are still open.

**The change.** When the user first edits a draft that includes a quote, start one bounded preparation for its current target on `ReplyQuotedHTMLResolver`. Capture the same value inputs as the send. On send, join the matching work or reuse its result only after confirming the account generation, primary source bytes and all inputs that influence approval, including fallback text, sender and subject. Limit reuse to an approved primary source. A missing, changed, rejected or oversized source follows `HTMLContentLoader.loadReplyQuotedOriginalHTML` (line 581), including its migration, legacy and raw-body paths. Use one immutable source read for the fingerprint and approval so a replacement between two reads cannot pair old bytes with a new key. Expire the prepared value when the target changes, the composer closes or the account retires. Recheck the account before publishing and consuming a result.

**Rules it must keep.** Return the same sanitized, unwrapped HTML and the same plain-text fallback. Keep the reader's wrapped HTML separate. The reply builder's private loader has no account-close route for its existing result cache, so add an explicit close-and-drain path for any retained mail. Keep all quote approval off the main actor, before the send turn and transmission barrier. A recovered draft uses its captured source, and an immediate send can still resolve cold.

**Tests and measurement.** Compare approved bytes and final MIME against the existing path for an unchanged source, a replaced file with the same ID, unsafe HTML, quality fallback, legacy and raw sources, and a restored draft. Change accounts mid-preparation and verify the next account cannot receive the result. Reverting the reuse path must restore two approvals on a repeat. Reverting the source check must fail the replaced-file case. Retain `ComposeSendOrchestratorTests` for detached preflight, explicit HTML and send order. Run all four fixture sizes cold and warm, record tap-to-request separately, and require zero approval calls on a warm hit and zero warmups on a read-only chat open. Time MIME quote stripping separately. The later classifier change can reduce cold cost and should be measured independently.

**Depends on.** None.

[Evidence for 2.10](performance-review-2026-12-evidence.md#pr-2-10)

<a id="pr-2-11"></a>

### 2.11. The reader stops loading an email twice, and stops fetching images WebKit can draw

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | full-email-8 (corrected), full-email-4 (corrected), full-email-9 (confirmed) |

**What goes wrong.** The first open of an email whose inline (`cid:`) images are not on disk yet (the user's own messages, rows a failed download left `.failed`, evicted originals over 1,600 px, images still queued behind the chat's two download slots) loads the email again just after the last image arrives, though the page already had its bytes: without a snapshot cover (text-bubble mail) the page jumps back to its top if the user has scrolled, and under a cover the cover stays through the second load, estimated at tens of ms. In a standalone macOS 27.2 program (-O, off-screen `WKWebView`, a delayed `cid:` handler, a 98 KB page; not the app, iOS not measured) the second `loadHTMLString` reset `window.scrollY` from 1,500 to 0 and finished in 5-6 ms, WebKit answering its `cid:` request from memory; for the same reason a reload after a transparent stand-in drew the stand-in again and never asked the handler. Separately, the first card warm (200 ms after a card appears) or reader open in a process sends a HEAD and a GET to the sender's host for each `.webp`, `.avif`, `format=` or `fm=` image, up to six, and re-encodes each as a PNG data URL, for mail the user may never open (what `security-privacy#3`, FullEmailOpening.swift:25-40, set out to stop); until that lands every warm and open prepares the email again, and an image whose HEAD gets a 4xx is never remembered, so its card asks again at every appearance in the process. On macOS 27.2 `WKWebView` with page JavaScript off drew every WebP and AVIF sample tried (iOS and CDN-encoded AVIF not tried), while a 1200x675 photo sent as 85 KB of AVIF became a 1.30-1.76 MB data URL after 12-67 ms of decode and encode, which each open then scans for `cid:` twice on the main actor, about 180 ms per inlined photo (standalone -O benchmarks of the production code). When the rewrite lands after the open (a card tapped within about a second of appearing, every text-bubble open), the open reader reloads from its top, behind the card's snapshot where it has one, an estimated 0.3-1.5 s after opening; how often this runs in the owner's use is unknown, since the installed Mac app's 30-minute network log shows none of the fallback's requests.

**Why.** `FullEmailReaderWebView.Coordinator.loadContent` records a reload signature that includes each referenced `cid:` image's availability (`available:<path>`, `readyMissingLocalFile`, `unavailable`) before `loadHTMLString` (FullEmailReaderWebView.swift:302-311, 856-869). The page's request for an image with no file goes through `AttachmentDownloader` (CIDSchemeHandler.swift:187-195, 348-360), which saves the row `.downloaded` (AttachmentDownloader.swift:1166-1202) before the handler answers; the view context merges that save first, the observer finds `needsReload` while `didFinish` waits (FullEmailReaderWebView.swift:235-250), and `completePaintGate` loads again instead of revealing (736-746), as `loadContentIfReady` (:344) does for a merge after `didFinish`; every arrival falls in the first load, so it is one extra load per open, and the stand-in is a plain `URLResponse` (CIDSchemeHandler.swift:477) that WebKit's memory cache keeps. For the images, the `.preferHTML` branch of `wrappedHTMLIfMeaningful` starts `warmRemoteImageAttachmentFallback(scope: .riskyModernFormat)` whenever `cachedRiskyModernFormatImages` has a pending candidate and returns `shouldCache: false` until it lands (HTMLContentLoader+SourcePreparation.swift:108-139); the landing posts `remoteImageAttachmentFallbackDidWarmNotification` (305-316), which the open reader turns into `reloadPreservingContent` (FullEmailOpenSession.swift:519-531) and a `loadHTMLString` with no scroll restore. `resolveDataURL` HEADs, then GETs (HTMLRemoteImageAttachmentFallback.swift:739-767), and both the default executor and `execute` throw `URLError(.badServerResponse)` for any non-2xx (181-185, 783-787), which the catch-all makes a transient failure nothing remembers (774, 693-696).

**The change.** Two independent halves: steps 1-3 (`cid:`) can land first as a commit of their own (see Depends on); steps 4-6 are the image fallback.

1. **Served set.** `CIDSchemeHandler` keeps the normalized Content-IDs it answered with real bytes in the current document, beside `unavailableIDs` under `resourceLock`: `respond` takes the Content-ID and records it once the task is answered (the three byte answers, CIDSchemeHandler.swift:137-138, 180-183, 194-195), and a new `beginLoad()` empties it. `Coordinator.loadContent` calls `cidHandler?.beginLoad()` before `loadHTMLString`, so a WebContent-termination reload, which goes through it, starts empty and asks again. `invalidateCoordinatorState` and `FullEmailWebViewManager.prepareForTeardown` empty it where they clear the handler's message.
2. **Served-aware comparison.** `InlineCIDAttachmentAvailabilityFingerprint` also returns its per-ID entries; `loadContent` keeps the entries it records, and `inlineCIDAvailabilitySignature()` puts the recorded entry in place of the current one for every ID the handler served in this document before joining. Every reader of `needsReload` then agrees: the observer, `loadContentIfReady`, `completePaintGate` and `handOverLiveWebViewIfPossible`, which still hands over, its key built from the current fingerprint, the next checkout's. Never absorb the change through `recordLoadedSignature`: its `onSignatureChange` resets the paint confirmation and its `hasFinishedLoad = false` breaks the confirmation's retry, so a merge mid-confirmation would leave the placeholder up for good; nothing here moves `hasFinishedLoad` or the paint generation. An ID answered with the stand-in still reloads when its image arrives. Correct the comment at FullEmailReaderWebView.swift:651-653: in the same view a reload's `cid:` images come from WebKit's memory; only a new process asks the handler again.
3. **No-store stand-in.** `respondWithTransparentPixel` answers the two stand-ins `recordUnavailableForNow` marks (CIDSchemeHandler.swift:155-160, 196-199) with an `HTTPURLResponse`: 200, `Content-Type: image/gif`, `Cache-Control: no-store`. The reload kept for an image that arrives after its stand-in then asks the handler again and draws it (measured on macOS). The other stand-ins may stay cacheable: no later render has their bytes.
4. **Preparation fetches nothing.** In `wrappedHTMLIfMeaningful`'s `.preferHTML` branch, apply only the rewrites the fallback already holds (`cachedRiskyModernFormatImages(...).html`), start no warm, and return `shouldCache: true`.
5. **Probe after load.** Behind an injected protocol with a default, as `FullEmailReaderPaintConfirming` is, `Coordinator.webView(_:didFinish:)` of a live (not adopted) load runs one `evaluateJavaScript` (it runs with page JavaScript off, measured on macOS) answering `getAttribute('src')` for each image with `complete && naturalWidth === 0`, http(s) only, at most six, reading `document.images` through the `Document.prototype` getter as PR 1.11's prober does; its completion checks `isInvalidated` and the paint generation captured at `didFinish`. A non-empty answer goes through a new optional closure beside `onLoadFailed` (`FullEmailReaderView` → `HTMLMessageView` → `HTMLWebView` → `FullEmailReaderWebView`) to `FullEmailOpenSession`, which asks a new `HTMLContentLoader` entry point to resolve only those of the reader HTML's own risky candidates (`eligibleCandidateURLs(from:eligibility: .riskyModernFormat)`: `isEligibleCandidate` with its `PrivateNetworkAddressDetector` check, and the six-candidate cap) that the probe reported, so the rewrites are keyed as the next preparation reads them. It captures `HTMLContentAccountGeneration` and `HTMLRemoteImageAccountGeneration` before its await and checks both after, as `warmRemoteImageAttachmentFallback` does (SourcePreparation:273, 302). When a rewrite lands it drops the message's reader HTML from `HTMLContentResultCache` and `RenderedMessageCache`'s `wrappedOriginalHTML` first, then posts the existing notification, so the reader reloads only to show an image it could not draw. A `loading="lazy"` image still loading at `didFinish` is not probed.
6. **4xx remembered.** In `HTMLRemoteImageAttachmentFallback` the default executor's `acceptResponse` and `execute` throw `RemoteImageFetchError.invalidStatusCode` (-1 for a response that is not HTTP, as `RemoteImageFetcher` does), and `resolveDataURL` answers `.unchanged` for what `RemoteImageFailurePolicy.isDefinitive` calls definitive (a 3xx, a 4xx other than 408 and 429), which `finalizeResolution` keeps in `unchangedURLCache`. Transport errors, 5xx, 408 and 429 stay transient; the cancellation branch stays ahead.

Before step 5, run a hosted iOS probe on the deployment target's runtime (17.6) and iOS 26 that draws the WebP and AVIF variants in a reader-configured `WKWebView`. If every variant draws, ship steps 4 and 6 without step 5: the reader's 2026-06-06 design (3c338394), which feb113ee reverted two days later with no recorded reader failure; the one recorded AVIF failure is iOS's, behind Cloudflare `format=auto` (HTMLURLSanitizer.swift:625-631). Optional follow-ups, each its own PR: JPEG 0.92 first for an opaque image (0.39 MB instead of up to 1.76 MB of base64 for a 1200 px photo), and a GET-only fetch that checks type, disposition and declared length in `acceptResponse`, dropping the HEAD.

**Rules it must keep.**

- docs/contracts/mail-content.md:23, untrusted URLs: the probe's URLs are the sender's, and nothing `isEligibleCandidate` refuses is fetched; the executor stays `SSRFGuardingURLSession.boundedData`, with `maxCandidatesPerDocument`, `maxInlineBytes` and `maxInlinePixelDimension` unchanged and `ImageDownsampler.decode` for the bytes.

- mail-content.md:23 and CLAUDE.md: failed image URLs are remembered by `RemoteImageFailurePolicy` alone; step 6 asks it and keeps its answer in the existing `unchangedURLCache`, as an oversized body already is.

- mail-content.md:13 and :15: `CIDSchemeHandler`'s injected-client path keeps `getAttachment`, and production downloads only through `AttachmentDownloader`, on demand; a no-store stand-in lets a later reload try a failed fetch again, as the termination reload already does.

- mail-content.md:27: `unavailableContentIDs` keeps its meaning; snapshot renders make a handler per render, never reload, and still see a loaded 1x1 GIF. mail-content.md:25: `admitsReloadAfterWebContentTermination` untouched.

- PR 564's stale-content rule: `completePaintGate`'s `needsReload` guard stays.

- account-boundary.md: tokens captured once and checked after every await; an invalidated coordinator probes nothing; `closeAccountWorkAndAwait` still cancels and awaits the fallback's tasks.

- The pool's `handleRemoteImageFallbackDidWarm` still drops the payload and kept view before it warms again (`FullEmailWebViewManagerReaderHandOverTests` pins `removeEntry`); PR 2.12's warm early return relies on it.

- No `previewSnapshotRendererVersion` bump: the preview path is untouched. A probed URL is logged only through `Log.redact(url:)` (logging-and-diagnostics.md). The new closure is a plain optional `var` defaulting to nil on each view (build-and-ci.md, CI's Swift 6.3).

**Tests.**

- `FullEmailReaderWebViewTests` (iOS; `RecordingReaderWebView`, `DeferredPaintConfirmer`): `testInlineImageServedDuringTheLiveLoad_revealsAfterOneLoad` (a queued referenced attachment; merge the row as downloaded, then record the served ID, production's order; `didFinish`; confirm: one `loadHTMLString`, `onLoadFinished` once, `needsReload` false; Revert-check: the served-ID substitution in `inlineCIDAvailabilitySignature`); `testInlineImageServed_updateAfterFinishBeforeThePaintGate_doesNotReload` (Revert-check: the same substitution as `loadContentIfReady` reads it); `testStandInAnswered_thenArrived_stillReloads` (Revert-check: requiring served membership); `testServedChangeDuringAnInFlightConfirmation_keepsTheConfirmation` (Revert-check: absorbing through `recordLoadedSignature`). `testContentChangeDuringALiveLoad_keepsThePlaceholderUntilTheCurrentContentPaints` keeps its Revert-check.

- `CIDSchemeHandlerTests`: `testStandIn_isAnsweredNoStore` (Revert-check: the `Cache-Control` header in `respondWithTransparentPixel`); `testServedContentIDs_recordOnlyByteAnswers_andResetPerLoad` (Revert-check: `beginLoad`'s reset). Hosted, beside `testAccountTransitionScrubsFreshReaderAndRejectsStalePaintCallback`: `testReaderReload_standInThenArrival_drawsTheImage` (`naturalWidth > 1`; Revert-check: the no-store header; HONEST SCOPE: WebKit's memory cache on the host's OS). `FullEmailReaderHandOverTests`: `testHandOver_afterAServedChange_isTakenAndAdoptedAtTheNextCheckout` (Revert-check: the substitution).

- `HTMLContentLoaderTests`: replace `testPrepareOriginalHTMLForCachingWarmsRiskyModernImagesAfterFirstRender` (:850-943, today's prefetch) with `testPrepareOriginalHTMLForCaching_riskyModernImage_requestsNothingAndIsCacheable` (no request, `shouldCache` true, no notification; Revert-check: the `.riskyModernFormat` warm call in the `.preferHTML` branch).

- `FullEmailReaderWebViewTests`, a fake prober: `testCoordinator_didFinishWithBrokenRiskyImage_resolvesOnlyThatImage`, `testCoordinator_didFinishWithNoBrokenImage_resolvesNothing`, `testReader_drawableWebPImage_loadsOncePostsNothing` (paint-confirmed; one `loadHTMLString`); Revert-check: the probe call in `webView(_:didFinish:)`.

- `HTMLRemoteImageAttachmentFallbackTests`: `testInlineRiskyModernFormatImages_headAnswering404_isRememberedAndNotAskedAgain` (`[HEAD]` after two calls), `testInlineRiskyModernFormatImages_headAnswering503_isAskedAgain` (`[HEAD, HEAD]`); Revert-check: the `isDefinitive` branch in `resolveDataURL`. `testInlineAttachmentStyleImages_doesNotNegativeCacheTransientFailures` and `testLoadContent_originalDisplayPurposeDoesNotNotifyWhenWarmupLeavesPendingFailures` stay green.

- `OriginalEmailSourceLoaderTests`: `testProbeTriggeredRewrite_afterItLands_returnsTheRewrittenHTML` (`ensureOriginalEmailAvailable`; Revert-check: the result-cache invalidation before the notification). Rerun `EmailPreviewSnapshotCompletenessTests`.

**Measure.** `cid:`: the `RecordingReaderWebView` test's `loadHTMLString` count for an open whose image the handler served during the load, 2 today and 1 after; in a hosted `WKWebView` or the standalone reader fixture, `window.scrollY` after the arrival, 0 today and where the test scrolled it after. Images, through the injected `RequestExecutor` and `OriginalEmailTelemetry`: two preparations of a `.webp` fixture's reader HTML make a HEAD, a GET and two `original_email_sanitize_started` lines today, and no request and one line after; a HEAD answering 404 over two preparations, two HEADs today and one after; a reader opened before the fallback lands on a drawable `.webp`, two loads and one cover reset (`handleLoadedContentSignature`) today, one load and none after.

**Depends on.** Nothing first. Land both the served-CID handling and the on-demand image fallback before PR 1.11 reveals before `didFinish`. Keep step 5 on `didFinish`. Test a genuine fallback that still requires recovery after the reader became visible: preserve the current scroll offset and keep the cover down when updating the same open message. If that case still takes the reader back to the top, hold the earlier reveal until it is addressed. PR 2.12 changes how the coordinator scans and caches the `cid:` set step 2 compares per ID: whichever lands second rebases.

**Left out.** full-email-8's original fix, recording the current signature when the only changes are served IDs: through `recordLoadedSignature` it breaks the paint confirmation, it missed `loadContentIfReady`, and its "stand-in still reloads" reloaded to the cached stand-in.

[Evidence for 2.11](performance-review-2026-12-evidence.md#pr-2-11)

<a id="pr-2-12"></a>

### 2.12. Opening the full email skips repeated scans; idle reader views are released

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | full-email-1 (corrected), full-email-3 (corrected), full-email-5 (partly), full-email-6 (corrected) |

**What goes wrong.** Every full-email open scans its whole wrapped HTML for `cid:` twice on the main thread, as the web view is set up and when the load lands, usually during the open animation: about 7 ms a scan at 100 KB, 33 ms at 500 KB and 136 ms with 2 MB of inlined fallback images (standalone programs running verbatim copies, -O, M5 Pro Mac; a hosted probe in the iOS 27.0 simulator at -O agrees at about 65 ns a byte, 12.9 ms for 194 KB). A newsletter card's tap first awaits a full re-warm of an email already prepared, about 45 whole-text passes off the main thread: 21 ms at 100 KB, 95 ms at 500 KB with 60 KB of text (same programs), and every rich card left 200 ms on screen spends the same at each mount. Next to WebKit's own 50-56 ms load and paint of the same HTML (standalone, no network), that is about 35-40% of a 100 KB newsletter's tap-to-paint and 70% at 500 KB. On the Mac a closed reader's pooled web view keeps its 22-25 MB WebContent process until another chat is selected or the app quits: 46 min and 6 h 23 min in two sessions of the installed app (WebKit's persisted log, 2026-12-03; one view at a time; WebKit's suspension frees 0.2-0.4 MB), which nobody sees. Physical iPhone timings remain unmeasured.

**Why.** `EmailDocument.scanReferencedContentIDs` loops a case-insensitive `range(of: "cid:")` over the whole string (EmailDocumentCIDScanner.swift:41), 64-68 ns a byte on a native String. The coordinator's first `needsReload` runs it (`inlineCIDAvailabilitySignature()`, FullEmailReaderWebView.swift:548-564; on a pooled reopen inside `makeWebView`, :71), and `FullEmailOpenSession.applyLoadedSource` runs it again through `EmailReaderArtifact.make` (FullEmailOpenSession.swift:643-660, EmailReaderArtifact.swift:227-230), because the loaded source carries no `cid:` set. `FullEmailWebViewManager.warm` (FullEmailWebViewManager.swift:196-255) has no early return, though its doc says it no-ops when warm, and `warmOriginalEmailSource` runs `loadCanonicalEmailContent` (OriginalEmailSourceLoader.swift:597) before the cache lookup (:617) because the variant key needs the normalized plain text; the cost is `WarmedOriginalEmailHTML.init`'s `cid:` scan (:98), the stale-wrapper check's `lowercased()` and three `contains` (CanonicalEmailContentLoader.swift:430-434) and `PlainTextBodyNormalizer` (about 500 ns a byte, mostly HTMLEntityDecoder.swift:82-97), not the SHA-256s. No pool `Entry` carries a time: idle views leave only through `releaseIdleWebViews` (:588-593, at chat exit and the iOS background), `clear()` under memory pressure or LRU eviction, and on the Mac a chat lives while its row is selected (MacMailboxDetail.swift:54).

**The change.** The four steps are independent.

1. **`cid:` fast negative.** `EmailDocument.scanReferencedContentIDs(in:terminators:handle:)` returns before its loop when `html.utf8.withContiguousStorageIfAvailable` yields bytes with no `c`/`C`, `i`/`I`, `d`/`D`, `:` run. Any candidate, or a bridged string without contiguous UTF-8, runs today's loop. No answer changes (no non-ASCII scalar case-folds onto those four without a combining mark that breaks the match; 0 of 100,000 generated inputs disagree), and the warm's scan, the payload init and the bubble analysis speed up too. Never the reviewer's full byte scan: Foundation matches only on `Character` boundaries, so it answered differently on 3,966 of 50,000 inputs with U+0301, ZWJ, ZWNJ or U+FE0F after `cid:`, U+0600 before it, or a SpacingMark. NSString's search differs on 3,451 of 100,000.
2. **Stale-wrapper fast negative.** The three `canonicalHTMLSource(from:)` copies (CanonicalEmailContentLoader.swift:425, HTMLContentHandler.swift:912, HTMLContentLoader+SourcePreparation.swift:51) call one `PlainTextWrapperMarkers.containsMarker(_:)`: false without `lowercased()` when the trimmed HTML's UTF-8 holds no ASCII-case-insensitive `esc-plain-` (all three markers' prefix), else today's `lowercased()` and three `contains`. `lowercased()` makes ASCII only from A-Z, U+212A and U+0130 (an `i` plus a combining dot), so no answer changes. This is also summary-cards-4's extra, which PR 2.2 hands here.
3. **Warm early return.** In `FullEmailWebViewManager.warm(request:message:)`, after `rememberRemoteImageFallbackWarmContext` and inside the counted operation (`activeWarmOperations`): when the prepared payload's request equals this one, its `sourceLocation` is `.messageFile` and its `messageFileSignature` equals `loader.currentMessageFileSignature(messageId:)` (the stat fast path of `currentSourceSignature(for:request:)`), call `applyEvictions(bookkeeping.touch(request.messageId))` and return. Anything else runs today's warm. `handleRemoteImageFallbackDidWarm` removes the payload before it re-warms, so a landed fallback still rebuilds it. Make the doc's no-op sentence name this check. Payloads keep the pool's four shared LRU slots, so past four rich cards a tapped card's warm is often a full one: steps 1 and 2 cut that case.
4. **Idle release.** `FullEmailWebViewManager.init` takes an injected `@Sendable` idle sleep (default: `Task.sleepUnlessCancelled` for 120 s). A successful `adoptClosedReaderWebView` or `checkin` calls a new `scheduleIdleRelease()`, which cancels any pending `idleReleaseTask` and starts a main-actor one that sleeps, then calls `releaseIdleWebViews()`. `releaseIdleWebViews()` and `clear()` cancel it, `clearForAccountTransition()` cancels and awaits it, and nothing is scheduled while `acceptsAccountWork` is false. It stays out of `activeWarmOperations`, so `reopenAccountWork`'s guard is unchanged, and never touches a checked-out view. Add `waitForIdleReleaseForTesting()`. Build no separate payload LRU. Field reopens came 7-55 s after a close; a later reopen renders live with the snapshot cross-fade, as a first open does. This revises commit 69e78527's unmeasured choice to keep the Mac pool until its chat closes: update `AppBackgroundEventSource`'s doc (AppBackgroundEventSource.swift:7-11).

**Rules it must keep.** mail-content.md:21: a scan standing in for a search keeps its answer, so steps 1 and 2 are only fast negatives; no `richContentVerdictEpoch` bump, and `CanonicalEmailContent.sourceSignature` is unchanged. `web-content-rendering#4`, in `currentSourceSignature(for:request:)`'s doc: the stat token only gates a fast path, and `renderSignature` stays identical on the prepared and loaded paths (FullEmailWebViewManagerMainThreadWorkTests.swift:90). CLAUDE.md, account boundary: closing drains, so `clearForAccountTransition` awaits the idle task. mail-content.md:25: nothing rebuilds an expired view. list-and-transcript.md:17: the pool is no `BackgroundMemoryTrim` step and keeps its payloads. CLAUDE.md, DI and Testing: the sleep is an injected closure; tests await the task, never poll; in a Mac-plan run the fixture's `OffscreenWebViewHost` window must not outlive its test.

**Tests.** `EmailDocumentCIDScannerTests`: `testReferencedContentIDs_generatedTextWithExtendingMarks_matchesTheFoundationLoop` (a test-local copy of today's loop; the alphabet adds U+0301, U+200D, U+200C, U+FE0F, U+0600, U+0903, U+0E33, U+FB01, U+FF43, U+0130, U+0131, U+212A and CRLF) and `testCaseInsensitiveCIDSearch_inputWithoutByteCandidate_findsNothing`, both HONEST SCOPE; `testScanReferencedContentIDs_largeNewsletterWithoutCID_runsNoFoundationSearch`, a counter seam on the search over `PerformanceFixtureFactory.largeNewsletterHTML()` (Revert-check: the guard in `EmailDocument.scanReferencedContentIDs`). New `PlainTextWrapperMarkersTests`: `testContainsMarker_generatedText_matchesTheLowercasedCheck` (`ESC-PLAIN-MAIN`, `esc-plaİn-main`, a marker plus U+0301, U+212A, markers split by markup; HONEST SCOPE) and `testContainsMarker_bodyWithoutMarkerBytes_makesNoLowercasedCopy` (Revert-check: the byte guard in `containsMarker`). `FullEmailWebViewManagerSourceCheckTests`, its `RecordingCanonicalLoader` counting loads: `testWarm_currentPreparedPayload_readsNoBody` (Revert-check: the early return in `warm`), `testWarm_rewrittenMessageFile_warmsAgain` (Revert-check: its `messageFileSignature` comparison), `testWarm_afterARemoteImageFallbackLands_buildsThePayloadAgain` (Revert-check: `preparedPayloads.remove` in `handleRemoteImageFallbackDidWarm`). `FullEmailWebViewManagerIdleReleaseTests`, `FullEmailWebViewPoolFixture` taking the sleep: `testHandedOverView_idleDelayPasses_isReleasedAndPayloadKept` (Revert-check: `scheduleIdleRelease()` in `adoptClosedReaderWebView`), `testCheckin_afterAReopen_restartsTheIdleDelay` (Revert-check: the call in `checkin`), `testIdleRelease_checkedOutView_isKept` (HONEST SCOPE: the skip predates the change), `testClearForAccountTransition_pendingIdleRelease_isCancelledAndAwaited` with a held sleep (Revert-check: the cancel-and-await in `clearForAccountTransition`). A test on `FullEmailWebViewManager.shared` that keeps a pooled view past 120 s uses its own manager. `PerformanceRegressionTests`: `testPerformance_referencedContentIDs_largeNewsletter` and `testPerformance_fullEmailWarm_secondWarmOfLargeNewsletter`.

**Measure.** The review's standalone bench with the changed functions copied in: main-thread work per open 13.9 to 0.19 ms at 106 KB and 67.4 to 0.84 ms at 525 KB; a re-warm 21.0 to 8.0 ms and 94.6 to 31.5 ms (all measured); a current payload's re-warm one stat (one `loadCanonicalEmailContent` over two warms). In the app, `AppSignposts` intervals around `applyLoadedSource`, the coordinator's first `reloadSignature()` and a newsletter card's tap to `onOpenFullMessage`: under 1 ms on the main thread at 500 KB without `cid:`. For the pool, WebKit's persisted log of the shipped Mac app (`log show --predicate 'process == "MushMail" AND subsystem == "com.apple.WebKit"'`), from a reader page's last "view visibility state changed 1 -> 0" to `WebPageProxy::close`: up to 6 h 23 min before, at most about 121 s after.

**Depends on.** Nothing must land first. 2.11 changes the same paths: its fallback change must keep a landed fallback removing the prepared payload before any re-warm, which step 3 relies on, and it removes most of the inlined-image tail behind the 2 MB numbers, so re-measure that case after both. Step 1 leaves the coordinator's `cid:` caching alone, so 2.11's per-ID reload comparison needs no rebase on it.

**Left out.** full-email-6, for a separate change as its verifier recommends: a 100 KB plain-text email freezes the reader's open about 0.2 s and 500 KB about 1 s (standalone Mac bench), mostly SwiftUI laying the body out in one `Text` (FullEmailReaderView.swift:315-321); its fix is a TextKit 2 view above about 32 KB with links through `EmailTextLinkPolicy` (M, rare bodies). full-email-5's other half: the shared LRU costs nothing a user sees (an evicted payload's HTML stays in `RenderedMessageCache`), so no payload LRU. Not built: the `cid:` set threaded through `OriginalEmailSource` (only if `cid:` mail hitches) and plain text normalized only where read (M; changes four callers' canonical load).

[Evidence for 2.12](performance-review-2026-12-evidence.md#pr-2-12)

<a id="pr-2-13"></a>

### 2.13. Invite cards only for invites, and other cards stop waiting on the invite builder

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | lens-cpu-alloc-1 (corrected), lens-cpu-alloc-d1 (confirmed) |

**What goes wrong.** Every cold build of a non-forwarded card runs the Google Calendar invite builder first; for an ordinary newsletter it answers nil after 56-240 ms, and after 1.6 s at 1,000 lines with curly apostrophes (a standalone replica of the builder's code, a lower bound, swiftc -O on an M5 Pro; physical iPhone timings are unmeasured). The card's placeholder waits that long, on iOS for every card mounted after a background trim and on the Mac once per card per session, while a pool thread runs it to the end, even for a producer cancelled by scrolling. And a carded mail that names Google Calendar, a Meet link or "reply for " anywhere, an href included, draws as an "Open invite" card labeled Google Calendar, titled with its subject and dated by its first date-like phrase, read against the day the card is built. In the replica (clock at Dec 4, 2026) an add-to-calendar newsletter, a product update, a personal mail with a Meet link ("tomorrow at 3pm": DEC 5) and an offer ("Offer ends Friday.": DEC 4) all drew invite cards; not seen in the app, frequency not measured.

**Why.** `EmailPreviewPipeline.buildPreview` runs the builder with no `request.isLikelyCalendarInvite` term (EmailPreviewPipeline.swift:189), unlike the reservation step below it (:204). The cost is per line, not the builder's second parse (CalendarInvitePreviewBuilder.swift:71; 6 ms at 81 KB): `previewLines` entity-decodes each line (HTMLEntityDecoder.swift:78) and dedupes quadratically (:272), and `hasDateTime` runs `resolvedWhenLine` eagerly (:118; 90 ms at 81 KB) with a new `NSDataDetector` per `detectedDate` call (:496), though with no marker and no invite prefix the answer is already false (:120). `isLikelyGoogleCalendarInvite` accepts on a marker alone (:120; CalendarInviteSignals.swift:8-14); the when-line then falls back to the first line holding a detected date (:162-164), the tile is that date read against now (:435), and the label is "Google Calendar" (:249-251). The row flag accepts the same markers in the stored text (Message+Extensions.swift:364), so a gate on it fixes only the href-only newsletter.

**The change.** Steps 1 and 2 need no decision; step 3 waits for Kevin and may land here or in a follow-up.

1. In `EmailPreviewPipeline.buildPreview`, add `request.isLikelyCalendarInvite` to the invite step (:189), as at :204. The keys stay: `previewRenderVariantKey` (:497) and `EmailContentSectionLoadKey` (EmailContentSection.swift:28) already carry the flag, so a late .ics reloads the card. Make the flag's doc comments (EmailPreviewPipeline.swift:16-17, EmailContentSection.swift:26-27) say it gates both cards; the bubble already expects an invite card on flagged rows only (MessageBubbleHTMLAnalysisBuilder.swift:1015). Google's invites stay flagged (their text names Google Calendar). A rare non-Google "Invitation:" mail with 24-hour times and no .ics, whose date the flag's am/pm signal misses, loses its invite card for the next card the pipeline draws.
2. Output-identical (replica: 0 mismatches over 26 inputs): `previewLines` dedupes through a `Set` of lowercased lines; `detectedDate` keeps one static `NSDataDetector`, as `ForwardedMessageDisplayParser.dateDetector` does; `isLikelyGoogleCalendarInvite` returns at the marker and evaluates structure and date only when `hasInvitePrefix` holds. This also speeds `canBuildPreview`'s callers (the bubble analysis, `CalendarInviteNoteExtractor.noteBesideInviteCard`).
3. A marker accepts only with a when-line from the invite's own structure, `resolvedWhenLine`'s first three sources: the "When" label's line or the subject's " @ " date (`subjectDateLine(from:)`) where `looksLikeDateTime` holds, or a line where `CalendarInviteSignals.startsWithEventDate` holds. The test becomes `(marker && structural when-line) || (prefix && structure && date)`, the second half unchanged; it replaces step 2's return at the marker. Leave `googleCalendarMarkers` and the row flag alone, and make CalendarInviteSignals.swift:3-6 say the builder asks more than the row gate. Personal Meet-link mail stays a card, its snapshot (MessageDisplayPolicy.swift:68): that routing is outside this PR.

**Rules it must keep.** The note bubble shows only where `canBuildPreview` builds the card, `canBuildPreview` mirrors `buildPreview`, and the time line prefers `startsWithEventDate` (list-and-transcript.md, invite note). No super-linear step over the sender's text (mail-content.md, text derivation). The rich-content verdict is untouched, and card models live in memory only, so no epoch or version bump (mail-content.md). Comments are load-bearing, so the stale ones are rewritten, not left (CLAUDE.md Conventions).

**Tests.** `EmailPreviewPipelineTests`, shaped like its reservation-gate tests: `testLoadPreview_unflaggedNewsletterWithCalendarLink_isNotAnInviteCard` (the href-only newsletter, flag false, yields `.newsletter`; Revert-check: the `request.isLikelyCalendarInvite` term on the invite step of `EmailPreviewPipeline.buildPreview`) and `testLoadPreview_flaggedGoogleInvite_isAnInviteCard` (builder fixture 1, flag true; HONEST SCOPE: passes either way, and pins that real invites keep the card). `CalendarInvitePreviewBuilderTests`: `testBuildPreview_longRepeatedBodyAboveInviteBlock_buildsSameCard`, 2,000 lines with repeats and U+2019 above a real invite (HONEST SCOPE: step 2 changes no output). `PerformanceRegressionTests` (`--performance`): `testPerformance_calendarInviteBuilder_largeNewsletterNamingGoogleCalendar`, an `XCTClockMetric` over `PerformanceFixtureFactory.largeNewsletterHTML()` plus a Google Calendar line. For step 3: `testBuildPreview_markerWithoutInviteStructure_isNil` over the product-update, Meet-link and "reply for " shapes (Revert-check: the structural when-line requirement in `isLikelyGoogleCalendarInvite`); `testBuildPreview_inviteDatedBySubjectOnly_keepsCard`, a non-English body under a Google " @ " subject (Revert-check: the `subjectDateLine` term); the Meet-link mail added to `testCanBuildPreview_matchesBuildPreviewAvailability`; and `testLoadPreview_flaggedNewsletterNamingGoogleCalendar_isNotAnInviteCard` (Revert-check: the structural requirement). The builder's three fixtures and `CalendarInviteNoteExtractorTests` stay as they are. `GoldenCorpusReplayTests` cannot pin this: its `displayPolicyCases` never reach the pipeline's choice of card.

**Measure.** The optimized invite-builder comparison prints production against the linear builder per input. It worked when an unflagged card's builder cost goes from 56-240 ms to 0, and flagged rows from 87 to 43 ms (31 KB), 288 to 96 ms (270 lines with U+2019) and 1,921 to 353 ms (1,000 lines). In the repo, take the `PerformanceRegressionTests` measure before and after, or put an `AppSignposts` interval around the builder call and open a newsletter chat with cold caches (on iOS, after backgrounding the app): no interval on unflagged rows. Flagged rows then pay mostly per-line entity decoding, which PR 3.2's `HTMLEntityDecoder` guard cuts, in either order. Step 3: today the Meet-link test mail builds a card dated the day after the run; after, nil.

**Kevin decides.** Should a Google marker alone (a Meet link, "Google Calendar", "reply for ", a calendar.google.com link) keep drawing an "Open invite" card? (a) Yes: steps 1 and 2 only, and only the href-only newsletter loses its invite card. (b) Only where the invite's own structure dates it (step 3), the verifiers' lean: Google's invites keep their cards, a German one included (a guessed layout); newsletters, offers, product updates and Meet-link mail lose them, and so do Calendly-like confirmations with a Meet link, which get the transactional or snapshot card. (c) The review's rule, a marker plus one of Google's English lines, which also drops non-English Google invites.

[Evidence for 2.13](performance-review-2026-12-evidence.md#pr-2-13)

<a id="pr-2-14"></a>

### 2.14. Show one recipient suggestion per address from the Contacts index

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac, system picker on iOS | compose-1, compose-5, contacts-5 (duplicate), compose-6 |

**What goes wrong.** When typing pauses for 150 ms, Compose searches Contacts by name and then walks every card, requesting thumbnails to search addresses. A superseded query can finish that walk even though its results are discarded. A phone-only card can produce an empty-address recipient. Selecting a multi-address card always takes its first address, including when its other address matched. Typing a space in a name deletes the space, so a search for two words can lose the match. These paths are in `ContactsService.searchContacts`, `ContactAutocompleteService`, and `RecipientInputSection`. A synthetic Mac benchmark measured 4.5 ms of filtering per search at 2,000 cards and 46 ms at 20,000. Those figures exclude Contacts store access, unification and fetching thumbnail bytes.

**The change.** Extend the existing account-scoped `ContactEmailIndex` and expose suggestions through `ContactsResolver` in the compose dependencies. Keep the card identifier, display name, and each address as listed. Use normalized addresses to deduplicate while displaying and adding the listed address the user picked. For name or organization matches, each typed word must prefix a word in the card name, ignoring case and diacritics. Such a match offers each usable address in listed order. An address match offers only matching addresses, including those on a nameless card. Key each suggestion by card identifier and listed address. Keep name matches first, the current unlimited result list, and the existing debounce. Drop results after cancellation, an authorization change or a closed account generation. Request Contacts access through the resolver's shared request. Fetch thumbnails by identifier in a batch for the published cards and reuse them within the sheet. Keep the index's bulk walk free of thumbnail data.

Changing the picker applies to Compose on iOS only. Disable phone-only cards, accept a card with one usable address directly, and let the user pick a property on a multi-address card. For typed text, extend PR 1.2's `RecipientInputPolicy` so a separator commits a valid address. Preserve a space within a person's name and search using the text trimmed at its ends. Keep the existing chat contact picker and name index lookups working through their present interfaces.

**Tests and measurement.** With a counting Contacts store, run eight completed queries against an unchanged address book. Expect one photo-free index walk and zero further full walks until invalidation. Measure the cold first suggestion, warm query latency, thumbnail batch sizes and absence of stale published results. Exercise denied and limited access, address-book changes, account closure during a lookup, a superseded query, a phone-only card, organization and nameless cards, multiword names, and a two-address card matched by the second address. Check both displayed text and the final compose recipient. Revert the index route to make the enumeration-count test fail. Revert selecting the tapped address to make the two-address test fail.

**Depends on.** PR 1.2 owns recipient parsing. Take the Contacts index enumeration signpost from PR 3.6 before or within this change, and use PR 2.5's avatar loader for suggestion photos. The remainder of the Contacts maintenance work can follow.

[Evidence for 2.14](performance-review-2026-12-evidence.md#pr-2-14)

<a id="pr-2-15"></a>

### 2.15. Big photos import through ImageIO; pasted pictures off the main thread

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | compose-2 (corrected), reply-send-2 (confirmed) |

**What goes wrong.** A picked or dropped photo over 4,096 px (the iPhone 15 and later's 24 MP default, 48 MP, most camera files) keeps Send and the attach buttons off while it is prepared, one photo at a time. Typing is never blocked, and a 12 MP photo passes in 0.1 ms. Standalone -O copies of the code on an M5 Pro Mac (warm medians of 7) put iOS's UIKit branch, built for Mac Catalyst, at 288 ms and 646 MB peak for a 24 MP JPEG, 316 ms and 739 MB for a 24 MP HEIC, and 375-394 ms and 722-841 MB at 48 MP: 1.7-2.2 s for the 6-7 photos the 25 MB budget admits. Physical iPhone latency and peak memory are unmeasured. The Mac's AppKit branch costs 205 ms and 224 MB (24 MP JPEG), 261 ms and 266 MB (24 MP HEIC). On the Mac, pasting a picture copied as TIFF only, or held in RTFD in a kind the import does not know, freezes the window. On the main thread of a standalone -O copy with private pasteboards: 307-316 ms for a 3000x3000 photo, 430-470 ms at 4032x3024, 525-542 ms at 5120x2880, 38-41 ms at 1200x800, 85-137 ms for a 1600x1067 AVIF in RTFD. A read from another app's process was not measured.

**Why.** `ImageProcessor.processImage` decodes the whole input (`PlatformImage(data:)`, ImageProcessor.swift:21) and over the limit draws it through `PlatformImageRenderer.jpegData(drawing:)` (:46). iOS's renderer format sets only `scale` (PlatformImageRenderer.swift:21-22), so `preferredRange` stays `.automatic` and a Display P3 photo renders in 16-bit extended range; the AppKit branch draws into an 8-bit sRGB context (:28, :66-84). A paste runs `answerPaste` and `attachPastedPictures` on the main thread (MacReplyTextView.swift:52, :212): `image(on:)` reads the TIFF and calls `PastedImageEncoder.reencoded` (:285-286), which encodes PNG and, with no alpha, JPEG too (PastedImageEncoder.swift:56, :64). RTFD pictures reach it through `attachable(from:)` (:41; MacPastedRichText.swift:49, :60). docs/mac-app-plan.md:571 records this as a fact, not a decision.

**The change.** Two independent commits.

1. compose-2 (S). In `ImageProcessor.processImage` change the over-limit branch only: `CGImageSourceCreateWithData(data, [kCGImageSourceShouldCache: false])`, then `CGImageSourceCreateThumbnailAtIndex(source, 0, …)` with `FromImageAlways`, `WithTransform`, `ShouldCacheImmediately` and `ThumbnailMaxPixelSize: maxDimension`, then a JPEG `CGImageDestination` given the thumbnail with `kCGImageDestinationLossyCompressionQuality: jpegCompressionQuality` alone, never the source's properties (the thumbnail is already upright). Return the thumbnail's `width` x `height`. Keep `PlatformImage(data:)` and `pixelSize` for the decision and the within-limit bytes, `storePreview` as it is, the one-at-a-time loops and `prepareImage`'s two budget checks. Delete `PlatformImageRenderer.jpegData(drawing:pixelSize:compressionQuality:)`, which has no other caller; `opaqueJPEGData` stays. Accepted: the Mac's over-limit JPEG keeps the photo's own profile (Display P3) where the AppKit draw made sRGB; a transparent PNG is still flattened onto white, and CMYK comes out RGB (both measured).
2. reply-send-2 (M).
   - `PastedImageEncoder` says from the header alone (a `CGImageSource` and `largestImageIndex`) whether a picture is taken as it came, needs `reencoded`, or is unreadable. An unreadable one still beeps at Command-V.
   - `ChatComposerState` gains a term of its own, e.g. `isPreparingPastedPictures`, never `isProcessingAttachments`: `receiveDroppedFiles` refuses while that is set (`DraftFileDropPolicy.decision`), so the handoff would refuse itself. Everything that waits on an import honours it: `DraftFileDropPolicy.acceptsFiles` (so `takesPaste` and drags), `ChatReplyBar.isSendEnabled` and its attach buttons (passed beside `isProcessingAttachments`, ChatMessagesView.swift:1196), `beginSending`, `saveReplyDraftChangeForTermination`, `discardReplyDraft` and `editFailedReply`.
   - `MacDraftFileDropTarget`, `MacDraftFileDropView` and `View.macDraftFileDrop` carry the chat's begin and end of the term, set in `ChatView` with `[composerState = viewModel.composerState]` as the other three closures are.
   - In `MacReplyTextView.attachPastedPictures`, after `takesPaste` and the reads, where any picture needs re-encoding: capture now the drop view's `onPasteImageFiles` (replaced on every SwiftUI update, MacDraftFileDropTarget.swift:26), the end closure, `pastedImageDirectory()`, `refusePaste` and, weakly, the window; begin the term and answer the paste. One `Task.detached(priority: .userInitiated)` runs a `reencodePastedPicture` seam (default `PastedImageEncoder.reencoded`) and `PastedImageFile.write` for every picture. Back on the main actor it ends the term on every path, asks the window's sheet again and hands the files to the captured handler; a refusal or any failure removes them all (`PastedImageFile.remove`) and beeps. Keep the task for tests to await. PNG, JPEG and known-kind pictures keep today's synchronous path.
   - Update mac.md:19's paste rules and mac-app-plan.md:571.

**Rules it must keep.** mail-content.md: sizes reach the row only through `AttachmentMetadataBounds`, upright (3,072 x 4,096 for an orientation-6 24 MP JPEG on both routes, measured); preview rules untouched. account-boundary.md: the import stays one registered `AttachmentAccountWorkRegistry` operation. outbound-send.md: `DraftAttachmentRowWriter` gets the same row values. mac.md:19 and CLAUDE.md Traps: both paste commands ask `answerPaste` before `super` and answer synchronously; the sheet is asked before the pasteboard (`fieldTakesPaste`), the chat before any read (`takesPaste`); a refused paste never reaches the text view; nothing is pasted under a sheet; files come only from `PastedImageFile.write` and are removed by the importer, the paste's own task or the launch sweep (`removeAll`); one import at a time; the Edit menu's validation reads nothing; tests never call the paste commands. CLAUDE.md Testing: await the task the code hands back. The archive's "Leave processImage … alone" (architecture-review-2026-11.md:259) scoped another fix and is no owner decision.

**Tests.**

- `DraftAttachmentImportTests` (iOS), its four image pins kept: add `testProcessImage_overLimitPhotoWithOrientation6_comesOutUprightWithinTheLimit` (a 4,400 x 3,300 P3 JPEG with orientation 6 gives a 3,072 x 4,096 JPEG and `prepared.size`) and `testProcessImage_overLimitTransparentPNG_isFlattenedOntoWhite`, with a Mac.xctestplan twin in a new `#if os(macOS)` file. HONEST SCOPE: they pass before and after. A `repositorySource` pin, `testProcessImage_overLimitBranch_drawsNothing`; Revert-check: restoring the `PlatformImageRenderer.jpegData(drawing:)` call in `ImageProcessor.processImage`.

- `PerformanceRegressionTests` (`--performance`): `testPrepareImage_24MegapixelP3HEIC_recordsTimeAndPeakMemory`, `XCTClockMetric` and `XCTMemoryMetric` around `DraftAttachmentImport.prepareImage`.

- `MacDraftFileDropViewTests` (Mac plan), through `answerPaste` on the test's `pasteboardForPaste`, `DropModel` given the begin and end closures: `testPaste_ofAnImageCopiedAsTIFF_answersBeforeTheEncode_andEncodesOffTheMainThread` (the seam records `Thread.isMainThread`; Revert-check: calling `PastedImageEncoder.reencoded` inline in `MacReplyTextView.image(on:)` again); `testPaste_whileAPastedPictureIsPrepared_refusesAnotherPasteAndADrop` (Revert-check: the begin call in `attachPastedPictures`); `testPaste_ofAPreparedPicture_reachesTheChatItWasPastedInto` (Revert-check: capturing `onPasteImageFiles` at paste time); `testPaste_ofAPreparedPicture_refusedAtTheHandoff_removesItsFilesAndBeeps` (Revert-check: the late refusal's `PastedImageFile.remove`). The two TIFF-writing tests await the task; `testPaste_ofATIFFThatIsNoImage_isRefused_andLeavesNoFile` stays synchronous.

- `DraftFileDropPolicyTests`: `testAcceptsFiles_whileAPastedPictureIsPrepared_isFalse`; Revert-check: the term in `DraftFileDropPolicy.acceptsFiles`. `ChatReplyBarTests`: `testIsSendEnabled_whileAPastedPictureIsPrepared_isFalse`; Revert-check: the term in `ChatReplyBar.isSendEnabled`.

- Unchanged and green: `ReplyFieldPasteSourceTests`, `PastedImageEncoderTests`, `PastedImageFileTests`, `ReplyFieldPastePolicyTests`, `ImageThumbnailDecodeBudgetTests`, `DraftAttachmentPreviewStorageTests`.

**Measure.** Compare both UIKit and AppKit import paths using the same 24 MP HEIC and JPEG images before and after the change. It worked at UIKit 24 MP HEIC 316 to 105 ms and 739 to 120 MB, 24 MP JPEG 288 to 206 ms and 646 to 263 MB; on the Mac HEIC 261 to 123 ms, JPEG level (205 to 207 ms, about 40 MB more peak). In the app, `AppSignposts.measure("DraftPhotoPrepare")` around `prepareImage`, read in Instruments with Allocations' peak on an iPhone 15 or later attaching five 24 MP photos. For the paste, pastebench gives about 310 ms for a 3000x3000 TIFF-only photo today; `AppSignposts.measure("ReplyFieldPaste")` around `answerPaste` should read about 310 ms before and a few ms after (the read and the header check).

**Left out.** From compose-2's original fix: drawing the 1,600 px preview from the 4,096 px bitmap (51-55 ms, against 35-38 ms for today's ImageIO re-decode) and preparing two photos at a time, which would race the sequential budget check.

[Evidence for 2.15](performance-review-2026-12-evidence.md#pr-2-15)

<a id="pr-2-16"></a>

### 2.16. Inbox: one search scan per keystroke, short previews, quiet banners

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | inbox-3 (confirmed), inbox-4 (corrected), inbox-5 (confirmed), ios-chat-rebuild (corrected) |

**What goes wrong.** With Contacts access granted, a debounced search whose text appears in any card's name or organization scans the store twice, and that is nearly every short query ("g" matched 1,110 addresses among 2,000 cards in a probe); a sparse query's stale first scan always runs in full, and rows matched only by a card's name can drop out and return at a keystroke (possible by construction, not seen). A store probe of the production requests and predicates (macOS 27.2, -O, synthetic snippets) timed one sparse listing at 7.3 ms for 1,500 conversations and 60 ms for 12,000, about 5.9 ms per MB of snippets, so results land 60-235 ms late on a Mac at 12,000 conversations with 10-40 MB of snippets and about 7 ms late at 1,500; the owner's Mac store dates from 2026-11-13 and is small, and the iPhone store's size is unknown. Each list row lays out its conversation's whole stored preview in a two-line `Text`: a stand-in List shaped like the Mac row (macOS 27.2, -O) mounted 33 rows in 19.7 ms with 300-character previews and 70.4 ms with 10,000-character ones, up to about 1.5 ms a row for 5-10k-character bodies (longer ones lay out cheaper again in that probe), and VoiceOver reads each whole body in its row's label. Both banner models republish an unchanged nil after every sync, two list body passes a run at 0.76 ms each in a standalone macOS probe, so about 84 in the field hour in which the installed Mac app logged 42 sync runs. The iOS destination construction could also cause each such publish or change to a listed conversation to re-run the pushed chat's `ChatView`, `ChatMessagesView` and composer bodies, though not its rows: 2.7-4.2 ms a pass against 0.65-2.3 ms with a stable destination in a macOS stand-in (noisy). Verify this on iOS before changing destination identity.

**Why.** `ConversationSearchService.debouncedSearchText`'s `didSet` clears `cardAddresses` and calls `onDebouncedSearchTextChange` before `lookUpCardAddresses()` (ConversationSearchService.swift:17-19), so the first `startScan(.window)` runs without card addresses (ConversationListViewModel.swift:640-660, 783-788, 844-913) and any non-empty answer fires `onCardAddressesChange` (:139-141) for a second scan queued on the same `scanContext`; `scanStoredRows` reads cancellation only at its start and before each segment (ConversationWindowProvider.swift:300, 321), and a sparse query ends in its first 500-candidate segment (:316, :351-353), so the stale scan finishes and is dropped only at ConversationListViewModel.swift:910. `Conversation.snippet` is the newest message's `cleanedSnippet`, made with `maxLength: Int.max` (MessageProcessor.swift:828) and stored whole (ConversationRollupSnapshot.swift:180-183), and `ConversationRowPolicy.previewText(snippet:)` passes it whole (ConversationRowPolicy.swift:99-102) to a `Text` with `lineLimit(2, reservesSpace: true)` (ConversationRowView.swift:200-203), whose first layout grows with the string. `AbandonedPendingActionsModel` and `ExhaustedSyncMessagesModel` re-read at every `.syncCompleted`, which every incremental run posts (IncrementalSyncOrchestrator.swift:762), and assign `summary` unguarded (AbandonedPendingActionsModel.swift:75, ExhaustedSyncMessagesModel.swift:111), a pattern `SyncEngine` guards (SyncEngine.swift:578-584). On iOS, `ConversationListView`'s `navigationDestination` closure captures the list's `self` (ConversationListView.swift:226-238), so SwiftUI re-invokes it at every list pass and the new `ChatView` differs by its `makeForwardComposeView` closure (:233-235) and by a re-made `dismiss` (ChatView.swift:41); its body then rebuilds `ChatMessagesView` with a self-capturing `onOpenFullMessage` (ChatView.swift:87), while the Mac's `.equatable()` `MacMailboxDetail` is spared (MacMailboxDetail.swift:8-27).

**The change.** Four commits in this order, each with its Revert-checked test; the first three are independent.

1. Banners (inbox-5). In `AbandonedPendingActionsModel.publish(_:readGeneration:)` and `ExhaustedSyncMessagesModel.publish(_:readGeneration:)`, assign only a changed value: `let newSummary = …; guard summary != newSummary else { return }; summary = newSummary`. Both `Summary` types are `Equatable`, and a new count changes the title, so it still publishes. Keep the read at every `.syncCompleted`, the read generations, the `summary = nil` in `perform` and `retryAll`, the `.failed` restore and the unreadable-ledger keep (ExhaustedSyncMessagesModel.swift:110).
2. Previews (inbox-4). In `ConversationRowPolicy.previewText(snippet:)`, when `snippet.utf16.count` exceeds a named cap of 1,000, return `String(snippet.prefix(1_000))`; nil still gives "No messages" and "" still gives " ". Test the length with `utf16.count` (O(1) on the store's bridged `NSString`), never `count`. The cap must pass two lines at the widest row and smallest text size, or the preview loses its ellipsis: iPhone landscape is supported (project.pbxproj:262) and the Mac sidebar reaches 480 pt (MacMailboxView.swift:89); about 250 average or 500 of the narrowest glyphs fit (estimated), so 400 is too tight. Say so in the cap's comment. Do not cut in `ConversationSnapshot`, made raw on purpose (commit 64e87f42), and leave `Conversation.snippet`, its writers and the search predicates untouched.
3. Search (inbox-3), in `ConversationSearchService` only. On a debounced text change, clear `cardAddresses` as today, start the lookup first, and hold `onDebouncedSearchTextChange` until it answers or a 50 ms grace on the injected `clock` has passed. An answer in time sets `cardAddresses` and fires the one change, with no `onCardAddressesChange` after it. At the grace, fire the change and let a late answer that differs fire `onCardAddressesChange`, as today. A newer debounced text cancels the held change with its lookup. Text that trims to empty asks no lookup and fires at once; the `== query` guard, the publishing of a changed empty answer and the Contacts broadcast's re-ask stay. If the grace proves often overrun (the first search formats every name, a Contacts change walks the cards, a photo batch holds the `ContactsResolver` actor), start the lookup alongside the 150 ms debounce sleep instead, at one lookup per keystroke. In the same commit, list-and-transcript.md:11's "a second reload once they arrive" becomes "a second reload only for an answer that arrives after the grace".
4. iOS destination (ios-chat-rebuild), only if Measure's gate says so. Move `chatDependencies` and `deps` into a small `@MainActor final class` in its own file, made once in `ConversationListView.init` (it replaces the `chatDependencies` property and takes its account comment, ConversationListView.swift:14-19). Write `.navigationDestination(item: $selectedConversation) { [chatDestination] conversation in Self.chatScreen(for: conversation, using: chatDestination) }`, where a static `chatScreen` in ConversationListView.swift keeps today's `ChatView(...)` call, which the three style source pins read there, with `makeForwardComposeView: { [chatDestination] context in ComposeView(mode: .forward(context), deps: chatDestination.deps) }`, `.id(conversation.objectID)` and a why-comment. This is not the finding's fix: in the stand-in, stable inner closures or an Equatable `ChatView` still re-ran the chat ("_dismiss changed"), while a destination capturing one init-made object ran no destination, chat, transcript or composer pass in 60 publishes. Leave `ChatView`'s `dismiss` and `exitChat` (`ChatViewExitTests`) alone, and never make `ChatMessagesView`'s inputs stable: the Mac field's focus reaches the transcript's `onChange(of: isTextFieldFocused.wrappedValue)` (ChatMessagesView.swift:290, 321-328, 824) only through that re-evaluation (0 of 10 bridge flips heard with a stable closure, 10 of 10 today).

**Rules it must keep.**

- list-and-transcript.md:11: card conversations are read by key and matched with `self IN`; the lookup stays off the main thread in `ContactsResolver`'s index, without the user's own addresses; every scan moves `scanGeneration` through `startScan`/`cancelScan`.

- Kevin's decision of 2026-12-02 (scalability-review.md:61): no capped snippet for search. Search stays a substring match over the title and the whole stored snippet (ConversationWindowProvider.swift:548, 560; ConversationVisibilityRule.swift:43-45).

- CLAUDE.md, Testing: the golden corpus pins `ConversationSnapshot.snippet` as stored (MessageProcessorTests.swift:1896-1901).

- accessibility.md:15: the row stays one element combining its texts as drawn, never a label rebuilt from the snapshot. VoiceOver now reads at most the cap; state that in the PR.

- architecture-review-2026-11.md:2621 (archive): `.syncCompleted` stays the banners' periodic recheck.

- mac.md: `MacMailboxView` and `MacMailboxDetail` unchanged. list-and-transcript.md:13: `calendarDayClock()` stays on the `List`. CLAUDE.md: one type per file.

**Tests.**

- `AbandonedPendingActionsModelTests` and `ExhaustedSyncMessagesModelTests`: `testSyncCompleted_unchangedEmptyAnswer_sendsNoObjectWillChange` (three posts: 3 sends today, 0 after) and `testSyncCompleted_unchangedNonEmptyAnswer_sendsObjectWillChangeOnce`. Revert-check: the equality guard in each `publish(_:readGeneration:)`.

- `ConversationRowViewTests`, beside the `previewText` cases (:220-226): `testPreviewText_snippetPastTheCap_returnsAPrefixWithinTheCap` (10,000 characters) and `testPreviewText_snippetUnderTheCap_isUnchanged` (300), Revert-check: the cap in `ConversationRowPolicy.previewText(snippet:)`; `testPreviewText_emojiStraddlingTheCap_isNotSplit`, Revert-check: a cut at a UTF-16 offset in place of `prefix(_:)`. `ConversationRowLayoutTests.testRowHeight_tenThousandCharacterSnippet_matchesTheTwoLineRow`, HONEST SCOPE: it passes today, and a height cannot show the layout cost.

- `ConversationSearchServiceTests`: `testDebouncedChange_lookupAnswersInsideTheGrace_firesOneChangeWithCardAddressesSet` and `testDebouncedChange_lookupAnswersAfterTheGrace_firesTheChangeThenTheCardChange`. Revert-check: the hold in the debounced-text change (firing `onDebouncedSearchTextChange` before the lookup gives the first test two callbacks). Keep the superseded-query test and extend it to a text changed during the grace. These need a test clock that returns at once for the debounce and parks only the grace (`FakeSyncClock` parks nothing, `ParkedSyncClock` everything). Update the `clock.sleeps` pin (:33) and the `onCardAddressesChange` counts (:68, :95, :105) deliberately; never loosen them.

- `ConversationListViewModelScanTests.testSearch_cardLookupAnsweringAtOnce_listsTheStoreOnce`, with `ListingCountingGateContext`: one listing, two today. Revert-check: the same hold.

- Step 4: a new `ConversationListChatDestinationSourceTests` (`repositorySource(_:)`), `testIOSList_chatDestination_capturesOnlyTheStoredDestination`: the destination closure's capture list names only the stored object, and the forward closure captures it alone. Revert-check: the inline `{ conversation in ChatView(..., makeForwardComposeView: { context in ComposeView(..., deps: deps) }) }`. HONEST SCOPE: from source; that SwiftUI then skips the chat is shown by Instruments and the macOS probe.

**Measure.**

- Step 1: `objectWillChange` sends over three quiet `.syncCompleted` posts: 3 before, 0 after.

- Step 2: rerun the sidebar text measurement with 10k previews: 33 rows mount in 70 ms before, about 25 ms after (its 1k figure). In the app, a signpost around the sidebar's first layout over a store of long bodies.

- Step 3: `ListingCountingGateContext` listings per debounced card-matching query: 2 before, 1 after. In the app, on a large store, a signpost from the debounced text to `finishScan`'s publish, and a count of grace overruns.

- Step 4's gate: Instruments' SwiftUI template on the iOS simulator, Release build, a chat open. Over 3 quiet syncs, `ChatView`, `ChatMessagesView` and `ChatReplyBar` bodies run about 2 times each per sync before step 1 and 0 after. Then new mail in another listed conversation: 1 each means build step 4 (0 after it); 0 means drop it.

[Evidence for 2.16](performance-review-2026-12-evidence.md#pr-2-16)

<a id="pr-2-17"></a>

### 2.17. Sync stops reading free space on the main thread, caching Gmail answers, and asking for token refreshes that change nothing

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | sync-run-4 (confirmed), sync-run-5 (corrected), sync-run-6 (confirmed) |

**What goes wrong.** Each sync run reads free space twice on the main thread. In the installed TestFlight Mac app's unified log a read held it 7 to 29 ms, and 72 ms on the first run after a display wake (log spans, so lower bounds; a standalone unsandboxed probe gives 7.4 ms median, 19 ms first; iOS not measured): with runs 60 s apart in front, two stalls a minute, each enough to drop 1 to 3 frames of an overlapping scroll at 120 Hz. From 300 s to 60 s before each token's expiry, every Gmail request wave runs a refresh round that GoogleSignIn answers with the token it already holds: 7 and 8 rounds in the field log's two complete token hours (Mac), each making its requests wait on five main-thread hops and republishing an unchanged token, which invalidates `ContentView` and `MacMailboxView` (`ConversationListView` on iOS); the per-round cost was not measured. The read session also permits Gmail responses up to about 1 MB, including small attachment downloads, to be stored in `URLCache.shared`. Actual cache writes in the shipping app were not counted: a macOS loopback probe with the read session's exact settings and Gmail's `Cache-Control: private` (from two public 2021 recordings of Gmail 200s) stored every one, 12.7 KB of disk per 4.4 KB body, and none of the field log's 2,695 Gmail answers in 10.95 h hit the cache. That request rate extrapolates to about 5,900 answers per day. Cacheable responses can displace remote images or leave an extra copy of mail in the shared 20 MB cache until eviction or sign-out. Only the stall can be felt.

**Why.** `SyncEngine` is `@MainActor` (SyncEngine.swift:65) and calls its synchronous `availableStorageBytes` (default `StoreVolumeFreeSpace.availableBytes()`, :186, whose `volumeAvailableCapacityForImportantUsageKey` at StoreVolumeFreeSpace.swift:24 is a CacheDelete query) in `storageAdmission()` (:605) before every run, and in `recordRunFinished` (:501) after every successful one, evaluated as an argument although `SyncStorageBackoff.liftsInsufficientStorageBanner` returns true without it when no full-disk stop is outstanding (SyncStorageBackoff.swift:95). `TokenManager.CachedToken.isExpiringSoon` is true from 300 s before expiry (TokenManager.swift:213) and sends `getCurrentToken` (:317) to `refreshToken()`, but GoogleSignIn 9.0.0 refreshes only within 60 s (`kMinimalTimeToExpire`, GIDGoogleUser.m:54); `adoptTokens` caches the same token again (:565) and publishes it with no equality check (:577-581), and the coordinator keeps no result (:86-89), so the next request repeats the round. `GmailAPIClient.createSession()` (GmailAPIClient.swift:142-149) keeps the default configuration's `URLCache.shared` and sets only `.reloadIgnoringLocalCacheData`, which stops reads, not writes; the send and transfer sessions copy it (:196, :223).

**The change.** Three independent commits. Free space goes first if the PR is split: it alone has a measured cost a user can feel.

1. `SyncStorageBackoff.liftsInsufficientStorageBanner` takes `availableBytes: @autoclosure () -> Int64?` and evaluates it only past its `consecutiveFailures > 0` guard. `SyncEngine.recordRunFinished` keeps its call site, stays synchronous and stays before `endRun` in `runSyncTask` (:454-456).
2. `SyncEngine.storageAdmission()` reads first, off the main actor, as `AttachmentDownloader` does (:485): `let bytes = await Task.detached(priority: .utility) { [availableStorageBytes] in availableStorageBytes() }.value`, then `storageBackoff.admitsRun(now: clock.now(), availableBytes: bytes)`. The `storageStateGeneration` capture and the `isBoundaryHeld()` check stay after `admitsRun`, so an account transition during the read is still seen; the injected closure stays synchronous. `recordRunStoppedOnFullDisk` (:546, full disk only) keeps its read. `StoreVolumeFreeSpace` and the 200 MB floor do not change, so the launch notice and the reset refusal still agree with the gate. Caching the reading would not help: runs are 60 s apart.
3. Correct "Reading free space costs nothing" (SyncStorageBackoff.swift:12-14): the read is a CacheDelete query of several milliseconds; the gate needs no backoff because a refusal fetches nothing.
4. `GmailAPIClient.createSession()` sets `configuration.urlCache = nil`, with the why: Gmail answers `Cache-Control: private`, which URLCache stores even under `.reloadIgnoringLocalCacheData`. `createSendSession(basedOn:)` and `createTransferSession(basedOn:)` inherit it; an injected session is untouched. Keep `URLCache.shared.removeAllCachedResponses()` in `AuthSession.clearMailDerivedCaches` (AuthSession.swift:1128): the image and Drive session still uses that cache, and earlier builds' entries stay until a sign-out or eviction.
5. `TokenManager.CachedToken.isExpiringSoon`'s margin becomes 60 s, GoogleSignIn's `kMinimalTimeToExpire`, with the why: until then `refreshTokensIfNeeded` hands back the cached token, so the token sent is the same either way. No memo, no new state. `cachedReplacement(for:)` then returns a non-rejected token with 60 to 300 s left at once, the token a refresh would have returned. Optional, same commit: skip the main-actor publish in `adoptTokens` when `authSession.accessToken` already equals `access`, inside the existing epoch and cached-token checks.

**Rules it must keep.**

- account-boundary.md:9: `runSyncTask` records the full-disk state before `endRun`, never after.

- account-boundary.md:17: no new token-producing path; the epoch snapshot, the epoch-gated `adoptTokens`, the publish's re-check of epoch and cached token, single flight per epoch, `refreshWaitDeadline` and the 401 path (`refreshToken(rejecting:)`, `cachedReplacement`, the forced refresh) stay as they are.

- account-boundary.md:29: a sign-out still empties `URLCache.shared`.

- outbound-send.md:7: the send session keeps no connectivity wait, `sendResourceTimeout` and the file upload; only its cache object changes.

**Tests.**

- `SyncStorageBackoffTests.testLiftsInsufficientStorageBanner_withNoStopOutstanding_takesNoReading`: an argument that counts its evaluations stays at zero. Revert-check: the `@autoclosure` on `SyncStorageBackoff.liftsInsufficientStorageBanner(availableBytes:threshold:)`.

- `SyncEngineStorageAdmissionTests.testRecordRunFinished_withNoStopOutstanding_readsNoFreeSpace`: a counting `readingAvailableBytes` is read zero times. Revert-check: the deferred reading `SyncEngine.recordRunFinished` passes through that `@autoclosure`.

- `SyncEngineStorageAdmissionTests.testStorageAdmission_readsFreeSpaceOffTheMainThread`: the closure records `Thread.isMainThread` on the existing below-threshold path. Revert-check: the `Task.detached` in `SyncEngine.storageAdmission()`. `testRecordRunFinished_afterAFullDiskStop_keepsTheBannerUntilSpaceIsFreed` (:147) stays green.

- `GmailAPIClientRetransmissionTests.testProductionSessions_keepNoURLCache`, beside the send-session test at :482: `GmailAPIClient(tokenManager: MockTokenManager())`'s `session`, `sendSession` and `transferSession` configurations have `urlCache == nil`. Revert-check: `configuration.urlCache = nil` in `GmailAPIClient.createSession()`. HONEST SCOPE: pins the configuration, not Gmail's header or CFNetwork's decision to store.

- `TokenManagerCacheTests.testCachedToken_withTwoHundredSecondsLeft_isServedWithoutAskingTheRefresher`: adopt a token with 200 s left, set `MockTokenRefresher` to hand that token and expiry back, call `getCurrentToken()` ten times: `callCount == 0`, every answer the cached token. Revert-check: the margin in `TokenManager.CachedToken.isExpiringSoon` (at 300 s the refresher is asked ten times). Move `testExpiringSoonCachedToken_triggersRefreshInsteadOfServingStale` (:178) from 60 s to 30 s and correct its "5-minute window" comment.

**Measure.** Free space, on the installed Mac app before and after the TestFlight build that carries it: `/usr/bin/log show --last 10m --predicate 'process == "MushMail" AND subsystem == "com.apple.cache_delete"'`, counting `CacheDeleteCopyAvailableSpaceForVolume ENTRY, volume: /` per run by thread ID. Before: two per run on the main thread (the TID that logs AppKit lines), 7 to 29 ms each. It worked when there is one per run, on a pool thread. Cache: repeat the 100-response cache-policy measurement with the fixed configuration: 100 stored (+1.27 MB) before, none after. Token: the new test is the measurement, ten refresher calls before and zero after; the rounds leave no unified-log line.

[Evidence for 2.17](performance-review-2026-12-evidence.md#pr-2-17)


## Phase 3 · Sync, CPU and storage

CPU, network and store work paid during sync, ingestion, maintenance and large-chat reads.

<a id="pr-3-1"></a>

### 3.1. Skip discarded rollup text and bound large-chat rollbacks

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | sync-persist-1, single-rollup-main |

**The change.** In `MessagePreviewText.conversationPreview` in `Message+Extensions.swift`, return the nonblank cleaned snippet before compacting chat text. Preserve forwarded-subject and newsletter precedence and all blank fallbacks. Swift evaluates the current arguments eagerly. The losing compaction costs about 0.03 ms for a one-line message and 0.6–2.4 ms for a multiline message every time a rollup walks the chat.

Land the selector first. Then use the existing partitioned snapshot reader for the rare single-chat rollups that block the main actor in Edit and resend, pre-send rollback, forward recovery, and the shared paths that reconcile a missing, superseded or rehomed optimistic message. Forward recovery can hold the main actor through `performAndWait` on a private context. In `ConversationRollupBoundedReader`, count the indexed conversation column, and perform stored existence reads as object-ID fetches with limit one and the existing pending-row exclusions. Return the snapshot actually applied to rollback. Read its last-message date and use a bounded indexed lookup for the superseding message. Keep pending changes in the superseding-message query, capture the prior archive state before recomputing the rollup, and preserve optimistic inserts, moves, deletions and the fallback walk on a failed read.

**Tests and measurement.** Count compactor calls for a nonblank cleaned snippet (one → zero). Reverting the early return must fail that check. Compare all blank, forward and newsletter combinations. Compare snapshots with the existing walk on a SQLite store with pending changes. Assert the count is index-covered and the existence probes retain LIMIT 1. At 2,000 messages, the standalone rollback harness after the selector fix measured 41 ms warm and 320 ms cold for a walk against 1.6 ms and 11 ms for the bounded path. Confirm registration counts and main-thread time through Edit and resend and rollback before accepting the latter change.

**Sequencing.** Land the cheap preview selector before the smaller re-list pages in 3.9.

**Depends on.** No prerequisite.

[Evidence for 3.1](performance-review-2026-12-evidence.md#pr-3-1)

<a id="pr-3-2"></a>

### 3.2. Reduce repeated text processing during ingest

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | sync-persist-4/6/8, lens-cpu-alloc-2/3 |

**The change.** In `PlainTextSignatureRemover.evaluateLine`, guard each fragment regex with a literal NSString search on the same lowercased line. Keep the existing regex for hits, including its behavior on combining marks. Pass `processedMessage.plainTextBody` as the preview classifier's `extractedText` in `MessageProcessor.isNewsletterOrPromotion`. Keep `bodyText` sourced from `content.plainText` so HTML-only mail avoids a second parse without changing the classifier's inputs. In `RawEmailSourceSanitizer`, lazily count leading headers and return early for zero before scanning or lowercasing the body.

Make `HTMLEntityDecoder` deterministic. Use ordered named, numeric and hex tables, with the ampersand last among named entities. Skip replacement when there is no possible entity, and run the character cleanup only when the input contains one of its target scalars. Keep the joiner policy from 1.7. The present dictionary order makes nested entities vary by process. Pin the chosen one-level named decoding for nested input. This PR owns the decoder edit also identified during row mapping.

**Tests and measurement.** Compare outputs with the golden corpus plus bridged strings, combining marks, nested entities, ordinary replies, signature-like lines and MIME boundaries. Use a counting seam on the HTML-only path to distinguish reuse from a second parse. Reverting the entity order should expose process-dependent nested decoding. Compare optimized runs per call. The standalone decoder cost 2.5–6.1 ms per 20 KB without entities and 0.04–0.35 ms with the guards. The literal guard reduced signature-removal time by 65–75% on the measured cases. Keep CPU comparisons separate from the reduced number of calls in 3.1.

**Depends on.** Follow 1.7's decision on preserving joiners.

[Evidence for 3.2](performance-review-2026-12-evidence.md#pr-3-2)

<a id="pr-3-3"></a>

### 3.3. Short-circuit expensive searches in the two mail classifiers

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | summary-cards-1, chat-bubbles-4, summary-cards-2 |

**The change.** Both `EmailPreviewClassifier` and `RichContentClassifier` scan the entire input separately for many ASCII patterns. On the verified needle lists, a fast search for a byte sequence can prove absence. Confirm candidate hits with the current Foundation search so each supported OS retains its matching semantics. Fall back for noncontiguous storage or needles outside the verified set. Exclude semicolon and grave accent even from the case-sensitive fast path because Unicode canonical equivalents can match those ASCII characters. Restrict case-insensitive counting to verified ASCII needles and ASCII surroundings. Exclude needles containing s, k or f from that fast path because of Unicode folding. Use the original range loop for ambiguous cases. Check the Apple sender before scanning for Apple's notification phrases. The separate link-preview stripping test may skip its original loop only on a verified miss for the shorter folded marker `apple-rich-lin`. Preserve thresholds, route selection and the load-time recheck.

**Tests and measurement.** Inject the confirming search into the helper to assert an eligible miss skips it. Reverting that shortcut must fail the call-count assertion. Compare complete classifier outputs with the old implementation on multilingual, decomposed, marked and HTML fixture inputs, including adjacent Unicode marks and folding exceptions. Keep a reduced scalar sweep in the default suite and the exhaustive sweep in the performance suite. Amend `docs/contracts/mail-content.md` to record why byte-for-byte equivalent classification keeps both derivation epochs. Any changed output requires normal versioning. On 100 KB standalone newsletter fixtures, the second verifier measured preview classification at 128–136 ms before and 12–17 ms after the proposed change. On the corresponding 100 KB fixtures, the rich-content classifier took roughly 67–73 ms before and 4–13 ms with the proposed change. A synthetic personal thread reduced to a 1 KB newest reply took 1.8 ms before. Measure both independently on device and during cold card construction.

**Sequencing.** The invite gate in 2.13 and this change affect the same cold-card path. Remeasure it after both changes.

**Depends on.** No prerequisite.

[Evidence for 3.3](performance-review-2026-12-evidence.md#pr-3-3)

<a id="pr-3-4"></a>

### 3.4. Let history echoes pass without rewriting unchanged messages

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | lens-coredata-2, history-label-marker |

**The change.** `LabelOperationProcessor.process` can assign an existing unread value and still track its conversation for a rollup. Guard every system flag, UNREAD assignment and user-label relationship mutation by the value actually stored. Only update fast inbox indicators and return a conversation ID when the item changes a row. Keep tracking real changes, including STARRED, user labels and excluded-mailbox deletions. Preserve error handling, duplicate label rows, cursor advancement and repair/save ordering.

The age-only shield for a pending local action is intentional. After 30 minutes a contrary change can briefly show through until an action drains. Filtering the whole history item by live targets can permanently lose a Gmail Trash or other unrelated update when the cursor advances. Keep the age-only rule and the separate live-action protection in reconciliation.

**Tests and measurement.** Add SQLite history tests for already-read, already-archived, already-present user labels and mixed real changes. Assert no updated message and no tracked conversation for the pure echoes, and correct tracking for writes and deletions. Run an echo-only incremental slice and verify its cursor advances. Reverting the change guard must report work on that same slice. An isolated Core Data probe found equal assignments dirty both rows and produce UPDATE statements and a save notification even when changedValues is empty. Compare SQL updates, rollup calls and inbox reloads on the fake. Model the 31-minute opposite-label case separately.

**Depends on.** Rebase on 1.10, which also touches history label processing. Preserve the Mac's approved quiet-run rule.

[Evidence for 3.4](performance-review-2026-12-evidence.md#pr-3-4)

<a id="pr-3-5"></a>

### 3.5. Remove the recurring draft sweep and let daily maintenance finish

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | actions-maintenance-1/2/3/5 |

**The change.** Remove `removeDraftMessages` and its fallback from `DataCleanupService.maintenancePasses()`. The current model's writers already exclude these drafts. The cleanup does a full message-table scan under an exclusive transaction every time, about 0.42–0.45 seconds cold in a 16,300-message standalone store. Keep the store-attached guard and the per-pass save/rollback boundaries.

Let daily analyze and cleanup wait behind an admitted maintenance operation in `StoreMaintenanceCoordinator`. The existing six-hour opportunistic job may still skip a busy coordinator. Use the existing cancellation-aware account gate and at least utility priority for the admitted operation. Mark the incremental cleanup schedule after a completed daily cleanup, leaving a failed or cancelled job eligible. The field trace showed both Mac jobs starting together. The admission code predicts one refusal in that case. The release log omitted the coordinator's refusal event.

**Tests and measurement.** In `ScaleQueryPlanTests` under `--performance`, record the production cleanup plans and fail on a full ZMESSAGE scan in both statistics states. Reinstating the sweep must fail that test. In coordinator tests, run two daily jobs across an explicit gate and cancel a queued job at account transition. Verify both valid jobs complete serially, only completed cleanup advances the schedule, and the opportunistic job still returns when busy. Compare maintenance hold durations and actual analyze completions on the next daily cycle.

**Depends on.** No prerequisite.

[Evidence for 3.5](performance-review-2026-12-evidence.md#pr-3-5)

<a id="pr-3-6"></a>

### 3.6. Reuse Contacts photo misses and resolve ambiguous cards consistently

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | contacts-2/8/4 |

**The change.** `ContactSearchService.photosFromEmailIndex` currently picks the last card with a thumbnail when several cards list an address. The name lookup can pick a different card. Fast-path photo batches only for a single unambiguous card. Let duplicate cases use the same authoritative lookup as the avatar and name. Record a generation-scoped miss only when a successful full-access read positively finds no card. Keep an empty index inconclusive. In a small batch, only a successful empty predicate result for a non-Gmail address proves a miss. Limited access, denial, read failures and a changed generation must leave the lookup eligible. An address on a card without a photo is still a match.

Add a metadata-free `ContactEmailIndexWalk` interval at index construction. The synthetic indexing loop took 5.8 ms at 5,000 cards, but omitted the actual Contacts store read. Only consider moving the walk off the resolver actor if a real-device walk blocks lookups for roughly 100 ms or more. That change would need cancellation and account-close draining. Leave the 14 ms per 5,000 cards of normalization in link-store adoption until that code is otherwise opened.

**Tests and measurement.** Use a counting contact reader and a 30-address batch. Proven misses should trigger zero subsequent predicate searches. Reverting miss recording must restore one per missing address. With two cards sharing an address, assert the displayed name and photo come from the same selection even if only the other card has a photo. Change permissions and the index generation mid-read and assert no stale negative result survives. Record the interval on a permitted test device with aggregate timing only.

**Depends on.** No prerequisite. The signpost also supplies the baseline for To-field autocomplete.

[Evidence for 3.6](performance-review-2026-12-evidence.md#pr-3-6)

<a id="pr-3-7"></a>

### 3.7. Remove photo lookups from message persistence

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Low | S | iOS and Mac | contacts-3, launch-store-1/2 |

**The change.** `MessagePersister.createNewMessage` queues a detached Contacts photo prefetch for all participants of every inserted message, including unseen list mail. Remove that request and its injection point. Visible avatars and the list batch already request photos. Keep the post-save Person invalidation that signals a changed From header. Preserve Core Data's normal relationship setter. A standalone probe at 20,000 messages found the setter can register the whole related chat, but a primitive assignment returned stale inverse counts and broke cascade behavior.

**Tests and measurement.** Before the edit, count persistence-triggered prefetch calls for 20 inserted fake messages. After the edit expect zero. Check that the first visible avatar still loads a photo through its existing path and a sender-name edit still invalidates the row. Add the large-chat insertion case to `ScaleHubFaultTests` under `--performance` to document the current inverse-fault cost, with a strict expected failure if the budget is exceeded. Keep that observation separate from any claim about elapsed sync time.

**Depends on.** No prerequisite.

[Evidence for 3.7](performance-review-2026-12-evidence.md#pr-3-7)

<a id="pr-3-8"></a>

### 3.8. Skip full fetches for messages deleted in the same history slice

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Low | S | iOS and Mac | sync-run-7, sync-persist-5 |

**The change.** At both return points of `HistoryCollectionPhase`, subtract IDs explicitly deleted in the collected slice from the IDs to fetch. Use the same helper for normal completion and a page-limited continuation. Preserve the records for deletion processing, the cursor, continuation and the rule that a destructive slice holds its save. A delete in a future slice still needs the ordinary 404 path. Field summaries showed 13 HTTP 404s within GET bursts in the sampled day. They contain no message IDs or history record types, so the attribution to same-slice deletion is inferred.

**Tests and measurement.** In `FakeGmailIncrementalSyncTests`, deliver and delete one message before sync. Its full-GET count should change from one to zero while the cursor and final store stay correct. Revert the subtraction to verify it fails. Inject a separate 404 on a genuinely fetched ID to retain end-to-end coverage. Exercise a deletion at the page-limit return in `HistoryCollectionPhaseIntegrationTests`. Record the same-slice rule in `docs/contracts/sync.md`.

**Depends on.** No prerequisite.

[Evidence for 3.8](performance-review-2026-12-evidence.md#pr-3-8)

<a id="pr-3-9"></a>

### 3.9. Save paged re-lists after each 100 IDs

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | S | iOS and Mac | sync-persist-3 |

**The change.** Initial sync and history recovery currently wait for an entire 500-ID listing page before saving, checkpointing and releasing its objects. Give the `MessageIDPageStream` created by `MessageListPaginator.fetchAndProcess` an explicit 100-ID listing size and use the same value in the two progress calculations. Keep the 50-ID fetch batches, existing commit boundary, page-token checkpoint, rollback and the defaults of other stream callers.

**Tests and measurement.** With 250 fake messages, expect the first page completion after 100 processed IDs and three list calls in total. Removing the page-size argument must restore the single 250-ID page. Exercise cancellation and resume before and after page completion, including a save failure. The model put time to first save at 12–36 seconds for 500 and 2–8 seconds for 100. It estimated up to 7% additional total wall time from more list calls and rollups. Measure both first save and full completion on the same seeded simulator account before accepting the tradeoff.

**Depends on.** Land 3.1's early preview return first. Shorter pages revisit chat rollups more often.

[Evidence for 3.9](performance-review-2026-12-evidence.md#pr-3-9)

<a id="pr-3-10"></a>

### 3.10. Cover per-chat reads with model 11 indexes

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | lens-coredata-1 |

**The change.** Create an index-only Core Data model version. Replace the model-10 conversation/date index with a newly named covering index on conversation, internalDate, id, hasDraftLabel, hasSpamLabel, hasTrashLabel, localModifiedAt and isUnread. Add a second index on conversation, senderEmail, senderName, internalDate and isFromMe. Update the current-version marker, Message's version hash modifier and migration expectations. The production transcript, rollup and sender queries retain their current order, tie breakers, pending overlays and pagination.

**Tests and measurement.** Capture production fetch plans against the scale store under `--performance`, with and without ANALYZE. Require covering-index reads with no temporary sort on the target count and page queries. Reverting the indexes should fail those structural assertions. Open a realistic v10 store through the v11 migration and verify messages, attachments, history token and page order survive. Measure cold migration, resulting store size and ingest write time alongside the lookup improvement. A standalone 20,000-message chat's cold query sequence took 1.8–2.7 seconds before and about 3 ms with the proposed indexes. In the 100,000-message model-10 fixture the migration took about 2.7 seconds and the store grew about 8.5 MB. A phone migration remains to be timed.

**Kevin decides.** Approve the one-time index migration after seeing launch time, free-space impact and write overhead on a representative iPhone. Coordinate other already-approved model changes before freezing v11.

[Evidence for 3.10](performance-review-2026-12-evidence.md#pr-3-10)

<a id="pr-3-11"></a>

### 3.11. Pace Gmail GETs using the project's effective unit allowance

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Medium | M | iOS and Mac | pacer-quota |

**What goes wrong.** `MessageFetchPacer` charges one token for any GET and permits 40 requests/second. Gmail publishes 60 units for full/raw GETs, 20 for minimal/metadata GETs, 5 for a list and a standard allowance of 6,000 per user per project per minute. The field analysis found one inferred minute over that limit and no recorded quota refusal. Effective project settings determine whether adding waits now would benefit users. [Google's Gmail quota table and rollout](https://developers.google.com/workspace/gmail/api/guides/quotas)

**The change.** If enforcement warrants it, keep today's request bucket, concurrency recovery, Retry-After handling and batch ladder. Add a rolling 60-second ledger for paced GETs with an initial 5,000-unit allowance, reserving the remaining 1,000 for other callers. Charge by requested format. Recheck room after every wait. Expire entries, bound clock-change waits and reset state at the account boundary. App refresh records its charges without waiting for minute capacity. After the three listings nominate the minimal GETs and before dispatching them, check the required units against the remaining allowance. If the pass must defer, keep its completed timestamp unchanged. The client already recognizes rate-limit 403s. A 5,000-unit token bucket continuously refilled at 83 units/second could spend almost 10,000 in one rolling minute.

**Tests and measurement.** Use `MessageFetchPacerTests` with a fake clock and mixed 20/60-unit calls. Require at most 5,000 paced units in every rolling minute of 300 foreground GETs, correct cancellation, a clock rollback and immediate app-refresh admission. Removing the window must fail the former assertion. Measure catch-up completion time as well as refusals. Large catch-ups can take longer even if the pacing is correct.

**Depends on.** 1.13 removes repeat full GETs for unsaved inserts. 1.15 makes a clean reconciliation cost only 15 units. Recompute the observed minute peaks after both.

**Kevin decides.** Check the project's effective quota and tier in Google Cloud before April 1, 2027. Enable proactive pacing if the lower limit applies, or retain present catch-up speed and engage it after an observed rate-limit response.

[Evidence for 3.11](performance-review-2026-12-evidence.md#pr-3-11)


## Phase 4 · Optional changes

Each option has a measurement or product decision that determines whether to implement it.

<a id="pr-4"></a>

### 4. Optional changes and when to make them

| Severity | Effort | Platforms | Items |
|---|---|---|---|
| Low | S per change, M for streamed MIME | iOS and Mac | Snapshot lifetime, quiet sync, draft saves, unchanged writes, row costs, transport, MIME, group sender reads |

These are independent options. Take one alongside related work when its measurement justifies the diff. The evidence file includes the lower-value leads discarded within each cluster.

| Candidate | Implementation and acceptance condition |
|---|---|
| Snapshot cache | In `RenderedMessageCache.estimatedSizeBytes`, count HTML shared between the wrapped preview and its snapshot model once. Keep counting a fallback payload with no shared HTML. With a fixed byte limit, two fixtures that fit should both survive. If Kevin chooses a longer freshness window, give `EmailPreviewSnapshotCache.load` a 30-day creation-age ceiling while retaining the seven-day inactivity sweep, size cap and completeness checks. Test hits at six and eight days for a frequently viewed card, expiry at day 31, and eviction of an unviewed card after seven days. Consider keeping native render models across memory trims only if remounts still exceed a frame after PR 3.3 and the relevant memory contract is amended. |
| Quiet sync with a chat open | `VirtualScrollState.validateWindowAfterSync` re-reads IDs and counts. Measured costs were at most 0.6 ms for ordinary windows and 10–37 ms for a 5,000–20,000-message chat. Skip only a new completion-triggered read when a previous validation succeeded and no relevant change or store save intervened. Snapshot the store-save count before the fetch, invalidate on relevant view changes, cleanup and resume, and preserve validation already owed, retries, and an intervening save. Two quiet syncs should produce one read. Test a save during validation and the subsequent mandatory recheck. |
| Draft saves during scrolling | Use the same main dispatch queue as Compose for the reply text's 350 ms debounce in `ChatViewModel`. A run-loop timer can wait until tracking finishes. The benefit is a shorter loss window if the process crashes during a long scroll. In a hosted test enter tracking mode after typing, observe the save beginning during tracking, then reopen and read the saved draft. Routine quit already drains drafts. |
| Unchanged Core Data writes | In `FullEmailOpenSession.updateBodyStorageURIIfNeeded`, assign only changed URI or eviction values. In `GmailSendService`, compare thread ID and attachment upload state before assigning. Keep the orchestrator's completion calls and legitimate writes. An already-current reader or text-send fixture should cause zero commits on an otherwise clean view context. A genuinely changed file, thread or upload state must still persist, including retained-commit paths. |
| Repeated work in transcript rows | Reuse bounded, synchronized timestamp formatters keyed by calendar, time zone and locale. On the Mac replica a label falls from roughly 0.21 ms to 0.006 ms. Verify time-zone, locale and relative-date output. For attachment paths, use a hex table over the existing digest prefix and extract the stored filename stem without filesystem resolution. Compare known stored paths byte for byte and remeasure the six-photo grid. The twenty-row reply-target fetch costs less than a millisecond per chat open and earns no change. |
| Google Docs links detected only after normalization | A fast rejection before `SharedDocumentLinkExtractor.bubbleLinks` would skip costly detector passes for ordinary text, but it would also suppress the card for some percent-encoded or Unicode hosts. Make that change only with the product decision below. Check normal links, encoded hosts and identical routing at initial mount and after the body loads. |
| Dropped connection during a GET | Four field incidents each incurred about 1.2 s of avoidable retry delay after the transport reported a lost connection. In `GmailAPIClient.performRetryingRequest`, retry the first eligible idempotent read-session GET at once on `URLError.networkConnectionLost`, after checking cancellation. Retain normal jitter/backoff on repeated loss and the current policy for transfers and writes. A fake clock should record zero sleeps for one dropped GET and a normal delay for a second failure. Check that sends, non-GETs and cancelled tasks cannot enter this path. |
| Delivery unknown after stale send connections | Five field sends in 14 hours produced no reused connections or failures. Count reused-connection send failures over a longer local sample before changing transport. If they occur, build a fresh URL session from the send configuration before the transmission barrier. All permitted attempts of that send share it. Invalidate it on barrier failure and final completion. Exercise two distinct sends, a 401 then success, cancellation before admission, and an ambiguous post-barrier failure with zero retransmissions. Keep the cache policy from PR 2.17. The verifier's transport replica found neither flush nor reset prevented connection reuse. |
| Large outgoing attachments | An optimized allocator probe at a 25 MiB attachment budget reached about 94 MiB above baseline and kept 34 MiB through upload. If device measurements justify it, release the MIME buffer once the upload file is written, use mapped attachment reads where appropriate, and append base64 to the MIME in bounded chunks. The same replica peaked near 35 MiB with these changes. Require identical multipart bytes, chunk-boundary and multi-attachment tests, and an observed deallocation before the upload handler begins. Preserve PR 1.16's directory cleanup and the existing barrier, error classification and retransmission policy. |
| Large group sender reads | Only store lead C remains optional. After PR 1.14, profile group windows that register many recipients just to display one sender. Fetch From participants in one indexed batch for the window, prefetch their people, and fall back for missing or unsaved rows. Compare all row models to the single-row mapper. In a SQLite fixture with 40 rows and 20 Cc participants per row, expect roughly 40 registered participant objects instead of 840. Skip if the mapping change already meets the budget. Store lead E belongs to PR 1.15. A, B, D and F have no separate implementation. |

**Kevin decides.** May a frequently viewed snapshot keep a potentially stale image for up to 30 days, with a seven-day inactivity limit? Should a Google Docs or Drive link whose host becomes recognizable only after normalization still receive a card? Retain the current seven-day freshness limit and existing link recognition unless those decisions change.

**Depends on.** Each option has its own prerequisite in the table. Complete the earlier correctness and measured latency work first. The resource and polling measurements support retaining the app's normal foreground sync and required list prune.

[Evidence for 4](performance-review-2026-12-evidence.md#pr-4)


## Refuted, decided or left out

Clusters or parts the verifiers recommend against building:

- **recon-pace** (lens-idle-growth-1, -2). A slower or adaptive pace for label reconciliation. PR 1.15 subsumes it: the expected drift-free pass falls from 101 requests to 3, and its 20-minute TTL is kept.
- **store-leads.** A, B, D and F are dropped: the review found no material user-visible cost, and none is worth an index. E rides with PR 1.15. C is optional and is in phase 4.
- **stale-connection-retry.** The `MessageFetcher` ladder change and the `systemDidWake` flush are dropped. Only the read-session GET fast path is kept, in phase 4.
- **label-recon, sync-run-9.** The 5-minute attempt stamp is dropped. Once PR 1.15 lands, a repeated pass costs about three lists.
- **sync-not-started, sync-run-8.** Left out of PR 1.4. Clearing `lastSyncTriggerAt` would break sync.md's cadence and flap rules, and a narrower exemption needs Kevin's OK.

Items verified as refuted, duplicate or not worth a change, with the verifier's reason:

- **inbox-6** (name-flips, PR 1.5): duplicate, severity medium. Same path as contacts-6: displayNameForNavigation is resolvedDisplayName for a non-list (ChatViewModel.swift:370-379), set only when the load lands (2396); that load reads the snapshot before any cache lookup (ParticipantLoader.swift:244-279); only the avatar reads loaded ?? cached (ChatHeaderPolicy.swift:68-73, ChatView.swift:305-314). Same fix.
- **memory-images-9** (card-images, PR 1.12): duplicate, severity low. Same defect, path and evidence as summary-cards-8: EnhancedImageCache.set, DiskImageCache.save(_ image:) always JPEG, alpha flattened onto white, later disk loads draw the white box. My macOS probe of the app's decode and jpegData shim confirms it.
- **chat-transcript-1** (row-mapping, PR 1.14): duplicate, severity medium. Message+Extensions.swift:358-362 compute every signal, the date scan included, before the branches at 364-385; the date signal can change the answer only with a calendar attachment (368, 377) or with the invite prefix and structure (385). The reorder (Google marker; prefix; false without attachment or prefix; structure; true on attachment and prefix-or-structure; false unless attachment or prefix-and-structure; then …
- **chat-bubbles-3** (row-content-after-mount, PR 2.1): duplicate, severity medium. The same mechanism as forward-2, and every cited line holds: the forwarded early return keeps the pill until the load publishes (MessageDisplayPolicy.swift:263), the bubble holds a forward off the preview card (MessageBubble.swift:91), a new view model starts with forwardedDisplayContent nil and hasLoadedContent false (MessageBubbleViewModel.swift:11-13), only own forwards carry a summary on the row …
- **summary-cards-4** (card-mount, PR 2.2): duplicate, severity medium. The mount path is lens-swiftui-3's: placeholder at 160 (EmailContentSection.swift:117-124), eleven actor calls (EmailPreviewPipeline.swift:111, 125, 151, 163; EmailPreviewSourceLoader.swift:113, 116, 126, 144, 162), snapshot at 180 with fourteen awaits (EmailPreviewSnapshotView.swift:137, 206-283). Its own point holds: CanonicalEmailContentLoader.canonicalHTMLSource (425-439) lower-cases the body and runs three …
- **memory-images-3** (card-mount, PR 2.2): duplicate, severity medium. EmailPreviewSnapshotView makes a new view model per mount (18, 38-40) at displayHeight 180 (137). loadSnapshot, on the main actor (181), awaits fourteen times on EmailPreviewSnapshotCache and RenderedMessageCache; the cache's load reads the JPEG and its JSON from disk and rewrites both dates (EmailPreviewSnapshotCache.swift:178-195; only incomplete snapshots have a memory tier, 169-177); PlatformImage(data:) is made …
- **lens-main-thread-5** (card-mount, PR 2.2): duplicate, severity low. As summary-cards-7 for the decode (EmailPreviewSnapshotView.swift:253, first drawn at 91). EmailPreviewSnapshotCache.load checks and reads both files, decodes the JSON and rewrites both modification dates (178-195; touch at 385-387) on the cache's actor at every load, and keeps no decoded image. The touch orders the hourly cleanup's 50 MB size cap and its 7-day age rule (396-443); load itself refuses a snapshot …
- **chat-transcript-2** (chat-open-delay, PR 2.3): duplicate, severity medium. Same defect and evidence as lens-swiftui-2, re-opened at HEAD: the 0.15 s constant (Constants.swift:399), the confirmation's first sleep (ChatMessagesCoordinator.swift:2522), the swallowed reports (1178), the wake-up realization check (2536), the nudge's 1/60 s return (1341), the fresh confirmation on the next visible report (1200), the cover and spinner (ChatMessagesView.swift:189, 751), the pinned end …
- **lens-swiftui-1** (geometry-faults, PR 2.3): duplicate, severity low. The call path is right: the overlay builds ChatScrollGeometry with isNewestRowRealized (ChatMessagesView.swift:546-552); onChange at :562 calls a handler whose scroll action runs proxy.scrollTo synchronously (:957, :1164); the follow and the probe scroll from inside it (ChatMessagesCoordinator.swift:1075, :2600, :1369); the newest row's onAppear bumps the check ID while the pass is pending …
- **lens-main-thread-3** (snapshot-render, PR 2.4): duplicate, severity low. EmailPreviewSnapshotRenderSession.render, @MainActor (EmailPreviewSnapshotRenderer.swift:457-458), calls HTMLPreviewScalingWrapper.wrap (:533). The payload always holds a doctype near its start (HTMLDisplayWrapper.swift:185, 206, 362, 417), so line 16 hits at once and the cost is the marker search at line 46, which a payload never satisfies, reading the whole string. The payload is a native Swift string, where …
- **memory-images-5** (avatar-decode, PR 2.5): duplicate, severity medium. The mechanism is the same as inbox-2's (CachedAsyncImage.swift:84, :110-129; ImageUtilities.swift:24), with a new lazy image at each mount. ProfilePhotoResolver keeps and hands out compressed bytes only (ProfilePhotoResolver.swift:131, :373-381). AutocompleteContactRow does make PlatformImage(data:) in its body (AutocompleteContactRow.swift:72). Each settled query hands its rows new ContactMatch values, with a new …
- **chat-bubbles-1** (photo-grid, PR 2.6): duplicate, severity medium. Same call path as memory-images-1 (AttachmentGridItem.swift:84-92 -> AttachmentThumbnailLoader.swift:225-241 -> AttachmentCacheActor.swift:332-347). Also true: the tiles go only into fullImageCache, 20 entries / 100 MB (CacheProtocol.swift:71-77, AttachmentCacheActor.swift:355), so four six-photo grids evict each other; loadDownsampledImage does not go through requestManager.deduplicated as loadThumbnail does …
- **contacts-5** (autocomplete, PR 2.14): duplicate, severity medium. Every cited line holds as compose-5 traces it: the name pass keys a matching card by primaryEmail (ContactsService.swift:177), which is "" for a card with no address (:51), so one blank suggestion appears per query and the empty key is then taken; the row and the tap use primaryEmail (RecipientInputSection.swift:181,202; AutocompleteContactRow.swift:55; ComposeView.swift:92); addRecipient appends without validating …
- **summary-cards-2** (classifier-cpu, PR 3.3): duplicate, severity medium. Same mechanism, call sites and fix as chat-bubbles-4. The record's parts hold: five Swift case-insensitive count loops at 6.5-7.0 ms per 100 KB each (about 35 ms; the record measured 31.6), and the lowercase plus unconditional contains about 20-30 ms. Its extra evidence is right: RichContentVerdictResolver.verdict's default classify (168) is what the launch backfill and the refresher run, so an epoch bump replays …
- **sync-persist-5** (deleted-in-slice, PR 3.8): duplicate, severity low. Everything it cites holds (HistoryProcessor.swift:65, HistoryCollectionPhase.swift:63, IncrementalSyncOrchestrator.swift:1576, MessageFetcher.swift:211 and :273-275, GmailAPIClient.swift:691), and it is the same defect, path and fix as sync-run-7, which traces further (the label phase's deletion, the client's throw site, the slice-attempt marker). Its note that the same records turn off the slice's batch saves …
- **idle-leads/list-prune-fetch** (idle-leads, PR 4): refuted, severity none. As described: ConversationListViewModel.swift:219-222 runs pruneWindowRowsGoneFromStore on the main queue after every .conversationCleanupFinished, which every incremental run posts, quiet ones included (DataCleanupService.swift:326, IncrementalSyncOrchestrator.swift:758): once per sync, every 60 s in front and every 2-5 min behind on the Mac. The body (:1104-1131) skips unsaved rows and asks for object IDs only; …
- **idle-leads/no-html-miss-memo** (idle-leads, PR 4): corrected, severity none. HTMLContentRecoveryService.swift:75 is a [RecoveryKey: Date] memo: each .noHTML answer adds an entry (:540-541), an entry is removed only when the same message is asked again after 300 s (:548-559), and only closing or reopening account work empties it (:181, :198). A Mac process with no account change for days keeps an entry for every message never asked again. Recovery is asked from bubble loads with no stored …
- **idle-leads/fallback-generations** (idle-leads, PR 4): confirmed, severity none. FullEmailRemoteImageFallbackBookkeeping.swift:12 and :23-25 add or bump a per-message counter each time handleRemoteImageFallbackDidWarm runs (FullEmailWebViewManager.swift:673-676). That follows a post HTMLContentLoader+SourcePreparation.swift:304-315 makes only when a remote-image fallback rewrite (attachment-style hosts, risky image formats) changed the HTML. clear() and clearForAccountTransition() remove warm …
- **idle-leads/ios-foreground-forced-sync** (idle-leads, PR 4): refuted, severity none. On iOS the scene's background stops the session and .active starts it; .inactive does nothing (AppLifecyclePolicy.swift:68-86), so only a real return from the background starts a fresh loop. start() forces the immediate sync only when it started that loop (ForegroundSyncCoordinator.swift:113-131), then the app runs the pending-action queue (esc_chatmailApp.swift:523-551), which with nothing queued is a count and an …
- **lens-main-thread-2** (noop-main-commits, PR 4): duplicate, severity low. Same defect and fix as full-email-7, and its extra evidence is right: the session's message lives on the view context (EmailReaderViewModel.swift:61-66), saveOrLog saves whenever hasChanges (NSManagedObjectContext+Perform.swift:31), the code records that an equal assignment dirties a row (Message+Extensions.swift:224-236), the reader's own objectsDidChange observer re-checks needsReload for the message's change …
- **chat-transcript-4** (small-chat-costs, PR 4): corrected, severity none. The mechanism holds. At open, handleAppear's initializeReplyingTo (ChatMessagesCoordinator.swift:611) reaches automaticReplyTarget. So do three handlers of the initial publish, which sets the count, IDs and phase together (VirtualScrollState+InitialLoad.swift:291-302): the displayed-IDs onChange (ChatMessagesView.swift:234), the count onChange (283) and the coordinator's empty-to-loaded branch …
- **reply-send-1** (mime-memory, PR 4): duplicate, severity low. Same path, same lines, same cause as forward-4: the String build (MimeBuilder+Alternative.swift:72, 179-180, 216), the MIME Data borrowed by sendReply/sendNew and the client for the whole awaited upload (GmailSendService.swift:134-152, 91-109; GmailAPIClient+Messages.swift:100, 136-141), every send with attachments capped at 25 MiB (DraftAttachmentImport.swift:8), off the main thread …


## Appendix: every item and its verdicts

The appendix lists every item in the verification records, including duplicates. S means a localized change and M spans multiple call sites, policies or test fixtures. The final verdict uses the challenge where available and explicitly reconciles conflicting platform evidence for open-chat arrivals. The [evidence companion](performance-review-2026-12-evidence.md) preserves both original accounts.

| PR | Cluster | Item | First verifier | Second verifier | Final verdict | Finding |
|---|---|---|---|---|---|---|
| [1.1](#pr-1-1) | [arrivals](performance-review-2026-12-evidence.md#unit-arrivals) | chat-transcript-5 | confirmed, high, S | refuted, none, S | corrected, high, M | A visible single arrival can go unmarked in a mounted iOS chat after the initial follow. It remained within one point of the bottom in two runs. Handler order and Mac app behavior are unresolved. |
| [1.1](#pr-1-1) | [arrivals](performance-review-2026-12-evidence.md#unit-arrivals) | chat-transcript-6 | partly, low, M | partly, low, M | partly, low, M | In two mounted iOS runs, two arrivals 100 ms apart went unmarked and left the transcript 10 points above the end. The Mac replica also found a burst-sensitive interval. |
| [1.2](#pr-1-2) | [to-field-uncommitted](performance-review-2026-12-evidence.md#unit-to-field-uncommitted) | compose-3 | confirmed, high, S | confirmed, high, S | confirmed, high, S | A typed To: address becomes a recipient only on Return, a comma or a space: left by Tab, a click or a tap, or sent from the field, it holds Send (every typed-address Forward) or is silently left out of the send |
| [1.3](#pr-1-3) | [mac-compose-return](performance-review-2026-12-evidence.md#unit-mac-compose-return) | compose-4 | confirmed, high, M | confirmed, high, M | confirmed, high, M | On the Mac, Return (and Shift-Return) in New Message's message field sends nothing, adds no line and selects the whole draft, so the next key replaces it; Undo then restores the screen but not ComposeViewModel.body |
| [1.4](#pr-1-4) | [sync-not-started](performance-review-2026-12-evidence.md#unit-sync-not-started) | launch-store-d1 | corrected, medium, S | — | corrected, medium, S | The App body's two auth onChange observers read the session through the non-publishing Dependencies, so they fire only at the next App body evaluation: a session published after launch (a held account's recovery, a sign-in in a process that launched signed out) starts no sync session until the next iOS activation or Mac activation or wake |
| [1.4](#pr-1-4) | [sync-not-started](performance-review-2026-12-evidence.md#unit-sync-not-started) | sync-run-8 | partly, low, S | — | partly, low, S | A started run that fails keeps the 30 s gap's stamp, so a path return within 30 s of it is throttled to the loop's next tick; reachable only with an expired token on a path read usable without connectivity that then drops and returns, unseen in the field, and the proposed stamp-clearing fix breaks the failing-run cadence |
| [1.5](#pr-1-5) | [name-flips](performance-review-2026-12-evidence.md#unit-name-flips) | contacts-6 | confirmed, medium, S | confirmed, medium, S | confirmed, medium, S | Every chat opens under its stored title and switches to the loaded name when its own load lands; any group with two or more named people always changes text |
| [1.5](#pr-1-5) | [name-flips](performance-review-2026-12-evidence.md#unit-name-flips) | inbox-6 | duplicate, medium, S | duplicate, medium, S | duplicate, medium, S | Duplicate of contacts-6: the chat title is the stored name until the chat's own load lands, though the Mac avatar already reads the cached rollup |
| [1.5](#pr-1-5) | [name-flips](performance-review-2026-12-evidence.md#unit-name-flips) | inbox-1 | corrected, medium, M | corrected, medium, M | corrected, medium, M | Past 300 s a rollup entry draws nothing, so rows re-mounted by a search or filter round trip start from stored titles and initials; the TTL is one of three reasons the cache is empty, and the rows a launch shows first are never cached |
| [1.5](#pr-1-5) | [name-flips](performance-review-2026-12-evidence.md#unit-name-flips) | contacts-7 | corrected, medium, S | corrected, medium, S | corrected, medium, S | Every settled Contacts change sends every realized row to its stored title and initials until it reloads, because the broadcast clears the row's own load; rows refill over about 0.4 s on the field Mac (estimated) |
| [1.6](#pr-1-6) | [sending-flash](performance-review-2026-12-evidence.md#unit-sending-flash) | lens-waits-2 | confirmed, medium, S | — | confirmed, medium, S | Since the 2026-11-28 server-time stamp, the bubble's 0.7 s 'Sending…' grace compares Date() with a stamp that trails it by 0.06-1.0 s, so about 9 in 10 Mac replies show 'Sending…' (mean 0.42 s) where the design shows 'Sent' straight away |
| [1.7](#pr-1-7) | [zwj-emoji](performance-review-2026-12-evidence.md#unit-zwj-emoji) | zwj-emoji | confirmed, medium, S | — | confirmed, medium, S | Every route of TextProcessing.extractPlainText drops U+200C/U+200D, so HTML mail's bubble text, list snippet and card lines show ZWJ emoji as 2-4 separate emoji (the user's own reply flips when its echo syncs) and lose Persian/Indic joiners |
| [1.8](#pr-1-8) | [forward-inline-cid](performance-review-2026-12-evidence.md#unit-forward-inline-cid) | forward-5 | confirmed, medium, S | confirmed, medium, S | confirmed, medium, S | A forward treats every attachment with a Content-ID as inline: files attached in Gmail's composer (which stamps Content-ID <f_...> on attached files) get no chip in the Forward sheet, cannot be removed, go out as unreferenced inline parts, and one whose download failed refuses the whole forward |
| [1.9](#pr-1-9) | [forward-downloads-dupes](performance-review-2026-12-evidence.md#unit-forward-downloads-dupes) | forward-3 | partly, low, S | — | partly, low, S | A forward awaits its message's missing files one download at a time and shows nothing for the hidden ones; most forwards wait on zero or one small download |
| [1.9](#pr-1-9) | [forward-downloads-dupes](performance-review-2026-12-evidence.md#unit-forward-downloads-dupes) | forward-6 | confirmed, medium, M | — | confirmed, medium, M | A refetch stores another row for each attachment without a Content-ID, because Gmail mints a new attachmentId on every read; the chat hides the copies but a forward downloads and sends each |
| [1.10](#pr-1-10) | [spam-rescue](performance-review-2026-12-evidence.md#unit-spam-rescue) | sync-persist-7 | corrected, medium, M | corrected, medium, M | corrected, medium, M | Mail Gmail takes out of Spam or Trash is stored only if it is younger than the last sync less five minutes (about 5-6 min in front on iOS); a stored message trashed and restored or Undone in Gmail is deleted from the app for good |
| [1.11](#pr-1-11) | [reader-cover](performance-review-2026-12-evidence.md#unit-reader-cover) | full-email-2 | corrected, medium, M | — | corrected, medium, M | The reader's snapshot cover waits for WebKit's load event, so the slowest image, font or open pixel anywhere in the email holds a static picture over a page whose first screen is already final; a stalled image host holds it indefinitely |
| [1.11](#pr-1-11) | [reader-cover](performance-review-2026-12-evidence.md#unit-reader-cover) | full-email-10 | corrected, low, S | — | corrected, low, S | A tap on the reader's snapshot cover activates whatever link the hidden live page has under that point, and the system opens it |
| [1.12](#pr-1-12) | [card-images](performance-review-2026-12-evidence.md#unit-card-images) | memory-images-2 | corrected, high, S | — | corrected, high, S | A Docs, Sheets or Slides card for a document Google will not show anonymously refetches Google's 0.9 MB sign-in page at every fresh mount and spends about 6.5 s parsing it, skeleton showing |
| [1.12](#pr-1-12) | [card-images](performance-review-2026-12-evidence.md#unit-card-images) | summary-cards-8 | confirmed, low, S | — | confirmed, low, S | A remote card image with transparency is stored on disk as JPEG, so every load after the first draws it on a white box |
| [1.12](#pr-1-12) | [card-images](performance-review-2026-12-evidence.md#unit-card-images) | memory-images-9 | duplicate, low, S | — | duplicate, low, S | Duplicate of summary-cards-8: the disk tier's JPEG write drops a card image's transparency |
| [1.12](#pr-1-12) | [card-images](performance-review-2026-12-evidence.md#unit-card-images) | summary-cards-9 | corrected, low, S | — | corrected, low, S | A card image whose first fetch failed for now stays a placeholder while the card stays on screen; a re-appearance 30 s later loads it |
| [1.12](#pr-1-12) | [card-images](performance-review-2026-12-evidence.md#unit-card-images) | memory-images-6 | confirmed, low, S | — | confirmed, low, S | A within-cap card image is decoded lazily at its first draw, and its disk write decodes it again on the actor that disk lookups queue on |
| [1.13](#pr-1-13) | [non-flushing-slices](performance-review-2026-12-evidence.md#unit-non-flushing-slices) | sync-persist-2 | corrected, high, M | — | corrected, high, M | One destructive history record holds every save of its slice to the run's end, whether or not it touches a local row: about 1 in 4 runs that fetch mail, and both catch-ups in the field log |
| [1.13](#pr-1-13) | [non-flushing-slices](performance-review-2026-12-evidence.md#unit-non-flushing-slices) | sync-run-3 | corrected, high, S | — | corrected, high, S | A run that may not flush saves its mail only after the missed-message check, which fetches and prepares that mail a second time, and after label reconciliation when due: 5.4-5.7 s of each measured catch-up |
| [1.14](#pr-1-14) | [row-mapping](performance-review-2026-12-evidence.md#unit-row-mapping) | lens-main-thread-1 | confirmed, high, M | confirmed, high, M | confirmed, high, M | A row's first mapping in a process derives the calendar-invite flag from its whole stored text on the main actor: 29-88 ms for a 20-row person chat of 2-10 KB replies, 170-306 ms for 20 newsletters of 5-10 KB, 246-780 ms per 50-row history page (M5 Pro) |
| [1.14](#pr-1-14) | [row-mapping](performance-review-2026-12-evidence.md#unit-row-mapping) | chat-transcript-1 | duplicate, medium, S | duplicate, medium, S | duplicate, medium, S | The date scan runs before the branches that read it, but costs 0.3 ms of a 10 KB reply's 6.8 ms miss and 2.1 ms of a 10 KB newsletter's 12.6 (10.4 of 21.7 only where no weekday or month word occurs); duplicate of lens-main-thread-1, whose reorder step it is |
| [1.14](#pr-1-14) | [row-mapping](performance-review-2026-12-evidence.md#unit-row-mapping) | chat-bubbles-5 | partly, medium, S | partly, medium, S | partly, medium, S | Every mapping hashes a non-ASCII row's texts through Swift's slow path on Core Data's strings (Hasher about 19 ns a byte, withUTF8 about 11): 0.36 ms per 10 KB reply, 0.62 per 10 KB newsletter, 1.9 per 30 KB, memo hits included; the warm mount's SHA-256 keys cost about 2 ns a byte, not 12-17 |
| [1.14](#pr-1-14) | [row-mapping](performance-review-2026-12-evidence.md#unit-row-mapping) | forward-1 | confirmed, medium, S | confirmed, medium, S | confirmed, medium, S | Each of the user's own forwards is re-parsed on the main actor at every mapping, with no memo: 4.9/7.6/12.0/32.9/96.8 ms for 2-100 KB forwarded replies, 15.8-40.4 ms for 5-30 KB forwarded newsletters (M5 Pro) |
| [1.15](#pr-1-15) | [label-recon](performance-review-2026-12-evidence.md#unit-label-recon) | sync-run-1 | corrected, medium, M | corrected, medium, M | corrected, medium, M | Label reconciliation reads two labels of the newest 100 messages with 1 list and 100 format=metadata GETs about every 21 minutes (about 2,005 quota units and 430 KiB a pass, 1.5-2.1 s added to its run): 63-65% of the Mac's Gmail requests |
| [1.15](#pr-1-15) | [label-recon](performance-review-2026-12-evidence.md#unit-label-recon) | sync-run-9 | partly, low, S | partly, low, S | partly, low, S | An incomplete label reconciliation stays due, so every following run with history records, and every run once its stamp is an hour old, repeats the 101-request pass: deliberate since PR #116, never seen in the field, and cheap once the pass nominates by listing |
| [1.15](#pr-1-15) | [recon-account-abort](performance-review-2026-12-evidence.md#unit-recon-account-abort) | recon-account-abort | corrected, low, S | — | corrected, low, S | Label reconciliation swallows an account-scoped failure and still sends its remaining metadata chunks (up to 90 more refused GETs), against sync.md's run-level rule; it can only happen when the failure starts inside its ~2.5 s burst |
| [1.15](#pr-1-15) | [recon-pace](performance-review-2026-12-evidence.md#unit-recon-pace) | lens-idle-growth-1 | corrected, low, S | — | corrected, low, S | Label reconciliation keeps its 20-minute pace while the Mac is not in front (13 passes in 5 h of the owner's day where an hourly TTL would make about 5), but once the label-recon listing fix makes a pass about 3 requests the difference is 3-5 requests an hour |
| [1.15](#pr-1-15) | [recon-pace](performance-review-2026-12-evidence.md#unit-recon-pace) | lens-idle-growth-2 | corrected, low, S | — | corrected, low, S | A slice whose only records are ones the run discards (spam, draft or trash arrivals, deletions of never-stored drafts) still counts as found: it resets the Mac's not-in-front ramp and takes the 20-minute reconciliation path; a few requests an hour after the label-recon fix, and its fix would change the quiet-run rule Kevin approved |
| [1.16](#pr-1-16) | [upload-file-signout](performance-review-2026-12-evidence.md#unit-upload-file-signout) | upload-file-signout | confirmed, low, S | confirmed, low, S | confirmed, low, S | An interrupted send can leave its complete MIME body in the live temporary upload directory across a completed sign-out. |
| [2.1](#pr-2-1) | [row-content-after-mount](performance-review-2026-12-evidence.md#unit-row-content-after-mount) | chat-bubbles-2 | corrected, medium, S | — | corrected, medium, S | Incoming rows mount without their sender: the name line (+17 pt) and the avatar's initials arrive one async Contacts hop later, and no call site has ever seeded them |
| [2.1](#pr-2-1) | [row-content-after-mount](performance-review-2026-12-evidence.md#unit-row-content-after-mount) | chat-bubbles-3 | duplicate, medium, M | — | duplicate, medium, M | Duplicate of forward-2: a received forward mounts as the 'Loading...' pill and grows into its card at every mount |
| [2.1](#pr-2-1) | [row-content-after-mount](performance-review-2026-12-evidence.md#unit-row-content-after-mount) | forward-2 | confirmed, medium, M | — | confirmed, medium, M | A received forward mounts as the one-line 'Loading...' pill at every mount, warm or cold, and grows about 100 pt into its card once the load has re-parsed its body (7-75 ms) |
| [2.1](#pr-2-1) | [row-content-after-mount](performance-review-2026-12-evidence.md#unit-row-content-after-mount) | chat-bubbles-7 | corrected, medium, M | — | corrected, medium, M | A row's first mount in a process draws the Content-ID images, calendar file and invite subject that its memory-only HTML analysis then hides, so the row shrinks (an invite by an estimated 105-125 pt) and the transient views start downloads |
| [2.2](#pr-2-2) | [card-mount](performance-review-2026-12-evidence.md#unit-card-mount) | lens-swiftui-3 | confirmed, medium, M | — | confirmed, medium, M | A card row's first mount in a chat draws a 160-pt placeholder and changes height when the card arrives, and an HTML card a second time from 180 pt, even with every stage cached |
| [2.2](#pr-2-2) | [card-mount](performance-review-2026-12-evidence.md#unit-card-mount) | summary-cards-4 | duplicate, medium, S | — | duplicate, medium, S | Duplicate of lens-swiftui-3; its own addition holds: a warm card load lower-cases and triple-searches the whole body before it reaches the cached model, and the row's warm does it again |
| [2.2](#pr-2-2) | [card-mount](performance-review-2026-12-evidence.md#unit-card-mount) | memory-images-3 | duplicate, medium, M | — | duplicate, medium, M | Duplicate of lens-swiftui-3's snapshot half: a stored snapshot card mounts at 180 pt and takes its height after fourteen awaits and a disk read; a seed taken at the first await would come too late |
| [2.2](#pr-2-2) | [card-mount](performance-review-2026-12-evidence.md#unit-card-mount) | summary-cards-7 | confirmed, low, S | — | confirmed, low, S | A snapshot card's JPEG (at each first realization) and a card's hero or logo (once per memory-tier life) are decoded on the main thread at first draw, about 1-4 ms each |
| [2.2](#pr-2-2) | [card-mount](performance-review-2026-12-evidence.md#unit-card-mount) | lens-main-thread-5 | duplicate, low, S | — | duplicate, low, S | Duplicate of summary-cards-7 for the main-thread decode; the two file-date rewrites per snapshot load are real but cost the user nothing |
| [2.2](#pr-2-2) | [appearance-change](performance-review-2026-12-evidence.md#unit-appearance-change) | coverage-appearance-change | corrected, medium, M | — | corrected, medium, M | An appearance change can pair old preview HTML with a new appearance and reset a mounted snapshot to its default height |
| [2.3](#pr-2-3) | [chat-open-delay](performance-review-2026-12-evidence.md#unit-chat-open-delay) | lens-swiftui-2 | corrected, medium, M | corrected, medium, M | corrected, medium, M | Every chat open sits laid out under the spinner for a fixed 150 ms confirmation sleep; the measured nudge path does not stack a second one, and the rare stacked opens come from the 150 ms re-probe pacing plus that sleep |
| [2.3](#pr-2-3) | [chat-open-delay](performance-review-2026-12-evidence.md#unit-chat-open-delay) | chat-transcript-2 | duplicate, medium, M | duplicate, medium, M | duplicate, medium, M | Duplicate of lens-swiftui-2: the fixed 150 ms confirmation sleep on every chat open; its 317 ms nudge figure is refuted for the measured path |
| [2.3](#pr-2-3) | [geometry-faults](performance-review-2026-12-evidence.md#unit-geometry-faults) | chat-transcript-7 | partly, low, S | — | partly, low, S | SwiftUI drops the third and later reports of a chat's opening update from both geometry modifiers; the hidden pass re-reads the geometry, only the tracked scroll offset stays stale |
| [2.3](#pr-2-3) | [geometry-faults](performance-review-2026-12-evidence.md#unit-geometry-faults) | lens-swiftui-1 | duplicate, low, S | — | duplicate, low, S | Duplicate of chat-transcript-7: the faults come from most (not every) chat opens' first update, the hidden pass replays the refused geometry, and no jank was measured |
| [2.3](#pr-2-3) | [geometry-faults](performance-review-2026-12-evidence.md#unit-geometry-faults) | lens-swiftui-4 | corrected, low, S | — | corrected, low, S | The opening update's last scroll offset is refused and never re-read, so the first composer growth after opening a long chat plans its shift from a stale offset; on the Mac the measured overshoot is clamped |
| [2.4](#pr-2-4) | [snapshot-settle](performance-review-2026-12-evidence.md#unit-snapshot-settle) | lens-waits-1 | corrected, medium, S | — | corrected, medium, S | At the 320-pt clamp the second height reading is moot, but its 750 ms is the only window a sender's in-capture loading="lazy" image has to arrive: skip it only when nothing on the page is still loading |
| [2.4](#pr-2-4) | [snapshot-render](performance-review-2026-12-evidence.md#unit-snapshot-render) | summary-cards-3 | corrected, medium, M | — | corrected, medium, M | A cold snapshot render makes a new WKWebView, wraps and loads in one main-actor job: 21-27 ms per start for a 40-110 KB email on the Mac, 42-61 ms when two start together |
| [2.4](#pr-2-4) | [snapshot-render](performance-review-2026-12-evidence.md#unit-snapshot-render) | lens-main-thread-3 | duplicate, low, S | — | duplicate, low, S | The snapshot wrap's already-injected check reads the whole native-string payload with Swift's case-insensitive search on the main actor: 65 ns a byte, 7 ms per 100 KB (inside summary-cards-3) |
| [2.4](#pr-2-4) | [snapshot-images](performance-review-2026-12-evidence.md#unit-snapshot-images) | lens-network-1 | corrected, medium, M | — | corrected, medium, M | A cold .html card's snapshot render fetches every <img> in the email, display:none ones included, and captures only after the slowest has loaded, though the capture shows only the top 320/scale CSS px (713 for a 600-px email) |
| [2.5](#pr-2-5) | [avatar-decode](performance-review-2026-12-evidence.md#unit-avatar-decode) | inbox-2 | corrected, medium, S | — | corrected, medium, S | A fresh CachedAsyncImage renders its initials before a photo whose bytes are already in hand, at every mount; the Mac chat header shows them for several frames at each chat open; on macOS 27 the decode itself is off the main thread |
| [2.5](#pr-2-5) | [avatar-decode](performance-review-2026-12-evidence.md#unit-avatar-decode) | contacts-1 | partly, low, M | — | partly, low, M | Rows and the Mac header have inbox-2's placeholder-first mount; a transcript bubble shows initials until its sender lookup returns, which a decoded-image cache does not fix |
| [2.5](#pr-2-5) | [avatar-decode](performance-review-2026-12-evidence.md#unit-avatar-decode) | memory-images-5 | duplicate, medium, S | — | duplicate, medium, S | Duplicate of inbox-2: the per-mount placeholder and decode are real, but on macOS 27 the decode is off the main thread, and the proposed resolver cache would not reach BubbleAvatarView or AutocompleteContactRow |
| [2.6](#pr-2-6) | [photo-grid](performance-review-2026-12-evidence.md#unit-photo-grid) | memory-images-1 | corrected, medium, S | — | corrected, medium, S | Grid image cells decode each full-size original (4-16 MB) instead of the stored 1,600 px preview; a six-photo grid takes 20-80 ms (JPEG) or 150-310 ms (HEIC) on an M5 Pro against 3-6 ms from previews |
| [2.6](#pr-2-6) | [photo-grid](performance-review-2026-12-evidence.md#unit-photo-grid) | chat-bubbles-1 | duplicate, medium, S | — | duplicate, medium, S | Duplicate of memory-images-1: grid cells read originals; the 20-tile tier is real, the missing dedup costs only on a remount during a decode |
| [2.6](#pr-2-6) | [photo-grid](performance-review-2026-12-evidence.md#unit-photo-grid) | memory-images-10 | confirmed, low, S | — | confirmed, low, S | On a Retina Mac grid cells are 198 pt (396 px) but the original is capped at 400 px on its longer side, so 4:3 photos draw 1.32x upscaled, 16:9 1.76x and iPhone screenshots 2.15x |
| [2.7](#pr-2-7) | [attachment-downloads](performance-review-2026-12-evidence.md#unit-attachment-downloads) | memory-images-4 | corrected, medium, S | — | corrected, medium, S | Photos on screen wait behind every never-downloaded photo scrolled past, because shown waits are served oldest first, two at a time; this only shows on a link slower than the scroll |
| [2.7](#pr-2-7) | [attachment-downloads](performance-review-2026-12-evidence.md#unit-attachment-downloads) | memory-images-8 | confirmed, low, S | — | confirmed, low, S | The inline-image trigger's downloads are cancelled when their row leaves the lazy stack, the one place that breaks the rule that a view's download outlives its view |
| [2.8](#pr-2-8) | [request-coalescing](performance-review-2026-12-evidence.md#unit-request-coalescing) | reply-send-4 | corrected, low, S | — | corrected, low, S | Each successful chat reply asks for a forced sync at once, so replies sent back to back in one chat cost one run each and land their echoes in separate saves |
| [2.8](#pr-2-8) | [request-coalescing](performance-review-2026-12-evidence.md#unit-request-coalescing) | actions-maintenance-4 | partly, low, M | — | partly, low, M | Queued label actions go to Gmail one request per row inside the exclusive run, but rows of one kind seldom wait behind each other: 51 such requests in 14 h of field use, nearly all alone |
| [2.9](#pr-2-9) | [send-echo-transcript](performance-review-2026-12-evidence.md#unit-send-echo-transcript) | chat-transcript-3 | corrected, medium, S | — | corrected, medium, S | A send's echo reloads the latest window on the main thread with two COUNTs and an OFFSET page that read every row of the conversation; the double read of the window is about 1 ms of it |
| [2.9](#pr-2-9) | [send-echo-transcript](performance-review-2026-12-evidence.md#unit-send-echo-transcript) | reply-send-5 | corrected, medium, M | — | corrected, medium, M | A reply tapped before the previous reply's echo has landed is drawn above it once that echo lands, and moves back when its own echo lands |
| [2.9](#pr-2-9) | [send-echo-transcript](performance-review-2026-12-evidence.md#unit-send-echo-transcript) | reply-send-6 | corrected, low, M | — | corrected, low, M | When a sent photo's echo replaces its message, each image view is rebuilt with an empty loader and draws its spinner until the copied preview is decoded again |
| [2.10](#pr-2-10) | [reply-quoted-html](performance-review-2026-12-evidence.md#unit-reply-quoted-html) | reply-quoted-html | corrected, medium, M | — | corrected, medium, M | Replies that include stored HTML repeat quote approval on the path to transmission, even for a source just approved by the same resolver. |
| [2.11](#pr-2-11) | [reader-cid-reload](performance-review-2026-12-evidence.md#unit-reader-cid-reload) | full-email-8 | corrected, medium, M | — | corrected, medium, M | An inline image the reader downloads during its first load makes it load the email again, which returns the page to its top, though the handler had already served the image |
| [2.11](#pr-2-11) | [reader-image-fallback](performance-review-2026-12-evidence.md#unit-reader-image-fallback) | full-email-4 | corrected, medium, M | — | corrected, medium, M | Reader HTML preparation HEADs and GETs every .webp/.avif/format=/fm= image and inlines it as a PNG data URL even where WebKit draws the format; a 4xx HEAD is asked again at every preparation |
| [2.11](#pr-2-11) | [reader-image-fallback](performance-review-2026-12-evidence.md#unit-reader-image-fallback) | full-email-9 | confirmed, medium, M | — | confirmed, medium, M | An open reader reloads from its top, under the card's snapshot where it has one, when the image fallback lands, to replace images WebKit had drawn |
| [2.12](#pr-2-12) | [reader-open-passes](performance-review-2026-12-evidence.md#unit-reader-open-passes) | full-email-1 | corrected, medium, S | — | corrected, medium, S | Every reader open scans its wrapped HTML for cid: twice on the main thread at about 65 ns a byte: 14 ms per open at 100 KB, 67 ms at 500 KB, 277 ms with 2 MB of inlined images |
| [2.12](#pr-2-12) | [reader-open-passes](performance-review-2026-12-evidence.md#unit-reader-open-passes) | full-email-3 | corrected, medium, M | — | corrected, medium, M | A re-warm or open of an already prepared email re-runs about 45 whole-text passes before the rendered cache answers: about 21 ms at 100 KB and 95 ms at 500 KB, off the main thread but awaited by a newsletter tap |
| [2.12](#pr-2-12) | [reader-memory-plaintext](performance-review-2026-12-evidence.md#unit-reader-memory-plaintext) | full-email-5 | partly, low, S | — | partly, low, S | On the Mac a closed reader's pooled web view keeps its 22-25 MB WebContent process for as long as its chat stays selected (6 h 23 min in the field); the shared card/view LRU costs nothing a user sees |
| [2.12](#pr-2-12) | [reader-memory-plaintext](performance-review-2026-12-evidence.md#unit-reader-memory-plaintext) | full-email-6 | corrected, low, M | — | corrected, low, M | Opening a long plain-text email lays its whole body out in one SwiftUI Text on the main thread; the link pass the record measured is the smaller part |
| [2.13](#pr-2-13) | [invite-builder](performance-review-2026-12-evidence.md#unit-invite-builder) | lens-cpu-alloc-1 | corrected, medium, S | — | corrected, medium, S | Every cold non-forwarded card runs the Google Calendar invite builder before any gate: 56-240 ms (M5 Pro, -O) of per-line work for an ordinary newsletter that answers nil, 1.6 s at 1,000 non-ASCII lines |
| [2.13](#pr-2-13) | [invite-builder](performance-review-2026-12-evidence.md#unit-invite-builder) | lens-cpu-alloc-d1 | confirmed, medium, S | — | confirmed, medium, S | A carded mail that names Google Calendar, a Meet link or 'reply for ' anywhere (an href included) is drawn as a 'Google Calendar' invite card. The card takes its title from the subject and its date from the first phrase the data detector reads, resolved against the day the card is built |
| [2.14](#pr-2-14) | [autocomplete](performance-review-2026-12-evidence.md#unit-autocomplete) | compose-1 | corrected, medium, M | — | corrected, medium, M | Each To: pause over 150 ms runs one unpredicated walk of every card with thumbnails (after a name-predicated fetch); walks are never cancelled or capped, and ContactsResolver's photo-less index is never asked |
| [2.14](#pr-2-14) | [autocomplete](performance-review-2026-12-evidence.md#unit-autocomplete) | compose-5 | confirmed, medium, M | — | confirmed, medium, M | A To: suggestion is a whole card under its first address: a phone-only card is offered with a blank address and becomes a red chip that holds Send, a card's other addresses can never be picked, and the iPhone picker takes the first address or silently nothing |
| [2.14](#pr-2-14) | [autocomplete](performance-review-2026-12-evidence.md#unit-autocomplete) | contacts-5 | duplicate, medium, S | — | duplicate, medium, S | Duplicate of compose-5: To: suggestions offer a card with no address and only ever a card's first address |
| [2.14](#pr-2-14) | [autocomplete](performance-review-2026-12-evidence.md#unit-autocomplete) | compose-6 | confirmed, medium, S | — | confirmed, medium, S | A space typed in To: after text that is not an address is deleted, so 'john smith' becomes 'johnsmith' and the person's suggestions vanish at the last name (measured on macOS) |
| [2.15](#pr-2-15) | [attachment-import](performance-review-2026-12-evidence.md#unit-attachment-import) | compose-2 | corrected, medium, S | — | corrected, medium, S | A photo over 4,096 px is decoded whole and redrawn for a draft, one at a time while Send is off; on iOS the redraw runs in 16-bit extended range (0.29-0.39 s and 0.65-0.84 GB peak per 24-48 MP photo, measured through Catalyst), and an ImageIO resize cuts it to 0.10-0.31 s and 0.12-0.46 GB |
| [2.15](#pr-2-15) | [attachment-import](performance-review-2026-12-evidence.md#unit-attachment-import) | reply-send-2 | confirmed, medium, M | — | confirmed, medium, M | Pasting a picture the import cannot take as it came (TIFF only, or a TIFF or AVIF inside RTFD) re-encodes it as PNG and JPEG on the main thread: 0.31 s at 9 MP, 0.43-0.47 s at 12 MP, 0.53 s at 14.7 MP |
| [2.16](#pr-2-16) | [inbox-costs](performance-review-2026-12-evidence.md#unit-inbox-costs) | inbox-3 | confirmed, medium, S | — | confirmed, medium, S | A search whose text is in any Contacts card's name scans the store twice, and for a sparse query the stale first scan always runs in full |
| [2.16](#pr-2-16) | [inbox-costs](performance-review-2026-12-evidence.md#unit-inbox-costs) | inbox-4 | corrected, low, S | — | corrected, low, S | Each row lays out its conversation's whole uncapped preview in a two-line Text, up to about 1.5 ms per row on a Mac for 5-10k-character bodies |
| [2.16](#pr-2-16) | [inbox-costs](performance-review-2026-12-evidence.md#unit-inbox-costs) | inbox-5 | confirmed, low, S | — | confirmed, low, S | Both banner models republish an unchanged nil after every sync: two list body passes per run (0.76 ms each in a probe), and on iOS the open chat's body as well |
| [2.16](#pr-2-16) | [ios-chat-rebuild](performance-review-2026-12-evidence.md#unit-ios-chat-rebuild) | ios-chat-rebuild | corrected, low, S | — | corrected, low, S | iOS: each publish the list observes while a chat is pushed re-runs ChatView, ChatMessagesView and the composer bodies (rows spared), because the destination closure is a new value every pass and so is the chat's dismiss action; about 2 passes per quiet sync, est. 1-3 ms each |
| [2.17](#pr-2-17) | [small-sync-costs](performance-review-2026-12-evidence.md#unit-small-sync-costs) | sync-run-4 | confirmed, low, S | — | confirmed, low, S | Gmail 2xx GET answers up to about 1 MB, small attachment downloads included, are written to URLCache.shared and never read |
| [2.17](#pr-2-17) | [small-sync-costs](performance-review-2026-12-evidence.md#unit-small-sync-costs) | sync-run-5 | corrected, medium, S | — | corrected, medium, S | Each sync run reads free space twice on the main thread, 7 to 29 ms a read in the shipped Mac app and 72 ms after a wake |
| [2.17](#pr-2-17) | [small-sync-costs](performance-review-2026-12-evidence.md#unit-small-sync-costs) | sync-run-6 | confirmed, low, S | — | confirmed, low, S | For four minutes of each token's hour every Gmail request runs a refresh GoogleSignIn will not make, with five main-thread hops and an AuthSession republish |
| [3.1](#pr-3-1) | [rollup-preview-text](performance-review-2026-12-evidence.md#unit-rollup-preview-text) | sync-persist-1 | corrected, medium, S | corrected, medium, S | corrected, medium, S | conversationPreview compacts chatPreviewText (quote and signature pass) before looking at cleanedSnippet, which wins for nearly every message: about 0.03 ms per one-line and 0.6-2.4 ms per multi-line message of every walked chat, thrown away |
| [3.1](#pr-3-1) | [single-rollup-main](performance-review-2026-12-evidence.md#unit-single-rollup-main) | single-rollup-main | corrected, low, M | — | corrected, low, M | The single-conversation rollup walks every message of the chat on the main thread in Edit and resend, pre-send rollbacks, a recovered forward's admission and three rare reconcile paths; after sync-persist-1 that is 3-4 ms at 200 messages and about 40 ms warm / 0.17-0.4 s cold at 2,000, in uncommon flows only |
| [3.2](#pr-3-2) | [ingest-text-costs](performance-review-2026-12-evidence.md#unit-ingest-text-costs) | sync-persist-4 | corrected, medium, S | — | corrected, medium, S | The plain-text signature remover runs 66 per-fragment regex searches on each of its last 80 lines; a literal guard cuts the remover by 65-75% with identical output |
| [3.2](#pr-3-2) | [ingest-text-costs](performance-review-2026-12-evidence.md#unit-ingest-text-costs) | sync-persist-6 | confirmed, low, S | — | confirmed, low, S | For HTML-only mail under the header newsletter threshold, the classifier parses the HTML again for the text resolvedPlainTextBody already extracted |
| [3.2](#pr-3-2) | [ingest-text-costs](performance-review-2026-12-evidence.md#unit-ingest-text-costs) | sync-persist-8 | corrected, low, S | — | corrected, low, S | HTMLEntityDecoder applies its tables in each process's Dictionary order, so an escaped ampersand before a named entity decodes differently from one launch to the next |
| [3.2](#pr-3-2) | [text-guards](performance-review-2026-12-evidence.md#unit-text-guards) | lens-cpu-alloc-2 | corrected, medium, S | — | corrected, medium, S | HTMLEntityDecoder.decode runs 31 whole-text replace passes and a Character filter on text that holds no entity: 2.5-6 ms per 20 KB, at ingest, on each cold card and at each row's first mapping on the main thread. Two exact prechecks cut it to 0.04-0.35 ms |
| [3.2](#pr-3-2) | [text-guards](performance-review-2026-12-evidence.md#unit-text-guards) | lens-cpu-alloc-3 | corrected, low, S | — | corrected, low, S | The raw-source check splits, lowercases and scans the whole text before the leading-header count that rejects ordinary mail: 0.37-1.2 ms per 20 KB per call. Counting the leading lines lazily and returning false at a count of 0 makes it nearly free, with the same answers |
| [3.3](#pr-3-3) | [classifier-cpu](performance-review-2026-12-evidence.md#unit-classifier-cpu) | summary-cards-1 | corrected, medium, S | corrected, medium, S | corrected, medium, S | The preview classifier's ~170 Foundation substring searches cost 128-136 ms per 100 KB newsletter on an M5 Pro performance core (416 ms on its efficiency cores), about 98% of a cold card's parse-plus-classify CPU, on every cold card build; a byte pre-check gives identical answers in 12-17 ms |
| [3.3](#pr-3-3) | [classifier-cpu](performance-review-2026-12-evidence.md#unit-classifier-cpu) | chat-bubbles-4 | corrected, medium, M | corrected, medium, M | corrected, medium, M | The rich-content classifier's five case-insensitive Swift counts (6.5-7 ms per 100 KB each) and up to ~70 contains cost 67-73 ms per 100 KB newsletter at ingest and again at every cold bubble load by design; personal threads cost about 2 ms because the cleanup removes the quotes first; a byte pre-check gives identical answers in 4-6.5 ms |
| [3.3](#pr-3-3) | [classifier-cpu](performance-review-2026-12-evidence.md#unit-classifier-cpu) | summary-cards-2 | duplicate, medium, M | duplicate, medium, M | duplicate, medium, M | Duplicate of chat-bubbles-4: the rich-content classifier's five case-insensitive counts (about 35 ms per 100 KB) and its contains lists; ingest runs it once per received message, not twice |
| [3.4](#pr-3-4) | [echo-rerolls](performance-review-2026-12-evidence.md#unit-echo-rerolls) | lens-coredata-2 | corrected, medium, S | — | corrected, medium, S | The history echo of the user's own read or archive changes no message, yet the next sync re-walks that chat inside its turn, rewrites the read rows' version column, and makes the list and an open transcript reload them |
| [3.4](#pr-3-4) | [history-label-marker](performance-review-2026-12-evidence.md#unit-history-label-marker) | history-label-marker | corrected, low, S | — | corrected, low, S | History label processing shields a queued change only by its 30-minute marker, by a recorded contract rule; a revert needs Gmail to move the same label the other way and lasts about one sync |
| [3.5](#pr-3-5) | [maintenance](performance-review-2026-12-evidence.md#unit-maintenance) | actions-maintenance-1 | corrected, medium, S | — | corrected, medium, S | Since model 10 the maintenance's draft sweep is a full scan of ZMESSAGE inside BEGIN EXCLUSIVE and a cleanup-gate hold, and no writer can make a row for it to find |
| [3.5](#pr-3-5) | [maintenance](performance-review-2026-12-evidence.md#unit-maintenance) | actions-maintenance-2 | confirmed, low, S | — | confirmed, low, S | The Mac's daily maintenance runs at background priority end to end; a send queued on the gate escalates the hold's task but not the Core Data block already running |
| [3.5](#pr-3-5) | [maintenance](performance-review-2026-12-evidence.md#unit-maintenance) | actions-maintenance-3 | corrected, low, S | — | corrected, low, S | The daily cleanup runs the eight maintenance passes without stamping the 6-hour cadence, so an always-on Mac runs them about five times a day instead of four |
| [3.5](#pr-3-5) | [maintenance](performance-review-2026-12-evidence.md#unit-maintenance) | actions-maintenance-5 | confirmed, medium, S | — | confirmed, medium, S | The system starts the Mac's daily analyze and cleanup together, the coordinator refuses analyze and the registry pushes it a day: the daily ANALYZE does not run |
| [3.6](#pr-3-6) | [contacts-index](performance-review-2026-12-evidence.md#unit-contacts-index) | contacts-2 | corrected, medium, S | — | corrected, medium, S | The Contacts email index is walked in ContactsResolver's synchronous actor code, so every name, photo and bubble-sender lookup queued meanwhile waits for the whole address book, and the photo batch records none of the misses that walk proves |
| [3.6](#pr-3-6) | [contacts-index](performance-review-2026-12-evidence.md#unit-contacts-index) | contacts-8 | corrected, low, S | — | corrected, low, S | For an address on two or more cards, the list's photo batch picks a different card than the lookup that names the row and draws the bubble, so a row and the Mac header can show one card's name beside another card's face |
| [3.6](#pr-3-6) | [contacts-index](performance-review-2026-12-evidence.md#unit-contacts-index) | contacts-4 | confirmed, low, S | — | confirmed, low, S | Adopting a fresh Contacts read normalizes every card's addresses three times inside the cleanup-sensitive hold: about 1.4 ms at 500 cards, 14 ms at 5,000 and 58 ms at 20,000 on this Mac |
| [3.7](#pr-3-7) | [persist-side-effects](performance-review-2026-12-evidence.md#unit-persist-side-effects) | launch-store-1 | corrected, low, S | — | corrected, low, S | Every stored message marks its participants' Person rows updated (measured), so CacheCoordinator re-invalidates every address the persister already invalidated; the post-save bump is the recorded From-name signal and the waste is small |
| [3.7](#pr-3-7) | [persist-side-effects](performance-review-2026-12-evidence.md#unit-persist-side-effects) | launch-store-2 | corrected, low, S | — | corrected, low, S | Inserting a message into a conversation its writing context has not read realizes that conversation's whole message set (measured: 20,002 objects, about 5 ms plus 3-5 ms in the save at 20,000 messages); the proposed primitive setter is unsafe |
| [3.7](#pr-3-7) | [persist-side-effects](performance-review-2026-12-evidence.md#unit-persist-side-effects) | contacts-3 | confirmed, low, S | — | confirmed, low, S | Each created message starts a detached photo prefetch for every From, To, Cc and Bcc address, the user's own and list mail included; every drawn avatar already loads on demand |
| [3.8](#pr-3-8) | [deleted-in-slice](performance-review-2026-12-evidence.md#unit-deleted-in-slice) | sync-run-7 | corrected, low, S | — | corrected, low, S | An ID its own history slice deletes is still fetched once in full and answers 404: 13 a day on the Mac, inside the slice's own GET pass |
| [3.8](#pr-3-8) | [deleted-in-slice](performance-review-2026-12-evidence.md#unit-deleted-in-slice) | sync-persist-5 | duplicate, low, S | — | duplicate, low, S | Duplicate of sync-run-7: the same deleted-in-slice GET and the same fix |
| [3.9](#pr-3-9) | [paged-listing-saves](performance-review-2026-12-evidence.md#unit-paged-listing-saves) | sync-persist-3 | corrected, medium, S | — | corrected, medium, S | A paged re-list (initial sync over up to 30 days, history recovery) commits nothing until a whole 500-ID page is fetched, prepared, persisted and rolled up: about 12-36 s a page, modeled |
| [3.10](#pr-3-10) | [per-chat-queries](performance-review-2026-12-evidence.md#unit-per-chat-queries) | lens-coredata-1 | corrected, medium, M | — | corrected, medium, M | Every per-chat statement reads one ZMESSAGE row per message of the chat (the transcript count and OFFSET page twice per open, on main per echo, at every sync; the sender scans; the sync read-state read): 70-122 ms warm and 1.8-2.7 s cold per open at 20,000 messages, 2-10 ms warm and about 0.2 s cold at 2,000; one widened conversation index (plus a sender index) makes each about 1 ms, and statistics change nothing |
| [3.11](#pr-3-11) | [pacer-quota](performance-review-2026-12-evidence.md#unit-pacer-quota) | pacer-quota | partly, medium, M | partly, medium, M | partly, medium, M | MessageFetchPacer still budgets one token per GET for the old 5-unit get: a catch-up of more than ~66 new messages (~33 when the slice holds a deletion) spends over 6,000 units in a minute; nothing is refused today, the 403 already maps to rateLimited, and the safe recalibration is a 60-s unit window, not a 5,000-burst unit bucket |
| [4](#pr-4) | [card-cache-lifetime](performance-review-2026-12-evidence.md#unit-card-cache-lifetime) | summary-cards-5 | corrected, low, S | — | corrected, low, S | A snapshot card viewed again at least once a week is rendered again every seven days, because load ages it by creation date while a hit only refreshes the date the sweep reads. A card left unviewed for a week is rendered again under any policy. |
| [4](#pr-4) | [card-cache-lifetime](performance-review-2026-12-evidence.md#unit-card-cache-lifetime) | summary-cards-6 | partly, low, S | — | partly, low, S | A card's render model is evicted together with its entry's HTML and dropped at every iOS backgrounding, so a card mounted after either rebuilds its whole preview source. Most of the rebuild's cost is summary-cards-1's classifier, and cards already on screen keep their model. |
| [4](#pr-4) | [post-sync-window](performance-review-2026-12-evidence.md#unit-post-sync-window) | lens-idle-growth-3 | corrected, low, S | — | corrected, low, S | Every .syncCompleted makes an open chat re-fetch its window's IDs by OFFSET and re-count its conversation off the main thread, quiet runs included, and the matching answer is dropped |
| [4](#pr-4) | [idle-leads](performance-review-2026-12-evidence.md#unit-idle-leads) | idle-leads/soft-timeout-sleepers | confirmed, low, S | — | confirmed, low, S | withSoftTimeout's sleeper outlives a won race for the whole timeout: about 2.3 KB and one late wake per call, only while the user opens mail or a token refreshes; nothing while idle |
| [4](#pr-4) | [idle-leads](performance-review-2026-12-evidence.md#unit-idle-leads) | idle-leads/list-prune-fetch | refuted, none, S | — | refuted, none, S | The list's per-sync prune is one ID-only primary-key fetch the list contract asks for, measured at 0.05 ms for the 100-row window and 0.3 ms at 1,000 rows |
| [4](#pr-4) | [idle-leads](performance-review-2026-12-evidence.md#unit-idle-leads) | idle-leads/no-html-miss-memo | corrected, none, S | — | corrected, none, S | noHTMLMisses keeps a 90-190 B entry per message whose recovery found no HTML until account work closes; already an optional October hygiene item, not worth a change |
| [4](#pr-4) | [idle-leads](performance-review-2026-12-evidence.md#unit-idle-leads) | idle-leads/fallback-generations | confirmed, none, S | — | confirmed, none, S | FullEmailRemoteImageFallbackBookkeeping.generations keeps about 48 B per message whose remote-image fallback ever warmed; rare, harmless, and deleting entries would break the stale-warm check |
| [4](#pr-4) | [idle-leads](performance-review-2026-12-evidence.md#unit-idle-leads) | idle-leads/ios-foreground-forced-sync | refuted, none, S | — | refuted, none, S | iOS's forced sync on each return from the background is the deliberate freshness of a polled app, about two small requests per return |
| [4](#pr-4) | [idle-leads](performance-review-2026-12-evidence.md#unit-idle-leads) | idle-leads/reply-draft-debounce-runloop | confirmed, low, S | — | confirmed, low, S | The reply-draft debounce's RunLoop.main timer waits out any tracking (an iOS scroll, a Mac menu, resize or held scroller): no quit loses the draft, but a crash in that time loses its tail |
| [4](#pr-4) | [noop-main-commits](performance-review-2026-12-evidence.md#unit-noop-main-commits) | full-email-7 | corrected, low, S | — | corrected, low, S | Each completed reader load re-assigns an unchanged bodyStorageURI and commits the view context on the main thread |
| [4](#pr-4) | [noop-main-commits](performance-review-2026-12-evidence.md#unit-noop-main-commits) | lens-main-thread-2 | duplicate, low, S | — | duplicate, low, S | Duplicate of full-email-7: the same unconditional bodyStorageURI write; its history-transaction claim and medium severity do not hold |
| [4](#pr-4) | [noop-main-commits](performance-review-2026-12-evidence.md#unit-noop-main-commits) | reply-send-3 | corrected, low, S | — | corrected, low, S | A sent text reply's reconcile, and the second attachment mark of every send with files, commit the view context on the main actor with no value changed |
| [4](#pr-4) | [small-chat-costs](performance-review-2026-12-evidence.md#unit-small-chat-costs) | chat-bubbles-6 | corrected, low, S | — | corrected, low, S | Every bubble mount runs NSDataDetector over the row's preview, whole body and snippet (and, for incoming rows, a whole-body newsletter-text scan) off the main thread: about 0.2-4.5 ms of background CPU per row, growing with the body |
| [4](#pr-4) | [small-chat-costs](performance-review-2026-12-evidence.md#unit-small-chat-costs) | chat-transcript-4 | corrected, none, S | — | corrected, none, S | Opening a chat whose newest message is the user's own runs the 20-row reply-target fetch about four times on the main thread, 0.08-0.38 ms each on the Mac: negligible |
| [4](#pr-4) | [small-chat-costs](performance-review-2026-12-evidence.md#unit-small-chat-costs) | lens-main-thread-4 | confirmed, low, S | — | confirmed, low, S | On the Mac each time-lined transcript row builds two DateFormatters as it mounts: about 0.21 ms of main thread per row, against 0.006 ms with kept formatters |
| [4](#pr-4) | [small-chat-costs](performance-review-2026-12-evidence.md#unit-small-chat-costs) | memory-images-7 | confirmed, low, S | — | confirmed, low, S | Each photo or grid cell proves its storage path four times on the main thread as it appears, at 30-31 us a check (a SHA-256 hex built with String(format:), then a URL): about 0.12 ms per photo and 0.75 ms per six-photo grid on the Mac |
| [4](#pr-4) | [stale-connection-retry](performance-review-2026-12-evidence.md#unit-stale-connection-retry) | sync-run-2 | corrected, low, S | — | corrected, low, S | When Google closes a Gmail HTTP/3 connection under in-flight GETs, CFNetwork does not resend them, and the engine waits 1.0-1.25 s before its own retry: about 1.2 s per incident, four incidents in the field day |
| [4](#pr-4) | [send-stale-connection](performance-review-2026-12-evidence.md#unit-send-stale-connection) | reply-send-7 | corrected, low, S | corrected, low, S | corrected, low, S | A reply sent on the send session's stale pooled connection fails with -1005 after its request is written and stays Delivery unknown for at least an hour; rare (no field send reused a connection), flush() and reset() do not renew connections, a session per send does |
| [4](#pr-4) | [mime-memory](performance-review-2026-12-evidence.md#unit-mime-memory) | forward-4 | confirmed, low, M | — | confirmed, low, M | A send with attachments peaks at about 3.8 times their size while the MIME is built, and keeps the whole MIME (1.375 times) referenced for the length of the upload |
| [4](#pr-4) | [mime-memory](performance-review-2026-12-evidence.md#unit-mime-memory) | reply-send-1 | duplicate, low, M | — | duplicate, low, M | Duplicate of forward-4: the MIME build peaks at about 3.8x and, in a Release build, only the MIME (not the raw attachments) is held through the upload |
| [4](#pr-4) | [store-leads](performance-review-2026-12-evidence.md#unit-store-leads) | store-leads | partly, low, S | — | partly, low, S | Of the six store leads only the transcript's recipient prefetch costs main-thread time, and only in large group chats; the other five cost a user nothing |
