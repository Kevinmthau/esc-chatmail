import Foundation
@testable import esc_chatmail

/// A Gmail mailbox kept in memory, which the real `GmailAPIClient` talks to through
/// `FakeGmailURLProtocol` (architecture review 2026-11, testing-ci-release#2): the client's URL
/// building, token preflight, retries, status mapping and decoding all run, and so does whatever
/// sync, send or action code a test puts over the client. `MockGmailAPIClient` answers above the
/// client and runs none of it.
///
/// A test changes the mailbox as Gmail would (`deliver`, `changeLabels`, `delete`), and each
/// change takes a new history ID and leaves a history record, so a run reads it through
/// `users.history.list` as it reads Gmail. A message sent through the client
/// (`users.messages.send`) is stored the same way, labelled SENT.
///
/// Split by facet:
/// - `FakeGmailMailbox.swift` — the mailbox, its changes and what a test reads back
/// - `FakeGmailMailbox+Routes.swift` — the HTTP answers, one for each endpoint the client calls
///
/// What it does not model, so a test of it is no claim about Gmail: threading (a message keeps
/// the thread ID it was delivered with, and a send takes the one it names or a new one), quotas,
/// labels a user made, drafts, and any search term but the ones the app sends (`FakeGmailQuery`,
/// which refuses the rest). A request it cannot answer (an endpoint, a host, a format, a search
/// term, or a parameter whose refusal by Gmail it would have to invent, such as a `maxResults`
/// out of range, a page token it did not give out, or a `startHistoryId` that is no number) is
/// recorded in `unhandledRequests`, which a test asserts empty, and answered with a 400, so it
/// never passes for an answer.
///
/// HONEST SCOPE: its answers are the app's own `Codable` models (`GmailMessage`,
/// `HistoryResponse` and the rest) encoded again, so a field name a model spells differently
/// from Gmail round-trips here and cannot fail a test of the fake; only a capture of Gmail's own
/// JSON could catch one. Its errors are Gmail's error body as the API reference describes it,
/// with the reason a test names, and only a 429 or a 403 named as a rate limit is one.
///
/// `@unchecked Sendable`: every stored property but the `let`s is read and written under `lock`.
final class FakeGmailMailbox: @unchecked Sendable {
    /// An answer a route gives in place of its own, once.
    enum Fault: Sendable {
        /// An HTTP status with Gmail's error body, a Retry-After header in seconds where given,
        /// and the error's `reason` where given, else the status's usual one
        /// (`errorAnswer`): a 403 is `insufficientPermissions` unless the test names
        /// `rateLimitExceeded`.
        case status(Int, retryAfter: Int? = nil, reason: String? = nil)
        /// A transport failure: no response at all.
        case transport(URLError.Code)
    }

    /// The endpoints the client calls, as the mailbox tells them apart.
    enum Route: Hashable, Sendable {
        case profile
        case labels
        case listMessages
        case getMessage(id: String)
        case modifyMessage(id: String)
        case batchModify
        case history
        case sendAs
        case attachment(messageID: String, attachmentID: String)
        case send
    }

    /// A request the mailbox was asked, in arrival order.
    struct RecordedRequest: Sendable {
        let method: String
        /// Nil for a request it could not route.
        let route: Route?
        let queryItems: [String: String]
        /// The request's `Authorization` header, as sent: `Bearer <token>`.
        let authorization: String?
        let contentType: String?
    }

    struct StoredMessage {
        /// As delivered: its ID, thread, snippet, date, payload and size. Its labels and
        /// history ID are kept beside it.
        var message: GmailMessage
        var labelIds: [String]
        var historyId: Int
    }

    /// The system labels `users.labels.list` answers with.
    static let systemLabelIDs = [
        "INBOX", "SENT", "UNREAD", "STARRED", "IMPORTANT", "SPAM", "TRASH", "DRAFT",
        "CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"
    ]

    let emailAddress: String
    /// Gmail's time, for each response's `Date` header and a sent message's `internalDate`.
    let now: @Sendable () -> Date

