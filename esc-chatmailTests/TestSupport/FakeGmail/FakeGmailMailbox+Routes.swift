import Foundation
@testable import esc_chatmail

/// The mailbox's HTTP answers: one for each endpoint `GmailAPIClient` calls, as Gmail's API
/// reference describes them. See `FakeGmailMailbox` for what is and is not modelled.
extension FakeGmailMailbox {
    /// What `FakeGmailURLProtocol` hands back for one request.
    enum Answer: Sendable {
        case http(statusCode: Int, headers: [String: String], body: Data)
        case transport(URLError.Code)
    }

    /// Answers one request, `body` being what the client uploaded (empty for a GET).
    func answer(_ request: URLRequest, body: Data) -> Answer {
        guard let url = request.url else { return unhandledAnswer("a request with no URL") }
        let method = request.httpMethod ?? "GET"
        let query = Self.queryItems(of: url)
        let route = Self.route(method: method, url: url)
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        let (fault, isRevoked): (Fault?, Bool) = lock.withLock {
            requestLog.append(
                RecordedRequest(
                    method: method,
                    route: route,
                    queryItems: query,
                    authorization: authorization,
                    contentType: request.value(forHTTPHeaderField: "Content-Type")
                )
            )
            let isRevoked = revokedAccessTokens.contains { authorization == "Bearer \($0)" }
            guard !isRevoked, let route, var queued = faults[route], !queued.isEmpty else { return (nil, isRevoked) }
            let first = queued.removeFirst()
            faults[route] = queued
            return (first, false)
        }
        guard let route else { return unhandledAnswer("\(method) \(url.absoluteString)") }
        if isRevoked {
            return errorAnswer(401)
        }
        if let fault {
            switch fault {
            case .status(let statusCode, let retryAfter, let reason):
                return errorAnswer(statusCode, retryAfter: retryAfter, reason: reason)
            case .transport(let code):
                return .transport(code)
            }
        }

        switch route {
        case .profile:
            let profile: GmailProfile = lock.withLock {
                GmailProfile(
                    emailAddress: emailAddress,
                    messagesTotal: stored.count,
                    threadsTotal: Set(stored.values.compactMap(\.message.threadId)).count,
                    historyId: String(currentHistoryId)
                )
            }
            return json(profile)
        case .labels:
            let labels = Self.systemLabelIDs.map {
                GmailLabel(id: $0, name: $0, messageListVisibility: nil, labelListVisibility: nil, type: "system")
            }
            return json(LabelsResponse(labels: labels))
        case .sendAs:
            return json(SendAsListResponse(sendAs: lock.withLock { sendAsEntries }))
        case .listMessages:
            return listMessages(query: query)
        case .getMessage(let id):
            return getMessage(id: id, format: query["format"] ?? "full")
        case .modifyMessage(let id):
            guard let change = try? JSONDecoder().decode(ModifyMessageRequest.self, from: body) else {
                return unhandledAnswer("modify of \(id) with an unreadable body")
            }
            let modified: GmailMessage? = lock.withLock {
                _ = changeLabelsLocked(ofMessage: id, adding: change.addLabelIds ?? [], removing: change.removeLabelIds ?? [])
                return stored[id].map { Self.stub(of: $0.message, labelIds: $0.labelIds) }
            }
            guard let modified else { return errorAnswer(404) }
            return json(modified)
        case .batchModify:
            guard let change = try? JSONDecoder().decode(BatchModifyRequest.self, from: body) else {
                return unhandledAnswer("batchModify with an unreadable body")
            }
            lock.withLock {
                for id in change.ids {
                    _ = changeLabelsLocked(ofMessage: id, adding: change.addLabelIds ?? [], removing: change.removeLabelIds ?? [])
                }
            }
            return .http(statusCode: 204, headers: dateHeader(), body: Data())
        case .history:
            return listHistory(query: query)
        case .attachment(let messageID, let attachmentID):
            let data = lock.withLock { attachmentData[Self.attachmentKey(messageID, attachmentID)] }
            guard let data else { return errorAnswer(404) }
            return json(AttachmentResponse(size: data.count, data: Self.base64URL(data)))
        case .send:
            return send(contentType: request.value(forHTTPHeaderField: "Content-Type"), body: body, query: query)
        }
    }

