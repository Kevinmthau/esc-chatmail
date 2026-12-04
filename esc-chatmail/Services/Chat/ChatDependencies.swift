import Foundation
import CoreData

struct ChatDependencies {
    let session: ChatSessionDependencies
    let content: ChatContentDependencies
    let messaging: ChatMessagingDependencies
    let contacts: ChatContactDependencies
    let storage: ChatStorageDependencies
    let fullEmailOpener: any FullEmailOpening
}

struct ChatSessionDependencies {
    let authSession: AuthSession
    /// Used only to warm the access token when the reply field gains focus.
    let tokenManager: any TokenManagerProtocol
}

struct ChatContentDependencies {
    let htmlContentHandler: HTMLContentHandler
    let originalEmailSourceWarmer: any OriginalEmailSourceWarming
    /// Factory retained for API stability. The loader is a stateless Sendable
    /// class (no longer an actor), so bubble loads never serialize through a
    /// shared executor regardless of how many rows share an instance.
    let makeMessageBubbleLoader: () -> MessageBubbleLoader
}

struct ChatMessagingDependencies {
    let messageActions: MessageActions
    let outboundMessageCoordinator: any OutboundMessageCoordinating
    let outboundAttachmentContextBuilder: OutboundAttachmentContextBuilder
    let outboundReplyContextBuilder: OutboundReplyContextBuilder
    let composeForwardModeContextBuilder: ComposeForwardModeContextBuilder
    /// Downloads an attachment a forward is about to copy when it has no file yet
    /// (`ForwardAttachmentDownloadPolicy`); `makeChatDependencies` hands it the
    /// app's `AttachmentDownloader`. The default does nothing, for tests that
    /// build these by hand and forward nothing.
    var downloadAttachmentForForwarding: @MainActor (Attachment) async -> GmailAttachmentSource.DownloadResult = { _ in .init() }
    var restoreMissingForwardParts: @MainActor (Message, GmailAttachmentSource, Set<String>) async -> Bool = { _, _, _ in true }
    /// Fetches the body of a message the content eviction pass removed it from
    /// (`Message.bodyEvicted`), by its Gmail ID, before a forward reads it: without it the
    /// forward was built from the plain text. `makeChatDependencies` hands it the app's
    /// `HTMLContentRecoveryService`, which stores the body again. The default does nothing.
    var recoverBodyForForwarding: @MainActor (String) async -> GmailAttachmentSource? = { _ in nil }
}

struct ChatContactDependencies {
    let participantLoader: ParticipantLoader
    let contactsResolver: any ContactsResolving
    let makeChatContactManager: @MainActor () -> ChatContactManager
}

struct ChatStorageDependencies {
    let viewContext: NSManagedObjectContext
    let makeBackgroundContext: () -> NSManagedObjectContext
}