    let lock = NSLock()
    var currentHistoryId: Int
    /// A `history.list` from a start before this answers 404, as Gmail does for a start whose
    /// history it no longer keeps.
    var oldestListableHistoryId: Int
    var stored: [String: StoredMessage] = [:]
    var historyRecords: [HistoryRecord] = []
    var sendAsEntries: [SendAs]
    var attachmentData: [String: Data] = [:]
    /// Each message's RFC 822 source, as `format=raw` answers it (`storeRawSource`).
    var rawSources: [String: Data] = [:]
    var faults: [Route: [Fault]] = [:]
    /// Access tokens every request carrying them is refused with a 401, as Gmail refuses a token
    /// that has expired or been revoked.
    var revokedAccessTokens: Set<String> = []
    var requestLog: [RecordedRequest] = []
    var unhandled: [String] = []
    var sentCount = 0

    /// - Parameters:
    ///   - emailAddress: The account's address: the profile's, and the primary send-as entry's.
    ///   - startingHistoryId: The mailbox's history ID before the first change.
    ///   - now: Gmail's time.
    init(
        emailAddress: String,
        startingHistoryId: Int = 1000,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.emailAddress = emailAddress
        self.currentHistoryId = startingHistoryId
        self.oldestListableHistoryId = startingHistoryId
        self.now = now
        self.sendAsEntries = [
            SendAs(
                sendAsEmail: emailAddress,
                displayName: nil,
                replyToAddress: nil,
                signature: nil,
                isPrimary: true,
                isDefault: true,
                treatAsAlias: nil,
                verificationStatus: nil
            )
        ]
    }

    // MARK: - Changes, as Gmail makes them

    /// Stores `message` as Gmail does on its arrival, with its own labels, a new history ID and a
    /// `messagesAdded` record. Returns that history ID.
    @discardableResult
    func deliver(_ message: GmailMessage) -> Int {
        lock.withLock { storeLocked(message, labelIds: message.labelIds ?? []) }
    }

    /// Adds and removes labels on a stored message, recording what changed as `labelsAdded` and
    /// `labelsRemoved` under one new history ID. Nil (and no history) for a message the mailbox
    /// does not hold or a change that changes nothing.
    @discardableResult
    func changeLabels(ofMessage id: String, adding: [String] = [], removing: [String] = []) -> Int? {
        lock.withLock { changeLabelsLocked(ofMessage: id, adding: adding, removing: removing) }
    }

    /// Deletes a message for good, with a `messagesDeleted` record. Nil for one it does not hold.
    @discardableResult
    func delete(messageID id: String) -> Int? {
        lock.withLock {
            guard let removed = stored.removeValue(forKey: id) else { return nil }
            currentHistoryId += 1
            let item = MessageListItem(id: id, threadId: removed.message.threadId)
            historyRecords.append(
                HistoryRecord(
                    id: String(currentHistoryId),
                    messages: [Self.stub(of: removed.message, labelIds: nil)],
                    messagesAdded: nil,
                    messagesDeleted: [HistoryMessageDeleted(message: item)],
                    labelsAdded: nil,
                    labelsRemoved: nil
                )
            )
            return currentHistoryId
        }
    }

    /// Makes every start before the current history ID too old to list from: `history.list`
    /// from it answers 404, as Gmail does once a cursor's history has expired.
    func expireHistory() {
        lock.withLock { oldestListableHistoryId = currentHistoryId }
    }

    /// The bytes `users.messages.attachments.get` answers with for one attachment.
    func storeAttachment(_ data: Data, messageID: String, attachmentID: String) {
        lock.withLock { attachmentData[Self.attachmentKey(messageID, attachmentID)] = data }
    }

    /// The RFC 822 bytes `users.messages.get` with `format=raw` answers with for a stored
    /// message. A message with none is a request the fake cannot answer.
    func storeRawSource(_ data: Data, messageID: String) {
        lock.withLock { rawSources[messageID] = data }
    }

    /// Answers the next `times` requests to `route` with `fault` in place of its own answer.
    func enqueue(_ fault: Fault, for route: Route, times: Int = 1) {
        lock.withLock { faults[route, default: []].append(contentsOf: Array(repeating: fault, count: times)) }
    }

    /// Drops every fault not yet given: each route answers for itself again.
    func clearFaults() {
        lock.withLock { faults = [:] }
    }

    /// Refuses `token` from now on: every request that carries it is answered 401.
    func revokeAccessToken(_ token: String) {
        lock.withLock { _ = revokedAccessTokens.insert(token) }
    }

    // MARK: - What a test reads back

