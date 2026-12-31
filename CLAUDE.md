# CLAUDE.md

Native SwiftUI Gmail client (chat-style mailbox) for iOS and the Mac (`docs/mac-app-plan.md`). The `web/` PWA the Mac app replaced was deleted on 2026-12-03. `AGENTS.md` and `CONCURRENCY.md` are the pre-existing agent docs; this file does not replace them.

**This file is the brief, not the rules.** Each area's full rules are in `docs/contracts/`, and a line here leaves most of them out. **Before changing code an area covers, read that area's file.** Where the two seem to differ, the area file wins. "In `sync.md`:" below means `docs/contracts/sync.md`. A new rule goes in the area file with its reason; add a line here only for what must be known before opening that file, and keep it to a sentence or two.

The area files:

- `docs/contracts/build-and-ci.md`: release build and launch smoke, Mac build safety, the Mac test plan and host, CI toolchain traps.
- `docs/contracts/testing.md`: main-queue test contexts and the ConcurrencyDebug plan, hosted accessibility tests, the fake Gmail, the scale harness.
- `docs/contracts/account-boundary.md`: `AuthSession` orchestration, participants and reopen, store isolation, `TokenManager`, `CacheCoordinator`, the account-work lease and `MessageActions`, the held account, the pending-action queue, sign-out file cleanup.
- `docs/contracts/sync.md`: sync cursor and staging detail, ledger and escape hatch, paged resume, app refreshes, pacing, recovery repair, background tasks, server time, mailbox start, rollups, store maintenance, cadence.
- `docs/contracts/outbound-send.md`: send session and upload, the outcome matrix, optimistic creation and stamp, "Delivery unknown", reply and compose drafts during a send.
- `docs/contracts/store-and-schema.md`: the versioned model, Core Data and store loading, objectID predicates, missing and evicted bodies, eviction, backups.
- `docs/contracts/mail-content.md`: MIME and transfer decoding, attachments and downloads, HTML parse admission, text derivation cost, untrusted URLs and web views, snapshots, preview repair and launch passes, rich-content verdicts.
- `docs/contracts/people-and-conversations.md`: Contacts reads, conversation keying, display names, one chat per contact and reply addressing, self-aliases.
- `docs/contracts/list-and-transcript.md`: the conversation list, bubble caches, the transcript's bubble, reveal, window and follows, card metrics.
- `docs/contracts/accessibility.md`: row and control accessibility, VoiceOver announcements, placeholders, Dynamic Type and contrast.
- `docs/contracts/mac.md`: the Mac's UI, and the bubble and composer style values both platforms take: single instance, sheets and sign-out, sidebar, bubble and composer styles, drop and paste, attachment save, open and drag, window and quit.
- `docs/contracts/logging-and-diagnostics.md`: logging and redaction, the background-run journal, MetricKit and Share Diagnostics.

## Build, test, lint

Always use the wrappers: they resolve an installed `iPhone 17 Pro` by device ID (newest available runtime), respect an explicit `DESTINATION`, export `DEVELOPER_DIR` to the Xcode app toolchain (plain `xcodebuild` otherwise resolves to Command Line Tools), and `cd` to the repo root. `Scripts/run-tests.sh` run bare works but auto-picks the first available iPhone simulator, sets no `DEVELOPER_DIR`, and passes no `-project`.

```bash
export "$(bash Scripts/prepare-simulator.sh)"       # boots a sim + pre-grants Contacts, pins DESTINATION to it
./Scripts/codex-build.sh                            # xcodebuild build, Debug, iPhone 17 Pro sim
./Scripts/codex-test.sh                             # full suite, default test plan (esc-chatmail.xctestplan)
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/SyncRunCoordinatorTests'
./Scripts/codex-test.sh --performance               # Performance.xctestplan: PerformanceRegressionTests and the scale harness
./Scripts/codex-test.sh --concurrency-debug         # ConcurrencyDebug.xctestplan: its suites again under -com.apple.CoreData.ConcurrencyDebug 1, serially
./Scripts/codex-test.sh -parallel-testing-enabled NO # escape hatch for the Core Data parallel flake
./Scripts/lint.sh                                   # SwiftLint, advisory; silently exits 0 if swiftlint isn't installed
```

macOS (`docs/mac-app-plan.md`):

```bash
DESTINATION='platform=macOS' ./Scripts/codex-build.sh CODE_SIGNING_ALLOWED=NO                 # compile check of the app, unsigned
DESTINATION='platform=macOS' ./Scripts/codex-build.sh --for-testing CODE_SIGNING_ALLOWED=NO   # app and test target, unsigned, nothing run: a compile check (delete the built MushMail.app after it)
DESTINATION='platform=macOS' ./Scripts/codex-test.sh -allowProvisioningUpdates                # Mac.xctestplan; the flag only on a machine's first signed Mac build
DESTINATION='platform=macOS' ./Scripts/codex-test.sh                                          # Mac.xctestplan once the Mac profile exists
DESTINATION='platform=macOS' ./Scripts/codex-test.sh --ci-mac-host                            # as CI runs it: ad-hoc-signed host under com.esc.inboxchat.ci, KeychainServiceTests skipped
```

