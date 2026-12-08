import CoreData
import Foundation

/// Why a Developer Tools action could not finish.
enum MessageDebugError: LocalizedError, Equatable {
    /// The row is gone, or not yet saved (an unsent reply has no original at Gmail).
    case messageUnavailable
    /// The message exists only on this device: an optimistic send awaiting its echo.
    case notYetOnServer
    /// The account changed (sign-out, account switch) while the action ran.
    case accountChanged
    /// The message has no HTML body to show.
    case noHTML
    /// No body is on the device (evicted or lost): the reader would fetch it from Gmail and
    /// write it back, and Developer Tools changes nothing it inspects.
    case noStoredBody
    /// The stored HTML is there, but the reader's first preparation gave nothing (refused by the
    /// meaningful-content or quality checks, or the rendered cache closed): the reader would next
    /// try its local fallback load, then a recovery from Gmail, then plain text.
    case preparationRefused

    var errorDescription: String? {
        switch self {
        case .messageUnavailable: return "This message is no longer available."
        case .notYetOnServer: return "This message has not reached Gmail yet, so there is no original to retrieve."
        case .accountChanged: return "The account changed while the message was being inspected."
        case .noHTML: return "This message has no HTML body."
        case .preparationRefused: return "The reader's first preparation of this message's stored HTML gave nothing. The reader would next try its local fallback load of the same file, then a recovery from Gmail, then plain text; Developer Tools runs none of them, so open the full message to see which it shows."
        case .noStoredBody: return "This message's HTML body is not stored on the device as a file, and showing the rendered document would fetch or write it. Open the full message once, then try again."
        }
    }
}

/// What Developer Tools needs of one message row, read on the view context once, as values.
struct MessageDebugRequest: Sendable {
    let gmailMessageID: String
    let bodyStorageURI: String?
    let bodyText: String?
    let senderEmail: String?
    let subject: String?
    let isLocalOnly: Bool
    let storeFacts: MessageDebugStoreFacts
}

/// Gathers a `MessageDebugSnapshot` for one message from the app's own components, changing
/// none of them and nothing they store:
/// - the original: `GmailAPIClient.getRawMessage` (`format=raw`), fetched only when an action
///   asks for it;
/// - the stored body: `CanonicalEmailContentLoader.readStoredCanonicalEmailContent`, which
///   reads what is on the device and writes nothing (no recovery, no raw-source save);
/// - the rendered document: `OriginalEmailSourceLoader.warmOriginalEmailSource`, the reader's own
///   preparation and cache entry from local content alone (never `loadOriginalEmailSource`,
///   which recovers from Gmail when preparation refuses the HTML), and its base URL
///   (`FullInteractiveEmailWebView.baseURL`),
///   asked only when the stored stage found an HTML body file on the device
///   (`readsWithoutWriting`): that loader recovers a missing body from Gmail and saves HTML
///   it finds in a raw-source body, and either would change what is inspected.
///
/// Account work: the HTML boundary's generation is captured once before the first await and
/// re-checked after every one; a change throws `MessageDebugError.accountChanged`, and nothing
/// read for the old account is returned.
@MainActor
final class MessageDebugInspector {
    struct Dependencies {
        var fetchRawMessage: @Sendable (String) async throws -> RawEmailMessage
        var loadStoredContent: @Sendable (MessageDebugRequest, HTMLContentAccountGeneration) async -> CanonicalEmailContent?
        var loadRenderedSource: @Sendable (MessageDebugRequest) async -> OriginalEmailSource?
        var captureAccountGeneration: @Sendable () -> HTMLContentAccountGeneration?
        var isAccountGenerationCurrent: @Sendable (HTMLContentAccountGeneration) -> Bool

