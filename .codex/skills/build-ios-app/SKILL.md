---
name: build-ios-app
description: Build and test the esc-chatmail iOS app with the repo's real project, scheme, simulator defaults, and validation rules.
---

# Build iOS App

## When To Use

Use when you need to build, test, or validate any change in this repo.

## Goal

Run the real `esc-chatmail` project with the correct toolchain, scheme, and simulator, then report exactly what was run and what passed or failed.

## Workflow

1. Use the project container, not a workspace.
   - Project: `esc-chatmail.xcodeproj`
   - Scheme: `esc-chatmail`

2. Use the Xcode app toolchain explicitly.
   - `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`
   - If `xcodebuild` says the active developer directory is Command Line Tools, this was omitted.

3. Prefer an explicit simulator destination.
   - Default simulator: the wrappers resolve an installed iPhone 17 Pro by device ID, using its newest available runtime. An explicit `DESTINATION` takes precedence.
   - Xcode simulator runtimes are registered by major/minor OS version; do not pin patch-level OS versions.
   - Reason: `Scripts/run-tests.sh` otherwise picks the first available iPhone simulator, which can land on an older runtime.

4. Use the repo wrappers for routine Codex runs.

```bash
./Scripts/codex-build.sh
```

```bash
./Scripts/codex-test.sh
```

5. If the wrapper is unsuitable, use the same explicit environment and project settings manually.

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DESTINATION="$(python3 Scripts/default-simulator-destination.py)"
xcodebuild build \
  -project esc-chatmail.xcodeproj \
  -scheme esc-chatmail \
  -configuration Debug \
  -destination "$DESTINATION"
```

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DESTINATION="$(python3 Scripts/default-simulator-destination.py)"
bash Scripts/run-tests.sh
```

6. Start narrow, then widen only if the touched area justifies it.
   - Narrow test command pattern:

```bash
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/<SuiteName>'
```

   - Name the suite's class, never its folder: `-only-testing` reads `Target/Class/Method`, so `esc-chatmailTests/Compose/ComposeViewModelTests` asks for a class named `Compose` and runs no tests.
   - HTML/rendering changes: `esc-chatmailTests/HTMLContentLoaderTests`, `esc-chatmailTests/HTMLDisplayWrapperTests`, `esc-chatmailTests/HTMLSanitizerServiceTests`, `esc-chatmailTests/HTMLRemoteImageAttachmentFallbackTests`, `esc-chatmailTests/HTMLPreviewScaleCalculatorTests`
   - Preview routing changes: `esc-chatmailTests/NewsletterPreviewBuilderTests`, `esc-chatmailTests/TransactionalPreviewBuilderTests`, `esc-chatmailTests/EmailPreviewClassifierTests`
   - Compose changes: `esc-chatmailTests/ComposeViewModelTests`, `esc-chatmailTests/ComposeSendOrchestratorTests`
   - Chat bubble/thread changes: `esc-chatmailTests/MessageBubbleLoaderTests`, `esc-chatmailTests/MessageBubbleViewModelTests`

7. Use the repo test wrapper for tests.
   - `Scripts/run-tests.sh` sets the scheme/configuration and skips `PerformanceRegressionTests` by default.
   - Pass `--performance` only when performance coverage is part of the task.
   - Prefer setting `DESTINATION` explicitly for reproducible runs and to avoid failures when a previously documented runtime is no longer installed.

8. Known failure patterns in this repo.
   - `xcodebuild` or `simctl` fails before build starts: toolchain is pointed at Command Line Tools instead of Xcode.
   - Tests run on an unexpected simulator/runtime: `DESTINATION` was left implicit.
   - HTML test failures after preview work: check for preview logic leaking into the full-message path.
   - WKWebView regressions after HTML changes: check `HTMLContentLoader`, `HTMLSanitizerService`, `HTMLDisplayWrapper`, `BaseEmailWebView`, and `HTMLRemoteImageAttachmentFallback` together.

## Output Format

- `Build:` command and destination used
- `Result:` succeeded or failed
- `Coverage:` exact tests or targets run
- `Failures:` first actionable error or failing test
- `Next step:` smallest follow-up action

## Guardrails

- Never claim build or test success without running the command.
- Do not switch to `.xcworkspace`; this repo is using `esc-chatmail.xcodeproj`.
- Do not rely on "first available simulator" when documenting defaults.
- Run the narrowest relevant tests first.
- If only tests were run, say that the app build was validated through `xcodebuild test`, not a separate standalone build command.