    /// The mailbox's history ID now, as `users.getProfile` answers it.
    var historyId: String {
        lock.withLock { String(currentHistoryId) }
    }

    /// A stored message's labels, or nil for one the mailbox does not hold.
    func labels(ofMessage id: String) -> [String]? {
        lock.withLock { stored[id]?.labelIds }
    }

    /// A stored message as `users.messages.get` with `format=full` answers it.
    func message(id: String) -> GmailMessage? {
        lock.withLock { stored[id].map(Self.fullMessage) }
    }

    var messageIDs: Set<String> {
        lock.withLock { Set(stored.keys) }
    }

    /// The IDs of the messages sent through the client, in the order they were sent.
    var sentMessageIDs: [String] {
        lock.withLock {
            stored.values
                .filter { $0.message.id.hasPrefix(Self.sentIDPrefix) }
                .sorted { $0.historyId < $1.historyId }
                .map(\.message.id)
        }
    }

    var requests: [RecordedRequest] {
        lock.withLock { requestLog }
    }

    /// Every request it could not answer, described, in arrival order.
    var unhandledRequests: [String] {
        lock.withLock { unhandled }
    }

    func requestCount(_ route: Route) -> Int {
        lock.withLock { requestLog.filter { $0.route == route }.count }
    }

    // MARK: - Under the lock

    static let sentIDPrefix = "sent"

    /// Stores a message with a new history ID and its `messagesAdded` record. Under `lock`.
    func storeLocked(_ message: GmailMessage, labelIds: [String]) -> Int {
        currentHistoryId += 1
        let labels = Self.orderedUnique(labelIds)
        stored[message.id] = StoredMessage(message: message, labelIds: labels, historyId: currentHistoryId)
        let stub = Self.stub(of: message, labelIds: labels)
        historyRecords.append(
            HistoryRecord(
                id: String(currentHistoryId),
                messages: [stub],
                messagesAdded: [HistoryMessageAdded(message: stub)],
                messagesDeleted: nil,
                labelsAdded: nil,
                labelsRemoved: nil
            )
        )
        return currentHistoryId
    }

    /// Under `lock`.
    func changeLabelsLocked(ofMessage id: String, adding: [String], removing: [String]) -> Int? {
        guard var entry = stored[id] else { return nil }
        let added = Self.orderedUnique(adding).filter { !entry.labelIds.contains($0) }
        let removed = Self.orderedUnique(removing).filter { entry.labelIds.contains($0) && !added.contains($0) }
        guard !added.isEmpty || !removed.isEmpty else { return nil }
        currentHistoryId += 1
        entry.labelIds = entry.labelIds.filter { !removed.contains($0) } + added
        entry.historyId = currentHistoryId
        stored[id] = entry
        let item = MessageListItem(id: id, threadId: entry.message.threadId)
        historyRecords.append(
            HistoryRecord(
                id: String(currentHistoryId),
                messages: [Self.stub(of: entry.message, labelIds: entry.labelIds)],
                messagesAdded: nil,
                messagesDeleted: nil,
                labelsAdded: added.isEmpty ? nil : [HistoryLabelAdded(message: item, labelIds: added)],
                labelsRemoved: removed.isEmpty ? nil : [HistoryLabelRemoved(message: item, labelIds: removed)]
            )
        )
        return currentHistoryId
    }

    // MARK: - Shapes

    /// A message as a history record carries it: its ID, thread and labels.
    static func stub(of message: GmailMessage, labelIds: [String]?) -> GmailMessage {
        GmailMessage(
            id: message.id,
            threadId: message.threadId,
            labelIds: labelIds,
            snippet: nil,
            historyId: nil,
            internalDate: nil,
            payload: nil,
            sizeEstimate: nil
        )
    }

    static func fullMessage(_ entry: StoredMessage) -> GmailMessage {
        GmailMessage(
            id: entry.message.id,
            threadId: entry.message.threadId,
            labelIds: entry.labelIds,
            snippet: entry.message.snippet,
            historyId: String(entry.historyId),
            internalDate: entry.message.internalDate,
            payload: entry.message.payload,
            sizeEstimate: entry.message.sizeEstimate
        )
    }

    static func attachmentKey(_ messageID: String, _ attachmentID: String) -> String {
        "\(messageID)/\(attachmentID)"
    }

    static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
