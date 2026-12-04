import Foundation
import CoreData
import WebKit

/// Handles cid: (Content-ID) URL scheme for inline email attachments.
/// Resolves cid: URLs to the actual attachment data stored on disk.
///
/// cid: URLs in emails reference inline attachments by their Content-ID header.
/// For example: <img src="cid:image001@domain.com"> references an attachment
/// with Content-ID header: <image001@domain.com>
final class CIDSchemeHandler: NSObject, WKURLSchemeHandler {

    struct LocalResource: Equatable, Sendable {
        let contentID: String
        let localURL: String
        let mimeType: String
    }

    private let resourceLock = NSLock()
    private var resources: [LocalResource] = []
    var localResources: [LocalResource] {
        get { resourceLock.withLock { resources } }
        set { resourceLock.withLock { resources = newValue } }
    }

    private var unavailableIDs: Set<String> = []
    private var servedIDs: Set<String> = []
    private var loadGeneration: UInt64 = 0

    var servedContentIDs: Set<String> { resourceLock.withLock { servedIDs } }

    func beginLoad() {
        resourceLock.withLock {
            loadGeneration &+= 1
            servedIDs.removeAll()
        }
    }

    /// The normalized Content-IDs this handler answered with its transparent stand-in because their
    /// bytes could not be had now and a later render may have them: an attachment with no file
    /// whose on-demand fetch failed (offline, a 5xx), and a read of the message or its attachments
    /// that failed or could not be made (no message, a temporary object ID), because a failed read
    /// is never an absent attachment. Left out, because no later render will have them: a
    /// Content-ID that no attachment of the message names, a local file that is gone (a local
    /// resource's, or a `local_` attachment's, which cannot be downloaded again), an attachment
    /// with no ID to fetch it by, and one Gmail answered 404 for. The page reports the stand-in as
    /// a loaded image, so a snapshot render reads this, for the `cid:` images its capture shows,
    /// to know its capture is incomplete (architecture review 2026-11, `web-content-rendering#3`;
    /// `HTMLPreviewSnapshotImageOutcome`). A failed fetch through `AttachmentDownloader`, the
    /// production path, cannot be told apart from a 404 and is counted.
    var unavailableContentIDs: Set<String> {
        resourceLock.withLock { unavailableIDs }
    }

    private func recordUnavailableForNow(_ contentID: String) {
        resourceLock.withLock { _ = unavailableIDs.insert(contentID) }
    }

    /// The message containing the attachments to resolve
    weak var message: Message? {
        didSet {
            messageReference.update(message)
        }
    }

    /// Background context factory for persisting on-demand fallback data
    private let makeBackgroundContext: @Sendable () -> NSManagedObjectContext
    private let apiClientOverride: (any GmailAPIClientProtocol)?
    private let messageReference: MessageReference
    private let activeTasks = ActiveSchemeTaskRegistry()
    private let fetchCoalescer = CIDAttachmentFetchCoalescer()
    /// Reads an attachment's bytes, given its stored relative path. Called off the main actor
    /// (`readOffMainActor`); a seam so a test can see where it runs.
    private let loadData: @Sendable (String) -> Data?

    init(
        message: Message?,
        localResources: [LocalResource] = [],
        coreDataStack: CoreDataStack = .shared,
        apiClient: (any GmailAPIClientProtocol)? = nil,
        makeBackgroundContext: (@Sendable () -> NSManagedObjectContext)? = nil,
        loadData: @escaping @Sendable (String) -> Data? = { AttachmentPaths.loadData(from: $0) }
    ) {
        self.messageReference = MessageReference(message: message)
        self.message = message
        self.resources = localResources
        self.makeBackgroundContext = makeBackgroundContext ?? {
            coreDataStack.newBackgroundContext()
        }
        self.apiClientOverride = apiClient
        self.loadData = loadData
        super.init()
    }

    // MARK: - WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let taskID = activeTasks.register(urlSchemeTask)

