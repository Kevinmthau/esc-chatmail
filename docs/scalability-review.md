# Scalability: what is still open

What still slows down or grows as a mailbox reaches 100k+ messages. Checked against the code on 2026-12-31 at `b3adbd65`: by reading it, with nothing run or measured. The numbers are estimates from the October 2026 review unless an entry says otherwise.

The full review, with every finding that has been fixed, is in `docs/archive/scalability-review-2026-10.md`. **A code comment that cites this file by a slug missing below, or by a step of "Suggested order", means that one.**

When a finding is fixed, remove it here in the same change.

| Scale | Messages | Conversations | Who |
|---|---|---|---|
| S1 | 15k | 1.5k | Light user, about a year |
| S2 | 120k | 12k | Heavy user, a few years |
| S3 | 400k | 30k | Newsletter-heavy power user, five or more years |

## Waiting on a decision of Kevin's

- **Gmail quota units** (performance review 3.11). `MessageFetchPacer` allows 40 GETs a second, on the assumption of 5 units per `messages.get` and 250 units a second. The performance review found Google moving to a tighter limit. Confirm the project's effective quota **before April 1, 2027**, which decides if the pacer must count units.
- **Covering indexes for per-chat reads** (performance review 3.10). They would speed up the transcript's pages and the sender-name scan below, at the cost of a new model version and a one-time migration to time on an iPhone first.
- **When a slice may save part-way** (`no-intermediate-saves-destructive-slice`; performance review 1.13). One record that deletes a message, or adds Spam, Trash or Draft to one, holds back every intermediate save of its history slice, even for a message not stored here. A long catch-up then shows and commits nothing until its end, and an app refresh that expires in one keeps nothing. The choice was to be made on a week of the `SyncSaveHold…` signposts; no result is recorded.
- **Mail that skips the inbox to an archived chat** (`non-inbox-arrival-epoch-growth`). Each sync run that brings some makes a new conversation, archived at once: about 7,300 rows a year at 20 filtered senders a day. Routing it into the newest archived chat changes what the user sees. Fetching active rows first in `ConversationCreationSerializer` does not, and could be done now.
- **How far back a new preview version reaches** (`version-bump-full-mailbox-rederivation`). Every bump of `chatPreviewDerivationVersion` derives every received body again, 10 to 35 minutes of background work at S2. A recency window would leave older rows on the old preview for good.

## Large chats

- **Writing a message registers its whole chat** (`inverse-tomany-hub-fault-tax`). Inserting or deleting one makes Core Data register every message of that chat as a fault: about 20,000 objects for one send echo in a 20,000-message chat. The labels and the self Person are fixed; `Conversation.messages` is not. Two strict `XCTExpectFailure`s in `ScaleHubFaultTests` pin it. No fix has been designed.
- **Transcript pages use OFFSET and a COUNT** (`chat-transcript-uuid-join-offset-paging`, in `VirtualScrollState+RowCache.swift`). Cost grows with the chat. Fix: page from the window's edge row, and count only when needed.
- **A send's echo reloads the latest window** (`chat-reconcile-main-count-offset`), as does a deletion or a change inside it: two COUNTs and a page off the main thread, then up to 300 rows mapped on it. Fix: swap the echo's row in place.
- **The sender-name scan is unbounded** (`row-header-distinct-sender-scan`, `ConversationParticipantExtractor.headerDisplayNamesByEmail`). It runs off the main thread, over the whole chat, each time its 300-second cache expires. Reading only the newest messages would change which name wins.
- **Archive and Report Spam load every message of the chat** (`archive-spam-star-main-thread-viewcontext`), off the main thread. The row is dimmed until the save lands. Fix: hide it at the tap.

## Sync and maintenance

- **Label and deletion records are handled one at a time** (`label-ops-unbatched-per-record`, `LabelProcessingPhase`), each with its own `perform` and fetches. Felt in the catch-up after a long absence. Fix: fetch once per slice and apply in order.
- **The six-hourly passes read more than they need** (`six-hour-maintenance-inside-sync-run`): every conversation's key hash, every active conversation twice. Each holds the gate a send waits on. Fix: find duplicates with a grouped count, and batch the hash repair.
- **The participant-set split walks every message in one step** (`participant-split-migration-walk`), for stores from before that split only: 40 to 90 seconds at S2. A protected draft or send makes each sync repeat it. Fix: slice it with a durable cursor, or retire it by raising `OneShotMigration.upgradeFloor`.

## Disk

- **Plain text is most of the store** (`inline-text-row-width`): `Message.bodyText` is uncapped and inline, 0.7 to 1.0 GB at S2. Fix: measure real lengths, then move it to disk or cap it. Do not cap `cleanedSnippet`.
- **Some files are never evicted.** The 90-day pass keeps bodies with inline images or likely invites (`html-bodies-no-retention`), and originals of videos, other documents and sent mail (`attachments-eager-permanent-download`). Eviction is by age with no size cap, by Kevin's decision.
- **A store backup is not used to restore anything** (`recovery-backups-unpruned`). Backups are pruned, but the queued actions in one are never replayed, so Reset Mailbox loses them.

## Smaller items

| Item | What is still true | Fix |
|---|---|---|
| List window | It only grows until the filter or search changes (`conversation-list-window-full-refetch`) | Trim it at the top of the list |
| `RenderedMessageCache` generations, `AttachmentCacheActor.cacheIdentitiesByAttachmentId` | Emptied only on a memory warning or the iOS background trim, so in practice never on a Mac | Bound them |
| `GoogleDriveSharedFileMetadataProvider.cachedMetadata` | Unbounded until sign-out | `NSCache` |
| `ParticipantRollupDependencyTracker.emailGenerations`, `HTMLContentRecoveryService.noHTMLMisses` | Unbounded, and small | Sweep |
| Pending-action queue | `clearLocalModifications` decodes every live payload after each success | Parse once per run |
| Abandoned pending actions | Never pruned by age, and they keep empty conversations alive | Prune after 30 days |
| Send records | `reconcileAbandonedOptimisticSendMutations` fetches all of them on the main actor at launch | Fetch only those to convert; never delete or resend one |
| `removeStaleLabels` | Counts each user label's messages through the relationship | Count in the store |
| Sole-message test | `conversation.messages?.count` for each unread arrival | Pass "just created" |
| Display-name fan-out | Walks a Person's conversations one by one | One objectID fetch |
| `mergeDuplicatePersons` | One `perform` and one save over every Person | Save per group |
| List-title repair | Prefetches every message of some lists at each launch | Use the bounded sender query |
| Labels on new mail | One fetch per message where the account has user labels | Resolve once per batch |
| New Gmail labels | Read by the initial sync only; no view shows user labels today | Refresh now and then |
| `ModificationTracker` | Copies its set on each insert | Mutate in place |
| Missed-message cursors | One per distinct query, expiring after 24 hours | One per window |
| Sync progress | No view reads `SyncEngine.uiState` | Show "Loading older mail" |
| `Message.id` conflict | No test of the constraint on a SQLite store was found | Add one |
