import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

// MARK: - Live full-reader account boundary

/// Tracks the on-screen full-reader WebViews that are not necessarily owned by the pre-render pool.
/// Records are weak so normal SwiftUI lifetime remains authoritative; account cleanup uses the
/// registry only to synchronously scrub every still-live reader and then boundedly verify that its
/// old document has been replaced.
@MainActor
final class FullEmailReaderAccountBoundaryRegistry {
    static let shared = FullEmailReaderAccountBoundaryRegistry()

    typealias BlankDocumentAwaiter = @MainActor ([LayoutAwareWKWebView]) async -> Void

    private final class Record {
        weak var webView: LayoutAwareWKWebView?
        weak var coordinator: FullEmailReaderWebView.Coordinator?

        init(webView: LayoutAwareWKWebView, coordinator: FullEmailReaderWebView.Coordinator) {
            self.webView = webView
            self.coordinator = coordinator
        }
    }

    private let blankDocumentAwaiter: BlankDocumentAwaiter
    private var records: [ObjectIdentifier: Record] = [:]
    /// Admission flag only — deliberately short of the full account-generation
    /// participant contract: register() is synchronous MainActor work with no
    /// suspension between the admission check and the write, so there is no
    /// window a generation token would close. A reader scrubbed at
    /// registration is permanently dead, not blank-until-reopen: its
    /// Coordinator latches isInvalidated and SwiftUI reuses it after reopen.
    /// Not reachable through today's UI — a closed pool invalidates every
    /// FullEmailOpenSession at init, so no FullEmailReaderWebView is
    /// constructed while the registry is closed; the guard is defense in
    /// depth for a future consumer of FullEmailReaderWebView that is not
    /// gated by an open session.
    private var acceptsAccountWork = true

    init(blankDocumentAwaiter: BlankDocumentAwaiter? = nil) {
        self.blankDocumentAwaiter = blankDocumentAwaiter ?? { webViews in
            await FullEmailReaderAccountBoundaryRegistry.awaitBlankDocuments(in: webViews)
        }
    }

    func register(
        webView: LayoutAwareWKWebView,
        coordinator: FullEmailReaderWebView.Coordinator
    ) {
        guard acceptsAccountWork else {
            coordinator.scrubForAccountBoundary(webView)
            return
        }
        purgeReleasedRecords()
        records[ObjectIdentifier(webView)] = Record(webView: webView, coordinator: coordinator)
    }

    func unregister(webView: WKWebView) {
        records.removeValue(forKey: ObjectIdentifier(webView))
    }

    func clearForAccountTransition(
        additionallyAwaiting additionalWebViews: [LayoutAwareWKWebView] = []
    ) async {
        acceptsAccountWork = false
        let liveRecords = Array(records.values)
        records.removeAll(keepingCapacity: false)

        var webViewsByID = Dictionary(
            uniqueKeysWithValues: additionalWebViews.map { (ObjectIdentifier($0), $0) }
        )
        for record in liveRecords {
            guard let webView = record.webView else { continue }
            webViewsByID[ObjectIdentifier(webView)] = webView
            if let coordinator = record.coordinator {
                coordinator.scrubForAccountBoundary(webView)
            } else {
                Self.scrubUncoordinated(webView)
            }
        }

        await blankDocumentAwaiter(Array(webViewsByID.values))
    }

    func reopenAccountWork() {
        acceptsAccountWork = true
    }

    private func purgeReleasedRecords() {
        records = records.filter { $0.value.webView != nil }
    }

    private static func scrubUncoordinated(_ webView: LayoutAwareWKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.onLayoutChange = nil
        webView.loadHTMLString("", baseURL: URL(string: "about:blank"))
    }

    /// `WKWebView.loadHTMLString` is asynchronous. Account cleanup does not wait indefinitely for a
    /// damaged WebKit process, but it does yield long enough for healthy readers to replace their DOM.
    private static func awaitBlankDocuments(in webViews: [LayoutAwareWKWebView]) async {
        let awaiter = FullEmailBlankDocumentAwaiter(webViews: webViews) { webView, completion in
            webView.evaluateJavaScript("document.body ? document.body.innerHTML : ''") { value, _ in
                completion(value as? String)
            }
        }
        await awaiter.wait()
    }
}
