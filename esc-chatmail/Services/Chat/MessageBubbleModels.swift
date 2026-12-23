import Foundation
import CoreData

struct MessageBubbleSenderRequest: Sendable {
    let email: String
    let personDisplayName: String?

    /// Display name taken directly from the message's From header, when present.
    /// This is separate from Person.displayName so legacy address-derived stored
    /// names can be rejected without discarding explicit header names.
    let headerDisplayName: String?

    init(
        email: String,
        personDisplayName: String?,
        headerDisplayName: String? = nil
    ) {
        self.email = email
        self.personDisplayName = personDisplayName
        self.headerDisplayName = headerDisplayName
    }
}

struct MessageBubbleSenderResult: Sendable, Equatable {
    let name: String?
    let avatarURL: String?
    let imageData: Data?
}

struct MessageBubbleAttachmentSnapshot: Sendable, Equatable {
    let contentId: String?
    let filename: String
    let mimeType: String
    let stateRaw: String
    let localURL: String?
    let byteSize: Int64
    let pageCount: Int16
    let width: Int16
    let height: Int16

    var isReady: Bool {
        stateRaw == Attachment.State.downloaded.rawValue ||
        stateRaw == Attachment.State.uploaded.rawValue
    }

    /// Everything about the attachments that the HTML analysis reads. The byte count is in it
    /// because an unplaced copy of a signature image is found by its byte count
    /// (`MessageBubbleHTMLAnalysisBuilder.isSameImage`): a refetch or a restored original that
    /// changes only the count would otherwise keep an analysis built from the old one.
    static func analysisFingerprint(for attachments: [MessageBubbleAttachmentSnapshot]) -> String {
        guard !attachments.isEmpty else { return "none" }

        return attachments
            .map { attachment in
                [
                    EmailDocument.normalizedContentID(attachment.contentId) ?? "cid:nil",
                    attachment.filename.lowercased(),
                    attachment.mimeType.lowercased(),
                    "\(attachment.width)x\(attachment.height)",
                    "\(attachment.byteSize)b",
                    attachment.width == 0 || attachment.height == 0 ? attachment.stateRaw : ""
                ].joined(separator: "~")
            }
            .joined(separator: ";")
    }
}

struct MessageBubbleHTMLAnalysis: Sendable, Equatable {
    let hasHTMLSource: Bool
    let referencedInlineContentIDs: Set<String>
    let nonDisplayableInlineContentIDs: Set<String>
    let supportsCalendarInvitePreviewCard: Bool
    let bodyInlineContentIDs: Set<String>

    init(
        hasHTMLSource: Bool,
        referencedInlineContentIDs: Set<String>,
        nonDisplayableInlineContentIDs: Set<String>,
        supportsCalendarInvitePreviewCard: Bool,
        bodyInlineContentIDs: Set<String> = []
    ) {
        self.hasHTMLSource = hasHTMLSource
        self.referencedInlineContentIDs = referencedInlineContentIDs
        self.nonDisplayableInlineContentIDs = nonDisplayableInlineContentIDs
        self.supportsCalendarInvitePreviewCard = supportsCalendarInvitePreviewCard
        self.bodyInlineContentIDs = bodyInlineContentIDs
    }

    static let empty = MessageBubbleHTMLAnalysis(
        hasHTMLSource: false,
        referencedInlineContentIDs: [],
        nonDisplayableInlineContentIDs: [],
        supportsCalendarInvitePreviewCard: false
    )

    static func placeholder(hasHTMLSource: Bool) -> MessageBubbleHTMLAnalysis {
        MessageBubbleHTMLAnalysis(
            hasHTMLSource: hasHTMLSource,
            referencedInlineContentIDs: [],
            nonDisplayableInlineContentIDs: [],
            supportsCalendarInvitePreviewCard: false
        )
    }
}

struct MessageBubbleContentRequest: Sendable {
    let messageID: String
    let messageObjectID: NSManagedObjectID?
    let bodyText: String?
    let chatPreviewText: String?
    let bodyStorageURI: String?
    let cleanedSnippet: String?
    let snippet: String?
    let subject: String?
    let senderName: String?
    let hasHTMLSource: Bool
    let hasAttachments: Bool
    let isFromMe: Bool
    let isForwardedEmail: Bool
    let isLikelyCalendarInvite: Bool
    let effectiveSenderEmail: String?
    /// Who sent the row, as every signature decision of its load reads it: the classifier's
    /// cleanup, the compatibility text and its recovery, `richContentVerdictInputs` and the
    /// image analysis all take this one value. Built from the row's own header name and
    /// header address (`ChatMessageRowModel.makeContentRequest`), never from
    /// `effectiveSenderEmail`, which is the From participant's normalized address where the
    /// header named none: the verdict's writers read the row's stored fields
    /// (`Message.signatureSender`), and a load that cleaned with another address would
    /// disagree with the verdict they stored.
    let signatureSender: SignatureSender
    let attachmentSnapshots: [MessageBubbleAttachmentSnapshot]
    /// The row's persisted verdict as stored (`Message.storedRichContentVerdict`), not gated
    /// the way `ChatMessageRowModel.knownRichContentVerdict` is. The loader recomputes the
    /// verdict from stored state and compares, asking for a refresh when the two disagree
    /// (`MessageBubbleLoader.loadContent`). It publishes this value only when its own
    /// evaluation is undetermined (an HTML file that exists but cannot be read). Keep it out
    /// of `MessageBubbleLoadSignatureComponents` and the HTML-analysis cache key: every
    /// verdict write (sync, the launch backfill, the refresher) would otherwise restart the
    /// row's load, and each restart that disagreed would schedule another refresh.
    let storedRichContentVerdict: RichContentVerdict

