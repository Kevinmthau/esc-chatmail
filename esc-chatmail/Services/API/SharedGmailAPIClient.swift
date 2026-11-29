import Foundation

/// `GmailAPIClient.shared` for code off the main actor: read on the main actor once and kept
/// (`MainActorValueOnce`). The default of the client providers in `MessageProcessor`,
/// `GmailActionExecutor`, `HTMLContentRecoveryService` and `CIDSchemeHandler`, which each hopped to
/// the main actor before every request (architecture review 2026-11, di-modularity#6). The only
/// place in Services that reads `GmailAPIClient.shared` through `MainActor.run`
/// (`SharedGmailAPIClientSourceTests`).
enum SharedGmailAPIClient {
    private static let once = MainActorValueOnce<any GmailAPIClientProtocol> { GmailAPIClient.shared }

    static func client() async -> any GmailAPIClientProtocol {
        await once.value()
    }
}
