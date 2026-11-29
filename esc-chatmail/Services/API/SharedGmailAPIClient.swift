import Foundation

/// `GmailAPIClient.shared` for code off the main actor: read on the main actor on first use and
/// kept (`MainActorValueOnce`). The default of the client providers in `MessageProcessor`,
/// `GmailActionExecutor`, `HTMLContentRecoveryService` and `CIDSchemeHandler`, which each hopped to
/// the main actor before every request (architecture review 2026-11, di-modularity#6). Code off
/// the main actor reads the shared client through this, never through a `MainActor.run` of its
/// own: the hop is in `MainActorValueOnce` alone, and `MainActorValueOnceTests` scans every app
/// file for another.
enum SharedGmailAPIClient {
    private static let once = MainActorValueOnce<any GmailAPIClientProtocol> { GmailAPIClient.shared }

    static func client() async -> any GmailAPIClientProtocol {
        await once.value()
    }
}
