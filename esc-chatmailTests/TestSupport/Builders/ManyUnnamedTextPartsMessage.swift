import Foundation
@testable import esc_chatmail

/// A message with no HTML whose body is many unnamed text/plain parts, each served by
/// attachmentId: the shape a sender controls that made the embedded-HTML probe fetch one part
/// after another (architecture review 2026-11, gap-message-shape-extremes#6).
enum ManyUnnamedTextPartsMessage {
    static func attachmentId(ofPart index: Int, messageId: String) -> String {
        "att-\(messageId)-\(index)"
    }

    static func make(
        id: String,
        partCount: Int,
        to recipient: String = "me@example.com",
        trailingParts: [MessagePart] = []
    ) -> GmailMessage {
        let parts = (0..<partCount).map { index in
            MessagePart(
                partId: "\(index)",
                mimeType: "text/plain",
                filename: nil,
                headers: [MessageHeader(name: "Content-Type", value: "text/plain; charset=UTF-8")],
                body: MessageBody(size: 30_000, data: nil, attachmentId: attachmentId(ofPart: index, messageId: id)),
                parts: nil
            )
        }
        return GmailMessage(
            id: id,
            threadId: "t-\(id)",
            labelIds: ["INBOX"],
            snippet: "Snippet \(id)",
            historyId: nil,
            internalDate: "1700000000000",
            payload: MessagePart(
                partId: "",
                mimeType: "multipart/mixed",
                filename: nil,
                headers: [
                    MessageHeader(name: "From", value: "Alice Smith <alice@example.com>"),
                    MessageHeader(name: "To", value: recipient),
                    MessageHeader(name: "Subject", value: "Many parts \(id)")
                ],
                body: nil,
                parts: parts + trailingParts
            ),
            sizeEstimate: 30_000 * partCount
        )
    }
}