    // MARK: - Endpoints

    private func listMessages(query: [String: String]) -> Answer {
        let search: FakeGmailQuery
        do {
            search = try FakeGmailQuery(query["q"])
        } catch {
            return unhandledAnswer("messages.list q=\(query["q"] ?? "") (\(error))")
        }
        guard let pageSize = Self.pageSize(query["maxResults"], maximum: 500),
              let offset = Self.offset(ofPageToken: query["pageToken"]) else {
            return unhandledAnswer("messages.list maxResults=\(query["maxResults"] ?? "none") pageToken=\(query["pageToken"] ?? "none")")
        }
        let includeSpamTrash = query["includeSpamTrash"] == "true"
        let matching: [StoredMessage] = lock.withLock {
            stored.values
                .filter { search.matches($0, includeSpamTrash: includeSpamTrash) }
                .sorted { lhs, rhs in
                    let lhsDate = Int64(lhs.message.internalDate ?? "") ?? 0
                    let rhsDate = Int64(rhs.message.internalDate ?? "") ?? 0
                    return lhsDate != rhsDate ? lhsDate > rhsDate : lhs.message.id > rhs.message.id
                }
        }
        let page = matching.dropFirst(offset).prefix(pageSize)
        let end = offset + page.count
        return json(
            MessagesListResponse(
                messages: page.isEmpty ? nil : page.map { MessageListItem(id: $0.message.id, threadId: $0.message.threadId) },
                nextPageToken: end < matching.count ? Self.pageToken(forOffset: end) : nil,
                resultSizeEstimate: matching.count
            )
        )
    }

    private func getMessage(id: String, format: String) -> Answer {
        guard let entry = lock.withLock({ stored[id] }) else { return errorAnswer(404) }
        let full = Self.fullMessage(entry)
        switch format {
        case "full":
            return json(full)
        case "metadata":
            let payload = full.payload.map {
                MessagePart(partId: $0.partId, mimeType: $0.mimeType, filename: $0.filename, headers: $0.headers, body: nil, parts: nil)
            }
            return json(
                GmailMessage(
                    id: full.id, threadId: full.threadId, labelIds: full.labelIds, snippet: full.snippet,
                    historyId: full.historyId, internalDate: full.internalDate, payload: payload, sizeEstimate: full.sizeEstimate
                )
            )
        case "minimal":
            return json(
                GmailMessage(
                    id: full.id, threadId: full.threadId, labelIds: full.labelIds, snippet: full.snippet,
                    historyId: full.historyId, internalDate: full.internalDate, payload: nil, sizeEstimate: full.sizeEstimate
                )
            )
        case "raw":
            guard let source = lock.withLock({ rawSources[id] }) else {
                return unhandledAnswer("messages.get format=raw for a message with no raw source")
            }
            return json(
                GmailRawMessageResponse(
                    id: full.id, threadId: full.threadId, labelIds: full.labelIds, snippet: full.snippet,
                    historyId: full.historyId, internalDate: full.internalDate, sizeEstimate: source.count,
                    raw: RawEmailMessage.encodeBase64URL(source)
                )
            )
        default:
            return unhandledAnswer("messages.get format=\(format)")
        }
    }

