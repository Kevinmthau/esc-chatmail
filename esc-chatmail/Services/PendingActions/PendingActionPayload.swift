import Foundation

/// A pending action's payload as the processor, the executor, `PendingActionTargets`,
/// `PendingActionQueries` and the oversized-batch requeue read it:
/// the message IDs a multi-message action changes, which is all any of them reads. `Sendable`, so
/// it crosses into `GmailActionExecutor`, an actor, where the `[String: Any]` it replaces could
/// not without a warning under `targeted` (architecture review 2026-11, concurrency-model#6).
///
/// The stored JSON is unchanged (`{"messageIds":[…]}`, which `PendingActionEnqueue` writes) and is
/// read as before, so the rows earlier builds stored read the same: a payload that is not a JSON
/// object is nil, and a `messageIds` that is not an array of strings, an array with a number in it
/// included, reads as absent, as `payload["messageIds"] as? [String]` did.
struct PendingActionPayload: Sendable, Equatable {
    let messageIds: [String]?

    init(messageIds: [String]?) {
        self.messageIds = messageIds
    }

    /// The payload the stored JSON `string` holds; nil where there is no string or it is not a
    /// JSON object.
    init?(json string: String?) {
        guard let string,
              let data = string.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        messageIds = object["messageIds"] as? [String]
    }
}
