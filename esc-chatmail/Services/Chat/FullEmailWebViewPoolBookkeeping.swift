import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

// MARK: - Pure LRU bookkeeping

/// WebKit-free LRU bookkeeping for the pre-rendered pool, so eviction order can be unit-tested
/// without instantiating real `WKWebView`s. Tracks message IDs most-recently-used last.
struct FullEmailWebViewPoolBookkeeping: Equatable {
    let capacity: Int
    private(set) var order: [String] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    /// Records access for a message ID (warm or checkout) and returns any message IDs that overflow
    /// the capacity and must be evicted.
    mutating func touch(_ messageId: String) -> [String] {
        order.removeAll { $0 == messageId }
        order.append(messageId)

        var evicted: [String] = []
        while order.count > capacity {
            evicted.append(order.removeFirst())
        }
        return evicted
    }

    mutating func remove(_ messageId: String) {
        order.removeAll { $0 == messageId }
    }

    mutating func removeAll() {
        order.removeAll()
    }
}
