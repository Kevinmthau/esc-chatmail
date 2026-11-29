import CoreData
import Foundation

/// An error and the errors under it, as `Log.redact(error:)` prints them (architecture review
/// 2026-11, observability-errors#4).
///
/// The redaction kept only the top error's `domain#code`, so a sync save that kept failing was
/// logged as `esc_chatmail.CoreDataError#2`, the wrapper and its case tag, with the Core Data and
/// SQLite cause it wrapped gone. Now each link of the chain is printed, joined by ` <- `:
/// - the app's own wrappers (`APIError`, `CoreDataError`, `PersistentStoreLoadError`,
///   `AuthError`, `TokenManagerError`, `GmailMessageSendError`) as `Type.case`, through switches
///   with no `default`, so a new case is a compile error and not an unredacted one. Only numeric payloads are kept (`serverError(503)`,
///   `rateLimited(retryAfter: 30.0)`); string payloads, which can hold Gmail's message or a
///   body's prefix, never are;
/// - any other error as its bridged `domain#code`, with ` sqlite=N` where Core Data put SQLite's
///   code in its user info, and its detailed errors collapsed to a count and their distinct
///   `domain#code`. An app enum not listed above bridges as `esc_chatmail.Type#n`, the number
///   Swift gives its case (cases with a payload first, so not its position), with nothing under
///   it, whatever error it wraps: listing one here is how its cause gets into the log.
///
/// It reads nothing of an error but domains, codes, the SQLite number and the errors themselves:
/// never a localized description, a user-info string or a value (a validation error's object is a
/// managed object, which a read off its context's queue would fault). At most
/// `maximumLinks` links are printed, so a chain that loops on itself ends. It decides nothing:
/// `StorageErrorClassifier.errorChain` and the error enums' bridging stay as they were, because
/// they decide the store-reset allow-list, the full-disk backoff and what reads as
/// pre-transmission on the send path.
enum RedactedErrorChain {
    static let maximumLinks = 8
    static let maximumDetailedCodes = 4

    static func describe(_ error: Error) -> String {
        var links: [String] = []
        var current: Error? = error
        var steps = 0
        while let link = current, steps < maximumLinks {
            steps += 1
            let (text, next) = describeLink(link)
            if links.last != text {
                links.append(text)
            }
            if let next, (next as AnyObject) === (link as AnyObject) {
                current = nil
            } else {
                current = next
            }
        }
        if current != nil {
            links.append("...")
        }
        return links.joined(separator: " <- ")
    }

    private static func describeLink(_ error: Error) -> (text: String, next: Error?) {
        switch error {
        case let error as APIError:
            return describe(error)
        case let error as CoreDataError:
            return describe(error)
        case let error as PersistentStoreLoadError:
            return describe(error)
        case let error as AuthError:
            return describe(error)
        case let error as TokenManagerError:
            return describe(error)
        case let error as GmailMessageSendError:
            return describe(error)
        default:
            return describe(nsError: error as NSError)
        }
    }

    private static func describe(_ error: APIError) -> (text: String, next: Error?) {
        switch error {
        case .invalidURL: return ("APIError.invalidURL", nil)
        case .networkError(let underlying): return ("APIError.networkError", underlying)
        case .decodingError(let underlying): return ("APIError.decodingError", underlying)
        case .invalidData: return ("APIError.invalidData", nil)
        case .authenticationError: return ("APIError.authenticationError", nil)
        case .credentialsRevoked: return ("APIError.credentialsRevoked", nil)
        case .rateLimited(let retryAfter):
            return ("APIError.rateLimited(retryAfter: \(retryAfter.map { "\($0)" } ?? "nil"))", nil)
        case .quotaExhausted: return ("APIError.quotaExhausted", nil)
        case .serverError(let status): return ("APIError.serverError(\(status))", nil)
        case .timeout: return ("APIError.timeout", nil)
        case .historyIdExpired: return ("APIError.historyIdExpired", nil)
        case .invalidHistoryPageToken: return ("APIError.invalidHistoryPageToken", nil)
        case .notFound: return ("APIError.notFound", nil)
        }
    }

