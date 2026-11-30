import Foundation
@testable import esc_chatmail

/// Routes a session's requests to the `FakeGmailMailbox` a test serves (`serve(_:)`), so the
/// real `GmailAPIClient` runs against it end to end: its reads on the session this makes, and
/// its send and transfer sessions, which the client derives from that session's configuration.
///
/// The mailbox is held statically, as URLProtocol instances are made by the loading system; a
/// suite serves one in `setUp` and calls `stopServing()` in `tearDown`. A request while none is
/// served fails with `URLError(.cannotConnectToHost)`, a transport error the client never
/// reads as Gmail's answer.
final class FakeGmailURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var served: FakeGmailMailbox?

    static func serve(_ mailbox: FakeGmailMailbox) {
        lock.withLock { served = mailbox }
    }

    static func stopServing() {
        lock.withLock { served = nil }
    }

    /// A session routed to the served mailbox, for `GmailAPIClient(session:)`.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGmailURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let mailbox = Self.lock.withLock({ Self.served }), let url = request.url else {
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