        /// Main-actor: `GmailAPIClient.shared` is main-actor (the nested struct is not).
        @MainActor
        static func live() -> Dependencies {
            let client = GmailAPIClient.shared
            let canonicalLoader = CanonicalEmailContentLoader.shared
            let originalLoader = OriginalEmailSourceLoader.shared
            let htmlLoader = HTMLContentLoader.shared
            return Dependencies(
                fetchRawMessage: { id in try await client.getRawMessage(id: id) },
                loadStoredContent: { request, generation in
                    await canonicalLoader.readStoredCanonicalEmailContent(
                        messageId: request.gmailMessageID,
                        bodyStorageURI: request.bodyStorageURI,
                        bodyText: request.bodyText,
                        expectedAccountGeneration: generation
                    )
                },
                loadRenderedSource: { request in
                    // The warm path prepares the very document the reader opens (same cache
                    // entry and producer) from local content only: it never recovers from Gmail
                    // and never falls back to a recovery when preparation refuses the HTML, as
                    // `loadOriginalEmailSource` does.
                    guard let warmed = await originalLoader.warmOriginalEmailSource(
                        messageId: request.gmailMessageID,
                        bodyStorageURI: request.bodyStorageURI,
                        bodyText: request.bodyText,
                        senderEmail: request.senderEmail,
                        subject: request.subject
                    ) else { return nil }
                    return OriginalEmailSource(
                        presentation: .html,
                        html: warmed.html,
                        plainText: nil,
                        sourceKind: warmed.sourceKind,
                        sourceLocation: warmed.sourceLocation,
                        sourceSignature: warmed.sourceSignature,
                        hasHTMLSource: warmed.hasHTMLSource,
                        imageRepairContext: warmed.imageRepairContext
                    )
                },
                captureAccountGeneration: { htmlLoader.captureAccountGeneration() },
                isAccountGenerationCurrent: { htmlLoader.isAccountGenerationCurrent($0) }
            )
        }
    }

    private let context: NSManagedObjectContext
    private let dependencies: Dependencies

    init(context: NSManagedObjectContext, dependencies: Dependencies? = nil) {
        self.context = context
        self.dependencies = dependencies ?? .live()
    }

    /// The row's values, or nil where it is gone. `context` must be the main-queue view context.
    func request(for objectID: NSManagedObjectID) -> MessageDebugRequest? {
        guard let message = (context.registeredObject(for: objectID) as? Message)
                ?? (try? context.existingObject(with: objectID) as? Message),
              !message.isDeleted, !message.id.isEmpty else {
            return nil
        }
        let attachments = (message.attachments ?? []).map { attachment in
            MessageDebugStoreFacts.AttachmentFacts(
                filename: attachment.filename,
                mimeType: attachment.mimeType,
                state: attachment.stateRaw,
                byteSize: attachment.byteSize,
                contentID: attachment.contentId,
                gmailPartID: attachment.gmailPartID,
                hasLocalFile: attachment.readableLocalURLValue != nil,
                originalEvicted: attachment.originalEvicted
            )
        }.sorted { ($0.gmailPartID ?? "", $0.filename) < ($1.gmailPartID ?? "", $1.filename) }
        let facts = MessageDebugStoreFacts(
            internalDate: message.internalDate,
            isFromMe: message.isFromMe,
            isNewsletter: message.isNewsletter,
            hasAttachments: message.hasAttachments,
            bodyEvicted: message.bodyEvicted,
            hasBodyStorageURI: message.bodyStorageURI != nil,
            richContentVerdict: message.richContentVerdict,
            systemLabels: message.systemLabelIDs.sorted(),
            attachments: attachments
        )
        return MessageDebugRequest(
            gmailMessageID: message.id,
            bodyStorageURI: message.bodyStorageURI,
            bodyText: message.bodyText,
            senderEmail: message.senderEmail,
            subject: message.subject,
            // An optimistic send awaiting its echo has an app-made ID Gmail does not know.
            isLocalOnly: OutboundSendDeliveryState.localOptimisticMessageID(for: message) != nil,
            storeFacts: facts
        )
    }

    /// The original message, fetched now.
    func rawMessage(for request: MessageDebugRequest) async throws -> RawEmailMessage {
        guard !request.isLocalOnly else { throw MessageDebugError.notYetOnServer }
        let generation = try captureGeneration()
        let raw = try await dependencies.fetchRawMessage(request.gmailMessageID)
        try requireCurrent(generation)
        return raw
    }

    /// The decoded HTML body part of the original message.
    func originalHTML(for request: MessageDebugRequest) async throws -> String {
        let generation = try captureGeneration()
        let raw = try await rawMessage(for: request)
        try requireCurrent(generation)
        let html = await Task.detached(priority: .userInitiated) { () -> String? in
            let parsed = RawMIMEMessage(data: raw.data)
            return parsed.htmlBodyPart.map { parsed.decodedText(of: $0) }
        }.value
        try requireCurrent(generation)
        guard let html else { throw MessageDebugError.noHTML }
        return html
    }

