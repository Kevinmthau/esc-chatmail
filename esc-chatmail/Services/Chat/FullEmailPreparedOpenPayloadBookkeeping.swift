import Foundation
#if canImport(UIKit)
import UIKit
#endif
import WebKit

struct FullEmailPreparedOpenPayloadBookkeeping: Equatable {
    struct Entry: Equatable {
        var request: OriginalEmailWarmRequest
        var payload: FullEmailOpenPayload
    }

    private var entries: [String: Entry] = [:]

    mutating func store(
        request: OriginalEmailWarmRequest,
        payload: FullEmailOpenPayload
    ) {
        entries[request.messageId] = Entry(
            request: request,
            payload: payload
        )
    }

    func entry(for messageId: String) -> Entry? {
        entries[messageId]
    }

    mutating func remove(_ messageId: String) {
        entries.removeValue(forKey: messageId)
    }

    mutating func removeAll() {
        entries.removeAll()
    }

    var messageIds: Set<String> {
        Set(entries.keys)
    }
}
