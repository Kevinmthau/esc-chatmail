# AGENTS.md

## Repo Overview

`esc-chatmail` is an iOS and Mac app that makes email feel like chat while preserving original-message fidelity where it matters. One target builds both; the Mac product is `MushMail.app` (`docs/mac-app-plan.md`).

Optimize for:
1. correctness
2. readability
3. minimal diffs
4. preserving the existing architecture unless there is a clear improvement

The repo uses:
- project: `esc-chatmail.xcodeproj`
- scheme: `esc-chatmail`
- deployment targets: iOS `17.6`, macOS `26.0`
- package dependencies resolved through SwiftPM in the project

## Git Workflow

- Work on `main` by default.
- Do not create new branches or worktrees for routine work unless the user explicitly asks for one.
- After branch-specific work is finished, return the repo to `main` unless the user asks to stay on a different branch.
- Do not commit changes unless the user explicitly asks for a commit.

## Default Build And Test Commands

Use the Xcode app toolchain explicitly. Plain `xcodebuild` will otherwise point at Command Line Tools on this machine.

Default simulator:
- The wrappers resolve an installed iPhone 17 Pro by device ID, using its newest available runtime. Override with `DESTINATION` when needed.
- Xcode simulator runtimes are registered by major/minor OS version; do not pin patch-level OS versions.

Codex wrapper commands:

```bash
./Scripts/codex-build.sh
./Scripts/codex-test.sh
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/<SuiteName>'
```

Use these wrappers for routine Codex runs so the approval system can reuse stable command prefixes. They set `DESTINATION` and `DEVELOPER_DIR`, then delegate to the commands below.

Exact build command:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DESTINATION="$(python3 Scripts/default-simulator-destination.py)"
xcodebuild build \
  -project esc-chatmail.xcodeproj \
  -scheme esc-chatmail \
  -configuration Debug \
  -destination "$DESTINATION"
```

Exact full test command:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DESTINATION="$(python3 Scripts/default-simulator-destination.py)"
bash Scripts/run-tests.sh
```

Narrow test pattern:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DESTINATION="$(python3 Scripts/default-simulator-destination.py)"
bash Scripts/run-tests.sh -only-testing 'esc-chatmailTests/<SuiteName>'
```

Participant and conversation-rollup adjacent suites:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DESTINATION="$(python3 Scripts/default-simulator-destination.py)"
bash Scripts/run-tests.sh \
  -only-testing 'esc-chatmailTests/ParticipantLoaderTests' \
  -only-testing 'esc-chatmailTests/ConversationRollupUpdaterTests'
```

Notes:
- `Scripts/run-tests.sh` uses scheme `esc-chatmail`, configuration `Debug`, and skips `PerformanceRegressionTests` and the scale harness (`ScaleQueryPlanTests`, `ScaleHubFaultTests`) unless `--performance` is passed.
- If `DESTINATION` is omitted, the script picks the first available iPhone simulator. Prefer setting it explicitly for reproducible Codex runs and to avoid failures when a previously documented runtime is no longer installed.

## Key Architecture Notes

App flow:
- `esc-chatmail/App/esc_chatmailApp.swift` boots the app, initializes `Dependencies.shared`, restores auth, waits for Core Data, and prewarms WebKit.
- `esc-chatmail/App/ContentView.swift` gates between sign-in and the main conversation UI. It also acts on the Settings app's Sign Out switch (`esc-chatmail/Resources/Settings.bundle`, `SettingsAppSignOutController` / `SettingsAppSignOutPolicy`); there is no in-app settings screen. `SettingsAppAccountPublisher`, started in `esc_chatmailApp.init` (the version is republished by `AppStartupBootstrap` after fresh-install cleanup wipes the defaults domain), keeps that page's Account and Version rows current.
- Main user surfaces live in:
  - `esc-chatmail/Views/Main/ConversationListView.swift`
  - `esc-chatmail/Views/Chat/ChatView.swift`
  - `esc-chatmail/Views/Compose/ComposeView.swift`
- `esc-chatmail/Platform/MailboxRootView.swift` picks the signed-in mailbox's shape. iOS pushes `ChatView` from `ConversationListView` in a `NavigationStack`. The Mac shows `MacMailboxView`: `MacConversationSidebar` beside a chat column (`MacMailboxDetail`), where the open chat is the sidebar's selected row (`MacSidebarSelectionPolicy`). Both lists share `ConversationListViewModel`, `ConversationRowView` and `conversationListLifecycle`. The row's sizes and colors are values each list passes it (`ConversationRowMetrics.iOS` / `.mac`, `ConversationRowPalette`, which also holds a group avatar's `GroupAvatarColors`), not platform checks in the row. The Mac sidebar draws a selected row's fill itself (`MacSidebarRowSelectionBackground`), and a guard behind the list turns the list's own selection off as the sidebar opens, before any row is selected (`MacSidebarListSelectionGuardView`).

State management:
- Shared app services come from `esc-chatmail/Services/Dependencies/Dependencies.swift` via `@EnvironmentObject`.
- Screen state is usually owned by `@StateObject` view models such as `ConversationListViewModel`, `ChatViewModel`, and `ComposeViewModel`.
- View models compose smaller services instead of pushing logic into the view layer.
- `ViewModelTaskManager` is the common pattern for cancelling or deduplicating async UI work.