    /// The final document the reader renders, prepared from local content alone, and only over
    /// an HTML body file on the device (`readsWithoutWriting`): the reader's own load recovers a
    /// missing body from Gmail and writes it, which would change what is being inspected.
    func renderedHTML(for request: MessageDebugRequest) async throws -> String {
        let generation = try captureGeneration()
        let stored = await dependencies.loadStoredContent(request, generation)
        try requireCurrent(generation)
        guard Self.readsWithoutWriting(stored) else {
            // Plain text alone, on a row that never had a body file and was not evicted: the
            // message has no HTML, and opening it would not change that.
            if let stored, stored.html == nil, stored.sourceLocation == .plainText,
               !request.storeFacts.hasBodyStorageURI, !request.storeFacts.bodyEvicted {
                throw MessageDebugError.noHTML
            }
            throw MessageDebugError.noStoredBody
        }
        let source = await dependencies.loadRenderedSource(request)
        try requireCurrent(generation)
        guard let source, source.presentation == .html, let html = source.html else {
            // An HTML body file is on the device (checked above), so nothing here means the
            // preparation refused it, never that the message has no HTML.
            throw MessageDebugError.preparationRefused
        }
        return html
    }

    /// Every stage, for the debug package. A failed stage is recorded, never fatal.
    func snapshot(
        for request: MessageDebugRequest,
        environment: [String: String],
        screenshotPNG: Data?
    ) async throws -> MessageDebugSnapshot {
        let generation = try captureGeneration()
        var errors: [String] = []

        var raw: RawEmailMessage?
        var rawError: String?
        if request.isLocalOnly {
            rawError = MessageDebugError.notYetOnServer.localizedDescription
        } else {
            do {
                raw = try await dependencies.fetchRawMessage(request.gmailMessageID)
            } catch {
                rawError = Self.describe(error)
                errors.append("raw fetch: \(Self.describe(error))")
            }
        }
        try requireCurrent(generation)

        let stored = await dependencies.loadStoredContent(request, generation)
        try requireCurrent(generation)
        if stored == nil { errors.append("stored body: none on the device") }

        // The reader's loader recovers a missing body from Gmail and writes it; with no body on
        // the device the rendered stage is left out rather than change what is inspected.
        var rendered: OriginalEmailSource?
        if Self.readsWithoutWriting(stored) {
            rendered = await dependencies.loadRenderedSource(request)
            try requireCurrent(generation)
            if rendered == nil { errors.append("rendered document: the reader's first preparation returned nothing (\(Self.readerFallbackNote))") }
        } else {
            errors.append("rendered document: not loaded, because no HTML body file is on the device and the reader would fetch or write one")
        }

        let baseURL = rendered?.html.map {
            FullInteractiveEmailWebView.baseURL(message: nil, senderEmail: request.senderEmail, html: $0).absoluteString
        }

        return MessageDebugSnapshot(
            gmailMessageID: request.gmailMessageID,
            capturedAt: Date(),
            raw: raw,
            rawFetchError: rawError,
            storedHTML: stored?.html,
            storedPlainText: stored?.plainText ?? request.bodyText,
            storedSourceKind: stored?.sourceKind.rawValue,
            storedSourceLocation: stored?.sourceLocation.rawValue,
            renderedHTML: rendered?.presentation == .html ? rendered?.html : nil,
            renderedBaseURL: rendered?.presentation == .html ? baseURL : nil,
            renderedPresentation: rendered?.presentation.rawValue,
            renderedSourceKind: rendered?.sourceKind.rawValue,
            renderedSourceLocation: rendered?.sourceLocation.rawValue,
            store: request.storeFacts,
            environment: environment,
            screenshotPNG: screenshotPNG,
            gatheringErrors: errors
        )
    }

    /// Whether the reader's loader can serve this message from what is stored without writing:
    /// only over an HTML body file (the message file or its storage URI). Over plain text alone
    /// it recovers from Gmail and writes the body; over a raw-source body it saves the HTML.
    /// Nonisolated: the report builder, off the main actor, quotes it.
    nonisolated static let readerFallbackNote = "the reader would next try its local fallback load of the same file, then a recovery from Gmail, then plain text; Developer Tools runs none of them"

    static func readsWithoutWriting(_ stored: CanonicalEmailContent?) -> Bool {
        guard let stored, stored.html != nil else { return false }
        return stored.sourceLocation == .messageFile || stored.sourceLocation == .storageURI
    }

    private func captureGeneration() throws -> HTMLContentAccountGeneration {
        guard let generation = dependencies.captureAccountGeneration() else { throw MessageDebugError.accountChanged }
        return generation
    }

    private func requireCurrent(_ generation: HTMLContentAccountGeneration) throws {
        try Task.checkCancellation()
        guard dependencies.isAccountGenerationCurrent(generation) else { throw MessageDebugError.accountChanged }
    }

    /// An error as the report states it: its description, never a request or a token.
    static func describe(_ error: Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription { return localized }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }
}
