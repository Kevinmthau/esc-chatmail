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
    /// (`WarmedOriginalEmailHTML.messageFileSignature`); nil for any other source or a payload
    /// built from an artifact.
    let messageFileSignature: String?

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
        messageFileSignature: String? = nil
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
    }

    var originalEmailSource: OriginalEmailSource {
        OriginalEmailSource(
            presentation: presentation,
            html: presentation == .html ? html : nil,
            plainText: nil,
            sourceKind: sourceKind,
            sourceLocation: sourceLocation,
            sourceSignature: sourceSignature,
            hasHTMLSource: hasHTMLSource
        )
    }

    func withCheckoutAvailability(_ checkoutAvailability: CheckoutAvailability) -> FullEmailOpenPayload {
        FullEmailOpenPayload(
            messageId: messageId,
            sourceSignature: sourceSignature,
            html: html,
            presentation: presentation,
            sourceKind: sourceKind,
            sourceLocation: sourceLocation,
            hasHTMLSource: hasHTMLSource,
            checkoutAvailability: checkoutAvailability,
            htmlFingerprint: htmlFingerprint,
            referencedInlineContentIDs: referencedInlineContentIDs,
            messageFileSignature: messageFileSignature
        )
    }

    /// `htmlFingerprint` and `referencedInlineContentIDs` are the artifact body's, when the caller
    /// already has them (a prepared payload for the same content); without them they are worked
    /// out here. `messageFileSignature` is the prepared payload's for the same content, or nil.
    init(
        artifact: EmailReaderArtifact,
        checkoutAvailability: CheckoutAvailability,
        htmlFingerprint: String? = nil,
        referencedInlineContentIDs: Set<String>? = nil,
        messageFileSignature: String? = nil
    ) {
        self.messageId = artifact.messageID
        self.sourceSignature = artifact.sourceSignature
        switch artifact.body {
        case .html(let html):
            self.html = html
        case .plainText:
            self.html = ""
        }
        self.presentation = .html
        self.sourceKind = artifact.sourceKind
        self.sourceLocation = artifact.sourceLocation
        self.hasHTMLSource = artifact.hasHTMLSource
        self.checkoutAvailability = checkoutAvailability
        self.htmlFingerprint = htmlFingerprint ?? ReaderContentFingerprint.make(html)
        self.referencedInlineContentIDs = referencedInlineContentIDs
            ?? InlineCIDAttachmentAvailabilityFingerprint.referencedInlineContentIDs(in: html)
        self.messageFileSignature = messageFileSignature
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
            producedAt: producedAt
        )
    }
}
