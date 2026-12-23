# Security Configuration Setup

## Overview
This project keeps user credentials and tokens out of source control, while shipping shared Google OAuth app configuration in tracked xcconfig files. Follow these steps to set up your development environment.

## Initial Setup

### 1. Verify Shared Google Configuration
The repository includes `Debug.xcconfig` and `Release.xcconfig` with the Google OAuth values required for the standard app build:

```
GOOGLE_CLIENT_ID = your-actual-client-id
GOOGLE_API_KEY = your-actual-api-key
GOOGLE_PROJECT_NUMBER = your-project-number
GOOGLE_PROJECT_ID = your-project-id
GOOGLE_REDIRECT_URI = com.googleusercontent.apps.your-client-id
```

Only replace those values if you intentionally want to build against a different Google project.

### 2. Configure Xcode Project
1. Open the project in Xcode
2. Select the project in the navigator
3. Go to the project settings (not target)
4. Under "Configurations", set:
   - Debug: `Debug.xcconfig`
   - Release: `Release.xcconfig`

## Security Architecture

### Configuration Management
- **xcconfig files**: Store build-time configuration values outside of code
- **Info.plist**: References configuration values using `$(VARIABLE_NAME)`
- **Constants.swift**: Reads values from Info.plist at runtime
- **Git**: `Debug.xcconfig` and `Release.xcconfig` are tracked on purpose — they hold public OAuth client identifiers, not secrets. User credentials and tokens are never committed: the account's address lives in the Keychain, the session in GoogleSignIn's own Keychain item, and the access token in memory

### Keychain Service
The `KeychainService` provides centralized, secure storage for:
- The signed-in account's address (the app's own keys for OAuth tokens are only deleted
  now, never written: see Token Manager below)
- User credentials
- Installation IDs
- Sensitive preferences

Features:
- Type-safe key definitions
- Multiple access levels (when unlocked, after first unlock, etc.)
- Automatic error handling
- Support for Codable types

### Token Manager
The `TokenManager` handles OAuth token lifecycle:
- Automatic token refresh before expiration
- Retries a failed refresh up to three times with exponential backoff
- Thread-safe token access
- Integration with Google Sign-In

Features:
- Prevents multiple simultaneous refresh attempts (`TokenRefreshCoordinator`)
- Handles network errors gracefully
- Maintains token freshness
- Keeps the access token in memory only. Its cache is the only copy the app holds:
  nothing writes a token to the Keychain, where GoogleSignIn's own item holds the
  session across launches, and a cold cache refreshes. The full rules are in
  `docs/contracts/account-boundary.md`.

## Usage Examples

### Saving to Keychain
```swift
let keychainService = KeychainService.shared
try keychainService.saveString("user@example.com", for: .googleUserEmail)
```

### Getting Fresh Token
```swift
let tokenManager = TokenManager.shared
let token = try await tokenManager.getCurrentToken()
```

### Making Authenticated API Calls
Make Gmail calls through `GmailAPIClient`, never with a token of your own: its
`authenticatedRequest` gets the token, and its retry engine is the only place that
answers a 401.

```swift
let profile = try await GmailAPIClient.shared.getProfile()
```

A 401 is answered with `refreshToken(rejecting:)`, never with plain
`refreshToken()`: it asks Google again where GoogleSignIn hands back the token
Gmail has just rejected. It can still return that token, and the client then sends
nothing more with it. Do not write a retry wrapper around a token: `messages.send`
in particular is not idempotent and keeps at most one refresh-and-resend, inside
the client.

## Security Best Practices

1. **Do not commit** user credentials, tokens, or other server-side secrets
2. **Always use** KeychainService for sensitive data storage
3. **Never log** tokens or sensitive information
4. **Use** TokenManager for all OAuth token operations
5. **Rotate** API keys periodically
6. **Review** `.gitignore` to ensure sensitive files are excluded

## Troubleshooting

### "GOOGLE_CLIENT_ID not configured" Error
- Ensure `Debug.xcconfig` and `Release.xcconfig` are present with actual values
- Verify Xcode project is configured to use the xcconfig files
- Clean build folder and rebuild

### Token Refresh Failures
- Check network connectivity
- Verify Google OAuth configuration
- Ensure user hasn't revoked access
- Check TokenManager logs for specific errors

### Keychain Access Issues
- Verify app has proper entitlements
- Check device/simulator keychain isn't corrupted
- Use KeychainService error messages for debugging

## Migration from Old Implementation

The new security implementation automatically migrates:
- Existing Google Sign-In sessions
- Stored installation IDs
- User preferences

No manual migration is required.
