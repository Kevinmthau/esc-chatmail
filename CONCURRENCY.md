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

## Build-setting ratchet

- `SWIFT_STRICT_CONCURRENCY = minimal` is set explicitly in the project (all
  configurations) as the ratchet floor. The setting only moves forward
  (minimal → targeted → complete), never back.
- **`targeted` builds, with warnings.** Measured 2026-11-29 on Xcode 27.2
  (Swift 6.4.2), main at 796fe700 plus the three sync-path fixes of
  architecture review 2026-11 (di-modularity#6, sync-persist-path#5,
  concurrency-model#6):
  `./Scripts/codex-build.sh SWIFT_STRICT_CONCURRENCY=targeted SWIFT_TREAT_WARNINGS_AS_ERRORS=NO`.
  The app target: **0 errors, 66 warnings** in 23 files. By kind:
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
    errors, now warnings under Swift 6.4 in Swift 5 mode, unchanged in kind:
    `ContactsResolver.lookup(email:)` returning `ContactMatch?`, and
    `ActionExecutor.execute(...)`'s `[String: Any]?` payload (two witnesses);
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
  Xcode 26 (Swift 6.2, which CI builds with) was not measured, and may still
  report the July three as errors.
- **With the project's `SWIFT_TREAT_WARNINGS_AS_ERRORS = YES`, `targeted`
  fails** (`./Scripts/codex-build.sh SWIFT_STRICT_CONCURRENCY=targeted`):
  every warning above is an error, and the build stops once its first files
  have failed. Which file fails first follows the parallel compile: one run's
  first error was at `DocumentAttachmentImporter.swift:64`, another's at
  `ChatContactManager.swift:100`.
- Moving the ratchet to `targeted` means making the build-setting change
  with `SWIFT_TREAT_WARNINGS_AS_ERRORS` on, so each of these warnings becomes
  an error: make `ContactMatch` Sendable, replace the `[String: Any]` action
  payload with a Sendable value type, wrap or `@preconcurrency`-import the
  Contacts and GoogleSignIn types, and give the captured services Sendable
  conformances or stop capturing them. Full migration to `complete`/Swift 6
  is out of scope for the consolidation campaign and gets its own plan.