    private static func describe(_ error: CoreDataError) -> (text: String, next: Error?) {
        switch error {
        case .storeLoadFailed(let underlying): return ("CoreDataError.storeLoadFailed", underlying)
        case .migrationFailed(let underlying): return ("CoreDataError.migrationFailed", underlying)
        case .saveFailed(let underlying): return ("CoreDataError.saveFailed", underlying)
        case .transientFailure(let underlying): return ("CoreDataError.transientFailure", underlying)
        case .persistentFailure(let underlying): return ("CoreDataError.persistentFailure", underlying)
        case .stackDestroyed: return ("CoreDataError.stackDestroyed", nil)
        case .entityCreationFailed: return ("CoreDataError.entityCreationFailed", nil)
        case .storeNotAttached: return ("CoreDataError.storeNotAttached", nil)
        }
    }

    private static func describe(_ error: PersistentStoreLoadError) -> (text: String, next: Error?) {
        switch error {
        case .insufficientStorage(let underlying): return ("PersistentStoreLoadError.insufficientStorage", underlying)
        case .unavailable(let underlying): return ("PersistentStoreLoadError.unavailable", underlying)
        case .migrationFailed(let underlying): return ("PersistentStoreLoadError.migrationFailed", underlying)
        case .storeFromNewerVersion(let underlying): return ("PersistentStoreLoadError.storeFromNewerVersion", underlying)
        }
    }

    private static func describe(_ error: AuthError) -> (text: String, next: Error?) {
        switch error {
        case .noUser: return ("AuthError.noUser", nil)
        case .noAccessToken: return ("AuthError.noAccessToken", nil)
        case .missingAccountEmail: return ("AuthError.missingAccountEmail", nil)
        case .localAccountIsolationFailed(let stage, let underlying):
            return ("AuthError.localAccountIsolationFailed(\(stage.rawValue))", underlying)
        case .cleanupPrerequisitePersistenceFailed(let underlying):
            return ("AuthError.cleanupPrerequisitePersistenceFailed", underlying)
        case .missingRequiredScopes: return ("AuthError.missingRequiredScopes", nil)
        case .tokenPersistenceFailed(let underlying): return ("AuthError.tokenPersistenceFailed", underlying)
        }
    }

    /// `refreshedIDTokenRefused` carries AppAuth's error (-15 in its general domain where the ID
    /// token's issue time was too far from the device's clock), which is what a clock set off by
    /// hand looks like in a log (gap-wall-clock-time#2).
    private static func describe(_ error: TokenManagerError) -> (text: String, next: Error?) {
        switch error {
        case .noValidToken: return ("TokenManagerError.noValidToken", nil)
        case .refreshFailed(let underlying): return ("TokenManagerError.refreshFailed", underlying)
        case .networkUnavailable: return ("TokenManagerError.networkUnavailable", nil)
        case .rateLimitExceeded: return ("TokenManagerError.rateLimitExceeded", nil)
        case .invalidCredentials: return ("TokenManagerError.invalidCredentials", nil)
        case .tokenExpired: return ("TokenManagerError.tokenExpired", nil)
        case .refreshedIDTokenRefused(let underlying):
            return ("TokenManagerError.refreshedIDTokenRefused", underlying)
        }
    }

    private static func describe(_ error: GmailMessageSendError) -> (text: String, next: Error?) {
        switch error {
        case .transmissionNotStarted(let underlying):
            return ("GmailMessageSendError.transmissionNotStarted", underlying)
        case .ambiguousDelivery(let underlying):
            return ("GmailMessageSendError.ambiguousDelivery", underlying)
        }
    }

    /// `domain#code`, SQLite's code where Core Data recorded it (the user-info key named after
    /// `NSSQLiteErrorDomain`), and the detailed and multiple underlying errors as a count with
    /// their distinct codes; the underlying error is the next link.
    private static func describe(nsError: NSError) -> (text: String, next: Error?) {
        var text = "\(nsError.domain)#\(nsError.code)"
        if let sqlite = nsError.userInfo["NSSQLiteErrorDomain"] as? NSNumber {
            text += " sqlite=\(sqlite.intValue)"
        }
        let detailed = (nsError.userInfo[NSDetailedErrorsKey] as? [NSError] ?? [])
            + (nsError.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] ?? [])
        if !detailed.isEmpty {
            var codes: [String] = []
            for error in detailed {
                let code = "\(error.domain)#\(error.code)"
                if !codes.contains(code) { codes.append(code) }
            }
            let shown = codes.prefix(maximumDetailedCodes).joined(separator: ", ")
            let more = codes.count > maximumDetailedCodes ? ", ..." : ""
            text += " [\(detailed.count) detailed: \(shown)\(more)]"
        }
        return (text, nsError.userInfo[NSUnderlyingErrorKey] as? Error)
    }
}
