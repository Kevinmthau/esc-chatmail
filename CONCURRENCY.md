# Concurrency Convention

Last updated: 2026-11-29 (the `targeted` inventory measured again; the
`@unchecked Sendable` holder list was removed 2026-09-17; written 2026-07-05 as
ORG3 step 1 of `docs/archive/consolidation.md`)

One page: the convention the sync layer already follows implicitly, now
stated. New code conforms; existing code migrates opportunistically when
touched for other reasons.

## Roles

- **Actors** for stateful services touched from multiple tasks — caches and
  trackers with mutable indexes (`RenderedMessageCache`,
  `RateLimitTracker`, `PersonCache`). If a type owns mutable state and its
  callers are async, it should be an actor, not a locked class.
- **`@MainActor`** for UI-coupled orchestrators and anything SwiftUI observes
  (`CacheCoordinator`, view models, `Dependencies` accessors that vend
  main-actor services).
- **`Sendable` final classes / enums** for stateless utilities and namespaces
  (`TextProcessing`, `AttachmentDisplayFilter`, pattern namespaces). Pure
  functions + immutable stored properties only.
- **`@unchecked Sendable`** is a debt marker, not a convention. Holders carry
  internal synchronization (Core Data queues, URLSession, locks, bounded task
  groups). The set has grown well past the original three, so grep
  `@unchecked Sendable` for the current holders rather than keeping a list
  here; do not add new ones without a `///` comment stating the
  synchronization that justifies it.
- **NSLock'd classes** are acceptable only where a synchronous API is
  structurally required. The canonical example is `HTMLContentResultCache`:
  NSCache's delegate re-enters synchronously on eviction, which an actor
  cannot host (see its header comment). Every locked class documents its lock
  discipline.

## A main-actor singleton read from off the main actor

A default that needs `GmailAPIClient.shared`, which is main-actor, from code off
the main actor reads it through `SharedGmailAPIClient.client()`, which hops on
first use and keeps the client (`MainActorValueOnce`; two first callers racing
may each hop, and get the same client), never
`await MainActor.run { GmailAPIClient.shared }` before each request
(architecture review 2026-11, di-modularity#6; `MainActorValueOnceTests` pins
it; moved from CLAUDE.md on 2026-12-31).

## Build-setting ratchet

- `SWIFT_STRICT_CONCURRENCY = minimal` is set explicitly in the project (all
  configurations) as the ratchet floor. The setting only moves forward
  (minimal → targeted → complete), never back.
- **`targeted` builds, with warnings.** Measured again 2026-11-29 on Xcode
  27.2 (Swift 6.4.2), from a clean build in a DerivedData of its own
  (`./Scripts/codex-build.sh --for-testing -derivedDataPath <empty directory>
  SWIFT_STRICT_CONCURRENCY=targeted SWIFT_TREAT_WARNINGS_AS_ERRORS=NO`; an
  incremental build reports only the files it compiles again, so its count
  means nothing): at main b5726502 the app target had **0 errors, 64
  warnings** in 21 files and the test target 67 in 17. With `ContactMatch`
  `Sendable`, the action payload a `PendingActionPayload` and
  `PeriodicCleanupTask` locked (architecture review 2026-11,
  concurrency-model#6), the app has **61** in 19 files and the tests 53 in
  12, none of them new. The breakdown below is the earlier measurement's
  (main at 796fe700 plus the three sync-path fixes, di-modularity#6,
  sync-persist-path#5 and concurrency-model#6's first step: 66 in 23 files,
  `codex-build.sh` without `--for-testing`). By kind:
  - 36 `SendableClosureCaptures`: non-Sendable values captured in a
    `@Sendable` closure (29: `BackgroundSyncManager`, `any ComposeSendServicing`,
    `GmailSendService`, `DocumentAttachmentImporter`, Core Data `perform`
    blocks' generic closures, `HTMLContentLoader`, a main-actor closure),
    mutation of a captured var in concurrently-executing code (6), and a
    captured `var` read there (1);
  - 13 conformance warnings: `CNContact` is not `Sendable` (12, all in
    `ChatContactManager` and `EditContactView`), and `GIDGoogleUser` (1);
  - 8 non-Sendable values of nonisolated properties crossing the main
    actor's boundary, 4 leaving it (`NonSendableExitingActor`) and 4 sent
    into it;
  - 2 non-Sendable values captured in an actor-isolated closure;
  - 3 `NonSendableInAsyncConformanceOrOverride`: the July inventory's three
    errors, warnings under Swift 6.4 in Swift 5 mode:
    `ContactsResolver.lookup(email:)` returning `ContactMatch?`, and
    `ActionExecutor.execute(...)`'s `[String: Any]?` payload (two witnesses).
    Gone since `ContactMatch` is `Sendable` and the payload is a
    `PendingActionPayload`;
  - 3 `AddPreconcurrencyImport` (Contacts twice, GoogleSignIn), which an
    `@preconcurrency import` would silence;
  - 1 `ActorIsolatedCall`: a main-actor static method called from a
    synchronous nonisolated context.
  Most of them are in `ChatContactManager` and `EditContactView` (11 each)
  and `GmailSendService+OptimisticUpdates` (8).
  The test target (`--for-testing`, same settings): **0 errors, 65 warnings**
  in 15 files: 45 `SendableClosureCaptures`, 7
  `NonSendableInAsyncConformanceOrOverride` (test doubles' witnesses of the
  same two app types, `ContactMatch?` and the `[String: Any]?` payload, so
  fixing those clears them), 3 `AddPreconcurrencyImport`, 2
  `NonSendableExitingActor` and 8 others.
  At b5726502 the test target's 67 became 53 with those two changes: the
  nine witnesses of `ContactMatch?` and the payload, the three
  `AddPreconcurrencyImport` warnings their files had for them, and two arrays
  of tuples holding the old payload are gone.
  Xcode 26 (Swift 6.3, which CI builds with) is measured weekly by the
  advisory scheduled workflow `.github/workflows/targeted-concurrency.yml`
  through `Scripts/targeted-concurrency-inventory.sh` (this build from an
  empty DerivedData, warnings deduplicated by file:line:message, one with no
  source location counted for the target whose compile printed it), and each
  run's job summary holds its counts. The script reads Xcode 27.2 at main
  d7c604ac as 59 app warnings (19 files) and 55 test warnings (12): the same
  log keyed by column too, with its three warnings at `<unknown>:0` left out,
  reads 62 and 53, beside the 61 and 53 above.
- **With the project's `SWIFT_TREAT_WARNINGS_AS_ERRORS = YES`, `targeted`
  fails** (`./Scripts/codex-build.sh SWIFT_STRICT_CONCURRENCY=targeted`):
  every warning above is an error, and the build stops once its first files
  have failed. Which file fails first follows the parallel compile: one run's
  first error was at `DocumentAttachmentImporter.swift:64`, another's at
  `ChatContactManager.swift:100`.
- Moving the ratchet to `targeted` means making the build-setting change
  with `SWIFT_TREAT_WARNINGS_AS_ERRORS` on, so each of these warnings becomes
  an error: wrap or `@preconcurrency`-import the Contacts and GoogleSignIn
  types, and give the captured services Sendable conformances or stop
  capturing them. (`ContactMatch` and the action payload are `Sendable`
  since 2026-11-29.) Full migration to `complete`/Swift 6
  is out of scope for the consolidation campaign and gets its own plan.
