import Foundation
import WebKit

/// Routes each scheme task to the handler that started it, even if another render has since
/// checked out this view. A fresh handler holds each render's message and unavailable-ID set.
final class EmailPreviewSnapshotCIDForwarder: NSObject, WKURLSchemeHandler {
    // The handler can synchronously fail a malformed URL and complete reentrantly.
    private let lock = NSRecursiveLock()
    private var handler: CIDSchemeHandler?
    private var tasks: [ObjectIdentifier: (CIDSchemeHandler, ForwardedTask)] = [:]

    func setHandler(_ handler: CIDSchemeHandler?) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        lock.lock()
        guard let handler else {
            lock.unlock()
            urlSchemeTask.didFailWithError(URLError(.cancelled))
            return
        }
        let forwarded = ForwardedTask(task: urlSchemeTask) { [weak self] in self?.remove(id) }
        tasks[id] = (handler, forwarded)
        // Register with the handler before stop can observe this entry.
        handler.webView(webView, start: forwarded)
        lock.unlock()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        lock.lock()
        let entry = tasks.removeValue(forKey: id)
        lock.unlock()
        if let (handler, task) = entry { handler.webView(webView, stop: task) }
    }

    private func remove(_ id: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        tasks.removeValue(forKey: id)
    }

    private final class ForwardedTask: NSObject, WKURLSchemeTask {
        let task: WKURLSchemeTask
        let complete: () -> Void
        init(task: WKURLSchemeTask, complete: @escaping () -> Void) {
            self.task = task
            self.complete = complete
        }
        var request: URLRequest { task.request }
        func didReceive(_ response: URLResponse) {
            // A reused view must never answer a later message's identical CID from WebKit's cache.
            if let url = response.url,
               let uncached = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                              headerFields: ["Content-Type": response.mimeType ?? "application/octet-stream", "Cache-Control": "no-store"]) {
                task.didReceive(uncached)
            } else {
                task.didReceive(response)
            }
        }
        func didReceive(_ data: Data) { task.didReceive(data) }
        func didFinish() { task.didFinish(); complete() }
        func didFailWithError(_ error: Error) { task.didFailWithError(error); complete() }
    }
}

@MainActor
final class EmailPreviewSnapshotWebViewPool: NSObject, WKNavigationDelegate {
    final class Entry {
        let webView: LayoutAwareWKWebView
        let forwarder: EmailPreviewSnapshotCIDForwarder
        let hasNetworkRules: Bool
        let generation: UInt64
        init(webView: LayoutAwareWKWebView, forwarder: EmailPreviewSnapshotCIDForwarder, hasNetworkRules: Bool, generation: UInt64) {
            self.webView = webView
            self.forwarder = forwarder
            self.hasNetworkRules = hasNetworkRules
            self.generation = generation
        }
    }

    private var idle: [Entry] = []
    private var generation: UInt64 = 0
    private var isBackground = false
    private let capacity: Int
    private let memoryPressure: MemoryPressureEventSource
    private let background: AppBackgroundEventSource

    init(capacity: Int = 2, memoryPressure: MemoryPressureEventSource = MemoryPressureEventSource(), background: AppBackgroundEventSource = AppBackgroundEventSource()) {
        self.capacity = max(1, capacity)
        self.memoryPressure = memoryPressure
        self.background = background
        super.init()
        memoryPressure.start { [weak self] in self?.removeAll() }
        background.start(onBackground: { [weak self] in
            self?.isBackground = true
            self?.removeAll()
        }, onForeground: { [weak self] in self?.isBackground = false })
    }

    func checkout(networkRules: EmailWebContentNetworkRules, frame: CGRect) throws -> Entry {
        while let entry = idle.popLast() {
            if entry.hasNetworkRules || networkRules.state != .ready {
                guard networkRules.attach(to: entry.webView.configuration.userContentController) else {
                    idle.append(entry)
                    throw EmailPreviewSnapshotRenderError.networkRulesPending
                }
                entry.webView.frame = frame
                return entry
            }
        }
        let configuration = WKWebViewConfiguration()
        guard networkRules.attach(to: configuration.userContentController) else {
            throw EmailPreviewSnapshotRenderError.networkRulesPending
        }
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let forwarder = EmailPreviewSnapshotCIDForwarder()
        configuration.setURLSchemeHandler(forwarder, forURLScheme: "cid")
        let webView = LayoutAwareWKWebView(frame: frame, configuration: configuration)
        webView.makeNonInteractive()
        return Entry(webView: webView, forwarder: forwarder,
                     hasNetworkRules: networkRules.isAttached(to: configuration.userContentController), generation: generation)
    }

    func checkin(_ entry: Entry, discard: Bool) {
        guard !discard, !isBackground, entry.generation == generation, idle.count < capacity else { return }
        entry.webView.navigationDelegate = self
        idle.append(entry)
    }

    func removeAll() {
        generation &+= 1
        idle.removeAll()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        idle.removeAll { $0.webView === webView }
    }

    var idleCountForTesting: Int { idle.count }
    var idleWebViewForTesting: WKWebView? { idle.last?.webView }
}