        guard let url = urlSchemeTask.request.url else {
            fail(urlSchemeTask, taskID: taskID, with: URLError(.badURL))
            return
        }

        // Extract Content-ID from URL
        // cid:image001@domain.com -> image001@domain.com
        guard let contentId = Self.normalizedContentID(from: url) else {
            Log.debug("CIDSchemeHandler: Empty Content-ID from URL: \(url)", category: .ui)
            fail(urlSchemeTask, taskID: taskID, with: URLError(.badURL))
            return
        }

        let generation = resourceLock.withLock { loadGeneration }
        let operation = Task { [weak self] in
            guard let self else { return }
            await self.handleRequest(
                urlSchemeTask,
                taskID: taskID,
                contentId: contentId,
                generation: generation
            )
        }

        activeTasks.setOperation(operation, for: taskID)
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        activeTasks.cancel(urlSchemeTask)
    }

    // MARK: - Private Helpers

    private func handleRequest(
        _ urlSchemeTask: WKURLSchemeTask,
        taskID: ObjectIdentifier,
        contentId: String,
        generation: UInt64
    ) async {
        defer {
            activeTasks.finish(taskID)
        }

        guard activeTasks.isActive(taskID) else {
            return
        }

        if let resource = localResources.first(where: {
            EmailDocument.normalizedContentID($0.contentID) == contentId
        }) {
            let data = await readOffMainActor(resource.localURL)
            guard activeTasks.isActive(taskID) else { return }
            if let data {
                respond(urlSchemeTask, taskID: taskID, with: data, mimeType: resource.mimeType, contentID: contentId, generation: generation)
            } else {
                respondWithTransparentPixel(urlSchemeTask, taskID: taskID)
            }
            return
        }

        let attachment: AttachmentSnapshot
        switch await attachmentLookup(withContentId: contentId) {
        case .found(let found):
            attachment = found
        case .notNamed:
            guard activeTasks.isActive(taskID) else { return }
            Log.debug("CIDSchemeHandler: No attachment found for Content-ID: \(contentId)", category: .ui)
            // Return a transparent pixel instead of failing, to avoid broken image icons
            respondWithTransparentPixel(urlSchemeTask, taskID: taskID)
            return
        case .failed:
            guard activeTasks.isActive(taskID) else { return }
            Log.debug("CIDSchemeHandler: Attachment lookup failed for Content-ID: \(contentId)", category: .ui)
            recordUnavailableForNow(contentId)
            respondWithTransparentPixel(urlSchemeTask, taskID: taskID, noStore: true)
            return
        }

        guard activeTasks.isActive(taskID) else {
            return
        }

        // Load attachment data from disk first, off the main actor. The readable-path check stays
        // in front of the read, as `readableLocalURLValue` requires.
        if let attachmentId = attachment.attachmentId,
           let localPath = attachment.localURL,
           AttachmentPaths.isReadableStoragePath(
               localPath,
               messageId: attachment.messageId,
               attachmentId: attachmentId
           ) {
            let data = await readOffMainActor(localPath)
            // A task WebKit stopped while the read ran gets nothing more: no answer, and no
            // download of a file the read did not find.
            guard activeTasks.isActive(taskID) else { return }
            if let data {
                Log.debug("CIDSchemeHandler: local hit for Content-ID: \(contentId)", category: .ui)
                respond(urlSchemeTask, taskID: taskID, with: data, mimeType: attachment.mimeType, contentID: contentId, generation: generation)
                return
            }
        }

        Log.debug("CIDSchemeHandler: on-demand fallback fetch for Content-ID: \(contentId)", category: .ui)
        let outcome = await fetchAndPersistMissingAttachmentData(
            attachment: attachment,
            requestedContentId: contentId
        )
        guard activeTasks.isActive(taskID) else { return }
        switch outcome {
        case .data(let data):
            respond(urlSchemeTask, taskID: taskID, with: data, mimeType: attachment.mimeType, contentID: contentId, generation: generation)
        case .unavailableForNow:
            Log.debug("CIDSchemeHandler: Attachment not downloaded for Content-ID: \(contentId)", category: .ui)
            recordUnavailableForNow(contentId)
            respondWithTransparentPixel(urlSchemeTask, taskID: taskID, noStore: true)
        case .unavailableForGood:
            Log.debug("CIDSchemeHandler: Attachment cannot be downloaded for Content-ID: \(contentId)", category: .ui)
            respondWithTransparentPixel(urlSchemeTask, taskID: taskID)
        }
    }

    /// Reads a file's bytes on a detached task, so a large inline image is not read on the main
    /// actor (architecture review 2026-11, `web-content-rendering#4`, step 4): the scheme handler's
    /// work inherits the main actor from WebKit's call. Only the read moves: the caller checks
    /// `activeTasks.isActive` as soon as it returns, whatever it found, and does nothing more for
    /// a task stopped meanwhile (no answer, and no download where it found nothing); for a live
    /// task it answers on the main actor with no suspension between the check and the answer,
    /// because WebKit raises if a task is answered after it was stopped.
    private func readOffMainActor(_ relativePath: String) async -> Data? {
        let loadData = loadData
        return await Task.detached(priority: .userInitiated) {
            loadData(relativePath)
        }.value
    }

    /// Extracts the Content-ID from a cid: URL
    static func normalizedContentID(from url: URL) -> String? {
        // cid: URLs can be formatted as:
        // - cid:image001@domain.com
        // - cid://image001@domain.com
        // - cid:///image001@domain.com
        // We need to handle all variants

        normalizedContentID(fromSource: url.absoluteString)
    }

    /// The Content-ID of a `cid:` source as a page states it (an image's `src`), normalized as a
    /// request for that source is (`normalizedContentID(from:)`), so the two can be compared.
    static func normalizedContentID(fromSource source: String) -> String? {
        var contentId = source

        // Remove cid: prefix
        if contentId.lowercased().hasPrefix("cid:") {
            contentId = String(contentId.dropFirst(4))
        }

        return EmailDocument.normalizedContentID(contentId)
    }

    private enum AttachmentLookup {
        case found(AttachmentSnapshot)
        /// The message was read and no attachment of it has the Content-ID.
        case notNamed
        /// The message could not be read: no message, a temporary object ID, or a read that threw.
        case failed
    }

    private func attachmentLookup(withContentId contentId: String) async -> AttachmentLookup {
        guard let messageObjectID = messageReference.currentObjectID(),
              !messageObjectID.isTemporaryID else {
            return .failed
        }

        let context = makeBackgroundContext()
        return await context.perform {
            guard let message = try? context.existingObject(with: messageObjectID) as? Message else {
                return .failed
            }

            guard let snapshot = Self.findAttachmentSnapshot(withContentId: contentId, in: message) else {
                return .notNamed
            }
            return .found(snapshot)
        }
    }

    /// Finds an attachment in the message with the given Content-ID.
    /// Must be called from the message's managed object context queue.
    private static func findAttachmentSnapshot(withContentId contentId: String, in message: Message) -> AttachmentSnapshot? {
        guard let attachments = message.attachments else {
            return nil
        }

        if let attachment = attachments.first(where: {
            EmailDocument.normalizedContentID($0.contentId) == contentId
        }) {
            return AttachmentSnapshot(message: message, attachment: attachment)
        }

        let contentIdWithoutDomain = contentId.components(separatedBy: "@").first ?? contentId
        if let attachment = attachments.first(where: {
            guard let attachmentContentId = EmailDocument.normalizedContentID($0.contentId) else { return false }
            let attachmentIdWithoutDomain = attachmentContentId.components(separatedBy: "@").first ?? attachmentContentId
            return attachmentIdWithoutDomain == contentIdWithoutDomain
        }) {
            return AttachmentSnapshot(message: message, attachment: attachment)
        }

        return nil
    }

    private func fetchAndPersistMissingAttachmentData(
        attachment: AttachmentSnapshot,
        requestedContentId: String
    ) async -> CIDFetchOutcome {
        guard let attachmentId = attachment.attachmentId,
              !attachmentId.isEmpty,
              !attachmentId.hasPrefix("local_") ||
                attachmentId.hasPrefix("local_inline_") else {
            return .unavailableForGood
        }

        let key = CIDAttachmentFetchKey(
            messageId: attachment.messageId,
            attachmentId: attachmentId,
            normalizedContentID: attachment.normalizedContentID ?? requestedContentId
        )

        return await fetchCoalescer.data(for: key) { [apiClientOverride, makeBackgroundContext] in
            if apiClientOverride == nil {
                return CIDFetchOutcome(await Self.fetchUsingTrackedDownloader(
                    messageId: attachment.messageId,
                    attachmentObjectID: attachment.objectID,
                    makeBackgroundContext: makeBackgroundContext
                ))
            }

            if attachmentId.hasPrefix("local_inline_"),
               let apiClientOverride {
                return CIDFetchOutcome(await SynthesizedInlineAttachmentRecovery.recover(
                    messageId: attachment.messageId,
                    requestedAttachmentObjectID: attachment.objectID,
                    requestedAttachmentId: attachmentId,
                    apiClient: apiClientOverride,
                    makeBackgroundContext: makeBackgroundContext
                ))
            }

            return await Self.fetchAndPersistMissingAttachmentData(
                messageId: attachment.messageId,
                attachmentId: attachmentId,
                mimeType: attachment.mimeType,
                filename: attachment.filename,
                attachmentObjectID: attachment.objectID,
                apiClientOverride: apiClientOverride,
                makeBackgroundContext: makeBackgroundContext
            )
        }
    }

    /// Production fallback shares AttachmentDownloader's account-transition
    /// generation and drain boundary. Tests with an injected API client retain
    /// the focused direct-fetch path below.
    private static func fetchUsingTrackedDownloader(
        messageId: String,
        attachmentObjectID: NSManagedObjectID,
        makeBackgroundContext: @Sendable () -> NSManagedObjectContext
    ) async -> Data? {
        let backgroundContext = makeBackgroundContext()
        let downloader = await MainActor.run { AttachmentDownloader.shared }
        return await downloader.downloadAttachmentData(
            attachmentObjectID: attachmentObjectID,
            messageId: messageId,
            in: backgroundContext
        )
    }

    private static func fetchAndPersistMissingAttachmentData(
        messageId: String,
        attachmentId: String,
        mimeType: String,
        filename: String,
        attachmentObjectID: NSManagedObjectID,
        apiClientOverride: (any GmailAPIClientProtocol)?,
        makeBackgroundContext: @Sendable () -> NSManagedObjectContext
    ) async -> CIDFetchOutcome {
        do {
            let apiClient: any GmailAPIClientProtocol
            if let apiClientOverride {
                apiClient = apiClientOverride
            } else {
                apiClient = await SharedGmailAPIClient.client()
            }

            let data = try await apiClient.getAttachment(messageId: messageId, attachmentId: attachmentId)
            AttachmentPaths.setupDirectories()

            let filenameExt = (filename as NSString).pathExtension.lowercased()
            let ext = filenameExt.isEmpty ? AttachmentPaths.fileExtension(for: mimeType) : filenameExt
            let originalPath = AttachmentPaths.originalPath(
                messageId: messageId,
                attachmentId: attachmentId,
                ext: ext
            )

            guard AttachmentPaths.saveData(data, to: originalPath) else {
                return .data(data)
            }

            let backgroundContext = makeBackgroundContext()
            await backgroundContext.perform {
                guard let attachment = try? backgroundContext.existingObject(with: attachmentObjectID) as? Attachment else {
                    return
                }

                attachment.localURL = originalPath
                attachment.byteSize = Int64(max(Int(attachment.byteSize), data.count))
                attachment.state = .downloaded
                attachment.lastDownloadFailedAt = nil
                backgroundContext.saveOrLog(operation: "persist inline cid attachment")
            }

            return .data(data)
        } catch {
            await markAttachmentDownloadFailed(
                attachmentObjectID: attachmentObjectID,
                makeBackgroundContext: makeBackgroundContext
            )
            Log.debug("CIDSchemeHandler: On-demand fetch failed for attachment \(attachmentId): \(error.localizedDescription)", category: .ui)
            if let apiError = error as? APIError, case .notFound = apiError {
                return .unavailableForGood
            }
            return .unavailableForNow
        }
    }

    private static func markAttachmentDownloadFailed(
        attachmentObjectID: NSManagedObjectID,
        makeBackgroundContext: @Sendable () -> NSManagedObjectContext
    ) async {
        let backgroundContext = makeBackgroundContext()
        await backgroundContext.perform {
            guard let attachment = try? backgroundContext.existingObject(with: attachmentObjectID) as? Attachment else {
                return
            }

            attachment.state = .failed
            attachment.lastDownloadFailedAt = Date()
            backgroundContext.saveOrLog(operation: "mark inline cid attachment failed", category: .attachment)
        }
    }

    private func respond(_ urlSchemeTask: WKURLSchemeTask, taskID: ObjectIdentifier, with data: Data, mimeType: String, contentID: String, generation: UInt64) {
        guard activeTasks.isActive(taskID) else { return }

        guard let url = urlSchemeTask.request.url else {
            fail(urlSchemeTask, taskID: taskID, with: URLError(.badURL))
            return
        }

        let resolvedMimeType = mimeType.isEmpty ? "application/octet-stream" : mimeType
        let response = URLResponse(
            url: url,
            mimeType: resolvedMimeType,
            expectedContentLength: data.count,
            textEncodingName: nil
        )

        guard activeTasks.isActive(taskID) else { return }
        urlSchemeTask.didReceive(response)
        guard activeTasks.isActive(taskID) else { return }
        urlSchemeTask.didReceive(data)
        guard activeTasks.isActive(taskID) else { return }
        resourceLock.withLock {
            // A previous document’s in-flight answer cannot satisfy the next document.
            if generation == loadGeneration { servedIDs.insert(contentID) }
        }
        urlSchemeTask.didFinish()
    }

    /// Responds with a transparent 1x1 GIF pixel for missing attachments
    private func respondWithTransparentPixel(_ urlSchemeTask: WKURLSchemeTask, taskID: ObjectIdentifier, noStore: Bool = false) {
        guard activeTasks.isActive(taskID) else { return }

        guard let url = urlSchemeTask.request.url else {
            fail(urlSchemeTask, taskID: taskID, with: URLError(.badURL))
            return
        }

        // Transparent 1x1 GIF
        let transparentPixelBase64 = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
        guard let data = Data(base64Encoded: transparentPixelBase64) else {
            fail(urlSchemeTask, taskID: taskID, with: URLError(.cannotDecodeRawData))
            return
        }

        let response: URLResponse
        if noStore, let temporaryResponse = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "image/gif", "Cache-Control": "no-store"]
        ) {
            response = temporaryResponse
        } else {
            response = URLResponse(url: url, mimeType: "image/gif", expectedContentLength: data.count, textEncodingName: nil)
        }

        guard activeTasks.isActive(taskID) else { return }
        urlSchemeTask.didReceive(response)
        guard activeTasks.isActive(taskID) else { return }
        urlSchemeTask.didReceive(data)
        guard activeTasks.isActive(taskID) else { return }
        urlSchemeTask.didFinish()
    }

    private func fail(_ urlSchemeTask: WKURLSchemeTask, taskID: ObjectIdentifier, with error: Error) {
        defer {
            activeTasks.finish(taskID)
        }

        guard activeTasks.isActive(taskID) else { return }
        urlSchemeTask.didFailWithError(error)
    }
}

