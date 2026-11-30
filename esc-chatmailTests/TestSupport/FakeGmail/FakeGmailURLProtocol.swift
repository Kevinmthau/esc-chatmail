import Foundation
@testable import esc_chatmail

/// Routes each session's requests to the `FakeGmailMailbox` it was made for
/// (`makeSession(serving:)`), so the real `GmailAPIClient` runs against it end to end: its reads
/// on the session this makes, and its send and transfer sessions, which the client derives from
/// that session's configuration.
///
/// URLProtocol instances are made by the loading system, so the mailbox is found by a header the
/// session's configuration adds to every request (`mailboxHeader`, measured to reach the
/// protocol's request for data and upload tasks alike on macOS 27.2), which a derived session's
/// configuration carries too. Keyed by session and not held in one static, a request a previous
/// test left in flight cannot land in the next test's mailbox. A suite calls `stopServing(_:)` in
/// `tearDown`; a request for a mailbox no longer served, or with no key, fails with
/// `URLError(.cannotConnectToHost)`, a transport error the client never reads as Gmail's answer.
final class FakeGmailURLProtocol: URLProtocol {
    /// The header that names a request's mailbox. Gmail never sees it; the fake does not record it.
    static let mailboxHeader = "X-Fake-Gmail-Mailbox"

    private static let lock = NSLock()
    private nonisolated(unsafe) static var served: [String: FakeGmailMailbox] = [:]

    /// A session whose requests `mailbox` answers, for `GmailAPIClient(session:)`.
    static func makeSession(serving mailbox: FakeGmailMailbox) -> URLSession {
        let key = UUID().uuidString
        lock.withLock { served[key] = mailbox }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGmailURLProtocol.self]
        configuration.httpAdditionalHeaders = [mailboxHeader: key]
        return URLSession(configuration: configuration)
    }

    /// Stops answering for `mailbox`, on every session made for it.
    static func stopServing(_ mailbox: FakeGmailMailbox) {
        lock.withLock { served = served.filter { $0.value !== mailbox } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let key = request.value(forHTTPHeaderField: Self.mailboxHeader),
              let mailbox = Self.lock.withLock({ Self.served[key] }),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        switch mailbox.answer(request, body: Self.body(of: request)) {
        case .http(let statusCode, let headers, let body):
            let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        case .transport(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    override func stopLoading() {}

    /// The body the client sent: `httpBody`, or for an upload and most data tasks the stream the
    /// loading system hands over in its place.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