- One scheme (`esc-chatmail`), project container `esc-chatmail.xcodeproj`, never a `.xcworkspace`.
- Start with the narrowest suite; the full run is thousands of tests and slow.
- `SWIFT_TREAT_WARNINGS_AS_ERRORS = YES` in Debug/Release xcconfigs: a new warning fails the build.
- SwiftLint is advisory by design (`|| true`, no `severity: error`, size/complexity rules disabled, tests excluded). Do not reshape code to satisfy it, and do not make it blocking.
- Wrap a test file that uses UIKit or BGTask types whole in `#if os(iOS)` (or per test with `#elseif os(macOS)`, as the `Platform/` shim tests do), or the Mac test build breaks; CI's "Build & Test (macOS)" job catches it.

In `build-and-ci.md`:

- **Never launch an unsandboxed Mac build.** Its fresh-install and sign-out cleanup delete the user's real `~/Documents/Messages` and `~/Documents/Attachments`. An unsigned build is unsandboxed yet launchable: delete its `Build/Products/Debug/MushMail.app` after a compile check. `CODE_SIGNING_ALLOWED=NO` is for compile checks only.
- **Nothing gates TestFlight on CI:** Xcode Cloud archives every push to main at once, so read a PR's CI before merging it.
- **Release:** `CONFIGURATION=Release` makes `codex-build.sh` build it. `Scripts/launch-smoke.sh` erases its device: never run it on the wrappers' default simulator.
- **Mac tests:** a `platform=macOS` destination runs `Mac.xctestplan`, in the app's real container, so a suite added there stays in temp directories, in-memory stores, mocks and UUID-named keychain services. Never pass `-destination` or `-testPlan`, never make `KeychainService` tolerate -34018, and never loosen a Mac pin that fails on macOS 26.
- **Mac target:** every Mac setting is `[sdk=macosx*]`-scoped, and `PRODUCT_NAME`, `PRODUCT_MODULE_NAME` and the tests' `TEST_HOST` go together. The first signed build on a machine needs `-allowProvisioningUpdates`.
- **iPad is not a destination for now** (Kevin's call): `TARGETED_DEVICE_FAMILY = 1`, no `~ipad` keys.
- **`prepare-simulator.sh`:** skipping it locally can hang the first Contacts-touching test forever.

In `mac.md`: one Mac process at a time uses the container (`MacSingleInstanceGuard`, a kernel `flock`, never a PID or marker file), and no test may take the container's own lock.

## Layout

- `esc-chatmail/` is the app target; `Services/` holds nearly all logic, with Sync, Send, Caching, HTMLContent/HTMLSanitization, EmailDOM (SwiftSoup) and Chat the dense areas.
- App and unit-test targets use filesystem-synchronized groups: new `.swift` files are picked up automatically. Never hand-edit `project.pbxproj`.
- Test directories broadly track `Services/` subsystem names but are not a strict mirror; shared fakes live in `esc-chatmailTests/TestSupport/` (`Mocks/`, `Builders/`, `TestCoreDataStack.swift`, `FakeSyncClock.swift`).

In `store-and-schema.md`:

- **Entity classes** are in `Services/CoreData/ManagedObjects.swift`, their `@NSManaged` props in `Services/Models/<Entity>+Extensions.swift`, with a few exceptions. A new attribute means the versioned model **and** the file with that entity's props.
- **A schema change** is a new version directory (`esc-chatmail/Models/CoreData/ESCChatmail.xcdatamodeld`, current version `ESCChatmail 12.xcdatamodel`) plus the `.xccurrentversion` bump, never an edit to a shipped version; an index-only change also sets a new `versionHashModifier`. Never add `Person.messageParticipations` back, and never silence the missing-inverse warnings.
- **System labels** are optional `Message` flags (`SystemLabel`) where NULL reads NO: a filter for a label's absence takes the `== nil` disjunct.

## Account-generation boundary (break this and data leaks across accounts)

Every account-scoped subsystem is fenced by an admission flag plus a monotonic generation: roughly two dozen participants today. Enumerate them with `grep -rn 'func reopenAccountWork\|func reopenAdmission' esc-chatmail/` rather than trusting a number here.

- **Participant contract** (duck-typed; there is no shared protocol): `private var acceptsAccountWork`, `private var accountGeneration: UInt64`, `captureAccountGeneration() -> XAccountGeneration?` (nil while closed), `isAccountGenerationCurrent(_:)`, a close method, `reopenAccountWork()`. Define your own nominal token struct; never pass raw integers or another subsystem's token. `MessageBubbleHTMLAnalysisCache` is the smallest complete example.
- **Caller contract:** capture tokens once up front (bail if any capture returns nil), re-validate after **every** await before using or storing a result, and pass `expectedAccountGeneration:` down into async writes. Multi-participant callers build a composite context (`MessageBubbleLoader.captureAccountWorkContext()`).
- Closing must **drain**, not just flip a flag: cancel and `await` every in-flight task before clearing storage. Producer closures retain old-account content even when their final write is generation-rejected. Naming encodes it (`...AndAwait`, `...AndClear`). Reopen guards refuse while work is outstanding, so a leaked task silently keeps the subsystem closed for the next account.
- Add boundary regression tests next to `AuthSessionTests` / `HTMLContentAccountBoundaryTests`; the standard shape is "stale generation is rejected after reopen".

In `account-boundary.md`:

- **All orchestration lives in `AuthSession`**, on one FIFO transition gate and in one order: close admission, quiesce, cancel and await, clean up, reopen, end quiescence, and only then publish authenticated UI. Never start a transition from inside one (gate waits are uncancellable and not reentrant). A new removal path calls `removeAccountState`; Google sign-out goes only through `signOutGoogleSession`.
- **A new participant** is wired into `AuthSession`'s injectable closures or `HTMLContentLoader.closeAccountWorkAndClearCaches()`'s fan-out, or it never closes. A new path that publishes a session calls `pendingActionAuthenticationDidRecover`. Account-scoped state with no work to drain resets through `resetSyncStorageState`.
- **The alias caches** are invalidated only through `invalidateAccountAliasCaches`, after the store reset, never inline.
- **Reopen is all-or-none:** anything but `.reopened` publishes no session, and its failure causes are not interchangeable (`AuthRestoreReopenPolicy` decides the credentials' fate). It must recreate the directories cleanup deleted.
- **Store isolation:** publish no authenticated UI before `prepareLocalStoreForAuthenticatedAccount(_:)` returns. Any doubt about whose rows are in the store is the full cleanup.
- **`TokenManager`** has a sign-out epoch of its own. A new token-producing path publishes only through `adoptTokens(access:expirationDate:ifCacheEpochMatches:)`. Answer a 401 with `refreshToken(rejecting:)`, never `refreshToken()`; messages.send keeps at most one refresh-and-resend.
- **`CacheCoordinator`** captures the generation on the **posting** context's queue, before `.receive(on: .main)`; any new notification-driven invalidation captures at post time too. Never resolve a deleted object's ID after the save. Deleted rows' files go only through `HTMLContentHandler.deleteHTML(forDeleted:…)` and `AttachmentCacheActor.deleteFiles(at:…)`.
- **Local mutations take the non-exclusive lease**, and its holder must **never** wait on the exclusive boundary (`waitUntilIdle`/`beginRun`/`acquireRun`) before releasing: teardown drains leases, so that deadlocks. A queued action's `PendingAction` row is staged in the save of the change it describes.
- **`MessageActions` changes labels and read state only on a background context**, inside the conversation's `ConversationRollupMutationSerializer` block. A send takes the cleanup-sensitive gate, then its conversations' turns; a turn holder never asks for the gate, or both hang.
- **A held account is not a session** (`AuthSession.heldAccount`: a launch restore that could not finish): nothing syncs. A retry is the bootstrap's single-flight restore, never `restorePreviousSignIn()` directly, and no timeout goes around the restore's continuation.
- **The pending-action queue** is strictly oldest-first, and whether a run may start is `closedProcessingGate` alone. A failure while offline spends no budget. The background drain never calls `ensureInitialized()` and makes one attempt per request.
- **A sign-out's files:** a new on-disk store of mail-derived data is added to `AuthSession.clearMailDerivedCaches` or to a participant's close. A directory removed whole goes through `RetiredAccountDirectory.takeOutOfUse`, whose tombstone guard stays.

In `list-and-transcript.md`: every parse in `ParsedEmailProvider` stays registered until its task returns, so a new way of dropping one moves it to `abandoned`, never forgets it.

## Sync cursor and staging invariants

`SyncEngine` is a facade over `InitialSyncOrchestrator` / `IncrementalSyncOrchestrator`, gated by `SyncRunCoordinator` (single-flight).

- **Nothing but the orchestrator's own save points may save the sync context.** `SyncFailureTracker`, both checkpoint stores and `AccountPersister.setAccountHistoryId` stage into the caller's context, so the failure ledger, the durable counter, the continuation token and the Account cursor commit or die together.
- Advance the Account `historyId` only when `planHistoryAdvance` returned `shouldAdvance` **and** the history slice is terminal (`nextPageToken == nil`). A truncated slice stages the continuation token and leaves the cursor frozen; a non-advancing slice moves neither.
- Apply `SyncFailureTracker` success-side effects only via `commit(_:)` **after** the final save succeeded; discard the plan on save failure. A plan comes only from `planHistoryAdvance`.
- **A failed Core Data read is never "absent" or "empty"**, in or out of the cursor path: `planHistoryAdvance` answers `.held`, a lookup `.lookupFailed`/`.failed`, `AliasManager.loadFromCoreData` nil with nothing cached. Never `(try? fetch) ?? []`.
- `MessageProcessor.processGmailMessage` says by *whether it throws* if the content could be materialized: a thrown error means the message **must not be persisted as-is**. Classify any new body or attachment error explicitly: throws, deterministic per-part failure (does not throw), or best-effort probe.
- Cancellation always propagates as a thrown error and is never recorded as a per-message verdict: a partial partition would look like a clean batch.
- `recordFailure` **replaces** the deferred set and must never truncate; a staging failure latches `deferredStagingFailed`, which blocks the escape hatch.
- Every run opens a `ModificationTracker` transaction and must commit+consume on success or roll back on every error path.
- `MessagePersister.saveMessages` prepares concurrently and writes nothing, then persists strictly in the caller's order: pass chronologically sorted messages, never in a `Set`'s order.
- Extend the pinning suites `sync.md` lists (`IncrementalSyncCursorTests` first) for any sync change.

In `sync.md`:

- **Account-scoped aborts** (`APIError.isAccountScopedSyncAbort`: auth, revoked credentials, quota) are run-level: put the IDs in **no** failure bucket, stop, rethrow so nothing commits. `rateLimited` is not one.
- **Dispositions:** every attempted ID lands in exactly one `MessagePersistDisposition` bucket. Only `.failed` and fetch failures freeze the cursor; 404s and deliberate exclusions must not. Never narrow `SliceReplayFilter`'s refusals to skip.
- **A refetch of a stored row** changes labels by difference (`ExistingMessageLabelDiff`), never by clearing and re-adding.
- **Escape hatch:** strikes are spaced by `SyncFailureStrikePolicy`, and transient failures are strikes like any other: never exempt them or make them account-scoped aborts.
- **The ledger:** `deferred` rows are retried by the re-scan, `abandoned` ones only by the drain. A row at the cap becomes `exhausted` and is kept, never deleted. A clean advance deletes deferred rows only.
- **Paged resume:** each page's save stages its `PagedSyncProgress`, never apart from that save. A resumed run advances to the stored watermark, never its own profile's.
- **App refreshes** run the history slice and one list call only, and never wait out a rate limit. A missed-message cursor is applied in the run's commit, never at list time.
- **Pacing:** every message GET goes through `MessageFetchPacer`. Retry jitter only lengthens a wait. A run Gmail limited opens `SyncRateLimitBackoff`, which has no bypass.
- **History-recovery repair** (`HistoryRecoveryRepair`): only Gmail's answer for a row changes it, never the user's own unsent row, a ledger row or one with a live pending action.
- **Background sync** follows the foreground's cursor rules; `BackgroundSyncManager` writes no cursor. Nothing cancels a foreground holder from a background handler, whose wait is `acquireRunWithTask`, never `waitUntilIdle` or `acquireRun`.
- **Injected defaults:** the orchestrator, `SyncReconciliation` and `SyncFailureTracker` must be given the same `defaults:` store, and share one `serverTime:` source.
- **Network preflight:** a run started on a path known to be unsatisfied is skipped; keep that skip. The three network monitors stay apart, and nothing may `cancel()` a shared `NWPathMonitor`.
- **Time:** every Gmail `after:` floor uses `ServerTimeSource.conservativeNow()`, and corrections only move a floor earlier. A persisted cadence asks `WallClockCadence.isDue`.
- **`installTimestamp` is the mailbox's start**, moved to now in two places in `AuthSession` only. A store reset with no sign-out moves nothing.
- **Rollups** are recomputed and saved inside one `ConversationRollupMutationSerializer.performThrowingSyncMutation` block. A write tracks its conversation (`ModificationTracker`); the only two inline rollups are for a conversation a message left. A large conversation is read with bounded queries, and a partial answer is never applied.
- **Store maintenance** is a run of its own (`.maintenance`): never ask for it from inside a run or a lease. A new hygiene job is a step of `DataCleanupService.storeHygieneSteps`. A read whose empty answer lets files or rows be deleted calls `CoreDataStack.requireAttachedStore(in:)` first.
- **A run that finds nothing commits nothing:** a new per-run stager leaves alone a row that already holds the value. The 60 s foreground loop never stops (`SyncCadencePolicy`).

In `mail-content.md`:

- **A body is read by one walk**, `MIMEBodyExtractor`, for sync and recovery both. A file, and anything inside one, is never a body.
- **Transfer decoding is one decoder**, `TransferEncodingDecoder`. Never heal stored rows at display time or in place; damaged rows are refetched through `BodyDamageRepairQueue`. Bump `BodyDamage.decoderVersion` with a decoder fix stored rows should get.

## Outbound send (non-idempotent; never resend)

- Gmail `messages.send` has no idempotency key. `sendMessage` uses `allowsRetransmission: false`, which `performRequestWithRetry` and `GmailRetryPathBehavior` take with no default, so every caller says which kind of request it makes (reads and label changes pass true). Never route a send onto a retrying/idempotent path.
- The transmission-admission barrier is `try Task.checkCancellation()` + `try await beforeTransmission()`, the last safe point before URLSession admits the request. New work goes **before** it, never between it and the request.
- **What a failure means is one pure function, `OutboundSendFailurePolicy`**, keyed on `TransmissionBarrierState.isPersisted`; a new error class or outcome goes there, never into a catch arm. Before the barrier a send rolls back to the composer or is kept as "Not sent". After it, anything ambiguous or cancelled is recorded and succeeds, never retried, and only a definite rejection is "Not sent". What an `APIError` proves is `APIError.nonIdempotentSendProof` alone. Misclassifying an error class is a duplicate-send hazard.
- There is no user-facing resend affordance. Cold recovery (`reconcileAbandonedOptimisticSendMutations`) never retries; it only converts markers.
- Sends flow `reserve()` → `ownPreparation` → `handOff` → `admitTransmission` (the linearization point; after it the send is drain-only). Re-check `isActive(reservation)` after suspensions.
- Inserting an optimistic outgoing message bumps `lastMessageDate` and `snippet` only. Do **not** set `conversation.hasInbox = true`: an outgoing message is not inbox presence, and setting it resurrects archived chats on send.
- Coverage: `GmailSendServiceOptimisticFailureTests`, `ComposeSendOrchestratorTests`, `OutboundMessageCoordinatorTests`.

In `outbound-send.md`:

- **The session:** messages.send rides its own (`GmailAPIClient.createSendSession`), and its body is streamed from a file to the upload endpoint. Raising `NetworkConfig.sendResourceTimeout` is a decision.
- **The Message-ID is deterministic** (`MimeBuilder.messageId(forOptimisticMessageID:)`): it is how sync matches the echo. Never give `messageId:` or `beforeTransmission:` a default.
- **Optimistic creation** runs inside the cleanup-sensitive gate and then the turns of the conversations it may anchor to. It has two builds, on and off the main actor: change what it writes in both. Its one date is `OptimisticSendStampPolicy`'s, never `Date()` or `conservativeNow()`.
- **Optimistic hashing** uses `AliasManager.shared.getAliases(from: viewContext)`, never a cache-only read, or the chat forks.
- **On API success** do **not** rename or delete the optimistic row: sync replaces it in the transaction that persists the echo, and the echo's bubble must read as the optimistic one did. A new preview-derivation step that changes own text needs the same answer.
- **Merges, dedup and cleanup** exclude every conversation an in-flight `OutboundSendMutationRecord` names.
- **A record's state** is read and written only through `OutboundSendRecordState`; never collapse its predicates to "is a marker". `missingRecordIsError` is true only for `recordRemoteSendAdmission`.
- **"Delivery unknown"** is resolved by a lookup (`DeliveryUnknownProbe`), never retried. "Not sent" needs both witnesses and the store's agreement: never narrow them.
- **A reply's draft** has one writer, the newest presented composer (`ChatReplyComposerDirectory`). From tap until the reply has a durable owner the send holds an `UnpersistedSend`, and every exit path must `end()` it.
- **Order:** chat replies to one conversation transmit in tap order, each awaiting its `OutboundConversationSendSequencer` turn strictly before the barrier; every path must `finish()` its turn. `OutboundConnectivityGate.waitForUsablePath` is the only connectivity wait and stays before the barrier.
- **A compose sheet's draft** (`UnsentComposeDraft`) is deleted only in the optimistic send's own save or by the user's discard, never at admission or after the barrier.

## Conventions

- **Concurrency** (`CONCURRENCY.md`): `actor` for stateful multi-task services, `@MainActor final class ... : ObservableObject` for view models. `SWIFT_STRICT_CONCURRENCY = minimal` is a ratchet floor. `@unchecked Sendable` is a debt marker: carry a `///` comment naming the synchronization that justifies it.
- **Managed objects never cross context or actor boundaries.** Pass `NSManagedObjectID`, re-resolve on the destination context, map to `Equatable` value snapshots (`ChatMessageRowModel`) for SwiftUI.
- **DI:** default-valued initializer parameters: `.shared` defaults for services, `@escaping @Sendable` closures for behavior/time (`SyncClock`, `makeBackgroundContext`, `saveContext`). New code takes a narrowed feature bundle from `Dependencies` (`makeChatDependencies()` etc.) rather than reaching for `.shared`. Top-level views get `Dependencies` and `AuthSession` via `@EnvironmentObject` (see `Dependencies.swift`'s own usage doc); child views and services take constructor injection with a `Dependencies.shared` fallback. Off the main actor, read `GmailAPIClient.shared` through `SharedGmailAPIClient.client()` (`CONCURRENCY.md`).
- Errors are domain `enum X: LocalizedError` with an `errorDescription` switch and doc comments distinguishing near-identical cases. No release-path `fatalError`.
- Comments here are load-bearing "why" notes recording past bugs and deliberate non-obvious choices. Preserve them; an unexplained deviation reads as a defect. One type per file, large types split as `Type+Facet.swift` with the base file's header enumerating the split. `///` doc comments only.
- View decisions live in pure `enum XPolicy` static-function namespaces so bodies stay declarative and testable.

In `store-and-schema.md`:

- **Core Data:** save via `context.saveOrLog(operation:category:)` or `await context.performSaveIfNeeded(caller:)`, not `try? save()`, inside the owning context's `perform`. A hand-built context sets `NSMergeByPropertyObjectTrumpMergePolicy` itself. A migration-family load error never deletes the store, and a background launch opens no store that would migrate. Never write SQL against Core Data's Z-tables.
- **A conversation's messages are asked for by its objectID** (`conversation == %@`), never by `conversation.id == %@`. A new hot fetch over `Message` gets a plan test in `ScaleQueryPlanTests`.
- **A body file that is gone is a body to fetch again**, never a body the message never had: no verdict is re-derived from the row's plain `bodyText`.
- **`Message.lastViewedAt`** is written by one batch update and read through no context.
- **Mail not opened for 90 days loses its files, not its rows** (`ContentEvictionPass`), never a `local_` original. A new view that draws an attachment asks `Attachment.needsRedownloadToDraw`; a new reader of the whole file asks `needsRedownload` and the downloader first.
- **The mailbox is left out of device backups:** never write `isExcludedFromBackup` outside `BackupExclusion`, and mark every directory where it is created.

In `mail-content.md`:

- **Bodies and attachments live on disk.** Body files go through `HTMLContentHandler`, never raw `FileManager`. Never read `Attachment.localURL`/`previewURL` directly: use `readableLocalURLValue`/`readablePreviewURLValue`. A download is `GmailAPIClient.downloadAttachmentFile`, streamed to a file, never a background configuration.
- **A received attachment downloads only when something asks for it**, never ahead of time. `queued` is a resting state, never "a download is under way". One refused for space is never `.failed` and never retried.
- **`Attachment.width`, `height` and `pageCount` are `Int16`, and the values are the sender's:** convert through `AttachmentMetadataBounds`, never `Int16(_:)`. A new view of a stored preview passes its frame, or it decodes the preview whole.
- **HTML nesting depth is the sender's:** every SwiftSoup parse of a string goes through `EmailDOMParseAdmission`, never `SwiftSoup.parse` or `Parser` directly. A refusal runs the caller's failure branch and never throws out of `processGmailMessage`.
- **Text derivation reads the sender's text whole, so no step of it may be super-linear in that text.** Markup goes through `HTMLMarkupScan`; a new pattern whose first atom is a repeated class needs a start guard or its own proof.
- **A signature is decided with who sent the message** (a required `SignatureSender`), and evidence only adds a removal. `Message.cleanedSnippet` is the bubble's own derivation: never a word the bubble does not show.
- **The body-reading launch passes quarantine a row that kills the app** (`LaunchPassRowQuarantine`). A new pass that derives stored bodies takes a guard of its own.
- **Untrusted URLs from email content:** fetch through `SSRFGuardingURLSession.shared`, never `URLSession.shared`, **and** reject the initial URL with `PrivateNetworkAddressDetector.isPrivateOrReserved(_:)`: both halves are required. Every web view that renders email HTML takes `EmailWebContentNetworkRules`.
- **Every `WKNavigationDelegate`** implements `webViewWebContentProcessDidTerminate`, and reloads only content it holds, at most three times.
- **The sanitizer's output is read by WebKit, not SwiftSoup:** never take `math`, `svg`, `xmp` or `noembed` out of `EmailDOMHTMLSanitizer`'s lists, and put a newly kept tag to `EmailDOMHTMLSanitizerWebKitReadingTests`.
- **Dark previews** take the dark page only where the email sets no colors (`HTMLPreviewPage`); never force a text color over an email that sets one. What the app writes into a forwarded or answered email goes in at `OriginalBodyStart`, never at the first `<body`.
- **A preview snapshot taken with an image missing** is kept in memory only (`HTMLPreviewSnapshotImageOutcome`). New blocking of image loads is answered in `isBlockedOnPurpose` too.

In `people-and-conversations.md`:

- **A Contacts lookup only reads, and `Person.avatarURL` is dead.** Never write a Person row from a Contacts read; photos and names are ranked live.
- **Conversation keying** is `Conversation.participantHash`, from `calculateParticipantHash` or `calculateListConversationHash`, both CANONICAL: never duplicate the hashing. A nil `Message.strictParticipantSetIdentity(myAliases:)` means **do not re-home**.
- **A display name is the sender's, and so is any address written in it.** Never join a parsed name back to its address and parse the result.
- **One chat per contact:** the addresses one contact card lists are hashed as one. `ContactLinkedAddressStore.adopt` is called only inside `DataCleanupService.unifyConversationsByContactIfNeeded`'s hold. Contacts that cannot be read are never an empty map. The composer never works out recipients itself; it asks `OutboundReplyContextBuilder.replyAddressing`.
- **Self-aliases from Contacts** are adopted only with the link map and never emptied by unreadable Contacts; `AliasManager` reads no Contacts.
- **Participants are shown in address order** (`ConversationParticipantExtractor.participantsInDisplayOrder`), never in the order `conversation.participants` iterates. This has no part in the hash.

In `logging-and-diagnostics.md`:

- **Logging:** only `Log.debug/info/warning/error(_:category:)` and `Log.diagnostic(_:level:_:category:)`, always with an explicit `category:`. Redaction is a hard rule at the call site (`Log.redact(email:/address:/url:/error:)`, `Log.hashIdentifier(_:)`); pass errors to `error:`, never interpolate them. `\(unredacted:)` is only for values the app makes. An app error enum that wraps an error prints only its ordinal unless it has a case in `RedactedErrorChain`: give a new one a case, never a `CustomNSError` conformance.
- **The background-run journal and MetricKit records (iOS)** hold no mailbox data and are sent nowhere. A new MetricKit key is dropped until it is added to `DiagnosticsPayloadProjection` on purpose, and a new `health` field is never a string of the mailbox's.

## Testing

- 100% XCTest: `import Testing` appears nowhere. Names are `test<Subject>_<scenario>_<expectedOutcome>`.
- Unit tests run hosted in the app process, and `initializeApp()` deliberately no-ops under `RuntimeEnvironment.isRunningUnitTests`. Prefer `CoreDataStack(persistentContainerForTesting:)` over `.shared`.
- Isolate tests touching process-global singletons with UUID-suffixed identifiers plus explicit invalidation; there is no automatic global reset.
- Test retry/backoff semantics against the **real** `GmailAPIClient` through `StubURLProtocol`: mock-based retry tests are vacuous. `MockGmailAPIClient` is for everything else.
- Avoid the real Contacts store in tests: inject `contactEmailLoader` / `accessRequester`, `loadContactAddressLists` and `contactsAuthorizationStatus` for a `ContactLinkedAddressStore`, and `contactReader:` (a `ContactStoreReading`, which a test can count) and `notificationCenter:` for a `ContactsResolver`.
- Anti-masking is house style: tests guarding a fix carry a `Revert-check:` comment naming the production symbol whose removal makes them fail, and a `HONEST SCOPE` comment where a test cannot survive a revert. Revert-check every new regression test hunk-by-hunk.
- Message cleaning / preview routing / newsletter scoring regressions go into `esc-chatmailTests/TestSupport/Fixtures/golden_message_corpus.json`, replayed by `GoldenCorpusReplayTests` in `esc-chatmailTests/Sync/MessageProcessorTests.swift`.
- There is no UI test target (the never-run `esc-chatmailUITests` and the app's `UI_TEST_MODE` / `UI_TEST_AUTHENTICATED` hooks were removed). `PerformanceRegressionTests` runs only under `--performance`.

In `testing.md`:

- **Core Data:** use `TestCoreDataStack`, never `NSPersistentContainer(name:)`, and save via `stack.saveViewContext()`. A `@MainActor` suite whose code under test touches its context without `perform` takes `stack.makeMainQueueViewContext()`, never `stack.viewContext`.
- **`ConcurrencyDebug.xctestplan`** lists suites measured clean under the flag: add one only after running it under the flag, never from a grep. Say what you are about to run first, since a crash raises the system's crash dialog.
- **Waiting:** await the code's own task where it hands one back, else `pollUntil` (`TestSupport/XCTestCase+Async.swift`), never a fixed number of `Task.yield()` or another private `waitUntil`. Use `FakeSyncClock` for backoff/pacing, not real sleeps.
- **Source pins** read files with `repositorySource(_:)`, never by walking up from `#filePath`.
- **Mounted views:** use `MacOffscreenHost`, `MacMessageRowStandIn`, `FileBackedAttachmentFixture` and `SheetStubWindow` on the Mac, and `HostedAccessibility` for what VoiceOver is given on iOS; do not write another copy. No stand-in window may outlive its test.
- **What a sync run asks Gmail** is tested with the real client over `FakeGmailMailbox`. A new endpoint, format or search term is added to the fake, never answered by a catch-all.
- **The scale harness** (`ScaleQueryPlanTests`, `ScaleHubFaultTests`, under `--performance`) checks any change to a fetch's SQL, an index or what a sync write touches. It asserts structure, never a time. An `XCTExpectFailure` is removed by the fix's own change, never added to make CI green.

## Traps

- The working tree is often dirty with the user's in-progress work, sometimes a large change set: `git status` before assuming HEAD == working state. Never `git checkout --`, `git stash`, or `git restore` a tracked file to "undo" your own edit: that discards the user's work too. Undo your edits in place.
- `esc-chatmail/Configuration/{Debug,Release}.xcconfig` are tracked on purpose: public client identifiers, not leaked secrets. Do not remove or relocate them.
- `docs/archive/` holds closeouts of finished campaigns, not roadmaps; their file paths and some claims are stale (see its README). What is still open for large mailboxes is in `docs/scalability-review.md`.
- Deliberate asymmetries not to "fix": `AttachmentCacheActor` does not bump its generation on `clearCache(level:)`, which memory pressure and the iOS background trim drive; `AuthSession.reopenHTMLContent` closes `CacheCoordinator` first even at cold launch.

In `build-and-ci.md`:

- **Actor calls inside default-argument closure literals** (e.g. in `AuthSession.init`) compile *without* `await` and still hop. Adding the "missing" `await` is a warning, so it fails the build. Build before "fixing" one.
- **CI builds with Xcode 26 (Swift 6.3), this Mac with Xcode 27 (Swift 6.4)**, so a local pass can still fail CI. Under 6.3 a `private var x = value` makes a view's memberwise initializer private, and a `context.perform` block may not capture a non-`Sendable` value.

In `list-and-transcript.md`:

- **The conversation list:** no live `@FetchRequest`/FRC in `ConversationListView`; the view model's `objectsDidChange` pipeline owns updates. A failed window fetch throws, never an empty mailbox. Pages are never fetched by OFFSET. A row that shows another Person field carries it in `ConversationSnapshot.participantDisplayNames` and `ConversationListPersonChangePolicy`.
- **A row's date** is redrawn at a new day by `CalendarDayClock`, never by putting the day in the snapshot or reloading the window.
- **`RenderedMessageCache`** producers run in tasks of their own: a new way of dropping one keeps it in `retired` until it returns. A cancelled preview load never falls back.
- **The iOS background trim** removes stored entries and nothing else: it moves no account generation and never stands in for a drain.
- **The verification-code card:** `VerificationCodeReader` answers nil on doubt; never loosen it to catch a sender, add the wording. A change to its answers bumps `richContentVerdictEpoch`.
- **A calendar invite's note** is `CalendarInviteNoteExtractor`'s, nil where no line opens Google's block: never a guess.
- **A new value a bubble draws** goes in `MessageBubbleInputs`, never beside it. A new writer of a stored message's body posts `postContentSourceDidChange`.
- **The transcript's reveal, window and follows** break without a word, so read the file first. A reveal is confirmed only with the newest row realized, and every way to `.ready` reports an `InitialRevealOutcome`. State of one pass goes in `InitialPass` or `PostRevealBottomFollowState`, never in the coordinator's stored properties. A tail append is never widened to a change with a deletion. Text-size, resize and echo-swap follows are armed by their own policies, never by `onChange(of: dynamicTypeSize)`.
- **Card text sizes** come from `metrics.font(_:_:)` (`EmailPreviewCardMetrics`), never a literal.

In `mail-content.md`:

- **`RenderedMessageCache` is the only in-memory memo** for bubble text and verdicts: put no second text cache in front of it. Launch-repair batches read HTML under the lease, never under the gate, and `LaunchRepairBackgroundTask`'s identifier stays in `Info.plist` for good.
- **The rich-content verdict** has one definition, `RichContentVerdictResolver`; `.unknown` is never "not rich". Bump `CacheVersioning.richContentVerdictEpoch` with any change to `RichContentClassifier` or its cleanup chain, and never filter on the attribute without the `== nil` disjunct.

In `mac.md`:

- **Sheets:** present every sheet with `appSheet(isPresented:mac:…)` or `appSheet(item:mac:…)`, never SwiftUI's own `sheet`. A menu command that presents one refuses while the focused window has one. Sign Out… applies only to the session it was asked about, and is enabled only by `SignOutMenuAction.init`.
- **The mailbox** is `MacMailboxView`: a chat there never calls `dismiss()`, and nothing selects a row for the user except their own Archive or Report Spam. Identify sidebar rows by `MacSidebarRowID`, and take a row's colors from `ConversationRowPalette`.
- **On the Mac no transcript row may change height after it mounts** (`MessageBubbleStyle`).
- **The composer:** what each key does is `ReplyFieldKeyPolicy` alone, and every send goes through `ChatReplyBar.sendIfAllowed`. On both platforms it is the overlay whose height is the transcript's bottom inset, never a `safeAreaInset`.
- **Drop and paste** go through one AppKit drop view and the Files picker's import, never a SwiftUI `dropDestination`. A pasted picture's file is made only by `PastedImageFile.write`. No test calls the paste commands.
- **Attachments:** a save takes the attachment's own file, never the preview, and Save All replaces nothing. Open takes only the kinds `AttachmentOpenPolicy` names, judged by extension, never the email's MIME type, and opens a read-only copy. A drag out is a file promise. Tests never show a panel, launch an app or start a real drag.
- **Mac decisions, not gaps to close:** closing the window quits the app; the quit waits for owed drafts and sends under one deadline; no Dock or menu-bar unread count, new-mail notifications, printing, toolbar sync button, From: picker, attachments added to a Forward, or Space for Quick Look.

In `accessibility.md`:

- **Transcript rows** say who wrote them first (`MessageRowAccessibilityPolicy.labelPrefix`, once, on the lead element), and every control stays an element of its own. A conversation row is one element.
- **Announcements:** the open chat announces the arrivals it has just marked read and a reply's failed or unknown send, and nothing else, gated on `isChatActiveAndUncovered`. The text is never logged.
- **Names:** an empty field's word is `MessageFieldPolicy.placeholder`, never written out at a field. Icon-only controls name themselves where they are defined. Shared controls' tooltips go through `macHelp`, never `help(_:)`.
- **Dynamic Type:** text a person types takes the system's text styles, and a row whose font scales has a minimum height, never a fixed one. A view with a memberwise initializer uses `scaledSystemFont`, never a stored `@ScaledMetric`. The forwarded card's colors keep 4.5:1 (`ForwardedMessageCardPalette`).
