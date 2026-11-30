import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

struct FullEmailRemoteImageFallbackBookkeeping: Equatable {
    struct WarmContext: Equatable {
        let request: OriginalEmailWarmRequest
        let width: CGFloat?
    }

    private var generations: [String: Int] = [:]
    private var warmContexts: [String: WarmContext] = [:]

    func generation(for messageId: String) -> Int {
        generations[messageId] ?? 0
    }

    func isCurrent(messageId: String, generation: Int) -> Bool {
        self.generation(for: messageId) == generation
    }

    mutating func markFallbackWarmed(messageId: String) {
        generations[messageId, default: 0] &+= 1
    }

    mutating func rememberWarmContext(request: OriginalEmailWarmRequest, width: CGFloat?) {
        warmContexts[request.messageId] = WarmContext(request: request, width: width)
    }

    func warmContext(for messageId: String) -> WarmContext? {
        warmContexts[messageId]
    }

    mutating func removeWarmContext(messageId: String) {
        warmContexts.removeValue(forKey: messageId)
    }

    mutating func removeAllWarmContexts() {
        warmContexts.removeAll()
    }

    /// Keeps every remembered warm request and drops its width, so a fallback re-warm prepares the
    /// payload again and builds no web view (`FullEmailWebViewManager.releaseIdleWebViews`).
    mutating func forgetWarmWidths() {
        warmContexts = warmContexts.mapValues { WarmContext(request: $0.request, width: nil) }
    }
}
