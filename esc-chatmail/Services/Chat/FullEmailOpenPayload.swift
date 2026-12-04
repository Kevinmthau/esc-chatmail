import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

// MARK: - Full-email open payload

struct FullEmailOpenPayload: Equatable, Sendable {
    enum CheckoutAvailability: String, Sendable {
        case ready
        case warming
    }

    let messageId: String
    let sourceSignature: String
    let html: String
    let presentation: OriginalEmailSource.Presentation
    let sourceKind: CanonicalEmailSourceKind
    let sourceLocation: CanonicalEmailSourceLocation
    let hasHTMLSource: Bool
    let checkoutAvailability: CheckoutAvailability
    /// `html`'s `ReaderContentFingerprint` and its referenced `cid:` Content-IDs, which every key,
    /// the checkout and the reader artifact's render signature are built from. A warm passes the
    /// ones it computed off the main actor (`WarmedOriginalEmailHTML`); otherwise they are computed
    /// once here, never again per key.
    let htmlFingerprint: String
    let referencedInlineContentIDs: Set<String>
    /// The message file's signature the warm saw before reading the body
    /// (`WarmedOriginalEmailHTML.messageFileSignature`); nil for any other source.
    let messageFileSignature: String?
    let imageRepairContext: ReaderImageRepairContext?

    init(
        messageId: String,
        sourceSignature: String,
        html: String,
        presentation: OriginalEmailSource.Presentation,
        sourceKind: CanonicalEmailSourceKind,
        sourceLocation: CanonicalEmailSourceLocation,
        hasHTMLSource: Bool,
        checkoutAvailability: CheckoutAvailability,
        htmlFingerprint: String? = nil,
        referencedInlineContentIDs: Set<String>? = nil,
        messageFileSignature: String? = nil,
        imageRepairContext: ReaderImageRepairContext? = nil
    ) {
        self.messageId = messageId
        self.sourceSignature = sourceSignature
        self.html = html
        self.presentation = presentation
        self.sourceKind = sourceKind
        self.sourceLocation = sourceLocation
        self.hasHTMLSource = hasHTMLSource
        self.checkoutAvailability = checkoutAvailability
        self.htmlFingerprint = htmlFingerprint ?? ReaderContentFingerprint.make(html)
        self.referencedInlineContentIDs = referencedInlineContentIDs
            ?? InlineCIDAttachmentAvailabilityFingerprint.referencedInlineContentIDs(in: html)
        self.messageFileSignature = messageFileSignature
        self.imageRepairContext = imageRepairContext
    }

    var originalEmailSource: OriginalEmailSource {
        OriginalEmailSource(
            presentation: presentation,
            html: presentation == .html ? html : nil,
            plainText: nil,
            sourceKind: sourceKind,
            sourceLocation: sourceLocation,
            sourceSignature: sourceSignature,
            hasHTMLSource: hasHTMLSource,
            imageRepairContext: imageRepairContext
        )
    }

    func artifact(
        metadata: EmailMetadataSnapshot,
        message: Message?,
        producedAt: Date = Date()
    ) -> EmailReaderArtifact {
        EmailReaderArtifact(
            messageID: messageId,
            sourceSignature: sourceSignature,
            body: .html(html),
            bodyFingerprint: htmlFingerprint,
            metadata: metadata,
            inlineAttachmentAvailabilitySignature: InlineCIDAttachmentAvailabilityFingerprint.fingerprint(
                referencedContentIDs: referencedInlineContentIDs,
                message: message
            ),
            sourceKind: sourceKind,
            sourceLocation: sourceLocation,
            hasHTMLSource: hasHTMLSource,
            producedAt: producedAt,
            imageRepairContext: imageRepairContext
        )
    }
}