    /// The stored state `RichContentVerdictResolver` reads for this row.
    var richContentVerdictInputs: RichContentVerdictInputs {
        RichContentVerdictInputs(
            messageID: messageID,
            isFromMe: isFromMe,
            bodyStorageURI: bodyStorageURI,
            bodyText: bodyText,
            snippet: snippet,
            sender: signatureSender
        )
    }

    init(
        messageID: String,
        bodyText: String?,
        chatPreviewText: String? = nil,
        bodyStorageURI: String?,
        cleanedSnippet: String?,
        snippet: String?,
        subject: String?,
        senderName: String?,
        hasHTMLSource: Bool,
        hasAttachments: Bool,
        isFromMe: Bool,
        isForwardedEmail: Bool,
        isLikelyCalendarInvite: Bool,
        effectiveSenderEmail: String?,
        signatureSender: SignatureSender,
        attachmentSnapshots: [MessageBubbleAttachmentSnapshot],
        storedRichContentVerdict: RichContentVerdict = .unknown,
        messageObjectID: NSManagedObjectID? = nil
    ) {
        self.messageID = messageID
        self.messageObjectID = messageObjectID
        self.bodyText = bodyText
        self.chatPreviewText = chatPreviewText
        self.bodyStorageURI = bodyStorageURI
        self.cleanedSnippet = cleanedSnippet
        self.snippet = snippet
        self.subject = subject
        self.senderName = senderName
        self.hasHTMLSource = hasHTMLSource
        self.hasAttachments = hasAttachments
        self.isFromMe = isFromMe
        self.isForwardedEmail = isForwardedEmail
        self.isLikelyCalendarInvite = isLikelyCalendarInvite
        self.effectiveSenderEmail = effectiveSenderEmail
        self.signatureSender = signatureSender
        self.attachmentSnapshots = attachmentSnapshots
        self.storedRichContentVerdict = storedRichContentVerdict
    }
}

struct MessageBubbleContentResult: Sendable, Equatable {
    let fullTextContent: String?
    let hasRichHTMLContent: Bool
    let sharedDocumentLinks: [SharedDocumentLink]
    let forwardedDisplayContent: ForwardedMessageDisplayContent?
    let htmlAnalysis: MessageBubbleHTMLAnalysis
    /// False when work was invalidated or unavailable, even if the fallback looks like .empty.
    let isComplete: Bool

    init(
        fullTextContent: String?,
        hasRichHTMLContent: Bool,
        sharedDocumentLinks: [SharedDocumentLink],
        forwardedDisplayContent: ForwardedMessageDisplayContent?,
        htmlAnalysis: MessageBubbleHTMLAnalysis,
        isComplete: Bool = true
    ) {
        self.fullTextContent = fullTextContent
        self.hasRichHTMLContent = hasRichHTMLContent
        self.sharedDocumentLinks = sharedDocumentLinks
        self.forwardedDisplayContent = forwardedDisplayContent
        self.htmlAnalysis = htmlAnalysis
        self.isComplete = isComplete
    }
}

struct MessageBubbleLoadContext: Sendable {
    let messageID: String
    /// What the bubble on screen *is*, across message-ID changes: equal for an
    /// optimistic reply and the sync echo that replaces it
    /// (`ChatMessageRowModel.bubbleContentIdentityKey`). Decides whether a load
    /// refreshes in place; `messageID` still gates which result may publish.
    let displayIdentityKey: String
    let contentSignature: String
    let prefetchedSenderName: String?
    let senderRequest: MessageBubbleSenderRequest?
    let contentRequest: MessageBubbleContentRequest

    /// - Parameter displayIdentityKey: nil keys the bubble by `messageID`
    ///   alone, as `bubbleContentIdentityKey` does for every row that is not
    ///   one of the user's own sends.
    init(
        messageID: String,
        displayIdentityKey: String? = nil,
        contentSignature: String,
        prefetchedSenderName: String?,
        senderRequest: MessageBubbleSenderRequest?,
        contentRequest: MessageBubbleContentRequest
    ) {
        self.messageID = messageID
        self.displayIdentityKey = displayIdentityKey ?? "message:\(messageID)"
        self.contentSignature = contentSignature
        self.prefetchedSenderName = prefetchedSenderName
        self.senderRequest = senderRequest
        self.contentRequest = contentRequest
    }
}

protocol MessageBubbleLoading: Sendable {
    /// A synchronous, memory-only seed for a fresh row. A miss must not start work.
    func cachedHTMLAnalysis(for request: MessageBubbleContentRequest) -> MessageBubbleHTMLAnalysis?
    func loadSenderInfo(from request: MessageBubbleSenderRequest) async -> MessageBubbleSenderResult
    func loadContent(from request: MessageBubbleContentRequest) async -> MessageBubbleContentResult
}

extension MessageBubbleLoading {
    func cachedHTMLAnalysis(for request: MessageBubbleContentRequest) -> MessageBubbleHTMLAnalysis? {
        nil
    }
}
