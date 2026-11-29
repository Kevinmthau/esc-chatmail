import Foundation

/// How long one received attachment's transfer may take, scaled to its size
/// (architecture review 2026-11, attachments-storage-disk#2): a minute, plus the time its
/// response (base64 in JSON, about 1.4 times its size) takes at 16 KB/s, and never more than the
/// transfer session's own cap (`NetworkConfig.attachmentTransferResourceTimeout`, 20 minutes),
/// which a size that was not reported gets. One fixed 20 minutes let a small attachment
/// trickling on a stalled link hold one of the two slots (`AttachmentDownloadSlots`) for that
/// long. Gmail offers no way to resume an attachment, so a transfer past its deadline starts
/// again from nothing when it is next asked for.
enum AttachmentTransferDeadline {
    static func seconds(forByteSize byteSize: Int64) -> TimeInterval {
        let cap = NetworkConfig.attachmentTransferResourceTimeout
        guard byteSize > 0 else { return cap }
        return min(cap, 60 + 1.4 * Double(byteSize) / 16_384)
    }

    /// Runs `download` for at most `seconds`, then cancels it and throws `APIError.timeout`, as
    /// a transfer that timed out does. It is a child task, so a cancellation of the caller (a
    /// sign-out's drain) reaches it at once. A file a download handed back after the deadline
    /// won, which nobody will take, is removed.
    static func run(
        seconds: TimeInterval,
        _ download: @escaping @Sendable () async throws -> URL
    ) async throws -> URL {
        try await withThrowingTaskGroup(of: URL?.self) { group in
            group.addTask { try await download() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                return nil
            }
            let first: URL?
            do {
                first = try await group.next() ?? nil
            } catch {
                group.cancelAll()
                throw error
            }
            group.cancelAll()
            while true {
                do {
                    guard let late = try await group.next() else { break }
                    if let late {
                        try? FileManager.default.removeItem(at: late)
                    }
                } catch {
                    continue
                }
            }
            guard let file = first else { throw APIError.timeout }
            return file
        }
    }
}