    private func listHistory(query: [String: String]) -> Answer {
        guard let start = Int(query["startHistoryId"] ?? ""),
              let pageSize = Self.pageSize(query["maxResults"], maximum: 500),
              let offset = Self.offset(ofPageToken: query["pageToken"]) else {
            return unhandledAnswer(
                "history.list startHistoryId=\(query["startHistoryId"] ?? "none") maxResults=\(query["maxResults"] ?? "none") pageToken=\(query["pageToken"] ?? "none")"
            )
        }
        let (records, latest, oldest): ([HistoryRecord], Int, Int) = lock.withLock {
            (historyRecords.filter { (Int($0.id) ?? 0) > start }, currentHistoryId, oldestListableHistoryId)
        }
        guard start >= oldest else { return errorAnswer(404) }
        let page = records.dropFirst(offset).prefix(pageSize)
        let end = offset + page.count
        return json(
            HistoryResponse(
                history: page.isEmpty ? nil : Array(page),
                nextPageToken: end < records.count ? Self.pageToken(forOffset: end) : nil,
                historyId: String(latest)
            )
        )
    }

    /// `users.messages.send` on the upload endpoint: a `multipart/related` body of the JSON
    /// metadata and the `message/rfc822` bytes, as `GmailMultipartSendUpload` writes it. The
    /// message is stored SENT, and in the inbox too where it is addressed to the mailbox's own
    /// address.
    private func send(contentType: String?, body: Data, query: [String: String]) -> Answer {
        guard query["uploadType"] == "multipart" else {
            return unhandledAnswer("messages.send uploadType=\(query["uploadType"] ?? "none")")
        }
        guard let contentType,
              let boundary = FakeGmailMIME.parameter("boundary", of: contentType),
              let parts = FakeGmailMIME.multipartBodies(of: body, boundary: boundary),
              parts.count == 2,
              let rfc822 = FakeGmailMIME.entity(parts[1]),
              rfc822.contentType?.lowercased().hasPrefix("message/rfc822") == true else {
            return unhandledAnswer("messages.send with a body that is not JSON then message/rfc822")
        }
        let metadata = (try? JSONSerialization.jsonObject(with: FakeGmailMIME.entity(parts[0])?.body ?? Data())) as? [String: Any]
        let payload: MessagePart
        do {
            payload = try FakeGmailMIME.messagePart(of: rfc822.body, partId: "")
        } catch {
            return unhandledAnswer("messages.send of a message the fake cannot read (\(error))")
        }

        let headers = payload.headers ?? []
        let recipients = ["To", "Cc"].flatMap { name in
            headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                .flatMap { EmailAddressListParser.mailboxes(from: $0.value).map(\.email) }
        }
        let date = now()
        let message: GmailMessage = lock.withLock {
            sentCount += 1
            let id = Self.sentIDPrefix + String(format: "%012x", sentCount)
            let threadID = (metadata?["threadId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            let toSelf = recipients.contains { EmailNormalizer.normalize($0) == EmailNormalizer.normalize(emailAddress) }
            let message = GmailMessage(
                id: id,
                threadId: threadID,
                labelIds: toSelf ? ["SENT", "INBOX"] : ["SENT"],
                snippet: FakeGmailMIME.snippet(of: payload),
                historyId: nil,
                internalDate: String(Int64(date.timeIntervalSince1970 * 1000)),
                payload: payload,
                sizeEstimate: rfc822.body.count
            )
            _ = storeLocked(message, labelIds: message.labelIds ?? [])
            return message
        }
        return json(SendMessageResponse(id: message.id, threadId: message.threadId ?? message.id))
    }

    // MARK: - Routing

    /// The endpoint a request asks for, by method, scheme, host and path: nil for anything else,
    /// which the mailbox records as unhandled.
    static func route(method: String, url: URL) -> Route? {
        guard url.scheme == "https", url.host == "gmail.googleapis.com", url.port == nil else { return nil }
        let path = url.path
        let api = "/gmail/v1/users/me/"
        let upload = "/upload/gmail/v1/users/me/"
        if path.hasPrefix(upload) {
            return method == "POST" && path.dropFirst(upload.count) == "messages/send" ? .send : nil
        }
        guard path.hasPrefix(api) else { return nil }
        let parts = path.dropFirst(api.count).split(separator: "/").map(String.init)
        switch (method, parts.count) {
        case ("GET", 1) where parts[0] == "profile": return .profile
        case ("GET", 1) where parts[0] == "labels": return .labels
        case ("GET", 1) where parts[0] == "messages": return .listMessages
        case ("GET", 1) where parts[0] == "history": return .history
        case ("GET", 2) where parts == ["settings", "sendAs"]: return .sendAs
        case ("POST", 2) where parts == ["messages", "batchModify"]: return .batchModify
        case ("GET", 2) where parts[0] == "messages": return .getMessage(id: parts[1])
        case ("POST", 3) where parts[0] == "messages" && parts[2] == "modify": return .modifyMessage(id: parts[1])
        case ("GET", 4) where parts[0] == "messages" && parts[2] == "attachments":
            return .attachment(messageID: parts[1], attachmentID: parts[3])
        default: return nil
        }
    }

    // MARK: - Answers

    private func json(_ value: some Encodable) -> Answer {
        guard let body = try? JSONEncoder().encode(value) else {
            return unhandledAnswer("an answer the fake could not encode")
        }
        var headers = dateHeader()
        headers["Content-Type"] = "application/json; charset=UTF-8"
        return .http(statusCode: 200, headers: headers, body: body)
    }

    /// Gmail's error body for `statusCode`, with the reason the client reads on a 403 or a 429:
    /// `reason` where a test names one, else the status's usual one. A 403 is a rate limit only
    /// where the test says so (`reason: "rateLimitExceeded"`).
    func errorAnswer(_ statusCode: Int, retryAfter: Int? = nil, reason namedReason: String? = nil) -> Answer {
        let (status, usualReason, message): (String, String, String) = switch statusCode {
        case 400: ("INVALID_ARGUMENT", "badRequest", "Invalid argument")
        case 401: ("UNAUTHENTICATED", "authError", "Invalid Credentials")
        case 403: ("PERMISSION_DENIED", "insufficientPermissions", "Request had insufficient authentication scopes.")
        case 404: ("NOT_FOUND", "notFound", "Requested entity was not found.")
        case 429: ("RESOURCE_EXHAUSTED", "rateLimitExceeded", "Too many concurrent requests for user.")
        case 503: ("UNAVAILABLE", "backendError", "The service is currently unavailable.")
        default: ("INTERNAL", "backendError", "Backend Error")
        }
        let reason = namedReason ?? usualReason
        let body = GmailErrorResponse(
            error: GmailErrorResponse.GmailErrorDetail(
                code: statusCode,
                message: message,
                status: status,
                errors: [GmailErrorResponse.ErrorItem(message: message, domain: "global", reason: reason)]
            )
        )
        var headers = dateHeader()
        headers["Content-Type"] = "application/json; charset=UTF-8"
        if let retryAfter { headers["Retry-After"] = String(retryAfter) }
        return .http(statusCode: statusCode, headers: headers, body: (try? JSONEncoder().encode(body)) ?? Data())
    }

    private func unhandledAnswer(_ description: String) -> Answer {
        lock.withLock { unhandled.append(description) }
        return errorAnswer(400)
    }

    private func dateHeader() -> [String: String] {
        ["Date": Self.httpDateFormatter.string(from: now())]
    }

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    // MARK: - Query values

    static func queryItems(of url: URL) -> [String: String] {
        var items: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            items[item.name] = item.value ?? ""
        }
        return items
    }

    /// Gmail's page size: 100 when absent. Nil above `maximum` or below 1, which the mailbox
    /// records as unhandled: how Gmail refuses one is not modelled.
    private static func pageSize(_ value: String?, maximum: Int) -> Int? {
        guard let value else { return 100 }
        guard let size = Int(value), (1...maximum).contains(size) else { return nil }
        return size
    }

    private static func pageToken(forOffset offset: Int) -> String {
        "fake-page-\(offset)"
    }

    /// Nil for a token the mailbox did not give out, which it records as unhandled: how Gmail
    /// refuses an unknown or stale token is not modelled.
    private static func offset(ofPageToken token: String?) -> Int? {
        guard let token else { return 0 }
        guard token.hasPrefix("fake-page-") else { return nil }
        return Int(token.dropFirst("fake-page-".count))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }
}
