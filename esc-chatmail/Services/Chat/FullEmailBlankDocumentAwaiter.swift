import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

/// Bounded callback coordinator for the account-boundary DOM verification pass.
///
/// WebKit's async `evaluateJavaScript` bridge cannot provide a hard deadline when its completion
/// handler never arrives. This coordinator uses the callback API directly, probes all readers in
/// parallel, and owns the single deadline for the whole pass. Late callbacks hold only a weak
/// reference and are ignored after settlement, so they cannot retain the waiter or restart polling.
@MainActor
final class FullEmailBlankDocumentAwaiter {
    typealias Evaluator = (LayoutAwareWKWebView, @escaping (String?) -> Void) -> Void

    private let evaluator: Evaluator
    private let timeoutNanoseconds: UInt64
    private let retryNanoseconds: UInt64
    private var pendingByID: [ObjectIdentifier: LayoutAwareWKWebView] = [:]
    private var outstandingIDs: Set<ObjectIdentifier> = []
    private var continuation: CheckedContinuation<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var isFinished = false

    init(
        webViews: [LayoutAwareWKWebView],
        timeoutNanoseconds: UInt64 = 1_000_000_000,
        retryNanoseconds: UInt64 = 10_000_000,
        evaluator: @escaping Evaluator
    ) {
        self.timeoutNanoseconds = timeoutNanoseconds
        self.retryNanoseconds = retryNanoseconds
        self.evaluator = evaluator
        for webView in webViews {
            pendingByID[ObjectIdentifier(webView)] = webView
        }
    }

    func wait() async {
        guard !pendingByID.isEmpty, !isFinished else { return }

        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                install(continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish()
            }
        }
    }

    private func install(_ continuation: CheckedContinuation<Void, Never>) {
        guard !isFinished else {
            continuation.resume()
            return
        }

        precondition(self.continuation == nil, "A blank-document waiter may only be awaited once")
        self.continuation = continuation
        guard !Task.isCancelled else {
            finish()
            return
        }

        timeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
            } catch {
                return
            }
            finish()
        }
        probePendingDocuments()
    }

    private func probePendingDocuments() {
        guard !isFinished, outstandingIDs.isEmpty else { return }
        guard !pendingByID.isEmpty else {
            finish()
            return
        }

        let pending = Array(pendingByID)
        outstandingIDs = Set(pending.map(\.key))
        for (id, webView) in pending {
            evaluator(webView) { [weak self] bodyHTML in
                Task { @MainActor [weak self] in
                    self?.didEvaluateDocument(id: id, bodyHTML: bodyHTML)
                }
            }
        }
    }

    private func didEvaluateDocument(id: ObjectIdentifier, bodyHTML: String?) {
        guard !isFinished, outstandingIDs.remove(id) != nil else { return }
        if bodyHTML?.isEmpty == true {
            pendingByID.removeValue(forKey: id)
        }

        guard outstandingIDs.isEmpty else { return }
        guard !pendingByID.isEmpty else {
            finish()
            return
        }

        retryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: retryNanoseconds)
            } catch {
                return
            }
            retryTask = nil
            probePendingDocuments()
        }
    }

    private func finish() {
        guard !isFinished else { return }
        isFinished = true
        timeoutTask?.cancel()
        retryTask?.cancel()
        timeoutTask = nil
        retryTask = nil
        pendingByID.removeAll(keepingCapacity: false)
        outstandingIDs.removeAll(keepingCapacity: false)

        let continuation = continuation
        self.continuation = nil
        continuation?.resume()
    }
}