Email rendering pipeline:
1. source selection and recovery: `HTMLContentLoader`, `HTMLContentHandler`, `HTMLContentRecoveryService`
2. sanitization and safety: `HTMLSanitizerService`, `HTMLRemoteImageAttachmentFallback`, URL/CSS sanitizers
3. presentation wrapping: `HTMLDisplayWrapper`
4. rendering surfaces:
   - full message: `EmailReaderView` -> `FullEmailReaderView` -> `HTMLMessageView` -> `HTMLWebView` -> `FullEmailReaderWebView`; `FullEmailWebViewManager` prepares and warms original-email artifacts and manages policy-gated adoption of offscreen WebViews
   - chat previews: `EmailContentSection` -> `EmailPreviewPipeline` selects native cards or `EmailPreviewSnapshotView`, backed by `EmailPreviewSnapshotRenderer` and `EmailPreviewSnapshotCache`
   - snapshot failure fallback: `MiniEmailWebView` -> `BaseEmailWebView(.scaledPreview)`; compose HTML previews use `BaseEmailWebView(.scrollingSimplePreview)`

Important rule:
- Do not mix preview-specific transformations into the full-message rendering path unless required.

## Repo-Specific Priorities

Be especially careful in:
- `esc-chatmail/Services/HTMLContent/HTMLContentLoader.swift`
- `esc-chatmail/Services/HTMLSanitization/HTMLSanitizerService.swift`
- `esc-chatmail/Services/HTMLSanitization/HTMLDisplayWrapper.swift`
- `esc-chatmail/Services/Chat/FullEmailWebViewManager.swift`
- `esc-chatmail/Views/Components/EmailContent/FullEmailReaderWebView.swift`
- `esc-chatmail/Views/Components/EmailContent/BaseEmailWebView.swift`
- preview rendering in chat/thread UI

Product principles:
- Full message view should prioritize fidelity to the original email.
- Chat previews may use derived representations optimized for speed, clarity, and stable layout.
- Do not degrade the full-message path to make previews easier.
- Prefer predictable UI over clever rendering tricks.
- Avoid fragile solutions that depend on scaling full email HTML documents in scrolling lists.

## Performance Guardrails

- Preserve Core Data batching and prefetching in inbox/chat list fetch requests.
- Treat `ChatMessagesView` scroll timing as delicate. It has staged initial, follow-up, and stabilization scroll tasks for a reason.
- Avoid introducing view-driven N+1 work when loaders/caches already exist.
- Repeated HTML sanitization, wrapping, or recovery passes are a regression risk.
- Snapshot preview sizing and `MiniEmailWebView` fallback height changes can destabilize scrolling. Keep preview heights predictable.
- `AppPrewarmer` exists because first-use `WKWebView` startup is expensive.

## UI And UX Guardrails

- Always inspect the relevant implementation before editing.
- Prefer small, reviewable diffs.
- Do not break visible behavior unless explicitly asked.
- Preserve navigation identity and sheet presentation behavior.
- Keep personal email in lightweight chat bubbles and reserve rich preview cards for the existing HTML-preview routing.
- Prefer native SwiftUI/UIKit presentation over brittle WebView hacks when possible.
- For email HTML changes, be conservative:
  - avoid repeated sanitization
  - avoid mutating canonical content just to improve a preview
  - separate preview behavior from full-message fidelity

## Testing Expectations

Before finishing:
- Run the narrowest relevant tests first.
- Run broader tests if the change touches shared infrastructure.
- Do not claim success without running the relevant build/test commands or clearly stating what was not run.
- If tests fail, determine whether the issue is caused by the change or is pre-existing.

Good default targeted suites:
- HTML/rendering: `HTMLContentLoaderTests`, `HTMLDisplayWrapperTests`, `HTMLSanitizerServiceTests`, `HTMLRemoteImageAttachmentFallbackTests`, `HTMLPreviewScaleCalculatorTests`
- Preview classification/cards: `NewsletterPreviewBuilderTests`, `TransactionalPreviewBuilderTests`, `EmailPreviewClassifierTests`
- Compose: `ComposeViewModelTests`, `ComposeSendOrchestratorTests`
- Chat bubble loading: `MessageBubbleLoaderTests`, `MessageBubbleViewModelTests`

## Refactor Planning

- There is no active repo-wide refactor roadmap.
- For future refactors, create a scoped plan only when the work is broad enough to need one.
- Prefer implementing one scoped item at a time.

## Refactor Rules

- Do not refactor unrelated code while implementing a feature.
- If a refactor is necessary, keep it tightly scoped to the task.
- Preserve public behavior unless the task explicitly changes it.
- Avoid new dependencies unless absolutely necessary.

## Definition Of Done

A task is done when:
- the relevant code paths were inspected before editing
- the smallest clean change was made
- the app builds successfully or the build status is explicitly stated
- relevant tests pass or the exact gap is stated
- no new warnings were introduced in the touched scope
- the summary clearly reports:
  - files changed
  - key decisions
  - tests run
  - known limitations
  - next steps only if genuinely useful