private struct AttachmentSnapshot: @unchecked Sendable {
    let messageId: String
    let attachmentId: String?
    let normalizedContentID: String?
    let mimeType: String
    let filename: String
    let localURL: String?
    let objectID: NSManagedObjectID

    init(message: Message, attachment: Attachment) {
        self.messageId = message.id
        self.attachmentId = attachment.id
        self.normalizedContentID = EmailDocument.normalizedContentID(attachment.contentId)
        self.mimeType = attachment.mimeType
        self.filename = attachment.filename
        self.localURL = attachment.localURL
        self.objectID = attachment.objectID
    }
}

/// What an on-demand fetch of a `cid:` attachment came to, for `unavailableContentIDs`.
private enum CIDFetchOutcome: Sendable {
    case data(Data)
    /// Not had now; a later render may have it (offline, a 5xx, a failure whose kind is not known).
    case unavailableForNow
    /// No later render will have it: nothing to fetch it by, or Gmail answered 404.
    case unavailableForGood

    /// A fetch that answers only data or nothing: nothing is read as for now, because its cause is
    /// not known.
    init(_ data: Data?) {
        if let data {
            self = .data(data)
        } else {
            self = .unavailableForNow
        }
    }
}

private struct CIDAttachmentFetchKey: Hashable, Sendable {
    let messageId: String
    let attachmentId: String
    let normalizedContentID: String
}

