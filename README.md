# MushMail

MushMail is a native Gmail client for iPhone and Mac. It presents conversations as chats and lets you open the original email.

## Product Overview

- On iPhone, open a chat from the conversation list. On Mac, the sidebar and selected chat sit side by side.
- Read, reply, and compose on either platform.
- Chat previews keep the thread easy to scan. Open a message to see the original formatting.

## Requirements

- Xcode app toolchain installed at `/Applications/Xcode.app/Contents/Developer`.
- An installed iPhone 17 Pro simulator for the default iOS build and tests (the wrappers select its newest available runtime by device ID).
- App deployment targets are iOS 17.6 and macOS 26.0.
- Xcode project: `esc-chatmail.xcodeproj`.
- Scheme: `esc-chatmail`.
- SwiftPM dependencies are resolved through the Xcode project.

The wrapper scripts set `DEVELOPER_DIR` to the Xcode app toolchain. They default to the iPhone simulator and accept a platform-specific `DESTINATION`.

## Build

Build the Debug app for the iPhone simulator or for the Mac.

```bash
./Scripts/codex-build.sh
DESTINATION='platform=macOS' ./Scripts/codex-build.sh
```

The Mac app runs in the App Sandbox and requires a signed build. See the [build and CI guide](docs/contracts/build-and-ci.md) for signing and compile-only checks.

## Test

Run the default iOS suite or the Mac test plan. The Mac wrapper checks the test host's sandbox entitlement before launching it.

```bash
./Scripts/codex-test.sh
DESTINATION='platform=macOS' ./Scripts/codex-test.sh
```

Run a targeted test suite:

```bash
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/<SuiteName>'
```

For example:

```bash
./Scripts/codex-test.sh -only-testing 'esc-chatmailTests/HTMLDisplayWrapperTests'
```

The timing-sensitive performance tests and the scale harness have their own iOS test plan.

```bash
./Scripts/codex-test.sh --performance
```

## Architecture Overview

### App Boot Path

- `esc-chatmail/App/esc_chatmailApp.swift` starts the app, initializes `Dependencies.shared`, restores auth, waits for Core Data, and prewarms WebKit.
- `esc-chatmail/App/ContentView.swift` chooses between sign-in and the main conversation UI.

### Main Views

- `esc-chatmail/Platform/MailboxRootView.swift` selects the iPhone navigation stack or the Mac split view.
- `esc-chatmail/Views/Main/ConversationListView.swift`
- `esc-chatmail/Views/Chat/ChatView.swift`
- `esc-chatmail/Views/Compose/ComposeView.swift`

### State Management

- Shared app services are provided by `esc-chatmail/Services/Dependencies/Dependencies.swift` through SwiftUI environment objects.
- Screen state is usually owned by `@StateObject` view models such as `ConversationListViewModel`, `ChatViewModel`, and `ComposeViewModel`.
- View models compose smaller services instead of pushing business logic into the view layer.
- `ViewModelTaskManager` is the common helper for cancelling or deduplicating async UI work.

### Email Rendering

The email rendering pipeline is intentionally split into stages:

1. Source selection and recovery: `HTMLContentLoader`, `HTMLContentHandler`, `HTMLContentRecoveryService`.
2. Sanitization and safety: `HTMLSanitizerService`, `HTMLRemoteImageAttachmentFallback`, URL and CSS sanitizers.
3. Presentation wrapping: `HTMLDisplayWrapper`.
4. Rendering surfaces:
   - Full message: `EmailReaderView` -> `FullEmailReaderView` -> `HTMLMessageView` -> `HTMLWebView` -> `FullEmailReaderWebView`. `FullEmailWebViewManager` prepares and warms original-email artifacts and manages policy-gated adoption of offscreen WebViews.
   - Chat previews: `EmailContentSection` -> `EmailPreviewPipeline` selects native preview cards or `EmailPreviewSnapshotView`, backed by `EmailPreviewSnapshotRenderer` and `EmailPreviewSnapshotCache`.
   - Snapshot failure fallback: `MiniEmailWebView` -> `BaseEmailWebView(.scaledPreview)`. Compose HTML previews use `BaseEmailWebView(.scrollingSimplePreview)`.

Full-message rendering should prioritize fidelity to the original email. Chat previews may use derived representations optimized for speed, clarity, and stable layout. Preview-specific transformations should stay out of the full-message rendering path unless there is a clear product requirement.

## Security And Privacy

- The signed-in account's address and installation IDs use `KeychainService`. The Google session is in GoogleSignIn's own Keychain item, and the access token is kept in memory only, by `TokenManager`.
- Google OAuth app configuration is build-time app configuration. It is not an end-user credential or an OAuth token.
- Do not commit user credentials, OAuth tokens, private keys, server-side secrets, or personal account data.
- Do not log tokens or sensitive account data while debugging.

See `esc-chatmail/Configuration/SECURITY_SETUP.md` for the current local configuration guidance.

## Development Guidelines

- Prefer small, reviewable diffs.
- Preserve existing architecture unless there is a clear improvement.
- Keep full-message email rendering separate from chat-preview behavior.
- Avoid repeated sanitization, wrapping, or recovery passes in the email rendering path.
- Preserve Core Data batching and prefetching in inbox and chat list work.
- Treat chat scroll timing, snapshot preview sizing, and `MiniEmailWebView` fallback height changes carefully.
- Run the narrowest relevant tests first, then broaden test coverage when a change touches shared infrastructure.

## Additional Documentation

- `AGENTS.md` - contributor and agent workflow guidance.
- `esc-chatmail/Configuration/SECURITY_SETUP.md` - security configuration setup.