private actor CIDAttachmentFetchCoalescer {
    private var inFlight: [CIDAttachmentFetchKey: Task<CIDFetchOutcome, Never>] = [:]

    func data(
        for key: CIDAttachmentFetchKey,
        operation: @escaping @Sendable () async -> CIDFetchOutcome
    ) async -> CIDFetchOutcome {
        if let task = inFlight[key] {
            return await task.value
        }

        let task = Task {
            await operation()
        }
        inFlight[key] = task

        let data = await task.value
        inFlight[key] = nil
        return data
    }
}

private final class MessageReference {
    private let lock = NSLock()
    private var messageObjectID: NSManagedObjectID?

    init(message: Message?) {
        self.messageObjectID = message?.objectID
    }

    func update(_ message: Message?) {
        lock.lock()
        messageObjectID = message?.objectID
        lock.unlock()
    }

    func currentObjectID() -> NSManagedObjectID? {
        lock.lock()
        defer { lock.unlock() }
        return messageObjectID
    }
}

private final class ActiveSchemeTaskRegistry {
    private struct Entry {
        var operation: Task<Void, Never>?
        var isCancelled = false
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]

    func register(_ urlSchemeTask: WKURLSchemeTask) -> ObjectIdentifier {
        let id = ObjectIdentifier(urlSchemeTask as AnyObject)
        lock.lock()
        entries[id] = Entry()
        lock.unlock()
        return id
    }

    func setOperation(_ operation: Task<Void, Never>, for id: ObjectIdentifier) {
        lock.lock()
        guard var entry = entries[id] else {
            lock.unlock()
            operation.cancel()
            return
        }

        guard !entry.isCancelled else {
            entries.removeValue(forKey: id)
            lock.unlock()
            operation.cancel()
            return
        }

        entry.operation = operation
        entries[id] = entry
        lock.unlock()
    }

    func cancel(_ urlSchemeTask: WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask as AnyObject)
        lock.lock()
        guard var entry = entries[id] else {
            lock.unlock()
            return
        }

        entry.isCancelled = true
        let operation = entry.operation
        entries[id] = entry
        lock.unlock()

        operation?.cancel()
    }

    func isActive(_ id: ObjectIdentifier) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let entry = entries[id] else {
            return false
        }

        return !entry.isCancelled
    }

    func finish(_ id: ObjectIdentifier) {
        lock.lock()
        entries.removeValue(forKey: id)
        lock.unlock()
    }
}
